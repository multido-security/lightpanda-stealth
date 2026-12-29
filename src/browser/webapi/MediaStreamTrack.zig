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
const lp = @import("lightpanda");

const js = @import("../js/js.zig");
const Factory = @import("../Factory.zig");

const EventTarget = @import("EventTarget.zig");
const Canvas = @import("element/html/Canvas.zig");

const Execution = js.Execution;

pub fn registerTypes() []const type {
    return &.{ MediaStreamTrack, CanvasCaptureMediaStreamTrack };
}

// https://w3c.github.io/mediacapture-main/#mediastreamtrack
// There is no capture device. A track comes from a canvas
// (HTMLCanvasElement.captureStream) or is the remote end of an RTP
// transceiver, which never receives media, so it stays muted. What a track
// reports (label, settings, capabilities) follows Chrome's for each source.
const MediaStreamTrack = @This();

pub const Proto = EventTarget;

_proto: *EventTarget,
_type: Type,
_kind: Kind,
_id: [36]u8,
_label: []const u8,
_source: Source,
_muted: bool,
_enabled: bool = true,
_ended: bool = false,
_content_hint: []const u8 = "",
_constraints: ?js.Value.Global = null,

pub const Type = enum(u8) {
    generic,
    canvas_capture,
};

pub fn Subtype(comptime tag: Type) type {
    return switch (tag) {
        .generic => MediaStreamTrack,
        .canvas_capture => CanvasCaptureMediaStreamTrack,
    };
}

pub fn subtype(self: *const MediaStreamTrack, comptime T: type) *T {
    const offset = comptime Factory.chainOffsetOf(T, T) - Factory.chainOffsetOf(T, MediaStreamTrack);
    const sub: *T = @ptrFromInt(@intFromPtr(self) + offset);
    if (comptime lp.IS_DEBUG) {
        std.debug.assert(Factory.protoOf(sub) == self);
    }
    return sub;
}

pub const Kind = enum { audio, video };

pub const Source = union(enum) {
    // Chrome's canvas source id: 64 random bytes, base64.
    canvas: struct { frame_rate: ?f64, device_id: [88]u8 },
    remote: struct { device_id: [36]u8 },
};

pub fn asEventTarget(self: *MediaStreamTrack) *EventTarget {
    return self._proto;
}

fn base(kind: Kind, label: []const u8, source: Source, muted: bool) MediaStreamTrack {
    var track = MediaStreamTrack{
        ._proto = undefined,
        ._type = .generic,
        ._kind = kind,
        ._id = undefined,
        ._label = label,
        ._source = source,
        ._muted = muted,
    };
    @import("../../id.zig").uuidv4(&track._id);
    return track;
}

// The track an RTP receiver exposes: "remote audio" or "remote video".
pub fn createRemote(kind: Kind, exec: *Execution) !*MediaStreamTrack {
    var source: Source = .{ .remote = .{ .device_id = undefined } };
    @import("../../id.zig").uuidv4(&source.remote.device_id);
    const label = switch (kind) {
        .audio => "remote audio",
        .video => "remote video",
    };
    return exec._factory.chained(.{
        EventTarget{ ._type = .media_stream_track },
        base(kind, label, source, true),
    });
}

pub fn createCanvas(canvas: *Canvas, frame_rate: ?f64, exec: *Execution) !*CanvasCaptureMediaStreamTrack {
    var source: Source = .{ .canvas = .{ .frame_rate = frame_rate, .device_id = undefined } };
    var raw: [64]u8 = undefined;
    lp.io.random(&raw);
    _ = std.base64.standard.Encoder.encode(&source.canvas.device_id, &raw);
    return canvasTrack(canvas, source, exec);
}

fn canvasTrack(canvas: *Canvas, source: Source, exec: *Execution) !*CanvasCaptureMediaStreamTrack {
    var track = base(.video, "", source, false);
    track._type = .canvas_capture;
    const self = try exec._factory.chained(.{
        EventTarget{ ._type = .media_stream_track },
        track,
        CanvasCaptureMediaStreamTrack{ ._proto = undefined, ._canvas = canvas },
    });
    // Chrome labels a canvas track with its source's id.
    self._proto._label = &self._proto._source.canvas.device_id;
    return self;
}

fn getKind(self: *const MediaStreamTrack) []const u8 {
    return @tagName(self._kind);
}

fn getId(self: *const MediaStreamTrack) []const u8 {
    return &self._id;
}

fn getLabel(self: *const MediaStreamTrack) []const u8 {
    return self._label;
}

