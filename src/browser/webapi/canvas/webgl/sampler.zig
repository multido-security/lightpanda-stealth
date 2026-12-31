// Copyright (C) 2023-2026  Lightpanda (Selecy SAS)
//
// Francis Bouvier <francis@lightpanda.io>
// Pierre Tachoire <pierre@lightpanda.io>
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU Affero General Public License as
// published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU Affero General Public License for more details.
//
// You should have received a copy of the GNU Affero General Public License
// along with this program.  If not, see <https://www.gnu.org/licenses/>.

//! Texture lookups for the shader interpreter: the textures bound to each
//! unit when a draw starts, filtered as GL specifies.
//!
//! Implicit lookups (texture2D) get their level of detail from the
//! coordinates' differences across the 2x2 quad, as GPUs do: raster.zig runs a
//! quad's shaders once to record them (Lod). Without that, lambda is 0 plus
//! the bias: the magnification filter on the base level.

const std = @import("std");

const gl = @import("gl.zig");
const glsl = @import("glsl.zig");
const Image = @import("Image.zig");
const State = @import("State.zig");
const objects = @import("objects.zig");
const texture = @import("texture.zig");

const WebGLTexture = objects.WebGLTexture;

const black: [4]u32 = .{ 0, 0, 0, @bitCast(@as(f32, 1)) };

/// Implicit-LOD lookups of a 2x2 quad, by call order. Pixel i of the quad is
/// at (x0 + i % 2, y0 + i / 2).
pub const Lod = struct {
    pub const max_calls = 16;
    mode: enum { off, record, apply } = .off,
    // The quad pixel being shaded, and its implicit lookups so far.
    pixel: u2 = 0,
    calls: u32 = 0,
    coords: [4][max_calls][3]f32 = undefined,
    counts: [4]u32 = @splat(0),

    pub fn begin(self: *Lod, pixel: u2) void {
        self.pixel = pixel;
        self.calls = 0;
    }

    pub fn end(self: *Lod) void {
        self.counts[self.pixel] = self.calls;
    }

    /// The scale factor rho (GL ES 3.0 eq. 3.20) of lookup `k` on a texture
    /// of `size` texels, from the quad's first row and column (coarse).
    fn rho(self: *const Lod, k: u32, size: [3]f32, dims: usize) ?f32 {
        for (self.counts) |n| if (k >= n) return null;
        const c = &self.coords;
        var dx: f32 = 0;
        var dy: f32 = 0;
        for (0..dims) |d| {
            const ddx = (c[1][k][d] - c[0][k][d]) * size[d];
            const ddy = (c[2][k][d] - c[0][k][d]) * size[d];
            dx += ddx * ddx;
            dy += ddy * ddy;
        }
        const r = @sqrt(@max(dx, dy));
        return if (std.math.isFinite(r)) r else null;
    }
};

pub const Bindings = struct {
    // Per unit, per glsl.SamplerDim: the bound texture if it's complete.
    textures: [State.max_texture_units][4]?*WebGLTexture = @splat(@splat(null)),
    // Per unit: the bound sampler object's parameters, which replace the
    // textures' own.
    sampling: [State.max_texture_units]?*const objects.Sampling = @splat(null),
    lod: Lod = .{},

    pub fn init(s: *State) Bindings {
        var b: Bindings = .{};
        for (&s.units, 0..) |*u, i| {
            const sp: ?*const objects.Sampling = if (s.samplers[i]) |sm| &sm._sampling else null;
            b.sampling[i] = sp;
            b.textures[i][@backingInt(glsl.SamplerDim.tex2d)] = complete(s, u.tex_2d, sp);
            b.textures[i][@backingInt(glsl.SamplerDim.cube)] = complete(s, u.cube, sp);
            b.textures[i][@backingInt(glsl.SamplerDim.tex3d)] = complete(s, u.tex_3d, sp);
            b.textures[i][@backingInt(glsl.SamplerDim.tex2d_array)] = complete(s, u.tex_2d_array, sp);
        }
        return b;
    }

    pub fn sampler(self: *Bindings) glsl.Sampler {
        return .{ .ctx = self, .sample = sample, .fetch = fetch, .size = texSize };
    }

    /// Whether implicit lookups depend on the level of detail: a texture
    /// the program samples minifies differently than it magnifies.
    pub fn needsLod(self: *const Bindings) bool {
        for (self.textures, self.sampling) |dims, own| for (dims) |maybe| {
            const t = maybe orelse continue;
            const sp = own orelse &t._sampling;
            if (sp.min_filter != sp.mag_filter) return true;
        };
        return false;
    }
};

