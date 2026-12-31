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

//! A WebGL context's GL state, and the GL calls that only touch state:
//! errors, capabilities, buffers, vertex arrays, clears and reads. Shaders and
//! uniforms are in program.zig, textures and framebuffers in texture.zig,
//! drawing in raster.zig.
//!
//! Every field has a default, so a context can be created as a plain struct
//! (`._gl = .{}`); the first call that needs memory runs `init`.

const std = @import("std");
const limits = @import("limits.zig");

const Factory = @import("../../../Factory.zig");
const gl = @import("gl.zig");
const Image = @import("Image.zig");
const objects = @import("objects.zig");
const multisample = @import("multisample.zig");

const Allocator = std.mem.Allocator;

const WebGLBuffer = objects.WebGLBuffer;
const WebGLProgram = objects.WebGLProgram;
const WebGLTexture = objects.WebGLTexture;
const WebGLFramebuffer = objects.WebGLFramebuffer;
const WebGLRenderbuffer = objects.WebGLRenderbuffer;
const VertexArray = objects.VertexArray;
const VertexAttrib = objects.VertexAttrib;
const WebGLQuery = objects.WebGLQuery;
const WebGLSampler = objects.WebGLSampler;
const WebGLTransformFeedback = objects.WebGLTransformFeedback;
const BufferRange = objects.BufferRange;

const State = @This();

/// What getContext's options ask for (WebGLContextAttributes). Field order is
/// lexicographic, as the bridge's dictionary conversion requires.
pub const Attributes = struct {
    alpha: bool = true,
    antialias: bool = true,
    depth: bool = true,
    desynchronized: bool = false,
    failIfMajorPerformanceCaveat: bool = false,
    powerPreference: []const u8 = "default",
    premultipliedAlpha: bool = true,
    preserveDrawingBuffer: bool = false,
    stencil: bool = false,
    xrCompatible: bool = false,
};

/// Extensions the page has enabled with getExtension: some enums and
/// formats are only valid once they are.
pub const Extensions = struct {
    blend_minmax: bool = false,
    element_index_uint: bool = false,
    texture_float: bool = false,
    texture_half_float: bool = false,
    texture_float_linear: bool = false,
    texture_half_float_linear: bool = false,
    color_buffer_float: bool = false,
    color_buffer_half_float: bool = false,
    standard_derivatives: bool = false,
    frag_depth: bool = false,
    shader_texture_lod: bool = false,
    draw_buffers: bool = false,
    depth_texture: bool = false,
    srgb: bool = false,
    texture_norm16: bool = false,
    float_blend: bool = false,
    debug_renderer_info: bool = false,
    texture_filter_anisotropic: bool = false,
    clip_control: bool = false,
    depth_clamp: bool = false,
    polygon_offset_clamp: bool = false,
    clip_cull_distance: bool = false,
    multisample_interpolation: bool = false,
    disjoint_timer_query: bool = false,
    blend_func_extended: bool = false,
};

pub const TextureUnit = struct {
    tex_2d: ?*WebGLTexture = null,
    cube: ?*WebGLTexture = null,
    tex_3d: ?*WebGLTexture = null,
    tex_2d_array: ?*WebGLTexture = null,
};

pub const max_texture_units: usize = limits.current.max_combined_texture_image_units;

pub const StencilFace = struct {
    func: u32 = gl.ALWAYS,
    ref: i32 = 0,
    value_mask: u32 = 0xFFFFFFFF,
    writemask: u32 = 0xFFFFFFFF,
    fail: u32 = gl.KEEP,
    zfail: u32 = gl.KEEP,
    zpass: u32 = gl.KEEP,
};

pub const AttribKind = enum { float, int, uint };

pub const Pixel = struct {
    pack_alignment: u32 = 4,
    unpack: Image.Unpack = .{},
    colorspace_conversion: u32 = gl.BROWSER_DEFAULT_WEBGL,
    pack_row_length: u32 = 0,
    pack_skip_rows: u32 = 0,
    pack_skip_pixels: u32 = 0,
};

version: u8 = 1,
initialized: bool = false,
gpa: Allocator = undefined,
factory: *Factory = undefined,

attrs: Attributes = .{},
ext: Extensions = .{},
// COMPRESSED_TEXTURE_FORMATS: what the enabled compressed-texture extensions
// added, in the order they were enabled.
compressed_formats: [64]u32 = undefined,
compressed_format_count: u8 = 0,
// The canvas whose size the drawing buffer follows.
canvas: ?*anyopaque = null,
canvas_size: ?*const fn (*anyopaque) [2]u32 = null,
lost: bool = false,
// getError's pending errors, kept the way Chrome keeps them. WebGL's own
// validation: distinct codes, oldest first. Then the GL's (what Chrome passes
// on to the driver): a flag per code, lowest code first.
errors: [6]u32 = @splat(0),
error_count: u8 = 0,
gl_errors: u8 = 0,

// The drawing buffer: color, then depth/stencil (if asked for).
width: u32 = 0,
height: u32 = 0,
color: Image = .{},
depth_stencil: Image = .{},
// An antialiased context's samples, once something was drawn: until then, and
// again after a clear, all of a pixel's samples are what the images above
// have. `color` is brought up to date by `resolve`.
ms_color: Image = .{},
ms_depth: Image = .{},
ms_color_live: bool = false,
ms_depth_live: bool = false,
ms_resolved: bool = true,

// The task the page is in (Scheduler.generation), and how often the commands
// were flushed: see waits.zig.
task: u64 = 0,
flushes: u64 = 0,

// Bindings.
array_buffer: ?*WebGLBuffer = null,
copy_read_buffer: ?*WebGLBuffer = null,
copy_write_buffer: ?*WebGLBuffer = null,
pixel_pack_buffer: ?*WebGLBuffer = null,
pixel_unpack_buffer: ?*WebGLBuffer = null,
uniform_buffer: ?*WebGLBuffer = null,
transform_feedback_buffer: ?*WebGLBuffer = null,
uniform_bindings: [limits.current.max_uniform_buffer_bindings]BufferRange = @splat(.{}),
default_feedback: WebGLTransformFeedback = .{},
feedback_object: ?*WebGLTransformFeedback = null,
samplers: [max_texture_units]?*WebGLSampler = @splat(null),
// Active queries, by what they count, and the counts.
samples_query: ?*WebGLQuery = null,
feedback_query: ?*WebGLQuery = null,
time_query: ?*WebGLQuery = null,
samples_passed: bool = false,
primitives_written: u64 = 0,
default_vao: VertexArray = .{},
// The bound vertex array object (VAO or OES), null for the default one.
vao_object: ?*anyopaque = null,
vao_ptr: ?*VertexArray = null,
program: ?*WebGLProgram = null,
active_texture: u32 = 0,
units: [max_texture_units]TextureUnit = @splat(.{}),
draw_framebuffer: ?*WebGLFramebuffer = null,
read_framebuffer: ?*WebGLFramebuffer = null,
renderbuffer: ?*WebGLRenderbuffer = null,
// The default framebuffer's drawBuffers / readBuffer (BACK or NONE).
default_draw_buffer: u32 = gl.BACK,
default_read_buffer: u32 = gl.BACK,

// Current (generic) vertex attribute values, as bit patterns.
current_attrib: [objects.max_vertex_attribs][4]u32 = @splat(.{ 0, 0, 0, @bitCast(@as(f32, 1)) }),
current_attrib_kind: [objects.max_vertex_attribs]AttribKind = @splat(.float),

