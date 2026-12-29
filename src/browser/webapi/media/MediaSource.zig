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

// https://w3c.github.io/media-source/
//
// Media elements don't play, so a MediaSource is never attached: it stays
// "closed", and appending media to it isn't possible.

const std = @import("std");
const js = @import("../../js/js.zig");

const EventTarget = @import("../EventTarget.zig");

const Execution = js.Execution;

const MediaSource = @This();

pub fn registerTypes() []const type {
    return &.{ MediaSource, SourceBuffer, SourceBufferList, MediaSourceHandle };
}

pub const Proto = EventTarget;

_proto: *EventTarget,
_source_buffers: *SourceBufferList,
_active_source_buffers: *SourceBufferList,

fn init(exec: *const Execution) !*MediaSource {
    return exec._factory.eventTarget(MediaSource{
        ._proto = undefined,
        ._source_buffers = try SourceBufferList.init(exec),
        ._active_source_buffers = try SourceBufferList.init(exec),
    });
}

pub fn asEventTarget(self: *MediaSource) *EventTarget {
    return self._proto;
}

fn getSourceBuffers(self: *const MediaSource) *SourceBufferList {
    return self._source_buffers;
}

fn getActiveSourceBuffers(self: *const MediaSource) *SourceBufferList {
    return self._active_source_buffers;
}

fn getReadyState(_: *const MediaSource) []const u8 {
    return "closed";
}

fn getDuration(_: *const MediaSource) f64 {
    return std.math.nan(f64);
}

fn notOpen(exec: *const Execution) error{InvalidStateError} {
    return exec.js.fail(error.InvalidStateError, "The MediaSource's readyState is not 'open'.", .{});
}

fn setDuration(_: *MediaSource, _: f64, exec: *const Execution) !void {
    return notOpen(exec);
}

fn addSourceBuffer(_: *MediaSource, mime_type: []const u8, exec: *const Execution) !*SourceBuffer {
    if (mime_type.len == 0) {
        return exec.js.fail(error.TypeError, "The type provided is empty.", .{});
    }
    if (!isTypeSupported(mime_type)) {
        return exec.js.fail(error.NotSupported, "The type provided ('{s}') is unsupported.", .{mime_type});
    }
    return notOpen(exec);
}

fn removeSourceBuffer(_: *MediaSource, _: *SourceBuffer, exec: *const Execution) !void {
    return exec.js.fail(error.NotFound, "The SourceBuffer provided is not contained in this MediaSource.", .{});
}

fn endOfStream(_: *MediaSource, _: ?[]const u8, exec: *const Execution) !void {
    return notOpen(exec);
}

fn setLiveSeekableRange(_: *MediaSource, _: f64, _: f64, exec: *const Execution) !void {
    return notOpen(exec);
}

fn clearLiveSeekableRange(_: *MediaSource, exec: *const Execution) !void {
    return notOpen(exec);
}

fn canConstructInDedicatedWorker() bool {
    return true;
}

// Chrome's answers on desktop Linux: MP4 and WebM need their codecs named,
// HEVC and Dolby formats aren't supported, nor are Ogg and WAV.
pub fn isTypeSupported(mime_type: []const u8) bool {
    const semicolon = std.mem.findScalar(u8, mime_type, ';') orelse mime_type.len;
    const container = std.mem.trim(u8, mime_type[0..semicolon], &std.ascii.whitespace);
    const codecs = codecsParameter(mime_type[semicolon..]);

    const Container = enum { video_mp4, audio_mp4, video_webm, audio_webm, video_mp2t, audio_mpeg, audio_aac };
    const containers = std.StaticStringMapWithEql(Container, std.static_string_map.eqlAsciiIgnoreCase).initComptime(.{
        .{ "video/mp4", .video_mp4 },
        .{ "audio/mp4", .audio_mp4 },
        .{ "video/webm", .video_webm },
        .{ "audio/webm", .audio_webm },
        .{ "video/mp2t", .video_mp2t },
        .{ "audio/mpeg", .audio_mpeg },
        .{ "audio/aac", .audio_aac },
    });
    const kind = containers.get(container) orelse return false;

    const list = codecs orelse return switch (kind) {
        .video_mp2t, .audio_mpeg, .audio_aac => true,
        else => false,
    };
    var it = std.mem.splitScalar(u8, list, ',');
    var any = false;
    while (it.next()) |raw| {
        const codec = std.mem.trim(u8, raw, &std.ascii.whitespace);
        if (codec.len == 0) {
            return false;
        }
        any = true;
        const ok = switch (kind) {
            .video_mp4 => isMp4Video(codec) or isMp4Audio(codec),
            .audio_mp4 => isMp4Audio(codec),
            .video_webm => isWebmVideo(codec) or isWebmAudio(codec),
            .audio_webm => isWebmAudio(codec),
            .video_mp2t => isAvc(codec) or isAac(codec),
            .audio_mpeg, .audio_aac => false,
        };
        if (!ok) {
            return false;
        }
    }
    return any;
}

