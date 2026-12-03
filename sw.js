const cacheName = 'tta-supabase-shell-v12';
const files = ['index.html', 'config.js', 'privacy.html', 'manifest.webmanifest', 'assets/icon-192.png', 'assets/icon-512.png', 'assets/hero.jpg'];
const shell = new URL('index.html', self.registration.scope);
const liftReview = new URL('iron-honesty/', self.registration.scope);
self.addEventListener('install', event => {
  event.waitUntil(caches.open(cacheName).then(cache => cache.addAll(files.map(path => new URL(path, self.registration.scope)))));
});
self.addEventListener('activate', event => {
  event.waitUntil(caches.keys().then(names => Promise.all(names.filter(name => name.startsWith('tta-supabase-shell-') && name !== cacheName).map(name => caches.delete(name)))).then(() => self.clients.claim()));
});
self.addEventListener('fetch', event => {
  const requested = new URL(event.request.url);
  if (event.request.method !== 'GET' || requested.origin !== self.location.origin || !requested.href.startsWith(self.registration.scope) ||
      requested.pathname === liftReview.pathname.slice(0, -1) || requested.pathname.startsWith(liftReview.pathname)) return;
  event.respondWith(fetch(event.request).catch(async () => {
    const cache = await caches.open(cacheName);
    return await cache.match(event.request) ?? (event.request.mode === 'navigate' ? await cache.match(shell) : Response.error());
  }));
});
