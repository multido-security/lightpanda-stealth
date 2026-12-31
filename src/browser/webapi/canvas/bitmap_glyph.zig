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

//! Color bitmap glyphs (CBDT emoji) as Chrome's glyph cache makes them on
//! Linux: FreeType decodes the strike's PNG and premultiplies it, then
//! Skia draws that bitmap into the glyph's image through the glyph's
//! matrix, linearly filtered from the nearest mipmap level.

const std = @import("std");

const geom = @import("geom.zig");
const paint = @import("paint.zig");
const png = @import("png.zig");
const truetype = @import("truetype.zig");

const Allocator = std.mem.Allocator;
const Transform = geom.Transform;

/// A glyph's image, premultiplied RGBA8, with its top-left corner at
/// (left, top) from the glyph's (whole pixel) origin.
pub const Image = struct {
    left: i32,
    top: i32,
    width: u32,
    height: u32,
    pixels: []u8,
};

/// Larger glyph images aren't drawn.
const max_image_pixels = 4096 * 4096;

/// The glyph's image for `matrix`: device pixels per strike pixel (y down,
/// a b / c d), the glyph's origin `sub_x` into a pixel.
pub fn render(allocator: Allocator, scratch: Allocator, bitmap: truetype.Font.ColorBitmap, matrix: [4]f64, sub_x: f64) !?Image {
    var decoded = png.decode(allocator, bitmap.png) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer decoded.deinit(allocator);
    premultiply(decoded.pixels);
    const w: f64 = @floatFromInt(decoded.width);
    const h: f64 = @floatFromInt(decoded.height);
    // The bitmap's box in strike pixels (y down).
    const bx: f64 = @floatFromInt(bitmap.bearing_x);
    const by: f64 = @floatFromInt(-@as(i32, bitmap.bearing_y));
    const a, const b, const c, const d = matrix;
    const det = a * d - b * c;
    if (!(@abs(det) > 1e-12) or !std.math.isFinite(det)) return null;

    // Its device box, rounded out: the glyph's bounds.
    var x0 = std.math.inf(f64);
    var y0 = std.math.inf(f64);
    var x1 = -std.math.inf(f64);
    var y1 = -std.math.inf(f64);
    for ([_][2]f64{ .{ bx, by }, .{ bx + w, by }, .{ bx, by + h }, .{ bx + w, by + h } }) |p| {
        const px = a * p[0] + c * p[1] + sub_x;
        const py = b * p[0] + d * p[1];
        x0 = @min(x0, px);
        y0 = @min(y0, py);
        x1 = @max(x1, px);
        y1 = @max(y1, py);
    }
    if (!(@abs(x0) < 1e6 and @abs(y0) < 1e6 and @abs(x1) < 1e6 and @abs(y1) < 1e6)) return null;
    const left: i32 = @intFromFloat(@floor(x0));
    const top: i32 = @intFromFloat(@floor(y0));
    const right: i32 = @intFromFloat(@ceil(x1));
    const bottom: i32 = @intFromFloat(@ceil(y1));
    const iw: u32 = @intCast(right - left);
    const ih: u32 = @intCast(bottom - top);
    if (iw == 0 or ih == 0 or @as(u64, iw) * ih > max_image_pixels) return null;
    const out = try allocator.alloc(u8, @as(usize, iw) * ih * 4);
    errdefer allocator.free(out);
    @memset(out, 0);

    // Device pixels to the bitmap's: the inverse, in floats, of the matrix
    // that draws it.
    const tx = float(float(a * bx + c * by + sub_x) - @as(f64, @floatFromInt(left)));
    const ty = float(float(b * bx + d * by) - @as(f64, @floatFromInt(top)));
    const inverse: Transform = if (b == 0 and c == 0) blk: {
        const ix = float(1 / a);
        const iy = float(1 / d);
        break :blk .{ .a = ix, .b = 0, .c = 0, .d = iy, .e = float(-tx * ix), .f = float(-ty * iy) };
    } else .{
        .a = float(d / det),
        .b = float(-b / det),
        .c = float(-c / det),
        .d = float(a / det),
        .e = float((c * ty - d * tx) / det),
        .f = float((b * tx - a * ty) / det),
    };
    var src: paint.ImageSource = .{
        .image = .{ .width = decoded.width, .height = decoded.height, .pixels = decoded.pixels },
        .inverse = inverse,
        .tile_x = .clamp,
        .tile_y = .clamp,
        .smooth = true,
        .alpha = 1,
    };
    src = try src.withNearestLevel(scratch);
    for (0..ih) |y| {
        for (0..iw) |x| {
            const at = inverse.apply(.{ .x = @as(f64, @floatFromInt(x)) + 0.5, .y = @as(f64, @floatFromInt(y)) + 0.5 });
            if (at.x < 0 or at.y < 0 or at.x >= w or at.y >= h) continue;
            out[(y * iw + x) * 4 ..][0..4].* = src.sample(0, @intCast(y), x);
        }
    }
    return .{ .left = left, .top = top, .width = iw, .height = ih, .pixels = out };
}

