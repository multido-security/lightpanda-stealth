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

//! Skia's anti-aliased hairlines, the way Chrome's software canvas draws a
//! stroke no wider than a device pixel: skcpu::Draw::drawPath makes the
//! paint a hairline, its alpha scaled by the stroke's width
//! (modifyPaintForHairlines), and SkScan::AntiHairPath draws each segment
//! of the path one pixel wide, curves cut into lines (SkScan_Hairline.cpp,
//! SkScan_Antihair.cpp). Integer and float steps follow Skia's, so the
//! pixels come out the same.
//!
//! A sink takes Skia's blits: blitAntiRun (blitAntiH with one run), blitV,
//! blitAntiH2 and blitAntiV2, each blended as its blitter blends them.

const std = @import("std");
const skgeom = @import("skgeom.zig");

const Point = skgeom.Point;
const Rect = skgeom.Rect;

pub const IRect = struct {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,

    fn isEmpty(r: IRect) bool {
        return r.left >= r.right or r.top >= r.bottom;
    }

    fn intersects(a: IRect, b: IRect) bool {
        return @max(a.left, b.left) < @min(a.right, b.right) and @max(a.top, b.top) < @min(a.bottom, b.bottom);
    }

    fn contains(outer: IRect, inner: IRect) bool {
        return !inner.isEmpty() and outer.left <= inner.left and outer.top <= inner.top and outer.right >= inner.right and outer.bottom >= inner.bottom;
    }

    fn intersect(a: IRect, b: IRect) IRect {
        return .{ .left = @max(a.left, b.left), .top = @max(a.top, b.top), .right = @min(a.right, b.right), .bottom = @min(a.bottom, b.bottom) };
    }
};

pub const Cap = enum { butt, square, round };

// The stroke made a hairline --------------------------------------------

fn fastLen(x_: f32, y_: f32) f32 {
    var x = @abs(x_);
    var y = @abs(y_);
    if (x < y) std.mem.swap(f32, &x, &y);
    return x + y * 0.5;
}

/// SkDrawTreatAAStrokeAsHairline: a stroke `width` wide under `m` is
/// drawn as a hairline when it is at most a pixel across both ways (by
/// Skia's cheap length). Returns the hairline's coverage, the mean of the
/// two lengths.
pub fn coverage(width: f32, m: skgeom.Matrix) ?f32 {
    // mapVectors of (width, 0) and (0, width).
    const len0 = fastLen(width * m.sx, width * m.ky);
    const len1 = fastLen(width * m.kx, width * m.sy);
    if (len0 <= 1 and len1 <= 1) return (len0 + len1) * 0.5;
    return null;
}

/// modifyPaintForHairlines: the paint's alpha scaled by the hairline's
/// coverage ("the old technique").
pub fn scaleAlpha(alpha: u8, cov: f32) u8 {
    if (cov == 1) return alpha;
    const scale: u32 = @intFromFloat(cov * 256);
    return @intCast((@as(u32, alpha) * scale) >> 8);
}

/// SkBlendMode_SupportsCoverageAsAlpha, for the canvas operations: those
/// whose destination coefficient is one, 1 - source alpha or 1 - source
/// color. Under any other, a hairline that is less than a pixel wide is
/// stroked as wide as it is instead.
pub fn coverageAsAlpha(op: anytype) bool {
    return switch (op) {
        .@"source-over", .@"destination-over", .@"destination-out", .@"source-atop", .xor, .lighter, .screen => true,
        else => false,
    };
}

// Fixed point -------------------------------------------------------------

const fdot6_one: i32 = 64;
const fdot6_half: i32 = 32;
const fixed_one: i32 = 1 << 16;
const fixed_half: i32 = 1 << 15;

fn toFDot6(x: f32) i32 {
    // (SkFDot6)(x * 64): the caller keeps x within +-32767.
    return @intFromFloat(x * 64);
}

fn fdot6Floor(x: i32) i32 {
    return x >> 6;
}

fn fdot6Ceil(x: i32) i32 {
    return (x + 63) >> 6;
}

fn fdot6ToFixed(x: i32) i32 {
    return @bitCast(@as(u32, @bitCast(x)) << 10);
}

fn fixedFloorToInt(x: i32) i32 {
    return x >> 16;
}

fn fixedCeilToInt(x: i32) i32 {
    return (x + fixed_one - 1) >> 16;
}

fn fd6Frac(x: i32) i32 {
    return x & (fdot6_one - 1);
}

fn fastFixDiv(a: i32, b: i32) i32 {
    const shifted: i32 = @bitCast(@as(u32, @bitCast(a)) << 16);
    return @divTrunc(shifted, b);
}

fn scaleByCoverage(value: u32, cov: i32) u8 {
    return @intCast((value * @as(u32, @intCast(cov))) >> 6);
}

fn fixedToAlpha(f: i32) u32 {
    return @as(u32, @bitCast(f >> 8)) & 0xFF;
}

/// partial_pixel_coverage: the fraction of the pixel `pos` ends in, a
/// whole one (64) at a pixel's edge.
fn partialPixelCoverage(pos: i32) i32 {
    return fd6Frac(pos - 1) + 1;
}

// Blitters ----------------------------------------------------------------

