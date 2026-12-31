// Test origin for the TCP capture. Ports:
//   443  TLS, HTTP/2 or HTTP/1.1 by ALPN
//   444  TLS, HTTP/1.1 only, WebSocket
//   80   plain HTTP/1.1, WebSocket
//   445  as 443, but the server closes a connection idle for 3 s
//   446  as 443, with SETTINGS_HEADER_TABLE_SIZE 65536, and a PING after 3 s
//   447  as 443, with SETTINGS_HEADER_TABLE_SIZE 4096 (the default, spelled out)
// Session secrets go to /out/keys.log.
import fs from 'node:fs';
import http from 'node:http';
import http2 from 'node:http2';
import https from 'node:https';
import crypto from 'node:crypto';
import zlib from 'node:zlib';

const tls = {
  key: fs.readFileSync('/cert/key.pem'),
  cert: fs.readFileSync('/cert/cert.pem'),
};
const big = crypto.createHash('sha512').update('x').digest('hex').repeat(8192); // 1 MiB

const PAGES = {
  '/': ['text/html', `<!doctype html><meta charset=utf-8><title>t</title>
<link rel=icon href="data:,">
<link rel=stylesheet href=/a.css>
<script src=/a.js></script>
<img src=/1.svg><img src=/2.svg><img src=/3.svg><img src=/4.svg>
<img src=/5.svg><img src=/6.svg><img src=/7.svg><img src=/8.svg>
<script>
addEventListener('load', async () => {
  await fetch('/small', {method: 'POST', body: 'x'.repeat(200)});
  await fetch('/post', {method: 'POST', body: 'x'.repeat(100000)});
  await (await fetch('/big')).text();
  document.title = 'done';
});
</script>`],
  '/one': ['text/html', `<!doctype html><meta charset=utf-8><title>one</title><link rel=icon href="data:,">one`],
  '/late': ['text/html', `<!doctype html><meta charset=utf-8><title>late</title><link rel=icon href="data:,">
<script>setTimeout(async () => { await fetch('/small'); document.title = 'done'; }, 13000)</script>`],
  // Past the time Chrome keeps a socket it never used.
  '/late75': ['text/html', `<!doctype html><meta charset=utf-8><title>late75</title><link rel=icon href="data:,">
<script>addEventListener('load', async () => { await fetch('/small?0'); document.title = 'done'; setTimeout(() => fetch('/small?1'), 75000); })</script>`],
  // What each cache mode, and a reload, adds to a request.
  '/cachemode': ['text/html', `<!doctype html><meta charset=utf-8><title>cachemode</title><link rel=icon href="data:,">
<script src="/cm.js"></script>
<script>addEventListener('load', async () => {
  if (sessionStorage.r) { await fetch('/small?reloaded'); document.title = 'done'; return; }
  for (const cache of ['default', 'no-store', 'reload', 'no-cache', 'force-cache']) await fetch('/small?' + cache, {cache});
  const cond = {'if-none-match': '"e"'};
  await fetch('/small?cond-nostore', {cache: 'no-store', headers: cond});
  await fetch('/small?cond-modified', {headers: {'if-modified-since': 'Thu, 01 Jan 2026 00:00:00 GMT'}});
  await fetch('/small?range', {headers: {range: 'bytes=0-1'}});
  await fetch('/small?own', {headers: {...cond, 'cache-control': 'max-age=7', pragma: 'mine'}});
  await fetch('/small?own-nostore', {cache: 'no-store', headers: {'cache-control': 'max-age=7'}});
  await fetch('/small?post', {method: 'POST', cache: 'no-store', body: 'x'});
  const xhr = (q, h) => new Promise((r) => { const x = new XMLHttpRequest(); x.open('GET', '/small?' + q); for (const k in h) x.setRequestHeader(k, h[k]); x.onloadend = r; x.send(); });
  await xhr('xhr', {});
  await xhr('xhr-cond', cond);
  sessionStorage.r = 1;
  location.reload();
})</script>`],
  '/ws': ['text/html', `<!doctype html><meta charset=utf-8><title>ws</title><link rel=icon href="data:,">
<script>
const ws = new WebSocket(location.href.replace(/^http/, 'ws') + 'x');
ws.onopen = () => { ws.send('hello'); ws.send('y'.repeat(300)); };
let n = 0;
ws.onmessage = () => { if (++n == 2) ws.close(1000); };
ws.onclose = () => { document.title = 'done'; };
</script>`],
  '/ws2': ['text/html', `<!doctype html><meta charset=utf-8><title>ws2</title><link rel=icon href="data:,">
<script>
document.cookie = 'a=1'; document.cookie = 'b=2';
const ws = new WebSocket(location.href.replace(/^http/, 'ws') + '?deflate', ['chat', 'superchat']);
ws.onopen = () => { ws.send('hello'); ws.send('y'.repeat(300)); ws.send('hello'); ws.send(''); ws.send(new Uint8Array(200000)); };
let n = 0;
ws.onmessage = () => { if (++n == 5) ws.close(1000); };
ws.onclose = () => { document.title = 'done'; };
</script>`],
  '/ws3': ['text/html', `<!doctype html><meta charset=utf-8><title>ws3</title><link rel=icon href="data:,">
<script>
const ws = new WebSocket(location.href.split('?')[0].replace(/^http/, 'ws') + 'x' + location.search);
let seed = 1;
const next = () => (seed = (Math.imul(seed, 1103515245) + 12345) & 0x7fffffff) >> 16;
const noise = (n) => Uint8Array.from({length: n}, next);
const words = (n) => Array.from({length: n}, () => (next() % 5000).toString(36)).join(' ');
const wait = (ms) => new Promise((r) => setTimeout(r, ms));
ws.onopen = async () => {
  ws.send(noise(300000)); await wait(400);
  ws.send(words(40000)); await wait(400);
  ws.send(noise(70000)); ws.send(noise(20000)); ws.send('z');
};
let n = 0;
ws.onmessage = () => { if (++n == 5) ws.close(1000); };
ws.onclose = async () => { await fetch('/small?closed'); document.title = 'done'; };
</script>`],
  // One of each kind of subresource: what order and priority do they get?
  '/prio': ['text/html', `<!doctype html><meta charset=utf-8><title>prio</title><link rel=icon href="data:,">
<link rel=preload as=image href=/link-preload.svg>
<link rel=preload as=script href=/link-preload.js>
<link rel=stylesheet href=/one.css>
<link rel=stylesheet href=/two.css>
<link rel=stylesheet media=print href=/print.css>
<script src=/head.js></script>
<script src=/head-cors.js crossorigin></script>
<script src=/head-async.js async></script>
<script src=/head-defer.js defer></script>
<script src=/head-module.js type=module></script>
<body>
<img src=/small.svg width=50 height=50><img src=/wide.svg width=500><img src=/1.svg><img src=/2.svg>
<img src=/lazy.svg loading=lazy><img src=/set.svg srcset="/set2.svg 2x"><img src=/3.svg><img src=/4.svg><img src=/5.svg><img src=/6.svg>
<script src=/body.js></script>
<script src=/body-async.js async></script>
<link rel=stylesheet href=/body.css>
<script>
addEventListener('load', () => {
  const add = (tag, attrs, where = document.head) => where.append(Object.assign(document.createElement(tag), attrs));
  add('script', {src: '/dynamic.js'});
  add('script', {src: '/dynamic-sync.js', async: false});
  add('link', {rel: 'stylesheet', href: '/dynamic.css'});
  new Image().src = '/new-image.svg';
  setTimeout(() => { document.title = 'done'; }, 500);
});
</script>`],
  '/prio2': ['text/html', `<!doctype html><meta charset=utf-8><title>prio2</title><link rel=icon href="data:,">
<link rel=modulepreload href=/modulepreload.js>
<link rel=preload as=style href=/link-preload.css>
<link rel=preload as=font href=/link-preload.woff2 crossorigin>
<link rel=preload as=fetch href=/link-preload.json crossorigin>
<link rel=prefetch href=/prefetch.html>
<script>document.write('<script src=/written.js><\\/script>'); new Image().src = '/head-image.svg';</script>
<script src=/hi.js async fetchpriority=high></script>
<script src=/lo.js fetchpriority=low></script>
<script type=module>import '/dep.mjs'; import('/dynamic-dep.mjs');</script>
<style>@import '/import.css'; @font-face { font-family: f; src: url(/font.woff2) } body { font-family: f; background: url(/background.svg) }</style>
<body>text<link rel=stylesheet href=/body.css><script src=/body-early.js></script><img src=/late.svg><img src=/hi.svg fetchpriority=high><iframe src=/frame.html></iframe>
<video src=/video.mp4></video><script src=/after-image.js type=module></script>
<script>
addEventListener('load', () => {
  const x = new XMLHttpRequest(); x.open('GET', '/xhr'); x.send();
  const y = new XMLHttpRequest(); y.open('GET', '/xhr-sync', false); y.send();
  fetch('/fetch'); fetch('/fetch-low', {priority: 'low'}); fetch('/fetch-high', {priority: 'high'});
  fetch('/fetch-keepalive', {keepalive: true}); navigator.sendBeacon('/beacon', 'x');
  new Worker('/worker.js'); new EventSource('/events');
  new Image().src = '/after-load.svg';
  const s = document.createElement('script'); s.type = 'module'; s.src = '/dynamic.mjs'; document.head.append(s);
  setTimeout(() => { document.title = 'done'; }, 500);
});
</script>`],
  '/ws4': ['text/html', `<!doctype html><meta charset=utf-8><title>ws4</title><link rel=icon href="data:,">
<script>
const ws = new WebSocket(location.href.split('?')[0].replace(/^http/, 'ws') + 'x' + location.search);
const sizes = [100000, 65536, 90000, 65537, 400000, 10];
let n = 0;
const send = () => setTimeout(() => ws.send(new Uint8Array(sizes[n++]).fill(n)), 200);
ws.onopen = send;
ws.onmessage = () => n < sizes.length ? send() : ws.close(1000);
ws.onclose = async () => { await fetch('/small?closed'); document.title = 'done'; };
</script>`],
  '/abort': ['text/html', `<!doctype html><meta charset=utf-8><title>abort</title><link rel=icon href="data:,">
<script>addEventListener('load', async () => {
  const c = new AbortController();
  const r = await fetch('/slow', {signal: c.signal});
  await new Promise((r) => setTimeout(r, 300));
  c.abort();
  await fetch('/small');
  await new Promise((r) => setTimeout(r, 500));
  document.title = 'done';
})</script>`],
  '/cookie': ['text/html', `<!doctype html><meta charset=utf-8><title>cookie</title><link rel=icon href="data:,">
<script>addEventListener('load', async () => { await fetch('/small?1'); await fetch('/small?2'); document.title = 'done'; })</script>`],
  '/poll': ['text/html', `<!doctype html><meta charset=utf-8><title>poll</title><link rel=icon href="data:,">
<script>addEventListener('load', async () => {
  for (let i = 0; i < 6; i++) { await new Promise((r) => setTimeout(r, 3000)); await (await fetch('/small?' + i)).text(); }
  document.title = 'done';
})</script>`],
  '/dl': ['text/html', `<!doctype html><meta charset=utf-8><title>dl</title><link rel=icon href="data:,">
<script>addEventListener('load', async () => { await (await fetch('/huge')).arrayBuffer(); document.title = 'done'; })</script>`],
  '/nav': ['text/html', `<!doctype html><meta charset=utf-8><title>nav</title><link rel=icon href="data:,">
<script>setTimeout(() => { location.href = '/one'; }, 1000)</script>`],
  '/late2': ['text/html', `<!doctype html><meta charset=utf-8><title>late2</title><link rel=icon href="data:,">
<script>addEventListener('load', async () => {
  for (let i = 0; i < 2; i++) { await new Promise((r) => setTimeout(r, 11000)); await (await fetch('/small?' + i, {method: 'POST', body: 'x'.repeat(200)})).text(); }
  document.title = 'done';
})</script>`],
  '/late5m': ['text/html', `<!doctype html><meta charset=utf-8><title>late5m</title><link rel=icon href="data:,">
<script>addEventListener('load', async () => { await fetch('/small?0'); document.title = 'done'; setTimeout(() => fetch('/small?1'), 320000); })</script>`],
  '/bodies': ['text/html', `<!doctype html><meta charset=utf-8><title>bodies</title><link rel=icon href="data:,">
<script>addEventListener('load', async () => {
  await fetch('/small?none', {method: 'POST'});
  await fetch('/small?empty', {method: 'POST', body: ''});
  await fetch('/small?delete', {method: 'DELETE'});
  await fetch('/small?auth', {headers: {authorization: 'Basic YTpi', 'x-custom': 'one', 'if-none-match': '"e"'}});
  await fetch('/small?auth', {headers: {authorization: 'Basic YTpi', 'x-custom': 'one', 'if-none-match': '"e"'}});
  await fetch('/small?' + 'q'.repeat(3000), {headers: {'x-long': 'z'.repeat(3500)}});
  for (const n of [1, 600, 1300, 1400, 1401, 1460, 3000, 16384, 20000, 33000]) await fetch('/post?' + n, {method: 'POST', body: 'x'.repeat(n)});
  document.title = 'done';
})</script>`],
  '/a.css': ['text/css', 'body{margin:0}'],
  '/a.js': ['text/javascript', 'window.a=1'],
  '/small': ['text/plain', 'ok'],
  '/post': ['text/plain', 'ok'],
  '/big': ['text/plain', big],
  '/huge': ['text/plain', big.repeat(20)],
};

