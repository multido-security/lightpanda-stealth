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

//! drawArrays / drawElements: vertex fetch, the vertex shader, primitive
//! assembly, clipping, rasterization and the per-fragment operations.
//!
//! Triangles follow a top-left fill rule on a 1/256 pixel grid; varyings are
//! perspective-correct. On a multisampled target (an antialiased context's
//! drawing buffer) coverage, depth and stencil are per sample and the shader
//! runs once per pixel, at its center. Lines there are rectangles; without
//! samples a DDA (approximating diamond-exit), interpolated by the pixel
//! center's projection on the line. Points are squares of gl_PointSize. Where
//! Chrome's pixels depend on its GPU, they follow Chrome on Intel (Mesa,
//! ANGLE's GL backend), checked by tests/canvas/webgl_render.html.
//!
//! Triangles whose textures filter differently when minified are shaded by
//! 2x2 quads so implicit lookups get a level of detail (sampler.Lod).

const std = @import("std");
const limits = @import("limits.zig");

const gl = @import("gl.zig");
const glsl = @import("glsl.zig");
const Image = @import("Image.zig");
const State = @import("State.zig");
const objects = @import("objects.zig");
const texture = @import("texture.zig");
const sampler = @import("sampler.zig");
const multisample = @import("multisample.zig");
const feedback = @import("feedback.zig");

const Allocator = std.mem.Allocator;
const VertexAttrib = objects.VertexAttrib;

// Subpixel precision of vertex positions.
const subpixel_bits = 8;
const subpixel: f32 = 1 << subpixel_bits;
// Geometry beyond this many viewports away from the center is clipped.
const guard_band: f32 = 16;
// The largest point size (ALIASED_POINT_SIZE_RANGE).
pub const max_point_size: f32 = limits.current.max_point_size;
// The most vertices a draw processes (protection against huge counts).
const max_vertices = 1 << 22;

pub const Elements = struct {
    type: u32,
    offset: i64,
};

/// The checks every draw call starts with. Returns the program to draw with,
/// null if the draw must not happen (an error may have been recorded).
fn validate(s: *State, mode: u32, count: i32, instances: i32) ?*objects.WebGLProgram {
    if (s.lost) return null;
    const p = s.program orelse {
        s.setError(gl.INVALID_OPERATION);
        return null;
    };
    if (!p._link_status or p._linked == null) {
        s.setError(gl.INVALID_OPERATION);
        return null;
    }
    if (mode > gl.TRIANGLE_FAN) {
        s.setError(gl.INVALID_ENUM);
        return null;
    }
    if (count < 0 or instances < 0) {
        s.setError(gl.INVALID_VALUE);
        return null;
    }
    // WebGL: front and back stencil masks and references must agree.
    const f = s.stencil_front;
    const b = s.stencil_back;
    if (f.writemask != b.writemask or f.value_mask != b.value_mask or clampRef(f.ref) != clampRef(b.ref)) {
        s.setError(gl.INVALID_OPERATION);
        return null;
    }
    // An enabled attribute the program uses needs a buffer.
    const prog = p._linked.?;
    const va = s.vao();
    for (prog.attributes) |a| {
        for (0..a.type.columns()) |col| {
            const loc = a.location + col;
            if (loc >= objects.max_vertex_attribs) continue;
            const attr = &va.attribs[loc];
            if (attr.enabled and attr.buffer == null) {
                s.setError(gl.INVALID_OPERATION);
                return null;
            }
        }
    }
    if (feedbackLoop(s, p)) {
        s.setGlError(gl.INVALID_OPERATION);
        return null;
    }
    // A uniform block's buffer must hold all of it.
    for (prog.blocks, p._block_bindings) |*block, binding| {
        if (s.uniform_bindings[binding].bytes().len < block.size) {
            s.setError(gl.INVALID_OPERATION);
            return null;
        }
    }
    return p;
}

/// A texture the program samples that's also attached to the framebuffer
/// being drawn to (Chrome: "Feedback loop formed between Framebuffer and
/// active Texture").
fn feedbackLoop(s: *State, p: *objects.WebGLProgram) bool {
    const fb = s.draw_framebuffer orelse return false;
    const prog = p._linked.?;
    for (prog.uniforms) |u| {
        if (!u.type.isSampler()) continue;
        for (0..@max(u.array_len, 1)) |e| {
            const unit: u32 = p._uniforms[u.offset + e];
            if (unit >= State.max_texture_units) continue;
            const tex = unitTexture(&s.units[unit], u.type) orelse continue;
            for (texture.allAttachments(fb)) |a| switch (a.*) {
                .texture => |t| if (t.tex == tex and t.level >= tex._base_level and t.level <= tex._max_level) return true,
                else => {},
            };
        }
    }
    return false;
}

fn unitTexture(unit: *const State.TextureUnit, ty: glsl.Type) ?*objects.WebGLTexture {
    return switch (ty) {
        .sampler2D, .sampler2DShadow, .isampler2D, .usampler2D => unit.tex_2d,
        .samplerCube, .samplerCubeShadow, .isamplerCube, .usamplerCube => unit.cube,
        .sampler3D, .isampler3D, .usampler3D => unit.tex_3d,
        .sampler2DArray, .sampler2DArrayShadow, .isampler2DArray, .usampler2DArray => unit.tex_2d_array,
        else => null,
    };
}

fn clampRef(ref: i32) u8 {
    return @intCast(std.math.clamp(ref, 0, 255));
}

/// ANGLE_instanced_arrays (WebGL 1) needs an attribute that isn't instanced.
fn checkDivisors(s: *State, p: *objects.WebGLProgram) bool {
    if (s.isWebGL2()) return true;
    const prog = p._linked.?;
    const va = s.vao();
    for (prog.attributes) |a| {
        if (a.location < objects.max_vertex_attribs and va.attribs[a.location].divisor == 0) return true;
    }
    if (prog.attributes.len == 0) return true;
    s.setError(gl.INVALID_OPERATION);
    return false;
}

pub fn drawArrays(s: *State, mode: u32, first: i32, count: i32, instances: i32) !void {
    try s.sync();
    const p = validate(s, mode, count, instances) orelse return;
    if (first < 0) return s.setError(gl.INVALID_VALUE);
    if (!checkDivisors(s, p)) return;
    const captures = feedback.validate(s, mode, false, @intCast(count), @intCast(instances)) orelse return;
    const target = (try s.rasterTarget()) orelse return;
    if (count == 0 or instances == 0 or (s.rasterizer_discard and !captures)) return;
    try draw(s, p, target, mode, .{ .arrays = .{ .first = @intCast(first), .count = @intCast(count) } }, @intCast(instances));
}

