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

const Surface = @import("../../canvas/Surface.zig");
const context2d = @import("../../canvas/context2d.zig");
const OffscreenCanvas = @import("../../canvas/OffscreenCanvas.zig");
const WebGLRenderingContext = @import("../../canvas/WebGLRenderingContext.zig");
const WebGL2RenderingContext = @import("../../canvas/WebGL2RenderingContext.zig");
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
    const attr = self.asConstElement().getAttributeInterned("width") orelse return 300;
    return parseDimension(attr) orelse 300;
}

pub fn getHeight(self: *const Canvas) u32 {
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

/// The bitmap a 2D context draws into, or null when there is none.
fn surface(self: *const Canvas) ?*const Surface {
    const cached = self._cached orelse return null;
    return switch (cached) {
        .@"2d" => |ctx| &ctx._core.surface,
        else => null,
    };
}

/// Since there's no base class rendering contexts inherit from,
/// we're using tagged union.
const DrawingContext = union(enum) {
    @"2d": *CanvasRenderingContext2D,
    webgl: *WebGLRenderingContext,
    webgl2: *WebGL2RenderingContext,
};

fn getContext(self: *Canvas, context_type: []const u8, options: ?js.Value, frame: *Frame) !?DrawingContext {
    if (isWebGL(context_type)) {
        // Every WebGL request: the context exists, but nothing it draws is
        // rendered (page status, and the agent tools' note, report it).
        frame.page.status.noteUnsupported(.webgl);
    }
    if (self._cached) |cached| {
        const matches = switch (cached) {
            .@"2d" => std.mem.eql(u8, context_type, "2d"),
            .webgl => std.mem.eql(u8, context_type, "webgl") or std.mem.eql(u8, context_type, "experimental-webgl"),
            .webgl2 => std.mem.eql(u8, context_type, "webgl2"),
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

        // A WebGL context that renders nothing but implements the whole API
        // (see canvas/webgl_impl.zig): every call exists and succeeds, so
        // WebGL libraries draw nothing rather than throw, and pages see the
        // WebGL Chrome has.
        if (std.mem.eql(u8, context_type, "webgl") or std.mem.eql(u8, context_type, "experimental-webgl")) {
            const attributes = try webglAttributes(options, "HTMLCanvasElement", frame);
            const ctx = try frame._factory.create(WebGLRenderingContext{ ._canvas = .{ .canvas = self } });
            ctx.setAttributes(attributes);
            break :blk .{ .webgl = ctx };
        }
        if (std.mem.eql(u8, context_type, "webgl2")) {
            const attributes = try webglAttributes(options, "HTMLCanvasElement", frame);
            const ctx = try frame._factory.create(WebGL2RenderingContext{ ._canvas = .{ .canvas = self } });
            ctx.setAttributes(attributes);
            break :blk .{ .webgl2 = ctx };
        }
        return null;
    };
    self._cached = drawing_context;
    return drawing_context;
}

// getContext's WebGLContextAttributes, which getContextAttributes() reports
// back as asked, as Chrome's does; but a document cross-origin to the top
// one gets the low-power GPU, whatever it asks.
pub fn webglAttributes(options: ?js.Value, comptime interface: []const u8, frame: *Frame) !WebGLState.Attributes {
    var attributes = try requestedWebglAttributes(options, interface, frame);
    if (PermissionsPolicy.crossOriginToTop(frame)) {
        attributes.powerPreference = "low-power";
    }
    return attributes;
}

fn requestedWebglAttributes(options: ?js.Value, comptime interface: []const u8, frame: *Frame) !WebGLState.Attributes {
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
    return frame.js.fail(error.TypeError, "Failed to execute 'getContext' on '" ++ interface ++ "': Failed to read the 'powerPreference' property from 'WebGLContextAttributes': The provided value '{s}' is not a valid enum value of type WebGLPowerPreference.", .{attributes.powerPreference});
}

pub fn isWebGL(context_type: []const u8) bool {
    inline for (&.{ "webgl", "webgl2", "experimental-webgl" }) |needle| {
        if (std.mem.eql(u8, context_type, needle)) {
            return true;
        }
    }
    return false;
}

/// The PNG of the bitmap (transparent without a 2D context), or null when
/// the canvas has no bitmap.
fn encodePng(self: *const Canvas, allocator: std.mem.Allocator) !?[]u8 {
    if (self.surface()) |s| return context2d.encodeSurface(allocator, s);
    const blank: Surface = .{ .width = self.getWidth(), .height = self.getHeight() };
    return context2d.encodeSurface(allocator, &blank);
}

/// Serializes the canvas as a PNG. Per spec an unsupported `type` falls
/// back to image/png, which has no `quality` to control.
fn toDataURL(self: *const Canvas, _: ?[]const u8, _: ?f64, exec: *const Execution) ![]const u8 {
    if (self.surface()) |s| return context2d.dataUrl(exec.local_arena, s);
    const blank: Surface = .{ .width = self.getWidth(), .height = self.getHeight() };
    return context2d.dataUrl(exec.local_arena, &blank);
}

/// Same image as `toDataURL`, handed to `callback` as a Blob from a task.
/// A canvas with no pixels calls back with null, per spec.
pub fn toBlob(self: *const Canvas, callback: js.Function.Global, _: ?[]const u8, _: ?f64, exec: *Execution) !void {
    // The spec takes the bitmap now, not when the task runs.
    const allocator = exec._factory.storageAllocator();
    const bytes = try self.encodePng(allocator);
    errdefer if (bytes) |b| allocator.free(b);
    const task = try exec._factory.create(ToBlobCallback{
        .exec = exec,
        .bytes = bytes,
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
            const b = try Blob.initFromBytes(bytes, "image/png", exec);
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

/// Transfers control of the canvas to an OffscreenCanvas.
/// Returns an OffscreenCanvas with the same dimensions.
fn transferControlToOffscreen(self: *Canvas, exec: *Execution) !*OffscreenCanvas {
    if (self._cached != null) return error.InvalidStateError;
    const width = self.getWidth();
    const height = self.getHeight();
    return OffscreenCanvas.constructor(width, height, exec);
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

    const reflect = Element.Reflect(Canvas);

    pub const width = reflect.unsignedLong("width", .{ .default = 300 });
    pub const height = reflect.unsignedLong("height", .{ .default = 150 });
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
