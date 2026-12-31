// What a page or a worker reads from WebGL: every parameter, extension and
// limit, and what a drawn canvas gives back through each way out of it.
// Loaded by webgl.html, in the page and in a worker.
const hex = (u) => { let s = ''; for (const b of u) s += (b < 16 ? '0' : '') + b.toString(16); return s; };
const fnv = (u) => { let h = 0x811c9dc5; for (let i = 0; i < u.length; i++) { h ^= typeof u === 'string' ? u.charCodeAt(i) : u[i]; h = Math.imul(h, 0x01000193) >>> 0; } return h.toString(16).padStart(8, '0'); };
const px = (d) => fnv(d.data) + ' sum=' + d.data.reduce((a, b) => a + b, 0) + ' mid=' + [...d.data.slice(((d.height >> 1) * d.width + (d.width >> 1)) * 4, ((d.height >> 1) * d.width + (d.width >> 1)) * 4 + 4)];
const show = (v) => v === null || v === undefined ? String(v) : ArrayBuffer.isView(v) || Array.isArray(v) ? v.constructor.name + '[' + [...v] + ']' : typeof v === 'object' ? Object.prototype.toString.call(v) : typeof v + ':' + v;

const VS = 'attribute vec2 p;attribute vec4 c;varying vec4 v;void main(){v=c;gl_Position=vec4(p,0.0,1.0);}';
const FS = 'precision mediump float;varying vec4 v;void main(){gl_FragColor=v;}';
function program(gl, vs, fs) {
  const p = gl.createProgram();
  for (const [t, s] of [[gl.VERTEX_SHADER, vs], [gl.FRAGMENT_SHADER, fs]]) {
    const o = gl.createShader(t); gl.shaderSource(o, s); gl.compileShader(o); gl.attachShader(p, o);
    if (!gl.getShaderParameter(o, gl.COMPILE_STATUS)) throw new Error(gl.getShaderInfoLog(o));
  }
  gl.linkProgram(p); gl.useProgram(p); return p;
}
function attrib(gl, p, name, size, data) {
  gl.bindBuffer(gl.ARRAY_BUFFER, gl.createBuffer()); gl.bufferData(gl.ARRAY_BUFFER, new Float32Array(data), gl.STATIC_DRAW);
  const l = gl.getAttribLocation(p, name); gl.enableVertexAttribArray(l); gl.vertexAttribPointer(l, size, gl.FLOAT, false, 0, 0);
}
// A flat, axis-aligned scene, whose pixels don't depend on the GPU's edges.
function flat(gl) {
  gl.enable(gl.SCISSOR_TEST);
  const w = gl.canvas.width, h = gl.canvas.height;
  for (const [x, y, r, g, b, a] of [[0, 0, 1, .5, 0, 1], [1, 0, 0, .25, .75, 1], [0, 1, .2, .1, .3, .5], [1, 1, 0, 0, 0, 0]]) {
    gl.scissor(x * w / 2, y * h / 2, w / 2, h / 2); gl.clearColor(r, g, b, a); gl.clear(gl.COLOR_BUFFER_BIT);
  }
  gl.disable(gl.SCISSOR_TEST);
}
// FingerprintJS and others: a triangle with a color per vertex.
function triangle(gl) {
  const p = program(gl, VS, FS);
  attrib(gl, p, 'p', 2, [-0.8, -0.8, 0.8, -0.8, 0, 0.9]);
  attrib(gl, p, 'c', 4, [1, 0, 0, 1, 0, 1, 0, 1, 0, 0, 1, 1]);
  gl.clearColor(0.1, 0.2, 0.3, 1); gl.clear(gl.COLOR_BUFFER_BIT); gl.drawArrays(gl.TRIANGLES, 0, 3);
}