/// FreeType's premultiplication of PNG pixels.
fn premultiply(pixels: []u8) void {
    var i: usize = 0;
    while (i < pixels.len) : (i += 4) {
        const p = pixels[i..][0..4];
        const alpha: u32 = p[3];
        if (alpha == 255) continue;
        if (alpha == 0) {
            p.* = .{ 0, 0, 0, 0 };
            continue;
        }
        for (p[0..3]) |*v| {
            const t = alpha * v.* + 0x80;
            v.* = @intCast((t + (t >> 8)) >> 8);
        }
    }
}

fn float(v: f64) f64 {
    return @as(f32, @floatCast(v));
}

const testing = std.testing;

test "bitmap_glyph: FreeType's premultiplication" {
    var px = [_]u8{ 255, 128, 1, 128, 9, 9, 9, 0, 1, 2, 3, 255 };
    premultiply(&px);
    try testing.expectEqualSlices(u8, &.{ 128, 64, 1, 128, 0, 0, 0, 0, 1, 2, 3, 255 }, &px);
}

test "bitmap_glyph: Noto Color Emoji as Chrome draws it" {
    // Only where the font is installed (Chrome 155 measured against
    // /usr/share/fonts/truetype/noto/NotoColorEmoji.ttf, a 109 ppem strike).
    const lp = @import("lightpanda");
    const path = "/usr/share/fonts/truetype/noto/NotoColorEmoji.ttf";
    const data = std.Io.Dir.cwd().readFileAlloc(lp.io, path, testing.allocator, .limited(64 * 1024 * 1024)) catch return error.SkipZigTest;
    defer testing.allocator.free(data);
    const font = try truetype.Font.init(data, 0);
    if (font.bitmap_ppem != 109) return error.SkipZigTest;

    // The flag's two regional indicators make one glyph.
    const us = [_]u16{ font.glyphIndex(0x1F1FA), font.glyphIndex(0x1F1F8) };
    const flag = font.ligature(&us) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(2, flag.len);

    // At 1px, one pixel: the 2x2 mipmap level, sampled at the pixel's
    // center. Chrome reads back 227,182,40,165 (unpremultiplied).
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const grin = font.colorBitmap(font.glyphIndex(0x1F600), 1) orelse return error.TestUnexpectedResult;
    const k = 1.0 / 109.0;
    const img = (try render(testing.allocator, arena.allocator(), grin, .{ k, 0, 0, k }, 0)) orelse return error.TestUnexpectedResult;
    defer testing.allocator.free(img.pixels);
    try testing.expectEqual(0, img.left);
    try testing.expectEqual(-1, img.top);
    try testing.expectEqual(2, img.width);
    try testing.expectEqual(2, img.height);
    try testing.expectEqualSlices(u8, &.{ 147, 118, 26, 165 }, img.pixels[0..4]);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, img.pixels[4..8]);

    // At its strike's size, the bitmap itself.
    const full = (try render(testing.allocator, arena.allocator(), grin, .{ 1, 0, 0, 1 }, 0)) orelse return error.TestUnexpectedResult;
    defer testing.allocator.free(full.pixels);
    try testing.expectEqual(136, full.width);
    try testing.expectEqual(128, full.height);
}