/// SkRectClipBlitter: blits outside `clip` dropped. The two-pixel blits
/// fall back to SkBlitter's, through blitAntiH.
fn RectClip(comptime Sink: type) type {
    return struct {
        inner: Sink,
        clip: IRect,

        const Self = @This();

        fn inY(self: *const Self, y: i32) bool {
            return y >= self.clip.top and y < self.clip.bottom;
        }

        fn inX(self: *const Self, x: i32) bool {
            return x >= self.clip.left and x < self.clip.right;
        }

        pub fn blitAntiRun(self: *Self, x: i32, y: i32, w: i32, alpha: u8) void {
            if (!self.inY(y)) return;
            const x0 = @max(x, self.clip.left);
            const x1 = @min(x + w, self.clip.right);
            if (x0 < x1) self.inner.blitAntiRun(x0, y, x1 - x0, alpha);
        }

        pub fn blitV(self: *Self, x: i32, y: i32, h: i32, alpha: u8) void {
            if (!self.inX(x)) return;
            const y0 = @max(y, self.clip.top);
            const y1 = @min(y + h, self.clip.bottom);
            if (y0 < y1) self.inner.blitV(x, y0, y1 - y0, alpha);
        }

        pub fn blitAntiH2(self: *Self, x: i32, y: i32, a0: u8, a1: u8) void {
            self.blitAntiRun(x, y, 1, a0);
            self.blitAntiRun(x + 1, y, 1, a1);
        }

        pub fn blitAntiV2(self: *Self, x: i32, y: i32, a0: u8, a1: u8) void {
            self.blitAntiRun(x, y, 1, a0);
            self.blitAntiRun(x, y + 1, 1, a1);
        }
    };
}

/// Where Skia blits straight to the device (it has found the line well
/// inside the clip), each blit passes as it is; one that would still reach
/// past `bounds` loses the pixels outside.
fn Guard(comptime Sink: type) type {
    return struct {
        inner: Sink,
        bounds: IRect,

        const Self = @This();

        fn has(self: *const Self, x: i32, y: i32) bool {
            return x >= self.bounds.left and x < self.bounds.right and y >= self.bounds.top and y < self.bounds.bottom;
        }

        pub fn blitAntiRun(self: *Self, x: i32, y: i32, w: i32, alpha: u8) void {
            if (y < self.bounds.top or y >= self.bounds.bottom) return;
            const x0 = @max(x, self.bounds.left);
            const x1 = @min(x + w, self.bounds.right);
            if (x0 < x1) self.inner.blitAntiRun(x0, y, x1 - x0, alpha);
        }

        pub fn blitV(self: *Self, x: i32, y: i32, h: i32, alpha: u8) void {
            if (x < self.bounds.left or x >= self.bounds.right) return;
            const y0 = @max(y, self.bounds.top);
            const y1 = @min(y + h, self.bounds.bottom);
            if (y0 < y1) self.inner.blitV(x, y0, y1 - y0, alpha);
        }

        pub fn blitAntiH2(self: *Self, x: i32, y: i32, a0: u8, a1: u8) void {
            if (self.has(x, y) and self.has(x + 1, y)) return self.inner.blitAntiH2(x, y, a0, a1);
            if (self.has(x, y)) self.inner.blitAntiRun(x, y, 1, a0);
            if (self.has(x + 1, y)) self.inner.blitAntiRun(x + 1, y, 1, a1);
        }

        pub fn blitAntiV2(self: *Self, x: i32, y: i32, a0: u8, a1: u8) void {
            if (self.has(x, y) and self.has(x, y + 1)) return self.inner.blitAntiV2(x, y, a0, a1);
            if (self.has(x, y)) self.inner.blitAntiRun(x, y, 1, a0);
            if (self.has(x, y + 1)) self.inner.blitAntiRun(x, y + 1, 1, a1);
        }
    };
}

/// The four ways a line is drawn (HLine, Horish, VLine and Vertish
/// SkAntiHairBlitter): `drawCap` draws a partial first or last pixel,
/// `drawLine` the whole ones between.
const Kind = enum { hline, horish, vline, vertish };

fn drawCap(kind: Kind, b: anytype, i: i32, f_: i32, slope: i32, cov: i32) i32 {
    const f = f_ + fixed_half;
    const at = fixedFloorToInt(f);
    const a = fixedToAlpha(f);
    switch (kind) {
        .hline => {
            const lower = scaleByCoverage(a, cov);
            if (lower != 0) b.blitAntiRun(i, at, 1, lower);
            const upper = scaleByCoverage(255 - a, cov);
            if (upper != 0) b.blitAntiRun(i, at - 1, 1, upper);
            return f - fixed_half;
        },
        .horish => {
            b.blitAntiV2(i, at - 1, scaleByCoverage(255 - a, cov), scaleByCoverage(a, cov));
            return f +% slope - fixed_half;
        },
        .vline => {
            const right = scaleByCoverage(a, cov);
            if (right != 0) b.blitV(at, i, 1, right);
            const left = scaleByCoverage(255 - a, cov);
            if (left != 0) b.blitV(at - 1, i, 1, left);
            return f - fixed_half;
        },
        .vertish => {
            b.blitAntiH2(at - 1, i, scaleByCoverage(255 - a, cov), scaleByCoverage(a, cov));
            return f +% slope - fixed_half;
        },
    }
}

fn drawLine(kind: Kind, b: anytype, start: i32, stop: i32, f_: i32, slope: i32) i32 {
    var f = f_ + fixed_half;
    switch (kind) {
        .hline => {
            const at = fixedFloorToInt(f);
            const a: u8 = @intCast(fixedToAlpha(f));
            if (a != 0) b.blitAntiRun(start, at, stop - start, a);
            if (255 - a != 0) b.blitAntiRun(start, at - 1, stop - start, 255 - a);
        },
        .vline => {
            const at = fixedFloorToInt(f);
            const a: u8 = @intCast(fixedToAlpha(f));
            if (a != 0) b.blitV(at, start, stop - start, a);
            if (255 - a != 0) b.blitV(at - 1, start, stop - start, 255 - a);
        },
        .horish, .vertish => {
            var i = start;
            while (true) {
                const at = fixedFloorToInt(f);
                const a: u8 = @intCast(fixedToAlpha(f));
                if (kind == .horish) b.blitAntiV2(i, at - 1, 255 - a, a) else b.blitAntiH2(at - 1, i, 255 - a, a);
                f +%= slope;
                i += 1;
                if (i >= stop) break;
            }
        },
    }
    return f - fixed_half;
}