pub fn drawElements(s: *State, mode: u32, count: i32, type_: u32, offset: i64, instances: i32) !void {
    try s.sync();
    const p = validate(s, mode, count, instances) orelse return;
    const size: u32 = switch (type_) {
        gl.UNSIGNED_BYTE => 1,
        gl.UNSIGNED_SHORT => 2,
        gl.UNSIGNED_INT => if (s.isWebGL2() or s.ext.element_index_uint) 4 else return s.setError(gl.INVALID_ENUM),
        else => return s.setError(gl.INVALID_ENUM),
    };
    if (offset < 0) return s.setError(gl.INVALID_VALUE);
    if (@mod(offset, size) != 0) return s.setError(gl.INVALID_OPERATION);
    const buffer = s.vao().element_buffer orelse return s.setError(gl.INVALID_OPERATION);
    if (!checkDivisors(s, p)) return;
    _ = feedback.validate(s, mode, true, 0, 0) orelse return;
    const target = (try s.rasterTarget()) orelse return;
    if (count == 0 or instances == 0 or s.rasterizer_discard) return;
    // Out of range indices are dropped (robust buffer access, no error).
    const data = buffer._data;
    const off: usize = @intCast(@min(offset, @as(i64, @intCast(data.len))));
    const available = (data.len - off) / size;
    const n: usize = @min(@as(usize, @intCast(count)), available);
    if (n == 0) return;
    try draw(s, p, target, mode, .{ .elements = .{ .bytes = data[off..][0 .. n * size], .size = size } }, @intCast(instances));
}

const Source = union(enum) {
    arrays: struct { first: u32, count: u32 },
    elements: struct { bytes: []const u8, size: u32 },

    fn count(self: Source) usize {
        return switch (self) {
            .arrays => |a| a.count,
            .elements => |e| e.bytes.len / e.size,
        };
    }

    fn index(self: Source, i: usize) u32 {
        return switch (self) {
            .arrays => |a| a.first +% @as(u32, @intCast(i)),
            .elements => |e| switch (e.size) {
                1 => e.bytes[i],
                2 => std.mem.readInt(u16, e.bytes[i * 2 ..][0..2], .little),
                else => std.mem.readInt(u32, e.bytes[i * 4 ..][0..4], .little),
            },
        };
    }

    // WebGL 2 always restarts primitives at the type's largest index.
    fn restartIndex(self: Source, webgl2: bool) ?u32 {
        if (!webgl2) return null;
        return switch (self) {
            .arrays => null,
            .elements => |e| switch (e.size) {
                1 => 0xFF,
                2 => 0xFFFF,
                else => 0xFFFFFFFF,
            },
        };
    }
};

/// A processed vertex: clip-space position and the vertex shader's varyings.
pub const Vert = struct {
    pos: [4]f32,
    point_size: f32,
    vary: []u32,
};

/// A vertex in window coordinates, ready for rasterization.
const WinVert = struct {
    x: f32,
    y: f32,
    z: f32,
    inv_w: f32,
    vary: []const u32,
};

const Output = struct {
    kind: glsl.Base,
};

const Raster = struct {
    s: *State,
    gpa: Allocator,
    prog: *const glsl.Program,
    uniforms: []const u32,
    exec: *glsl.Exec,
    target: State.Target,
    // The target's samples: where they are in a pixel, in subpixels.
    positions: []const [2]u8,
    // Each sample's depth in the current pixel.
    sample_z: [multisample.max_samples]f32 = undefined,
    // Where fragments may land: viewport ∩ scissor ∩ target.
    x0: i32,
    y0: i32,
    x1: i32,
    y1: i32,
    // Viewport transform.
    vp_x: f32,
    vp_y: f32,
    vp_hw: f32,
    vp_hh: f32,
    depth_near: f32,
    depth_far: f32,
    flat: []const bool,
    outputs: [objects.max_color_attachments]?glsl.Base,
    // Per fragment scratch.
    frag_vary: []u32,
    // Clipping scratch: vertices made by clipping.
    clip_pool: []u32,
    clip_used: usize = 0,
    // Set when implicit texture lookups need a level of detail: triangles
    // are then shaded by 2x2 quads.
    lod: ?*sampler.Lod = null,
    // EXT_clip_control: -1 for an upper left origin, and clip-space depth
    // from 0.
    flip: f32,
    zero_to_one: bool,

    fn varyingSlots(self: *const Raster) usize {
        return self.prog.varying_slots;
    }

    fn toWindow(self: *const Raster, v: Vert) WinVert {
        const inv_w = 1.0 / v.pos[3];
        const nx = v.pos[0] * inv_w;
        const ny = v.pos[1] * inv_w * self.flip;
        const nz = v.pos[2] * inv_w;
        const range = self.depth_far - self.depth_near;
        return .{
            .x = nx * self.vp_hw + (self.vp_x + self.vp_hw),
            .y = ny * self.vp_hh + (self.vp_y + self.vp_hh),
            .z = if (self.zero_to_one) nz * range + self.depth_near else nz * (range / 2) + (self.depth_near + self.depth_far) / 2,
            .inv_w = inv_w,
            .vary = v.vary,
        };
    }

    fn newClipVert(self: *Raster) ?[]u32 {
        const n = self.varyingSlots();
        if (self.clip_used + n > self.clip_pool.len) return null;
        const out = self.clip_pool[self.clip_used..][0..n];
        self.clip_used += n;
        return out;
    }
};

