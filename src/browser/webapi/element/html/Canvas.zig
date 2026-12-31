// Copyright (C) 2023-2025  Lightpanda (Selecy SAS)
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
const lp = @import("lightpanda");

const Frame = @import("../../../Frame.zig");
const Factory = @import("../../../Factory.zig");

const Blob = @import("../../Blob.zig");
const Node = @import("../../Node.zig");
const Element = @import("../../Element.zig");

const image_codec = @import("../../canvas/image_codec.zig");
const context2d = @import("../../canvas/context2d.zig");
const OffscreenCanvas = @import("../../canvas/OffscreenCanvas.zig");
const WebGLRenderingContext = @import("../../canvas/WebGLRenderingContext.zig");
const WebGL2RenderingContext = @import("../../canvas/WebGL2RenderingContext.zig");
const GPUCanvasContext = @import("../../canvas/GPUCanvasContext.zig");
const ImageBitmapRenderingContext = @import("../../canvas/ImageBitmapRenderingContext.zig");
const PermissionsPolicy = @import("../../PermissionsPolicy.zig");
const CanvasRenderingContext2D = @import("../../canvas/CanvasRenderingContext2D.zig");
const WebGLState = @import("../../canvas/webgl/State.zig");

const HtmlElement = @import("../Html.zig");
const MediaStream = @import("../../MediaStream.zig");
const MediaStreamTrack = @import("../../MediaStreamTrack.zig");

const js = lp.js;
const log = lp.log;
const String = lp.String;
const Execution = js.Execution;

const Canvas = @This();

pub const Proto = HtmlElement;
_proto_canary: if (lp.IS_DEBUG) *HtmlElement else void = undefined,
_cached: ?DrawingContext = null,
/// What transferControlToOffscreen handed out, which this canvas then shows.
_offscreen: ?*OffscreenCanvas = null,

pub fn asElement(self: *Canvas) *Element {
    return Factory.protoOf(self).asElement();
}
pub fn asConstElement(self: *const Canvas) *const Element {
    return Factory.protoOf(self).asElement();
}
pub fn asNode(self: *Canvas) *Node {
    return self.asElement().asNode();
}

pub fn getWidth(self: *const Canvas) u32 {
    if (self._offscreen) |o| return o._width;
    const attr = self.asConstElement().getAttributeInterned("width") orelse return 300;
    return parseDimension(attr) orelse 300;
}

pub fn getHeight(self: *const Canvas) u32 {
    if (self._offscreen) |o| return o._height;
    const attr = self.asConstElement().getAttributeInterned("height") orelse return 150;
    return parseDimension(attr) orelse 150;
}

/// The HTML rules for parsing a non-negative integer: leading whitespace,
/// an optional '+', then digits up to the first non-digit.
fn parseDimension(value: []const u8) ?u32 {
    var v = std.mem.trimStart(u8, value, " \t\n\r\x0c");
    if (v.len > 0 and v[0] == '+') v = v[1..];
    var end: usize = 0;
    while (end < v.len and std.ascii.isDigit(v[end])) end += 1;
    if (end == 0) return null;
    const n = std.fmt.parseUnsigned(u32, v[0..end], 10) catch return null;
    if (n > std.math.maxInt(i32)) return null;
    return n;
}

pub const Build = struct {
    // Setting width or height, even to the same value, clears the bitmap
    // and resets the context's state.
    pub fn attributeChange(element: *Element, name: String, _: String, _: *Frame) !void {
        if (isSizeAttribute(name)) element.as(Canvas).sizeChanged();
    }

    pub fn attributeRemove(element: *Element, name: String, _: *Frame) !void {
        if (isSizeAttribute(name)) element.as(Canvas).sizeChanged();
    }

    fn isSizeAttribute(name: String) bool {
        return name.eql(comptime .wrap("width")) or name.eql(comptime .wrap("height"));
    }
};

fn sizeChanged(self: *Canvas) void {
    const cached = self._cached orelse return;
    switch (cached) {
        .@"2d" => |ctx| ctx._core.resize(self.getWidth(), self.getHeight()),
        else => {},
    }
}

