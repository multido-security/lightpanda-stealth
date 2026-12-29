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

//! Text in the form Chrome 155 serializes it in the CSSOM, where that form
//! isn't the source text: the declared values of the animation and
//! transition shorthands (one declaration here), shadows, a fill, stroke or
//! background that is a color, transform-origin, stroke-dasharray and
//! transform functions; selector lists; @keyframes names and keys.
//!
//! A value this doesn't know the form of is kept as written.

const std = @import("std");
const color = @import("../color.zig");
const shorthands = @import("shorthands.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

// What writing a value can fail with: shorthands.writeNumber formats into a
// buffer first.
pub const WriteError = Writer.Error || error{NoSpaceLeft};

pub const Result = shorthands.Longhand;

const Kind = enum { animation, transition, shadow, color, origin, dasharray, transform };

const kinds: std.StaticStringMap(Kind) = .initComptime(.{
    .{ "animation", .animation },
    .{ "transition", .transition },
    .{ "box-shadow", .shadow },
    .{ "text-shadow", .shadow },
    // A paint or background that is only a color; others stay as written.
    .{ "fill", .color },
    .{ "stroke", .color },
    .{ "background", .color },
    .{ "transform-origin", .origin },
    .{ "stroke-dasharray", .dasharray },
    .{ "transform", .transform },
});

// A value writer's outcome: written, invalid (the declaration is dropped,
// as in Chrome), or a form it doesn't know (the value stays as written).
const Outcome = enum { written, invalid, keep };

/// `raw`, the value of the property `name` (lowercase), as Chrome serializes
/// it; `unchecked` when it's kept as written.
pub fn value(arena: Allocator, name: []const u8, raw: []const u8) Allocator.Error!Result {
    const kind = kinds.get(name) orelse return .unchecked;
    const text = std.mem.trim(u8, raw, &std.ascii.whitespace);
    if (text.len == 0 or shorthands.usesSubstitution(text) or shorthands.cssWideKeyword(text) != null) {
        return .unchecked;
    }
    if (std.mem.find(u8, text, "/*") != null) {
        return .unchecked;
    }
    var out: Writer.Allocating = .init(arena);
    const outcome = writeValue(&out.writer, kind, text) catch return error.OutOfMemory;
    return switch (outcome) {
        .written => .{ .value = out.written() },
        .invalid => .invalid,
        .keep => .unchecked,
    };
}

fn writeValue(w: *Writer, kind: Kind, text: []const u8) WriteError!Outcome {
    return switch (kind) {
        .animation => writeAnimation(w, text),
        .transition => writeTransition(w, text),
        .shadow => writeShadow(w, text),
        .color => switch (color.parse(text)) {
            .value => |v| {
                try v.writeSpecified(w);
                return .written;
            },
            .invalid, .unsupported => .keep,
        },
        .origin => writeOrigin(w, text),
        .dasharray => writeDasharray(w, text),
        .transform => writeTransform(w, text),
    };
}

const Parts = struct {
    buf: [32][]const u8 = undefined,
    len: usize = 0,

    fn slice(self: *const Parts) []const []const u8 {
        return self.buf[0..self.len];
    }
};

const Separator = enum { comma, space };

// `text` split at commas or at white space, outside parentheses and
// strings, each part trimmed. False when it doesn't split cleanly: an
// unbalanced parenthesis or string, an empty comma-separated part, or too
// many parts.
fn split(text: []const u8, sep: Separator, parts: *Parts) bool {
    parts.len = 0;
    var depth: usize = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        switch (c) {
            '"', '\'' => {
                i = std.mem.findScalarPos(u8, text, i + 1, c) orelse return false;
                continue;
            },
            '\\' => {
                i += 1;
                continue;
            },
            '(' => depth += 1,
            ')' => {
                if (depth == 0) return false;
                depth -= 1;
            },
            else => {},
        }
        if (depth > 0) continue;
        const at_separator = switch (sep) {
            .comma => c == ',',
            .space => std.ascii.isWhitespace(c),
        };
        if (!at_separator) continue;
        if (!push(parts, text[start..i], sep)) return false;
        start = i + 1;
    }
    if (depth != 0) return false;
    return push(parts, text[start..], sep);
}

