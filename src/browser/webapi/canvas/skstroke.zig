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

//! Skia's path stroker (SkStroke.cpp, SkStrokerPriv.cpp): the outline of a
//! stroke, its curves offset as quads found by bisection until they are
//! within a quarter of a unit of the true offset. Chrome's scaler strokes
//! strokeText's glyphs with it, in the text's own space.

const std = @import("std");

const hairline = @import("hairline.zig");
const skgeom = @import("skgeom.zig");

const Allocator = std.mem.Allocator;
const Builder = skgeom.Builder;
const Point = skgeom.Point;

pub const Cap = enum { butt, round, square };
pub const Join = enum { miter, round, bevel };

/// SkStrokeRec's stroke settings.
pub const Style = struct {
    width: f32,
    miter_limit: f32 = 4,
    cap: Cap = .butt,
    join: Join = .miter,
    res_scale: f32 = 1,
    /// The shape with its stroke (kStrokeAndFill_Style).
    and_fill: bool = false,
};

const nearly_zero = skgeom.nearly_zero;

// Vectors ----------------------------------------------------------------------

fn add(a: Point, b: Point) Point {
    return .{ .x = a.x + b.x, .y = a.y + b.y };
}

fn sub(a: Point, b: Point) Point {
    return .{ .x = a.x - b.x, .y = a.y - b.y };
}

fn scale(a: Point, s: f32) Point {
    return .{ .x = a.x * s, .y = a.y * s };
}

fn neg(a: Point) Point {
    return .{ .x = -a.x, .y = -a.y };
}

fn dot(a: Point, b: Point) f32 {
    return a.x * b.x + a.y * b.y;
}

fn cross(a: Point, b: Point) f32 {
    return a.x * b.y - a.y * b.x;
}

fn eql(a: Point, b: Point) bool {
    return a.x == b.x and a.y == b.y;
}

fn isZero(a: Point) bool {
    return a.x == 0 and a.y == 0;
}

fn canNormalize(dx: f32, dy: f32) bool {
    return std.math.isFinite(dx) and std.math.isFinite(dy) and (dx != 0 or dy != 0);
}

fn degenerateVector(v: Point) bool {
    return !canNormalize(v.x, v.y);
}

/// SkPoint::setLength: null where Skia's returns false (and zeroes it).
fn withLength(v: Point, length: f32) ?Point {
    const r = skgeom.setLength(v, length);
    if (r.x == 0 and r.y == 0) return null;
    return r;
}

fn distanceSqd(a: Point, b: Point) f32 {
    const dx = a.x - b.x;
    const dy = a.y - b.y;
    return dx * dx + dy * dy;
}

fn rotateCCW(p: Point) Point {
    return .{ .x = p.y, .y = -p.x };
}

fn rotateCW(p: Point) Point {
    return .{ .x = -p.y, .y = p.x };
}

fn nearlyZeroTol(x: f32, tol: f32) bool {
    return @abs(x) <= tol;
}

/// sk_ieee_float_divide.
fn ieeeDivide(n: f32, d: f32) f32 {
    @setFloatMode(.strict);
    return n / d;
}

// Geometry ---------------------------------------------------------------------

/// SkEvalQuadAt.
pub fn evalQuadAt(q: [3]Point, t: f32) Point {
    const c = q[0];
    const b: Point = .{ .x = 2 * (q[1].x - c.x), .y = 2 * (q[1].y - c.y) };
    const a: Point = .{ .x = q[2].x - 2 * q[1].x + c.x, .y = q[2].y - 2 * q[1].y + c.y };
    return .{ .x = (a.x * t + b.x) * t + c.x, .y = (a.y * t + b.y) * t + c.y };
}

/// SkEvalQuadTangentAt.
fn evalQuadTangentAt(q: [3]Point, t: f32) Point {
    if ((t == 0 and eql(q[0], q[1])) or (t == 1 and eql(q[1], q[2]))) return sub(q[2], q[0]);
    const b = sub(q[1], q[0]);
    const a = sub(sub(q[2], q[1]), b);
    const tt: Point = .{ .x = a.x * t + b.x, .y = a.y * t + b.y };
    return add(tt, tt);
}

/// SkFindQuadMaxCurvature.
fn findQuadMaxCurvature(src: [3]Point) f32 {
    const ax = src[1].x - src[0].x;
    const ay = src[1].y - src[0].y;
    const bx = src[0].x - src[1].x - src[1].x + src[2].x;
    const by = src[0].y - src[1].y - src[1].y + src[2].y;
    var numer = -(ax * bx + ay * by);
    var denom = bx * bx + by * by;
    if (denom < 0) {
        numer = -numer;
        denom = -denom;
    }
    if (numer <= 0) return 0;
    if (numer >= denom) return 1;
    return numer / denom;
}

/// SkEvalCubicAt's point.
pub fn evalCubicAt(c: [4]Point, t: f32) Point {
    var out: Point = undefined;
    inline for (.{ "x", "y" }) |f| {
        const p0 = @field(c[0], f);
        const p1 = @field(c[1], f);
        const p2 = @field(c[2], f);
        const p3 = @field(c[3], f);
        const a = p3 + 3 * (p1 - p2) - p0;
        const b = 3 * (p2 - 2 * p1 + p0);
        const cc = 3 * (p1 - p0);
        @field(out, f) = ((a * t + b) * t + cc) * t + p0;
    }
    return out;
}

/// eval_cubic_derivative.
fn cubicDerivative(c: [4]Point, t: f32) Point {
    var out: Point = undefined;
    inline for (.{ "x", "y" }) |f| {
        const p0 = @field(c[0], f);
        const p1 = @field(c[1], f);
        const p2 = @field(c[2], f);
        const p3 = @field(c[3], f);
        const a = p3 + 3 * (p1 - p2) - p0;
        const b = 2 * (p2 - 2 * p1 + p0);
        const cc = p1 - p0;
        @field(out, f) = (a * t + b) * t + cc;
    }
    return out;
}

/// SkEvalCubicAt's tangent.
fn evalCubicTangentAt(c: [4]Point, t: f32) Point {
    if ((t == 0 and eql(c[0], c[1])) or (t == 1 and eql(c[2], c[3]))) {
        var tangent = if (t == 0) sub(c[2], c[0]) else sub(c[3], c[1]);
        if (tangent.x == 0 and tangent.y == 0) tangent = sub(c[3], c[0]);
        return tangent;
    }
    return cubicDerivative(c, t);
}

/// SkFindCubicInflections.
fn findCubicInflections(src: [4]Point, ts: *[2]f32) usize {
    const ax = src[1].x - src[0].x;
    const ay = src[1].y - src[0].y;
    const bx = src[2].x - 2 * src[1].x + src[0].x;
    const by = src[2].y - 2 * src[1].y + src[0].y;
    const cx = src[3].x + 3 * (src[1].x - src[2].x) - src[0].x;
    const cy = src[3].y + 3 * (src[1].y - src[2].y) - src[0].y;
    return skgeom.findUnitQuadRoots(bx * cy - by * cx, ax * cy - ay * cx, ax * by - ay * bx, ts);
}

fn onSameSide(src: [4]Point, test_index: usize, line_index: usize) bool {
    const origin = src[line_index];
    const line = sub(src[line_index + 1], origin);
    var crosses: [2]f32 = undefined;
    for (0..2) |i| crosses[i] = cross(line, sub(src[test_index + i], origin));
    return crosses[0] * crosses[1] >= 0;
}

/// SkFindCubicCusp: where the cubic doubles back on itself, or -1.
fn findCubicCusp(src: [4]Point) f32 {
    if (eql(src[0], src[1])) return -1;
    if (eql(src[2], src[3])) return -1;
    if (onSameSide(src, 0, 2) or onSameSide(src, 2, 0)) return -1;
    var max_curvature: [3]f32 = undefined;
    const roots = hairline.findCubicMaxCurvature(src, &max_curvature);
    for (max_curvature[0..roots]) |t| {
        if (0 >= t or t >= 1) continue;
        const d = cubicDerivative(src, t);
        const magnitude = dot(d, d);
        const precision = (distanceSqd(src[1], src[0]) + distanceSqd(src[2], src[1]) + distanceSqd(src[3], src[2])) * 1e-8;
        if (magnitude < precision) return t;
    }
    return -1;
}

