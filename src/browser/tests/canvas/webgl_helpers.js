// Helpers for the WebGL tests: small contexts, programs and buffers, and a
// record of each check's result (R) to compare with Chrome's.
const R = {};
function hex(u8) { let s = ''; for (let i = 0; i < u8.length; i++) s += (u8[i] < 16 ? '0' : '') + u8[i].toString(16); return s; }
// Chrome's edges depend on multisampling; the expectations are without it.
function mk(w, h, ver, attrs) { const c = document.createElement('canvas'); c.width = w; c.height = h; return c.getContext(ver == 2 ? 'webgl2' : 'webgl', attrs || { antialias: false }); }
function sh(gl, type, src) { const s = gl.createShader(type); gl.shaderSource(s, src); gl.compileShader(s); if (!gl.getShaderParameter(s, gl.COMPILE_STATUS)) throw new Error('compile: ' + gl.getShaderInfoLog(s)); return s; }
function prog(gl, vs, fs, binds) {
  const p = gl.createProgram(); gl.attachShader(p, sh(gl, gl.VERTEX_SHADER, vs)); gl.attachShader(p, sh(gl, gl.FRAGMENT_SHADER, fs));
  if (binds) for (const [n, l] of Object.entries(binds)) gl.bindAttribLocation(p, l, n);
  gl.linkProgram(p); if (!gl.getProgramParameter(p, gl.LINK_STATUS)) throw new Error('link: ' + gl.getProgramInfoLog(p)); gl.useProgram(p); return p;
}
function buf(gl, data, target) { const b = gl.createBuffer(); gl.bindBuffer(target || gl.ARRAY_BUFFER, b); gl.bufferData(target || gl.ARRAY_BUFFER, data, gl.STATIC_DRAW); return b; }
function attr(gl, p, name, size, type, norm, stride, off) { const l = gl.getAttribLocation(p, name); gl.enableVertexAttribArray(l); gl.vertexAttribPointer(l, size, type || gl.FLOAT, !!norm, stride || 0, off || 0); return l; }
function read(gl, x, y, w, h) { const u = new Uint8Array(w * h * 4); gl.readPixels(x, y, w, h, gl.RGBA, gl.UNSIGNED_BYTE, u); return u; }
function rec(name, f) { try { R[name] = f(); } catch (e) { R[name] = 'EXC ' + e.message; } }
function img(gl) { const w = gl.drawingBufferWidth, h = gl.drawingBufferHeight; const u = read(gl, 0, 0, w, h); return { w, h, err: gl.getError(), px: hex(u) }; }
const QUAD = new Float32Array([-1, -1, 1, -1, -1, 1, 1, 1]);
const VS_POS = 'attribute vec2 p;void main(){gl_Position=vec4(p,0.0,1.0);}';
const FS_COL = 'precision mediump float;uniform vec4 col;void main(){gl_FragColor=col;}';
// Window coordinates to NDC for a w x h canvas.
function W(w, h, pts) { const o = []; for (let i = 0; i < pts.length; i += 2) o.push(pts[i] / w * 2 - 1, pts[i + 1] / h * 2 - 1); return new Float32Array(o); }
// Coverage count: each primitive adds 0.25 red.
function cover(name, w, h, pts, mode) {
  rec(name, () => {
    const gl = mk(w, h, 1);
    const p = prog(gl, VS_POS, FS_COL);
    buf(gl, W(w, h, pts)); attr(gl, p, 'p', 2);
    gl.enable(gl.BLEND); gl.blendFunc(gl.ONE, gl.ONE);
    gl.uniform4f(gl.getUniformLocation(p, 'col'), 0.25, 0, 0, 1);
    gl.drawArrays(mode === undefined ? gl.TRIANGLES : mode, 0, pts.length / 2);
    return img(gl);
  });
}
// The errors f leaves, on a fresh context.
function errs(name, f) { rec(name, () => { const gl = mk(4, 4, 1); f(gl); const o = []; for (let i = 0; i < 4; i++) o.push(gl.getError()); return o.join(','); }); }
// One pixel from a uniform u or a varying v.
function caseU(name, prec, body, u) {
  rec(name, () => {
    const gl = mk(1, 1, 1);
    const p = prog(gl, VS_POS, 'precision ' + prec + ' float;uniform vec4 u;void main(){' + body + '}');
    gl.uniform4fv(gl.getUniformLocation(p, 'u'), u);
    buf(gl, QUAD); attr(gl, p, 'p', 2); gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
    return hex(read(gl, 0, 0, 1, 1));
  });
}
function caseV(name, vsPrec, fsPrec, body, vals) {
  rec(name, () => {
    const gl = mk(1, 1, 1);
    const p = prog(gl, 'precision ' + vsPrec + ' float;attribute vec2 p;attribute vec4 c;varying vec4 v;void main(){v=c;gl_Position=vec4(p,0.0,1.0);}', 'precision ' + fsPrec + ' float;varying vec4 v;void main(){' + body + '}');
    buf(gl, QUAD); attr(gl, p, 'p', 2);
    const d = []; for (let i = 0; i < 4; i++) d.push(...vals);
    buf(gl, new Float32Array(d)); attr(gl, p, 'c', 4);
    gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
    return hex(read(gl, 0, 0, 1, 1));
  });
}
const V1 = [0.3, 0.7, 0.1, 0.9], V2 = [0.6, 0.2, 0.55, 0.05], V3 = [1 / 3, 2 / 3, 0.123456, 0.987654];
function fnv(s) { let h = 0x811c9dc5; for (let i = 0; i < s.length; i++) { h ^= s.charCodeAt(i); h = Math.imul(h, 0x01000193) >>> 0; } return h.toString(16).padStart(8, '0'); }
// A result as JSON, long pixel dumps as their hash.
function summarize(v) { return JSON.stringify(v, (k, x) => typeof x === 'string' && x.length > 64 && /^[0-9a-f]+$/.test(x) ? 'fnv:' + fnv(x) : x); }
function check(expected) {
  for (const [k, v] of Object.entries(expected)) testing.expectEqual(k + ' ' + v, k + ' ' + summarize(R[k]));
  testing.expectEqual(Object.keys(expected).length, Object.keys(R).length);
}
