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

//! A canvas path: subpaths of lines and Bézier curves, the "current default
//! path" of a 2D context and the contents of a Path2D. Arcs and ellipses are
//! stored as cubic Béziers. Flattening turns a path into polygons for the
//! rasterizer and the stroker.

const std = @import("std");

const geom = @import("geom.zig");
const skgeom = @import("skgeom.zig");

const BlinkPath = @import("blink_path.zig");

const Point = geom.Point;
const Transform = geom.Transform;
const Allocator = std.mem.Allocator;

const Path = @This();

pub const Verb = enum(u8) { move, line, quad, cubic, conic, close };

verbs: std.ArrayList(Verb) = .empty,
points: std.ArrayList(Point) = .empty,
/// One per conic, in order.
weights: std.ArrayList(f64) = .empty,

/// First point of the current subpath, where closePath returns to.
start: Point = .{ .x = 0, .y = 0 },
/// Last point of the current subpath.
last: Point = .{ .x = 0, .y = 0 },
/// Whether there is a current subpath at all.
has_subpath: bool = false,
/// After closePath the next segment starts a new subpath at `start`.
needs_move: bool = false,
/// The same path as Chrome builds it, for fills that match its pixels.
sk: BlinkPath = .{},

pub fn deinit(self: *Path, allocator: Allocator) void {
    self.verbs.deinit(allocator);
    self.points.deinit(allocator);
    self.weights.deinit(allocator);
    self.sk.deinit(allocator);
}

/// Empties the path, keeping its memory.
pub fn reset(self: *Path) void {
    self.verbs.clearRetainingCapacity();
    self.points.clearRetainingCapacity();
    self.weights.clearRetainingCapacity();
    self.has_subpath = false;
    self.needs_move = false;
    self.sk.reset();
}

pub fn isEmpty(self: *const Path) bool {
    return self.verbs.items.len == 0;
}

pub fn copyFrom(self: *Path, allocator: Allocator, other: *const Path) !void {
    self.reset();
    try self.verbs.appendSlice(allocator, other.verbs.items);
    try self.points.appendSlice(allocator, other.points.items);
    try self.weights.appendSlice(allocator, other.weights.items);
    self.start = other.start;
    self.last = other.last;
    self.has_subpath = other.has_subpath;
    self.needs_move = other.needs_move;
    try self.sk.copyFrom(allocator, &other.sk);
}

pub fn moveTo(self: *Path, allocator: Allocator, p: Point) !void {
    try self.verbs.append(allocator, .move);
    try self.points.append(allocator, p);
    self.start = p;
    self.last = p;
    self.has_subpath = true;
    self.needs_move = false;
}

/// Emits the implicit moveTo a segment needs after closePath.
fn beginSegment(self: *Path, allocator: Allocator) !void {
    if (self.needs_move) {
        try self.moveTo(allocator, self.start);
    }
}

pub fn lineTo(self: *Path, allocator: Allocator, p: Point) !void {
    if (!self.has_subpath) return self.moveTo(allocator, p);
    try self.beginSegment(allocator);
    try self.verbs.append(allocator, .line);
    try self.points.append(allocator, p);
    self.last = p;
}

pub fn quadTo(self: *Path, allocator: Allocator, c: Point, p: Point) !void {
    if (!self.has_subpath) try self.moveTo(allocator, c);
    try self.beginSegment(allocator);
    try self.verbs.append(allocator, .quad);
    try self.points.appendSlice(allocator, &.{ c, p });
    self.last = p;
}

pub fn cubicTo(self: *Path, allocator: Allocator, c1: Point, c2: Point, p: Point) !void {
    if (!self.has_subpath) try self.moveTo(allocator, c1);
    try self.beginSegment(allocator);
    try self.verbs.append(allocator, .cubic);
    try self.points.appendSlice(allocator, &.{ c1, c2, p });
    self.last = p;
}

/// A rational quadratic: Skia builds arcs, arcTo and rounded corners out
/// of these, so drawing them the same way matches Chrome's shapes.
pub fn conicTo(self: *Path, allocator: Allocator, c: Point, p: Point, w: f64) !void {
    if (!self.has_subpath) try self.moveTo(allocator, c);
    try self.beginSegment(allocator);
    try self.verbs.append(allocator, .conic);
    try self.points.appendSlice(allocator, &.{ c, p });
    try self.weights.append(allocator, w);
    self.last = p;
}

pub fn close(self: *Path, allocator: Allocator) !void {
    if (!self.has_subpath or self.needs_move) return;
    try self.verbs.append(allocator, .close);
    self.last = self.start;
    self.needs_move = true;
}

/// Appends `other` with its points mapped through `t` (Path2D.addPath, and
/// a Path2D drawn under the current transform).
pub fn append(self: *Path, allocator: Allocator, other: *const Path, t: Transform) !void {
    try self.sk.addPath(allocator, &other.sk, .{ .a = t.a, .b = t.b, .c = t.c, .d = t.d, .e = t.e, .f = t.f });
    try self.verbs.ensureUnusedCapacity(allocator, other.verbs.items.len);
    try self.points.ensureUnusedCapacity(allocator, other.points.items.len);
    self.verbs.appendSliceAssumeCapacity(other.verbs.items);
    for (other.points.items) |p| self.points.appendAssumeCapacity(t.apply(p));
    try self.weights.appendSlice(allocator, other.weights.items);
    if (other.has_subpath) {
        self.start = t.apply(other.start);
        self.last = t.apply(other.last);
        self.has_subpath = true;
        self.needs_move = other.needs_move;
    }
}