fn push(parts: *Parts, part: []const u8, sep: Separator) bool {
    const trimmed = std.mem.trim(u8, part, &std.ascii.whitespace);
    if (trimmed.len == 0) return sep == .space;
    if (parts.len == parts.buf.len) return false;
    parts.buf[parts.len] = trimmed;
    parts.len += 1;
    return true;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

fn oneOf(token: []const u8, comptime words: []const []const u8) bool {
    inline for (words) |word| {
        if (eql(token, word)) return true;
    }
    return false;
}

fn writeLower(w: *Writer, text: []const u8) WriteError!void {
    for (text) |c| try w.writeByte(std.ascii.toLower(c));
}

// A number, percentage or dimension: the number in its shortest form, the
// unit lowercase.
fn writeDimension(w: *Writer, dim: shorthands.Dimension) WriteError!void {
    try shorthands.writeNumber(w, dim.value);
    try writeLower(w, dim.unit);
}

fn isTime(token: []const u8) bool {
    const dim = shorthands.parseDimension(token) orelse return false;
    return eql(dim.unit, "s") or eql(dim.unit, "ms");
}

fn isZeroTime(token: []const u8) bool {
    const dim = shorthands.parseDimension(token) orelse return false;
    return dim.value == 0;
}

fn writeTime(w: *Writer, token: []const u8) WriteError!void {
    try writeDimension(w, shorthands.parseDimension(token).?);
}

// A <length-percentage>: a unitless zero is 0px.
fn writeLength(w: *Writer, token: []const u8) WriteError!bool {
    const dim = shorthands.parseDimension(token) orelse return false;
    if (dim.unit.len == 0) {
        if (dim.value != 0) return false;
        try w.writeAll("0px");
        return true;
    }
    try writeDimension(w, dim);
    return true;
}

const easing_keywords = [_][]const u8{ "ease", "linear", "ease-in", "ease-out", "ease-in-out", "step-start", "step-end" };

fn isEasing(token: []const u8) bool {
    return oneOf(token, &easing_keywords) or
        std.ascii.startsWithIgnoreCase(token, "cubic-bezier(") or
        std.ascii.startsWithIgnoreCase(token, "steps(") or
        std.ascii.startsWithIgnoreCase(token, "linear(");
}

// cubic-bezier() with its numbers in their shortest form, steps() without
// its default jump-end. linear() isn't known.
fn writeEasing(w: *Writer, token: []const u8) WriteError!Outcome {
    if (oneOf(token, &easing_keywords)) {
        try writeLower(w, token);
        return .written;
    }
    const open = std.mem.findScalar(u8, token, '(') orelse return .keep;
    if (token[token.len - 1] != ')') return .keep;
    const name = token[0..open];
    var args: Parts = .{};
    if (!split(token[open + 1 .. token.len - 1], .comma, &args)) return .keep;
    if (eql(name, "cubic-bezier")) {
        if (args.len != 4) return .keep;
        try w.writeAll("cubic-bezier(");
        for (args.slice(), 0..) |arg, i| {
            const dim = shorthands.parseDimension(arg) orelse return .keep;
            if (dim.unit.len != 0) return .keep;
            if (i > 0) try w.writeAll(", ");
            try shorthands.writeNumber(w, dim.value);
        }
        try w.writeByte(')');
        return .written;
    }
    if (eql(name, "steps")) {
        if (args.len == 0 or args.len > 2) return .keep;
        const count = shorthands.parseDimension(args.buf[0]) orelse return .keep;
        if (count.unit.len != 0) return .keep;
        try w.writeAll("steps(");
        try shorthands.writeNumber(w, count.value);
        if (args.len == 2 and !oneOf(args.buf[1], &.{ "end", "jump-end" })) {
            try w.writeAll(", ");
            try writeLower(w, args.buf[1]);
        }
        try w.writeByte(')');
        return .written;
    }
    return .keep;
}

fn isIdent(text: []const u8) bool {
    if (text.len == 0) return false;
    const first = if (text[0] == '-' and text.len > 1) text[1] else text[0];
    if (std.ascii.isDigit(first)) return false;
    for (text) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c >= 0x80)) return false;
    }
    return true;
}

fn isString(text: []const u8) bool {
    return text.len >= 2 and (text[0] == '"' or text[0] == '\'') and text[text.len - 1] == text[0];
}

