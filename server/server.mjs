// Сервер «Субтитров»: живое распознавание речи и вызовы на iPhone.
//
// Распознавание (/stt): страница шлёт звук с микрофона (PCM16, моно, 24 кГц), сервер
// пересылает его в OpenAI Realtime (режим транскрипции) и возвращает слова по мере речи.
// Ключ OpenAI живёт только здесь; страница знает лишь ключ доступа к этому серверу.
//
// Вызовы (/call/*): приложение на iPhone один раз регистрирует свой адрес для вызовов;
// когда дед нажимает «Позвонить внуку», его страница просит сервер разбудить iPhone
// через Apple (APNs, VoIP-уведомление), и телефон показывает входящий вызов.
//
// Окружение: OPENAI_API_KEY, SUBS_TOKEN (обязательны), PORT, TLS_CERT, TLS_KEY,
// ORIGINS (через запятую), STT_MODEL, MAX_SESSIONS,
// APNS_KEY_PATH, APNS_KEY_ID, APNS_TEAM_ID, APNS_BUNDLE, STATE_DIR,
// TELEGRAM_BOT_TOKEN, TELEGRAM_CHAT_ID, SAY_URL (сообщение в Telegram, когда звонит дед).
import http from 'node:http';
import https from 'node:https';
import http2 from 'node:http2';
import path from 'node:path';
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

/* ---------- Вызовы на iPhone ---------- */
const APNS = { keyPath: process.env.APNS_KEY_PATH || '', keyId: process.env.APNS_KEY_ID || '', team: process.env.APNS_TEAM_ID || '', bundle: process.env.APNS_BUNDLE || 'pro.redlinefix.subtitry' };
const apnsReady = () => !!(APNS.keyPath && APNS.keyId && APNS.team && fs.existsSync(APNS.keyPath));
const STATE = process.env.STATE_DIR || '/var/lib/subtitry';
const DEV_FILE = path.join(STATE, 'devices.json');
let devices = {};   // код комнаты для вызовов -> [{voip, env, at}]
try { devices = JSON.parse(fs.readFileSync(DEV_FILE, 'utf8')); } catch {}
// Запись через временный файл: сбой посреди записи не оставит испорченный список.
const saveDevices = () => { try { fs.mkdirSync(STATE, { recursive: true }); const tmp = DEV_FILE + '.tmp'; fs.writeFileSync(tmp, JSON.stringify(devices), { mode: 0o600 }); fs.renameSync(tmp, DEV_FILE); } catch (e) { log('не удалось сохранить устройства:', e.message); } };

const b64u = b => Buffer.from(b).toString('base64url');
let jwt = { at: 0, value: '' };
function apnsJwt() {
  if (Date.now() - jwt.at < 40 * 60 * 1000) return jwt.value;   // Apple просит обновлять не чаще раза в 20 минут и не реже раза в час
  const head = b64u(JSON.stringify({ alg: 'ES256', kid: APNS.keyId })), body = b64u(JSON.stringify({ iss: APNS.team, iat: Math.floor(Date.now() / 1000) }));
  const sig = crypto.sign('sha256', Buffer.from(head + '.' + body), { key: fs.readFileSync(APNS.keyPath), dsaEncoding: 'ieee-p1363' });
  jwt = { at: Date.now(), value: head + '.' + body + '.' + b64u(sig) };
  return jwt.value;
}
function apnsPush(dev, payload) {
  let token;
  try { token = apnsJwt(); } catch (e) { return Promise.resolve({ status: 0, reason: 'ключ Apple не читается: ' + e.message }); }
  return new Promise(resolve => {
    const host = dev.env === 'dev' ? 'https://api.sandbox.push.apple.com' : 'https://api.push.apple.com';
    let done = false; const fin = r => { if (!done) { done = true; try { client.close(); } catch {} resolve(r); } };
    const client = http2.connect(host);
    client.on('error', e => fin({ status: 0, reason: e.message }));
    const t = setTimeout(() => fin({ status: 0, reason: 'timeout' }), 8000);
    const req = client.request({
      ':method': 'POST', ':path': '/3/device/' + dev.voip,
      authorization: 'bearer ' + token,
      'apns-topic': APNS.bundle + '.voip', 'apns-push-type': 'voip', 'apns-priority': '10', 'apns-expiration': '0',
      'content-type': 'application/json',
    });
    let status = 0, text = '';
    req.on('response', h => { status = h[':status']; });
    req.on('data', d => { text += d; });
    req.on('end', () => { clearTimeout(t); let reason = ''; try { reason = JSON.parse(text).reason || ''; } catch {} fin({ status, reason }); });
    req.on('error', e => { clearTimeout(t); fin({ status: 0, reason: e.message }); });
    req.end(JSON.stringify(payload));
  });
}
/* ---------- Сообщение в Telegram ----------
   Пишем только для комнат, которые внук отметил со своей страницы (/call/watch с ключом доступа):
   иначе любой, кто знает адрес сервера, мог бы засыпать его сообщениями. */
