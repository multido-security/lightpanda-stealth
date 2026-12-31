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

//! What fills a shape: solid colors, gradients and images, and how they
//! composite onto premultiplied RGBA8 pixels. The arithmetic follows Skia's
//! raster pipeline, which is what Chrome draws 2D canvases with: solid
//! colors in its 8-bit "lowp" pipeline (x/255 as (x + 255) >> 8), gradients
//! and images in its float "highp" pipeline, with gradients dithered by an
//! 8x8 ordered matrix.

const std = @import("std");

const geom = @import("geom.zig");
const gradient = @import("gradient.zig");

const mad = gradient.mad;
const Point = geom.Point;
const Transform = geom.Transform;

pub const Op = enum(u8) {
    @"source-over",
    @"source-in",
    @"source-out",
    @"source-atop",
    @"destination-over",
    @"destination-in",
    @"destination-out",
    @"destination-atop",
    lighter,
    copy,
    xor,
    multiply,
    screen,
    overlay,
    darken,
    lighten,
    @"color-dodge",
    @"color-burn",
    @"hard-light",
    @"soft-light",
    difference,
    exclusion,
    hue,
    saturation,
    color,
    luminosity,

    pub fn parse(name: []const u8) ?Op {
        return std.meta.stringToEnum(Op, name);
    }

    /// Ops whose result where the source is transparent isn't the
    /// destination: drawing clears everything outside the shape.
    pub fn isUnbounded(op: Op) bool {
        return switch (op) {
            .@"source-in", .@"source-out", .@"destination-in", .@"destination-atop" => true,
            else => false,
        };
    }

    /// Whether Skia scales the source by coverage before blending (instead
    /// of blending and then mixing with the destination by coverage).
    fn prescalesCoverage(op: Op) bool {
        return switch (op) {
            .@"source-over", .@"destination-over", .lighter, .@"destination-out", .@"source-atop", .xor => true,
            else => false,
        };
    }

    /// A Porter-Duff op, plus or screen (up to SkBlendMode::kLastCoeffMode).
    fn isCoefficients(op: Op) bool {
        return switch (op) {
            .multiply, .overlay, .darken, .lighten, .@"color-dodge", .@"color-burn", .@"hard-light", .@"soft-light", .difference, .exclusion, .hue, .saturation, .color, .luminosity => false,
            else => true,
        };
    }

    /// The ops Skia's 8-bit pipeline implements.
    fn hasLowp(op: Op) bool {
        return switch (op) {
            .@"color-dodge", .@"color-burn", .@"soft-light", .hue, .saturation, .color, .luminosity => false,
            else => true,
        };
    }
};

/// Premultiplied RGBA8 pixels.
pub const Image = struct {
    width: u32,
    height: u32,
    pixels: []const u8,

    fn isSmallest(self: Image) bool {
        return self.width == 1 and self.height == 1;
    }

    /// The next mip level (SkMipmap): halved, rounding down, by averaging
    /// 2 pixels or, along an odd side, 3 weighted 1 2 1.
    fn half(self: Image, allocator: std.mem.Allocator) !Image {
        const w: usize = @max(1, self.width / 2);
        const h: usize = @max(1, self.height / 2);
        const out = try allocator.alloc(u8, w * h * 4);
        const taps = struct {
            fn of(len: u32) []const u32 {
                if (len == 1) return &.{1};
                return if (len % 2 == 0) &.{ 1, 1 } else &.{ 1, 2, 1 };
            }
        }.of;
        const tx = taps(self.width);
        const ty = taps(self.height);
        const shift: u5 = @intCast((tx.len - 1) + (ty.len - 1));
        for (0..h) |y| {
            for (0..w) |x| {
                var acc: [4]u32 = @splat(0);
                for (ty, 0..) |wy, j| {
                    for (tx, 0..) |wx, i| {
                        const t = self.texel(@intCast(2 * x + i), @intCast(2 * y + j));
                        for (0..4) |k| acc[k] += t[k] * wx * wy;
                    }
                }
                for (0..4) |k| out[(y * w + x) * 4 + k] = @intCast(acc[k] >> shift);
            }
        }
        return .{ .width = @intCast(w), .height = @intCast(h), .pixels = out };
    }

    fn texel(self: *const Image, x: i64, y: i64) [4]u32 {
        const i: usize = @intCast((y * @as(i64, self.width) + x) * 4);
        const p = self.pixels[i..][0..4];
        return .{ p[0], p[1], p[2], p[3] };
    }
};

/// How an image is resampled: canvas' imageSmoothingQuality and
/// createImageBitmap's resizeQuality.
pub const Quality = enum { pixelated, low, medium, high };

/// Draws `image` over the whole of `out`, `inverse` taking a pixel of it to
/// the image. What lies outside the image is transparent.
pub fn resize(scratch: std.mem.Allocator, image: Image, inverse: Transform, quality: Quality, out: []u8, w: u32, h: u32) !void {
    const src = try (ImageSource{
        .image = image,
        .inverse = inverse,
        .tile_x = .clamp,
        .tile_y = .clamp,
        .smooth = true,
        .alpha = 1,
    }).withQuality(scratch, quality, .lowp);
    const iw: f64 = @floatFromInt(image.width);
    const ih: f64 = @floatFromInt(image.height);
    for (0..h) |y| {
        for (0..w) |x| {
            const at = inverse.apply(.{ .x = @as(f64, @floatFromInt(x)) + 0.5, .y = @as(f64, @floatFromInt(y)) + 0.5 });
            const inside = at.x >= 0 and at.y >= 0 and at.x < iw and at.y < ih;
            out[(y * w + x) * 4 ..][0..4].* = if (inside) src.sample(0, @intCast(y), x) else @splat(0);
        }
    }
}

pub const Tiling = enum { clamp, repeat, decal };

