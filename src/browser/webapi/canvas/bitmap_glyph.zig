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

const png = @import("png.zig");
const truetype = @import("truetype.zig");

const Allocator = std.mem.Allocator;

/// A glyph's image, premultiplied RGBA8, with its top-left corner at
/// (left, top) from the glyph's (whole pixel) origin.
pub const Image = struct {
    left: i32,
    top: i32,
    width: u32,
    height: u32,
    pixels: []u8,
};

/// A premultiplied image level.
const Level = struct {
    width: u32,
    height: u32,
    pixels: []u8,

    fn at(self: *const Level, x: i64, y: i64) [4]u32 {
        const cx: usize = @intCast(std.math.clamp(x, 0, @as(i64, self.width) - 1));
        const cy: usize = @intCast(std.math.clamp(y, 0, @as(i64, self.height) - 1));
        const p = self.pixels[(cy * self.width + cx) * 4 ..][0..4];
        return .{ p[0], p[1], p[2], p[3] };
    }
};

/// Larger glyph images aren't drawn.
const max_image_pixels = 4096 * 4096;

/// The glyph's image for `matrix`: device pixels per strike pixel (y down,
/// a b / c d), with the glyph origin's fraction of a pixel `sub_x` added.
pub fn render(allocator: Allocator, bitmap: truetype.Font.ColorBitmap, matrix: [4]f64, sub_x: f64) !?Image {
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

    // Skia's level: for the inverse matrix's smaller scale, sharpened by
    // half a level, the nearest one (none when not shrinking).
    const ia = d / det;
    const ib = -b / det;
    const ic = -c / det;
    const id = a / det;
    const shrink = @min(1 / @sqrt(ia * ia + ib * ib), 1 / @sqrt(ic * ic + id * id));
    var level_index: usize = 0;
    if (shrink < 1 and shrink > 0) {
        const l: f32 = @max(-@log2(@as(f32, @floatCast(shrink))) - 0.5, 0);
        if (l > 0) level_index = @intFromFloat(@floor(l + 0.5));
    }
    var level: Level = .{ .width = decoded.width, .height = decoded.height, .pixels = decoded.pixels };
    var owned: ?[]u8 = null;
    defer if (owned) |o| allocator.free(o);
    var n: usize = 0;
    while (n < level_index and (level.width > 1 or level.height > 1)) : (n += 1) {
        const next = try downsample(allocator, &level);
        if (owned) |o| allocator.free(o);
        owned = next.pixels;
        level = next;
    }

    // The bitmap drawn without antialiasing: an axis-aligned box rounded to
    // whole pixels, otherwise the pixels whose centers it covers.
    const axis_aligned = b == 0 and c == 0;
    const fl: f64 = @floatFromInt(left);
    const ft: f64 = @floatFromInt(top);
    const rx0 = @floor(x0 - fl + 0.5);
    const ry0 = @floor(y0 - ft + 0.5);
    const rx1 = @floor(x1 - fl + 0.5);
    const ry1 = @floor(y1 - ft + 0.5);
    const lw: f64 = @floatFromInt(level.width);
    const lh: f64 = @floatFromInt(level.height);
    for (0..ih) |j| {
        const fj: f64 = @floatFromInt(j);
        if (axis_aligned and (fj < ry0 or fj >= ry1)) continue;
        for (0..iw) |i| {
            const fi: f64 = @floatFromInt(i);
            if (axis_aligned and (fi < rx0 or fi >= rx1)) continue;
            // The pixel's center in strike pixels, then in the bitmap.
            const dx = fi + 0.5 + fl - sub_x;
            const dy = fj + 0.5 + ft;
            const u = ia * dx + ic * dy - bx;
            const v = ib * dx + id * dy - by;
            if (!axis_aligned and !(u >= 0 and u < w and v >= 0 and v < h)) continue;
            const p = bilinear(&level, u * lw / w, v * lh / h);
            @memcpy(out[(j * iw + i) * 4 ..][0..4], &p);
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

/// Skia's mipmap step: a 2x2 box, or 1-2-1 across an odd size (3 taps),
/// each truncated.
fn downsample(allocator: Allocator, src: *const Level) !Level {
    const w = @max(1, src.width / 2);
    const h = @max(1, src.height / 2);
    const out = try allocator.alloc(u8, @as(usize, w) * h * 4);
    const xs = taps(src.width);
    const ys = taps(src.height);
    var shift: u5 = 0;
    var total: u32 = xs.sum * ys.sum;
    while (total > 1) : (total >>= 1) shift += 1;
    for (0..h) |y| {
        for (0..w) |x| {
            var acc: [4]u32 = .{ 0, 0, 0, 0 };
            for (ys.weights[0..ys.len], 0..) |wy, ty| {
                for (xs.weights[0..xs.len], 0..) |wx, tx| {
                    const p = src.at(@intCast(2 * x + tx), @intCast(2 * y + ty));
                    for (0..4) |k| acc[k] += p[k] * wx * wy;
                }
            }
            const o = out[(y * w + x) * 4 ..][0..4];
            for (0..4) |k| o[k] = @intCast(acc[k] >> shift);
        }
    }
    return .{ .width = w, .height = h, .pixels = out };
}

const Taps = struct { weights: [3]u32, len: usize, sum: u32 };

fn taps(size: u32) Taps {
    if (size == 1) return .{ .weights = .{ 1, 0, 0 }, .len = 1, .sum = 1 };
    if (size & 1 == 1) return .{ .weights = .{ 1, 2, 1 }, .len = 3, .sum = 4 };
    return .{ .weights = .{ 1, 1, 0 }, .len = 2, .sum = 2 };
}

/// Skia's 8-bit bilinear sample at (x, y), clamped to the edges.
fn bilinear(level: *const Level, x: f64, y: f64) [4]u8 {
    const sx = x - 0.5;
    const sy = y - 0.5;
    const fx = @floor(sx);
    const fy = @floor(sy);
    const wx: u32 = @intFromFloat(@round((sx - fx) * 256));
    const wy: u32 = @intFromFloat(@round((sy - fy) * 256));
    const ix: i64 = @intFromFloat(fx);
    const iy: i64 = @intFromFloat(fy);
    const p00 = level.at(ix, iy);
    const p10 = level.at(ix + 1, iy);
    const p01 = level.at(ix, iy + 1);
    const p11 = level.at(ix + 1, iy + 1);
    var out: [4]u8 = undefined;
    for (0..4) |k| {
        const top = p00[k] * (256 - wx) + p10[k] * wx;
        const bottom = p01[k] * (256 - wx) + p11[k] * wx;
        out[k] = @intCast((top * (256 - wy) + bottom * wy) >> 16);
    }
    return out;
}

const testing = std.testing;

test "bitmap_glyph: Skia's mipmap step" {
    // 3x2: 1-2-1 across, a box down.
    var px = [_]u8{
        0,  0, 0, 0, 40, 40, 40, 40, 80,  80,  80,  80,
        16, 0, 0, 4, 56, 0,  0,  56, 255, 255, 255, 255,
    };
    const src: Level = .{ .width = 3, .height = 2, .pixels = &px };
    const out = try downsample(testing.allocator, &src);
    defer testing.allocator.free(out.pixels);
    try testing.expectEqual(1, out.width);
    try testing.expectEqual(1, out.height);
    // Red: (0 + 80 + 80 + 16 + 112 + 255) / 8, truncated.
    try testing.expectEqualSlices(u8, &.{ 67, 51, 51, 66 }, out.pixels);
}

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
    // center. Chrome reads back 227,182,40,165 (unpremultiplied); this
    // gives 227,182,40,164, its filtering being a unit or two off.
    const grin = font.colorBitmap(font.glyphIndex(0x1F600), 1) orelse return error.TestUnexpectedResult;
    const k = 1.0 / 109.0;
    const img = (try render(testing.allocator, grin, .{ k, 0, 0, k }, 0)) orelse return error.TestUnexpectedResult;
    defer testing.allocator.free(img.pixels);
    try testing.expectEqual(0, img.left);
    try testing.expectEqual(-1, img.top);
    try testing.expectEqual(2, img.width);
    try testing.expectEqual(2, img.height);
    try testing.expectEqualSlices(u8, &.{ 146, 117, 26, 164 }, img.pixels[0..4]);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, img.pixels[4..8]);

    // At its strike's size, the bitmap itself.
    const full = (try render(testing.allocator, grin, .{ 1, 0, 0, 1 }, 0)) orelse return error.TestUnexpectedResult;
    defer testing.allocator.free(full.pixels);
    try testing.expectEqual(136, full.width);
    try testing.expectEqual(128, full.height);
}