fn usesMipmaps(filter: u32) bool {
    return filter >= gl.NEAREST_MIPMAP_NEAREST and filter <= gl.LINEAR_MIPMAP_LINEAR;
}

fn isPow2(v: u32) bool {
    return v != 0 and (v & (v - 1)) == 0;
}

/// The texture if it can be sampled, null if it's incomplete (sampling an
/// incomplete texture gives (0, 0, 0, 1)).
fn complete(s: *State, maybe: ?*WebGLTexture, own: ?*const objects.Sampling) ?*WebGLTexture {
    const t = maybe orelse return null;
    const base_level = t._base_level;
    if (base_level >= objects.max_levels) return null;
    const faces: usize = if (t._target == gl.TEXTURE_CUBE_MAP) 6 else 1;
    const base = &t._images[0][base_level];
    if (base.isEmpty()) return null;
    const f = base.format;
    const sp = own orelse &t._sampling;
    for (1..faces) |face| {
        const img = &t._images[face][base_level];
        if (img.width != base.width or img.height != base.height or img.format != f) return null;
    }
    if (faces == 6 and base.width != base.height) return null;

    if (usesMipmaps(sp.min_filter)) {
        const max_dim = @max(base.width, base.height, if (t._target == gl.TEXTURE_3D) base.depth else 1);
        const top = @min(base_level + std.math.log2_int(u32, max_dim), t._max_level, objects.max_levels - 1);
        var lvl = base_level + 1;
        while (lvl <= top) : (lvl += 1) {
            const shift: u5 = @intCast(lvl - base_level);
            for (0..faces) |face| {
                const img = &t._images[face][lvl];
                if (img.format != f) return null;
                if (img.width != @max(1, base.width >> shift) or img.height != @max(1, base.height >> shift)) return null;
            }
        }
    }
    if (!s.isWebGL2() and (!isPow2(base.width) or !isPow2(base.height))) {
        if (sp.wrap_s != gl.CLAMP_TO_EDGE or sp.wrap_t != gl.CLAMP_TO_EDGE) return null;
        if (usesMipmaps(sp.min_filter)) return null;
    }
    const linear = sp.mag_filter == gl.LINEAR or (sp.min_filter != gl.NEAREST and sp.min_filter != gl.NEAREST_MIPMAP_NEAREST);
    if (f.isInteger() and linear) return null;
    if (f.kind == .depth and linear and sp.compare_mode == gl.NONE and s.isWebGL2()) return null;
    if (linear and !f.isInteger() and f.kind != .depth and !texture.isFilterable(s, f)) return null;
    return t;
}

fn bindingsOf(ctx: *anyopaque) *Bindings {
    return @ptrCast(@alignCast(ctx));
}

fn lookup(ctx: *anyopaque, unit: u32, dim: glsl.SamplerDim) ?*WebGLTexture {
    if (unit >= State.max_texture_units) return null;
    return bindingsOf(ctx).textures[unit][@backingInt(dim)];
}