// The codecs="..." parameter, unquoted; null without one.
fn codecsParameter(params: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, params, ';');
    while (it.next()) |param| {
        const p = std.mem.trim(u8, param, &std.ascii.whitespace);
        const eq = std.mem.findScalar(u8, p, '=') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, p[0..eq], &std.ascii.whitespace), "codecs")) {
            continue;
        }
        var value = std.mem.trim(u8, p[eq + 1 ..], &std.ascii.whitespace);
        if (value.len >= 2 and (value[0] == '"' or value[0] == '\'') and value[value.len - 1] == value[0]) {
            value = value[1 .. value.len - 1];
        }
        return value;
    }
    return null;
}

fn startsWith(codec: []const u8, prefix: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(codec, prefix);
}

// avc1.PPCCLL / avc3.PPCCLL: the profile, constraints and level in hex.
fn isAvc(codec: []const u8) bool {
    if (!(startsWith(codec, "avc1.") or startsWith(codec, "avc3."))) {
        return false;
    }
    const id = codec[5..];
    if (id.len != 6) {
        return false;
    }
    for (id) |c| {
        if (!std.ascii.isHex(c)) return false;
    }
    return true;
}

fn isAac(codec: []const u8) bool {
    inline for (.{ "mp4a.40.2", "mp4a.40.02", "mp4a.40.5", "mp4a.40.05", "mp4a.40.29", "mp4a.67" }) |id| {
        if (std.ascii.eqlIgnoreCase(codec, id)) return true;
    }
    return false;
}

fn isMp4Video(codec: []const u8) bool {
    return isAvc(codec) or startsWith(codec, "vp09.") or startsWith(codec, "av01.");
}

fn isMp4Audio(codec: []const u8) bool {
    return isAac(codec) or std.ascii.eqlIgnoreCase(codec, "opus") or std.ascii.eqlIgnoreCase(codec, "flac");
}

fn isWebmVideo(codec: []const u8) bool {
    return std.ascii.eqlIgnoreCase(codec, "vp8") or std.ascii.eqlIgnoreCase(codec, "vp9") or
        startsWith(codec, "vp09.") or startsWith(codec, "av01.");
}

