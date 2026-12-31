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

//! A canvas path the way Blink keeps it (CanvasPath and PathBuilder): an
//! SkPath in float user space, plus the shortcut for a path that is one
//! arc, which Chrome draws with SkCanvas::drawArc. Fills turn it into the
//! device-space path Chrome hands its rasterizer, point for point.
//!
//! A path built through a singular transform isn't modeled: it is marked
//! inexact, and draws of it take the general rasterizer instead.

const std = @import("std");

const skgeom = @import("skgeom.zig");

const Allocator = std.mem.Allocator;
const Matrix = skgeom.Matrix;
const Point = skgeom.Point;
const Rect = skgeom.Rect;

const BlinkPath = @This();

builder: skgeom.Builder = .{},
/// CanvasPath's arc_builder_: set while the whole path is one arc.
lone_arc: ?Arc = null,
inexact: bool = false,
/// An SVG circle or rounded rectangle, an SkPath made convex, which stays
/// that way under a matrix that keeps rectangles.
convex: bool = false,

pub const Arc = struct {
    x: f32,
    y: f32,
    radius: f32,
    start: f32,
    sweep: f32,
    closed: bool = false,
};

pub fn deinit(self: *BlinkPath, allocator: Allocator) void {
    self.builder.deinit(allocator);
}

/// CanvasPath::Clear (beginPath).
pub fn reset(self: *BlinkPath) void {
    self.builder.reset();
    self.lone_arc = null;
    self.inexact = false;
    self.convex = false;
}

pub fn copyFrom(self: *BlinkPath, allocator: Allocator, other: *const BlinkPath) !void {
    self.reset();
    try self.builder.verbs.appendSlice(allocator, other.builder.verbs.items);
    try self.builder.points.appendSlice(allocator, other.builder.points.items);
    try self.builder.weights.appendSlice(allocator, other.builder.weights.items);
    self.builder.last_move = other.builder.last_move;
    self.lone_arc = other.lone_arc;
    self.inexact = other.inexact;
    self.convex = other.convex;
}

pub fn markInexact(self: *BlinkPath) void {
    self.inexact = true;
}

fn isEmpty(self: *const BlinkPath) bool {
    return self.lone_arc == null and self.builder.verbs.items.len == 0;
}

fn hasCurrentPoint(self: *const BlinkPath) bool {
    return self.builder.points.items.len > 0;
}

/// base::saturated_cast<float>.
pub fn toFloat(v: f64) f32 {
    if (std.math.isNan(v)) return 0;
    const max = std.math.floatMax(f32);
    return @floatCast(std.math.clamp(v, -max, max));
}

/// UpdatePathFromLineOrArcIfNecessaryForMutation: the arc becomes path
/// segments before anything else changes the path.
fn materialize(self: *BlinkPath, allocator: Allocator) !void {
    const a = self.lone_arc orelse return;
    self.lone_arc = null;
    try self.builder.addEllipse(allocator, a.x, a.y, a.radius, a.radius, a.start, a.start + a.sweep);
    if (a.closed) try self.builder.close(allocator);
}

pub fn moveTo(self: *BlinkPath, allocator: Allocator, x_: f64, y_: f64) !void {
    const x = toFloat(x_);
    const y = toFloat(y_);
    if (!std.math.isFinite(x) or !std.math.isFinite(y)) return;
    try self.materialize(allocator);
    try self.builder.moveTo(allocator, .{ .x = x, .y = y });
}

pub fn lineTo(self: *BlinkPath, allocator: Allocator, x_: f64, y_: f64) !void {
    const x = toFloat(x_);
    const y = toFloat(y_);
    if (!std.math.isFinite(x) or !std.math.isFinite(y)) return;
    try self.materialize(allocator);
    const p: Point = .{ .x = x, .y = y };
    if (!self.hasCurrentPoint()) try self.builder.moveTo(allocator, p);
    try self.builder.lineTo(allocator, p);
}

pub fn quadTo(self: *BlinkPath, allocator: Allocator, cpx_: f64, cpy_: f64, x_: f64, y_: f64) !void {
    const cp: Point = .{ .x = toFloat(cpx_), .y = toFloat(cpy_) };
    const p: Point = .{ .x = toFloat(x_), .y = toFloat(y_) };
    if (!finitePoints(&.{ cp, p })) return;
    try self.materialize(allocator);
    if (!self.hasCurrentPoint()) try self.builder.moveTo(allocator, cp);
    try self.builder.quadTo(allocator, cp, p);
}

