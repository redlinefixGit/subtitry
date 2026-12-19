// Кэш оболочки приложения: открывается даже при плохой связи, обновляется из сети.
// Сеть в приоритете, но если она «висит» дольше 4 секунд, отдаём сохранённую копию.
const C = 'subs-v12';
const FILES = ['./', 'index.html', 'say.html', 'config.js', 'manifest.webmanifest', 'icon-192.png', 'icon-512.png'];
self.addEventListener('install', e => { e.waitUntil(caches.open(C).then(c => c.addAll(FILES)).then(() => self.skipWaiting())); });
self.addEventListener('activate', e => { e.waitUntil(caches.keys().then(k => Promise.all(k.filter(x => x !== C).map(x => caches.delete(x)))).then(() => self.clients.claim())); });
self.addEventListener('fetch', e => {
  if (e.request.method !== 'GET' || new URL(e.request.url).origin !== location.origin) return;
  const net = fetch(e.request).then(r => {
    if (r.ok) { const cp = r.clone(); caches.open(C).then(c => c.put(e.request, cp)); }
    return r;
  });
  const cached = () => caches.match(e.request, {ignoreSearch: true});
  const slow = new Promise(res => setTimeout(res, 4000)).then(cached);
  e.respondWith(
    Promise.race([net.catch(cached), slow.then(r => r || net)])
      .then(r => r || net)
      .catch(() => cached().then(r => r || Response.error()))
  );
});
