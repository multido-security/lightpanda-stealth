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

//! Splits GLSL source into preprocessing tokens. Comments become whitespace,
//! a backslash-newline joins two lines, and every line ends with an .eol.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Diag = @import("Diag.zig");

pub const Kind = enum(u8) { ident, int_lit, float_lit, punct, eol, eof };

pub const Token = struct {
    kind: Kind,
    text: []const u8,
    line: u32,
    // #line's source-string number.
    file: u32 = 0,
    // Whitespace (or a comment) precedes the token on its line.
    space: bool = false,
    // Offset in the cleaned source (for #error's raw text).
    pos: u32 = 0,

    pub fn is(self: Token, text: []const u8) bool {
        return (self.kind == .punct or self.kind == .ident) and std.mem.eql(u8, self.text, text);
    }
};

pub const Result = struct {
    tokens: []Token,
    // The source without line continuations; Token.pos indexes it.
    clean: []const u8,
};

const puncts3 = [_][]const u8{ "<<=", ">>=" };
const puncts2 = [_][]const u8{ "++", "--", "<<", ">>", "<=", ">=", "==", "!=", "&&", "||", "^^", "+=", "-=", "*=", "/=", "%=", "&=", "^=", "|=", "##" };
const puncts1 = "+-*/%<>=!&|^~?:;,.()[]{}#";

/// Tokenizes `src`. An invalid character is reported and ends tokenization.
pub fn tokenize(arena: Allocator, src: []const u8, diag: *Diag) Allocator.Error!Result {
    // Remove line continuations, remembering each byte's line.
    var clean: std.ArrayList(u8) = .empty;
    var lines: std.ArrayList(u32) = .empty;
    try clean.ensureTotalCapacity(arena, src.len);
    try lines.ensureTotalCapacity(arena, src.len);
    {
        var line: u32 = 1;
        var i: usize = 0;
        while (i < src.len) {
            const c = src[i];
            if (c == '\\') {
                if (i + 1 < src.len and src[i + 1] == '\n') {
                    i += 2;
                    line += 1;
                    continue;
                }
                if (i + 2 < src.len and src[i + 1] == '\r' and src[i + 2] == '\n') {
                    i += 3;
                    line += 1;
                    continue;
                }
            }
            if (c == '\r') {
                // \r\n and a lone \r are both one newline.
                clean.appendAssumeCapacity('\n');
                lines.appendAssumeCapacity(line);
                line += 1;
                i += if (i + 1 < src.len and src[i + 1] == '\n') 2 else 1;
                continue;
            }
            clean.appendAssumeCapacity(c);
            lines.appendAssumeCapacity(line);
            if (c == '\n') line += 1;
            i += 1;
        }
    }
    const s = clean.items;
    const line_of = lines.items;

    var tokens: std.ArrayList(Token) = .empty;
    var i: usize = 0;
    var space = false;
    var last_line: u32 = 1;
    while (i < s.len) {
        const c = s[i];
        const line = line_of[i];
        last_line = line;
        if (c == '\n') {
            try tokens.append(arena, .{ .kind = .eol, .text = "", .line = line, .pos = @intCast(i) });
            space = false;
            i += 1;
            continue;
        }
        if (c == ' ' or c == '\t' or c == 0x0B or c == 0x0C) {
            space = true;
            i += 1;
            continue;
        }
        if (c == '/' and i + 1 < s.len and s[i + 1] == '/') {
            while (i < s.len and s[i] != '\n') i += 1;
            space = true;
            continue;
        }
        if (c == '/' and i + 1 < s.len and s[i + 1] == '*') {
            i += 2;
            while (i + 1 < s.len and !(s[i] == '*' and s[i + 1] == '/')) i += 1;
            i = @min(i + 2, s.len);
            space = true;
            continue;
        }
        const start = i;
        if (std.ascii.isAlphabetic(c) or c == '_') {
            while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or s[i] == '_')) i += 1;
            try tokens.append(arena, .{ .kind = .ident, .text = s[start..i], .line = line, .space = space, .pos = @intCast(start) });
            space = false;
            continue;
        }
        if (std.ascii.isDigit(c) or (c == '.' and i + 1 < s.len and std.ascii.isDigit(s[i + 1]))) {
            const hex = c == '0' and i + 1 < s.len and (s[i + 1] == 'x' or s[i + 1] == 'X');
            var is_float = false;
            if (hex) i += 2;
            while (i < s.len) {
                const d = s[i];
                if (!hex and (d == 'e' or d == 'E')) {
                    is_float = true;
                    i += 1;
                    if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
                    continue;
                }
                if (d == '.') {
                    if (!hex) is_float = true;
                    i += 1;
                    continue;
                }
                if (std.ascii.isAlphanumeric(d) or d == '_') {
                    i += 1;
                    continue;
                }
                break;
            }
            try tokens.append(arena, .{ .kind = if (is_float) .float_lit else .int_lit, .text = s[start..i], .line = line, .space = space, .pos = @intCast(start) });
            space = false;
            continue;
        }
        const rest = s[i..];
        const len: usize = blk: {
            for (puncts3) |p| if (std.mem.startsWith(u8, rest, p)) break :blk 3;
            for (puncts2) |p| if (std.mem.startsWith(u8, rest, p)) break :blk 2;
            if (std.mem.indexOfScalar(u8, puncts1, c) != null) break :blk 1;
            break :blk 0;
        };
        if (len == 0) {
            try diag.err(line, 0, s[i .. i + 1], "invalid character");
            return .{ .tokens = tokens.items, .clean = s };
        }
        try tokens.append(arena, .{ .kind = .punct, .text = s[i .. i + len], .line = line, .space = space, .pos = @intCast(start) });
        space = false;
        i += len;
    }
    try tokens.append(arena, .{ .kind = .eol, .text = "", .line = last_line, .pos = @intCast(s.len) });
    try tokens.append(arena, .{ .kind = .eof, .text = "", .line = last_line, .pos = @intCast(s.len) });
    return .{ .tokens = tokens.items, .clean = s };
}

test "Lexer: tokens and lines" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag = Diag.init(arena);
    const r = try tokenize(arena, "a+=1.5e-3; // c\n/* x\n y */ b <<= 0x1Fu\\\n+.5", &diag);
    var texts: std.ArrayList(u8) = .empty;
    for (r.tokens) |t| {
        try texts.appendSlice(arena, t.text);
        try texts.append(arena, '|');
    }
    try std.testing.expectEqualStrings("a|+=|1.5e-3|;||b|<<=|0x1Fu|+|.5|||", texts.items);
    try std.testing.expectEqual(@as(u32, 3), r.tokens[5].line);
    try std.testing.expectEqual(Kind.float_lit, r.tokens[2].kind);
    try std.testing.expectEqual(Kind.int_lit, r.tokens[7].kind);
}