/// rect(): a closed four-point subpath, then a new subpath at (x, y).
pub fn rect(self: *Path, allocator: Allocator, t: Transform, x: f64, y: f64, w: f64, h: f64) !void {
    try self.moveTo(allocator, t.apply(.{ .x = x, .y = y }));
    try self.lineTo(allocator, t.apply(.{ .x = x + w, .y = y }));
    try self.lineTo(allocator, t.apply(.{ .x = x + w, .y = y + h }));
    try self.lineTo(allocator, t.apply(.{ .x = x, .y = y + h }));
    try self.close(allocator);
    try self.moveTo(allocator, t.apply(.{ .x = x, .y = y }));
}

const two_pi = 2 * std.math.pi;

/// Canonicalizes arc angles the way Blink does: start into [0, 2π), and
/// the end so that the sweep runs in the requested direction and is at
/// most a full turn.
pub fn arcSweep(start_: f64, end_: f64, ccw: bool) struct { start: f64, end: f64 } {
    var start = @mod(start_, two_pi);
    if (start >= two_pi) start -= two_pi;
    const end = end_ + (start - start_);
    var new_end = end;
    if (!ccw and end - start >= two_pi) {
        new_end = start + two_pi;
    } else if (ccw and start - end >= two_pi) {
        new_end = start - two_pi;
    } else if (!ccw and start > end) {
        new_end = start + (two_pi - @rem(start - end, two_pi));
    } else if (ccw and start < end) {
        new_end = start - (two_pi - @rem(end - start, two_pi));
    }
    return .{ .start = start, .end = new_end };
}

/// An elliptical arc from angle `start` to `end` (already canonicalized),
/// connected to the current subpath with a line. Built the way Blink and
/// Skia do it: a full turn as two half turns, each as conics of at most a
/// quarter turn.
pub fn ellipseArc(
    self: *Path,
    allocator: Allocator,
    t: Transform,
    cx: f64,
    cy: f64,
    rx: f64,
    ry: f64,
    rotation: f64,
    start: f64,
    end: f64,
) !void {
    const e = t.multiply(Transform.translate(cx, cy)).multiply(Transform.rotate(rotation)).multiply(Transform.scale(rx, ry));
    const sweep = end - start;
    if (@abs(@abs(sweep) - two_pi) < 1e-6) {
        const half = std.math.copysign(@as(f64, std.math.pi), sweep);
        try self.unitArc(allocator, e, start, half);
        try self.unitArc(allocator, e, start + half, half);
        return;
    }
    try self.unitArc(allocator, e, start, sweep);
}

/// Appends to the open contour of `out` the points of a circular arc as
/// a filled path draws it (Skia's conics, flattened for its scan
/// converter), leaving out the start point.
pub fn appendArc(allocator: Allocator, center: Point, radius: f64, start: f64, end: f64, out: *Polygons) !void {
    var path: Path = .{};
    defer path.deinit(allocator);
    try path.ellipseArc(allocator, .{}, center.x, center.y, radius, radius, 0, start, end);
    var flat: Polygons = .{};
    defer flat.deinit(allocator);
    try path.flattenForFill(allocator, .{}, &flat);
    if (flat.contours.items.len == 0) return;
    const pts = flat.contourPoints(flat.contours.items[0]);
    if (pts.len < 2) return;
    for (pts[1..]) |p| try out.add(allocator, p);
}

fn snapToZero(v: f64) f64 {
    return if (@abs(v) <= 1.0 / 4096.0) 0 else v;
}