fn isWebmAudio(codec: []const u8) bool {
    return std.ascii.eqlIgnoreCase(codec, "opus") or std.ascii.eqlIgnoreCase(codec, "vorbis");
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(MediaSource);

    pub const Meta = struct {
        pub const name = "MediaSource";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const constructor = bridge.constructor(MediaSource.init, .{});
    pub const canConstructInDedicatedWorker = bridge.accessor(MediaSource.canConstructInDedicatedWorker, null, .{ .static = true });
    pub const isTypeSupported = bridge.function(MediaSource.isTypeSupported, .{ .static = true });

    pub const sourceBuffers = bridge.accessor(MediaSource.getSourceBuffers, null, .{});
    pub const activeSourceBuffers = bridge.accessor(MediaSource.getActiveSourceBuffers, null, .{});
    pub const duration = bridge.accessor(MediaSource.getDuration, MediaSource.setDuration, .{});
    pub const onsourceopen = EventTarget.handlerAccessor(MediaSource, "sourceopen");
    pub const onsourceended = EventTarget.handlerAccessor(MediaSource, "sourceended");
    pub const onsourceclose = EventTarget.handlerAccessor(MediaSource, "sourceclose");
    pub const readyState = bridge.accessor(MediaSource.getReadyState, null, .{});
    pub const addSourceBuffer = bridge.function(MediaSource.addSourceBuffer, .{});
    pub const clearLiveSeekableRange = bridge.function(MediaSource.clearLiveSeekableRange, .{});
    pub const endOfStream = bridge.function(MediaSource.endOfStream, .{});
    pub const removeSourceBuffer = bridge.function(MediaSource.removeSourceBuffer, .{});
    pub const setLiveSeekableRange = bridge.function(MediaSource.setLiveSeekableRange, .{});
};

// A closed MediaSource never makes one.
pub const SourceBuffer = struct {
    pub const Proto = EventTarget;
    _proto: *EventTarget,

    pub fn asEventTarget(self: *SourceBuffer) *EventTarget {
        return self._proto;
    }

    fn getMode(_: *const SourceBuffer) []const u8 {
        return "segments";
    }

    fn setMode(_: *SourceBuffer, _: []const u8) void {}

    fn getUpdating(_: *const SourceBuffer) bool {
        return false;
    }

    fn getNumber(_: *const SourceBuffer) f64 {
        return 0;
    }

    fn setNumber(_: *SourceBuffer, _: f64) void {}

    fn getBuffered(_: *const SourceBuffer) ?*SourceBuffer {
        return null;
    }

    fn ignore(_: *SourceBuffer, _: ?js.Value) void {}

    fn ignore0(_: *SourceBuffer) void {}

    fn ignore2(_: *SourceBuffer, _: ?js.Value, _: ?js.Value) void {}

    pub const JsApi = struct {
        pub const bridge = js.Bridge(SourceBuffer);

        pub const Meta = struct {
            pub const name = "SourceBuffer";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const mode = bridge.accessor(SourceBuffer.getMode, SourceBuffer.setMode, .{});
        pub const updating = bridge.accessor(SourceBuffer.getUpdating, null, .{});
        pub const buffered = bridge.accessor(SourceBuffer.getBuffered, null, .{});
        pub const timestampOffset = bridge.accessor(SourceBuffer.getNumber, SourceBuffer.setNumber, .{});
        pub const appendWindowStart = bridge.accessor(SourceBuffer.getNumber, SourceBuffer.setNumber, .{});
        pub const appendWindowEnd = bridge.accessor(SourceBuffer.getNumber, SourceBuffer.setNumber, .{});
        pub const onupdatestart = EventTarget.handlerAccessor(SourceBuffer, "updatestart");
        pub const onupdate = EventTarget.handlerAccessor(SourceBuffer, "update");
        pub const onupdateend = EventTarget.handlerAccessor(SourceBuffer, "updateend");
        pub const onerror = EventTarget.handlerAccessor(SourceBuffer, "error");
        pub const onabort = EventTarget.handlerAccessor(SourceBuffer, "abort");
        pub const abort = bridge.function(SourceBuffer.ignore0, .{});
        pub const appendBuffer = bridge.function(SourceBuffer.ignore, .{ .length = 1 });
        pub const changeType = bridge.function(SourceBuffer.ignore, .{ .length = 1 });
        pub const remove = bridge.function(SourceBuffer.ignore2, .{ .length = 2 });
    };
};

// Always empty.
pub const SourceBufferList = struct {
    pub const Proto = EventTarget;
    _proto: *EventTarget,

    fn init(exec: *const Execution) !*SourceBufferList {
        return exec._factory.eventTarget(SourceBufferList{ ._proto = undefined });
    }

    pub fn asEventTarget(self: *SourceBufferList) *EventTarget {
        return self._proto;
    }

    fn getLength(_: *const SourceBufferList) u32 {
        return 0;
    }

    fn getAtIndex(_: *const SourceBufferList, _: u32) ?*SourceBuffer {
        return null;
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(SourceBufferList);

        pub const Meta = struct {
            pub const name = "SourceBufferList";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const length = bridge.accessor(SourceBufferList.getLength, null, .{});
        pub const onaddsourcebuffer = EventTarget.handlerAccessor(SourceBufferList, "addsourcebuffer");
        pub const onremovesourcebuffer = EventTarget.handlerAccessor(SourceBufferList, "removesourcebuffer");
        pub const index = bridge.indexed(SourceBufferList.getAtIndex, null, .{ .null_as_undefined = true });
    };
};

// Only a worker's MediaSource has one.
pub const MediaSourceHandle = struct {
    _pad: bool = false,

    pub const JsApi = struct {
        pub const bridge = js.Bridge(MediaSourceHandle);

        pub const Meta = struct {
            pub const name = "MediaSourceHandle";
            pub var class_id: bridge.ClassId = undefined;
        };
    };
};

const testing = @import("../../../testing.zig");
test "WebApi: MediaSource" {
    try testing.htmlRunner("media/media_source.html", .{});
}