pub fn cubicTo(self: *BlinkPath, allocator: Allocator, cp1x: f64, cp1y: f64, cp2x: f64, cp2y: f64, x: f64, y: f64) !void {
    const c1: Point = .{ .x = toFloat(cp1x), .y = toFloat(cp1y) };
    const c2: Point = .{ .x = toFloat(cp2x), .y = toFloat(cp2y) };
    const p: Point = .{ .x = toFloat(x), .y = toFloat(y) };
    if (!finitePoints(&.{ c1, c2, p })) return;
    try self.materialize(allocator);
    if (!self.hasCurrentPoint()) try self.builder.moveTo(allocator, c1);
    try self.builder.cubicTo(allocator, c1, c2, p);
}

fn finitePoints(pts: []const Point) bool {
    for (pts) |p| {
        if (!std.math.isFinite(p.x) or !std.math.isFinite(p.y)) return false;
    }
    return true;
}

/// CanvasPath::arc, once the radius is known not to be negative.
pub fn arc(self: *BlinkPath, allocator: Allocator, x_: f64, y_: f64, r_: f64, start_: f64, end_: f64, ccw: bool) !void {
    const x = toFloat(x_);
    const y = toFloat(y_);
    const radius = toFloat(r_);
    var start = toFloat(start_);
    var end = toFloat(end_);
    inline for (.{ x, y, radius, start, end }) |v| {
        if (!std.math.isFinite(v)) return;
    }
    try self.materialize(allocator);
    if (radius == 0 or start == end) {
        // The arc is empty, but its connecting line is drawn.
        return self.lineTo(allocator, x + radius * @cos(start), y + radius * @sin(start));
    }
    skgeom.canonicalizeAngle(&start, &end);
    end = skgeom.adjustEndAngle(start, end, ccw);
    if (self.isEmpty() and radius >= 1) {
        self.lone_arc = .{ .x = x, .y = y, .radius = radius, .start = start, .sweep = end - start };
        return;
    }
    try self.builder.addEllipse(allocator, x, y, radius, radius, start, end);
}

/// CanvasPath::ellipse, once the radii are known not to be negative.
pub fn ellipse(self: *BlinkPath, allocator: Allocator, x_: f64, y_: f64, rx_: f64, ry_: f64, rotation_: f64, start_: f64, end_: f64, ccw: bool) !void {
    const x = toFloat(x_);
    const y = toFloat(y_);
    const rx = toFloat(rx_);
    const ry = toFloat(ry_);
    const rotation = toFloat(rotation_);
    var start = toFloat(start_);
    var end = toFloat(end_);
    inline for (.{ x, y, rx, ry, rotation, start, end }) |v| {
        if (!std.math.isFinite(v)) return;
    }
    try self.materialize(allocator);
    skgeom.canonicalizeAngle(&start, &end);
    end = skgeom.adjustEndAngle(start, end, ccw);
    if (rx == 0 or ry == 0 or start == end) {
        return self.degenerateEllipse(allocator, .{ .x = x, .y = y }, rx, ry, rotation, start, end, ccw);
    }
    if (rotation == 0) {
        return self.builder.addEllipse(allocator, x, y, rx, ry, start, end);
    }
    // PathBuilder::AddEllipse with a rotation: the path moved into the
    // ellipse's frame, the ellipse added at the origin, and the lot moved
    // back (AffineTransform in doubles, applied as an SkMatrix).
    const c = @cos(@as(f64, rotation));
    const s = @sin(@as(f64, rotation));
    const forward: Affine = .{ .a = c, .b = s, .c = -s, .d = c, .e = x, .f = y };
    const inverse = forward.inverse();
    self.builder.transform(inverse.toMatrix());
    try self.builder.addEllipse(allocator, 0, 0, rx, ry, start, end);
    self.builder.transform(forward.toMatrix());
}

