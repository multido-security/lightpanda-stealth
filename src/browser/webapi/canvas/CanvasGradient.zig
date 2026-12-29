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

const js = @import("../../js/js.zig");
const paint = @import("paint.zig");
const style_color = @import("style_color.zig");

const Execution = js.Execution;

/// https://html.spec.whatwg.org/multipage/canvas.html#canvasgradient
const CanvasGradient = @This();

_kind: paint.Gradient.Kind,
/// Sorted by offset; a stop at an offset already present goes after it.
_stops: std.ArrayList(paint.Stop) = .empty,

pub fn init(kind: paint.Gradient.Kind, exec: *const Execution) !*CanvasGradient {
    return exec._factory.create(CanvasGradient{ ._kind = kind });
}

fn addColorStop(self: *CanvasGradient, offset: f64, color: []const u8, exec: *const Execution) !void {
    if (!(offset >= 0 and offset <= 1)) return error.IndexSizeError;
    const c = style_color.parse(color, .black) orelse return error.SyntaxError;
    const stop: paint.Stop = .{ .offset = @floatCast(offset), .color = .{ c.r, c.g, c.b, c.a } };
    var i: usize = self._stops.items.len;
    while (i > 0 and self._stops.items[i - 1].offset > stop.offset) i -= 1;
    try self._stops.insert(exec._factory.storageAllocator(), i, stop);
}

pub fn gradient(self: *const CanvasGradient) paint.Gradient {
    return .{ .kind = self._kind, .stops = self._stops.items };
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(CanvasGradient);

    pub const Meta = struct {
        pub const name = "CanvasGradient";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const addColorStop = bridge.function(CanvasGradient.addColorStop, .{});
};
