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
            .@"source-in", .@"source-out", .@"destination-in", .@"destination-atop", .copy => true,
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

    /// The ops Skia's 8-bit pipeline implements.
    fn hasLowp(op: Op) bool {
        return switch (op) {
            .@"color-dodge", .@"color-burn", .@"soft-light", .hue, .saturation, .color, .luminosity => false,
            // Chrome's results for these round exactly, as the float
            // pipeline does (measured).
            .@"source-in", .@"source-out", .@"destination-over", .screen => false,
            else => true,
        };
    }
};

pub const Stop = struct {
    offset: f32,
    /// Unpremultiplied sRGB.
    color: [4]f32,
};

pub const Gradient = struct {
    kind: Kind,
    /// Sorted by offset; equal offsets keep their insertion order.
    stops: []const Stop,

    pub const Kind = union(enum) {
        linear: struct { x0: f64, y0: f64, x1: f64, y1: f64 },
        radial: struct { x0: f64, y0: f64, r0: f64, x1: f64, y1: f64, r1: f64 },
        conic: struct { angle: f64, x: f64, y: f64 },
    };

    /// The gradient position at `p` (user space), or null where the
    /// gradient paints nothing.
    fn position(self: *const Gradient, p: Point) ?f64 {
        switch (self.kind) {
            .linear => |l| {
                const dx = l.x1 - l.x0;
                const dy = l.y1 - l.y0;
                const len2 = dx * dx + dy * dy;
                return ((p.x - l.x0) * dx + (p.y - l.y0) * dy) / len2;
            },
            .radial => |r| {
                const cdx = r.x1 - r.x0;
                const cdy = r.y1 - r.y0;
                const dr = r.r1 - r.r0;
                const qx = p.x - r.x0;
                const qy = p.y - r.y0;
                const a = cdx * cdx + cdy * cdy - dr * dr;
                const b = qx * cdx + qy * cdy + r.r0 * dr;
                const c = qx * qx + qy * qy - r.r0 * r.r0;
                if (@abs(a) < 1e-12) {
                    if (b == 0) return null;
                    const w = c / (2 * b);
                    if (r.r0 + w * dr < 0) return null;
                    return w;
                }
                const disc = b * b - a * c;
                if (disc < 0) return null;
                const sq = @sqrt(disc);
                const w0 = (b + sq) / a;
                const w1 = (b - sq) / a;
                const hi = @max(w0, w1);
                const lo = @min(w0, w1);
                if (r.r0 + hi * dr >= 0) return hi;
                if (r.r0 + lo * dr >= 0) return lo;
                return null;
            },
            .conic => |c| {
                var t = (std.math.atan2(p.y - c.y, p.x - c.x) - c.angle) / (2 * std.math.pi);
                t -= @floor(t);
                return t;
            },
        }
    }

    /// Whether the gradient paints anything at all.
    pub fn isPaintable(self: *const Gradient) bool {
        if (self.stops.len == 0) return false;
        switch (self.kind) {
            .linear => |l| return !(l.x0 == l.x1 and l.y0 == l.y1),
            .radial => |r| return !(r.x0 == r.x1 and r.y0 == r.y1 and r.r0 == r.r1),
            .conic => return true,
        }
    }

    /// Premultiplied color at position t (padded to [0, 1]), with the
    /// stops interpolated unpremultiplied, as Skia does for canvas.
    fn colorAt(self: *const Gradient, t_: f64) [4]f32 {
        const stops = self.stops;
        const t: f32 = @floatCast(std.math.clamp(t_, 0, 1));
        if (stops.len == 1 or t <= stops[0].offset) return premul(stops[0].color);
        const last = stops[stops.len - 1];
        if (t >= last.offset) return premul(last.color);
        // The interval containing t: the last stop at or before it.
        var i: usize = 0;
        while (i + 1 < stops.len and stops[i + 1].offset <= t) : (i += 1) {}
        const s0 = stops[i];
        const s1 = stops[i + 1];
        const span = s1.offset - s0.offset;
        if (span <= 0) return premul(s1.color);
        var c: [4]f32 = undefined;
        for (0..4) |k| {
            // Skia's per-interval t * scale + bias.
            const f = (s1.color[k] - s0.color[k]) / span;
            const b = s0.color[k] - f * s0.offset;
            c[k] = t * f + b;
        }
        return premul(c);
    }
};