/// Blink's DegenerateEllipse: lines through the ellipse's quadrants.
fn degenerateEllipse(self: *BlinkPath, allocator: Allocator, center: Point, rx: f32, ry: f32, rotation: f32, start: f32, end: f32, ccw: bool) !void {
    const c = @cos(@as(f64, rotation));
    const s = @sin(@as(f64, rotation));
    const turn: Affine = .{ .a = c, .b = s, .c = -s, .d = c };
    const Line = struct {
        fn to(p: *BlinkPath, a: Allocator, o: Point, t: Affine, x: f32, y: f32) !void {
            const q = t.apply(.{ .x = x, .y = y });
            try p.lineTo(a, o.x + q.x, o.y + q.y);
        }
    };
    try Line.to(self, allocator, center, turn, rx * @cos(start), ry * @sin(start));
    if ((rx == 0 and ry == 0) or start == end) return;
    const quarter: f32 = skgeom.pi / 2.0;
    if (!ccw) {
        var a = start - @rem(start, quarter) + quarter;
        while (a < end) : (a += quarter) try Line.to(self, allocator, center, turn, rx * @cos(a), ry * @sin(a));
    } else {
        var a = start - @rem(start, quarter);
        while (a > end) : (a -= quarter) try Line.to(self, allocator, center, turn, rx * @cos(a), ry * @sin(a));
    }
    try Line.to(self, allocator, center, turn, rx * @cos(end), ry * @sin(end));
}

/// CanvasPath::arcTo, once the radius is known not to be negative.
pub fn arcTo(self: *BlinkPath, allocator: Allocator, x1: f64, y1: f64, x2: f64, y2: f64, r_: f64) !void {
    const p1: Point = .{ .x = toFloat(x1), .y = toFloat(y1) };
    const p2: Point = .{ .x = toFloat(x2), .y = toFloat(y2) };
    const r = toFloat(r_);
    if (!finitePoints(&.{ p1, p2 }) or !std.math.isFinite(r)) return;
    try self.materialize(allocator);
    if (!self.hasCurrentPoint()) return self.builder.moveTo(allocator, p1);
    if (p1.eql(self.builder.lastPoint().?) or p1.eql(p2) or r == 0) return self.lineTo(allocator, p1.x, p1.y);
    try self.builder.tangentArcTo(allocator, p1, p2, r);
}

/// An SVG path's elliptical arc command, its angle in degrees.
pub fn svgArcTo(self: *BlinkPath, allocator: Allocator, rx: f64, ry: f64, angle: f64, large: bool, sweep: bool, x: f64, y: f64) !void {
    try self.materialize(allocator);
    try self.builder.svgArcTo(allocator, .{ .x = toFloat(rx), .y = toFloat(ry) }, toFloat(angle), large, sweep, .{ .x = toFloat(x), .y = toFloat(y) });
}

/// CanvasPath::roundRect, with its radii from the top left clockwise, as
/// given (not yet scaled to fit, nor flipped for a negative size).
pub fn roundRect(self: *BlinkPath, allocator: Allocator, x_: f64, y_: f64, w_: f64, h_: f64, radii_: [4]Point) !void {
    var x = toFloat(x_);
    var y = toFloat(y_);
    var w = toFloat(w_);
    var h = toFloat(h_);
    inline for (.{ x, y, w, h }) |v| {
        if (!std.math.isFinite(v)) return;
    }
    if (w == 0 or h == 0) return self.rect(allocator, x, y, w, h);
    try self.materialize(allocator);
    var radii = radii_;
    var cw = true;
    if (w < 0) {
        cw = false;
        x += w;
        w = -w;
        std.mem.swap(Point, &radii[0], &radii[1]);
        std.mem.swap(Point, &radii[2], &radii[3]);
    }
    if (h < 0) {
        cw = !cw;
        y += h;
        h = -h;
        std.mem.swap(Point, &radii[0], &radii[3]);
        std.mem.swap(Point, &radii[1], &radii[2]);
    }
    const r: Rect = .{ .left = x, .top = y, .right = x + w, .bottom = y + h };
    try self.builder.addRRect(allocator, r, radii, if (cw) .cw else .ccw, if (cw) 0 else 1);
    try self.builder.moveTo(allocator, .{ .x = x, .y = y });
}

/// Path2D::addPath.
pub fn addPath(self: *BlinkPath, allocator: Allocator, other: *const BlinkPath, t: Affine) !void {
    if (other.inexact) self.markInexact();
    try self.materialize(allocator);
    if (other.lone_arc == null) return self.builder.addPath(allocator, &other.builder, t.toMatrix());
    var copy: BlinkPath = .{};
    defer copy.deinit(allocator);
    try copy.copyFrom(allocator, other);
    try copy.materialize(allocator);
    try self.builder.addPath(allocator, &copy.builder, t.toMatrix());
}