// Fixed function state.
viewport: [4]i32 = .{ 0, 0, 0, 0 },
scissor_box: [4]i32 = .{ 0, 0, 0, 0 },
blend: bool = false,
cull_face: bool = false,
depth_test: bool = false,
dither: bool = true,
polygon_offset_fill: bool = false,
sample_alpha_to_coverage: bool = false,
sample_coverage: bool = false,
scissor_test: bool = false,
stencil_test: bool = false,
rasterizer_discard: bool = false,
depth_clamp: bool = false,
clip_distances: [8]bool = @splat(false),
clip_origin: u32 = gl.LOWER_LEFT_EXT,
clip_depth_mode: u32 = gl.NEGATIVE_ONE_TO_ONE_EXT,

clear_color: [4]f32 = .{ 0, 0, 0, 0 },
clear_depth: f32 = 1,
clear_stencil: i32 = 0,
color_mask: [4]bool = .{ true, true, true, true },
depth_mask: bool = true,
depth_func: u32 = gl.LESS,
depth_range: [2]f32 = .{ 0, 1 },
blend_src_rgb: u32 = gl.ONE,
blend_dst_rgb: u32 = gl.ZERO,
blend_src_alpha: u32 = gl.ONE,
blend_dst_alpha: u32 = gl.ZERO,
blend_eq_rgb: u32 = gl.FUNC_ADD,
blend_eq_alpha: u32 = gl.FUNC_ADD,
blend_color: [4]f32 = .{ 0, 0, 0, 0 },
cull_face_mode: u32 = gl.BACK,
front_face: u32 = gl.CCW,
line_width: f32 = 1,
polygon_offset_factor: f32 = 0,
polygon_offset_units: f32 = 0,
polygon_offset_clamp: f32 = 0,
sample_coverage_value: f32 = 1,
sample_coverage_invert: bool = false,
stencil_front: StencilFace = .{},
stencil_back: StencilFace = .{},
generate_mipmap_hint: u32 = gl.DONT_CARE,
derivative_hint: u32 = gl.DONT_CARE,
pixel: Pixel = .{},

pub fn init(self: *State, version: u8, gpa: Allocator, factory: *Factory, width: u32, height: u32) !void {
    self.version = version;
    self.gpa = gpa;
    self.factory = factory;
    self.initialized = true;
    const w: i32 = @intCast(@min(width, std.math.maxInt(i32)));
    const h: i32 = @intCast(@min(height, std.math.maxInt(i32)));
    self.viewport = .{ 0, 0, w, h };
    self.scissor_box = .{ 0, 0, w, h };
    try self.resize(width, height);
}

/// The canvas' size may have changed (its width/height attributes): a new
/// size means a new, cleared drawing buffer, as when a page resizes a canvas.
pub fn resize(self: *State, width: u32, height: u32) !void {
    const w, const h = drawingBufferSize(width, height);
    if (self.color.data.len > 0 and w == self.width and h == self.height) return;
    self.color.deinit(self.gpa);
    self.depth_stencil.deinit(self.gpa);
    self.ms_color.deinit(self.gpa);
    self.ms_depth.deinit(self.gpa);
    self.ms_color_live = false;
    self.ms_depth_live = false;
    self.ms_resolved = true;
    self.width = w;
    self.height = h;
    const color_format = Image.find(if (self.attrs.alpha) gl.RGBA8 else gl.RGB8).?;
    self.color = try Image.init(self.gpa, color_format, w, h, 1);
    if (self.attrs.depth or self.attrs.stencil) {
        const ds_format = Image.find(if (self.attrs.stencil) gl.DEPTH24_STENCIL8 else gl.DEPTH_COMPONENT24).?;
        self.depth_stencil = try Image.init(self.gpa, ds_format, w, h, 1);
        self.fillDepthStencil(&self.depth_stencil, 1, 0);
    }
}

const max_drawing_buffer = 16384;

/// Chrome's drawing buffer for a canvas: each side in 1..16384, and the area
/// scaled down to an 8K display's (20000x20000 gets 5760x5760).
pub fn drawingBufferSize(width: u32, height: u32) [2]u32 {
    var w: u32 = std.math.clamp(width, 1, max_drawing_buffer);
    var h: u32 = std.math.clamp(height, 1, max_drawing_buffer);
    const max_area: f64 = 7680 * 4320;
    const area = @as(f64, @floatFromInt(w)) * @as(f64, @floatFromInt(h));
    if (area > max_area) {
        const scale = @sqrt(max_area / area);
        w = @max(1, @as(u32, @intFromFloat(@as(f64, @floatFromInt(w)) * scale)));
        h = @max(1, @as(u32, @intFromFloat(@as(f64, @floatFromInt(h)) * scale)));
    }
    return .{ w, h };
}

/// Follows the canvas' size: called before anything that touches the
/// drawing buffer.
pub fn sync(self: *State) !void {
    const f = self.canvas_size orelse return;
    const size = f(self.canvas.?);
    try self.resize(size[0], size[1]);
}

pub fn fillDepthStencil(_: *State, image: *Image, depth: f32, stencil: u8) void {
    const n = image.texelCount();
    for (0..n) |i| {
        image.storeDepth(i, depth);
        image.storeStencil(i, stencil);
    }
}

pub fn isWebGL2(self: *const State) bool {
    return self.version == 2;
}

// == Errors ==

pub fn setError(self: *State, code: u32) void {
    for (self.errors[0..self.error_count]) |e| {
        if (e == code) return;
    }
    if (self.error_count < self.errors.len) {
        self.errors[self.error_count] = code;
        self.error_count += 1;
    }
}

/// WEBGL_lose_context's loss, as Chrome has it: pending errors are dropped
/// and getError gives CONTEXT_LOST_WEBGL once. From then on the methods do
/// nothing (webgl_impl.lostGuard). Lost already, it's an INVALID_OPERATION,
/// which getError does give.
pub fn lose(self: *State) void {
    if (self.lost) {
        return self.setError(gl.INVALID_OPERATION);
    }
    self.lost = true;
    self.error_count = 0;
    self.gl_errors = 0;
    self.setError(gl.CONTEXT_LOST_WEBGL);
}

/// An error the GL reports, not WebGL's validation (see `errors`).
pub fn setGlError(self: *State, code: u32) void {
    std.debug.assert(code >= gl.INVALID_ENUM and code <= gl.INVALID_FRAMEBUFFER_OPERATION);
    self.gl_errors |= @as(u8, 1) << @intCast(code - gl.INVALID_ENUM);
}

pub fn getError(self: *State) u32 {
    if (self.error_count == 0) {
        // A lost context's errors are WebGL's own: see `lose`.
        if (self.lost) return gl.NO_ERROR;
        if (self.gl_errors == 0) return gl.NO_ERROR;
        const bit = @ctz(self.gl_errors);
        self.gl_errors &= ~(@as(u8, 1) << @intCast(bit));
        return @as(u32, gl.INVALID_ENUM) + bit;
    }
    const e = self.errors[0];
    std.mem.copyForwards(u32, self.errors[0 .. self.error_count - 1], self.errors[1..self.error_count]);
    self.error_count -= 1;
    return e;
}

/// The context's own object, alive: anything else is an INVALID_OPERATION
/// (another context's object) or, deleted, INVALID_OPERATION too.
pub fn owns(self: *State, object: anytype) bool {
    if (object._owner != self) {
        self.setError(gl.INVALID_OPERATION);
        return false;
    }
    return true;
}

pub fn ownsAlive(self: *State, object: anytype) bool {
    if (!self.owns(object)) return false;
    if (object._deleted) {
        self.setError(gl.INVALID_OPERATION);
        return false;
    }
    return true;
}

// == Capabilities ==

