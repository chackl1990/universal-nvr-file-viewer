'use strict';
importScripts('/nacl-fast.min.js', '/channel.js');
self.addEventListener('install', event => event.waitUntil(self.skipWaiting()));
self.addEventListener('activate', event => event.waitUntil(self.clients.claim()));
// Only a virtual, same-origin URL is exposed to the native video element.
// Never put a video or decrypted response in Cache Storage.
self.addEventListener('fetch', event => {
  const url = new URL(event.request.url);
  const match = /^\/media\/(play|download|convert)\/([a-f0-9]{24})\/([a-f0-9]{64})$/.exec(url.pathname);
  if (url.origin !== location.origin || !match || event.request.method !== 'GET') return;
  event.respondWith(stream(event.request, ...match.slice(1)).catch(() => new Response(null, {status: 403})));
});

async function stream(request, mode, camera, id) {
  const range = request.headers.get('Range') || '';
  const {result: meta, next, cancel} = await channel('media', {mode, camera, id, range}, request.signal);
  const headers = new Headers({'Content-Type': meta.mime || 'application/octet-stream', 'Cache-Control': 'no-store'});
  if (meta.status === 416) {
    await cancel().catch(() => {});
    headers.set('Content-Range', 'bytes */' + meta.size);
    return new Response(null, {headers, status: 416});
  }
  if (mode !== 'convert') {
    headers.set('Accept-Ranges', 'bytes');
    headers.set('Content-Length', meta.length);
    if (meta.status === 206) headers.set('Content-Range', 'bytes ' + meta.start + '-' + (meta.start + meta.length - 1) + '/' + meta.size);
  }
  if (mode === 'download') headers.set('Content-Disposition', 'attachment; filename="recording.' + meta.ext + '"');
  let received = 0;
  const body = new ReadableStream({
    async pull(controller) {
      try {
        const bytes = await next();
        received += bytes.length;
        if (mode !== 'convert' && (received > meta.length || (!bytes.length && received !== meta.length))) {
          throw Error('Invalid recording length.');
        }
        if (bytes.length) controller.enqueue(bytes);
        else if (received) controller.close();
        else throw Error('Empty recording.');
      } catch (error) {
        await cancel().catch(() => {});
        throw error;
      }
    },
    cancel
  });
  return new Response(body, {headers, status: meta.status});
}