/// An animation or @keyframes name: a string that is an identifier is
/// written as the identifier.
pub fn writeCustomIdent(w: *Writer, token: []const u8) WriteError!void {
    if (isString(token)) {
        const inner = token[1 .. token.len - 1];
        if (isIdent(inner)) return w.writeAll(inner);
    }
    try w.writeAll(token);
}

const directions = [_][]const u8{ "normal", "reverse", "alternate", "alternate-reverse" };
const fill_modes = [_][]const u8{ "none", "forwards", "backwards", "both" };
const play_states = [_][]const u8{ "running", "paused" };

// Each animation with every part, in the longhands' order: duration (auto
// when not given), easing, delay, iteration count, direction, fill mode,
// play state, name. A token goes to the first part it can be that isn't set.
fn writeAnimation(w: *Writer, text: []const u8) WriteError!Outcome {
    var layers: Parts = .{};
    if (!split(text, .comma, &layers)) return .keep;
    for (layers.slice(), 0..) |layer, n| {
        var tokens: Parts = .{};
        if (!split(layer, .space, &tokens)) return .keep;
        var duration: ?[]const u8 = null;
        var delay: ?[]const u8 = null;
        var easing: ?[]const u8 = null;
        var count: ?[]const u8 = null;
        var direction: ?[]const u8 = null;
        var fill: ?[]const u8 = null;
        var play: ?[]const u8 = null;
        var name: ?[]const u8 = null;
        for (tokens.slice()) |token| {
            if (isTime(token)) {
                if (duration == null) {
                    duration = token;
                } else if (delay == null) {
                    delay = token;
                } else return .invalid;
            } else if (duration == null and eql(token, "auto")) {
                duration = token;
            } else if (easing == null and isEasing(token)) {
                easing = token;
            } else if (count == null and isCount(token)) {
                count = token;
            } else if (direction == null and oneOf(token, &directions)) {
                direction = token;
            } else if (fill == null and oneOf(token, &fill_modes)) {
                fill = token;
            } else if (play == null and oneOf(token, &play_states)) {
                play = token;
            } else if (name == null and (isIdent(token) or isString(token))) {
                name = token;
            } else return .invalid;
        }

        if (n > 0) try w.writeAll(", ");
        if (duration) |d| {
            if (eql(d, "auto")) try w.writeAll("auto") else try writeTime(w, d);
        } else try w.writeAll("auto");
        try w.writeByte(' ');
        if (easing) |e| {
            const outcome = try writeEasing(w, e);
            if (outcome != .written) return outcome;
        } else try w.writeAll("ease");
        try w.writeByte(' ');
        if (delay) |d| try writeTime(w, d) else try w.writeAll("0s");
        try w.writeByte(' ');
        if (count) |c| {
            if (eql(c, "infinite")) try w.writeAll("infinite") else try shorthands.writeNumber(w, shorthands.parseDimension(c).?.value);
        } else try w.writeAll("1");
        try w.writeByte(' ');
        try writeLower(w, direction orelse "normal");
        try w.writeByte(' ');
        try writeLower(w, fill orelse "none");
        try w.writeByte(' ');
        try writeLower(w, play orelse "running");
        try w.writeByte(' ');
        try writeCustomIdent(w, name orelse "none");
    }
    return .written;
}

fn isCount(token: []const u8) bool {
    if (eql(token, "infinite")) return true;
    const dim = shorthands.parseDimension(token) orelse return false;
    return dim.unit.len == 0 and dim.value >= 0;
}