fn draw(s: *State, p: *objects.WebGLProgram, target: State.Target, mode: u32, source: Source, instances: u32) !void {
    const prog = p._linked.?;
    const gpa = s.gpa;

    var bindings = sampler.Bindings.init(s);
    var exec = try glsl.Exec.init(gpa, prog, bindings.sampler());
    defer exec.deinit();

    const n = @min(source.count(), max_vertices);
    const slots = prog.varying_slots;
    const verts = try gpa.alloc(Vert, n);
    defer gpa.free(verts);
    const vary_storage = try gpa.alloc(u32, n * slots);
    defer gpa.free(vary_storage);
    const frag_vary = try gpa.alloc(u32, slots);
    defer gpa.free(frag_vary);
    // A triangle clipped by 6 planes has at most 9 vertices; the clipper
    // makes at most 2 per plane.
    const clip_pool = try gpa.alloc(u32, slots * 16 + 1);
    defer gpa.free(clip_pool);
    const flat = try gpa.alloc(bool, slots);
    defer gpa.free(flat);
    for (flat, 0..) |*f, i| f.* = i < prog.varying_interp.len and prog.varying_interp[i] == .flat;

    var r: Raster = .{
        .s = s,
        .gpa = gpa,
        .prog = prog,
        .uniforms = p._uniforms,
        .exec = &exec,
        .target = target,
        .positions = multisample.positions(target.samples),
        .flip = if (s.clip_origin == gl.UPPER_LEFT_EXT) -1 else 1,
        .zero_to_one = s.clip_depth_mode == gl.ZERO_TO_ONE_EXT,
        .x0 = 0,
        .y0 = 0,
        .x1 = @intCast(target.width),
        .y1 = @intCast(target.height),
        .vp_x = @floatFromInt(s.viewport[0]),
        .vp_y = @floatFromInt(s.viewport[1]),
        .vp_hw = @as(f32, @floatFromInt(s.viewport[2])) / 2,
        .vp_hh = @as(f32, @floatFromInt(s.viewport[3])) / 2,
        .depth_near = s.depth_range[0],
        .depth_far = s.depth_range[1],
        .flat = flat,
        .outputs = @splat(null),
        .frag_vary = frag_vary,
        .clip_pool = clip_pool,
        .lod = if (bindings.needsLod()) &bindings.lod else null,
    };
    // Fragments stay in the viewport (the clip volume), scissor and target.
    r.x0 = @max(r.x0, s.viewport[0]);
    r.y0 = @max(r.y0, s.viewport[1]);
    r.x1 = @min(r.x1, s.viewport[0] +| s.viewport[2]);
    r.y1 = @min(r.y1, s.viewport[1] +| s.viewport[3]);
    if (s.scissor_test) {
        const b = s.scissor_box;
        r.x0 = @max(r.x0, b[0]);
        r.y0 = @max(r.y0, b[1]);
        r.x1 = @min(r.x1, b[0] +| b[2]);
        r.y1 = @min(r.y1, b[1] +| b[3]);
    }
    const f = s.feedback();
    const captures = f._active and !f._paused;
    const rasterizes = r.x0 < r.x1 and r.y0 < r.y1 and !s.rasterizer_discard;
    if (!rasterizes and !captures) return;

    for (prog.blocks, p._block_bindings) |*b, binding| b.read(s.uniform_bindings[binding].bytes(), p._uniforms);

    for (prog.outputs) |o| {
        const len = @max(o.array_len, 1);
        for (0..len) |k| {
            const loc = o.location + k;
            if (loc < objects.max_color_attachments) r.outputs[loc] = o.type.base();
        }
    }
    // ESSL 1.00 (gl_FragColor): a float output at location 0.
    if (prog.outputs.len == 0) r.outputs[0] = .float;

    const va = s.vao();
    const restart = source.restartIndex(s.isWebGL2());
    var instance: u32 = 0;
    while (instance < instances) : (instance += 1) {
        // The vertex shader, once per vertex (per index occurrence).
        var attribs: [objects.max_vertex_attribs][4]u32 = s.current_attrib;
        for (0..n) |i| {
            const index = source.index(i);
            verts[i].vary = vary_storage[i * slots ..][0..slots];
            if (restart != null and index == restart.?) {
                verts[i].pos = .{ 0, 0, 0, 0 };
                verts[i].point_size = 1;
                continue;
            }
            for (prog.attributes) |a| {
                for (0..a.type.columns()) |col| {
                    const loc = a.location + col;
                    if (loc >= objects.max_vertex_attribs) continue;
                    const attr = &va.attribs[loc];
                    if (!attr.enabled) {
                        attribs[loc] = s.current_attrib[loc];
                        continue;
                    }
                    const element = if (attr.divisor == 0) index else instance / attr.divisor;
                    attribs[loc] = fetchAttrib(attr, element);
                }
            }
            const in: glsl.VertexIn = .{
                .attribs = &attribs,
                .uniforms = p._uniforms,
                .vertex_id = @bitCast(index),
                .instance_id = @intCast(instance),
                .depth_range = s.depth_range,
            };
            var out: glsl.VertexOut = .{ .position = .{ 0, 0, 0, 1 }, .point_size = 1, .varyings = verts[i].vary };
            exec.runVertex(&in, &out);
            verts[i].pos = out.position;
            verts[i].point_size = out.point_size;
        }

        if (captures) feedback.capture(s, verts);
        if (!rasterizes) continue;

        // Primitive assembly, run by run (split at restart indices).
        var start: usize = 0;
        while (start < n) {
            var end = start;
            if (restart) |ri| {
                while (end < n and source.index(end) != ri) end += 1;
            } else end = n;
            try assemble(&r, mode, verts[start..end]);
            start = end + 1;
        }
    }
}

fn assemble(r: *Raster, mode: u32, v: []const Vert) !void {
    const n = v.len;
    switch (mode) {
        gl.POINTS => for (v) |p| point(r, p),
        gl.LINES => {
            var i: usize = 0;
            while (i + 1 < n) : (i += 2) line(r, v[i], v[i + 1]);
        },
        gl.LINE_STRIP, gl.LINE_LOOP => {
            if (n < 2) return;
            for (0..n - 1) |i| line(r, v[i], v[i + 1]);
            if (mode == gl.LINE_LOOP) line(r, v[n - 1], v[0]);
        },
        gl.TRIANGLES => {
            var i: usize = 0;
            while (i + 2 < n) : (i += 3) triangle(r, v[i], v[i + 1], v[i + 2]);
        },
        gl.TRIANGLE_STRIP => {
            if (n < 3) return;
            for (0..n - 2) |i| {
                if (i % 2 == 0) triangle(r, v[i], v[i + 1], v[i + 2]) else triangle(r, v[i + 1], v[i], v[i + 2]);
            }
        },
        gl.TRIANGLE_FAN => {
            if (n < 3) return;
            for (1..n - 1) |i| triangle(r, v[0], v[i], v[i + 1]);
        },
        else => {},
    }
}

// == Vertex fetch ==

fn typeSize(type_: u32) u32 {
    return switch (type_) {
        gl.BYTE, gl.UNSIGNED_BYTE => 1,
        gl.SHORT, gl.UNSIGNED_SHORT, gl.HALF_FLOAT => 2,
        else => 4,
    };
}

fn fbits(v: f32) u32 {
    return @bitCast(v);
}

fn fetchAttrib(a: *const VertexAttrib, element: u32) [4]u32 {
    const one: u32 = if (a.integer) 1 else fbits(1);
    var out: [4]u32 = .{ 0, 0, 0, one };
    const b = a.buffer orelse return out;
    const ts = typeSize(a.type);
    const packed_ = a.type == gl.INT_2_10_10_10_REV or a.type == gl.UNSIGNED_INT_2_10_10_10_REV;
    const elem_size: u64 = if (packed_) 4 else @as(u64, a.size) * ts;
    const stride: u64 = if (a.stride != 0) a.stride else elem_size;
    const off = @as(u64, a.offset) + @as(u64, element) * stride;
    // Out of range: robust buffer access reads zeros.
    if (off + elem_size > b._data.len) return out;
    const bytes = b._data[@intCast(off)..][0..@intCast(elem_size)];
    if (packed_) {
        const word = std.mem.readInt(u32, bytes[0..4], .little);
        const signed = a.type == gl.INT_2_10_10_10_REV;
        const widths = [4]u5{ 10, 10, 10, 2 };
        var shift: u5 = 0;
        for (0..4) |c| {
            const w = widths[c];
            const raw: u32 = (word >> shift) & ((@as(u32, 1) << w) - 1);
            shift +%= w;
            var v: f32 = undefined;
            if (signed) {
                const sh: u5 = @intCast(32 - @as(u32, w));
                const sv: i32 = @as(i32, @bitCast(raw << sh)) >> sh;
                const fv: f32 = @floatFromInt(sv);
                v = if (a.normalized) @max(fv / @as(f32, @floatFromInt((@as(i32, 1) << (w - 1)) - 1)), -1) else fv;
            } else {
                const fv: f32 = @floatFromInt(raw);
                v = if (a.normalized) fv / @as(f32, @floatFromInt((@as(u32, 1) << w) - 1)) else fv;
            }
            out[c] = fbits(v);
        }
        return out;
    }
    for (0..a.size) |c| {
        const p = bytes[c * ts ..];
        out[c] = switch (a.type) {
            gl.FLOAT => std.mem.readInt(u32, p[0..4], .little),
            gl.HALF_FLOAT => fbits(@floatCast(@as(f16, @bitCast(std.mem.readInt(u16, p[0..2], .little))))),
            gl.BYTE => convert(a, i8, @bitCast(p[0])),
            gl.UNSIGNED_BYTE => convert(a, u8, p[0]),
            gl.SHORT => convert(a, i16, std.mem.readInt(i16, p[0..2], .little)),
            gl.UNSIGNED_SHORT => convert(a, u16, std.mem.readInt(u16, p[0..2], .little)),
            gl.INT => convert(a, i32, std.mem.readInt(i32, p[0..4], .little)),
            gl.UNSIGNED_INT => convert(a, u32, std.mem.readInt(u32, p[0..4], .little)),
            else => 0,
        };
    }
    return out;
}

