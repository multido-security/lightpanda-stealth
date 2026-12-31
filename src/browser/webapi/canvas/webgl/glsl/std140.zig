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

//! The std140 layout of a uniform block (the only one WebGL has): where a
//! buffer holds each member, and how its bytes become the words shaders read.

const std = @import("std");
const Allocator = std.mem.Allocator;

const types = @import("types.zig");

const Ty = types.Ty;

/// A member as getActiveUniforms reports it. Structs are flattened.
pub const Member = struct {
    name: []const u8,
    type: types.Type,
    // 0: not an array.
    array_len: u32,
    // In bytes, in the buffer.
    offset: u32,
    array_stride: u32,
    matrix_stride: u32,
    row_major: bool,
    // The first word in the block's part of the uniform storage.
    word: u32,
};

/// `len` consecutive words of a buffer (from `byte` on) that are consecutive
/// in the uniform storage too.
pub const Copy = struct { byte: u32, word: u32, len: u32, is_bool: bool };

pub const Layout = struct {
    arena: Allocator,
    members: std.ArrayList(Member) = .empty,
    copies: std.ArrayList(Copy) = .empty,
    // Bytes laid out so far.
    size: u32 = 0,
    words: u32 = 0,

    pub fn add(self: *Layout, name: []const u8, ty: Ty, row_major: bool) Allocator.Error!void {
        switch (ty.kind) {
            .void => {},
            .basic => try self.basic(name, ty, row_major),
            .structure => {
                for (0..@max(ty.len, 1)) |k| {
                    self.pad(16);
                    const prefix = if (ty.len > 0) try std.fmt.allocPrint(self.arena, "{s}[{d}]", .{ name, k }) else name;
                    for (ty.st.?.fields) |f| {
                        try self.add(try std.fmt.allocPrint(self.arena, "{s}.{s}", .{ prefix, f.name }), f.ty, row_major);
                    }
                    self.pad(16);
                }
            },
        }
    }

    fn pad(self: *Layout, to: u32) void {
        self.size = std.mem.alignForward(u32, self.size, to);
    }

    fn basic(self: *Layout, name: []const u8, ty: Ty, row_major: bool) Allocator.Error!void {
        const t = ty.basic;
        const cols = t.columns();
        const rows = t.rows();
        const is_matrix = cols > 1;
        const spaced = is_matrix or ty.len > 0;
        self.pad(if (spaced or rows > 2) 16 else rows * 4);
        // A matrix is an array of its columns (or rows).
        const vectors: u32 = if (!is_matrix) 1 else if (row_major) rows else cols;
        try self.members.append(self.arena, .{
            .name = name,
            .type = t,
            .array_len = ty.len,
            .offset = self.size,
            .array_stride = if (ty.len > 0) vectors * 16 else 0,
            .matrix_stride = if (is_matrix) 16 else 0,
            .row_major = is_matrix and row_major,
            .word = self.words,
        });
        const is_bool = t.base() == .bool;
        for (0..@max(ty.len, 1)) |e| {
            const start = self.size + @as(u32, @intCast(e)) * vectors * 16;
            for (0..cols) |c_| {
                const c: u32 = @intCast(c_);
                if (is_matrix and row_major) {
                    for (0..rows) |r_| {
                        const r: u32 = @intCast(r_);
                        try self.copies.append(self.arena, .{ .byte = start + r * 16 + c * 4, .word = self.words + r, .len = 1, .is_bool = false });
                    }
                } else {
                    try self.copies.append(self.arena, .{ .byte = start + c * 16, .word = self.words, .len = rows, .is_bool = is_bool });
                }
                self.words += rows;
            }
        }
        self.size += if (spaced) @max(ty.len, 1) * vectors * 16 else rows * 4;
    }
};

/// Reads a block's bytes into its words. The caller checked that `bytes`
/// holds the whole block.
pub fn read(copies: []const Copy, bytes: []const u8, words: []u32) void {
    for (copies) |c| {
        for (0..c.len) |i| {
            const v = std.mem.readInt(u32, bytes[c.byte + i * 4 ..][0..4], .little);
            words[c.word + i] = if (c.is_bool) @intFromBool(v != 0) else v;
        }
    }
}

const testing = std.testing;

test "std140: offsets" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // struct S { vec3 q; float r; mat3 w; }
    const st: types.StructDef = .{ .name = "S", .words = 13, .fields = &.{
        .{ .name = "q", .ty = .of(.vec3), .offset = 0, .prec = .high },
        .{ .name = "r", .ty = .of(.float), .offset = 3, .prec = .high },
        .{ .name = "w", .ty = .of(.mat3), .offset = 4, .prec = .high },
    } };
    var l: Layout = .{ .arena = arena };
    try l.add("x", .of(.float), false);
    try l.add("y", .{ .basic = .vec2, .len = 3 }, false);
    try l.add("m", .of(.mat3), false);
    try l.add("s", .{ .kind = .structure, .st = &st, .len = 2 }, false);
    try l.add("on", .of(.bool), false);
    try l.add("i", .of(.ivec3), false);

    // As Chrome reports them.
    const offsets = [_]u32{ 0, 16, 64, 112, 124, 128, 176, 188, 192, 240, 256 };
    try testing.expectEqual(offsets.len, l.members.items.len);
    for (offsets, l.members.items) |want, m| try testing.expectEqual(want, m.offset);
    try testing.expectEqual(268, l.size);
    try testing.expectEqualStrings("s[1].r", l.members.items[7].name);
}

test "std140: row-major matrices" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var l: Layout = .{ .arena = arena_state.allocator() };
    try l.add("g", .of(.mat2x3), true);
    try testing.expectEqual(48, l.size);
    var bytes: [48]u8 = undefined;
    for (0..12) |i| std.mem.writeInt(u32, bytes[i * 4 ..][0..4], @intCast(i), .little);
    var words: [6]u32 = undefined;
    read(l.copies.items, &bytes, &words);
    try testing.expectEqual([6]u32{ 0, 4, 8, 1, 5, 9 }, words);
}
