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

const js = @import("../../js/js.zig");

const Execution = js.Execution;

// https://w3c.github.io/webrtc-pc/#rtcsessiondescription-class
const RTCSessionDescription = @This();

// null for one a script made without a type
_type: ?SdpType,
_sdp: []const u8,

pub const SdpType = enum {
    offer,
    pranswer,
    answer,
    rollback,
    pub const js_enum_from_string = true;
};

pub const Init = struct {
    sdp: []const u8 = "",
    type: ?SdpType = null,
};

// The dictionary is optional, as in Chrome: `new RTCSessionDescription()` has
// no type and an empty sdp.
fn init(desc: ?Init, exec: *const Execution) !*RTCSessionDescription {
    const d = desc orelse Init{};
    return create(d.type, d.sdp, exec);
}

pub fn create(typ: ?SdpType, sdp: []const u8, exec: *const Execution) !*RTCSessionDescription {
    return exec._factory.create(RTCSessionDescription{
        ._type = typ,
        ._sdp = try exec.page_arena.dupe(u8, sdp),
    });
}

pub fn getType(self: *const RTCSessionDescription) ?[]const u8 {
    const typ = self._type orelse return null;
    return @tagName(typ);
}

pub fn getSdp(self: *const RTCSessionDescription) []const u8 {
    return self._sdp;
}

// Both attributes are still writable in Chrome.
fn setType(self: *RTCSessionDescription, value: ?SdpType) void {
    self._type = value;
}

fn setSdp(self: *RTCSessionDescription, value: []const u8, exec: *const Execution) !void {
    self._sdp = try exec.page_arena.dupe(u8, value);
}

fn toJSON(self: *const RTCSessionDescription) struct { type: ?[]const u8, sdp: []const u8 } {
    return .{ .type = self.getType(), .sdp = self._sdp };
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(RTCSessionDescription);

    pub const Meta = struct {
        pub const name = "RTCSessionDescription";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const constructor = bridge.constructor(RTCSessionDescription.init, .{});
    pub const @"type" = bridge.accessor(RTCSessionDescription.getType, RTCSessionDescription.setType, .{});
    pub const sdp = bridge.accessor(RTCSessionDescription.getSdp, RTCSessionDescription.setSdp, .{});
    pub const toJSON = bridge.function(RTCSessionDescription.toJSON, .{});
};