/// An image drawn through a transform (drawImage, patterns), sampled as
/// Skia's software renderer does, which has a filter for each of its
/// pipelines.
pub const ImageSource = struct {
    image: Image,
    /// Device space to image pixel space.
    inverse: Transform,
    tile_x: Tiling,
    tile_y: Tiling,
    /// Interpolated (with `filter`), or the nearest pixel.
    smooth: bool,
    filter: Filter = .lowp,
    /// Global alpha.
    alpha: f32,
    /// Moved by whole pixels only, and not behind an anti-aliased clip:
    /// Skia copies it as a sprite.
    sprite: bool = false,
    /// The next smaller mip level and its weight.
    smaller: ?struct { image: Image, inverse: Transform, weight: f32 } = null,

    pub const Filter = enum {
        /// SkBitmapProcState: 1/16 pixel steps, 8-bit arithmetic. What
        /// drawImage takes for the ops Skia's legacy blitters do.
        legacy,
        /// The raster pipeline's 8-bit bilinear stage (bilerp_clamp_8888).
        lowp,
        /// Bilinear in floats, between mip levels when there are any.
        highp,
        /// SkCubicResampler::Mitchell, in floats.
        cubic,

        fn isFloat(self: Filter) bool {
            return self == .highp or self == .cubic;
        }
    };

    /// Set up for `quality`. `low` is the filter for the low one.
    pub fn withQuality(self: ImageSource, scratch: std.mem.Allocator, quality: Quality, low: Filter) !ImageSource {
        var out = self;
        out.filter = low;
        const t = self.inverse;
        if (quality == .pixelated or t.isWholeMove() or self.image.pixels.len == 0) {
            out.smooth = false;
            return out;
        }
        if (quality == .low) {
            // The legacy one only scales, and tiles both ways alike.
            const tiles_alike = out.tile_x == out.tile_y and out.tile_x != .decal;
            if (low == .legacy and (t.b != 0 or t.c != 0 or !tiles_alike)) out.filter = out.rasterFilter();
            return out;
        }
        // How many times larger it is drawn, across and down.
        const kx = 1 / std.math.hypot(t.a, t.b);
        const ky = 1 / std.math.hypot(t.c, t.d);
        if (quality == .high and kx > 1 and ky > 1) {
            out.filter = .cubic;
            return out;
        }
        out.filter = .highp;
        // SkMipmap::ComputeLevel
        const level = -@log2(@sqrt(kx * ky)) - 0.5;
        if (!(level > 0) or !std.math.isFinite(level)) return out;

        const base = out.image;
        const inverse = out.inverse;
        for (0..@intFromFloat(@floor(level))) |_| {
            if (out.image.isSmallest()) return out;
            out.image = try out.image.half(scratch);
        }
        out.inverse = levelInverse(inverse, base, out.image);
        const weight: f32 = @floatCast(level - @floor(level));
        if (weight > 0 and !out.image.isSmallest()) {
            const next = try out.image.half(scratch);
            out.smaller = .{ .image = next, .inverse = levelInverse(inverse, base, next), .weight = weight };
        }
        return out;
    }

    /// SkMipmapMode::kNearest: interpolated from one mip level.
    pub fn withNearestLevel(self: ImageSource, scratch: std.mem.Allocator) !ImageSource {
        var out = try self.withQuality(scratch, .medium, .legacy);
        if (out.smaller) |s| {
            if (s.weight >= 0.5) {
                out.image = s.image;
                out.inverse = s.inverse;
            }
            out.smaller = null;
        }
        const t = out.inverse;
        out.filter = if (t.b == 0 and t.c == 0) .legacy else out.rasterFilter();
        return out;
    }

    /// The raster pipeline's bilinear filter: 8-bit only for a clamped image.
    fn rasterFilter(self: *const ImageSource) Filter {
        return if (self.tile_x == .clamp and self.tile_y == .clamp) .lowp else .highp;
    }

    fn levelInverse(t: Transform, base: Image, level: Image) Transform {
        const kx = @as(f64, @floatFromInt(level.width)) / @as(f64, @floatFromInt(base.width));
        const ky = @as(f64, @floatFromInt(level.height)) / @as(f64, @floatFromInt(base.height));
        return .{ .a = t.a * kx, .b = t.b * ky, .c = t.c * kx, .d = t.d * ky, .e = t.e * kx, .f = t.f * ky };
    }

    fn isEmpty(self: *const ImageSource) bool {
        return self.image.width == 0 or self.image.height == 0 or self.image.pixels.len == 0;
    }

    fn texelAt(self: *const ImageSource, x: i64, y: i64) [4]u32 {
        const tx = tile(x, self.tile_x, 0, self.image.width) orelse return @splat(0);
        const ty = tile(y, self.tile_y, 0, self.image.height) orelse return @splat(0);
        return self.image.texel(tx, ty);
    }

    fn alpha8(self: *const ImageSource) u32 {
        return lowpAlpha(self.alpha);
    }

    /// The pixel `i` after (x0, y), where a span starts, in 8 bits, with
    /// the alpha applied.
    pub fn sample(self: *const ImageSource, x0: i32, y: i32, i: usize) [4]u8 {
        var out = self.texels(x0, y, i);
        const a = self.alpha8();
        if (a != 255) {
            for (&out) |*v| v.* = @intCast(if (self.filter == .legacy) (@as(u32, v.*) * (a + 1)) >> 8 else div255(@as(u32, v.*) * a));
        }
        return out;
    }

    /// The same, before the alpha.
    fn texels(self: *const ImageSource, x0: i32, y: i32, i: usize) [4]u8 {
        const px = @as(f64, @floatFromInt(x0)) + 0.5;
        const py = @as(f64, @floatFromInt(y)) + 0.5;
        const along: f64 = @floatFromInt(i);
        if (self.smooth and self.filter.isFloat()) {
            const c = self.sampleFloat(px + along, py);
            return .{ storeUnorm(c[0]), storeUnorm(c[1]), storeUnorm(c[2]), storeUnorm(c[3]) };
        }
        if (self.isEmpty()) return @splat(0);
        const t = &self.inverse;
        const start = t.apply(.{ .x = px, .y = py });
        if (!(@abs(start.x) < 1e9 and @abs(start.y) < 1e9)) return @splat(0);
        var out: [4]u32 = undefined;
        if (self.smooth and self.filter != .legacy) {
            out = self.bilerpLowp(@floatCast(start.x + along * t.a), @floatCast(start.y + along * t.b));
        } else {
            const ax: LegacyAxis = .of(start.x, t.a, t.a, i, self.image.width, self.tile_x, self.smooth);
            const ay: LegacyAxis = .of(start.y, t.b, t.d, i, self.image.height, self.tile_y, self.smooth);
            const c00 = self.texelAt(ax.i0, ay.i0);
            if (self.smooth) {
                const c10 = self.texelAt(ax.i1, ay.i0);
                const c01 = self.texelAt(ax.i0, ay.i1);
                const c11 = self.texelAt(ax.i1, ay.i1);
                for (0..4) |k| {
                    out[k] = (c00[k] * (16 - ax.w) * (16 - ay.w) + c10[k] * ax.w * (16 - ay.w) + c01[k] * (16 - ax.w) * ay.w + c11[k] * ax.w * ay.w) >> 8;
                }
            } else {
                out = c00;
            }
        }
        return .{ @intCast(out[0]), @intCast(out[1]), @intCast(out[2]), @intCast(out[3]) };
    }

    /// Where a pixel samples along one axis, as SkBitmapProcState has it: in
    /// 32.32 steps along the span, then 16.16. A repeated image counts in
    /// tiles.
    const LegacyAxis = struct {
        i0: i64,
        i1: i64,
        /// Of the second, in sixteenths.
        w: u32,

        fn of(start: f64, step: f64, scale_: f64, i: usize, size: u32, tiling: Tiling, smooth: bool) LegacyAxis {
            const repeats = tiling == .repeat;
            const unit: f32 = if (repeats) @floatFromInt(size) else 1;
            const one: i64 = if (repeats) @divTrunc(65536, @as(i64, size)) else 65536;
            // Between two pixels, the nearest is the lower.
            const bias: i64 = if (smooth) one >> 1 else @intFromBool(scale_ > 0);
            const s = fractional(@as(f32, @floatCast(start)) / unit) - (bias << 16);
            const f = (s +% fractional(@as(f32, @floatCast(step)) / unit) *% @as(i64, @intCast(i))) >> 16;
            if (repeats) return .{
                .i0 = ((f & 0xffff) * size) >> 16,
                .i1 = (((f + one) & 0xffff) * size) >> 16,
                .w = @intCast((((f & 0xffff) * size) >> 12) & 15),
            };
            return .{ .i0 = f >> 16, .i1 = (f + one) >> 16, .w = @intCast((f >> 12) & 15) };
        }

        fn fractional(v: f32) i64 {
            return @intFromFloat(std.math.clamp(v * 4294967296.0, -9e18, 9e18));
        }
    };

    /// bilerp_clamp_8888 in SkRasterPipeline's lowp stages, whose arithmetic
    /// it follows step by step (`_mm256_mulhrs_epi16` for the products).
    fn bilerpLowp(self: *const ImageSource, x: f32, y: f32) [4]u32 {
        const qx = @as(i64, @intFromFloat(@floor(65536.0 * x + 0.5))) - 32768;
        const qy = @as(i64, @intFromFloat(@floor(65536.0 * y + 0.5))) - 32768;
        const tx: i32 = @as(i32, @intCast(qx & 0xffff)) - 32768;
        const ty: i32 = @as(i32, @intCast(qy & 0xffff)) - 32768;
        const sx = qx >> 16;
        const sy = qy >> 16;
        const c00 = self.texelAt(sx, sy);
        const c10 = self.texelAt(sx + 1, sy);
        const c01 = self.texelAt(sx, sy + 1);
        const c11 = self.texelAt(sx + 1, sy + 1);
        const ops = struct {
            fn mulhrs(a: i32, b: i32) i32 {
                return (a * b + 0x4000) >> 15;
            }
            fn across(w: i32, l: u32, r_: u32) i32 {
                const width = (@as(i32, @intCast(r_)) - @as(i32, @intCast(l))) << 7;
                const middle: i32 = @intCast((l + r_) << 7);
                return ((mulhrs(w, width) + middle + 1) & 0xffff) >> 1;
            }
            fn down(w: i32, top: i32, bottom: i32) u32 {
                return @intCast(((mulhrs(w, bottom - top) + bottom + top + 0x80) & 0xffff) >> 8);
            }
        };
        var out: [4]u32 = undefined;
        for (0..4) |k| out[k] = ops.down(ty, ops.across(tx, c00[k], c10[k]), ops.across(tx, c01[k], c11[k]));
        return out;
    }

    /// The float filters, before the alpha.
    fn sampleFloat(self: *const ImageSource, px: f64, py: f64) [4]f32 {
        if (self.isEmpty()) return @splat(0);
        const p = self.inverse.apply(.{ .x = px, .y = py });
        if (!(@abs(p.x) < 1e9 and @abs(p.y) < 1e9)) return @splat(0);
        var out: [4]f32 = undefined;
        if (self.filter == .cubic) {
            out = self.weighted(4, p, mitchell);
            out[3] = std.math.clamp(out[3], 0, 1);
            for (0..3) |k| out[k] = std.math.clamp(out[k], 0, out[3]);
        } else {
            out = self.weighted(2, p, linear);
            if (self.smaller) |s| {
                var level = self.*;
                level.image = s.image;
                const c = level.weighted(2, s.inverse.apply(.{ .x = px, .y = py }), linear);
                for (0..4) |k| out[k] = @mulAdd(f32, c[k] - out[k], s.weight, out[k]);
            }
        }
        return out;
    }

    fn weighted(self: *const ImageSource, comptime n: usize, p: Point, weights: fn (f32) [n]f32) [4]f32 {
        // In floats throughout, as Skia: rounding shows in halves.
        const x: f32 = @floatCast(p.x);
        const y: f32 = @floatCast(p.y);
        const fx = x + 0.5;
        const fy = y + 0.5;
        const wx = weights(fx - @floor(fx));
        const wy = weights(fy - @floor(fy));
        const x0 = @as(i64, @intFromFloat(@floor(fx))) - n / 2;
        const y0 = @as(i64, @intFromFloat(@floor(fy))) - n / 2;
        var acc: [4]f32 = @splat(0);
        for (wy, 0..) |ky, j| {
            for (wx, 0..) |kx, i| {
                const t = self.texelAt(x0 + @as(i64, @intCast(i)), y0 + @as(i64, @intCast(j)));
                for (0..4) |k| acc[k] = @mulAdd(f32, kx * ky, @as(f32, @floatFromInt(t[k])) * (1.0 / 255.0), acc[k]);
            }
        }
        return acc;
    }

    fn linear(t: f32) [2]f32 {
        return .{ 1 - t, t };
    }

    fn mitchell(t: f32) [4]f32 {
        const t2 = t * t;
        const t3 = t2 * t;
        return .{
            (1.0 - 9.0 * t + 15.0 * t2 - 7.0 * t3) / 18.0,
            (16.0 - 36.0 * t2 + 21.0 * t3) / 18.0,
            (1.0 + 9.0 * t + 27.0 * t2 - 21.0 * t3) / 18.0,
            (-6.0 * t2 + 7.0 * t3) / 18.0,
        };
    }

    fn tile(i: i64, mode: Tiling, lo: i64, hi: i64) ?i64 {
        return switch (mode) {
            .clamp => std.math.clamp(i, lo, hi - 1),
            .decal => if (i < lo or i >= hi) null else i,
            .repeat => lo + @mod(i - lo, hi - lo),
        };
    }
};

