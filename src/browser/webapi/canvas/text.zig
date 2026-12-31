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

//! Canvas text: the `font` shorthand (parsed and serialized the way Chrome
//! does), laying a string out with real font metrics, and turning the
//! glyphs into paths.

const std = @import("std");

const geom = @import("geom.zig");
const truetype = @import("truetype.zig");
const glyph_mask = @import("glyph_mask.zig");
const hint = @import("hint.zig");
const text_script = @import("text_script.zig");
const font_index = @import("font_index.zig");
const Path = @import("Path.zig");
const upperCodepoint = @import("../element/Html.zig").upperCodepoint;
const text_measure = @import("../../text_measure.zig");
const computed = @import("../../css/computed.zig");

const Allocator = std.mem.Allocator;
const Transform = geom.Transform;

pub const Style = enum { normal, italic };

pub const Stretch = enum {
    @"ultra-condensed",
    @"extra-condensed",
    condensed,
    @"semi-condensed",
    normal,
    @"semi-expanded",
    expanded,
    @"extra-expanded",
    @"ultra-expanded",
};

/// A parsed `font` value.
pub const Font = struct {
    style: Style = .normal,
    small_caps: bool = false,
    weight: u16 = 400,
    stretch: Stretch = .normal,
    size: f64 = 10,
};

/// Parses a CSS font shorthand and writes Chrome's serialization of it to
/// `out`, small-caps left out. Null when the value isn't a valid font (and must be ignored).
/// `parent_size` resolves em, % and larger/smaller.
pub fn parseFont(input: []const u8, parent_size: f64, viewport: [2]f64, out: *std.Io.Writer) ?Font {
    const lengths: computed.Lengths = .{
        .font_size = parent_size,
        .viewport_width = viewport[0],
        .viewport_height = viewport[1],
        .percent_base = parent_size,
        .font_units = if (parent_size == 10) &default_font_units else &.{},
    };
    // The system fonts, all alike in a headless Chrome and on a Linux desktop
    // without a font setting.
    const whole = std.mem.trim(u8, input, " \t\n\r\x0c");
    for ([_][]const u8{ "caption", "icon", "menu", "message-box", "small-caption", "status-bar" }) |name| {
        if (!eqlIgnoreCase(whole, name)) continue;
        out.writeAll("16px Arial") catch return null;
        return .{ .size = 16 };
    }

    var font: Font = .{};
    var s = Scanner{ .text = input };
    var seen_style = false;
    var seen_variant = false;
    var seen_weight = false;
    var seen_stretch = false;
    var normals: u8 = 0;

    // Up to four of style, variant, weight and stretch, in any order, then
    // the size.
    var size: ?f64 = null;
    var size_start: usize = 0;
    while (true) {
        s.skipSpace();
        const start = s.pos;
        const word = s.token() orelse return null;
        if (sizeOf(word, lengths)) |px| {
            size = px;
            size_start = start;
            break;
        }
        if (eqlIgnoreCase(word, "normal")) {
            normals += 1;
            if (normals + @as(u8, @intFromBool(seen_style)) + @intFromBool(seen_variant) + @intFromBool(seen_weight) + @intFromBool(seen_stretch) > 4) return null;
            continue;
        }
        if (!seen_style and (eqlIgnoreCase(word, "italic") or eqlIgnoreCase(word, "oblique"))) {
            seen_style = true;
            font.style = .italic;
            if (eqlIgnoreCase(word, "oblique")) {
                // An angle this small doesn't lean the font.
                const after = s.pos;
                s.skipSpace();
                const angle = s.token() orelse "";
                const v = lengthOrNumber(angle);
                if (v != null and eqlIgnoreCase(v.?.unit, "deg")) {
                    if (@abs(v.?.value) > 90) return null;
                    if (v.?.value < 14) font.style = .normal;
                } else s.pos = after;
            }
            continue;
        }
        if (!seen_variant and eqlIgnoreCase(word, "small-caps")) {
            seen_variant = true;
            font.small_caps = true;
            continue;
        }
        if (!seen_weight) {
            if (weightOf(word, lengths)) |w| {
                seen_weight = true;
                font.weight = w;
                continue;
            }
        }
        if (!seen_stretch) {
            if (stretchOf(word)) |st| {
                seen_stretch = true;
                font.stretch = st;
                continue;
            }
        }
        return null;
    }
    font.size = size.?;
    const size_word = s.text[size_start..s.pos];

    // An optional line-height, which canvas ignores.
    s.skipSpace();
    if (s.peek() == '/') {
        s.pos += 1;
        s.skipSpace();
        const lh = s.token() orelse return null;
        if (!eqlIgnoreCase(lh, "normal") and lengthOrNumber(lh) == null and computed.evalMath(lh, lengths) == null) return null;
    }

    if (font.style == .italic) out.writeAll("italic ") catch return null;
    if (font.weight == 700) {
        out.writeAll("bold ") catch return null;
    } else if (font.weight != 400) {
        out.print("{d} ", .{font.weight}) catch return null;
    }
    // A keyword is smaller in the monospace family alone.
    var rest = s;
    rest.skipSpace();
    if (eqlIgnoreCase(std.mem.trim(u8, rest.text[rest.pos..], " \t\n\r\x0c"), "monospace")) {
        for (size_keywords) |k| {
            if (eqlIgnoreCase(size_word, k.name)) font.size = k.fixed;
        }
    }
    writeNumber(out, font.size) catch return null;
    out.writeAll("px ") catch return null;
    // On failure the caller drops what was written.
    var count: usize = 0;
    while (true) {
        s.skipSpace();
        if (s.pos >= s.text.len) break;
        if (count > 0) {
            if (s.peek() != ',') return null;
            s.pos += 1;
            s.skipSpace();
        }
        if (count > 0) out.writeAll(", ") catch return null;
        writeFamily(&s, out) catch return null;
        count += 1;
    }
    if (count == 0) return null;

    return font;
}

const generic_families = [_][]const u8{
    "serif",      "sans-serif", "monospace", "cursive",  "fantasy",       "system-ui",
    "math",       "emoji",      "fangsong",  "ui-serif", "ui-sans-serif", "ui-monospace",
    "ui-rounded",
};

fn writeFamily(s: *Scanner, out: *std.Io.Writer) !void {
    const c = s.peek() orelse return error.Invalid;
    if (c == '"' or c == '\'') {
        s.pos += 1;
        const start = s.pos;
        const end = std.mem.indexOfScalarPos(u8, s.text, start, c) orelse return error.Invalid;
        const name = s.text[start..end];
        s.pos = end + 1;
        if (name.len == 0) return error.Invalid;
        if (isIdent(name) and !isReserved(name)) return out.writeAll(name);
        return writeQuoted(out, name);
    }
    // A sequence of identifiers, joined by single spaces.
    var words: [32][]const u8 = undefined;
    var n: usize = 0;
    while (true) {
        s.skipSpace();
        const p = s.peek() orelse break;
        if (p == ',') break;
        const word = s.ident() orelse return error.Invalid;
        if (n == words.len) return error.Invalid;
        words[n] = word;
        n += 1;
    }
    if (n == 0) return error.Invalid;
    if (n == 1) {
        for (generic_families) |g| {
            if (eqlIgnoreCase(words[0], g)) return out.writeAll(g);
        }
        for ([_][]const u8{ "inherit", "initial", "unset", "default", "revert", "revert-layer" }) |k| {
            if (eqlIgnoreCase(words[0], k)) return error.Invalid;
        }
        return out.writeAll(words[0]);
    }
    try out.writeByte('"');
    for (words[0..n], 0..) |w, i| {
        if (i > 0) try out.writeByte(' ');
        try out.writeAll(w);
    }
    try out.writeByte('"');
}