fn premul(c: [4]f32) [4]f32 {
    return .{ c[0] * c[3], c[1] * c[3], c[2] * c[3], c[3] };
}

/// Premultiplied RGBA8 pixels.
pub const Image = struct {
    width: u32,
    height: u32,
    pixels: []const u8,

    fn texel(self: *const Image, x: i64, y: i64) [4]u32 {
        const i: usize = @intCast((y * @as(i64, self.width) + x) * 4);
        const p = self.pixels[i..][0..4];
        return .{ p[0], p[1], p[2], p[3] };
    }
};

pub const Tiling = enum { clamp, repeat, decal };

/// An image drawn through a transform (drawImage, patterns), sampled the
/// way Skia's 8-bit pipeline does: nearest, or bilinear with 8-bit weights.
pub const ImageSource = struct {
    image: Image,
    /// Device space to image pixel space.
    inverse: Transform,
    tile_x: Tiling,
    tile_y: Tiling,
    smooth: bool,
    /// Global alpha, 0-255.
    alpha: u8,
    /// The texels that may be sampled (drawImage's source rectangle);
    /// defaults to the whole image.
    bounds: ?struct { x0: i64, y0: i64, x1: i64, y1: i64 } = null,

    fn sample(self: *const ImageSource, px: f64, py: f64) [4]u8 {
        const img = &self.image;
        if (img.width == 0 or img.height == 0 or img.pixels.len == 0) return .{ 0, 0, 0, 0 };
        const p = self.inverse.apply(.{ .x = px, .y = py });
        if (!(@abs(p.x) < 1e9 and @abs(p.y) < 1e9)) return .{ 0, 0, 0, 0 };
        var lo_x: i64 = 0;
        var lo_y: i64 = 0;
        var hi_x: i64 = img.width;
        var hi_y: i64 = img.height;
        if (self.bounds) |b| {
            lo_x = b.x0;
            lo_y = b.y0;
            hi_x = b.x1;
            hi_y = b.y1;
        }
        if (hi_x <= lo_x or hi_y <= lo_y) return .{ 0, 0, 0, 0 };
        var out: [4]u32 = undefined;
        if (!self.smooth) {
            const ix = tile(@intFromFloat(@floor(p.x)), self.tile_x, lo_x, hi_x) orelse return .{ 0, 0, 0, 0 };
            const iy = tile(@intFromFloat(@floor(p.y)), self.tile_y, lo_y, hi_y) orelse return .{ 0, 0, 0, 0 };
            out = img.texel(ix, iy);
        } else {
            const x = p.x - 0.5;
            const y = p.y - 0.5;
            const fx = @floor(x);
            const fy = @floor(y);
            const wx: u32 = @intFromFloat(@round((x - fx) * 256));
            const wy: u32 = @intFromFloat(@round((y - fy) * 256));
            const x0: i64 = @intFromFloat(fx);
            const y0: i64 = @intFromFloat(fy);
            const xs = [2]?i64{ tile(x0, self.tile_x, lo_x, hi_x), tile(x0 + 1, self.tile_x, lo_x, hi_x) };
            const ys = [2]?i64{ tile(y0, self.tile_y, lo_y, hi_y), tile(y0 + 1, self.tile_y, lo_y, hi_y) };
            const wxs = [2]u32{ 256 - wx, wx };
            const wys = [2]u32{ 256 - wy, wy };
            var acc: [4]u32 = .{ 0, 0, 0, 0 };
            for (ys, wys) |iy, wgt_y| {
                if (wgt_y == 0) continue;
                const ty = iy orelse continue;
                var row: [4]u32 = .{ 0, 0, 0, 0 };
                for (xs, wxs) |ix, wgt_x| {
                    if (wgt_x == 0) continue;
                    const tx = ix orelse continue;
                    const t = img.texel(tx, ty);
                    for (0..4) |k| row[k] += t[k] * wgt_x;
                }
                for (0..4) |k| acc[k] += row[k] * wgt_y;
            }
            for (0..4) |k| out[k] = acc[k] >> 16;
        }
        if (self.alpha != 255) {
            for (&out) |*v| v.* = div255(v.* * self.alpha);
        }
        return .{ @intCast(out[0]), @intCast(out[1]), @intCast(out[2]), @intCast(out[3]) };
    }

    fn tile(i: i64, mode: Tiling, lo: i64, hi: i64) ?i64 {
        return switch (mode) {
            .clamp => std.math.clamp(i, lo, hi - 1),
            .decal => if (i < lo or i >= hi) null else i,
            .repeat => lo + @mod(i - lo, hi - lo),
        };
    }
};

