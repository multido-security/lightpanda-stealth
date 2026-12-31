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

//! Skia's blur of an 8-bit coverage mask (SkMaskBlurFilter), which Chrome's
//! software canvas uses for shadows: no blur when 3σ <= 1, Lindeberg's
//! discrete Gaussian for σ < 2, and three box blurs (the SVG spec's) above.
//! Each pass rounds to 8 bits: the Gaussian's vertical one first, the boxes'
//! horizontal one first, as Skia orders them.

const std = @import("std");

const Allocator = std.mem.Allocator;

/// Skia's largest sigma: past it, the boxes would overflow their sums.
const max_sigma = 532.0;

pub const Plan = union(enum) {
    none,
    /// The discrete Gaussian's weights in 0.16 fixed point, center first.
    small: struct { radius: u32, factors: [max_small_radius + 1]u32 },
    /// Three boxes of `window` (the last one `window + 1` when even).
    boxes: struct { window: u32, weight: u64 },

    pub fn init(sigma_: f64) Plan {
        const sigma = std.math.clamp(sigma_, 0, max_sigma);
        if (3 * sigma <= 1) return .none;
        if (sigma < 2) {
            var gauss: [16]f64 = undefined;
            const n = besselFactors(sigma, &gauss);
            var factors: [max_small_radius + 1]u32 = @splat(0);
            for (gauss[0..n], 0..) |g, i| {
                // Skia keeps them in a uint16.
                factors[i] = @as(u32, @intFromFloat(@round(g * 65536))) & 0xffff;
            }
            return .{ .small = .{ .radius = @intCast(n - 1), .factors = factors } };
        }
        return boxesFor(sigma);
    }

    fn boxesFor(sigma_: f64) Plan {
        const sigma = std.math.clamp(sigma_, 0, max_sigma);
        const possible: i64 = @intFromFloat(@floor(sigma * 3 * @sqrt(2 * std.math.pi) / 4 + 0.5));
        const window: u32 = @intCast(@max(1, possible));
        const w: u64 = window;
        const divisor: u64 = if (window & 1 == 1) w * w * w else w * w * w + w * w;
        const weight: u64 = @intFromFloat(@round(1.0 / @as(f64, @floatFromInt(divisor)) * @as(f64, 1 << 32)));
        return .{ .boxes = .{ .window = window, .weight = weight } };
    }

    /// How far the blur spreads a pixel, each way.
    pub fn border(self: Plan) u32 {
        return switch (self) {
            .none => 0,
            .small => |s| s.radius,
            .boxes => |b| if (b.window & 1 == 1) 3 * ((b.window - 1) / 2) else 3 * (b.window / 2) - 1,
        };
    }

    /// Blurs `len` values of `src` (stride `src_stride`) into `dst`, the
    /// values outside zero. `sums` holds len + 2 * border() values.
    fn run(self: Plan, src: []const u8, src_stride: usize, dst: []u8, len: usize, sums: []u64) void {
        switch (self) {
            .none => for (0..len) |i| {
                dst[i] = src[i * src_stride];
            },
            .small => |s| {
                const r: usize = s.radius;
                for (0..len) |i| {
                    var acc: u32 = 128;
                    const lo = if (i >= r) i - r else 0;
                    const hi = @min(len - 1, i + r);
                    var j = lo;
                    while (j <= hi) : (j += 1) {
                        const k = if (j > i) j - i else i - j;
                        acc += ((@as(u32, src[j * src_stride]) << 8) * s.factors[k]) >> 16;
                    }
                    dst[i] = @intCast((acc & 0xffff) >> 8);
                }
            },
            .boxes => self.runBoxes(src, src_stride, dst, len, sums, 1 << 31),
        }
    }

    /// Three running boxes: the exact sums Skia's are, then its rounding
    /// of sum * weight.
    fn runBoxes(self: Plan, src: []const u8, src_stride: usize, dst: []u8, len: usize, sums: []u64, bias: u64) void {
        const b = self.boxes;
        const w: usize = b.window;
        const sizes = [3]usize{ w, w, if (w & 1 == 1) w else w + 1 };
        const reach: usize = self.border();
        const n = len + 2 * reach;
        const z = sums[0..n];
        for (z, 0..) |*v, k| v.* = if (k < len) src[k * src_stride] else 0;
        for (sizes) |size| {
            // In place: prefix sums, then (back to front) each value less
            // the one `size` before it.
            var running: u64 = 0;
            for (z) |*v| {
                running += v.*;
                v.* = running;
            }
            var k = n;
            while (k > 0) {
                k -= 1;
                z[k] = if (k >= size) z[k] - z[k - size] else z[k];
            }
        }
        for (0..len) |i| {
            dst[i] = @intCast(@min(255, (b.weight * z[i + reach] + bias) >> 32));
        }
    }

    /// Blurs a `width` x `height` mask in place.
    pub fn blur(self: Plan, allocator: Allocator, mask: []u8, width: usize, height: usize) !void {
        if (self == .none or width == 0 or height == 0) return;
        const longest = @max(width, height);
        const tmp = try allocator.alloc(u8, longest);
        defer allocator.free(tmp);
        const sums = try allocator.alloc(u64, longest + 2 * @as(usize, self.border()));
        defer allocator.free(sums);
        // small_blur: "Blur vertically and copy to destination", then
        // "Blur horizontally in place".
        if (self == .small) self.columns(mask, width, height, tmp, sums);
        for (0..height) |y| {
            const row = mask[y * width ..][0..width];
            self.run(row, 1, tmp, width, sums);
            @memcpy(row, tmp[0..width]);
        }
        if (self != .small) self.columns(mask, width, height, tmp, sums);
    }

    fn columns(self: Plan, mask: []u8, width: usize, height: usize, tmp: []u8, sums: []u64) void {
        for (0..width) |x| {
            self.run(mask[x..], width, tmp, height, sums);
            for (0..height) |y| mask[y * width + x] = tmp[y];
        }
    }
};

