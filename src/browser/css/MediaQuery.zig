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

//! Media-query evaluator for inline `<style>` @media rules and
//! `window.matchMedia()`. External `<link rel="stylesheet">` fetch is not
//! implemented and not in scope here.
//!
//! Media Queries Level 4/5, evaluated as desktop Chrome reports on a mouse-
//! driven, 8-bit sRGB screen, in light mode with no accessibility preference:
//!   - Media types: `all` and `screen` match; `print`, `speech` and the
//!     deprecated types are valid but never match.
//!   - Range features: `width`, `height`, `aspect-ratio`, their `device-*`
//!     forms (against window.screen), `resolution`, `color`, `color-index`,
//!     `monochrome`, `-webkit-device-pixel-ratio` and the viewport segments,
//!     in `min-`/`max-` and range (`<`, `<=`, `>`, `>=`, `=`) syntax.
//!   - Discrete features: `pointer`, `hover`, their `any-*` forms,
//!     `color-gamut`, `display-mode`, `update`, `scripting`, `prefers-*`,
//!     `forced-colors`, `dynamic-range`, `overflow-*`, `device-posture`,
//!     `orientation`, `grid` and `-webkit-transform-3d`.
//!   - Conditions: `and`, `or`, `not`, `only`, nesting, and `,` lists.
//!
//! The logic is three-valued: a feature this browser doesn't support, or a
//! value it can't parse, is "unknown", and so is `not` of it. A query matches
//! only when it comes out true. A syntax error makes that query `not all`;
//! the other comma-separated queries are still evaluated.

const std = @import("std");

const Viewport = @import("../Viewport.zig");

/// Returns true if `query` matches the given viewport. Comma-separated
/// queries are evaluated independently and combined with OR.
pub fn matches(query: []const u8, viewport: Viewport) bool {
    // Reject any input with an unbalanced `/* ...` before parsing. Every
    // downstream scanner is comment-aware but only on the assumption that
    // each comment is closed; an unterminated one would otherwise silently
    // swallow the rest of the input and could flip a partially-parsed query
    // to `true`.
    if (hasUnterminatedComment(query)) return false;

    // An empty list matches everything.
    var rest = trimWsAndComments(query);
    if (rest.len == 0) return true;

    while (rest.len > 0) {
        const cut = nextTopLevelComma(rest);
        const piece = trimWsAndComments(rest[0..cut]);
        if (piece.len > 0 and matchesSingle(piece, viewport)) return true;
        if (cut == rest.len) break;
        rest = rest[cut + 1 ..];
    }
    return false;
}

/// Returns true if `s` contains an opening `/*` without a matching `*/`.
/// Called once at the top of `matches`; lets every other scanner trust that
/// comments are balanced.
fn hasUnterminatedComment(s: []const u8) bool {
    var i: usize = 0;
    while (i + 1 < s.len) {
        if (s[i] == '/' and s[i + 1] == '*') {
            const close = std.mem.findPos(u8, s, i + 2, "*/") orelse return true;
            i = close + 2;
            continue;
        }
        i += 1;
    }
    return false;
}

/// Advance `i` past any whitespace and `/* ... */` comments. Assumes
/// comments are balanced (see `hasUnterminatedComment`); an unterminated
/// comment encountered defensively returns `s.len` so the caller breaks out.
fn skipWsAndComments(s: []const u8, start: usize) usize {
    var i = start;
    while (i < s.len) {
        if (std.ascii.isWhitespace(s[i])) {
            i += 1;
        } else if (i + 1 < s.len and s[i] == '/' and s[i + 1] == '*') {
            const close = std.mem.findPos(u8, s, i + 2, "*/") orelse return s.len;
            i = close + 2;
        } else break;
    }
    return i;
}

/// Strip leading and trailing whitespace and `/* ... */` comments from `s`.
/// Interior trivia is preserved; token-by-token scanners skip it as they go.
fn trimWsAndComments(s: []const u8) []const u8 {
    var start: usize = 0;
    var end: usize = s.len;
    while (start < end) {
        if (std.ascii.isWhitespace(s[start])) {
            start += 1;
        } else if (start + 1 < end and s[start] == '/' and s[start + 1] == '*') {
            const close = std.mem.findPos(u8, s, start + 2, "*/") orelse return s[start..end];
            start = close + 2;
        } else break;
    }
    while (end > start) {
        if (std.ascii.isWhitespace(s[end - 1])) {
            end -= 1;
        } else if (end >= start + 2 and s[end - 1] == '/' and s[end - 2] == '*') {
            const open_rel = std.mem.findLast(u8, s[start .. end - 2], "/*") orelse return s[start..end];
            end = start + open_rel;
        } else break;
    }
    return s[start..end];
}

/// First occurrence of `needle` in `s` that is not inside a `/* ... */`
/// comment. Comments are assumed balanced (see `hasUnterminatedComment`).
fn indexOfScalarSkippingComments(s: []const u8, needle: u8) ?usize {
    var i: usize = 0;
    while (i < s.len) {
        if (i + 1 < s.len and s[i] == '/' and s[i + 1] == '*') {
            const close = std.mem.findPos(u8, s, i + 2, "*/") orelse return null;
            i = close + 2;
            continue;
        }
        if (s[i] == needle) return i;
        i += 1;
    }
    return null;
}

fn nextTopLevelComma(s: []const u8) usize {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (i + 1 < s.len and s[i] == '/' and s[i + 1] == '*') {
            const close = std.mem.findPos(u8, s, i + 2, "*/") orelse return s.len;
            i = close + 2;
            continue;
        }
        switch (s[i]) {
            '(' => depth += 1,
            ')' => if (depth > 0) {
                depth -= 1;
            },
            ',' => if (depth == 0) return i,
            else => {},
        }
        i += 1;
    }
    return s.len;
}

/// Only `all` and `screen` match. Every other media type, the deprecated ones
/// included, is valid but never matches.
fn mediaTypeMatches(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "all") or std.ascii.eqlIgnoreCase(name, "screen");
}

/// Words that can't name a media type: one in that position is a syntax error.
const reserved_types = [_][]const u8{ "and", "or", "not", "only", "layer" };

/// A media condition's truth value, in the Kleene logic of MQ4 §3. `null` is
/// "unknown": what a feature this browser doesn't support, or a value it can't
/// parse, evaluates to. A query matches only when it comes out `true`, so
/// `not (foo)` is false.
const Truth = ?bool;

fn and3(a: Truth, b: Truth) Truth {
    if (a == false or b == false) return false;
    if (a == null or b == null) return null;
    return true;
}

fn or3(a: Truth, b: Truth) Truth {
    if (a == true or b == true) return true;
    if (a == null or b == null) return null;
    return false;
}

fn not3(a: Truth) Truth {
    const value = a orelse return null;
    return !value;
}