fn convert(a: *const VertexAttrib, comptime T: type, v: T) u32 {
    const info = @typeInfo(T).int;
    if (a.integer) {
        if (info.signedness == .signed) return @bitCast(@as(i32, v));
        return @as(u32, v);
    }
    const fv: f32 = @floatFromInt(v);
    if (!a.normalized) return fbits(fv);
    const max: f32 = @floatFromInt(std.math.maxInt(T));
    // ES 3 signed normalization: c / (2^(b-1) - 1), clamped at -1.
    if (info.signedness == .signed) return fbits(@max(fv / max, -1));
    return fbits(fv / max);
}

// == Clipping ==

const max_poly = 16;

const Poly = struct {
    v: [max_poly]Vert = undefined,
    n: usize = 0,
};

/// Distance to the clip plane `plane` (>= 0 inside).
fn planeDist(r: *const Raster, p: [4]f32, plane: usize) f32 {
    const w = p[3];
    return switch (plane) {
        // EXT_depth_clamp: none of the depth planes.
        0 => if (r.s.depth_clamp) 0 else if (r.zero_to_one) p[2] else w + p[2], // near: z >= -w
        1 => if (r.s.depth_clamp) 0 else w - p[2], // far: z <= w
        2 => guard_band * w + p[0],
        3 => guard_band * w - p[0],
        4 => guard_band * w + p[1],
        5 => guard_band * w - p[1],
        else => unreachable,
    };
}

fn lerpVert(r: *Raster, a: Vert, b: Vert, t: f32) ?Vert {
    const vary = r.newClipVert() orelse return null;
    for (vary, 0..) |*o, i| {
        if (r.flat[i]) {
            o.* = a.vary[i];
            continue;
        }
        const fa: f32 = @bitCast(a.vary[i]);
        const fb: f32 = @bitCast(b.vary[i]);
        o.* = @bitCast(fa + (fb - fa) * t);
    }
    var pos: [4]f32 = undefined;
    for (0..4) |c| pos[c] = a.pos[c] + (b.pos[c] - a.pos[c]) * t;
    return .{ .pos = pos, .point_size = a.point_size, .vary = vary };
}

fn insideAll(r: *const Raster, p: [4]f32) bool {
    for (0..6) |plane| {
        if (!(planeDist(r, p, plane) >= 0)) return false;
    }
    return true;
}

fn clipPoly(r: *Raster, poly: *Poly) void {
    for (0..6) |plane| {
        if (poly.n == 0) return;
        var out: Poly = .{};
        for (0..poly.n) |i| {
            const a = poly.v[i];
            const b = poly.v[(i + 1) % poly.n];
            const da = planeDist(r, a.pos, plane);
            const db = planeDist(r, b.pos, plane);
            if (da >= 0) {
                if (out.n < max_poly) {
                    out.v[out.n] = a;
                    out.n += 1;
                }
            }
            if ((da >= 0) != (db >= 0)) {
                const t = da / (da - db);
                if (out.n < max_poly) {
                    out.v[out.n] = lerpVert(r, a, b, t) orelse continue;
                    out.n += 1;
                }
            }
        }
        poly.* = out;
    }
}

fn hasNan(p: [4]f32) bool {
    for (p) |c| if (std.math.isNan(c) or std.math.isInf(c)) return true;
    return false;
}

// == Triangles ==

fn triangle(r: *Raster, a: Vert, b: Vert, c: Vert) void {
    if (hasNan(a.pos) or hasNan(b.pos) or hasNan(c.pos)) return;
    r.clip_used = 0;
    var poly: Poly = .{};
    poly.v[0] = a;
    poly.v[1] = b;
    poly.v[2] = c;
    poly.n = 3;
    if (!(insideAll(r, a.pos) and insideAll(r, b.pos) and insideAll(r, c.pos))) clipPoly(r, &poly);
    if (poly.n < 3) return;

    var win: [max_poly]WinVert = undefined;
    for (0..poly.n) |i| win[i] = r.toWindow(poly.v[i]);

    // Facing from the whole polygon's signed area (window coordinates).
    var area: f64 = 0;
    for (0..poly.n) |i| {
        const p = win[i];
        const q = win[(i + 1) % poly.n];
        area += @as(f64, p.x) * q.y - @as(f64, q.x) * p.y;
    }
    if (area == 0 or std.math.isNan(area)) return;
    // Facing doesn't follow the clip origin.
    const ccw = (area > 0) == (r.flip > 0);
    const front = ccw == (r.s.front_face == gl.CCW);
    if (r.s.cull_face) {
        switch (r.s.cull_face_mode) {
            gl.FRONT => if (front) return,
            gl.BACK => if (!front) return,
            else => return,
        }
    }
    // The provoking vertex (flat varyings) is the triangle's last.
    const provoking = c.vary;
    const offset = r.s.polygon_offset_fill;
    for (1..poly.n - 1) |i| fill(r, win[0], win[i], win[i + 1], front, provoking, offset);
}

const Fixed = struct { x: i64, y: i64 };

fn snap(v: WinVert) Fixed {
    return .{
        .x = @intFromFloat(@round(@as(f64, v.x) * subpixel)),
        .y = @intFromFloat(@round(@as(f64, v.y) * subpixel)),
    };
}

/// Whether pixels exactly on the edge a→b belong to the triangle (the
/// edge function is normalized to be positive inside).
fn topLeft(dx: i64, dy: i64) bool {
    // The GPU's top-left rule, in framebuffer memory order (row 0 first).
    return dy < 0 or (dy == 0 and dx > 0);
}

