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

// https://webaudio.github.io/web-audio-api/#AudioContext
//
// A realtime context with no audio device. Chrome's autoplay policy keeps a
// context made without a user gesture suspended, and resume() waits for one,
// so it never renders: what script can see is Chrome's view of such a context
// on a 48 kHz stereo output.

const std = @import("std");
const lp = @import("lightpanda");

const js = @import("../../js/js.zig");
const Page = @import("../../Page.zig");
const Frame = @import("../../Frame.zig");
const Factory = @import("../../Factory.zig");

const DOMException = @import("../DOMException.zig");
const EventTarget = @import("../EventTarget.zig");

const BaseAudioContext = @import("BaseAudioContext.zig");
const AudioDestinationNode = @import("AudioDestinationNode.zig");

const AudioContext = @This();

pub const Proto = BaseAudioContext;

// The output device's rate, and its buffer (what baseLatency reports).
const device_sample_rate = 48000;
const device_buffer_frames = 512;

_proto: *BaseAudioContext,
_sink_id: []const u8 = "",
_stats: ?*AudioPlaybackStats = null,

// Dictionary members are declared in lexicographic order.
const Options = struct {
    latencyHint: ?js.Value = null,
    renderSizeHint: ?js.Value = null,
    sampleRate: ?f32 = null,
    sinkId: ?js.Value = null,
};

fn constructor(options_: ?Options, frame: *Frame) !*AudioContext {
    const options = options_ orelse Options{};
    const sample_rate: f32 = options.sampleRate orelse device_sample_rate;
    if (!(sample_rate >= 3000 and sample_rate <= 768000)) {
        return frame.js.fail(error.NotSupported, "The provided sample rate ({d}) is outside the range [3000, 768000].", .{sample_rate});
    }

    const arena = try frame.getArena(.medium, "AudioContext");
    errdefer arena.release();

    const self = try Factory.chainedWithAllocator(arena.allocator(), .{
        EventTarget{ ._type = .base_audio_context },
        BaseAudioContext.init(.realtime, arena, sample_rate, frame),
        AudioContext{ ._proto = undefined },
    });
    const base = self._proto;
    base._destination = try AudioDestinationNode.createOffline(base, 2);
    return self;
}

pub fn deinit(_: *AudioContext, _: *Page) void {}

pub fn asEventTarget(self: *AudioContext) *EventTarget {
    return self._proto._proto;
}

fn getBaseLatency(self: *const AudioContext) f64 {
    return @as(f64, device_buffer_frames) / @as(f64, self._proto._sample_rate);
}

fn getOutputLatency(_: *const AudioContext) f64 {
    return 0;
}

fn getSinkId(self: *const AudioContext) []const u8 {
    return self._sink_id;
}

fn setSinkId(self: *AudioContext, sink_id: js.Value, frame: *Frame) !js.Promise {
    const local = frame.js.local.?;
    if (self._proto._state == .closed) {
        return rejectDom(frame, "InvalidStateError", "Failed to execute 'setSinkId' on 'AudioContext': Cannot invoke AudioContext.setSinkId() on a closed AudioContext.");
    }
    if (sink_id.isString() != null) {
        const id = try sink_id.toStringSlice();
        if (id.len == 0) {
            return local.resolvePromise({});
        }
        return rejectDom(frame, "NotFoundError", "Failed to execute 'setSinkId' on 'AudioContext': The specified sink ID is not found or not accessible.");
    }
    // {type: 'none'}: play to no device
    return local.resolvePromise({});
}

fn getOutputTimestamp(self: *const AudioContext, frame: *Frame) !js.Object {
    const obj = frame.js.local.?.newObject();
    _ = try obj.set("contextTime", self._proto.currentTime(), .{});
    _ = try obj.set("performanceTime", @as(f64, 0), .{});
    return obj;
}

// Waits for a user activation that never comes.
fn resumeContext(self: *AudioContext, frame: *Frame) !js.Promise {
    if (self._proto._state == .closed) {
        return rejectDom(frame, "InvalidStateError", "Failed to execute 'resume' on 'AudioContext': Cannot resume a closed AudioContext.");
    }
    return frame.js.local.?.createPromiseResolver().promise();
}

fn suspendContext(self: *AudioContext, frame: *Frame) !js.Promise {
    if (self._proto._state == .closed) {
        return rejectDom(frame, "InvalidStateError", "Failed to execute 'suspend' on 'AudioContext': Cannot suspend a closed AudioContext.");
    }
    self._proto.setState(.suspended);
    return frame.js.local.?.resolvePromise({});
}

fn close(self: *AudioContext, frame: *Frame) !js.Promise {
    if (self._proto._state == .closed) {
        return rejectDom(frame, "InvalidStateError", "Failed to execute 'close' on 'AudioContext': Cannot close a closed AudioContext.");
    }
    self._proto.setState(.closed);
    return frame.js.local.?.resolvePromise({});
}