/// One comma-separated query, parsed and evaluated in one pass. A syntax
/// error makes the query `not all`.
const Parser = struct {
    s: []const u8,
    i: usize = 0,
    viewport: Viewport,

    const Error = error{Syntax};

    fn skip(self: *Parser) void {
        self.i = skipWsAndComments(self.s, self.i);
    }

    fn atEnd(self: *Parser) bool {
        self.skip();
        return self.i >= self.s.len;
    }

    /// The identifier at the cursor, left unconsumed.
    fn peekIdent(self: *Parser) ?[]const u8 {
        self.skip();
        var end = self.i;
        while (end < self.s.len and isIdentChar(self.s[end])) end += 1;
        if (end == self.i) return null;
        return self.s[self.i..end];
    }

    /// Consumes `keyword` when it is the identifier at the cursor. Followed
    /// straight by `(` it would be a function token, which is an error here.
    fn eat(self: *Parser, keyword: []const u8) Error!bool {
        const ident = self.peekIdent() orelse return false;
        if (!std.ascii.eqlIgnoreCase(ident, keyword)) return false;
        self.i += ident.len;
        if (self.i < self.s.len and self.s[self.i] == '(') return error.Syntax;
        return true;
    }

    /// <media-query> = <media-condition>
    ///   | [ not | only ]? <media-type> [ and <media-condition-without-or> ]?
    fn query(self: *Parser) Error!Truth {
        if (self.startsCondition()) return self.condition(true);

        const negate = try self.eat("not");
        if (!negate) _ = try self.eat("only");

        const name = self.peekIdent() orelse return error.Syntax;
        for (reserved_types) |reserved| {
            if (std.ascii.eqlIgnoreCase(name, reserved)) return error.Syntax;
        }
        self.i += name.len;
        if (self.i < self.s.len and self.s[self.i] == '(') return error.Syntax;

        var result: Truth = mediaTypeMatches(name);
        if (try self.eat("and")) {
            result = and3(result, try self.condition(false));
        }
        return if (negate) not3(result) else result;
    }

    /// Whether a <media-condition> starts at the cursor: `(`, or `not (`.
    fn startsCondition(self: *Parser) bool {
        self.skip();
        if (self.i < self.s.len and self.s[self.i] == '(') return true;
        const ident = self.peekIdent() orelse return false;
        if (!std.ascii.eqlIgnoreCase(ident, "not")) return false;
        const after = self.i + ident.len;
        if (after >= self.s.len or self.s[after] == '(') return false;
        const next = skipWsAndComments(self.s, after);
        return next < self.s.len and self.s[next] == '(';
    }

    /// <media-condition>: `not` and one operand, or operands joined all by
    /// `and` or all by `or`. After a media type, `or` is not allowed.
    fn condition(self: *Parser, allow_or: bool) Error!Truth {
        if (try self.eat("not")) return not3(try self.inParens());

        var result = try self.inParens();
        if (try self.eat("and")) {
            result = and3(result, try self.inParens());
            while (try self.eat("and")) result = and3(result, try self.inParens());
        } else if (allow_or and try self.eat("or")) {
            result = or3(result, try self.inParens());
            while (try self.eat("or")) result = or3(result, try self.inParens());
        }
        return result;
    }

    /// <media-in-parens>: a nested condition, a media feature, or anything
    /// else in parentheses, which is unknown.
    fn inParens(self: *Parser) Error!Truth {
        self.skip();
        if (self.i >= self.s.len or self.s[self.i] != '(') return error.Syntax;
        // The end of the input closes an unterminated block, per CSS Syntax.
        const close = findClosingParen(self.s, self.i) orelse self.s.len;
        const inner = self.s[self.i + 1 .. close];
        self.i = @min(close + 1, self.s.len);

        var nested: Parser = .{ .s = inner, .viewport = self.viewport };
        if (nested.startsCondition()) {
            const result = nested.condition(true) catch return null;
            return if (nested.atEnd()) result else null;
        }
        return evalFeature(inner, self.viewport);
    }
};

fn matchesSingle(query: []const u8, viewport: Viewport) bool {
    var parser: Parser = .{ .s = query, .viewport = viewport };
    const result = parser.query() catch return false;
    return parser.atEnd() and result == true;
}

fn findClosingParen(s: []const u8, open: usize) ?usize {
    std.debug.assert(s[open] == '(');
    var depth: usize = 1;
    var i = open + 1;
    while (i < s.len) {
        if (i + 1 < s.len and s[i] == '/' and s[i + 1] == '*') {
            const close = std.mem.findPos(u8, s, i + 2, "*/") orelse return null;
            i = close + 2;
            continue;
        }
        if (s[i] == '(') {
            depth += 1;
        } else if (s[i] == ')') {
            depth -= 1;
            if (depth == 0) return i;
        }
        i += 1;
    }
    return null;
}

/// Non-ASCII bytes are identifier characters in CSS.
fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c >= 0x80;
}

fn isIdent(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| {
        if (!isIdentChar(c)) return false;
    }
    return true;
}

/// Copies `s` into `buf` with each comment replaced by a space, or returns
/// null when it doesn't fit: no real media feature is that long.
fn stripComments(s: []const u8, buf: []u8) ?[]const u8 {
    var len: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (i + 1 < s.len and s[i] == '/' and s[i + 1] == '*') {
            const close = std.mem.findPos(u8, s, i + 2, "*/") orelse s.len;
            i = @min(close + 2, s.len);
            if (len == buf.len) return null;
            buf[len] = ' ';
            len += 1;
            continue;
        }
        if (len == buf.len) return null;
        buf[len] = s[i];
        len += 1;
        i += 1;
    }
    return buf[0..len];
}

/// The inside of `( ... )`: `name`, `name: value`, or the range forms
/// `name < value`, `value < name` and `value < name < value`.
fn evalFeature(raw: []const u8, viewport: Viewport) Truth {
    var buf: [256]u8 = undefined;
    const stripped = stripComments(raw, &buf) orelse return null;
    const text = std.mem.trim(u8, stripped, &std.ascii.whitespace);
    if (text.len == 0) return null;

    if (std.mem.findAny(u8, text, "<>=") != null) {
        return evalRange(text, viewport);
    }
    if (std.mem.findScalar(u8, text, ':')) |colon| {
        const name = std.mem.trim(u8, text[0..colon], &std.ascii.whitespace);
        const value = std.mem.trim(u8, text[colon + 1 ..], &std.ascii.whitespace);
        if (!isIdent(name) or value.len == 0) return null;
        return evalPlain(name, value, viewport);
    }
    if (!isIdent(text)) return null;
    return evalBoolean(text, viewport);
}

/// A feature whose value is one of a set of keywords. `value` is what this
/// browser reports: a desktop with a mouse and an 8-bit sRGB screen, in light
/// mode, with no accessibility preference set, as Chrome reports there.
const Discrete = struct {
    name: []const u8,
    value: []const u8,
    /// Every value the feature accepts. Any other is unknown.
    values: []const []const u8,
    /// What the boolean form `(name)` evaluates to: false when `value` is the
    /// feature's "none" value.
    boolean: bool,

    fn find(name: []const u8) ?*const Discrete {
        for (&discrete_features) |*feature| {
            if (std.ascii.eqlIgnoreCase(feature.name, name)) return feature;
        }
        return null;
    }

    fn matches(self: *const Discrete, value: []const u8) Truth {
        for (self.values) |v| {
            if (std.ascii.eqlIgnoreCase(v, value)) return std.ascii.eqlIgnoreCase(self.value, value);
        }
        return null;
    }
};

