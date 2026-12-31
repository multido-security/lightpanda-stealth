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

//! 2D geometry for the canvas rasterizer: points and affine transforms.

const std = @import("std");

pub const Point = struct {
    x: f64,
    y: f64,

    pub fn add(a: Point, b: Point) Point {
        return .{ .x = a.x + b.x, .y = a.y + b.y };
    }

    pub fn sub(a: Point, b: Point) Point {
        return .{ .x = a.x - b.x, .y = a.y - b.y };
    }

    pub fn scale(a: Point, s: f64) Point {
        return .{ .x = a.x * s, .y = a.y * s };
    }

    pub fn dot(a: Point, b: Point) f64 {
        return a.x * b.x + a.y * b.y;
    }

    pub fn cross(a: Point, b: Point) f64 {
        return a.x * b.y - a.y * b.x;
    }

    pub fn length(a: Point) f64 {
        return @sqrt(a.x * a.x + a.y * a.y);
    }

    pub fn eql(a: Point, b: Point) bool {
        return a.x == b.x and a.y == b.y;
    }

    pub fn lerp(a: Point, b: Point, t: f64) Point {
        return .{ .x = a.x + (b.x - a.x) * t, .y = a.y + (b.y - a.y) * t };
    }

    /// Rounded to single precision.
    pub fn round32(a: Point) Point {
        return .{ .x = @as(f32, @floatCast(a.x)), .y = @as(f32, @floatCast(a.y)) };
    }

    pub fn isFinite(a: Point) bool {
        return std.math.isFinite(a.x) and std.math.isFinite(a.y);
    }
};

/// The canvas matrix [a c e; b d f; 0 0 1]: a point maps to
/// (a*x + c*y + e, b*x + d*y + f).
pub const Transform = struct {
    a: f64 = 1,
    b: f64 = 0,
    c: f64 = 0,
    d: f64 = 1,
    e: f64 = 0,
    f: f64 = 0,

    pub const identity: Transform = .{};

    /// Whether it only moves, by whole units.
    pub fn isWholeMove(t: Transform) bool {
        return t.a == 1 and t.d == 1 and t.b == 0 and t.c == 0 and t.e == @floor(t.e) and t.f == @floor(t.f);
    }

    pub fn apply(t: Transform, p: Point) Point {
        return .{ .x = t.a * p.x + t.c * p.y + t.e, .y = t.b * p.x + t.d * p.y + t.f };
    }

    /// Maps a vector: the linear part only.
    pub fn applyVector(t: Transform, p: Point) Point {
        return .{ .x = t.a * p.x + t.c * p.y, .y = t.b * p.x + t.d * p.y };
    }

    /// self × m: m applies to a point first, then self. This is what
    /// ctx.transform(m) does to the current transform.
    pub fn multiply(self: Transform, m: Transform) Transform {
        return .{
            .a = self.a * m.a + self.c * m.b,
            .b = self.b * m.a + self.d * m.b,
            .c = self.a * m.c + self.c * m.d,
            .d = self.b * m.c + self.d * m.d,
            .e = self.a * m.e + self.c * m.f + self.e,
            .f = self.b * m.e + self.d * m.f + self.f,
        };
    }

    pub fn determinant(t: Transform) f64 {
        return t.a * t.d - t.b * t.c;
    }

    pub fn invert(t: Transform) ?Transform {
        const det = t.determinant();
        if (det == 0 or !std.math.isFinite(det)) return null;
        const inv = 1 / det;
        const r: Transform = .{
            .a = t.d * inv,
            .b = -t.b * inv,
            .c = -t.c * inv,
            .d = t.a * inv,
            .e = (t.c * t.f - t.d * t.e) * inv,
            .f = (t.b * t.e - t.a * t.f) * inv,
        };
        if (!r.isFinite()) return null;
        return r;
    }

    pub fn isFinite(t: Transform) bool {
        inline for (.{ t.a, t.b, t.c, t.d, t.e, t.f }) |v| {
            if (!std.math.isFinite(v)) return false;
        }
        return true;
    }

    pub fn isIdentity(t: Transform) bool {
        return t.a == 1 and t.b == 0 and t.c == 0 and t.d == 1 and t.e == 0 and t.f == 0;
    }

    /// Scale and translation only, no rotation or skew.
    pub fn isAxisAligned(t: Transform) bool {
        return t.b == 0 and t.c == 0;
    }

    /// The largest factor the transform stretches a vector by, used to
    /// pick curve flattening tolerances in device space.
    pub fn maxScale(t: Transform) f64 {
        const s1 = t.a * t.a + t.b * t.b;
        const s2 = t.c * t.c + t.d * t.d;
        const cross = t.a * t.c + t.b * t.d;
        const sum = s1 + s2;
        const diff = s1 - s2;
        const disc = @sqrt(diff * diff + 4 * cross * cross);
        return @sqrt(@max(0, (sum + disc) / 2));
    }

    pub fn translate(x: f64, y: f64) Transform {
        return .{ .e = x, .f = y };
    }

    pub fn scale(x: f64, y: f64) Transform {
        return .{ .a = x, .d = y };
    }

    pub fn rotate(angle: f64) Transform {
        const s = @sin(angle);
        const c = @cos(angle);
        return .{ .a = c, .b = s, .c = -s, .d = c };
    }
};

const testing = std.testing;
test "canvas.geom: transform" {
    const t = Transform.translate(10, 5).multiply(Transform.scale(2, 3));
    const p = t.apply(.{ .x = 1, .y = 1 });
    try testing.expectEqual(12, p.x);
    try testing.expectEqual(8, p.y);
    const inv = t.invert().?;
    const back = inv.apply(p);
    try testing.expectApproxEqAbs(1, back.x, 1e-12);
    try testing.expectApproxEqAbs(1, back.y, 1e-12);
    try testing.expectEqual(null, Transform.scale(0, 1).invert());
    try testing.expectApproxEqAbs(3, t.maxScale(), 1e-12);
}