async function webglTests(t, where, make) {
  for (const type of ['webgl', 'webgl2']) {
    const n = where + ' ' + type + ' ';
    const fresh = (attrs) => { const c = make(32, 16); const gl = c.getContext(type, attrs); if (!gl) throw new Error('no context'); return gl; };
    await t(n + 'context', () => Object.prototype.toString.call(make(4, 4).getContext(type)));
    await t(n + 'attributes', () => JSON.stringify(fresh().getContextAttributes()));
    await t(n + 'extensions', () => fresh().getSupportedExtensions().join(' '));
    await t(n + 'extension objects', () => { const gl = fresh(); return gl.getSupportedExtensions().filter((e) => !gl.getExtension(e)).join(' ') || 'all'; });
    await t(n + 'renderer', () => { const gl = fresh(); const e = gl.getExtension('WEBGL_debug_renderer_info'); return gl.getParameter(e.UNMASKED_VENDOR_WEBGL) + ' | ' + gl.getParameter(e.UNMASKED_RENDERER_WEBGL); });
    await t(n + 'precision', () => { const gl = fresh(); const o = []; for (const s of ['VERTEX_SHADER', 'FRAGMENT_SHADER']) for (const f of ['LOW_FLOAT', 'MEDIUM_FLOAT', 'HIGH_FLOAT', 'LOW_INT', 'MEDIUM_INT', 'HIGH_INT']) { const r = gl.getShaderPrecisionFormat(gl[s], gl[f]); o.push(r.rangeMin + '/' + r.rangeMax + '/' + r.precision); } return o.join(' '); });
    {
      let gl = null; try { gl = fresh(); } catch (e) {}
      if (gl) {
        const seen = new Set();
        for (const e of gl.getSupportedExtensions()) gl.getExtension(e);
        for (const k in gl) {
          if (k !== k.toUpperCase() || typeof gl[k] !== 'number' || seen.has(gl[k])) continue;
          seen.add(gl[k]);
          const v = gl.getParameter(gl[k]);
          if (gl.getError() === 0) await t(n + 'param ' + k, () => show(v));
        }
        for (const e of gl.getSupportedExtensions()) {
          const x = gl.getExtension(e);
          for (const k in x) {
            if (typeof x[k] !== 'number' || seen.has(x[k])) continue;
            seen.add(x[k]);
            const v = gl.getParameter(x[k]);
            if (gl.getError() === 0) await t(n + 'param ' + e + '.' + k, () => show(v));
          }
        }
      }
    }
    for (const [name, attrs] of [['', undefined], [' preserved', { preserveDrawingBuffer: true }], [' opaque', { alpha: false }], [' straight', { premultipliedAlpha: false }]]) {
      const draw = (scene) => { const gl = fresh(attrs); scene(gl); return gl; };
      await t(n + 'readPixels' + name, () => { const gl = draw(flat); const u = new Uint8Array(32 * 16 * 4); gl.readPixels(0, 0, 32, 16, gl.RGBA, gl.UNSIGNED_BYTE, u); return fnv(u) + ' ' + hex(u.slice(0, 4)); });
      if (where === 'page') await t(n + 'toDataURL' + name, () => { const s = draw(flat).canvas.toDataURL(); return s.length + ' ' + s.slice(-60); });
      if (where === 'page') await t(n + 'toBlob' + name, async () => { const b = await new Promise((r) => draw(flat).canvas.toBlob(r)); return b.type + ' ' + b.size + ' ' + fnv(new Uint8Array(await b.arrayBuffer())); });
      if (where !== 'page') await t(n + 'convertToBlob' + name, async () => { const b = await draw(flat).canvas.convertToBlob(); return b.type + ' ' + b.size + ' ' + fnv(new Uint8Array(await b.arrayBuffer())); });
      const back = (src) => { const c = new OffscreenCanvas(32, 16).getContext('2d'); c.drawImage(src, 0, 0); return px(c.getImageData(0, 0, 32, 16)); };
      await t(n + 'drawImage' + name, () => back(draw(flat).canvas));
      await t(n + 'createImageBitmap' + name, async () => back(await createImageBitmap(draw(flat).canvas)));
      if (where !== 'page') await t(n + 'transferToImageBitmap' + name, () => back(draw(flat).canvas.transferToImageBitmap()));
      await t(n + 'drawImage after a task' + name, async () => { const c = draw(flat).canvas; await new Promise((r) => setTimeout(r, 60)); return back(c); });
    }
    await t(n + 'triangle', () => { const gl = fresh(); triangle(gl); const u = new Uint8Array(32 * 16 * 4); gl.readPixels(0, 0, 32, 16, gl.RGBA, gl.UNSIGNED_BYTE, u); return fnv(u) + ' ' + hex(u.slice(8 * 32 * 4 + 64, 8 * 32 * 4 + 80)); });
    await t(n + 'triangle no aa', () => { const gl = fresh({ antialias: false }); triangle(gl); const u = new Uint8Array(32 * 16 * 4); gl.readPixels(0, 0, 32, 16, gl.RGBA, gl.UNSIGNED_BYTE, u); return fnv(u); });
    // Textures from what a page can draw.
    const tex = (gl, src) => {
      const p = program(gl, 'attribute vec2 p;varying vec2 v;void main(){v=p*0.5+0.5;gl_Position=vec4(p,0.0,1.0);}', 'precision mediump float;uniform sampler2D s;varying vec2 v;void main(){gl_FragColor=texture2D(s,v);}');
      attrib(gl, p, 'p', 2, [-1, -1, 1, -1, -1, 1, 1, 1]);
      gl.bindTexture(gl.TEXTURE_2D, gl.createTexture());
      gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, src);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST); gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST);
      gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
      const u = new Uint8Array(32 * 16 * 4); gl.readPixels(0, 0, 32, 16, gl.RGBA, gl.UNSIGNED_BYTE, u);
      return gl.getError() + ' ' + fnv(u) + ' ' + hex(u.slice(0, 4));
    };
    const source = (c) => { const x = c.getContext('2d'); x.fillStyle = '#f80'; x.fillRect(0, 0, 16, 8); x.fillStyle = 'rgba(10,200,90,0.5)'; x.fillRect(16, 8, 16, 8); return c; };
    await t(n + 'texture from 2d canvas', () => tex(fresh(), source(make(32, 16))));
    await t(n + 'texture from ImageData', () => tex(fresh(), source(make(32, 16)).getContext('2d').getImageData(0, 0, 32, 16)));
    await t(n + 'texture from OffscreenCanvas', () => tex(fresh(), source(new OffscreenCanvas(32, 16))));
    await t(n + 'texture from ImageBitmap', async () => tex(fresh(), await createImageBitmap(source(make(32, 16)))));
    await t(n + 'texture from webgl', () => { const g = fresh(); flat(g); return tex(fresh(), g.canvas); });
  }
  await t(where + ' webgl2 query', async () => {
    const gl = make(4, 4).getContext('webgl2'); const p = program(gl, VS, FS);
    attrib(gl, p, 'p', 2, [-1, -1, 1, -1, -1, 1]); attrib(gl, p, 'c', 4, [1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1]);
    const q = gl.createQuery(); gl.beginQuery(gl.ANY_SAMPLES_PASSED, q); gl.drawArrays(gl.TRIANGLES, 0, 3); gl.endQuery(gl.ANY_SAMPLES_PASSED);
    const early = gl.getQueryParameter(q, gl.QUERY_RESULT_AVAILABLE);
    for (let i = 0; i < 20 && !gl.getQueryParameter(q, gl.QUERY_RESULT_AVAILABLE); i++) await new Promise((r) => setTimeout(r, 20));
    return [gl.isQuery(q), early, gl.getQueryParameter(q, gl.QUERY_RESULT_AVAILABLE), gl.getQueryParameter(q, gl.QUERY_RESULT), gl.getError()].join();
  });
  await t(where + ' webgl2 sync', async () => {
    const gl = make(4, 4).getContext('webgl2'); const s = gl.fenceSync(gl.SYNC_GPU_COMMANDS_COMPLETE, 0); gl.flush();
    const early = [gl.isSync(s), gl.getSyncParameter(s, gl.OBJECT_TYPE), gl.getSyncParameter(s, gl.SYNC_CONDITION), gl.getSyncParameter(s, gl.SYNC_STATUS)];
    await new Promise((r) => setTimeout(r, 100));
    return [...early, gl.clientWaitSync(s, 0, 0), gl.getSyncParameter(s, gl.SYNC_STATUS), gl.getError()].join();
  });
  await t(where + ' webgl2 sampler', () => {
    const gl = make(4, 4).getContext('webgl2'); const s = gl.createSampler(); gl.bindSampler(0, s);
    gl.samplerParameteri(s, gl.TEXTURE_MIN_FILTER, gl.NEAREST); gl.samplerParameterf(s, gl.TEXTURE_MAX_LOD, 3);
    return [gl.isSampler(s), gl.getSamplerParameter(s, gl.TEXTURE_MIN_FILTER), gl.getSamplerParameter(s, gl.TEXTURE_MAG_FILTER), gl.getSamplerParameter(s, gl.TEXTURE_WRAP_S), gl.getSamplerParameter(s, gl.TEXTURE_MIN_LOD), gl.getSamplerParameter(s, gl.TEXTURE_MAX_LOD), gl.getParameter(gl.SAMPLER_BINDING) === s, gl.getError()].join();
  });
  const V3 = '#version 300 es\nin vec2 p;out vec3 o;void main(){o=vec3(p,p.x+p.y);gl_Position=vec4(p,0.0,1.0);}';
  await t(where + ' webgl2 transform feedback', () => {
    const gl = make(4, 4).getContext('webgl2'); const p = gl.createProgram();
    for (const [ty, s] of [[gl.VERTEX_SHADER, V3], [gl.FRAGMENT_SHADER, '#version 300 es\nprecision mediump float;in vec3 o;out vec4 c;void main(){c=vec4(o,1.0);}']]) { const o = gl.createShader(ty); gl.shaderSource(o, s); gl.compileShader(o); gl.attachShader(p, o); }
    gl.transformFeedbackVaryings(p, ['o'], gl.INTERLEAVED_ATTRIBS); gl.linkProgram(p); gl.useProgram(p);
    attrib(gl, p, 'p', 2, [0.25, 0.5, -0.5, 1, 0.125, -1]);
    const f = gl.createTransformFeedback(); gl.bindTransformFeedback(gl.TRANSFORM_FEEDBACK, f);
    const b = gl.createBuffer(); gl.bindBufferBase(gl.TRANSFORM_FEEDBACK_BUFFER, 0, b); gl.bufferData(gl.TRANSFORM_FEEDBACK_BUFFER, 36, gl.STREAM_READ);
    gl.enable(gl.RASTERIZER_DISCARD); gl.beginTransformFeedback(gl.TRIANGLES); gl.drawArrays(gl.TRIANGLES, 0, 3); gl.endTransformFeedback(); gl.disable(gl.RASTERIZER_DISCARD);
    const v = gl.getTransformFeedbackVarying(p, 0); const out = new Float32Array(9);
    gl.bindTransformFeedback(gl.TRANSFORM_FEEDBACK, null); gl.bindBuffer(gl.TRANSFORM_FEEDBACK_BUFFER, b); gl.getBufferSubData(gl.TRANSFORM_FEEDBACK_BUFFER, 0, out);
    return [gl.isTransformFeedback(f), gl.getProgramParameter(p, gl.TRANSFORM_FEEDBACK_VARYINGS), gl.getProgramParameter(p, gl.TRANSFORM_FEEDBACK_BUFFER_MODE), v && v.name + '/' + v.size + '/' + v.type, [...out], gl.getError()].join();
  });
  await t(where + ' webgl2 uniform buffer', () => {
    const gl = make(4, 4).getContext('webgl2');
    const p = program(gl, '#version 300 es\nin vec2 p;void main(){gl_Position=vec4(p,0.0,1.0);}', '#version 300 es\nprecision mediump float;layout(std140) uniform B{vec4 a;float k;vec3 z;} b;out vec4 c;void main(){c=b.a*b.k+vec4(b.z,0.0);}');
    attrib(gl, p, 'p', 2, [-1, -1, 1, -1, -1, 1, 1, 1]);
    const i = gl.getUniformBlockIndex(p, 'B'); gl.uniformBlockBinding(p, i, 2);
    const b = gl.createBuffer(); gl.bindBufferBase(gl.UNIFORM_BUFFER, 2, b); gl.bufferData(gl.UNIFORM_BUFFER, new Float32Array([1, 0.5, 0.25, 1, 0.5, 0, 0, 0, 0, 0.25, 0.5, 0]), gl.STATIC_DRAW);
    gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4); const u = new Uint8Array(4); gl.readPixels(1, 1, 1, 1, gl.RGBA, gl.UNSIGNED_BYTE, u);
    const names = ['b.a', 'B.a', 'B.k', 'B.z']; const idx = gl.getUniformIndices(p, names);
    return [i, gl.getActiveUniformBlockName(p, i), gl.getActiveUniformBlockParameter(p, i, gl.UNIFORM_BLOCK_DATA_SIZE), gl.getActiveUniformBlockParameter(p, i, gl.UNIFORM_BLOCK_BINDING), gl.getActiveUniformBlockParameter(p, i, gl.UNIFORM_BLOCK_ACTIVE_UNIFORMS), idx, gl.getActiveUniforms(p, idx.filter((x) => x !== gl.INVALID_INDEX), gl.UNIFORM_OFFSET), gl.getProgramParameter(p, gl.ACTIVE_UNIFORM_BLOCKS), hex(u), gl.getError()].join();
  });
  await t(where + ' webgl2 pixel buffer', () => {
    const gl = make(4, 4).getContext('webgl2'); gl.clearColor(0.2, 0.4, 0.6, 1); gl.clear(gl.COLOR_BUFFER_BIT);
    const b = gl.createBuffer(); gl.bindBuffer(gl.PIXEL_PACK_BUFFER, b); gl.bufferData(gl.PIXEL_PACK_BUFFER, 64, gl.STREAM_READ);
    gl.readPixels(0, 0, 4, 4, gl.RGBA, gl.UNSIGNED_BYTE, 0); const u = new Uint8Array(64); gl.getBufferSubData(gl.PIXEL_PACK_BUFFER, 0, u); return hex(u.slice(0, 8)) + ' ' + gl.getError();
  });
  await t(where + ' webgl2 3d texture', () => {
    const gl = make(4, 4).getContext('webgl2');
    const p = program(gl, '#version 300 es\nin vec2 p;out vec2 v;void main(){v=p*0.5+0.5;gl_Position=vec4(p,0.0,1.0);}', '#version 300 es\nprecision mediump float;precision mediump sampler3D;precision mediump sampler2DArray;uniform sampler3D s;uniform sampler2DArray a;in vec2 v;out vec4 c;void main(){c=texture(s,vec3(v,0.75))*0.5+texture(a,vec3(v,1.0))*0.5;}');
    attrib(gl, p, 'p', 2, [-1, -1, 1, -1, -1, 1, 1, 1]);
    const d = new Uint8Array(32); for (let i = 0; i < 32; i++) d[i] = i * 8;
    for (const [unit, target, n] of [[0, gl.TEXTURE_3D, 's'], [1, gl.TEXTURE_2D_ARRAY, 'a']]) {
      gl.activeTexture(gl.TEXTURE0 + unit); gl.bindTexture(target, gl.createTexture()); gl.texStorage3D(target, 1, gl.RGBA8, 2, 2, 2); gl.texSubImage3D(target, 0, 0, 0, 0, 2, 2, 2, gl.RGBA, gl.UNSIGNED_BYTE, d);
      gl.texParameteri(target, gl.TEXTURE_MIN_FILTER, gl.NEAREST); gl.texParameteri(target, gl.TEXTURE_MAG_FILTER, gl.NEAREST); gl.uniform1i(gl.getUniformLocation(p, n), unit);
    }
    gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4); const u = new Uint8Array(64); gl.readPixels(0, 0, 4, 4, gl.RGBA, gl.UNSIGNED_BYTE, u); return hex(u) + ' ' + gl.getError();
  });
  await t(where + ' webgl2 multisample blit', () => {
    const gl = make(4, 4).getContext('webgl2');
    const fb = (samples) => { const f = gl.createFramebuffer(); gl.bindFramebuffer(gl.FRAMEBUFFER, f); const r = gl.createRenderbuffer(); gl.bindRenderbuffer(gl.RENDERBUFFER, r); gl.renderbufferStorageMultisample(gl.RENDERBUFFER, samples, gl.RGBA8, 4, 4); gl.framebufferRenderbuffer(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.RENDERBUFFER, r); return f; };
    const a = fb(4), b = fb(0); gl.bindFramebuffer(gl.FRAMEBUFFER, a); gl.clearBufferfv(gl.COLOR, 0, [0.5, 0.25, 1, 1]);
    gl.bindFramebuffer(gl.READ_FRAMEBUFFER, a); gl.bindFramebuffer(gl.DRAW_FRAMEBUFFER, b); gl.blitFramebuffer(0, 0, 4, 4, 0, 0, 4, 4, gl.COLOR_BUFFER_BIT, gl.NEAREST);
    gl.bindFramebuffer(gl.FRAMEBUFFER, b); const u = new Uint8Array(4); gl.readPixels(0, 0, 1, 1, gl.RGBA, gl.UNSIGNED_BYTE, u);
    return hex(u) + ' ' + [...gl.getInternalformatParameter(gl.RENDERBUFFER, gl.RGBA8, gl.SAMPLES)] + ' ' + gl.getError();
  });
  await t(where + ' webgl2 instanced', () => {
    const gl = make(8, 1).getContext('webgl2');
    const p = program(gl, '#version 300 es\nin vec2 p;in float i;flat out int n;void main(){n=gl_InstanceID;gl_Position=vec4(-1.0+(p.x+i)*0.5,p.y*2.0-1.0,0.0,1.0);}', '#version 300 es\nprecision mediump float;flat in int n;out vec4 c;void main(){c=vec4(float(n)*0.2,0.5,1.0,1.0);}');
    attrib(gl, p, 'p', 2, [0, 0, 1, 0, 0, 1, 1, 1]); attrib(gl, p, 'i', 1, [0, 1, 2, 3]); gl.vertexAttribDivisor(gl.getAttribLocation(p, 'i'), 1);
    gl.drawArraysInstanced(gl.TRIANGLE_STRIP, 0, 4, 4); const u = new Uint8Array(32); gl.readPixels(0, 0, 8, 1, gl.RGBA, gl.UNSIGNED_BYTE, u); return hex(u) + ' ' + gl.getError();
  });
}

// Runs tests one at a time into `out`, each with a time limit.
function runner(out) {
  return async (name, f) => {
    try { out[name] = await Promise.race([(async () => f())(), new Promise((_, r) => setTimeout(() => r(new Error('timeout')), 3000))]); }
    catch (e) { out[name] = 'EXC ' + e.name + ': ' + e.message; }
  };
}
if (typeof window === 'undefined') onmessage = async () => {
  const out = {}; await webglTests(runner(out), 'worker', (w, h) => new OffscreenCanvas(w, h)); postMessage(out);
};