fn capability(self: *State, cap: u32) ?*bool {
    return switch (cap) {
        gl.BLEND => &self.blend,
        gl.CULL_FACE => &self.cull_face,
        gl.DEPTH_TEST => &self.depth_test,
        gl.DITHER => &self.dither,
        gl.POLYGON_OFFSET_FILL => &self.polygon_offset_fill,
        gl.SAMPLE_ALPHA_TO_COVERAGE => &self.sample_alpha_to_coverage,
        gl.SAMPLE_COVERAGE => &self.sample_coverage,
        gl.SCISSOR_TEST => &self.scissor_test,
        gl.STENCIL_TEST => &self.stencil_test,
        gl.RASTERIZER_DISCARD => if (self.isWebGL2()) &self.rasterizer_discard else null,
        gl.DEPTH_CLAMP_EXT => if (self.ext.depth_clamp) &self.depth_clamp else null,
        gl.CLIP_DISTANCE0_WEBGL...gl.CLIP_DISTANCE0_WEBGL + 7 => if (self.ext.clip_cull_distance) &self.clip_distances[cap - gl.CLIP_DISTANCE0_WEBGL] else null,
        else => null,
    };
}

pub fn enable(self: *State, cap: u32, on: bool) void {
    const ptr = self.capability(cap) orelse return self.setError(gl.INVALID_ENUM);
    ptr.* = on;
}

pub fn isEnabled(self: *State, cap: u32) bool {
    const ptr = self.capability(cap) orelse {
        self.setError(gl.INVALID_ENUM);
        return false;
    };
    return ptr.*;
}

// == Fixed-function state ==

pub fn setViewport(self: *State, x: i32, y: i32, w: i32, h: i32) void {
    if (w < 0 or h < 0) return self.setGlError(gl.INVALID_VALUE);
    self.viewport = .{ x, y, @min(w, max_drawing_buffer), @min(h, max_drawing_buffer) };
}

pub fn setScissor(self: *State, x: i32, y: i32, w: i32, h: i32) void {
    if (w < 0 or h < 0) return self.setGlError(gl.INVALID_VALUE);
    self.scissor_box = .{ x, y, w, h };
}

fn clamp01(v: f32) f32 {
    if (std.math.isNan(v)) return 0;
    return std.math.clamp(v, 0, 1);
}

pub fn setClearColor(self: *State, r: f32, g: f32, b: f32, a: f32) void {
    // WebGL 2 (float color buffers) keeps them unclamped; ES 2 clamps.
    self.clear_color = if (self.isWebGL2()) .{ r, g, b, a } else .{ clamp01(r), clamp01(g), clamp01(b), clamp01(a) };
}

pub fn setClearDepth(self: *State, d: f32) void {
    self.clear_depth = clamp01(d);
}

pub fn setDepthFunc(self: *State, func: u32) void {
    if (!isCompareFunc(func)) return self.setGlError(gl.INVALID_ENUM);
    self.depth_func = func;
}

pub fn isCompareFunc(func: u32) bool {
    return func >= gl.NEVER and func <= gl.ALWAYS;
}

pub fn setDepthRange(self: *State, n: f32, f: f32) void {
    if (n > f) return self.setError(gl.INVALID_OPERATION);
    self.depth_range = .{ clamp01(n), clamp01(f) };
}

fn isBlendEquation(self: *const State, mode: u32) bool {
    return switch (mode) {
        gl.FUNC_ADD, gl.FUNC_SUBTRACT, gl.FUNC_REVERSE_SUBTRACT => true,
        gl.MIN, gl.MAX => self.isWebGL2() or self.ext.blend_minmax,
        else => false,
    };
}

pub fn blendEquation(self: *State, rgb: u32, alpha: u32) void {
    if (!self.isBlendEquation(rgb) or !self.isBlendEquation(alpha)) return self.setError(gl.INVALID_ENUM);
    self.blend_eq_rgb = rgb;
    self.blend_eq_alpha = alpha;
}

fn isBlendFactor(f: u32, is_dst: bool, webgl2: bool) bool {
    return switch (f) {
        gl.ZERO, gl.ONE, gl.SRC_COLOR, gl.ONE_MINUS_SRC_COLOR, gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA, gl.DST_ALPHA, gl.ONE_MINUS_DST_ALPHA, gl.DST_COLOR, gl.ONE_MINUS_DST_COLOR, gl.CONSTANT_COLOR, gl.ONE_MINUS_CONSTANT_COLOR, gl.CONSTANT_ALPHA, gl.ONE_MINUS_CONSTANT_ALPHA => true,
        // ES 2 only allows it as a source factor; ES 3 as both.
        gl.SRC_ALPHA_SATURATE => !is_dst or webgl2,
        else => false,
    };
}

fn isConstantColor(f: u32) bool {
    return f == gl.CONSTANT_COLOR or f == gl.ONE_MINUS_CONSTANT_COLOR;
}

fn isConstantAlpha(f: u32) bool {
    return f == gl.CONSTANT_ALPHA or f == gl.ONE_MINUS_CONSTANT_ALPHA;
}

pub fn blendFunc(self: *State, src_rgb: u32, dst_rgb: u32, src_alpha: u32, dst_alpha: u32) void {
    const w2 = self.isWebGL2();
    // WebGL: constant color and constant alpha can't be combined.
    if ((isConstantColor(src_rgb) and isConstantAlpha(dst_rgb)) or (isConstantAlpha(src_rgb) and isConstantColor(dst_rgb))) {
        return self.setError(gl.INVALID_OPERATION);
    }
    if (!isBlendFactor(src_rgb, false, w2) or !isBlendFactor(dst_rgb, true, w2) or !isBlendFactor(src_alpha, false, w2) or !isBlendFactor(dst_alpha, true, w2)) {
        return self.setGlError(gl.INVALID_ENUM);
    }
    self.blend_src_rgb = src_rgb;
    self.blend_dst_rgb = dst_rgb;
    self.blend_src_alpha = src_alpha;
    self.blend_dst_alpha = dst_alpha;
}

pub fn setBlendColor(self: *State, r: f32, g: f32, b: f32, a: f32) void {
    self.blend_color = if (self.isWebGL2()) .{ r, g, b, a } else .{ clamp01(r), clamp01(g), clamp01(b), clamp01(a) };
}

pub fn setCullFace(self: *State, mode: u32) void {
    switch (mode) {
        gl.FRONT, gl.BACK, gl.FRONT_AND_BACK => self.cull_face_mode = mode,
        else => self.setGlError(gl.INVALID_ENUM),
    }
}

pub fn setFrontFace(self: *State, mode: u32) void {
    switch (mode) {
        gl.CW, gl.CCW => self.front_face = mode,
        else => self.setGlError(gl.INVALID_ENUM),
    }
}

pub fn setLineWidth(self: *State, w: f32) void {
    if (!(w > 0)) return self.setGlError(gl.INVALID_VALUE);
    self.line_width = w;
}

pub fn setHint(self: *State, target: u32, mode: u32) void {
    const valid_target = target == gl.GENERATE_MIPMAP_HINT or (target == gl.FRAGMENT_SHADER_DERIVATIVE_HINT and (self.isWebGL2() or self.ext.standard_derivatives));
    if (!valid_target) return self.setError(gl.INVALID_ENUM);
    switch (mode) {
        gl.DONT_CARE, gl.FASTEST, gl.NICEST => {},
        else => return self.setGlError(gl.INVALID_ENUM),
    }
    switch (target) {
        gl.GENERATE_MIPMAP_HINT => self.generate_mipmap_hint = mode,
        gl.FRAGMENT_SHADER_DERIVATIVE_HINT => {
            if (!self.isWebGL2() and !self.ext.standard_derivatives) return self.setError(gl.INVALID_ENUM);
            self.derivative_hint = mode;
        },
        else => self.setError(gl.INVALID_ENUM),
    }
}

fn stencilFaces(self: *State, face: u32) ?[2]?*StencilFace {
    return switch (face) {
        gl.FRONT => .{ &self.stencil_front, null },
        gl.BACK => .{ &self.stencil_back, null },
        gl.FRONT_AND_BACK => .{ &self.stencil_front, &self.stencil_back },
        else => null,
    };
}

