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

//! Gradients as Skia's raster pipeline shades them (SkGradientBaseShader
//! and its linear, two-point conical and sweep kinds), in single precision
//! and stage by stage, so that the rounding comes out the same: the matrix
//! to the gradient's unit space, the position there, the color between two
//! stops as t * scale + bias, premultiplied.

const std = @import("std");

const colorspace = @import("colorspace.zig");
const skgeom = @import("skgeom.zig");

const ColorSpace = colorspace.ColorSpace;
const Allocator = std.mem.Allocator;
const Matrix = skgeom.Matrix;
const Point = skgeom.Point;

pub const Stop = struct {
    offset: f32,
    /// Unpremultiplied sRGB, past 0..1 for a color outside the gamut.
    color: [4]f32,
    /// Whether the color has one of the old syntaxes (rgb, hsl, names).
    legacy: bool = true,
};

pub const Kind = union(enum) {
    linear: struct { x0: f64, y0: f64, x1: f64, y1: f64 },
    radial: struct { x0: f64, y0: f64, r0: f64, x1: f64, y1: f64, r1: f64 },
    conic: struct { angle: f64, x: f64, y: f64 },
};

/// What is past the ends (Skia's tile modes).
pub const Spread = enum { pad, reflect, repeat };

/// A fused multiply-add, as the AVX2 build of the pipeline has it.
pub inline fn mad(a: f32, b: f32, c: f32) f32 {
    // The product is exact in double precision; rounding the sum twice
    // differs from once in a case no color gets near.
    return @floatCast(@as(f64, a) * @as(f64, b) + @as(f64, c));
}

const nearly_zero = skgeom.nearly_zero;
/// Gradients' kDegenerateThreshold.
const degenerate_threshold: f32 = 1.0 / 32768.0;

fn nearlyZero(v: f32) bool {
    return @abs(v) <= nearly_zero;
}

