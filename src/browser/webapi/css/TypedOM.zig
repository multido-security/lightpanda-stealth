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

// https://drafts.css-houdini.org/css-typed-om/
//
// The numeric values work as the spec says: arithmetic, conversion between
// compatible units, types and serialization. Values come from script and
// from CSSStyleValue.parse; elements have no style maps.

const std = @import("std");
const js = @import("../../js/js.zig");
const css_supports = @import("../../css/supports.zig");
const properties = @import("../../css/properties.zig");

const DOMException = @import("../DOMException.zig");

const Execution = js.Execution;

pub fn registerTypes() []const type {
    return &.{
        CSSStyleValue,
        CSSNumericValue,
        CSSUnitValue,
        CSSKeywordValue,
        CSSMathValue,
        CSSMathSum,
        CSSMathProduct,
        CSSMathNegate,
        CSSMathInvert,
        CSSMathMin,
        CSSMathMax,
        CSSMathClamp,
        CSSNumericArray,
        CSSUnparsedValue,
        CSSVariableReferenceValue,
    };
}

const Category = enum { number, percent, length, angle, time, frequency, resolution, flex };

const UnitInfo = struct {
    category: Category,
    // The unit's size in its category's canonical unit (px, deg, s, hz,
    // dppx); 0 for a unit that depends on context, like em.
    factor: f64 = 0,
};

fn absolute(category: Category, factor: f64) UnitInfo {
    return .{ .category = category, .factor = factor };
}

const relative_length: UnitInfo = .{ .category = .length };

const units = std.StaticStringMap(UnitInfo).initComptime(.{
    .{ "number", absolute(.number, 1) },
    .{ "percent", absolute(.percent, 1) },
    .{ "px", absolute(.length, 1) },
    .{ "cm", absolute(.length, 96.0 / 2.54) },
    .{ "mm", absolute(.length, 96.0 / 25.4) },
    .{ "q", absolute(.length, 96.0 / 101.6) },
    .{ "in", absolute(.length, 96) },
    .{ "pt", absolute(.length, 96.0 / 72.0) },
    .{ "pc", absolute(.length, 16) },
    .{ "em", relative_length },
    .{ "ex", relative_length },
    .{ "ch", relative_length },
    .{ "ic", relative_length },
    .{ "cap", relative_length },
    .{ "lh", relative_length },
    .{ "rem", relative_length },
    .{ "rex", relative_length },
    .{ "rch", relative_length },
    .{ "ric", relative_length },
    .{ "rcap", relative_length },
    .{ "rlh", relative_length },
    .{ "vw", relative_length },
    .{ "vh", relative_length },
    .{ "vi", relative_length },
    .{ "vb", relative_length },
    .{ "vmin", relative_length },
    .{ "vmax", relative_length },
    .{ "svw", relative_length },
    .{ "svh", relative_length },
    .{ "svi", relative_length },
    .{ "svb", relative_length },
    .{ "svmin", relative_length },
    .{ "svmax", relative_length },
    .{ "lvw", relative_length },
    .{ "lvh", relative_length },
    .{ "lvi", relative_length },
    .{ "lvb", relative_length },
    .{ "lvmin", relative_length },
    .{ "lvmax", relative_length },
    .{ "dvw", relative_length },
    .{ "dvh", relative_length },
    .{ "dvi", relative_length },
    .{ "dvb", relative_length },
    .{ "dvmin", relative_length },
    .{ "dvmax", relative_length },
    .{ "cqw", relative_length },
    .{ "cqh", relative_length },
    .{ "cqi", relative_length },
    .{ "cqb", relative_length },
    .{ "cqmin", relative_length },
    .{ "cqmax", relative_length },
    .{ "deg", absolute(.angle, 1) },
    .{ "rad", absolute(.angle, 180.0 / std.math.pi) },
    .{ "grad", absolute(.angle, 0.9) },
    .{ "turn", absolute(.angle, 360) },
    .{ "s", absolute(.time, 1) },
    .{ "ms", absolute(.time, 0.001) },
    .{ "hz", absolute(.frequency, 1) },
    .{ "khz", absolute(.frequency, 1000) },
    .{ "dppx", absolute(.resolution, 1) },
    .{ "x", absolute(.resolution, 1) },
    .{ "dpi", absolute(.resolution, 1.0 / 96.0) },
    .{ "dpcm", absolute(.resolution, 2.54 / 96.0) },
    .{ "fr", absolute(.flex, 1) },
});

// A unit as script spells it, case-insensitively, as its canonical static
// spelling; "%" is "percent".
fn lookupUnit(name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "%")) {
        return "percent";
    }
    var buf: [8]u8 = undefined;
    if (name.len > buf.len) {
        return null;
    }
    const lower = std.ascii.lowerString(&buf, name);
    const index = units.getIndex(lower) orelse return null;
    return units.keys()[index];
}

fn unitInfo(unit: []const u8) UnitInfo {
    return units.get(unit).?;
}

// value, in `from`, as a value in `to`; null when they don't convert.
fn convert(value: f64, from: []const u8, to: []const u8) ?f64 {
    if (std.mem.eql(u8, from, to)) {
        return value;
    }
    const a = unitInfo(from);
    const b = unitInfo(to);
    if (a.category != b.category or a.factor == 0 or b.factor == 0) {
        return null;
    }
    return value * a.factor / b.factor;
}

// https://drafts.css-houdini.org/css-typed-om/#numeric-typing
const Base = enum(u3) { length, angle, time, frequency, resolution, flex, percent };

const NumericType = struct {
    exponents: [7]i32 = @splat(0),
    hint: ?Base = null,

    fn ofUnit(unit: []const u8) NumericType {
        var t: NumericType = .{};
        const base: Base = switch (unitInfo(unit).category) {
            .number => return t,
            .percent => .percent,
            .length => .length,
            .angle => .angle,
            .time => .time,
            .frequency => .frequency,
            .resolution => .resolution,
            .flex => .flex,
        };
        t.exponents[@backingInt(base)] = 1;
        return t;
    }

    fn applyHint(self: *NumericType, hint: Base) void {
        const percent = @backingInt(Base.percent);
        self.exponents[@backingInt(hint)] += self.exponents[percent];
        if (hint != .percent) {
            self.exponents[percent] = 0;
        }
        self.hint = hint;
    }

    fn sameExponents(a: NumericType, b: NumericType) bool {
        return std.mem.eql(i32, &a.exponents, &b.exponents);
    }

    fn hasOtherThanPercent(self: NumericType) bool {
        for (self.exponents[0..6]) |e| {
            if (e != 0) return true;
        }
        return false;
    }

    fn add(a_in: NumericType, b_in: NumericType) ?NumericType {
        var a = a_in;
        var b = b_in;
        if (a.hint != null and b.hint != null and a.hint != b.hint) {
            return null;
        }
        if (a.hint) |h| {
            if (b.hint == null) b.applyHint(h);
        } else if (b.hint) |h| {
            a.applyHint(h);
        }
        if (sameExponents(a, b)) {
            return a;
        }
        const percent = @backingInt(Base.percent);
        const has_percent = a.exponents[percent] != 0 or b.exponents[percent] != 0;
        if (!has_percent or !(a.hasOtherThanPercent() or b.hasOtherThanPercent())) {
            return null;
        }
        for (0..6) |i| {
            const hint: Base = @fromBackingInt(@intCast(i));
            var ha = a;
            var hb = b;
            ha.applyHint(hint);
            hb.applyHint(hint);
            if (sameExponents(ha, hb)) {
                return ha;
            }
        }
        return null;
    }

    fn multiply(a_in: NumericType, b_in: NumericType) ?NumericType {
        var a = a_in;
        var b = b_in;
        if (a.hint != null and b.hint != null and a.hint != b.hint) {
            return null;
        }
        if (a.hint) |h| {
            if (b.hint == null) b.applyHint(h);
        } else if (b.hint) |h| {
            a.applyHint(h);
        }
        for (&a.exponents, b.exponents) |*x, y| {
            x.* += y;
        }
        return a;
    }

    fn invert(self: NumericType) NumericType {
        var t = self;
        for (&t.exponents) |*e| {
            e.* = -e.*;
        }
        return t;
    }

    // A CSSNumericType dictionary: members in lexicographic order.
    fn toJs(self: NumericType, exec: *const Execution) !js.Object {
        const obj = exec.js.local.?.newObject();
        const order = [_]struct { []const u8, ?Base }{
            .{ "angle", .angle },
            .{ "flex", .flex },
            .{ "frequency", .frequency },
            .{ "length", .length },
            .{ "percent", .percent },
            .{ "percentHint", null },
            .{ "resolution", .resolution },
            .{ "time", .time },
        };
        for (order) |entry| {
            if (entry[1]) |base| {
                const e = self.exponents[@backingInt(base)];
                if (e != 0) {
                    _ = try obj.set(entry[0], e, .{});
                }
            } else if (self.hint) |hint| {
                _ = try obj.set(entry[0], @tagName(hint), .{});
            }
        }
        return obj;
    }
};