fn scale(c: [4]f32, a: f32) [4]f32 {
    if (a == 1) return c;
    return .{ c[0] * a, c[1] * a, c[2] * a, c[3] * a };
}

pub const Source = union(enum) {
    /// Premultiplied, global alpha applied.
    solid: [4]u8,
    gradient: struct {
        gradient: *const Gradient,
        /// Device space to the gradient's (user) space.
        inverse: Transform,
        alpha: f32,
    },
    image: ImageSource,
};

/// A span of pixels to composite onto: `dst` is premultiplied RGBA8.
pub fn compositeSpan(dst: []u8, y: i32, x0: i32, coverage: []const u8, src: *const Source, op: Op, opaque_: bool) void {
    switch (op) {
        inline else => |o| {
            if (comptime o.hasLowp()) {
                switch (src.*) {
                    .solid => |s| lowpSpan(o, dst, y, x0, coverage, src, s),
                    .image => lowpSpan(o, dst, y, x0, coverage, src, null),
                    .gradient => highpSpan(o, dst, y, x0, coverage, src),
                }
            } else {
                highpSpan(o, dst, y, x0, coverage, src);
            }
        },
    }
    if (opaque_) {
        var i: usize = 3;
        while (i < dst.len) : (i += 4) dst[i] = 255;
    }
}

/// For the ops that affect everything inside the clip (copy, source-in,
/// ...): the shape is drawn as a layer, the source scaled by coverage, and
/// that layer composited over every pixel of the span, mixed with the
/// destination only by the clip mask. A null source is transparent.
pub fn compositeLayerSpan(dst: []u8, y: i32, x0: i32, coverage: []const u8, clip: ?[]const u8, src: ?*const Source, op: Op, opaque_: bool) void {
    switch (op) {
        inline else => |o| {
            for (coverage, 0..) |c, i| {
                const m: u32 = if (clip) |cl| cl[i] else 255;
                if (m == 0) continue;
                const x = x0 + @as(i32, @intCast(i));
                // The layer: the source drawn through its coverage, in 8 bits.
                var s8: [4]u8 = .{ 0, 0, 0, 0 };
                if (c != 0) {
                    if (src) |sp| s8 = layerPixel(sp, x, y, c);
                }
                const d8 = dst[i * 4 ..][0..4];
                if (comptime o.hasLowp()) {
                    const dv: [4]u32 = .{ d8[0], d8[1], d8[2], d8[3] };
                    const r = lowpBlend(o, .{ s8[0], s8[1], s8[2], s8[3] }, dv);
                    for (0..4) |k| {
                        const rk: u32 = @min(255, r[k]);
                        d8[k] = @intCast(if (m == 255) rk else div255(dv[k] * (255 - m) + rk * m));
                    }
                } else {
                    const sf: [4]f32 = .{ unorm(s8[0]), unorm(s8[1]), unorm(s8[2]), unorm(s8[3]) };
                    const d: [4]f32 = .{ unorm(d8[0]), unorm(d8[1]), unorm(d8[2]), unorm(d8[3]) };
                    var r = highpBlend(o, sf, d);
                    if (m != 255) {
                        const mf = unorm(@intCast(m));
                        for (0..4) |k| r[k] = d[k] + (r[k] - d[k]) * mf;
                    }
                    for (0..4) |k| d8[k] = storeUnorm(r[k]);
                }
            }
        },
    }
    if (opaque_) {
        var i: usize = 3;
        while (i < dst.len) : (i += 4) dst[i] = 255;
    }
}