pub fn rect(self: *BlinkPath, allocator: Allocator, x_: f64, y_: f64, w_: f64, h_: f64) !void {
    const x = toFloat(x_);
    const y = toFloat(y_);
    const w = toFloat(w_);
    const h = toFloat(h_);
    inline for (.{ x, y, w, h }) |v| {
        if (!std.math.isFinite(v)) return;
    }
    if (w == 0 and h == 0) return self.moveTo(allocator, x, y);
    try self.materialize(allocator);
    // SkPathBuilder::addRect(LTRB(x, y, x + w, y + h), kCW, 0).
    const r = x + w;
    const b = y + h;
    try self.builder.moveTo(allocator, .{ .x = x, .y = y });
    try self.builder.lineTo(allocator, .{ .x = r, .y = y });
    try self.builder.lineTo(allocator, .{ .x = r, .y = b });
    try self.builder.lineTo(allocator, .{ .x = x, .y = b });
    try self.builder.close(allocator);
}

pub fn closePath(self: *BlinkPath, allocator: Allocator) !void {
    if (self.isEmpty()) return;
    if (self.lone_arc) |*a| {
        a.closed = true;
        return;
    }
    // A lone zero-length line closes to nothing.
    const v = self.builder.verbs.items;
    const p = self.builder.points.items;
    if (v.len == 2 and v[0] == .move and v[1] == .line and p[0].x == p[1].x and p[0].y == p[1].y) {
        self.reset();
        return;
    }
    try self.builder.close(allocator);
}

/// GetModifiablePath().Transform(t): the path follows a change of the
/// current transform, so it stays put on the canvas.
pub fn transform(self: *BlinkPath, allocator: Allocator, t: Affine) !void {
    try self.materialize(allocator);
    self.builder.transform(t.toMatrix());
}

/// Blink's AffineTransform: doubles, a b c d e f as in DOMMatrix.
pub const Affine = struct {
    a: f64 = 1,
    b: f64 = 0,
    c: f64 = 0,
    d: f64 = 1,
    e: f64 = 0,
    f: f64 = 0,

    /// AffineTransform::Inverse.
    pub fn inverse(t: Affine) Affine {
        const det = t.a * t.d - t.b * t.c;
        if (det == 0) return .{};
        if (t.a == 1 and t.b == 0 and t.c == 0 and t.d == 1) return .{ .e = -t.e, .f = -t.f };
        return .{
            .a = t.d / det,
            .b = -t.b / det,
            .c = -t.c / det,
            .d = t.a / det,
            .e = (t.c * t.f - t.d * t.e) / det,
            .f = (t.b * t.e - t.a * t.f) / det,
        };
    }

    /// AffineTransform::MapPoint.
    pub fn apply(t: Affine, p: Point) Point {
        const x: f64 = p.x;
        const y: f64 = p.y;
        return .{ .x = @floatCast(t.a * x + t.c * y + t.e), .y = @floatCast(t.b * x + t.d * y + t.f) };
    }

    /// AffineTransform::ToSkMatrix.
    pub fn toMatrix(t: Affine) Matrix {
        return .{ .sx = toFloat(t.a), .kx = toFloat(t.c), .tx = toFloat(t.e), .ky = toFloat(t.b), .sy = toFloat(t.d), .ty = toFloat(t.f) };
    }
};

/// The 2D part of the SkCanvas matrix (an SkM44) that Chrome draws
/// with, kept in floats as Skia keeps it.
pub const CanvasMatrix = struct {
    /// SkM44::preTranslate: c0*x + (c1*y + (c2*z + c3)).
    pub fn preTranslate(m: Matrix, x: f32, y: f32) Matrix {
        var r = m;
        r.tx = m.sx * x + (m.kx * y + m.tx);
        r.ty = m.ky * x + (m.sy * y + m.ty);
        return r;
    }

    /// SkM44::setConcat(a, b): each column c0*r0 + (c1*r1 + (c2*r2 + c3*r3)).
    pub fn preConcat(a: Matrix, b: Matrix) Matrix {
        return .{
            .sx = a.sx * b.sx + a.kx * b.ky,
            .ky = a.ky * b.sx + a.sy * b.ky,
            .kx = a.sx * b.kx + a.kx * b.sy,
            .sy = a.ky * b.kx + a.sy * b.sy,
            .tx = a.sx * b.tx + (a.kx * b.ty + a.tx),
            .ty = a.ky * b.tx + (a.sy * b.ty + a.ty),
        };
    }

    /// SkMatrix::postTranslate, as a shadow's offset moves the draw.
    pub fn postTranslate(m: Matrix, x: f32, y: f32) Matrix {
        var r = m;
        r.tx = m.tx + x;
        r.ty = m.ty + y;
        return r;
    }
};