function handle(req, res) {
  const path = req.url.split('?')[0];
  let page = PAGES[path];
  if (!page && /\.m?js$/.test(path)) page = ['text/javascript', '//'];
  if (!page && path.endsWith('.css')) page = ['text/css', ''];
  if (!page && path.endsWith('.svg')) {
    page = ['image/svg+xml', '<svg xmlns="http://www.w3.org/2000/svg" width="9" height="9"/>'];
  }
  log.write(`${req.method} ${path} priority=${req.headers.priority ?? '-'} mode=${req.headers['sec-fetch-mode'] ?? '-'}\n`);
  if (path === '/slow') { // never ends
    res.writeHead(200, { 'content-type': 'text/plain' });
    res.write('x'.repeat(1000));
    return;
  }
  req.resume();
  req.on('end', () => {
    const body = page ? page[1] : 'not found';
    res.writeHead(page ? 200 : 404, {
      'content-type': page ? page[0] : 'text/plain',
      'content-length': Buffer.byteLength(body),
      'cache-control': 'no-store',
      ...(path === '/cookie' && { 'set-cookie': ['a=1; Path=/', 'session=0123456789abcdef0123456789abcdef; Path=/', 'theme=dark; Path=/'] }),
    });
    res.end(body);
  });
}

function upgrade(req, socket) {
  const accept = crypto.createHash('sha1')
    .update(req.headers['sec-websocket-key'] + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11')
    .digest('base64');
  // Compresses only when the URL asks for it.
  const deflate = req.url.endsWith('?deflate') && /permessage-deflate/.test(req.headers['sec-websocket-extensions'] || '');
  const protocol = (req.headers['sec-websocket-protocol'] || '').split(',')[0].trim();
  socket.write('HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n' +
    (protocol && `Sec-WebSocket-Protocol: ${protocol}\r\n`) +
    (deflate ? 'Sec-WebSocket-Extensions: permessage-deflate\r\n' : '') +
    `Sec-WebSocket-Accept: ${accept}\r\n\r\n`);
  const deflater = deflate && zlib.createDeflateRaw();
  let queue = Promise.resolve();
  const reply = () => {
    if (!deflate) return socket.write(Buffer.from([0x81, 2, 0x6f, 0x6b]));
    queue = queue.then(() => new Promise((done) => {
      const out = [];
      const add = (d) => out.push(d);
      deflater.on('data', add);
      deflater.write('ok ok ok ok ok ok');
      deflater.flush(zlib.constants.Z_SYNC_FLUSH, () => {
        deflater.off('data', add);
        const d = Buffer.concat(out).subarray(0, -4);
        socket.write(Buffer.concat([Buffer.from([0xc1, d.length]), d]));
        done();
      });
    }));
  };
  let buf = Buffer.alloc(0);
  socket.on('error', () => {});
  socket.on('data', (d) => {
    buf = Buffer.concat([buf, d]);
    for (;;) {
      if (buf.length < 6) return;
      let len = buf[1] & 127, at = 2;
      if (len === 126) { len = buf.readUInt16BE(2); at = 4; }
      if (len === 127) { len = Number(buf.readBigUInt64BE(2)); at = 10; }
      if (buf.length < at + 4 + len) return;
      const op = buf[0] & 15, fin = buf[0] & 128;
      const body = Buffer.from(buf.subarray(at + 4, at + 4 + len)).map((b, i) => b ^ buf[at + (i & 3)]);
      log.write(`ws op=${op} fin=${fin ? 1 : 0} rsv1=${buf[0] & 64 ? 1 : 0} len=${len} sha=${crypto.createHash('sha1').update(body).digest('hex').slice(0, 10)} ${body.subarray(0, 24).toString('hex')}\n`);
      buf = buf.subarray(at + 4 + len);
      if (op === 8) { queue.then(() => socket.write(Buffer.from([0x88, 2, 3, 0xe8]))); return; }
      if (fin) reply();
    }
  });
}

const keys = fs.createWriteStream('/out/keys.log', { flags: 'a' });
const log = fs.createWriteStream('/out/server.log', { flags: 'w' }); // requests, and WebSocket frames unmasked
function listen(server, port) {
  server.on('keylog', (line) => keys.write(line));
  server.on('upgrade', upgrade);
  server.on('error', (e) => console.log('error', port, e.message));
  server.on('sessionError', () => {});
  server.on('tlsClientError', (e) => console.log('tls', port, e.message));
  server.keepAliveTimeout = port === 445 ? 3000 : 0;
  server.listen(port, '0.0.0.0');
}
listen(http2.createSecureServer({ ...tls, allowHTTP1: true }, handle), 443);
listen(https.createServer(tls, handle), 444);
listen(http.createServer(handle), 80);
const idle = http2.createSecureServer({ ...tls, allowHTTP1: true }, handle);
idle.on('session', (s) => s.setTimeout(3000, () => s.close()));
listen(idle, 445);
const table = http2.createSecureServer({ ...tls, allowHTTP1: true, settings: { headerTableSize: 65536 } }, handle);
table.on('session', (s) => { const t = setTimeout(() => s.ping(Buffer.from('pingpong'), () => {}), 3000); s.on('close', () => clearTimeout(t)); });
listen(table, 446);
listen(http2.createSecureServer({ ...tls, allowHTTP1: true, settings: { headerTableSize: 4096 } }, handle), 447);
console.log('ready');