fn writeQuoted(out: *std.Io.Writer, name: []const u8) !void {
    try out.writeByte('"');
    for (name) |ch| {
        if (ch == '"' or ch == '\\') try out.writeByte('\\');
        try out.writeByte(ch);
    }
    try out.writeByte('"');
}

fn isReserved(name: []const u8) bool {
    for (generic_families) |g| if (eqlIgnoreCase(name, g)) return true;
    for ([_][]const u8{ "inherit", "initial", "unset", "default", "revert", "revert-layer" }) |k| {
        if (eqlIgnoreCase(name, k)) return true;
    }
    return false;
}

fn isIdent(name: []const u8) bool {
    if (name.len == 0) return false;
    const first = name[0];
    if (std.ascii.isDigit(first)) return false;
    if (first == '-' and name.len > 1 and std.ascii.isDigit(name[1])) return false;
    for (name) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch >= 0x80)) return false;
    }
    return true;
}

/// The family names of a serialized family list, unquoted.
pub const FamilyIterator = struct {
    text: []const u8,
    pos: usize = 0,
    buf: [256]u8 = undefined,

    pub fn next(self: *FamilyIterator) ?[]const u8 {
        while (self.pos < self.text.len and (self.text[self.pos] == ' ' or self.text[self.pos] == ',')) self.pos += 1;
        if (self.pos >= self.text.len) return null;
        if (self.text[self.pos] == '"') {
            self.pos += 1;
            var len: usize = 0;
            while (self.pos < self.text.len and self.text[self.pos] != '"') : (self.pos += 1) {
                if (self.text[self.pos] == '\\') self.pos += 1;
                if (self.pos >= self.text.len) break;
                if (len < self.buf.len) {
                    self.buf[len] = self.text[self.pos];
                    len += 1;
                }
            }
            self.pos += 1;
            return self.buf[0..len];
        }
        const start = self.pos;
        while (self.pos < self.text.len and self.text[self.pos] != ',') self.pos += 1;
        return std.mem.trimEnd(u8, self.text[start..self.pos], " ");
    }
};

/// The family list part of a serialized font.
pub fn familiesOf(serialized: []const u8) []const u8 {
    const px = std.mem.indexOf(u8, serialized, "px ") orelse return "";
    return serialized[px + 3 ..];
}

fn weightOf(word: []const u8, lengths: computed.Lengths) ?u16 {
    if (eqlIgnoreCase(word, "bold")) return 700;
    if (eqlIgnoreCase(word, "bolder")) return 700;
    if (eqlIgnoreCase(word, "lighter")) return 100;
    if (computed.evalMath(word, lengths)) |q| {
        return if (q.px) null else @intFromFloat(std.math.clamp(@round(q.value), 1, 1000));
    }
    const n = std.fmt.parseFloat(f64, word) catch return null;
    if (!std.ascii.isDigit(word[0])) return null;
    if (n < 1 or n > 1000 or n != @floor(n)) return null;
    return @intFromFloat(n);
}

fn stretchOf(word: []const u8) ?Stretch {
    var buf: [24]u8 = undefined;
    if (word.len > buf.len) return null;
    return std.meta.stringToEnum(Stretch, std.ascii.lowerString(&buf, word));
}

/// Blink's kStrictFontSizeTable, for the default size and the fixed one.
const size_keywords = [_]struct { name: []const u8, px: f64, fixed: f64 }{
    .{ .name = "xx-small", .px = 9, .fixed = 9 },
    .{ .name = "x-small", .px = 10, .fixed = 10 },
    .{ .name = "small", .px = 13, .fixed = 12 },
    .{ .name = "medium", .px = 16, .fixed = 13 },
    .{ .name = "large", .px = 18, .fixed = 16 },
    .{ .name = "x-large", .px = 24, .fixed = 20 },
    .{ .name = "xx-large", .px = 32, .fixed = 26 },
    .{ .name = "xxx-large", .px = 48, .fixed = 39 },
};

/// A canvas' font-relative units: its parent font is 10px sans-serif, and
/// the root's 16px in the standard font. As Chrome has them with DejaVu Sans
/// and Times New Roman.
const default_font_units = [_]struct { []const u8, f64 }{
    .{ "ex", 6 },        .{ "ch", 6.3623046875 }, .{ "cap", 8 },           .{ "ic", 10 },  .{ "lh", 11 },
    .{ "rex", 7.34375 }, .{ "rch", 8 },           .{ "rcap", 10.4765625 }, .{ "ric", 16 }, .{ "rlh", 18 },
};

fn sizeOf(word: []const u8, lengths: computed.Lengths) ?f64 {
    const parent = lengths.font_size;
    for (size_keywords) |k| if (eqlIgnoreCase(word, k.name)) return k.px;
    if (eqlIgnoreCase(word, "larger")) return parent * 1.2;
    if (eqlIgnoreCase(word, "smaller")) return parent / 1.2;
    if (computed.evalMath(word, lengths)) |q| return if (q.px) @max(0, q.value) else null;
    if (word.len == 0 or !(std.ascii.isDigit(word[0]) or word[0] == '.' or word[0] == '+' or word[0] == '-')) return null;
    const len = lengthOrNumber(word) orelse return null;
    const value = len.value;
    if (value < 0) return null;
    const unit = len.unit;
    if (unit.len == 0) return if (value == 0) 0 else null;
    if (std.mem.eql(u8, unit, "%")) return value * parent / 100;
    return value * (lengths.factor(unit) orelse return null);
}

fn unitToPx(unit: []const u8) ?f64 {
    const units = [_]struct { name: []const u8, px: f64 }{
        .{ .name = "px", .px = 1 },
        .{ .name = "pt", .px = 4.0 / 3.0 },
        .{ .name = "pc", .px = 16 },
        .{ .name = "in", .px = 96 },
        .{ .name = "cm", .px = 96.0 / 2.54 },
        .{ .name = "mm", .px = 96.0 / 25.4 },
        .{ .name = "q", .px = 96.0 / 101.6 },
    };
    for (units) |u| if (eqlIgnoreCase(unit, u.name)) return u.px;
    return null;
}

const Length = struct { value: f64, unit: []const u8 };

fn lengthOrNumber(word: []const u8) ?Length {
    var i: usize = 0;
    if (i < word.len and (word[i] == '+' or word[i] == '-')) i += 1;
    var digits = false;
    while (i < word.len and std.ascii.isDigit(word[i])) : (i += 1) digits = true;
    if (i < word.len and word[i] == '.') {
        i += 1;
        while (i < word.len and std.ascii.isDigit(word[i])) : (i += 1) digits = true;
    }
    if (!digits) return null;
    if (i + 1 < word.len and (word[i] == 'e' or word[i] == 'E') and (std.ascii.isDigit(word[i + 1]) or
        ((word[i + 1] == '+' or word[i + 1] == '-') and i + 2 < word.len and std.ascii.isDigit(word[i + 2]))))
    {
        i += 2;
        while (i < word.len and std.ascii.isDigit(word[i])) : (i += 1) {}
    }
    const value = std.fmt.parseFloat(f64, word[0..i]) catch return null;
    if (!std.math.isFinite(value)) return null;
    return .{ .value = value, .unit = word[i..] };
}

/// letterSpacing / wordSpacing: a CSS length, serialized with a lowercase
/// unit. Null when invalid.
pub fn parseSpacing(input: []const u8, out: *std.Io.Writer) ?Spacing {
    const word = std.mem.trim(u8, input, " \t\n\r\x0c");
    const len = lengthOrNumber(word) orelse return null;
    var buf: [8]u8 = undefined;
    if (len.unit.len > buf.len) return null;
    const unit = std.meta.stringToEnum(Spacing.Unit, std.ascii.lowerString(&buf, len.unit)) orelse return null;
    writeNumber(out, len.value) catch return null;
    out.writeAll(@tagName(unit)) catch return null;
    return .{ .value = len.value, .unit = unit };
}