// Each transition with only the parts that aren't initial: property (all),
// duration (0s, kept before a delay), easing (ease), delay (0s), behavior
// (normal). One with none of them is "all".
fn writeTransition(w: *Writer, text: []const u8) WriteError!Outcome {
    var layers: Parts = .{};
    if (!split(text, .comma, &layers)) return .keep;
    for (layers.slice(), 0..) |layer, n| {
        var tokens: Parts = .{};
        if (!split(layer, .space, &tokens)) return .keep;
        var property: ?[]const u8 = null;
        var duration: ?[]const u8 = null;
        var delay: ?[]const u8 = null;
        var easing: ?[]const u8 = null;
        var behavior: ?[]const u8 = null;
        for (tokens.slice()) |token| {
            if (isTime(token)) {
                if (duration == null) {
                    duration = token;
                } else if (delay == null) {
                    delay = token;
                } else return .invalid;
            } else if (easing == null and isEasing(token)) {
                easing = token;
            } else if (behavior == null and oneOf(token, &.{ "normal", "allow-discrete" })) {
                behavior = token;
            } else if (property == null and isIdent(token)) {
                property = token;
            } else return .invalid;
        }

        if (n > 0) try w.writeAll(", ");
        var wrote = false;
        if (property) |p| {
            if (!eql(p, "all")) {
                try writeLower(w, p);
                wrote = true;
            }
        }
        const has_delay = if (delay) |d| !isZeroTime(d) else false;
        if (duration) |d| {
            if (!isZeroTime(d) or has_delay) {
                if (wrote) try w.writeByte(' ');
                try writeTime(w, d);
                wrote = true;
            }
        } else if (has_delay) {
            if (wrote) try w.writeByte(' ');
            try w.writeAll("0s");
            wrote = true;
        }
        if (easing) |e| {
            if (!eql(e, "ease")) {
                if (wrote) try w.writeByte(' ');
                const outcome = try writeEasing(w, e);
                if (outcome != .written) return outcome;
                wrote = true;
            }
        }
        if (has_delay) {
            try w.writeByte(' ');
            try writeTime(w, delay.?);
        }
        if (behavior) |b| {
            if (!eql(b, "normal")) {
                if (wrote) try w.writeByte(' ');
                try writeLower(w, b);
                wrote = true;
            }
        }
        if (!wrote) try w.writeAll("all");
    }
    return .written;
}

// Each shadow as color, lengths, inset.
fn writeShadow(w: *Writer, text: []const u8) WriteError!Outcome {
    if (eql(text, "none")) {
        try w.writeAll("none");
        return .written;
    }
    var layers: Parts = .{};
    if (!split(text, .comma, &layers)) return .keep;
    for (layers.slice(), 0..) |layer, n| {
        var tokens: Parts = .{};
        if (!split(layer, .space, &tokens)) return .keep;
        var inset = false;
        var shadow_color: ?color.Value = null;
        var lengths: [4][]const u8 = undefined;
        var length_count: usize = 0;
        for (tokens.slice()) |token| {
            if (!inset and eql(token, "inset")) {
                inset = true;
            } else if (shorthands.parseDimension(token) != null) {
                if (length_count == lengths.len) return .keep;
                lengths[length_count] = token;
                length_count += 1;
            } else if (shadow_color == null) {
                shadow_color = switch (color.parse(token)) {
                    .value => |v| v,
                    .invalid, .unsupported => return .keep,
                };
            } else return .keep;
        }
        if (length_count < 2) return .keep;

        if (n > 0) try w.writeAll(", ");
        if (shadow_color) |c| {
            try c.writeSpecified(w);
            try w.writeByte(' ');
        }
        for (lengths[0..length_count], 0..) |length, i| {
            if (i > 0) try w.writeByte(' ');
            if (!try writeLength(w, length)) return .keep;
        }
        if (inset) try w.writeAll(" inset");
    }
    return .written;
}

const OriginPart = enum { x, y, center, length };

fn originPart(token: []const u8) ?OriginPart {
    if (oneOf(token, &.{ "left", "right" })) return .x;
    if (oneOf(token, &.{ "top", "bottom" })) return .y;
    if (eql(token, "center")) return .center;
    if (shorthands.parseDimension(token) != null) return .length;
    return null;
}

// Always the horizontal and vertical position, in that order, then the
// depth when there is one.
fn writeOrigin(w: *Writer, text: []const u8) WriteError!Outcome {
    var tokens: Parts = .{};
    if (!split(text, .space, &tokens) or tokens.len == 0 or tokens.len > 3) return .keep;
    var x = tokens.buf[0];
    var y: []const u8 = "center";
    const first = originPart(x) orelse return .keep;
    if (tokens.len == 1) {
        if (first == .y) {
            y = x;
            x = "center";
        }
    } else {
        y = tokens.buf[1];
        const second = originPart(y) orelse return .keep;
        if (first == .y or second == .x) {
            if (first == .length or second == .length) return .keep;
            std.mem.swap([]const u8, &x, &y);
        }
    }
    try writeOriginPart(w, x) orelse return .keep;
    try w.writeByte(' ');
    try writeOriginPart(w, y) orelse return .keep;
    if (tokens.len == 3) {
        try w.writeByte(' ');
        if (!try writeLength(w, tokens.buf[2])) return .keep;
    }
    return .written;
}