/// The squared distance from `pt` to the segment `a`-`b` (pt_to_line).
fn ptToLine(pt: Point, a: Point, b: Point) f32 {
    const dxy = sub(b, a);
    const ab0 = sub(pt, a);
    const t = ieeeDivide(dot(dxy, ab0), dot(dxy, dxy));
    if (t >= 0 and t <= 1) {
        const hit: Point = .{ .x = a.x * (1 - t) + b.x * t, .y = a.y * (1 - t) + b.y * t };
        return distanceSqd(hit, pt);
    }
    return distanceSqd(pt, a);
}

fn ptToTangentLine(pt: Point, start: Point, tangent: Point) f32 {
    const ab0 = sub(pt, start);
    const t = ieeeDivide(dot(tangent, ab0), dot(tangent, tangent));
    if (t >= 0 and t <= 1) {
        const hit = add(start, scale(tangent, t));
        return distanceSqd(hit, pt);
    }
    return distanceSqd(pt, start);
}

fn cubicInLine(c: [4]Point) bool {
    var pt_max: f32 = -1;
    var outer1: usize = 0;
    var outer2: usize = 0;
    for (0..3) |index| {
        for (index + 1..4) |inner| {
            const d = sub(c[inner], c[index]);
            const test_max = @max(@abs(d.x), @abs(d.y));
            if (pt_max < test_max) {
                outer1 = index;
                outer2 = inner;
                pt_max = test_max;
            }
        }
    }
    const mid1 = (1 + (@as(usize, 2) >> @intCast(outer2))) >> @intCast(outer1);
    const mid2 = outer1 ^ outer2 ^ mid1;
    const slop = pt_max * pt_max * 0.00001;
    return ptToLine(c[mid1], c[outer1], c[outer2]) <= slop and ptToLine(c[mid2], c[outer1], c[outer2]) <= slop;
}

fn quadInLine(q: [3]Point) bool {
    var pt_max: f32 = -1;
    var outer1: usize = 0;
    var outer2: usize = 0;
    for (0..2) |index| {
        for (index + 1..3) |inner| {
            const d = sub(q[inner], q[index]);
            const test_max = @max(@abs(d.x), @abs(d.y));
            if (pt_max < test_max) {
                outer1 = index;
                outer2 = inner;
                pt_max = test_max;
            }
        }
    }
    const mid = outer1 ^ outer2 ^ 3;
    const curvature_slop: f32 = 0.000005;
    const slop = pt_max * pt_max * curvature_slop;
    return ptToLine(q[mid], q[outer1], q[outer2]) <= slop;
}

fn intersectQuadRay(line: [2]Point, quad: [3]Point, roots: *[2]f32) usize {
    const vec = sub(line[1], line[0]);
    var r: [3]f32 = undefined;
    for (0..3) |n| r[n] = cross(vec, sub(quad[n], line[0]));
    var a = r[2];
    var b = r[1];
    const c = r[0];
    a += c - 2 * b;
    b -= c;
    return skgeom.findUnitQuadRoots(a, 2 * b, c, roots);
}

fn pointsWithinDist(near: Point, far: Point, limit: f32) bool {
    return distanceSqd(near, far) <= limit * limit;
}

fn sharpAngle(q: [3]Point) bool {
    var smaller = sub(q[1], q[0]);
    var larger = sub(q[1], q[2]);
    const smaller_len = dot(smaller, smaller);
    var larger_len = dot(larger, larger);
    if (smaller_len > larger_len) {
        std.mem.swap(Point, &smaller, &larger);
        larger_len = smaller_len;
    }
    smaller = withLength(smaller, larger_len) orelse return false;
    return dot(smaller, larger) > 0;
}

// Builder helpers --------------------------------------------------------------

/// SkPathBuilder::setLastPoint.
fn setLastPoint(b: *Builder, p: Point) void {
    const pts = b.points.items;
    if (pts.len > 0) pts[pts.len - 1] = p;
}

/// SkPathBuilder::privateReversePathTo: the last contour of `src`, backwards.
fn reversePathTo(allocator: Allocator, dst: *Builder, src: *const Builder) !void {
    const verbs = src.verbs.items;
    if (verbs.len == 0) return;
    const pts = src.points.items;
    // From the last point back: each segment's start, which the point
    // before its own points is.
    var pi: usize = pts.len - 1;
    var wi: usize = src.weights.items.len;
    var vi: usize = verbs.len;
    while (vi > 0) {
        vi -= 1;
        const v = verbs[vi];
        if (v == .move) return;
        pi -= skgeom.ptsInVerb(v);
        const p = pts[pi..];
        switch (v) {
            .move => unreachable,
            .line => try dst.lineTo(allocator, p[0]),
            .quad => try dst.quadTo(allocator, p[1], p[0]),
            .conic => {
                wi -= 1;
                try dst.conicTo(allocator, p[1], p[0], src.weights.items[wi]);
            },
            .cubic => try dst.cubicTo(allocator, p[2], p[1], p[0]),
            .close => {},
        }
    }
}

/// SkPathBuilder::addPath, appended.
fn appendPath(allocator: Allocator, dst: *Builder, src: *const Builder) !void {
    const base = dst.points.items.len;
    try dst.verbs.appendSlice(allocator, src.verbs.items);
    try dst.points.appendSlice(allocator, src.points.items);
    try dst.weights.appendSlice(allocator, src.weights.items);
    dst.last_move = base + src.last_move;
}

fn isZeroLengthSincePoint(pts: []const Point, start: usize) bool {
    if (pts.len < start + 2) return true;
    const first = pts[start];
    for (pts[start + 1 ..]) |p| {
        if (!eql(first, p)) return false;
    }
    return true;
}

// Joins and caps (SkStrokerPriv) --------------------------------------------

fn isClockwise(before: Point, after: Point) bool {
    return before.x * after.y > before.y * after.x;
}

const AngleType = enum { nearly_180, sharp, shallow, nearly_line };

fn dot2AngleType(d: f32) AngleType {
    if (d >= 0) return if (nearlyZeroTol(1 - d, nearly_zero)) .nearly_line else .shallow;
    return if (nearlyZeroTol(1 + d, nearly_zero)) .nearly_180 else .sharp;
}

fn handleInnerJoin(allocator: Allocator, inner: *Builder, pivot: Point, after: Point) !void {
    // Through the pivot, so a radius larger than the segments doesn't show
    // a diagonal.
    try inner.lineTo(allocator, pivot);
    try inner.lineTo(allocator, .{ .x = pivot.x - after.x, .y = pivot.y - after.y });
}