/// The pixels the canvas shows, for whoever draws or encodes them. A WebGL
/// context's are read into `allocator`, any other's are its own.
pub fn contents(self: *const Canvas, allocator: std.mem.Allocator) !image_codec.Bitmap {
    if (self._offscreen) |o| return o.contents(allocator);
    if (self._cached) |cached| switch (cached) {
        .@"2d" => |ctx| return ctx._core.bitmap(),
        .bitmaprenderer => |ctx| return ctx.bitmap(),
        .webgpu => {},
        inline .webgl, .webgl2 => |ctx| return ctx.bitmap(allocator),
    };
    return .{ .width = self.getWidth(), .height = self.getHeight(), .pixels = &.{} };
}

/// Whether something from another origin was drawn on it: its pixels can't
/// be read then.
pub fn isTainted(self: *const Canvas) bool {
    if (self._offscreen) |o| return o.isTainted();
    return switch (self._cached orelse return false) {
        .@"2d" => |ctx| ctx._core.tainted,
        .bitmaprenderer => |ctx| ctx._tainted,
        // They refuse such sources.
        .webgl, .webgl2, .webgpu => false,
    };
}

/// Since there's no base class rendering contexts inherit from,
/// we're using tagged union.
const DrawingContext = union(enum) {
    @"2d": *CanvasRenderingContext2D,
    webgl: *WebGLRenderingContext,
    webgl2: *WebGL2RenderingContext,
    bitmaprenderer: *ImageBitmapRenderingContext,
    webgpu: *GPUCanvasContext,
};

fn getContext(self: *Canvas, context_type: []const u8, options: ?js.Value, frame: *Frame) !?DrawingContext {
    if (self._offscreen != null) {
        return frame.js.fail(error.InvalidStateError, "Cannot get context from a canvas that has transferred its control to offscreen.", .{});
    }
    if (self._cached) |cached| {
        const matches = switch (cached) {
            .@"2d" => std.mem.eql(u8, context_type, "2d"),
            .webgl => std.mem.eql(u8, context_type, "webgl") or std.mem.eql(u8, context_type, "experimental-webgl"),
            else => std.mem.eql(u8, context_type, @tagName(cached)),
        };
        return if (matches) cached else null;
    }

    const drawing_context: DrawingContext = blk: {
        if (std.mem.eql(u8, context_type, "2d")) {
            var attributes: context2d.Attributes = .{};
            if (options) |o| {
                if (o.isObject()) attributes = try o.toZig(context2d.Attributes);
            }
            context2d.traceAttributes("HTMLCanvasElement", attributes);
            const ctx = try frame._factory.create(CanvasRenderingContext2D{
                ._canvas = self,
                ._core = .init(frame._factory.storageAllocator(), self.getWidth(), self.getHeight(), attributes),
            });
            break :blk .{ .@"2d" = ctx };
        }

        // Drawn in software, see canvas/webgl_impl.zig.
        if (std.mem.eql(u8, context_type, "webgl") or std.mem.eql(u8, context_type, "experimental-webgl")) {
            const attributes = try webglAttributes(options, "HTMLCanvasElement", &frame.js.execution);
            const ctx = try frame._factory.create(WebGLRenderingContext{ ._canvas = .{ .canvas = self } });
            ctx.setAttributes(attributes);
            break :blk .{ .webgl = ctx };
        }
        if (std.mem.eql(u8, context_type, "webgl2")) {
            const attributes = try webglAttributes(options, "HTMLCanvasElement", &frame.js.execution);
            const ctx = try frame._factory.create(WebGL2RenderingContext{ ._canvas = .{ .canvas = self } });
            ctx.setAttributes(attributes);
            break :blk .{ .webgl2 = ctx };
        }
        if (std.mem.eql(u8, context_type, "bitmaprenderer")) {
            break :blk .{ .bitmaprenderer = try frame._factory.create(ImageBitmapRenderingContext{ ._canvas = .{ .canvas = self } }) };
        }
        if (std.mem.eql(u8, context_type, "webgpu")) {
            break :blk .{ .webgpu = try frame._factory.create(GPUCanvasContext{ ._canvas = .{ .canvas = self } }) };
        }
        return null;
    };
    self._cached = drawing_context;
    return drawing_context;
}

