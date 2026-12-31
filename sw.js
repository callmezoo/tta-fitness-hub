const cacheName = 'tta-supabase-shell-v31';
const files = ['index.html', 'program-bot-engine.mjs', 'shot-tracker-ui.mjs', 'shot-live-engine.mjs', 'config.js', 'privacy.html', 'manifest.webmanifest', 'assets/icon-192.png', 'assets/icon-512.png', 'assets/hero.jpg'];
const shell = new URL('index.html', self.registration.scope);
const liftReview = new URL('iron-honesty/', self.registration.scope);
const handlesLab = new URL('handles-lab/', self.registration.scope);

self.addEventListener('install', event => {
  event.waitUntil(
    caches.open(cacheName)
      .then(cache => cache.addAll(files.map(path => new URL(path, self.registration.scope))))
      .then(() => self.skipWaiting())
  );
});

self.addEventListener('activate', event => {
  event.waitUntil(
    caches.keys()
      .then(names => Promise.all(names.filter(name => name.startsWith('tta-supabase-shell-') && name !== cacheName).map(name => caches.delete(name))))
      .then(() => self.clients.claim())
  );
});

self.addEventListener('fetch', event => {
  const requested = new URL(event.request.url);
  if (event.request.method !== 'GET' || requested.origin !== self.location.origin || !requested.href.startsWith(self.registration.scope) ||
      requested.pathname === liftReview.pathname.slice(0, -1) || requested.pathname.startsWith(liftReview.pathname) ||
      requested.pathname === handlesLab.pathname.slice(0, -1) || requested.pathname.startsWith(handlesLab.pathname)) return;
  event.respondWith(fetch(event.request).catch(async () => {
    const cache = await caches.open(cacheName);
    return await cache.match(event.request) ?? (event.request.mode === 'navigate' ? await cache.match(shell) : Response.error());
  }));
});

self.addEventListener('push', event => {
  let data = {};
  try {
    data = event.data ? event.data.json() : {};
  } catch {
    data = { body: event.data ? event.data.text() : '' };
  }
  const title = data.title || 'TTA Fitness Hub';
  const body = data.body || 'You have a new update in TTA Fitness Hub.';
  const actionHash = typeof data.actionHash === 'string' && data.actionHash.startsWith('#') ? data.actionHash : '#dashboard';
  const icon = new URL('assets/icon-192.png', self.registration.scope).href;
  event.waitUntil(
    self.registration.showNotification(title, {
      body,
      icon,
      badge: icon,
      tag: data.tag || 'tta-hub-notification',
      renotify: true,
      data: { actionHash, id: data.id || null, category: data.category || 'reminders' }
    })
  );
});

self.addEventListener('notificationclick', event => {
  event.notification.close();
  const actionHash = event.notification?.data?.actionHash || '#dashboard';
  const targetUrl = new URL(actionHash, self.registration.scope).href;
  event.waitUntil(
    self.clients.matchAll({ type: 'window', includeUncontrolled: true }).then(clientList => {
      for (const client of clientList) {
        if (client.url.startsWith(self.registration.scope) && 'focus' in client) {
          client.postMessage({ type: 'tta-open-hash', hash: actionHash, notificationId: event.notification?.data?.id || null });
          return client.focus();
        }
      }
      return self.clients.openWindow(targetUrl);
    })
  );
});