const pointer_values = [_][]const u8{ "none", "coarse", "fine" };
const hover_values = [_][]const u8{ "none", "hover" };
const preference_values = [_][]const u8{ "no-preference", "reduce" };

// Chrome doesn't support `inverted-colors`, `prefers-reduced-data`, `scan`
// or `video-dynamic-range`: they're unknown, as they are there.
const discrete_features = [_]Discrete{
    .{ .name = "pointer", .value = "fine", .values = &pointer_values, .boolean = true },
    .{ .name = "any-pointer", .value = "fine", .values = &pointer_values, .boolean = true },
    .{ .name = "hover", .value = "hover", .values = &hover_values, .boolean = true },
    .{ .name = "any-hover", .value = "hover", .values = &hover_values, .boolean = true },
    .{ .name = "color-gamut", .value = "srgb", .values = &.{ "srgb", "p3", "rec2020" }, .boolean = true },
    .{ .name = "display-mode", .value = "browser", .values = &.{ "browser", "fullscreen", "standalone", "minimal-ui", "picture-in-picture", "window-controls-overlay", "borderless", "tabbed" }, .boolean = true },
    .{ .name = "update", .value = "fast", .values = &.{ "none", "slow", "fast" }, .boolean = true },
    .{ .name = "scripting", .value = "enabled", .values = &.{ "none", "initial-only", "enabled" }, .boolean = true },
    .{ .name = "prefers-color-scheme", .value = "light", .values = &.{ "light", "dark" }, .boolean = true },
    .{ .name = "prefers-reduced-motion", .value = "no-preference", .values = &preference_values, .boolean = false },
    .{ .name = "prefers-reduced-transparency", .value = "no-preference", .values = &preference_values, .boolean = false },
    .{ .name = "prefers-contrast", .value = "no-preference", .values = &.{ "no-preference", "more", "less", "custom" }, .boolean = false },
    .{ .name = "forced-colors", .value = "none", .values = &.{ "none", "active" }, .boolean = false },
    .{ .name = "dynamic-range", .value = "standard", .values = &.{ "standard", "high" }, .boolean = true },
    .{ .name = "overflow-block", .value = "scroll", .values = &.{ "none", "scroll", "paged" }, .boolean = true },
    .{ .name = "overflow-inline", .value = "scroll", .values = &.{ "none", "scroll" }, .boolean = true },
    .{ .name = "device-posture", .value = "continuous", .values = &.{ "continuous", "folded" }, .boolean = true },
};

/// A feature with a numeric value.
const Numeric = enum {
    width,
    height,
    @"device-width",
    @"device-height",
    @"aspect-ratio",
    @"device-aspect-ratio",
    resolution,
    color,
    @"color-index",
    monochrome,
    @"-webkit-device-pixel-ratio",
    @"horizontal-viewport-segments",
    @"vertical-viewport-segments",
    grid,
    @"-webkit-transform-3d",

    const Kind = enum { length, ratio, resolution, integer, number };

    fn find(name: []const u8) ?Numeric {
        for (std.enums.values(Numeric)) |feature| {
            if (std.ascii.eqlIgnoreCase(@tagName(feature), name)) return feature;
        }
        return null;
    }

    fn kind(self: Numeric) Kind {
        return switch (self) {
            .width, .height, .@"device-width", .@"device-height" => .length,
            .@"aspect-ratio", .@"device-aspect-ratio" => .ratio,
            .resolution => .resolution,
            .@"-webkit-device-pixel-ratio" => .number,
            .color, .@"color-index", .monochrome, .@"horizontal-viewport-segments", .@"vertical-viewport-segments", .grid, .@"-webkit-transform-3d" => .integer,
        };
    }

    /// Whether `min-`/`max-` forms exist.
    fn hasMinMax(self: Numeric) bool {
        return switch (self) {
            .@"horizontal-viewport-segments", .@"vertical-viewport-segments", .grid, .@"-webkit-transform-3d" => false,
            else => true,
        };
    }

    /// Whether the range forms `(name < value)` apply.
    fn isRange(self: Numeric) bool {
        return switch (self) {
            .grid, .@"-webkit-transform-3d" => false,
            else => true,
        };
    }

    fn current(self: Numeric, viewport: Viewport) f64 {
        return switch (self) {
            .width => @floatFromInt(viewport.width),
            .height => @floatFromInt(viewport.height),
            .@"aspect-ratio" => ratio(viewport.width, viewport.height),
            // The device is window.screen, which scripts cross-check.
            .@"device-width" => @floatFromInt(viewport.screen().width),
            .@"device-height" => @floatFromInt(viewport.screen().height),
            .@"device-aspect-ratio" => blk: {
                const screen = viewport.screen();
                break :blk ratio(screen.width, screen.height);
            },
            .resolution, .@"-webkit-device-pixel-ratio" => viewport.scale,
            .color => 8,
            .@"color-index", .monochrome, .grid => 0,
            .@"horizontal-viewport-segments", .@"vertical-viewport-segments", .@"-webkit-transform-3d" => 1,
        };
    }

    fn parse(self: Numeric, value: []const u8, viewport: Viewport) ?f64 {
        return switch (self.kind()) {
            .length => parseLength(value, viewport),
            .ratio => parseRatio(value),
            .resolution => parseResolution(value),
            .integer => parseInteger(value),
            .number => parsePlainNumber(value),
        };
    }
};

fn ratio(width: u32, height: u32) f64 {
    const w: f64 = @floatFromInt(width);
    const h: f64 = @floatFromInt(height);
    return if (h == 0) std.math.inf(f64) else w / h;
}

fn evalBoolean(name: []const u8, viewport: Viewport) Truth {
    if (Discrete.find(name)) |feature| return feature.boolean;
    if (std.ascii.eqlIgnoreCase(name, "orientation")) return true;
    const feature = Numeric.find(name) orelse return null;
    return feature.current(viewport) != 0;
}

const Comparison = enum { eq, min, max };