/// SkPath::arcTo(oval, start, sweep) on the unit circle mapped through `e`.
fn unitArc(self: *Path, allocator: Allocator, e: Transform, start: f64, sweep: f64) !void {
    if (sweep == 0) {
        return self.arcPoint(allocator, e.apply(.{ .x = @cos(start), .y = @sin(start) }));
    }
    var stop = start + sweep;
    const sv: Point = .{ .x = snapToZero(@cos(start)), .y = snapToZero(@sin(start)) };
    var ev: Point = .{ .x = snapToZero(@cos(stop)), .y = snapToZero(@sin(stop)) };
    if (sv.eql(ev)) {
        const sw = @abs(sweep);
        if (sw < two_pi and sw > two_pi * 359.0 / 360.0) {
            const delta = std.math.copysign(@as(f64, 1.0 / 512.0), sweep);
            while (sv.eql(ev)) {
                stop -= delta;
                ev = .{ .x = snapToZero(@cos(stop)), .y = snapToZero(@sin(stop)) };
            }
        } else {
            return self.arcPoint(allocator, e.apply(.{ .x = @cos(stop), .y = @sin(stop) }));
        }
    }
    const ccw = sweep < 0;

    // SkConic::BuildUnitArc.
    const x = sv.dot(ev);
    var y = sv.cross(ev);
    if (@abs(y) <= 1.0 / 4096.0 and x > 0 and ((y >= 0 and !ccw) or (y <= 0 and ccw))) {
        return self.arcPoint(allocator, e.apply(ev));
    }
    if (ccw) y = -y;
    var quadrant: usize = 0;
    if (y == 0) {
        quadrant = 2;
    } else if (x == 0) {
        quadrant = if (y > 0) 1 else 3;
    } else {
        if (y < 0) quadrant += 2;
        if ((x < 0) != (y < 0)) quadrant += 1;
    }
    const quadrant_pts = [9]Point{
        .{ .x = 1, .y = 0 },  .{ .x = 1, .y = 1 },  .{ .x = 0, .y = 1 },
        .{ .x = -1, .y = 1 }, .{ .x = -1, .y = 0 }, .{ .x = -1, .y = -1 },
        .{ .x = 0, .y = -1 }, .{ .x = 1, .y = -1 }, .{ .x = 1, .y = 0 },
    };
    // Rotate the unit frame onto the start vector, mirrored for ccw, then
    // onto the ellipse.
    var frame: Transform = .{ .a = sv.x, .b = sv.y, .c = -sv.y, .d = sv.x, .e = 0, .f = 0 };
    if (ccw) frame = frame.multiply(Transform.scale(1, -1));
    const m = e.multiply(frame);

    const first = m.apply(quadrant_pts[0]);
    try self.arcPoint(allocator, first);
    const root2_over_2 = 0.707106781186547524;
    for (0..quadrant) |i| {
        try self.conicTo(allocator, m.apply(quadrant_pts[i * 2 + 1]), m.apply(quadrant_pts[i * 2 + 2]), root2_over_2);
    }
    const final: Point = .{ .x = x, .y = y };
    const last_q = quadrant_pts[quadrant * 2];
    const dot = last_q.dot(final);
    if (dot < 1) {
        var off = last_q.add(final);
        const cos_half = @sqrt((1 + dot) / 2);
        const len = off.length();
        if (len > 0) off = off.scale(1 / (cos_half * len));
        if (!(@abs(last_q.x - off.x) <= 1.0 / 4096.0 and @abs(last_q.y - off.y) <= 1.0 / 4096.0)) {
            try self.conicTo(allocator, m.apply(off), m.apply(final), cos_half);
        }
    }
}

/// Where an arc starts: a line from the current point unless it's already
/// there, or a new subpath.
fn arcPoint(self: *Path, allocator: Allocator, p: Point) !void {
    if (!self.has_subpath) return self.moveTo(allocator, p);
    const last = if (self.needs_move) self.start else self.last;
    if (@abs(last.x - p.x) <= 1.0 / 4096.0 and @abs(last.y - p.y) <= 1.0 / 4096.0 and !self.needs_move) return;
    try self.lineTo(allocator, p);
}

/// arcTo with the current point `p0` and the control points in user space,
/// mapped through `t`, as Skia's single conic. The caller handles the
/// degenerate cases that become a plain line.
pub fn arcTo(self: *Path, allocator: Allocator, t: Transform, p0: Point, p1: Point, p2: Point, r: f64) !void {
    var before = p1.sub(p0);
    var after = p2.sub(p1);
    const lb = before.length();
    const la = after.length();
    if (lb == 0 or la == 0) return self.lineTo(allocator, t.apply(p1));
    before = before.scale(1 / lb);
    after = after.scale(1 / la);
    const cosh = before.dot(after);
    const sinh = before.cross(after);
    if (@abs(sinh) <= 1.0 / 4096.0) return self.lineTo(allocator, t.apply(p1));
    const dist = @abs(r * (1 - cosh) / sinh);
    const start = p1.sub(before.scale(dist));
    const end = p1.add(after.scale(dist));
    try self.lineTo(allocator, t.apply(start));
    try self.conicTo(allocator, t.apply(p1), t.apply(end), @sqrt((1 + cosh) / 2));
}

/// roundRect() with radii already normalized to [top-left, top-right,
/// bottom-right, bottom-left] corners, each (rx, ry), and scaled to fit.
pub fn roundRect(self: *Path, allocator: Allocator, t: Transform, x: f64, y: f64, w: f64, h: f64, radii: [4]Point) !void {
    // Corners in drawing order, with the direction flipped for negative
    // sizes so the path keeps the spec's orientation.
    const right = x + w;
    const bottom = y + h;
    const sx: f64 = if (w < 0) -1 else 1;
    const sy: f64 = if (h < 0) -1 else 1;
    const tl = radii[0];
    const tr = radii[1];
    const br = radii[2];
    const bl = radii[3];
    const k = 0.707106781186547524; // a quarter turn's conic weight
    try self.moveTo(allocator, t.apply(.{ .x = x + tl.x * sx, .y = y }));
    try self.lineTo(allocator, t.apply(.{ .x = right - tr.x * sx, .y = y }));
    try self.cornerTo(allocator, t, .{ .x = right - tr.x * sx, .y = y }, .{ .x = right, .y = y + tr.y * sy }, .{ .x = right, .y = y }, k);
    try self.lineTo(allocator, t.apply(.{ .x = right, .y = bottom - br.y * sy }));
    try self.cornerTo(allocator, t, .{ .x = right, .y = bottom - br.y * sy }, .{ .x = right - br.x * sx, .y = bottom }, .{ .x = right, .y = bottom }, k);
    try self.lineTo(allocator, t.apply(.{ .x = x + bl.x * sx, .y = bottom }));
    try self.cornerTo(allocator, t, .{ .x = x + bl.x * sx, .y = bottom }, .{ .x = x, .y = bottom - bl.y * sy }, .{ .x = x, .y = bottom }, k);
    try self.lineTo(allocator, t.apply(.{ .x = x, .y = y + tl.y * sy }));
    try self.cornerTo(allocator, t, .{ .x = x, .y = y + tl.y * sy }, .{ .x = x + tl.x * sx, .y = y }, .{ .x = x, .y = y }, k);
    try self.close(allocator);
    try self.moveTo(allocator, t.apply(.{ .x = x, .y = y }));
}