/// do_anti_hairline: a line between two FDot6 points, within `clip_`.
fn antiHairline(x0_: i32, y0_: i32, x1_: i32, y1_: i32, clip_: ?IRect, sink: anytype) void {
    var x0 = x0_;
    var y0 = y0_;
    var x1 = x1_;
    var y1 = y1_;
    // Integer NaN (a huge float made an int) can't be drawn.
    const bad = std.math.minInt(i32);
    if (x0 == bad or y0 == bad or x1 == bad or y1 == bad) return;

    if (@abs(x1 - x0) > 511 * 64 or @abs(y1 - y0) > 511 * 64) {
        // Halved, each end shifted separately.
        const hx = (x0 >> 1) + (x1 >> 1);
        const hy = (y0 >> 1) + (y1 >> 1);
        antiHairline(x0, y0, hx, hy, clip_, sink);
        antiHairline(hx, hy, x1, y1, clip_, sink);
        return;
    }

    var clip = clip_;
    var start_cov: i32 = undefined;
    var stop_cov: i32 = undefined;
    var istart: i32 = undefined;
    var istop: i32 = undefined;
    var fstart: i32 = undefined;
    var slope: i32 = undefined;
    var kind: Kind = undefined;

    if (@abs(x1 - x0) > @abs(y1 - y0)) {
        // Mostly horizontal, left to right.
        if (x0 > x1) {
            std.mem.swap(i32, &x0, &x1);
            std.mem.swap(i32, &y0, &y1);
        }
        istart = fdot6Floor(x0);
        istop = fdot6Ceil(x1);
        if (y0 == y1) {
            slope = 0;
            kind = .hline;
            fstart = fdot6ToFixed(y0);
        } else {
            slope = fastFixDiv(y1 - y0, x1 - x0);
            // The y at the center of the first pixel.
            const dx_to_center = fdot6_half - fd6Frac(x0);
            fstart = fdot6ToFixed(y0) +% ((slope *% dx_to_center + fdot6_half) >> 6);
            kind = .horish;
        }
        if (istop - istart == 1) {
            start_cov = x1 - x0;
            stop_cov = 0;
        } else {
            start_cov = fdot6_one - fd6Frac(x0);
            stop_cov = fd6Frac(x1);
        }
        if (clip) |c| {
            if (istart >= c.right or istop <= c.left) return;
            if (istart < c.left) {
                fstart +%= slope *% (c.left - istart);
                istart = c.left;
                start_cov = fdot6_one;
                if (istop - istart == 1) {
                    start_cov = partialPixelCoverage(x1);
                    stop_cov = 0;
                }
            }
            if (istop > c.right) {
                istop = c.right;
                stop_cov = 0;
            }
            if (istart == istop) return;
            // Whether the y values stay inside the clip.
            var top: i32 = undefined;
            var bottom: i32 = undefined;
            if (slope >= 0) {
                top = fixedFloorToInt(fstart - fixed_half);
                bottom = fixedCeilToInt(fstart +% (istop - istart - 1) *% slope +% fixed_half);
            } else {
                bottom = fixedCeilToInt(fstart + fixed_half);
                top = fixedFloorToInt(fstart +% (istop - istart - 1) *% slope -% fixed_half);
            }
            top -= 1;
            bottom += 1;
            if (top >= c.bottom or bottom <= c.top) return;
            if (c.top <= top and c.bottom >= bottom) clip = null;
        }
    } else {
        // Mostly vertical, top to bottom.
        if (y0 > y1) {
            std.mem.swap(i32, &x0, &x1);
            std.mem.swap(i32, &y0, &y1);
        }
        istart = fdot6Floor(y0);
        istop = fdot6Ceil(y1);
        if (x0 == x1) {
            if (y0 == y1) return;
            slope = 0;
            kind = .vline;
            fstart = fdot6ToFixed(x0);
        } else {
            slope = fastFixDiv(x1 - x0, y1 - y0);
            const dy_to_center = fdot6_half - fd6Frac(y0);
            fstart = fdot6ToFixed(x0) +% ((slope *% dy_to_center + fdot6_half) >> 6);
            kind = .vertish;
        }
        if (istop - istart == 1) {
            start_cov = y1 - y0;
            stop_cov = 0;
        } else {
            start_cov = fdot6_one - fd6Frac(y0);
            stop_cov = fd6Frac(y1);
        }
        if (clip) |c| {
            if (istart >= c.bottom or istop <= c.top) return;
            if (istart < c.top) {
                fstart +%= slope *% (c.top - istart);
                istart = c.top;
                start_cov = fdot6_one;
                if (istop - istart == 1) {
                    start_cov = partialPixelCoverage(y1);
                    stop_cov = 0;
                }
            }
            if (istop > c.bottom) {
                istop = c.bottom;
                stop_cov = 0;
            }
            if (istart == istop) return;
            var left: i32 = undefined;
            var right: i32 = undefined;
            if (slope >= 0) {
                left = fixedFloorToInt(fstart - fixed_half);
                right = fixedCeilToInt(fstart +% (istop - istart - 1) *% slope +% fixed_half);
            } else {
                right = fixedCeilToInt(fstart + fixed_half);
                left = fixedFloorToInt(fstart +% (istop - istart - 1) *% slope -% fixed_half);
            }
            left -= 1;
            right += 1;
            if (left >= c.right or right <= c.left) return;
            if (c.left <= left and c.right >= right) clip = null;
        }
    }

    if (clip) |c| {
        var clipped: RectClip(@TypeOf(sink)) = .{ .inner = sink, .clip = c };
        spans(kind, &clipped, istart, istop, fstart, slope, start_cov, stop_cov);
    } else {
        spans(kind, sink, istart, istop, fstart, slope, start_cov, stop_cov);
    }
}