fn evalPlain(name: []const u8, value: []const u8, viewport: Viewport) Truth {
    if (Discrete.find(name)) |feature| return feature.matches(value);
    if (std.ascii.eqlIgnoreCase(name, "orientation")) {
        const landscape = viewport.width >= viewport.height;
        if (std.ascii.eqlIgnoreCase(value, "landscape")) return landscape;
        if (std.ascii.eqlIgnoreCase(value, "portrait")) return !landscape;
        return null;
    }

    var base = name;
    var comparison: Comparison = .eq;
    if (std.ascii.eqlIgnoreCase(name, "-webkit-min-device-pixel-ratio")) {
        base = "-webkit-device-pixel-ratio";
        comparison = .min;
    } else if (std.ascii.eqlIgnoreCase(name, "-webkit-max-device-pixel-ratio")) {
        base = "-webkit-device-pixel-ratio";
        comparison = .max;
    } else if (std.ascii.startsWithIgnoreCase(name, "min-")) {
        base = name[4..];
        comparison = .min;
    } else if (std.ascii.startsWithIgnoreCase(name, "max-")) {
        base = name[4..];
        comparison = .max;
    }

    const feature = Numeric.find(base) orelse return null;
    if (comparison != .eq and !feature.hasMinMax()) return null;
    const wanted = feature.parse(value, viewport) orelse return null;
    const actual = feature.current(viewport);
    return switch (comparison) {
        .eq => actual == wanted,
        .min => actual >= wanted,
        .max => actual <= wanted,
    };
}

const Op = enum { lt, le, gt, ge, eq };

fn compare(a: f64, op: Op, b: f64) bool {
    return switch (op) {
        .lt => a < b,
        .le => a <= b,
        .gt => a > b,
        .ge => a >= b,
        .eq => a == b,
    };
}

fn evalRange(text: []const u8, viewport: Viewport) Truth {
    var parts: [3][]const u8 = undefined;
    var ops: [2]Op = undefined;
    var op_count: usize = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (c != '<' and c != '>' and c != '=') {
            i += 1;
            continue;
        }
        if (op_count == ops.len) return null;
        var op: Op = switch (c) {
            '<' => .lt,
            '>' => .gt,
            else => .eq,
        };
        var len: usize = 1;
        if (c != '=' and i + 1 < text.len and text[i + 1] == '=') {
            op = if (c == '<') .le else .ge;
            len = 2;
        }
        parts[op_count] = std.mem.trim(u8, text[start..i], &std.ascii.whitespace);
        ops[op_count] = op;
        op_count += 1;
        i += len;
        start = i;
    }
    parts[op_count] = std.mem.trim(u8, text[start..], &std.ascii.whitespace);
    for (parts[0 .. op_count + 1]) |part| {
        if (part.len == 0) return null;
    }

    if (op_count == 1) {
        if (Numeric.find(parts[0])) |feature| {
            if (!feature.isRange()) return null;
            const value = feature.parse(parts[1], viewport) orelse return null;
            return compare(feature.current(viewport), ops[0], value);
        }
        const feature = Numeric.find(parts[1]) orelse return null;
        if (!feature.isRange()) return null;
        const value = feature.parse(parts[0], viewport) orelse return null;
        return compare(value, ops[0], feature.current(viewport));
    }

    // `value < name < value`: both operators point the same way, and neither
    // is `=`.
    const feature = Numeric.find(parts[1]) orelse return null;
    if (!feature.isRange()) return null;
    const ascending = (ops[0] == .lt or ops[0] == .le) and (ops[1] == .lt or ops[1] == .le);
    const descending = (ops[0] == .gt or ops[0] == .ge) and (ops[1] == .gt or ops[1] == .ge);
    if (!ascending and !descending) return null;
    const low = feature.parse(parts[0], viewport) orelse return null;
    const high = feature.parse(parts[2], viewport) orelse return null;
    const actual = feature.current(viewport);
    return compare(low, ops[0], actual) and compare(actual, ops[1], high);
}

/// A CSS <number> at the start of `text`, and the unit that follows it.
const Number = struct {
    value: f64,
    integer: bool,
    unit: []const u8,
};

fn parseNumber(text: []const u8) ?Number {
    var i: usize = 0;
    var negative = false;
    if (i < text.len and (text[i] == '+' or text[i] == '-')) {
        negative = text[i] == '-';
        i += 1;
    }
    const digits_start = i;
    while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
    var integer = true;
    var has_digits = i > digits_start;
    if (i + 1 < text.len and text[i] == '.' and std.ascii.isDigit(text[i + 1])) {
        integer = false;
        i += 1;
        while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
        has_digits = true;
    }
    if (!has_digits) return null;
    // An exponent only when digits follow: `1em` is one em.
    if (i < text.len and (text[i] == 'e' or text[i] == 'E')) {
        var j = i + 1;
        if (j < text.len and (text[j] == '+' or text[j] == '-')) j += 1;
        if (j < text.len and std.ascii.isDigit(text[j])) {
            while (j < text.len and std.ascii.isDigit(text[j])) j += 1;
            integer = false;
            i = j;
        }
    }
    const magnitude = std.fmt.parseFloat(f64, text[digits_start..i]) catch return null;
    if (!std.math.isFinite(magnitude)) return null;
    return .{ .value = if (negative) -magnitude else magnitude, .integer = integer, .unit = text[i..] };
}

/// A length in CSS px. `em` and `rem` are the 16px initial font size; `vw`
/// and `vh` the viewport.
fn parseLength(text: []const u8, viewport: Viewport) ?f64 {
    const number = parseNumber(text) orelse return null;
    if (number.unit.len == 0) {
        return if (number.value == 0) 0 else null;
    }
    const width: f64 = @floatFromInt(viewport.width);
    const height: f64 = @floatFromInt(viewport.height);
    const units = [_]struct { name: []const u8, px: f64 }{
        .{ .name = "px", .px = 1 },
        .{ .name = "em", .px = 16 },
        .{ .name = "rem", .px = 16 },
        .{ .name = "ex", .px = 8 },
        .{ .name = "ch", .px = 8 },
        .{ .name = "in", .px = 96 },
        .{ .name = "cm", .px = 96.0 / 2.54 },
        .{ .name = "mm", .px = 96.0 / 25.4 },
        .{ .name = "q", .px = 96.0 / 101.6 },
        .{ .name = "pt", .px = 96.0 / 72.0 },
        .{ .name = "pc", .px = 16 },
        .{ .name = "vw", .px = width / 100 },
        .{ .name = "vh", .px = height / 100 },
        .{ .name = "vmin", .px = @min(width, height) / 100 },
        .{ .name = "vmax", .px = @max(width, height) / 100 },
    };
    for (units) |unit| {
        if (std.ascii.eqlIgnoreCase(number.unit, unit.name)) return number.value * unit.px;
    }
    return null;
}

/// `<number> [ / <number> ]?`, neither negative. `n / 0` is infinitely wide.
fn parseRatio(text: []const u8) ?f64 {
    const slash = std.mem.findScalar(u8, text, '/') orelse return parseRatioTerm(text);
    const numerator = parseRatioTerm(std.mem.trim(u8, text[0..slash], &std.ascii.whitespace)) orelse return null;
    const denominator = parseRatioTerm(std.mem.trim(u8, text[slash + 1 ..], &std.ascii.whitespace)) orelse return null;
    if (denominator == 0) return std.math.inf(f64);
    return numerator / denominator;
}

fn parseRatioTerm(text: []const u8) ?f64 {
    const value = parsePlainNumber(text) orelse return null;
    return if (value < 0) null else value;
}