fn join(allocator: Allocator, kind: Join, outer_: *Builder, inner_: *Builder, before_unit: Point, pivot: Point, after_unit: Point, radius: f32, inv_miter_limit: f32, prev_is_line: bool, curr_is_line_: bool) !void {
    var outer = outer_;
    var inner = inner_;
    switch (kind) {
        .bevel => {
            var after = scale(after_unit, radius);
            if (!isClockwise(before_unit, after_unit)) {
                std.mem.swap(*Builder, &outer, &inner);
                after = neg(after);
            }
            try outer.lineTo(allocator, .{ .x = pivot.x + after.x, .y = pivot.y + after.y });
            try handleInnerJoin(allocator, inner, pivot, after);
        },
        .round => {
            const angle = dot2AngleType(dot(before_unit, after_unit));
            if (angle == .nearly_line) return;
            var before = before_unit;
            var after = after_unit;
            var dir: skgeom.Direction = .cw;
            if (!isClockwise(before, after)) {
                std.mem.swap(*Builder, &outer, &inner);
                before = neg(before);
                after = neg(after);
                dir = .ccw;
            }
            const m: skgeom.Matrix = .{ .sx = radius, .sy = radius, .tx = pivot.x, .ty = pivot.y };
            var conics: [5]skgeom.Conic = undefined;
            const count = skgeom.buildUnitArc(before, after, dir, m, &conics);
            if (count > 0) {
                for (conics[0..count]) |c| try outer.conicTo(allocator, c.pts[1], c.pts[2], c.w);
                after = scale(after, radius);
                try handleInnerJoin(allocator, inner, pivot, after);
            }
        },
        .miter => {
            var curr_is_line = curr_is_line_;
            const dot_prod = dot(before_unit, after_unit);
            const angle = dot2AngleType(dot_prod);
            var before = before_unit;
            var after = after_unit;
            if (angle == .nearly_line) return;
            blunt: {
                if (angle == .nearly_180) {
                    curr_is_line = false;
                    break :blunt;
                }
                const ccw = !isClockwise(before, after);
                if (ccw) {
                    std.mem.swap(*Builder, &outer, &inner);
                    before = neg(before);
                    after = neg(after);
                }
                var mid: Point = undefined;
                const one_over_sqrt2: f32 = 0.707106781;
                if (dot_prod == 0 and inv_miter_limit <= one_over_sqrt2) {
                    mid = scale(add(before, after), radius);
                } else {
                    const sin_half = @sqrt((1 + dot_prod) / 2);
                    if (sin_half < inv_miter_limit) {
                        curr_is_line = false;
                        break :blunt;
                    }
                    if (angle == .sharp) {
                        mid = .{ .x = after.y - before.y, .y = before.x - after.x };
                        if (ccw) mid = neg(mid);
                    } else {
                        mid = add(before, after);
                    }
                    mid = skgeom.setLength(mid, radius / sin_half);
                }
                if (prev_is_line) {
                    setLastPoint(outer, add(pivot, mid));
                } else {
                    try outer.lineTo(allocator, add(pivot, mid));
                }
            }
            after = scale(after, radius);
            if (!curr_is_line) try outer.lineTo(allocator, .{ .x = pivot.x + after.x, .y = pivot.y + after.y });
            try handleInnerJoin(allocator, inner, pivot, after);
        },
    }
}

fn capTo(allocator: Allocator, kind: Cap, sink: *Builder, pivot: Point, normal: Point, stop: Point, extend_last: bool) !void {
    switch (kind) {
        .butt => try sink.lineTo(allocator, stop),
        .round => {
            const parallel = rotateCW(normal);
            const center = add(pivot, parallel);
            try sink.conicTo(allocator, add(center, normal), center, skgeom.root2_over_2);
            try sink.conicTo(allocator, sub(center, normal), stop, skgeom.root2_over_2);
        },
        .square => {
            const parallel = rotateCW(normal);
            if (extend_last) {
                setLastPoint(sink, add(add(pivot, normal), parallel));
                try sink.lineTo(allocator, add(sub(pivot, normal), parallel));
            } else {
                try sink.lineTo(allocator, add(add(pivot, normal), parallel));
                try sink.lineTo(allocator, add(sub(pivot, normal), parallel));
                try sink.lineTo(allocator, stop);
            }
        },
    }
}

// The stroker -----------------------------------------------------------------

/// SkQuadConstruct: the offset quad being fitted to part of a curve.
const QuadConstruct = struct {
    quad: [3]Point = undefined,
    tangent_start: Point = undefined,
    tangent_end: Point = undefined,
    start_t: f32 = 0,
    mid_t: f32 = 0,
    end_t: f32 = 0,
    start_set: bool = false,
    end_set: bool = false,
    opposite_tangents: bool = false,

    fn init(self: *QuadConstruct, start: f32, end: f32) bool {
        self.start_t = start;
        self.mid_t = (start + end) * 0.5;
        self.end_t = end;
        self.start_set = false;
        self.end_set = false;
        return self.start_t < self.mid_t and self.mid_t < self.end_t;
    }

    fn initWithStart(self: *QuadConstruct, parent: *const QuadConstruct) bool {
        if (!self.init(parent.start_t, parent.mid_t)) return false;
        self.quad[0] = parent.quad[0];
        self.tangent_start = parent.tangent_start;
        self.start_set = true;
        return true;
    }

    fn initWithEnd(self: *QuadConstruct, parent: *const QuadConstruct) bool {
        if (!self.init(parent.mid_t, parent.end_t)) return false;
        self.quad[2] = parent.quad[2];
        self.tangent_end = parent.tangent_end;
        self.end_set = true;
        return true;
    }
};

const StrokeType = enum(i2) { outer = 1, inner = -1 };
const ResultType = enum { split, degenerate, quad };
const ReductionType = enum { point, line, quad, degenerate, degenerate2, degenerate3 };
const RayType = enum { ctrl_pt, result };

/// kRecursiveLimits: tangent, cubic, conic, quad.
const recursive_limits = [4]u32{ 5 * 3, 24, 11 * 3, 11 * 3 };

