// Сервер «Субтитров»: живое распознавание речи.
// Страница шлёт сюда звук с микрофона (PCM16, моно, 24 кГц), сервер пересылает его
// в OpenAI Realtime (режим транскрипции) и возвращает слова по мере распознавания.
// Ключ OpenAI живёт только здесь; страница знает лишь ключ доступа к этому серверу.
//
// Окружение: OPENAI_API_KEY, SUBS_TOKEN (обязательны), PORT, TLS_CERT, TLS_KEY,
// ORIGINS (через запятую), STT_MODEL, MAX_SESSIONS.
import http from 'node:http';
import https from 'node:https';
import fs from 'node:fs';
import crypto from 'node:crypto';
import { WebSocketServer, WebSocket } from 'ws';

const PORT = +process.env.PORT || 8443;
const KEY = process.env.OPENAI_API_KEY || '';
const TOKEN = process.env.SUBS_TOKEN || '';
const MODEL = process.env.STT_MODEL || 'gpt-live-transcribe';
const ORIGINS = (process.env.ORIGINS || 'https://redlinefixgit.github.io').split(',').map(s => s.trim()).filter(Boolean);
const MAX_SESSIONS = +process.env.MAX_SESSIONS || 3;
const MAX_SESSION_MS = 3 * 60 * 60 * 1000;   // один разговор не дольше трёх часов
const IDLE_MS = 90 * 1000;                   // нет звука полторы минуты — закрываем
const RATE = 24000, MIN_COMMIT_BYTES = RATE * 2 / 10;   // не короче 100 мс

if (!KEY || TOKEN.length < 16) { console.error('Нужны OPENAI_API_KEY и SUBS_TOKEN (не короче 16 символов)'); process.exit(2); }

const log = (...a) => console.log(new Date().toISOString(), ...a);
const same = (a, b) => { const x = Buffer.from(String(a)), y = Buffer.from(String(b)); return x.length === y.length && crypto.timingSafeEqual(x, y); };

const handler = (req, res) => {
  if (req.url === '/health') { res.writeHead(200, { 'Content-Type': 'text/plain' }); return res.end('ok'); }
  res.writeHead(404); res.end();
};
const server = process.env.TLS_CERT
  ? https.createServer({ cert: fs.readFileSync(process.env.TLS_CERT), key: fs.readFileSync(process.env.TLS_KEY) }, handler)
  : http.createServer(handler);

let active = 0;
const wss = new WebSocketServer({
  server, path: '/stt', maxPayload: 256 * 1024,
  verifyClient: info => ORIGINS.includes(info.origin || ''),
});

wss.on('connection', client => {
  let up = null, authed = false, ready = false, pending = [], sinceCommit = 0, closed = false, lastAudio = Date.now(), minutes = 0;
  const say = o => { if (client.readyState === WebSocket.OPEN) client.send(JSON.stringify(o)); };
  const end = (code, why) => {
    if (closed) return; closed = true;
    clearTimeout(authT); clearTimeout(maxT); clearInterval(idleT);
    if (authed) { active--; log(`сессия закрыта: ${why}, звука ${(minutes / 60).toFixed(1)} мин, активных ${active}`); }
    try { up && up.close(); } catch {}
    try { client.close(code, why); } catch {}
  };
  const authT = setTimeout(() => end(4001, 'нет авторизации'), 5000);
  const maxT = setTimeout(() => end(4008, 'слишком долгая сессия'), MAX_SESSION_MS);
  const idleT = setInterval(() => { if (authed && Date.now() - lastAudio > IDLE_MS) end(4009, 'нет звука'); }, 10000);

  const openUpstream = lang => {
    up = new WebSocket('wss://api.openai.com/v1/realtime?intent=transcription', { headers: { Authorization: `Bearer ${KEY}` } });
    up.on('open', () => {
      up.send(JSON.stringify({ type: 'session.update', session: { type: 'transcription', audio: { input: {
        format: { type: 'audio/pcm', rate: RATE },
        transcription: { model: MODEL, languages: [lang] },
        turn_detection: null } } } }));
      ready = true;
      for (const b of pending) up.send(JSON.stringify({ type: 'input_audio_buffer.append', audio: b.toString('base64') }));
      pending = [];
      say({ t: 'ready' });
    });
    up.on('message', raw => {
      let m; try { m = JSON.parse(raw.toString()); } catch { return; }
      if (m.type === 'conversation.item.input_audio_transcription.delta') say({ t: 'delta', id: m.item_id, text: m.delta });
      else if (m.type === 'conversation.item.input_audio_transcription.completed') say({ t: 'final', id: m.item_id, text: m.transcript });
      else if (m.type === 'error' || /\.failed$/.test(m.type)) {
        const msg = (m.error && (m.error.message || m.error.code)) || m.type;
        log('ошибка OpenAI:', msg);
        say({ t: 'error', msg: String(msg).slice(0, 200) });
      }
    });
    up.on('close', (c, r) => end(1011, 'распознавание отключилось ' + c + ' ' + String(r || '').slice(0, 80)));
    up.on('error', e => { log('ошибка соединения с OpenAI:', e.message); });
  };

  client.on('message', (data, isBinary) => {
    if (closed) return;
    if (!authed) {
      let m; try { m = JSON.parse(data.toString()); } catch { return end(4001, 'нет авторизации'); }
      if (isBinary || m.type !== 'auth' || !same(m.token || '', TOKEN)) return end(4001, 'неверный ключ доступа');
      if (active >= MAX_SESSIONS) return end(4003, 'сервер занят');
      authed = true; active++; clearTimeout(authT);
      const lang = /^[a-z]{2}$/.test(m.lang || '') ? m.lang : 'ru';
      log(`сессия открыта, язык ${lang}, активных ${active}`);
      return openUpstream(lang);
    }
    if (isBinary) {
      if (data.length < 2 || data.length > 96000 || data.length % 2) return;
      lastAudio = Date.now(); sinceCommit += data.length; minutes += data.length / 2 / RATE;
      if (ready) up.send(JSON.stringify({ type: 'input_audio_buffer.append', audio: data.toString('base64') }));
      else if (pending.length < 50) pending.push(Buffer.from(data));
      return;
    }
    let m; try { m = JSON.parse(data.toString()); } catch { return; }
    if (m.type === 'commit' && ready && sinceCommit >= MIN_COMMIT_BYTES) { sinceCommit = 0; up.send(JSON.stringify({ type: 'input_audio_buffer.commit' })); }
  });
  client.on('close', () => end(1000, 'клиент ушёл'));
  client.on('error', () => end(1011, 'ошибка клиента'));
});

server.listen(PORT, process.env.BIND || '0.0.0.0', () => log(`слушаю порт ${PORT}, ${process.env.TLS_CERT ? 'TLS' : 'без TLS (только для локальной проверки)'}, модель ${MODEL}, источники: ${ORIGINS.join(', ')}`));
