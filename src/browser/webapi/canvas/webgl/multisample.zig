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

//! Multisampled images: an Image with one layer per sample. An antialiased
//! context's drawing buffer has 4 samples a pixel.

const std = @import("std");
const gl = @import("gl.zig");
const limits = @import("limits.zig");
const Image = @import("Image.zig");

pub const max_samples = 16;
/// An antialiased drawing buffer's.
pub const default_samples = 4;

/// Where the samples are in a pixel, in 16ths: Direct3D's standard patterns,
/// which Intel's GPUs use too.
pub fn positions(samples: u32) []const [2]u8 {
    return switch (samples) {
        2 => &.{ .{ 12, 12 }, .{ 4, 4 } },
        4 => &.{ .{ 6, 2 }, .{ 14, 6 }, .{ 2, 10 }, .{ 10, 14 } },
        8 => &.{ .{ 9, 5 }, .{ 7, 11 }, .{ 13, 9 }, .{ 5, 3 }, .{ 3, 13 }, .{ 1, 7 }, .{ 11, 15 }, .{ 15, 1 } },
        16 => &.{ .{ 9, 9 }, .{ 7, 5 }, .{ 5, 10 }, .{ 12, 7 }, .{ 3, 6 }, .{ 10, 13 }, .{ 13, 11 }, .{ 11, 3 }, .{ 6, 14 }, .{ 8, 1 }, .{ 4, 2 }, .{ 2, 12 }, .{ 0, 8 }, .{ 15, 4 }, .{ 14, 15 }, .{ 1, 0 } },
        else => &.{.{ 8, 8 }},
    };
}

/// The sample count a request for `samples` gets, null if there's none.
pub fn granted(samples: u32) ?u32 {
    if (samples == 0) return 0;
    var best: ?u32 = null;
    for (limits.current.samples) |n_| {
        const n: u32 = @intCast(n_);
        if (n >= samples and (best == null or n < best.?)) best = n;
    }
    return best;
}

/// The color of pixel `i` (of the first layer), its samples averaged.
/// Integer formats and depth take the first sample.
pub fn resolve(src: *const Image, i: usize, dst: *Image, to: usize) void {
    const plane = @as(usize, src.width) * src.height;
    const n = src.depth;
    if (src.format.kind == .unorm8 and dst.format.kind == .unorm8 and !src.format.srgb and src.format.bits[0] == 8) {
        for (0..4) |c| {
            var sum: u32 = 0;
            for (0..n) |k| sum += src.data[(i + k * plane) * 4 + c];
            // To nearest, ties down (as Chrome's bytes show).
            dst.data[to * 4 + c] = @intCast((sum + n / 2 - 1) / n);
        }
        return;
    }
    if (src.format.kind == .depth or src.format.isInteger()) return dst.storeColorRaw(to, src.loadColorRaw(i));
    var sum: [4]f32 = @splat(0);
    for (0..n) |k| {
        const c = src.loadColor(i + k * plane);
        for (&sum, c) |*o, v| o.* += v;
    }
    for (&sum) |*o| o.* /= @floatFromInt(n);
    dst.storeColor(to, sum, @splat(true));
}

const testing = std.testing;

test "multisample: granted" {
    try testing.expectEqual(0, granted(0));
    try testing.expectEqual(4, granted(3));
    try testing.expectEqual(null, granted(17));
}

test "multisample: resolve rounds ties down" {
    var src = try Image.init(testing.allocator, Image.find(gl.RGBA8).?, 1, 1, 4);
    defer src.deinit(testing.allocator);
    var dst = try Image.init(testing.allocator, Image.find(gl.RGBA8).?, 1, 1, 1);
    defer dst.deinit(testing.allocator);
    // Sums of 2, 3, 6 and 1020.
    src.data[0..16].* = .{ 2, 3, 3, 255, 0, 0, 3, 255, 0, 0, 0, 255, 0, 0, 0, 255 };
    resolve(&src, 0, &dst, 0);
    try testing.expectEqualSlices(u8, &.{ 0, 1, 1, 255 }, dst.data);
}
