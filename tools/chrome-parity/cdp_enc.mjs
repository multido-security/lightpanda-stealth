// Loads a URL in a fresh headed Chrome and records every string the page's
// scripts pass to TextEncoder.prototype.encode, in every frame and worker.
// Values travel by fetch to <origin>/__lpenc, which the Fetch domain answers
// locally (never the network); the performance timeline's getters leave
// those fetches out, as the page would otherwise see and report them.
// Clicks the Turnstile checkbox like a person.
// usage: node cdp_enc.mjs URL OUT.json [seconds]
// env: ENC_PROFILE  the profile dir, deleted and recreated (default: a temp dir)
//      ENC_SEED     a used profile to copy `Local State` and Variations* from:
//                   a fresh profile without Google's field-trial seed exposes
//                   members real users don't have
//      ENC_WINDOW   --window-size (default 1944,1192: a 1920x1080 viewport,
//                   the geometry Lightpanda reports)
//      ENC_HEADLESS set to test the tool itself on a local page
//      ENC_ENTRIES  also record what each performance.getEntries() call
//                   returns, as one "\u0001ENTRIES [...]" string of
//                   [entryType, name, startTime, initiatorType] rows
import { spawn } from 'node:child_process';
import { writeFileSync, mkdirSync, rmSync, readdirSync, copyFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const [url, out, secs = '45'] = process.argv.slice(2);
const port = 9555;
const profile = process.env.ENC_PROFILE || join(tmpdir(), 'chrome-enc-profile');
rmSync(profile, { recursive: true, force: true });
mkdirSync(profile, { recursive: true });
if (process.env.ENC_SEED) {
  for (const f of readdirSync(process.env.ENC_SEED)) {
    if (f === 'Local State' || f.startsWith('Variations')) copyFileSync(join(process.env.ENC_SEED, f), join(profile, f));
  }
}
const chrome = spawn('google-chrome', [
  `--user-data-dir=${profile}`, '--no-first-run', '--no-default-browser-check',
  `--remote-debugging-port=${port}`, `--window-size=${process.env.ENC_WINDOW || '1944,1192'}`,
  ...(process.env.ENC_HEADLESS ? ['--headless=new'] : []), 'about:blank',
], { stdio: 'ignore' });
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

let wsUrl;
for (let i = 0; i < 60 && !wsUrl; i++) {
  await sleep(250);
  try { wsUrl = (await (await fetch(`http://127.0.0.1:${port}/json/version`)).json()).webSocketDebuggerUrl; } catch {}
}
if (!wsUrl) { chrome.kill(); throw new Error('no devtools'); }

const ENTRIES = process.env.ENC_ENTRIES ? `
  const GE = self.Performance && Performance.prototype.getEntries;
  if (GE) {
    const PG = new Proxy(GE, { apply(t, th, args) {
      const r = apply(t, th, args);
      try {
        const rows = [];
        for (let i = 0; i < r.length; i++) {
          const e = r[i];
          rows.push([e.entryType, String(e.name).slice(0, 120), Math.round(e.startTime * 10) / 10, e.initiatorType]);
        }
        q.push('\\u0001ENTRIES ' + stringify(rows));
      } catch {}
      return r;
    } });
    Object.defineProperty(Performance.prototype, 'getEntries', { value: PG, writable: true, enumerable: true, configurable: true });
  }` : '';

const HOOK = `(() => {
  const E = TextEncoder.prototype.encode, apply = Reflect.apply, F = self.fetch, ST = self.setTimeout;
  const stringify = JSON.stringify, q = [];
  const ctx = (typeof document === 'undefined' ? 'worker ' : '') + String(self.location.href).slice(0, 160);
  const dest = self.location.origin + '/__lpenc';
  let n = 0;
  const P = new Proxy(E, { apply(t, th, args) {
    if (n++ < 300000) q.push(args.length ? String(args[0]) : '');
    return apply(t, th, args);
  } });
  Object.defineProperty(TextEncoder.prototype, 'encode', { value: P, writable: true, enumerable: true, configurable: true });
  const hide = (r) => {
    let k = 0;
    for (let i = 0; i < r.length; i++) if (String(r[i].name).indexOf('/__lpenc') < 0) r[k++] = r[i];
    r.length = k;
    return r;
  };
  for (const proto of [self.Performance && Performance.prototype, self.PerformanceObserverEntryList && PerformanceObserverEntryList.prototype]) {
    if (!proto) continue;
    for (const name of ['getEntries', 'getEntriesByType', 'getEntriesByName']) {
      const orig = proto[name];
      if (typeof orig !== 'function') continue;
      Object.defineProperty(proto, name, { value: new Proxy(orig, { apply(t, th, args) { return hide(apply(t, th, args)); } }), writable: true, enumerable: true, configurable: true });
    }
  }${ENTRIES}
  const flush = () => {
    if (q.length) { const body = stringify({ c: ctx, v: q.splice(0, q.length) }); try { apply(F, self, [dest, { method: 'POST', body, credentials: 'omit' }]).catch(() => {}); } catch {} }
    ST(flush, 150);
  };
  ST(flush, 150);
})();`;

const ws = new WebSocket(wsUrl);
await new Promise((r) => ws.addEventListener('open', r));
let id = 0;
const pending = new Map();
const send = (method, params = {}, sessionId) => new Promise((resolve) => {
  const msg = { id: ++id, method, params };
  if (sessionId) msg.sessionId = sessionId;
  pending.set(msg.id, resolve);
  ws.send(JSON.stringify(msg));
});
const sessions = new Map(); // sessionId -> targetInfo
const records = [];
const t0 = Date.now();
let pageSession = null;
let done = false;
const log = (...a) => console.log(`[${((Date.now() - t0) / 1000).toFixed(1)}s]`, ...a);

async function setup(sessionId, info) {
  sessions.set(sessionId, info);
  const worker = info.type === 'worker' || info.type === 'shared_worker' || info.type === 'service_worker';
  if (worker) {
    // A worker waiting for the debugger has no context to evaluate in yet:
    // resume it with a breakpoint before its first script, and install the
    // hook there (see Debugger.paused below).
    await send('Fetch.enable', { patterns: [{ urlPattern: '*__lpenc*' }] }, sessionId);
    await send('Debugger.enable', {}, sessionId);
    await send('Debugger.setInstrumentationBreakpoint', { instrumentation: 'beforeScriptExecution' }, sessionId);
    await send('Runtime.runIfWaitingForDebugger', {}, sessionId);
    return;
  } else {
    await send('Page.enable', {}, sessionId);
    const added = await send('Page.addScriptToEvaluateOnNewDocument', { source: HOOK }, sessionId);
    if (process.env.ENC_DEBUG) log('hook added', info.type, JSON.stringify(added).slice(0, 200));
  }
  send('Fetch.enable', { patterns: [{ urlPattern: '*__lpenc*' }] }, sessionId);
  await send('Target.setAutoAttach', { autoAttach: true, waitForDebuggerOnStart: true, flatten: true }, sessionId);
  await send('Runtime.runIfWaitingForDebugger', {}, sessionId);
}

ws.addEventListener('message', async (ev) => {
  const msg = JSON.parse(ev.data);
  if (msg.id && pending.has(msg.id)) { pending.get(msg.id)(msg.result ?? { error: msg.error }); pending.delete(msg.id); return; }
  if (msg.method === 'Target.attachedToTarget') {
    const { sessionId, targetInfo } = msg.params;
    log('attached', targetInfo.type, targetInfo.url.slice(0, 100));
    if (targetInfo.type === 'page' && !pageSession) pageSession = sessionId;
    setup(sessionId, targetInfo);
  } else if (msg.method === 'Debugger.paused' && msg.params.reason === 'instrumentation') {
    const sid = msg.sessionId;
    const r = await send('Runtime.evaluate', { expression: HOOK }, sid);
    if (process.env.ENC_DEBUG) log('worker hook', JSON.stringify(r).slice(0, 120));
    await send('Debugger.removeInstrumentationBreakpoint', { instrumentation: 'beforeScriptExecution' }, sid);
    await send('Debugger.resume', {}, sid);
    send('Debugger.disable', {}, sid);
  } else if (msg.method === 'Fetch.requestPaused') {
    const { requestId, request } = msg.params;
    let body = request.postData;
    if (body === undefined && request.postDataEntries) {
      body = request.postDataEntries.map((e) => Buffer.from(e.bytes || '', 'base64').toString('utf8')).join('');
    }
    if (body === undefined && request.hasPostData) {
      const r = await send('Fetch.getRequestPostData', { requestId }, msg.sessionId).catch(() => null);
      body = r && r.postData;
    }
    try { const j = JSON.parse(body); records.push({ t: Date.now() - t0, c: j.c, v: j.v }); } catch (e) { log('unreadable __lpenc body', typeof body, String(body).slice(0, 80), JSON.stringify(Object.keys(request))); }
    send('Fetch.fulfillRequest', { requestId, responseCode: 204, responseHeaders: [{ name: 'Access-Control-Allow-Origin', value: '*' }] }, msg.sessionId);
  } else if (msg.method === 'Target.targetInfoChanged') {
    for (const [sid, info] of sessions) if (info.targetId === msg.params.targetInfo.targetId) sessions.set(sid, msg.params.targetInfo);
  }
});

await send('Target.setAutoAttach', { autoAttach: true, waitForDebuggerOnStart: true, flatten: true });
await send('Target.setDiscoverTargets', { discover: true });
for (let i = 0; i < 40 && !pageSession; i++) await sleep(100);
if (!pageSession) {
  const { targetInfos } = await send('Target.getTargets');
  const page = targetInfos.find((t) => t.type === 'page');
  const r = await send('Target.attachToTarget', { targetId: page.targetId, flatten: true });
  pageSession = r.sessionId;
  await setup(pageSession, page);
}
await send('Page.navigate', { url }, pageSession);
log('navigating', url);

// Finds a node in a pierced DOM tree.
function find(node, pred) {
  if (pred(node)) return node;
  for (const k of ['children', 'shadowRoots', 'contentDocument']) {
    const v = node[k];
    if (!v) continue;
    for (const c of Array.isArray(v) ? v : [v]) { const f = find(c, pred); if (f) return f; }
  }
  return null;
}
const attr = (n, name) => { const a = n.attributes || []; for (let i = 0; i < a.length; i += 2) if (a[i] === name) return a[i + 1]; return null; };

async function checkboxPoint() {
  const top = await send('DOM.getDocument', { depth: -1, pierce: true }, pageSession);
  if (!top.root) return null;
  const frameEl = find(top.root, (n) => n.nodeName === 'IFRAME' && (attr(n, 'id') || '').startsWith('cf-chl-widget'));
  if (!frameEl) return null;
  const fb = await send('DOM.getBoxModel', { nodeId: frameEl.nodeId }, pageSession);
  if (!fb.model) return null;
  for (const [sid, info] of sessions) {
    if (info.type !== 'iframe' || !info.url.includes('challenges.cloudflare.com')) continue;
    const doc = await send('DOM.getDocument', { depth: -1, pierce: true }, sid);
    if (!doc.root) continue;
    const cb = find(doc.root, (n) => n.nodeName === 'INPUT' && attr(n, 'type') === 'checkbox');
    if (!cb) continue;
    const box = await send('DOM.getBoxModel', { nodeId: cb.nodeId }, sid);
    if (!box.model || box.model.width < 4) continue;
    // The checkbox's 24px square sits at the start of its label.
    const [bx, by] = box.model.border;
    const side = Math.min(24, box.model.width, box.model.height);
    const [fx, fy] = fb.model.content;
    return { x: Math.round(fx + bx + side / 4 + Math.random() * side / 2), y: Math.round(fy + by + (box.model.height - side) / 2 + side / 4 + Math.random() * side / 2) };
  }
  return null;
}

let clicked = 0;
let seenAt = 0;
const deadline = t0 + Number(secs) * 1000;
let lastUrl = '';
while (Date.now() < deadline && !done) {
  await sleep(250);
  const info = sessions.get(pageSession);
  if (info && info.url !== lastUrl) { lastUrl = info.url; log('page url', lastUrl.slice(0, 120)); }
  if (clicked < 2) {
    const p = await checkboxPoint().catch(() => null);
    if (p && !seenAt) { seenAt = Date.now(); log('checkbox visible at', p); }
    if (!p) seenAt = 0;
    if (p && Date.now() - seenAt > 1200) {
      const sx = p.x - 60 - Math.random() * 120, sy = p.y + 180 + Math.random() * 120;
      const steps = 22;
      for (let i = 1; i <= steps; i++) {
        const k = 1 - Math.pow(1 - i / steps, 3);
        await send('Input.dispatchMouseEvent', { type: 'mouseMoved', x: Math.round(sx + (p.x - sx) * k), y: Math.round(sy + (p.y - sy) * k) }, pageSession);
        await sleep(15 + Math.random() * 5);
      }
      await sleep(120 + Math.random() * 100);
      await send('Input.dispatchMouseEvent', { type: 'mousePressed', x: p.x, y: p.y, button: 'left', buttons: 1, clickCount: 1 }, pageSession);
      await sleep(80 + Math.random() * 60);
      await send('Input.dispatchMouseEvent', { type: 'mouseReleased', x: p.x, y: p.y, button: 'left', buttons: 0, clickCount: 1 }, pageSession);
      clicked++;
      seenAt = 0;
      log('clicked', p);
      await sleep(4000);
    }
  }
  const r = await send('Runtime.evaluate', { expression: 'document.title', returnByValue: true }, pageSession).catch(() => null);
  const title = r && r.result && r.result.value;
  if (title && !/just a moment|attention required/i.test(title) && clicked > 0) { log('title', title); await sleep(3000); done = true; }
}
await sleep(500);
writeFileSync(out, JSON.stringify(records));
log('records', records.length, 'values', records.reduce((a, r) => a + r.v.length, 0));
ws.close();
chrome.kill();
process.exit(0);