/// A gradient set up for one draw.
pub const Shader = struct {
    matrix: Matrix,
    position: Position,
    /// Whether positions are held to 0..1 (evenly spaced stops).
    clamps: bool,
    spread: Spread = .pad,
    /// For each interval: t0, and the color as scale and bias.
    intervals: []const Interval,
    lookup: enum { two, even, positions },
    is_opaque: bool,
    /// The canvas' space, where the colors go once interpolated.
    space: ColorSpace = .srgb,
    /// CSS Color 4 colors mix in Oklab, any others in sRGB.
    oklab: bool = false,

    const Position = union(enum) {
        linear,
        radius,
        /// Two circles with one center: t = r * scale + bias.
        rings: struct { scale: f32, bias: f32 },
        strip: f32,
        focal: Focal,
        sweep,
    };

    const Focal = struct {
        inv_r1: f32,
        x: f32,
        on_circle: bool,
        well_behaved: bool,
        smaller: bool,
        negate: bool,
        natively: bool,
        swapped: bool,
    };

    const Interval = struct { t: f32 = 0, scale: [4]f32 = @splat(0), bias: [4]f32 };

    /// Null for a gradient that paints nothing: no stops, no extent, or a
    /// singular matrix. `stops` are sorted by offset.
    pub fn init(allocator: Allocator, kind: Kind, stops_: []const Stop, space: ColorSpace, ctm: Matrix) !?Shader {
        if (stops_.len == 0) return null;
        var self: Shader = undefined;
        const stops = try allocator.dupe(Stop, stops_);
        self.space = space;
        self.spread = .pad;
        self.oklab = for (stops) |s| {
            if (!s.legacy) break true;
        } else false;
        if (self.oklab) {
            for (stops) |*s| s.color[0..3].* = colorspace.srgbToOklab(s.color[0..3].*);
        }
        var local: Matrix = .{};
        const unit = (switch (kind) {
            .linear => |l| self.linear(point(l.x0, l.y0), point(l.x1, l.y1)),
            .radial => |r| self.conical(point(r.x0, r.y0), f(r.r0), point(r.x1, r.y1), f(r.r1)),
            .conic => |c| blk: {
                self.position = .sweep;
                // Blink counts from the y axis, Skia from the x axis.
                const degrees = f(c.angle * (180.0 / std.math.pi) + 90) - 90;
                const center = point(c.x, c.y);
                if (degrees != 0) local = rotateAbout(degrees, center);
                break :blk Matrix{ .tx = -center.x, .ty = -center.y };
            },
        }) orelse return null;
        const inverse = concat(ctm, local).invert() orelse return null;
        self.matrix = concat(unit, inverse);
        try self.setStops(allocator, stops);
        return self;
    }

    fn f(v: f64) f32 {
        return @floatCast(std.math.clamp(v, -std.math.floatMax(f32), std.math.floatMax(f32)));
    }

    fn point(x: f64, y: f64) Point {
        return .{ .x = f(x), .y = f(y) };
    }

    fn concat(a: Matrix, b: Matrix) Matrix {
        if (a.isIdentity()) return b;
        if (b.isIdentity()) return a;
        return a.concat(b);
    }

    fn rotateAbout(degrees: f32, p: Point) Matrix {
        const r = Matrix.rotate(degrees);
        const sin = r.ky;
        const cos = r.sx;
        const rest = 1 - cos;
        return .{ .sx = cos, .kx = -sin, .tx = sin * p.y + rest * p.x, .ky = sin, .sy = cos, .ty = -sin * p.x + rest * p.y };
    }

    fn scaleBy(sx: f32, sy: f32) Matrix {
        return .{ .sx = sx, .sy = sy };
    }

    /// SkMatrix::postTranslate.
    fn moved(m: Matrix, x: f32, y: f32) Matrix {
        var r = m;
        r.tx += x;
        r.ty += y;
        return r;
    }

    fn length(v: Point) f32 {
        return @sqrt(v.x * v.x + v.y * v.y);
    }

    /// pts_to_unit_matrix.
    fn linear(self: *Shader, a: Point, b: Point) ?Matrix {
        self.position = .linear;
        var v: Point = .{ .x = b.x - a.x, .y = b.y - a.y };
        const mag = length(v);
        if (mag == 0) return null;
        const inv = 1 / mag;
        v = .{ .x = v.x * inv, .y = v.y * inv };
        const sin = -v.y;
        const cos = v.x;
        const rest = 1 - cos;
        const m: Matrix = .{ .sx = cos, .kx = -sin, .tx = sin * a.y + rest * a.x, .ky = sin, .sy = cos, .ty = -sin * a.x + rest * a.y };
        return concat(scaleBy(inv, inv), moved(m, -a.x, -a.y));
    }

    /// SkConicalGradient.
    fn conical(self: *Shader, c0: Point, r0: f32, c1: Point, r1: f32) ?Matrix {
        const apart = length(.{ .x = c0.x - c1.x, .y = c0.y - c1.y });
        if (apart <= degenerate_threshold) {
            if (@abs(r0 - r1) <= degenerate_threshold) return null;
            if (r0 <= degenerate_threshold) {
                self.position = .radius;
                const inv = 1 / r1;
                return concat(scaleBy(inv, inv), .{ .tx = -c0.x, .ty = -c0.y });
            }
            const far = @max(r0, r1);
            const dr = r1 - r0;
            self.position = .{ .rings = .{ .scale = far / dr, .bias = -r0 / dr } };
            return concat(scaleBy(1 / far, 1 / far), .{ .tx = -c1.x, .ty = -c1.y });
        }
        var m = polyToPoly(.{ c0, c1 }) orelse return null;
        if (nearlyZero(r0 - r1)) {
            const r = r0 / apart;
            self.position = .{ .strip = r * r };
            return m;
        }
        // FocalData::set.
        var ra = r0 / apart;
        var rb = r1 / apart;
        var focal: Focal = undefined;
        focal.swapped = false;
        focal.x = ra / (ra - rb);
        if (nearlyZero(focal.x - 1)) {
            m = concat(scaleBy(-1, 1), moved(m, -1, 0));
            std.mem.swap(f32, &ra, &rb);
            focal.x = 0;
            focal.swapped = true;
        }
        const to_focal = polyToPoly(.{ .{ .x = focal.x, .y = 0 }, .{ .x = 1, .y = 0 } }) orelse return null;
        m = concat(to_focal, m);
        const radius = rb / @abs(1 - focal.x);
        focal.on_circle = nearlyZero(1 - radius);
        focal.well_behaved = !focal.on_circle and radius > 1;
        focal.natively = nearlyZero(focal.x);
        focal.negate = 1 - focal.x < 0;
        focal.smaller = focal.swapped or focal.negate;
        focal.inv_r1 = 1 / radius;
        self.position = .{ .focal = focal };
        const d = radius * radius - 1;
        m = concat(if (focal.on_circle) scaleBy(0.5, 0.5) else scaleBy(radius / d, 1 / @sqrt(@abs(d))), m);
        const rest = @abs(1 - focal.x);
        return concat(scaleBy(rest, rest), m);
    }

    /// SkMatrix::setPolyToPoly from two points to (0, 0) and (1, 0).
    fn polyToPoly(src: [2]Point) ?Matrix {
        const from: Matrix = .{
            .sx = src[1].y - src[0].y,
            .ky = src[0].x - src[1].x,
            .kx = src[1].x - src[0].x,
            .sy = src[1].y - src[0].y,
            .tx = src[0].x,
            .ty = src[0].y,
        };
        const to: Matrix = .{ .sx = 0, .ky = -1, .kx = 1, .sy = 0 };
        return concat(to, from.invert() orelse return null);
    }

    fn setStops(self: *Shader, allocator: Allocator, stops_: []const Stop) !void {
        // Blink adds the ends that are missing.
        const all = try allocator.alloc(Stop, stops_.len + 2);
        var n: usize = 0;
        if (stops_[0].offset > 0) {
            all[0] = .{ .offset = 0, .color = stops_[0].color };
            n = 1;
        }
        @memcpy(all[n..][0..stops_.len], stops_);
        n += stops_.len;
        if (all[n - 1].offset < 1 or n == 1) {
            all[n] = .{ .offset = 1, .color = all[n - 1].color };
            n += 1;
        }
        var stops = all[0..n];
        self.is_opaque = true;
        for (stops) |s| {
            if (s.color[3] != 1) self.is_opaque = false;
        }
        if (n == 3) {
            // ColorStopOptimizer.
            const o = [3]f32{ stops[0].offset, stops[1].offset, stops[2].offset };
            if (nearlyZero(o[0]) and nearlyZero(o[1]) and nearlyZero(o[2] - 1)) {
                if (std.meta.eql(stops[0].color, stops[1].color)) stops = stops[1..];
            } else if (nearlyZero(o[0]) and nearlyZero(o[1] - 1) and nearlyZero(o[2] - 1)) {
                if (std.meta.eql(stops[1].color, stops[2].color)) stops = stops[0..2];
            }
        }
        const count = stops.len;
        const step = stops[1].offset - stops[0].offset;
        var even = true;
        for (stops[1..], stops[0 .. count - 1]) |b, a| {
            if (!nearlyZero(step - (b.offset - a.offset))) even = false;
        }
        self.clamps = even;
        if (even and count == 2) {
            self.lookup = .two;
            const one = try allocator.alloc(Interval, 1);
            one[0] = .{ .bias = stops[0].color };
            for (0..4) |k| one[0].scale[k] = stops[1].color[k] - stops[0].color[k];
            self.intervals = one;
            return;
        }
        const out = try allocator.alloc(Interval, count + 2);
        if (even) {
            self.lookup = .even;
            const gaps: f32 = @floatFromInt(count - 1);
            for (0..count - 1) |i| {
                out[i] = .{ .bias = undefined };
                for (0..4) |k| {
                    const c = stops[i].color[k];
                    const s = (stops[i + 1].color[k] - c) * gaps;
                    out[i].scale[k] = s;
                    out[i].bias[k] = c - s * (@as(f32, @floatFromInt(i)) / gaps);
                }
            }
            out[count - 1] = .{ .bias = stops[count - 1].color };
            self.intervals = out[0..count];
            return;
        }
        self.lookup = .positions;
        // Without the ends Skia's or Blink's constructor put in.
        var first: usize = 0;
        var last = count - 1;
        if (count > 2) {
            if (std.meta.eql(stops[0].color, stops[1].color)) first = 1;
            if (std.meta.eql(stops[count - 2].color, stops[count - 1].color)) last = count - 2;
        }
        var len: usize = 0;
        out[len] = .{ .bias = stops[first].color };
        len += 1;
        var t = stops[first].offset;
        var i = first;
        while (i < last) : (i += 1) {
            const next = stops[i + 1].offset;
            if (t < next) {
                const k_scale = 1 / (next - t);
                if (std.math.isFinite(k_scale)) {
                    out[len] = .{ .t = t, .bias = undefined };
                    for (0..4) |k| {
                        const c = stops[i].color[k];
                        const s = (stops[i + 1].color[k] - c) * k_scale;
                        out[len].scale[k] = s;
                        out[len].bias[k] = c - s * t;
                    }
                    len += 1;
                }
            }
            t = next;
        }
        out[len] = .{ .t = t, .bias = stops[last].color };
        self.intervals = out[0 .. len + 1];
    }

    /// The color, premultiplied, at a device point.
    pub fn at(self: *const Shader, px: f32, py: f32) [4]f32 {
        const m = &self.matrix;
        var x = px;
        var y = py;
        if (m.kx != 0 or m.ky != 0) {
            x = mad(px, m.sx, mad(py, m.kx, m.tx));
            y = mad(px, m.ky, mad(py, m.sy, m.ty));
        } else {
            x = mad(px, m.sx, m.tx);
            y = mad(py, m.sy, m.ty);
        }
        var t: f32 = undefined;
        var painted = true;
        switch (self.position) {
            .linear => t = x,
            .radius => t = @sqrt(mad(x, x, y * y)),
            .rings => |r| t = mad(@sqrt(mad(x, x, y * y)), r.scale, r.bias),
            .strip => |p0| {
                t = x + @sqrt(mad(-y, y, p0));
                if (std.math.isNan(t)) return @splat(0);
            },
            .focal => |*p| {
                t = if (p.on_circle)
                    x + y * y / x
                else if (p.well_behaved)
                    mad(-x, p.inv_r1, @sqrt(mad(x, x, y * y)))
                else if (p.smaller)
                    mad(-x, p.inv_r1, -@sqrt(mad(x, x, -(y * y))))
                else
                    mad(-x, p.inv_r1, @sqrt(mad(x, x, -(y * y))));
                if (!p.well_behaved) painted = t > 0;
                if (p.negate) t = -t;
                if (!p.natively) t += p.x;
                if (p.swapped) t = 1 - t;
            },
            .sweep => t = unitAngle(x, y),
        }
        if (!painted) return @splat(0);
        switch (self.spread) {
            .pad => {},
            .reflect => {
                const u = t - 1;
                t = @min(@max(0, @abs(u - 2 * @floor(u * 0.5) - 1)), 1);
            },
            .repeat => t = @min(@max(0, t - @floor(t)), 1),
        }
        if (self.clamps) t = @min(@max(0, t), 1);
        const interval = switch (self.lookup) {
            .two => &self.intervals[0],
            .even => &self.intervals[@intFromFloat(t * @as(f32, @floatFromInt(self.intervals.len - 1)))],
            .positions => blk: {
                var i: usize = 0;
                while (i + 1 < self.intervals.len and t >= self.intervals[i + 1].t) i += 1;
                break :blk &self.intervals[i];
            },
        };
        var c: [4]f32 = undefined;
        for (0..4) |k| c[k] = mad(t, interval.scale[k], interval.bias[k]);
        c[0..3].* = if (self.oklab) colorspace.oklabTo(self.space, c[0..3].*) else ColorSpace.srgb.convert(self.space, c[0..3].*);
        if (!self.is_opaque) {
            for (0..3) |k| c[k] *= c[3];
        }
        return c;
    }

    /// The xy_to_unit_angle stage: atan2 as a polynomial, in turns.
    fn unitAngle(x: f32, y: f32) f32 {
        const ax = @abs(x);
        const ay = @abs(y);
        const slope = @min(ax, ay) / @max(ax, ay);
        const s = slope * slope;
        var phi = slope * mad(s, mad(s, mad(s, -7.0547382347285747528076171875e-3, 2.476101927459239959716796875e-2), -5.185396969318389892578125e-2), 0.15912117063999176025390625);
        if (ax < ay) phi = 1.0 / 4.0 - phi;
        if (x < 0) phi = 1.0 / 2.0 - phi;
        if (y < 0) phi = 1 - phi;
        return if (std.math.isNan(phi)) 0 else phi;
    }
};