pub fn stencilFunc(self: *State, face: u32, func: u32, ref: i32, mask: u32) void {
    const faces = self.stencilFaces(face) orelse return self.setError(gl.INVALID_ENUM);
    if (!isCompareFunc(func)) return self.setError(gl.INVALID_ENUM);
    for (faces) |maybe| if (maybe) |f| {
        f.func = func;
        f.ref = ref;
        f.value_mask = mask;
    };
}

fn isStencilOp(op: u32) bool {
    return switch (op) {
        gl.ZERO, gl.KEEP, gl.REPLACE, gl.INCR, gl.DECR, gl.INVERT, gl.INCR_WRAP, gl.DECR_WRAP => true,
        else => false,
    };
}

pub fn stencilOp(self: *State, face: u32, fail: u32, zfail: u32, zpass: u32) void {
    const faces = self.stencilFaces(face) orelse return self.setError(gl.INVALID_ENUM);
    if (!isStencilOp(fail) or !isStencilOp(zfail) or !isStencilOp(zpass)) return self.setGlError(gl.INVALID_ENUM);
    for (faces) |maybe| if (maybe) |f| {
        f.fail = fail;
        f.zfail = zfail;
        f.zpass = zpass;
    };
}

pub fn stencilMask(self: *State, face: u32, mask: u32) void {
    const faces = self.stencilFaces(face) orelse return self.setError(gl.INVALID_ENUM);
    for (faces) |maybe| if (maybe) |f| {
        f.writemask = mask;
    };
}

pub fn pixelStorei(self: *State, pname: u32, param: i32) void {
    const p = &self.pixel;
    switch (pname) {
        gl.PACK_ALIGNMENT, gl.UNPACK_ALIGNMENT => {
            if (param != 1 and param != 2 and param != 4 and param != 8) return self.setError(gl.INVALID_VALUE);
            if (pname == gl.PACK_ALIGNMENT) p.pack_alignment = @intCast(param) else p.unpack.alignment = @intCast(param);
        },
        gl.UNPACK_FLIP_Y_WEBGL => p.unpack.flip_y = param != 0,
        gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL => p.unpack.premultiply = param != 0,
        gl.UNPACK_COLORSPACE_CONVERSION_WEBGL => {
            if (param != gl.NONE and param != gl.BROWSER_DEFAULT_WEBGL) return self.setError(gl.INVALID_ENUM);
            p.colorspace_conversion = @intCast(param);
        },
        else => {
            if (!self.isWebGL2()) return self.setError(gl.INVALID_ENUM);
            if (param < 0) return self.setError(gl.INVALID_VALUE);
            const v: u32 = @intCast(param);
            switch (pname) {
                gl.PACK_ROW_LENGTH => p.pack_row_length = v,
                gl.PACK_SKIP_ROWS => p.pack_skip_rows = v,
                gl.PACK_SKIP_PIXELS => p.pack_skip_pixels = v,
                gl.UNPACK_ROW_LENGTH => p.unpack.row_length = v,
                gl.UNPACK_SKIP_ROWS => p.unpack.skip_rows = v,
                gl.UNPACK_SKIP_PIXELS => p.unpack.skip_pixels = v,
                gl.UNPACK_IMAGE_HEIGHT => p.unpack.image_height = v,
                gl.UNPACK_SKIP_IMAGES => p.unpack.skip_images = v,
                else => self.setError(gl.INVALID_ENUM),
            }
        },
    }
}

// == Buffers ==

pub fn createBuffer(self: *State) !*WebGLBuffer {
    return self.factory.create(WebGLBuffer{ ._owner = self });
}

fn bufferBinding(self: *State, target: u32) ?*?*WebGLBuffer {
    return switch (target) {
        gl.ARRAY_BUFFER => &self.array_buffer,
        gl.ELEMENT_ARRAY_BUFFER => &self.vao().element_buffer,
        else => {
            if (!self.isWebGL2()) return null;
            return switch (target) {
                gl.COPY_READ_BUFFER => &self.copy_read_buffer,
                gl.COPY_WRITE_BUFFER => &self.copy_write_buffer,
                gl.PIXEL_PACK_BUFFER => &self.pixel_pack_buffer,
                gl.PIXEL_UNPACK_BUFFER => &self.pixel_unpack_buffer,
                gl.UNIFORM_BUFFER => &self.uniform_buffer,
                gl.TRANSFORM_FEEDBACK_BUFFER => &self.transform_feedback_buffer,
                else => null,
            };
        },
    };
}

pub fn bindBuffer(self: *State, target: u32, buffer: ?*WebGLBuffer) void {
    const slot = self.bufferBinding(target) orelse return self.setError(gl.INVALID_ENUM);
    if (self.canBind(target, buffer)) slot.* = buffer;
}

/// Whether a buffer may be bound to `target`, an error if not.
fn canBind(self: *State, target: u32, buffer: ?*WebGLBuffer) bool {
    if (buffer) |b| {
        if (!self.ownsAlive(b)) return false;
        // An element array buffer can't hold vertex data and vice versa.
        const is_element = target == gl.ELEMENT_ARRAY_BUFFER;
        if (b._target != 0) {
            const was_element = b._target == gl.ELEMENT_ARRAY_BUFFER;
            const neutral = target == gl.COPY_READ_BUFFER or target == gl.COPY_WRITE_BUFFER;
            if (was_element != is_element and !(self.isWebGL2() and neutral)) {
                self.setError(gl.INVALID_OPERATION);
                return false;
            }
        } else if (!(target == gl.COPY_READ_BUFFER or target == gl.COPY_WRITE_BUFFER)) {
            b._target = if (is_element) gl.ELEMENT_ARRAY_BUFFER else gl.ARRAY_BUFFER;
        }
    }
    return true;
}

/// The bound transform feedback object, or the default one.
pub fn feedback(self: *State) *WebGLTransformFeedback {
    return self.feedback_object orelse &self.default_feedback;
}

pub fn indexedBindings(self: *State, target: u32) ?[]BufferRange {
    return switch (target) {
        gl.UNIFORM_BUFFER => &self.uniform_bindings,
        gl.TRANSFORM_FEEDBACK_BUFFER => &self.feedback()._buffers,
        else => null,
    };
}

/// bindBufferBase (`range` null) and bindBufferRange.
pub fn bindBufferIndexed(self: *State, target: u32, index: u32, buffer: ?*WebGLBuffer, range: ?struct { offset: i64, size: i64 }) void {
    const bindings = self.indexedBindings(target) orelse return self.setError(gl.INVALID_ENUM);
    if (index >= bindings.len) return self.setError(gl.INVALID_VALUE);
    var new: BufferRange = .{ .buffer = buffer };
    if (range) |r| if (buffer != null) {
        const alignment: i64 = if (target == gl.UNIFORM_BUFFER) limits.current.uniform_buffer_offset_alignment else 4;
        if (r.offset < 0 or r.size <= 0 or @mod(r.offset, alignment) != 0) return self.setError(gl.INVALID_VALUE);
        if (target == gl.TRANSFORM_FEEDBACK_BUFFER and @mod(r.size, 4) != 0) return self.setError(gl.INVALID_VALUE);
        new.offset = @intCast(r.offset);
        new.size = @intCast(r.size);
    };
    if (target == gl.TRANSFORM_FEEDBACK_BUFFER and self.feedback()._active) return self.setError(gl.INVALID_OPERATION);
    if (!self.canBind(target, buffer)) return;
    bindings[index] = new;
    self.bufferBinding(target).?.* = buffer;
}

pub const IndexedParameter = union(enum) { buffer: ?*WebGLBuffer, int: i64 };