fn writeOriginPart(w: *Writer, token: []const u8) WriteError!?void {
    if (shorthands.parseDimension(token) != null) {
        if (!try writeLength(w, token)) return null;
        return;
    }
    try writeLower(w, token);
}

// The dashes separated by ", ".
fn writeDasharray(w: *Writer, text: []const u8) WriteError!Outcome {
    if (eql(text, "none")) {
        try w.writeAll("none");
        return .written;
    }
    var groups: Parts = .{};
    if (!split(text, .comma, &groups)) return .keep;
    var n: usize = 0;
    for (groups.slice()) |group| {
        var dashes: Parts = .{};
        if (!split(group, .space, &dashes)) return .keep;
        for (dashes.slice()) |dash| {
            const dim = shorthands.parseDimension(dash) orelse return .keep;
            if (n > 0) try w.writeAll(", ");
            try writeDimension(w, dim);
            n += 1;
        }
    }
    return .written;
}

const ArgKind = enum { length, angle, number, rotate3d };

const transform_functions: std.StaticStringMap(struct { []const u8, ArgKind }) = .initComptime(.{
    .{ "translate", .{ "translate", .length } },
    .{ "translatex", .{ "translateX", .length } },
    .{ "translatey", .{ "translateY", .length } },
    .{ "translatez", .{ "translateZ", .length } },
    .{ "translate3d", .{ "translate3d", .length } },
    .{ "perspective", .{ "perspective", .length } },
    .{ "rotate", .{ "rotate", .angle } },
    .{ "rotatex", .{ "rotateX", .angle } },
    .{ "rotatey", .{ "rotateY", .angle } },
    .{ "rotatez", .{ "rotateZ", .angle } },
    .{ "skew", .{ "skew", .angle } },
    .{ "skewx", .{ "skewX", .angle } },
    .{ "skewy", .{ "skewY", .angle } },
    .{ "rotate3d", .{ "rotate3d", .rotate3d } },
    .{ "scale", .{ "scale", .number } },
    .{ "scalex", .{ "scaleX", .number } },
    .{ "scaley", .{ "scaleY", .number } },
    .{ "scalez", .{ "scaleZ", .number } },
    .{ "scale3d", .{ "scale3d", .number } },
    .{ "matrix", .{ "matrix", .number } },
    .{ "matrix3d", .{ "matrix3d", .number } },
});

/// A transform value in its canonical form, but with its numbers exact
/// rather than to six significant digits: what Chrome computes with, which
/// serializes rounded (scale(1.000998) reads as scale(1.001)). Null when it
/// isn't one canonical form covers.
pub fn exactTransform(arena: Allocator, raw: []const u8) Allocator.Error!?[]const u8 {
    const text = std.mem.trim(u8, raw, &std.ascii.whitespace);
    if (text.len == 0 or shorthands.usesSubstitution(text) or shorthands.cssWideKeyword(text) != null) return null;
    if (std.mem.find(u8, text, "/*") != null) return null;
    var out: Writer.Allocating = .init(arena);
    const outcome = writeTransformAs(&out.writer, text, .exact) catch return error.OutOfMemory;
    return if (outcome == .written) out.written() else null;
}

// Each function with its name in its canonical case, its arguments
// separated by ", ", a unitless zero length or angle with its unit.
fn writeTransform(w: *Writer, text: []const u8) WriteError!Outcome {
    return writeTransformAs(w, text, .serialized);
}

fn writeTransformAs(w: *Writer, text: []const u8, comptime numbers: enum { serialized, exact }) WriteError!Outcome {
    if (eql(text, "none")) {
        try w.writeAll("none");
        return .written;
    }
    var functions: Parts = .{};
    if (!split(text, .space, &functions)) return .keep;
    for (functions.slice(), 0..) |function, n| {
        const open = std.mem.findScalar(u8, function, '(') orelse return .keep;
        if (function[function.len - 1] != ')' or open > 16) return .keep;
        var lower: [16]u8 = undefined;
        const entry = transform_functions.get(std.ascii.lowerString(&lower, function[0..open])) orelse return .keep;
        var args: Parts = .{};
        if (!split(function[open + 1 .. function.len - 1], .comma, &args) or args.len == 0) return .keep;

        if (n > 0) try w.writeByte(' ');
        try w.writeAll(entry[0]);
        try w.writeByte('(');
        for (args.slice(), 0..) |arg, i| {
            if (i > 0) try w.writeAll(", ");
            const kind: ArgKind = switch (entry[1]) {
                .rotate3d => if (i == 3) .angle else .number,
                else => |k| k,
            };
            const dim = shorthands.parseDimension(arg) orelse {
                // calc() and the like, as written
                try w.writeAll(arg);
                continue;
            };
            if (dim.unit.len == 0 and kind != .number) {
                if (dim.value != 0) return .keep;
                try w.writeAll(if (kind == .angle) "0deg" else "0px");
                continue;
            }
            switch (numbers) {
                .serialized => try writeDimension(w, dim),
                .exact => {
                    try w.print("{d}", .{dim.value});
                    try writeLower(w, dim.unit);
                },
            }
        }
        try w.writeByte(')');
    }
    return .written;
}

