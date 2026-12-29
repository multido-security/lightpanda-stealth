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

const lp = @import("lightpanda");

const js = @import("../../js/js.zig");
const Page = @import("../../Page.zig");

const Execution = js.Execution;

/// https://html.spec.whatwg.org/multipage/canvas.html#textmetrics
/// Every value is measured when the object is made (measureText).
const TextMetrics = @This();

_rc: lp.RC = .{},
_values: Values,

pub const Values = struct {
    width: f64,
    actual_left: f64,
    actual_right: f64,
    actual_ascent: f64,
    actual_descent: f64,
    font_ascent: f64,
    font_descent: f64,
    hanging: f64,
    alphabetic: f64,
    ideographic: f64,
};

pub fn init(values: Values, exec: *const Execution) !*TextMetrics {
    return exec._factory.create(TextMetrics{ ._values = values });
}

pub fn deinit(self: *TextMetrics, page: *Page) void {
    page.factory.destroy(self);
}

pub fn acquireRef(self: *TextMetrics) void {
    self._rc.acquire();
}

pub fn releaseRef(self: *TextMetrics, page: *Page) void {
    self._rc.release(self, page);
}

fn getter(comptime field: []const u8) fn (*const TextMetrics) f64 {
    return struct {
        fn get(self: *const TextMetrics) f64 {
            // Blink keeps the metrics as floats.
            const v: f32 = @floatCast(@field(self._values, field));
            return v;
        }
    }.get;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(TextMetrics);

    pub const Meta = struct {
        pub const name = "TextMetrics";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const width = bridge.accessor(getter("width"), null, .{});
    pub const actualBoundingBoxLeft = bridge.accessor(getter("actual_left"), null, .{});
    pub const actualBoundingBoxRight = bridge.accessor(getter("actual_right"), null, .{});
    // In Chrome's order.
    pub const fontBoundingBoxAscent = bridge.accessor(getter("font_ascent"), null, .{});
    pub const fontBoundingBoxDescent = bridge.accessor(getter("font_descent"), null, .{});
    pub const actualBoundingBoxAscent = bridge.accessor(getter("actual_ascent"), null, .{});
    pub const actualBoundingBoxDescent = bridge.accessor(getter("actual_descent"), null, .{});
    pub const hangingBaseline = bridge.accessor(getter("hanging"), null, .{});
    pub const alphabeticBaseline = bridge.accessor(getter("alphabetic"), null, .{});
    pub const ideographicBaseline = bridge.accessor(getter("ideographic"), null, .{});
};