/// A quarter ellipse from `a` to `b` around the rectangle corner `corner`,
/// as SkRRect's conic.
fn cornerTo(self: *Path, allocator: Allocator, t: Transform, a: Point, b: Point, corner: Point, w: f64) !void {
    if (a.eql(b)) return;
    if (a.eql(corner) or b.eql(corner)) return self.lineTo(allocator, t.apply(b));
    try self.conicTo(allocator, t.apply(corner), t.apply(b), w);
}

pub const Polygons = struct {
    points: std.ArrayList(Point) = .empty,
    contours: std.ArrayList(Contour) = .empty,

    pub const Contour = struct {
        start: u32,
        len: u32,
        closed: bool,
    };

    pub fn deinit(self: *Polygons, allocator: Allocator) void {
        self.points.deinit(allocator);
        self.contours.deinit(allocator);
    }

    pub fn contourPoints(self: *const Polygons, c: Contour) []const Point {
        return self.points.items[c.start..][0..c.len];
    }

    pub fn begin(self: *Polygons, allocator: Allocator, p: Point) !void {
        try self.contours.append(allocator, .{ .start = @intCast(self.points.items.len), .len = 0, .closed = false });
        try self.add(allocator, p);
    }

    pub fn add(self: *Polygons, allocator: Allocator, p: Point) !void {
        try self.points.append(allocator, p);
        self.contours.items[self.contours.items.len - 1].len += 1;
    }

    pub fn closeContour(self: *Polygons) void {
        self.contours.items[self.contours.items.len - 1].closed = true;
    }

    pub fn transform(self: *Polygons, t: Transform) void {
        for (self.points.items) |*p| p.* = t.apply(p.*);
    }

    pub const Bounds = struct { x0: f64, y0: f64, x1: f64, y1: f64 };

    pub fn bounds(self: *const Polygons) ?Bounds {
        if (self.points.items.len == 0) return null;
        var b: Bounds = .{ .x0 = std.math.inf(f64), .y0 = std.math.inf(f64), .x1 = -std.math.inf(f64), .y1 = -std.math.inf(f64) };
        for (self.points.items) |p| {
            b.x0 = @min(b.x0, p.x);
            b.y0 = @min(b.y0, p.y);
            b.x1 = @max(b.x1, p.x);
            b.y1 = @max(b.y1, p.y);
        }
        return b;
    }
};

/// Flattens the path, with its points mapped through `t`, into polygons
/// whose distance from the true curves stays under `tolerance` (in the
/// space the points are mapped to).
pub fn flatten(self: *const Path, allocator: Allocator, t: Transform, tolerance: f64, out: *Polygons) !void {
    return self.flattenWith(allocator, t, .{ .tolerance = tolerance }, out);
}

/// How curves become lines: within a tolerance, or into as many segments
/// as Skia's analytic-AA edges use (for fills, so shapes match Chrome's).
pub const Flatness = union(enum) {
    tolerance: f64,
    skia,
};

/// Flattens for filling, the way Skia's scan converter does.
pub fn flattenForFill(self: *const Path, allocator: Allocator, t: Transform, out: *Polygons) !void {
    return self.flattenWith(allocator, t, .skia, out);
}