/// The device-space path a fill rasterizes, and whether Skia takes it to
/// be convex. Null when the fill draws nothing.
pub fn devicePath(self: *const BlinkPath, allocator: Allocator, ctm: Matrix, out: *skgeom.Builder) !?bool {
    return self.devicePathAs(allocator, ctm, out, true);
}

/// The path a stroke of it is drawn from, in device space, or false for
/// nothing to draw. An open arc of a full turn or more stays an arc
/// (SkDevice::drawArc makes it an oval only for a fill).
pub fn strokeDevicePath(self: *const BlinkPath, allocator: Allocator, ctm: Matrix, out: *skgeom.Builder) !bool {
    return (try self.devicePathAs(allocator, ctm, out, false)) != null;
}

/// Whether every point of the path is the same one: Blink's stroke()
/// draws nothing then (its bounds are empty).
pub fn isPoint(self: *const BlinkPath) bool {
    if (self.lone_arc != null) return false;
    const pts = self.builder.points.items;
    if (pts.len == 0) return true;
    for (pts[1..]) |p| {
        if (!p.eql(pts[0])) return false;
    }
    return true;
}

fn devicePathAs(self: *const BlinkPath, allocator: Allocator, ctm: Matrix, out: *skgeom.Builder, fill: bool) !?bool {
    if (self.lone_arc) |a| {
        // DrawPathInternal's arc: cc's drawArc op (DrawArcImpl).
        const oval: Rect = .{ .left = a.x - a.radius, .top = a.y - a.radius, .right = a.x + a.radius, .bottom = a.y + a.radius };
        const start = skgeom.blinkArcDegrees(a.start);
        const sweep = skgeom.blinkArcDegrees(a.sweep);
        var convex: ?bool = null;
        if (!a.closed) {
            // SkCanvas::drawArc.
            if (oval.isEmpty() or sweep == 0) return null;
            convex = try out.drawArcPath(allocator, oval, start, sweep, fill);
        } else if (@abs(@abs(sweep) - 360) <= skgeom.nearly_zero) {
            // drawOval: SkPath::Oval.
            try out.addOval(allocator, oval, .cw, 1);
            convex = true;
        } else {
            try out.arcTo(allocator, oval, start, sweep, false);
            try out.close(allocator);
        }
        return finish(out, ctm, convex);
    }
    try out.verbs.appendSlice(allocator, self.builder.verbs.items);
    try out.points.appendSlice(allocator, self.builder.points.items);
    try out.weights.appendSlice(allocator, self.builder.weights.items);
    // A rect or oval made from an empty path has its convexity known; it
    // is what computing it gives.
    if (self.convex and ctm.keepsRects()) {
        out.transform(ctm);
        return true;
    }
    return finish(out, ctm, null);
}

/// skcpu::Draw::drawPath: the path mapped through the matrix, its
/// convexity then computed afresh (kept as set under the identity).
fn finish(out: *skgeom.Builder, ctm: Matrix, set: ?bool) bool {
    if (!ctm.isIdentity()) {
        out.transform(ctm);
        return skgeom.isConvex(out.path());
    }
    return set orelse skgeom.isConvex(out.path());
}

const testing = std.testing;

test "BlinkPath: a lone arc stays an arc until the path changes" {
    var p: BlinkPath = .{};
    defer p.deinit(testing.allocator);
    try p.arc(testing.allocator, 10, 10, 5, 0, 2 * std.math.pi, false);
    try testing.expect(p.lone_arc != null);
    try testing.expectEqual(@as(usize, 0), p.builder.verbs.items.len);
    try p.lineTo(testing.allocator, 0, 0);
    try testing.expect(p.lone_arc == null);
    try testing.expect(p.builder.verbs.items.len > 2);
}

test "BlinkPath: device path of a full arc is an oval" {
    var p: BlinkPath = .{};
    defer p.deinit(testing.allocator);
    try p.arc(testing.allocator, 10, 10, 5, 0, 2 * std.math.pi, false);
    var out: skgeom.Builder = .{};
    defer out.deinit(testing.allocator);
    const convex = (try p.devicePath(testing.allocator, .{}, &out)).?;
    try testing.expect(convex);
    // move, four conics, close
    try testing.expectEqual(@as(usize, 6), out.verbs.items.len);
}
