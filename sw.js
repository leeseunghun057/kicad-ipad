// Offline copy of the app.
//  - the app shell (page, manifest, icons) is cached when this version installs, fetched past the HTTP cache;
//  - the library index (libindex.json, 7.5 MB) has a cache of its own named after its content, so an app update that
//    does not change it does not download it again; it is stored when this version installs (in the background of the
//    install, never in the way of the page) and on its first use;
//  - a new version (new cache name) deletes the old caches when it takes over.
// Same-origin files are served from the cache and refreshed in the background.
var CACHE = 'kicad-app-54e9655d7c82', LIBCACHE = 'kicad-lib-2b1e3622e642', LIBINDEX = 'libindex.json';
var SHELL = ['./', './index.html', './manifest.webmanifest', './icons/icon-180.png', './icons/icon-192.png', './icons/icon-512.png', './deflib.json'];
function fresh(u) { return fetch(new Request(u, { cache: 'reload' })).then(function (r) { if (!r.ok) throw new Error(u + ' ' + r.status); return r; }); }
self.addEventListener('install', function (e) {
  e.waitUntil(caches.open(CACHE).then(function (c) {
    return Promise.all(SHELL.map(function (u) { return fresh(u).then(function (r) { return c.put(u, r); }); }));
  }).then(function () {
    // the library index: kept if this content is already cached, otherwise fetched; a failure does not stop the install
    return caches.open(LIBCACHE).then(function (c) {
      return c.match('./' + LIBINDEX).then(function (hit) { return hit || fresh('./' + LIBINDEX).then(function (r) { return c.put('./' + LIBINDEX, r); }); });
    }).catch(function () { /* stored on first use instead */ });
  }).then(function () { return self.skipWaiting(); }));
});
self.addEventListener('activate', function (e) {
  e.waitUntil(caches.keys().then(function (ks) {
    return Promise.all(ks.filter(function (k) { return (k.indexOf('kicad-app-') === 0 && k !== CACHE) || (k.indexOf('kicad-lib-') === 0 && k !== LIBCACHE); }).map(function (k) { return caches.delete(k); }));
  }).then(function () { return self.clients.claim(); }));
});
self.addEventListener('fetch', function (e) {
  var r = e.request; if (r.method !== 'GET') return;
  var u = new URL(r.url);
  var fonts = /fonts\.(googleapis|gstatic)\.com$/.test(u.hostname);
  if (u.origin !== location.origin && !fonts) return;   // library downloads are cached by the app itself (IndexedDB)
  if (u.origin === location.origin && /\/sw\.js$/.test(u.pathname)) return;
  if (u.origin === location.origin && u.pathname.slice(-LIBINDEX.length) === LIBINDEX) {
    // content-named cache: a hit is always current
    e.respondWith(caches.open(LIBCACHE).then(function (c) {
      return c.match('./' + LIBINDEX).then(function (hit) { return hit || fetch(r).then(function (res) { if (res && res.ok) c.put('./' + LIBINDEX, res.clone()); return res; }); });
    }));
    return;
  }
  // only the app's own page is served from the cache on navigation; any other page of the site (a test page) goes
  // straight to the network and is never stored under the app's page
  var scope = new URL(self.registration.scope).pathname;
  if (r.mode === 'navigate' && u.origin === location.origin && u.pathname !== scope && u.pathname !== scope + 'index.html') return;
  e.respondWith(caches.open(CACHE).then(function (c) {
    var key = r.mode === 'navigate' ? './index.html' : r;
    return c.match(key, { ignoreSearch: !fonts }).then(function (hit) {
      var net = fetch(r).then(function (res) { if (res && (res.ok || res.type === 'opaque') && !res.redirected) c.put(key, res.clone()); return res; }).catch(function () { return hit || Response.error(); });
      if (hit) { e.waitUntil(net.catch(function () { /* offline */ })); return hit; }
      return net;
    });
  }));
});