pub const Source = union(enum) {
    solid: Solid,
    gradient: struct {
        shader: *const gradient.Shader,
        alpha: f32,
        /// The first pixel of what is being drawn on, which dithering counts
        /// from: a filter's layer starts outside the canvas.
        origin: *const [2]i32 = &.{ 0, 0 },
    },
    image: ImageSource,
};

/// One color, the global alpha applied.
pub const Solid = struct {
    /// Premultiplied, as the raster pipeline has it.
    color: [4]f32,
    /// As the legacy blitters have it: rounded to bytes, then premultiplied.
    pm: [4]u8,

    pub fn of(rgb: [3]f32, alpha: f32) Solid {
        const b = struct {
            fn b(v: f32) u8 {
                return @intFromFloat(@round(std.math.clamp(v, 0, 1) * 255));
            }
        }.b;
        return .{
            .color = premul(.{ rgb[0], rgb[1], rgb[2], alpha }),
            .pm = premulColor(b(rgb[0]), b(rgb[1]), b(rgb[2]), b(alpha)),
        };
    }

    /// Blend(this, SrcIn) as a color filter: the color, in a pixel's alpha.
    pub fn tint(self: *const Solid, px: *[4]u8) void {
        const a: u32 = px[3];
        for (px, self.lowp()) |*v, c| v.* = @intCast(div255Accurate(c * a));
    }

    pub fn isInGamut(self: *const Solid) bool {
        for (self.color) |c| {
            if (!(c >= 0 and c <= 1)) return false;
        }
        return true;
    }

    /// The uniform_color stage's bytes.
    fn lowp(self: *const Solid) [4]u8 {
        var out: [4]u8 = undefined;
        for (&out, self.color) |*o, c| o.* = @intFromFloat(std.math.clamp(c, 0, 1) * 255 + 0.5);
        return out;
    }
};