fn spans(kind: Kind, b: anytype, istart_: i32, istop: i32, fstart_: i32, slope: i32, start_cov: i32, stop_cov: i32) void {
    var istart = istart_;
    var fstart = drawCap(kind, b, istart, fstart_, slope, start_cov);
    istart += 1;
    const full = istop - istart - @intFromBool(stop_cov > 0);
    if (full > 0) fstart = drawLine(kind, b, istart, istart + full, fstart, slope);
    if (stop_cov > 0) _ = drawCap(kind, b, istop - 1, fstart, slope, stop_cov);
}

// Line clipping (SkLineClipper::IntersectLine) ------------------------------

fn pinUnsorted(value: f64, limit0_: f64, limit1_: f64) f64 {
    var limit0 = limit0_;
    var limit1 = limit1_;
    if (limit1 < limit0) std.mem.swap(f64, &limit0, &limit1);
    return std.math.clamp(value, limit0, limit1);
}

fn sectWithHorizontal(src: [2]Point, y: f32) f32 {
    const dy = src[1].y - src[0].y;
    if (@abs(dy) <= skgeom.nearly_zero) return skgeom.midpoint(src[0].x, src[1].x);
    const x0: f64 = src[0].x;
    const y0: f64 = src[0].y;
    const x1: f64 = src[1].x;
    const y1: f64 = src[1].y;
    const result = x0 + (@as(f64, y) - y0) * (x1 - x0) / (y1 - y0);
    return @floatCast(pinUnsorted(result, x0, x1));
}

fn sectWithVertical(src: [2]Point, x: f32) f32 {
    const dx = src[1].x - src[0].x;
    if (@abs(dx) <= skgeom.nearly_zero) return skgeom.midpoint(src[0].y, src[1].y);
    const x0: f64 = src[0].x;
    const y0: f64 = src[0].y;
    const x1: f64 = src[1].x;
    const y1: f64 = src[1].y;
    return @floatCast(y0 + (@as(f64, x) - x0) * (y1 - y0) / (x1 - x0));
}

fn nestedLt(a: f32, b: f32, dim: f32) bool {
    return a <= b and (a < b or dim > 0);
}

fn intersectLine(src: [2]Point, clip: Rect) ?[2]Point {
    const bounds = Rect.bounds(&src);
    if (clip.left <= bounds.left and clip.top <= bounds.top and clip.right >= bounds.right and clip.bottom >= bounds.bottom) return src;
    if (nestedLt(bounds.right, clip.left, bounds.width()) or
        nestedLt(clip.right, bounds.left, bounds.width()) or
        nestedLt(bounds.bottom, clip.top, bounds.height()) or
        nestedLt(clip.bottom, bounds.top, bounds.height())) return null;

    var tmp = src;
    var index0: usize = if (src[0].y < src[1].y) 0 else 1;
    var index1: usize = 1 - index0;
    if (tmp[index0].y < clip.top) tmp[index0] = .{ .x = sectWithHorizontal(src, clip.top), .y = clip.top };
    if (tmp[index1].y > clip.bottom) tmp[index1] = .{ .x = sectWithHorizontal(src, clip.bottom), .y = clip.bottom };

    index0 = if (tmp[0].x < tmp[1].x) 0 else 1;
    index1 = 1 - index0;
    if (tmp[index1].x <= clip.left or tmp[index0].x >= clip.right) {
        // Unless vertical and on the clip's edge.
        if (tmp[0].x != tmp[1].x or tmp[0].x < clip.left or tmp[0].x > clip.right) return null;
    }
    if (tmp[index0].x < clip.left) tmp[index0] = .{ .x = clip.left, .y = sectWithVertical(tmp, clip.left) };
    if (tmp[index1].x > clip.right) tmp[index1] = .{ .x = clip.right, .y = sectWithVertical(tmp, clip.right) };
    return tmp;
}

/// SkScan::AntiHairLineRgn: the polyline `pts`, within `clip` (a rect
/// region) when there is one.
fn antiHairLines(pts: []const Point, clip: ?IRect, sink: anytype) void {
    if (pts.len < 2) return;
    if (clip) |c| if (c.isEmpty()) return;
    const max: f32 = 32767;
    const fixed_bounds: Rect = .{ .left = -max, .top = -max, .right = max, .bottom = max };
    // Outset a whole pixel: a hairline reaches half a pixel past its ends.
    const clip_bounds: Rect = if (clip) |c| .{
        .left = @as(f32, @floatFromInt(c.left)) - 1,
        .top = @as(f32, @floatFromInt(c.top)) - 1,
        .right = @as(f32, @floatFromInt(c.right)) + 1,
        .bottom = @as(f32, @floatFromInt(c.bottom)) + 1,
    } else undefined;

    for (0..pts.len - 1) |i| {
        if (!pts[i].isFinite() or !pts[i + 1].isFinite()) continue;
        var seg = intersectLine(.{ pts[i], pts[i + 1] }, fixed_bounds) orelse continue;
        if (clip != null) seg = intersectLine(seg, clip_bounds) orelse continue;
        const x0 = toFDot6(seg[0].x);
        const y0 = toFDot6(seg[0].y);
        const x1 = toFDot6(seg[1].x);
        const y1 = toFDot6(seg[1].y);
        if (clip) |c| {
            const ir: IRect = .{
                .left = fdot6Floor(@min(x0, x1)) - 1,
                .top = fdot6Floor(@min(y0, y1)) - 1,
                .right = fdot6Ceil(@max(x0, x1)) + 1,
                .bottom = fdot6Ceil(@max(y0, y1)) + 1,
            };
            if (!c.intersects(ir)) continue;
            if (!c.contains(ir)) {
                antiHairline(x0, y0, x1, y1, c.intersect(ir), sink);
                continue;
            }
        }
        antiHairline(x0, y0, x1, y1, null, sink);
    }
}

