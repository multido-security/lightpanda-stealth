// Drives one browser over CDP with a fixed mouse path to the probe's checkbox.
// usage: node drive.mjs DEVTOOLS_HTTP_BASE TAG
const [base, tag] = process.argv.slice(2);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
let wsUrl;
for (let i = 0; i < 80 && !wsUrl; i++) {
  try { wsUrl = (await (await fetch(base + '/json/version')).json()).webSocketDebuggerUrl; } catch { await sleep(250); }
}
if (!wsUrl) throw new Error('no devtools at ' + base);
const ws = new WebSocket(wsUrl);
await new Promise((r, j) => { ws.addEventListener('open', r); ws.addEventListener('error', j); });
let id = 0; const pending = new Map();
ws.addEventListener('message', (ev) => { const m = JSON.parse(ev.data); if (m.id && pending.has(m.id)) { pending.get(m.id)(m); pending.delete(m.id); } });
const send = (method, params = {}, sessionId) => new Promise((resolve) => { const msg = { id: ++id, method, params }; if (sessionId) msg.sessionId = sessionId; pending.set(msg.id, resolve); ws.send(JSON.stringify(msg)); });
const ctx = await send('Target.createBrowserContext');
const { result: { targetId } } = await send('Target.createTarget', { url: 'about:blank', browserContextId: ctx.result && ctx.result.browserContextId });
const { result: { sessionId } } = await send('Target.attachToTarget', { targetId, flatten: true });
await send('Page.enable', {}, sessionId);
await send('Page.navigate', { url: 'http://127.0.0.1:8773/top.html#' + tag }, sessionId);
await sleep(3000);
const tx = 838, ty = 312, sx = 718, sy = 562, steps = 22;
for (let i = 1; i <= steps; i++) {
  const k = 1 - Math.pow(1 - i / steps, 3);
  await send('Input.dispatchMouseEvent', { type: 'mouseMoved', x: Math.round(sx + (tx - sx) * k), y: Math.round(sy + (ty - sy) * k) }, sessionId);
  await sleep(17);
}
await sleep(150);
await send('Input.dispatchMouseEvent', { type: 'mousePressed', x: tx, y: ty, button: 'left', buttons: 1, clickCount: 1 }, sessionId);
await sleep(100);
await send('Input.dispatchMouseEvent', { type: 'mouseReleased', x: tx, y: ty, button: 'left', buttons: 0, clickCount: 1 }, sessionId);
if (tag.includes('exit')) {
  for (let i = 1; i <= 8; i++) {
    await send('Input.dispatchMouseEvent', { type: 'mouseMoved', x: tx - 12 * i, y: ty + 12 * i }, sessionId);
    await sleep(17);
  }
  await sleep(100);
  await send('Runtime.evaluate', { expression: "fetch('/result/' + location.hash.slice(1) + '-top2', { method: 'POST', body: JSON.stringify(rec) })" }, sessionId);
}
await sleep(2000);
console.log('driven', tag);
ws.close();
process.exit(0);