fn premul(c: [4]f32) [4]f32 {
    return .{ c[0] * c[3], c[1] * c[3], c[2] * c[3], c[3] };
}

/// How a bitmap's pixels are stored, premultiplied.
pub const Format = enum {
    rgba8,
    rgba16f,

    pub fn bytes(self: Format) usize {
        return switch (self) {
            .rgba8 => 4,
            .rgba16f => 8,
        };
    }

    pub fn load(self: Format, px: []const u8) [4]f32 {
        switch (self) {
            .rgba8 => return .{ unorm(px[0]), unorm(px[1]), unorm(px[2]), unorm(px[3]) },
            .rgba16f => {
                var out: [4]f32 = undefined;
                for (&out, 0..) |*o, k| o.* = @as(f16, @bitCast(std.mem.readInt(u16, px[k * 2 ..][0..2], .little)));
                return out;
            },
        }
    }

    pub fn store(self: Format, px: []u8, c: [4]f32) void {
        for (c, 0..) |v, k| switch (self) {
            .rgba8 => px[k] = storeUnorm(v),
            .rgba16f => std.mem.writeInt(u16, px[k * 2 ..][0..2], @bitCast(@as(f16, @floatCast(v))), .little),
        };
    }

    /// Alpha 1 over a span: an opaque canvas stays so.
    pub fn makeOpaque(self: Format, px: []u8) void {
        var i: usize = 0;
        while (i < px.len) : (i += self.bytes()) switch (self) {
            .rgba8 => px[i + 3] = 255,
            .rgba16f => std.mem.writeInt(u16, px[i + 6 ..][0..2], @bitCast(@as(f16, 1)), .little),
        };
    }
};

/// Composites `src` onto a span of pixels through 8-bit coverage.
pub fn compositeSpan(dst: []u8, format: Format, y: i32, x0: i32, coverage: []const u8, src: *const Source, op: Op, opaque_: bool) void {
    switch (op) {
        inline else => |o| op: {
            if (comptime o.isUnbounded()) {
                // Drawn through a layer (compositeLayerSpan).
                unreachable;
            } else if (format != .rgba8) {
                highpSpan(o, dst, format, y, x0, coverage, src);
            } else switch (src.*) {
                .image => |*img| imageSpan(o, dst, y, x0, coverage, img),
                .solid => |*s| {
                    if (comptime o.hasLowp()) {
                        if (s.isInGamut()) {
                            lowpSpan(o, dst, y, x0, coverage, src, s.lowp());
                            break :op;
                        }
                    }
                    highpSpan(o, dst, format, y, x0, coverage, src);
                },
                .gradient => highpSpan(o, dst, format, y, x0, coverage, src),
            }
        },
    }
    if (opaque_) format.makeOpaque(dst);
}

/// An image's span, through the pipeline Skia picks for it.
fn imageSpan(comptime op: Op, dst: []u8, y: i32, x0: i32, coverage: []const u8, img: *const ImageSource) void {
    if (img.sprite) {
        if (comptime op == .@"source-over") return spriteSpan(dst, y, x0, coverage, img);
    } else if (img.filter == .legacy) {
        if (comptime op == .@"source-over") return legacyImageSpan(dst, y, x0, coverage, img);
        if (comptime !op.isCoefficients()) {
            // Past the legacy blitters' ops.
            var lowp = img.*;
            lowp.filter = img.rasterFilter();
            return imageSpan(op, dst, y, x0, coverage, &lowp);
        }
    }
    const src: Source = .{ .image = img.* };
    if (comptime op.hasLowp()) {
        if (!img.smooth or !img.filter.isFloat()) return lowpSpan(op, dst, y, x0, coverage, &src, null);
    }
    highpSpan(op, dst, .rgba8, y, x0, coverage, &src);
}

/// SkARGB32_Shader_Blitter: S32A_Opaque_BlitRow32 where the coverage is
/// full, S32A_Blend_BlitRow32 where it isn't.
fn legacyImageSpan(dst: []u8, y: i32, x0: i32, coverage: []const u8, img: *const ImageSource) void {
    for (coverage, 0..) |c, i| {
        if (c == 0) continue;
        blitRow32(dst[i * 4 ..][0..4], img.sample(x0, y, i), c);
    }
}

/// Sprite_D32_S32: the same rows, with the alpha as their coverage.
fn spriteSpan(dst: []u8, y: i32, x0: i32, coverage: []const u8, img: *const ImageSource) void {
    const a = img.alpha8();
    for (coverage, 0..) |c, i| {
        if (c == 0) continue;
        const k = if (c == 255) a else mulDiv255Round(c, @intCast(a));
        blitRow32(dst[i * 4 ..][0..4], img.texels(x0, y, i), k);
    }
}

fn blitRow32(d: *[4]u8, s: [4]u8, c: u32) void {
    if (c == 255) {
        const k = 256 - @as(u32, s[3]);
        for (d, s) |*dv, sv| dv.* = @intCast(@min(255, sv + ((@as(u32, dv.*) * k) >> 8)));
    } else {
        const ks = c + 1;
        const prod = 0xffff - @as(u32, s[3]) * ks;
        const kd = (prod + (prod >> 8)) >> 8;
        for (d, s) |*dv, sv| dv.* = @intCast(@min(255, (sv * ks + @as(u32, dv.*) * kd) >> 8));
    }
}

/// Composites a layer (the canvas' format, premultiplied) over a span,
/// every pixel of it, mixed with what was there by the clip. `sprite` for a
/// plain layer, which Skia blits as it does an image.
pub fn compositeLayerSpan(dst: []u8, format: Format, layer: []const u8, layer_format: Format, clip: ?[]const u8, op: Op, sprite: bool, opaque_: bool) void {
    const step = format.bytes();
    const layer_step = layer_format.bytes();
    if (sprite and op == .@"source-over" and format == .rgba8 and layer_format == .rgba8) {
        for (0..dst.len / 4) |i| {
            const m: u8 = if (clip) |cl| cl[i] else 255;
            if (m != 0) blitRow32(dst[i * 4 ..][0..4], layer[i * 4 ..][0..4].*, m);
        }
        if (opaque_) format.makeOpaque(dst);
        return;
    }
    switch (op) {
        inline else => |o| {
            for (0..dst.len / step) |i| {
                const m: u8 = if (clip) |cl| cl[i] else 255;
                if (m == 0) continue;
                const d8 = dst[i * step ..][0..step];
                const s8 = layer[i * layer_step ..][0..layer_step];
                if (comptime o.hasLowp()) {
                    if (format == .rgba8 and layer_format == .rgba8) {
                        lowpPixel(o, d8[0..4], .{ s8[0], s8[1], s8[2], s8[3] }, m);
                        continue;
                    }
                }
                format.store(d8, highpPixel(o, format.load(d8), layer_format.load(s8), m));
            }
        },
    }
    if (opaque_) format.makeOpaque(dst);
}