pub fn getIndexedParameter(self: *State, pname: u32, index: u32) ?IndexedParameter {
    const target: u32 = switch (pname) {
        gl.UNIFORM_BUFFER_BINDING, gl.UNIFORM_BUFFER_START, gl.UNIFORM_BUFFER_SIZE => gl.UNIFORM_BUFFER,
        gl.TRANSFORM_FEEDBACK_BUFFER_BINDING, gl.TRANSFORM_FEEDBACK_BUFFER_START, gl.TRANSFORM_FEEDBACK_BUFFER_SIZE => gl.TRANSFORM_FEEDBACK_BUFFER,
        else => {
            self.setError(gl.INVALID_ENUM);
            return null;
        },
    };
    const is_binding = pname == gl.UNIFORM_BUFFER_BINDING or pname == gl.TRANSFORM_FEEDBACK_BUFFER_BINDING;
    const bindings = self.indexedBindings(target).?;
    if (index >= bindings.len) {
        self.setError(gl.INVALID_VALUE);
        return if (is_binding) null else .{ .int = -1 };
    }
    const b = bindings[index];
    if (is_binding) return .{ .buffer = b.buffer };
    return .{ .int = @intCast(if (pname == gl.UNIFORM_BUFFER_START or pname == gl.TRANSFORM_FEEDBACK_BUFFER_START) b.offset else b.size) };
}

pub fn deleteBuffer(self: *State, buffer: ?*WebGLBuffer) void {
    const b = buffer orelse return;
    if (!self.owns(b) or b._deleted) return;
    b._deleted = true;
    inline for (.{ "array_buffer", "copy_read_buffer", "copy_write_buffer", "pixel_pack_buffer", "pixel_unpack_buffer", "uniform_buffer", "transform_feedback_buffer" }) |name| {
        if (@field(self, name) == b) @field(self, name) = null;
    }
    for (&self.uniform_bindings) |*r| {
        if (r.buffer == b) r.* = .{};
    }
    for (&self.feedback()._buffers) |*r| {
        if (r.buffer == b) r.* = .{};
    }
    // Detached from the bound vertex array (others keep it, as in GL).
    if (self.vao().element_buffer == b) self.vao().element_buffer = null;
    for (&self.vao().attribs) |*a| {
        if (a.buffer == b) a.buffer = null;
    }
    self.gpa.free(b._data);
    b._data = &.{};
}

pub fn isBuffer(self: *State, buffer: ?*WebGLBuffer) bool {
    const b = buffer orelse return false;
    return b._owner == self and !b._deleted and b._target != 0;
}

pub const BufferSource = union(enum) {
    size: i64,
    data: []const u8,
};

fn isUsage(self: *const State, usage: u32) bool {
    return switch (usage) {
        gl.STREAM_DRAW, gl.STATIC_DRAW, gl.DYNAMIC_DRAW => true,
        gl.STREAM_READ, gl.STREAM_COPY, gl.STATIC_READ, gl.STATIC_COPY, gl.DYNAMIC_READ, gl.DYNAMIC_COPY => self.isWebGL2(),
        else => false,
    };
}

pub fn bufferData(self: *State, target: u32, source: BufferSource, usage: u32) !void {
    const slot = self.bufferBinding(target) orelse return self.setError(gl.INVALID_ENUM);
    const b = slot.* orelse return self.setError(gl.INVALID_OPERATION);
    if (!self.isUsage(usage)) return self.setError(gl.INVALID_ENUM);
    const len: usize = switch (source) {
        .size => |s| blk: {
            if (s < 0) return self.setError(gl.INVALID_VALUE);
            if (s > max_buffer_size) return self.setError(gl.OUT_OF_MEMORY);
            break :blk @intCast(s);
        },
        .data => |d| d.len,
    };
    const data = try self.gpa.alloc(u8, len);
    switch (source) {
        .size => @memset(data, 0),
        .data => |d| @memcpy(data, d),
    }
    self.gpa.free(b._data);
    b._data = data;
    b._usage = usage;
}

const max_buffer_size = 1 << 30;

pub fn bufferSubData(self: *State, target: u32, offset: i64, data: []const u8) void {
    const slot = self.bufferBinding(target) orelse return self.setError(gl.INVALID_ENUM);
    const b = slot.* orelse return self.setError(gl.INVALID_OPERATION);
    if (offset < 0) return self.setError(gl.INVALID_VALUE);
    const off: usize = @intCast(offset);
    if (off > b._data.len or data.len > b._data.len - off) return self.setError(gl.INVALID_VALUE);
    @memcpy(b._data[off..][0..data.len], data);
}

pub fn copyBufferSubData(self: *State, read_target: u32, write_target: u32, read_offset: i64, write_offset: i64, size: i64) void {
    const rs = self.bufferBinding(read_target) orelse return self.setError(gl.INVALID_ENUM);
    const ws = self.bufferBinding(write_target) orelse return self.setError(gl.INVALID_ENUM);
    const r = rs.* orelse return self.setError(gl.INVALID_OPERATION);
    const w = ws.* orelse return self.setError(gl.INVALID_OPERATION);
    if (read_offset < 0 or write_offset < 0 or size < 0) return self.setError(gl.INVALID_VALUE);
    const ro: usize = @intCast(read_offset);
    const wo: usize = @intCast(write_offset);
    const n: usize = @intCast(size);
    if (ro + n > r._data.len or wo + n > w._data.len) return self.setError(gl.INVALID_VALUE);
    if (r == w and ro < wo + n and wo < ro + n) return self.setError(gl.INVALID_VALUE);
    @memcpy(w._data[wo..][0..n], r._data[ro..][0..n]);
}

/// getBufferSubData: copies into `out`.
pub fn getBufferSubData(self: *State, target: u32, offset: i64, out: []u8) void {
    const slot = self.bufferBinding(target) orelse return self.setError(gl.INVALID_ENUM);
    const b = slot.* orelse return self.setError(gl.INVALID_OPERATION);
    if (offset < 0) return self.setError(gl.INVALID_VALUE);
    const off: usize = @intCast(offset);
    if (off > b._data.len or out.len > b._data.len - off) return self.setError(gl.INVALID_VALUE);
    @memcpy(out, b._data[off..][0..out.len]);
}

pub fn getBufferParameter(self: *State, target: u32, pname: u32) ?i64 {
    const slot = self.bufferBinding(target) orelse {
        self.setError(gl.INVALID_ENUM);
        return null;
    };
    const b = slot.* orelse {
        self.setError(gl.INVALID_OPERATION);
        return null;
    };
    return switch (pname) {
        gl.BUFFER_SIZE => @intCast(b._data.len),
        gl.BUFFER_USAGE => b._usage,
        else => {
            self.setError(gl.INVALID_ENUM);
            return null;
        },
    };
}

// == Vertex arrays ==

/// The bound vertex array: a VAO's, or the default one.
pub fn vao(self: *State) *VertexArray {
    return self.vao_ptr orelse &self.default_vao;
}

pub fn bindVertexArray(self: *State, object: ?*anyopaque, array: ?*VertexArray) void {
    self.vao_object = object;
    self.vao_ptr = array;
}

pub fn unbindVertexArray(self: *State, array: *VertexArray) void {
    if (self.vao_ptr == array) self.bindVertexArray(null, null);
}

// == Vertex attributes ==

fn attrib(self: *State, index: u32) ?*VertexAttrib {
    if (index >= objects.max_vertex_attribs) {
        self.setError(gl.INVALID_VALUE);
        return null;
    }
    return &self.vao().attribs[index];
}

pub fn enableVertexAttribArray(self: *State, index: u32, on: bool) void {
    const a = self.attrib(index) orelse return;
    a.enabled = on;
}

fn typeSize(type_: u32) ?u32 {
    return switch (type_) {
        gl.BYTE, gl.UNSIGNED_BYTE => 1,
        gl.SHORT, gl.UNSIGNED_SHORT, gl.HALF_FLOAT => 2,
        gl.INT, gl.UNSIGNED_INT, gl.FLOAT, gl.INT_2_10_10_10_REV, gl.UNSIGNED_INT_2_10_10_10_REV => 4,
        else => null,
    };
}