fn flattenWith(self: *const Path, allocator: Allocator, t: Transform, flatness: Flatness, out: *Polygons) !void {
    var pi: usize = 0;
    var wi: usize = 0;
    var current: Point = .{ .x = 0, .y = 0 };
    var open = false;
    const pts = self.points.items;
    for (self.verbs.items) |verb| {
        switch (verb) {
            .move => {
                current = t.apply(pts[pi]);
                pi += 1;
                try out.begin(allocator, current);
                open = true;
            },
            .line => {
                const p = t.apply(pts[pi]);
                pi += 1;
                if (!open) {
                    try out.begin(allocator, current);
                    open = true;
                }
                try out.add(allocator, p);
                current = p;
            },
            .quad => {
                const c = t.apply(pts[pi]);
                const p = t.apply(pts[pi + 1]);
                pi += 2;
                if (!open) {
                    try out.begin(allocator, current);
                    open = true;
                }
                try flattenQuad(allocator, current, c, p, flatness, out);
                current = p;
            },
            .conic => {
                const c = t.apply(pts[pi]);
                const p = t.apply(pts[pi + 1]);
                const w = self.weights.items[wi];
                pi += 2;
                wi += 1;
                if (!open) {
                    try out.begin(allocator, current);
                    open = true;
                }
                // As Skia draws them: quadratics within a quarter pixel.
                const conic: Conic = .{ .p0 = current, .p1 = c, .p2 = p, .w = w };
                try conic.flatten(allocator, conic.quadPow2(0.25), flatness, out);
                current = p;
            },
            .cubic => {
                const c1 = t.apply(pts[pi]);
                const c2 = t.apply(pts[pi + 1]);
                const p = t.apply(pts[pi + 2]);
                pi += 3;
                if (!open) {
                    try out.begin(allocator, current);
                    open = true;
                }
                try flattenCubic(allocator, .{ current, c1, c2, p }, flatness, out);
                current = p;
            },
            .close => {
                if (open) {
                    out.closeContour();
                    const c = out.contours.items[out.contours.items.len - 1];
                    current = out.points.items[c.start];
                }
                open = false;
            },
        }
    }
}

fn flattenQuad(allocator: Allocator, p0: Point, c: Point, p: Point, flatness: Flatness, out: *Polygons) !void {
    switch (flatness) {
        .tolerance => |tolerance| {
            const dd = p0.sub(c.scale(2)).add(p).length();
            try addQuad(allocator, p0, c, p, segmentCount(dd * 0.25, tolerance), out);
        },
        .skia => {
            // Skia's edges are monotonic in y: split at the extremum.
            const denom = p0.y - 2 * c.y + p.y;
            if (denom != 0) {
                const split = (p0.y - c.y) / denom;
                if (split > 0 and split < 1) {
                    const a = p0.lerp(c, split);
                    const b = c.lerp(p, split);
                    const m = a.lerp(b, split);
                    try addQuad(allocator, p0, a, m, skiaQuadSegments(p0, a, m), out);
                    try addQuad(allocator, m, b, p, skiaQuadSegments(m, b, p), out);
                    return;
                }
            }
            try addQuad(allocator, p0, c, p, skiaQuadSegments(p0, c, p), out);
        },
    }
}

fn addQuad(allocator: Allocator, p0: Point, c: Point, p: Point, n: usize, out: *Polygons) !void {
    for (1..n + 1) |i| {
        const u = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n));
        const v = 1 - u;
        try out.add(allocator, .{
            .x = v * v * p0.x + 2 * v * u * c.x + u * u * p.x,
            .y = v * v * p0.y + 2 * v * u * c.y + u * u * p.y,
        });
    }
}

fn flattenCubic(allocator: Allocator, pts: [4]Point, flatness: Flatness, out: *Polygons) !void {
    switch (flatness) {
        .tolerance => |tolerance| {
            const dd = @max(pts[0].sub(pts[1].scale(2)).add(pts[2]).length(), pts[1].sub(pts[2].scale(2)).add(pts[3]).length());
            try addCubic(allocator, pts, segmentCount(dd * 0.75, tolerance), out);
        },
        .skia => {
            // Split at the y extrema, as Skia's cubic edges are monotonic.
            var splits: [2]f64 = undefined;
            var count: usize = 0;
            const a = -pts[0].y + 3 * pts[1].y - 3 * pts[2].y + pts[3].y;
            const b = 2 * (pts[0].y - 2 * pts[1].y + pts[2].y);
            const c = pts[1].y - pts[0].y;
            if (@abs(a) < 1e-12) {
                if (b != 0) {
                    const r = -c / b;
                    if (r > 0 and r < 1) {
                        splits[0] = r;
                        count = 1;
                    }
                }
            } else {
                const disc = b * b - 4 * a * c;
                if (disc >= 0) {
                    const sq = @sqrt(disc);
                    for ([_]f64{ (-b - sq) / (2 * a), (-b + sq) / (2 * a) }) |r| {
                        if (r > 0 and r < 1) {
                            splits[count] = r;
                            count += 1;
                        }
                    }
                    if (count == 2 and splits[0] > splits[1]) std.mem.swap(f64, &splits[0], &splits[1]);
                    if (count == 2 and splits[0] == splits[1]) count = 1;
                }
            }
            var rest = pts;
            var consumed: f64 = 0;
            for (splits[0..count]) |r| {
                const local = (r - consumed) / (1 - consumed);
                const halves = splitCubic(rest, local);
                try addCubic(allocator, halves[0], skiaCubicSegments(halves[0]), out);
                rest = halves[1];
                consumed = r;
            }
            try addCubic(allocator, rest, skiaCubicSegments(rest), out);
        },
    }
}

fn splitCubic(p: [4]Point, t: f64) [2][4]Point {
    const ab = p[0].lerp(p[1], t);
    const bc = p[1].lerp(p[2], t);
    const cd = p[2].lerp(p[3], t);
    const abc = ab.lerp(bc, t);
    const bcd = bc.lerp(cd, t);
    const m = abc.lerp(bcd, t);
    return .{ .{ p[0], ab, abc, m }, .{ m, bcd, cd, p[3] } };
}

