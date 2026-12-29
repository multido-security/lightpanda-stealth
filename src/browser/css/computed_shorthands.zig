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

//! getComputedStyle values Chrome 155 gives that are made from other
//! properties' values: shorthands written from their longhands' resolved
//! values, the -webkit- names that read another shorthand, corner shapes,
//! the origins resolved against the border box and background-position-x/y
//! taken from background-position. Measured in Chrome 155.

const std = @import("std");
const shorthands = @import("shorthands.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const Spec = struct {
    longhands: []const []const u8,
    kind: Kind,
};

pub const Kind = union(enum) {
    // all the same value, else none
    same,
    // one value when both are the same, else both
    pair,
    // as pair, without the second when it is this
    pair_end: []const u8,
    // top-left, top-right, bottom-right, bottom-left, as margin collapses them
    corners,
    // cap-start cap-end / junction-start junction-end, one when all agree
    inset,
    // width, style unless none, color
    line,
    // column-rule and row-rule: one line when they agree, else none
    rule,
    // every value, joined
    join: []const u8,
    grid_template,
    font_synthesis,
    // the values that differ from `omit` (null: always written), joined;
    // `empty` when none is written
    defaults: struct { omit: []const ?[]const u8, separator: []const u8 = " ", empty: ?[]const u8 = null },
    text_box,
    offset,
};

fn spec(comptime longhands: []const []const u8, comptime kind: Kind) Spec {
    return .{ .longhands = longhands, .kind = kind };
}

fn insetSpecs(comptime axis: []const u8) [6]struct { []const u8, Spec } {
    const p = axis ++ "-rule-inset-";
    return .{
        .{ p[0 .. p.len - 1], spec(&.{ p ++ "cap-start", p ++ "cap-end", p ++ "junction-start", p ++ "junction-end" }, .inset) },
        .{ p ++ "cap", spec(&.{ p ++ "cap-start", p ++ "cap-end" }, .pair) },
        .{ p ++ "junction", spec(&.{ p ++ "junction-start", p ++ "junction-end" }, .pair) },
        .{ p ++ "start", spec(&.{ p ++ "cap-start", p ++ "junction-start" }, .same) },
        .{ p ++ "end", spec(&.{ p ++ "cap-end", p ++ "junction-end" }, .same) },
        .{ axis ++ "-rule", spec(&.{ axis ++ "-rule-width", axis ++ "-rule-style", axis ++ "-rule-color" }, .line) },
    };
}

fn corner(comptime name: []const u8) []const u8 {
    return "corner-" ++ name ++ "-shape";
}

const col = "column-rule-inset-";
const row = "row-rule-inset-";