// Curves ----------------------------------------------------------------

const max_cubic_level = 9;
const max_quad_level = 5;

fn ceilToU32(x: f32) u32 {
    const c = @ceil(x);
    if (!(c >= 0)) return 0;
    if (c >= 2147483647.0) return 2147483647;
    return @intFromFloat(c);
}

fn quadLevel(pts: [3]Point) u5 {
    // The control point's distance from the chord's middle, in whole
    // pixels by the cheap length.
    const dx = @abs((pts[0].x + pts[2].x) / 2 - pts[1].x);
    const dy = @abs((pts[0].y + pts[2].y) / 2 - pts[1].y);
    const idx = ceilToU32(dx);
    const idy = ceilToU32(dy);
    const d: u32 = if (idx > idy) idx + (idy >> 1) else idy + (idx >> 1);
    // Each subdivision brings a quad 4x closer to its chord.
    const level: u32 = (33 - @as(u32, @clz(d))) >> 1;
    return @intCast(@min(level, max_quad_level));
}

fn hairQuad(pts: [3]Point, clip: ?IRect, level: u5, sink: anytype) void {
    const lines: u32 = @as(u32, 1) << level;
    const dt: f32 = 1.0 / @as(f32, @floatFromInt(lines));
    // p(t) = At^2 + Bt + C.
    const cx = pts[0].x;
    const cy = pts[0].y;
    const bx = (pts[1].x - cx) * 2;
    const by = (pts[1].y - cy) * 2;
    const ax = pts[2].x - pts[1].x * 2 + cx;
    const ay = pts[2].y - pts[1].y * 2 + cy;
    var tmp: [(1 << max_quad_level) + 1]Point = undefined;
    tmp[0] = pts[0];
    var t: f32 = 0;
    var finite = true;
    for (1..lines) |i| {
        t += dt;
        const p: Point = .{ .x = (ax * t + bx) * t + cx, .y = (ay * t + by) * t + cy };
        finite = finite and p.isFinite();
        tmp[i] = p;
    }
    if (!finite) return;
    tmp[lines] = pts[2];
    antiHairLines(tmp[0 .. lines + 1], clip, sink);
}

fn cubicSegs(pts: [4]Point) u32 {
    const one_third: f32 = 1.0 / 3.0;
    const two_third: f32 = 2.0 / 3.0;
    const p13x = one_third * pts[3].x + two_third * pts[0].x;
    const p13y = one_third * pts[3].y + two_third * pts[0].y;
    const p23x = one_third * pts[0].x + two_third * pts[3].x;
    const p23y = one_third * pts[0].y + two_third * pts[3].y;
    const diff = @max(@max(@abs(pts[1].x - p13x), @abs(pts[2].x - p23x)), @max(@abs(pts[1].y - p13y), @abs(pts[2].y - p23y)));
    var tol: f32 = 1.0 / 8.0;
    for (0..max_cubic_level) |i| {
        if (diff < tol) return @as(u32, 1) << @intCast(i);
        tol *= 4;
    }
    return 1 << max_cubic_level;
}

fn hairCubic(pts: [4]Point, clip: ?IRect, sink: anytype) void {
    const lines = cubicSegs(pts);
    if (lines == 1) return antiHairLines(&.{ pts[0], pts[3] }, clip, sink);
    // p(t) = ((At + B)t + C)t + D.
    const ax = pts[3].x + 3 * (pts[1].x - pts[2].x) - pts[0].x;
    const ay = pts[3].y + 3 * (pts[1].y - pts[2].y) - pts[0].y;
    const bx = 3 * (pts[2].x - pts[1].x * 2 + pts[0].x);
    const by = 3 * (pts[2].y - pts[1].y * 2 + pts[0].y);
    const cx = 3 * (pts[1].x - pts[0].x);
    const cy = 3 * (pts[1].y - pts[0].y);
    const dx = pts[0].x;
    const dy = pts[0].y;
    const dt: f32 = 1.0 / @as(f32, @floatFromInt(lines));
    var tmp: [(1 << max_cubic_level) + 1]Point = undefined;
    tmp[0] = pts[0];
    var t: f32 = 0;
    var finite = true;
    for (1..lines) |i| {
        t += dt;
        const p: Point = .{ .x = ((ax * t + bx) * t + cx) * t + dx, .y = ((ay * t + by) * t + cy) * t + dy };
        finite = finite and p.isFinite();
        tmp[i] = p;
    }
    if (!finite) return;
    tmp[lines] = pts[3];
    antiHairLines(tmp[0 .. lines + 1], clip, sink);
}

fn dot(a: Point, b: Point) f32 {
    return a.x * b.x + a.y * b.y;
}

fn sub(a: Point, b: Point) Point {
    return .{ .x = a.x - b.x, .y = a.y - b.y };
}

fn lt90(p0: Point, pivot: Point, p2: Point) bool {
    return dot(sub(p0, pivot), sub(p2, pivot)) >= 0;
}

/// quick_cubic_niceness_check: the off-curve points lie within the
/// on-curve ones.
fn niceCubic(pts: [4]Point) bool {
    return lt90(pts[1], pts[0], pts[3]) and lt90(pts[2], pts[0], pts[3]) and
        lt90(pts[1], pts[3], pts[0]) and lt90(pts[2], pts[3], pts[0]);
}