/// A resolution in dppx. A unitless value is invalid, even 0.
fn parseResolution(text: []const u8) ?f64 {
    const number = parseNumber(text) orelse return null;
    if (number.value < 0) return null;
    if (std.ascii.eqlIgnoreCase(number.unit, "dppx") or std.ascii.eqlIgnoreCase(number.unit, "x")) return number.value;
    if (std.ascii.eqlIgnoreCase(number.unit, "dpi")) return number.value / 96;
    if (std.ascii.eqlIgnoreCase(number.unit, "dpcm")) return number.value * 2.54 / 96;
    return null;
}

fn parseInteger(text: []const u8) ?f64 {
    const number = parseNumber(text) orelse return null;
    if (!number.integer or number.unit.len != 0) return null;
    return number.value;
}

fn parsePlainNumber(text: []const u8) ?f64 {
    const number = parseNumber(text) orelse return null;
    if (number.unit.len != 0) return null;
    return number.value;
}

const testing = std.testing;

test "MediaQuery: an empty list matches" {
    try testing.expect(matches("", Viewport.default));
    try testing.expect(matches("   ", Viewport.default));
}

test "MediaQuery: bare media types" {
    const v = Viewport.default;
    try testing.expect(matches("all", v));
    try testing.expect(matches("screen", v));
    try testing.expect(matches("ALL", v));
    try testing.expect(matches("Screen", v));
    try testing.expect(!matches("print", v));
    try testing.expect(!matches("speech", v));
    try testing.expect(!matches("tv", v));
}

test "MediaQuery: unknown ident is false" {
    try testing.expect(!matches("foo", Viewport.default));
    try testing.expect(!matches("braille", Viewport.default));
}

test "MediaQuery: min-width on 1920x1080 viewport" {
    const v = Viewport.default;
    try testing.expect(matches("(min-width: 1px)", v));
    try testing.expect(matches("(min-width: 600px)", v));
    try testing.expect(matches("(min-width: 1920px)", v));
    try testing.expect(!matches("(min-width: 1921px)", v));
    try testing.expect(!matches("(min-width: 3000px)", v));
}

test "MediaQuery: max-width" {
    const v = Viewport.default;
    try testing.expect(matches("(max-width: 1920px)", v));
    try testing.expect(matches("(max-width: 2000px)", v));
    try testing.expect(!matches("(max-width: 1919px)", v));
    try testing.expect(!matches("(max-width: 0)", v));
}

test "MediaQuery: width (exact)" {
    const v = Viewport.default;
    try testing.expect(matches("(width: 1920px)", v));
    try testing.expect(!matches("(width: 1921px)", v));
    try testing.expect(!matches("(width: 1919px)", v));
}

test "MediaQuery: min-height / max-height / height" {
    const v = Viewport.default;
    try testing.expect(matches("(min-height: 1080px)", v));
    try testing.expect(!matches("(min-height: 1081px)", v));
    try testing.expect(matches("(max-height: 1080px)", v));
    try testing.expect(!matches("(max-height: 1079px)", v));
    try testing.expect(matches("(height: 1080px)", v));
    try testing.expect(!matches("(height: 1081px)", v));
}

test "MediaQuery: device-width / device-height" {
    // device-* follow the screen, not the viewport: emulate a 1920x1080 one.
    const v: Viewport = .{ .width = 1280, .height = 720, .screen_width = 1920, .screen_height = 1080 };
    try testing.expect(!matches("(device-width: 1280px)", v));
    try testing.expect(matches("(min-device-width: 1px)", v));
    try testing.expect(matches("(min-device-width: 1920px)", v));
    try testing.expect(!matches("(min-device-width: 1921px)", v));
    try testing.expect(matches("(max-device-width: 1920px)", v));
    try testing.expect(!matches("(max-device-width: 1919px)", v));
    try testing.expect(matches("(device-width: 1920px)", v));
    try testing.expect(!matches("(device-width: 1919px)", v));

    try testing.expect(matches("(min-device-height: 1080px)", v));
    try testing.expect(!matches("(min-device-height: 1081px)", v));
    try testing.expect(matches("(max-device-height: 1080px)", v));
    try testing.expect(!matches("(max-device-height: 1079px)", v));
    try testing.expect(matches("(device-height: 1080px)", v));
    try testing.expect(!matches("(device-height: 1081px)", v));

    // boolean form and case-insensitivity
    try testing.expect(matches("(device-width)", v));
    try testing.expect(matches("(device-height)", v));
    try testing.expect(matches("(MIN-DEVICE-WIDTH: 1px)", v));

    // same unit and malformed-value handling as the non-device features
    try testing.expect(matches("(min-device-width: 120em)", v)); // 1920px
    try testing.expect(!matches("(min-device-width: 121em)", v));
    try testing.expect(!matches("(max-device-width: -1999px)", v));
    try testing.expect(!matches("(min-device-width: foo)", v));
    try testing.expect(matches("(min-device-width: 0)", v));

    // `device-*` on a viewport smaller than the query, and combined queries
    const small = Viewport{ .width = 375, .height = 667, .screen_width = 375, .screen_height = 667 };
    try testing.expect(!matches("(min-device-width: 1024px)", small));

    // Without an emulated screen, the desktop screen holding the window.
    const screen = Viewport.default.screen();
    var buf: [64]u8 = undefined;
    try testing.expect(matches(try std.fmt.bufPrint(&buf, "(device-width: {d}px)", .{screen.width}), Viewport.default));
    try testing.expect(matches(try std.fmt.bufPrint(&buf, "(device-height: {d}px)", .{screen.height}), Viewport.default));
    try testing.expect(matches("(max-device-width: 480px) and (orientation: portrait)", small));
}

test "MediaQuery: orientation" {
    const v = Viewport.default;
    try testing.expect(matches("(orientation: landscape)", v));
    try testing.expect(!matches("(orientation: portrait)", v));

    const portrait: Viewport = .{ .width = 600, .height = 800 };
    try testing.expect(!matches("(orientation: landscape)", portrait));
    try testing.expect(matches("(orientation: portrait)", portrait));

    const square: Viewport = .{ .width = 500, .height = 500 };
    try testing.expect(matches("(orientation: landscape)", square));
    try testing.expect(!matches("(orientation: portrait)", square));
}

test "MediaQuery: combined with `and`" {
    const v = Viewport.default;
    try testing.expect(matches("screen and (min-width: 600px)", v));
    try testing.expect(!matches("print and (min-width: 600px)", v));
    try testing.expect(matches("(min-width: 600px) and (max-width: 2000px)", v));
    try testing.expect(!matches("(min-width: 600px) and (max-width: 1000px)", v));
    try testing.expect(matches("all and (orientation: landscape)", v));
}

test "MediaQuery: `not` negates" {
    const v = Viewport.default;
    try testing.expect(matches("not print", v));
    try testing.expect(!matches("not screen", v));
    try testing.expect(!matches("not (min-width: 600px)", v));
    try testing.expect(matches("not (min-width: 3000px)", v));
}