const Stroker = struct {
    allocator: Allocator,
    radius: f32,
    inv_miter_limit: f32,
    res_scale: f32,
    inv_res_scale: f32,
    inv_res_scale_squared: f32,

    first_normal: Point = undefined,
    prev_normal: Point = undefined,
    first_unit_normal: Point = undefined,
    prev_unit_normal: Point = undefined,
    first_pt: Point = undefined,
    prev_pt: Point = undefined,
    first_outer_pt: Point = undefined,
    first_outer_pt_index: usize = 0,
    segment_count: i32 = -1,
    prev_is_line: bool = false,

    cap: Cap,
    joiner: Join,
    /// A filled convex shape of lines is covered by its stroke's outer edge.
    ignore_center: bool = false,

    inner: Builder = .{},
    outer: Builder = .{},
    cusper: Builder = .{},

    stroke_type: StrokeType = .outer,
    recursion_depth: u32 = 0,
    found_tangents: bool = false,
    join_completed: bool = false,

    fn deinit(self: *Stroker) void {
        self.inner.deinit(self.allocator);
        self.outer.deinit(self.allocator);
        self.cusper.deinit(self.allocator);
    }

    fn sink(self: *Stroker) *Builder {
        return if (self.stroke_type == .outer) &self.outer else &self.inner;
    }

    fn setNormalUnitNormal(self: *const Stroker, before: Point, after: Point, normal: *Point, unit_normal: *Point) bool {
        const u = withLength(.{ .x = (after.x - before.x) * self.res_scale, .y = (after.y - before.y) * self.res_scale }, 1) orelse return false;
        unit_normal.* = rotateCCW(u);
        normal.* = scale(unit_normal.*, self.radius);
        return true;
    }

    fn setNormalUnitNormalVec(self: *const Stroker, vec: Point, normal: *Point, unit_normal: *Point) bool {
        const u = withLength(vec, 1) orelse return false;
        unit_normal.* = rotateCCW(u);
        normal.* = scale(unit_normal.*, self.radius);
        return true;
    }

    fn preJoinTo(self: *Stroker, curr: Point, normal: *Point, unit_normal: *Point, curr_is_line: bool) !bool {
        if (!self.setNormalUnitNormal(self.prev_pt, curr, normal, unit_normal)) {
            if (self.cap == .butt) return false;
            // Square and round caps draw a zero-length segment upright.
            normal.* = .{ .x = self.radius, .y = 0 };
            unit_normal.* = .{ .x = 1, .y = 0 };
        }
        if (self.segment_count == 0) {
            self.first_normal = normal.*;
            self.first_unit_normal = unit_normal.*;
            self.first_outer_pt = add(self.prev_pt, normal.*);
            try self.outer.moveTo(self.allocator, self.first_outer_pt);
            try self.inner.moveTo(self.allocator, sub(self.prev_pt, normal.*));
        } else {
            try join(self.allocator, self.joiner, &self.outer, &self.inner, self.prev_unit_normal, self.prev_pt, unit_normal.*, self.radius, self.inv_miter_limit, self.prev_is_line, curr_is_line);
        }
        self.prev_is_line = curr_is_line;
        return true;
    }

    fn postJoinTo(self: *Stroker, curr: Point, normal: Point, unit_normal: Point) void {
        self.join_completed = true;
        self.prev_pt = curr;
        self.prev_unit_normal = unit_normal;
        self.prev_normal = normal;
        self.segment_count += 1;
    }

    fn finishContour(self: *Stroker, close: bool, curr_is_line: bool) !void {
        const a = self.allocator;
        if (self.segment_count > 0) {
            if (close) {
                try join(a, self.joiner, &self.outer, &self.inner, self.prev_unit_normal, self.prev_pt, self.first_unit_normal, self.radius, self.inv_miter_limit, self.prev_is_line, curr_is_line);
                try self.outer.close(a);
                if (self.ignore_center) {
                    // The larger of the two is all that shows.
                    const o = skgeom.Rect.bounds(self.outer.points.items);
                    const in = skgeom.Rect.bounds(self.inner.points.items);
                    if (!(o.left <= in.left and o.top <= in.top and o.right >= in.right and o.bottom >= in.bottom)) {
                        std.mem.swap(Builder, &self.outer, &self.inner);
                    }
                } else if (self.inner.lastPoint()) |pt| {
                    // The inner contour on its own, backwards.
                    try self.outer.moveTo(a, pt);
                    try reversePathTo(a, &self.outer, &self.inner);
                    try self.outer.close(a);
                }
            } else {
                // Caps at the end and the start.
                if (self.inner.lastPoint()) |pt| {
                    try capTo(a, self.cap, &self.outer, self.prev_pt, self.prev_normal, pt, curr_is_line);
                    try reversePathTo(a, &self.outer, &self.inner);
                    try capTo(a, self.cap, &self.outer, self.first_pt, neg(self.first_normal), self.first_outer_pt, self.prev_is_line);
                    try self.outer.close(a);
                }
            }
            if (self.cusper.verbs.items.len > 0) {
                try appendPath(a, &self.outer, &self.cusper);
                self.cusper.reset();
            }
        }
        self.inner.reset();
        self.segment_count = -1;
        self.first_outer_pt_index = self.outer.points.items.len;
    }

    fn moveTo(self: *Stroker, pt: Point) !void {
        if (self.segment_count > 0) try self.finishContour(false, false);
        self.segment_count = 0;
        self.first_pt = pt;
        self.prev_pt = pt;
        self.join_completed = false;
    }

    fn lineToNormal(self: *Stroker, curr: Point, normal: Point) !void {
        try self.outer.lineTo(self.allocator, add(curr, normal));
        try self.inner.lineTo(self.allocator, sub(curr, normal));
    }

    fn lineTo(self: *Stroker, curr: Point, iter: ?*const Iter) !void {
        const teeny = nearlyZeroTol(self.prev_pt.x - curr.x, nearly_zero * self.inv_res_scale) and
            nearlyZeroTol(self.prev_pt.y - curr.y, nearly_zero * self.inv_res_scale);
        if (self.cap == .butt and teeny) return;
        if (teeny and (self.join_completed or (if (iter) |it| hasValidTangent(it.*) else false))) return;
        var normal: Point = undefined;
        var unit_normal: Point = undefined;
        if (!try self.preJoinTo(curr, &normal, &unit_normal, true)) return;
        try self.lineToNormal(curr, normal);
        self.postJoinTo(curr, normal, unit_normal);
    }

    fn setQuadEndNormal(self: *const Stroker, quad: [3]Point, normal_ab: Point, unit_ab: Point, normal_bc: *Point, unit_bc: *Point) void {
        if (!self.setNormalUnitNormal(quad[1], quad[2], normal_bc, unit_bc)) {
            normal_bc.* = normal_ab;
            unit_bc.* = unit_ab;
        }
    }

    fn setCubicEndNormal(self: *const Stroker, cubic: [4]Point, normal_ab: Point, unit_ab: Point, normal_cd: *Point, unit_cd: *Point) void {
        var ab = sub(cubic[1], cubic[0]);
        var cd = sub(cubic[3], cubic[2]);
        var degenerate_ab = degenerateVector(ab);
        var degenerate_cd = degenerateVector(cd);
        if (!(degenerate_ab and degenerate_cd)) {
            if (degenerate_ab) {
                ab = sub(cubic[2], cubic[0]);
                degenerate_ab = degenerateVector(ab);
            }
            if (degenerate_cd) {
                cd = sub(cubic[3], cubic[1]);
                degenerate_cd = degenerateVector(cd);
            }
            if (!degenerate_ab and !degenerate_cd) {
                _ = self.setNormalUnitNormalVec(cd, normal_cd, unit_cd);
                return;
            }
        }
        normal_cd.* = normal_ab;
        unit_cd.* = unit_ab;
    }

    fn initQuad(self: *Stroker, stroke_type: StrokeType, q: *QuadConstruct, t_start: f32, t_end: f32) void {
        self.stroke_type = stroke_type;
        self.found_tangents = false;
        _ = q.init(t_start, t_end);
    }

    fn checkQuadLinear(quad: [3]Point, reduction: *Point) ReductionType {
        const degenerate_ab = degenerateVector(sub(quad[1], quad[0]));
        const degenerate_bc = degenerateVector(sub(quad[2], quad[1]));
        if (degenerate_ab and degenerate_bc) return .point;
        if (degenerate_ab or degenerate_bc) return .line;
        if (!quadInLine(quad)) return .quad;
        const t = findQuadMaxCurvature(quad);
        if (t == 0 or t == 1) return .line;
        reduction.* = evalQuadAt(quad, t);
        return .degenerate;
    }

    fn checkCubicLinear(cubic: [4]Point, reduction: *[3]Point, tangent_pt: *Point) ReductionType {
        const degenerate_ab = degenerateVector(sub(cubic[1], cubic[0]));
        const degenerate_bc = degenerateVector(sub(cubic[2], cubic[1]));
        const degenerate_cd = degenerateVector(sub(cubic[3], cubic[2]));
        if (degenerate_ab and degenerate_bc and degenerate_cd) return .point;
        if (@as(u32, @intFromBool(degenerate_ab)) + @intFromBool(degenerate_bc) + @intFromBool(degenerate_cd) == 2) return .line;
        if (!cubicInLine(cubic)) {
            tangent_pt.* = if (degenerate_ab) cubic[2] else cubic[1];
            return .quad;
        }
        var ts: [3]f32 = undefined;
        const count = hairline.findCubicMaxCurvature(cubic, &ts);
        var r_count: usize = 0;
        for (ts[0..count]) |t| {
            if (0 >= t or t >= 1) continue;
            reduction[r_count] = evalCubicAt(cubic, t);
            if (!eql(reduction[r_count], cubic[0]) and !eql(reduction[r_count], cubic[3])) r_count += 1;
        }
        return switch (r_count) {
            0 => .line,
            1 => .degenerate,
            2 => .degenerate2,
            else => .degenerate3,
        };
    }

    fn quadTo(self: *Stroker, pt1: Point, pt2: Point) !void {
        const quad = [3]Point{ self.prev_pt, pt1, pt2 };
        var reduction: Point = undefined;
        const reduction_type = checkQuadLinear(quad, &reduction);
        if (reduction_type == .point or reduction_type == .line) return self.lineTo(pt2, null);
        if (reduction_type == .degenerate) {
            try self.lineTo(reduction, null);
            const saved = self.joiner;
            self.joiner = .round;
            try self.lineTo(pt2, null);
            self.joiner = saved;
            return;
        }
        var normal_ab: Point = undefined;
        var unit_ab: Point = undefined;
        var normal_bc: Point = undefined;
        var unit_bc: Point = undefined;
        if (!try self.preJoinTo(pt1, &normal_ab, &unit_ab, false)) return self.lineTo(pt2, null);
        var q: QuadConstruct = .{};
        self.initQuad(.outer, &q, 0, 1);
        _ = try self.quadStroke(quad, &q);
        self.initQuad(.inner, &q, 0, 1);
        _ = try self.quadStroke(quad, &q);
        self.setQuadEndNormal(quad, normal_ab, unit_ab, &normal_bc, &unit_bc);
        self.postJoinTo(pt2, normal_bc, unit_bc);
    }

    fn conicTo(self: *Stroker, pt1: Point, pt2: Point, w: f32) !void {
        const conic: skgeom.Conic = .{ .pts = .{ self.prev_pt, pt1, pt2 }, .w = w };
        // CheckConicLinear, which goes by the quad on the same points.
        const degenerate_ab = degenerateVector(sub(pt1, conic.pts[0]));
        const degenerate_bc = degenerateVector(sub(pt2, pt1));
        if (degenerate_ab or degenerate_bc) return self.lineTo(pt2, null);
        if (quadInLine(conic.pts)) {
            const t = findQuadMaxCurvature(conic.pts);
            if (t == 0 or std.math.isNan(t)) return self.lineTo(pt2, null);
            try self.lineTo(conic.evalAt(t), null);
            const saved = self.joiner;
            self.joiner = .round;
            try self.lineTo(pt2, null);
            self.joiner = saved;
            return;
        }
        var normal_ab: Point = undefined;
        var unit_ab: Point = undefined;
        var normal_bc: Point = undefined;
        var unit_bc: Point = undefined;
        if (!try self.preJoinTo(pt1, &normal_ab, &unit_ab, false)) return self.lineTo(pt2, null);
        var q: QuadConstruct = .{};
        self.initQuad(.outer, &q, 0, 1);
        _ = try self.conicStroke(&conic, &q);
        self.initQuad(.inner, &q, 0, 1);
        _ = try self.conicStroke(&conic, &q);
        self.setQuadEndNormal(conic.pts, normal_ab, unit_ab, &normal_bc, &unit_bc);
        self.postJoinTo(pt2, normal_bc, unit_bc);
    }

    fn conicPerpRay(self: *const Stroker, conic: *const skgeom.Conic, t: f32, t_pt: *Point, on_pt: *Point, tangent: ?*Point) void {
        t_pt.* = conic.evalAt(t);
        var dxy = conic.tangentAt(t);
        if (isZero(dxy)) dxy = sub(conic.pts[2], conic.pts[0]);
        self.setRayPts(t_pt.*, dxy, on_pt, tangent);
    }

    fn compareQuadConic(self: *const Stroker, conic: *const skgeom.Conic, q: *QuadConstruct) ResultType {
        var tmp: Point = undefined;
        if (!q.start_set) {
            self.conicPerpRay(conic, q.start_t, &tmp, &q.quad[0], &q.tangent_start);
            q.start_set = true;
        }
        if (!q.end_set) {
            self.conicPerpRay(conic, q.end_t, &tmp, &q.quad[2], &q.tangent_end);
            q.end_set = true;
        }
        const result = self.intersectRay(q, .ctrl_pt);
        if (result != .quad) return result;
        var ray: [2]Point = undefined;
        self.conicPerpRay(conic, q.mid_t, &ray[1], &ray[0], null);
        return self.strokeCloseEnough(q.quad, ray, q);
    }

    fn conicStroke(self: *Stroker, conic: *const skgeom.Conic, q: *QuadConstruct) !bool {
        const result = self.compareQuadConic(conic, q);
        if (result == .quad) {
            try self.sink().quadTo(self.allocator, q.quad[1], q.quad[2]);
            return true;
        }
        if (result == .degenerate) {
            try self.addDegenerateLine(q);
            return true;
        }
        self.recursion_depth += 1;
        if (self.recursion_depth > recursive_limits[2]) return false;
        var half: QuadConstruct = .{};
        _ = half.initWithStart(q);
        if (!try self.conicStroke(conic, &half)) return false;
        _ = half.initWithEnd(q);
        if (!try self.conicStroke(conic, &half)) return false;
        self.recursion_depth -= 1;
        return true;
    }

    fn setRayPts(self: *const Stroker, t_pt: Point, dxy_: Point, on_pt: *Point, tangent: ?*Point) void {
        const dxy = withLength(dxy_, self.radius) orelse Point{ .x = self.radius, .y = 0 };
        const axis_flip: f32 = @floatFromInt(@backingInt(self.stroke_type));
        on_pt.x = t_pt.x + axis_flip * dxy.y;
        on_pt.y = t_pt.y - axis_flip * dxy.x;
        if (tangent) |t| t.* = dxy;
    }

    fn quadPerpRay(self: *const Stroker, quad: [3]Point, t: f32, t_pt: *Point, on_pt: *Point, tangent: ?*Point) void {
        t_pt.* = evalQuadAt(quad, t);
        var dxy = evalQuadTangentAt(quad, t);
        if (isZero(dxy)) dxy = sub(quad[2], quad[0]);
        self.setRayPts(t_pt.*, dxy, on_pt, tangent);
    }

    fn cubicPerpRay(self: *const Stroker, cubic: [4]Point, t: f32, t_pt: *Point, on_pt: *Point, tangent: ?*Point) void {
        t_pt.* = evalCubicAt(cubic, t);
        var dxy = evalCubicTangentAt(cubic, t);
        if (isZero(dxy)) {
            var c_pts: [4]Point = cubic;
            if (nearlyZeroTol(t, nearly_zero)) {
                dxy = sub(cubic[2], cubic[0]);
            } else if (nearlyZeroTol(1 - t, nearly_zero)) {
                dxy = sub(cubic[3], cubic[1]);
            } else {
                // A cusp at t: the tangent of the cubic cut there.
                var chopped: [7]Point = undefined;
                skgeom.chopCubicAt(cubic, t, &chopped);
                dxy = sub(chopped[3], chopped[2]);
                if (isZero(dxy)) {
                    dxy = sub(chopped[3], chopped[1]);
                    c_pts = chopped[0..4].*;
                }
            }
            if (isZero(dxy)) dxy = sub(c_pts[3], c_pts[0]);
        }
        self.setRayPts(t_pt.*, dxy, on_pt, tangent);
    }

    fn cubicQuadEnds(self: *const Stroker, cubic: [4]Point, q: *QuadConstruct) void {
        var tmp: Point = undefined;
        if (!q.start_set) {
            self.cubicPerpRay(cubic, q.start_t, &tmp, &q.quad[0], &q.tangent_start);
            q.start_set = true;
        }
        if (!q.end_set) {
            self.cubicPerpRay(cubic, q.end_t, &tmp, &q.quad[2], &q.tangent_end);
            q.end_set = true;
        }
    }

    fn intersectRay(self: *const Stroker, q: *QuadConstruct, ray_type: RayType) ResultType {
        const start = q.quad[0];
        const end = q.quad[2];
        const a_len = q.tangent_start;
        const b_len = q.tangent_end;
        const denom = cross(a_len, b_len);
        if (denom == 0 or !std.math.isFinite(denom)) {
            q.opposite_tangents = dot(a_len, b_len) < 0;
            return .degenerate;
        }
        q.opposite_tangents = false;
        const ab0 = sub(start, end);
        var numer_a = cross(b_len, ab0);
        const numer_b = cross(a_len, ab0);
        if ((numer_a >= 0) == (numer_b >= 0)) {
            // The control point would be outside the ends: a line, if
            // the ends are near enough the other's tangent.
            const dist1 = ptToTangentLine(start, end, q.tangent_end);
            const dist2 = ptToTangentLine(end, start, q.tangent_start);
            if (@max(dist1, dist2) <= self.inv_res_scale_squared) return .degenerate;
            return .split;
        }
        numer_a /= denom;
        const valid_divide = numer_a > numer_a - 1;
        if (valid_divide) {
            if (ray_type == .ctrl_pt) q.quad[1] = add(start, scale(q.tangent_start, numer_a));
            return .quad;
        }
        q.opposite_tangents = dot(a_len, b_len) < 0;
        return .degenerate;
    }

    fn tangentsMeet(self: *const Stroker, cubic: [4]Point, q: *QuadConstruct) ResultType {
        self.cubicQuadEnds(cubic, q);
        return self.intersectRay(q, .result);
    }

    fn ptInQuadBounds(self: *const Stroker, quad: [3]Point, pt: Point) bool {
        const x_min = @min(quad[0].x, @min(quad[1].x, quad[2].x));
        if (pt.x + self.inv_res_scale < x_min) return false;
        const x_max = @max(quad[0].x, @max(quad[1].x, quad[2].x));
        if (pt.x - self.inv_res_scale > x_max) return false;
        const y_min = @min(quad[0].y, @min(quad[1].y, quad[2].y));
        if (pt.y + self.inv_res_scale < y_min) return false;
        const y_max = @max(quad[0].y, @max(quad[1].y, quad[2].y));
        if (pt.y - self.inv_res_scale > y_max) return false;
        return true;
    }

    fn strokeCloseEnough(self: *const Stroker, stroke: [3]Point, ray: [2]Point, q: *const QuadConstruct) ResultType {
        const stroke_mid = evalQuadAt(stroke, 0.5);
        if (pointsWithinDist(ray[0], stroke_mid, self.inv_res_scale)) {
            if (sharpAngle(q.quad)) return .split;
            return .quad;
        }
        if (!self.ptInQuadBounds(stroke, ray[0])) return .split;
        var roots: [2]f32 = undefined;
        const root_count = intersectQuadRay(ray, stroke, &roots);
        if (root_count != 1) return .split;
        const quad_pt = evalQuadAt(stroke, roots[0]);
        const err = self.inv_res_scale * (1 - @abs(roots[0] - 0.5) * 2);
        if (pointsWithinDist(ray[0], quad_pt, err)) {
            if (sharpAngle(q.quad)) return .split;
            return .quad;
        }
        return .split;
    }

    fn compareQuadCubic(self: *const Stroker, cubic: [4]Point, q: *QuadConstruct) ResultType {
        self.cubicQuadEnds(cubic, q);
        const result = self.intersectRay(q, .ctrl_pt);
        if (result != .quad) return result;
        var ray: [2]Point = undefined;
        self.cubicPerpRay(cubic, q.mid_t, &ray[1], &ray[0], null);
        return self.strokeCloseEnough(q.quad, ray, q);
    }

    fn compareQuadQuad(self: *const Stroker, quad: [3]Point, q: *QuadConstruct) ResultType {
        var tmp: Point = undefined;
        if (!q.start_set) {
            self.quadPerpRay(quad, q.start_t, &tmp, &q.quad[0], &q.tangent_start);
            q.start_set = true;
        }
        if (!q.end_set) {
            self.quadPerpRay(quad, q.end_t, &tmp, &q.quad[2], &q.tangent_end);
            q.end_set = true;
        }
        const result = self.intersectRay(q, .ctrl_pt);
        if (result != .quad) return result;
        var ray: [2]Point = undefined;
        self.quadPerpRay(quad, q.mid_t, &ray[1], &ray[0], null);
        return self.strokeCloseEnough(q.quad, ray, q);
    }

    fn addDegenerateLine(self: *Stroker, q: *const QuadConstruct) !void {
        try self.sink().lineTo(self.allocator, q.quad[2]);
    }

    fn cubicMidOnLine(self: *const Stroker, cubic: [4]Point, q: *const QuadConstruct) bool {
        var mid_pt: Point = undefined;
        var stroke_mid: Point = undefined;
        self.cubicPerpRay(cubic, q.mid_t, &mid_pt, &stroke_mid, null);
        return ptToLine(stroke_mid, q.quad[0], q.quad[2]) < self.inv_res_scale_squared;
    }

    fn cubicStroke(self: *Stroker, cubic: [4]Point, q: *QuadConstruct) !bool {
        if (!self.found_tangents) {
            const result = self.tangentsMeet(cubic, q);
            if (result != .quad) {
                if ((result == .degenerate or pointsWithinDist(q.quad[0], q.quad[2], self.inv_res_scale)) and self.cubicMidOnLine(cubic, q)) {
                    try self.addDegenerateLine(q);
                    return true;
                }
            } else {
                self.found_tangents = true;
            }
        }
        if (self.found_tangents) {
            const result = self.compareQuadCubic(cubic, q);
            if (result == .quad) {
                try self.sink().quadTo(self.allocator, q.quad[1], q.quad[2]);
                return true;
            }
            if (result == .degenerate and !q.opposite_tangents) {
                try self.addDegenerateLine(q);
                return true;
            }
        }
        if (!q.quad[2].isFinite()) return false;
        self.recursion_depth += 1;
        if (self.recursion_depth > recursive_limits[@intFromBool(self.found_tangents)]) {
            try self.addDegenerateLine(q);
            return true;
        }
        var half: QuadConstruct = .{};
        if (!half.initWithStart(q)) {
            try self.addDegenerateLine(q);
            self.recursion_depth -= 1;
            return true;
        }
        if (!try self.cubicStroke(cubic, &half)) return false;
        if (!half.initWithEnd(q)) {
            try self.addDegenerateLine(q);
            self.recursion_depth -= 1;
            return true;
        }
        if (!try self.cubicStroke(cubic, &half)) return false;
        self.recursion_depth -= 1;
        return true;
    }

    fn quadStroke(self: *Stroker, quad: [3]Point, q: *QuadConstruct) !bool {
        const result = self.compareQuadQuad(quad, q);
        if (result == .quad) {
            try self.sink().quadTo(self.allocator, q.quad[1], q.quad[2]);
            return true;
        }
        if (result == .degenerate) {
            try self.addDegenerateLine(q);
            return true;
        }
        self.recursion_depth += 1;
        if (self.recursion_depth > recursive_limits[3]) {
            try self.addDegenerateLine(q);
            return true;
        }
        var half: QuadConstruct = .{};
        _ = half.initWithStart(q);
        if (!try self.quadStroke(quad, &half)) return false;
        _ = half.initWithEnd(q);
        if (!try self.quadStroke(quad, &half)) return false;
        self.recursion_depth -= 1;
        return true;
    }

    fn cubicTo(self: *Stroker, pt1: Point, pt2: Point, pt3: Point) !void {
        const cubic = [4]Point{ self.prev_pt, pt1, pt2, pt3 };
        var reduction: [3]Point = undefined;
        var tangent_pt: Point = undefined;
        const reduction_type = checkCubicLinear(cubic, &reduction, &tangent_pt);
        if (reduction_type == .point or reduction_type == .line) return self.lineTo(pt3, null);
        if (reduction_type != .quad) {
            try self.lineTo(reduction[0], null);
            const saved = self.joiner;
            self.joiner = .round;
            if (reduction_type == .degenerate2 or reduction_type == .degenerate3) try self.lineTo(reduction[1], null);
            if (reduction_type == .degenerate3) try self.lineTo(reduction[2], null);
            try self.lineTo(pt3, null);
            self.joiner = saved;
            return;
        }
        var normal_ab: Point = undefined;
        var unit_ab: Point = undefined;
        var normal_cd: Point = undefined;
        var unit_cd: Point = undefined;
        if (!try self.preJoinTo(tangent_pt, &normal_ab, &unit_ab, false)) return self.lineTo(pt3, null);
        var ts: [2]f32 = undefined;
        const count = findCubicInflections(cubic, &ts);
        var last_t: f32 = 0;
        for (0..count + 1) |index| {
            const next_t = if (index < count) ts[index] else 1;
            var q: QuadConstruct = .{};
            self.initQuad(.outer, &q, last_t, next_t);
            _ = try self.cubicStroke(cubic, &q);
            self.initQuad(.inner, &q, last_t, next_t);
            _ = try self.cubicStroke(cubic, &q);
            last_t = next_t;
        }
        const cusp = findCubicCusp(cubic);
        if (cusp > 0) {
            const loc = evalCubicAt(cubic, cusp);
            const r = self.radius;
            try self.cusper.addOval(self.allocator, .{ .left = loc.x - r, .top = loc.y - r, .right = loc.x + r, .bottom = loc.y + r }, .cw, 1);
        }
        self.setCubicEndNormal(cubic, normal_ab, unit_ab, &normal_cd, &unit_cd);
        self.postJoinTo(pt3, normal_cd, unit_cd);
    }

    fn isCurrentContourEmpty(self: *const Stroker) bool {
        return isZeroLengthSincePoint(self.inner.points.items, 0) and
            isZeroLengthSincePoint(self.outer.points.items, self.first_outer_pt_index);
    }
};