fn fill(r: *Raster, v0: WinVert, v1_: WinVert, v2_: WinVert, front: bool, provoking: []const u32, polygon_offset: bool) void {
    if (!(std.math.isFinite(v0.x) and std.math.isFinite(v1_.x) and std.math.isFinite(v2_.x) and std.math.isFinite(v0.y) and std.math.isFinite(v1_.y) and std.math.isFinite(v2_.y))) return;
    var v1 = v1_;
    var v2 = v2_;
    var p0 = snap(v0);
    var p1 = snap(v1);
    var p2 = snap(v2);
    var area = (p1.x - p0.x) * (p2.y - p0.y) - (p1.y - p0.y) * (p2.x - p0.x);
    if (area == 0) return;
    if (area < 0) {
        // Make the triangle counter-clockwise.
        std.mem.swap(WinVert, &v1, &v2);
        std.mem.swap(Fixed, &p1, &p2);
        area = -area;
    }
    _ = &p0;

    const min_x = @min(p0.x, p1.x, p2.x);
    const max_x = @max(p0.x, p1.x, p2.x);
    const min_y = @min(p0.y, p1.y, p2.y);
    const max_y = @max(p0.y, p1.y, p2.y);
    const half = @as(i64, 1) << (subpixel_bits - 1);
    // Pixels whose centers are in the bounding box, or any of it with samples.
    const reach = if (r.target.samples > 1) half else 0;
    var bx0: i64 = @divFloor(min_x - half - reach + (@as(i64, 1) << subpixel_bits) - 1, @as(i64, 1) << subpixel_bits);
    var by0: i64 = @divFloor(min_y - half - reach + (@as(i64, 1) << subpixel_bits) - 1, @as(i64, 1) << subpixel_bits);
    var bx1: i64 = @divFloor(max_x - half + reach, @as(i64, 1) << subpixel_bits) + 1;
    var by1: i64 = @divFloor(max_y - half + reach, @as(i64, 1) << subpixel_bits) + 1;
    bx0 = @max(bx0, r.x0);
    by0 = @max(by0, r.y0);
    bx1 = @min(bx1, r.x1);
    by1 = @min(by1, r.y1);
    if (bx0 >= bx1 or by0 >= by1) return;

    // Edge functions: e0 is opposite v0 (edge v1→v2), etc.
    const E = struct {
        a: i64,
        b: i64,
        c: i64,
        bias: i64,
        fn init(pa: Fixed, pb: Fixed) @This() {
            const dx = pb.x - pa.x;
            const dy = pb.y - pa.y;
            // E(p) = dx*(p.y - pa.y) - dy*(p.x - pa.x) = a*p.x + b*p.y + c
            return .{ .a = -dy, .b = dx, .c = dy * pa.x - dx * pa.y, .bias = if (topLeft(dx, dy)) 0 else -1 };
        }
        fn at(self: @This(), x: i64, y: i64) i64 {
            return self.a * x + self.b * y + self.c;
        }
    };
    const e0 = E.init(p1, p2);
    const e1 = E.init(p2, p0);
    const e2 = E.init(p0, p1);
    const area_f: f32 = @floatFromInt(area);

    // Depth slope, for polygon offset.
    var offset: f32 = 0;
    if (polygon_offset) {
        const ax = v1.x - v0.x;
        const ay = v1.y - v0.y;
        const bx = v2.x - v0.x;
        const by = v2.y - v0.y;
        const az = v1.z - v0.z;
        const bz = v2.z - v0.z;
        const det = ax * by - ay * bx;
        if (det != 0) {
            const dzdx = (az * by - ay * bz) / det;
            const dzdy = (ax * bz - az * bx) / det;
            const m = @max(@abs(dzdx), @abs(dzdy));
            offset = r.s.polygon_offset_factor * m + r.s.polygon_offset_units * depthUnit(r);
        } else {
            offset = r.s.polygon_offset_units * depthUnit(r);
        }
        const limit = r.s.polygon_offset_clamp;
        if (limit > 0) offset = @min(offset, limit) else if (limit < 0) offset = @max(offset, limit);
    }

    var tri: Tri = .{
        .v = .{ v0, v1, v2 },
        .e = .{ .{ .a = e0.a, .b = e0.b, .c = e0.c, .bias = e0.bias }, .{ .a = e1.a, .b = e1.b, .c = e1.c, .bias = e1.bias }, .{ .a = e2.a, .b = e2.b, .c = e2.c, .bias = e2.bias } },
        .area = area_f,
        .offset = offset,
        .provoking = provoking,
    };
    tri.setSamples(r);
    if (r.lod) |lod| return fillQuads(r, &tri, lod, .{ bx0, by0, bx1, by1 }, front);
    var py: i64 = by0;
    while (py < by1) : (py += 1) {
        var px: i64 = bx0;
        while (px < bx1) : (px += 1) {
            const w = tri.weights(px, py);
            const mask = tri.coverage(r, w);
            if (mask == 0) continue;
            const at = interpolate(r, &tri, w);
            fragment(r, @intCast(px), @intCast(py), mask, at.z, at.inv_w, front, .{ 0.5, 0.5 });
        }
    }
}

/// A triangle set up for rasterization: window-space vertices (CCW), edge
/// functions in subpixels.
const Tri = struct {
    const Edge = struct {
        a: i64,
        b: i64,
        c: i64,
        bias: i64,
    };
    v: [3]WinVert,
    e: [3]Edge,
    area: f32,
    // Polygon offset.
    offset: f32,
    provoking: []const u32,
    // From a pixel center's weights to each sample's, and the largest of
    // these steps by edge.
    steps: [multisample.max_samples][3]i64 = undefined,
    reach: [3]i64 = @splat(0),

    fn setSamples(self: *Tri, r: *const Raster) void {
        if (r.target.samples <= 1) return;
        for (r.positions, 0..) |p, k| {
            for (&self.steps[k], &self.reach, self.e) |*step, *reach, e| {
                step.* = (e.a * (@as(i64, p[0]) - 8) + e.b * (@as(i64, p[1]) - 8)) * (1 << (subpixel_bits - 4));
                reach.* = @max(reach.*, @as(i64, @intCast(@abs(step.*))));
            }
        }
    }

    /// The samples covered in the pixel with these weights at its center, a
    /// bit each. Sets their depths too.
    fn coverage(self: *const Tri, r: *Raster, w: [3]i64) u32 {
        if (r.target.samples <= 1) return @intFromBool(self.covers(w));
        var all = true;
        for (w, self.e, self.reach) |v, e, reach| {
            if (v + e.bias + reach < 0) return 0;
            all = all and v + e.bias - reach >= 0;
        }
        const wants_depth = r.s.depth_test and r.target.depth != null;
        var mask: u32 = 0;
        for (0..r.positions.len) |k| {
            var at = w;
            for (&at, self.steps[k]) |*v, step| v.* += step;
            if (!all and !self.covers(at)) continue;
            mask |= @as(u32, 1) << @intCast(k);
            if (wants_depth) r.sample_z[k] = self.depthAt(at);
        }
        return mask;
    }

    fn depthAt(self: *const Tri, w: [3]i64) f32 {
        const l0 = @as(f32, @floatFromInt(w[0])) / self.area;
        const l1 = @as(f32, @floatFromInt(w[1])) / self.area;
        const l2 = @as(f32, @floatFromInt(w[2])) / self.area;
        return l0 * self.v[0].z + l1 * self.v[1].z + l2 * self.v[2].z + self.offset;
    }

    fn weights(self: *const Tri, px: i64, py: i64) [3]i64 {
        const step: i64 = @as(i64, 1) << subpixel_bits;
        const half = step >> 1;
        const cx = px * step + half;
        const cy = py * step + half;
        var w: [3]i64 = undefined;
        for (&w, self.e) |*o, e| o.* = e.a * cx + e.b * cy + e.c;
        return w;
    }

    fn covers(self: *const Tri, w: [3]i64) bool {
        for (w, self.e) |v, e| if (v + e.bias < 0) return false;
        return true;
    }
};

const Interpolated = struct { z: f32, inv_w: f32 };

/// Sets r.frag_vary at a pixel, perspective-correct, from its edge weights
/// (outside the triangle for a quad's helper pixels).
fn interpolate(r: *Raster, t: *const Tri, w: [3]i64) Interpolated {
    const v0 = t.v[0];
    const v1 = t.v[1];
    const v2 = t.v[2];
    const l0 = @as(f32, @floatFromInt(w[0])) / t.area;
    const l1 = @as(f32, @floatFromInt(w[1])) / t.area;
    const l2 = @as(f32, @floatFromInt(w[2])) / t.area;
    const z = t.depthAt(w);
    const b0 = l0 * v0.inv_w;
    const b1 = l1 * v1.inv_w;
    const b2 = l2 * v2.inv_w;
    const inv_w = b0 + b1 + b2;
    const k0 = b0 / inv_w;
    const k1 = b1 / inv_w;
    const k2 = b2 / inv_w;
    for (r.frag_vary, 0..) |*o, i| {
        if (r.flat[i]) {
            o.* = t.provoking[i];
            continue;
        }
        const f0: f32 = @bitCast(v0.vary[i]);
        const f1: f32 = @bitCast(v1.vary[i]);
        const f2: f32 = @bitCast(v2.vary[i]);
        o.* = @bitCast(k0 * f0 + k1 * f1 + k2 * f2);
    }
    return .{ .z = z, .inv_w = inv_w };
}