// getContext's WebGLContextAttributes, which getContextAttributes() reports
// back as asked, as Chrome's does; but a document cross-origin to the top
// one gets the low-power GPU, whatever it asks.
pub fn webglAttributes(options: ?js.Value, comptime interface: []const u8, exec: *const Execution) !WebGLState.Attributes {
    var attributes = try requestedWebglAttributes(options, interface, exec);
    if (PermissionsPolicy.executionFrame(exec)) |frame| {
        if (PermissionsPolicy.crossOriginToTop(frame)) attributes.powerPreference = "low-power";
    }
    return attributes;
}

fn requestedWebglAttributes(options: ?js.Value, comptime interface: []const u8, exec: *const Execution) !WebGLState.Attributes {
    const o = options orelse return .{};
    if (!o.isObject()) return .{};
    const attributes = try o.toZig(WebGLState.Attributes);
    inline for (.{ "default", "low-power", "high-performance" }) |valid| {
        if (std.mem.eql(u8, attributes.powerPreference, valid)) {
            var copy = attributes;
            copy.powerPreference = valid;
            return copy;
        }
    }
    return exec.js.fail(error.TypeError, "Failed to execute 'getContext' on '" ++ interface ++ "': Failed to read the 'powerPreference' property from 'WebGLContextAttributes': The provided value '{s}' is not a valid enum value of type WebGLPowerPreference.", .{attributes.powerPreference});
}

const tainted_message = "Tainted canvases may not be exported.";

fn toDataURL(self: *const Canvas, type_: ?[]const u8, quality: ?js.Value, exec: *const Execution) ![]const u8 {
    if (self.isTainted()) return exec.js.fail(error.SecurityError, tainted_message, .{});
    var b = try self.contents(exec.local_arena);
    // Only toBlob makes it an RGB file.
    b.is_opaque = false;
    return image_codec.dataUrl(exec.local_arena, b, .parse(type_), numberOf(quality));
}

/// The quality argument (any): used when it is a number.
fn numberOf(value: ?js.Value) ?f64 {
    const v = value orelse return null;
    if (!v.isNumber()) return null;
    return v.toF64() catch null;
}

/// Same image as `toDataURL`, handed to `callback` as a Blob from a task.
/// A canvas with no pixels calls back with null, per spec.
pub fn toBlob(self: *const Canvas, callback: js.Function.Global, type_: ?[]const u8, quality: ?js.Value, exec: *Execution) !void {
    if (self.isTainted()) return exec.js.fail(error.SecurityError, tainted_message, .{});
    // The spec takes the bitmap now, not when the task runs.
    const allocator = exec._factory.storageAllocator();
    const format: image_codec.Format = .parse(type_);
    const bytes = try image_codec.encode(allocator, try self.contents(exec.local_arena), format, numberOf(quality));
    errdefer if (bytes) |b| allocator.free(b);
    const task = try exec._factory.create(ToBlobCallback{
        .exec = exec,
        .bytes = bytes,
        .mime = format.mime(),
        .callback = callback,
    });
    errdefer exec._factory.destroy(task);

    try exec._scheduler.add(task, ToBlobCallback.run, 0, .{
        .name = "canvas.toBlob",
        .finalizer = ToBlobCallback.cancelled,
    });
}