fn addCubic(allocator: Allocator, pts: [4]Point, n: usize, out: *Polygons) !void {
    for (1..n + 1) |i| {
        const u = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n));
        const v = 1 - u;
        const b0 = v * v * v;
        const b1 = 3 * v * v * u;
        const b2 = 3 * v * u * u;
        const b3 = u * u * u;
        try out.add(allocator, .{
            .x = b0 * pts[0].x + b1 * pts[1].x + b2 * pts[2].x + b3 * pts[3].x,
            .y = b0 * pts[0].y + b1 * pts[1].y + b2 * pts[2].y + b3 * pts[3].y,
        });
    }
}

/// Coordinates in Skia's 26.6 fixed point, scaled up 4x for antialiasing.
fn fdot6(v: f64) i64 {
    const scaled = v * 256;
    if (!(@abs(scaled) < 1e15)) return 0;
    return @intFromFloat(scaled);
}

/// SkEdge's diff_to_shift: segments as a power of two from how far the
/// curve strays from its chord.
fn diffToShift(dx: i64, dy: i64) u6 {
    var ax = @abs(dx);
    const ay = @abs(dy);
    // A cheap distance: max + min/2.
    const dist: u64 = if (ax > ay) ax + (ay >> 1) else blk: {
        ax = ay + (ax >> 1);
        break :blk ax;
    };
    const d = (dist + (1 << 4)) >> 5;
    if (d == 0) return 0;
    const bits: u7 = 64 - @as(u7, @clz(d));
    return @intCast(bits >> 1);
}

fn skiaQuadSegments(p0: Point, c: Point, p: Point) usize {
    const dx = (2 * fdot6(c.x) - fdot6(p0.x) - fdot6(p.x)) >> 2;
    const dy = (2 * fdot6(c.y) - fdot6(p0.y) - fdot6(p.y)) >> 2;
    var shift = diffToShift(dx, dy);
    if (shift == 0) shift = 1;
    if (shift > 6) shift = 6;
    return @as(usize, 1) << shift;
}

fn skiaCubicSegments(pts: [4]Point) usize {
    const delta = struct {
        fn f(a: i64, b: i64, c: i64, d: i64) i64 {
            const one_third = @divFloor((a * 8 - b * 15 + 6 * c + d) * 19, 512);
            const two_third = @divFloor((a + 6 * b - c * 15 + d * 8) * 19, 512);
            return @max(@as(i64, @intCast(@abs(one_third))), @as(i64, @intCast(@abs(two_third))));
        }
    }.f;
    const dx = delta(fdot6(pts[0].x), fdot6(pts[1].x), fdot6(pts[2].x), fdot6(pts[3].x));
    const dy = delta(fdot6(pts[0].y), fdot6(pts[1].y), fdot6(pts[2].y), fdot6(pts[3].y));
    var shift: u7 = @as(u7, diffToShift(dx, dy)) + 1;
    if (shift > 6) shift = 6;
    return @as(usize, 1) << @intCast(shift);
}

const Conic = struct {
    p0: Point,
    p1: Point,
    p2: Point,
    w: f64,

    /// SkConic::computeQuadPOW2: how many halvings before a quadratic
    /// through the same control point is within `tol`.
    fn quadPow2(self: Conic, tol: f64) u3 {
        const a = self.w - 1;
        const k = a / (4 * (2 + a));
        const x = k * (self.p0.x - 2 * self.p1.x + self.p2.x);
        const y = k * (self.p0.y - 2 * self.p1.y + self.p2.y);
        var err = @sqrt(x * x + y * y);
        var pow2: u3 = 0;
        while (pow2 < 5) : (pow2 += 1) {
            if (err <= tol) break;
            err *= 0.25;
        }
        return pow2;
    }

    /// SkConic::chop: the two halves.
    fn chop(self: Conic) [2]Conic {
        const scale = 1 / (1 + self.w);
        const new_w = @sqrt(0.5 + self.w * 0.5);
        const wp1 = self.p1.scale(self.w);
        const m = self.p0.add(wp1.scale(2)).add(self.p2).scale(scale * 0.5);
        return .{
            .{ .p0 = self.p0, .p1 = self.p0.add(wp1).scale(scale), .p2 = m, .w = new_w },
            .{ .p0 = m, .p1 = wp1.add(self.p2).scale(scale), .p2 = self.p2, .w = new_w },
        };
    }

    /// The conic as 2^level quadratics (each using its piece's control
    /// point, as SkConic::chopIntoQuadsPOW2 does), flattened.
    fn flatten(self: Conic, allocator: Allocator, level: u3, flatness: Flatness, out: *Polygons) !void {
        if (level == 0) return flattenQuad(allocator, self.p0, self.p1, self.p2, flatness, out);
        const halves = self.chop();
        try halves[0].flatten(allocator, level - 1, flatness, out);
        try halves[1].flatten(allocator, level - 1, flatness, out);
    }
};

fn segmentCount(err: f64, tolerance: f64) usize {
    if (!(err > tolerance)) return 1;
    const n = @ceil(@sqrt(err / tolerance));
    if (!(n < 4096)) return 4096;
    return @intFromFloat(n);
}

