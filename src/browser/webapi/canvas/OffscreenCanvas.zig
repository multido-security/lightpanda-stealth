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

const Blob = @import("../Blob.zig");
const Canvas = @import("../element/html/Canvas.zig");
const Surface = @import("Surface.zig");
const context2d = @import("context2d.zig");
const ImageBitmap = @import("ImageBitmap.zig");
const OffscreenCanvasRenderingContext2D = @import("OffscreenCanvasRenderingContext2D.zig");
const WebGLRenderingContext = @import("WebGLRenderingContext.zig");
const WebGL2RenderingContext = @import("WebGL2RenderingContext.zig");
const PermissionsPolicy = @import("../PermissionsPolicy.zig");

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

/// Since there's no base class rendering contexts inherit from,
/// we're using tagged union.
const DrawingContext = union(enum) {
    @"2d": *OffscreenCanvasRenderingContext2D,
    webgl: *WebGLRenderingContext,
    webgl2: *WebGL2RenderingContext,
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
        .webgl, .webgl2 => {},
    }
}

fn surface(self: *const OffscreenCanvas) Surface {
    if (self._cached) |cached| switch (cached) {
        .@"2d" => |ctx| return ctx._core.surface,
        .webgl, .webgl2 => {},
    };
    return .{ .width = self._width, .height = self._height };
}

fn getContext(self: *OffscreenCanvas, context_type: []const u8, options: ?js.Value, exec: *Execution) !?DrawingContext {
    // OffscreenRenderingContextType, as Chrome checks it first
    const types = [_][]const u8{ "2d", "bitmaprenderer", "webgl", "webgl2", "webgpu" };
    for (types) |t| {
        if (std.mem.eql(u8, context_type, t)) break;
    } else {
        return exec.js.fail(error.TypeError, "Failed to execute 'getContext' on 'OffscreenCanvas': The provided value '{s}' is not a valid enum value of type OffscreenRenderingContextType.", .{context_type});
    }
    if (self._cached) |cached| {
        return switch (cached) {
            .@"2d" => if (std.mem.eql(u8, context_type, "2d")) cached else null,
            .webgl => if (std.mem.eql(u8, context_type, "webgl")) cached else null,
            .webgl2 => if (std.mem.eql(u8, context_type, "webgl2")) cached else null,
        };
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

    if (Canvas.isWebGL(context_type)) {
        exec.page.status.noteUnsupported(.webgl);
        // As a <canvas>'s, a WebGL context that renders nothing. In a window
        // only: its calls take the frame.
        const frame = PermissionsPolicy.executionFrame(exec) orelse return null;
        if (std.mem.eql(u8, context_type, "webgl")) {
            const attributes = try Canvas.webglAttributes(options, "OffscreenCanvas", frame);
            const ctx = try exec._factory.create(WebGLRenderingContext{ ._canvas = .{ .offscreen = self } });
            ctx.setAttributes(attributes);
            self._cached = .{ .webgl = ctx };
            return self._cached;
        }
        if (std.mem.eql(u8, context_type, "webgl2")) {
            const attributes = try Canvas.webglAttributes(options, "OffscreenCanvas", frame);
            const ctx = try exec._factory.create(WebGL2RenderingContext{ ._canvas = .{ .offscreen = self } });
            ctx.setAttributes(attributes);
            self._cached = .{ .webgl2 = ctx };
            return self._cached;
        }
    }
    return null;
}

/// Resolves to a PNG of the bitmap. A canvas with no pixels rejects with
/// IndexSizeError, per spec. Other image types fall back to PNG.
fn convertToBlob(self: *const OffscreenCanvas, _: ?js.Value, exec: *Execution) !js.Promise {
    if (!Surface.hasBitmap(self._width, self._height)) {
        return error.IndexSizeError;
    }
    const s = self.surface();
    const bytes = (try context2d.encodeSurface(exec.local_arena, &s)) orelse return error.IndexSizeError;
    const blob = try Blob.initFromBytes(bytes, "image/png", exec);
    return exec.js.local.?.resolvePromise(blob);
}

/// Hands the bitmap over to an ImageBitmap; the canvas starts again with a
/// transparent one.
fn transferToImageBitmap(self: *OffscreenCanvas, exec: *Execution) !*ImageBitmap {
    const cached = self._cached orelse return error.InvalidStateError;
    switch (cached) {
        .@"2d" => |ctx| {
            const s = &ctx._core.surface;
            const pixels = s.pixels;
            s.pixels = &.{};
            return ImageBitmap.initWithPixels(self._width, self._height, pixels, exec);
        },
        // nothing is rendered: a transparent bitmap
        .webgl, .webgl2 => return ImageBitmap.initWithPixels(self._width, self._height, &.{}, exec),
    }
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