const specs = std.StaticStringMap(Spec).initComptime(insetSpecs("column") ++ insetSpecs("row") ++ [_]struct { []const u8, Spec }{
    .{ "rule", spec(&.{ "column-rule-width", "column-rule-style", "column-rule-color", "row-rule-width", "row-rule-style", "row-rule-color" }, .rule) },
    .{ "rule-break", spec(&.{ "row-rule-break", "column-rule-break" }, .same) },
    .{ "rule-color", spec(&.{ "column-rule-color", "row-rule-color" }, .same) },
    .{ "rule-style", spec(&.{ "column-rule-style", "row-rule-style" }, .same) },
    .{ "rule-width", spec(&.{ "column-rule-width", "row-rule-width" }, .same) },
    .{ "rule-visibility-items", spec(&.{ "column-rule-visibility-items", "row-rule-visibility-items" }, .same) },
    .{ "rule-inset", spec(&.{ row ++ "cap-start", row ++ "cap-end", row ++ "junction-start", row ++ "junction-end", col ++ "cap-start", col ++ "cap-end", col ++ "junction-start", col ++ "junction-end" }, .same) },
    .{ "rule-inset-cap", spec(&.{ row ++ "cap-start", row ++ "cap-end", col ++ "cap-start", col ++ "cap-end" }, .same) },
    .{ "rule-inset-junction", spec(&.{ row ++ "junction-start", row ++ "junction-end", col ++ "junction-start", col ++ "junction-end" }, .same) },
    .{ "rule-inset-start", spec(&.{ col ++ "cap-start", col ++ "junction-start", row ++ "cap-start", row ++ "junction-start" }, .same) },
    .{ "rule-inset-end", spec(&.{ col ++ "cap-end", col ++ "junction-end", row ++ "cap-end", row ++ "junction-end" }, .same) },
    .{ "corner-shape", spec(&.{ corner("top-left"), corner("top-right"), corner("bottom-right"), corner("bottom-left") }, .corners) },
    .{ corner("top"), spec(&.{ corner("top-left"), corner("top-right") }, .pair) },
    .{ corner("bottom"), spec(&.{ corner("bottom-left"), corner("bottom-right") }, .pair) },
    .{ corner("left"), spec(&.{ corner("top-left"), corner("bottom-left") }, .pair) },
    .{ corner("right"), spec(&.{ corner("top-right"), corner("bottom-right") }, .pair) },
    .{ corner("block-start"), spec(&.{ corner("start-start"), corner("start-end") }, .pair) },
    .{ corner("block-end"), spec(&.{ corner("end-start"), corner("end-end") }, .pair) },
    .{ corner("inline-start"), spec(&.{ corner("start-start"), corner("end-start") }, .pair) },
    .{ corner("inline-end"), spec(&.{ corner("start-end"), corner("end-end") }, .pair) },
    .{ "border-spacing", spec(&.{ "-webkit-border-horizontal-spacing", "-webkit-border-vertical-spacing" }, .pair) },
    .{ "interest-delay", spec(&.{ "interest-delay-start", "interest-delay-end" }, .pair) },
    .{ "animation-range", spec(&.{ "animation-range-start", "animation-range-end" }, .pair) },
    .{ "timeline-trigger-activation-range", spec(&.{ "timeline-trigger-activation-range-start", "timeline-trigger-activation-range-end" }, .pair) },
    .{ "timeline-trigger-active-range", spec(&.{ "timeline-trigger-active-range-start", "timeline-trigger-active-range-end" }, .{ .pair_end = "auto" }) },
    .{ "marker", spec(&.{ "marker-start", "marker-mid", "marker-end" }, .same) },
    .{ "text-emphasis", spec(&.{ "text-emphasis-style", "text-emphasis-color" }, .{ .join = " " }) },
    .{ "-webkit-text-stroke", spec(&.{ "-webkit-text-stroke-width", "-webkit-text-stroke-color" }, .{ .join = " " }) },
    .{ "grid", spec(&.{ "grid-template-rows", "grid-template-columns", "grid-template-areas", "grid-auto-flow", "grid-auto-rows", "grid-auto-columns" }, .{ .join = " / " }) },
    .{ "grid-template", spec(&.{ "grid-template-rows", "grid-template-columns", "grid-template-areas" }, .grid_template) },
    .{ "font-synthesis", spec(&.{ "font-synthesis-weight", "font-synthesis-style", "font-synthesis-small-caps" }, .font_synthesis) },
    .{ "position-try", spec(&.{ "position-try-order", "position-try-fallbacks" }, .{ .defaults = .{ .omit = &.{ "normal", null } } }) },
    .{ "scroll-timeline", spec(&.{ "scroll-timeline-name", "scroll-timeline-axis" }, .{ .defaults = .{ .omit = &.{ null, "block" } } }) },
    .{ "view-timeline", spec(&.{ "view-timeline-name", "view-timeline-axis", "view-timeline-inset" }, .{ .defaults = .{ .omit = &.{ null, "block", "auto" } } }) },
    .{ "text-wrap", spec(&.{ "text-wrap-mode", "text-wrap-style" }, .{ .defaults = .{ .omit = &.{ "wrap", "auto" }, .empty = "wrap" } }) },
    .{ "container", spec(&.{ "container-name", "container-type" }, .{ .defaults = .{ .omit = &.{ null, "normal" }, .separator = " / " } }) },
    .{ "timeline-trigger", spec(&.{ "timeline-trigger-name", "timeline-trigger-source", "timeline-trigger-activation-range-start", "timeline-trigger-activation-range-end", "timeline-trigger-active-range-start", "timeline-trigger-active-range-end" }, .{ .defaults = .{ .omit = &.{ null, "auto", "normal", "normal", "auto", "auto" } } }) },
    .{ "mask", spec(&.{ "mask-image", "-webkit-mask-position-x", "-webkit-mask-position-y", "mask-size", "mask-repeat", "mask-origin", "mask-clip", "mask-composite", "mask-mode" }, .{ .defaults = .{ .omit = &.{ "none", "0%", "0%", "auto", "repeat", "border-box", "border-box", "add", "match-source" }, .empty = "none" } }) },
    .{ "text-box", spec(&.{ "text-box-trim", "text-box-edge" }, .text_box) },
    .{ "offset", spec(&.{ "offset-position", "offset-path", "offset-distance", "offset-rotate", "offset-anchor" }, .offset) },
});