const testing = std.testing;

test "gradient: linear between two stops" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const stops = [_]Stop{
        .{ .offset = 0, .color = .{ 1, 0, 0, 1 } },
        .{ .offset = 1, .color = .{ 0, 0, 1, 1 } },
    };
    const s = (try Shader.init(arena.allocator(), .{ .linear = .{ .x0 = 0, .y0 = 0, .x1 = 10, .y1 = 0 } }, &stops, .srgb, .{})).?;
    try testing.expectEqual([4]f32{ 0.5, 0, 0.5, 1 }, s.at(5, 3));
    try testing.expectEqual([4]f32{ 1, 0, 0, 1 }, s.at(-5, 3));
    try testing.expectEqual(null, try Shader.init(arena.allocator(), .{ .linear = .{ .x0 = 1, .y0 = 1, .x1 = 1, .y1 = 1 } }, &stops, .srgb, .{}));
}

test "gradient: hard stops and two circles" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const stops = [_]Stop{
        .{ .offset = 0.25, .color = .{ 1, 0, 0, 1 } },
        .{ .offset = 0.5, .color = .{ 1, 0, 0, 1 } },
        .{ .offset = 0.5, .color = .{ 0, 1, 0, 1 } },
    };
    const s = (try Shader.init(arena.allocator(), .{ .radial = .{ .x0 = 0, .y0 = 0, .r0 = 0, .x1 = 0, .y1 = 0, .r1 = 8 } }, &stops, .srgb, .{})).?;
    try testing.expectEqual([4]f32{ 1, 0, 0, 1 }, s.at(3, 0));
    try testing.expectEqual([4]f32{ 0, 1, 0, 1 }, s.at(5, 0));
}