/// A layer's pixel over another's.
pub fn layerPixel(dst: *[4]u8, src: *const [4]u8) void {
    blitRow32(dst, src.*, 255);
}

pub fn layerPixelFloat(dst: *[4]u8, src: [4]f32) void {
    Format.rgba8.store(dst, highpPixel(.@"source-over", Format.rgba8.load(dst), src, 255));
}

/// Composites a span of floats (premultiplied) as compositeLayerSpan does.
pub fn compositeFloats(dst: []u8, format: Format, layer: []const [4]f32, clip: ?[]const u8, op: Op, opaque_: bool) void {
    const step = format.bytes();
    switch (op) {
        inline else => |o| for (layer, 0..) |s, i| {
            const m: u8 = if (clip) |cl| cl[i] else 255;
            if (m == 0) continue;
            const px = dst[i * step ..][0..step];
            format.store(px, highpPixel(o, format.load(px), s, m));
        },
    }
    if (opaque_) format.makeOpaque(dst);
}

/// clearRect, and a clear under a clip: what `clip` covers of a span goes
/// transparent.
pub fn clearSpan(dst: []u8, format: Format, clip: ?[]const u8, opaque_: bool) void {
    const step = format.bytes();
    if (clip) |cl| {
        for (cl, 0..) |m, i| {
            const px = dst[i * step ..][0..step];
            switch (format) {
                .rgba8 => for (px) |*v| {
                    v.* = @intCast(div255(@as(u32, v.*) * (255 - m)));
                },
                .rgba16f => {
                    var c = format.load(px);
                    for (&c) |*v| v.* = mad(0 - v.*, unorm(m), v.*);
                    format.store(px, c);
                },
            }
        }
    } else @memset(dst, 0);
    if (opaque_) format.makeOpaque(dst);
}

/// The source's alpha at (px, py), pixel (x, y): what a shadow keeps of it.
pub fn sampleAlpha(src: *const Source, px: f64, py: f64, x: i32, y: i32) u8 {
    return switch (src.*) {
        .solid => |*s| s.pm[3],
        // (px, py) is the pixel's center, moved back for a shadow.
        .image => |*img| blk: {
            var moved = img.*;
            const ox = px - 0.5 - @as(f64, @floatFromInt(x));
            const oy = py - 0.5 - @as(f64, @floatFromInt(y));
            const t = &moved.inverse;
            t.* = t.multiply(.translate(ox, oy));
            if (moved.smaller) |*s| s.inverse = s.inverse.multiply(.translate(ox, oy));
            break :blk moved.sample(x, y, 0)[3];
        },
        .gradient => |g| storeUnorm(g.shader.at(@floatCast(px), @floatCast(py))[3] * g.alpha),
    };
}

inline fn unorm(v: u8) f32 {
    return @as(f32, @floatFromInt(v)) * (1.0 / 255.0);
}

inline fn div255(v: u32) u32 {
    return (v + 255) >> 8;
}

/// What the simpler blend stages use instead: rounded to nearest.
inline fn div255Accurate(v: u32) u32 {
    const w = v + 128;
    return (w + (w >> 8)) >> 8;
}

/// from_float in the 8-bit pipeline.
fn lowpAlpha(a: f32) u32 {
    return @intFromFloat(std.math.clamp(a, 0, 1) * 255 + 0.5);
}

fn lowpSpan(comptime op: Op, dst: []u8, y: i32, x0: i32, coverage: []const u8, src: *const Source, solid: ?[4]u8) void {
    const a: u32 = if (solid == null) src.image.alpha8() else 255;
    for (coverage, 0..) |c, i| {
        if (c == 0) continue;
        const s8 = solid orelse blk: {
            // SkBitmapProcState scales by the alpha itself.
            if (src.image.filter == .legacy and !src.image.sprite) break :blk src.image.sample(x0, y, i);
            var t = src.image.texels(x0, y, i);
            if (a != 255) {
                for (&t) |*v| v.* = @intCast(div255(v.* * a));
            }
            break :blk t;
        };
        lowpPixel(op, dst[i * 4 ..][0..4], .{ s8[0], s8[1], s8[2], s8[3] }, c);
    }
}

fn lowpPixel(comptime op: Op, d: *[4]u8, s_: [4]u32, c: u32) void {
    var s = s_;
    const dv: [4]u32 = .{ d[0], d[1], d[2], d[3] };
    if (comptime op.prescalesCoverage()) {
        if (c != 255) {
            for (&s) |*v| v.* = div255(v.* * c);
        }
        const r = lowpBlend(op, s, dv);
        for (0..4) |k| d[k] = @intCast(@min(255, r[k]));
    } else {
        const r = lowpBlend(op, s, dv);
        for (0..4) |k| {
            const rk = @min(255, r[k]);
            d[k] = @intCast(if (c == 255) rk else @min(255, div255(dv[k] * (255 - c) + rk * c)));
        }
    }
}

fn lowpBlend(comptime op: Op, s: [4]u32, d: [4]u32) [4]u32 {
    const sa = s[3];
    const da = d[3];
    var out: [4]u32 = undefined;
    inline for (0..4) |k| {
        const sc = s[k];
        const dc = d[k];
        // Channels and alpha share the formula: for alpha, sc == sa and dc
        // == da. The separable blend modes' alpha is source-over's.
        if (k == 3 and comptime isSeparableBlend(op)) {
            out[k] = sa + div255(da * (255 - sa));
            continue;
        }
        out[k] = switch (op) {
            .copy => sc,
            .@"source-over" => sc + div255Accurate(dc * (255 - sa)),
            .@"destination-over" => dc + div255Accurate(sc * (255 - da)),
            .@"source-in" => div255Accurate(sc * da),
            .@"destination-in" => div255Accurate(dc * sa),
            .@"source-out" => div255Accurate(sc * (255 - da)),
            .@"destination-out" => div255Accurate(dc * (255 - sa)),
            .screen => sc + dc - div255Accurate(sc * dc),
            .@"source-atop" => div255(sc * da + dc * (255 - sa)),
            .@"destination-atop" => div255(dc * sa + sc * (255 - da)),
            .xor => div255(sc * (255 - da) + dc * (255 - sa)),
            .lighter => @min(sc + dc, 255),
            .multiply => div255(sc * (255 - da) + dc * (255 - sa) + sc * dc),
            .darken => sc + dc - div255(@max(sc * da, dc * sa)),
            .lighten => sc + dc - div255(@min(sc * da, dc * sa)),
            .difference => sc + dc - 2 * div255(@min(sc * da, dc * sa)),
            .exclusion => sc + dc - 2 * div255(sc * dc),
            .@"hard-light" => div255(sc * (255 - da) + dc * (255 - sa) +
                (if (2 * sc <= sa) 2 * sc * dc else sa * da -| 2 * (sa -| sc) * (da -| dc))),
            .overlay => div255(sc * (255 - da) + dc * (255 - sa) +
                (if (2 * dc <= da) 2 * sc * dc else sa * da -| 2 * (sa -| sc) * (da -| dc))),
            else => unreachable,
        };
    }
    return out;
}

