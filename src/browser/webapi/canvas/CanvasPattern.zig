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
const geom = @import("geom.zig");
const paint = @import("paint.zig");
const DOMMatrixReadOnly = @import("../DOMMatrixReadOnly.zig");

const Execution = js.Execution;

/// https://html.spec.whatwg.org/multipage/canvas.html#canvaspattern
/// A pattern keeps a copy of its source's pixels as they were when it was
/// created.
const CanvasPattern = @This();

pub const Repetition = enum { repeat, @"repeat-x", @"repeat-y", @"no-repeat" };

_repetition: Repetition,
/// Premultiplied RGBA8.
_width: u32,
_height: u32,
_pixels: []const u8,
/// Its pixels came from another origin: drawing with it taints the canvas.
_tainted: bool = false,
_transform: geom.Transform = .{},

pub fn parseRepetition(value: []const u8) ?Repetition {
    if (value.len == 0) return .repeat;
    return std.meta.stringToEnum(Repetition, value);
}

pub fn init(repetition: Repetition, width: u32, height: u32, pixels: []const u8, exec: *const Execution) !*CanvasPattern {
    const copy = try exec._factory.storageAllocator().dupe(u8, pixels);
    return exec._factory.create(CanvasPattern{
        ._repetition = repetition,
        ._width = width,
        ._height = height,
        ._pixels = copy,
    });
}

pub fn image(self: *const CanvasPattern) paint.Image {
    return .{ .width = self._width, .height = self._height, .pixels = self._pixels };
}

fn setTransform(self: *CanvasPattern, transform: ?DOMMatrixReadOnly.DOMMatrixInit) !void {
    const parsed = try DOMMatrixReadOnly.fixupDict(transform orelse .{});
    const m = parsed.m;
    const t: geom.Transform = .{ .a = m[0], .b = m[1], .c = m[4], .d = m[5], .e = m[12], .f = m[13] };
    if (!t.isFinite()) return;
    self._transform = t;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(CanvasPattern);

    pub const Meta = struct {
        pub const name = "CanvasPattern";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const setTransform = bridge.function(CanvasPattern.setTransform, .{});
};