// A number as Chrome serializes one in CSS: six significant digits, the
// way printf's %g writes them.
pub fn formatNumber(buf: *[64]u8, value: f64) []const u8 {
    if (value == 0) {
        return "0";
    }
    var sci_buf: [64]u8 = undefined;
    const sci = std.fmt.bufPrint(&sci_buf, "{e:.5}", .{value}) catch unreachable;
    const e_at = std.mem.findScalar(u8, sci, 'e').?;
    const exponent = std.fmt.parseInt(i32, sci[e_at + 1 ..], 10) catch unreachable;
    if (exponent < -4 or exponent >= 6) {
        const mantissa = trimZeros(sci[0..e_at]);
        const sign: u8 = if (exponent < 0) '-' else '+';
        return std.fmt.bufPrint(buf, "{s}e{c}{d:0>2}", .{ mantissa, sign, @abs(exponent) }) catch unreachable;
    }
    const fixed = switch (5 - exponent) {
        inline 0...9 => |decimals| std.fmt.bufPrint(buf, std.fmt.comptimePrint("{{d:.{d}}}", .{decimals}), .{value}) catch unreachable,
        else => unreachable,
    };
    return trimZeros(fixed);
}

fn trimZeros(text: []const u8) []const u8 {
    if (std.mem.findScalar(u8, text, '.') == null) {
        return text;
    }
    var end = text.len;
    while (text[end - 1] == '0') end -= 1;
    if (text[end - 1] == '.') end -= 1;
    return text[0..end];
}

const non_finite = "The provided double value is non-finite.";

fn finite(value: f64, exec: *const Execution) !f64 {
    if (!std.math.isFinite(value)) {
        return exec.js.fail(error.TypeError, non_finite, .{});
    }
    return value;
}

