/* 7PM BBQ PWA service worker — offline shell only.
   Live data (Supabase REST/Realtime/Storage, any cross-origin or non-GET)
   is NEVER cached: orders/menu always come from the network. */
'use strict';
const CACHE = '7pm-bbq-shell-v1';
const SHELL = [
  './', './index.html', './config.js', './qrcode.min.js',
  './manifest-customer.webmanifest', './manifest-merchant.webmanifest',
  './manifest-kitchen.webmanifest',
  './icons/customer-192.png', './icons/customer-512.png',
  './icons/merchant-192.png', './icons/merchant-512.png',
  './icons/kitchen-192.png', './icons/kitchen-512.png'
];
self.addEventListener('install', e => {
  e.waitUntil(caches.open(CACHE)
    .then(c => Promise.allSettled(SHELL.map(u => c.add(u))))
    .then(() => self.skipWaiting()));
});
self.addEventListener('activate', e => {
  e.waitUntil(caches.keys()
    .then(ks => Promise.all(ks.filter(k => k !== CACHE).map(k => caches.delete(k))))
    .then(() => self.clients.claim()));
});
self.addEventListener('fetch', e => {
  const req = e.request;
  if (req.method !== 'GET') return;                       // orders etc: network only
  const url = new URL(req.url);
  if (url.origin !== self.location.origin) return;        // Supabase API/realtime/images: network only
  if (url.pathname.includes('/rest/') || url.pathname.includes('/auth/')) return;
  if (req.mode === 'navigate') {                          // page: network-first, offline shell fallback
    e.respondWith(fetch(req).then(r => {
      const copy = r.clone();
      caches.open(CACHE).then(c => c.put('./index.html', copy));
      return r;
    }).catch(() => caches.match('./index.html', { ignoreSearch: true })));
    return;
  }
  /* same-origin static (icons/manifests/js): stale-while-revalidate,
     config.js network-first so connection changes apply immediately */
  if (url.pathname.endsWith('/config.js')) {
    e.respondWith(fetch(req).then(r => {
      const copy = r.clone();
      caches.open(CACHE).then(c => c.put(req, copy));
      return r;
    }).catch(() => caches.match(req, { ignoreSearch: true })));
    return;
  }
  e.respondWith(caches.match(req, { ignoreSearch: true }).then(hit => {
    const net = fetch(req).then(r => {
      if (r.ok) { const copy = r.clone(); caches.open(CACHE).then(c => c.put(req, copy)); }
      return r;
    }).catch(() => hit);
    return hit || net;
  }));
});
