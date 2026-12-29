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

//! A media query list as Chrome 155 serializes it (MediaList.mediaText):
//! names and units lowercase, numbers in their shortest form, one space
//! between the parts of a query, ", " between queries, and "not all" for a
//! query that doesn't parse. calc() is kept as written (Chrome folds it).

const std = @import("std");
const Tokenizer = @import("Tokenizer.zig");
const shorthands = @import("shorthands.zig");

const Allocator = std.mem.Allocator;
const Token = Tokenizer.Token;

/// The queries of `text`, each serialized; none for an empty or blank list.
pub fn parseList(arena: Allocator, text: []const u8) ![]const []const u8 {
    const tokens = try tokenize(arena, text);
    if (tokens.len == 0) {
        return &.{};
    }
    var queries: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    var depth: usize = 0;
    for (tokens, 0..) |token, i| {
        switch (token) {
            .parenthesis_block, .function => depth += 1,
            .close_parenthesis => depth -|= 1,
            .comma => if (depth == 0) {
                try queries.append(arena, try serializeTokens(arena, tokens[start..i]));
                start = i + 1;
            },
            else => {},
        }
    }
    try queries.append(arena, try serializeTokens(arena, tokens[start..]));
    return queries.items;
}

/// One query serialized, or null when `text` is more than one (appendMedium
/// and deleteMedium take a single medium).
pub fn parseOne(arena: Allocator, text: []const u8) !?[]const u8 {
    const list = try parseList(arena, text);
    if (list.len != 1) {
        return null;
    }
    return list[0];
}

/// The serialized list: its queries joined with ", ".
pub fn join(arena: Allocator, queries: []const []const u8) ![]const u8 {
    return std.mem.join(arena, ", ", queries);
}

// The tokens without comments; runs of white space are one token.
fn tokenize(arena: Allocator, text: []const u8) ![]const Token {
    var tokens: std.ArrayList(Token) = .empty;
    var tokenizer: Tokenizer = .{ .input = text };
    while (tokenizer.next()) |token| {
        switch (token) {
            .comment => continue,
            .white_space => {
                if (tokens.items.len > 0 and tokens.items[tokens.items.len - 1] == .white_space) continue;
            },
            else => {},
        }
        try tokens.append(arena, token);
    }
    // trim
    var items = tokens.items;
    while (items.len > 0 and items[0] == .white_space) items = items[1..];
    while (items.len > 0 and items[items.len - 1] == .white_space) items = items[0 .. items.len - 1];
    return items;
}

const not_all = "not all";

fn serializeTokens(arena: Allocator, tokens: []const Token) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const ok = writeQuery(&out.writer, trim(tokens)) catch |err| switch (err) {
        error.Invalid => false,
        error.WriteFailed => return error.OutOfMemory,
    };
    if (!ok) {
        return not_all;
    }
    return out.written();
}

fn trim(tokens: []const Token) []const Token {
    var items = tokens;
    while (items.len > 0 and items[0] == .white_space) items = items[1..];
    while (items.len > 0 and items[items.len - 1] == .white_space) items = items[0 .. items.len - 1];
    return items;
}

const Error = error{ Invalid, WriteFailed };

// A query's top level: media types and keywords (identifiers) and
// parenthesized conditions, separated by white space. A query ending in a
// keyword, or with two types or conditions in a row, doesn't parse.
fn writeQuery(w: *std.Io.Writer, tokens: []const Token) Error!bool {
    if (tokens.len == 0) {
        return false;
    }
    var i: usize = 0;
    var words: usize = 0;
    var last_was_keyword = false;
    var last_was_term = false;
    while (i < tokens.len) {
        switch (tokens[i]) {
            .white_space => {
                i += 1;
                continue;
            },
            .ident => |name| {
                const keyword = isKeyword(name);
                if (!keyword and last_was_term) return false;
                if (words > 0) try w.writeByte(' ');
                try writeLower(w, name);
                last_was_keyword = keyword;
                last_was_term = !keyword;
                i += 1;
            },
            .parenthesis_block => {
                if (last_was_term) return false;
                const close = matchingClose(tokens, i) orelse return false;
                if (words > 0) try w.writeByte(' ');
                try writeCondition(w, tokens[i + 1 .. close]);
                last_was_keyword = false;
                last_was_term = true;
                i = close + 1;
            },
            else => return false,
        }
        words += 1;
    }
    return !last_was_keyword;
}

fn isKeyword(name: []const u8) bool {
    inline for (.{ "and", "or", "not", "only" }) |kw| {
        if (std.ascii.eqlIgnoreCase(name, kw)) return true;
    }
    return false;
}

fn matchingClose(tokens: []const Token, open: usize) ?usize {
    var depth: usize = 0;
    var i = open;
    while (i < tokens.len) : (i += 1) {
        switch (tokens[i]) {
            .parenthesis_block, .function => depth += 1,
            .close_parenthesis => {
                depth -= 1;
                if (depth == 0) return i;
            },
            else => {},
        }
    }
    return null;
}