/// A @keyframes rule's keyframe selector: its keys separated by ", ", from
/// as 0% and to as 100%. False when a key isn't one.
pub fn writeKeyframeKeys(w: *Writer, text: []const u8) WriteError!bool {
    var keys: Parts = .{};
    if (!split(text, .comma, &keys)) return false;
    for (keys.slice(), 0..) |key, i| {
        if (i > 0) try w.writeAll(", ");
        if (eql(key, "from")) {
            try w.writeAll("0%");
        } else if (eql(key, "to")) {
            try w.writeAll("100%");
        } else {
            const dim = shorthands.parseDimension(key) orelse return false;
            if (!std.mem.eql(u8, dim.unit, "%")) return false;
            try writeDimension(w, dim);
        }
    }
    return true;
}

const SelectorError = Writer.Error || error{Unsupported};

/// A selector list as Chrome serializes it (selectorText): ", " between
/// selectors, one space for a descendant combinator and around the others,
/// the same inside :is(), :not() and the like. Null when it already is, or
/// isn't one this knows (a comment, an unbalanced bracket).
pub fn selector(arena: Allocator, text: []const u8) Allocator.Error!?[]const u8 {
    if (std.mem.find(u8, text, "/*") != null) {
        return null;
    }
    var out: Writer.Allocating = .init(arena);
    writeSelectorList(&out.writer, std.mem.trim(u8, text, &std.ascii.whitespace), 0) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        error.Unsupported => return null,
    };
    if (std.mem.eql(u8, out.written(), text)) {
        return null;
    }
    return out.written();
}

fn writeSelectorList(w: *Writer, text: []const u8, depth: u8) SelectorError!void {
    if (depth > 8) return error.Unsupported;
    var start: usize = 0;
    var i: usize = 0;
    var first = true;
    while (i <= text.len) : (i += 1) {
        if (i < text.len) {
            switch (text[i]) {
                '"', '\'', '[', '(' => {
                    i = try closing(text, i);
                    continue;
                },
                '\\' => {
                    i += 1;
                    continue;
                },
                ',' => {},
                else => continue,
            }
        }
        const part = std.mem.trim(u8, text[start..@min(i, text.len)], &std.ascii.whitespace);
        if (part.len == 0) return error.Unsupported;
        if (!first) try w.writeAll(", ");
        first = false;
        try writeComplexSelector(w, part, depth);
        start = i + 1;
    }
}

// The index of what closes the string, bracket or parenthesis at `open`.
fn closing(text: []const u8, open: usize) SelectorError!usize {
    const c = text[open];
    if (c == '"' or c == '\'') {
        var i = open + 1;
        while (i < text.len) : (i += 1) {
            if (text[i] == '\\') {
                i += 1;
            } else if (text[i] == c) return i;
        }
        return error.Unsupported;
    }
    const close: u8 = if (c == '[') ']' else ')';
    var depth: usize = 0;
    var i = open;
    while (i < text.len) : (i += 1) {
        switch (text[i]) {
            '"', '\'' => i = try closing(text, i),
            '\\' => i += 1,
            else => |ch| {
                if (ch == c) depth += 1;
                if (ch == close) {
                    depth -= 1;
                    if (depth == 0) return i;
                }
            },
        }
    }
    return error.Unsupported;
}