// SkPath::Iter, which adds the line back to a contour's start before its
// close.
const Iter = struct {
    path: skgeom.Path,
    vi: usize = 0,
    pi: usize = 0,
    wi: usize = 0,
    move_to: Point = .{ .x = 0, .y = 0 },
    last_pt: Point = .{ .x = 0, .y = 0 },

    const Rec = struct { verb: skgeom.Verb, pts: [4]Point, weight: f32 = 1 };

    fn autoClose(self: *Iter, rec: *Rec) skgeom.Verb {
        if (!eql(self.last_pt, self.move_to)) {
            if (std.math.isNan(self.last_pt.x) or std.math.isNan(self.last_pt.y) or
                std.math.isNan(self.move_to.x) or std.math.isNan(self.move_to.y)) return .close;
            rec.pts[0] = self.last_pt;
            rec.pts[1] = self.move_to;
            self.last_pt = self.move_to;
            return .line;
        }
        rec.pts[0] = self.move_to;
        return .close;
    }

    fn next(self: *Iter) ?Rec {
        const verbs = self.path.verbs;
        if (self.vi == verbs.len) return null;
        var verb = verbs[self.vi];
        self.vi += 1;
        const src = self.path.points[self.pi..];
        var rec: Rec = .{ .verb = verb, .pts = undefined };
        switch (verb) {
            .move => {
                // A trailing move draws nothing.
                if (self.vi == verbs.len) return null;
                self.move_to = src[0];
                rec.pts[0] = src[0];
                self.pi += 1;
                self.last_pt = self.move_to;
            },
            .line => {
                rec.pts[0] = self.last_pt;
                rec.pts[1] = src[0];
                self.last_pt = src[0];
                self.pi += 1;
            },
            .quad, .conic => {
                if (verb == .conic) {
                    rec.weight = self.path.weights[self.wi];
                    self.wi += 1;
                }
                rec.pts[0] = self.last_pt;
                rec.pts[1] = src[0];
                rec.pts[2] = src[1];
                self.last_pt = src[1];
                self.pi += 2;
            },
            .cubic => {
                rec.pts[0] = self.last_pt;
                rec.pts[1] = src[0];
                rec.pts[2] = src[1];
                rec.pts[3] = src[2];
                self.last_pt = src[2];
                self.pi += 3;
            },
            .close => {
                verb = self.autoClose(&rec);
                // The line first, then the close again.
                if (verb == .line) self.vi -= 1;
                self.last_pt = self.move_to;
            },
        }
        rec.verb = verb;
        return rec;
    }
};