pub const max_longhands = 9;

comptime {
    for (specs.values()) |s| std.debug.assert(s.longhands.len <= max_longhands);
}

/// How getComputedStyle writes `name` from its longhands, if it is one of
/// these.
pub fn find(name: []const u8) ?Spec {
    return specs.get(name);
}

/// The shorthand a -webkit- name reads in getComputedStyle.
pub fn alias(name: []const u8) ?[]const u8 {
    const aliases: std.StaticStringMap([]const u8) = .initComptime(.{
        .{ "-webkit-animation", "animation" },
        .{ "-webkit-transition", "transition" },
        .{ "-webkit-flex", "flex" },
        .{ "-webkit-flex-flow", "flex-flow" },
        .{ "-webkit-columns", "columns" },
        .{ "-webkit-column-rule", "column-rule" },
        .{ "-webkit-border-after", "border-block-end" },
        .{ "-webkit-border-before", "border-block-start" },
        .{ "-webkit-border-end", "border-inline-end" },
        .{ "-webkit-border-start", "border-inline-start" },
        .{ "-webkit-text-emphasis", "text-emphasis" },
        .{ "-webkit-mask", "mask" },
    });
    return aliases.get(name);
}

/// The shorthand from its longhands' resolved values, in `spec`'s order;
/// "" when Chrome gives it none.
pub fn serialize(arena: Allocator, s: Spec, values: []const []const u8) ![]const u8 {
    std.debug.assert(values.len == s.longhands.len);
    var buf = Writer.Allocating.init(arena);
    const ok = write(&buf.writer, s.kind, values) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return if (ok) buf.written() else "";
}

fn allSame(values: []const []const u8) bool {
    for (values[1..]) |v| {
        if (!std.mem.eql(u8, v, values[0])) return false;
    }
    return true;
}