/// SkBlurMask::BlurRect: the shadow of a rectangle that is large next to its
/// blur, from the profile of a blurred edge.
pub const Rect = struct {
    sigma: f32,
    size: i32,

    pub fn init(sigma: f32) ?Rect {
        if (!(sigma > 0) or sigma > max_sigma) return null;
        return .{ .sigma = sigma, .size = @intFromFloat(@ceil(6 * sigma)) };
    }

    /// How far it reaches past the rectangle.
    pub fn pad(self: Rect) i32 {
        return @divTrunc(self.size, 2);
    }

    /// Coverage at `x` of a scan line `width` long, pads included.
    pub fn at(self: Rect, x: i32, width: i32) u8 {
        // ComputeBlurredScanline and ProfileLookup.
        const center = (self.size & ~@as(i32, 1)) - 1;
        const inside = width - self.size;
        if (self.size > inside) {
            const span = @as(f32, @floatFromInt(inside)) / (2 * self.sigma);
            const from = 1.5 - (@as(f32, @floatFromInt(x)) + 0.5) / (2 * self.sigma);
            return @intFromFloat(std.math.clamp(255 * (edge(from) - edge(from + span)), 0, 255));
        }
        const sharp = inside - center;
        const dx = @as(i32, @intCast(@abs(2 * x + 1 - width))) - sharp;
        return self.profile(@max(0, dx >> 1));
    }

    fn profile(self: Rect, x: i32) u8 {
        if (x == 0) return 255;
        const from_edge = @as(f32, @floatFromInt((self.size >> 1) - x)) - 0.5;
        const v = 255.0 * edge(from_edge * (1.0 / (2 * self.sigma)));
        return 255 - @as(u8, @intFromFloat(std.math.clamp(v, 0, 255)));
    }

    /// The integral of a box convolved with itself three times.
    fn edge(x: f32) f32 {
        if (x > 1.5) return 0;
        if (x < -1.5) return 1;
        const x2 = x * x;
        const x3 = x2 * x;
        if (x > 0.5) return 0.5625 - (x3 / 6.0 - 3.0 * x2 * 0.25 + 1.125 * x);
        if (x > -0.5) return 0.5 - (0.75 * x - x3 / 3.0);
        return 0.4375 + (-x3 / 6.0 - 3.0 * x2 * 0.25 - 1.125 * x);
    }
};

/// How far image() spreads a pixel, each way.
pub fn imageRadius(sigma: f32) u32 {
    return Plan.boxesFor(sigma).border();
}

/// Blurs an RGBA8 image in place as Skia's image filters do on the CPU:
/// three box blurs across, then down, whatever the sigma (a small one's
/// window is a single pixel).
pub fn image(allocator: Allocator, sigma: f32, pixels: []u8, width: usize, height: usize) !void {
    const plan = Plan.boxesFor(sigma);
    if (plan.boxes.window == 1 or width == 0 or height == 0) return;
    const longest = @max(width, height);
    const line = try allocator.alloc(u8, longest);
    defer allocator.free(line);
    const sums = try allocator.alloc(u64, longest + 2 * @as(usize, plan.border()));
    defer allocator.free(sums);
    for (0..height) |y| for (0..4) |k| boxLine(plan, pixels[(y * width) * 4 + k ..], 4, line[0..width], sums);
    for (0..width) |x| for (0..4) |k| boxLine(plan, pixels[x * 4 + k ..], width * 4, line[0..height], sums);
}

