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

const js = @import("../../js/js.zig");
const Frame = @import("../../Frame.zig");
const EventTarget = @import("../EventTarget.zig");
const Media = @import("../element/html/Media.zig");

const RemotePlayback = @This();

pub const Proto = EventTarget;

_proto: *EventTarget,
_media: *Media,
// The ids watchAvailability handed out and not yet cancelled.
_watch_ids: std.ArrayList(u32) = .empty,
_next_id: u32 = 0,

pub fn asEventTarget(self: *RemotePlayback) *EventTarget {
    return self._proto;
}

fn disabled(self: *RemotePlayback) bool {
    return self._media.asElement().hasAttributeSafe(.wrap("disableremoteplayback"));
}

// No remote device is ever found or connected.
fn getState(_: *const RemotePlayback) []const u8 {
    return "disconnected";
}

// The callback would hear that no device is available; nothing calls it.
fn watchAvailability(self: *RemotePlayback, _: js.Function, frame: *Frame) !js.Promise {
    if (self.disabled()) {
        return frame.js.fail(error.InvalidStateError, "disableRemotePlayback attribute is present.", .{});
    }
    self._next_id += 1;
    try self._watch_ids.append(frame.page_arena, self._next_id);
    return frame.js.local.?.resolvePromise(self._next_id);
}

fn cancelWatchAvailability(self: *RemotePlayback, id_: ?u32, frame: *Frame) !js.Promise {
    if (self.disabled()) {
        return frame.js.fail(error.InvalidStateError, "disableRemotePlayback attribute is present.", .{});
    }
    const id = id_ orelse {
        self._watch_ids.clearRetainingCapacity();
        return frame.js.local.?.resolvePromise({});
    };
    const index = std.mem.findScalar(u32, self._watch_ids.items, id) orelse {
        return frame.js.fail(error.NotFound, "A callback with the given id is not found.", .{});
    };
    _ = self._watch_ids.orderedRemove(index);
    return frame.js.local.?.resolvePromise({});
}

fn prompt(self: *RemotePlayback, frame: *Frame) !js.Promise {
    if (self.disabled()) {
        return frame.js.fail(error.InvalidStateError, "disableRemotePlayback attribute is present.", .{});
    }
    return frame.js.fail(error.InvalidAccessError, "RemotePlayback::prompt() requires user gesture.", .{});
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(RemotePlayback);

    pub const Meta = struct {
        pub const name = "RemotePlayback";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const state = bridge.accessor(RemotePlayback.getState, null, .{});
    pub const onconnecting = EventTarget.handlerAccessor(RemotePlayback, "connecting");
    pub const onconnect = EventTarget.handlerAccessor(RemotePlayback, "connect");
    pub const ondisconnect = EventTarget.handlerAccessor(RemotePlayback, "disconnect");
    pub const watchAvailability = bridge.function(RemotePlayback.watchAvailability, .{});
    pub const cancelWatchAvailability = bridge.function(RemotePlayback.cancelWatchAvailability, .{ .length = 0 });
    pub const prompt = bridge.function(RemotePlayback.prompt, .{});
};