/// A letterSpacing or wordSpacing, which follows the font it is used with.
pub const Spacing = struct {
    value: f64 = 0,
    unit: Unit = .px,

    // zig fmt: off
    const Unit = enum {
        px, pt, pc, in, cm, mm, q,
        em, rem, ex, rex, ch, rch, cap, rcap, ic, ric, lh, rlh,
        vw, vh, vi, vb, vmin, vmax,
        svw, svh, svi, svb, svmin, svmax,
        lvw, lvh, lvi, lvb, lvmin, lvmax,
        dvw, dvh, dvi, dvb, dvmin, dvmax,
        cqw, cqh, cqi, cqb, cqmin, cqmax,
    };
    // zig fmt: on

    /// In pixels, cut to the 16.16 steps of Blink's text runs.
    pub fn px(self: Spacing, io: std.Io, font: Font, families: []const u8) f64 {
        if (self.value == 0) return 0;
        const one: f64 = switch (self.unit) {
            .px, .pt, .pc, .in, .cm, .mm, .q => unitToPx(@tagName(self.unit)).?,
            .em, .rem, .ic, .ric => font.size,
            .ex, .rex, .ch, .rch, .cap, .rcap => blk: {
                var names: FamilyNames = .{};
                names.init(families);
                const m = font_index.match(io, .{ .families = names.slice(), .weight = font.weight, .italic = font.style == .italic }) orelse break :blk font.size / 2;
                const units: i16 = switch (self.unit) {
                    .ex, .rex => m.font.x_height,
                    .cap, .rcap => m.font.cap_height,
                    else => break :blk advanceOf(m.font, m.font.glyphIndex('0'), @floor(fontCacheSize(font.size) * 64) / 64),
                };
                if (units <= 0) break :blk font.size / 2;
                break :blk @as(f64, @floatFromInt(units)) * font.size / @as(f64, @floatFromInt(m.font.units_per_em));
            },
            // Nothing in a canvas has a line height or a viewport.
            else => 0,
        };
        return @trunc(std.math.clamp(self.value * one, -32768, 32767) * 65536) / 65536;
    }
};

/// CSS serializes numbers with six significant digits.
pub fn writeNumber(out: *std.Io.Writer, value: f64) !void {
    var buf: [64]u8 = undefined;
    const magnitude = @abs(value);
    var decimals: i64 = 6;
    if (magnitude > 0 and std.math.isFinite(magnitude)) {
        decimals = 6 - (@as(i64, @intFromFloat(@floor(@log10(magnitude)))) + 1);
    }
    var str: []const u8 = switch (std.math.clamp(decimals, 0, 12)) {
        inline 0...12 => |d| std.fmt.bufPrint(&buf, "{d:." ++ std.fmt.comptimePrint("{d}", .{d}) ++ "}", .{value}) catch "0",
        else => unreachable,
    };
    if (std.mem.indexOfScalar(u8, str, '.') != null) {
        str = std.mem.trimEnd(u8, std.mem.trimEnd(u8, str, "0"), ".");
    }
    try out.writeAll(if (std.mem.eql(u8, str, "-0")) "0" else str);
}

fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

const Scanner = struct {
    text: []const u8,
    pos: usize = 0,

    fn peek(self: *const Scanner) ?u8 {
        return if (self.pos < self.text.len) self.text[self.pos] else null;
    }

    fn skipSpace(self: *Scanner) void {
        while (self.pos < self.text.len and isSpace(self.text[self.pos])) self.pos += 1;
    }

    /// A run of characters up to whitespace, '/' or ',', or a function with
    /// its arguments.
    fn token(self: *Scanner) ?[]const u8 {
        const start = self.pos;
        while (self.pos < self.text.len) : (self.pos += 1) {
            const ch = self.text[self.pos];
            if (isSpace(ch) or ch == '/' or ch == ',' or ch == '"' or ch == '\'') break;
            if (ch != '(') continue;
            var depth: usize = 0;
            while (self.pos < self.text.len) : (self.pos += 1) {
                if (self.text[self.pos] == '(') depth += 1;
                if (self.text[self.pos] == ')') depth -= 1;
                if (depth > 0) continue;
                self.pos += 1;
                return self.text[start..self.pos];
            }
            return null;
        }
        if (self.pos == start) return null;
        return self.text[start..self.pos];
    }

    fn ident(self: *Scanner) ?[]const u8 {
        const start = self.pos;
        while (self.pos < self.text.len) : (self.pos += 1) {
            const ch = self.text[self.pos];
            if (!(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch >= 0x80)) break;
        }
        if (self.pos == start) return null;
        const word = self.text[start..self.pos];
        if (!isIdent(word)) return null;
        return word;
    }
};

fn isSpace(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r' or ch == 0x0c;
}

// Layout ---------------------------------------------------------------------

pub const Glyph = struct {
    font: *const truetype.Font,
    id: u16,
    /// Pen position, in px from the start of the run.
    x: f64,
    /// px per font unit.
    scale: f64,
    synthetic_italic: bool,
    /// The size Skia's font is made at (see Run.font_size).
    size: f32,
    /// Where the glyph's character starts in the text.
    byte: u32 = 0,
    /// A color bitmap font the family list names: fontconfig has it without
    /// antialiasing, and so Blink with whole-pixel advances and positions.
    whole: bool = false,
    /// Below the baseline (a mark's offset).
    y: f64 = 0,
    /// Bold requested, the face isn't: drawn thicker.
    synthetic_bold: bool = false,
    /// Drawn as designed, off the pixel grid.
    unhinted: bool = false,
};

pub const Run = struct {
    glyphs: std.ArrayList(Glyph) = .empty,
    width: f64 = 0,
    /// The size Skia's font is made at, which glyphs are drawn at: the
    /// size Blink's font cache keys it by.
    font_size: f32 = 0,
    /// The primary font's ascent and descent, rounded as Blink does.
    ascent: f64,
    descent: f64,
    /// The em box split as the OS/2 typo metrics split it, which places
    /// the top, middle and bottom baselines.
    em_ascent: f64,
    em_descent: f64,
    /// No usable font is installed: metrics are estimates and nothing is
    /// drawn.
    estimated: bool = false,

    pub fn deinit(self: *Run, allocator: Allocator) void {
        self.glyphs.deinit(allocator);
    }
};

pub const Options = struct {
    letter_spacing: f64 = 0,
    word_spacing: f64 = 0,
    kerning: bool = true,
    /// Whether spaces kern too. They don't where Blink shapes a word at a
    /// time (canvas text without features that need more).
    kern_spaces: bool = true,
    caps: Caps = .normal,
    /// The text's base direction.
    rtl: bool = false,
};

/// font-variant-caps, made up out of capitals at 0.7 of the size: few fonts
/// have any of their own.
pub const Caps = enum {
    normal,
    @"small-caps",
    @"all-small-caps",
    @"petite-caps",
    @"all-petite-caps",
    unicase,
    @"titling-caps",

    /// The character drawn for `cp`, and whether it is a small one.
    fn apply(self: Caps, cp: u21) struct { u21, bool } {
        const small: u21 = switch (self) {
            .normal, .@"titling-caps" => return .{ cp, false },
            else => if (cp == 0xDF) 'S' else upperCodepoint(cp),
        };
        return switch (self) {
            .unicase => .{ cp, small == cp },
            .@"small-caps", .@"petite-caps" => .{ small, small != cp },
            else => .{ small, true },
        };
    }
};