/// Shades by aligned 2x2 quads: first every pixel of the quad, helpers
/// included, records its texture coordinates; then the covered pixels run
/// with levels of detail from the quad's differences.
fn fillQuads(r: *Raster, t: *const Tri, lod: *sampler.Lod, box: [4]i64, front: bool) void {
    defer lod.mode = .off;
    var qy = box[1] & ~@as(i64, 1);
    while (qy < box[3]) : (qy += 2) {
        var qx = box[0] & ~@as(i64, 1);
        while (qx < box[2]) : (qx += 2) {
            var w: [4][3]i64 = undefined;
            var inside: [4]u32 = undefined;
            var depths: [4][multisample.max_samples]f32 = undefined;
            var any = false;
            for (0..4) |i| {
                const px = qx + @as(i64, @intCast(i % 2));
                const py = qy + @as(i64, @intCast(i / 2));
                w[i] = t.weights(px, py);
                const in_box = px >= box[0] and px < box[2] and py >= box[1] and py < box[3];
                inside[i] = if (in_box) t.coverage(r, w[i]) else 0;
                depths[i] = r.sample_z;
                any = any or inside[i] != 0;
            }
            if (!any) continue;
            lod.mode = .record;
            for (0..4) |i| {
                lod.begin(@intCast(i));
                const at = interpolate(r, t, w[i]);
                shade(r, qx + @as(i64, @intCast(i % 2)), qy + @as(i64, @intCast(i / 2)), at, front);
                lod.end();
            }
            lod.mode = .apply;
            for (0..4) |i| {
                if (inside[i] == 0) continue;
                r.sample_z = depths[i];
                lod.begin(@intCast(i));
                const at = interpolate(r, t, w[i]);
                fragment(r, @intCast(qx + @as(i64, @intCast(i % 2))), @intCast(qy + @as(i64, @intCast(i / 2))), inside[i], at.z, at.inv_w, front, .{ 0.5, 0.5 });
            }
        }
    }
}

/// Runs the fragment shader for its texture lookups only.
fn shade(r: *Raster, x: i64, y: i64, at: Interpolated, front: bool) void {
    const in: glsl.FragmentIn = .{
        .varyings = r.frag_vary,
        .frag_coord = .{ @as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5, at.z, at.inv_w },
        .front_facing = front,
        .uniforms = r.uniforms,
        .depth_range = r.s.depth_range,
    };
    var out: glsl.FragmentOut = .{};
    _ = r.exec.runFragment(&in, &out);
}

fn depthUnit(r: *const Raster) f32 {
    const d = r.target.depth orelse return 1.0 / 16777216.0;
    return switch (d.image.format.depth_bits) {
        16 => 1.0 / 65536.0,
        24 => 1.0 / 16777216.0,
        else => 1.0 / 8388608.0,
    };
}

// == Points ==

fn point(r: *Raster, v: Vert) void {
    if (hasNan(v.pos)) return;
    // Like Chrome, a point is clipped by depth only: one centered off the
    // side of the viewport still draws the part that's on it.
    const p = v.pos;
    const w = p[3];
    if (!(w > 0) or !(planeDist(r, p, 0) >= 0) or !(planeDist(r, p, 1) >= 0)) return;
    if (@abs(p[0]) > w * guard_band or @abs(p[1]) > w * guard_band) return;
    var wv = r.toWindow(v);
    // The center is on the subpixel grid, like triangle vertices.
    wv.x = @floatCast(@round(@as(f64, wv.x) * subpixel) / subpixel);
    wv.y = @floatCast(@round(@as(f64, wv.y) * subpixel) / subpixel);
    // Chrome draws the size the shader asks for below 1 too (0.5 covers no
    // pixel center).
    const size = std.math.clamp(if (std.math.isNan(v.point_size)) 1 else v.point_size, 0, max_point_size);
    if (!(size > 0)) return;
    const left = wv.x - size / 2;
    const bottom = wv.y - size / 2;
    const inv_size = 1 / size;
    if (r.target.samples > 1) return samplePoint(r, v, wv, left, bottom, size);
    // Pixels whose centers are in (left, left + size] x [bottom, bottom + size),
    // as Chrome draws them.
    const x0: i32 = @intFromFloat(@max(@floor(left - 0.5) + 1, @as(f32, @floatFromInt(r.x0))));
    const y0: i32 = @intFromFloat(@max(@ceil(bottom - 0.5), @as(f32, @floatFromInt(r.y0))));
    const x1: i32 = @intFromFloat(@min(@floor(left + size - 0.5) + 1, @as(f32, @floatFromInt(r.x1))));
    const y1: i32 = @intFromFloat(@min(@ceil(bottom + size - 0.5), @as(f32, @floatFromInt(r.y1))));
    var y = y0;
    while (y < y1) : (y += 1) {
        var x = x0;
        while (x < x1) : (x += 1) {
            const cx = @as(f32, @floatFromInt(x)) + 0.5;
            const cy = @as(f32, @floatFromInt(y)) + 0.5;
            // gl_PointCoord's origin is the upper left.
            const pc: [2]f32 = .{ (cx - left) * inv_size, 1 - (cy - bottom) * inv_size };
            @memcpy(r.frag_vary, v.vary);
            fragment(r, @intCast(x), @intCast(y), 1, wv.z, wv.inv_w, true, pc);
        }
    }
}

/// A point on a multisampled target: the samples in the same square.
fn samplePoint(r: *Raster, v: Vert, wv: WinVert, left: f32, bottom: f32, size: f32) void {
    const x0: i32 = @intFromFloat(@max(@floor(left), @as(f32, @floatFromInt(r.x0))));
    const y0: i32 = @intFromFloat(@max(@floor(bottom), @as(f32, @floatFromInt(r.y0))));
    const x1: i32 = @intFromFloat(@min(@floor(left + size) + 1, @as(f32, @floatFromInt(r.x1))));
    const y1: i32 = @intFromFloat(@min(@floor(bottom + size) + 1, @as(f32, @floatFromInt(r.y1))));
    @memset(&r.sample_z, wv.z);
    var y = y0;
    while (y < y1) : (y += 1) {
        var x = x0;
        while (x < x1) : (x += 1) {
            const px: f32 = @floatFromInt(x);
            const py: f32 = @floatFromInt(y);
            var mask: u32 = 0;
            for (r.positions, 0..) |p, k| {
                const sx = px + @as(f32, @floatFromInt(p[0])) / 16;
                const sy = py + @as(f32, @floatFromInt(p[1])) / 16;
                if (sx > left and sx <= left + size and sy >= bottom and sy < bottom + size) mask |= @as(u32, 1) << @intCast(k);
            }
            if (mask == 0) continue;
            const pc: [2]f32 = .{ (px + 0.5 - left) / size, 1 - (py + 0.5 - bottom) / size };
            @memcpy(r.frag_vary, v.vary);
            fragment(r, @intCast(x), @intCast(y), mask, wv.z, wv.inv_w, true, pc);
        }
    }
}

// == Lines ==

