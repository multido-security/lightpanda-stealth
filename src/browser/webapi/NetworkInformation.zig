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

const js = @import("../js/js.zig");

const EventTarget = @import("EventTarget.zig");

const Execution = js.Execution;

// https://wicg.github.io/netinfo/#networkinformation-interface
//
// Chrome-only. Reports a fast, unmetered desktop connection, in the coarse
// steps Chrome rounds to (rtt to 50ms, downlink to 0.05Mbps and capped at 10).
const NetworkInformation = @This();

pub const Proto = EventTarget;

_proto: *EventTarget,

pub fn init(exec: *Execution) !*NetworkInformation {
    return exec._factory.eventTarget(NetworkInformation{ ._proto = undefined });
}

pub fn asEventTarget(self: *NetworkInformation) *EventTarget {
    return self._proto;
}

fn getEffectiveType(_: *const NetworkInformation) []const u8 {
    return "4g";
}

fn getRtt(_: *const NetworkInformation) u32 {
    return 50;
}

fn getDownlink(_: *const NetworkInformation) f64 {
    return 10;
}

fn getSaveData(_: *const NetworkInformation) bool {
    return false;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(NetworkInformation);

    pub const Meta = struct {
        pub const name = "NetworkInformation";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const onchange = EventTarget.handlerAccessor(NetworkInformation, "change");
    pub const effectiveType = bridge.accessor(NetworkInformation.getEffectiveType, null, .{});
    pub const rtt = bridge.accessor(NetworkInformation.getRtt, null, .{});
    pub const downlink = bridge.accessor(NetworkInformation.getDownlink, null, .{});
    pub const saveData = bridge.accessor(NetworkInformation.getSaveData, null, .{});
};