/// A serialized family list split into the names font_index takes.
const FamilyNames = struct {
    names: [32][]const u8 = undefined,
    bufs: [32][256]u8 = undefined,
    count: usize = 0,

    fn init(self: *FamilyNames, families: []const u8) void {
        self.count = 0;
        var it: FamilyIterator = .{ .text = families };
        while (it.next()) |name| {
            if (self.count == self.names.len) break;
            const i = self.count;
            const quoted = families.len > 0 and isQuotedAt(families, name);
            // Quoted names keep their quotes so they're never taken for generics.
            if (quoted) {
                if (name.len + 2 > self.bufs[i].len) continue;
                self.bufs[i][0] = '"';
                @memcpy(self.bufs[i][1..][0..name.len], name);
                self.bufs[i][name.len + 1] = '"';
                self.names[i] = self.bufs[i][0 .. name.len + 2];
            } else {
                @memcpy(self.bufs[i][0..name.len], name);
                self.names[i] = self.bufs[i][0..name.len];
            }
            self.count += 1;
        }
    }

    fn slice(self: *const FamilyNames) []const []const u8 {
        return self.names[0..self.count];
    }
};

/// A font's vertical metrics and the widths text controls are sized by, in
/// px, rounded the way Blink rounds them.
pub const LineMetrics = struct {
    ascent: f64,
    descent: f64,
    line_gap: f64,
    /// OS/2 xAvgCharWidth, unrounded; 0 when the font has none.
    avg_char_width: f64,
    /// head xMax - xMin, rounded.
    max_char_width: f64,
    /// OS/2 sxHeight, unrounded; half the size when the font has none.
    x_height: f64,
    /// No usable font is installed: metrics are estimates.
    estimated: bool = false,

    /// `line-height: normal`
    pub fn lineSpacing(self: LineMetrics) f64 {
        return self.ascent + self.descent + self.line_gap;
    }
};

/// The vertical metrics of the font `families` resolves to first, as Blink's
/// SimpleFontData takes them from Skia.
pub fn lineMetrics(io: std.Io, font: Font, families: []const u8) LineMetrics {
    var names: FamilyNames = .{};
    names.init(families);
    const primary = font_index.match(io, .{ .families = names.slice(), .weight = font.weight, .italic = font.style == .italic }) orelse {
        return .{
            .ascent = @round(font.size * text_measure.ASCENT),
            .descent = @round(font.size * text_measure.DESCENT),
            .line_gap = @round(font.size * (text_measure.LINE_HEIGHT - 1)),
            .avg_char_width = font.size / 2,
            .max_char_width = font.size,
            .x_height = font.size / 2,
            .estimated = true,
        };
    };
    const f = primary.font;
    const size = @floor(font.size * 64) / 64;
    const scale = size / @as(f64, @floatFromInt(f.units_per_em));
    const asc: f64 = @floatFromInt(ascenderOf(f));
    const desc: f64 = @floatFromInt(-descenderOf(f));
    const gap: f64 = @floatFromInt(if (f.use_typo_metrics and f.has_os2) f.typo_line_gap else f.line_gap);
    const bbox: f64 = @floatFromInt(@as(i32, f.x_max) - @as(i32, f.x_min));
    return .{
        .ascent = @round(asc * scale),
        .descent = @round(desc * scale),
        .line_gap = @round(@max(gap, 0) * scale),
        .avg_char_width = @as(f64, @floatFromInt(f.x_avg_char_width)) * scale,
        .max_char_width = @round(bbox * scale),
        .x_height = if (f.x_height > 0) @as(f64, @floatFromInt(f.x_height)) * scale else size / 2,
    };
}

/// Lays `text` out in `font` with the families of `families` (a serialized
/// family list).
pub fn layout(allocator: Allocator, io: std.Io, text: []const u8, font: Font, families: []const u8, opts: Options) !Run {
    var family_names: FamilyNames = .{};
    family_names.init(families);
    const names = family_names.names;
    const count = family_names.count;

    const italic = font.style == .italic;
    const primary = font_index.match(io, .{ .families = family_names.slice(), .weight = font.weight, .italic = italic }) orelse {
        return estimate(text, font, opts);
    };

    // The font is made at the size Blink's font cache keys it by, and
    // FreeType takes that in 26.6 fixed point (Skia truncates to it).
    const keyed = fontCacheSize(font.size);
    const size = @floor(keyed * 64) / 64;
    const keyed_small = @round(@as(f32, @floatCast(font.size)) * @as(f32, 0.7));
    const size_small = @floor(keyed_small * 64) / 64;
    const pf = primary.font;
    const asc: f64 = @floatFromInt(ascenderOf(pf));
    const desc: f64 = @floatFromInt(-descenderOf(pf));
    const em = if (pf.has_os2 and pf.typo_ascender > 0)
        emBox(@floatFromInt(pf.typo_ascender), @floatFromInt(-@as(i32, pf.typo_descender)), size)
    else
        emBox(asc, desc, size);
    const vertical = canvasAscentDescent(asc, desc, pf.units_per_em, size, keyed);
    var run: Run = .{
        .font_size = @floatCast(keyed),
        .ascent = vertical[0],
        .descent = vertical[1],
        .em_ascent = em[0],
        .em_descent = em[1],
    };
    errdefer run.deinit(allocator);

    // Exact: the advances are 16.16 (Blink sums them so, as
    // TextRunLayoutUnits, and makes the total a float).
    var layouter: Layouter = .{
        .allocator = allocator,
        .io = io,
        .fonts = .{ .io = io, .names = names[0..count], .weight = font.weight, .italic = italic, .primary = primary },
        .run = &run,
        .opts = opts,
        .text = text,
        .size = size,
        .size_small = size_small,
        .keyed = keyed,
        .keyed_small = keyed_small,
    };
    const pen = if (!opts.rtl and text_script.isSimple(text)) try layouter.simple(0, text.len, 0) else try layouter.mixed();
    run.width = @as(f32, @floatCast(pen));
    return run;
}