fn writeComplexSelector(w: *Writer, text: []const u8, depth: u8) SelectorError!void {
    var wrote = false;
    // white space since the last compound: a descendant combinator
    var space = false;
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (std.ascii.isWhitespace(c)) {
            space = wrote;
            i += 1;
            continue;
        }
        if (c == '>' or c == '+' or c == '~') {
            if (wrote) try w.writeByte(' ');
            try w.writeByte(c);
            try w.writeByte(' ');
            wrote = false;
            space = false;
            i += 1;
            continue;
        }
        if (space) try w.writeByte(' ');
        space = false;
        wrote = true;
        switch (c) {
            '\\' => {
                const end = @min(i + 2, text.len);
                try w.writeAll(text[i..end]);
                i = end;
            },
            '"', '\'', '[' => {
                const end = try closing(text, i);
                try w.writeAll(text[i .. end + 1]);
                i = end + 1;
            },
            '(' => {
                const end = try closing(text, i);
                var name_start = i;
                while (name_start > 0 and (std.ascii.isAlphanumeric(text[name_start - 1]) or text[name_start - 1] == '-')) name_start -= 1;
                const inner = std.mem.trim(u8, text[i + 1 .. end], &std.ascii.whitespace);
                try w.writeByte('(');
                if (std.ascii.startsWithIgnoreCase(text[name_start..i], "nth-")) {
                    try w.writeAll(inner);
                } else {
                    try writeSelectorList(w, inner, depth + 1);
                }
                try w.writeByte(')');
                i = end + 1;
            },
            else => {
                try w.writeByte(c);
                i += 1;
            },
        }
    }
}

const testing = std.testing;

test "canonical: values as Chrome serializes them" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Chrome 155's cssText for each declaration
    const cases = [_]struct { []const u8, []const u8, ?[]const u8 }{
        .{ "animation", "spin 5s linear infinite", "5s linear 0s infinite normal none running spin" },
        .{ "animation", "none", "auto ease 0s 1 normal none running none" },
        .{ "animation", "x 1s,y 2s ease-in 1s", "1s ease 0s 1 normal none running x, 2s ease-in 1s 1 normal none running y" },
        .{ "animation", "1s x paused reverse 3", "1s ease 0s 3 reverse none paused x" },
        .{ "animation", "x 300ms steps(4,end)", "300ms steps(4) 0s 1 normal none running x" },
        .{ "animation", "x .5s cubic-bezier(.1,.2,.3,.4)", "0.5s cubic-bezier(0.1, 0.2, 0.3, 0.4) 0s 1 normal none running x" },
        .{ "animation", "x 1s infinite alternate backwards", "1s ease 0s infinite alternate backwards running x" },
        .{ "animation", "none 1s", "1s ease 0s 1 normal none running none" },
        .{ "animation", "\"q\" 1s", "1s ease 0s 1 normal none running q" },
        .{ "animation", "x 1s both,none", "1s ease 0s 1 normal both running x, auto ease 0s 1 normal none running none" },
        .{ "animation", "linear x", "auto linear 0s 1 normal none running x" },
        .{ "animation", "infinite 1s", "1s ease 0s infinite normal none running none" },
        .{ "animation", "x 1.5s 2.5 forwards", "1.5s ease 0s 2.5 normal forwards running x" },
        .{ "animation", "auto ease 0s 1 normal none running none", "auto ease 0s 1 normal none running none" },
        .{ "animation", "x 1s 2s 3s", null },
        .{ "transition", "all 0.1s ease-in", "0.1s ease-in" },
        .{ "transition", "opacity .3s", "opacity 0.3s" },
        .{ "transition", "all 0s ease 0s", "all" },
        .{ "transition", "none", "none" },
        .{ "transition", "opacity 1s,transform 2s ease-in 1s", "opacity 1s, transform 2s ease-in 1s" },
        .{ "transition", "color .2s ease", "color 0.2s" },
        .{ "transition", "transform .3s cubic-bezier(.4,0,.2,1)", "transform 0.3s cubic-bezier(0.4, 0, 0.2, 1)" },
        .{ "transition", "opacity 1s 2s", "opacity 1s 2s" },
        .{ "transition", "none 1s", "none 1s" },
        .{ "transition", "all 1s allow-discrete", "1s allow-discrete" },
        .{ "box-shadow", "inset 0 0 0 #228b49", "rgb(34, 139, 73) 0px 0px 0px inset" },
        .{ "box-shadow", "0 1px 2px rgba(0,0,0,.2)", "rgba(0, 0, 0, 0.2) 0px 1px 2px" },
        .{ "box-shadow", "0 0 0 1px #fff,inset 0 1px red", "rgb(255, 255, 255) 0px 0px 0px 1px, red 0px 1px inset" },
        .{ "box-shadow", "inset 1px 1px", "1px 1px inset" },
        .{ "box-shadow", "1px 1px 0 0 currentColor", "currentcolor 1px 1px 0px 0px" },
        .{ "text-shadow", "0 1px 0 #fff", "rgb(255, 255, 255) 0px 1px 0px" },
        .{ "fill", "#fff", "rgb(255, 255, 255)" },
        .{ "stroke", "#abc", "rgb(170, 187, 204)" },
        .{ "background", "#fff", "rgb(255, 255, 255)" },
        .{ "transform-origin", "center", "center center" },
        .{ "transform-origin", "left", "left center" },
        .{ "transform-origin", "top", "center top" },
        .{ "transform-origin", "10px", "10px center" },
        .{ "transform-origin", "top left", "left top" },
        .{ "transform-origin", "top center", "center top" },
        .{ "transform-origin", "0 0", "0px 0px" },
        .{ "transform-origin", "10px 20px 30px", "10px 20px 30px" },
        .{ "stroke-dasharray", "0,100,0", "0, 100, 0" },
        .{ "stroke-dasharray", "5 10", "5, 10" },
        .{ "stroke-dasharray", ".5 1.5", "0.5, 1.5" },
        .{ "transform", "rotate(0)", "rotate(0deg)" },
        .{ "transform", "translateY(0)", "translateY(0px)" },
        .{ "transform", "translate(0,0)", "translate(0px, 0px)" },
        .{ "transform", "scale3d(1,1,1)", "scale3d(1, 1, 1)" },
        .{ "transform", "translate(-50%,-50%) rotate(45deg)", "translate(-50%, -50%) rotate(45deg)" },
        .{ "transform", "rotate(-12deg) scale(.6)", "rotate(-12deg) scale(0.6)" },
        .{ "transform", "translate3d(0,0,0)", "translate3d(0px, 0px, 0px)" },
    };
    for (cases) |case| {
        const result = try value(a, case[0], case[1]);
        if (case[2]) |expected| {
            try testing.expectEqualStrings(expected, result.value);
        } else {
            try testing.expect(result == .invalid);
        }
    }
    // kept as written
    for ([_]struct { []const u8, []const u8 }{
        .{ "fill", "none" },
        .{ "fill", "url(#g)" },
        .{ "animation", "inherit" },
        .{ "animation", "x var(--d)" },
        .{ "background", "url(a.png)" },
        .{ "color", "#fff" },
    }) |case| {
        try testing.expect(try value(a, case[0], case[1]) == .unchecked);
    }
}

