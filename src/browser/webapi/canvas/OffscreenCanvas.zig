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

const std = @import("std");
const js = @import("../../js/js.zig");

const Page = @import("../../Page.zig");
const Blob = @import("../Blob.zig");
const Canvas = @import("../element/html/Canvas.zig");
const Surface = @import("Surface.zig");
const context2d = @import("context2d.zig");
const ImageBitmap = @import("ImageBitmap.zig");
const OffscreenCanvasRenderingContext2D = @import("OffscreenCanvasRenderingContext2D.zig");
const WebGLRenderingContext = @import("WebGLRenderingContext.zig");
const WebGL2RenderingContext = @import("WebGL2RenderingContext.zig");
const GPUCanvasContext = @import("GPUCanvasContext.zig");
const ImageBitmapRenderingContext = @import("ImageBitmapRenderingContext.zig");
const image_codec = @import("image_codec.zig");

const Execution = js.Execution;
const EventTarget = @import("../EventTarget.zig");

/// https://developer.mozilla.org/en-US/docs/Web/API/OffscreenCanvas
const OffscreenCanvas = @This();

// An EventTarget, for contextlost and contextrestored
pub const Proto = EventTarget;

_proto: *EventTarget,
_width: u32,
_height: u32,
_cached: ?DrawingContext = null,
/// The <canvas> it was made from by transferControlToOffscreen, which shows
/// what is drawn here.
_placeholder: ?*Canvas = null,
/// Moved to another context by postMessage: it has nothing left.
_detached: bool = false,
/// In the transfer list of the message being cloned.
_transferring: bool = false,

/// Since there's no base class rendering contexts inherit from,
/// we're using tagged union.
const DrawingContext = union(enum) {
    @"2d": *OffscreenCanvasRenderingContext2D,
    webgl: *WebGLRenderingContext,
    webgl2: *WebGL2RenderingContext,
    bitmaprenderer: *ImageBitmapRenderingContext,
    webgpu: *GPUCanvasContext,
};

pub fn constructor(width: u32, height: u32, exec: *Execution) !*OffscreenCanvas {
    return exec._factory.eventTarget(OffscreenCanvas{
        ._proto = undefined,
        ._width = width,
        ._height = height,
    });
}

pub fn asEventTarget(self: *OffscreenCanvas) *EventTarget {
    return self._proto;
}

pub fn getWidth(self: *const OffscreenCanvas) u32 {
    return self._width;
}

fn setWidth(self: *OffscreenCanvas, value: u32) void {
    self._width = value;
    self.sizeChanged();
}

pub fn getHeight(self: *const OffscreenCanvas) u32 {
    return self._height;
}

fn setHeight(self: *OffscreenCanvas, value: u32) void {
    self._height = value;
    self.sizeChanged();
}

// Setting either dimension, even to its current value, clears the bitmap
// and resets the context's state.
fn sizeChanged(self: *OffscreenCanvas) void {
    const cached = self._cached orelse return;
    switch (cached) {
        .@"2d" => |ctx| ctx._core.resize(self._width, self._height),
        // the drawing buffer follows the size when next used
        else => {},
    }
}

/// The pixels it shows, see Canvas.contents.
pub fn contents(self: *const OffscreenCanvas, allocator: std.mem.Allocator) !image_codec.Bitmap {
    if (self._cached) |cached| switch (cached) {
        .@"2d" => |ctx| return ctx._core.bitmap(),
        .bitmaprenderer => |ctx| return ctx.bitmap(),
        .webgpu => {},
        inline .webgl, .webgl2 => |ctx| return ctx.bitmap(allocator),
    };
    return .{ .width = self._width, .height = self._height, .pixels = &.{} };
}

pub fn isTainted(self: *const OffscreenCanvas) bool {
    return switch (self._cached orelse return false) {
        .@"2d" => |ctx| ctx._core.tainted,
        .bitmaprenderer => |ctx| ctx._tainted,
        .webgl, .webgl2, .webgpu => false,
    };
}

