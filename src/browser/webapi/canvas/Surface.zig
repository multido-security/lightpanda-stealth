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

//! A canvas bitmap: premultiplied RGBA8 pixels, allocated on first draw.
//! Reads and writes of unpremultiplied data (getImageData, putImageData)
//! convert with Skia's float rounding.

const std = @import("std");

const Allocator = std.mem.Allocator;

const Surface = @This();

width: u32 = 0,
height: u32 = 0,
/// Empty until something is drawn: a blank bitmap reads as transparent.
pixels: []u8 = &.{},
/// getContext('2d', {alpha: false}): the bitmap is always opaque.
opaque_: bool = false,

/// Largest bitmap Chrome backs a canvas with.
pub const max_area = 16384 * 16384;

/// Largest bitmap we allocate pixels for (128 MB); a bigger canvas reads
/// and serializes as transparent.
const max_allocated_area = 32 * 1024 * 1024;

pub fn hasBitmap(width: u32, height: u32) bool {
    return width > 0 and height > 0 and @as(u64, width) * height <= max_area;
}

pub fn deinit(self: *Surface, allocator: Allocator) void {
    self.release(allocator);
}

fn release(self: *Surface, allocator: Allocator) void {
    if (self.pixels.len > 0) {
        allocator.free(self.pixels);
        self.pixels = &.{};
    }
}

/// New dimensions, and a cleared bitmap.
pub fn resize(self: *Surface, allocator: Allocator, width: u32, height: u32) void {
    self.release(allocator);
    self.width = width;
    self.height = height;
}

pub fn clear(self: *Surface) void {
    if (self.pixels.len == 0) return;
    if (self.opaque_) {
        self.fillOpaqueBlack();
    } else {
        @memset(self.pixels, 0);
    }
}

fn fillOpaqueBlack(self: *Surface) void {
    var i: usize = 0;
    while (i < self.pixels.len) : (i += 4) {
        self.pixels[i..][0..4].* = .{ 0, 0, 0, 255 };
    }
}

/// The pixels, allocating them if needed; null for a canvas with no
/// bitmap (zero or huge size) or when memory runs out.
pub fn ensure(self: *Surface, allocator: Allocator) ?[]u8 {
    if (self.pixels.len > 0) return self.pixels;
    if (!hasBitmap(self.width, self.height)) return null;
    if (@as(u64, self.width) * self.height > max_allocated_area) return null;
    const len = @as(usize, self.width) * self.height * 4;
    self.pixels = allocator.alloc(u8, len) catch return null;
    if (self.opaque_) self.fillOpaqueBlack() else @memset(self.pixels, 0);
    return self.pixels;
}

pub fn row(self: *const Surface, y: usize) []u8 {
    const stride = @as(usize, self.width) * 4;
    return self.pixels[y * stride ..][0..stride];
}

/// Copies the rectangle out unpremultiplied into `out` (w * h * 4 bytes);
/// pixels outside the bitmap are transparent black.
pub fn read(self: *const Surface, sx: i64, sy: i64, w: u32, h: u32, out: []u8) void {
    @memset(out, 0);
    // Chrome reads a bitmap nothing was drawn on as transparent, even an
    // opaque one.
    if (self.pixels.len == 0) return;
    for (0..h) |j| {
        const y = sy + @as(i64, @intCast(j));
        if (y < 0 or y >= self.height) continue;
        for (0..w) |i| {
            const x = sx + @as(i64, @intCast(i));
            if (x < 0 or x >= self.width) continue;
            const o = out[(j * w + i) * 4 ..][0..4];
            const p = self.pixels[(@as(usize, @intCast(y)) * self.width + @as(usize, @intCast(x))) * 4 ..][0..4];
            o.* = unpremul(p.*);
        }
    }
}

/// Writes unpremultiplied pixels from `src` (src_w wide) at (dx, dy),
/// only the part inside the bitmap. Compositing doesn't apply.
pub fn write(self: *Surface, allocator: Allocator, src: []const u8, src_w: u32, sx: u32, sy: u32, w: u32, h: u32, dx: i64, dy: i64) void {
    const pixels = self.ensure(allocator) orelse return;
    for (0..h) |j| {
        const y = dy + @as(i64, @intCast(j));
        if (y < 0 or y >= self.height) continue;
        for (0..w) |i| {
            const x = dx + @as(i64, @intCast(i));
            if (x < 0 or x >= self.width) continue;
            const s = src[((sy + j) * src_w + sx + i) * 4 ..][0..4];
            const d = pixels[(@as(usize, @intCast(y)) * self.width + @as(usize, @intCast(x))) * 4 ..][0..4];
            d.* = premul(s.*);
            if (self.opaque_) d[3] = 255;
        }
    }
}

fn rint(x: f32) f32 {
    if (@abs(x - @trunc(x)) == 0.5) return 2 * @round(x / 2);
    return @round(x);
}

const inv255: f32 = 1.0 / 255.0;

fn store(v: f32) u8 {
    return @intFromFloat(rint(std.math.clamp(v, 0, 1) * 255));
}

pub fn unpremul(p: [4]u8) [4]u8 {
    const a = p[3];
    if (a == 255) return p;
    if (a == 0) return .{ 0, 0, 0, 0 };
    // As Skia's pipeline: scale by a float 1/255, then by 1/alpha.
    const af: f32 = @as(f32, @floatFromInt(a)) * inv255;
    const s: f32 = 1 / af;
    return .{
        store(@as(f32, @floatFromInt(p[0])) * inv255 * s),
        store(@as(f32, @floatFromInt(p[1])) * inv255 * s),
        store(@as(f32, @floatFromInt(p[2])) * inv255 * s),
        a,
    };
}

pub fn premul(p: [4]u8) [4]u8 {
    const a = p[3];
    if (a == 255) return p;
    if (a == 0) return .{ 0, 0, 0, 0 };
    const af: f32 = @as(f32, @floatFromInt(a)) * inv255;
    return .{
        store(@as(f32, @floatFromInt(p[0])) * inv255 * af),
        store(@as(f32, @floatFromInt(p[1])) * inv255 * af),
        store(@as(f32, @floatFromInt(p[2])) * inv255 * af),
        a,
    };
}

const testing = std.testing;
test "canvas.Surface: premul round trip" {
    // Matches Chrome's putImageData/getImageData round trip.
    try testing.expectEqual([4]u8{ 255, 0, 0, 1 }, unpremul(premul(.{ 200, 100, 33, 1 })));
    try testing.expectEqual([4]u8{ 255, 128, 0, 2 }, unpremul(premul(.{ 200, 100, 33, 2 })));
    try testing.expectEqual([4]u8{ 199, 102, 31, 50 }, unpremul(premul(.{ 200, 100, 33, 50 })));
    try testing.expectEqual([4]u8{ 201, 100, 32, 127 }, unpremul(premul(.{ 200, 100, 33, 127 })));
    try testing.expectEqual([4]u8{ 199, 100, 34, 128 }, unpremul(premul(.{ 200, 100, 33, 128 })));
}