const ToBlobCallback = struct {
    exec: *Execution,
    bytes: ?[]u8,
    mime: []const u8,
    callback: js.Function.Global,

    fn cancelled(ctx: *anyopaque) void {
        const self: *ToBlobCallback = @ptrCast(@alignCast(ctx));
        self.deinit();
    }

    fn deinit(self: *ToBlobCallback) void {
        if (self.bytes) |b| self.exec._factory.storageAllocator().free(b);
        self.callback.release();
        self.exec._factory.destroy(self);
    }

    fn run(ctx: *anyopaque) !?u32 {
        const self: *ToBlobCallback = @ptrCast(@alignCast(ctx));
        defer self.deinit();
        const exec = self.exec;

        var blob: ?*Blob = null;
        if (self.bytes) |bytes| {
            const b = try Blob.initFromBytes(bytes, self.mime, exec);
            // The page can hold on to the Blob, in which case the JS wrapper
            // takes its own ref; ours only has to cover the call.
            b.acquireRef();
            blob = b;
        }
        defer if (blob) |b| {
            b.releaseRef(exec.page);
        };

        var ls: js.Local.Scope = undefined;
        exec.js.localScope(&ls);
        defer ls.deinit();

        ls.toLocal(self.callback).call(void, .{blob}) catch |err| {
            exec.page.recordJsError(err);
            log.debug(.js, "canvas.toBlob", .{ .err = err });
        };
        ls.local.runMicrotasks();
        return null;
    }
};

/// An OffscreenCanvas of the same size, whose pixels this canvas shows.
fn transferControlToOffscreen(self: *Canvas, exec: *Execution) !*OffscreenCanvas {
    if (self._offscreen != null) {
        return exec.js.fail(error.InvalidStateError, "Cannot transfer control from a canvas for more than one time.", .{});
    }
    if (self._cached != null) {
        return exec.js.fail(error.InvalidStateError, "Cannot transfer control from a canvas that has a rendering context.", .{});
    }
    const offscreen = try OffscreenCanvas.constructor(self.getWidth(), self.getHeight(), exec);
    offscreen._placeholder = self;
    self._offscreen = offscreen;
    return offscreen;
}

fn setWidth(self: *Canvas, value: u32, frame: *Frame) !void {
    try self.setDimension("width", value, 300, frame);
}

fn setHeight(self: *Canvas, value: u32, frame: *Frame) !void {
    try self.setDimension("height", value, 150, frame);
}

fn setDimension(self: *Canvas, comptime name: []const u8, value: u32, default: u32, frame: *Frame) !void {
    if (self._offscreen != null) {
        return frame.js.fail(error.InvalidStateError, "Failed to set the '" ++ name ++ "' property on 'HTMLCanvasElement': Cannot resize canvas after call to transferControlToOffscreen().", .{});
    }
    // Reflection's range: past it, the default.
    const v = if (value > std.math.maxInt(i32)) default else value;
    var buf: [16]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{d}", .{v}) catch unreachable;
    try self.asElement().setAttributeSafe(comptime .wrap(name), .wrap(text), frame);
}

// A stream of one CanvasCaptureMediaStreamTrack. No frames are ever
// produced, as nothing reads them.
fn captureStream(self: *Canvas, frame_rate: ?f64, exec: *Execution) !*MediaStream {
    if (frame_rate) |rate| {
        if (rate < 0 or std.math.isNan(rate)) {
            return exec.js.fail(error.NotSupportedError, "Failed to execute 'captureStream' on 'HTMLCanvasElement': Given frame rate is not supported.", .{});
        }
    }
    const stream = try MediaStream.create(exec);
    const track = try MediaStreamTrack.createCanvas(self, frame_rate, exec);
    try stream.addTrackOnce(track._proto, exec);
    return stream;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(Canvas);

    pub const Meta = struct {
        pub const name = "HTMLCanvasElement";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const width = bridge.accessor(Canvas.getWidth, Canvas.setWidth, .{ .ce_reactions = true });
    pub const height = bridge.accessor(Canvas.getHeight, Canvas.setHeight, .{ .ce_reactions = true });
    pub const captureStream = bridge.function(Canvas.captureStream, .{});
    pub const getContext = bridge.function(Canvas.getContext, .{});
    pub const toBlob = bridge.function(Canvas.toBlob, .{});
    pub const toDataURL = bridge.function(Canvas.toDataURL, .{});
    pub const transferControlToOffscreen = bridge.function(Canvas.transferControlToOffscreen, .{});
};

const testing = @import("../../../../testing.zig");
test "WebApi: HTMLCanvasElement serialization" {
    try testing.htmlRunner("canvas/canvas_serialization.html", .{});
}