fn clipLine(r: *Raster, a_: Vert, b_: Vert) ?[2]Vert {
    var a = a_;
    var b = b_;
    for (0..6) |plane| {
        const da = planeDist(r, a.pos, plane);
        const db = planeDist(r, b.pos, plane);
        if (da < 0 and db < 0) return null;
        if (da < 0) {
            a = lerpVert(r, a, b, da / (da - db)) orelse return null;
        } else if (db < 0) {
            b = lerpVert(r, a, b, da / (da - db)) orelse return null;
        }
    }
    return .{ a, b };
}

fn line(r: *Raster, a: Vert, b: Vert) void {
    if (hasNan(a.pos) or hasNan(b.pos)) return;
    r.clip_used = 0;
    const provoking = b.vary;
    const ends = clipLine(r, a, b) orelse return;
    const p0 = r.toWindow(ends[0]);
    const p1 = r.toWindow(ends[1]);
    const dx = p1.x - p0.x;
    const dy = p1.y - p0.y;
    if (dx == 0 and dy == 0) return;
    const width = std.math.clamp(r.s.line_width, 1, limits.current.max_line_width);
    if (r.target.samples > 1) return rectLine(r, p0, p1, dx, dy, width, provoking);
    // A wide line is that many pixels across the minor axis.
    const across: i32 = @intFromFloat(@max(1, @round(width)));
    const x_major = @abs(dx) >= @abs(dy);
    const major0 = if (x_major) p0.x else p0.y;
    const major1 = if (x_major) p1.x else p1.y;
    const len = major1 - major0;
    // Pixel centers along the major axis from the start (inclusive) to the
    // end (exclusive).
    var i: i32 = undefined;
    var last: i32 = undefined;
    if (len > 0) {
        i = @intFromFloat(@ceil(major0 - 0.5));
        last = @as(i32, @intFromFloat(@ceil(major1 - 0.5))) - 1;
    } else {
        i = @as(i32, @intFromFloat(@floor(major1 - 0.5))) + 1;
        last = @intFromFloat(@floor(major0 - 0.5));
    }
    const len2 = dx * dx + dy * dy;
    while (i <= last) : (i += 1) {
        const c = @as(f32, @floatFromInt(i)) + 0.5;
        const minor = if (x_major) p0.y + dy * ((c - major0) / len) else p0.x + dx * ((c - major0) / len);
        // On a pixel edge, the pixel below or to the left (Chrome).
        const first = @as(i32, @intFromFloat(@ceil(minor - @as(f32, @floatFromInt(across - 1)) / 2))) - 1;
        var m = first;
        while (m < first + across) : (m += 1) {
            const x = if (x_major) i else m;
            const y = if (x_major) m else i;
            if (x < r.x0 or x >= r.x1 or y < r.y0 or y >= r.y1) continue;
            // The pixel center projected on the line (ES 3.0 eq. 3.7).
            const cx = @as(f32, @floatFromInt(x)) + 0.5;
            const cy = @as(f32, @floatFromInt(y)) + 0.5;
            const t = ((cx - p0.x) * dx + (cy - p0.y) * dy) / len2;
            // Perspective-correct interpolation along the line.
            const b0 = (1 - t) * p0.inv_w;
            const b1 = t * p1.inv_w;
            const inv_w = b0 + b1;
            const k0 = b0 / inv_w;
            const k1 = b1 / inv_w;
            for (r.frag_vary, 0..) |*o, k| {
                if (r.flat[k]) {
                    o.* = provoking[k];
                    continue;
                }
                const f0: f32 = @bitCast(p0.vary[k]);
                const f1: f32 = @bitCast(p1.vary[k]);
                o.* = @bitCast(k0 * f0 + k1 * f1);
            }
            const z = p0.z + (p1.z - p0.z) * t;
            fragment(r, @intCast(x), @intCast(y), 1, z, inv_w, true, .{ 0.5, 0.5 });
        }
    }
}

/// A line on a multisampled target: a rectangle around it.
fn rectLine(r: *Raster, a: WinVert, b: WinVert, dx: f32, dy: f32, width: f32, provoking: []const u32) void {
    const scale = width / 2 / @sqrt(dx * dx + dy * dy);
    const nx = -dy * scale;
    const ny = dx * scale;
    var v: [4]WinVert = .{ a, a, b, b };
    for (&v, [4]f32{ 1, -1, -1, 1 }) |*p, side| {
        p.x += nx * side;
        p.y += ny * side;
    }
    fill(r, v[0], v[1], v[2], true, provoking, false);
    fill(r, v[0], v[2], v[3], true, provoking, false);
}

// == Per-fragment operations ==

fn compare(func: u32, a: anytype, b: @TypeOf(a)) bool {
    return switch (func) {
        gl.NEVER => false,
        gl.LESS => a < b,
        gl.EQUAL => a == b,
        gl.LEQUAL => a <= b,
        gl.GREATER => a > b,
        gl.NOTEQUAL => a != b,
        gl.GEQUAL => a >= b,
        else => true,
    };
}

fn stencilOp(op: u32, v: u8, ref: u8) u8 {
    return switch (op) {
        gl.ZERO => 0,
        gl.REPLACE => ref,
        gl.INCR => if (v == 255) 255 else v + 1,
        gl.DECR => if (v == 0) 0 else v - 1,
        gl.INVERT => ~v,
        gl.INCR_WRAP => v +% 1,
        gl.DECR_WRAP => v -% 1,
        else => v,
    };
}

/// The first samples of `n` that a coverage value covers.
fn coverageMask(value: f32, n: u32) u32 {
    const covered: u32 = @intFromFloat(@floor(std.math.clamp(if (std.math.isNan(value)) 0 else value, 0, 1) * @as(f32, @floatFromInt(n)) + 0.5));
    return (@as(u32, 1) << @intCast(covered)) - 1;
}