test "MediaQuery: comma is OR" {
    const v = Viewport.default;
    try testing.expect(matches("print, screen", v));
    try testing.expect(matches("(max-width: 100px), (min-width: 600px)", v));
    try testing.expect(!matches("(max-width: 100px), (min-width: 3000px)", v));
    try testing.expect(matches("foo, screen", v));
}

test "MediaQuery: `only` is no-op" {
    const v = Viewport.default;
    try testing.expect(matches("only screen", v));
    try testing.expect(matches("only screen and (min-width: 600px)", v));
    try testing.expect(!matches("only print", v));
}

test "MediaQuery: em units (1em=16px)" {
    const v = Viewport.default;
    try testing.expect(matches("(min-width: 30em)", v)); // 480px <= 1920px
    try testing.expect(matches("(min-width: 120em)", v)); // 1920px == 1920
    try testing.expect(!matches("(min-width: 121em)", v)); // 1936px > 1920
}

test "MediaQuery: rem treated as em" {
    const v = Viewport.default;
    try testing.expect(matches("(min-width: 30rem)", v));
    try testing.expect(!matches("(min-width: 121rem)", v));
}

test "MediaQuery: bare 0 is valid" {
    const v = Viewport.default;
    try testing.expect(matches("(min-width: 0)", v));
    try testing.expect(!matches("(max-width: 0)", v));
}

test "MediaQuery: unknown feature is false" {
    const v = Viewport.default;
    try testing.expect(!matches("(foo)", v));
    try testing.expect(!matches("(foo: bar)", v));
    // Chrome supports none of these.
    try testing.expect(!matches("(inverted-colors: none)", v));
    try testing.expect(!matches("(prefers-reduced-data: no-preference)", v));
    try testing.expect(!matches("(scan: progressive)", v));
    try testing.expect(!matches("(-webkit-transform-2d)", v));
}

test "MediaQuery: malformed value is false" {
    const v = Viewport.default;
    try testing.expect(!matches("(min-width: foo)", v));
    try testing.expect(!matches("(min-width:)", v));
    try testing.expect(!matches("(min-width: 100xx)", v));
    try testing.expect(!matches("(min-width: 100)", v));
    try testing.expect(!matches("(min-width: 100 px)", v));
}

test "MediaQuery: boolean form (feature presence)" {
    const v = Viewport.default;
    try testing.expect(matches("(width)", v));
    try testing.expect(matches("(height)", v));
    try testing.expect(matches("(orientation)", v));
    try testing.expect(!matches("(monochrome)", v));
    try testing.expect(matches("(color)", v));
    try testing.expect(!matches("(min-width)", v));
}

test "MediaQuery: viewport-default values" {
    const v = Viewport.default;
    try testing.expectEqual(@as(u32, 1920), v.width);
    try testing.expectEqual(@as(u32, 1080), v.height);
}

test "MediaQuery: leading whitespace and case" {
    const v = Viewport.default;
    try testing.expect(matches("  (MIN-WIDTH: 600PX)  ", v));
    try testing.expect(matches("SCREEN AND (Min-Width: 600px)", v));
}

test "MediaQuery: malformed query is false" {
    const v = Viewport.default;
    try testing.expect(!matches("(", v));
    try testing.expect(!matches("@@@", v));
}

test "MediaQuery: not print is true on screen viewport" {
    // Common pattern: `<style media="not print">`
    const v = Viewport.default;
    try testing.expect(matches("not print", v));
}

test "MediaQuery: common responsive breakpoint" {
    // Pattern: hide one of mobile/desktop CTA duplicates above a breakpoint.
    const v = Viewport.default; // 1920×1080 — desktop side.
    try testing.expect(matches("(min-width: 768px)", v));
    try testing.expect(!matches("(max-width: 767px)", v));
}

test "MediaQuery: comments are stripped" {
    const v = Viewport.default;
    // Comment between tokens.
    try testing.expect(matches("screen and /*hidden*/ (min-width: 1px)", v));
    // Comment at the start.
    try testing.expect(matches("/* leading */ screen", v));
    // Comment that would otherwise change parens depth.
    try testing.expect(matches("(min-width: /* hi */ 600px)", v));
    // Comment containing a comma — must not split the query.
    try testing.expect(matches("screen /*, print*/", v));
    // Unclosed comment falls through to the parser, which fails closed.
    try testing.expect(!matches("/* unterminated", v));
}

test "MediaQuery: em / rem overflow fails closed" {
    const v = Viewport.default;
    // 268435456 × 16 overflows u32 (would wrap to 0); the evaluator must
    // treat the length as unparseable and the query as non-matching.
    try testing.expect(!matches("(min-width: 268435456em)", v));
    try testing.expect(!matches("(min-width: 268435456rem)", v));
    // Just below the overflow threshold still parses (but doesn't match
    // because 268435455 × 16 > viewport width).
    try testing.expect(!matches("(min-width: 268435455em)", v));
}

test "MediaQuery: absolute and viewport units" {
    const v = Viewport.default;
    try testing.expect(matches("(min-width: 5cm)", v));
    try testing.expect(matches("(min-width: 50mm)", v));
    try testing.expect(matches("(min-width: 10pt)", v));
    try testing.expect(matches("(min-width: 1in)", v));
    try testing.expect(!matches("(min-width: 21in)", v)); // 2016px
    try testing.expect(matches("(min-width: 1Q)", v));
    try testing.expect(matches("(min-width: 50vw)", v));
    try testing.expect(matches("(max-width: 100vw)", v));
    try testing.expect(!matches("(max-width: 99vw)", v));
    try testing.expect(matches("(width: 100vw)", v));
    try testing.expect(matches("(height: 100vh)", v));
}

test "MediaQuery: range syntax" {
    const v = Viewport.default;
    try testing.expect(matches("(width >= 600px)", v));
    try testing.expect(!matches("(width <= 600px)", v));
    try testing.expect(!matches("(width < 100px)", v));
    try testing.expect(matches("(width = 1920px)", v));
    try testing.expect(matches("(600px < width)", v));
    try testing.expect(!matches("(600px <= width <= 1200px)", v));
    try testing.expect(matches("(600px <= width <= 2000px)", v));
    try testing.expect(matches("(2000px > width > 600px)", v));
    try testing.expect(matches("(width > 0)", v));
    try testing.expect(matches("(width >= 600px) and (height <= 5000px)", v));

    // Malformed: unitless lengths, mixed directions, `=>`, a `min-` name, a
    // discrete feature.
    try testing.expect(!matches("(width > 100)", v));
    try testing.expect(!matches("(100px < width > 50px)", v));
    try testing.expect(!matches("(width >= 100px >= 50px)", v));
    try testing.expect(!matches("(width => 100px)", v));
    try testing.expect(!matches("(min-width >= 10px)", v));
    try testing.expect(!matches("(10px < min-width)", v));
    try testing.expect(!matches("(grid >= 0)", v));
}

