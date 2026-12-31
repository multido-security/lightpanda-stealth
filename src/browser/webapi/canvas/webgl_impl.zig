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

//! The WebGL contexts' methods: JS argument handling over the software GL in
//! webgl/ (State.zig, program.zig, texture.zig, raster.zig, glsl.zig).
//! What isn't implemented here is generated as a no-op (see
//! build_tools/gen_webgl.py). Not there: compressed textures, multiview, a
//! blend state per draw buffer, and the shader side of
//! WEBGL_blend_func_extended, WEBGL_clip_cull_distance and gl_DrawID.
//!
//! The GPU limits getParameter reports are a typical desktop GPU's, as
//! Chrome reports them.

const std = @import("std");

const js = @import("../../js/js.zig");
const Fingerprint = @import("../../Fingerprint.zig");
const Canvas = @import("../element/html/Canvas.zig");
const Image = @import("../element/html/Image.zig");
const Video = @import("../element/html/Video.zig");
const ImageData = @import("../ImageData.zig");
const ImageBitmap = @import("ImageBitmap.zig");
const OffscreenCanvas = @import("OffscreenCanvas.zig");
const context2d = @import("context2d.zig");
const image_codec = @import("image_codec.zig");
const gen = @import("webgl_generated.zig");
const gl = @import("webgl/gl.zig");
const State = @import("webgl/State.zig");
const objects = @import("webgl/objects.zig");
const program = @import("webgl/program.zig");
const texture = @import("webgl/texture.zig");
const raster = @import("webgl/raster.zig");
const limits = @import("webgl/limits.zig");
const extensions = @import("webgl/extensions.zig");
const waits = @import("webgl/waits.zig");
const feedback = @import("webgl/feedback.zig");

const Allocator = std.mem.Allocator;
const Execution = js.Execution;

const WebGLBuffer = objects.WebGLBuffer;
const WebGLFramebuffer = objects.WebGLFramebuffer;
const WebGLProgram = objects.WebGLProgram;
const WebGLRenderbuffer = objects.WebGLRenderbuffer;
const WebGLShader = objects.WebGLShader;
const WebGLTexture = objects.WebGLTexture;
const WebGLUniformLocation = objects.WebGLUniformLocation;
const WebGLVertexArrayObject = objects.WebGLVertexArrayObject;
const WebGLVertexArrayObjectOES = objects.WebGLVertexArrayObjectOES;
const WebGLActiveInfo = objects.WebGLActiveInfo;
const WebGLQuery = objects.WebGLQuery;
const WebGLSampler = objects.WebGLSampler;
const WebGLSync = objects.WebGLSync;
const WebGLTransformFeedback = objects.WebGLTransformFeedback;

pub const Attributes = State.Attributes;

/// getParameter's result: its type depends on `pname`.
pub const Parameter = union(enum) {
    int: i64,
    float: f64,
    bool: bool,
    string: []const u8,
    f32s: js.TypedArray(f32),
    i32s: js.TypedArray(i32),
    u32s: js.TypedArray(u32),
    bools: []const bool,
    buffer: *WebGLBuffer,
    framebuffer: *WebGLFramebuffer,
    program: *WebGLProgram,
    renderbuffer: *WebGLRenderbuffer,
    texture: *WebGLTexture,
    vao: *WebGLVertexArrayObject,
    vao_oes: *WebGLVertexArrayObjectOES,
    sampler: *WebGLSampler,
    transform_feedback: *WebGLTransformFeedback,
};

/// getShaderParameter / getProgramParameter.
pub const ObjectParameter = union(enum) {
    int: i64,
    bool: bool,
};

pub const WebGLShaderPrecisionFormat = struct {
    _range_min: i32,
    _range_max: i32,
    _precision: i32,

    fn getRangeMin(self: *const WebGLShaderPrecisionFormat) i32 {
        return self._range_min;
    }
    fn getRangeMax(self: *const WebGLShaderPrecisionFormat) i32 {
        return self._range_max;
    }
    fn getPrecision(self: *const WebGLShaderPrecisionFormat) i32 {
        return self._precision;
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(WebGLShaderPrecisionFormat);
        pub const Meta = struct {
            pub const name = "WebGLShaderPrecisionFormat";
            pub var class_id: bridge.ClassId = undefined;
        };
        pub const rangeMin = bridge.accessor(WebGLShaderPrecisionFormat.getRangeMin, null, .{});
        pub const rangeMax = bridge.accessor(WebGLShaderPrecisionFormat.getRangeMax, null, .{});
        pub const precision = bridge.accessor(WebGLShaderPrecisionFormat.getPrecision, null, .{});
    };
};

/// texImage2D's DOM sources (TexImageSource).
pub const TexSource = union(enum) {
    canvas: *Canvas,
    offscreen_canvas: *OffscreenCanvas,
    image: *Image,
    image_bitmap: *ImageBitmap,
    image_data: *ImageData,
    video: *Video,
};

/// What a WebGL context draws for: a <canvas> or an OffscreenCanvas.
/// A context method as Chrome has it once the context is lost: it returns
/// at once, doing nothing, with null, false or 0 (or the value Chrome gives
/// for the method). isContextLost and getError answer for themselves, and
/// the create methods still make their objects, as in Chrome.
fn guardLost(comptime name: []const u8, comptime f: anytype) @TypeOf(f) {
    if (comptime std.mem.eql(u8, name, "isContextLost") or std.mem.eql(u8, name, "getError") or std.mem.startsWith(u8, name, "create")) {
        return f;
    }
    const info = @typeInfo(@TypeOf(f)).@"fn";
    const R = info.return_type.?;
    // Another object maker (fenceSync, the stubs'): left as it is.
    const Payload = switch (@typeInfo(R)) {
        .error_union => |eu| eu.payload,
        else => R,
    };
    if (@typeInfo(Payload) == .pointer and @typeInfo(Payload).pointer.size == .one) {
        return f;
    }
    const T = struct {
        fn param(comptime i: usize) type {
            return info.param_types[i].?;
        }
    }.param;
    return switch (info.param_types.len) {
        1 => struct {
            fn guarded(p0: T(0)) R {
                return if (p0._gl.lost) lostValue(R, name) else f(p0);
            }
        }.guarded,
        2 => struct {
            fn guarded(p0: T(0), p1: T(1)) R {
                return if (p0._gl.lost) lostValue(R, name) else f(p0, p1);
            }
        }.guarded,
        3 => struct {
            fn guarded(p0: T(0), p1: T(1), p2: T(2)) R {
                return if (p0._gl.lost) lostValue(R, name) else f(p0, p1, p2);
            }
        }.guarded,
        4 => struct {
            fn guarded(p0: T(0), p1: T(1), p2: T(2), p3: T(3)) R {
                return if (p0._gl.lost) lostValue(R, name) else f(p0, p1, p2, p3);
            }
        }.guarded,
        5 => struct {
            fn guarded(p0: T(0), p1: T(1), p2: T(2), p3: T(3), p4: T(4)) R {
                return if (p0._gl.lost) lostValue(R, name) else f(p0, p1, p2, p3, p4);
            }
        }.guarded,
        6 => struct {
            fn guarded(p0: T(0), p1: T(1), p2: T(2), p3: T(3), p4: T(4), p5: T(5)) R {
                return if (p0._gl.lost) lostValue(R, name) else f(p0, p1, p2, p3, p4, p5);
            }
        }.guarded,
        7 => struct {
            fn guarded(p0: T(0), p1: T(1), p2: T(2), p3: T(3), p4: T(4), p5: T(5), p6: T(6)) R {
                return if (p0._gl.lost) lostValue(R, name) else f(p0, p1, p2, p3, p4, p5, p6);
            }
        }.guarded,
        8 => struct {
            fn guarded(p0: T(0), p1: T(1), p2: T(2), p3: T(3), p4: T(4), p5: T(5), p6: T(6), p7: T(7)) R {
                return if (p0._gl.lost) lostValue(R, name) else f(p0, p1, p2, p3, p4, p5, p6, p7);
            }
        }.guarded,
        9 => struct {
            fn guarded(p0: T(0), p1: T(1), p2: T(2), p3: T(3), p4: T(4), p5: T(5), p6: T(6), p7: T(7), p8: T(8)) R {
                return if (p0._gl.lost) lostValue(R, name) else f(p0, p1, p2, p3, p4, p5, p6, p7, p8);
            }
        }.guarded,
        10 => struct {
            fn guarded(p0: T(0), p1: T(1), p2: T(2), p3: T(3), p4: T(4), p5: T(5), p6: T(6), p7: T(7), p8: T(8), p9: T(9)) R {
                return if (p0._gl.lost) lostValue(R, name) else f(p0, p1, p2, p3, p4, p5, p6, p7, p8, p9);
            }
        }.guarded,
        11 => struct {
            fn guarded(p0: T(0), p1: T(1), p2: T(2), p3: T(3), p4: T(4), p5: T(5), p6: T(6), p7: T(7), p8: T(8), p9: T(9), p10: T(10)) R {
                return if (p0._gl.lost) lostValue(R, name) else f(p0, p1, p2, p3, p4, p5, p6, p7, p8, p9, p10);
            }
        }.guarded,
        12 => struct {
            fn guarded(p0: T(0), p1: T(1), p2: T(2), p3: T(3), p4: T(4), p5: T(5), p6: T(6), p7: T(7), p8: T(8), p9: T(9), p10: T(10), p11: T(11)) R {
                return if (p0._gl.lost) lostValue(R, name) else f(p0, p1, p2, p3, p4, p5, p6, p7, p8, p9, p10, p11);
            }
        }.guarded,
        13 => struct {
            fn guarded(p0: T(0), p1: T(1), p2: T(2), p3: T(3), p4: T(4), p5: T(5), p6: T(6), p7: T(7), p8: T(8), p9: T(9), p10: T(10), p11: T(11), p12: T(12)) R {
                return if (p0._gl.lost) lostValue(R, name) else f(p0, p1, p2, p3, p4, p5, p6, p7, p8, p9, p10, p11, p12);
            }
        }.guarded,
        14 => struct {
            fn guarded(p0: T(0), p1: T(1), p2: T(2), p3: T(3), p4: T(4), p5: T(5), p6: T(6), p7: T(7), p8: T(8), p9: T(9), p10: T(10), p11: T(11), p12: T(12), p13: T(13)) R {
                return if (p0._gl.lost) lostValue(R, name) else f(p0, p1, p2, p3, p4, p5, p6, p7, p8, p9, p10, p11, p12, p13);
            }
        }.guarded,
        15 => struct {
            fn guarded(p0: T(0), p1: T(1), p2: T(2), p3: T(3), p4: T(4), p5: T(5), p6: T(6), p7: T(7), p8: T(8), p9: T(9), p10: T(10), p11: T(11), p12: T(12), p13: T(13), p14: T(14)) R {
                return if (p0._gl.lost) lostValue(R, name) else f(p0, p1, p2, p3, p4, p5, p6, p7, p8, p9, p10, p11, p12, p13, p14);
            }
        }.guarded,
        16 => struct {
            fn guarded(p0: T(0), p1: T(1), p2: T(2), p3: T(3), p4: T(4), p5: T(5), p6: T(6), p7: T(7), p8: T(8), p9: T(9), p10: T(10), p11: T(11), p12: T(12), p13: T(13), p14: T(14), p15: T(15)) R {
                return if (p0._gl.lost) lostValue(R, name) else f(p0, p1, p2, p3, p4, p5, p6, p7, p8, p9, p10, p11, p12, p13, p14, p15);
            }
        }.guarded,
        else => @compileError("WebGL " ++ name ++ ": too many parameters for lostGuard"),
    };
}

fn lostValue(comptime R: type, comptime name: []const u8) R {
    return switch (@typeInfo(R)) {
        .error_union => |eu| lostValue(eu.payload, name),
        .void => {},
        .bool => false,
        .optional => null,
        .int => if (comptime std.mem.eql(u8, name, "checkFramebufferStatus"))
            gl.FRAMEBUFFER_UNSUPPORTED
        else if (comptime std.mem.eql(u8, name, "clientWaitSync"))
            0x911D // WAIT_FAILED
        else if (comptime std.mem.eql(u8, name, "getAttribLocation") or std.mem.eql(u8, name, "getFragDataLocation"))
            -1
        else
            0,
        .float => 0,
        // The no-op stubs' strings and lists.
        .pointer => &.{},
        else => @compileError("WebGL " ++ name ++ ": no lost-context value for " ++ @typeName(R)),
    };
}

pub const Owner = union(enum) {
    canvas: *Canvas,
    offscreen: *OffscreenCanvas,

    pub fn getWidth(self: Owner) u32 {
        return switch (self) {
            .canvas => |c| c.getWidth(),
            .offscreen => |o| o.getWidth(),
        };
    }

    pub fn getHeight(self: Owner) u32 {
        return switch (self) {
            .canvas => |c| c.getHeight(),
            .offscreen => |o| o.getHeight(),
        };
    }
};

fn canvasSize(ptr: *anyopaque) [2]u32 {
    const owner: *const Owner = @ptrCast(@alignCast(ptr));
    return .{ owner.getWidth(), owner.getHeight() };
}

/// The element type of an ArrayBufferView, as a GL type (0 for others).
fn viewType(v: js.Value) u32 {
    if (v.isUint8Array() or v.isUint8ClampedArray()) return gl.UNSIGNED_BYTE;
    if (v.isInt8Array()) return gl.BYTE;
    if (v.isUint16Array()) return gl.UNSIGNED_SHORT;
    if (v.isInt16Array()) return gl.SHORT;
    if (v.isUint32Array()) return gl.UNSIGNED_INT;
    if (v.isInt32Array()) return gl.INT;
    if (v.isFloat32Array()) return gl.FLOAT;
    return 0;
}