fn highpSpan(comptime op: Op, dst: []u8, format: Format, y: i32, x0: i32, coverage: []const u8, src: *const Source) void {
    const step = format.bytes();
    for (coverage, 0..) |c8, i| {
        if (c8 == 0) continue;
        const x = x0 + @as(i32, @intCast(i));
        const px = dst[i * step ..][0..step];
        format.store(px, highpPixel(op, format.load(px), shade(src, format, x, y), c8));
    }
}

/// One pixel of a highp span: `src` (premultiplied) under coverage `c8`.
fn highpPixel(comptime op: Op, d: [4]f32, src: [4]f32, c8: u8) [4]f32 {
    var s = src;
    const c = unorm(c8);
    if (comptime op.prescalesCoverage()) {
        if (c8 != 255) {
            for (&s) |*v| v.* *= c;
        }
        return highpBlend(op, s, d);
    }
    var r = highpBlend(op, s, d);
    if (c8 != 255) {
        for (0..4) |k| r[k] = mad(r[k] - d[k], c, d[k]);
    }
    return r;
}

/// A shadow span for a gradient, as Chrome's draw looper paints it: the
/// gradient, then Blend(shadow color, SrcIn) as the color filter, then the
/// dither Blink always asks of a gradient, in Skia's raster pipeline.
/// `color` is the shadow color, premultiplied; the gradient is sampled
/// (`ox`, `oy`) back from each pixel, as the shadow pass moves the draw.
/// The op must be bounded.
pub fn gradientShadowSpan(dst: []u8, format: Format, y: i32, x0: i32, coverage: []const u8, src: *const Source, color: [4]f32, ox: f32, oy: f32, op: Op) void {
    const g = src.gradient;
    const step = format.bytes();
    switch (op) {
        inline else => |o| {
            if (comptime o.isUnbounded()) unreachable;
            const py = @as(f32, @floatFromInt(y)) + 0.5 - oy;
            for (coverage, 0..) |c8, i| {
                if (c8 == 0) continue;
                const x = x0 + @as(i32, @intCast(i));
                const a = g.shader.at(@as(f32, @floatFromInt(x)) + 0.5 - ox, py)[3] * g.alpha;
                const s = dithered(.{ color[0] * a, color[1] * a, color[2] * a, color[3] * a }, format, x, y);
                const px = dst[i * step ..][0..step];
                format.store(px, highpPixel(o, format.load(px), s, c8));
            }
        },
    }
}

/// Rounds the way Skia stores floats to 8 bits (round half to even).
pub fn storeUnorm(v: f32) u8 {
    const x = std.math.clamp(v, 0, 1) * 255;
    return @intFromFloat(rint(x));
}

fn rint(x: f32) f32 {
    const r = @round(x);
    if (@abs(x - @trunc(x)) == 0.5) {
        return 2 * @round(x / 2);
    }
    return r;
}

/// The shader's premultiplied color at a pixel, with the global alpha and
/// (for gradients) the dither applied.
fn shade(src: *const Source, format: Format, x: i32, y: i32) [4]f32 {
    switch (src.*) {
        .solid => |*s| return s.color,
        .gradient => |g| {
            var c = g.shader.at(@as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5);
            if (g.alpha != 1) {
                for (&c) |*v| v.* *= g.alpha;
            }
            return dithered(c, format, x - g.origin[0], y - g.origin[1]);
        },
        .image => |*img| {
            var c = if (img.smooth and img.filter.isFloat())
                img.sampleFloat(@as(f64, @floatFromInt(x)) + 0.5, @as(f64, @floatFromInt(y)) + 0.5)
            else blk: {
                if (format == .rgba8 and img.filter == .legacy and !img.sprite) return Format.rgba8.load(&img.sample(x, y, 0));
                break :blk Format.rgba8.load(&img.texels(x, y, 0));
            };
            if (img.alpha != 1) {
                for (&c) |*v| v.* *= img.alpha;
            }
            return c;
        },
    }
}

/// Skia's 8x8 ordered dither, up to half a step of an 8-bit channel. Float
/// pixels take none.
fn dithered(c: [4]f32, format: Format, dx: i32, dy: i32) [4]f32 {
    if (format != .rgba8) return c;
    const x: u32 = @bitCast(dx);
    const y: u32 = @as(u32, @bitCast(dy)) ^ x;
    const m = (y & 1) << 5 | (x & 1) << 4 | (y & 2) << 2 | (x & 2) << 1 | (y & 4) >> 1 | (x & 4) >> 2;
    const d = @as(f32, @floatFromInt(m)) * (2.0 / 128.0) - 63.0 / 128.0;
    var out = c;
    for (out[0..3]) |*v| v.* = @max(0, @min(mad(d, 1.0 / 255.0, v.*), c[3]));
    return out;
}

/// Skia's blend stages, with the products the compiler fuses fused.
fn highpBlend(comptime op: Op, s: [4]f32, d: [4]f32) [4]f32 {
    const sa = s[3];
    const da = d[3];
    switch (op) {
        .hue, .saturation, .color, .luminosity => return nonSeparable(op, s, d),
        else => {},
    }
    var out: [4]f32 = undefined;
    inline for (0..4) |k| {
        const sc = s[k];
        const dc = d[k];
        if (k == 3 and comptime isSeparableBlend(op)) {
            out[k] = mad(da, 1 - sa, sa);
            continue;
        }
        const both = mad(sc, 1 - da, dc * (1 - sa));
        out[k] = switch (op) {
            .copy => sc,
            .@"source-over" => mad(dc, 1 - sa, sc),
            .@"destination-over" => mad(sc, 1 - da, dc),
            .@"source-in" => sc * da,
            .@"destination-in" => dc * sa,
            .@"source-out" => sc * (1 - da),
            .@"destination-out" => dc * (1 - sa),
            .@"source-atop" => mad(sc, da, dc * (1 - sa)),
            .@"destination-atop" => mad(dc, sa, sc * (1 - da)),
            .xor => both,
            .lighter => @min(sc + dc, 1),
            .multiply => mad(sc, dc, both),
            .screen => mad(-sc, dc, sc + dc),
            .darken => sc + dc - @max(sc * da, dc * sa),
            .lighten => sc + dc - @min(sc * da, dc * sa),
            .difference => sc + dc - 2 * @min(sc * da, dc * sa),
            .exclusion => sc + dc - 2 * (sc * dc),
            .@"hard-light" => both + (if (2 * sc <= sa) 2 * (sc * dc) else mad(sa, da, -2 * ((da - dc) * (sa - sc)))),
            .overlay => both + (if (2 * dc <= da) 2 * (sc * dc) else mad(sa, da, -2 * ((da - dc) * (sa - sc)))),
            .@"color-burn" => colorBurn(sc, dc, sa, da),
            .@"color-dodge" => colorDodge(sc, dc, sa, da),
            .@"soft-light" => softLight(sc, dc, sa, da),
            else => unreachable,
        };
    }
    return out;
}