/// The source at pixel (x, y) drawn through coverage `c` onto a
/// transparent layer, in 8 bits.
pub fn layerPixel(src: *const Source, x: i32, y: i32, c: u8) [4]u8 {
    const v = sampleU8(src, @as(f64, @floatFromInt(x)) + 0.5, @as(f64, @floatFromInt(y)) + 0.5, x, y);
    var s8: [4]u8 = undefined;
    for (0..4) |k| s8[k] = @intCast(div255(@as(u32, v[k]) * c));
    return s8;
}

fn sampleU8(src: *const Source, px: f64, py: f64, x: i32, y: i32) [4]u8 {
    return switch (src.*) {
        .solid => |s| s,
        .image => |*img| img.sample(px, py),
        .gradient => blk: {
            const c = shade(src, px, py, x, y);
            break :blk .{ storeUnorm(c[0]), storeUnorm(c[1]), storeUnorm(c[2]), storeUnorm(c[3]) };
        },
    };
}

/// The source's alpha at (px, py), pixel (x, y): what a shadow keeps of it.
pub fn sampleAlpha(src: *const Source, px: f64, py: f64, x: i32, y: i32) u8 {
    return sampleU8(src, px, py, x, y)[3];
}

inline fn unorm(v: u8) f32 {
    return @as(f32, @floatFromInt(v)) / 255;
}

inline fn div255(v: u32) u32 {
    return (v + 255) >> 8;
}

