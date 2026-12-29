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

const ByteLengthQueuingStrategy = @This();

_high_water_mark: f64,

const Init = struct {
    highWaterMark: f64,
};

pub fn init(init_: Init, exec: *const Execution) !*ByteLengthQueuingStrategy {
    return exec._factory.create(ByteLengthQueuingStrategy{ ._high_water_mark = init_.highWaterMark });
}

fn getHighWaterMark(self: *const ByteLengthQueuingStrategy) f64 {
    return self._high_water_mark;
}

// GetV(chunk, "byteLength"): objects report their byteLength (or undefined
// without one), other primitives have no such property, null/undefined throw.
const Chunk = union(enum) {
    sized: struct { byteLength: ?f64 },
    other: js.Value,
};

pub fn size(_: *const ByteLengthQueuingStrategy, chunk: Chunk) !?f64 {
    return switch (chunk) {
        .sized => |sized| sized.byteLength,
        .other => |value| if (value.isNullOrUndefined()) error.TypeError else null,
    };
}

// `size` is an attribute: every strategy of a realm hands out the same
// function, which ignores `this` and returns GetV(chunk, "byteLength").
fn getSize(_: *const ByteLengthQueuingStrategy, exec: *const Execution) !js.Function {
    return exec.js.local.?.cachedFunction("ByteLengthQueuingStrategy.size", "size", 1, byteLengthSize);
}

fn byteLengthSize(chunk: ?js.Value, exec: *const Execution) !js.Value {
    const local = exec.js.local.?;
    const undef: js.Value = .{ .local = local, .handle = local.isolate.initUndefined() };
    const value = chunk orelse undef;
    if (value.isNullOrUndefined()) {
        return exec.js.fail(error.TypeError, "Cannot convert undefined or null to object", .{});
    }
    // A primitive has no byteLength of its own.
    if (!value.isObject()) return undef;
    return value.toObject().get("byteLength");
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(ByteLengthQueuingStrategy);

    pub const Meta = struct {
        pub const name = "ByteLengthQueuingStrategy";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const constructor = bridge.constructor(ByteLengthQueuingStrategy.init, .{});
    pub const highWaterMark = bridge.accessor(ByteLengthQueuingStrategy.getHighWaterMark, null, .{});
    pub const size = bridge.accessor(ByteLengthQueuingStrategy.getSize, null, .{});
};