const Layouter = struct {
    allocator: Allocator,
    io: std.Io,
    fonts: ListFonts,
    run: *Run,
    opts: Options,
    text: []const u8,
    size: f64,
    size_small: f64,
    keyed: f64,
    keyed_small: f64,

    /// Text with scripts that need shaping, or in both directions: its
    /// pieces, in the order they show.
    fn mixed(self: *Layouter) !f64 {
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();
        var pen: f64 = 0;
        for (try text_script.pieces(arena.allocator(), self.text, self.opts.rtl)) |piece| {
            pen = if (piece.shaped)
                try self.shaped(arena.allocator(), piece.start, piece.end, piece.isRtl(), pen)
            else
                try self.simple(piece.start, piece.end, pen);
        }
        return pen;
    }

    /// Whether fontconfig's files turn hinting off for a font the list names
    /// (20-unhint-small-dejavu-*.conf, 25-wqy-zenhei.conf). Blink doesn't ask
    /// about one it falls back to.
    fn unhinted(self: *Layouter, m: font_index.Match, size: f64) bool {
        const off = if (std.mem.startsWith(u8, m.family, "DejaVu ")) size < 7.5 else std.mem.eql(u8, m.family, "WenQuanYi Zen Hei");
        return off and self.fonts.has(m.font);
    }

    /// A piece through HarfBuzz, a font at a time.
    fn shaped(self: *Layouter, scratch: Allocator, start: usize, end: usize, rtl: bool, pen_: f64) !f64 {
        const Part = struct { m: font_index.Match, start: usize, end: usize };
        var parts: std.ArrayList(Part) = .empty;
        var i = start;
        while (i < end) {
            const n = std.unicode.utf8ByteSequenceLength(self.text[i]) catch 1;
            const cp = std.unicode.utf8Decode(self.text[i..@min(i + n, end)]) catch 0xFFFD;
            const last = if (parts.items.len > 0) &parts.items[parts.items.len - 1] else null;
            // What a font has of a cluster, joiners included, stays with it.
            const stays = if (last) |l| isIgnorable(cp) or (text_script.isMark(cp) and l.m.font.glyphIndex(cp) != 0) else false;
            const m, _ = if (stays) .{ last.?.m, 0 } else self.fonts.select(cp);
            if (last) |l| {
                if (l.m.font == m.font) {
                    l.end = i + n;
                    i += n;
                    continue;
                }
            }
            try parts.append(scratch, .{ .m = m, .start = i, .end = i + n });
            i += n;
        }
        if (rtl) std.mem.reverse(Part, parts.items);
        var pen = pen_;
        for (parts.items) |part| {
            const face = part.m.font.hinted orelse {
                pen = try self.simple(part.start, part.end, pen);
                continue;
            };
            const glyphs = try hint.shape(scratch, face, self.text[part.start..part.end], @floatCast(self.keyed), .{
                .rtl = rtl,
                .kerning = self.opts.kerning,
                .ligatures = self.opts.letter_spacing == 0,
            });
            const scale = self.size / @as(f64, @floatFromInt(part.m.font.units_per_em));
            for (glyphs, 0..) |g, at| {
                const byte = part.start + g.cluster;
                if (std.math.cast(u16, g.id)) |id| try self.run.glyphs.append(self.allocator, .{
                    .font = part.m.font,
                    .id = id,
                    .x = pen + @as(f64, @floatFromInt(g.x)) / 65536,
                    .y = -@as(f64, @floatFromInt(g.y)) / 65536,
                    .scale = scale,
                    .synthetic_italic = part.m.synthetic_italic,
                    .synthetic_bold = part.m.synthetic_bold,
                    .size = @floatCast(self.keyed),
                    .byte = @intCast(byte),
                    .unhinted = self.unhinted(part.m, self.keyed),
                });
                pen += @as(f64, @floatFromInt(g.advance)) / 65536;
                // Spacing goes after a cluster.
                if (at + 1 == glyphs.len or glyphs[at + 1].cluster != g.cluster) {
                    const cp = std.unicode.utf8Decode(self.text[byte..][0 .. std.unicode.utf8ByteSequenceLength(self.text[byte]) catch 1]) catch 0;
                    if (!text_script.isCursive(cp)) pen += self.opts.letter_spacing;
                    if (self.text[byte] == ' ') pen += self.opts.word_spacing;
                }
            }
        }
        return pen;
    }

    /// A piece a character at a time, left to right.
    fn simple(self: *Layouter, start: usize, end: usize, pen_: f64) !f64 {
        const run = self.run;
        const size = self.size;
        const keyed = self.keyed;
        const opts = self.opts;
        var pen = pen_;
        var prev: ?struct { font: *const truetype.Font, id: u16, cp: u21, small: bool } = null;
        var joins_cluster = false;
        var pending_flag = false;
        // A color font's cluster: its glyphs, for the font's ligature.
        var cluster: [16]u16 = undefined;
        var cluster_len: usize = 0;
        var utf8 = std.unicode.Utf8View.initUnchecked(self.text[start..end]).iterator();
        var second_s = false;
        while (true) {
            const byte = start + utf8.i;
            const cp_ = if (second_s) 0xDF else utf8.nextCodepoint() orelse break;
            // The spec replaces ASCII whitespace with spaces.
            const cp: u21, const small = opts.caps.apply(switch (cp_) {
                '\t', '\n', 0x0c, '\r' => ' ',
                else => cp_,
            });
            // A capital ß is SS.
            second_s = small and cp_ == 0xDF and !second_s;
            // Variation selectors and joiners take no room of their own.
            if (isIgnorable(cp)) {
                if (cp == 0x200D) joins_cluster = true;
                continue;
            }
            var m, var id = self.fonts.select(cp);
            // U+FE0F after a character asks for its emoji presentation.
            if (std.mem.startsWith(u8, utf8.bytes[utf8.i..], "\u{FE0F}")) {
                if (font_index.match(self.io, .{ .families = &.{"emoji"}, .weight = 400, .italic = false })) |emoji| {
                    if (emoji.font.hasColorGlyphs()) {
                        const eid = emoji.font.glyphIndex(cp);
                        if (eid != 0) {
                            m = emoji;
                            m.synthetic_italic = self.fonts.italic;
                            id = eid;
                        }
                    }
                }
            }
            // A cluster: emoji joined by U+200D, a flag's second regional
            // indicator or a skin tone is one glyph of the color font (its
            // ligature), which takes no more room.
            if (prev) |p| {
                if (p.font.hasColorGlyphs() and p.font.glyphIndex(cp) != 0 and (joins_cluster or (isRegionalIndicator(cp) and pending_flag) or isSkinTone(cp))) {
                    if (cluster_len > 0 and cluster_len + 2 <= cluster.len) {
                        const zwj = p.font.glyphIndex(0x200D);
                        if (joins_cluster and zwj != 0) {
                            cluster[cluster_len] = zwj;
                            cluster_len += 1;
                        }
                        cluster[cluster_len] = p.font.glyphIndex(cp);
                        cluster_len += 1;
                    }
                    joins_cluster = false;
                    pending_flag = false;
                    continue;
                }
            }
            joins_cluster = false;
            pending_flag = isRegionalIndicator(cp) and !pending_flag;
            pen = applyLigature(run, cluster[0..cluster_len], pen, size, keyed);
            cluster_len = 0;
            const whole = isBitmapOnly(m.font) and self.fonts.has(m.font);
            if (m.font.hasColorGlyphs()) {
                cluster[0] = id;
                cluster_len = 1;
            }
            const f = m.font;
            const own_keyed = if (small) self.keyed_small else keyed;
            const glyph_size = sizeFor(f, if (small) self.size_small else size, own_keyed);
            const scale = glyph_size / @as(f64, @floatFromInt(f.units_per_em));
            if (opts.kerning) {
                if (prev) |p| {
                    if (p.font == f and p.small == small and (opts.kern_spaces or (cp != ' ' and p.cp != ' '))) {
                        const kern = harfBuzzScale(f.kerning(p.id, id), own_keyed, f.units_per_em);
                        pen += kern;
                    }
                }
            }
            try run.glyphs.append(self.allocator, .{
                .font = f,
                .id = id,
                .x = pen,
                .scale = scale,
                .synthetic_italic = m.synthetic_italic,
                .synthetic_bold = m.synthetic_bold,
                .size = @floatCast(own_keyed),
                .byte = @intCast(byte),
                .whole = whole,
                .unhinted = self.unhinted(m, own_keyed),
            });
            pen += glyphAdvance(f, id, glyph_size, whole);
            pen += opts.letter_spacing;
            if (cp == ' ') pen += opts.word_spacing;
            prev = .{ .font = f, .id = id, .cp = cp, .small = small };
        }
        pen = applyLigature(run, cluster[0..cluster_len], pen, size, keyed);
        return pen;
    }
};

/// The last glyph of `run` as its cluster's ligature, when the font has
/// one (a flag, a ZWJ sequence, a skin tone): the pen moves by the
/// difference in advance.
fn applyLigature(run: *Run, cluster: []const u16, pen: f64, size: f64, keyed: f64) f64 {
    if (cluster.len < 2 or run.glyphs.items.len == 0) return pen;
    const g = &run.glyphs.items[run.glyphs.items.len - 1];
    const lig = g.font.ligature(cluster) orelse return pen;
    const glyph_size = sizeFor(g.font, size, keyed);
    const before = glyphAdvance(g.font, g.id, glyph_size, g.whole);
    g.id = lig.glyph;
    return pen + glyphAdvance(g.font, g.id, glyph_size, g.whole) - before;
}