/// It can only be moved. The buffer never leaves the process.
pub fn structuredSerialize(self: *OffscreenCanvas, writer: *js.StructuredWriter) !void {
    if (!self._transferring) return error.DataClone;
    self._transferring = false;
    writer.writeUint64(@intFromPtr(self));
}

pub fn structuredDeserialize(reader: *js.StructuredReader, _: *Page) !*OffscreenCanvas {
    const from: *OffscreenCanvas = @ptrFromInt(try reader.readUint64());
    return from.transferTo(&reader.local.ctx.execution);
}

/// A new object in another context takes over the size and the <canvas> it
/// draws for.
fn transferTo(self: *OffscreenCanvas, exec: *Execution) !*OffscreenCanvas {
    const moved = try OffscreenCanvas.constructor(self._width, self._height, exec);
    moved._placeholder = self._placeholder;
    if (self._placeholder) |canvas| canvas._offscreen = moved;
    self._placeholder = null;
    self._detached = true;
    self._width = 0;
    self._height = 0;
    return moved;
}

fn getContext(self: *OffscreenCanvas, context_type: []const u8, options: ?js.Value, exec: *Execution) !?DrawingContext {
    // OffscreenRenderingContextType, as Chrome checks it first
    const types = [_][]const u8{ "2d", "bitmaprenderer", "webgl", "webgl2", "webgpu" };
    for (types) |t| {
        if (std.mem.eql(u8, context_type, t)) break;
    } else {
        return exec.js.fail(error.TypeError, "Failed to execute 'getContext' on 'OffscreenCanvas': The provided value '{s}' is not a valid enum value of type OffscreenRenderingContextType.", .{context_type});
    }
    if (self._detached) return exec.js.fail(error.InvalidStateError, "OffscreenCanvas object is detached", .{});
    if (self._cached) |cached| {
        return if (std.mem.eql(u8, context_type, @tagName(cached))) cached else null;
    }

    if (std.mem.eql(u8, context_type, "2d")) {
        var attributes: context2d.Attributes = .{};
        if (options) |o| {
            if (o.isObject()) attributes = try o.toZig(context2d.Attributes);
        }
        context2d.traceAttributes("OffscreenCanvas", attributes);
        const ctx = try exec._factory.create(OffscreenCanvasRenderingContext2D{
            ._canvas = self,
            ._core = .init(exec._factory.storageAllocator(), self._width, self._height, attributes),
        });
        ctx._core.system_colors = .offscreen;
        self._cached = .{ .@"2d" = ctx };
        return self._cached;
    }

    // Drawn in software, see webgl_impl.zig.
    if (std.mem.eql(u8, context_type, "webgl")) {
        const attributes = try Canvas.webglAttributes(options, "OffscreenCanvas", exec);
        const ctx = try exec._factory.create(WebGLRenderingContext{ ._canvas = .{ .offscreen = self } });
        ctx.setAttributes(attributes);
        self._cached = .{ .webgl = ctx };
    } else if (std.mem.eql(u8, context_type, "webgl2")) {
        const attributes = try Canvas.webglAttributes(options, "OffscreenCanvas", exec);
        const ctx = try exec._factory.create(WebGL2RenderingContext{ ._canvas = .{ .offscreen = self } });
        ctx.setAttributes(attributes);
        self._cached = .{ .webgl2 = ctx };
    } else if (std.mem.eql(u8, context_type, "bitmaprenderer")) {
        self._cached = .{ .bitmaprenderer = try exec._factory.create(ImageBitmapRenderingContext{ ._canvas = .{ .offscreen = self } }) };
    } else {
        self._cached = .{ .webgpu = try exec._factory.create(GPUCanvasContext{ ._canvas = .{ .offscreen = self } }) };
    }
    return self._cached;
}

const ImageEncodeOptions = struct {
    quality: f64 = 1,
    type: []const u8 = "image/png",
};