fn lowpSpan(comptime op: Op, dst: []u8, y: i32, x0: i32, coverage: []const u8, src: *const Source, solid: ?[4]u8) void {
    const py = @as(f64, @floatFromInt(y)) + 0.5;
    for (coverage, 0..) |c, i| {
        if (c == 0 and !comptime op.isUnbounded()) continue;
        const d = dst[i * 4 ..][0..4];
        const s8 = solid orelse blk: {
            const px = @as(f64, @floatFromInt(x0 + @as(i32, @intCast(i)))) + 0.5;
            break :blk src.image.sample(px, py);
        };
        var s: [4]u32 = .{ s8[0], s8[1], s8[2], s8[3] };
        const dv: [4]u32 = .{ d[0], d[1], d[2], d[3] };
        if (comptime op.prescalesCoverage()) {
            if (c != 255) {
                for (&s) |*v| v.* = div255(v.* * c);
            }
            const r = lowpBlend(op, s, dv);
            for (0..4) |k| d[k] = @intCast(@min(255, r[k]));
        } else {
            const r = lowpBlend(op, s, dv);
            if (c == 255) {
                for (0..4) |k| d[k] = @intCast(@min(255, r[k]));
            } else {
                const cu: u32 = c;
                const ic: u32 = 255 - cu;
                for (0..4) |k| d[k] = @intCast(@min(255, div255(dv[k] * ic + @as(u32, @min(255, r[k])) * cu)));
            }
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
            .@"source-over" => sc + div255(dc * (255 - sa)),
            .@"destination-over" => dc + div255(sc * (255 - da)),
            .@"source-in" => div255(sc * da),
            .@"destination-in" => div255(dc * sa),
            .@"source-out" => div255(sc * (255 - da)),
            .@"destination-out" => div255(dc * (255 - sa)),
            .@"source-atop" => div255(sc * da + dc * (255 - sa)),
            .@"destination-atop" => div255(dc * sa + sc * (255 - da)),
            .xor => div255(sc * (255 - da) + dc * (255 - sa)),
            .lighter => @min(sc + dc, 255),
            .multiply => div255(sc * (255 - da) + dc * (255 - sa) + sc * dc),
            .screen => sc + dc - div255(sc * dc),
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

fn highpSpan(comptime op: Op, dst: []u8, y: i32, x0: i32, coverage: []const u8, src: *const Source) void {
    const py = @as(f64, @floatFromInt(y)) + 0.5;
    for (coverage, 0..) |c8, i| {
        if (c8 == 0 and !comptime op.isUnbounded()) continue;
        const x = x0 + @as(i32, @intCast(i));
        const px = @as(f64, @floatFromInt(x)) + 0.5;
        highpPixel(op, dst[i * 4 ..][0..4], shade(src, px, py, x, y), c8);
    }
}

/// One pixel of a highp span: `s` (premultiplied) under coverage `c8`.
fn highpPixel(comptime op: Op, d8: *[4]u8, src: [4]f32, c8: u8) void {
    var s = src;
    const d: [4]f32 = .{ unorm(d8[0]), unorm(d8[1]), unorm(d8[2]), unorm(d8[3]) };
    const c = unorm(c8);
    var r: [4]f32 = undefined;
    if (comptime op.prescalesCoverage()) {
        for (&s) |*v| v.* *= c;
        r = highpBlend(op, s, d);
    } else {
        r = highpBlend(op, s, d);
        if (c8 != 255) {
            for (0..4) |k| r[k] = d[k] + (r[k] - d[k]) * c;
        }
    }
    for (0..4) |k| d8[k] = storeUnorm(r[k]);
}

/// A shadow span for a gradient, as Chrome's draw looper paints it: the
/// gradient, then Blend(shadow color, SrcIn) as the color filter, then the
/// dither Blink always asks of a gradient, in Skia's raster pipeline.
/// `color` is the shadow color, premultiplied; the gradient is sampled
/// (`ox`, `oy`) back from each pixel, as the shadow pass moves the draw.
/// The op must be bounded.
pub fn gradientShadowSpan(dst: []u8, y: i32, x0: i32, coverage: []const u8, src: *const Source, color: [4]f32, ox: f64, oy: f64, op: Op) void {
    switch (op) {
        inline else => |o| {
            if (comptime o.isUnbounded()) unreachable;
            const py = @as(f64, @floatFromInt(y)) + 0.5 - oy;
            for (coverage, 0..) |c8, i| {
                if (c8 == 0) continue;
                const x = x0 + @as(i32, @intCast(i));
                const px = @as(f64, @floatFromInt(x)) + 0.5 - ox;
                // The dither leaves alpha alone, so shade's is the shader's.
                const a = shade(src, px, py, x, y)[3];
                var s: [4]f32 = .{ color[0] * a, color[1] * a, color[2] * a, color[3] * a };
                const d = dither(x, y) / 255;
                for (0..3) |k| s[k] = std.math.clamp(s[k] + d, 0, s[3]);
                highpPixel(o, dst[i * 4 ..][0..4], s, c8);
            }
        },
    }
}

/// Rounds the way Skia stores floats to 8 bits (round half to even).
fn storeUnorm(v: f32) u8 {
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

/// The shader's premultiplied color at pixel center (px, py), with global
/// alpha and (for gradients) dithering applied.
fn shade(src: *const Source, px: f64, py: f64, dx: i32, dy: i32) [4]f32 {
    switch (src.*) {
        .solid => |s| return .{ unorm(s[0]), unorm(s[1]), unorm(s[2]), unorm(s[3]) },
        .gradient => |g| {
            const p = g.inverse.apply(.{ .x = px, .y = py });
            const t = g.gradient.position(p) orelse return .{ 0, 0, 0, 0 };
            if (!std.math.isFinite(t)) return .{ 0, 0, 0, 0 };
            var c = scale(g.gradient.colorAt(t), g.alpha);
            const d = dither(dx, dy) / 255;
            for (0..3) |k| c[k] = std.math.clamp(c[k] + d, 0, c[3]);
            return c;
        },
        .image => |*img| {
            const s = img.sample(px, py);
            return .{ unorm(s[0]), unorm(s[1]), unorm(s[2]), unorm(s[3]) };
        },
    }
}

/// Skia's 8x8 ordered dither, in (-0.5, 0.5).
fn dither(dx: i32, dy: i32) f32 {
    const x: u32 = @bitCast(dx);
    const y: u32 = @as(u32, @bitCast(dy)) ^ x;
    const m = (y & 1) << 5 | (x & 1) << 4 | (y & 2) << 2 | (x & 2) << 1 | (y & 4) >> 1 | (x & 4) >> 2;
    return @as(f32, @floatFromInt(m)) * (2.0 / 128.0) - 63.0 / 128.0;
}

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
        const is_alpha = k == 3;
        if (is_alpha and comptime isSeparableBlend(op)) {
            out[k] = sa + da - sa * da;
            continue;
        }
        out[k] = switch (op) {
            .copy => sc,
            .@"source-over" => sc + dc * (1 - sa),
            .@"destination-over" => dc + sc * (1 - da),
            .@"source-in" => sc * da,
            .@"destination-in" => dc * sa,
            .@"source-out" => sc * (1 - da),
            .@"destination-out" => dc * (1 - sa),
            .@"source-atop" => sc * da + dc * (1 - sa),
            .@"destination-atop" => dc * sa + sc * (1 - da),
            .xor => sc * (1 - da) + dc * (1 - sa),
            .lighter => @min(sc + dc, 1),
            .multiply => sc * (1 - da) + dc * (1 - sa) + sc * dc,
            .screen => sc + dc - sc * dc,
            .darken => sc + dc - @max(sc * da, dc * sa),
            .lighten => sc + dc - @min(sc * da, dc * sa),
            .difference => sc + dc - 2 * @min(sc * da, dc * sa),
            .exclusion => sc + dc - 2 * sc * dc,
            .@"hard-light" => sc * (1 - da) + dc * (1 - sa) +
                (if (2 * sc <= sa) 2 * sc * dc else sa * da - 2 * (da - dc) * (sa - sc)),
            .overlay => sc * (1 - da) + dc * (1 - sa) +
                (if (2 * dc <= da) 2 * sc * dc else sa * da - 2 * (da - dc) * (sa - sc)),
            .@"color-burn" => if (is_alpha) sa + da - sa * da else colorBurn(sc, dc, sa, da),
            .@"color-dodge" => if (is_alpha) sa + da - sa * da else colorDodge(sc, dc, sa, da),
            .@"soft-light" => if (is_alpha) sa + da - sa * da else softLight(sc, dc, sa, da),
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
    const blue = premulColor(0, 0, 255, 128);
    compositeSpan(&px, 0, 0, &.{255}, &.{ .solid = blue }, .@"source-over", false);
    const red = premulColor(255, 0, 0, 128);
    compositeSpan(&px, 0, 0, &.{255}, &.{ .solid = red }, .@"source-over", false);
    try testing.expectEqual([4]u8{ 128, 0, 64, 192 }, px);
}

test "canvas.paint: dither" {
    try testing.expectApproxEqAbs(-63.0 / 128.0, dither(0, 0), 1e-6);
    try testing.expectApproxEqAbs(33.0 / 128.0, dither(1, 0), 1e-6);
}
