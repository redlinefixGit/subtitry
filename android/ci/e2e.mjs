// Сквозная проверка приложения деда в эмуляторе Android.
// Внук — страница say.html в Chrome на той же машине (поддельные камера и микрофон Chrome),
// дед — настоящее приложение в эмуляторе; его страницу читаем и нажимаем через отладку WebView.
// Снимки экрана эмулятора складываются в out/.
import puppeteer from 'puppeteer-core';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';

const ROOM = process.env.ROOM;
const TURN_HOST = process.env.TURN_HOST;
const OUT = process.env.OUT || 'out';
fs.mkdirSync(OUT, { recursive: true });

const results = [];
const adb = (...a) => execFileSync('adb', a, { encoding: 'utf8' }).trim();
const sleep = ms => new Promise(r => setTimeout(r, ms));
function shot(name) {
  const png = execFileSync('adb', ['exec-out', 'screencap', '-p'], { maxBuffer: 64 << 20 });
  fs.writeFileSync(`${OUT}/${name}.png`, png);
}
async function step(name, fn) {
  const t0 = Date.now();
  try { await fn(); results.push({ name, ok: true, ms: Date.now() - t0 }); console.log(`OK   ${name}`); }
  catch (e) { results.push({ name, ok: false, ms: Date.now() - t0, error: String(e && e.message || e) }); console.log(`FAIL ${name}: ${e && e.message}`); }
}
async function until(what, fn, ms = 20000) {
  const t0 = Date.now(); let last;
  while (Date.now() - t0 < ms) { try { last = await fn(); if (last) return last; } catch (e) { last = e.message; } await sleep(300); }
  throw new Error(`не дождались: ${what} (последнее: ${JSON.stringify(last)})`);
}
const text = (page, sel) => page.$eval(sel, e => e.textContent.trim()).catch(() => '');
const visible = (page, sel) => page.$eval(sel, e => !!e && !e.closest('.hide') && e.getClientRects().length > 0).catch(() => false);

// ---------- внук ----------
const chrome = await puppeteer.launch({
  executablePath: process.env.CHROME || '/usr/bin/google-chrome',
  headless: true,
  args: ['--no-sandbox', '--use-fake-ui-for-media-stream', '--use-fake-device-for-media-stream', '--autoplay-policy=no-user-gesture-required', '--window-size=420,860'],
});
const vnuk = await chrome.newPage();
await vnuk.setViewport({ width: 400, height: 820, deviceScaleFactor: 2 });
vnuk.on('console', m => { if (m.type() === 'error') console.log('[внук]', m.text()); });
await vnuk.evaluateOnNewDocument((room, host) => {
  if (localStorage.getItem('subs.ci')) return;
  localStorage.setItem('subs.ci', '1');
  localStorage.setItem('subs.myRoom', JSON.stringify(room));
  localStorage.setItem('subs.name', JSON.stringify('Вова'));
  localStorage.setItem('subs.turn', JSON.stringify({ host, user: 'test', pass: 'test' }));
}, ROOM, TURN_HOST);
await vnuk.goto('http://localhost:8791/say.html');

// ---------- дед ----------
// Страница в WebView: подключаемся напрямую по протоколу отладки (список целей — /json).
class Ded {
  static async connect() {
    const pid = adb('shell', 'pidof', 'pro.redlinefix.subtitry');
    adb('forward', '--remove-all');
    adb('forward', 'tcp:9333', `localabstract:webview_devtools_remote_${pid}`);
    const t = await until('страница деда', async () => {
      const j = await (await fetch('http://127.0.0.1:9333/json')).json();
      return j.find(x => x.type === 'page' && x.url.includes('localhost:8791')) || (console.log('цели WebView:', j.map(x => x.type + ' ' + x.url).join(' | ')), null);
    }, 30000);
    const d = new Ded(); await d.open(t.webSocketDebuggerUrl); return d;
  }
  open(url) {
    this.n = 0; this.wait = new Map();
    return new Promise((res, rej) => {
      this.ws = new WebSocket(url);
      this.ws.onopen = () => res();
      this.ws.onerror = e => rej(new Error('ws'));
      this.ws.onmessage = e => { const m = JSON.parse(e.data); const w = this.wait.get(m.id); if (w) { this.wait.delete(m.id); w(m); } };
    });
  }
  call(method, params) { const id = ++this.n; this.ws.send(JSON.stringify({ id, method, params })); return new Promise(r => this.wait.set(id, r)); }
  async eval(expr) {
    const r = await this.call('Runtime.evaluate', { expression: expr, returnByValue: true, awaitPromise: true, userGesture: true });
    if (r.result && r.result.exceptionDetails) throw new Error(r.result.exceptionDetails.text);
    return r.result && r.result.result ? r.result.result.value : undefined;
  }
  text(sel) { return this.eval(`(document.querySelector(${JSON.stringify(sel)})||{textContent:''}).textContent.trim()`); }
  visible(sel) { return this.eval(`(e => !!e && !e.closest('.hide') && e.getClientRects().length > 0)(document.querySelector(${JSON.stringify(sel)}))`); }
  click(sel) { return this.eval(`document.querySelector(${JSON.stringify(sel)}).click()`); }
  close() { try { this.ws.close(); } catch {} }
}
let ded = await Ded.connect();
const dtext = sel => ded.text(sel), dvis = sel => ded.visible(sel);

await step('Экран деда открылся в его комнате', async () => {
  await until('лента деда', async () => (await ded.eval("!!document.querySelector('#feed')")) && (await dvis('#rfoot')));
  shot('02-ded-main');
});

await step('Оба видят друг друга на связи', async () => {
  await until('статус внука «Дед на связи»', async () => (await text(vnuk, '#stx')).includes('Дед на связи'), 40000);
  await until('статус деда «на связи»', async () => /на связи/i.test(await dtext('#stx')), 40000);
});