// The inside of a parenthesized condition: a nested condition
// (`(not (color))`, `((a) or (b))`), a feature with a value
// (`min-width: 1px`), a boolean feature (`color`) or a range
// (`400px < width`).
fn writeCondition(w: *std.Io.Writer, inner: []const Token) Error!void {
    const tokens = trim(inner);
    try w.writeByte('(');
    defer w.writeByte(')') catch {};
    if (tokens.len == 0) {
        return error.Invalid;
    }
    if (tokens[0] == .parenthesis_block or (tokens[0] == .ident and std.ascii.eqlIgnoreCase(tokens[0].ident, "not"))) {
        if (!try writeQuery(w, tokens)) return error.Invalid;
        return;
    }
    var i: usize = 0;
    var first = true;
    while (i < tokens.len) {
        const token = tokens[i];
        switch (token) {
            .white_space => {
                i += 1;
                continue;
            },
            .colon => {
                try w.writeByte(':');
                i += 1;
                continue;
            },
            else => {},
        }
        if (!first) try w.writeByte(' ');
        first = false;
        switch (token) {
            .ident => |name| try writeLower(w, name),
            .number => |n| try writeNumber(w, n.int_value, n.value),
            .dimension => |d| {
                try writeNumber(w, d.int_value, d.value);
                try writeLower(w, d.unit);
            },
            .percentage => |p| {
                try writeNumber(w, p.int_value, p.unit_value * 100);
                try w.writeByte('%');
            },
            .delim => |c| {
                try w.writeByte(c);
                // <= and >=
                if ((c == '<' or c == '>') and i + 1 < tokens.len and tokens[i + 1] == .delim and tokens[i + 1].delim == '=') {
                    try w.writeByte('=');
                    i += 1;
                }
            },
            .function => |name| {
                const close = matchingClose(tokens, i) orelse return error.Invalid;
                try writeLower(w, name);
                try w.writeByte('(');
                try writeRaw(w, tokens[i + 1 .. close]);
                try w.writeByte(')');
                i = close;
            },
            .parenthesis_block => return error.Invalid,
            else => return error.Invalid,
        }
        i += 1;
    }
}

// A function's arguments, with single spaces.
fn writeRaw(w: *std.Io.Writer, tokens: []const Token) Error!void {
    for (trim(tokens)) |token| {
        switch (token) {
            .white_space => try w.writeByte(' '),
            .ident => |name| try writeLower(w, name),
            .number => |n| try writeNumber(w, n.int_value, n.value),
            .dimension => |d| {
                try writeNumber(w, d.int_value, d.value);
                try writeLower(w, d.unit);
            },
            .percentage => |p| {
                try writeNumber(w, p.int_value, p.unit_value * 100);
                try w.writeByte('%');
            },
            .delim => |c| try w.writeByte(c),
            .comma => try w.writeAll(", "),
            .function => |name| {
                try writeLower(w, name);
                try w.writeByte('(');
            },
            .parenthesis_block => try w.writeByte('('),
            .close_parenthesis => try w.writeByte(')'),
            else => return error.Invalid,
        }
    }
}

fn writeLower(w: *std.Io.Writer, text: []const u8) Error!void {
    for (text) |c| try w.writeByte(std.ascii.toLower(c));
}

fn writeNumber(w: *std.Io.Writer, int_value: ?i32, value: f32) Error!void {
    if (int_value) |int| {
        return w.print("{d}", .{int});
    }
    shorthands.writeNumber(w, value) catch return error.WriteFailed;
}

const testing = std.testing;
test "media_list: serialize as Chrome 155" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "screen", "screen" },
        .{ "SCREEN", "screen" },
        .{ "screen , print", "screen, print" },
        .{ "screen,print", "screen, print" },
        .{ "  print  ", "print" },
        .{ "(min-width:1px)", "(min-width: 1px)" },
        .{ "(MIN-WIDTH :  100PX)", "(min-width: 100px)" },
        .{ "screen AND (max-width:2em) and (orientation:landscape)", "screen and (max-width: 2em) and (orientation: landscape)" },
        .{ "not screen", "not screen" },
        .{ "only screen", "only screen" },
        .{ "", "" },
        .{ " ", "" },
        .{ "bogus", "bogus" },
        .{ "(bogus)", "(bogus)" },
        .{ "screen and", "not all" },
        .{ "(width >= 600px)", "(width >= 600px)" },
        .{ "(400px<width<700px)", "(400px < width < 700px)" },
        .{ "(aspect-ratio: 16/9)", "(aspect-ratio: 16 / 9)" },
        .{ "screen, , print", "screen, not all, print" },
        .{ ",", "not all, not all" },
        .{ "@foo", "not all" },
        .{ "not all and (monochrome)", "not all and (monochrome)" },
        .{ "Screen And (Min-Width:1PX) , Print", "screen and (min-width: 1px), print" },
        .{ "screen /* c */ and (color)", "screen and (color)" },
        .{ "(min-width: 1.50px)", "(min-width: 1.5px)" },
        .{ "(min-width: 0)", "(min-width: 0)" },
        .{ "(min-width: 1e2px)", "(min-width: 100px)" },
    };
    for (cases) |c| {
        const got = try join(a, try parseList(a, c[0]));
        testing.expectEqualStrings(c[1], got) catch |err| {
            std.debug.print("input: {s}\n", .{c[0]});
            return err;
        };
    }
    try testing.expectEqual(null, try parseOne(a, "a, b"));
    try testing.expectEqual(null, try parseOne(a, ""));
    try testing.expectEqualStrings("print", (try parseOne(a, "PRINT")).?);
}