/// Parses SVG path data into `self` (the Path2D(string) constructor). Per
/// SVG's error handling, everything up to the first error is kept.
pub fn parseSvg(self: *Path, allocator: Allocator, data: []const u8) !void {
    const sk = &self.sk;
    var s: SvgScanner = .{ .data = data };
    var command: u8 = 0;
    var last_control: ?Point = null;
    var last_quad: ?Point = null;
    var current: Point = .{ .x = 0, .y = 0 };
    var subpath_start: Point = .{ .x = 0, .y = 0 };
    const identity: Transform = .{};

    s.skipSpace();
    if (s.peek()) |c| {
        if (c != 'M' and c != 'm') return;
    }
    while (true) {
        s.skipSpace();
        const c = s.peek() orelse return;
        if (std.ascii.isAlphabetic(c)) {
            command = c;
            s.pos += 1;
        } else if (command == 0 or command == 'Z' or command == 'z') {
            return;
        } else if (command == 'M') {
            command = 'L';
        } else if (command == 'm') {
            command = 'l';
        }
        const rel = std.ascii.isLower(command);
        const base: Point = if (rel) current else .{ .x = 0, .y = 0 };
        var next_control: ?Point = null;
        var next_quad: ?Point = null;
        switch (std.ascii.toUpper(command)) {
            'M' => {
                const p = (s.point() orelse return).add(base).round32();
                try self.moveTo(allocator, p);
                try sk.moveTo(allocator, p.x, p.y);
                current = p;
                subpath_start = p;
            },
            'L' => {
                const p = (s.point() orelse return).add(base).round32();
                try self.lineTo(allocator, p);
                try sk.lineTo(allocator, p.x, p.y);
                current = p;
            },
            'H' => {
                const x = s.number() orelse return;
                const p: Point = .{ .x = @as(f32, @floatCast(x + base.x)), .y = current.y };
                try self.lineTo(allocator, p);
                try sk.lineTo(allocator, p.x, p.y);
                current = p;
            },
            'V' => {
                const y = s.number() orelse return;
                const p: Point = .{ .x = current.x, .y = @as(f32, @floatCast(y + base.y)) };
                try self.lineTo(allocator, p);
                try sk.lineTo(allocator, p.x, p.y);
                current = p;
            },
            'C' => {
                const c1 = (s.point() orelse return).add(base).round32();
                const c2 = (s.point() orelse return).add(base).round32();
                const p = (s.point() orelse return).add(base).round32();
                try self.cubicTo(allocator, c1, c2, p);
                try sk.cubicTo(allocator, c1.x, c1.y, c2.x, c2.y, p.x, p.y);
                next_control = c2;
                current = p;
            },
            'S' => {
                const c2 = (s.point() orelse return).add(base).round32();
                const p = (s.point() orelse return).add(base).round32();
                const c1 = if (last_control) |lc| current.scale(2).sub(lc).round32() else current;
                try self.cubicTo(allocator, c1, c2, p);
                try sk.cubicTo(allocator, c1.x, c1.y, c2.x, c2.y, p.x, p.y);
                next_control = c2;
                current = p;
            },
            'Q' => {
                const c1 = (s.point() orelse return).add(base).round32();
                const p = (s.point() orelse return).add(base).round32();
                try self.quadTo(allocator, c1, p);
                try sk.quadTo(allocator, c1.x, c1.y, p.x, p.y);
                next_quad = c1;
                current = p;
            },
            'T' => {
                const p = (s.point() orelse return).add(base).round32();
                const c1 = if (last_quad) |lq| current.scale(2).sub(lq).round32() else current;
                try self.quadTo(allocator, c1, p);
                try sk.quadTo(allocator, c1.x, c1.y, p.x, p.y);
                next_quad = c1;
                current = p;
            },
            'A' => {
                const rx = s.number() orelse return;
                const ry = s.number() orelse return;
                const angle = s.number() orelse return;
                const large = s.flag() orelse return;
                const sweep = s.flag() orelse return;
                const p = (s.point() orelse return).add(base).round32();
                try self.svgArc(allocator, identity, current, rx, ry, angle, large, sweep, p);
                try sk.svgArcTo(allocator, rx, ry, angle, large, sweep, p.x, p.y);
                current = p;
            },
            'Z' => {
                try self.close(allocator);
                try sk.closePath(allocator);
                current = subpath_start;
            },
            else => return,
        }
        last_control = next_control;
        last_quad = next_quad;
    }
}