/// has_valid_tangent: whether a later segment of the contour has a
/// direction.
fn hasValidTangent(iter_: Iter) bool {
    var iter = iter_;
    while (iter.next()) |rec| {
        const p = rec.pts;
        switch (rec.verb) {
            .move => return false,
            .line => {
                if (eql(p[0], p[1])) continue;
                return true;
            },
            .quad, .conic => {
                if (eql(p[0], p[1]) and eql(p[0], p[2])) continue;
                return true;
            },
            .cubic => {
                if (eql(p[0], p[1]) and eql(p[0], p[2]) and eql(p[0], p[3])) continue;
                return true;
            },
            .close => return false,
        }
    }
    return false;
}

/// The rectangle `path` is, its direction: SkPathPriv::IsRectContour for a
/// whole path, closed.
pub fn closedRect(path: skgeom.Path) ?struct { rect: skgeom.Rect, dir: skgeom.Direction } {
    const pts = path.points;
    const verbs = path.verbs;
    for (verbs) |v| {
        if (v == .quad or v == .conic or v == .cubic) return null;
    }
    var has_line = false;
    for (verbs) |v| {
        if (v == .line) has_line = true;
    }
    if (!has_line or pts.len < 4 or verbs.len < 4) return null;

    var corners: u32 = 0;
    var line_start: Point = .{ .x = 0, .y = 0 };
    var first_pt: ?usize = null;
    var last_pt: ?usize = null;
    var first_corner: Point = .{ .x = 0, .y = 0 };
    var third_corner: Point = .{ .x = 0, .y = 0 };
    var directions = [5]i8{ -1, -1, -1, -1, -1 };
    var closed_or_moved = false;
    var auto_close = false;
    var pi: usize = 0;
    for (verbs) |verb| {
        switch (verb) {
            .close, .line => {
                if (verb == .close) auto_close = true;
                if (verb == .line) last_pt = pi;
                const fp = first_pt orelse return null;
                const line_end = if (verb == .close) pts[fp] else blk: {
                    const p = pts[pi];
                    pi += 1;
                    break :blk p;
                };
                const delta = sub(line_end, line_start);
                if (delta.x != 0 and delta.y != 0) return null;
                if (!delta.isFinite()) return null;
                if (eql(line_start, line_end)) continue;
                const next_dir: i8 = @as(i8, @intFromBool(delta.x != 0)) | (@as(i8, @intFromBool(delta.x > 0 or delta.y > 0)) << 1);
                if (corners == 0) {
                    directions[0] = next_dir;
                    corners = 1;
                    closed_or_moved = false;
                    line_start = line_end;
                    continue;
                }
                if (closed_or_moved) return null;
                if (auto_close and next_dir == directions[0]) continue;
                closed_or_moved = auto_close;
                if (directions[corners - 1] == next_dir) {
                    if (corners == 3 and verb == .line) third_corner = line_end;
                    line_start = line_end;
                    continue;
                }
                directions[corners] = next_dir;
                corners += 1;
                switch (corners) {
                    2 => first_corner = line_start,
                    3 => {
                        if ((directions[0] ^ directions[2]) != 2) return null;
                        third_corner = line_end;
                    },
                    4 => if ((directions[1] ^ directions[3]) != 2) return null,
                    else => return null,
                }
                line_start = line_end;
            },
            .move => {
                if (corners == 0) {
                    first_pt = pi;
                } else {
                    const close = sub(pts[first_pt.?], pts[last_pt orelse return null]);
                    if (close.x != 0 and close.y != 0) return null;
                }
                line_start = pts[pi];
                pi += 1;
                closed_or_moved = true;
            },
            else => return null,
        }
    }
    if (corners < 3 or corners > 4) return null;
    const close = sub(pts[first_pt orelse return null], pts[last_pt orelse return null]);
    if (close.x != 0 and close.y != 0) return null;
    if (!auto_close) return null;
    const rect: skgeom.Rect = .{
        .left = @min(first_corner.x, third_corner.x),
        .top = @min(first_corner.y, third_corner.y),
        .right = @max(first_corner.x, third_corner.x),
        .bottom = @max(first_corner.y, third_corner.y),
    };
    const dir: skgeom.Direction = if (directions[0] == ((directions[1] + 1) & 3)) .cw else .ccw;
    return .{ .rect = rect, .dir = dir };
}