fn viewElementSize(t: u32) usize {
    return switch (t) {
        gl.UNSIGNED_BYTE, gl.BYTE => 1,
        gl.UNSIGNED_SHORT, gl.SHORT => 2,
        else => 4,
    };
}

/// The bytes of an ArrayBufferView, from element `offset` on.
fn viewBytes(v: js.Value, offset: u64) !?[]u8 {
    const src = try v.toZig(js.AllowSharedBufferSource);
    const off = offset * viewElementSize(viewType(v));
    if (off > src.bytes.len) return null;
    return src.bytes[@intCast(off)..];
}

/// What both contexts share. `version` is 1 (WebGLRenderingContext) or 2.
pub fn Common(comptime Ctx: type, comptime version: u8) type {
    const extension_names = if (version == 1) &gen.webgl1_extensions else &gen.webgl2_extensions;
    const Extension = if (version == 1) gen.Extension1 else gen.Extension2;

    return struct {
        /// For the generated bindings: each method, as it is once lost.
        pub const lostGuard = guardLost;

        /// The context's state, set up on first use with the canvas' size.
        fn st(self: *Ctx, exec: *Execution) !*State {
            const s = &self._gl;
            if (!s.initialized) {
                s.canvas = @ptrCast(&self._canvas);
                s.canvas_size = canvasSize;
                try s.init(version, exec._factory.storageAllocator(), exec._factory, self._canvas.getWidth(), self._canvas.getHeight());
            }
            s.task = exec._scheduler.generation;
            return s;
        }

        /// The drawing buffer follows the canvas' size.
        fn synced(self: *Ctx, exec: *Execution) !*State {
            const s = try st(self, exec);
            try s.sync();
            return s;
        }

        /// getContext's attributes: call before the context is first used.
        pub fn setAttributes(self: *Ctx, attrs: Attributes) void {
            if (self._gl.initialized) return;
            self._gl.attrs = attrs;
        }

        /// What the canvas shows, as top-down rows allocated with `allocator`.
        pub fn bitmap(self: *Ctx, allocator: Allocator) !image_codec.Bitmap {
            const s = &self._gl;
            const premultiplied = !s.attrs.alpha or s.attrs.premultipliedAlpha;
            if (!s.initialized) {
                return .{ .width = self._canvas.getWidth(), .height = self._canvas.getHeight(), .pixels = &.{}, .premultiplied = premultiplied, .is_opaque = !s.attrs.alpha };
            }
            try s.sync();
            const pixels = try allocator.alloc(u8, @as(usize, s.width) * s.height * 4);
            s.readDrawingBuffer(pixels);
            return .{ .width = s.width, .height = s.height, .pixels = pixels, .premultiplied = premultiplied, .is_opaque = !s.attrs.alpha };
        }

        // == Attributes ==

        pub fn get_canvas(self: *const Ctx) Owner {
            return self._canvas;
        }

        // 0 once lost, as in Blink.
        pub fn get_drawingBufferWidth(self: *Ctx, exec: *Execution) !u32 {
            if (self._gl.lost) return 0;
            return (try synced(self, exec)).width;
        }

        pub fn get_drawingBufferHeight(self: *Ctx, exec: *Execution) !u32 {
            if (self._gl.lost) return 0;
            return (try synced(self, exec)).height;
        }

        pub fn get_drawingBufferFormat(_: *const Ctx) u32 {
            return gl.RGBA8;
        }

        pub fn get_drawingBufferColorSpace(_: *const Ctx) []const u8 {
            return "srgb";
        }

        pub fn set_drawingBufferColorSpace(_: *Ctx, _: []const u8) void {}

        pub fn get_unpackColorSpace(_: *const Ctx) []const u8 {
            return "srgb";
        }

        pub fn set_unpackColorSpace(_: *Ctx, _: []const u8) void {}

        pub fn getContextAttributes(self: *Ctx) ?Attributes {
            return self._gl.attrs;
        }

        pub fn isContextLost(self: *Ctx) bool {
            return self._gl.lost;
        }

        pub fn getSupportedExtensions(_: *const Ctx) ?[]const []const u8 {
            return comptime limits.offered(extension_names);
        }

        /// Case-insensitive, as in Chrome; the same object every time.
        pub fn getExtension(self: *Ctx, name: []const u8, exec: *Execution) !?Extension {
            const s = try st(self, exec);
            const info = @typeInfo(Extension).@"union";
            inline for (info.field_names, info.field_types, 0..) |field_name, field_type, i| {
                if ((comptime !limits.isHidden(field_name)) and std.ascii.eqlIgnoreCase(field_name, name)) {
                    const T = @typeInfo(field_type).pointer.child;
                    const ptr: *T = if (self._extensions[i]) |cached| @ptrCast(@alignCast(cached)) else blk: {
                        const created = try exec._factory.create(T{ ._ctx = s });
                        self._extensions[i] = created;
                        break :blk created;
                    };
                    extensions.enable(s, field_name);
                    return @unionInit(Extension, field_name, ptr);
                }
            }
            return null;
        }

        pub fn getError(self: *Ctx, exec: *Execution) !u32 {
            return (try st(self, exec)).getError();
        }

        pub fn finish(self: *Ctx) void {
            self._gl.flushes +%= 1;
        }

        pub fn flush(self: *Ctx) void {
            self._gl.flushes +%= 1;
        }

        // == Fixed-function state ==

        pub fn enable(self: *Ctx, cap: u32, exec: *Execution) !void {
            (try st(self, exec)).enable(cap, true);
        }

        pub fn disable(self: *Ctx, cap: u32, exec: *Execution) !void {
            (try st(self, exec)).enable(cap, false);
        }

        pub fn isEnabled(self: *Ctx, cap: u32, exec: *Execution) !bool {
            return (try st(self, exec)).isEnabled(cap);
        }

        pub fn viewport(self: *Ctx, x: i32, y: i32, w: i32, h: i32, exec: *Execution) !void {
            (try st(self, exec)).setViewport(x, y, w, h);
        }

        pub fn scissor(self: *Ctx, x: i32, y: i32, w: i32, h: i32, exec: *Execution) !void {
            (try st(self, exec)).setScissor(x, y, w, h);
        }

        pub fn clearColor(self: *Ctx, r: f32, g: f32, b: f32, a: f32, exec: *Execution) !void {
            (try st(self, exec)).setClearColor(r, g, b, a);
        }

        pub fn clearDepth(self: *Ctx, d: f32, exec: *Execution) !void {
            (try st(self, exec)).setClearDepth(d);
        }

        pub fn clearStencil(self: *Ctx, v: i32, exec: *Execution) !void {
            (try st(self, exec)).clear_stencil = v;
        }

        pub fn colorMask(self: *Ctx, r: bool, g: bool, b: bool, a: bool, exec: *Execution) !void {
            (try st(self, exec)).color_mask = .{ r, g, b, a };
        }

        pub fn depthMask(self: *Ctx, flag: bool, exec: *Execution) !void {
            (try st(self, exec)).depth_mask = flag;
        }

        pub fn depthFunc(self: *Ctx, func: u32, exec: *Execution) !void {
            (try st(self, exec)).setDepthFunc(func);
        }

        pub fn depthRange(self: *Ctx, n: f32, f: f32, exec: *Execution) !void {
            (try st(self, exec)).setDepthRange(n, f);
        }

        pub fn blendColor(self: *Ctx, r: f32, g: f32, b: f32, a: f32, exec: *Execution) !void {
            (try st(self, exec)).setBlendColor(r, g, b, a);
        }

        pub fn blendEquation(self: *Ctx, mode: u32, exec: *Execution) !void {
            (try st(self, exec)).blendEquation(mode, mode);
        }

        pub fn blendEquationSeparate(self: *Ctx, rgb: u32, alpha: u32, exec: *Execution) !void {
            (try st(self, exec)).blendEquation(rgb, alpha);
        }

        pub fn blendFunc(self: *Ctx, sfactor: u32, dfactor: u32, exec: *Execution) !void {
            (try st(self, exec)).blendFunc(sfactor, dfactor, sfactor, dfactor);
        }

        pub fn blendFuncSeparate(self: *Ctx, src_rgb: u32, dst_rgb: u32, src_alpha: u32, dst_alpha: u32, exec: *Execution) !void {
            (try st(self, exec)).blendFunc(src_rgb, dst_rgb, src_alpha, dst_alpha);
        }

        pub fn cullFace(self: *Ctx, mode: u32, exec: *Execution) !void {
            (try st(self, exec)).setCullFace(mode);
        }

        pub fn frontFace(self: *Ctx, mode: u32, exec: *Execution) !void {
            (try st(self, exec)).setFrontFace(mode);
        }

        pub fn lineWidth(self: *Ctx, w: f32, exec: *Execution) !void {
            (try st(self, exec)).setLineWidth(w);
        }

        pub fn polygonOffset(self: *Ctx, factor: f32, units: f32, exec: *Execution) !void {
            const s = try st(self, exec);
            s.polygon_offset_factor = factor;
            s.polygon_offset_units = units;
        }

        pub fn sampleCoverage(self: *Ctx, value: f32, invert: bool, exec: *Execution) !void {
            const s = try st(self, exec);
            s.sample_coverage_value = std.math.clamp(value, 0, 1);
            s.sample_coverage_invert = invert;
        }

        pub fn hint(self: *Ctx, target: u32, mode: u32, exec: *Execution) !void {
            (try st(self, exec)).setHint(target, mode);
        }

        pub fn stencilFunc(self: *Ctx, func: u32, ref: i32, mask: u32, exec: *Execution) !void {
            (try st(self, exec)).stencilFunc(gl.FRONT_AND_BACK, func, ref, mask);
        }

        pub fn stencilFuncSeparate(self: *Ctx, face: u32, func: u32, ref: i32, mask: u32, exec: *Execution) !void {
            (try st(self, exec)).stencilFunc(face, func, ref, mask);
        }

        pub fn stencilOp(self: *Ctx, fail: u32, zfail: u32, zpass: u32, exec: *Execution) !void {
            (try st(self, exec)).stencilOp(gl.FRONT_AND_BACK, fail, zfail, zpass);
        }

        pub fn stencilOpSeparate(self: *Ctx, face: u32, fail: u32, zfail: u32, zpass: u32, exec: *Execution) !void {
            (try st(self, exec)).stencilOp(face, fail, zfail, zpass);
        }

        pub fn stencilMask(self: *Ctx, mask: u32, exec: *Execution) !void {
            (try st(self, exec)).stencilMask(gl.FRONT_AND_BACK, mask);
        }

        pub fn stencilMaskSeparate(self: *Ctx, face: u32, mask: u32, exec: *Execution) !void {
            (try st(self, exec)).stencilMask(face, mask);
        }

        pub fn pixelStorei(self: *Ctx, pname: u32, param: i32, exec: *Execution) !void {
            (try st(self, exec)).pixelStorei(pname, param);
        }

        pub fn clear(self: *Ctx, mask: u32, exec: *Execution) !void {
            (try synced(self, exec)).clear(mask);
        }

        // == Buffers ==

        pub fn createBuffer(self: *Ctx, exec: *Execution) !*WebGLBuffer {
            return (try st(self, exec)).createBuffer();
        }

        pub fn deleteBuffer(self: *Ctx, buffer: ?*WebGLBuffer, exec: *Execution) !void {
            (try st(self, exec)).deleteBuffer(buffer);
        }

        pub fn isBuffer(self: *Ctx, buffer: ?*WebGLBuffer, exec: *Execution) !bool {
            return (try st(self, exec)).isBuffer(buffer);
        }

        pub fn bindBuffer(self: *Ctx, target: u32, buffer: ?*WebGLBuffer, exec: *Execution) !void {
            (try st(self, exec)).bindBuffer(target, buffer);
        }

        /// bufferData(target, size | data, usage[, srcOffset[, length]]).
        pub fn bufferData(self: *Ctx, target: u32, data: js.Value, usage: u32, src_offset: ?u32, length: ?u32, exec: *Execution) !void {
            const s = try st(self, exec);
            if (data.isNumber()) {
                const size = try data.toZig(i64);
                return s.bufferData(target, .{ .size = size }, usage);
            }
            if (data.isNullOrUndefined()) return s.setError(gl.INVALID_VALUE);
            const bytes = (try sourceBytes(s, data, src_offset, length)) orelse return;
            try s.bufferData(target, .{ .data = bytes }, usage);
        }

        /// An ArrayBuffer / view, from element `src_offset`, `length` elements
        /// (0: the rest).
        fn sourceBytes(s: *State, data: js.Value, src_offset: ?u32, length: ?u32) !?[]const u8 {
            if (!data.isArrayBuffer() and !data.isArrayBufferView() and !data.isSharedArrayBuffer()) return error.InvalidArgument;
            const src = try data.toZig(js.AllowSharedBufferSource);
            const elem: usize = if (data.isArrayBufferView()) viewElementSize(viewType(data)) else 1;
            const off = @as(usize, src_offset orelse 0) * elem;
            if (off > src.bytes.len) {
                s.setError(gl.INVALID_VALUE);
                return null;
            }
            var bytes = src.bytes[off..];
            if (length) |l| if (l > 0) {
                const n = @as(usize, l) * elem;
                if (n > bytes.len) {
                    s.setError(gl.INVALID_VALUE);
                    return null;
                }
                bytes = bytes[0..n];
            };
            return bytes;
        }

        pub fn bufferSubData(self: *Ctx, target: u32, offset: i64, data: js.Value, src_offset: ?u32, length: ?u32, exec: *Execution) !void {
            const s = try st(self, exec);
            const bytes = (try sourceBytes(s, data, src_offset, length)) orelse return;
            s.bufferSubData(target, offset, bytes);
        }

        pub fn copyBufferSubData(self: *Ctx, read_target: u32, write_target: u32, read_offset: i64, write_offset: i64, size: i64, exec: *Execution) !void {
            (try st(self, exec)).copyBufferSubData(read_target, write_target, read_offset, write_offset, size);
        }

        pub fn getBufferSubData(self: *Ctx, target: u32, src_offset: i64, dst: js.Value, dst_offset: ?u32, length: ?u32, exec: *Execution) !void {
            const s = try st(self, exec);
            const bytes = (try sourceBytes(s, dst, dst_offset, length)) orelse return;
            s.getBufferSubData(target, src_offset, @constCast(bytes));
        }

        pub fn getBufferParameter(self: *Ctx, target: u32, pname: u32, exec: *Execution) !?i64 {
            return (try st(self, exec)).getBufferParameter(target, pname);
        }

        pub fn bindBufferBase(self: *Ctx, target: u32, index: u32, buffer: ?*WebGLBuffer, exec: *Execution) !void {
            (try st(self, exec)).bindBufferIndexed(target, index, buffer, null);
        }

        pub fn bindBufferRange(self: *Ctx, target: u32, index: u32, buffer: ?*WebGLBuffer, offset: i64, size: i64, exec: *Execution) !void {
            (try st(self, exec)).bindBufferIndexed(target, index, buffer, .{ .offset = offset, .size = size });
        }

        pub const IndexedResult = union(enum) { buffer: *WebGLBuffer, int: i64 };

        pub fn getIndexedParameter(self: *Ctx, pname: u32, index: u32, exec: *Execution) !?IndexedResult {
            return switch ((try st(self, exec)).getIndexedParameter(pname, index) orelse return null) {
                .int => |i| .{ .int = i },
                .buffer => |b| if (b) |buf| .{ .buffer = buf } else null,
            };
        }

        // == Vertex attributes ==

        pub fn enableVertexAttribArray(self: *Ctx, index: u32, exec: *Execution) !void {
            (try st(self, exec)).enableVertexAttribArray(index, true);
        }

        pub fn disableVertexAttribArray(self: *Ctx, index: u32, exec: *Execution) !void {
            (try st(self, exec)).enableVertexAttribArray(index, false);
        }

        pub fn vertexAttribPointer(self: *Ctx, index: u32, size: i32, type_: u32, normalized: bool, stride: i32, offset: i64, exec: *Execution) !void {
            (try st(self, exec)).vertexAttribPointer(index, size, type_, normalized, stride, offset, false);
        }

        pub fn vertexAttribIPointer(self: *Ctx, index: u32, size: i32, type_: u32, stride: i32, offset: i64, exec: *Execution) !void {
            (try st(self, exec)).vertexAttribPointer(index, size, type_, false, stride, offset, true);
        }

        pub fn vertexAttribDivisor(self: *Ctx, index: u32, divisor: u32, exec: *Execution) !void {
            (try st(self, exec)).vertexAttribDivisor(index, divisor);
        }

        fn attribf(self: *Ctx, index: u32, values: []const f32, exec: *Execution) !void {
            const s = try st(self, exec);
            var v: [4]u32 = .{ 0, 0, 0, @bitCast(@as(f32, 1)) };
            for (values, 0..) |f, i| v[i] = @bitCast(f);
            s.setCurrentAttrib(index, .float, v);
        }

        pub fn vertexAttrib1f(self: *Ctx, index: u32, x: f32, exec: *Execution) !void {
            try attribf(self, index, &.{x}, exec);
        }

        pub fn vertexAttrib2f(self: *Ctx, index: u32, x: f32, y: f32, exec: *Execution) !void {
            try attribf(self, index, &.{ x, y }, exec);
        }

        pub fn vertexAttrib3f(self: *Ctx, index: u32, x: f32, y: f32, z: f32, exec: *Execution) !void {
            try attribf(self, index, &.{ x, y, z }, exec);
        }

        pub fn vertexAttrib4f(self: *Ctx, index: u32, x: f32, y: f32, z: f32, w: f32, exec: *Execution) !void {
            try attribf(self, index, &.{ x, y, z, w }, exec);
        }

        fn attribfv(self: *Ctx, index: u32, values: []const f32, comptime n: usize, exec: *Execution) !void {
            const s = try st(self, exec);
            if (values.len < n) return s.setError(gl.INVALID_VALUE);
            try attribf(self, index, values[0..n], exec);
        }

        pub fn vertexAttrib1fv(self: *Ctx, index: u32, values: []const f32, exec: *Execution) !void {
            try attribfv(self, index, values, 1, exec);
        }

        pub fn vertexAttrib2fv(self: *Ctx, index: u32, values: []const f32, exec: *Execution) !void {
            try attribfv(self, index, values, 2, exec);
        }

        pub fn vertexAttrib3fv(self: *Ctx, index: u32, values: []const f32, exec: *Execution) !void {
            try attribfv(self, index, values, 3, exec);
        }

        pub fn vertexAttrib4fv(self: *Ctx, index: u32, values: []const f32, exec: *Execution) !void {
            try attribfv(self, index, values, 4, exec);
        }

        pub fn vertexAttribI4i(self: *Ctx, index: u32, x: i32, y: i32, z: i32, w: i32, exec: *Execution) !void {
            (try st(self, exec)).setCurrentAttrib(index, .int, .{ @bitCast(x), @bitCast(y), @bitCast(z), @bitCast(w) });
        }

        pub fn vertexAttribI4ui(self: *Ctx, index: u32, x: u32, y: u32, z: u32, w: u32, exec: *Execution) !void {
            (try st(self, exec)).setCurrentAttrib(index, .uint, .{ x, y, z, w });
        }

        pub fn vertexAttribI4iv(self: *Ctx, index: u32, v: []const i32, exec: *Execution) !void {
            const s = try st(self, exec);
            if (v.len < 4) return s.setError(gl.INVALID_VALUE);
            s.setCurrentAttrib(index, .int, .{ @bitCast(v[0]), @bitCast(v[1]), @bitCast(v[2]), @bitCast(v[3]) });
        }

        pub fn vertexAttribI4uiv(self: *Ctx, index: u32, v: []const u32, exec: *Execution) !void {
            const s = try st(self, exec);
            if (v.len < 4) return s.setError(gl.INVALID_VALUE);
            s.setCurrentAttrib(index, .uint, v[0..4].*);
        }

        pub const VertexAttribValue = union(enum) {
            bool: bool,
            int: i64,
            buffer: *WebGLBuffer,
            f32s: js.TypedArray(f32),
            i32s: js.TypedArray(i32),
            u32s: js.TypedArray(u32),
        };

        pub fn getVertexAttrib(self: *Ctx, index: u32, pname: u32, exec: *Execution) !?VertexAttribValue {
            const s = try st(self, exec);
            const v = s.getVertexAttrib(index, pname) orelse return null;
            return switch (v) {
                .bool => |b| .{ .bool = b },
                .int => |i| .{ .int = i },
                .buffer => |b| if (b) |buf| .{ .buffer = buf } else null,
                .current => |c| switch (c.kind) {
                    .float => blk: {
                        const out = try exec.call_arena.alloc(f32, 4);
                        for (out, c.values) |*o, bits| o.* = @bitCast(bits);
                        break :blk .{ .f32s = .{ .values = out } };
                    },
                    .int => blk: {
                        const out = try exec.call_arena.alloc(i32, 4);
                        for (out, c.values) |*o, bits| o.* = @bitCast(bits);
                        break :blk .{ .i32s = .{ .values = out } };
                    },
                    .uint => .{ .u32s = .{ .values = try exec.call_arena.dupe(u32, &c.values) } },
                },
            };
        }

        pub fn getVertexAttribOffset(self: *Ctx, index: u32, pname: u32, exec: *Execution) !i64 {
            return (try st(self, exec)).getVertexAttribOffset(index, pname);
        }

        // == Vertex arrays (WebGL 2) ==

        pub fn createVertexArray(self: *Ctx, exec: *Execution) !*WebGLVertexArrayObject {
            return extensions.createVertexArray(try st(self, exec), WebGLVertexArrayObject);
        }

        pub fn deleteVertexArray(self: *Ctx, vao: ?*WebGLVertexArrayObject, exec: *Execution) !void {
            extensions.deleteVertexArray(try st(self, exec), vao);
        }

        pub fn isVertexArray(self: *Ctx, vao: ?*WebGLVertexArrayObject, exec: *Execution) !bool {
            return extensions.isVertexArray(try st(self, exec), vao);
        }

        pub fn bindVertexArray(self: *Ctx, vao: ?*WebGLVertexArrayObject, exec: *Execution) !void {
            extensions.bindVertexArray(try st(self, exec), vao);
        }

        // == Drawing ==

        pub fn drawArrays(self: *Ctx, mode: u32, first: i32, count: i32, exec: *Execution) !void {
            try raster.drawArrays(try st(self, exec), mode, first, count, 1);
        }

        pub fn drawElements(self: *Ctx, mode: u32, count: i32, type_: u32, offset: i64, exec: *Execution) !void {
            try raster.drawElements(try st(self, exec), mode, count, type_, offset, 1);
        }

        pub fn drawArraysInstanced(self: *Ctx, mode: u32, first: i32, count: i32, instances: i32, exec: *Execution) !void {
            try raster.drawArrays(try st(self, exec), mode, first, count, instances);
        }

        pub fn drawElementsInstanced(self: *Ctx, mode: u32, count: i32, type_: u32, offset: i64, instances: i32, exec: *Execution) !void {
            try raster.drawElements(try st(self, exec), mode, count, type_, offset, instances);
        }

        pub fn drawRangeElements(self: *Ctx, mode: u32, start: u32, end: u32, count: i32, type_: u32, offset: i64, exec: *Execution) !void {
            const s = try st(self, exec);
            if (end < start) return s.setError(gl.INVALID_VALUE);
            try raster.drawElements(s, mode, count, type_, offset, 1);
        }

        // == Reading ==

        /// readPixels(x, y, width, height, format, type, dstData[, dstOffset]),
        /// or an offset in the pixel pack buffer (WebGL 2).
        pub fn readPixels(self: *Ctx, x: i32, y: i32, w: i32, h: i32, format: u32, type_: u32, pixels: js.Value, dst_offset: ?u32, exec: *Execution) !void {
            const s = try synced(self, exec);
            if (version == 2) {
                const is_offset = pixels.isNumber();
                if (is_offset != (s.pixel_pack_buffer != null)) return s.setError(gl.INVALID_OPERATION);
                if (is_offset) {
                    const offset = try pixels.toZig(i64);
                    if (offset < 0) return s.setError(gl.INVALID_VALUE);
                    const data = s.pixel_pack_buffer.?._data;
                    if (offset > data.len or !aligned(offset, type_)) return s.setError(gl.INVALID_OPERATION);
                    return s.readPixels(x, y, w, h, format, type_, .{ .bytes = data[@intCast(offset)..], .view_type = State.viewTypeFor(type_) });
                }
            }
            if (pixels.isNullOrUndefined()) return s.setError(gl.INVALID_VALUE);
            if (!pixels.isArrayBufferView()) return error.InvalidArgument;
            const vt = viewType(pixels);
            const bytes = (try viewBytes(pixels, dst_offset orelse 0)) orelse return s.setError(gl.INVALID_VALUE);
            s.readPixels(x, y, w, h, format, type_, .{ .bytes = bytes, .view_type = vt });
        }

        /// Whether an offset in a pixel buffer suits elements of `type_`.
        fn aligned(offset: i64, type_: u32) bool {
            const view = State.viewTypeFor(type_);
            return view == 0 or @mod(offset, @as(i64, @intCast(viewElementSize(view)))) == 0;
        }

        // == Queries and syncs ==

        pub fn createQuery(self: *Ctx, exec: *Execution) !*WebGLQuery {
            return exec._factory.create(WebGLQuery{ ._owner = try st(self, exec) });
        }

        pub fn deleteQuery(self: *Ctx, q: ?*WebGLQuery, exec: *Execution) !void {
            waits.deleteQuery(try st(self, exec), q);
        }

        pub fn isQuery(self: *Ctx, q: ?*WebGLQuery, exec: *Execution) !bool {
            return waits.isQuery(try st(self, exec), q);
        }

        pub fn beginQuery(self: *Ctx, target: u32, q: *WebGLQuery, exec: *Execution) !void {
            waits.beginQuery(try st(self, exec), target, q);
        }

        pub fn endQuery(self: *Ctx, target: u32, exec: *Execution) !void {
            waits.endQuery(try st(self, exec), target);
        }

        pub const QueryResult = union(enum) { query: *WebGLQuery, int: i64 };

        pub fn getQuery(self: *Ctx, target: u32, pname: u32, exec: *Execution) !?QueryResult {
            const s = try st(self, exec);
            if (s.ext.disjoint_timer_query and pname == gl.QUERY_COUNTER_BITS_EXT) {
                return .{ .int = waits.counterBits(s, target) orelse return null };
            }
            return .{ .query = waits.getQuery(s, target, pname) orelse return null };
        }

        pub fn getQueryParameter(self: *Ctx, q: *WebGLQuery, pname: u32, exec: *Execution) !?ObjectParameter {
            return switch (waits.getQueryParameter(try st(self, exec), q, pname) orelse return null) {
                .int => |i| .{ .int = i },
                .bool => |b| .{ .bool = b },
            };
        }

        pub fn fenceSync(self: *Ctx, condition: u32, flags: u32, exec: *Execution) !?*WebGLSync {
            return waits.fenceSync(try st(self, exec), condition, flags);
        }

        pub fn isSync(self: *Ctx, sync: ?*WebGLSync, exec: *Execution) !bool {
            return waits.isSync(try st(self, exec), sync);
        }

        pub fn deleteSync(self: *Ctx, sync: ?*WebGLSync, exec: *Execution) !void {
            waits.deleteSync(try st(self, exec), sync);
        }

        pub fn getSyncParameter(self: *Ctx, sync: *WebGLSync, pname: u32, exec: *Execution) !?i64 {
            return waits.getSyncParameter(try st(self, exec), sync, pname);
        }

        pub fn clientWaitSync(self: *Ctx, sync: *WebGLSync, flags: u32, timeout: f64, exec: *Execution) !u32 {
            return waits.clientWaitSync(try st(self, exec), sync, flags, timeout);
        }

        pub fn waitSync(self: *Ctx, sync: *WebGLSync, flags: u32, timeout: f64, exec: *Execution) !void {
            waits.waitSync(try st(self, exec), sync, flags, timeout);
        }

        // == Transform feedback ==

        pub fn createTransformFeedback(self: *Ctx, exec: *Execution) !*WebGLTransformFeedback {
            return exec._factory.create(WebGLTransformFeedback{ ._owner = try st(self, exec) });
        }

        pub fn deleteTransformFeedback(self: *Ctx, f: ?*WebGLTransformFeedback, exec: *Execution) !void {
            feedback.delete(try st(self, exec), f);
        }

        pub fn isTransformFeedback(self: *Ctx, f: ?*WebGLTransformFeedback, exec: *Execution) !bool {
            return feedback.is(try st(self, exec), f);
        }

        pub fn bindTransformFeedback(self: *Ctx, target: u32, f: ?*WebGLTransformFeedback, exec: *Execution) !void {
            feedback.bind(try st(self, exec), target, f);
        }

        pub fn beginTransformFeedback(self: *Ctx, mode: u32, exec: *Execution) !void {
            feedback.begin(try st(self, exec), mode);
        }

        pub fn endTransformFeedback(self: *Ctx, exec: *Execution) !void {
            feedback.end(try st(self, exec));
        }

        pub fn pauseTransformFeedback(self: *Ctx, exec: *Execution) !void {
            feedback.pause(try st(self, exec));
        }

        pub fn resumeTransformFeedback(self: *Ctx, exec: *Execution) !void {
            feedback.unpause(try st(self, exec));
        }

        pub fn transformFeedbackVaryings(self: *Ctx, p: *WebGLProgram, names: []const []const u8, mode: u32, exec: *Execution) !void {
            try program.transformFeedbackVaryings(try st(self, exec), p, names, mode);
        }

        pub fn getTransformFeedbackVarying(self: *Ctx, p: *WebGLProgram, index: u32, exec: *Execution) !?*WebGLActiveInfo {
            return program.getTransformFeedbackVarying(try st(self, exec), p, index);
        }

        // == Shaders and programs ==

        pub fn createShader(self: *Ctx, type_: u32, exec: *Execution) !?*WebGLShader {
            return program.createShader(try st(self, exec), type_);
        }

        pub fn shaderSource(self: *Ctx, shader: *WebGLShader, source: []const u8, exec: *Execution) !void {
            try program.shaderSource(try st(self, exec), shader, source);
        }

        pub fn compileShader(self: *Ctx, shader: *WebGLShader, exec: *Execution) !void {
            try program.compileShader(try st(self, exec), shader);
        }

        pub fn getShaderParameter(self: *Ctx, shader: *WebGLShader, pname: u32, exec: *Execution) !?ObjectParameter {
            const v = program.getShaderParameter(try st(self, exec), shader, pname) orelse return null;
            return switch (v) {
                .int => |i| .{ .int = i },
                .bool => |b| .{ .bool = b },
            };
        }

        pub fn getShaderInfoLog(self: *Ctx, shader: *WebGLShader, exec: *Execution) !?[]const u8 {
            return program.getShaderInfoLog(try st(self, exec), shader);
        }

        pub fn getShaderSource(self: *Ctx, shader: *WebGLShader, exec: *Execution) !?[]const u8 {
            return program.getShaderSource(try st(self, exec), shader);
        }

        pub fn deleteShader(self: *Ctx, shader: ?*WebGLShader, exec: *Execution) !void {
            program.deleteShader(try st(self, exec), shader);
        }

        pub fn isShader(self: *Ctx, shader: ?*WebGLShader, exec: *Execution) !bool {
            return program.isShader(try st(self, exec), shader);
        }

        /// Desktop GPUs: IEEE single precision for every float precision,
        /// 32-bit ints for every int one.
        pub fn getShaderPrecisionFormat(self: *Ctx, shader_type: u32, precision_type: u32, exec: *Execution) !?*WebGLShaderPrecisionFormat {
            const s = try st(self, exec);
            if (shader_type != gl.VERTEX_SHADER and shader_type != gl.FRAGMENT_SHADER) {
                s.setError(gl.INVALID_ENUM);
                return null;
            }
            const format: WebGLShaderPrecisionFormat = switch (precision_type) {
                gl.LOW_FLOAT, gl.MEDIUM_FLOAT, gl.HIGH_FLOAT => .{ ._range_min = 127, ._range_max = 127, ._precision = 23 },
                gl.LOW_INT, gl.MEDIUM_INT, gl.HIGH_INT => .{ ._range_min = 31, ._range_max = 30, ._precision = 0 },
                else => {
                    s.setError(gl.INVALID_ENUM);
                    return null;
                },
            };
            return try exec._factory.create(format);
        }

        pub fn createProgram(self: *Ctx, exec: *Execution) !*WebGLProgram {
            return program.createProgram(try st(self, exec));
        }

        pub fn deleteProgram(self: *Ctx, p: ?*WebGLProgram, exec: *Execution) !void {
            program.deleteProgram(try st(self, exec), p);
        }

        pub fn isProgram(self: *Ctx, p: ?*WebGLProgram, exec: *Execution) !bool {
            return program.isProgram(try st(self, exec), p);
        }

        pub fn attachShader(self: *Ctx, p: *WebGLProgram, shader: *WebGLShader, exec: *Execution) !void {
            program.attachShader(try st(self, exec), p, shader);
        }

        pub fn detachShader(self: *Ctx, p: *WebGLProgram, shader: *WebGLShader, exec: *Execution) !void {
            program.detachShader(try st(self, exec), p, shader);
        }

        pub fn getAttachedShaders(self: *Ctx, p: *WebGLProgram, exec: *Execution) !?[]const *WebGLShader {
            const shaders = program.getAttachedShaders(try st(self, exec), p) orelse return null;
            var out: std.ArrayList(*WebGLShader) = .empty;
            for (shaders) |maybe| if (maybe) |sh| try out.append(exec.call_arena, sh);
            return out.items;
        }

        pub fn bindAttribLocation(self: *Ctx, p: *WebGLProgram, index: u32, name: []const u8, exec: *Execution) !void {
            try program.bindAttribLocation(try st(self, exec), p, index, name);
        }

        pub fn linkProgram(self: *Ctx, p: *WebGLProgram, exec: *Execution) !void {
            try program.linkProgram(try st(self, exec), p);
        }

        pub fn useProgram(self: *Ctx, p: ?*WebGLProgram, exec: *Execution) !void {
            program.useProgram(try st(self, exec), p);
        }

        pub fn validateProgram(self: *Ctx, p: *WebGLProgram, exec: *Execution) !void {
            program.validateProgram(try st(self, exec), p);
        }

        pub fn getProgramParameter(self: *Ctx, p: *WebGLProgram, pname: u32, exec: *Execution) !?ObjectParameter {
            const v = program.getProgramParameter(try st(self, exec), p, pname) orelse return null;
            return switch (v) {
                .int => |i| .{ .int = i },
                .bool => |b| .{ .bool = b },
            };
        }

        pub fn getProgramInfoLog(self: *Ctx, p: *WebGLProgram, exec: *Execution) !?[]const u8 {
            return program.getProgramInfoLog(try st(self, exec), p);
        }

        pub fn getAttribLocation(self: *Ctx, p: *WebGLProgram, name: []const u8, exec: *Execution) !i32 {
            return program.getAttribLocation(try st(self, exec), p, name);
        }

        pub fn getFragDataLocation(self: *Ctx, p: *WebGLProgram, name: []const u8, exec: *Execution) !i32 {
            return program.getFragDataLocation(try st(self, exec), p, name);
        }

        pub fn getUniformLocation(self: *Ctx, p: *WebGLProgram, name: []const u8, exec: *Execution) !?*WebGLUniformLocation {
            return program.getUniformLocation(try st(self, exec), p, name);
        }

        pub fn getActiveAttrib(self: *Ctx, p: *WebGLProgram, index: u32, exec: *Execution) !?*WebGLActiveInfo {
            return program.getActiveAttrib(try st(self, exec), p, index);
        }

        pub fn getActiveUniform(self: *Ctx, p: *WebGLProgram, index: u32, exec: *Execution) !?*WebGLActiveInfo {
            return program.getActiveUniform(try st(self, exec), p, index);
        }

        pub fn getUniform(self: *Ctx, p: *WebGLProgram, location: *WebGLUniformLocation, exec: *Execution) !?UniformResult {
            const v = (try program.getUniform(try st(self, exec), exec.call_arena, p, location)) orelse return null;
            return switch (v) {
                .float => |f| .{ .float = f },
                .int => |i| .{ .int = i },
                .uint => |u| .{ .uint = u },
                .bool => |b| .{ .bool = b },
                .f32s => |a| .{ .f32s = .{ .values = a } },
                .i32s => |a| .{ .i32s = .{ .values = a } },
                .u32s => |a| .{ .u32s = .{ .values = a } },
                .bools => |a| .{ .bools = a },
            };
        }

        pub const UniformResult = union(enum) {
            float: f32,
            int: i32,
            uint: u32,
            bool: bool,
            f32s: js.TypedArray(f32),
            i32s: js.TypedArray(i32),
            u32s: js.TypedArray(u32),
            bools: []const bool,
        };

        pub fn getUniformBlockIndex(self: *Ctx, p: *WebGLProgram, name: []const u8, exec: *Execution) !u32 {
            return program.getUniformBlockIndex(try st(self, exec), p, name);
        }

        pub fn getActiveUniformBlockName(self: *Ctx, p: *WebGLProgram, index: u32, exec: *Execution) !?[]const u8 {
            return program.getActiveUniformBlockName(try st(self, exec), p, index);
        }

        pub fn uniformBlockBinding(self: *Ctx, p: *WebGLProgram, index: u32, binding: u32, exec: *Execution) !void {
            program.uniformBlockBinding(try st(self, exec), p, index, binding);
        }

        pub const BlockResult = union(enum) { int: i64, bool: bool, u32s: js.TypedArray(u32) };

        pub fn getActiveUniformBlockParameter(self: *Ctx, p: *WebGLProgram, index: u32, pname: u32, exec: *Execution) !?BlockResult {
            return switch ((try program.getActiveUniformBlockParameter(try st(self, exec), exec.call_arena, p, index, pname)) orelse return null) {
                .int => |i| .{ .int = i },
                .bool => |b| .{ .bool = b },
                .indices => |a| .{ .u32s = .{ .values = a } },
            };
        }

        pub fn getUniformIndices(self: *Ctx, p: *WebGLProgram, names: []const []const u8, exec: *Execution) !?[]const u32 {
            return program.getUniformIndices(try st(self, exec), exec.call_arena, p, names);
        }

        pub fn getActiveUniforms(self: *Ctx, p: *WebGLProgram, indices: []const u32, pname: u32, exec: *Execution) !?program.UniformProperties {
            return program.getActiveUniforms(try st(self, exec), exec.call_arena, p, indices, pname);
        }

        // == Uniforms ==

        fn uniformf(self: *Ctx, loc: ?*WebGLUniformLocation, values: []const f32, exec: *Execution) !void {
            program.setUniform(try st(self, exec), loc, .float, @intCast(values.len), .{ .f32s = values }, false);
        }

        fn uniformi(self: *Ctx, loc: ?*WebGLUniformLocation, values: []const i32, exec: *Execution) !void {
            program.setUniform(try st(self, exec), loc, .int, @intCast(values.len), .{ .i32s = values }, false);
        }

        fn uniformui(self: *Ctx, loc: ?*WebGLUniformLocation, values: []const u32, exec: *Execution) !void {
            program.setUniform(try st(self, exec), loc, .uint, @intCast(values.len), .{ .u32s = values }, false);
        }

        /// The [srcOffset, srcOffset + srcLength) part of a uniform*v array.
        fn part(comptime T: type, s: *State, values: []const T, src_offset: ?u32, src_length: ?u32) ?[]const T {
            const off: usize = src_offset orelse 0;
            if (off > values.len) {
                s.setError(gl.INVALID_VALUE);
                return null;
            }
            const rest = values[off..];
            const len: usize = src_length orelse 0;
            if (len == 0) return rest;
            if (len > rest.len) {
                s.setError(gl.INVALID_VALUE);
                return null;
            }
            return rest[0..len];
        }

        fn uniformv(self: *Ctx, comptime T: type, kind: program.Kind, comps: u32, loc: ?*WebGLUniformLocation, values: []const T, src_offset: ?u32, src_length: ?u32, transpose: bool, exec: *Execution) !void {
            const s = try st(self, exec);
            const data = part(T, s, values, src_offset, src_length) orelse return;
            const v: program.Values = switch (T) {
                f32 => .{ .f32s = data },
                i32 => .{ .i32s = data },
                u32 => .{ .u32s = data },
                else => unreachable,
            };
            program.setUniform(s, loc, kind, comps, v, transpose);
        }

        pub fn uniform1f(self: *Ctx, loc: ?*WebGLUniformLocation, x: f32, exec: *Execution) !void {
            try uniformf(self, loc, &.{x}, exec);
        }
        pub fn uniform2f(self: *Ctx, loc: ?*WebGLUniformLocation, x: f32, y: f32, exec: *Execution) !void {
            try uniformf(self, loc, &.{ x, y }, exec);
        }
        pub fn uniform3f(self: *Ctx, loc: ?*WebGLUniformLocation, x: f32, y: f32, z: f32, exec: *Execution) !void {
            try uniformf(self, loc, &.{ x, y, z }, exec);
        }
        pub fn uniform4f(self: *Ctx, loc: ?*WebGLUniformLocation, x: f32, y: f32, z: f32, w: f32, exec: *Execution) !void {
            try uniformf(self, loc, &.{ x, y, z, w }, exec);
        }
        pub fn uniform1i(self: *Ctx, loc: ?*WebGLUniformLocation, x: i32, exec: *Execution) !void {
            try uniformi(self, loc, &.{x}, exec);
        }
        pub fn uniform2i(self: *Ctx, loc: ?*WebGLUniformLocation, x: i32, y: i32, exec: *Execution) !void {
            try uniformi(self, loc, &.{ x, y }, exec);
        }
        pub fn uniform3i(self: *Ctx, loc: ?*WebGLUniformLocation, x: i32, y: i32, z: i32, exec: *Execution) !void {
            try uniformi(self, loc, &.{ x, y, z }, exec);
        }
        pub fn uniform4i(self: *Ctx, loc: ?*WebGLUniformLocation, x: i32, y: i32, z: i32, w: i32, exec: *Execution) !void {
            try uniformi(self, loc, &.{ x, y, z, w }, exec);
        }
        pub fn uniform1ui(self: *Ctx, loc: ?*WebGLUniformLocation, x: u32, exec: *Execution) !void {
            try uniformui(self, loc, &.{x}, exec);
        }
        pub fn uniform2ui(self: *Ctx, loc: ?*WebGLUniformLocation, x: u32, y: u32, exec: *Execution) !void {
            try uniformui(self, loc, &.{ x, y }, exec);
        }
        pub fn uniform3ui(self: *Ctx, loc: ?*WebGLUniformLocation, x: u32, y: u32, z: u32, exec: *Execution) !void {
            try uniformui(self, loc, &.{ x, y, z }, exec);
        }
        pub fn uniform4ui(self: *Ctx, loc: ?*WebGLUniformLocation, x: u32, y: u32, z: u32, w: u32, exec: *Execution) !void {
            try uniformui(self, loc, &.{ x, y, z, w }, exec);
        }

        pub fn uniform1fv(self: *Ctx, loc: ?*WebGLUniformLocation, v: []const f32, o: ?u32, l: ?u32, exec: *Execution) !void {
            try uniformv(self, f32, .float, 1, loc, v, o, l, false, exec);
        }
        pub fn uniform2fv(self: *Ctx, loc: ?*WebGLUniformLocation, v: []const f32, o: ?u32, l: ?u32, exec: *Execution) !void {
            try uniformv(self, f32, .float, 2, loc, v, o, l, false, exec);
        }
        pub fn uniform3fv(self: *Ctx, loc: ?*WebGLUniformLocation, v: []const f32, o: ?u32, l: ?u32, exec: *Execution) !void {
            try uniformv(self, f32, .float, 3, loc, v, o, l, false, exec);
        }
        pub fn uniform4fv(self: *Ctx, loc: ?*WebGLUniformLocation, v: []const f32, o: ?u32, l: ?u32, exec: *Execution) !void {
            try uniformv(self, f32, .float, 4, loc, v, o, l, false, exec);
        }
        pub fn uniform1iv(self: *Ctx, loc: ?*WebGLUniformLocation, v: []const i32, o: ?u32, l: ?u32, exec: *Execution) !void {
            try uniformv(self, i32, .int, 1, loc, v, o, l, false, exec);
        }
        pub fn uniform2iv(self: *Ctx, loc: ?*WebGLUniformLocation, v: []const i32, o: ?u32, l: ?u32, exec: *Execution) !void {
            try uniformv(self, i32, .int, 2, loc, v, o, l, false, exec);
        }
        pub fn uniform3iv(self: *Ctx, loc: ?*WebGLUniformLocation, v: []const i32, o: ?u32, l: ?u32, exec: *Execution) !void {
            try uniformv(self, i32, .int, 3, loc, v, o, l, false, exec);
        }
        pub fn uniform4iv(self: *Ctx, loc: ?*WebGLUniformLocation, v: []const i32, o: ?u32, l: ?u32, exec: *Execution) !void {
            try uniformv(self, i32, .int, 4, loc, v, o, l, false, exec);
        }
        pub fn uniform1uiv(self: *Ctx, loc: ?*WebGLUniformLocation, v: []const u32, o: ?u32, l: ?u32, exec: *Execution) !void {
            try uniformv(self, u32, .uint, 1, loc, v, o, l, false, exec);
        }
        pub fn uniform2uiv(self: *Ctx, loc: ?*WebGLUniformLocation, v: []const u32, o: ?u32, l: ?u32, exec: *Execution) !void {
            try uniformv(self, u32, .uint, 2, loc, v, o, l, false, exec);
        }
        pub fn uniform3uiv(self: *Ctx, loc: ?*WebGLUniformLocation, v: []const u32, o: ?u32, l: ?u32, exec: *Execution) !void {
            try uniformv(self, u32, .uint, 3, loc, v, o, l, false, exec);
        }
        pub fn uniform4uiv(self: *Ctx, loc: ?*WebGLUniformLocation, v: []const u32, o: ?u32, l: ?u32, exec: *Execution) !void {
            try uniformv(self, u32, .uint, 4, loc, v, o, l, false, exec);
        }

        pub fn uniformMatrix2fv(self: *Ctx, loc: ?*WebGLUniformLocation, t: bool, v: []const f32, o: ?u32, l: ?u32, exec: *Execution) !void {
            try uniformv(self, f32, .matrix, 4, loc, v, o, l, t, exec);
        }
        pub fn uniformMatrix3fv(self: *Ctx, loc: ?*WebGLUniformLocation, t: bool, v: []const f32, o: ?u32, l: ?u32, exec: *Execution) !void {
            try uniformv(self, f32, .matrix, 9, loc, v, o, l, t, exec);
        }
        pub fn uniformMatrix4fv(self: *Ctx, loc: ?*WebGLUniformLocation, t: bool, v: []const f32, o: ?u32, l: ?u32, exec: *Execution) !void {
            try uniformv(self, f32, .matrix, 16, loc, v, o, l, t, exec);
        }
        pub fn uniformMatrix2x3fv(self: *Ctx, loc: ?*WebGLUniformLocation, t: bool, v: []const f32, o: ?u32, l: ?u32, exec: *Execution) !void {
            try uniformv(self, f32, .matrix, 6, loc, v, o, l, t, exec);
        }
        pub fn uniformMatrix2x4fv(self: *Ctx, loc: ?*WebGLUniformLocation, t: bool, v: []const f32, o: ?u32, l: ?u32, exec: *Execution) !void {
            try uniformv(self, f32, .matrix, 8, loc, v, o, l, t, exec);
        }
        pub fn uniformMatrix3x2fv(self: *Ctx, loc: ?*WebGLUniformLocation, t: bool, v: []const f32, o: ?u32, l: ?u32, exec: *Execution) !void {
            try uniformv(self, f32, .matrix, 6, loc, v, o, l, t, exec);
        }
        pub fn uniformMatrix3x4fv(self: *Ctx, loc: ?*WebGLUniformLocation, t: bool, v: []const f32, o: ?u32, l: ?u32, exec: *Execution) !void {
            try uniformv(self, f32, .matrix, 12, loc, v, o, l, t, exec);
        }
        pub fn uniformMatrix4x2fv(self: *Ctx, loc: ?*WebGLUniformLocation, t: bool, v: []const f32, o: ?u32, l: ?u32, exec: *Execution) !void {
            try uniformv(self, f32, .matrix, 8, loc, v, o, l, t, exec);
        }
        pub fn uniformMatrix4x3fv(self: *Ctx, loc: ?*WebGLUniformLocation, t: bool, v: []const f32, o: ?u32, l: ?u32, exec: *Execution) !void {
            try uniformv(self, f32, .matrix, 12, loc, v, o, l, t, exec);
        }

        // == Textures ==

        pub fn createTexture(self: *Ctx, exec: *Execution) !*WebGLTexture {
            return texture.createTexture(try st(self, exec));
        }

        pub fn deleteTexture(self: *Ctx, t: ?*WebGLTexture, exec: *Execution) !void {
            texture.deleteTexture(try st(self, exec), t);
        }

        pub fn isTexture(self: *Ctx, t: ?*WebGLTexture, exec: *Execution) !bool {
            return texture.isTexture(try st(self, exec), t);
        }

        pub fn bindTexture(self: *Ctx, target: u32, t: ?*WebGLTexture, exec: *Execution) !void {
            texture.bindTexture(try st(self, exec), target, t);
        }

        pub fn activeTexture(self: *Ctx, unit: u32, exec: *Execution) !void {
            texture.activeTexture(try st(self, exec), unit);
        }

        pub fn texParameteri(self: *Ctx, target: u32, pname: u32, param: i32, exec: *Execution) !void {
            texture.texParameter(try st(self, exec), target, pname, .{ .int = param });
        }

        pub fn texParameterf(self: *Ctx, target: u32, pname: u32, param: f32, exec: *Execution) !void {
            texture.texParameter(try st(self, exec), target, pname, .{ .float = param });
        }

        pub const TexParameterResult = union(enum) { int: i64, float: f32, bool: bool };

        pub fn getTexParameter(self: *Ctx, target: u32, pname: u32, exec: *Execution) !?TexParameterResult {
            const v = texture.getTexParameter(try st(self, exec), target, pname) orelse return null;
            return switch (v) {
                .int => |i| .{ .int = i },
                .float => |f| .{ .float = f },
                .bool => |b| .{ .bool = b },
            };
        }

        // == Samplers ==

        pub fn createSampler(self: *Ctx, exec: *Execution) !*WebGLSampler {
            return exec._factory.create(WebGLSampler{ ._owner = try st(self, exec) });
        }

        pub fn deleteSampler(self: *Ctx, sampler: ?*WebGLSampler, exec: *Execution) !void {
            texture.deleteSampler(try st(self, exec), sampler);
        }

        pub fn isSampler(self: *Ctx, sampler: ?*WebGLSampler, exec: *Execution) !bool {
            return texture.isSampler(try st(self, exec), sampler);
        }

        pub fn bindSampler(self: *Ctx, unit: u32, sampler: ?*WebGLSampler, exec: *Execution) !void {
            texture.bindSampler(try st(self, exec), unit, sampler);
        }

        pub fn samplerParameteri(self: *Ctx, sampler: *WebGLSampler, pname: u32, param: i32, exec: *Execution) !void {
            texture.samplerParameter(try st(self, exec), sampler, pname, .{ .int = param });
        }

        pub fn samplerParameterf(self: *Ctx, sampler: *WebGLSampler, pname: u32, param: f32, exec: *Execution) !void {
            texture.samplerParameter(try st(self, exec), sampler, pname, .{ .float = param });
        }

        pub fn getSamplerParameter(self: *Ctx, sampler: *WebGLSampler, pname: u32, exec: *Execution) !?TexParameterResult {
            return switch (texture.getSamplerParameter(try st(self, exec), sampler, pname) orelse return null) {
                .int => |i| .{ .int = i },
                .float => |f| .{ .float = f },
                .bool => |b| .{ .bool = b },
            };
        }

        pub fn generateMipmap(self: *Ctx, target: u32, exec: *Execution) !void {
            try texture.generateMipmap(try st(self, exec), target);
        }

        /// ArrayBufferView pixels (or null) from element `src_offset`.
        fn viewPixels(s: *State, pixels: ?js.Value, src_offset: ?u32) !?texture.Pixels {
            const v = pixels orelse return .{ .bytes = null, .view_type = 0 };
            if (v.isNullOrUndefined()) return .{ .bytes = null, .view_type = 0 };
            if (!v.isArrayBufferView()) return error.InvalidArgument;
            const bytes = (try viewBytes(v, src_offset orelse 0)) orelse {
                s.setError(gl.INVALID_OPERATION);
                return null;
            };
            return .{ .bytes = bytes, .view_type = viewType(v) };
        }

        const DomPixels = struct { w: u32, h: u32, pixels: texture.Pixels };

        /// A DOM source's pixels, as tight top-down RGBA8.
        fn domPixels(s: *const State, value: js.Value, exec: *Execution) !?DomPixels {
            if (!value.isObject()) return error.InvalidArgument;
            const source = value.toZig(TexSource) catch return error.InvalidArgument;
            const arena = exec.local_arena;
            const b: image_codec.Bitmap = switch (source) {
                .canvas => |c| blk: {
                    if (c.isTainted()) return taintedSource("canvas", exec);
                    break :blk try c.contents(arena);
                },
                .offscreen_canvas => |c| blk: {
                    if (c.isTainted()) return taintedSource("canvas", exec);
                    break :blk try c.contents(arena);
                },
                .image_bitmap => |i| blk: {
                    if (i._closed) return null;
                    if (i._tainted) return taintedSource("ImageBitmap", exec);
                    break :blk i.contents();
                },
                .image_data => |d| .{ .width = d._width, .height = d._height, .pixels = try d.bytes(exec.js.local.?, arena), .premultiplied = false },
                .image => |img| blk: {
                    if (img.isTainted()) return taintedSource("image element", exec);
                    // Its own colors, unless premultiplied ones are asked for.
                    if (!s.pixel.unpack.premultiply) if (img._resource) |r| if (try r.straight(arena)) |b| break :blk b;
                    break :blk (try img.contents(exec)) orelse .{ .width = img.getNaturalWidth(), .height = img.getNaturalHeight(), .pixels = &.{} };
                },
                .video => .{ .width = 0, .height = 0, .pixels = &.{} },
            };
            if (b.pixels.len == 0) return try blank(b.width, b.height, exec);
            // An ImageBitmap was given its premultiplication when made.
            const as_is = source == .image_bitmap;
            const want = if (as_is) b.premultiplied else s.pixel.unpack.premultiply;
            // A premultiplying upload from a premultiplied source takes its
            // colors as they are (Chrome: no round trip).
            const raw = want and b.premultiplied;
            return .{ .w = b.width, .h = b.height, .pixels = .{
                .bytes = try b.as(arena, raw),
                .view_type = gl.UNSIGNED_BYTE,
                .tight = true,
                .premultiplied = raw,
                .as_is = as_is,
            } };
        }

        fn taintedSource(comptime what: []const u8, exec: *Execution) anyerror {
            return exec.js.fail(error.SecurityError, "Failed to execute 'texImage2D' on '" ++ (if (version == 1) "WebGLRenderingContext" else "WebGL2RenderingContext") ++ "': " ++
                (if (comptime std.mem.eql(u8, what, "canvas")) "Tainted canvases may not be loaded." else "The " ++ what ++ " contains cross-origin data, and may not be loaded."), .{});
        }

        fn blank(w: u32, h: u32, exec: *Execution) !DomPixels {
            const bytes = try exec.local_arena.alloc(u8, @as(usize, w) * h * 4);
            @memset(bytes, 0);
            return .{ .w = w, .h = h, .pixels = .{ .bytes = bytes, .view_type = gl.UNSIGNED_BYTE, .tight = true } };
        }

        /// pixels: an ArrayBufferView, null, or (WebGL 2) a DOM source or an
        /// offset in the pixel unpack buffer.
        fn uploadPixels(s: *State, pixels: ?js.Value, src_offset: ?u32, type_: u32, exec: *Execution) !?texture.Pixels {
            if (version == 2) {
                const is_offset = if (pixels) |p| p.isNumber() else false;
                if (is_offset != (s.pixel_unpack_buffer != null)) {
                    s.setError(gl.INVALID_OPERATION);
                    return null;
                }
                if (is_offset) {
                    const offset = try pixels.?.toZig(i64);
                    if (offset < 0) {
                        s.setError(gl.INVALID_VALUE);
                        return null;
                    }
                    const data = s.pixel_unpack_buffer.?._data;
                    if (offset > data.len or !aligned(offset, type_)) {
                        s.setError(gl.INVALID_OPERATION);
                        return null;
                    }
                    return .{ .bytes = data[@intCast(offset)..], .view_type = 0, .from_buffer = true };
                }
            }
            if (pixels) |p| {
                if (version == 2 and p.isObject() and !p.isArrayBufferView()) return if (try domPixels(s, p, exec)) |dom| dom.pixels else null;
            }
            return viewPixels(s, pixels, src_offset);
        }

        /// texImage2D(target, level, internalformat, format, type, source)
        /// texImage2D(target, level, internalformat, width, height, border, format, type, pixels[, srcOffset])
        pub fn texImage2D(self: *Ctx, target: u32, level: i32, internalformat: i32, a: js.Value, b: js.Value, c: js.Value, format_: ?u32, type__: ?u32, pixels: ?js.Value, src_offset: ?u32, exec: *Execution) !void {
            const s = try st(self, exec);
            const ifmt: u32 = @bitCast(internalformat);
            if (!c.isNumber()) {
                // The 6-argument form.
                if (s.pixel_unpack_buffer != null) return s.setError(gl.INVALID_OPERATION);
                const dom = (try domPixels(s, c, exec)) orelse return;
                try texture.texImage(s, target, level, ifmt, @intCast(dom.w), @intCast(dom.h), 1, 0, try a.toZig(u32), try b.toZig(u32), dom.pixels);
                return;
            }
            const format = format_ orelse return error.InvalidArgument;
            const type_ = type__ orelse return error.InvalidArgument;
            const px = (try uploadPixels(s, pixels, src_offset, type_, exec)) orelse return;
            try texture.texImage(s, target, level, ifmt, try a.toZig(i32), try b.toZig(i32), 1, try c.toZig(i32), format, type_, px);
        }

        /// texSubImage2D(target, level, x, y, format, type, source)
        /// texSubImage2D(target, level, x, y, width, height, format, type, pixels[, srcOffset])
        pub fn texSubImage2D(self: *Ctx, target: u32, level: i32, x: i32, y: i32, a: js.Value, b: js.Value, c: js.Value, type__: ?u32, pixels: ?js.Value, src_offset: ?u32, exec: *Execution) !void {
            const s = try st(self, exec);
            if (!c.isNumber()) {
                if (s.pixel_unpack_buffer != null) return s.setError(gl.INVALID_OPERATION);
                const dom = (try domPixels(s, c, exec)) orelse return;
                texture.texSubImage(s, target, level, x, y, 0, @intCast(dom.w), @intCast(dom.h), 1, try a.toZig(u32), try b.toZig(u32), dom.pixels);
                return;
            }
            const type_ = type__ orelse return error.InvalidArgument;
            const px = (try uploadPixels(s, pixels, src_offset, type_, exec)) orelse return;
            texture.texSubImage(s, target, level, x, y, 0, try a.toZig(i32), try b.toZig(i32), 1, try c.toZig(u32), type_, px);
        }

        pub fn texImage3D(self: *Ctx, target: u32, level: i32, internalformat: i32, width: i32, height: i32, depth: i32, border: i32, format: u32, type_: u32, pixels: ?js.Value, src_offset: ?u32, exec: *Execution) !void {
            const s = try st(self, exec);
            if (target != gl.TEXTURE_3D and target != gl.TEXTURE_2D_ARRAY) return s.setError(gl.INVALID_ENUM);
            const px = (try uploadPixels(s, pixels, src_offset, type_, exec)) orelse return;
            try texture.texImage(s, target, level, @bitCast(internalformat), width, height, depth, border, format, type_, px);
        }

        pub fn texSubImage3D(self: *Ctx, target: u32, level: i32, x: i32, y: i32, z: i32, width: i32, height: i32, depth: i32, format: u32, type_: u32, pixels: ?js.Value, src_offset: ?u32, exec: *Execution) !void {
            const s = try st(self, exec);
            if (target != gl.TEXTURE_3D and target != gl.TEXTURE_2D_ARRAY) return s.setError(gl.INVALID_ENUM);
            const px = (try uploadPixels(s, pixels, src_offset, type_, exec)) orelse return;
            texture.texSubImage(s, target, level, x, y, z, width, height, depth, format, type_, px);
        }

        pub fn texStorage2D(self: *Ctx, target: u32, levels: i32, internalformat: u32, width: i32, height: i32, exec: *Execution) !void {
            const s = try st(self, exec);
            if (target != gl.TEXTURE_2D and target != gl.TEXTURE_CUBE_MAP) return s.setError(gl.INVALID_ENUM);
            try texture.texStorage(s, target, levels, internalformat, width, height, 1);
        }

        pub fn texStorage3D(self: *Ctx, target: u32, levels: i32, internalformat: u32, width: i32, height: i32, depth: i32, exec: *Execution) !void {
            const s = try st(self, exec);
            if (target != gl.TEXTURE_3D and target != gl.TEXTURE_2D_ARRAY) return s.setError(gl.INVALID_ENUM);
            try texture.texStorage(s, target, levels, internalformat, width, height, depth);
        }

        pub fn copyTexImage2D(self: *Ctx, target: u32, level: i32, internalformat: u32, x: i32, y: i32, width: i32, height: i32, border: i32, exec: *Execution) !void {
            const s = try synced(self, exec);
            if (border != 0) return s.setError(gl.INVALID_VALUE);
            try texture.copyTexImage(s, target, level, internalformat, 0, 0, 0, x, y, width, height);
        }

        pub fn copyTexSubImage3D(self: *Ctx, target: u32, level: i32, xoffset: i32, yoffset: i32, zoffset: i32, x: i32, y: i32, width: i32, height: i32, exec: *Execution) !void {
            const s = try synced(self, exec);
            if (target != gl.TEXTURE_3D and target != gl.TEXTURE_2D_ARRAY) return s.setError(gl.INVALID_ENUM);
            try texture.copyTexImage(s, target, level, null, xoffset, yoffset, zoffset, x, y, width, height);
        }

        pub fn copyTexSubImage2D(self: *Ctx, target: u32, level: i32, xoffset: i32, yoffset: i32, x: i32, y: i32, width: i32, height: i32, exec: *Execution) !void {
            try texture.copyTexImage(try synced(self, exec), target, level, null, xoffset, yoffset, 0, x, y, width, height);
        }

        /// No compressed formats are supported.
        pub fn compressedTexImage2D(self: *Ctx, exec: *Execution) !void {
            (try st(self, exec)).setError(gl.INVALID_ENUM);
        }

        pub fn compressedTexSubImage2D(self: *Ctx, exec: *Execution) !void {
            (try st(self, exec)).setError(gl.INVALID_ENUM);
        }

        // == Renderbuffers and framebuffers ==

        pub fn createRenderbuffer(self: *Ctx, exec: *Execution) !*WebGLRenderbuffer {
            return texture.createRenderbuffer(try st(self, exec));
        }

        pub fn deleteRenderbuffer(self: *Ctx, r: ?*WebGLRenderbuffer, exec: *Execution) !void {
            texture.deleteRenderbuffer(try st(self, exec), r);
        }

        pub fn isRenderbuffer(self: *Ctx, r: ?*WebGLRenderbuffer, exec: *Execution) !bool {
            return texture.isRenderbuffer(try st(self, exec), r);
        }

        pub fn bindRenderbuffer(self: *Ctx, target: u32, r: ?*WebGLRenderbuffer, exec: *Execution) !void {
            texture.bindRenderbuffer(try st(self, exec), target, r);
        }

        pub fn renderbufferStorage(self: *Ctx, target: u32, internalformat: u32, width: i32, height: i32, exec: *Execution) !void {
            try texture.renderbufferStorage(try st(self, exec), target, 0, internalformat, width, height);
        }

        pub fn renderbufferStorageMultisample(self: *Ctx, target: u32, samples: i32, internalformat: u32, width: i32, height: i32, exec: *Execution) !void {
            try texture.renderbufferStorage(try st(self, exec), target, samples, internalformat, width, height);
        }

        pub fn getRenderbufferParameter(self: *Ctx, target: u32, pname: u32, exec: *Execution) !?i64 {
            return texture.getRenderbufferParameter(try st(self, exec), target, pname);
        }

        pub fn getInternalformatParameter(self: *Ctx, target: u32, internalformat: u32, pname: u32, exec: *Execution) !?js.TypedArray(i32) {
            const samples = texture.internalformatSamples(try st(self, exec), target, internalformat, pname) orelse return null;
            return .{ .values = samples };
        }

        pub fn createFramebuffer(self: *Ctx, exec: *Execution) !*WebGLFramebuffer {
            return texture.createFramebuffer(try st(self, exec));
        }

        pub fn deleteFramebuffer(self: *Ctx, fb: ?*WebGLFramebuffer, exec: *Execution) !void {
            texture.deleteFramebuffer(try st(self, exec), fb);
        }

        pub fn isFramebuffer(self: *Ctx, fb: ?*WebGLFramebuffer, exec: *Execution) !bool {
            return texture.isFramebuffer(try st(self, exec), fb);
        }

        pub fn bindFramebuffer(self: *Ctx, target: u32, fb: ?*WebGLFramebuffer, exec: *Execution) !void {
            texture.bindFramebuffer(try st(self, exec), target, fb);
        }

        pub fn checkFramebufferStatus(self: *Ctx, target: u32, exec: *Execution) !u32 {
            return texture.checkFramebufferStatus(try st(self, exec), target);
        }

        pub fn framebufferRenderbuffer(self: *Ctx, target: u32, attachment: u32, rb_target: u32, r: ?*WebGLRenderbuffer, exec: *Execution) !void {
            texture.framebufferRenderbuffer(try st(self, exec), target, attachment, rb_target, r);
        }

        pub fn framebufferTexture2D(self: *Ctx, target: u32, attachment: u32, tex_target: u32, t: ?*WebGLTexture, level: i32, exec: *Execution) !void {
            const s = try st(self, exec);
            if (tex_target != gl.TEXTURE_2D and !(tex_target >= gl.TEXTURE_CUBE_MAP_POSITIVE_X and tex_target <= gl.TEXTURE_CUBE_MAP_NEGATIVE_Z)) return s.setError(gl.INVALID_ENUM);
            texture.framebufferTexture(s, target, attachment, tex_target, t, level, 0);
        }

        pub fn framebufferTextureLayer(self: *Ctx, target: u32, attachment: u32, t: ?*WebGLTexture, level: i32, layer: i32, exec: *Execution) !void {
            texture.framebufferTexture(try st(self, exec), target, attachment, 0, t, level, layer);
        }

        pub const AttachmentResult = union(enum) {
            int: i64,
            texture: *WebGLTexture,
            renderbuffer: *WebGLRenderbuffer,
        };

        pub fn getFramebufferAttachmentParameter(self: *Ctx, target: u32, attachment: u32, pname: u32, exec: *Execution) !?AttachmentResult {
            const v = texture.getFramebufferAttachmentParameter(try st(self, exec), target, attachment, pname) orelse return null;
            return switch (v) {
                .int => |i| .{ .int = i },
                .texture => |t| .{ .texture = t },
                .renderbuffer => |r| .{ .renderbuffer = r },
            };
        }

        pub fn drawBuffers(self: *Ctx, buffers: []const u32, exec: *Execution) !void {
            texture.drawBuffers(try st(self, exec), buffers);
        }

        pub fn readBuffer(self: *Ctx, src: u32, exec: *Execution) !void {
            texture.readBuffer(try st(self, exec), src);
        }

        pub fn blitFramebuffer(self: *Ctx, sx0: i32, sy0: i32, sx1: i32, sy1: i32, dx0: i32, dy0: i32, dx1: i32, dy1: i32, mask: u32, filter: u32, exec: *Execution) !void {
            texture.blitFramebuffer(try synced(self, exec), sx0, sy0, sx1, sy1, dx0, dy0, dx1, dy1, mask, filter);
        }

        fn clearBuffer(s: *State, buffer: u32, drawbuffer: i32, value: [4]u32, kind: enum { float, int, uint }) void {
            const target, const rect = s.clearTarget(switch (buffer) {
                gl.COLOR => gl.COLOR_BUFFER_BIT,
                gl.DEPTH => gl.DEPTH_BUFFER_BIT,
                gl.STENCIL => gl.STENCIL_BUFFER_BIT,
                else => 0,
            }) orelse return;
            if (s.rasterizer_discard) return;
            switch (buffer) {
                gl.COLOR => {
                    if (drawbuffer < 0 or drawbuffer >= objects.max_color_attachments) return s.setError(gl.INVALID_VALUE);
                    const layer = target.colors[@intCast(drawbuffer)] orelse return;
                    const img = layer.image;
                    switch (kind) {
                        .float => {
                            if (img.format.isInteger()) return s.setError(gl.INVALID_OPERATION);
                            var color: [4]f32 = undefined;
                            for (&color, value) |*o, bits| o.* = @bitCast(bits);
                            s.fillColor(layer, rect, color);
                        },
                        .int, .uint => {
                            if (!img.format.isInteger() or (img.format.kind == .sint) != (kind == .int)) return s.setError(gl.INVALID_OPERATION);
                            // Never multisampled.
                            var y = rect.y0;
                            while (y < rect.y1) : (y += 1) {
                                var x = rect.x0;
                                while (x < rect.x1) : (x += 1) img.storeInt(layer.offset() + @as(usize, y) * img.width + x, value, s.color_mask);
                            }
                        },
                    }
                },
                gl.DEPTH => {
                    if (drawbuffer != 0) return s.setError(gl.INVALID_VALUE);
                    if (kind != .float) return s.setError(gl.INVALID_ENUM);
                    s.clearDepthStencil(target, rect, true, false, @bitCast(value[0]), 0);
                },
                gl.STENCIL => {
                    if (drawbuffer != 0) return s.setError(gl.INVALID_VALUE);
                    if (kind != .int) return s.setError(gl.INVALID_ENUM);
                    s.clearDepthStencil(target, rect, false, true, 0, @bitCast(value[0]));
                },
                else => s.setError(gl.INVALID_ENUM),
            }
        }

        fn clearValues(comptime T: type, s: *State, values: []const T, src_offset: ?u32, need: usize) ?[4]u32 {
            const off: usize = src_offset orelse 0;
            if (off > values.len or values.len - off < need) {
                s.setError(gl.INVALID_VALUE);
                return null;
            }
            var out: [4]u32 = .{ 0, 0, 0, 0 };
            for (0..need) |i| out[i] = @bitCast(values[off + i]);
            return out;
        }

        pub fn clearBufferfv(self: *Ctx, buffer: u32, drawbuffer: i32, values: []const f32, src_offset: ?u32, exec: *Execution) !void {
            const s = try synced(self, exec);
            const v = clearValues(f32, s, values, src_offset, if (buffer == gl.COLOR) 4 else 1) orelse return;
            clearBuffer(s, buffer, drawbuffer, v, .float);
        }

        pub fn clearBufferiv(self: *Ctx, buffer: u32, drawbuffer: i32, values: []const i32, src_offset: ?u32, exec: *Execution) !void {
            const s = try synced(self, exec);
            const v = clearValues(i32, s, values, src_offset, if (buffer == gl.COLOR) 4 else 1) orelse return;
            clearBuffer(s, buffer, drawbuffer, v, .int);
        }

        pub fn clearBufferuiv(self: *Ctx, buffer: u32, drawbuffer: i32, values: []const u32, src_offset: ?u32, exec: *Execution) !void {
            const s = try synced(self, exec);
            const v = clearValues(u32, s, values, src_offset, 4) orelse return;
            if (buffer != gl.COLOR) return s.setError(gl.INVALID_ENUM);
            clearBuffer(s, buffer, drawbuffer, v, .uint);
        }

        pub fn clearBufferfi(self: *Ctx, buffer: u32, drawbuffer: i32, depth: f32, stencil: i32, exec: *Execution) !void {
            const s = try synced(self, exec);
            if (buffer != gl.DEPTH_STENCIL) return s.setError(gl.INVALID_ENUM);
            if (drawbuffer != 0) return s.setError(gl.INVALID_VALUE);
            const target, const rect = s.clearTarget(gl.DEPTH_BUFFER_BIT | gl.STENCIL_BUFFER_BIT) orelse return;
            if (s.rasterizer_discard) return;
            s.clearDepthStencil(target, rect, true, true, depth, stencil);
        }

        // == getParameter ==

        pub fn getParameter(self: *Ctx, pname: u32, exec: *Execution) !?Parameter {
            const s = try st(self, exec);
            if (try stateParameter(s, pname, exec)) |p| return p;
            if (version == 2) {
                if (webgl2Parameter(pname)) |p| return p;
            }
            if (constantParameter(s, pname)) |p| return p;
            if (extensionParameter(s, pname)) |p| return p;
            switch (pname) {
                // A new array each time, as in Chrome.
                gl.COMPRESSED_TEXTURE_FORMATS => return .{ .u32s = .{ .values = try exec.call_arena.dupe(u32, s.compressed_formats[0..s.compressed_format_count]) } },
                // Objects that may be unbound.
                gl.ARRAY_BUFFER_BINDING, gl.ELEMENT_ARRAY_BUFFER_BINDING, gl.CURRENT_PROGRAM, gl.FRAMEBUFFER_BINDING, gl.RENDERBUFFER_BINDING, gl.TEXTURE_BINDING_2D, gl.TEXTURE_BINDING_CUBE_MAP => return null,
                gl.VERTEX_ARRAY_BINDING_OES => if (version == 2 or self._extensions[extensionIndex("OES_vertex_array_object")] != null) return null,
                else => {},
            }
            if (version == 2) switch (pname) {
                gl.COPY_READ_BUFFER_BINDING, gl.COPY_WRITE_BUFFER_BINDING, gl.PIXEL_PACK_BUFFER_BINDING, gl.PIXEL_UNPACK_BUFFER_BINDING, gl.UNIFORM_BUFFER_BINDING, gl.TRANSFORM_FEEDBACK_BUFFER_BINDING, gl.READ_FRAMEBUFFER_BINDING, gl.TEXTURE_BINDING_3D, gl.TEXTURE_BINDING_2D_ARRAY, gl.SAMPLER_BINDING, gl.TRANSFORM_FEEDBACK_BINDING => return null,
                else => {},
            };
            s.setError(gl.INVALID_ENUM);
            return null;
        }

        fn extensionIndex(comptime name: []const u8) usize {
            for (extension_names, 0..) |n, i| {
                if (std.mem.eql(u8, n, name)) return i;
            }
            return 0;
        }

        fn f32s(exec: *Execution, values: []const f32) !Parameter {
            return .{ .f32s = .{ .values = try exec.call_arena.dupe(f32, values) } };
        }

        fn i32s(exec: *Execution, values: []const i32) !Parameter {
            return .{ .i32s = .{ .values = try exec.call_arena.dupe(i32, values) } };
        }

        /// Bits of the bound draw framebuffer's attachments.
        fn bufferBits(s: *State, pname: u32) i64 {
            const fb = s.draw_framebuffer orelse return switch (pname) {
                gl.RED_BITS, gl.GREEN_BITS, gl.BLUE_BITS => 8,
                gl.ALPHA_BITS => if (s.attrs.alpha) 8 else 0,
                gl.DEPTH_BITS => if (s.attrs.depth) 24 else 0,
                gl.STENCIL_BITS => if (s.attrs.stencil) 8 else 0,
                else => 0,
            };
            const t = texture.framebufferTarget(s, fb, .draw);
            return switch (pname) {
                gl.RED_BITS, gl.GREEN_BITS, gl.BLUE_BITS, gl.ALPHA_BITS => if (t.colors[0]) |l| l.image.format.bits[pname - gl.RED_BITS] else 0,
                gl.DEPTH_BITS => if (t.depth) |l| l.image.format.depth_bits else 0,
                gl.STENCIL_BITS => if (t.stencil) |l| l.image.format.stencil_bits else 0,
                else => 0,
            };
        }

        fn stateParameter(s: *State, pname: u32, exec: *Execution) !?Parameter {
            const unit = &s.units[s.active_texture];
            return switch (pname) {
                gl.ACTIVE_TEXTURE => .{ .int = gl.TEXTURE0 + s.active_texture },
                gl.ARRAY_BUFFER_BINDING => if (s.array_buffer) |b| .{ .buffer = b } else null,
                gl.ELEMENT_ARRAY_BUFFER_BINDING => if (s.vao().element_buffer) |b| .{ .buffer = b } else null,
                gl.CURRENT_PROGRAM => if (s.program) |p| .{ .program = p } else null,
                gl.FRAMEBUFFER_BINDING => if (s.draw_framebuffer) |f| .{ .framebuffer = f } else null,
                gl.RENDERBUFFER_BINDING => if (s.renderbuffer) |r| .{ .renderbuffer = r } else null,
                gl.TEXTURE_BINDING_2D => if (unit.tex_2d) |t| .{ .texture = t } else null,
                gl.TEXTURE_BINDING_CUBE_MAP => if (unit.cube) |t| .{ .texture = t } else null,
                gl.VERTEX_ARRAY_BINDING_OES => blk: {
                    const obj = s.vao_object orelse break :blk null;
                    if (version == 2) break :blk .{ .vao = @ptrCast(@alignCast(obj)) };
                    break :blk .{ .vao_oes = @ptrCast(@alignCast(obj)) };
                },
                gl.BLEND => .{ .bool = s.blend },
                gl.CULL_FACE => .{ .bool = s.cull_face },
                gl.DEPTH_TEST => .{ .bool = s.depth_test },
                gl.DITHER => .{ .bool = s.dither },
                gl.POLYGON_OFFSET_FILL => .{ .bool = s.polygon_offset_fill },
                gl.SAMPLE_ALPHA_TO_COVERAGE => .{ .bool = s.sample_alpha_to_coverage },
                gl.SAMPLE_COVERAGE => .{ .bool = s.sample_coverage },
                gl.SCISSOR_TEST => .{ .bool = s.scissor_test },
                gl.STENCIL_TEST => .{ .bool = s.stencil_test },
                gl.BLEND_COLOR => try f32s(exec, &s.blend_color),
                gl.COLOR_CLEAR_VALUE => try f32s(exec, &s.clear_color),
                gl.COLOR_WRITEMASK => .{ .bools = try exec.call_arena.dupe(bool, &s.color_mask) },
                gl.DEPTH_RANGE => try f32s(exec, &s.depth_range),
                gl.VIEWPORT => try i32s(exec, &s.viewport),
                gl.SCISSOR_BOX => try i32s(exec, &s.scissor_box),
                gl.BLEND_SRC_RGB => .{ .int = s.blend_src_rgb },
                gl.BLEND_DST_RGB => .{ .int = s.blend_dst_rgb },
                gl.BLEND_SRC_ALPHA => .{ .int = s.blend_src_alpha },
                gl.BLEND_DST_ALPHA => .{ .int = s.blend_dst_alpha },
                gl.BLEND_EQUATION_RGB => .{ .int = s.blend_eq_rgb },
                gl.BLEND_EQUATION_ALPHA => .{ .int = s.blend_eq_alpha },
                gl.CULL_FACE_MODE => .{ .int = s.cull_face_mode },
                gl.FRONT_FACE => .{ .int = s.front_face },
                gl.DEPTH_FUNC => .{ .int = s.depth_func },
                gl.DEPTH_WRITEMASK => .{ .bool = s.depth_mask },
                gl.DEPTH_CLEAR_VALUE => .{ .float = s.clear_depth },
                gl.LINE_WIDTH => .{ .float = s.line_width },
                gl.POLYGON_OFFSET_FACTOR => .{ .float = s.polygon_offset_factor },
                gl.POLYGON_OFFSET_UNITS => .{ .float = s.polygon_offset_units },
                gl.SAMPLE_COVERAGE_VALUE => .{ .float = s.sample_coverage_value },
                gl.SAMPLE_COVERAGE_INVERT => .{ .bool = s.sample_coverage_invert },
                gl.GENERATE_MIPMAP_HINT => .{ .int = s.generate_mipmap_hint },
                gl.PACK_ALIGNMENT => .{ .int = s.pixel.pack_alignment },
                gl.UNPACK_ALIGNMENT => .{ .int = s.pixel.unpack.alignment },
                gl.UNPACK_FLIP_Y_WEBGL => .{ .bool = s.pixel.unpack.flip_y },
                gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL => .{ .bool = s.pixel.unpack.premultiply },
                gl.UNPACK_COLORSPACE_CONVERSION_WEBGL => .{ .int = s.pixel.colorspace_conversion },
                gl.STENCIL_CLEAR_VALUE => .{ .int = s.clear_stencil },
                gl.STENCIL_FUNC => .{ .int = s.stencil_front.func },
                gl.STENCIL_REF => .{ .int = s.stencil_front.ref },
                gl.STENCIL_VALUE_MASK => .{ .int = s.stencil_front.value_mask },
                gl.STENCIL_WRITEMASK => .{ .int = s.stencil_front.writemask },
                gl.STENCIL_FAIL => .{ .int = s.stencil_front.fail },
                gl.STENCIL_PASS_DEPTH_FAIL => .{ .int = s.stencil_front.zfail },
                gl.STENCIL_PASS_DEPTH_PASS => .{ .int = s.stencil_front.zpass },
                gl.STENCIL_BACK_FUNC => .{ .int = s.stencil_back.func },
                gl.STENCIL_BACK_REF => .{ .int = s.stencil_back.ref },
                gl.STENCIL_BACK_VALUE_MASK => .{ .int = s.stencil_back.value_mask },
                gl.STENCIL_BACK_WRITEMASK => .{ .int = s.stencil_back.writemask },
                gl.STENCIL_BACK_FAIL => .{ .int = s.stencil_back.fail },
                gl.STENCIL_BACK_PASS_DEPTH_FAIL => .{ .int = s.stencil_back.zfail },
                gl.STENCIL_BACK_PASS_DEPTH_PASS => .{ .int = s.stencil_back.zpass },
                gl.RED_BITS, gl.GREEN_BITS, gl.BLUE_BITS, gl.ALPHA_BITS, gl.DEPTH_BITS, gl.STENCIL_BITS => .{ .int = bufferBits(s, pname) },
                gl.SAMPLES, gl.SAMPLE_BUFFERS => blk: {
                    const n = if (s.draw_framebuffer) |fb| texture.framebufferTarget(s, fb, .draw).samples else s.defaultSamples();
                    if (n <= 1) break :blk .{ .int = 0 };
                    break :blk .{ .int = if (pname == gl.SAMPLES) n else 1 };
                },
                gl.IMPLEMENTATION_COLOR_READ_FORMAT => .{ .int = if (s.implementationReadFormat()) |f| f[0] else gl.RGBA },
                gl.IMPLEMENTATION_COLOR_READ_TYPE => .{ .int = if (s.implementationReadFormat()) |f| f[1] else gl.UNSIGNED_BYTE },
                gl.FRAGMENT_SHADER_DERIVATIVE_HINT => if (version == 2 or s.ext.standard_derivatives) .{ .int = s.derivative_hint } else null,
                gl.DRAW_BUFFER0...gl.DRAW_BUFFER0 + 7 => blk: {
                    if (version == 1 and !s.ext.draw_buffers) break :blk null;
                    const i = pname - gl.DRAW_BUFFER0;
                    if (s.draw_framebuffer) |fb| break :blk .{ .int = fb._draw_buffers[i] };
                    // Chrome answers every index with the back buffer's.
                    break :blk .{ .int = s.default_draw_buffer };
                },
                gl.MAX_DRAW_BUFFERS_WEBGL, gl.MAX_COLOR_ATTACHMENTS_WEBGL => if (version == 2 or s.ext.draw_buffers) .{ .int = objects.max_color_attachments } else null,
                else => if (version == 2) try webgl2State(s, pname) else null,
            };
        }

        fn webgl2State(s: *State, pname: u32) !?Parameter {
            const unit = &s.units[s.active_texture];
            return switch (pname) {
                gl.COPY_READ_BUFFER_BINDING => if (s.copy_read_buffer) |b| .{ .buffer = b } else null,
                gl.COPY_WRITE_BUFFER_BINDING => if (s.copy_write_buffer) |b| .{ .buffer = b } else null,
                gl.PIXEL_PACK_BUFFER_BINDING => if (s.pixel_pack_buffer) |b| .{ .buffer = b } else null,
                gl.PIXEL_UNPACK_BUFFER_BINDING => if (s.pixel_unpack_buffer) |b| .{ .buffer = b } else null,
                gl.UNIFORM_BUFFER_BINDING => if (s.uniform_buffer) |b| .{ .buffer = b } else null,
                gl.TRANSFORM_FEEDBACK_BUFFER_BINDING => if (s.transform_feedback_buffer) |b| .{ .buffer = b } else null,
                gl.READ_FRAMEBUFFER_BINDING => if (s.read_framebuffer) |f| .{ .framebuffer = f } else null,
                gl.TEXTURE_BINDING_3D => if (unit.tex_3d) |t| .{ .texture = t } else null,
                gl.TEXTURE_BINDING_2D_ARRAY => if (unit.tex_2d_array) |t| .{ .texture = t } else null,
                gl.RASTERIZER_DISCARD => .{ .bool = s.rasterizer_discard },
                gl.READ_BUFFER => .{ .int = if (s.read_framebuffer) |fb| fb._read_buffer else s.default_read_buffer },
                gl.PACK_ROW_LENGTH => .{ .int = s.pixel.pack_row_length },
                gl.PACK_SKIP_ROWS => .{ .int = s.pixel.pack_skip_rows },
                gl.PACK_SKIP_PIXELS => .{ .int = s.pixel.pack_skip_pixels },
                gl.UNPACK_ROW_LENGTH => .{ .int = s.pixel.unpack.row_length },
                gl.UNPACK_SKIP_ROWS => .{ .int = s.pixel.unpack.skip_rows },
                gl.UNPACK_SKIP_PIXELS => .{ .int = s.pixel.unpack.skip_pixels },
                gl.UNPACK_IMAGE_HEIGHT => .{ .int = s.pixel.unpack.image_height },
                gl.UNPACK_SKIP_IMAGES => .{ .int = s.pixel.unpack.skip_images },
                gl.TRANSFORM_FEEDBACK_ACTIVE => .{ .bool = s.feedback()._active },
                gl.TRANSFORM_FEEDBACK_PAUSED => .{ .bool = s.feedback()._paused },
                gl.TRANSFORM_FEEDBACK_BINDING => if (s.feedback_object) |f| .{ .transform_feedback = f } else null,
                gl.SAMPLER_BINDING => if (s.samplers[s.active_texture]) |sm| .{ .sampler = sm } else null,
                else => null,
            };
        }

        /// What a page can only ask for with the extension enabled.
        fn extensionParameter(s: *State, pname: u32) ?Parameter {
            const e = &s.ext;
            return switch (pname) {
                gl.CLIP_ORIGIN_EXT => if (e.clip_control) .{ .int = s.clip_origin } else null,
                gl.CLIP_DEPTH_MODE_EXT => if (e.clip_control) .{ .int = s.clip_depth_mode } else null,
                gl.DEPTH_CLAMP_EXT => if (e.depth_clamp) .{ .bool = s.depth_clamp } else null,
                gl.POLYGON_OFFSET_CLAMP_EXT => if (e.polygon_offset_clamp) .{ .float = s.polygon_offset_clamp } else null,
                gl.MAX_CLIP_DISTANCES_WEBGL, gl.MAX_CULL_DISTANCES_WEBGL, gl.MAX_COMBINED_CLIP_AND_CULL_DISTANCES_WEBGL => if (e.clip_cull_distance) .{ .int = 8 } else null,
                gl.CLIP_DISTANCE0_WEBGL...gl.CLIP_DISTANCE0_WEBGL + 7 => if (e.clip_cull_distance) .{ .bool = s.clip_distances[pname - gl.CLIP_DISTANCE0_WEBGL] } else null,
                gl.MIN_FRAGMENT_INTERPOLATION_OFFSET_OES => if (e.multisample_interpolation) .{ .float = -0.5 } else null,
                gl.MAX_FRAGMENT_INTERPOLATION_OFFSET_OES => if (e.multisample_interpolation) .{ .float = 0.5 } else null,
                gl.FRAGMENT_INTERPOLATION_OFFSET_BITS_OES => if (e.multisample_interpolation) .{ .int = 4 } else null,
                // Blink never gives the GPU's time here.
                gl.TIMESTAMP_EXT => if (e.disjoint_timer_query) .{ .int = 0 } else null,
                gl.GPU_DISJOINT_EXT => if (e.disjoint_timer_query) .{ .bool = false } else null,
                gl.MAX_DUAL_SOURCE_DRAW_BUFFERS_WEBGL => if (e.blend_func_extended) .{ .int = 1 } else null,
                gl.MAX_TEXTURE_MAX_ANISOTROPY_EXT => if (e.texture_filter_anisotropic) .{ .float = 16 } else null,
                else => null,
            };
        }

        /// The GPU's limits and strings.
        fn constantParameter(s: *const State, pname: u32) ?Parameter {
            const gpu = Fingerprint.get().gpu();
            return switch (pname) {
                gl.VENDOR => .{ .string = "WebKit" },
                gl.RENDERER => .{ .string = "WebKit WebGL" },
                gl.VERSION => .{ .string = if (version == 1) "WebGL 1.0 (OpenGL ES 2.0 Chromium)" else "WebGL 2.0 (OpenGL ES 3.0 Chromium)" },
                gl.SHADING_LANGUAGE_VERSION => .{ .string = if (version == 1) "WebGL GLSL ES 1.0 (OpenGL ES GLSL ES 1.0 Chromium)" else "WebGL GLSL ES 3.00 (OpenGL ES GLSL ES 3.0 Chromium)" },
                gl.UNMASKED_VENDOR_WEBGL => if (s.ext.debug_renderer_info) .{ .string = gpu.vendor } else null,
                gl.UNMASKED_RENDERER_WEBGL => if (s.ext.debug_renderer_info) .{ .string = gpu.renderer } else null,

                gl.MAX_TEXTURE_SIZE, gl.MAX_RENDERBUFFER_SIZE, gl.MAX_CUBE_MAP_TEXTURE_SIZE => .{ .int = texture.max_size },
                gl.MAX_VERTEX_ATTRIBS => .{ .int = objects.max_vertex_attribs },
                gl.MAX_TEXTURE_IMAGE_UNITS => .{ .int = limits.current.max_texture_image_units },
                gl.MAX_VERTEX_TEXTURE_IMAGE_UNITS => .{ .int = limits.current.max_vertex_texture_image_units },
                gl.MAX_COMBINED_TEXTURE_IMAGE_UNITS => .{ .int = limits.current.max_combined_texture_image_units },
                gl.MAX_VERTEX_UNIFORM_VECTORS => .{ .int = limits.current.max_vertex_uniform_vectors },
                gl.MAX_VARYING_VECTORS => .{ .int = limits.current.max_varying_vectors },
                gl.MAX_FRAGMENT_UNIFORM_VECTORS => .{ .int = limits.current.max_fragment_uniform_vectors },
                gl.MAX_VIEWPORT_DIMS => .{ .i32s = .{ .values = &.{ limits.current.max_viewport_dims, limits.current.max_viewport_dims } } },
                gl.ALIASED_POINT_SIZE_RANGE => .{ .f32s = .{ .values = &.{ 1, raster.max_point_size } } },
                gl.ALIASED_LINE_WIDTH_RANGE => .{ .f32s = .{ .values = &.{ 1, limits.current.max_line_width } } },
                gl.SUBPIXEL_BITS => .{ .int = 4 },
                else => null,
            };
        }

        fn webgl2Parameter(pname: u32) ?Parameter {
            return switch (pname) {
                gl.MAX_3D_TEXTURE_SIZE => .{ .int = texture.max_3d_size },
                gl.MAX_ARRAY_TEXTURE_LAYERS => .{ .int = 2048 },
                gl.MAX_ELEMENT_INDEX => .{ .int = limits.current.max_element_index },
                gl.MAX_ELEMENTS_VERTICES => .{ .int = limits.current.max_elements_vertices },
                gl.MAX_ELEMENTS_INDICES => .{ .int = limits.current.max_elements_indices },
                gl.MAX_FRAGMENT_INPUT_COMPONENTS => .{ .int = limits.current.max_fragment_input_components },
                gl.MAX_VARYING_COMPONENTS => .{ .int = limits.current.max_varying_vectors * 4 },
                gl.MAX_VERTEX_OUTPUT_COMPONENTS => .{ .int = limits.current.max_vertex_output_components },
                gl.MAX_FRAGMENT_UNIFORM_BLOCKS => .{ .int = limits.current.max_fragment_uniform_blocks },
                gl.MAX_VERTEX_UNIFORM_BLOCKS => .{ .int = limits.current.max_vertex_uniform_blocks },
                gl.MAX_FRAGMENT_UNIFORM_COMPONENTS => .{ .int = limits.current.max_fragment_uniform_vectors * 4 },
                gl.MAX_VERTEX_UNIFORM_COMPONENTS => .{ .int = limits.current.max_vertex_uniform_components },
                gl.MAX_PROGRAM_TEXEL_OFFSET => .{ .int = 7 },
                gl.MIN_PROGRAM_TEXEL_OFFSET => .{ .int = -8 },
                gl.MAX_SAMPLES => .{ .int = 16 },
                gl.MAX_SERVER_WAIT_TIMEOUT => .{ .float = limits.current.max_server_wait_timeout },
                gl.MAX_CLIENT_WAIT_TIMEOUT_WEBGL => .{ .int = 0 },
                gl.MAX_TEXTURE_LOD_BIAS => .{ .float = limits.current.max_texture_lod_bias },
                gl.MAX_TRANSFORM_FEEDBACK_INTERLEAVED_COMPONENTS => .{ .int = limits.current.max_transform_feedback_interleaved_components },
                gl.MAX_TRANSFORM_FEEDBACK_SEPARATE_ATTRIBS, gl.MAX_TRANSFORM_FEEDBACK_SEPARATE_COMPONENTS => .{ .int = 4 },
                gl.MAX_UNIFORM_BLOCK_SIZE => .{ .int = 65536 },
                gl.MAX_UNIFORM_BUFFER_BINDINGS => .{ .int = limits.current.max_uniform_buffer_bindings },
                gl.MAX_COMBINED_UNIFORM_BLOCKS => .{ .int = limits.current.max_combined_uniform_blocks },
                gl.MAX_COMBINED_FRAGMENT_UNIFORM_COMPONENTS => .{ .int = limits.current.max_combined_fragment_uniform_components },
                gl.MAX_COMBINED_VERTEX_UNIFORM_COMPONENTS => .{ .int = limits.current.max_combined_vertex_uniform_components },
                gl.UNIFORM_BUFFER_OFFSET_ALIGNMENT => .{ .int = limits.current.uniform_buffer_offset_alignment },
                else => null,
            };
        }
    };
}