const TG = { token: process.env.TELEGRAM_BOT_TOKEN || '', chat: process.env.TELEGRAM_CHAT_ID || '', link: process.env.SAY_URL || 'https://redlinefixgit.github.io/subtitry/say.html' };
const tgReady = () => !!(TG.token && TG.chat);
const WATCH_FILE = path.join(STATE, 'watch.json');
let watched = {};   // код комнаты для вызовов -> время отметки
try { watched = JSON.parse(fs.readFileSync(WATCH_FILE, 'utf8')); } catch {}
const saveWatched = () => { try { fs.mkdirSync(STATE, { recursive: true }); const tmp = WATCH_FILE + '.tmp'; fs.writeFileSync(tmp, JSON.stringify(watched), { mode: 0o600 }); fs.renameSync(tmp, WATCH_FILE); } catch (e) { log('не удалось сохранить комнаты Telegram:', e.message); } };
async function tgSend(text, button) {
  if (!tgReady()) return { ok: false, err: 'not configured' };
  try {
    const body = { chat_id: TG.chat, text, disable_web_page_preview: true };
    if (button) body.reply_markup = { inline_keyboard: [[{ text: button, url: TG.link }]] };
    const r = await fetch(`${process.env.TELEGRAM_API || 'https://api.telegram.org'}/bot${TG.token}/sendMessage`, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body), signal: AbortSignal.timeout(8000) });
    const j = await r.json().catch(() => ({}));
    if (!j.ok) log('Telegram отказал:', r.status, j.description || '');
    return { ok: !!j.ok, err: j.description || '' };
  } catch (e) { log('Telegram недоступен:', e.message); return { ok: false, err: e.message }; }
}
const lastTg = new Map();
async function tgRing(id, who, missed) {
  if (!tgReady() || !watched[id]) return false;
  const key = id + (missed ? ':m' : ''), t = Date.now();
  if (t - (lastTg.get(key) || 0) < (missed ? 60000 : 45000)) return true;   // один звонок — одно сообщение
  lastTg.set(key, t);
  const name = String(who || 'Дед').slice(0, 40);
  const r = missed ? await tgSend(`Пропущенный звонок: ${name} звонил и не дождался ответа.`, 'Перезвонить')
                   : await tgSend(`📞 ${name} звонит! Откройте страницу и нажмите «Ответить».`, 'Ответить');
  return r.ok;
}
function watch(m) {
  if (!same(m.token || '', TOKEN)) return { code: 401, body: { ok: false, why: 'token' } };
  if (!/^[0-9a-f]{32}$/.test(m.id || '')) return { code: 400, body: { ok: false, why: 'format' } };
  if (!watched[m.id] && Object.keys(watched).length >= 50) return { code: 429, body: { ok: false, why: 'full' } };
  if (!watched[m.id]) { watched[m.id] = Date.now(); saveWatched(); log('комната отмечена для Telegram'); }
  return { code: 200, body: { ok: true, tg: tgReady() } };
}