fn getEnabled(self: *const MediaStreamTrack) bool {
    return self._enabled;
}

fn setEnabled(self: *MediaStreamTrack, value: bool) void {
    self._enabled = value;
}

fn getMuted(self: *const MediaStreamTrack) bool {
    return self._muted;
}

fn getReadyState(self: *const MediaStreamTrack) []const u8 {
    return if (self._ended) "ended" else "live";
}

fn getStats(_: *const MediaStreamTrack) ?js.Object {
    return null;
}

fn getContentHint(self: *const MediaStreamTrack) []const u8 {
    return self._content_hint;
}

// An unknown hint, or one for the other kind, is ignored.
fn setContentHint(self: *MediaStreamTrack, value: []const u8) void {
    const hints: []const []const u8 = switch (self._kind) {
        .audio => &.{ "", "speech", "speech-recognition", "music" },
        .video => &.{ "", "motion", "detail", "text" },
    };
    for (hints) |hint| {
        if (std.mem.eql(u8, hint, value)) {
            self._content_hint = hint;
            return;
        }
    }
}

fn applyConstraints(self: *MediaStreamTrack, constraints: ?js.Value, exec: *Execution) !js.Promise {
    if (constraints) |value| {
        if (value.isObject()) {
            self._constraints = try value.persist();
        }
    }
    return exec.js.local.?.resolvePromise({});
}

fn getConstraints(self: *const MediaStreamTrack, exec: *const Execution) !js.Value {
    const local = exec.js.local.?;
    if (self._constraints) |constraints| {
        return constraints.local(local);
    }
    return local.newObject().toValue();
}

fn canvasSize(self: *MediaStreamTrack) [2]f64 {
    const canvas = self.subtype(CanvasCaptureMediaStreamTrack)._canvas;
    return .{ @floatFromInt(canvas.getWidth()), @floatFromInt(canvas.getHeight()) };
}

fn range(local: *const js.Local, min: f64, max: f64) !js.Object {
    const obj = local.newObject();
    _ = try obj.set("max", max, .{});
    _ = try obj.set("min", min, .{});
    return obj;
}

fn list(local: *const js.Local, values: anytype) !js.Array {
    const arr = local.newArray(@intCast(values.len));
    inline for (values, 0..) |value, i| {
        _ = try arr.set(@as(u32, i), value, .{});
    }
    return arr;
}

// Dictionary members in lexicographic order, as Chrome builds them.
fn getSettings(self: *MediaStreamTrack, exec: *const Execution) !js.Object {
    const local = exec.js.local.?;
    const obj = local.newObject();
    switch (self._source) {
        .canvas => |canvas| {
            const width, const height = self.canvasSize();
            if (height > 0) {
                _ = try obj.set("aspectRatio", width / height, .{});
            }
            _ = try obj.set("deviceId", &canvas.device_id, .{});
            _ = try obj.set("frameRate", canvas.frame_rate orelse 60, .{});
            _ = try obj.set("height", height, .{});
            _ = try obj.set("resizeMode", "none", .{});
            _ = try obj.set("width", width, .{});
        },
        .remote => |*remote| switch (self._kind) {
            .audio => {
                _ = try obj.set("deviceId", &remote.device_id, .{});
                _ = try obj.set("sampleSize", @as(u32, 16), .{});
            },
            .video => {
                _ = try obj.set("deviceId", &remote.device_id, .{});
                _ = try obj.set("resizeMode", "none", .{});
            },
        },
    }
    return obj;
}

fn getCapabilities(self: *MediaStreamTrack, exec: *const Execution) !js.Object {
    const local = exec.js.local.?;
    const obj = local.newObject();
    switch (self._source) {
        .canvas => |canvas| {
            const width, const height = self.canvasSize();
            if (height > 0) {
                _ = try obj.set("aspectRatio", try range(local, 1 / height, width), .{});
            }
            _ = try obj.set("deviceId", &canvas.device_id, .{});
            _ = try obj.set("facingMode", local.newArray(0), .{});
            _ = try obj.set("frameRate", try range(local, 0, 60), .{});
            _ = try obj.set("height", try range(local, 1, height), .{});
            _ = try obj.set("resizeMode", try list(local, .{ "none", "crop-and-scale" }), .{});
            _ = try obj.set("width", try range(local, 1, width), .{});
        },
        .remote => |*remote| switch (self._kind) {
            .audio => {
                _ = try obj.set("autoGainControl", try list(local, .{false}), .{});
                _ = try obj.set("deviceId", &remote.device_id, .{});
                _ = try obj.set("echoCancellation", try list(local, .{false}), .{});
                _ = try obj.set("noiseSuppression", try list(local, .{false}), .{});
                _ = try obj.set("sampleSize", try range(local, 16, 16), .{});
                _ = try obj.set("voiceIsolation", try list(local, .{false}), .{});
            },
            .video => {
                _ = try obj.set("deviceId", &remote.device_id, .{});
                _ = try obj.set("facingMode", local.newArray(0), .{});
                _ = try obj.set("resizeMode", try list(local, .{ "none", "crop-and-scale" }), .{});
            },
        },
    }
    return obj;
}

