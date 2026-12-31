// What a page or a worker reads from a 2D canvas. Loaded by canvas2d.html,
// after images.js and the helpers of webgl.js.
const dump = (ctx, w, h) => px(ctx.getImageData(0, 0, w, h));
// `cpu`: with willReadFrequently, which keeps Chrome's canvas off the GPU, so
// every pixel is Skia's software renderer's.
async function canvasTests(t, page, cpu, make) {
  const where = (page ? 'page' : 'worker') + (cpu ? ' cpu' : ' gpu');
  const test = t;
  if (!cpu) t = (name, f) => name.startsWith(where) && !name.startsWith(where + ' createImageBitmap ') ? test(name, f) : undefined;
  const two = (w = 64, h = 32, attrs) => make(w, h).getContext('2d', { ...(cpu ? { willReadFrequently: true } : {}), ...attrs });
  const paint = (c) => { c.fillStyle = '#e63'; c.fillRect(2, 2, 30, 20); c.fillStyle = 'rgba(0,120,255,0.6)'; c.beginPath(); c.arc(36, 18, 11, 0, 7); c.fill(); c.strokeStyle = '#080'; c.lineWidth = 3; c.strokeRect(20.5, 6.5, 30, 18); return c; };
  const blobOf = (c, ...a) => page ? new Promise((r) => c.toBlob(r, ...a)) : c.convertToBlob({ type: a[0], quality: a[1] });
  await t(where + ' scene', () => dump(paint(two()), 64, 32));
  for (const type of [undefined, 'image/png', 'image/jpeg', 'image/webp', 'image/bmp', 'image/gif', 'image/avif', 'IMAGE/JPEG', 'image/jpg']) {
    if (page) await t(where + ' toDataURL ' + type, () => { const s = paint(two()).canvas.toDataURL(type); return s.length + ' ' + s.slice(0, 40) + ' ' + fnv(s); });
    await t(where + ' blob ' + type, async () => { const b = await blobOf(paint(two()).canvas, type); return b.type + ' ' + b.size + ' ' + fnv(new Uint8Array(await b.arrayBuffer())); });
  }
  for (const type of ['image/jpeg', 'image/webp']) for (const q of [0, 0.1, 0.5, 0.8, 0.95, 1, 2, -1]) {
    await t(where + ' blob ' + type + ' q=' + q, async () => { const b = await blobOf(paint(two()).canvas, type, q); return b.type + ' ' + b.size + ' ' + fnv(new Uint8Array(await b.arrayBuffer())); });
  }
  await t(where + ' blob opaque jpeg', async () => { const c = two(); c.fillStyle = '#fff'; c.fillRect(0, 0, 64, 32); const b = await blobOf(paint(c).canvas, 'image/jpeg', 0.9); return b.size + ' ' + fnv(new Uint8Array(await b.arrayBuffer())); });
  if (page) await t(where + ' jpeg back', async () => { const i = new Image(); i.src = paint(two()).canvas.toDataURL('image/jpeg', 0.9); await i.decode(); const c = two(); c.drawImage(i, 0, 0); return dump(c, 64, 32); });
  if (page) await t(where + ' webp back', async () => { const i = new Image(); i.src = paint(two()).canvas.toDataURL('image/webp', 0.9); await i.decode(); const c = two(); c.drawImage(i, 0, 0); return dump(c, 64, 32); });
  for (const [name, src] of Object.entries(IMAGES)) {
    if (page) {
      const load = () => new Promise((r, j) => { const i = new Image(); i.onload = () => r(i); i.onerror = () => j(new Error('image error')); i.src = src; });
      await t('img ' + name, async () => { const i = await load(); const c = two(24, 16); c.drawImage(i, 0, 0); return i.naturalWidth + 'x' + i.naturalHeight + ' ' + dump(c, 24, 16); });
      await t('img scaled ' + name, async () => { const i = await load(); const c = two(40, 40); c.drawImage(i, 3, 2, 12, 9, 1.5, 2, 30, 31); return dump(c, 40, 40); });
    }
    await t(where + ' createImageBitmap ' + name, async () => { const b = await createImageBitmap(await (await fetch(src)).blob()); const c = two(24, 16); c.drawImage(b, 0, 0); return b.width + 'x' + b.height + ' ' + dump(c, 24, 16); });
  }
  if (page) await t('img pattern', async () => { const i = new Image(); i.src = IMAGES.png; await i.decode(); const c = two(); c.fillStyle = c.createPattern(i, 'repeat'); c.fillRect(0, 0, 64, 32); return dump(c, 64, 32); });
  if (page) await t('img to webgl', async () => { const i = new Image(); i.src = IMAGES.png; await i.decode(); const gl = make(24, 16).getContext('webgl'); const f = gl.createFramebuffer(), x = gl.createTexture(); gl.bindTexture(gl.TEXTURE_2D, x); gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, i); gl.bindFramebuffer(gl.FRAMEBUFFER, f); gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, x, 0); const u = new Uint8Array(24 * 16 * 4); gl.readPixels(0, 0, 24, 16, gl.RGBA, gl.UNSIGNED_BYTE, u); return fnv(u) + ' ' + hex(u.slice(0, 16)); });
  if (page) await t('img bad', () => new Promise((r) => { const i = new Image(); i.onload = () => r('load ' + i.naturalWidth); i.onerror = () => r('error ' + i.naturalWidth); i.src = 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJ'; }));
  for (const f of ['blur(2px)', 'blur(0.4px)', 'brightness(1.4)', 'brightness(0.5)', 'contrast(150%)', 'contrast(0.4)', 'drop-shadow(3px 2px 1px rgba(0,0,0,.6))', 'drop-shadow(2px 2px red)', 'hue-rotate(75deg)', 'invert(1)', 'invert(30%)', 'opacity(0.4)', 'saturate(2)', 'saturate(.3)', 'sepia(1)', 'sepia(.4)', 'grayscale(.5)', 'grayscale(1) blur(1px)', 'sepia(1) hue-rotate(45deg) contrast(1.2)']) {
    await t(where + ' filter ' + f, () => { const c = two(); c.filter = f; paint(c); return c.filter + ' ' + dump(c, 64, 32); });
  }
  for (const s of ['BHhfi ⚡', 'Cwm fjordbank glyphs vext quiz, \u{1F603}', '\u{1F600}\u{1F468}\u200D\u{1F4BB}', 'ภาษาไทย', '漢字かな', 'العربية', '\u2603\u2764\uFE0F']) for (const font of ['14px Arial', '11pt no-real-font-123', '18pt Arial', 'italic bold 16px Georgia, serif']) {
    await t(where + ' text ' + font + ' ' + s, () => { const c = two(300, 40); c.font = font; c.textBaseline = 'top'; c.fillStyle = '#069'; c.fillText(s, 2, 6); return c.font + ' ' + c.measureText(s).width + ' ' + dump(c, 300, 40); });
  }
  await t(where + ' emoji pixel colors', () => { const c = two(40, 40); c.font = '32px Arial'; c.textBaseline = 'top'; c.fillText('\u{1F600}', 0, 0); const d = c.getImageData(0, 0, 40, 40).data; const s = new Set(); for (let i = 0; i < d.length; i += 4) s.add(d[i] + ',' + d[i + 1] + ',' + d[i + 2]); return s.size; });
  await t(where + ' stroke text', () => { const c = two(200, 40); c.font = '24px Arial'; c.strokeStyle = 'rgba(200,0,80,.7)'; c.strokeText('Stroke gQ', 3, 28); return dump(c, 200, 40); });
  await t(where + ' text settings', () => { const c = two(200, 40); c.font = '20px Arial'; c.letterSpacing = '3px'; c.wordSpacing = '5px'; c.fontKerning = 'none'; c.fontStretch = 'expanded'; c.fontVariantCaps = 'small-caps'; c.textRendering = 'geometricPrecision'; c.direction = 'rtl'; c.lang = 'tr'; c.textAlign = 'center'; c.fillText('Ab cd', 90, 24); return [c.letterSpacing, c.wordSpacing, c.fontKerning, c.fontStretch, c.fontVariantCaps, c.textRendering, c.direction, c.lang, c.textAlign, c.measureText('Ab cd').width, dump(c, 200, 40)].join(); });
  for (const op of ['source-in', 'source-out', 'source-atop', 'destination-over', 'destination-in', 'destination-out', 'destination-atop', 'lighter', 'copy', 'xor', 'multiply', 'screen', 'overlay', 'darken', 'lighten', 'color-dodge', 'color-burn', 'hard-light', 'soft-light', 'difference', 'exclusion', 'hue', 'saturation', 'color', 'luminosity']) {
    await t(where + ' op ' + op, () => { const c = paint(two()); c.globalCompositeOperation = op; c.fillStyle = 'rgba(240,200,20,.8)'; c.fillRect(8, 8, 40, 16); return dump(c, 64, 32); });
  }
  await t(where + ' gradients', () => { const c = two(); let g = c.createLinearGradient(0, 0, 64, 32); g.addColorStop(0, 'red'); g.addColorStop(.4, '#0f08'); g.addColorStop(1, 'blue'); c.fillStyle = g; c.fillRect(0, 0, 32, 32); g = c.createRadialGradient(48, 8, 2, 48, 8, 14); g.addColorStop(0, 'white'); g.addColorStop(1, 'black'); c.fillStyle = g; c.fillRect(32, 0, 32, 16); g = c.createConicGradient(1, 48, 24); g.addColorStop(0, 'orange'); g.addColorStop(1, 'purple'); c.fillStyle = g; c.fillRect(32, 16, 32, 16); return dump(c, 64, 32); });
  await t(where + ' shadow', () => { const c = two(); c.shadowBlur = 4; c.shadowColor = 'rgba(0,0,80,.7)'; c.shadowOffsetX = 3; c.shadowOffsetY = 2; c.fillStyle = '#fa0'; c.fillRect(10, 8, 24, 12); return dump(c, 64, 32); });
  await t(where + ' paths', () => { const c = two(); c.fillStyle = '#123'; c.beginPath(); c.roundRect(2, 2, 24, 20, [4, 8]); c.fill(); c.beginPath(); c.ellipse(44, 16, 14, 8, .4, 0, 5); c.setLineDash([4, 2]); c.stroke(); c.beginPath(); c.moveTo(4, 28); c.bezierCurveTo(20, 0, 40, 40, 60, 4); c.lineJoin = 'round'; c.stroke(); return [c.isPointInPath(10, 10), c.isPointInStroke(4, 28), c.getLineDash(), dump(c, 64, 32)].join(); });
  await t(where + ' transforms', () => { const c = two(); c.translate(20, 4); c.rotate(.3); c.scale(1.5, .8); c.fillStyle = '#c0f'; c.fillRect(0, 0, 16, 16); const m = c.getTransform(); c.setTransform(1, 0, 0, 1, 0, 0); c.imageSmoothingQuality = 'high'; c.drawImage(c.canvas, 0, 0, 64, 32, 30, 10, 20, 12); return m.a + ' ' + m.b + ' ' + dump(c, 64, 32); });
  await t(where + ' smoothing', () => { const s = paint(two()).canvas; return ['low', 'medium', 'high'].map((q) => { const c = two(100, 50); c.imageSmoothingQuality = q; c.drawImage(s, 0, 0, 20, 9); c.drawImage(s, 22, 0, 77, 49); return dump(c, 100, 50); }).join(' | '); });
  for (const a of [{}, { alpha: false }, { willReadFrequently: true }, { desynchronized: true }, { colorSpace: 'display-p3' }, { colorType: 'float16' }]) {
    await t(where + ' context ' + JSON.stringify(a), () => { const c = two(64, 32, a); return JSON.stringify(c.getContextAttributes()) + ' ' + dump(paint(c), 64, 32); });
  }
  await t(where + ' p3 fill', () => { const c = two(4, 4, { colorSpace: 'display-p3' }); c.fillStyle = 'color(display-p3 1 0 0)'; c.fillRect(0, 0, 4, 4); return [...c.getImageData(0, 0, 1, 1).data] + ' ' + [...c.getImageData(0, 0, 1, 1, { colorSpace: 'srgb' }).data] + ' ' + c.getImageData(0, 0, 1, 1).colorSpace; });
  await t(where + ' ImageData float16', () => { const c = two(4, 4); c.fillStyle = '#f80'; c.fillRect(0, 0, 4, 4); const d = c.getImageData(0, 0, 2, 1, { pixelFormat: 'rgba-float16' }); return d.pixelFormat + ' ' + d.data.constructor.name + ' ' + [...d.data].slice(0, 4); });
  await t(where + ' ImageData members', () => { const d = new ImageData(2, 3); const o = []; for (const k in d) o.push(k + '=' + show(d[k])); return o.join(' '); });
  await t(where + ' bitmaprenderer', async () => { const c = make(24, 16); const r = c.getContext('bitmaprenderer'); const s = paint(two(24, 16)).canvas; r.transferFromImageBitmap(await createImageBitmap(s)); const o = two(24, 16); o.drawImage(c, 0, 0); return Object.prototype.toString.call(r) + ' ' + (r.canvas === c) + ' ' + dump(o, 24, 16); });
  await t(where + ' webgpu context', () => { const r = make(24, 16).getContext('webgpu'); return Object.prototype.toString.call(r) + ' ' + (r && r.getConfiguration()); });
  await t(where + ' other context after 2d', () => String(two().canvas.getContext('webgl')));
  await t(where + ' isContextLost', () => { const c = two(); const o = [c.isContextLost()]; paint(c); c.reset(); o.push(dump(c, 64, 32)); return o.join(); });
  await t(where + ' createImageBitmap options', async () => { const s = paint(two()).canvas; const o = []; for (const a of [{ imageOrientation: 'flipY' }, { premultiplyAlpha: 'none' }, { resizeWidth: 20 }, { resizeWidth: 90, resizeHeight: 50, resizeQuality: 'high' }, { resizeWidth: 90, resizeHeight: 50, resizeQuality: 'pixelated' }, { colorSpaceConversion: 'none' }]) { const b = await createImageBitmap(s, a); const c = two(100, 60); c.drawImage(b, 0, 0); o.push(b.width + 'x' + b.height + ' ' + dump(c, 100, 60)); } return o.join(' | '); });
  if (page) await t('transferControlToOffscreen', async () => { const c = make(24, 16); const o = c.transferControlToOffscreen(); paint(o.getContext('2d')); let e; try { c.getContext('2d'); } catch (x) { e = x.name; } await new Promise((r) => setTimeout(r, 100)); const d = two(24, 16); d.drawImage(c, 0, 0); return Object.prototype.toString.call(o) + ' ' + o.width + ' ' + e + ' ' + dump(d, 24, 16) + ' ' + fnv(c.toDataURL()); });
  if (page) await t('captureStream', () => { const s = paint(two()).canvas.captureStream(5); const k = s.getVideoTracks()[0]; return Object.prototype.toString.call(s) + ' ' + s.getTracks().length + ' ' + Object.prototype.toString.call(k) + ' ' + k.kind + ' ' + k.readyState + ' ' + JSON.stringify(k.getSettings()); });
  if (page) await t('drawElementImage', () => ['drawElementImage', 'drawFocusIfNeeded', 'scrollPathIntoView', 'beginLayer', 'createImageData', 'getContextAttributes', 'reset', 'roundRect'].map((k) => k + '=' + typeof CanvasRenderingContext2D.prototype[k]).join(' '));
  await t(where + ' members', () => { const c = two(); const o = []; for (const k in c) o.push(typeof c[k] === 'function' ? k + '()' + c[k].length : k + '=' + (typeof c[k] === 'object' ? Object.prototype.toString.call(c[k]) : c[k])); return o.sort().join(' '); });
  await t(where + ' canvas members', () => { const c = two().canvas; const o = []; for (const k of Object.getOwnPropertyNames(Object.getPrototypeOf(c))) o.push(k); return o.join(' '); });
  if (page) await t('OffscreenCanvas font face', async () => { const f = new FontFace('Probe', 'url(data:font/woff2;base64,AAAA)'); let e = ''; try { await f.load(); } catch (x) { e = x.name + ' ' + x.message; } return f.status + ' ' + e; });
}
if (typeof window === 'undefined') { onmessage = async () => { const out = {}; const make = (w, h) => new OffscreenCanvas(w, h); await canvasTests(runner(out), false, true, make); await canvasTests(runner(out), false, false, make); postMessage(out); }; }