const lastRing = new Map(); let ringWindow = { at: 0, n: 0 };
async function ring(id, who, missed) {
  const tg = await tgRing(id, who, missed);
  if (missed) return { ok: tg, tg };
  const list = devices[id] || [];
  if (!list.length) return { ok: tg, tg, why: 'no-device' };
  if (!apnsReady()) return { ok: tg, tg, why: 'no-apns' };
  const now = Date.now();
  if (now - (lastRing.get(id) || 0) < 3000) return { ok: true, tg, sent: 0, why: 'recent' };
  if (now - ringWindow.at > 60000) ringWindow = { at: now, n: 0 };
  if (++ringWindow.n > 30) return { ok: tg, tg, why: 'busy' };
  lastRing.set(id, now);
  let sent = 0;
  for (const dev of [...list]) {
    const r = await apnsPush(dev, { aps: {}, who: String(who || 'Дед').slice(0, 40), ts: now });
    if (r.status === 200) sent++;
    else {
      log(`APNs отказал: ${r.status} ${r.reason}`);
      if (r.status === 410 || r.reason === 'BadDeviceToken' || r.reason === 'Unregistered') { devices[id] = (devices[id] || []).filter(x => x.voip !== dev.voip); saveDevices(); }
    }
  }
  log(`вызов: разбужено устройств ${sent} из ${list.length}`);
  return { ok: sent > 0 || tg, tg, sent };
}
function register(m) {
  if (!same(m.token || '', TOKEN)) return { code: 401, body: { ok: false, why: 'token' } };
  if (!/^[0-9a-f]{32}$/.test(m.id || '') || !/^[0-9a-f]{64,200}$/.test(m.voip || '')) return { code: 400, body: { ok: false, why: 'format' } };
  if (!devices[m.id] && Object.keys(devices).length >= 200) return { code: 429, body: { ok: false, why: 'full' } };
  const env = m.env === 'dev' ? 'dev' : 'prod';
  // Один телефон звонит только для одной комнаты: из прежних комнат его убираем.
  for (const k of Object.keys(devices)) if (k !== m.id) { devices[k] = devices[k].filter(x => x.voip !== m.voip); if (!devices[k].length) delete devices[k]; }
  const list = (devices[m.id] || []).filter(x => x.voip !== m.voip);
  list.push({ voip: m.voip, env, at: Date.now() });
  devices[m.id] = list.slice(-5);
  saveDevices();
  log(`устройство зарегистрировано (${env}), всего для комнаты: ${devices[m.id].length}`);
  return { code: 200, body: { ok: true, apns: apnsReady() } };
}
function readJson(req) {
  return new Promise(resolve => {
    let n = 0; const parts = [];
    req.on('data', d => { n += d.length; if (n > 4096) { resolve(null); req.destroy(); } else parts.push(d); });
    req.on('end', () => { try { resolve(JSON.parse(Buffer.concat(parts).toString())); } catch { resolve(null); } });
    req.on('error', () => resolve(null));
  });
}

const handler = (req, res) => route(req, res).catch(e => {
  log('ошибка запроса:', e && e.message);
  try { if (!res.headersSent) res.writeHead(500); res.end(); } catch {}
});
const route = async (req, res) => {
  const url = (req.url || '').split('?')[0];
  if (url === '/health') { res.writeHead(200, { 'Content-Type': 'text/plain' }); return res.end('ok'); }
  const origin = req.headers.origin || '';
  const cors = ORIGINS.includes(origin) ? { 'Access-Control-Allow-Origin': origin, 'Vary': 'Origin', 'Access-Control-Allow-Methods': 'POST, OPTIONS', 'Access-Control-Allow-Headers': 'Content-Type', 'Access-Control-Max-Age': '600' } : null;
  const reply = (code, body) => { res.writeHead(code, { 'Content-Type': 'application/json', 'Cache-Control': 'no-store', ...(cors || {}) }); res.end(JSON.stringify(body)); };
  if (url.startsWith('/call/')) {
    if (!cors) return reply(403, { ok: false, why: 'origin' });
    if (req.method === 'OPTIONS') { res.writeHead(204, cors); return res.end(); }
    if (req.method !== 'POST') return reply(405, { ok: false });
    const m = await readJson(req);
    if (!m) return reply(400, { ok: false, why: 'body' });
    if (url === '/call/register') { const r = register(m); return reply(r.code, r.body); }
    if (url === '/call/ring') {
      if (!/^[0-9a-f]{32}$/.test(m.id || '')) return reply(400, { ok: false, why: 'format' });
      return reply(200, await ring(m.id, m.who, !!m.missed));
    }
    if (url === '/call/watch') {
      const r = watch(m);
      if (r.code === 200 && m.test && tgReady()) { const t = await tgSend('Проверка: сюда будут приходить сообщения, когда звонит дед.', 'Открыть страницу'); r.body.sent = t.ok; r.body.err = t.err; }
      return reply(r.code, r.body);
    }
  }
  res.writeHead(404); res.end();
};
const server = process.env.TLS_CERT
  ? https.createServer({ cert: fs.readFileSync(process.env.TLS_CERT), key: fs.readFileSync(process.env.TLS_KEY) }, handler)
  : http.createServer(handler);