fn glyphAdvance(f: *const truetype.Font, id: u16, size: f64, whole: bool) f64 {
    const advance = advanceOf(f, id, size);
    return if (whole) @round(advance) else advance;
}

/// The fonts of a family list, past the first.
const ListFonts = struct {
    io: std.Io,
    names: []const []const u8,
    weight: u16,
    italic: bool,
    primary: font_index.Match,
    matches: [9]font_index.Match = undefined,
    len: usize = 0,
    ready: bool = false,

    /// They end with the standard font.
    fn others(self: *ListFonts) []const font_index.Match {
        if (!self.ready) {
            self.ready = true;
            const standard = font_index.match(self.io, .{ .families = &.{"\"lp no such family\""}, .weight = self.weight, .italic = self.italic });
            for (self.names) |name| {
                const m = font_index.match(self.io, .{ .families = &.{name}, .weight = self.weight, .italic = self.italic }) orelse continue;
                if (m.font == self.primary.font) continue;
                if (standard) |s| {
                    // An unknown family resolves to the default font.
                    if (m.font == s.font and name.len > 0 and name[0] == '"') continue;
                }
                if (self.len == self.matches.len - 1) break;
                self.matches[self.len] = m;
                self.len += 1;
            }
            if (standard) |s| {
                self.matches[self.len] = s;
                self.len += 1;
            }
        }
        return self.matches[0..self.len];
    }

    /// The font that draws `cp` and its glyph there: the list's first that
    /// has it, then the system's fallback.
    fn select(self: *ListFonts, cp: u21) struct { font_index.Match, u16 } {
        const id = self.primary.font.glyphIndex(cp);
        if (id != 0 or cp <= 0x20) return .{ self.primary, id };
        for (self.others()) |m| {
            const other = m.font.glyphIndex(cp);
            if (other != 0) return .{ m, other };
        }
        // The first family's regular face, made bold or slanted
        // (FontCache::FallbackOnStandardFontStyle).
        if (self.names.len > 0 and (self.weight >= 600 or self.italic)) {
            if (font_index.regularFor(self.io, self.names[0], cp, self.weight, self.italic)) |m| {
                return .{ m, m.font.glyphIndex(cp) };
            }
        }
        if (font_index.fallbackFor(self.io, cp, self.weight, self.italic)) |m| {
            const other = m.font.glyphIndex(cp);
            if (other != 0) return .{ m, other };
        }
        return .{ self.primary, 0 };
    }

    /// Whether the list has `font`, rather than the system's fallback.
    fn has(self: *ListFonts, font: *const truetype.Font) bool {
        if (font == self.primary.font) return true;
        for (self.others()) |m| {
            if (m.font == font) return true;
        }
        return false;
    }
};

/// A canvas font's ascent and descent, as Blink's
/// FontMetrics::AscentDescentWithHacks makes them with subpixel ascent and
/// descent (canvas fonts have it): rounded, except for a tiny font, which
/// keeps Skia's unrounded metrics (the text size times the font's
/// ascender over its em, in floats) so its baselines stay apart
/// (crbug.com/338908).
fn canvasAscentDescent(asc: f64, desc: f64, upem: u16, size: f64, keyed: f64) [2]f64 {
    const em: f32 = @floatFromInt(upem);
    const text_size: f32 = @floatCast(keyed);
    const sk_ascent = @as(f32, @floatCast(asc)) / em * text_size;
    const sk_descent = @as(f32, @floatCast(desc)) / em * text_size;
    if (sk_ascent < 3 or sk_ascent + sk_descent < 2) {
        return .{ sk_ascent, sk_descent };
    }
    const scale = size / @as(f64, @floatFromInt(upem));
    return .{ @round(asc * scale), @round(desc * scale) };
}

/// The size a font's glyphs are scaled to: FreeType's 26.6 one for an
/// outline font, and the font cache's for a color bitmap one, whose strike
/// Skia scales by the float size (Chrome 155: 😀 at 16.01px advances
/// 19.984375, at 16.009px 19.96875).
fn sizeFor(f: *const truetype.Font, size: f64, keyed: f64) f64 {
    return if (isBitmapOnly(f)) keyed else size;
}

/// Blink's font cache keys a size in hundredths of a pixel, truncated (a
/// float times 100, as an unsigned).
fn fontCacheSize(size: f64) f64 {
    const f: f32 = @floatCast(size);
    const hundredths = f * 100;
    if (!(hundredths > 0)) return 0;
    if (!(hundredths < 4e9)) return size;
    const keyed: f32 = @as(f32, @floatFromInt(@as(u32, @intFromFloat(hundredths)))) / 100;
    return keyed;
}

/// A value in font units as HarfBuzz scales it for Blink (GPOS and kern
/// adjustments): the font size (a float) in 16.16, rounded, as the scale.
fn harfBuzzScale(v: i32, font_size: f64, upem: u16) f64 {
    const size: f32 = @floatCast(font_size);
    const x_scale: i64 = @intFromFloat(@round(size * 65536.0));
    const x_mult = @divTrunc(x_scale << 16, @as(i64, upem));
    const scaled = (@as(i64, v) * x_mult + 32768) >> 16;
    return @as(f64, @floatFromInt(scaled)) / 65536;
}

/// An advance as FreeType gives it to Skia at a 26.6 size: the scale
/// rounded to 16.16 first (FT_DivFix), then the advance (FT_MulDiv).
fn freeTypeAdvance(adv: i64, size: f64, upem: u16) f64 {
    const size26: i64 = @intFromFloat(@round(size * 64));
    const em: i64 = upem;
    const x_scale = @divTrunc((size26 << 16) + @divTrunc(em, 2), em);
    const adv16 = @divTrunc(adv * x_scale + 32, 64);
    return @as(f64, @floatFromInt(adv16)) / 65536;
}

fn isQuotedAt(families: []const u8, name: []const u8) bool {
    // FamilyIterator returns quoted names out of its buffer, unquoted ones
    // as slices of the list.
    const base = @intFromPtr(families.ptr);
    const p = @intFromPtr(name.ptr);
    return !(p >= base and p < base + families.len);
}

fn ascenderOf(f: *const truetype.Font) i32 {
    if (f.use_typo_metrics and f.has_os2) return f.typo_ascender;
    if (f.ascender != 0) return f.ascender;
    if (f.has_os2 and f.typo_ascender != 0) return f.typo_ascender;
    return f.win_ascent;
}

fn descenderOf(f: *const truetype.Font) i32 {
    if (f.use_typo_metrics and f.has_os2) return f.typo_descender;
    if (f.ascender != 0) return f.descender;
    if (f.has_os2 and f.typo_ascender != 0) return f.typo_descender;
    return -@as(i32, f.win_descent);
}

fn isIgnorable(cp: u21) bool {
    return switch (cp) {
        0x200B...0x200F, 0x202A...0x202E, 0x2060...0x206F, 0xFE00...0xFE0F, 0xE0100...0xE01EF => true,
        // As Blink has them (Character::TreatAsZeroWidthSpace).
        0x00...0x08, 0x0B, 0x0E...0x1F, 0x7F...0x9F, 0xAD, 0xFEFF, 0xFFFC => true,
        else => false,
    };
}

fn isRegionalIndicator(cp: u21) bool {
    return cp >= 0x1F1E6 and cp <= 0x1F1FF;
}

fn isSkinTone(cp: u21) bool {
    return cp >= 0x1F3FB and cp <= 0x1F3FF;
}

pub fn isBitmapOnly(f: *const truetype.Font) bool {
    return !f.has_glyf and f.bitmap_ppem > 0;
}

