/* Network first, cached copy when offline. Only files of this site are cached, never server data. */
const CACHE = 'tpc2do-v1';
const CORE = ['./', 'index.html', 'vendor/supabase.js', 'manifest.webmanifest', 'icons/icon-192.png', 'icons/icon-512.png'];
const OPTIONAL = ['config.js', 'introsound.mp3'];
self.addEventListener('install', e => e.waitUntil(caches.open(CACHE).then(async c => {
  await c.addAll(CORE);
  await Promise.all(OPTIONAL.map(u => c.add(u).catch(() => {})));
  await self.skipWaiting();
})));
self.addEventListener('activate', e => e.waitUntil(caches.keys()
  .then(k => Promise.all(k.filter(x => x.startsWith('tpc2do-') && x !== CACHE).map(x => caches.delete(x))))
  .then(() => self.clients.claim())));
self.addEventListener('fetch', e => {
  const r = e.request, u = new URL(r.url), base = new URL(self.registration.scope);
  if (r.method !== 'GET' || u.origin !== base.origin || !u.pathname.startsWith(base.pathname)) return;
  const rel = u.pathname.slice(base.pathname.length);
  if (!(rel === '' || CORE.includes(rel) || OPTIONAL.includes(rel))) return;   // e.g. API paths on a self-hosted server
  if (r.headers.has('range')) return;
  e.respondWith(fetch(r).then(res => {
    if (res.status === 200) { const copy = res.clone(); caches.open(CACHE).then(c => c.put(u.origin + u.pathname, copy)); }
    return res;
  }).catch(() => caches.match(u.origin + u.pathname).then(m => m || caches.match(new URL('index.html', base).href))));
});