fn sample(ctx: *anyopaque, unit: u32, dim: glsl.SamplerDim, coord: [3]f32, lod: ?f32, bias: f32, ref: ?f32) [4]u32 {
    const t = lookup(ctx, unit, dim) orelse return black;
    const sp = bindingsOf(ctx).sampling[unit] orelse &t._sampling;
    const cmp: ?Compare = if (ref != null and sp.compare_mode == gl.COMPARE_REF_TO_TEXTURE)
        .{ .func = sp.compare_func, .ref = if (t._images[0][t._base_level].format.depth_bits == 32) ref.? else std.math.clamp(ref.?, 0, 1) }
    else
        null;
    var c = coord;
    var face: usize = 0;
    if (dim == .cube) {
        face = cubeFace(coord);
        c[0], c[1] = faceCoords(coord, face);
    }
    var lambda = (lod orelse implicitLod(bindingsOf(ctx), t, dim, coord, face)) + bias;
    lambda = std.math.clamp(lambda, sp.min_lod, sp.max_lod);
    const mag_c: f32 = if (sp.mag_filter == gl.LINEAR and (sp.min_filter == gl.NEAREST_MIPMAP_NEAREST or sp.min_filter == gl.NEAREST_MIPMAP_LINEAR)) 0.5 else 0;
    const base = t._base_level;
    const wrap: [3]u32 = if (dim == .cube) .{ gl.CLAMP_TO_EDGE, gl.CLAMP_TO_EDGE, gl.CLAMP_TO_EDGE } else .{ sp.wrap_s, sp.wrap_t, sp.wrap_r };

    if (lambda <= mag_c) {
        return filterLevel(&t._images[face][base], cmp, dim, c, sp.mag_filter == gl.LINEAR, wrap);
    }
    const linear = sp.min_filter == gl.LINEAR or sp.min_filter == gl.LINEAR_MIPMAP_NEAREST or sp.min_filter == gl.LINEAR_MIPMAP_LINEAR;
    if (!usesMipmaps(sp.min_filter)) {
        return filterLevel(&t._images[face][base], cmp, dim, c, linear, wrap);
    }
    const top = topLevel(t, face);
    if (sp.min_filter == gl.NEAREST_MIPMAP_NEAREST or sp.min_filter == gl.LINEAR_MIPMAP_NEAREST) {
        var lvl = base;
        if (lambda > 0.5) lvl = base + @as(u32, @intFromFloat(@ceil(lambda + 0.5) - 1));
        lvl = @min(lvl, top);
        return filterLevel(&t._images[face][lvl], cmp, dim, c, linear, wrap);
    }
    // *_MIPMAP_LINEAR: blend the two nearest levels.
    const fl: u32 = @intFromFloat(@floor(lambda));
    const l0 = @min(base + fl, top);
    const l1 = @min(l0 + 1, top);
    const a = filterLevel(&t._images[face][l0], cmp, dim, c, linear, wrap);
    if (l0 == l1) return a;
    const b = filterLevel(&t._images[face][l1], cmp, dim, c, linear, wrap);
    const frac = lambda - @floor(lambda);
    var out: [4]u32 = undefined;
    for (0..4) |i| {
        const fa: f32 = @bitCast(a[i]);
        const fb: f32 = @bitCast(b[i]);
        out[i] = @bitCast(fa * (1 - frac) + fb * frac);
    }
    return out;
}

fn topLevel(t: *WebGLTexture, face: usize) u32 {
    var lvl = t._base_level;
    while (lvl + 1 < objects.max_levels and lvl + 1 <= t._max_level and !t._images[face][lvl + 1].isEmpty()) lvl += 1;
    return lvl;
}

/// ES 3.0 table 3.21: the face and (s, t) of a cube map direction.
/// The lambda of an implicit lookup: 0 outside a quad run (lambda only
/// matters when minification and magnification filters differ).
fn implicitLod(b: *Bindings, t: *WebGLTexture, dim: glsl.SamplerDim, coord: [3]f32, face: usize) f32 {
    const lod = &b.lod;
    if (lod.mode == .off) return 0;
    const k = lod.calls;
    lod.calls += 1;
    if (k >= Lod.max_calls) return 0;
    // Cube lookups differ on the face the pixel's own direction picks.
    const c = if (dim == .cube) blk: {
        const s, const tc = faceCoords(coord, face);
        break :blk [3]f32{ s, tc, 0 };
    } else coord;
    if (lod.mode == .record) {
        lod.coords[lod.pixel][k] = c;
        return 0;
    }
    const base = &t._images[face][t._base_level];
    const size: [3]f32 = .{ @floatFromInt(base.width), @floatFromInt(base.height), @floatFromInt(base.depth) };
    const dims: usize = switch (dim) {
        .tex3d => 3,
        else => 2,
    };
    if (dim == .cube) {
        // The quad's other directions, on this face.
        for (0..4) |i| {
            if (k >= lod.counts[i]) return 0;
        }
    }
    const r = lod.rho(k, size, dims) orelse return 0;
    if (r <= 0) return -std.math.inf(f32);
    return std.math.log2(r);
}