fn isSeparableBlend(op: Op) bool {
    return switch (op) {
        // Multiply and screen keep their own formula for alpha, as in Skia.
        .overlay, .darken, .lighten, .difference, .exclusion, .@"hard-light", .@"color-burn", .@"color-dodge", .@"soft-light" => true,
        else => false,
    };
}

fn colorBurn(s: f32, d: f32, sa: f32, da: f32) f32 {
    if (d == da) return d + s * (1 - da);
    if (s == 0) return d * (1 - sa);
    return sa * (da - @min(da, (da - d) * sa / s)) + s * (1 - da) + d * (1 - sa);
}

fn colorDodge(s: f32, d: f32, sa: f32, da: f32) f32 {
    if (d == 0) return s * (1 - da);
    if (s == sa) return s + d * (1 - sa);
    return sa * @min(da, (d * sa) / (sa - s)) + s * (1 - da) + d * (1 - sa);
}

fn softLight(s: f32, d: f32, sa: f32, da: f32) f32 {
    const m = if (da > 0) d / da else 0;
    const s2 = 2 * s;
    const m4 = 4 * m;
    const dark_src = d * (sa + (s2 - sa) * (1 - m));
    const dark_dst = (m4 * m4 + m4) * (m - 1) + 7 * m;
    const lite_dst = @sqrt(m) - m;
    const lite_src = d * sa + da * (s2 - sa) * (if (4 * d <= da) dark_dst else lite_dst);
    return s * (1 - da) + d * (1 - sa) + (if (s2 <= sa) dark_src else lite_src);
}

fn lum(r: f32, g: f32, b: f32) f32 {
    return r * 0.30 + g * 0.59 + b * 0.11;
}

fn sat(r: f32, g: f32, b: f32) f32 {
    return @max(r, @max(g, b)) - @min(r, @min(g, b));
}

fn setSat(c: *[3]f32, s: f32) void {
    const mn = @min(c[0], @min(c[1], c[2]));
    const mx = @max(c[0], @max(c[1], c[2]));
    const range = mx - mn;
    for (c) |*v| v.* = if (range == 0) 0 else (v.* - mn) * s / range;
}

fn setLum(c: *[3]f32, l: f32) void {
    const diff = l - lum(c[0], c[1], c[2]);
    for (c) |*v| v.* += diff;
}

fn clipColor(c: *[3]f32, a: f32) void {
    const mn = @min(c[0], @min(c[1], c[2]));
    const mx = @max(c[0], @max(c[1], c[2]));
    const l = lum(c[0], c[1], c[2]);
    for (c) |*v| {
        if (mn < 0 and l - mn != 0) v.* = l + (v.* - l) * l / (l - mn);
        if (mx > a and mx - l != 0) v.* = l + (v.* - l) * (a - l) / (mx - l);
        v.* = @max(v.*, 0);
    }
}

// Skia's hue/saturation/color/luminosity stages, on premultiplied values.
fn nonSeparable(comptime op: Op, s: [4]f32, d: [4]f32) [4]f32 {
    const a = s[3];
    const da = d[3];
    var c: [3]f32 = undefined;
    switch (op) {
        .hue => {
            c = .{ s[0] * da, s[1] * da, s[2] * da };
            setSat(&c, sat(d[0], d[1], d[2]) * a);
            setLum(&c, lum(d[0], d[1], d[2]) * a);
        },
        .saturation => {
            c = .{ d[0] * a, d[1] * a, d[2] * a };
            setSat(&c, sat(s[0], s[1], s[2]) * da);
            setLum(&c, lum(d[0], d[1], d[2]) * a);
        },
        .color => {
            c = .{ s[0] * da, s[1] * da, s[2] * da };
            setLum(&c, lum(d[0], d[1], d[2]) * a);
        },
        .luminosity => {
            c = .{ d[0] * a, d[1] * a, d[2] * a };
            setLum(&c, lum(s[0], s[1], s[2]) * da);
        },
        else => unreachable,
    }
    clipColor(&c, a * da);
    var out: [4]f32 = undefined;
    for (0..3) |k| out[k] = s[k] * (1 - da) + d[k] * (1 - a) + c[k];
    out[3] = a + da - a * da;
    return out;
}