/// SkStroke::strokeRect.
fn strokeRect(allocator: Allocator, rect_: skgeom.Rect, dir_: skgeom.Direction, style: Style, out: *Builder) !void {
    const radius = style.width / 2;
    if (radius <= 0) return;
    var dir = dir_;
    var rw = rect_.right - rect_.left;
    var rh = rect_.bottom - rect_.top;
    if ((rw < 0) != (rh < 0)) dir = if (dir == .cw) .ccw else .cw;
    const rect: skgeom.Rect = .{
        .left = @min(rect_.left, rect_.right),
        .top = @min(rect_.top, rect_.bottom),
        .right = @max(rect_.left, rect_.right),
        .bottom = @max(rect_.top, rect_.bottom),
    };
    rw = rect.right - rect.left;
    rh = rect.bottom - rect.top;
    const r: skgeom.Rect = .{ .left = rect.left - radius, .top = rect.top - radius, .right = rect.right + radius, .bottom = rect.bottom + radius };
    var kind = style.join;
    if (kind == .miter and style.miter_limit < std.math.sqrt2) kind = .bevel;
    switch (kind) {
        .miter => try out.addRect(allocator, r, dir, 0),
        .bevel => {
            var p: [8]Point = undefined;
            if (dir == .cw) {
                p = .{
                    .{ .x = rect.left, .y = r.top },     .{ .x = rect.right, .y = r.top },
                    .{ .x = r.right, .y = rect.top },    .{ .x = r.right, .y = rect.bottom },
                    .{ .x = rect.right, .y = r.bottom }, .{ .x = rect.left, .y = r.bottom },
                    .{ .x = r.left, .y = rect.bottom },  .{ .x = r.left, .y = rect.top },
                };
            } else {
                p = .{
                    .{ .x = r.left, .y = rect.top },     .{ .x = r.left, .y = rect.bottom },
                    .{ .x = rect.left, .y = r.bottom },  .{ .x = rect.right, .y = r.bottom },
                    .{ .x = r.right, .y = rect.bottom }, .{ .x = r.right, .y = rect.top },
                    .{ .x = rect.right, .y = r.top },    .{ .x = rect.left, .y = r.top },
                };
            }
            try out.moveTo(allocator, p[0]);
            for (p[1..]) |q| try out.lineTo(allocator, q);
            try out.close(allocator);
        },
        .round => try out.addRRect(allocator, r, @splat(.{ .x = radius, .y = radius }), dir, if (dir == .cw) 6 else 7),
    }
    if (style.width < @min(rw, rh) and !style.and_fill) {
        const inner: skgeom.Rect = .{ .left = rect.left + radius, .top = rect.top + radius, .right = rect.right - radius, .bottom = rect.bottom - radius };
        try out.addRect(allocator, inner, if (dir == .cw) .ccw else .cw, 0);
    }
}