/// Shades a pixel at its center and gives the color to those of its samples
/// in `coverage` (a bit each) that pass the tests.
fn fragment(r: *Raster, x: u32, y: u32, coverage: u32, center_z: f32, inv_w: f32, front: bool, point_coord: [2]f32) void {
    const s = r.s;
    const t = &r.target;
    const samples = t.samples;
    var mask = coverage;
    if (samples > 1 and s.sample_coverage) {
        const covered = coverageMask(s.sample_coverage_value, samples);
        mask &= if (s.sample_coverage_invert) ~covered else covered;
        if (mask == 0) return;
    } else if (samples == 1) r.sample_z[0] = center_z;

    const depth_min = @min(r.depth_near, r.depth_far);
    const depth_max = @max(r.depth_near, r.depth_far);
    const z = clampDepth(center_z, depth_min, depth_max);

    const stencil_layer = if (s.stencil_test) t.stencil else null;
    const depth_layer = if (s.depth_test) t.depth else null;
    const face = if (front) &s.stencil_front else &s.stencil_back;
    const writemask: u8 = @truncate(face.writemask);
    const ref = clampRef(face.ref);

    var stencil_values: [multisample.max_samples]u8 = undefined;
    var stencil_pass = mask;
    if (stencil_layer) |l| {
        const base = l.offset() + idx(l, x, y);
        const m: u8 = @truncate(face.value_mask);
        var bits = mask;
        while (bits != 0) : (bits &= bits - 1) {
            const k = @ctz(bits);
            const v = l.image.loadStencil(base + k * l.plane());
            stencil_values[k] = v;
            if (!compare(face.func, ref & m, v & m)) stencil_pass &= ~(@as(u32, 1) << @intCast(k));
        }
    }
    if (depth_layer != null) {
        var bits = mask;
        while (bits != 0) : (bits &= bits - 1) {
            const k = @ctz(bits);
            r.sample_z[k] = clampDepth(r.sample_z[k], depth_min, depth_max);
        }
    }
    // Skip the shader when tests fail and nothing would be updated.
    if (!r.prog.writes_frag_depth) {
        const passed = depthPass(r, depth_layer, x, y, stencil_pass);
        const updates = stencil_layer != null and writemask != 0;
        const fails = stencil_pass != mask and updates and face.fail != gl.KEEP;
        const zfails = passed != stencil_pass and updates and face.zfail != gl.KEEP;
        if (passed == 0 and !fails and !zfails) return;
    }

    const in: glsl.FragmentIn = .{
        .varyings = r.frag_vary,
        .frag_coord = .{ @as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5, z, inv_w },
        .front_facing = front,
        .point_coord = point_coord,
        .uniforms = r.uniforms,
        .depth_range = s.depth_range,
    };
    var out: glsl.FragmentOut = .{};
    if (!r.exec.runFragment(&in, &out)) return;
    if (out.depth) |d| @memset(&r.sample_z, std.math.clamp(if (std.math.isNan(d)) 0 else d, 0, 1));
    if (samples > 1 and s.sample_alpha_to_coverage and r.outputs[0] == .float) {
        mask &= coverageMask(@bitCast(out.colors[0][3]), samples);
        stencil_pass &= mask;
    }

    const passed = depthPass(r, depth_layer, x, y, stencil_pass);
    if (stencil_layer) |l| {
        const base = l.offset() + idx(l, x, y);
        var bits = mask;
        while (bits != 0) : (bits &= bits - 1) {
            const k = @ctz(bits);
            const bit = @as(u32, 1) << @intCast(k);
            const op = if (stencil_pass & bit == 0) face.fail else if (passed & bit == 0) face.zfail else face.zpass;
            const old = stencil_values[k];
            const v = (old & ~writemask) | (stencilOp(op, old, ref) & writemask);
            if (v != old) l.image.storeStencil(base + k * l.plane(), v);
        }
    }
    if (passed == 0) return;
    s.samples_passed = true;
    if (depth_layer) |l| if (s.depth_mask) {
        const base = l.offset() + idx(l, x, y);
        var bits = passed;
        while (bits != 0) : (bits &= bits - 1) {
            const k = @ctz(bits);
            l.image.storeDepth(base + k * l.plane(), r.sample_z[k]);
        }
    };

    for (t.colors, 0..) |maybe, loc| {
        const l = maybe orelse continue;
        const kind = r.outputs[loc] orelse continue;
        const img = l.image;
        const base = l.offset() + idx(l, x, y);
        if (img.format.isInteger()) {
            if (kind != .int and kind != .uint) continue;
            var bits = passed;
            while (bits != 0) : (bits &= bits - 1) img.storeInt(base + @ctz(bits) * l.plane(), out.colors[loc], s.color_mask);
            continue;
        }
        if (kind != .float) continue;
        var src: [4]f32 = undefined;
        for (0..4) |c| src[c] = @bitCast(out.colors[loc][c]);
        const fixed_point = img.format.kind == .unorm8 or isNormalized(img.format);
        if (fixed_point) {
            // GPUs convert the color to the buffer's precision before blending.
            for (&src, 0..) |*c, ch| c.* = Image.quantize(img.format.quant[ch], std.math.clamp(if (std.math.isNan(c.*)) 0 else c.*, 0, 1));
        }
        var bits = passed;
        while (bits != 0) : (bits &= bits - 1) {
            const i = base + @ctz(bits) * l.plane();
            const color = if (s.blend) blend(s, src, img.loadColor(i), fixed_point) else src;
            img.storeColor(i, color, s.color_mask);
        }
    }
}

fn clampDepth(z: f32, min: f32, max: f32) f32 {
    return if (std.math.isNan(z)) 0 else std.math.clamp(z, min, max);
}

/// The samples of `mask` that pass the depth test.
fn depthPass(r: *const Raster, layer: ?State.Target.Layer, x: u32, y: u32, mask: u32) u32 {
    const l = layer orelse return mask;
    const base = l.offset() + idx(l, x, y);
    var out = mask;
    var bits = mask;
    while (bits != 0) : (bits &= bits - 1) {
        const k = @ctz(bits);
        const pass = compare(r.s.depth_func, l.image.quantizeDepth(r.sample_z[k]), l.image.loadDepth(base + k * l.plane()));
        if (!pass) out &= ~(@as(u32, 1) << @intCast(k));
    }
    return out;
}

fn isNormalized(f: *const Image.Format) bool {
    return switch (f.quant[0]) {
        .unorm1, .unorm2, .unorm4, .unorm5, .unorm6, .unorm8, .unorm10, .unorm16, .snorm8, .snorm16 => true,
        else => false,
    };
}

fn idx(l: State.Target.Layer, x: u32, y: u32) usize {
    return @as(usize, y) * l.image.width + x;
}

fn blend(s: *const State, src: [4]f32, dst: [4]f32, fixed_point: bool) [4]f32 {
    var constant = s.blend_color;
    if (fixed_point) {
        for (&constant) |*c| c.* = std.math.clamp(c.*, 0, 1);
    }
    var out: [4]f32 = undefined;
    for (0..4) |c| {
        const is_alpha = c == 3;
        const eq = if (is_alpha) s.blend_eq_alpha else s.blend_eq_rgb;
        const sf = factor(if (is_alpha) s.blend_src_alpha else s.blend_src_rgb, c, src, dst, constant);
        const df = factor(if (is_alpha) s.blend_dst_alpha else s.blend_dst_rgb, c, src, dst, constant);
        out[c] = switch (eq) {
            gl.FUNC_SUBTRACT => src[c] * sf - dst[c] * df,
            gl.FUNC_REVERSE_SUBTRACT => dst[c] * df - src[c] * sf,
            gl.MIN => @min(src[c], dst[c]),
            gl.MAX => @max(src[c], dst[c]),
            else => src[c] * sf + dst[c] * df,
        };
        if (fixed_point) out[c] = std.math.clamp(out[c], 0, 1);
    }
    return out;
}

fn factor(f: u32, c: usize, src: [4]f32, dst: [4]f32, constant: [4]f32) f32 {
    return switch (f) {
        gl.ZERO => 0,
        gl.ONE => 1,
        gl.SRC_COLOR => src[c],
        gl.ONE_MINUS_SRC_COLOR => 1 - src[c],
        gl.DST_COLOR => dst[c],
        gl.ONE_MINUS_DST_COLOR => 1 - dst[c],
        gl.SRC_ALPHA => src[3],
        gl.ONE_MINUS_SRC_ALPHA => 1 - src[3],
        gl.DST_ALPHA => dst[3],
        gl.ONE_MINUS_DST_ALPHA => 1 - dst[3],
        gl.CONSTANT_COLOR => constant[c],
        gl.ONE_MINUS_CONSTANT_COLOR => 1 - constant[c],
        gl.CONSTANT_ALPHA => constant[3],
        gl.ONE_MINUS_CONSTANT_ALPHA => 1 - constant[3],
        gl.SRC_ALPHA_SATURATE => if (c == 3) 1 else @min(src[3], 1 - dst[3]),
        else => 0,
    };
}
