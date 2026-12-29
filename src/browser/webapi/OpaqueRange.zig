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

const js = @import("../js/js.zig");
const Frame = @import("../Frame.zig");

const Element = @import("Element.zig");
const DOMRect = @import("DOMRect.zig");
const AbstractRange = @import("AbstractRange.zig");

// A range over the value of an <input> or <textarea>, from createValueRange().
// Its containers stay hidden from script (they read as undefined).
const OpaqueRange = @This();

pub const Proto = AbstractRange;

_proto: *AbstractRange,
_element: *Element,
// The value the offsets refer to. Once the element holds another value, the
// range collapses to 0, as Chrome's does when a script sets the value.
_value: []const u8,
_connected: bool = true,

pub fn create(element: *Element, value: []const u8, start: u32, end: u32, frame: *Frame) !*OpaqueRange {
    const len = std.unicode.calcUtf16LeLen(value) catch value.len;
    if (start > len or end > len) {
        return frame.js.fail(error.IndexSizeError, "Start or end offset exceeds value length.", .{});
    }
    const arena = try frame.getArena(.small, "OpaqueRange");
    errdefer arena.release();

    const range = try frame._factory.abstractRange(arena, OpaqueRange{
        ._proto = undefined,
        ._element = element,
        ._value = try arena.allocator().dupe(u8, value),
    }, frame);
    const proto = range._proto;
    // An end before the start collapses the range onto the end, as Range's
    // boundary setters do.
    proto._start_offset = @min(start, end);
    proto._end_offset = end;
    proto._start_container = element.asNode();
    proto._end_container = element.asNode();
    return range;
}

pub fn sync(self: *OpaqueRange, current: []const u8) void {
    if (!self._connected or std.mem.eql(u8, current, self._value)) return;
    self._proto._start_offset = 0;
    self._proto._end_offset = 0;
    self._value = self._proto._arena.allocator().dupe(u8, current) catch return;
}

fn disconnect(self: *OpaqueRange) void {
    self._connected = false;
}

// The element's box: there is no text layout to take the range's own from.
fn rect(self: *OpaqueRange, frame: *Frame) DOMRect.Data {
    var data = self._element.boundingClientRectValues(frame);
    if (self._proto.getCollapsed()) data.width = 0;
    return data;
}

fn getBoundingClientRect(self: *OpaqueRange, frame: *Frame) !*DOMRect {
    return DOMRect.create(self.rect(frame), frame._factory);
}

fn getClientRects(self: *OpaqueRange, frame: *Frame) ![]*DOMRect {
    const rects = try frame.call_arena.alloc(*DOMRect, 1);
    rects[0] = try DOMRect.create(self.rect(frame), frame._factory);
    return rects;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(OpaqueRange);

    pub const Meta = struct {
        pub const name = "OpaqueRange";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const disconnect = bridge.function(OpaqueRange.disconnect, .{});
    pub const getBoundingClientRect = bridge.function(OpaqueRange.getBoundingClientRect, .{});
    pub const getClientRects = bridge.function(OpaqueRange.getClientRects, .{});
};