/// formulate_F1DotF2 for one coordinate.
fn f1DotF2(p0: f32, p1: f32, p2: f32, p3: f32) [4]f32 {
    const a = p1 - p0;
    const b = p2 - 2 * p1 + p0;
    const c = p3 + 3 * (p1 - p2) - p0;
    return .{ c * c, 3 * b * c, 2 * b * b + c * a, a * b };
}

/// solve_cubic_poly: the roots in [0, 1], sorted, without duplicates.
fn solveCubic(coeff: [4]f32, roots: *[3]f32) usize {
    if (@abs(coeff[0]) <= skgeom.nearly_zero) {
        var two: [2]f32 = undefined;
        const n = skgeom.findUnitQuadRoots(coeff[1], coeff[2], coeff[3], &two);
        @memcpy(roots[0..n], two[0..n]);
        return n;
    }
    const inva = 1 / coeff[0];
    const a = coeff[1] * inva;
    const b = coeff[2] * inva;
    const c = coeff[3] * inva;
    const q = (a * a - b * 3) / 9;
    const r = (2 * a * a * a - 9 * a * b + 27 * c) / 54;
    const q3 = q * q * q;
    const r2_minus_q3 = r * r - q3;
    const adiv3 = a / 3;
    if (r2_minus_q3 < 0) {
        const theta = std.math.acos(std.math.clamp(r / @sqrt(q3), -1.0, 1.0));
        const neg2_root_q = -2 * @sqrt(q);
        roots[0] = std.math.clamp(neg2_root_q * @cos(theta / 3) - adiv3, 0.0, 1.0);
        roots[1] = std.math.clamp(neg2_root_q * @cos((theta + 2 * skgeom.pi) / 3) - adiv3, 0.0, 1.0);
        roots[2] = std.math.clamp(neg2_root_q * @cos((theta - 2 * skgeom.pi) / 3) - adiv3, 0.0, 1.0);
        // bubble_sort, then collaps_duplicates.
        var i: usize = 2;
        while (i > 0) : (i -= 1) {
            var j = i;
            while (j > 0) : (j -= 1) {
                if (roots[j] < roots[j - 1]) std.mem.swap(f32, &roots[j], &roots[j - 1]);
            }
        }
        var count: usize = 3;
        var base: usize = 0;
        var n: usize = 3;
        while (n > 1) : (n -= 1) {
            if (roots[base] == roots[base + 1]) {
                for (1..n) |k| roots[base + k - 1] = roots[base + k];
                count -= 1;
            } else {
                base += 1;
            }
        }
        return count;
    }
    var big_a = @abs(r) + @sqrt(r2_minus_q3);
    big_a = std.math.pow(f32, big_a, 0.3333333);
    if (r > 0) big_a = -big_a;
    if (big_a != 0) big_a += q / big_a;
    roots[0] = std.math.clamp(big_a - adiv3, 0.0, 1.0);
    return 1;
}

/// SkFindCubicMaxCurvature: where the cubic's curvature peaks, in [0, 1].
pub fn findCubicMaxCurvature(src: [4]Point, roots: *[3]f32) usize {
    const cx = f1DotF2(src[0].x, src[1].x, src[2].x, src[3].x);
    const cy = f1DotF2(src[0].y, src[1].y, src[2].y, src[3].y);
    var coeff: [4]f32 = undefined;
    for (&coeff, cx, cy) |*c, x, y| c.* = x + y;
    return solveCubic(coeff, roots);
}

/// SkChopCubicAtMaxCurvature: the cubic cut where its curvature peaks.
/// Returns the number of cubics in `dst` (each 3 points after the last).
fn chopAtMaxCurvature(src: [4]Point, dst: *[13]Point) usize {
    var roots: [3]f32 = undefined;
    const n = findCubicMaxCurvature(src, &roots);
    var ts: [3]f32 = undefined;
    var count: usize = 0;
    for (roots[0..n]) |t| {
        if (0 < t and t < 1) {
            ts[count] = t;
            count += 1;
        }
    }
    skgeom.chopCubicAtValues(src, ts[0..count], dst);
    return count + 1;
}

// Paths -----------------------------------------------------------------

const Cull = struct {
    /// Segments within it need no clip (null: no quick accept).
    inset: ?Rect,
    /// Segments outside it draw nothing.
    outset: Rect,
};

fn overlaps(a: Rect, b: Rect) bool {
    return a.left < b.right and b.left < a.right and a.top < b.bottom and b.top < a.bottom;
}

fn containsRect(outer: Rect, inner: Rect) bool {
    return inner.right <= outer.right and inner.left >= outer.left and inner.bottom <= outer.bottom and inner.top >= outer.top;
}

/// The clip a segment needs, or null when it draws nothing at all.
fn segmentClip(pts: []const Point, clip: ?IRect, cull: ?Cull) ??IRect {
    const c = cull orelse return clip;
    const b = Rect.bounds(pts);
    if (!overlaps(c.outset, b)) return null;
    if (c.inset) |inset| {
        if (containsRect(inset, b)) return @as(?IRect, null);
    }
    return clip;
}

fn hairQuadCulled(pts: [3]Point, clip: ?IRect, cull: ?Cull, level: u5, sink: anytype) void {
    const c = segmentClip(&pts, clip, cull) orelse return;
    hairQuad(pts, c, level, sink);
}

fn hairCubicCulled(pts: [4]Point, clip: ?IRect, cull: ?Cull, sink: anytype) void {
    const c = segmentClip(&pts, clip, cull) orelse return;
    if (niceCubic(pts)) return hairCubic(pts, c, sink);
    var tmp: [13]Point = undefined;
    const count = chopAtMaxCurvature(pts, &tmp);
    for (0..count) |i| hairCubic(tmp[i * 3 ..][0..4].*, c, sink);
}