/// SkStroke::strokePath: the outline of `src` stroked with `style`,
/// appended to `out` (filled with the winding rule).
pub fn strokePath(allocator: Allocator, src: skgeom.Path, style: Style, out: *Builder) !void {
    const radius = style.width / 2;
    if (!(radius > 0)) return;
    for (src.points) |p| {
        if (!p.isFinite()) return;
    }
    if (closedRect(src)) |r| return strokeRect(allocator, r.rect, r.dir, style, out);

    var join_kind = style.join;
    var inv_miter: f32 = 0;
    if (join_kind == .miter) {
        if (style.miter_limit <= 1) {
            join_kind = .bevel;
        } else {
            inv_miter = 1 / style.miter_limit;
        }
    }
    const inv_res_scale = 1 / (style.res_scale * 4);
    var stroker: Stroker = .{
        .allocator = allocator,
        .radius = radius,
        .inv_miter_limit = inv_miter,
        .res_scale = style.res_scale,
        .inv_res_scale = inv_res_scale,
        .inv_res_scale_squared = inv_res_scale * inv_res_scale,
        .cap = style.cap,
        .joiner = join_kind,
        .ignore_center = style.and_fill and onlyLines(src) and src.verbs[src.verbs.len - 1] == .close and skgeom.isConvex(src),
    };
    defer stroker.deinit();

    var iter: Iter = .{ .path = src };
    var last_segment: skgeom.Verb = .move;
    while (iter.next()) |rec| {
        const p = rec.pts;
        switch (rec.verb) {
            .move => try stroker.moveTo(p[0]),
            .line => {
                try stroker.lineTo(p[1], &iter);
                last_segment = .line;
            },
            .quad => {
                try stroker.quadTo(p[1], p[2]);
                last_segment = .quad;
            },
            .conic => {
                try stroker.conicTo(p[1], p[2], rec.weight);
                last_segment = .conic;
            },
            .cubic => {
                try stroker.cubicTo(p[1], p[2], p[3]);
                last_segment = .cubic;
            },
            .close => {
                if (style.cap != .butt) {
                    // A move then a close (or nothing but empty segments)
                    // is a zero-length line, which round and square caps
                    // draw.
                    if (stroker.segment_count == 0) {
                        try stroker.lineTo(stroker.first_pt, null);
                        last_segment = .line;
                        continue;
                    }
                    if (stroker.isCurrentContourEmpty()) {
                        last_segment = .line;
                        continue;
                    }
                }
                try stroker.finishContour(true, last_segment == .line);
            },
        }
    }
    try stroker.finishContour(false, last_segment == .line);
    try appendPath(allocator, out, &stroker.outer);
    if (!style.and_fill or stroker.ignore_center) return;
    // The shape itself, turned the way the stroke's outer edge runs.
    if (isCounterClockwise(src)) {
        try reverseAddPath(allocator, src, out);
    } else {
        try out.verbs.appendSlice(allocator, src.verbs);
        try out.points.appendSlice(allocator, src.points);
        try out.weights.appendSlice(allocator, src.weights);
    }
}

fn onlyLines(path: skgeom.Path) bool {
    for (path.verbs) |verb| switch (verb) {
        .move, .line, .close => {},
        else => return false,
    };
    return path.verbs.len > 0;
}

/// Whether the contour reaching lowest, an outer one, runs counterclockwise
/// (SkPathPriv::ComputeFirstDirection).
fn isCounterClockwise(path: skgeom.Path) bool {
    var lowest = -std.math.inf(f32);
    var area: f64 = 0;
    var start: usize = 0;
    var at: usize = 0;
    for (path.verbs, 0..) |verb, i| {
        at += skgeom.ptsInVerb(verb);
        if (i + 1 < path.verbs.len and path.verbs[i + 1] != .move) continue;
        const contour = path.points[start..at];
        start = at;
        var bottom = -std.math.inf(f32);
        for (contour) |p| bottom = @max(bottom, p.y);
        if (bottom <= lowest) continue;
        lowest = bottom;
        area = 0;
        for (contour, 0..) |p, k| {
            const q = contour[(k + 1) % contour.len];
            area += @as(f64, p.x) * q.y - @as(f64, q.x) * p.y;
        }
    }
    return area < 0;
}

/// SkPathBuilder::privateReverseAddPath
fn reverseAddPath(allocator: Allocator, src: skgeom.Path, out: *skgeom.Builder) !void {
    try out.verbs.ensureUnusedCapacity(allocator, src.verbs.len + 1);
    try out.points.ensureUnusedCapacity(allocator, src.points.len + 1);
    var at = src.points.len;
    var needs_move = true;
    var needs_close = false;
    var i = src.verbs.len;
    while (i > 0) {
        i -= 1;
        const verb = src.verbs[i];
        if (needs_move) {
            at -= 1;
            out.verbs.appendAssumeCapacity(.move);
            out.points.appendAssumeCapacity(src.points[at]);
            needs_move = false;
        }
        const n = skgeom.ptsInVerb(verb);
        // A contour's first point is there already.
        if (verb != .move) at -= n;
        switch (verb) {
            .move => {
                if (needs_close) out.verbs.appendAssumeCapacity(.close);
                needs_close = false;
                needs_move = true;
            },
            .close => needs_close = true,
            else => {
                out.verbs.appendAssumeCapacity(verb);
                var k = n;
                while (k > 0) : (k -= 1) out.points.appendAssumeCapacity(src.points[at + k - 1]);
            },
        }
    }
}

const testing = std.testing;

test "skstroke: a closed square is stroked as two rectangles" {
    var src: Builder = .{};
    defer src.deinit(testing.allocator);
    try src.moveTo(testing.allocator, .{ .x = 0, .y = 0 });
    try src.lineTo(testing.allocator, .{ .x = 10, .y = 0 });
    try src.lineTo(testing.allocator, .{ .x = 10, .y = 10 });
    try src.lineTo(testing.allocator, .{ .x = 0, .y = 10 });
    try src.close(testing.allocator);
    var out: Builder = .{};
    defer out.deinit(testing.allocator);
    try strokePath(testing.allocator, src.path(), .{ .width = 2, .miter_limit = 10 }, &out);
    try testing.expectEqual(@as(usize, 8), out.points.items.len);
    try testing.expectEqual(@as(f32, -1), out.points.items[0].x);
    try testing.expectEqual(@as(f32, 1), out.points.items[4].x);
}

test "skstroke: a closed triangle gets miter joins and its inner contour" {
    var src: Builder = .{};
    defer src.deinit(testing.allocator);
    try src.moveTo(testing.allocator, .{ .x = 0, .y = 0 });
    try src.lineTo(testing.allocator, .{ .x = 20, .y = 0 });
    try src.quadTo(testing.allocator, .{ .x = 20, .y = 20 }, .{ .x = 0, .y = 20 });
    try src.close(testing.allocator);
    var out: Builder = .{};
    defer out.deinit(testing.allocator);
    try strokePath(testing.allocator, src.path(), .{ .width = 2, .miter_limit = 10 }, &out);
    var closes: usize = 0;
    for (out.verbs.items) |v| {
        if (v == .close) closes += 1;
    }
    try testing.expectEqual(@as(usize, 2), closes);
}