test "MediaQuery: decimal, signed and exponent lengths" {
    const v = Viewport.default;
    try testing.expect(matches("(min-width: 600.5px)", v));
    try testing.expect(matches("(min-width: 0.5em)", v));
    try testing.expect(matches("(width: 1920.0px)", v));
    try testing.expect(matches("(min-width: 1e2px)", v));
    try testing.expect(matches("(min-width: +100px)", v));
    try testing.expect(matches("(min-width: 1em)", v));
    // Negative lengths are valid, and compared as they are.
    try testing.expect(matches("(min-width: -100px)", v));
    try testing.expect(!matches("not (min-width: -100px)", v));
}

test "MediaQuery: whitespace-tight and -loose features" {
    const v = Viewport.default;
    try testing.expect(matches("(min-width:600px)", v));
    try testing.expect(matches("( min-width : 600px )", v));
    try testing.expect(matches("(  min-width  :  600px  )", v));
}

test "MediaQuery: additional comment placements" {
    const v = Viewport.default;
    // Two adjacent comments between tokens.
    try testing.expect(matches("screen /*a*/ /*b*/ and (min-width: 1px)", v));
    // Comments on both sides of the feature content.
    try testing.expect(matches("(/*a*/ min-width: 600px /*b*/)", v));
    // Comment that contains a colon — must not be confused with the
    // feature's `:` separator.
    try testing.expect(matches("(/* foo:bar */ min-width: 600px)", v));
    // Comment that contains parens — must not derail paren matching.
    try testing.expect(matches("(min-width: 600px /* ) ( */ )", v));
}

test "MediaQuery: huge lengths" {
    const v = Viewport.default;
    // Lengths are doubles: the viewport (1920) reaches none of these.
    try testing.expect(!matches("(min-width: 4294967295px)", v));
    try testing.expect(!matches("(min-width: 4294967296px)", v));
    try testing.expect(!matches("(min-width: 9999999999px)", v));
}

test "MediaQuery: empty parens" {
    const v = Viewport.default;
    try testing.expect(!matches("()", v));
    try testing.expect(!matches("(   )", v));
    try testing.expect(!matches("screen and ()", v));
}

test "MediaQuery: long AND chains" {
    const v = Viewport.default;
    try testing.expect(matches(
        "screen and (min-width: 600px) and (max-width: 2000px) and (orientation: landscape)",
        v,
    ));
    try testing.expect(!matches(
        "screen and (min-width: 600px) and (max-width: 1000px) and (orientation: landscape)",
        v,
    ));
}

test "MediaQuery: not all is always false" {
    try testing.expect(!matches("not all", Viewport.default));
}

test "MediaQuery: not before a condition takes one operand" {
    const v = Viewport.default;
    // `not (a) and (b)` is a syntax error, so `not all`, whatever a and b are.
    try testing.expect(!matches("not (min-width: 3000px) and (orientation: landscape)", v));
    try testing.expect(!matches("not (min-width: 1px) and (orientation: landscape)", v));
    try testing.expect(matches("not ((min-width: 3000px) and (orientation: landscape))", v));
}

test "MediaQuery: multibyte UTF-8 tokens fail closed" {
    const v = Viewport.default;
    // Unsupported feature name with a multi-byte character.
    try testing.expect(!matches("(café-width: 600px)", v));
    // Multi-byte identifier in media-type position.
    try testing.expect(!matches("café", v));
}

test "MediaQuery: trailing unterminated comment fails closed" {
    const v = Viewport.default;
    // A valid prefix followed by an unbalanced `/* ...` must still evaluate
    // to false. Without an explicit guard, the inline comment-skipper would
    // silently consume the rest of the input and return whatever the prefix
    // already parsed to.
    try testing.expect(!matches("screen /* unterminated", v));
    try testing.expect(!matches("(min-width: 600px) /* unterminated", v));
    // Terminated then unterminated.
    try testing.expect(!matches("screen /* a */ /* b", v));
}

test "MediaQuery: interaction and display features" {
    const v = Viewport.default;
    try testing.expect(matches("(pointer: fine)", v));
    try testing.expect(matches("(any-pointer: fine)", v));
    try testing.expect(matches("(hover: hover)", v));
    try testing.expect(matches("(any-hover: hover)", v));
    try testing.expect(matches("(pointer)", v));
    try testing.expect(matches("(hover)", v));
    try testing.expect(!matches("(pointer: coarse)", v));
    try testing.expect(!matches("(any-pointer: none)", v));
    try testing.expect(!matches("(hover: none)", v));
    try testing.expect(matches("(POINTER: FINE)", v));
    try testing.expect(matches("(pointer:fine)", v));

    try testing.expect(matches("(color-gamut: srgb)", v));
    try testing.expect(!matches("(color-gamut: p3)", v));
    try testing.expect(matches("(display-mode: browser)", v));
    try testing.expect(!matches("(display-mode: standalone)", v));
    try testing.expect(matches("(update: fast)", v));
    try testing.expect(matches("(scripting: enabled)", v));
    try testing.expect(matches("(dynamic-range: standard)", v));
    try testing.expect(matches("(dynamic-range)", v));
    try testing.expect(matches("(overflow-block: scroll)", v));
    try testing.expect(matches("(overflow-inline: scroll)", v));
    try testing.expect(matches("(device-posture: continuous)", v));
    try testing.expect(!matches("(grid)", v));
    try testing.expect(matches("(grid: 0)", v));
    try testing.expect(!matches("(grid: 2)", v));
    try testing.expect(matches("(-webkit-transform-3d)", v));
    try testing.expect(!matches("(-webkit-transform-3d: 0)", v));
    try testing.expect(matches("(horizontal-viewport-segments: 1)", v));
    try testing.expect(matches("(vertical-viewport-segments >= 1)", v));
    try testing.expect(!matches("(min-horizontal-viewport-segments: 1)", v));

    // An invalid value is unknown, and so is its negation.
    try testing.expect(!matches("(pointer: invalid)", v));
    try testing.expect(!matches("not (pointer: invalid)", v));
    try testing.expect(matches("not (pointer: coarse)", v));
    try testing.expect(!matches("(hover: 1)", v));
}

test "MediaQuery: user preferences" {
    const v = Viewport.default;
    try testing.expect(matches("(prefers-color-scheme: light)", v));
    try testing.expect(matches("(prefers-color-scheme: Light)", v));
    try testing.expect(!matches("(prefers-color-scheme: dark)", v));
    try testing.expect(!matches("(prefers-color-scheme: no-preference)", v));
    try testing.expect(matches("(prefers-color-scheme)", v));
    try testing.expect(matches("(prefers-reduced-motion: no-preference)", v));
    try testing.expect(!matches("(prefers-reduced-motion: reduce)", v));
    try testing.expect(!matches("(prefers-reduced-motion)", v));
    try testing.expect(matches("(prefers-contrast: no-preference)", v));
    try testing.expect(!matches("(prefers-contrast)", v));
    try testing.expect(matches("(prefers-reduced-transparency: no-preference)", v));
    try testing.expect(matches("(forced-colors: none)", v));
    try testing.expect(!matches("(forced-colors)", v));
}