pub fn vertexAttribPointer(self: *State, index: u32, size: i32, type_: u32, normalized: bool, stride: i32, offset: i64, integer: bool) void {
    if (index >= objects.max_vertex_attribs) return self.setError(gl.INVALID_VALUE);
    const valid_type = switch (type_) {
        gl.BYTE, gl.UNSIGNED_BYTE, gl.SHORT, gl.UNSIGNED_SHORT => true,
        gl.FLOAT => !integer,
        gl.INT, gl.UNSIGNED_INT => self.isWebGL2(),
        gl.HALF_FLOAT, gl.INT_2_10_10_10_REV, gl.UNSIGNED_INT_2_10_10_10_REV => self.isWebGL2() and !integer,
        else => false,
    };
    if (offset < 0) return self.setError(gl.INVALID_VALUE);
    if (self.array_buffer == null and offset != 0) return self.setError(gl.INVALID_OPERATION);
    // With no buffer, Chrome keeps the pointer client-side and checks nothing
    // else (vertexAttribPointer(0, 5, ...) is no error).
    if (self.array_buffer == null and (!valid_type or size < 1 or size > 4 or stride < 0 or stride > 255)) return;
    if (!valid_type) return self.setError(gl.INVALID_ENUM);
    if (size < 1 or size > 4) return self.setError(gl.INVALID_VALUE);
    if (stride < 0 or stride > 255) return self.setError(gl.INVALID_VALUE);
    const ts = typeSize(type_).?;
    if ((type_ == gl.INT_2_10_10_10_REV or type_ == gl.UNSIGNED_INT_2_10_10_10_REV) and size != 4) return self.setError(gl.INVALID_OPERATION);
    if (@mod(offset, ts) != 0 or @mod(stride, @as(i32, @intCast(ts))) != 0) return self.setError(gl.INVALID_OPERATION);
    const a = &self.vao().attribs[index];
    a.size = @intCast(size);
    a.type = type_;
    a.normalized = normalized;
    a.integer = integer;
    a.stride = @intCast(stride);
    a.offset = @intCast(offset);
    a.buffer = self.array_buffer;
}

pub fn vertexAttribDivisor(self: *State, index: u32, divisor: u32) void {
    const a = self.attrib(index) orelse return;
    a.divisor = divisor;
}

pub fn setCurrentAttrib(self: *State, index: u32, kind: AttribKind, values: [4]u32) void {
    if (index >= objects.max_vertex_attribs) return self.setError(gl.INVALID_VALUE);
    self.current_attrib[index] = values;
    self.current_attrib_kind[index] = kind;
}

pub const VertexAttribParameter = union(enum) {
    bool: bool,
    int: i64,
    buffer: ?*WebGLBuffer,
    current: struct { kind: AttribKind, values: [4]u32 },
};

pub fn getVertexAttrib(self: *State, index: u32, pname: u32) ?VertexAttribParameter {
    if (index >= objects.max_vertex_attribs) {
        self.setError(gl.INVALID_VALUE);
        return null;
    }
    const a = &self.vao().attribs[index];
    return switch (pname) {
        gl.VERTEX_ATTRIB_ARRAY_ENABLED => .{ .bool = a.enabled },
        gl.VERTEX_ATTRIB_ARRAY_SIZE => .{ .int = a.size },
        gl.VERTEX_ATTRIB_ARRAY_STRIDE => .{ .int = a.stride },
        gl.VERTEX_ATTRIB_ARRAY_TYPE => .{ .int = a.type },
        gl.VERTEX_ATTRIB_ARRAY_NORMALIZED => .{ .bool = a.normalized },
        gl.VERTEX_ATTRIB_ARRAY_BUFFER_BINDING => .{ .buffer = a.buffer },
        gl.CURRENT_VERTEX_ATTRIB => .{ .current = .{ .kind = self.current_attrib_kind[index], .values = self.current_attrib[index] } },
        gl.VERTEX_ATTRIB_ARRAY_INTEGER => if (self.isWebGL2()) .{ .bool = a.integer } else blk: {
            self.setError(gl.INVALID_ENUM);
            break :blk null;
        },
        gl.VERTEX_ATTRIB_ARRAY_DIVISOR => .{ .int = a.divisor },
        else => {
            self.setError(gl.INVALID_ENUM);
            return null;
        },
    };
}

pub fn getVertexAttribOffset(self: *State, index: u32, pname: u32) i64 {
    if (index >= objects.max_vertex_attribs) {
        self.setError(gl.INVALID_VALUE);
        return 0;
    }
    if (pname != gl.VERTEX_ATTRIB_ARRAY_POINTER) {
        self.setError(gl.INVALID_ENUM);
        return 0;
    }
    return self.vao().attribs[index].offset;
}

// == Framebuffers (bound for drawing/reading) ==

/// Where drawing and reading go: the default framebuffer, or a bound
/// framebuffer object's attachments.
pub const Target = struct {
    width: u32,
    height: u32,
    colors: [objects.max_color_attachments]?Layer = @splat(null),
    depth: ?Layer = null,
    stencil: ?Layer = null,
    samples: u32 = 1,

    pub const Layer = struct {
        image: *Image,
        layer: u32 = 0,
        // A multisampled image's samples are its layers.
        samples: u32 = 1,

        pub fn offset(self: Layer) usize {
            return @as(usize, self.layer) * self.plane();
        }

        pub fn plane(self: Layer) usize {
            return @as(usize, self.image.width) * self.image.height;
        }
    };
};

/// The drawing buffer's samples per pixel.
pub fn defaultSamples(self: *const State) u32 {
    return if (self.attrs.antialias) multisample.default_samples else 1;
}

/// drawTarget, to be drawn to: a multisampled drawing buffer's samples.
pub fn rasterTarget(self: *State) !?Target {
    var t = self.drawTarget() orelse return null;
    if (self.draw_framebuffer != null) return t;
    const n = self.defaultSamples();
    if (n == 1) return t;
    t.samples = n;
    if (t.colors[0] != null) {
        if (!self.ms_color_live) try self.expand(&self.color, &self.ms_color, n);
        self.ms_color_live = true;
        self.ms_resolved = false;
        t.colors[0] = .{ .image = &self.ms_color, .samples = n };
    }
    if (t.depth != null or t.stencil != null) {
        if (!self.ms_depth_live) try self.expand(&self.depth_stencil, &self.ms_depth, n);
        self.ms_depth_live = true;
        if (t.depth != null) t.depth = .{ .image = &self.ms_depth, .samples = n };
        if (t.stencil != null) t.stencil = .{ .image = &self.ms_depth, .samples = n };
    }
    return t;
}

fn expand(self: *State, from: *const Image, to: *Image, samples: u32) !void {
    if (to.data.len == 0) to.* = try Image.init(self.gpa, from.format, from.width, from.height, samples);
    for (0..samples) |k| @memcpy(to.data[k * from.data.len ..][0..from.data.len], from.data);
}

/// Averages the drawing buffer's samples into `color`, before it's read.
pub fn resolve(self: *State) void {
    if (!self.ms_color_live or self.ms_resolved) return;
    self.ms_resolved = true;
    for (0..self.color.texelCount()) |i| multisample.resolve(&self.ms_color, i, &self.color, i);
}

