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

//! Skia's path geometry in single precision, the way Chrome builds and
//! draws canvas paths: SkPathBuilder's arcs and ovals, SkMatrix mapping,
//! the curve chops of SkGeometry, conics turned into quads, and path
//! convexity. Each function follows the Skia (or Blink) code it names,
//! operation by operation, so the floats come out bit for bit the same.

const std = @import("std");

const Allocator = std.mem.Allocator;

pub const Point = struct {
    x: f32,
    y: f32,

    pub fn eql(a: Point, b: Point) bool {
        return a.x == b.x and a.y == b.y;
    }

    fn sub(a: Point, b: Point) Point {
        return .{ .x = a.x - b.x, .y = a.y - b.y };
    }

    pub fn isFinite(p: Point) bool {
        return std.math.isFinite(p.x) and std.math.isFinite(p.y);
    }
};

pub const Rect = struct {
    left: f32,
    top: f32,
    right: f32,
    bottom: f32,

    pub fn width(r: Rect) f32 {
        return r.right - r.left;
    }

    pub fn height(r: Rect) f32 {
        return r.bottom - r.top;
    }

    pub fn centerX(r: Rect) f32 {
        return midpoint(r.left, r.right);
    }

    pub fn centerY(r: Rect) f32 {
        return midpoint(r.top, r.bottom);
    }

    /// SkRect::isEmpty: not (left < right and top < bottom), NaN included.
    pub fn isEmpty(r: Rect) bool {
        return !(r.left < r.right and r.top < r.bottom);
    }

    /// The bounds of `pts` (none: all zero).
    pub fn bounds(pts: []const Point) Rect {
        if (pts.len == 0) return .{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
        var r: Rect = .{ .left = pts[0].x, .top = pts[0].y, .right = pts[0].x, .bottom = pts[0].y };
        for (pts[1..]) |p| {
            r.left = @min(r.left, p.x);
            r.top = @min(r.top, p.y);
            r.right = @max(r.right, p.x);
            r.bottom = @max(r.bottom, p.y);
        }
        return r;
    }
};

/// sk_float_midpoint: the mean, through doubles.
pub fn midpoint(a: f32, b: f32) f32 {
    return @floatCast(0.5 * (@as(f64, a) + @as(f64, b)));
}

/// SK_ScalarNearlyZero.
pub const nearly_zero: f32 = 1.0 / 4096.0;
/// SK_FloatPI, and Blink's kPiFloat (the same float).
pub const pi: f32 = 3.14159265;
pub const two_pi: f32 = pi * 2.0;
pub const root2_over_2: f32 = 0.707106781;

fn nearlyZero(x: f32, tolerance: f32) bool {
    return @abs(x) <= tolerance;
}

fn nearlyEqual(a: Point, b: Point) bool {
    return nearlyZero(a.x - b.x, nearly_zero) and nearlyZero(a.y - b.y, nearly_zero);
}

/// SkDegreesToRadians: degrees times (pi / 180) folded into one float.
pub fn degreesToRadians(degrees: f32) f32 {
    const k: f32 = pi / @as(f32, 180);
    return degrees * k;
}

fn sinSnapToZero(radians: f32) f32 {
    const v = @sin(radians);
    return if (nearlyZero(v, 1.0 / 65536.0)) 0 else v;
}

fn cosSnapToZero(radians: f32) f32 {
    const v = @cos(radians);
    return if (nearlyZero(v, 1.0 / 65536.0)) 0 else v;
}

/// An affine SkMatrix.
pub const Matrix = struct {
    sx: f32 = 1,
    kx: f32 = 0,
    tx: f32 = 0,
    ky: f32 = 0,
    sy: f32 = 1,
    ty: f32 = 0,

    pub fn isIdentity(m: Matrix) bool {
        return m.sx == 1 and m.kx == 0 and m.tx == 0 and m.ky == 0 and m.sy == 1 and m.ty == 0;
    }

    /// SkMatrix::mapPoints: (x * sx + y * kx) + tx.
    pub fn mapPoint(m: Matrix, p: Point) Point {
        return .{
            .x = p.x * m.sx + p.y * m.kx + m.tx,
            .y = p.x * m.ky + p.y * m.sy + m.ty,
        };
    }

    /// SkMatrix::invert.
    pub fn invert(m: Matrix) ?Matrix {
        if (m.kx == 0 and m.ky == 0) {
            if (m.sx == 0 or m.sy == 0) return null;
            const ix = 1 / m.sx;
            const iy = 1 / m.sy;
            return .{ .sx = ix, .sy = iy, .tx = -m.tx * ix, .ty = -m.ty * iy };
        }
        const sx: f64 = m.sx;
        const sy: f64 = m.sy;
        const kx: f64 = m.kx;
        const ky: f64 = m.ky;
        const det = sx * sy - kx * ky;
        if (!std.math.isFinite(det) or @abs(det) <= @as(f64, nearly_zero) * nearly_zero * nearly_zero) return null;
        const k = 1 / det;
        return .{
            .sx = @floatCast(sy * k),
            .kx = @floatCast(-kx * k),
            .tx = @floatCast((kx * m.ty - sy * m.tx) * k),
            .ky = @floatCast(-ky * k),
            .sy = @floatCast(sx * k),
            .ty = @floatCast((ky * m.tx - sx * m.ty) * k),
        };
    }

    /// SkMatrix::rectStaysRect.
    pub fn keepsRects(m: Matrix) bool {
        if (m.kx == 0 and m.ky == 0) return m.sx != 0 and m.sy != 0;
        return m.sx == 0 and m.sy == 0 and m.kx != 0 and m.ky != 0;
    }

    /// SkMatrix::mapRect, for one that keeps rectangles.
    pub fn mapRect(m: Matrix, r: Rect) Rect {
        const a = m.mapPoint(.{ .x = r.left, .y = r.top });
        const b = m.mapPoint(.{ .x = r.right, .y = r.bottom });
        return .{ .left = @min(a.x, b.x), .top = @min(a.y, b.y), .right = @max(a.x, b.x), .bottom = @max(a.y, b.y) };
    }

    /// SkMatrixPriv::ComputeResScaleForStroking.
    pub fn strokeScale(m: Matrix) f32 {
        const x = @sqrt(m.sx * m.sx + m.ky * m.ky);
        const y = @sqrt(m.kx * m.kx + m.sy * m.sy);
        const k = @max(x, y);
        return if (std.math.isFinite(x) and std.math.isFinite(y) and k > 0) k else 1;
    }

    /// SkMatrix::setConcat(a, b), the product a * b.
    pub fn concat(a: Matrix, b: Matrix) Matrix {
        return .{
            .sx = mulAddMul(a.sx, b.sx, a.kx, b.ky),
            .kx = mulAddMul(a.sx, b.kx, a.kx, b.sy),
            .tx = mulAddMul(a.sx, b.tx, a.kx, b.ty) + a.tx,
            .ky = mulAddMul(a.ky, b.sx, a.sy, b.ky),
            .sy = mulAddMul(a.ky, b.kx, a.sy, b.sy),
            .ty = mulAddMul(a.ky, b.tx, a.sy, b.ty) + a.ty,
        };
    }

    /// SkMatrix::preScale.
    pub fn preScale(m: Matrix, sx: f32, sy: f32) Matrix {
        if (sx == 1 and sy == 1) return m;
        var r = m;
        r.sx *= sx;
        r.ky *= sx;
        r.kx *= sy;
        r.sy *= sy;
        return r;
    }

    /// SkMatrix::setSinCos.
    fn sinCos(sin: f32, cos: f32) Matrix {
        return .{ .sx = cos, .kx = -sin, .tx = 0, .ky = sin, .sy = cos, .ty = 0 };
    }

    /// SkMatrix::setRotate(degrees).
    pub fn rotate(degrees: f32) Matrix {
        const rad = degreesToRadians(degrees);
        return sinCos(sinSnapToZero(rad), cosSnapToZero(rad));
    }
};

fn mulAddMul(a: f32, b: f32, c: f32, d: f32) f32 {
    return @floatCast(@as(f64, a) * b + @as(f64, c) * d);
}

pub const Verb = enum(u8) { move, line, quad, conic, cubic, close };

pub const Direction = enum { cw, ccw };

/// The points a verb adds (SkPathPriv::PtsInVerb).
pub fn ptsInVerb(v: Verb) usize {
    return switch (v) {
        .move, .line => 1,
        .quad, .conic => 2,
        .cubic => 3,
        .close => 0,
    };
}

fn normalized(x_: f32, y_: f32) [2]f64 {
    @setFloatMode(.strict);
    const x: f64 = x_;
    const y: f64 = y_;
    const len = @sqrt(x * x + y * y);
    return .{ x / len, y / len };
}

fn rectCorners(r: Rect) [4]Point {
    return .{
        .{ .x = r.left, .y = r.top },
        .{ .x = r.right, .y = r.top },
        .{ .x = r.right, .y = r.bottom },
        .{ .x = r.left, .y = r.bottom },
    };
}

fn allZero(radii: [4]Point) bool {
    for (radii) |p| {
        if (p.x != 0 or p.y != 0) return false;
    }
    return true;
}

/// SkRRect::computeType's oval: one radius all round, at least half the
/// rectangle.
fn isOval(rect: Rect, radii: [4]Point) bool {
    for (radii[1..]) |p| {
        if (!p.eql(radii[0])) return false;
    }
    return radii[0].x >= rect.width() * 0.5 and radii[0].y >= rect.height() * 0.5;
}

/// SkRRect::setRectRadii: a corner with an empty radius is square, and
/// radii that don't fit a side shrink together.
fn rrectRadii(rect: Rect, radii_: [4]Point) [4]Point {
    var radii = radii_;
    const clampToZero = struct {
        fn f(rs: *[4]Point) void {
            for (rs) |*p| {
                if (p.x <= 0 or p.y <= 0) p.* = .{ .x = 0, .y = 0 };
            }
        }
    }.f;
    clampToZero(&radii);
    const width: f64 = @as(f64, rect.right) - @as(f64, rect.left);
    const height: f64 = @as(f64, rect.bottom) - @as(f64, rect.top);
    const sides = [4]struct { *f32, *f32, f64 }{
        .{ &radii[0].x, &radii[1].x, width },
        .{ &radii[1].y, &radii[2].y, height },
        .{ &radii[2].x, &radii[3].x, width },
        .{ &radii[3].y, &radii[0].y, height },
    };
    var k: f64 = 1;
    for (sides) |s| {
        const sum = @as(f64, s[0].*) + @as(f64, s[1].*);
        if (sum > s[2]) k = @min(k, s[2] / sum);
    }
    for (sides) |s| {
        // flush_to_zero: a radius lost in the other's rounding is nothing.
        if (s[0].* + s[1].* == s[0].*) {
            s[1].* = 0;
        } else if (s[0].* + s[1].* == s[1].*) s[0].* = 0;
    }
    if (k < 1) {
        for (sides) |s| {
            const a = s[0];
            const b = s[1];
            a.* = @floatCast(@as(f64, a.*) * k);
            b.* = @floatCast(@as(f64, b.*) * k);
            if (@as(f64, a.* + b.*) > s[2]) {
                const small = if (a.* > b.*) b else a;
                const large = if (a.* > b.*) a else b;
                var v: f32 = @floatCast(s[2] - @as(f64, small.*));
                while (@as(f64, v + small.*) > s[2]) v = std.math.nextAfter(f32, v, 0);
                large.* = v;
            }
        }
    }
    clampToZero(&radii);
    return radii;
}

/// SkPathBuilder, as far as canvas paths use it.
pub const Builder = struct {
    verbs: std.ArrayList(Verb) = .empty,
    points: std.ArrayList(Point) = .empty,
    weights: std.ArrayList(f32) = .empty,
    last_move: usize = 0,

    pub fn deinit(self: *Builder, allocator: Allocator) void {
        self.verbs.deinit(allocator);
        self.points.deinit(allocator);
        self.weights.deinit(allocator);
    }

    pub fn reset(self: *Builder) void {
        self.verbs.clearRetainingCapacity();
        self.points.clearRetainingCapacity();
        self.weights.clearRetainingCapacity();
        self.last_move = 0;
    }

    pub fn path(self: *const Builder) Path {
        return .{ .verbs = self.verbs.items, .points = self.points.items, .weights = self.weights.items };
    }

    fn lastVerb(self: *const Builder) ?Verb {
        const v = self.verbs.items;
        return if (v.len == 0) null else v[v.len - 1];
    }

    /// The last point added, which after a close is still the point
    /// before it (fPts.back()).
    pub fn lastPoint(self: *const Builder) ?Point {
        const p = self.points.items;
        return if (p.len == 0) null else p[p.len - 1];
    }

    pub fn moveTo(self: *Builder, allocator: Allocator, p: Point) !void {
        if (self.lastVerb() == .move) {
            self.points.items[self.points.items.len - 1] = p;
            return;
        }
        self.last_move = self.points.items.len;
        try self.points.append(allocator, p);
        try self.verbs.append(allocator, .move);
    }

    fn ensureMove(self: *Builder, allocator: Allocator) !void {
        const last = self.lastVerb() orelse return self.moveTo(allocator, .{ .x = 0, .y = 0 });
        if (last == .close) try self.moveTo(allocator, self.points.items[self.last_move]);
    }

    pub fn lineTo(self: *Builder, allocator: Allocator, p: Point) !void {
        try self.ensureMove(allocator);
        try self.points.append(allocator, p);
        try self.verbs.append(allocator, .line);
    }

    pub fn quadTo(self: *Builder, allocator: Allocator, p1: Point, p2: Point) !void {
        try self.ensureMove(allocator);
        try self.points.appendSlice(allocator, &.{ p1, p2 });
        try self.verbs.append(allocator, .quad);
    }

    pub fn conicTo(self: *Builder, allocator: Allocator, p1: Point, p2: Point, w: f32) !void {
        try self.ensureMove(allocator);
        if (w <= 0) return self.lineTo(allocator, p2);
        try self.points.appendSlice(allocator, &.{ p1, p2 });
        if (w == 1) {
            try self.verbs.append(allocator, .quad);
        } else if (std.math.isFinite(w)) {
            try self.verbs.append(allocator, .conic);
            try self.weights.append(allocator, w);
        } else {
            try self.verbs.appendSlice(allocator, &.{ .line, .line });
        }
    }

    pub fn cubicTo(self: *Builder, allocator: Allocator, p1: Point, p2: Point, p3: Point) !void {
        try self.ensureMove(allocator);
        try self.points.appendSlice(allocator, &.{ p1, p2, p3 });
        try self.verbs.append(allocator, .cubic);
    }

    pub fn close(self: *Builder, allocator: Allocator) !void {
        const last = self.lastVerb() orelse return;
        if (last == .close) return;
        try self.ensureMove(allocator);
        try self.verbs.append(allocator, .close);
    }

    /// SkPathBuilder::addOval: a move, four quarter-circle conics through
    /// the rectangle's corners, and a close.
    pub fn addOval(self: *Builder, allocator: Allocator, oval: Rect, dir: Direction, index: u32) !void {
        const cx = oval.centerX();
        const cy = oval.centerY();
        const oval_pts = [4]Point{
            .{ .x = cx, .y = oval.top },
            .{ .x = oval.right, .y = cy },
            .{ .x = cx, .y = oval.bottom },
            .{ .x = oval.left, .y = cy },
        };
        const rect_pts = [4]Point{
            .{ .x = oval.left, .y = oval.top },
            .{ .x = oval.right, .y = oval.top },
            .{ .x = oval.right, .y = oval.bottom },
            .{ .x = oval.left, .y = oval.bottom },
        };
        const advance: u32 = if (dir == .cw) 1 else 3;
        var oi = index % 4;
        var ri = (index + @as(u32, if (dir == .cw) 0 else 1)) % 4;
        self.last_move = self.points.items.len;
        try self.verbs.append(allocator, .move);
        try self.points.append(allocator, oval_pts[oi]);
        for (0..4) |_| {
            ri = (ri + advance) % 4;
            oi = (oi + advance) % 4;
            try self.verbs.append(allocator, .conic);
            try self.points.appendSlice(allocator, &.{ rect_pts[ri], oval_pts[oi] });
            try self.weights.append(allocator, root2_over_2);
        }
        try self.verbs.append(allocator, .close);
    }

    /// SkPathBuilder::arcTo(oval, startAngle, sweepAngle, forceMoveTo),
    /// angles in degrees.
    pub fn arcTo(self: *Builder, allocator: Allocator, oval: Rect, start_angle_: f32, sweep_angle: f32, force_move_to_: bool) !void {
        if (oval.width() < 0 or oval.height() < 0) return;
        const start_angle = @rem(start_angle_, @as(f32, 360));
        var force_move_to = force_move_to_;
        if (self.verbs.items.len == 0) force_move_to = true;

        // arc_is_lone_point
        if (sweep_angle == 0 and (start_angle == 0 or start_angle == 360)) {
            return self.arcPoint(allocator, .{ .x = oval.right, .y = oval.centerY() }, true, force_move_to);
        }
        if (oval.width() == 0 and oval.height() == 0) {
            return self.arcPoint(allocator, .{ .x = oval.right, .y = oval.top }, true, force_move_to);
        }

        // angles_to_unit_vectors
        const start_rad = degreesToRadians(start_angle);
        var stop_rad = degreesToRadians(start_angle + sweep_angle);
        const start_v: Point = .{ .x = cosSnapToZero(start_rad), .y = sinSnapToZero(start_rad) };
        var stop_v: Point = .{ .x = cosSnapToZero(stop_rad), .y = sinSnapToZero(stop_rad) };
        if (start_v.eql(stop_v)) {
            const sw = @abs(sweep_angle);
            if (sw < 360 and sw > 359) {
                const delta = std.math.copysign(@as(f32, 1.0 / 512.0), sweep_angle);
                while (start_v.eql(stop_v)) {
                    stop_rad -= delta;
                    stop_v = .{ .x = cosSnapToZero(stop_rad), .y = sinSnapToZero(stop_rad) };
                }
            }
        }
        const dir: Direction = if (sweep_angle > 0) .cw else .ccw;

        if (start_v.eql(stop_v)) {
            const end_angle = degreesToRadians(start_angle + sweep_angle);
            const rx = oval.width() / 2;
            const ry = oval.height() / 2;
            const single: Point = .{ .x = oval.centerX() + rx * @cos(end_angle), .y = oval.centerY() + ry * @sin(end_angle) };
            return self.arcPoint(allocator, single, false, force_move_to);
        }

        // build_arc_conics
        var m: Matrix = .{ .sx = oval.width() / 2.0, .sy = oval.height() / 2.0 };
        m.tx += oval.centerX();
        m.ty += oval.centerY();
        var conics: [5]Conic = undefined;
        const count = buildUnitArc(start_v, stop_v, dir, m, &conics);
        if (count == 0) {
            return self.arcPoint(allocator, m.mapPoint(stop_v), false, force_move_to);
        }
        try self.arcPoint(allocator, conics[0].pts[0], false, force_move_to);
        for (conics[0..count]) |c| try self.conicTo(allocator, c.pts[1], c.pts[2], c.w);
    }

    /// Where an arc starts: a move, or a line unless the last point is
    /// already (nearly) there. A lone point always gets a line.
    fn arcPoint(self: *Builder, allocator: Allocator, p: Point, lone: bool, force_move_to: bool) !void {
        if (force_move_to) return self.moveTo(allocator, p);
        if (lone) return self.lineTo(allocator, p);
        if (self.lastPoint()) |last| {
            if (nearlyEqual(last, p)) return;
        }
        try self.lineTo(allocator, p);
    }

    /// SkPathBuilder's SVG arc: from the last point to `end` on an ellipse
    /// turned by `angle` degrees.
    pub fn svgArcTo(self: *Builder, allocator: Allocator, radii: Point, angle: f32, large: bool, sweep: bool, end: Point) !void {
        const start = self.lastPoint() orelse Point{ .x = 0, .y = 0 };
        if (radii.x == 0 or radii.y == 0 or start.eql(end)) return self.lineTo(allocator, end);
        var rx = @abs(radii.x);
        var ry = @abs(radii.y);
        const back = Matrix.rotate(-angle);
        const mid = back.mapPoint(.{ .x = (start.x - end.x) * 0.5, .y = (start.y - end.y) * 0.5 });
        const radii_scale = mid.x * mid.x / (rx * rx) + mid.y * mid.y / (ry * ry);
        if (radii_scale > 1) {
            const grow = @sqrt(radii_scale);
            rx *= grow;
            ry *= grow;
        }
        const unit = (Matrix{ .sx = 1 / rx, .sy = 1 / ry }).concat(back);
        const p0 = unit.mapPoint(start);
        const p1 = unit.mapPoint(end);
        var dx = p1.x - p0.x;
        var dy = p1.y - p0.y;
        const d = dx * dx + dy * dy;
        var k = @sqrt(@max(1 / d - 0.25, 0));
        if (sweep == large) k = -k;
        dx *= k;
        dy *= k;
        const center: Point = .{ .x = (p0.x + p1.x) * 0.5 - dy, .y = (p0.y + p1.y) * 0.5 + dx };
        const theta1 = std.math.atan2(p0.y - center.y, p0.x - center.x);
        const theta2 = std.math.atan2(p1.y - center.y, p1.x - center.x);
        var arc = theta2 - theta1;
        if (arc < 0 and sweep) {
            arc += two_pi;
        } else if (arc > 0 and !sweep) {
            arc -= two_pi;
        }
        if (!std.math.isFinite(arc) or @abs(arc) < pi / (1000.0 * 1000.0)) return self.lineTo(allocator, end);

        const out = Matrix.rotate(angle).preScale(rx, ry);
        const segments = @ceil(@abs(arc / (2 * pi / 3)));
        const step = arc / segments;
        const t = @tan(0.5 * step);
        if (!std.math.isFinite(t)) return;
        const w = @sqrt(0.5 + @cos(step) * 0.5);
        // A quarter of an ellipse on whole numbers stays on them.
        const whole = @abs(pi / 2.0 - @abs(step)) <= nearly_zero and
            rx == @floor(rx) and ry == @floor(ry) and end.x == @floor(end.x) and end.y == @floor(end.y);
        var theta = theta1;
        for (0..@intFromFloat(segments)) |_| {
            theta += step;
            const sin = sinSnapToZero(theta);
            const cos = cosSnapToZero(theta);
            const at: Point = .{ .x = cos + center.x, .y = sin + center.y };
            var c = out.mapPoint(.{ .x = at.x + t * sin, .y = at.y - t * cos });
            var to = out.mapPoint(at);
            if (whole) {
                c = .{ .x = @floor(c.x + 0.5), .y = @floor(c.y + 0.5) };
                to = .{ .x = @floor(to.x + 0.5), .y = @floor(to.y + 0.5) };
            }
            try self.conicTo(allocator, c, to, w);
        }
        self.points.items[self.points.items.len - 1] = end;
    }

    /// SkPathBuilder::addRRect(SkRRect(rect, radii), dir, index), the radii
    /// from the top left corner clockwise.
    pub fn addRRect(self: *Builder, allocator: Allocator, rect: Rect, radii_: [4]Point, dir: Direction, index: u32) !void {
        const radii = rrectRadii(rect, radii_);
        const cw = dir == .cw;
        if (rect.isEmpty() or allZero(radii)) return self.addRect(allocator, rect, dir, (index + 1) / 2);
        if (isOval(rect, radii)) return self.addOval(allocator, rect, dir, index / 2);
        const l = rect.left;
        const t = rect.top;
        const r = rect.right;
        const b = rect.bottom;
        const around = [8]Point{
            .{ .x = l + radii[0].x, .y = t },
            .{ .x = r - radii[1].x, .y = t },
            .{ .x = r, .y = t + radii[1].y },
            .{ .x = r, .y = b - radii[2].y },
            .{ .x = r - radii[2].x, .y = b },
            .{ .x = l + radii[3].x, .y = b },
            .{ .x = l, .y = b - radii[3].y },
            .{ .x = l, .y = t + radii[0].y },
        };
        const corners = rectCorners(rect);
        var ai = index % 8;
        var ci = (index / 2 + @as(u32, if (cw) 0 else 1)) % 4;
        const astep: u32 = if (cw) 1 else 7;
        const cstep: u32 = if (cw) 1 else 3;
        const starts_with_conic = ((index & 1) == 1) == cw;
        try self.moveTo(allocator, around[ai]);
        for (0..4) |i| {
            if (!starts_with_conic) {
                ai = (ai + astep) % 8;
                try self.lineTo(allocator, around[ai]);
            }
            ci = (ci + cstep) % 4;
            ai = (ai + astep) % 8;
            try self.conicTo(allocator, corners[ci], around[ai], root2_over_2);
            if (starts_with_conic and i < 3) {
                ai = (ai + astep) % 8;
                try self.lineTo(allocator, around[ai]);
            }
        }
        try self.close(allocator);
    }

    /// SkPathBuilder::addRect(rect, dir, index).
    pub fn addRect(self: *Builder, allocator: Allocator, rect: Rect, dir: Direction, index: u32) !void {
        const corners = rectCorners(rect);
        const step: u32 = if (dir == .cw) 1 else 3;
        var i = index % 4;
        try self.moveTo(allocator, corners[i]);
        for (0..3) |_| {
            i = (i + step) % 4;
            try self.lineTo(allocator, corners[i]);
        }
        try self.close(allocator);
    }

    /// SkPathBuilder::arcTo(p1, p2, radius): the arc tangent to the lines
    /// from the last point to p1 and from p1 to p2.
    pub fn tangentArcTo(self: *Builder, allocator: Allocator, p1: Point, p2: Point, radius: f32) !void {
        try self.ensureMove(allocator);
        if (radius == 0) return self.lineTo(allocator, p1);
        const start = self.lastPoint().?;
        const before = normalized(p1.x - start.x, p1.y - start.y);
        const after = normalized(p2.x - p1.x, p2.y - p1.y);
        const cosh = before[0] * after[0] + before[1] * after[1];
        const sinh = before[0] * after[1] - before[1] * after[0];
        const finite = std.math.isFinite(before[0]) and std.math.isFinite(before[1]) and
            std.math.isFinite(after[0]) and std.math.isFinite(after[1]);
        if (!finite or nearlyZero(@floatCast(sinh), nearly_zero)) return self.lineTo(allocator, p1);
        const dist: f32 = @abs(@as(f32, @floatCast(@as(f64, radius) * (1 - cosh) / sinh)));
        const from: Point = .{
            .x = @floatCast(@as(f64, p1.x) - @as(f64, dist) * before[0]),
            .y = @floatCast(@as(f64, p1.y) - @as(f64, dist) * before[1]),
        };
        const step = setLength(.{ .x = @floatCast(after[0]), .y = @floatCast(after[1]) }, dist);
        try self.lineTo(allocator, from);
        const weight = @sqrt(@as(f32, @floatCast(0.5 + cosh * 0.5)));
        try self.conicTo(allocator, p1, .{ .x = p1.x + step.x, .y = p1.y + step.y }, weight);
    }

    /// SkPathBuilder::addPath(src, matrix, kAppend).
    pub fn addPath(self: *Builder, allocator: Allocator, src: *const Builder, m: Matrix) !void {
        if (src.verbs.items.len == 0) return;
        const base = self.points.items.len;
        try self.verbs.appendSlice(allocator, src.verbs.items);
        try self.weights.appendSlice(allocator, src.weights.items);
        try self.points.ensureUnusedCapacity(allocator, src.points.items.len);
        for (src.points.items) |p| self.points.appendAssumeCapacity(m.mapPoint(p));
        self.last_move = base + src.last_move;
    }

    /// Blink's PathBuilder::AddEllipse(center, rx, ry, start, end) with
    /// radians already canonicalized: a full turn as two half turns.
    pub fn addEllipse(self: *Builder, allocator: Allocator, cx: f32, cy: f32, rx: f32, ry: f32, start: f32, end: f32) !void {
        const oval: Rect = .{ .left = cx - rx, .top = cy - ry, .right = cx + rx, .bottom = cy + ry };
        const start_degrees = blinkRad2deg(start);
        const sweep_degrees = blinkRad2deg(end - start);
        if (@abs(@abs(sweep_degrees) - 360) <= nearly_zero) {
            const sweep180 = std.math.copysign(@as(f32, 180), sweep_degrees);
            try self.arcTo(allocator, oval, start_degrees, sweep180, false);
            try self.arcTo(allocator, oval, start_degrees + sweep180, sweep180, false);
        } else {
            try self.arcTo(allocator, oval, start_degrees, sweep_degrees, false);
        }
    }

    /// The path SkDevice::drawArc draws for canvas's drawArc op
    /// (SkPathPriv::CreateDrawArcPath, not a wedge), angles in degrees;
    /// `fill` when the paint fills (with no path effect). Returns whether
    /// the path is convex, which the op sets.
    pub fn drawArcPath(self: *Builder, allocator: Allocator, oval: Rect, start_: f32, sweep_: f32, fill: bool) !bool {
        var start = start_;
        var sweep = sweep_;
        if (@abs(sweep) > 3600) sweep = std.math.copysign(@as(f32, 3600), sweep) + @rem(sweep, @as(f32, 360));
        if (fill and @abs(sweep) >= 360) {
            try self.addOval(allocator, oval, .cw, 1);
            return true;
        }
        var force_move_to = true;
        while (sweep <= -360) {
            try self.arcTo(allocator, oval, start, -180, force_move_to);
            start -= 180;
            try self.arcTo(allocator, oval, start, -180, false);
            start -= 180;
            force_move_to = false;
            sweep += 360;
        }
        while (sweep >= 360) {
            try self.arcTo(allocator, oval, start, 180, force_move_to);
            start += 180;
            try self.arcTo(allocator, oval, start, 180, false);
            start += 180;
            force_move_to = false;
            sweep -= 360;
        }
        try self.arcTo(allocator, oval, start, sweep, force_move_to);
        return @abs(sweep_) <= 360;
    }

    /// Maps every point through `m`.
    pub fn transform(self: *Builder, m: Matrix) void {
        for (self.points.items) |*p| p.* = m.mapPoint(p.*);
    }
};

/// Blink's Rad2deg(float): r * (180 / pi) folded into one float.
pub fn blinkRad2deg(r: f32) f32 {
    const k: f32 = @as(f32, 180) / pi;
    return r * k;
}

/// The radians-to-degrees of Blink's arc fast path:
/// ClampNonFiniteToZero(r * 180 / kPiFloat).
pub fn blinkArcDegrees(r: f32) f32 {
    const d = r * 180 / pi;
    return if (std.math.isFinite(d)) d else 0;
}

/// Blink's CanonicalizeAngle: the start into [0, 2pi), the end moved
/// with it.
pub fn canonicalizeAngle(start: *f32, end: *f32) void {
    var new_start = @rem(start.*, two_pi);
    if (new_start < 0) {
        new_start += two_pi;
        if (new_start >= two_pi) new_start -= two_pi;
    }
    const delta = new_start - start.*;
    start.* = new_start;
    end.* = end.* + delta;
}

/// Blink's AdjustEndAngle.
pub fn adjustEndAngle(start: f32, end: f32, anticlockwise: bool) f32 {
    if (!anticlockwise and end - start >= two_pi) return start + two_pi;
    if (anticlockwise and start - end >= two_pi) return start - two_pi;
    if (!anticlockwise and start > end) return start + (two_pi - @rem(start - end, two_pi));
    if (anticlockwise and start < end) return start - (two_pi - @rem(end - start, two_pi));
    return end;
}

/// A path's verbs, points and conic weights (SkPathRaw).
pub const Path = struct {
    verbs: []const Verb,
    points: []const Point,
    weights: []const f32,

    /// SkPath::isRect, for a path of one contour: its rectangle, when it is
    /// no more than one.
    pub fn asRect(self: Path) ?Rect {
        var lines: usize = 0;
        for (self.verbs, 0..) |v, i| switch (v) {
            .move => if (i != 0) return null,
            .line => lines += 1,
            .close => if (i + 1 != self.verbs.len) return null,
            else => return null,
        };
        const p = self.points;
        if (p.len != lines + 1 or (lines != 3 and lines != 4)) return null;
        if (lines == 4 and !p[4].eql(p[0])) return null;
        const across = p[0].y == p[1].y;
        for (0..4) |i| {
            const a = p[i];
            const b = p[(i + 1) % 4];
            if (if (across == (i % 2 == 0)) a.y != b.y else a.x != b.x) return null;
        }
        return .bounds(p[0..4]);
    }
};

pub const Conic = struct {
    pts: [3]Point,
    w: f32,

    /// SkConic::chop, the SK_SUPPORT_LEGACY_CONIC_CHOP version Chrome
    /// builds.
    fn chop(self: Conic) [2]Conic {
        const scale: f32 = 1 / (1 + self.w);
        const new_w = @sqrt(0.5 + self.w * 0.5);
        const p0 = self.pts[0];
        const p1 = self.pts[1];
        const p2 = self.pts[2];
        const wp1: Point = .{ .x = self.w * p1.x, .y = self.w * p1.y };
        var m: Point = .{
            .x = (p0.x + (wp1.x + wp1.x) + p2.x) * scale * 0.5,
            .y = (p0.y + (wp1.y + wp1.y) + p2.y) * scale * 0.5,
        };
        if (!m.isFinite()) {
            const w_d: f64 = self.w;
            const w_2 = w_d * 2;
            const scale_half = 1 / (1 + w_d) * 0.5;
            m.x = @floatCast((p0.x + w_2 * p1.x + p2.x) * scale_half);
            m.y = @floatCast((p0.y + w_2 * p1.y + p2.y) * scale_half);
        }
        return .{
            .{ .pts = .{ p0, .{ .x = (p0.x + wp1.x) * scale, .y = (p0.y + wp1.y) * scale }, m }, .w = new_w },
            .{ .pts = .{ m, .{ .x = (wp1.x + p2.x) * scale, .y = (wp1.y + p2.y) * scale }, p2 }, .w = new_w },
        };
    }

    /// SkConicCoeff: the numerator's and denominator's coefficients.
    const Coeff = struct {
        a: [3]f32,
        b: [3]f32,
        c: [3]f32,

        fn of(self: *const Conic) Coeff {
            var r: Coeff = undefined;
            const p = self.pts;
            inline for (0..3) |i| {
                const p0: f32 = if (i == 0) p[0].x else if (i == 1) p[0].y else 1;
                const p1w: f32 = if (i == 0) p[1].x * self.w else if (i == 1) p[1].y * self.w else self.w;
                const p2: f32 = if (i == 0) p[2].x else if (i == 1) p[2].y else 1;
                r.c[i] = p0;
                r.b[i] = 2 * (p1w - p0);
                r.a[i] = if (i == 2) 0 - r.b[i] else p2 - 2 * p1w + p0;
            }
            return r;
        }

        fn eval(self: *const Coeff, t: f32) [3]f32 {
            var r: [3]f32 = undefined;
            inline for (0..3) |i| r[i] = (self.a[i] * t + self.b[i]) * t + self.c[i];
            return r;
        }
    };

    fn project(v: [3]f32) Point {
        return .{ .x = v[0] / v[2], .y = v[1] / v[2] };
    }

    /// SkConic::evalAt.
    pub fn evalAt(self: *const Conic, t: f32) Point {
        @setFloatMode(.strict);
        return project(Coeff.of(self).eval(t));
    }

    /// SkConic::evalTangentAt.
    pub fn tangentAt(self: *const Conic, t: f32) Point {
        const p = self.pts;
        if ((t == 0 and p[0].eql(p[1])) or (t == 1 and p[1].eql(p[2]))) return p[2].sub(p[0]);
        const p20 = p[2].sub(p[0]);
        const p10 = p[1].sub(p[0]);
        const axis = struct {
            fn f(w: f32, b: f32, c_: f32, at: f32) f32 {
                const c = w * c_;
                const a = w * b - b;
                return (a * at + (b - c - c)) * at + c;
            }
        }.f;
        return .{ .x = axis(self.w, p20.x, p10.x, t), .y = axis(self.w, p20.y, p10.y, t) };
    }

    /// SkConic::chopAt(t).
    pub fn chopAt(self: *const Conic, t: f32) ?[2]Conic {
        @setFloatMode(.strict);
        const p = self.pts;
        const src = [3][3]f32{
            .{ p[0].x, p[0].y, 1 },
            .{ p[1].x * self.w, p[1].y * self.w, self.w },
            .{ p[2].x, p[2].y, 1 },
        };
        var ab: [3]f32 = undefined;
        var bc: [3]f32 = undefined;
        var mid: [3]f32 = undefined;
        for (0..3) |i| {
            ab[i] = src[0][i] + (src[1][i] - src[0][i]) * t;
            bc[i] = src[1][i] + (src[2][i] - src[1][i]) * t;
            mid[i] = ab[i] + (bc[i] - ab[i]) * t;
        }
        const root = @sqrt(mid[2]);
        const m = project(mid);
        const r = [2]Conic{
            .{ .pts = .{ p[0], project(ab), m }, .w = ab[2] / root },
            .{ .pts = .{ m, project(bc), p[2] }, .w = bc[2] / root },
        };
        for (r) |c| {
            for (c.pts) |q| {
                if (!q.isFinite()) return null;
            }
        }
        return r;
    }

    /// SkConic::chopAt(t1, t2): the part between them.
    pub fn between2(self: *const Conic, t1: f32, t2: f32) Conic {
        @setFloatMode(.strict);
        if (t1 == 0 and t2 == 1) return self.*;
        if (t1 == 0 or t2 == 1) {
            if (self.chopAt(if (t1 != 0) t1 else t2)) |pair| return pair[if (t1 != 0) 1 else 0];
        }
        const coeff: Coeff = .of(self);
        const a = coeff.eval(t1);
        const d = coeff.eval((t1 + t2) / 2);
        const c = coeff.eval(t2);
        var b: [3]f32 = undefined;
        for (0..3) |i| b[i] = 2 * d[i] - (a[i] + c[i]) * 0.5;
        return .{ .pts = .{ project(a), project(b), project(c) }, .w = b[2] / @sqrt(a[2] * c[2]) };
    }

    /// SkConic::computeQuadPOW2.
    fn quadPow2(self: Conic, tol: f32) u3 {
        if (tol < 0 or !std.math.isFinite(tol)) return 0;
        for (self.pts) |p| if (!p.isFinite()) return 0;
        if (self.w < 0 or !std.math.isFinite(self.w)) return 0;
        const a = self.w - 1;
        const k = a / (4 * (2 + a));
        const x = k * (self.pts[0].x - 2 * self.pts[1].x + self.pts[2].x);
        const y = k * (self.pts[0].y - 2 * self.pts[1].y + self.pts[2].y);
        var err = @sqrt(x * x + y * y);
        var pow2: u3 = 0;
        while (pow2 < max_conic_pow2) : (pow2 += 1) {
            if (err <= tol) break;
            err *= 0.25;
        }
        return pow2;
    }

    /// SkConic::chopIntoQuadsPOW2: 2^pow2 quads sharing end points in
    /// `pts` (1 + 2^(pow2+1) of them). Returns the quad count.
    fn chopIntoQuadsPow2(self: Conic, pts: []Point, pow2_: u3) usize {
        var pow2 = pow2_;
        if (self.w < 0 or !std.math.isFinite(self.w)) pow2 = 0;
        pts[0] = self.pts[0];
        lines: {
            if (pow2 == max_conic_pow2) {
                const dst = self.chop();
                if (!canNormalize(dst[0].pts[1].sub(dst[0].pts[2])) and !canNormalize(dst[1].pts[0].sub(dst[1].pts[1]))) {
                    pts[1] = dst[0].pts[1];
                    pts[2] = dst[0].pts[1];
                    pts[3] = dst[0].pts[1];
                    pts[4] = dst[1].pts[2];
                    pow2 = 1;
                    break :lines;
                }
            }
            _ = subdivide(self, pts[1..], pow2);
        }
        const quad_count = @as(usize, 1) << pow2;
        const pt_count = 2 * quad_count + 1;
        for (pts[0..pt_count]) |p| {
            if (p.isFinite()) continue;
            for (pts[1 .. pt_count - 1]) |*q| q.* = self.pts[1];
            break;
        }
        return quad_count;
    }
};

const max_conic_pow2 = 5;

fn canNormalize(v: Point) bool {
    return v.isFinite() and (v.x != 0 or v.y != 0);
}

fn between(a: f32, b: f32, c: f32) bool {
    return (a - b) * (c - b) <= 0;
}

fn subdivide(src: Conic, pts: []Point, level: u3) []Point {
    if (level == 0) {
        pts[0] = src.pts[1];
        pts[1] = src.pts[2];
        return pts[2..];
    }
    var dst = src.chop();
    const start_y = src.pts[0].y;
    const end_y = src.pts[2].y;
    if (between(start_y, src.pts[1].y, end_y)) {
        const mid_y = dst[0].pts[2].y;
        if (!between(start_y, mid_y, end_y)) {
            const closer = if (@abs(mid_y - start_y) < @abs(mid_y - end_y)) start_y else end_y;
            dst[0].pts[2].y = closer;
            dst[1].pts[0].y = closer;
        }
        if (!between(start_y, dst[0].pts[1].y, dst[0].pts[2].y)) dst[0].pts[1].y = start_y;
        if (!between(dst[1].pts[0].y, dst[1].pts[1].y, end_y)) dst[1].pts[1].y = end_y;
    }
    const rest = subdivide(dst[0], pts, level - 1);
    return subdivide(dst[1], rest, level - 1);
}

/// SkAutoConicToQuads::computeQuads: the quads approximating a conic, as
/// a point list (quad i is pts[2i .. 2i+2]). Returns the quad count.
pub fn conicToQuads(pts: [3]Point, w: f32, tol: f32, out: *[65]Point) usize {
    if (w <= 0) {
        out[0] = pts[0];
        out[1] = .{ .x = (pts[0].x + pts[2].x) * 0.5, .y = (pts[0].y + pts[2].y) * 0.5 };
        out[2] = pts[2];
        return 1;
    }
    const conic: Conic = .{ .pts = pts, .w = w };
    return conic.chopIntoQuadsPow2(out, conic.quadPow2(tol));
}

/// BuildUnitArc's result count is at most kMaxConicsForArc.
pub fn buildUnitArc(start: Point, stop: Point, dir: Direction, user: Matrix, dst: *[5]Conic) usize {
    const x = start.x * stop.x + start.y * stop.y;
    var y = start.x * stop.y - start.y * stop.x;
    const abs_y = @abs(y);
    if (abs_y <= nearly_zero and x > 0 and ((y >= 0 and dir == .cw) or (y <= 0 and dir == .ccw))) return 0;
    if (dir == .ccw) y = -y;

    var quadrant: usize = 0;
    if (y == 0) {
        quadrant = 2;
    } else if (x == 0) {
        quadrant = if (y > 0) 1 else 3;
    } else {
        if (y < 0) quadrant += 2;
        if ((x < 0) != (y < 0)) quadrant += 1;
    }

    const quadrant_pts = [8]Point{
        .{ .x = 1, .y = 0 },  .{ .x = 1, .y = 1 },   .{ .x = 0, .y = 1 },  .{ .x = -1, .y = 1 },
        .{ .x = -1, .y = 0 }, .{ .x = -1, .y = -1 }, .{ .x = 0, .y = -1 }, .{ .x = 1, .y = -1 },
    };
    var count = quadrant;
    for (0..count) |i| {
        dst[i] = .{ .pts = .{ quadrant_pts[i * 2], quadrant_pts[i * 2 + 1], quadrant_pts[i * 2 + 2] }, .w = root2_over_2 };
    }

    const final: Point = .{ .x = x, .y = y };
    const last_q = quadrant_pts[quadrant * 2];
    const dot = last_q.x * final.x + last_q.y * final.y;
    if (std.math.isNan(dot)) return 0;
    if (dot < 1) {
        var off: Point = .{ .x = last_q.x + x, .y = last_q.y + y };
        const cos_half = @sqrt((1 + dot) / 2);
        off = setLength(off, 1 / cos_half);
        if (canNormalize(last_q.sub(off))) {
            dst[count] = .{ .pts = .{ last_q, off, final }, .w = cos_half };
            count += 1;
        }
    }

    var m = Matrix.sinCos(start.y, start.x);
    if (dir == .ccw) m = m.preScale(1, -1);
    if (!user.isIdentity()) m = user.concat(m);
    for (dst[0..count]) |*c| {
        for (&c.pts) |*p| p.* = m.mapPoint(p.*);
    }
    return count;
}

/// SkPoint::setLength, through doubles.
pub fn setLength(p: Point, length: f32) Point {
    const xx: f64 = p.x;
    const yy: f64 = p.y;
    const dmag = @sqrt(xx * xx + yy * yy);
    const dscale = @as(f64, length) / dmag;
    const x: f32 = @floatCast(xx * dscale);
    const y: f32 = @floatCast(yy * dscale);
    if (!std.math.isFinite(x) or !std.math.isFinite(y) or (x == 0 and y == 0)) return .{ .x = 0, .y = 0 };
    return .{ .x = x, .y = y };
}

// SkGeometry's quads and cubics.

fn validUnitDivide(numer_: f32, denom_: f32) ?f32 {
    var numer = numer_;
    var denom = denom_;
    if (numer < 0) {
        numer = -numer;
        denom = -denom;
    }
    if (denom == 0 or numer == 0 or numer >= denom) return null;
    const r = numer / denom;
    if (std.math.isNan(r) or r == 0) return null;
    return r;
}

fn isNotMonotonic(a: f32, b: f32, c: f32) bool {
    const ab = a - b;
    var bc = b - c;
    if (ab < 0) bc = -bc;
    return ab == 0 or bc < 0;
}

/// SkFindUnitQuadRoots: the roots of At^2 + Bt + C in (0, 1), sorted.
pub fn findUnitQuadRoots(a: f32, b: f32, c: f32, roots: *[2]f32) usize {
    if (a == 0) {
        roots[0] = validUnitDivide(-c, b) orelse return 0;
        return 1;
    }
    var n: usize = 0;
    var dr = @as(f64, b) * b - 4 * @as(f64, a) * c;
    if (dr < 0) return 0;
    dr = @sqrt(dr);
    const r: f32 = @floatCast(dr);
    if (!std.math.isFinite(r)) return 0;
    const q = if (b < 0) -(b - r) / 2 else -(b + r) / 2;
    if (validUnitDivide(q, a)) |v| {
        roots[n] = v;
        n += 1;
    }
    if (validUnitDivide(c, q)) |v| {
        roots[n] = v;
        n += 1;
    }
    if (n == 2) {
        if (roots[0] > roots[1]) {
            std.mem.swap(f32, &roots[0], &roots[1]);
        } else if (roots[0] == roots[1]) {
            n -= 1;
        }
    }
    return n;
}

fn interp(a: f32, b: f32, t: f32) f32 {
    return a + (b - a) * t;
}

fn interpPoint(a: Point, b: Point, t: f32) Point {
    return .{ .x = interp(a.x, b.x, t), .y = interp(a.y, b.y, t) };
}

/// SkChopQuadAt.
pub fn chopQuadAt(src: [3]Point, t: f32) [5]Point {
    const p01 = interpPoint(src[0], src[1], t);
    const p12 = interpPoint(src[1], src[2], t);
    return .{ src[0], p01, interpPoint(p01, p12, t), p12, src[2] };
}

pub const Axis = enum { x, y };

fn coord(p: Point, axis: Axis) f32 {
    return if (axis == .x) p.x else p.y;
}

fn coordPtr(p: *Point, axis: Axis) *f32 {
    return if (axis == .x) &p.x else &p.y;
}

/// SkChopQuadAtYExtrema / SkChopQuadAtXExtrema: one or two quads,
/// monotonic along the axis. Returns the number of chops (0 or 1).
pub fn chopQuadAtExtrema(src: [3]Point, axis: Axis, dst: *[5]Point) usize {
    const a = coord(src[0], axis);
    var b = coord(src[1], axis);
    const c = coord(src[2], axis);
    if (isNotMonotonic(a, b, c)) {
        if (validUnitDivide(a - b, a - b - b + c)) |t| {
            dst.* = chopQuadAt(src, t);
            // flatten_double_quad_extrema
            const v = coord(dst[2], axis);
            coordPtr(&dst[1], axis).* = v;
            coordPtr(&dst[3], axis).* = v;
            return 1;
        }
        b = if (@abs(a - b) < @abs(b - c)) a else c;
    }
    dst[0] = src[0];
    dst[1] = src[1];
    dst[2] = src[2];
    coordPtr(&dst[1], axis).* = b;
    return 0;
}

fn mixPoint(a: Point, b: Point, t: f32) Point {
    return .{ .x = (b.x - a.x) * t + a.x, .y = (b.y - a.y) * t + a.y };
}

/// SkChopCubicAt(src, dst, t).
pub fn chopCubicAt(src: [4]Point, t: f32, dst: []Point) void {
    if (t == 1) {
        @memcpy(dst[0..4], &src);
        dst[4] = src[3];
        dst[5] = src[3];
        dst[6] = src[3];
        return;
    }
    const ab = mixPoint(src[0], src[1], t);
    const bc = mixPoint(src[1], src[2], t);
    const cd = mixPoint(src[2], src[3], t);
    const abc = mixPoint(ab, bc, t);
    const bcd = mixPoint(bc, cd, t);
    const abcd = mixPoint(abc, bcd, t);
    dst[0] = src[0];
    dst[1] = ab;
    dst[2] = abc;
    dst[3] = abcd;
    dst[4] = bcd;
    dst[5] = cd;
    dst[6] = src[3];
}

/// SkChopCubicAt(src, dst, t0, t1): both chops at once.
fn chopCubicAt2(src: [4]Point, t0: f32, t1: f32, dst: []Point) void {
    if (t1 == 1) {
        chopCubicAt(src, t0, dst);
        dst[7] = src[3];
        dst[8] = src[3];
        dst[9] = src[3];
        return;
    }
    const ab = [2]Point{ mixPoint(src[0], src[1], t0), mixPoint(src[0], src[1], t1) };
    const bc = [2]Point{ mixPoint(src[1], src[2], t0), mixPoint(src[1], src[2], t1) };
    const cd = [2]Point{ mixPoint(src[2], src[3], t0), mixPoint(src[2], src[3], t1) };
    const abc = [2]Point{ mixPoint(ab[0], bc[0], t0), mixPoint(ab[1], bc[1], t1) };
    const bcd = [2]Point{ mixPoint(bc[0], cd[0], t0), mixPoint(bc[1], cd[1], t1) };
    const abcd = [2]Point{ mixPoint(abc[0], bcd[0], t0), mixPoint(abc[1], bcd[1], t1) };
    dst[0] = src[0];
    dst[1] = ab[0];
    dst[2] = abc[0];
    dst[3] = abcd[0];
    dst[4] = mixPoint(abc[0], bcd[0], t1);
    dst[5] = mixPoint(abc[1], bcd[1], t0);
    dst[6] = abcd[1];
    dst[7] = bcd[1];
    dst[8] = cd[1];
    dst[9] = src[3];
}

/// SkChopCubicAt(src, dst, tValues, count), t values sorted.
pub fn chopCubicAtValues(src_: [4]Point, ts: []const f32, dst: []Point) void {
    if (ts.len == 0) {
        @memcpy(dst[0..4], &src_);
        return;
    }
    var src = src_;
    var out = dst;
    var i: usize = 0;
    while (i + 1 < ts.len) : (i += 2) {
        var t0 = ts[i];
        var t1 = ts[i + 1];
        if (i != 0) {
            const last = ts[i - 1];
            t0 = std.math.clamp((t0 - last) / (1 - last), 0, 1);
            t1 = std.math.clamp((t1 - last) / (1 - last), 0, 1);
        }
        chopCubicAt2(src, t0, t1, out);
        out = out[6..];
        src = out[0..4].*;
    }
    if (i < ts.len) {
        var t = ts[i];
        if (i != 0) {
            const last = ts[i - 1];
            t = std.math.clamp((t - last) / (1 - last), 0, 1);
        }
        chopCubicAt(src, t, out);
    }
}

/// SkChopCubicAtYExtrema / SkChopCubicAtXExtrema: up to three cubics,
/// monotonic along the axis. Returns the number of chops.
pub fn chopCubicAtExtrema(src: [4]Point, axis: Axis, dst: *[10]Point) usize {
    const a = coord(src[0], axis);
    const b = coord(src[1], axis);
    const c = coord(src[2], axis);
    const d = coord(src[3], axis);
    // SkFindCubicExtrema
    const qa = d - a + 3 * (b - c);
    const qb = 2 * (a - b - b + c);
    const qc = b - a;
    var ts: [2]f32 = undefined;
    const roots = findUnitQuadRoots(qa, qb, qc, &ts);
    chopCubicAtValues(src, ts[0..roots], dst);
    if (roots > 0) {
        // flatten_double_cubic_extrema
        const v = coord(dst[3], axis);
        coordPtr(&dst[2], axis).* = v;
        coordPtr(&dst[4], axis).* = v;
        if (roots == 2) {
            const w = coord(dst[6], axis);
            coordPtr(&dst[5], axis).* = w;
            coordPtr(&dst[7], axis).* = w;
        }
    }
    return roots;
}

/// SkChopMonoCubicAtY / X: chops a monotonic cubic where it crosses
/// `value`, solved in doubles. False when it doesn't cross.
pub fn chopMonoCubicAt(src: [4]Point, axis: Axis, value: f32, dst: *[7]Point) bool {
    var c: [4]f64 = undefined;
    for (src, 0..) |p, i| c[i] = coord(p, axis);
    const target: f64 = value;
    const f = struct {
        fn eval(k: [4]f64, t: f64) f64 {
            const mt = 1 - t;
            return mt * mt * mt * k[0] + 3 * mt * mt * t * k[1] + 3 * mt * t * t * k[2] + t * t * t * k[3];
        }
    };
    const f0 = f.eval(c, 0) - target;
    const f1 = f.eval(c, 1) - target;
    if (f0 == 0 or f1 == 0 or (f0 < 0) == (f1 < 0)) {
        if (f0 != 0 and f1 != 0) return false;
    }
    var lo: f64 = 0;
    var hi: f64 = 1;
    const rising = f1 > f0;
    for (0..200) |_| {
        const mid = (lo + hi) / 2;
        if (mid == lo or mid == hi) break;
        const v = f.eval(c, mid) - target;
        if ((v < 0) == rising) lo = mid else hi = mid;
    }
    const t = (lo + hi) / 2;
    if (@abs(f.eval(c, t) - target) >= 0.00001) return false;
    // SkBezierCubic::Subdivide in doubles.
    var xs: [4]f64 = undefined;
    var ys: [4]f64 = undefined;
    for (src, 0..) |p, i| {
        xs[i] = p.x;
        ys[i] = p.y;
    }
    const sx = subdivideCubic(xs, t);
    const sy = subdivideCubic(ys, t);
    for (0..7) |i| dst[i] = .{ .x = @floatCast(sx[i]), .y = @floatCast(sy[i]) };
    return true;
}

fn subdivideCubic(p: [4]f64, t: f64) [7]f64 {
    const ab = p[0] + (p[1] - p[0]) * t;
    const bc = p[1] + (p[2] - p[1]) * t;
    const cd = p[2] + (p[3] - p[2]) * t;
    const abc = ab + (bc - ab) * t;
    const bcd = bc + (cd - bc) * t;
    const abcd = abc + (bcd - abc) * t;
    return .{ p[0], ab, abc, abcd, bcd, cd, p[3] };
}

// Convexity (SkPathPriv::ComputeConvexity).

const DirChange = enum { unknown, left, right, straight, backwards, invalid };

const Convexicator = struct {
    first_pt: Point = .{ .x = 0, .y = 0 },
    first_vec: Point = .{ .x = 0, .y = 0 },
    last_pt: Point = .{ .x = 0, .y = 0 },
    last_vec: Point = .{ .x = 0, .y = 0 },
    expected_dir: DirChange = .invalid,
    first_direction_known: bool = false,
    reversals: u32 = 0,

    fn setMovePt(self: *Convexicator, p: Point) void {
        self.first_pt = p;
        self.last_pt = p;
        self.expected_dir = .invalid;
    }

    fn addPt(self: *Convexicator, p: Point) bool {
        if (self.last_pt.eql(p)) return true;
        if (self.first_pt.eql(self.last_pt) and self.expected_dir == .invalid and self.last_vec.x == 0 and self.last_vec.y == 0) {
            self.last_vec = p.sub(self.last_pt);
            self.first_vec = self.last_vec;
        } else if (!self.addVec(p.sub(self.last_pt))) {
            return false;
        }
        self.last_pt = p;
        return true;
    }

    fn close(self: *Convexicator) bool {
        return self.addPt(self.first_pt) and self.addVec(self.first_vec);
    }

    fn directionChange(self: *const Convexicator, v: Point) DirChange {
        const cross = self.last_vec.x * v.y - self.last_vec.y * v.x;
        if (!std.math.isFinite(cross)) return .unknown;
        if (cross == 0) {
            return if (self.last_vec.x * v.x + self.last_vec.y * v.y < 0) .backwards else .straight;
        }
        return if (cross > 0) .right else .left;
    }

    fn addVec(self: *Convexicator, v: Point) bool {
        const dir = self.directionChange(v);
        switch (dir) {
            .left, .right => {
                if (self.expected_dir == .invalid) {
                    self.expected_dir = dir;
                    self.first_direction_known = true;
                } else if (dir != self.expected_dir) {
                    self.first_direction_known = false;
                    return false;
                }
                self.last_vec = v;
            },
            .straight => {},
            .backwards => {
                self.last_vec = v;
                self.reversals += 1;
                return self.reversals < 3;
            },
            .unknown, .invalid => return false,
        }
        return true;
    }
};

/// Convexicator::IsConcaveBySign: the signs of the steps between points,
/// back to the first, change direction more than three times.
fn isConcaveBySign(points: []const Point) bool {
    if (points.len <= 3) return false;
    const Signs = struct {
        curr: Point,
        dxes: u32 = 0,
        dyes: u32 = 0,
        last_sx: u2 = 2,
        last_sy: u2 = 2,

        fn step(s: *@This(), p: Point) bool {
            const v = p.sub(s.curr);
            s.curr = p;
            if (v.x == 0 and v.y == 0) return false;
            if (!v.isFinite()) return true;
            const sx: u2 = @intFromBool(v.x < 0);
            const sy: u2 = @intFromBool(v.y < 0);
            s.dxes += @intFromBool(sx != s.last_sx);
            s.dyes += @intFromBool(sy != s.last_sy);
            s.last_sx = sx;
            s.last_sy = sy;
            return s.dxes > 3 or s.dyes > 3;
        }
    };
    var s: Signs = .{ .curr = points[0] };
    for (points[1..]) |p| {
        if (s.step(p)) return true;
    }
    return s.step(points[0]);
}

/// Whether the path is convex (SkPathPriv::ComputeConvexity, degenerate
/// counting as convex).
pub fn isConvex(p: Path) bool {
    var verbs = p.verbs;
    var points = p.points;
    while (verbs.len > 0 and verbs[verbs.len - 1] == .move) {
        verbs = verbs[0 .. verbs.len - 1];
        points = points[0 .. points.len - 1];
    }
    if (verbs.len == 0) return true;
    if (isConcaveBySign(points)) return false;

    var contour_count: u32 = 0;
    var needs_close = false;
    var state: Convexicator = .{};
    var pi_: usize = 0;
    for (verbs) |verb| {
        const n = ptsInVerb(verb);
        // SkPathIter gives a verb its points with the previous one first.
        const pts_start = if (verb == .move) pi_ else pi_ -| 1;
        if (contour_count == 0) {
            if (verb == .move) {
                state.setMovePt(points[pts_start]);
            } else {
                contour_count += 1;
                needs_close = true;
            }
        }
        if (contour_count == 1) {
            if (verb == .close or verb == .move) {
                if (!state.close()) return false;
                needs_close = false;
                contour_count += 1;
            } else {
                for (1..n + 1) |k| {
                    if (!state.addPt(points[pts_start + k])) return false;
                }
            }
        } else if (contour_count > 1 and verb != .move) {
            return false;
        }
        pi_ += n;
    }
    if (needs_close and !state.close()) return false;
    if (!state.first_direction_known and state.reversals >= 3) return false;
    return true;
}

const testing = std.testing;

test "skgeom: addOval matches SkPath::Oval's points" {
    var b: Builder = .{};
    defer b.deinit(testing.allocator);
    try b.addOval(testing.allocator, .{ .left = 0, .top = 0, .right = 80, .bottom = 80 }, .cw, 1);
    const pts = b.points.items;
    try testing.expectEqual(@as(usize, 9), pts.len);
    try testing.expect(pts[0].eql(.{ .x = 80, .y = 40 }));
    try testing.expect(pts[1].eql(.{ .x = 80, .y = 80 }));
    try testing.expect(pts[2].eql(.{ .x = 40, .y = 80 }));
    try testing.expect(pts[8].eql(.{ .x = 80, .y = 40 }));
    try testing.expect(isConvex(b.path()));
}

test "skgeom: a half-turn arc is two quarter conics" {
    var b: Builder = .{};
    defer b.deinit(testing.allocator);
    try b.arcTo(testing.allocator, .{ .left = 0, .top = 0, .right = 80, .bottom = 80 }, 0, 180, false);
    try testing.expectEqualSlices(Verb, &.{ .move, .conic, .conic }, b.verbs.items);
    try testing.expect(b.points.items[0].eql(.{ .x = 80, .y = 40 }));
    try testing.expect(b.points.items[4].eql(.{ .x = 0, .y = 40 }));
}

test "skgeom: a star is concave" {
    var b: Builder = .{};
    defer b.deinit(testing.allocator);
    const star = [_][2]f32{ .{ 50, 5 }, .{ 61, 40 }, .{ 98, 40 }, .{ 68, 62 }, .{ 79, 97 }, .{ 50, 75 }, .{ 21, 97 }, .{ 32, 62 }, .{ 2, 40 }, .{ 39, 40 } };
    try b.moveTo(testing.allocator, .{ .x = star[0][0], .y = star[0][1] });
    for (star[1..]) |p| try b.lineTo(testing.allocator, .{ .x = p[0], .y = p[1] });
    try b.close(testing.allocator);
    try testing.expect(!isConvex(b.path()));
}