// CSSStyleValue
pub const CSSStyleValue = struct {
    _type: Type,
    // A value with no more specific interface keeps its text.
    _text: []const u8 = "",

    pub const Type = union(enum) {
        generic,
        numeric: *CSSNumericValue,
        keyword: *CSSKeywordValue,
        unparsed: *CSSUnparsedValue,
    };

    pub fn toString(self: *const CSSStyleValue, exec: *const Execution) ![]const u8 {
        var out: std.Io.Writer.Allocating = .init(exec.call_arena);
        switch (self._type) {
            .generic => return self._text,
            .keyword => |k| return k._value,
            .numeric => |n| try n.serialize(&out.writer, false, false),
            .unparsed => |u| try u.serialize(&out.writer),
        }
        return out.written();
    }

    fn parse(property: []const u8, css_text: []const u8, exec: *const Execution) !*CSSStyleValue {
        return parseValue(property, css_text, exec);
    }

    fn parseAll(property: []const u8, css_text: []const u8, exec: *const Execution) !js.Array {
        const value = try parseValue(property, css_text, exec);
        const list = exec.js.local.?.newArray(1);
        _ = try list.set(0, value, .{});
        return list;
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(CSSStyleValue);

        pub const Meta = struct {
            pub const name = "CSSStyleValue";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const toString = bridge.function(CSSStyleValue.toString, .{});
        pub const parse = bridge.function(CSSStyleValue.parse, .{ .static = true });
        pub const parseAll = bridge.function(CSSStyleValue.parseAll, .{ .static = true });
    };
};

// Keywords any property accepts.
const wide_keywords = [_][]const u8{ "inherit", "initial", "unset", "revert", "revert-layer" };

// Keywords a sizing property (one whose initial value is a length or auto)
// accepts; anything else bare is an error for those.
const sizing_keywords = [_][]const u8{ "auto", "none", "normal", "min-content", "max-content", "fit-content", "stretch", "thin", "medium", "thick", "xx-small", "x-small", "small", "large", "x-large", "xx-large", "xxx-large", "smaller", "larger", "contain", "cover" };

fn isOneOf(word: []const u8, comptime list: []const []const u8) bool {
    for (list) |item| {
        if (std.ascii.eqlIgnoreCase(word, item)) return true;
    }
    return false;
}

fn parseValue(property: []const u8, css_text: []const u8, exec: *const Execution) !*CSSStyleValue {
    return parseOrError(property, css_text, exec) catch |err| switch (err) {
        error.InvalidProperty => exec.js.fail(error.TypeError, "Invalid property name", .{}),
        error.InvalidValue => exec.js.fail(error.TypeError, "The value provided ('{s}') could not be parsed as a '{s}'.", .{ css_text, property }),
        else => |e| e,
    };
}

pub fn isPropertyName(property: []const u8) bool {
    if (std.mem.startsWith(u8, property, "--")) {
        return true;
    }
    var buf: [64]u8 = undefined;
    if (property.len > buf.len) {
        return false;
    }
    return properties.isKnown(std.ascii.lowerString(&buf, property));
}

// Whether `text` is a value `property` accepts, as far as we can tell.
pub fn isValidFor(property: []const u8, text: []const u8, exec: *const Execution) !bool {
    _ = parseOrError(property, text, exec) catch |err| switch (err) {
        error.InvalidProperty, error.InvalidValue => return false,
        else => |e| return e,
    };
    return true;
}

// What a style map hands out for a declaration's value: the value
// CSSStyleValue.parse would give, or a plain CSSStyleValue for text it can't
// type.
pub fn reify(property: []const u8, text: []const u8, exec: *const Execution) !*CSSStyleValue {
    return parseOrError(property, text, exec) catch |err| switch (err) {
        error.InvalidProperty, error.InvalidValue => exec._factory.create(CSSStyleValue{
            ._type = .generic,
            ._text = try exec.page_arena.dupe(u8, std.mem.trim(u8, text, &std.ascii.whitespace)),
        }),
        else => |e| e,
    };
}

// Properties that take a length and never a bare number other than 0.
const length_properties = [_][]const u8{ "width", "height", "min-width", "min-height", "max-width", "max-height", "inline-size", "block-size", "top", "right", "bottom", "left", "flex-basis" };

fn parseOrError(property: []const u8, css_text: []const u8, exec: *const Execution) !*CSSStyleValue {
    const text = std.mem.trim(u8, css_text, &std.ascii.whitespace);
    if (std.mem.startsWith(u8, property, "--")) {
        const unparsed = try newUnparsed(exec, try exec.page_arena.dupe(Segment, &.{.{ .text = try exec.page_arena.dupe(u8, text) }}));
        return unparsed._proto;
    }
    var buf: [64]u8 = undefined;
    if (property.len > buf.len) {
        return error.InvalidProperty;
    }
    const name = std.ascii.lowerString(&buf, property);
    const info = properties.get(name) orelse return error.InvalidProperty;
    if (!css_supports.declaration(exec.local_arena, name, text)) {
        return error.InvalidValue;
    }
    const length_only = isOneOf(name, &length_properties) or (if (info.initial) |initial| std.mem.endsWith(u8, initial, "px") else false);

    var scanner: Scanner = .{ .input = text };
    const first = scanner.next();
    const only = scanner.next() == .end;
    if (only) {
        switch (first) {
            .ident => |word| {
                const sizing = length_only or (if (info.initial) |initial| std.mem.eql(u8, initial, "auto") else false);
                if (isOneOf(word, &wide_keywords) or (sizing and isOneOf(word, &sizing_keywords))) {
                    const keyword = try newKeyword(exec, try std.ascii.allocLowerString(exec.page_arena, word));
                    return keyword._proto;
                }
                if (sizing) {
                    return error.InvalidValue;
                }
                // a value specific to the property, like a color name
                if (std.mem.find(u8, name, "color") == null) {
                    const keyword = try newKeyword(exec, try std.ascii.allocLowerString(exec.page_arena, word));
                    return keyword._proto;
                }
            },
            .number => |n| {
                if (length_only and n != 0) {
                    return error.InvalidValue;
                }
                const unit = try newUnit(exec, n, if (length_only) "px" else "number");
                return unit._proto;
            },
            .percentage, .dimension => {
                var p: Parser = .{ .scanner = .{ .input = text }, .exec = exec };
                if (p.parseSum()) |value| {
                    return value._proto;
                } else |_| {}
            },
            .function => |function| if (isMathFunction(function)) {
                var p: Parser = .{ .scanner = .{ .input = text }, .exec = exec };
                if (p.parseTop()) |value| {
                    return value._proto;
                } else |_| {}
            },
            else => {},
        }
    }
    const generic = try exec._factory.create(CSSStyleValue{ ._type = .generic, ._text = try exec.page_arena.dupe(u8, text) });
    return generic;
}

// CSSNumericValue
pub const CSSNumericValue = struct {
    pub const Proto = CSSStyleValue;
    _proto: *CSSStyleValue,
    _type: Type,

    pub const Type = union(enum) {
        unit: *CSSUnitValue,
        math: *CSSMathValue,
    };

    fn asUnit(self: *const CSSNumericValue) ?*CSSUnitValue {
        return switch (self._type) {
            .unit => |u| u,
            .math => null,
        };
    }

    fn mathKind(self: *const CSSNumericValue) ?CSSMathValue.Kind {
        return switch (self._type) {
            .unit => null,
            .math => |m| m._type,
        };
    }

    fn numericType(self: *const CSSNumericValue) ?NumericType {
        switch (self._type) {
            .unit => |u| return NumericType.ofUnit(u._unit),
            .math => |m| switch (m._type) {
                inline .sum, .min, .max => |list| {
                    var t = list._values._items[0].numericType() orelse return null;
                    for (list._values._items[1..]) |item| {
                        t = NumericType.add(t, item.numericType() orelse return null) orelse return null;
                    }
                    return t;
                },
                .product => |list| {
                    var t: NumericType = .{};
                    for (list._values._items) |item| {
                        t = NumericType.multiply(t, item.numericType() orelse return null) orelse return null;
                    }
                    return t;
                },
                .negate => |n| return n._value.numericType(),
                .invert => |n| return (n._value.numericType() orelse return null).invert(),
                .clamp => |c| {
                    const t = NumericType.add(c._lower.numericType() orelse return null, c._value.numericType() orelse return null) orelse return null;
                    return NumericType.add(t, c._upper.numericType() orelse return null);
                },
            },
        }
    }

    // https://drafts.css-houdini.org/css-typed-om/#serialize-a-cssmathvalue
    fn serialize(self: *const CSSNumericValue, w: *std.Io.Writer, nested: bool, paren_less: bool) !void {
        const math = switch (self._type) {
            .unit => |u| return u.serialize(w),
            .math => |m| m,
        };
        switch (math._type) {
            inline .min, .max => |list| {
                try w.writeAll(if (math._type == .min) "min(" else "max(");
                for (list._values._items, 0..) |item, i| {
                    if (i > 0) try w.writeAll(", ");
                    try item.serialize(w, true, true);
                }
                try w.writeAll(")");
            },
            .clamp => |c| {
                try w.writeAll("clamp(");
                try c._lower.serialize(w, true, true);
                try w.writeAll(", ");
                try c._value.serialize(w, true, true);
                try w.writeAll(", ");
                try c._upper.serialize(w, true, true);
                try w.writeAll(")");
            },
            inline .sum, .product => |list| {
                try open(w, nested, paren_less);
                const is_sum = math._type == .sum;
                for (list._values._items, 0..) |item, i| {
                    if (i == 0) {
                        try item.serialize(w, true, false);
                        continue;
                    }
                    // Chrome writes a negative term of a sum as a subtraction
                    if (is_sum) {
                        if (item.asUnit()) |u| {
                            if (u._value < 0) {
                                try w.writeAll(" - ");
                                const positive: CSSUnitValue = .{ ._proto = undefined, ._value = -u._value, ._unit = u._unit };
                                try positive.serialize(w);
                                continue;
                            }
                        }
                    }
                    const inverse = if (is_sum) item.mathKind() == .negate else item.mathKind() == .invert;
                    if (inverse) {
                        try w.writeAll(if (is_sum) " - " else " / ");
                        const inner = switch (item._type.math._type) {
                            .negate => |n| n._value,
                            .invert => |n| n._value,
                            else => unreachable,
                        };
                        try inner.serialize(w, true, false);
                    } else {
                        try w.writeAll(if (is_sum) " + " else " * ");
                        try item.serialize(w, true, false);
                    }
                }
                if (!paren_less) try w.writeAll(")");
            },
            inline .negate, .invert => |n| {
                try open(w, nested, paren_less);
                try w.writeAll(if (math._type == .negate) "-" else "1 / ");
                try n._value.serialize(w, true, false);
                if (!paren_less) try w.writeAll(")");
            },
        }
    }

    fn open(w: *std.Io.Writer, nested: bool, paren_less: bool) !void {
        if (paren_less) return;
        try w.writeAll(if (nested) "(" else "calc(");
    }

    fn equalTo(self: *const CSSNumericValue, other: *const CSSNumericValue) bool {
        switch (self._type) {
            .unit => |a| {
                const b = other.asUnit() orelse return false;
                return a._value == b._value and std.mem.eql(u8, a._unit, b._unit);
            },
            .math => |a| {
                const b = switch (other._type) {
                    .unit => return false,
                    .math => |m| m,
                };
                if (std.meta.activeTag(a._type) != std.meta.activeTag(b._type)) {
                    return false;
                }
                switch (a._type) {
                    inline .sum, .product, .min, .max => |list| {
                        const other_items = switch (b._type) {
                            inline .sum, .product, .min, .max => |l| l._values._items,
                            else => unreachable,
                        };
                        if (list._values._items.len != other_items.len) return false;
                        for (list._values._items, other_items) |x, y| {
                            if (!x.equalTo(y)) return false;
                        }
                        return true;
                    },
                    inline .negate, .invert => |n| {
                        const other_value = switch (b._type) {
                            inline .negate, .invert => |o| o._value,
                            else => unreachable,
                        };
                        return n._value.equalTo(other_value);
                    },
                    .clamp => |c| {
                        const d = b._type.clamp;
                        return c._lower.equalTo(d._lower) and c._value.equalTo(d._value) and c._upper.equalTo(d._upper);
                    },
                }
            },
        }
    }

    // https://drafts.css-houdini.org/css-typed-om/#create-a-sum-value
    const Term = struct {
        value: f64,
        // canonical unit -> power; empty for a plain number
        unit: ?[]const u8 = null,
        power: i32 = 0,
    };

    fn sumValue(self: *const CSSNumericValue, exec: *const Execution) !?[]Term {
        const arena = exec.call_arena;
        switch (self._type) {
            .unit => |u| {
                const info = unitInfo(u._unit);
                if (info.category == .number) {
                    return try arena.dupe(Term, &.{.{ .value = u._value }});
                }
                // convert to the canonical unit when there is one
                const canonical: []const u8 = switch (info.category) {
                    .length => "px",
                    .angle => "deg",
                    .time => "s",
                    .frequency => "hz",
                    .resolution => "dppx",
                    else => u._unit,
                };
                if (info.factor != 0) {
                    return try arena.dupe(Term, &.{.{ .value = u._value * info.factor, .unit = canonical, .power = 1 }});
                }
                return try arena.dupe(Term, &.{.{ .value = u._value, .unit = u._unit, .power = 1 }});
            },
            .math => |m| switch (m._type) {
                .sum => |list| {
                    var terms: std.ArrayList(Term) = .empty;
                    for (list._values._items) |item| {
                        const terms_of = try item.sumValue(exec) orelse return null;
                        outer: for (terms_of) |term| {
                            for (terms.items) |*existing| {
                                if (sameUnit(existing.*, term)) {
                                    existing.value += term.value;
                                    continue :outer;
                                }
                            }
                            try terms.append(arena, term);
                        }
                    }
                    return terms.items;
                },
                .negate => |n| {
                    const terms_of = try n._value.sumValue(exec) orelse return null;
                    for (terms_of) |*term| term.value = -term.value;
                    return terms_of;
                },
                .product => |list| {
                    var acc = try arena.dupe(Term, &.{.{ .value = 1 }});
                    for (list._values._items) |item| {
                        const terms_of = try item.sumValue(exec) orelse return null;
                        var next: std.ArrayList(Term) = .empty;
                        for (acc) |a| {
                            for (terms_of) |b| {
                                const term = multiplyTerms(a, b) orelse return null;
                                try next.append(arena, term);
                            }
                        }
                        acc = next.items;
                    }
                    return acc;
                },
                .invert => |n| {
                    const terms_of = try n._value.sumValue(exec) orelse return null;
                    if (terms_of.len != 1) return null;
                    terms_of[0].value = 1 / terms_of[0].value;
                    terms_of[0].power = -terms_of[0].power;
                    return terms_of;
                },
                inline .min, .max => |list| {
                    var best: ?Term = null;
                    for (list._values._items) |item| {
                        const terms_of = try item.sumValue(exec) orelse return null;
                        if (terms_of.len != 1) return null;
                        if (best) |b| {
                            if (!sameUnit(b, terms_of[0])) return null;
                            const pick = if (m._type == .min) terms_of[0].value < b.value else terms_of[0].value > b.value;
                            if (pick) best = terms_of[0];
                        } else {
                            best = terms_of[0];
                        }
                    }
                    return try arena.dupe(Term, &.{best.?});
                },
                .clamp => |c| {
                    const lower = try c._lower.sumValue(exec) orelse return null;
                    const value = try c._value.sumValue(exec) orelse return null;
                    const upper = try c._upper.sumValue(exec) orelse return null;
                    if (lower.len != 1 or value.len != 1 or upper.len != 1) return null;
                    if (!sameUnit(lower[0], value[0]) or !sameUnit(value[0], upper[0])) return null;
                    var result = value[0];
                    result.value = @max(lower[0].value, @min(value[0].value, upper[0].value));
                    return try arena.dupe(Term, &.{result});
                },
            },
        }
    }

    fn sameUnit(a: Term, b: Term) bool {
        if (a.unit == null or b.unit == null) {
            return a.unit == null and b.unit == null;
        }
        return a.power == b.power and std.mem.eql(u8, a.unit.?, b.unit.?);
    }

    fn multiplyTerms(a: Term, b: Term) ?Term {
        if (a.unit == null) return .{ .value = a.value * b.value, .unit = b.unit, .power = b.power };
        if (b.unit == null) return .{ .value = a.value * b.value, .unit = a.unit, .power = a.power };
        if (!std.mem.eql(u8, a.unit.?, b.unit.?)) return null;
        const power = a.power + b.power;
        if (power == 0) return .{ .value = a.value * b.value };
        return .{ .value = a.value * b.value, .unit = a.unit, .power = power };
    }

    // A term as a CSSUnitValue in `unit`, or null.
    fn termIn(term: Term, unit: []const u8) ?f64 {
        if (term.unit == null) {
            return if (std.mem.eql(u8, unit, "number")) term.value else null;
        }
        if (term.power != 1) return null;
        return convert(term.value, term.unit.?, unit);
    }

    fn add(self: *CSSNumericValue, args: js.Variadic(js.Value), exec: *const Execution) !*CSSNumericValue {
        return combine(.sum, self, try rectifyAll(args.values, exec), exec);
    }

    fn sub(self: *CSSNumericValue, args: js.Variadic(js.Value), exec: *const Execution) !*CSSNumericValue {
        const values = try rectifyAll(args.values, exec);
        for (values) |*v| v.* = try negate(v.*, exec);
        return combine(.sum, self, values, exec);
    }

    fn mul(self: *CSSNumericValue, args: js.Variadic(js.Value), exec: *const Execution) !*CSSNumericValue {
        return combine(.product, self, try rectifyAll(args.values, exec), exec);
    }

    fn div(self: *CSSNumericValue, args: js.Variadic(js.Value), exec: *const Execution) !*CSSNumericValue {
        const values = try rectifyAll(args.values, exec);
        for (values) |*v| v.* = try invert(v.*, exec);
        return combine(.product, self, values, exec);
    }

    fn min(self: *CSSNumericValue, args: js.Variadic(js.Value), exec: *const Execution) !*CSSNumericValue {
        return combine(.min, self, try rectifyAll(args.values, exec), exec);
    }

    fn max(self: *CSSNumericValue, args: js.Variadic(js.Value), exec: *const Execution) !*CSSNumericValue {
        return combine(.max, self, try rectifyAll(args.values, exec), exec);
    }

    fn equals(self: *CSSNumericValue, args: js.Variadic(js.Value), exec: *const Execution) !bool {
        for (try rectifyAll(args.values, exec)) |v| {
            if (!self.equalTo(v)) return false;
        }
        return true;
    }

    fn to(self: *CSSNumericValue, unit_name: []const u8, exec: *const Execution) !*CSSNumericValue {
        const unit = lookupUnit(unit_name) orelse return exec.js.fail(error.SyntaxError, "Invalid unit for conversion", .{});
        const cannot = "Cannot convert to {s}";
        const terms = try self.sumValue(exec) orelse return exec.js.fail(error.TypeError, cannot, .{unit_name});
        if (terms.len != 1) {
            return exec.js.fail(error.TypeError, cannot, .{unit_name});
        }
        const value = termIn(terms[0], unit) orelse return exec.js.fail(error.TypeError, cannot, .{unit_name});
        return newUnit(exec, value, unit);
    }

    fn toSum(self: *CSSNumericValue, unit_names: js.Variadic([]const u8), exec: *const Execution) !*CSSNumericValue {
        const arena = exec.call_arena;
        const wanted = try arena.alloc([]const u8, unit_names.values.len);
        for (unit_names.values, wanted) |name, *unit| {
            unit.* = lookupUnit(name) orelse return exec.js.fail(error.SyntaxError, "Invalid unit for conversion", .{});
        }
        const fail_message = "Failed to convert to the given units";
        const terms = try self.sumValue(exec) orelse return exec.js.fail(error.TypeError, fail_message, .{});
        for (terms) |term| {
            if (term.unit != null and term.power != 1) {
                return exec.js.fail(error.TypeError, fail_message, .{});
            }
        }
        var items: std.ArrayList(*CSSNumericValue) = .empty;
        if (wanted.len == 0) {
            const Sort = struct {
                fn lessThan(_: void, a: Term, b: Term) bool {
                    return std.mem.lessThan(u8, a.unit orelse "number", b.unit orelse "number");
                }
            };
            std.mem.sort(Term, terms, {}, Sort.lessThan);
            for (terms) |term| {
                try items.append(exec.page_arena, try newUnit(exec, term.value, term.unit orelse "number"));
            }
        } else {
            const used = try arena.alloc(bool, terms.len);
            @memset(used, false);
            for (wanted) |unit| {
                var total: f64 = 0;
                for (terms, used) |term, *u| {
                    if (u.*) continue;
                    if (termIn(term, unit)) |v| {
                        total += v;
                        u.* = true;
                    }
                }
                try items.append(exec.page_arena, try newUnit(exec, total, unit));
            }
            for (used) |u| {
                if (!u) return exec.js.fail(error.TypeError, fail_message, .{});
            }
        }
        const sum = try newList(exec, .sum, items.items);
        return sum._proto._proto;
    }

    fn getType(self: *CSSNumericValue, exec: *const Execution) !js.Object {
        const t = self.numericType() orelse NumericType{};
        return t.toJs(exec);
    }

    fn parseStatic(css_text: []const u8, exec: *const Execution) !*CSSNumericValue {
        var p: Parser = .{ .scanner = .{ .input = css_text }, .exec = exec };
        return p.parseTop() catch |err| switch (err) {
            error.Syntax => exec.js.fail(error.SyntaxError, "Invalid math expression", .{}),
            else => |e| e,
        };
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(CSSNumericValue);

        pub const Meta = struct {
            pub const name = "CSSNumericValue";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const add = bridge.function(CSSNumericValue.add, .{});
        pub const div = bridge.function(CSSNumericValue.div, .{});
        pub const equals = bridge.function(CSSNumericValue.equals, .{});
        pub const max = bridge.function(CSSNumericValue.max, .{});
        pub const min = bridge.function(CSSNumericValue.min, .{});
        pub const mul = bridge.function(CSSNumericValue.mul, .{});
        pub const sub = bridge.function(CSSNumericValue.sub, .{});
        pub const to = bridge.function(CSSNumericValue.to, .{});
        pub const toSum = bridge.function(CSSNumericValue.toSum, .{});
        pub const @"type" = bridge.function(CSSNumericValue.getType, .{});
        pub const parse = bridge.function(CSSNumericValue.parseStatic, .{ .static = true });
    };
};

// A CSSNumberish: a number is a CSSUnitValue in "number".
fn rectify(value: js.Value, exec: *const Execution) !*CSSNumericValue {
    if (value.isObject()) {
        if (value.toZig(*CSSNumericValue)) |numeric| {
            return numeric;
        } else |_| {}
    }
    return newUnit(exec, try finite(try value.toF64(), exec), "number");
}

fn rectifyAll(values: []const js.Value, exec: *const Execution) ![]*CSSNumericValue {
    const out = try exec.page_arena.alloc(*CSSNumericValue, values.len);
    for (values, out) |v, *o| {
        o.* = try rectify(v, exec);
    }
    return out;
}

fn negate(value: *CSSNumericValue, exec: *const Execution) !*CSSNumericValue {
    if (value.asUnit()) |u| {
        return newUnit(exec, -u._value, u._unit);
    }
    if (value._type.math._type == .negate) {
        return value._type.math._type.negate._value;
    }
    const n = try newMath(exec, .negate, CSSMathNegate{ ._proto = undefined, ._value = value });
    return n._proto._proto;
}

fn invert(value: *CSSNumericValue, exec: *const Execution) !*CSSNumericValue {
    if (value.asUnit()) |u| {
        if (std.mem.eql(u8, u._unit, "number")) {
            if (u._value == 0) {
                return exec.js.fail(error.RangeError, "Can't divide-by-zero", .{});
            }
            return newUnit(exec, 1 / u._value, "number");
        }
    } else if (value._type.math._type == .invert) {
        return value._type.math._type.invert._value;
    }
    const n = try newMath(exec, .invert, CSSMathInvert{ ._proto = undefined, ._value = value });
    return n._proto._proto;
}

// add, mul, min and max: this and the arguments as one value.
fn combine(comptime kind: CSSMathValue.Kind, self: *CSSNumericValue, args: []*CSSNumericValue, exec: *const Execution) !*CSSNumericValue {
    var values: std.ArrayList(*CSSNumericValue) = .empty;
    if (self.mathKind() == kind) {
        try values.appendSlice(exec.page_arena, switch (self._type.math._type) {
            inline .sum, .product, .min, .max => |list| list._values._items,
            else => unreachable,
        });
    } else {
        try values.append(exec.page_arena, self);
    }
    try values.appendSlice(exec.page_arena, args);
    const items = values.items;

    all_units: {
        const first = items[0].asUnit() orelse break :all_units;
        for (items[1..]) |item| {
            _ = item.asUnit() orelse break :all_units;
        }
        switch (kind) {
            .sum, .min, .max => {
                var result = first._value;
                for (items[1..]) |item| {
                    const u = item.asUnit().?;
                    if (!std.mem.eql(u8, u._unit, first._unit)) break :all_units;
                    result = switch (kind) {
                        .sum => result + u._value,
                        .min => @min(result, u._value),
                        .max => @max(result, u._value),
                        else => unreachable,
                    };
                }
                return newUnit(exec, result, first._unit);
            },
            .product => {
                var result: f64 = 1;
                var unit: []const u8 = "number";
                for (items) |item| {
                    const u = item.asUnit().?;
                    result *= u._value;
                    if (std.mem.eql(u8, u._unit, "number")) continue;
                    if (!std.mem.eql(u8, unit, "number")) break :all_units;
                    unit = u._unit;
                }
                return newUnit(exec, result, unit);
            },
            else => unreachable,
        }
    }

    try checkTypes(kind, items, exec);
    const list = try newList(exec, kind, items);
    return list._proto._proto;
}

fn checkTypes(comptime kind: CSSMathValue.Kind, items: []const *CSSNumericValue, exec: *const Execution) !void {
    const incompatible = "Incompatible types";
    var t = items[0].numericType() orelse return exec.js.fail(error.TypeError, incompatible, .{});
    for (items[1..]) |item| {
        const next = item.numericType() orelse return exec.js.fail(error.TypeError, incompatible, .{});
        t = (if (kind == .product) NumericType.multiply(t, next) else NumericType.add(t, next)) orelse {
            return exec.js.fail(error.TypeError, incompatible, .{});
        };
    }
}

fn newUnit(exec: *const Execution, value: f64, unit: []const u8) !*CSSNumericValue {
    const leaf = try exec._factory.chained(.{
        CSSStyleValue{ ._type = undefined },
        CSSNumericValue{ ._proto = undefined, ._type = undefined },
        CSSUnitValue{ ._proto = undefined, ._value = value, ._unit = unit },
    });
    const numeric = leaf._proto;
    numeric._type = .{ .unit = leaf };
    numeric._proto._type = .{ .numeric = numeric };
    return numeric;
}

fn newMath(exec: *const Execution, comptime kind: CSSMathValue.Kind, leaf_value: anytype) !*@TypeOf(leaf_value) {
    const leaf = try exec._factory.chained(.{
        CSSStyleValue{ ._type = undefined },
        CSSNumericValue{ ._proto = undefined, ._type = undefined },
        CSSMathValue{ ._proto = undefined, ._type = undefined },
        leaf_value,
    });
    const math = leaf._proto;
    math._type = @unionInit(CSSMathValue.Type, @tagName(kind), leaf);
    math._proto._type = .{ .math = math };
    math._proto._proto._type = .{ .numeric = math._proto };
    return leaf;
}

fn newList(exec: *const Execution, comptime kind: CSSMathValue.Kind, items: []const *CSSNumericValue) !*MathList(kind) {
    const array = try exec._factory.create(CSSNumericArray{ ._items = items });
    return newMath(exec, kind, MathList(kind){ ._proto = undefined, ._values = array });
}

pub const CSSUnitValue = struct {
    pub const Proto = CSSNumericValue;
    _proto: *CSSNumericValue,
    _value: f64,
    _unit: []const u8,

    fn constructor(value: f64, unit_name: []const u8, exec: *const Execution) !*CSSUnitValue {
        const v = try finite(value, exec);
        const unit = lookupUnit(unit_name) orelse return exec.js.fail(error.TypeError, "Invalid unit: {s}", .{unit_name});
        const numeric = try newUnit(exec, v, unit);
        return numeric._type.unit;
    }

    fn serialize(self: *const CSSUnitValue, w: *std.Io.Writer) !void {
        var buf: [64]u8 = undefined;
        try w.writeAll(formatNumber(&buf, self._value));
        if (std.mem.eql(u8, self._unit, "number")) {
            return;
        }
        try w.writeAll(if (std.mem.eql(u8, self._unit, "percent")) "%" else self._unit);
    }

    fn getValue(self: *const CSSUnitValue) f64 {
        return self._value;
    }

    fn setValue(self: *CSSUnitValue, value: f64, exec: *const Execution) !void {
        self._value = try finite(value, exec);
    }

    fn getUnit(self: *const CSSUnitValue) []const u8 {
        return self._unit;
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(CSSUnitValue);

        pub const Meta = struct {
            pub const name = "CSSUnitValue";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const constructor = bridge.constructor(CSSUnitValue.constructor, .{});
        pub const value = bridge.accessor(CSSUnitValue.getValue, CSSUnitValue.setValue, .{});
        pub const unit = bridge.accessor(CSSUnitValue.getUnit, null, .{});
    };
};

// CSS.px() and the other factories.
pub fn unitFactory(comptime unit: []const u8) fn (f64, *const Execution) anyerror!*CSSNumericValue {
    return struct {
        fn make(value: f64, exec: *const Execution) anyerror!*CSSNumericValue {
            return newUnit(exec, try finite(value, exec), unit);
        }
    }.make;
}

pub const CSSKeywordValue = struct {
    pub const Proto = CSSStyleValue;
    _proto: *CSSStyleValue,
    _value: []const u8,

    const empty = "CSSKeywordValue does not support empty strings";

    fn constructor(value: []const u8, exec: *const Execution) !*CSSKeywordValue {
        if (value.len == 0) {
            return exec.js.fail(error.TypeError, empty, .{});
        }
        return newKeyword(exec, try exec.page_arena.dupe(u8, value));
    }

    fn getValue(self: *const CSSKeywordValue) []const u8 {
        return self._value;
    }

    fn setValue(self: *CSSKeywordValue, value: []const u8, exec: *const Execution) !void {
        if (value.len == 0) {
            return exec.js.fail(error.TypeError, empty, .{});
        }
        self._value = try exec.page_arena.dupe(u8, value);
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(CSSKeywordValue);

        pub const Meta = struct {
            pub const name = "CSSKeywordValue";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const constructor = bridge.constructor(CSSKeywordValue.constructor, .{});
        pub const value = bridge.accessor(CSSKeywordValue.getValue, CSSKeywordValue.setValue, .{});
    };
};

fn newKeyword(exec: *const Execution, value: []const u8) !*CSSKeywordValue {
    const leaf = try exec._factory.chained(.{
        CSSStyleValue{ ._type = undefined },
        CSSKeywordValue{ ._proto = undefined, ._value = value },
    });
    leaf._proto._type = .{ .keyword = leaf };
    return leaf;
}

pub const CSSMathValue = struct {
    pub const Proto = CSSNumericValue;
    _proto: *CSSNumericValue,
    _type: Type,

    pub const Kind = enum { sum, product, negate, invert, min, max, clamp };

    pub const Type = union(Kind) {
        sum: *CSSMathSum,
        product: *CSSMathProduct,
        negate: *CSSMathNegate,
        invert: *CSSMathInvert,
        min: *CSSMathMin,
        max: *CSSMathMax,
        clamp: *CSSMathClamp,
    };

    fn getOperator(self: *const CSSMathValue) []const u8 {
        return @tagName(self._type);
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(CSSMathValue);

        pub const Meta = struct {
            pub const name = "CSSMathValue";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const operator = bridge.accessor(CSSMathValue.getOperator, null, .{});
    };
};

fn MathList(comptime kind: CSSMathValue.Kind) type {
    return struct {
        pub const Proto = CSSMathValue;
        _proto: *CSSMathValue,
        _values: *CSSNumericArray,

        const Self = @This();

        fn constructor(args: js.Variadic(js.Value), exec: *const Execution) !*Self {
            if (args.values.len == 0) {
                return exec.js.fail(error.SyntaxError, "Arguments can't be empty", .{});
            }
            const items = try rectifyAll(args.values, exec);
            try checkTypes(kind, items, exec);
            return newList(exec, kind, items);
        }

        fn getValues(self: *const Self) *CSSNumericArray {
            return self._values;
        }

        pub const JsApi = struct {
            pub const bridge = js.Bridge(Self);

            pub const Meta = struct {
                pub const name = switch (kind) {
                    .sum => "CSSMathSum",
                    .product => "CSSMathProduct",
                    .min => "CSSMathMin",
                    .max => "CSSMathMax",
                    else => unreachable,
                };
                pub var class_id: bridge.ClassId = undefined;
            };

            pub const constructor = bridge.constructor(Self.constructor, .{});
            pub const values = bridge.accessor(Self.getValues, null, .{});
        };
    };
}

pub const CSSMathSum = MathList(.sum);
pub const CSSMathProduct = MathList(.product);
pub const CSSMathMin = MathList(.min);
pub const CSSMathMax = MathList(.max);

fn MathUnary(comptime kind: CSSMathValue.Kind) type {
    return struct {
        pub const Proto = CSSMathValue;
        _proto: *CSSMathValue,
        _value: *CSSNumericValue,

        const Self = @This();

        fn constructor(arg: js.Value, exec: *const Execution) !*Self {
            return newMath(exec, kind, Self{ ._proto = undefined, ._value = try rectify(arg, exec) });
        }

        fn getValue(self: *const Self) *CSSNumericValue {
            return self._value;
        }

        pub const JsApi = struct {
            pub const bridge = js.Bridge(Self);

            pub const Meta = struct {
                pub const name = if (kind == .negate) "CSSMathNegate" else "CSSMathInvert";
                pub var class_id: bridge.ClassId = undefined;
            };

            pub const constructor = bridge.constructor(Self.constructor, .{});
            pub const value = bridge.accessor(Self.getValue, null, .{});
        };
    };
}

pub const CSSMathNegate = MathUnary(.negate);
pub const CSSMathInvert = MathUnary(.invert);

pub const CSSMathClamp = struct {
    pub const Proto = CSSMathValue;
    _proto: *CSSMathValue,
    _lower: *CSSNumericValue,
    _value: *CSSNumericValue,
    _upper: *CSSNumericValue,

    fn constructor(lower: js.Value, value: js.Value, upper: js.Value, exec: *const Execution) !*CSSMathClamp {
        const items = [_]*CSSNumericValue{ try rectify(lower, exec), try rectify(value, exec), try rectify(upper, exec) };
        try checkTypes(.clamp, &items, exec);
        return newMath(exec, .clamp, CSSMathClamp{ ._proto = undefined, ._lower = items[0], ._value = items[1], ._upper = items[2] });
    }

    fn getLower(self: *const CSSMathClamp) *CSSNumericValue {
        return self._lower;
    }

    fn getValue(self: *const CSSMathClamp) *CSSNumericValue {
        return self._value;
    }

    fn getUpper(self: *const CSSMathClamp) *CSSNumericValue {
        return self._upper;
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(CSSMathClamp);

        pub const Meta = struct {
            pub const name = "CSSMathClamp";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const constructor = bridge.constructor(CSSMathClamp.constructor, .{});
        pub const lower = bridge.accessor(CSSMathClamp.getLower, null, .{});
        pub const value = bridge.accessor(CSSMathClamp.getValue, null, .{});
        pub const upper = bridge.accessor(CSSMathClamp.getUpper, null, .{});
    };
};

// The values of a sum, product, min or max: read-only and live.
pub const CSSNumericArray = struct {
    _items: []const *CSSNumericValue,

    fn getLength(self: *const CSSNumericArray) u32 {
        return @intCast(self._items.len);
    }

    fn indexedGet(self: *const CSSNumericArray, index: u32) !*CSSNumericValue {
        if (index >= self._items.len) {
            return error.NotHandled;
        }
        return self._items[index];
    }

    fn getIndexes(self: *const CSSNumericArray, exec: *const Execution) !js.Array {
        const local = exec.js.local.?;
        const list = local.newArray(@intCast(self._items.len));
        for (0..self._items.len) |i| {
            _ = try list.set(@intCast(i), @as(u32, @intCast(i)), .{});
        }
        return list;
    }

    // keys(), values() and entries() are the array iterators over the
    // items.
    fn iterate(self: *const CSSNumericArray, comptime method: []const u8, exec: *const Execution) !js.Value {
        const local = exec.js.local.?;
        const list = local.newArray(@intCast(self._items.len));
        for (self._items, 0..) |item, i| {
            _ = try list.set(@intCast(i), item, .{});
        }
        const function = try list.toObject().getFunction(method) orelse return error.TypeError;
        return function.callWithThisRethrow(js.Value, list, .{});
    }

    fn keys(self: *const CSSNumericArray, exec: *const Execution) !js.Value {
        return self.iterate("keys", exec);
    }

    fn values(self: *const CSSNumericArray, exec: *const Execution) !js.Value {
        return self.iterate("values", exec);
    }

    fn entries(self: *const CSSNumericArray, exec: *const Execution) !js.Value {
        return self.iterate("entries", exec);
    }

    fn forEach(self: *CSSNumericArray, callback: js.Function, this_arg: ?js.Value) !void {
        for (self._items, 0..) |item, i| {
            if (this_arg) |this| {
                try callback.callWithThisRethrow(void, this, .{ item, @as(u32, @intCast(i)), self });
            } else {
                try callback.callRethrow(void, .{ item, @as(u32, @intCast(i)), self });
            }
        }
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(CSSNumericArray);

        pub const Meta = struct {
            pub const name = "CSSNumericArray";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const entries = bridge.function(CSSNumericArray.entries, .{});
        pub const keys = bridge.function(CSSNumericArray.keys, .{});
        pub const values = bridge.function(CSSNumericArray.values, .{});
        pub const forEach = bridge.function(CSSNumericArray.forEach, .{});
        pub const length = bridge.accessor(CSSNumericArray.getLength, null, .{});
        pub const @"[]" = bridge.indexed(CSSNumericArray.indexedGet, getIndexes, .{ .null_as_undefined = true });
        pub const symbol_iterator = bridge.iterator(CSSNumericArray.values, .{});
    };
};

const Segment = union(enum) {
    text: []const u8,
    variable: *CSSVariableReferenceValue,
};

pub const CSSUnparsedValue = struct {
    pub const Proto = CSSStyleValue;
    _proto: *CSSStyleValue,
    _segments: []Segment,

    fn toSegments(members: js.Value, exec: *const Execution) ![]Segment {
        if (!members.isObject()) {
            return exec.js.fail(error.TypeError, "The provided value cannot be converted to a sequence.", .{});
        }
        const list = try members.toZig([]js.Value);
        const segments = try exec.page_arena.alloc(Segment, list.len);
        for (list, segments) |item, *segment| {
            segment.* = try toSegment(item, exec);
        }
        return segments;
    }

    fn toSegment(item: js.Value, exec: *const Execution) !Segment {
        if (item.isObject()) {
            if (item.toZig(*CSSVariableReferenceValue)) |variable| {
                return .{ .variable = variable };
            } else |_| {}
        }
        return .{ .text = try exec.page_arena.dupe(u8, try item.toStringSlice()) };
    }

    fn constructor(members: js.Value, exec: *const Execution) !*CSSUnparsedValue {
        return newUnparsed(exec, try toSegments(members, exec));
    }

    fn serialize(self: *const CSSUnparsedValue, w: *std.Io.Writer) anyerror!void {
        for (self._segments) |segment| switch (segment) {
            .text => |text| try w.writeAll(text),
            .variable => |v| try v.serialize(w),
        };
    }

    fn getLength(self: *const CSSUnparsedValue) u32 {
        return @intCast(self._segments.len);
    }

    fn indexedGet(self: *const CSSUnparsedValue, index: u32, exec: *const Execution) !js.Value {
        if (index >= self._segments.len) {
            return error.NotHandled;
        }
        const local = exec.js.local.?;
        return switch (self._segments[index]) {
            .text => |text| local.zigValueToJs(text, .{}),
            .variable => |v| local.zigValueToJs(v, .{}),
        };
    }

    fn indexedSet(self: *CSSUnparsedValue, index: u32, value: js.Value, exec: *const Execution) !void {
        if (index > self._segments.len) {
            return exec.js.fail(error.RangeError, "Index {d} exceeds index range for unparsed segments.", .{index});
        }
        const segment = try toSegment(value, exec);
        if (index == self._segments.len) {
            const grown = try exec.page_arena.alloc(Segment, self._segments.len + 1);
            @memcpy(grown[0..self._segments.len], self._segments);
            grown[index] = segment;
            self._segments = grown;
        } else {
            self._segments[index] = segment;
        }
    }

    fn getIndexes(self: *const CSSUnparsedValue, exec: *const Execution) !js.Array {
        const list = exec.js.local.?.newArray(@intCast(self._segments.len));
        for (0..self._segments.len) |i| {
            _ = try list.set(@intCast(i), @as(u32, @intCast(i)), .{});
        }
        return list;
    }

    fn iterate(self: *const CSSUnparsedValue, comptime method: []const u8, exec: *const Execution) !js.Value {
        const local = exec.js.local.?;
        const list = local.newArray(@intCast(self._segments.len));
        for (0..self._segments.len) |i| {
            _ = try list.set(@intCast(i), try self.indexedGet(@intCast(i), exec), .{});
        }
        const function = try list.toObject().getFunction(method) orelse return error.TypeError;
        return function.callWithThisRethrow(js.Value, list, .{});
    }

    fn keys(self: *const CSSUnparsedValue, exec: *const Execution) !js.Value {
        return self.iterate("keys", exec);
    }

    fn values(self: *const CSSUnparsedValue, exec: *const Execution) !js.Value {
        return self.iterate("values", exec);
    }

    fn entries(self: *const CSSUnparsedValue, exec: *const Execution) !js.Value {
        return self.iterate("entries", exec);
    }

    fn forEach(self: *CSSUnparsedValue, callback: js.Function, this_arg: ?js.Value, exec: *const Execution) !void {
        for (0..self._segments.len) |i| {
            const item = try self.indexedGet(@intCast(i), exec);
            if (this_arg) |this| {
                try callback.callWithThisRethrow(void, this, .{ item, @as(u32, @intCast(i)), self });
            } else {
                try callback.callRethrow(void, .{ item, @as(u32, @intCast(i)), self });
            }
        }
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(CSSUnparsedValue);

        pub const Meta = struct {
            pub const name = "CSSUnparsedValue";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const constructor = bridge.constructor(CSSUnparsedValue.constructor, .{});
        pub const entries = bridge.function(CSSUnparsedValue.entries, .{});
        pub const keys = bridge.function(CSSUnparsedValue.keys, .{});
        pub const values = bridge.function(CSSUnparsedValue.values, .{});
        pub const forEach = bridge.function(CSSUnparsedValue.forEach, .{});
        pub const length = bridge.accessor(CSSUnparsedValue.getLength, null, .{});
        pub const @"[]" = bridge.indexedReadWrite(CSSUnparsedValue.indexedGet, CSSUnparsedValue.indexedSet, null, null, getIndexes, .{ .null_as_undefined = true });
        pub const symbol_iterator = bridge.iterator(CSSUnparsedValue.values, .{});
    };
};

fn newUnparsed(exec: *const Execution, segments: []Segment) !*CSSUnparsedValue {
    const leaf = try exec._factory.chained(.{
        CSSStyleValue{ ._type = undefined },
        CSSUnparsedValue{ ._proto = undefined, ._segments = segments },
    });
    leaf._proto._type = .{ .unparsed = leaf };
    return leaf;
}

pub const CSSVariableReferenceValue = struct {
    _variable: []const u8,
    _fallback: ?*CSSUnparsedValue,

    const invalid = "Invalid custom property name";

    fn constructor(variable: []const u8, fallback: ?*CSSUnparsedValue, exec: *const Execution) !*CSSVariableReferenceValue {
        if (!std.mem.startsWith(u8, variable, "--")) {
            return exec.js.fail(error.TypeError, invalid, .{});
        }
        return exec._factory.create(CSSVariableReferenceValue{
            ._variable = try exec.page_arena.dupe(u8, variable),
            ._fallback = fallback,
        });
    }

    fn serialize(self: *const CSSVariableReferenceValue, w: *std.Io.Writer) !void {
        try w.print("var({s}", .{self._variable});
        if (self._fallback) |fallback| {
            try w.writeAll(",");
            try fallback.serialize(w);
        }
        try w.writeAll(")");
    }

    fn getVariable(self: *const CSSVariableReferenceValue) []const u8 {
        return self._variable;
    }

    fn setVariable(self: *CSSVariableReferenceValue, variable: []const u8, exec: *const Execution) !void {
        if (!std.mem.startsWith(u8, variable, "--")) {
            return exec.js.fail(error.TypeError, invalid, .{});
        }
        self._variable = try exec.page_arena.dupe(u8, variable);
    }

    fn getFallback(self: *const CSSVariableReferenceValue) ?*CSSUnparsedValue {
        return self._fallback;
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(CSSVariableReferenceValue);

        pub const Meta = struct {
            pub const name = "CSSVariableReferenceValue";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const constructor = bridge.constructor(CSSVariableReferenceValue.constructor, .{});
        pub const variable = bridge.accessor(CSSVariableReferenceValue.getVariable, CSSVariableReferenceValue.setVariable, .{});
        pub const fallback = bridge.accessor(CSSVariableReferenceValue.getFallback, null, .{});
    };
};

fn isMathFunction(name: []const u8) bool {
    return isOneOf(name, &.{ "calc", "min", "max", "clamp" });
}

// Tokens of a numeric expression, with numbers kept as doubles.
const Token = union(enum) {
    end,
    number: f64,
    percentage: f64,
    dimension: struct { value: f64, unit: []const u8 },
    ident: []const u8,
    function: []const u8,
    delim: u8,
    open,
    close,
    comma,
    whitespace,
};

const Scanner = struct {
    input: []const u8,
    pos: usize = 0,

    fn peekByte(self: *const Scanner, offset: usize) u8 {
        const i = self.pos + offset;
        return if (i < self.input.len) self.input[i] else 0;
    }

    fn startsNumber(self: *const Scanner) bool {
        const c = self.peekByte(0);
        if (std.ascii.isDigit(c)) return true;
        if (c == '.') return std.ascii.isDigit(self.peekByte(1));
        if (c == '+' or c == '-') {
            const d = self.peekByte(1);
            return std.ascii.isDigit(d) or (d == '.' and std.ascii.isDigit(self.peekByte(2)));
        }
        return false;
    }

    fn isNameByte(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c >= 0x80;
    }

    fn startsName(self: *const Scanner) bool {
        const c = self.peekByte(0);
        if (std.ascii.isAlphabetic(c) or c == '_' or c >= 0x80) return true;
        if (c == '-') {
            const d = self.peekByte(1);
            return std.ascii.isAlphabetic(d) or d == '_' or d == '-' or d >= 0x80;
        }
        return false;
    }

    fn name(self: *Scanner) []const u8 {
        const start = self.pos;
        while (self.pos < self.input.len and isNameByte(self.input[self.pos])) self.pos += 1;
        return self.input[start..self.pos];
    }

    fn next(self: *Scanner) Token {
        if (self.pos >= self.input.len) {
            return .end;
        }
        const c = self.input[self.pos];
        if (std.ascii.isWhitespace(c)) {
            while (self.pos < self.input.len and std.ascii.isWhitespace(self.input[self.pos])) self.pos += 1;
            return .whitespace;
        }
        if (self.startsNumber()) {
            const start = self.pos;
            if (c == '+' or c == '-') self.pos += 1;
            while (std.ascii.isDigit(self.peekByte(0))) self.pos += 1;
            if (self.peekByte(0) == '.' and std.ascii.isDigit(self.peekByte(1))) {
                self.pos += 1;
                while (std.ascii.isDigit(self.peekByte(0))) self.pos += 1;
            }
            const e = self.peekByte(0);
            if (e == 'e' or e == 'E') {
                const s = self.peekByte(1);
                if (std.ascii.isDigit(s) or ((s == '+' or s == '-') and std.ascii.isDigit(self.peekByte(2)))) {
                    self.pos += 2;
                    while (std.ascii.isDigit(self.peekByte(0))) self.pos += 1;
                }
            }
            const value = std.fmt.parseFloat(f64, self.input[start..self.pos]) catch 0;
            if (self.peekByte(0) == '%') {
                self.pos += 1;
                return .{ .percentage = value };
            }
            if (self.startsName()) {
                return .{ .dimension = .{ .value = value, .unit = self.name() } };
            }
            return .{ .number = value };
        }
        if (self.startsName()) {
            const word = self.name();
            if (self.peekByte(0) == '(') {
                self.pos += 1;
                return .{ .function = word };
            }
            return .{ .ident = word };
        }
        self.pos += 1;
        return switch (c) {
            '(' => .open,
            ')' => .close,
            ',' => .comma,
            else => .{ .delim = c },
        };
    }
};

// CSSNumericValue.parse: a number, a percentage, a dimension or a math
// function, built with the arithmetic above (so like units combine).
const Parser = struct {
    scanner: Scanner,
    exec: *const Execution,
    peeked: ?Token = null,

    const Error = error{Syntax} || anyerror;

    fn peek(self: *Parser) Token {
        if (self.peeked == null) {
            var t = self.scanner.next();
            while (t == .whitespace) t = self.scanner.next();
            self.peeked = t;
        }
        return self.peeked.?;
    }

    fn take(self: *Parser) Token {
        const t = self.peek();
        self.peeked = null;
        return t;
    }

    // Whether whitespace comes next, which + and - in calc() need around
    // them.
    fn spaceNext(self: *Parser) bool {
        return self.peeked == null and std.ascii.isWhitespace(self.scanner.peekByte(0));
    }

    fn parseTop(self: *Parser) Error!*CSSNumericValue {
        const first = self.peek();
        const value = switch (first) {
            .function => |function| blk: {
                if (!isMathFunction(function)) return error.Syntax;
                const v = try self.parseValue();
                // a calc() that simplified to one value is still a sum
                if (std.ascii.eqlIgnoreCase(function, "calc") and v.asUnit() != null) {
                    const items = try self.exec.page_arena.dupe(*CSSNumericValue, &.{v});
                    const sum = try newList(self.exec, .sum, items);
                    break :blk sum._proto._proto;
                }
                break :blk v;
            },
            .number, .percentage, .dimension => try self.parseValue(),
            else => return error.Syntax,
        };
        if (self.take() != .end) return error.Syntax;
        return value;
    }

    fn parseSum(self: *Parser) Error!*CSSNumericValue {
        var value = try self.parseProduct();
        while (true) {
            const t = self.peek();
            if (t != .delim or (t.delim != '+' and t.delim != '-')) break;
            _ = self.take();
            if (!self.spaceNext()) return error.Syntax;
            const rhs = try self.parseProduct();
            const args = try self.exec.page_arena.dupe(*CSSNumericValue, &.{if (t.delim == '-') try negate(rhs, self.exec) else rhs});
            value = try combine(.sum, value, args, self.exec);
        }
        return value;
    }

    fn parseProduct(self: *Parser) Error!*CSSNumericValue {
        var value = try self.parseValue();
        while (true) {
            const t = self.peek();
            if (t != .delim or (t.delim != '*' and t.delim != '/')) break;
            _ = self.take();
            const rhs = try self.parseValue();
            const args = try self.exec.page_arena.dupe(*CSSNumericValue, &.{if (t.delim == '/') try invert(rhs, self.exec) else rhs});
            value = try combine(.product, value, args, self.exec);
        }
        return value;
    }

    fn parseValue(self: *Parser) Error!*CSSNumericValue {
        switch (self.take()) {
            .number => |n| return newUnit(self.exec, n, "number"),
            .percentage => |n| return newUnit(self.exec, n, "percent"),
            .dimension => |d| {
                const unit = lookupUnit(d.unit) orelse return error.Syntax;
                return newUnit(self.exec, d.value, unit);
            },
            .open => {
                const v = try self.parseSum();
                if (self.take() != .close) return error.Syntax;
                return v;
            },
            .function => |function| {
                if (std.ascii.eqlIgnoreCase(function, "calc")) {
                    const v = try self.parseSum();
                    if (self.take() != .close) return error.Syntax;
                    return v;
                }
                var args: std.ArrayList(*CSSNumericValue) = .empty;
                while (true) {
                    try args.append(self.exec.page_arena, try self.parseSum());
                    switch (self.take()) {
                        .comma => continue,
                        .close => break,
                        else => return error.Syntax,
                    }
                }
                if (std.ascii.eqlIgnoreCase(function, "min") or std.ascii.eqlIgnoreCase(function, "max")) {
                    const is_min = std.ascii.eqlIgnoreCase(function, "min");
                    if (args.items.len == 1) return args.items[0];
                    const rest = args.items[1..];
                    return if (is_min) combine(.min, args.items[0], rest, self.exec) else combine(.max, args.items[0], rest, self.exec);
                }
                if (std.ascii.eqlIgnoreCase(function, "clamp")) {
                    if (args.items.len != 3) return error.Syntax;
                    try checkTypes(.clamp, args.items, self.exec);
                    const c = try newMath(self.exec, .clamp, CSSMathClamp{ ._proto = undefined, ._lower = args.items[0], ._value = args.items[1], ._upper = args.items[2] });
                    return c._proto._proto;
                }
                return error.Syntax;
            },
            else => return error.Syntax,
        }
    }
};

test "TypedOM: formatNumber" {
    var buf: [64]u8 = undefined;
    const cases = [_]struct { f64, []const u8 }{
        .{ 1.5, "1.5" },
        .{ -5, "-5" },
        .{ -0.0, "0" },
        .{ 0.1 + 0.2, "0.3" },
        .{ 1e21, "1e+21" },
        .{ 1.23456789, "1.23457" },
        .{ 1e-7, "1e-07" },
        .{ std.math.pi, "3.14159" },
        .{ 123456.7, "123457" },
        .{ 999999.5, "1e+06" },
        .{ 1000, "1000" },
        .{ 0.0001, "0.0001" },
    };
    for (cases) |case| {
        try std.testing.expectEqualStrings(case[1], formatNumber(&buf, case[0]));
    }
}

const testing = @import("../../../testing.zig");
test "WebApi: TypedOM" {
    try testing.htmlRunner("css/typed_om.html", .{});
}