/// Before a clear of all of the drawing buffer's color or depth/stencil: no
/// need to keep samples then.
fn dropSamples(self: *State, target: Target, rect: Rect, mask: u32) void {
    if (self.draw_framebuffer != null) return;
    if (rect.x0 != 0 or rect.y0 != 0 or rect.x1 != target.width or rect.y1 != target.height) return;
    if (mask & gl.COLOR_BUFFER_BIT != 0 and target.colors[0] != null and std.mem.eql(bool, &self.color_mask, &.{ true, true, true, true })) {
        self.ms_color_live = false;
        self.ms_resolved = true;
    }
    const depth = target.depth == null or (mask & gl.DEPTH_BUFFER_BIT != 0 and self.depth_mask);
    const stencil = target.stencil == null or (mask & gl.STENCIL_BUFFER_BIT != 0 and self.stencil_front.writemask & 0xFF == 0xFF);
    if (depth and stencil) self.ms_depth_live = false;
}

/// drawTarget, for clears: the samples if they matter by now.
pub fn clearTarget(self: *State, mask: u32) ?struct { Target, Rect } {
    var t = self.drawTarget() orelse return null;
    const rect = self.clearRect(t);
    if (self.draw_framebuffer != null) return .{ t, rect };
    self.dropSamples(t, rect, mask);
    const n = self.defaultSamples();
    if (self.ms_color_live and t.colors[0] != null) {
        t.colors[0] = .{ .image = &self.ms_color, .samples = n };
        if (mask & gl.COLOR_BUFFER_BIT != 0) self.ms_resolved = false;
    }
    if (self.ms_depth_live) {
        if (t.depth != null) t.depth = .{ .image = &self.ms_depth, .samples = n };
        if (t.stencil != null) t.stencil = .{ .image = &self.ms_depth, .samples = n };
    }
    return .{ t, rect };
}

pub fn drawTarget(self: *State) ?Target {
    const fb = self.draw_framebuffer orelse {
        var t: Target = .{ .width = self.width, .height = self.height };
        if (self.default_draw_buffer == gl.BACK) t.colors[0] = .{ .image = &self.color };
        if (self.depth_stencil.data.len > 0) {
            if (self.attrs.depth) t.depth = .{ .image = &self.depth_stencil };
            if (self.attrs.stencil) t.stencil = .{ .image = &self.depth_stencil };
        }
        return t;
    };
    const texture = @import("texture.zig");
    if (texture.framebufferStatus(self, fb) != gl.FRAMEBUFFER_COMPLETE) {
        self.setError(gl.INVALID_FRAMEBUFFER_OPERATION);
        return null;
    }
    return texture.framebufferTarget(self, fb, .draw);
}

pub fn readTarget(self: *State) ?Target {
    const fb = self.read_framebuffer orelse {
        self.resolve();
        var t: Target = .{ .width = self.width, .height = self.height };
        if (self.default_read_buffer == gl.BACK) t.colors[0] = .{ .image = &self.color };
        if (self.depth_stencil.data.len > 0) {
            // Multisampled depth is read from the first sample.
            const image = if (self.ms_depth_live) &self.ms_depth else &self.depth_stencil;
            t.depth = .{ .image = image };
            if (self.attrs.stencil) t.stencil = .{ .image = image };
        }
        return t;
    };
    const texture = @import("texture.zig");
    if (texture.framebufferStatus(self, fb) != gl.FRAMEBUFFER_COMPLETE) {
        self.setError(gl.INVALID_FRAMEBUFFER_OPERATION);
        return null;
    }
    return texture.framebufferTarget(self, fb, .read);
}

// == Clears ==

pub fn clear(self: *State, mask: u32) void {
    if (mask & ~@as(u32, gl.COLOR_BUFFER_BIT | gl.DEPTH_BUFFER_BIT | gl.STENCIL_BUFFER_BIT) != 0) return self.setError(gl.INVALID_VALUE);
    if (self.rasterizer_discard) {
        _ = self.drawTarget();
        return;
    }
    const target, const rect = self.clearTarget(mask) orelse return;
    if (mask & gl.COLOR_BUFFER_BIT != 0) {
        for (target.colors) |maybe| {
            const layer = maybe orelse continue;
            if (layer.image.format.isInteger()) continue;
            self.fillColor(layer, rect, self.clear_color);
        }
    }
    if (mask & (gl.DEPTH_BUFFER_BIT | gl.STENCIL_BUFFER_BIT) != 0) {
        self.clearDepthStencil(target, rect, mask & gl.DEPTH_BUFFER_BIT != 0, mask & gl.STENCIL_BUFFER_BIT != 0, self.clear_depth, self.clear_stencil);
    }
}

pub const Rect = struct { x0: u32, y0: u32, x1: u32, y1: u32 };

pub fn clearRect(self: *const State, target: Target) Rect {
    var r: Rect = .{ .x0 = 0, .y0 = 0, .x1 = target.width, .y1 = target.height };
    if (self.scissor_test) {
        const s = self.scissor_box;
        r.x0 = @intCast(std.math.clamp(@as(i64, s[0]), 0, target.width));
        r.y0 = @intCast(std.math.clamp(@as(i64, s[1]), 0, target.height));
        r.x1 = @intCast(std.math.clamp(@as(i64, s[0]) + s[2], 0, target.width));
        r.y1 = @intCast(std.math.clamp(@as(i64, s[1]) + s[3], 0, target.height));
    }
    return r;
}

pub fn fillColor(self: *State, layer: Target.Layer, rect: Rect, color_: [4]f32) void {
    const img = layer.image;
    var color = color_;
    if (img.format.kind == .unorm8 and !img.format.srgb) {
        // The GPU converts a clear color once, rounding half to even, unlike
        // what a shader writes (Image.toUnorm8).
        for (&color, img.format.quant) |*c, q| {
            if (q == .unorm8) c.* = Image.roundEven(std.math.clamp(if (std.math.isNan(c.*)) 0 else c.*, 0, 1) * 255) / 255;
        }
    }
    for (0..layer.samples) |k| {
        const base = layer.offset() + k * layer.plane();
        var y = rect.y0;
        while (y < rect.y1) : (y += 1) {
            var x = rect.x0;
            while (x < rect.x1) : (x += 1) {
                img.storeColor(base + @as(usize, y) * img.width + x, color, self.color_mask);
            }
        }
    }
}

pub fn clearDepthStencil(self: *State, target: Target, rect: Rect, depth: bool, stencil: bool, depth_value: f32, stencil_value: i32) void {
    if (depth and self.depth_mask) {
        if (target.depth) |layer| {
            for (0..layer.samples) |k| {
                const base = layer.offset() + k * layer.plane();
                var y = rect.y0;
                while (y < rect.y1) : (y += 1) {
                    var x = rect.x0;
                    while (x < rect.x1) : (x += 1) layer.image.storeDepth(base + @as(usize, y) * layer.image.width + x, depth_value);
                }
            }
        }
    }
    if (stencil) {
        if (target.stencil) |layer| {
            const mask: u8 = @truncate(self.stencil_front.writemask);
            const value: u8 = @truncate(@as(u32, @bitCast(stencil_value)));
            for (0..layer.samples) |k| {
                const base = layer.offset() + k * layer.plane();
                var y = rect.y0;
                while (y < rect.y1) : (y += 1) {
                    var x = rect.x0;
                    while (x < rect.x1) : (x += 1) {
                        const i = base + @as(usize, y) * layer.image.width + x;
                        const old = layer.image.loadStencil(i);
                        layer.image.storeStencil(i, (old & ~mask) | (value & mask));
                    }
                }
            }
        }
    }
}

// == readPixels ==

pub const ReadDest = struct {
    bytes: []u8,
    // The view's element type, as a GL type (UNSIGNED_BYTE for Uint8Array...).
    view_type: u32,
};

/// The format/type the bound read framebuffer can be read in, besides
/// RGBA/UNSIGNED_BYTE (normalized), RGBA/FLOAT (float) and
/// RGBA_INTEGER/INT|UNSIGNED_INT (integer).
pub fn implementationReadFormat(self: *State) ?[2]u32 {
    const target = self.readTargetQuiet() orelse return null;
    const layer = target.colors[0] orelse return null;
    return .{ layer.image.format.read_format, layer.image.format.read_type };
}