fn hairConic(pts: [3]Point, w: f32, clip: ?IRect, cull: ?Cull, sink: anytype) void {
    var quads: [65]Point = undefined;
    const count = skgeom.conicToQuads(pts, w, 0.25, &quads);
    for (0..count) |i| {
        const q = quads[i * 2 ..][0..3].*;
        hairQuadCulled(q, clip, cull, quadLevel(q), sink);
    }
}

/// extend_pts: a square or round cap's reach added at an open end, along
/// the end's tangent (the next distinct point's), or sideways when the
/// segment is a point.
fn extendPts(cap: Cap, prev: ?skgeom.Verb, next: ?skgeom.Verb, pts: []Point) void {
    const outset: f32 = if (cap == .square) 0.5 else skgeom.pi / 8;
    const n = pts.len;
    if (prev == .move) {
        var ctrl: usize = 0;
        var controls = n - 1;
        var tangent: Point = undefined;
        while (true) {
            ctrl += 1;
            tangent = sub(pts[0], pts[ctrl]);
            if (!(tangent.x == 0 and tangent.y == 0)) break;
            controls -= 1;
            if (controls == 0) break;
        }
        if (tangent.x == 0 and tangent.y == 0) {
            tangent = .{ .x = 1, .y = 0 };
            controls = n - 1;
        } else {
            tangent = skgeom.setLength(tangent, 1);
        }
        var first: usize = 0;
        while (true) {
            pts[first].x += tangent.x * outset;
            pts[first].y += tangent.y * outset;
            first += 1;
            controls += 1;
            if (controls >= n) break;
        }
    }
    if (next == null or next.? == .move or next.? == .close) {
        var ctrl: usize = n - 1;
        var controls = n - 1;
        var tangent: Point = undefined;
        while (true) {
            ctrl -= 1;
            tangent = sub(pts[n - 1], pts[ctrl]);
            if (!(tangent.x == 0 and tangent.y == 0)) break;
            controls -= 1;
            if (controls == 0) break;
        }
        if (tangent.x == 0 and tangent.y == 0) {
            tangent = .{ .x = -1, .y = 0 };
            controls = n - 1;
        } else {
            tangent = skgeom.setLength(tangent, 1);
        }
        var last: usize = n - 1;
        while (true) {
            pts[last].x += tangent.x * outset;
            pts[last].y += tangent.y * outset;
            controls += 1;
            if (controls >= n) break;
            last -= 1;
        }
    }
}

fn allEqual(pts: []const Point) bool {
    for (pts[1..]) |p| {
        if (!p.eql(pts[0])) return false;
    }
    return true;
}

/// is_next_contour_closed: whether the contour the move at `verb_index`
/// starts ends in a close.
fn nextContourClosed(verbs: []const skgeom.Verb, verb_index: usize) bool {
    for (verbs[verb_index + 1 ..]) |v| switch (v) {
        .close => return true,
        .move => return false,
        else => {},
    };
    return false;
}

fn roundOut(r: Rect) IRect {
    return .{
        .left = saturate(@floor(r.left)),
        .top = saturate(@floor(r.top)),
        .right = saturate(@ceil(r.right)),
        .bottom = saturate(@ceil(r.bottom)),
    };
}

fn saturate(v: f32) i32 {
    if (std.math.isNan(v)) return 0;
    if (v >= 2147483520.0) return std.math.maxInt(i32);
    if (v <= -2147483520.0) return std.math.minInt(i32);
    return @intFromFloat(v);
}

/// SkScan::AntiHair{,Square,Round}Path (hair_path): `path`, in device
/// space, into `sink`, within `clip`, the device clip's bounds;
/// `clip_is_rect` is whether the clip is all of them.
pub fn drawPath(path: skgeom.Path, cap: Cap, clip: IRect, clip_is_rect: bool, sink: anytype) void {
    if (path.verbs.len == 0 or path.points.len == 0) return;
    for (path.points) |p| if (!p.isFinite()) return;

    // Whether the path needs the clip, and the rects that cull segments.
    var seg_clip: ?IRect = null;
    var cull: ?Cull = null;
    {
        const cap_out: i32 = if (cap == .butt) 1 else 2;
        const b = roundOut(Rect.bounds(path.points));
        const ib: IRect = .{ .left = b.left -| cap_out, .top = b.top -| cap_out, .right = b.right +| cap_out, .bottom = b.bottom +| cap_out };
        if (clip.isEmpty() or !clip.intersects(ib)) return;
        if (!(clip_is_rect and clip.contains(ib))) {
            seg_clip = clip;
            const cb: Rect = .{
                .left = @floatFromInt(clip.left),
                .top = @floatFromInt(clip.top),
                .right = @floatFromInt(clip.right),
                .bottom = @floatFromInt(clip.bottom),
            };
            var inset: Rect = .{ .left = cb.left + 1, .top = cb.top + 1, .right = cb.right - 1, .bottom = cb.bottom - 1 };
            if (inset.left > inset.right or inset.top > inset.bottom) inset = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
            cull = .{
                .inset = if (clip_is_rect) inset else null,
                .outset = .{ .left = cb.left - 1, .top = cb.top - 1, .right = cb.right + 1, .bottom = cb.bottom + 1 },
            };
        }
    }
    var guard: Guard(@TypeOf(sink)) = .{ .inner = sink, .bounds = clip };
    const out = &guard;

    const butt = cap == .butt;
    var pts: [4]Point = undefined;
    var first_pt: Point = path.points[0];
    var last_pt: Point = path.points[0];
    var closed = false;
    var prev: ?skgeom.Verb = null;
    var pi: usize = 0;
    var wi: usize = 0;
    const verbs = path.verbs;
    for (verbs, 0..) |verb, vi| {
        const next: ?skgeom.Verb = if (vi + 1 < verbs.len) verbs[vi + 1] else null;
        const n_pts: usize = switch (verb) {
            .move => 0,
            .line => 2,
            .quad, .conic => 3,
            .cubic => 4,
            .close => 2,
        };
        switch (verb) {
            .move => {
                first_pt = path.points[pi];
                last_pt = first_pt;
                pi += 1;
                closed = !butt and nextContourClosed(verbs, vi);
            },
            .line, .quad, .conic, .cubic => {
                // The segment's points, starting at the one before.
                const added = skgeom.ptsInVerb(verb);
                @memcpy(pts[0..n_pts], path.points[pi - 1 ..][0..n_pts]);
                pi += added;
                const seg = pts[0..n_pts];
                if (!butt and (!closed or allEqual(seg))) extendPts(cap, prev, next, seg);
                switch (verb) {
                    .line => antiHairLines(seg, seg_clip, out),
                    .quad => hairQuadCulled(pts[0..3].*, seg_clip, cull, quadLevel(pts[0..3].*), out),
                    .conic => {
                        hairConic(pts[0..3].*, path.weights[wi], seg_clip, cull, out);
                        wi += 1;
                    },
                    .cubic => hairCubicCulled(pts, seg_clip, cull, out),
                    else => unreachable,
                }
                last_pt = seg[n_pts - 1];
            },
            .close => {
                pts[0] = last_pt;
                pts[1] = first_pt;
                if (!butt and prev == .move) extendPts(cap, prev, next, pts[0..2]);
                antiHairLines(pts[0..2], seg_clip, out);
            },
        }
        if (!butt) {
            if (prev == .move and (verb == .line or verb == .quad or verb == .conic or verb == .cubic)) {
                // The curve moved the first point: close to it instead.
                first_pt = pts[0];
            }
            prev = verb;
        }
    }
}