await step('Субтитры: текст внука появляется у деда', async () => {
  for (const t of ['Дед, привет! Это проверка связи.', 'Как ты себя чувствуешь сегодня?']) {
    await vnuk.type('#typed', t); await vnuk.click('#bSend'); await sleep(400);
  }
  await until('текст у деда', async () => (await dtext('#feed')).includes('Как ты себя чувствуешь сегодня?'), 15000);
  shot('03-ded-subtitles');
});

await step('Шрифт у деда меняется с телефона внука', async () => {
  const before = await ded.eval("getComputedStyle(document.documentElement).getPropertyValue('--fs')");
  await vnuk.click('#bGear'); await sleep(300); await vnuk.click('#rPlus'); await vnuk.click('#rPlus'); await vnuk.click('#bClose');
  await until('шрифт изменился', async () => (await ded.eval("getComputedStyle(document.documentElement).getPropertyValue('--fs')")) !== before, 10000);
});

await step('Внук звонит, дед видит входящий', async () => {
  await vnuk.click('#bCall');
  await until('экран входящего у деда', async () => dvis('#bAns'), 20000);
  shot('04-ded-incoming');
});

await step('Дед отвечает, видео идёт в обе стороны', async () => {
  await ded.click('#bAns');
  await until('разговор у деда', async () => (await dtext('#stx')).includes('Идёт разговор'), 40000);
  await until('разговор у внука', async () => (await text(vnuk, '#stx')).includes('Идёт разговор'), 20000);
  await until('видео внука у деда', async () => ded.eval("(v => v.videoWidth > 0 && !v.paused)(document.querySelector('#rv'))"), 20000);
  await until('видео деда у внука', async () => vnuk.$eval('#rv', v => v.videoWidth > 0), 20000);
  await sleep(1500);
  shot('05-ded-call');
});

await step('Субтитры во время звонка', async () => {
  await vnuk.type('#typed', 'Видишь меня? Я тебя вижу хорошо.'); await vnuk.click('#bSend');
  await until('текст в звонке', async () => (await dtext('#feed')).includes('Я тебя вижу хорошо'), 15000);
  await sleep(800);
  shot('06-ded-call-subtitles');
  const route = await text(vnuk, '#stx');
  console.log('маршрут звонка у внука:', route);
});

await step('Внук завершает, у деда звонок закрывается', async () => {
  await vnuk.click('#bCall');
  await until('дед вернулся к ленте', async () => !(await dtext('#stx')).includes('Идёт разговор') && (await dtext('#bBack')).includes('Позвонить внуку'), 15000);
  await until('камера деда выключена', async () => ded.eval("!document.querySelector('#lv').srcObject"), 5000);
});

await step('Дед звонит внуку, внук отвечает, дед подключается сам', async () => {
  await sleep(1500);
  await ded.click('#bBack');
  await until('у деда «Звоню внуку»', async () => (await dtext('#stx')).includes('Звоню внуку'), 10000);
  shot('07-ded-calling');
  await until('у внука «Звонит дед»', async () => visible(vnuk, '#bAns'), 15000);
  await vnuk.screenshot({ path: `${OUT}/vnuk-incoming.png` });
  await vnuk.click('#bAns');
  await until('разговор у деда', async () => (await dtext('#stx')).includes('Идёт разговор'), 40000);
  await sleep(1500);
  shot('08-ded-call-from-ded');
});

await step('Дед завершает звонок своей кнопкой', async () => {
  await ded.click('#bBack');
  await until('внук увидел завершение', async () => !(await text(vnuk, '#stx')).includes('Идёт разговор'), 15000);
});

await step('Дед отменяет свой звонок до ответа', async () => {
  await sleep(1500);
  await ded.click('#bBack');
  await until('у внука «Звонит дед»', async () => visible(vnuk, '#bAns'), 15000);
  await ded.click('#bBack');
  await until('у внука входящий исчез', async () => !(await visible(vnuk, '#bAns')), 15000);
});

await step('Пропал интернет у деда и вернулся', async () => {
  adb('shell', 'cmd', 'connectivity', 'airplane-mode', 'enable');
  await until('дед видит «Нет связи»', async () => /нет связи/i.test(await dtext('#stx')), 60000);
  shot('09-ded-offline');
  adb('shell', 'cmd', 'connectivity', 'airplane-mode', 'disable');
  await until('дед снова на связи', async () => /на связи/i.test(await dtext('#stx')), 90000);
  await vnuk.type('#typed', 'Связь вернулась.'); await vnuk.click('#bSend');
  await until('текст после восстановления', async () => (await dtext('#feed')).includes('Связь вернулась'), 20000);
});

await step('Перезапуск приложения: комната сохраняется', async () => {
  ded.close();
  adb('shell', 'am', 'force-stop', 'pro.redlinefix.subtitry');
  await sleep(1000);
  adb('shell', 'monkey', '-p', 'pro.redlinefix.subtitry', '-c', 'android.intent.category.LAUNCHER', '1');
  await sleep(3000);
  ded = await Ded.connect();
  await until('снова на связи после перезапуска', async () => /на связи/i.test(await dtext('#stx')), 40000);
  await until('история пришла после перезапуска', async () => (await dtext('#feed')).includes('Связь вернулась'), 20000);
  shot('10-ded-after-restart');
});

await vnuk.screenshot({ path: `${OUT}/vnuk-final.png` });
fs.writeFileSync(`${OUT}/results.json`, JSON.stringify(results, null, 2));
ded.close();
await chrome.close();
const failed = results.filter(r => !r.ok);
console.log(`\nИтог: ${results.length - failed.length} из ${results.length} шагов прошли`);
process.exit(failed.length ? 1 : 0);