test "canonical: selectors" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "a,b", "a, b" },
        .{ "a>b", "a > b" },
        .{ "a  >  b", "a > b" },
        .{ "a+b", "a + b" },
        .{ "a~b", "a ~ b" },
        .{ "a   b", "a b" },
        .{ "a\n>\tb", "a > b" },
        .{ "a:not(.x,.y)", "a:not(.x, .y)" },
        .{ ":is(a,b) c", ":is(a, b) c" },
        .{ "li:nth-child(2n+1)", "li:nth-child(2n+1)" },
        .{ "a::before , b", "a::before, b" },
        .{ "input:checked~.x::after", "input:checked ~ .x::after" },
        .{ ":has(>a)", ":has(> a)" },
        .{ "[data-x='a,b']", "[data-x='a,b']" },
        .{ ".a\\,b,.c", ".a\\,b, .c" },
    };
    for (cases) |case| {
        const result = try selector(a, case[0]) orelse case[0];
        try testing.expectEqualStrings(case[1], result);
    }
    try testing.expect(try selector(a, "a /* x */ b") == null);
    try testing.expect(try selector(a, "a[b") == null);
}

test "canonical: keyframe keys" {
    var buf: [64]u8 = undefined;
    var w = Writer.fixed(&buf);
    try testing.expect(try writeKeyframeKeys(&w, "FROM, 50%,to"));
    try testing.expectEqualStrings("0%, 50%, 100%", w.buffered());
    var w2 = Writer.fixed(&buf);
    try testing.expect(!try writeKeyframeKeys(&w2, "middle"));
}