// A clone has its own id but the same source, label and state.
pub fn clone(self: *MediaStreamTrack, exec: *Execution) !*MediaStreamTrack {
    const copy: *MediaStreamTrack = switch (self._type) {
        .canvas_capture => (try canvasTrack(self.subtype(CanvasCaptureMediaStreamTrack)._canvas, self._source, exec))._proto,
        .generic => try exec._factory.chained(.{
            EventTarget{ ._type = .media_stream_track },
            base(self._kind, self._label, self._source, self._muted),
        }),
    };
    copy._enabled = self._enabled;
    copy._ended = self._ended;
    copy._content_hint = self._content_hint;
    return copy;
}

pub fn stop(self: *MediaStreamTrack) void {
    self._ended = true;
}

fn getCaptureHandle(_: *const MediaStreamTrack) ?js.Object {
    return null;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(MediaStreamTrack);

    pub const Meta = struct {
        pub const name = "MediaStreamTrack";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const kind = bridge.accessor(MediaStreamTrack.getKind, null, .{});
    pub const id = bridge.accessor(MediaStreamTrack.getId, null, .{});
    pub const label = bridge.accessor(MediaStreamTrack.getLabel, null, .{});
    pub const enabled = bridge.accessor(MediaStreamTrack.getEnabled, MediaStreamTrack.setEnabled, .{});
    pub const muted = bridge.accessor(MediaStreamTrack.getMuted, null, .{});
    pub const onmute = EventTarget.handlerAccessor(MediaStreamTrack, "mute");
    pub const onunmute = EventTarget.handlerAccessor(MediaStreamTrack, "unmute");
    pub const readyState = bridge.accessor(MediaStreamTrack.getReadyState, null, .{});
    pub const onended = EventTarget.handlerAccessor(MediaStreamTrack, "ended");
    pub const stats = bridge.accessor(MediaStreamTrack.getStats, null, .{});
    pub const contentHint = bridge.accessor(MediaStreamTrack.getContentHint, MediaStreamTrack.setContentHint, .{});
    pub const applyConstraints = bridge.function(MediaStreamTrack.applyConstraints, .{});
    pub const clone = bridge.function(MediaStreamTrack.clone, .{});
    pub const getCapabilities = bridge.function(MediaStreamTrack.getCapabilities, .{});
    pub const getConstraints = bridge.function(MediaStreamTrack.getConstraints, .{});
    pub const getSettings = bridge.function(MediaStreamTrack.getSettings, .{});
    pub const stop = bridge.function(MediaStreamTrack.stop, .{});
    pub const oncapturehandlechange = EventTarget.handlerAccessor(MediaStreamTrack, "capturehandlechange");
    pub const getCaptureHandle = bridge.function(MediaStreamTrack.getCaptureHandle, .{});
};

pub const CanvasCaptureMediaStreamTrack = struct {
    pub const Proto = MediaStreamTrack;

    _proto: *MediaStreamTrack,
    _canvas: *Canvas,

    fn getCanvas(self: *const CanvasCaptureMediaStreamTrack) *Canvas {
        return self._canvas;
    }

    // Nothing is drawn into a stream, so there is no frame to capture.
    fn requestFrame(_: *CanvasCaptureMediaStreamTrack) void {}

    pub const JsApi = struct {
        pub const bridge = js.Bridge(CanvasCaptureMediaStreamTrack);

        pub const Meta = struct {
            pub const name = "CanvasCaptureMediaStreamTrack";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const canvas = bridge.accessor(CanvasCaptureMediaStreamTrack.getCanvas, null, .{});
        pub const requestFrame = bridge.function(CanvasCaptureMediaStreamTrack.requestFrame, .{});
    };
};

const testing = @import("../../testing.zig");
test "WebApi: MediaStreamTrack" {
    try testing.htmlRunner("media/media_stream_track.html", .{});
}