fn createMediaElementSource(_: *AudioContext, _: js.Value, frame: *Frame) !void {
    return frame.js.fail(error.NotSupported, "Media element sources are not supported.", .{});
}

fn createMediaStreamDestination(_: *AudioContext, frame: *Frame) !void {
    return frame.js.fail(error.NotSupported, "Media stream destinations are not supported.", .{});
}

fn createMediaStreamSource(_: *AudioContext, _: js.Value, frame: *Frame) !void {
    return frame.js.fail(error.NotSupported, "Media stream sources are not supported.", .{});
}

fn getPlaybackStats(self: *AudioContext) !*AudioPlaybackStats {
    if (self._stats) |stats| {
        return stats;
    }
    const base = self._proto;
    const stats = try base._arena.allocator().create(AudioPlaybackStats);
    stats.* = .{ ._context = base };
    self._stats = stats;
    return stats;
}

fn rejectDom(frame: *Frame, comptime name: []const u8, comptime message: []const u8) js.Promise {
    const resolver = frame.js.local.?.createPromiseResolver();
    resolver.reject(name, DOMException.init(message, name));
    return resolver.promise();
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(AudioContext);

    pub const Meta = struct {
        pub const name = "AudioContext";
        pub var class_id: bridge.ClassId = undefined;
        // In Chrome the sink members follow the constructor.
        pub const constructor_after = "playbackStats";
    };

    pub const constructor = bridge.constructor(AudioContext.constructor, .{});
    pub const baseLatency = bridge.accessor(AudioContext.getBaseLatency, null, .{});
    pub const outputLatency = bridge.accessor(AudioContext.getOutputLatency, null, .{});
    pub const onerror = EventTarget.handlerAccessor(AudioContext, "error");
    pub const close = bridge.function(AudioContext.close, .{});
    pub const createMediaElementSource = bridge.function(AudioContext.createMediaElementSource, .{});
    pub const createMediaStreamDestination = bridge.function(AudioContext.createMediaStreamDestination, .{});
    pub const createMediaStreamSource = bridge.function(AudioContext.createMediaStreamSource, .{});
    pub const getOutputTimestamp = bridge.function(AudioContext.getOutputTimestamp, .{});
    pub const @"resume" = bridge.function(AudioContext.resumeContext, .{});
    pub const @"suspend" = bridge.function(AudioContext.suspendContext, .{});
    pub const playbackStats = bridge.accessor(AudioContext.getPlaybackStats, null, .{});
    pub const sinkId = bridge.accessor(AudioContext.getSinkId, null, .{});
    pub const onsinkchange = EventTarget.handlerAccessor(AudioContext, "sinkchange");
    pub const setSinkId = bridge.function(AudioContext.setSinkId, .{});
};

// What a context that has played nothing reports.
pub const AudioPlaybackStats = struct {
    // Lives in its context's arena; a wrapper keeps the whole context alive.
    _context: *BaseAudioContext,

    pub fn acquireRef(self: *AudioPlaybackStats) void {
        self._context.acquireRef();
    }

    pub fn releaseRef(self: *AudioPlaybackStats, page: *Page) void {
        self._context.releaseRef(page);
    }

    fn getZero(_: *const AudioPlaybackStats) f64 {
        return 0;
    }

    fn getUnderrunEvents(_: *const AudioPlaybackStats) u32 {
        return 0;
    }

    fn resetLatency(_: *AudioPlaybackStats) void {}

    fn toJSON(_: *const AudioPlaybackStats, frame: *Frame) !js.Object {
        const obj = frame.js.local.?.newObject();
        _ = try obj.set("underrunDuration", @as(f64, 0), .{});
        _ = try obj.set("underrunEvents", @as(u32, 0), .{});
        _ = try obj.set("totalDuration", @as(f64, 0), .{});
        _ = try obj.set("averageLatency", @as(f64, 0), .{});
        _ = try obj.set("minimumLatency", @as(f64, 0), .{});
        _ = try obj.set("maximumLatency", @as(f64, 0), .{});
        return obj;
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(AudioPlaybackStats);

        pub const Meta = struct {
            pub const name = "AudioPlaybackStats";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const underrunDuration = bridge.accessor(AudioPlaybackStats.getZero, null, .{});
        pub const underrunEvents = bridge.accessor(AudioPlaybackStats.getUnderrunEvents, null, .{});
        pub const totalDuration = bridge.accessor(AudioPlaybackStats.getZero, null, .{});
        pub const averageLatency = bridge.accessor(AudioPlaybackStats.getZero, null, .{});
        pub const minimumLatency = bridge.accessor(AudioPlaybackStats.getZero, null, .{});
        pub const maximumLatency = bridge.accessor(AudioPlaybackStats.getZero, null, .{});
        pub const resetLatency = bridge.function(AudioPlaybackStats.resetLatency, .{});
        pub const toJSON = bridge.function(AudioPlaybackStats.toJSON, .{});
    };
};

const testing = @import("../../../testing.zig");
test "WebApi: AudioContext" {
    try testing.htmlRunner("webaudio/audio_context.html", .{});
}