/// Resolves to the bitmap as an image file.
fn convertToBlob(self: *const OffscreenCanvas, options_: ?ImageEncodeOptions, exec: *Execution) !js.Promise {
    const options = options_ orelse ImageEncodeOptions{};
    if (self._detached) return exec.js.fail(error.InvalidStateError, "OffscreenCanvas object is detached.", .{});
    if (self.isTainted()) return exec.js.fail(error.SecurityError, "Tainted \"OffscreenCanvas\" may not be exported.", .{});
    if (self._width == 0 or self._height == 0) return exec.js.fail(error.IndexSizeError, "The size of the OffscreenCanvas is zero.", .{});
    if (self._cached == null) return exec.js.fail(error.InvalidStateError, "The OffscreenCanvas has no rendering context.", .{});

    const arena = exec.local_arena;
    var b = try self.contents(arena);
    if (!b.premultiplied) {
        // Unlike toBlob, by way of premultiplied colors.
        b.pixels = try b.as(arena, true);
        b.premultiplied = true;
    }
    if (b.format == .rgba16f) b.is_opaque = false;
    const format: image_codec.Format = .parse(options.type);
    const bytes = (try image_codec.encode(arena, b, format, options.quality)) orelse {
        return exec.js.fail(error.EncodingError, "Encoding of the source image has failed.", .{});
    };
    const blob = try Blob.initFromBytes(bytes, format.mime(), exec);
    return exec.js.local.?.resolvePromise(blob);
}

/// Hands the bitmap over to an ImageBitmap; the canvas starts again with a
/// transparent one.
fn transferToImageBitmap(self: *OffscreenCanvas, exec: *Execution) !*ImageBitmap {
    if (self._detached) return exec.js.fail(error.InvalidStateError, "Cannot transfer an ImageBitmap from a detached OffscreenCanvas", .{});
    const cached = self._cached orelse {
        return exec.js.fail(error.InvalidStateError, "Cannot transfer an ImageBitmap from an OffscreenCanvas with no context", .{});
    };
    if (!Surface.hasBitmap(self._width, self._height)) {
        return exec.js.fail(error.UnknownError, "ImageBitmap construction failed", .{});
    }
    const tainted = self.isTainted();
    const storage = exec._factory.storageAllocator();
    var b: image_codec.Bitmap = undefined;
    switch (cached) {
        .@"2d" => |ctx| {
            b = ctx._core.bitmap();
            if (b.format != .rgba8) {
                // An ImageBitmap has bytes.
                b.pixels = try b.as(storage, true);
                b.format = .rgba8;
                ctx._core.surface.resize(ctx._core.allocator, self._width, self._height);
            } else {
                ctx._core.surface.pixels = &.{};
            }
        },
        .bitmaprenderer => |ctx| {
            b = ctx.bitmap();
            ctx._bitmap = null;
            ctx._tainted = false;
        },
        .webgpu => b = .{ .width = self._width, .height = self._height, .pixels = &.{} },
        inline .webgl, .webgl2 => |ctx| {
            b = try ctx.bitmap(storage);
            ctx._gl.clearDrawingBuffer();
        },
    }
    const bitmap = try ImageBitmap.initWithBitmap(b, exec);
    bitmap._tainted = tainted;
    return bitmap;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(OffscreenCanvas);

    pub const Meta = struct {
        pub const name = "OffscreenCanvas";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const constructor = bridge.constructor(OffscreenCanvas.constructor, .{});

    pub const width = bridge.accessor(OffscreenCanvas.getWidth, OffscreenCanvas.setWidth, .{});
    pub const height = bridge.accessor(OffscreenCanvas.getHeight, OffscreenCanvas.setHeight, .{});
    pub const oncontextlost = EventTarget.handlerAccessor(OffscreenCanvas, "contextlost");
    pub const oncontextrestored = EventTarget.handlerAccessor(OffscreenCanvas, "contextrestored");
    pub const convertToBlob = bridge.function(OffscreenCanvas.convertToBlob, .{});
    pub const getContext = bridge.function(OffscreenCanvas.getContext, .{});
    pub const transferToImageBitmap = bridge.function(OffscreenCanvas.transferToImageBitmap, .{});
};

const testing = @import("../../../testing.zig");
test "WebApi: OffscreenCanvas" {
    try testing.htmlRunner("canvas/offscreen_canvas.html", .{});
}