fn readTargetQuiet(self: *State) ?Target {
    const fb = self.read_framebuffer orelse return self.readTarget();
    const texture = @import("texture.zig");
    if (texture.framebufferStatus(self, fb) != gl.FRAMEBUFFER_COMPLETE) return null;
    return texture.framebufferTarget(self, fb, .read);
}

pub fn readPixels(self: *State, x: i32, y: i32, w: i32, h: i32, format: u32, type_: u32, dest: ReadDest) void {
    if (w < 0 or h < 0) return self.setError(gl.INVALID_VALUE);
    self.flushes +%= 1;
    const target = self.readTarget() orelse return;
    if (target.samples > 1) return self.setError(gl.INVALID_OPERATION);
    // readTarget puts the read buffer first.
    const layer = target.colors[0] orelse return self.setError(gl.INVALID_OPERATION);
    const f = layer.image.format;

    // Allowed: the format's natural pair, or the implementation's.
    const natural: [2]u32 = if (f.isInteger())
        .{ gl.RGBA_INTEGER, if (f.kind == .sint) gl.INT else gl.UNSIGNED_INT }
    else if (f.kind == .float and !isNormalizedFloat(f))
        .{ gl.RGBA, gl.FLOAT }
    else
        .{ gl.RGBA, gl.UNSIGNED_BYTE };
    const valid_format = switch (format) {
        gl.RGBA, gl.RGB, gl.ALPHA, gl.RED, gl.RG, gl.RGBA_INTEGER, gl.RGB_INTEGER, gl.RED_INTEGER, gl.RG_INTEGER, gl.LUMINANCE, gl.LUMINANCE_ALPHA => true,
        else => false,
    };
    if (!valid_format or Image.pixelSize(format, type_) == null) return self.setError(gl.INVALID_ENUM);
    const is_natural = format == natural[0] and type_ == natural[1];
    const is_impl = format == f.read_format and type_ == f.read_type;
    if (!is_natural and !is_impl) return self.setError(gl.INVALID_OPERATION);
    // The view's type must match `type`.
    if (viewTypeFor(type_) != dest.view_type) return self.setError(gl.INVALID_OPERATION);

    const ps = Image.pixelSize(format, type_).?;
    const row_pixels: u64 = if (self.pixel.pack_row_length > 0) self.pixel.pack_row_length else @intCast(w);
    const stride = std.mem.alignForward(u64, row_pixels * ps, self.pixel.pack_alignment);
    const skip = @as(u64, self.pixel.pack_skip_rows) * stride + @as(u64, self.pixel.pack_skip_pixels) * ps;
    if (w == 0 or h == 0) return;
    const needed = skip + (@as(u64, @intCast(h)) - 1) * stride + @as(u64, @intCast(w)) * ps;
    if (needed > dest.bytes.len) return self.setError(gl.INVALID_OPERATION);

    // Pixels outside the framebuffer are left untouched.
    const img = layer.image;
    const base = layer.offset();
    var row: i32 = 0;
    while (row < h) : (row += 1) {
        const sy = y + row;
        if (sy < 0 or sy >= target.height) continue;
        var col: i32 = 0;
        while (col < w) : (col += 1) {
            const sx = x + col;
            if (sx < 0 or sx >= target.width) continue;
            const off = skip + @as(u64, @intCast(row)) * stride + @as(u64, @intCast(col)) * ps;
            const i = base + @as(usize, @intCast(sy)) * img.width + @as(usize, @intCast(sx));
            img.packPixel(i, format, type_, dest.bytes[@intCast(off)..][0..ps]);
        }
    }
}

fn isNormalizedFloat(f: *const Image.Format) bool {
    return switch (f.quant[0]) {
        .unorm10, .unorm16, .snorm8, .snorm16 => true,
        else => false,
    };
}

/// The ArrayBufferView element type readPixels/texImage2D require for
/// `type`.
pub fn viewTypeFor(type_: u32) u32 {
    return switch (type_) {
        gl.UNSIGNED_BYTE => gl.UNSIGNED_BYTE,
        gl.BYTE => gl.BYTE,
        gl.UNSIGNED_SHORT, gl.UNSIGNED_SHORT_5_6_5, gl.UNSIGNED_SHORT_4_4_4_4, gl.UNSIGNED_SHORT_5_5_5_1, gl.HALF_FLOAT, gl.HALF_FLOAT_OES => gl.UNSIGNED_SHORT,
        gl.SHORT => gl.SHORT,
        gl.UNSIGNED_INT, gl.UNSIGNED_INT_2_10_10_10_REV, gl.UNSIGNED_INT_10F_11F_11F_REV, gl.UNSIGNED_INT_5_9_9_9_REV, gl.UNSIGNED_INT_24_8 => gl.UNSIGNED_INT,
        gl.INT => gl.INT,
        gl.FLOAT => gl.FLOAT,
        else => 0,
    };
}

// == The drawing buffer, for 2D-canvas integration ==

/// The drawing buffer as top-down RGBA8 rows, the colors as stored, written to
/// `out` (width * height * 4 bytes). Opaque without an alpha channel.
pub fn readDrawingBuffer(self: *State, out: []u8) void {
    self.flushes +%= 1;
    self.resolve();
    const w = self.width;
    const h = self.height;
    std.debug.assert(out.len >= @as(usize, w) * h * 4);
    if (self.color.data.len == 0) {
        @memset(out[0 .. @as(usize, w) * h * 4], 0);
        return;
    }
    for (0..h) |row| {
        const dst = out[row * w * 4 ..][0 .. w * 4];
        @memcpy(dst, self.color.data[(h - 1 - row) * w * 4 ..][0 .. w * 4]);
        if (!self.attrs.alpha) {
            var i: usize = 3;
            while (i < dst.len) : (i += 4) dst[i] = 255;
        }
    }
}

/// Back to transparent, once its pixels were handed over.
pub fn clearDrawingBuffer(self: *State) void {
    @memset(self.color.data, 0);
    self.ms_color_live = false;
    self.ms_resolved = true;
}

const testing = std.testing;

test "State: drawingBufferSize" {
    try testing.expectEqual([2]u32{ 1, 3 }, drawingBufferSize(0, 3));
    try testing.expectEqual([2]u32{ 300, 150 }, drawingBufferSize(300, 150));
    try testing.expectEqual([2]u32{ 5760, 5760 }, drawingBufferSize(20000, 20000));
}

test "State: errors are distinct, oldest first" {
    var s: State = .{};
    s.setError(gl.INVALID_ENUM);
    s.setError(gl.INVALID_VALUE);
    s.setError(gl.INVALID_ENUM);
    try testing.expectEqual(@as(u32, gl.INVALID_ENUM), s.getError());
    try testing.expectEqual(@as(u32, gl.INVALID_VALUE), s.getError());
    try testing.expectEqual(@as(u32, gl.NO_ERROR), s.getError());
}

test "State: GL errors come after WebGL's, lowest code first" {
    // Chrome: enable(bad); depthFunc(bad); viewport(-1) reads 1280, 1280, 1281.
    var s: State = .{};
    s.setError(gl.INVALID_ENUM);
    s.setGlError(gl.INVALID_OPERATION);
    s.setGlError(gl.INVALID_VALUE);
    s.setGlError(gl.INVALID_VALUE);
    s.setGlError(gl.INVALID_ENUM);
    try testing.expectEqual(@as(u32, gl.INVALID_ENUM), s.getError());
    try testing.expectEqual(@as(u32, gl.INVALID_ENUM), s.getError());
    try testing.expectEqual(@as(u32, gl.INVALID_VALUE), s.getError());
    try testing.expectEqual(@as(u32, gl.INVALID_OPERATION), s.getError());
    try testing.expectEqual(@as(u32, gl.NO_ERROR), s.getError());
}