const testing = std.testing;

const TestSink = struct {
    width: i32,
    height: i32,
    px: []u8,

    fn at(self: *TestSink, x: i32, y: i32) *u8 {
        std.debug.assert(x >= 0 and y >= 0 and x < self.width and y < self.height);
        return &self.px[@intCast(y * self.width + x)];
    }

    fn blend(self: *TestSink, x: i32, y: i32, a: u8) void {
        const m = self.at(x, y);
        const prod: u32 = @as(u32, 255 - a) * m.* + 128;
        m.* = a + @as(u8, @intCast((prod * 257) >> 16));
    }

    pub fn blitAntiRun(self: *TestSink, x: i32, y: i32, w: i32, a: u8) void {
        var i: i32 = 0;
        while (i < w) : (i += 1) self.blend(x + i, y, a);
    }
    pub fn blitV(self: *TestSink, x: i32, y: i32, h: i32, a: u8) void {
        var i: i32 = 0;
        while (i < h) : (i += 1) self.blend(x, y + i, a);
    }
    pub fn blitAntiH2(self: *TestSink, x: i32, y: i32, a0: u8, a1: u8) void {
        self.blend(x, y, a0);
        self.blend(x + 1, y, a1);
    }
    pub fn blitAntiV2(self: *TestSink, x: i32, y: i32, a0: u8, a1: u8) void {
        self.blend(x, y, a0);
        self.blend(x, y + 1, a1);
    }
};

test "hairline: a thin stroke is a hairline with its alpha scaled" {
    const m: skgeom.Matrix = .{ .sx = 0.384, .sy = 0.384 };
    const cov = coverage(1, m).?;
    try testing.expectEqual(@as(f32, 0.384), cov);
    // (int)(0.384 * 256) is 98: 255 * 98 >> 8.
    try testing.expectEqual(@as(u8, 97), scaleAlpha(255, cov));
    try testing.expectEqual(@as(u8, 255), scaleAlpha(255, 1));
    try testing.expect(coverage(3, m) == null);
}

test "hairline: a horizontal line splits over two rows" {
    var buf: [8 * 8]u8 = @splat(0);
    var sink: TestSink = .{ .width = 8, .height = 8, .px = &buf };
    const verbs = [_]skgeom.Verb{ .move, .line };
    const points = [_]Point{ .{ .x = 1, .y = 4 }, .{ .x = 7, .y = 4 } };
    drawPath(.{ .verbs = &verbs, .points = &points, .weights = &.{} }, .butt, .{ .left = 0, .top = 0, .right = 8, .bottom = 8 }, true, &sink);
    // On a row boundary: half the line in each row (fy + 1/2 is 4.5).
    try testing.expectEqual(@as(u8, 128), buf[4 * 8 + 3]);
    try testing.expectEqual(@as(u8, 127), buf[3 * 8 + 3]);
    try testing.expectEqual(@as(u8, 0), buf[5 * 8 + 3]);
    try testing.expectEqual(@as(u8, 0), buf[4 * 8 + 0]);
}

test "hairline: a curve past the clip stays inside it" {
    var buf: [8 * 8]u8 = @splat(0);
    var sink: TestSink = .{ .width = 8, .height = 8, .px = &buf };
    const verbs = [_]skgeom.Verb{ .move, .cubic };
    const points = [_]Point{ .{ .x = -3, .y = 1 }, .{ .x = 4, .y = -6 }, .{ .x = 12, .y = 14 }, .{ .x = 3, .y = 9 } };
    drawPath(.{ .verbs = &verbs, .points = &points, .weights = &.{} }, .round, .{ .left = 0, .top = 0, .right = 8, .bottom = 8 }, true, &sink);
    var any = false;
    for (buf) |v| any = any or v != 0;
    try testing.expect(any);
}