/// The face a direction points at, in TEXTURE_CUBE_MAP_POSITIVE_X order.
fn cubeFace(d: [3]f32) usize {
    const ax = @abs(d[0]);
    const ay = @abs(d[1]);
    const az = @abs(d[2]);
    if (ax >= ay and ax >= az) return if (d[0] >= 0) 0 else 1;
    if (ay >= az) return if (d[1] >= 0) 2 else 3;
    return if (d[2] >= 0) 4 else 5;
}

/// A direction's (s, t) on a face (GL ES 3.0 table 3.21).
fn faceCoords(d: [3]f32, face: usize) struct { f32, f32 } {
    const sc: f32, const tc: f32, const ma: f32 = switch (face) {
        0 => .{ -d[2], -d[1], d[0] },
        1 => .{ d[2], -d[1], -d[0] },
        2 => .{ d[0], d[2], d[1] },
        3 => .{ d[0], -d[2], -d[1] },
        4 => .{ d[0], -d[1], d[2] },
        else => .{ -d[0], -d[1], -d[2] },
    };
    if (ma == 0) return .{ 0.5, 0.5 };
    return .{ (sc / @abs(ma) + 1) * 0.5, (tc / @abs(ma) + 1) * 0.5 };
}

fn wrapIndex(i: i64, n: u32, mode: u32) ?u32 {
    const size: i64 = n;
    return switch (mode) {
        gl.REPEAT => @intCast(@mod(i, size)),
        gl.MIRRORED_REPEAT => blk: {
            const period = 2 * size;
            const m = @mod(i, period);
            break :blk @intCast(if (m < size) m else period - 1 - m);
        },
        else => @intCast(std.math.clamp(i, 0, size - 1)),
    };
}

/// A shadow sampler's comparison: each texel gives 1 or 0 instead of its
/// depth, and those are what is filtered.
const Compare = struct {
    func: u32,
    ref: f32,

    fn passes(self: Compare, depth: f32) bool {
        return switch (self.func) {
            gl.NEVER => false,
            gl.LESS => self.ref < depth,
            gl.EQUAL => self.ref == depth,
            gl.LEQUAL => self.ref <= depth,
            gl.GREATER => self.ref > depth,
            gl.NOTEQUAL => self.ref != depth,
            gl.GEQUAL => self.ref >= depth,
            else => true,
        };
    }
};

fn texelBits(img: *const Image, cmp: ?Compare, x: u32, y: u32, z: u32) [4]u32 {
    const bits = img.fetch(img.index(x, y, z));
    const c = cmp orelse return bits;
    return @splat(@bitCast(@as(f32, if (c.passes(@bitCast(bits[0]))) 1 else 0)));
}

