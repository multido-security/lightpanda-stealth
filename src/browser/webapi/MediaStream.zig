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

const js = @import("../js/js.zig");

const EventTarget = @import("EventTarget.zig");
const MediaStreamTrack = @import("MediaStreamTrack.zig");

const Execution = js.Execution;

// https://w3c.github.io/mediacapture-main/#mediastream
// A stream's tracks come from a canvas (captureStream) or an RTP receiver;
// there is no capture device. A stream is active while a track is live.
const MediaStream = @This();

pub const Proto = EventTarget;

_proto: *EventTarget,
_id: [36]u8,
_tracks: std.ArrayList(*MediaStreamTrack) = .empty,

// The constructor's overloads: (), (MediaStream) and
// (sequence<MediaStreamTrack>). The new stream shares the tracks it's given.
pub fn init(args: js.Variadic(js.Value), exec: *Execution) !*MediaStream {
    const stream = try create(exec);
    if (args.values.len == 0) {
        return stream;
    }
    const value = args.values[0];
    if (value.isObject()) {
        if (value.toZig(*MediaStream)) |source| {
            for (source._tracks.items) |track| try stream.addTrackOnce(track, exec);
            return stream;
        } else |_| {}
    }
    const iterator = (value.iterator() catch null) orelse {
        return exec.js.fail(error.TypeError, "Overload resolution failed.", .{});
    };
    while (try iterator.next()) |item| {
        const track = item.toZig(*MediaStreamTrack) catch {
            return exec.js.fail(error.TypeError, "Failed to convert value to 'MediaStreamTrack'.", .{});
        };
        try stream.addTrackOnce(track, exec);
    }
    return stream;
}

pub fn create(exec: *Execution) !*MediaStream {
    const stream = try exec._factory.eventTarget(MediaStream{ ._proto = undefined, ._id = undefined });
    @import("../../id.zig").uuidv4(&stream._id);
    return stream;
}

pub fn asEventTarget(self: *MediaStream) *EventTarget {
    return self._proto;
}

pub fn addTrackOnce(self: *MediaStream, track: *MediaStreamTrack, exec: *Execution) !void {
    if (std.mem.indexOfScalar(*MediaStreamTrack, self._tracks.items, track) != null) return;
    try self._tracks.append(exec.page_arena, track);
}

fn getId(self: *const MediaStream) []const u8 {
    return &self._id;
}

fn getActive(self: *const MediaStream) bool {
    for (self._tracks.items) |track| {
        if (!track._ended) return true;
    }
    return false;
}

fn addTrack(self: *MediaStream, track: *MediaStreamTrack, exec: *Execution) !void {
    try self.addTrackOnce(track, exec);
}

fn removeTrack(self: *MediaStream, track: *MediaStreamTrack) void {
    const i = std.mem.indexOfScalar(*MediaStreamTrack, self._tracks.items, track) orelse return;
    _ = self._tracks.orderedRemove(i);
}

// A clone has its own id and clones of the tracks.
fn clone(self: *const MediaStream, exec: *Execution) !*MediaStream {
    const copy = try create(exec);
    for (self._tracks.items) |track| {
        try copy._tracks.append(exec.page_arena, try track.clone(exec));
    }
    return copy;
}

fn getTrackById(self: *const MediaStream, id: []const u8) ?*MediaStreamTrack {
    for (self._tracks.items) |track| {
        if (std.mem.eql(u8, &track._id, id)) return track;
    }
    return null;
}

fn getTracks(self: *const MediaStream) []const *MediaStreamTrack {
    return self._tracks.items;
}

fn tracksOf(self: *const MediaStream, kind: MediaStreamTrack.Kind, exec: *const Execution) ![]const *MediaStreamTrack {
    var out: std.ArrayList(*MediaStreamTrack) = .empty;
    for (self._tracks.items) |track| {
        if (track._kind == kind) try out.append(exec.call_arena, track);
    }
    return out.items;
}

fn getAudioTracks(self: *const MediaStream, exec: *const Execution) ![]const *MediaStreamTrack {
    return self.tracksOf(.audio, exec);
}

fn getVideoTracks(self: *const MediaStream, exec: *const Execution) ![]const *MediaStreamTrack {
    return self.tracksOf(.video, exec);
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(MediaStream);

    pub const Meta = struct {
        pub const name = "MediaStream";
        pub const global_alias = "webkitMediaStream";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const constructor = bridge.constructor(MediaStream.init, .{});

    pub const id = bridge.accessor(MediaStream.getId, null, .{});
    pub const active = bridge.accessor(MediaStream.getActive, null, .{});
    pub const onaddtrack = EventTarget.handlerAccessor(MediaStream, "addtrack");
    pub const onremovetrack = EventTarget.handlerAccessor(MediaStream, "removetrack");
    pub const onactive = EventTarget.handlerAccessor(MediaStream, "active");
    pub const oninactive = EventTarget.handlerAccessor(MediaStream, "inactive");
    pub const addTrack = bridge.function(MediaStream.addTrack, .{});
    pub const clone = bridge.function(MediaStream.clone, .{});
    pub const getAudioTracks = bridge.function(MediaStream.getAudioTracks, .{});
    pub const getTrackById = bridge.function(MediaStream.getTrackById, .{});
    pub const getTracks = bridge.function(MediaStream.getTracks, .{});
    pub const getVideoTracks = bridge.function(MediaStream.getVideoTracks, .{});
    pub const removeTrack = bridge.function(MediaStream.removeTrack, .{});
};

const testing = @import("../../testing.zig");
test "WebApi: MediaStream" {
    try testing.htmlRunner("media/media_stream.html", .{});
}