test "MediaQuery: color and resolution" {
    const v = Viewport.default;
    try testing.expect(matches("(color: 8)", v));
    try testing.expect(matches("(min-color: 1)", v));
    try testing.expect(matches("(min-color: +1)", v));
    try testing.expect(matches("(min-color: -1)", v));
    try testing.expect(!matches("(min-color: 9)", v));
    try testing.expect(matches("(max-color: 8)", v));
    try testing.expect(!matches("(min-color)", v));
    try testing.expect(!matches("(color: 8.0)", v));
    try testing.expect(matches("(color > 7)", v));
    try testing.expect(matches("(8 = color)", v));
    try testing.expect(matches("(monochrome: 0)", v));
    try testing.expect(matches("(monochrome: -0)", v));
    try testing.expect(matches("(max-monochrome: 0)", v));
    try testing.expect(matches("(color-index: 0)", v));
    try testing.expect(matches("(color-index < 1)", v));
    try testing.expect(matches("(color) and (min-color: 4)", v));

    try testing.expect(matches("(resolution: 1dppx)", v));
    try testing.expect(matches("(resolution: 1x)", v));
    try testing.expect(matches("(resolution: 96dpi)", v));
    try testing.expect(matches("(resolution)", v));
    try testing.expect(matches("(min-resolution: 96dpi)", v));
    try testing.expect(!matches("(min-resolution: 97dpi)", v));
    try testing.expect(matches("(min-resolution: 37dpcm)", v));
    try testing.expect(!matches("(min-resolution: 38dpcm)", v));
    try testing.expect(matches("(min-resolution: 0dppx)", v));
    try testing.expect(!matches("(resolution: 1)", v));
    try testing.expect(matches("(resolution > 0.5x)", v));
    try testing.expect(!matches("(resolution: 2dppx)", v));
    try testing.expect(matches("(resolution: 2dppx)", Viewport{ .width = 1920, .height = 1080, .scale = 2 }));

    try testing.expect(matches("(-webkit-device-pixel-ratio: 1)", v));
    try testing.expect(matches("(-webkit-device-pixel-ratio: 1.0)", v));
    try testing.expect(matches("(-webkit-device-pixel-ratio)", v));
    try testing.expect(matches("(-webkit-min-device-pixel-ratio: 1)", v));
    try testing.expect(!matches("(-webkit-min-device-pixel-ratio: 1.5)", v));
    try testing.expect(matches("(-webkit-max-device-pixel-ratio: 1)", v));
    try testing.expect(!matches("(-webkit-min-device-pixel-ratio)", v));
    try testing.expect(!matches("(-webkit-device-pixel-ratio: 1dppx)", v));
    try testing.expect(matches("(1 <= -webkit-device-pixel-ratio)", v));
    try testing.expect(!matches("(min--moz-device-pixel-ratio: 1)", v));
}

test "MediaQuery: aspect ratio" {
    const v = Viewport.default;
    try testing.expect(matches("(aspect-ratio: 16/9)", v));
    try testing.expect(matches("(aspect-ratio: 16 / 9)", v));
    try testing.expect(matches("(aspect-ratio: 1920/1080)", v));
    try testing.expect(matches("(aspect-ratio)", v));
    try testing.expect(matches("(min-aspect-ratio: 1)", v));
    try testing.expect(matches("(min-aspect-ratio: 1.5/1)", v));
    try testing.expect(!matches("(max-aspect-ratio: 1/1)", v));
    try testing.expect(matches("(aspect-ratio > 1)", v));
    // n/0 is infinitely wide.
    try testing.expect(!matches("(min-aspect-ratio: 1/0)", v));
    try testing.expect(matches("(max-aspect-ratio: 1/0)", v));
    try testing.expect(!matches("(aspect-ratio: 0/0)", v));
    try testing.expect(!matches("(min-aspect-ratio: -1/1)", v));
    try testing.expect(!matches("(min-device-aspect-ratio)", v));

    const square: Viewport = .{ .width = 500, .height = 500, .screen_width = 1920, .screen_height = 1080 };
    try testing.expect(matches("(aspect-ratio: 1/1)", square));
    try testing.expect(matches("(device-aspect-ratio: 16/9)", square));
}

test "MediaQuery: or and nested conditions" {
    const v = Viewport.default;
    try testing.expect(matches("(pointer: fine) or (hover: none)", v));
    try testing.expect(!matches("(pointer: coarse) or (hover: none)", v));
    try testing.expect(matches("(height > 10px) or (foo: bar)", v));
    try testing.expect(!matches("(width < 10px) or (foo: bar)", v));
    try testing.expect(!matches("not ((width < 10px) or (foo: bar))", v));
    try testing.expect(matches("((min-width: 1px))", v));
    try testing.expect(matches("(not (hover: none))", v));
    try testing.expect(matches("not ((hover: none) or (pointer: coarse))", v));
    try testing.expect(matches("screen and not (hover: none)", v));
    try testing.expect(matches("not print and (pointer: fine)", v));
    try testing.expect(!matches("not all and (pointer: fine)", v));
    try testing.expect(matches("only screen and (hover: hover)", v));
    try testing.expect(matches("(min-width:600px)and (max-width:5000px)", v));

    // Mixing `and` with `or`, and `or` after a media type, are errors.
    try testing.expect(!matches("(hover) and (pointer) or (color)", v));
    try testing.expect(!matches("screen and (hover) or (pointer)", v));
    try testing.expect(!matches("screen or (hover)", v));
}

test "MediaQuery: syntax errors are not all" {
    const v = Viewport.default;
    try testing.expect(!matches("not and", v));
    try testing.expect(!matches("only and", v));
    try testing.expect(!matches("and", v));
    try testing.expect(!matches("only", v));
    try testing.expect(!matches("not", v));
    try testing.expect(!matches("screen and", v));
    try testing.expect(!matches("layer", v));
    try testing.expect(!matches("only (min-width: 1px)", v));
    try testing.expect(!matches("only not screen", v));
    try testing.expect(!matches("screen and(min-width: 1px)", v));

    // An unknown media type is valid, and never matches.
    try testing.expect(matches("not foo", v));
    try testing.expect(matches("not tty", v));
    try testing.expect(!matches("not (foo)", v));
    try testing.expect(matches("NOT PRINT", v));
}

test "MediaQuery: the end of input closes a block" {
    const v = Viewport.default;
    try testing.expect(matches("(min-width: 600px", v));
    try testing.expect(matches("(pointer: fine", v));
    try testing.expect(matches("screen, (foo", v));
}

test "MediaQuery: empty entries in a list" {
    const v = Viewport.default;
    try testing.expect(!matches(",", v));
    try testing.expect(matches(", screen", v));
    try testing.expect(matches("screen,", v));
    try testing.expect(matches("print,,screen", v));
}