fn filterLevel(img: *const Image, cmp: ?Compare, dim: glsl.SamplerDim, c: [3]f32, linear: bool, wrap: [3]u32) [4]u32 {
    if (img.isEmpty()) return black;
    const w: f32 = @floatFromInt(img.width);
    const h: f32 = @floatFromInt(img.height);
    const layered = dim == .tex2d_array;
    const z_layer: u32 = if (layered) @intFromFloat(std.math.clamp(@floor(c[2] + 0.5), 0, @as(f32, @floatFromInt(img.depth - 1)))) else 0;
    const is_3d = dim == .tex3d;
    const d: f32 = @floatFromInt(img.depth);
    if (!linear) {
        const x = wrapIndex(floorInt(c[0] * w), img.width, wrap[0]).?;
        const y = wrapIndex(floorInt(c[1] * h), img.height, wrap[1]).?;
        const z = if (is_3d) wrapIndex(floorInt(c[2] * d), img.depth, wrap[2]).? else z_layer;
        return texelBits(img, cmp, x, y, z);
    }
    const u = c[0] * w - 0.5;
    const v = c[1] * h - 0.5;
    const iu = floorInt(u);
    const iv = floorInt(v);
    const a = u - @floor(u);
    const b = v - @floor(v);
    const x0 = wrapIndex(iu, img.width, wrap[0]).?;
    const x1 = wrapIndex(iu + 1, img.width, wrap[0]).?;
    const y0 = wrapIndex(iv, img.height, wrap[1]).?;
    const y1 = wrapIndex(iv + 1, img.height, wrap[1]).?;
    if (!is_3d) {
        return lerp2(texelBits(img, cmp, x0, y0, z_layer), texelBits(img, cmp, x1, y0, z_layer), texelBits(img, cmp, x0, y1, z_layer), texelBits(img, cmp, x1, y1, z_layer), a, b);
    }
    const r = c[2] * d - 0.5;
    const ir = floorInt(r);
    const g = r - @floor(r);
    const z0 = wrapIndex(ir, img.depth, wrap[2]).?;
    const z1 = wrapIndex(ir + 1, img.depth, wrap[2]).?;
    const p0 = lerp2(texelBits(img, cmp, x0, y0, z0), texelBits(img, cmp, x1, y0, z0), texelBits(img, cmp, x0, y1, z0), texelBits(img, cmp, x1, y1, z0), a, b);
    const p1 = lerp2(texelBits(img, cmp, x0, y0, z1), texelBits(img, cmp, x1, y0, z1), texelBits(img, cmp, x0, y1, z1), texelBits(img, cmp, x1, y1, z1), a, b);
    var out: [4]u32 = undefined;
    for (0..4) |i| {
        const f0: f32 = @bitCast(p0[i]);
        const f1: f32 = @bitCast(p1[i]);
        out[i] = @bitCast(f0 * (1 - g) + f1 * g);
    }
    return out;
}

fn floorInt(v: f32) i64 {
    if (std.math.isNan(v)) return 0;
    return @intFromFloat(std.math.clamp(@floor(v), -1e15, 1e15));
}

fn lerp2(t00: [4]u32, t10: [4]u32, t01: [4]u32, t11: [4]u32, a: f32, b: f32) [4]u32 {
    var out: [4]u32 = undefined;
    for (0..4) |i| {
        const c00: f32 = @bitCast(t00[i]);
        const c10: f32 = @bitCast(t10[i]);
        const c01: f32 = @bitCast(t01[i]);
        const c11: f32 = @bitCast(t11[i]);
        const top = c00 * (1 - a) + c10 * a;
        const bottom = c01 * (1 - a) + c11 * a;
        out[i] = @bitCast(top * (1 - b) + bottom * b);
    }
    return out;
}

fn fetch(ctx: *anyopaque, unit: u32, dim: glsl.SamplerDim, coord: [3]i32, lod: i32) [4]u32 {
    const t = lookup(ctx, unit, dim) orelse return .{ 0, 0, 0, 0 };
    if (lod < 0) return .{ 0, 0, 0, 0 };
    const lvl = t._base_level + @as(u32, @intCast(lod));
    if (lvl >= objects.max_levels) return .{ 0, 0, 0, 0 };
    const img = &t._images[0][lvl];
    if (coord[0] < 0 or coord[1] < 0 or coord[2] < 0) return .{ 0, 0, 0, 0 };
    const x: u32 = @intCast(coord[0]);
    const y: u32 = @intCast(coord[1]);
    const z: u32 = if (dim == .tex2d) 0 else @intCast(coord[2]);
    if (x >= img.width or y >= img.height or z >= img.depth) return .{ 0, 0, 0, 0 };
    return texelBits(img, null, x, y, z);
}

fn texSize(ctx: *anyopaque, unit: u32, dim: glsl.SamplerDim, lod: i32) [3]i32 {
    const t = lookup(ctx, unit, dim) orelse return .{ 0, 0, 0 };
    if (lod < 0) return .{ 0, 0, 0 };
    const lvl = t._base_level + @as(u32, @intCast(lod));
    if (lvl >= objects.max_levels) return .{ 0, 0, 0 };
    const img = &t._images[0][lvl];
    return .{ @intCast(img.width), @intCast(img.height), @intCast(img.depth) };
}