fn joined(w: *Writer, values: []const []const u8, separator: []const u8) !void {
    for (values, 0..) |v, i| {
        if (i > 0) try w.writeAll(separator);
        try w.writeAll(v);
    }
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn write(w: *Writer, kind: Kind, values: []const []const u8) Writer.Error!bool {
    switch (kind) {
        .same => {
            if (!allSame(values)) return false;
            try w.writeAll(values[0]);
        },
        .pair => try joined(w, if (allSame(values)) values[0..1] else values, " "),
        .pair_end => |end| {
            const one = allSame(values) or eql(values[1], end);
            try joined(w, if (one) values[0..1] else values, " ");
        },
        .corners => {
            const top, const right, const bottom, const left = values[0..4].*;
            const count: usize = if (!eql(left, right)) 4 else if (!eql(bottom, top)) 3 else if (!eql(right, top)) 2 else 1;
            try joined(w, values[0..count], " ");
        },
        .inset => {
            if (allSame(values)) {
                try w.writeAll(values[0]);
            } else {
                try w.print("{s} {s} / {s} {s}", .{ values[0], values[1], values[2], values[3] });
            }
        },
        .line => try writeLine(w, values[0..3]),
        .rule => {
            for (values[0..3], values[3..6]) |c, r| {
                if (!eql(c, r)) return false;
            }
            try writeLine(w, values[0..3]);
        },
        .join => |separator| try joined(w, values, separator),
        .grid_template => {
            const rows, const columns, const areas = values[0..3].*;
            if (!eql(areas, "none")) return false;
            if (eql(rows, "none") and eql(columns, "none")) {
                try w.writeAll("none");
            } else {
                try w.print("{s} / {s}", .{ rows, columns });
            }
        },
        .font_synthesis => {
            const words = [_][]const u8{ "weight", "style", "small-caps" };
            var wrote = false;
            for (values, words) |v, word| {
                if (!eql(v, "auto")) continue;
                if (wrote) try w.writeByte(' ');
                try w.writeAll(word);
                wrote = true;
            }
            if (!wrote) try w.writeAll("none");
        },
        .defaults => |d| {
            var wrote = false;
            for (values, d.omit) |v, omit| {
                if (omit) |o| if (eql(v, o)) continue;
                if (wrote) try w.writeAll(d.separator);
                try w.writeAll(v);
                wrote = true;
            }
            if (!wrote) try w.writeAll(d.empty orelse values[0]);
        },
        .text_box => {
            const trim, const edge = values[0..2].*;
            if (eql(trim, "none")) {
                try w.writeAll("normal");
            } else if (eql(edge, "auto")) {
                try w.writeAll(trim);
            } else if (eql(trim, "trim-both")) {
                try w.writeAll(edge);
            } else {
                try w.print("{s} {s}", .{ trim, edge });
            }
        },
        .offset => {
            const position, const path, const distance, const rotate, const anchor = values[0..5].*;
            if (!eql(position, "normal")) try w.print("{s} ", .{position});
            try w.print("{s} {s} {s}", .{ path, distance, rotate });
            if (!eql(anchor, "auto")) try w.print(" / {s}", .{anchor});
        },
    }
    return true;
}

fn writeLine(w: *Writer, values: []const []const u8) !void {
    const width, const style, const color = values[0..3].*;
    try w.writeAll(width);
    if (!eql(style, "none")) try w.print(" {s}", .{style});
    try w.print(" {s}", .{color});
}

/// A corner-*-shape keyword as the superellipse() it computes to.
pub fn cornerShape(value: []const u8) []const u8 {
    const keywords: std.StaticStringMap([]const u8) = .initComptime(.{
        .{ "round", "superellipse(1)" },
        .{ "squircle", "superellipse(2)" },
        .{ "square", "superellipse(infinity)" },
        .{ "bevel", "superellipse(0)" },
        .{ "scoop", "superellipse(-1)" },
        .{ "notch", "superellipse(-infinity)" },
    });
    return keywords.get(value) orelse value;
}

fn axisOf(token: []const u8) enum { x, y, either, none } {
    if (eql(token, "left") or eql(token, "right")) return .x;
    if (eql(token, "top") or eql(token, "bottom")) return .y;
    if (eql(token, "center")) return .either;
    return .none;
}

const Tokens = struct {
    items: [4][]const u8 = undefined,
    len: usize = 0,
};

// Space-separated tokens outside parentheses; null past 4.
fn tokens(value: []const u8) ?Tokens {
    var out: Tokens = .{};
    var depth: usize = 0;
    var start: ?usize = null;
    for (value, 0..) |c, i| {
        switch (c) {
            '(' => depth += 1,
            ')' => depth -|= 1,
            else => {},
        }
        const space = depth == 0 and (c == ' ' or c == '\t' or c == '\n');
        if (space) {
            if (start) |s| {
                if (out.len == 4) return null;
                out.items[out.len] = value[s..i];
                out.len += 1;
                start = null;
            }
        } else if (start == null) {
            start = i;
        }
    }
    if (start) |s| {
        if (out.len == 4) return null;
        out.items[out.len] = value[s..];
        out.len += 1;
    }
    return out;
}

const Position = struct {
    x: []const u8,
    y: []const u8,
    // a third value (transform-origin's z)
    z: ?[]const u8 = null,
    // edge offsets of the 3 and 4 value syntax
    x_offset: ?[]const u8 = null,
    y_offset: ?[]const u8 = null,
};

// One position: 1 or 2 values, an origin's third, or the edge-offset forms.
fn parsePosition(value: []const u8, comptime third_is_z: bool) ?Position {
    const t = tokens(value) orelse return null;
    switch (t.len) {
        1 => {
            const v = t.items[0];
            return if (axisOf(v) == .y) .{ .x = "center", .y = v } else .{ .x = v, .y = "center" };
        },
        2, 3 => {
            var a = t.items[0];
            var b = t.items[1];
            if (t.len == 3 and !third_is_z) return parseOffsets(t);
            if (axisOf(a) == .y or axisOf(b) == .x) std.mem.swap([]const u8, &a, &b);
            return .{ .x = a, .y = b, .z = if (t.len == 3) t.items[2] else null };
        },
        else => {
            if (third_is_z) return null;
            return parseOffsets(t);
        },
    }
}

fn parseOffsets(t: Tokens) ?Position {
    var p: Position = .{ .x = "center", .y = "center" };
    var i: usize = 0;
    while (i < t.len) {
        const keyword = t.items[i];
        const offset: ?[]const u8 = if (i + 1 < t.len and axisOf(t.items[i + 1]) == .none) t.items[i + 1] else null;
        i += if (offset != null) 2 else 1;
        switch (axisOf(keyword)) {
            .x => {
                p.x = keyword;
                p.x_offset = offset;
            },
            .y => {
                p.y = keyword;
                p.y_offset = offset;
            },
            .either => if (offset != null) return null,
            .none => return null,
        }
    }
    return p;
}

// A keyword as its percentage; an edge offset from the right or bottom as
// calc(100% - offset).
fn axisValue(arena: Allocator, keyword: []const u8, offset: ?[]const u8) ![]const u8 {
    const far = eql(keyword, "right") or eql(keyword, "bottom");
    if (offset) |o| {
        if (!far) return o;
        return std.fmt.allocPrint(arena, "calc(100% - {s})", .{o});
    }
    if (eql(keyword, "left") or eql(keyword, "top")) return "0%";
    if (eql(keyword, "center")) return "50%";
    if (far) return "100%";
    return keyword;
}

pub const Axis = enum { x, y };

/// background-position-x or -y from background-position, one item per
/// background layer.
pub fn backgroundPositionAxis(arena: Allocator, position: []const u8, axis: Axis, layers: usize) ![]const u8 {
    var buf = Writer.Allocating.init(arena);
    var items = std.mem.splitSequence(u8, position, ",");
    var n: usize = 0;
    while (items.next()) |raw| : (n += 1) {
        if (n == layers) break;
        const item = std.mem.trim(u8, raw, " \t\n");
        const p = parsePosition(item, false) orelse return "";
        const v = switch (axis) {
            .x => try axisValue(arena, p.x, p.x_offset),
            .y => try axisValue(arena, p.y, p.y_offset),
        };
        if (n > 0) buf.writer.writeAll(", ") catch return error.OutOfMemory;
        buf.writer.writeAll(v) catch return error.OutOfMemory;
    }
    return buf.written();
}

/// transform-origin or perspective-origin resolved against a border box of
/// `width` x `height`: px values, with transform-origin's z when not 0.
/// Null when a part doesn't resolve.
pub fn resolveOrigin(arena: Allocator, value: []const u8, width: f64, height: f64) !?[]const u8 {
    const p = parsePosition(value, true) orelse return null;
    const x = resolveAxis(try axisValue(arena, p.x, null), width) orelse return null;
    const y = resolveAxis(try axisValue(arena, p.y, null), height) orelse return null;
    var buf = Writer.Allocating.init(arena);
    const w = &buf.writer;
    writePx(w, x) catch return error.OutOfMemory;
    w.writeByte(' ') catch return error.OutOfMemory;
    writePx(w, y) catch return error.OutOfMemory;
    if (p.z) |z| {
        const z_px = resolveAxis(z, 0) orelse return null;
        if (z_px != 0) {
            w.writeByte(' ') catch return error.OutOfMemory;
            writePx(w, z_px) catch return error.OutOfMemory;
        }
    }
    return buf.written();
}

fn writePx(w: *Writer, px: f64) !void {
    shorthands.writeNumber(w, px) catch return error.WriteFailed;
    try w.writeAll("px");
}

// A length in px, a percentage of `basis`, or calc() of a sum of them.
fn resolveAxis(value: []const u8, basis: f64) ?f64 {
    if (std.mem.startsWith(u8, value, "calc(") and std.mem.endsWith(u8, value, ")")) {
        return resolveSum(value["calc(".len .. value.len - 1], basis);
    }
    return resolveTerm(value, basis);
}

fn resolveTerm(value: []const u8, basis: f64) ?f64 {
    if (std.mem.endsWith(u8, value, "%")) {
        const pct = std.fmt.parseFloat(f64, value[0 .. value.len - 1]) catch return null;
        return pct * basis / 100;
    }
    if (std.mem.endsWith(u8, value, "px")) {
        return std.fmt.parseFloat(f64, value[0 .. value.len - 2]) catch return null;
    }
    if (eql(value, "0")) return 0;
    return null;
}

// "a + b - c", the terms px or percentages
fn resolveSum(text: []const u8, basis: f64) ?f64 {
    var total: f64 = 0;
    var sign: f64 = 1;
    var it = std.mem.tokenizeAny(u8, text, " \t\n");
    var expect_term = true;
    while (it.next()) |tok| {
        if (expect_term) {
            total += sign * (resolveTerm(tok, basis) orelse return null);
            expect_term = false;
        } else {
            sign = if (eql(tok, "+")) 1 else if (eql(tok, "-")) -1 else return null;
            expect_term = true;
        }
    }
    return if (expect_term) null else total;
}

const testing = std.testing;

fn expectSerialized(expected: []const u8, name: []const u8, values: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings(expected, try serialize(arena.allocator(), find(name).?, values));
}

test "computed shorthands: as Chrome writes them from longhands" {
    try expectSerialized("0px", "column-rule-inset", &.{ "0px", "0px", "0px", "0px" });
    try expectSerialized("2px 0px / 0px 0px", "column-rule-inset", &.{ "2px", "0px", "0px", "0px" });
    try expectSerialized("2px 2px / 0px 0px", "column-rule-inset", &.{ "2px", "2px", "0px", "0px" });
    try expectSerialized("2px 0px", "column-rule-inset-cap", &.{ "2px", "0px" });
    try expectSerialized("", "column-rule-inset-start", &.{ "2px", "0px" });
    try expectSerialized("3px rgb(0, 0, 0)", "column-rule", &.{ "3px", "none", "rgb(0, 0, 0)" });
    try expectSerialized("3px dotted rgb(0, 0, 0)", "row-rule", &.{ "3px", "dotted", "rgb(0, 0, 0)" });
    try expectSerialized("3px rgb(0, 0, 0)", "rule", &.{ "3px", "none", "rgb(0, 0, 0)", "3px", "none", "rgb(0, 0, 0)" });
    try expectSerialized("", "rule", &.{ "2px", "solid", "rgb(255, 0, 0)", "3px", "none", "rgb(0, 0, 0)" });
    try expectSerialized("superellipse(1)", "corner-shape", &.{ "superellipse(1)", "superellipse(1)", "superellipse(1)", "superellipse(1)" });
    try expectSerialized("superellipse(0) superellipse(1) superellipse(1)", "corner-shape", &.{ "superellipse(0)", "superellipse(1)", "superellipse(1)", "superellipse(1)" });
    try expectSerialized("superellipse(0) superellipse(1)", "corner-shape", &.{ "superellipse(0)", "superellipse(1)", "superellipse(0)", "superellipse(1)" });
    try expectSerialized("superellipse(1) superellipse(0) superellipse(1) superellipse(1)", "corner-shape", &.{ "superellipse(1)", "superellipse(0)", "superellipse(1)", "superellipse(1)" });
    try expectSerialized("superellipse(-1) superellipse(1)", "corner-top-shape", &.{ "superellipse(-1)", "superellipse(1)" });
    try expectSerialized("normal", "interest-delay", &.{ "normal", "normal" });
    try expectSerialized("normal 1s", "interest-delay", &.{ "normal", "1s" });
    try expectSerialized("entry", "timeline-trigger-active-range", &.{ "entry", "auto" });
    try expectSerialized("3px 0px", "border-spacing", &.{ "3px", "0px" });
    try expectSerialized("none rgb(0, 0, 0)", "text-emphasis", &.{ "none", "rgb(0, 0, 0)" });
    try expectSerialized("0px rgb(0, 128, 0)", "-webkit-text-stroke", &.{ "0px", "rgb(0, 128, 0)" });
    try expectSerialized("none / none / none / row / auto / auto", "grid", &.{ "none", "none", "none", "row", "auto", "auto" });
    try expectSerialized("none", "grid-template", &.{ "none", "none", "none" });
    try expectSerialized("10px / none", "grid-template", &.{ "10px", "none", "none" });
    try expectSerialized("", "grid-template", &.{ "none", "none", "\"a\"" });
    try expectSerialized("weight style small-caps", "font-synthesis", &.{ "auto", "auto", "auto" });
    try expectSerialized("style small-caps", "font-synthesis", &.{ "none", "auto", "auto" });
    try expectSerialized("none", "font-synthesis", &.{ "none", "none", "none" });
    try expectSerialized("none", "position-try", &.{ "normal", "none" });
    try expectSerialized("most-width none", "position-try", &.{ "most-width", "none" });
    try expectSerialized("none", "scroll-timeline", &.{ "none", "block" });
    try expectSerialized("none x", "scroll-timeline", &.{ "none", "x" });
    try expectSerialized("--v 10px", "view-timeline", &.{ "--v", "block", "10px" });
    try expectSerialized("wrap", "text-wrap", &.{ "wrap", "auto" });
    try expectSerialized("balance", "text-wrap", &.{ "wrap", "balance" });
    try expectSerialized("nowrap pretty", "text-wrap", &.{ "nowrap", "pretty" });
    try expectSerialized("none", "container", &.{ "none", "normal" });
    try expectSerialized("none / size", "container", &.{ "none", "size" });
    try expectSerialized("none", "timeline-trigger", &.{ "none", "auto", "normal", "normal", "auto", "auto" });
    try expectSerialized("none", "mask", &.{ "none", "0%", "0%", "auto", "repeat", "border-box", "border-box", "add", "match-source" });
    try expectSerialized("luminance", "mask", &.{ "none", "0%", "0%", "auto", "repeat", "border-box", "border-box", "add", "luminance" });
    try expectSerialized("normal", "text-box", &.{ "none", "auto" });
    try expectSerialized("normal", "text-box", &.{ "none", "cap" });
    try expectSerialized("trim-start", "text-box", &.{ "trim-start", "auto" });
    try expectSerialized("cap alphabetic", "text-box", &.{ "trim-both", "cap alphabetic" });
    try expectSerialized("none 0px auto 0deg", "offset", &.{ "normal", "none", "0px", "auto 0deg", "auto" });
    try expectSerialized("10px 20px none 0px auto 0deg", "offset", &.{ "10px 20px", "none", "0px", "auto 0deg", "auto" });
    try expectSerialized("none 0px auto 0deg / 10px 20px", "offset", &.{ "normal", "none", "0px", "auto 0deg", "10px 20px" });
    try expectSerialized("none", "marker", &.{ "none", "none", "none" });
    try expectSerialized("", "marker", &.{ "url(\"#m\")", "none", "none" });
    try testing.expectEqualStrings("flex", alias("-webkit-flex").?);
    try testing.expectEqualStrings("superellipse(-infinity)", cornerShape("notch"));
    try testing.expectEqualStrings("superellipse(0.5)", cornerShape("superellipse(0.5)"));
}

test "computed shorthands: origins and background positions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const origins = [_]struct { []const u8, f64, f64, []const u8 }{
        .{ "50% 50%", 0, 0, "0px 0px" },
        .{ "50% 50%", 100, 50, "50px 25px" },
        .{ "left 10px", 100, 50, "0px 10px" },
        .{ "10% 20% 5px", 100, 50, "10px 10px 5px" },
        .{ "right bottom", 100, 50, "100px 50px" },
        .{ "top left", 100, 50, "0px 0px" },
        .{ "top", 100, 50, "50px 0px" },
        .{ "10px", 100, 50, "10px 25px" },
        .{ "1px 2px 0px", 100, 50, "1px 2px" },
        .{ "center bottom 3px", 100, 50, "50px 50px 3px" },
        .{ "calc(10% + 5px) 16px", 100, 50, "15px 16px" },
        .{ "50% 50%", 114, 64, "57px 32px" },
    };
    for (origins) |case| {
        try testing.expectEqualStrings(case[3], (try resolveOrigin(a, case[0], case[1], case[2])).?);
    }
    try testing.expectEqual(null, try resolveOrigin(a, "1em 2px", 100, 50));

    const positions = [_]struct { []const u8, usize, []const u8, []const u8 }{
        .{ "0% 0%", 1, "0%", "0%" },
        .{ "10px 20%", 1, "10px", "20%" },
        .{ "right top", 1, "100%", "0%" },
        .{ "10px", 1, "10px", "50%" },
        .{ "top", 1, "50%", "0%" },
        .{ "right 10px top 5px", 1, "calc(100% - 10px)", "5px" },
        .{ "1px 2px, center", 2, "1px, 50%", "2px, 50%" },
        .{ "1px 2px, 3px 4px", 1, "1px", "2px" },
    };
    for (positions) |case| {
        try testing.expectEqualStrings(case[2], try backgroundPositionAxis(a, case[0], .x, case[1]));
        try testing.expectEqualStrings(case[3], try backgroundPositionAxis(a, case[0], .y, case[1]));
    }
}