/// A glyph's advance at `size`. Color bitmap fonts advance by their
/// strike's whole-pixel advance, scaled in floats as Skia does, which
/// HarfBuzz takes in 16.16, truncated (Blink's SkScalarToHarfBuzzPosition):
/// 😀 at 1px is 81769/65536 in Chrome 155.
fn advanceOf(f: *const truetype.Font, id: u16, size: f64) f64 {
    const upem: f64 = @floatFromInt(f.units_per_em);
    const adv: f64 = @floatFromInt(f.advanceWidth(id));
    if (isBitmapOnly(f)) {
        const ppem: f64 = @floatFromInt(f.bitmap_ppem);
        const strike: f32 = @floatCast(@round(adv * ppem / upem));
        const scaled = strike * (@as(f32, @floatCast(size)) / @as(f32, @floatCast(ppem)));
        return @trunc(@as(f64, scaled) * 65536) / 65536;
    }
    if (f.units_per_em == 0) return 0;
    return freeTypeAdvance(f.advanceWidth(id), size, f.units_per_em);
}

/// Blink's normalized typo ascent and descent: the em split in the ratio
/// of `ascent` to `descent`, in 1/64 px.
fn emBox(ascent: f64, descent: f64, size: f64) [2]f64 {
    const height = ascent + descent;
    if (!(height > 0) or ascent < 0 or ascent > height) return .{ size, 0 };
    const a = @round(ascent * size / height * 64) / 64;
    return .{ a, @round(size * 64) / 64 - a };
}

fn estimate(text: []const u8, font: Font, opts: Options) Run {
    var width = text_measure.width(text, font.size);
    const chars = std.unicode.utf8CountCodepoints(text) catch text.len;
    width += opts.letter_spacing * @as(f64, @floatFromInt(chars));
    const em = emBox(text_measure.ASCENT, text_measure.DESCENT, font.size);
    return .{
        .width = width,
        .ascent = @round(font.size * text_measure.ASCENT),
        .descent = @round(font.size * text_measure.DESCENT),
        .em_ascent = em[0],
        .em_descent = em[1],
        .estimated = true,
    };
}

pub const Bounds = struct { left: f64, right: f64, ascent: f64, descent: f64 };

/// Chrome's vertical ink bounds come from hinted glyphs. For a font we have
/// no hinted outlines of (one not from the font index), rounding up all but
/// the first fifth of a pixel is what fits its results best (measured on 16
/// fonts and sizes).
fn hintedExtent(v: f64) f64 {
    return @ceil(v - 0.2);
}

/// The ink extents of a run relative to its start and baseline, the way
/// Chrome reports them: each glyph's box, its hinted outline's rounded out
/// to whole pixels (hint.zig), from its pen position.
pub fn inkBounds(run: *const Run) Bounds {
    var b: Bounds = .{ .left = std.math.inf(f64), .right = -std.math.inf(f64), .ascent = -std.math.inf(f64), .descent = -std.math.inf(f64) };
    var any = false;
    for (run.glyphs.items) |g| {
        if (isBitmapOnly(g.font)) {
            // Color bitmaps: the strike's box, scaled and rounded out (an
            // unhinted image), slanted by a synthetic italic as Skia draws
            // it.
            const size = g.scale * @as(f64, @floatFromInt(g.font.units_per_em));
            const k = size / @as(f64, @floatFromInt(g.font.bitmap_ppem));
            const ascent = @as(f64, @floatFromInt(g.font.bitmap_ascender)) * k;
            const descent = -@as(f64, @floatFromInt(g.font.bitmap_descender)) * k;
            var left: f64 = 0;
            var right = advanceOf(g.font, g.id, size);
            if (g.synthetic_italic) {
                left -= descent * italic_skew;
                right += ascent * italic_skew;
            }
            any = true;
            b.left = @min(b.left, g.x + @floor(left));
            b.right = @max(b.right, g.x + @ceil(right));
            b.ascent = @max(b.ascent, @ceil(ascent - 1e-3));
            b.descent = @max(b.descent, @ceil(descent - 1e-3));
            continue;
        }
        if (g.font.hinted) |face| hinted: {
            const size: f32 = @floatCast(g.scale * @as(f64, @floatFromInt(g.font.units_per_em)));
            var box = hint.glyphBox(face, size, if (g.synthetic_italic) -italic_skew else 0, !g.unhinted, g.id) orelse break :hinted;
            if (box.isEmpty()) continue;
            if (g.synthetic_bold) {
                if (boldBox(g, size)) |bold| box = bold;
            }
            any = true;
            b.left = @min(b.left, g.x + box.left);
            b.right = @max(b.right, g.x + box.right);
            b.ascent = @max(b.ascent, -box.top - g.y);
            b.descent = @max(b.descent, box.bottom + g.y);
            continue;
        }
        const box = g.font.glyphBox(g.id) orelse continue;
        if (box.x_min >= box.x_max and box.y_min >= box.y_max) continue;
        any = true;
        var x_min = @as(f64, @floatFromInt(box.x_min)) * g.scale;
        var x_max = @as(f64, @floatFromInt(box.x_max)) * g.scale;
        if (g.synthetic_italic) {
            x_min += @as(f64, @floatFromInt(box.y_min)) * g.scale * italic_skew;
            x_max += @as(f64, @floatFromInt(box.y_max)) * g.scale * italic_skew;
        }
        b.left = @min(b.left, g.x + @floor(x_min));
        b.right = @max(b.right, g.x + @ceil(x_max));
        b.ascent = @max(b.ascent, hintedExtent(@as(f64, @floatFromInt(box.y_max)) * g.scale));
        b.descent = @max(b.descent, hintedExtent(-@as(f64, @floatFromInt(box.y_min)) * g.scale));
    }
    if (!any) {
        if (run.estimated and run.width > 0) {
            return .{ .left = 0, .right = run.width, .ascent = run.ascent, .descent = run.descent };
        }
        return .{ .left = 0, .right = 0, .ascent = 0, .descent = 0 };
    }
    return b;
}

/// The box of a glyph Skia makes bold itself: its thickened outline's.
fn boldBox(g: Glyph, size: f32) ?hint.Box {
    var strike = glyph_mask.Strike.init(.{}, size, if (g.synthetic_italic) -italic_skew else 0) orelse return null;
    if (g.unhinted) strike.hinted = false;
    const r = (glyph_mask.boundsOf(std.heap.smp_allocator, &strike, g.font.hinted.?, g.id, glyph_mask.boldFrame(null, size)) catch return null) orelse return null;
    return .{ .left = @floor(r.left), .top = @floor(r.top), .right = @ceil(r.right), .bottom = @ceil(r.bottom) };
}

/// Skia's fake italic: x skewed by a quarter of y.
const italic_skew = 0.25;

/// Adds every glyph's outline to `path`, with the run's origin at `origin`
/// (device space through `t`), scaled horizontally by `x_scale` (maxWidth).
pub fn appendOutlines(run: *const Run, allocator: Allocator, path: *Path, t: Transform, x_scale: f64) !void {
    for (run.glyphs.items) |g| {
        if (!g.font.has_glyf) continue;
        // Font units (y up) to the run's space, then through t.
        var glyph_t: Transform = .{ .a = g.scale * x_scale, .b = 0, .c = 0, .d = -g.scale, .e = g.x * x_scale, .f = g.y };
        if (g.synthetic_italic) glyph_t.c = g.scale * italic_skew * x_scale;
        var sink: OutlineSink = .{ .allocator = allocator, .path = path, .t = t.multiply(glyph_t) };
        g.font.outline(g.id, &sink) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
    }
}

