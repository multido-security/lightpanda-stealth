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

//! A font-family list, parsed and serialized as Blink does (the specified,
//! the computed and a rule's value alike): a generic family lowercase and
//! bare; a family name bare when it's one identifier that isn't a generic
//! family or a CSS-wide keyword, otherwise a double-quoted string; ", "
//! between them. A family name written as several identifiers is one name,
//! joined with single spaces: `Times New Roman` is "Times New Roman".

const std = @import("std");
const Tokenizer = @import("Tokenizer.zig");

const Allocator = std.mem.Allocator;

/// `value` serialized, or null when it isn't a family list.
pub fn serialize(arena: Allocator, value: []const u8) !?[]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var name: std.ArrayList(u8) = .empty;
    var idents: usize = 0;
    var quoted = false;
    var families: usize = 0;

    var tokenizer: Tokenizer = .{ .input = value };
    while (true) {
        const token = tokenizer.next();
        const end = token == null or token.? == .comma;
        if (end) {
            if (idents == 0 and !quoted) return null;
            if (families > 0) try out.writer.writeAll(", ");
            if (!quoted and idents == 1) {
                if (generic(name.items)) |g| {
                    try out.writer.writeAll(g);
                } else if (keyword(name.items)) {
                    // inherit, serif: a CSS-wide keyword can't be in a list
                    return null;
                } else {
                    try writeName(&out.writer, name.items);
                }
            } else {
                try writeName(&out.writer, name.items);
            }
            families += 1;
            if (token == null) break;
            name.clearRetainingCapacity();
            idents = 0;
            quoted = false;
            continue;
        }
        switch (token.?) {
            .white_space => {},
            .ident => |raw| {
                if (quoted) return null;
                if (idents > 0) try name.append(arena, ' ');
                try decode(arena, &name, raw);
                idents += 1;
            },
            .string => |raw| {
                if (quoted or idents > 0) return null;
                try decode(arena, &name, raw);
                quoted = true;
            },
            else => return null,
        }
    }
    return out.written();
}

const generics = [_][]const u8{
    "serif",         "sans-serif",   "cursive",    "fantasy",      "monospace",
    "system-ui",     "math",         "emoji",      "fangsong",     "ui-serif",
    "ui-sans-serif", "ui-monospace", "ui-rounded", "-webkit-body", "-webkit-pictograph",
};

// The generic family `ident` names, lowercase.
fn generic(ident: []const u8) ?[]const u8 {
    for (generics) |g| {
        if (std.ascii.eqlIgnoreCase(ident, g)) return g;
    }
    return null;
}

fn keyword(ident: []const u8) bool {
    for ([_][]const u8{ "inherit", "initial", "unset", "revert", "revert-layer", "default" }) |k| {
        if (std.ascii.eqlIgnoreCase(ident, k)) return true;
    }
    return false;
}

fn writeName(w: *std.Io.Writer, name: []const u8) !void {
    if (isIdentifier(name) and generic(name) == null and !keyword(name)) {
        return w.writeAll(name);
    }
    try w.writeByte('"');
    for (name) |c| {
        switch (c) {
            '"', '\\' => {
                try w.writeByte('\\');
                try w.writeByte(c);
            },
            0x01...0x1F, 0x7F => try w.print("\\{x} ", .{c}),
            else => try w.writeByte(c),
        }
    }
    try w.writeByte('"');
}

// One CSS identifier (not a custom property name): a letter, `_` or non-ASCII
// first, or `-` and then one, and name characters after.
fn isIdentifier(name: []const u8) bool {
    if (name.len == 0) return false;
    var i: usize = 0;
    if (name[0] == '-') i = 1;
    if (i >= name.len) return false;
    const first = name[i];
    if (!(std.ascii.isAlphabetic(first) or first == '_' or first >= 0x80)) return false;
    for (name[i + 1 ..]) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c >= 0x80)) return false;
    }
    return true;
}

// `raw` (a token's text) with its escapes replaced, appended to `out`.
fn decode(arena: Allocator, out: *std.ArrayList(u8), raw: []const u8) !void {
    var i: usize = 0;
    while (i < raw.len) {
        const c = raw[i];
        if (c != '\\' or i + 1 >= raw.len) {
            try out.append(arena, c);
            i += 1;
            continue;
        }
        i += 1;
        const n = raw[i];
        if (n == '\n' or n == '\r' or n == 0x0C) {
            // an escaped newline in a string is nothing
            i += 1;
            if (n == '\r' and i < raw.len and raw[i] == '\n') i += 1;
            continue;
        }
        if (!std.ascii.isHex(n)) {
            try out.append(arena, n);
            i += 1;
            continue;
        }
        var cp: u32 = 0;
        var digits: usize = 0;
        while (i < raw.len and digits < 6 and std.ascii.isHex(raw[i])) : (digits += 1) {
            cp = cp * 16 + (std.fmt.charToDigit(raw[i], 16) catch unreachable);
            i += 1;
        }
        if (i < raw.len and std.ascii.isWhitespace(raw[i])) i += 1;
        const scalar: u21 = if (cp == 0 or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF)) 0xFFFD else @intCast(cp);
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(scalar, &buf) catch unreachable;
        try out.appendSlice(arena, buf[0..len]);
    }
}

const testing = std.testing;

test "font_family: serialize as Chrome 155" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "'F1'", "F1" },
        .{ "\"F1\"", "F1" },
        .{ "F1", "F1" },
        .{ "'Times New Roman'", "\"Times New Roman\"" },
        .{ "Times New Roman", "\"Times New Roman\"" },
        .{ "'serif'", "\"serif\"" },
        .{ "SERIF", "serif" },
        .{ "'Noto Sans', serif", "\"Noto Sans\", serif" },
        .{ "Arial,sans-serif", "Arial, sans-serif" },
        .{ "'a b' , \"c\"", "\"a b\", c" },
        .{ "'1abc'", "\"1abc\"" },
        .{ "'-a'", "-a" },
        .{ "'--a'", "\"--a\"" },
        .{ "'a.b'", "\"a.b\"" },
        .{ "'inherit'", "\"inherit\"" },
        .{ "'default'", "\"default\"" },
        .{ "'a\"b'", "\"a\\\"b\"" },
        .{ "'a\\'b'", "\"a'b\"" },
        .{ "'system-ui'", "\"system-ui\"" },
        .{ "-apple-system", "-apple-system" },
        .{ "BlinkMacSystemFont", "BlinkMacSystemFont" },
        .{ "font1 font2", "\"font1 font2\"" },
        .{ "'\u{e9}'", "\u{e9}" },
        .{ "'\\e9'", "\u{e9}" },
        .{ "'  x  '", "\"  x  \"" },
        .{ "''", "\"\"" },
        .{ "\"x\", \"y\", 'z'", "x, y, z" },
        .{ "-webkit-body", "-webkit-body" },
        .{ "serif,", null },
        .{ "", null },
        .{ "10px", null },
        .{ "a 'b'", null },
        .{ "inherit, serif", null },
    };
    for (cases) |case| {
        const got = try serialize(arena, case[0]);
        if (case[1]) |want| {
            testing.expectEqualStrings(want, got orelse "(null)") catch |err| {
                std.debug.print("font-family: {s}\n", .{case[0]});
                return err;
            };
        } else {
            testing.expectEqual(@as(?[]const u8, null), got) catch |err| {
                std.debug.print("font-family: {s}\n", .{case[0]});
                return err;
            };
        }
    }
}