let active = 0;
// Причина закрытия уходит в браузер и ограничена 123 байтами: только короткие латинские коды.
const closeReason = code => ({ 4001: 'auth', 4003: 'busy', 4008: 'too long', 4009: 'no audio', 1011: 'upstream', 1000: 'bye' })[code] || '';
const wss = new WebSocketServer({
  server, path: '/stt', maxPayload: 256 * 1024,
  verifyClient: info => ORIGINS.includes(info.origin || ''),
});

// Раз в 20 секунд проверяем, жив ли браузер: «зависшие» соединения не занимают места.
setInterval(() => { for (const c of wss.clients) { if (c.alive === false) { c.terminate(); continue; } c.alive = false; try { c.ping(); } catch {} } }, 20000);

wss.on('connection', client => {
  client.alive = true;
  client.on('pong', () => { client.alive = true; });
  let up = null, authed = false, ready = false, pending = [], sinceCommit = 0, closed = false, lastAudio = Date.now(), minutes = 0;
  const say = o => { if (client.readyState === WebSocket.OPEN) client.send(JSON.stringify(o)); };
  const end = (code, why) => {
    if (closed) return; closed = true;
    clearTimeout(authT); clearTimeout(maxT); clearInterval(idleT);
    if (authed) { active--; log(`сессия закрыта: ${why}, звука ${(minutes / 60).toFixed(1)} мин, активных ${active}`); }
    try { up && up.close(); } catch {}
    try { client.close(code, closeReason(code)); } catch { try { client.terminate(); } catch {} }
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
    up.on('close', (c, r) => { log(`OpenAI закрыл соединение: ${c} ${String(r || '').slice(0, 120)}`); end(1011, 'upstream'); });
    up.on('unexpected-response', (req, res) => {
      const msg = res.statusCode === 401 ? 'неверный ключ OpenAI на сервере' : res.statusCode === 429 ? 'закончился баланс или лимит OpenAI' : 'OpenAI ответил ' + res.statusCode;
      log('ошибка подключения к OpenAI:', msg);
      say({ t: 'error', msg });
      try { req.destroy(); } catch {}
      end(1011, 'upstream');
    });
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
      if (ready && up.readyState === WebSocket.OPEN) {
        up.send(JSON.stringify({ type: 'input_audio_buffer.append', audio: data.toString('base64') }));
        // Страховка: больше 20 секунд без закрытия фразы — закрываем сами, чтобы текст не копился.
        if (sinceCommit >= RATE * 2 * 20) { sinceCommit = 0; up.send(JSON.stringify({ type: 'input_audio_buffer.commit' })); }
      }
      else if (pending.length < 50) pending.push(Buffer.from(data));
      return;
    }
    let m; try { m = JSON.parse(data.toString()); } catch { return; }
    if (m.type === 'commit' && ready && up.readyState === WebSocket.OPEN && sinceCommit >= MIN_COMMIT_BYTES) { sinceCommit = 0; up.send(JSON.stringify({ type: 'input_audio_buffer.commit' })); }
  });
  client.on('close', () => end(1000, 'клиент ушёл'));
  client.on('error', () => end(1011, 'ошибка клиента'));
});

server.listen(PORT, process.env.BIND || '0.0.0.0', () => log(`слушаю порт ${PORT}, ${process.env.TLS_CERT ? 'TLS' : 'без TLS (только для локальной проверки)'}, модель ${MODEL}, источники: ${ORIGINS.join(', ')}, вызовы на iPhone: ${apnsReady() ? 'ключ Apple найден' : 'ключ Apple не настроен'}, Telegram: ${tgReady() ? 'настроен' : 'не настроен'}`));