const OutlineSink = struct {
    allocator: Allocator,
    path: *Path,
    t: Transform,

    fn map(self: *const OutlineSink, x: f32, y: f32) geom.Point {
        return self.t.apply(.{ .x = x, .y = y });
    }

    pub fn moveTo(self: *OutlineSink, x: f32, y: f32) !void {
        try self.path.moveTo(self.allocator, self.map(x, y));
    }
    pub fn lineTo(self: *OutlineSink, x: f32, y: f32) !void {
        try self.path.lineTo(self.allocator, self.map(x, y));
    }
    pub fn quadTo(self: *OutlineSink, cx: f32, cy: f32, x: f32, y: f32) !void {
        try self.path.quadTo(self.allocator, self.map(cx, cy), self.map(x, y));
    }
    pub fn close(self: *OutlineSink) !void {
        try self.path.close(self.allocator);
    }
};

const testing = std.testing;

fn expectFont(expected: ?[]const u8, input: []const u8) !void {
    var buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    const parsed = parseFont(input, 10, .{ 1920, 1080 }, &w);
    if (expected) |e| {
        try testing.expect(parsed != null);
        try testing.expectEqualStrings(e, w.buffered());
    } else {
        try testing.expect(parsed == null);
    }
}

test "canvas.text: font serialization" {
    // Chrome's results for each input.
    try expectFont("italic bold 16px serif", "italic bold 12pt serif");
    try expectFont("20px Arial", "20px/1.5 Arial");
    try expectFont("bold 10px Arial", "700 10px Arial");
    try expectFont("10px \"Times New Roman\", serif", "10px \"Times New Roman\", serif");
    // The getter puts small-caps back, from the state.
    try expectFont("10px serif", "small-caps 10px serif");
    try expectFont("100 10px a", "100 10px a");
    try expectFont("italic 10px a", "oblique 10px a");
    try expectFont("10px a", "condensed 10px a");
    try expectFont("bold 10px a", "semi-condensed bold 10px a");
    try expectFont("10px serif", "1em serif");
    try expectFont("5px serif", "50% serif");
    try expectFont(null, "12px");
    try expectFont("italic 10px a", "italic 400 normal 10px a");
    try expectFont("10px sans-serif", "10PX SANS-SERIF");
    try expectFont("10px sans-serif", "  10px   sans-serif  ");
    try expectFont("12px serif", "larger serif");
    try expectFont("10px \"Foo Bar\", sans-serif", "10px  Foo  Bar , sans-serif");
    try expectFont("600 10px x", "normal normal 600 10px x");
    try expectFont("bold 10px x", "bolder 10px x");
    try expectFont("10.5px x", "10.5px x");
    try expectFont("10px x", "1e1px x");
    try expectFont(null, "inherit");
    try expectFont(null, "10px inherit");
    try expectFont("0px x", "0px x");
    try expectFont(null, "-1px x");
    try expectFont("10px quoted", "10px 'quoted'");
    try expectFont("16px Arial", "caption");
    try expectFont("20px Arial", "calc(10px + 1em)/2 Arial");
    try expectFont("6px a", "calc(50% + 1px) a");
    try expectFont("500 9px a", "calc(400 + 100) calc((1px + 2px) * 3)a");
    try expectFont("0px a", "calc(10px - 20px) a");
    try expectFont(null, "calc(1px+2px) a");
    try expectFont(null, "calc(10) a");
    try expectFont("19.2px a", "1vw a");
    try expectFont("27.77px aanotafontaa", "27.77px aanotafontaa");
}

test "canvas.text: families" {
    var it: FamilyIterator = .{ .text = "\"Foo Bar\", sans-serif, x" };
    try testing.expectEqualStrings("Foo Bar", it.next().?);
    try testing.expectEqualStrings("sans-serif", it.next().?);
    try testing.expectEqualStrings("x", it.next().?);
    try testing.expectEqual(null, it.next());
}

test "canvas.text: spacing" {
    var buf: [32]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    const spacing = parseSpacing("1.5PX", &w).?;
    try testing.expectEqual(1.5, spacing.value);
    try testing.expectEqual(.px, spacing.unit);
    try testing.expectEqualStrings("1.5px", w.buffered());
    try testing.expectEqual(null, parseSpacing("0", &w));
    try testing.expectEqual(null, parseSpacing("normal", &w));
}

test "canvas.text: Chrome's advance and kerning rounding" {
    // Values Chrome 155 measured (Ubuntu and FreeSerif: 1000 units per em;
    // Arimo: 2048), each a whole number of 1/65536 px.
    const expectEqual = std.testing.expectEqual;
    // Ubuntu's H (697 units) at 32px, 27.78px and 0.5px.
    try expectEqual(22.304046630859375, freeTypeAdvance(697, 32, 1000));
    try expectEqual(19.352569580078125, freeTypeAdvance(697, @floor(fontCacheSize(27.77777777777778) * 64) / 64, 1000));
    try expectEqual(0.348480224609375, freeTypeAdvance(697, 0.5, 1000));
    // Arimo's H (1479 units) at 27.78px.
    try expectEqual(20.05145263671875, freeTypeAdvance(1479, @floor(fontCacheSize(27.77777777777778) * 64) / 64, 2048));
    // Kerning: Arimo's A-V (-152) at 27.78px and 11.9px, FreeSerif's T-o
    // (-25) at 10.3px.
    try expectEqual(@as(f32, 27.77), @as(f32, @floatCast(fontCacheSize(27.77777777777778))));
    try expectEqual(-135073.0 / 65536.0, harfBuzzScale(-152, fontCacheSize(27.77777777777778), 2048));
    try expectEqual(-57882.0 / 65536.0, harfBuzzScale(-152, fontCacheSize(11.904761904761905), 2048));
    try expectEqual(-16876.0 / 65536.0, harfBuzzScale(-25, fontCacheSize(10.3), 1000));
}

test "canvas.text: a color bitmap font's size is the font cache's" {
    // Only where the font is installed (Chrome 155 measured against
    // /usr/share/fonts/truetype/noto/NotoColorEmoji.ttf, a 109 ppem strike):
    // 😀's advance, in LayoutUnits, at each size. FreeType's 26.6 size would
    // give 19.96875 at 16.01px, 19.984375 at 16.02px.
    const path = "/usr/share/fonts/truetype/noto/NotoColorEmoji.ttf";
    const data = std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, std.testing.allocator, .limited(64 << 20)) catch return error.SkipZigTest;
    defer std.testing.allocator.free(data);
    const font = try truetype.Font.init(data, 0);
    if (!isBitmapOnly(&font) or font.bitmap_ppem != 109) return error.SkipZigTest;
    const grin = font.glyphIndex(0x1F600);

    const cases = [_][2]f64{
        .{ 16, 19.96875 },
        .{ 16.009, 19.96875 },
        .{ 16.01, 19.984375 },
        .{ 16.015968322753906, 19.984375 },
        .{ 16.02, 20 },
        .{ 16.1, 20.09375 },
        .{ 16.3, 20.328125 },
    };
    for (cases) |c| {
        const keyed = fontCacheSize(c[0]);
        const advance = advanceOf(&font, grin, sizeFor(&font, @floor(keyed * 64) / 64, keyed));
        try std.testing.expectEqual(c[1], @ceil(advance * 64 - 1e-3) / 64);
    }

    // At 1px HarfBuzz's 16.16 truncation shows (Chrome 155's measureText).
    try std.testing.expectEqual(81769.0 / 65536.0, advanceOf(&font, grin, sizeFor(&font, 1, fontCacheSize(1))));
}

test "canvas.text: a tiny font keeps unrounded ascent and descent" {
    // Arimo's hhea ascender and descender (1854, -434 in a 2048 em), as
    // Chrome 155's fontBoundingBoxAscent/Descent give them.
    try std.testing.expectEqual([2]f64{ 0.9052734375, 0.2119140625 }, canvasAscentDescent(1854, 434, 2048, 1, 1));
    try std.testing.expectEqual([2]f64{ 14, 3 }, canvasAscentDescent(1854, 434, 2048, 16, 16));
}