/// SVG's endpoint arc parameterization, converted to center form.
fn svgArc(self: *Path, allocator: Allocator, t: Transform, p0: Point, rx_: f64, ry_: f64, angle_deg: f64, large: bool, sweep: bool, p1: Point) !void {
    var rx = @abs(rx_);
    var ry = @abs(ry_);
    if (p0.eql(p1)) return;
    if (rx == 0 or ry == 0) return self.lineTo(allocator, t.apply(p1));
    const phi = angle_deg * std.math.pi / 180;
    const cos_phi = @cos(phi);
    const sin_phi = @sin(phi);
    const dx = (p0.x - p1.x) / 2;
    const dy = (p0.y - p1.y) / 2;
    const x1p = cos_phi * dx + sin_phi * dy;
    const y1p = -sin_phi * dx + cos_phi * dy;
    const lambda = (x1p * x1p) / (rx * rx) + (y1p * y1p) / (ry * ry);
    if (lambda > 1) {
        rx *= @sqrt(lambda);
        ry *= @sqrt(lambda);
    }
    const num = rx * rx * ry * ry - rx * rx * y1p * y1p - ry * ry * x1p * x1p;
    const den = rx * rx * y1p * y1p + ry * ry * x1p * x1p;
    var coef = @sqrt(@max(0, num / den));
    if (large == sweep) coef = -coef;
    const cxp = coef * rx * y1p / ry;
    const cyp = -coef * ry * x1p / rx;
    const cx = cos_phi * cxp - sin_phi * cyp + (p0.x + p1.x) / 2;
    const cy = sin_phi * cxp + cos_phi * cyp + (p0.y + p1.y) / 2;
    const start = std.math.atan2((y1p - cyp) / ry, (x1p - cxp) / rx);
    var delta = std.math.atan2((-y1p - cyp) / ry, (-x1p - cxp) / rx) - start;
    if (sweep and delta < 0) delta += two_pi;
    if (!sweep and delta > 0) delta -= two_pi;
    try self.ellipseArc(allocator, t, cx, cy, rx, ry, phi, start, start + delta);
}

const SvgScanner = struct {
    data: []const u8,
    pos: usize = 0,

    fn peek(self: *const SvgScanner) ?u8 {
        return if (self.pos < self.data.len) self.data[self.pos] else null;
    }

    fn skipSpace(self: *SvgScanner) void {
        while (self.peek()) |c| {
            if (c != ' ' and c != '\t' and c != '\n' and c != '\r' and c != '\x0c') return;
            self.pos += 1;
        }
    }

    fn skipSeparator(self: *SvgScanner) void {
        self.skipSpace();
        if (self.peek() == ',') {
            self.pos += 1;
            self.skipSpace();
        }
    }

    fn number(self: *SvgScanner) ?f64 {
        self.skipSpace();
        const begin = self.pos;
        var i = self.pos;
        const d = self.data;
        if (i < d.len and (d[i] == '+' or d[i] == '-')) i += 1;
        var digits = false;
        while (i < d.len and std.ascii.isDigit(d[i])) : (i += 1) digits = true;
        if (i < d.len and d[i] == '.') {
            i += 1;
            while (i < d.len and std.ascii.isDigit(d[i])) : (i += 1) digits = true;
        }
        if (!digits) return null;
        if (i < d.len and (d[i] == 'e' or d[i] == 'E')) {
            var j = i + 1;
            if (j < d.len and (d[j] == '+' or d[j] == '-')) j += 1;
            if (j < d.len and std.ascii.isDigit(d[j])) {
                while (j < d.len and std.ascii.isDigit(d[j])) j += 1;
                i = j;
            }
        }
        const value = std.fmt.parseFloat(f64, d[begin..i]) catch return null;
        if (!std.math.isFinite(value)) return null;
        self.pos = i;
        self.skipSeparator();
        return value;
    }

    fn flag(self: *SvgScanner) ?bool {
        self.skipSpace();
        const c = self.peek() orelse return null;
        if (c != '0' and c != '1') return null;
        self.pos += 1;
        self.skipSeparator();
        return c == '1';
    }

    fn point(self: *SvgScanner) ?Point {
        const x = self.number() orelse return null;
        const y = self.number() orelse return null;
        return .{ .x = x, .y = y };
    }
};

const testing = std.testing;
test "canvas.Path: arc sweep" {
    const full = arcSweep(0, 2 * std.math.pi, true);
    try testing.expectApproxEqAbs(-2 * std.math.pi, full.end, 1e-12);
    const half = arcSweep(0, std.math.pi, false);
    try testing.expectApproxEqAbs(std.math.pi, half.end, 1e-12);
    const wrap = arcSweep(1, 0.5, false);
    try testing.expectApproxEqAbs(0.5 + 2 * std.math.pi, wrap.end, 1e-12);
}

test "canvas.Path: flatten and svg" {
    var path: Path = .{};
    defer path.deinit(testing.allocator);
    try path.parseSvg(testing.allocator, "M10 10 h 80 v 80 h -80 Z m 5 5 l 1 1 x");
    var polys: Polygons = .{};
    defer polys.deinit(testing.allocator);
    try path.flatten(testing.allocator, .{}, 0.1, &polys);
    try testing.expectEqual(2, polys.contours.items.len);
    try testing.expectEqual(true, polys.contours.items[0].closed);
    try testing.expectEqual(4, polys.contours.items[0].len);
    const last = polys.contourPoints(polys.contours.items[1]);
    try testing.expectEqual(16, last[1].x);

    path.reset();
    polys.points.clearRetainingCapacity();
    polys.contours.clearRetainingCapacity();
    try path.ellipseArc(testing.allocator, .{}, 0, 0, 10, 10, 0, 0, 2 * std.math.pi);
    try path.flatten(testing.allocator, .{}, 0.01, &polys);
    // Within the quarter pixel Skia allows its quadratics.
    for (polys.points.items) |p| {
        try testing.expectApproxEqAbs(10, p.length(), 0.05);
    }
}