fn boxLine(plan: Plan, px: []u8, stride: usize, line: []u8, sums: []u64) void {
    const b = plan.boxes;
    const w: u64 = b.window;
    const divisor = if (b.window & 1 == 1) w * w * w else w * w * w + w * w;
    // SkRasterBlurEngine's rounding: half the divisor added to the sum.
    plan.runBoxes(px, stride, line, line.len, sums, b.weight * ((divisor + 1) / 2));
    for (line, 0..) |v, i| px[i * stride] = v;
}

const max_small_radius = 8;

/// SkGaussFilter: the discrete Gaussian from Bessel functions (Lindeberg),
/// until a factor falls under 1%, normalized to sum to one. Returns the
/// count, center first.
fn besselFactors(sigma: f64, gauss: *[16]f64) usize {
    const v = sigma * sigma;
    const bessel0 = blk: {
        const q = v * v / 4.0;
        var sum: f64 = 1.0;
        var factor: f64 = 1.0;
        var k: f64 = 1;
        while (factor > 1.0 / 1000000.0) : (k += 1) {
            factor *= q / (k * k);
            sum += factor;
        }
        break :blk sum;
    };
    const bessel1 = blk: {
        const q = v * v / 4.0;
        var sum: f64 = v / 2.0;
        var factor = sum;
        var k: f64 = 1;
        while (factor > 1.0 / 1000000.0) : (k += 1) {
            factor *= q / (k * (k + 1));
            sum += factor;
        }
        break :blk sum;
    };
    const d = @exp(v);
    var b: [16]f64 = @splat(0);
    b[0] = bessel0;
    b[1] = bessel1;
    gauss[0] = b[0] / d;
    gauss[1] = b[1] / d;
    var n: usize = 1;
    while (gauss[n] > 1.0 / 100.0 and n + 1 < max_small_radius + 1) : (n += 1) {
        const nf: f64 = @floatFromInt(n);
        b[n + 1] = -(2 * nf / v) * b[n] + b[n - 1];
        gauss[n + 1] = b[n + 1] / d;
    }
    // Normalize, smallest first, the slop going to the center.
    var sum: f64 = 0;
    var i = n - 1;
    while (i >= 1) : (i -= 1) sum += 2 * gauss[i];
    sum += gauss[0];
    for (gauss[0..n]) |*g| g.* /= sum;
    sum = 0;
    i = n - 1;
    while (i >= 1) : (i -= 1) sum += 2 * gauss[i];
    gauss[0] = 1 - sum;
    return n;
}

const testing = std.testing;

/// A one pixel wide column, blurred: its middle row.
fn impulse(sigma: f64) ![41]u8 {
    const plan = Plan.init(sigma);
    const size = 41;
    var mask: [size * size]u8 = @splat(0);
    for (0..size) |y| mask[y * size + 20] = 255;
    try plan.blur(testing.allocator, &mask, size, size);
    return mask[20 * size ..][0..size].*;
}

test "canvas.blur: Chrome's profiles" {
    // What Chrome 155's software canvas draws for a one pixel line's
    // shadow, for shadowBlur 0.5 to 5 (sigma = blur / 2).
    const cases = [_]struct { sigma: f64, want: []const u8 }{
        .{ .sigma = 0.25, .want = &.{255} },
        .{ .sigma = 0.5, .want = &.{ 25, 204, 25 } },
        .{ .sigma = 0.75, .want = &.{ 6, 43, 158, 43, 6 } },
        .{ .sigma = 1, .want = &.{ 13, 54, 121, 54, 13 } },
        .{ .sigma = 1.5, .want = &.{ 9, 26, 55, 75, 55, 26, 9 } },
        .{ .sigma = 2, .want = &.{ 3, 10, 19, 32, 41, 45, 41, 32, 19, 10, 3 } },
        .{ .sigma = 2.5, .want = &.{ 2, 6, 12, 20, 31, 37, 39, 37, 31, 20, 12, 6, 2 } },
        .{ .sigma = 4, .want = &.{ 1, 3, 4, 7, 9, 12, 16, 19, 21, 23, 23, 23, 21, 19, 16, 12, 9, 7, 4, 3, 1 } },
    };
    for (cases) |c| {
        const row = try impulse(c.sigma);
        const half = c.want.len / 2;
        try testing.expectEqualSlices(u8, c.want, row[20 - half ..][0..c.want.len]);
        try testing.expectEqual(@as(u8, 0), row[20 - half - 1]);
    }
}