/// Premultiplies an unpremultiplied RGBA8 color by its alpha (already
/// combined with the global alpha), as SkPremultiplyARGBInline does.
/// Skia's legacy ARGB32 blitters (SkBlitter_ARGB32.cpp), which Chrome's
/// software canvas draws a solid color with under source-over: each kind
/// of blit with its own 8-bit arithmetic, on pixels packed 0xAARRGGBB.
pub const Legacy = struct {
    /// The premultiplied color, packed.
    pm: u32,
    kind: Kind,

    const Kind = enum { black, opaque_color, translucent };
    const mask_rb: u32 = 0x00FF00FF;

    /// The blitter for a premultiplied solid color (RGBA).
    pub fn init(solid: [4]u8) Legacy {
        const pm = pack(solid);
        const kind: Kind = if (pm == 0xFF000000) .black else if (solid[3] == 255) .opaque_color else .translucent;
        return .{ .pm = pm, .kind = kind };
    }

    fn pack(px: [4]u8) u32 {
        return @as(u32, px[3]) << 24 | @as(u32, px[0]) << 16 | @as(u32, px[1]) << 8 | px[2];
    }

    fn load(px: *const [4]u8) u32 {
        return pack(px.*);
    }

    fn store(px: *[4]u8, c: u32) void {
        px.* = .{ @truncate(c >> 16), @truncate(c >> 8), @truncate(c), @truncate(c >> 24) };
    }

    fn alphaOf(c: u32) u32 {
        return c >> 24;
    }

    /// SkAlphaMulQ: each channel times scale (0..256), shifted down 8.
    fn alphaMulQ(c: u32, s256: u32) u32 {
        const rb = ((c & mask_rb) *% s256) >> 8;
        const ag = ((c >> 8) & mask_rb) *% s256;
        return (rb & mask_rb) | (ag & ~mask_rb);
    }

    /// SkBlitRow::Color32 on one pixel: the color over it.
    fn color32(d: u32, color: u32) u32 {
        const ca = alphaOf(color);
        if (ca == 0) return d;
        if (ca == 255) return color;
        const inv = 256 - ca;
        var out: u32 = 0;
        inline for (.{ 0, 8, 16, 24 }) |shift| {
            const sv = (d >> shift) & 0xFF;
            const cv = (color >> shift) & 0xFF;
            out |= ((((sv * inv) >> 8) + cv) & 0xFF) << shift;
        }
        return out;
    }

    /// SkFastFourByteInterp.
    fn fastInterp(src: u32, dst: u32, weight: u32) u32 {
        const w256 = weight + (weight >> 7);
        var out: u32 = 0;
        inline for (.{ 0, 8, 16, 24 }) |shift| {
            const sv = (src >> shift) & 0xFF;
            const dv = (dst >> shift) & 0xFF;
            out |= (((sv * w256 + (256 - w256) * dv) >> 8) & 0xFF) << shift;
        }
        return out;
    }

    /// SkBlendARGB32.
    fn blendArgb32(src: u32, dst: u32, aa: u32) u32 {
        const src_scale = aa + 1;
        const prod = 0xFFFF - alphaOf(src) * src_scale;
        const dst_scale = (prod + (prod >> 8)) >> 8;
        const src_rb = (src & mask_rb) *% src_scale;
        const src_ag = ((src >> 8) & mask_rb) *% src_scale;
        const dst_rb = (dst & mask_rb) *% dst_scale;
        const dst_ag = ((dst >> 8) & mask_rb) *% dst_scale;
        return (((src_rb +% dst_rb) >> 8) & mask_rb) | ((src_ag +% dst_ag) & ~mask_rb);
    }

    /// Sk4px::approxMulDiv255: (x*y + x) / 256.
    fn approx(x: u32, y: u32) u32 {
        return (x * y + x) >> 8;
    }

    fn pixel(row: []u8, i: usize) *[4]u8 {
        return row[i * 4 ..][0..4];
    }

    /// blitH and blitRect: the color over every pixel.
    pub fn full(self: Legacy, row: []u8) void {
        if (alphaOf(self.pm) == 0) return;
        var i: usize = 0;
        while (i * 4 < row.len) : (i += 1) {
            const p = pixel(row, i);
            store(p, color32(load(p), self.pm));
        }
    }

    /// A run of blitAntiH.
    pub fn antiRun(self: Legacy, row: []u8, aa: u8) void {
        if (aa == 0) return;
        switch (self.kind) {
            .black => {
                const a: u32 = aa;
                var i: usize = 0;
                while (i * 4 < row.len) : (i += 1) {
                    const p = pixel(row, i);
                    store(p, if (a == 255) 0xFF000000 else (a << 24) +% alphaMulQ(load(p), 256 - a));
                }
            },
            .opaque_color, .translucent => {
                if (alphaOf(self.pm) == 0) return;
                const sc = if (self.kind == .opaque_color and aa == 255) self.pm else alphaMulQ(self.pm, @as(u32, aa) + 1);
                var i: usize = 0;
                while (i * 4 < row.len) : (i += 1) {
                    const p = pixel(row, i);
                    store(p, color32(load(p), sc));
                }
            },
        }
    }

    /// blitV on one pixel.
    pub fn column(self: Legacy, px: *[4]u8, alpha: u8) void {
        if (alpha == 0 or alphaOf(self.pm) == 0) return;
        const color = if (alpha != 255) alphaMulQ(self.pm, @as(u32, alpha) + 1) else self.pm;
        const dst_scale = 256 - alphaOf(color);
        store(px, color +% alphaMulQ(load(px), dst_scale));
    }

    /// One pixel of blitAntiH2.
    pub fn anti2(self: Legacy, px: *[4]u8, a: u8) void {
        const d = load(px);
        const av: u32 = a;
        store(px, switch (self.kind) {
            .black => (av << 24) +% alphaMulQ(d, 256 - av),
            .opaque_color => fastInterp(self.pm, d, av),
            .translucent => blendArgb32(self.pm, d, av),
        });
    }

    /// A row of blitMask with an A8 mask (SkOpts::blit_mask_d32_a8).
    pub fn maskRow(self: Legacy, row: []u8, alphas: []const u8) void {
        if (self.kind == .translucent and alphaOf(self.pm) == 0) return;
        for (alphas, 0..) |aa_, i| {
            const p = pixel(row, i);
            const d = load(p);
            const aa: u32 = aa_;
            var out: u32 = 0;
            switch (self.kind) {
                .black => {
                    inline for (.{ 0, 8, 16, 24 }) |shift| {
                        const dv = (d >> shift) & 0xFF;
                        const keep = approx(dv, 255 - aa);
                        out |= ((if (shift == 24) aa + keep else keep) & 0xFF) << shift;
                    }
                },
                .opaque_color => {
                    inline for (.{ 0, 8, 16, 24 }) |shift| {
                        const sv = (self.pm >> shift) & 0xFF;
                        const dv = (d >> shift) & 0xFF;
                        out |= ((approx(sv, aa) + approx(dv, 255 - aa)) & 0xFF) << shift;
                    }
                },
                .translucent => {
                    const left_a = approx(alphaOf(self.pm), aa);
                    inline for (.{ 0, 8, 16, 24 }) |shift| {
                        const sv = (self.pm >> shift) & 0xFF;
                        const dv = (d >> shift) & 0xFF;
                        out |= ((approx(sv, aa) + approx(dv, 255 - left_a)) & 0xFF) << shift;
                    }
                },
            }
            store(p, out);
        }
    }
};

pub fn premulColor(r: u8, g: u8, b: u8, a: u8) [4]u8 {
    return .{ mulDiv255Round(r, a), mulDiv255Round(g, a), mulDiv255Round(b, a), a };
}

pub fn mulDiv255Round(a: u8, b: u8) u8 {
    const prod: u32 = @as(u32, a) * b + 128;
    return @intCast((prod + (prod >> 8)) >> 8);
}

const testing = std.testing;
test "canvas.paint: legacy blitter arithmetic" {
    // #f2f at coverage 78 over nothing: Chrome stores green 10.
    const l = Legacy.init(premulColor(255, 34, 255, 255));
    var px: [4]u8 = .{ 0, 0, 0, 0 };
    l.antiRun(&px, 78);
    try testing.expectEqual([4]u8{ 78, 10, 78, 78 }, px);
    // Black over nothing keeps only the alpha.
    const b = Legacy.init(.{ 0, 0, 0, 255 });
    px = .{ 0, 0, 0, 0 };
    b.anti2(&px, 100);
    try testing.expectEqual([4]u8{ 0, 0, 0, 100 }, px);
}

test "canvas.paint: lowp source-over" {
    var px: [4]u8 = .{ 0, 0, 0, 0 };
    const blue: Source = .{ .solid = .of(.{ 0, 0, 1 }, 128.0 / 255.0) };
    compositeSpan(&px, .rgba8, 0, 0, &.{255}, &blue, .@"source-over", false);
    const red: Source = .{ .solid = .of(.{ 1, 0, 0 }, 128.0 / 255.0) };
    compositeSpan(&px, .rgba8, 0, 0, &.{255}, &red, .@"source-over", false);
    try testing.expectEqual([4]u8{ 128, 0, 64, 192 }, px);
}

test "canvas.paint: dither" {
    const half: [4]f32 = .{ 0.5, 0.5, 0.5, 1 };
    try testing.expectApproxEqAbs(0.5 - 63.0 / 128.0 / 255.0, dithered(half, .rgba8, 0, 0)[0], 1e-6);
    try testing.expectApproxEqAbs(0.5 + 33.0 / 128.0 / 255.0, dithered(half, .rgba8, 1, 0)[0], 1e-6);
    try testing.expectEqual(half, dithered(half, .rgba16f, 0, 0));
}
