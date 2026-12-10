/* مكان — service worker
   نسخة واحدة بتحل محل القديمة، وكاش قديم بيتشال عند التحديث. */
const VERSION = 'makan-47';
const CORE = `core-${VERSION}`;
const RUNTIME = `rt-${VERSION}`;

/* App root from the worker's own scope: '/' on the custom domain,
   '/makan/' on the project site — so the same file works in both contexts. */
const BASE = self.registration.scope;
const abs = (p) => new URL(p, BASE).href;
const CORE_FILES = [
    BASE,
    abs('index.html'),
    abs('offline.html'),
    abs('manifest.webmanifest'),
    abs('icons/icon-192.png'),
    abs('icons/icon-512.png'),
];

self.addEventListener('install', (event) => {
    event.waitUntil((async () => {
        const cache = await caches.open(CORE);
        await Promise.all(CORE_FILES.map((u) => cache.add(new Request(u, { cache: 'reload' })).catch(() => null)));
    })());
});

self.addEventListener('activate', (event) => {
    event.waitUntil((async () => {
        const keys = await caches.keys();
        await Promise.all(keys.filter((k) => k !== CORE && k !== RUNTIME).map((k) => caches.delete(k)));
        await self.clients.claim();
    })());
});

self.addEventListener('message', (event) => {
    if (event.data && event.data.type === 'SKIP_WAITING') self.skipWaiting();
});

const isAsset = (url) => /\.(js|css|woff2?|ttf|otf|png|jpe?g|svg|webp|ico)$/i.test(url.pathname);

self.addEventListener('fetch', (event) => {
    const req = event.request;
    if (req.method !== 'GET') return;
    const url = new URL(req.url);
    if (url.origin !== self.location.origin) return;

    // صفحات: من الشبكة الأول، ولو مفيش نت نرجع نسخة محفوظة ثم صفحة عدم الاتصال
    if (req.mode === 'navigate') {
        event.respondWith((async () => {
            try {
                const fresh = await fetch(req);
                const cache = await caches.open(CORE);
                cache.put(abs('index.html'), fresh.clone()).catch(() => null);
                return fresh;
            } catch (e) {
                const cache = await caches.open(CORE);
                return (await cache.match(abs('index.html'))) || (await cache.match(abs('offline.html'))) || Response.error();
            }
        })());
        return;
    }

    // ملفات البناء: أسماؤها ثابتة في هذا النشر (تُعدَّل في مكانها)، فلا يجوز
    // الاعتماد على الكاش أولًا — الشبكة أولًا، والكاش احتياطي عند انقطاع النت فقط.
    if (isAsset(url)) {
        event.respondWith((async () => {
            const cache = await caches.open(RUNTIME);
            try {
                const fresh = await fetch(req);
                if (fresh && fresh.ok) cache.put(req, fresh.clone()).catch(() => null);
                return fresh;
            } catch (e) {
                return (await cache.match(req)) || Response.error();
            }
        })());
    }
});
