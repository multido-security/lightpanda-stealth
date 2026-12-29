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

const js = @import("../../js/js.zig");
const Frame = @import("../../Frame.zig");

const TimeRanges = @This();

// Nothing is ever fetched or played, so a media element's ranges are empty.
_ranges: []const [2]f64 = &.{},

fn getLength(self: *const TimeRanges) u32 {
    return @intCast(self._ranges.len);
}

// Blink's IndexExceedsMaximumBound: "or equal to" only when they're equal.
fn checkIndex(self: *const TimeRanges, index: u32, frame: *Frame) !void {
    const len = self._ranges.len;
    if (index < len) return;
    if (index == len) {
        return frame.js.fail(error.IndexSizeError, "The index provided ({d}) is greater than or equal to the maximum bound ({d}).", .{ index, len });
    }
    return frame.js.fail(error.IndexSizeError, "The index provided ({d}) is greater than the maximum bound ({d}).", .{ index, len });
}

fn start(self: *const TimeRanges, index: u32, frame: *Frame) !f64 {
    try self.checkIndex(index, frame);
    return self._ranges[index][0];
}

fn end(self: *const TimeRanges, index: u32, frame: *Frame) !f64 {
    try self.checkIndex(index, frame);
    return self._ranges[index][1];
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(TimeRanges);

    pub const Meta = struct {
        pub const name = "TimeRanges";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const length = bridge.accessor(TimeRanges.getLength, null, .{});
    pub const start = bridge.function(TimeRanges.start, .{});
    pub const end = bridge.function(TimeRanges.end, .{});
};
