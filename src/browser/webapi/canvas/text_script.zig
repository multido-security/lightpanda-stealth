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

//! Which text needs more than a glyph per character, and the order mixed
//! text shows in.

const std = @import("std");
const hint = @import("hint.zig");

const Allocator = std.mem.Allocator;

/// A stretch of text laid out in one go.
pub const Piece = struct {
    start: usize,
    end: usize,
    /// Its embedding level: right to left when odd.
    level: u8,
    /// Whether it goes through HarfBuzz.
    shaped: bool,

    pub fn isRtl(self: Piece) bool {
        return self.level & 1 == 1;
    }
};

/// Whether every character of `text` stands on its own, left to right.
pub fn isSimple(text: []const u8) bool {
    // Nothing below U+0300 (0xCC 0x80) needs shaping.
    for (text) |c| {
        if (c >= 0xCC) break;
    } else return true;
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    while (it.nextCodepoint()) |cp| {
        if (needsShaping(cp)) return false;
    }
    return true;
}

/// A combining mark: drawn with what comes before it.
pub fn isMark(cp: u21) bool {
    return switch (cp) {
        0x0300...0x036F, 0x0483...0x0489, 0x1AB0...0x1AFF, 0x1DC0...0x1DFF, 0x20D0...0x20FF, 0xFE20...0xFE2F => true,
        // Hebrew, Arabic, Syriac.
        0x0591...0x05BD, 0x05BF, 0x05C1, 0x05C2, 0x05C4, 0x05C5, 0x05C7 => true,
        0x0610...0x061A, 0x064B...0x065F, 0x0670, 0x06D6...0x06DC, 0x06DF...0x06E4, 0x06E7, 0x06E8, 0x06EA...0x06ED => true,
        0x0711, 0x0730...0x074A, 0x08D3...0x08E1, 0x08E3...0x08FF => true,
        // Indic signs, by their places in each block.
        0x0900...0x0DFF => switch ((cp - 0x0900) & 0x7F) {
            0x00...0x03, 0x3A...0x3C, 0x3E...0x4F, 0x51...0x57, 0x62, 0x63 => true,
            else => false,
        },
        // Thai, Lao, Tibetan, Myanmar, Khmer.
        0x0E31, 0x0E34...0x0E3A, 0x0E47...0x0E4E, 0x0EB1, 0x0EB4...0x0EBC, 0x0EC8...0x0ECE => true,
        0x0F71...0x0F84, 0x0F90...0x0FBC, 0x102B...0x103E, 0x17B4...0x17D3 => true,
        else => false,
    };
}

/// A letter of a script written joined up, which letter-spacing leaves alone.
pub fn isCursive(cp: u21) bool {
    return switch (cp) {
        // Arabic, Syriac, N'Ko, Mandaic, Mongolian, Phags-pa, Hanifi Rohingya.
        0x0620...0x064A, 0x066E...0x06D3, 0x06D5, 0x06E5, 0x06E6, 0x06EE, 0x06EF, 0x06FA...0x06FF => true,
        0x0700...0x07BF, 0x07C0...0x07FF, 0x0840...0x08FF, 0x1800...0x18AF, 0xA840...0xA87F => true,
        0xFB50...0xFDFF, 0xFE70...0xFEFC, 0x10D00...0x10D3F => true,
        else => false,
    };
}

fn needsShaping(cp: u21) bool {
    return switch (cp) {
        0x0300...0x036F, 0x0483...0x0489, 0x0590...0x109F, 0x1100...0x11FF => true,
        0x1700...0x18AF, 0x1900...0x1CFF, 0x1DC0...0x1DFF, 0x20D0...0x20FF => true,
        0xA800...0xA8FF, 0xA900...0xAADF, 0xABC0...0xABFF, 0xFB1D...0xFDFF, 0xFE20...0xFE2F, 0xFE70...0xFEFE => true,
        0x10800...0x11FFF, 0x1E800...0x1EFFF => true,
        else => false,
    };
}

/// `text` in pieces, in the order they show in from left to right.
pub fn pieces(arena: Allocator, text: []const u8, rtl: bool) ![]const Piece {
    // Canvas text is one paragraph: its line breaks are spaces.
    const line = try arena.dupe(u8, text);
    for (line) |*c| switch (c.*) {
        '\t', '\n', 0x0C, '\r' => c.* = ' ',
        else => {},
    };
    const levels = try hint.bidiLevels(arena, line, rtl);

    const Char = struct { at: usize, shaped: bool };
    var chars: std.ArrayList(Char) = .empty;
    var it = std.unicode.Utf8View.initUnchecked(line).iterator();
    while (true) {
        const at = it.i;
        const cp = it.nextCodepoint() orelse break;
        var c: Char = .{ .at = at, .shaped = needsShaping(cp) };
        if (chars.items.len > 0) {
            const before = &chars.items[chars.items.len - 1];
            // A mark goes with its letter, which a joiner stays with too.
            if (isMark(cp)) before.shaped = true;
            if (cp == 0x200C or cp == 0x200D) c.shaped = before.shaped;
        }
        try chars.append(arena, c);
    }

    var out: std.ArrayList(Piece) = .empty;
    var highest: u8 = 0;
    for (chars.items, 0..) |c, n| {
        const end = if (n + 1 < chars.items.len) chars.items[n + 1].at else text.len;
        const level = levels[c.at];
        highest = @max(highest, level);
        // Shaped text keeps the spaces between its words.
        const shaped = c.shaped or level & 1 == 1;
        if (out.items.len > 0) {
            const last = &out.items[out.items.len - 1];
            if (last.level == level and last.shaped == shaped) {
                last.end = end;
                continue;
            }
        }
        try out.append(arena, .{ .start = c.at, .end = end, .level = level, .shaped = shaped });
    }

    // Rule L2: from the highest level down, reverse what is at or above it.
    var level = highest;
    while (level > 0) : (level -= 1) {
        var from: usize = 0;
        while (from < out.items.len) {
            if (out.items[from].level < level) {
                from += 1;
                continue;
            }
            var to = from;
            while (to < out.items.len and out.items[to].level >= level) to += 1;
            std.mem.reverse(Piece, out.items[from..to]);
            from = to;
        }
    }
    return out.items;
}

const testing = std.testing;

fn expectPieces(expected: []const []const u8, text: []const u8, rtl: bool) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const got = try pieces(arena.allocator(), text, rtl);
    try testing.expectEqual(expected.len, got.len);
    for (expected, got) |e, g| try testing.expectEqualStrings(e, text[g.start..g.end]);
}

test "canvas text: what needs shaping" {
    try testing.expect(isSimple("Cwm fjordbank glyphs, \u{e9}\u{1F603}\u{6F22}"));
    try testing.expect(!isSimple("e\u{301}"));
    try testing.expect(!isSimple("\u{0627}"));
}

test "canvas text: the order of mixed directions" {
    try expectPieces(&.{ "a ", "\u{05D0} \u{05D1}", " b" }, "a \u{05D0} \u{05D1} b", false);
    try expectPieces(&.{ "a ", "12", "\u{05D0} " }, "a \u{05D0} 12", false);
    try expectPieces(&.{ "b", " \u{05D0} ", "a" }, "a \u{05D0} b", true);
    // A number keeps its separators, and a bracket its side.
    try expectPieces(&.{ "12:30", "\u{0627} " }, "\u{0627} 12:30", false);
    try expectPieces(&.{ "34", " ", "12" }, "12 34", true);
    try expectPieces(&.{ "a (", "\u{05D0}", ") b" }, "a (\u{05D0}) b", false);
}
