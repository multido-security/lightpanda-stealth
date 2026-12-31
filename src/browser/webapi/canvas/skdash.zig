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

//! Skia's dash path effect (SkDashPath::InternalFilter) and the contour
//! measuring it cuts a path with (SkContourMeasure.cpp): each contour's
//! length summed over chords no further than half a unit from the curve,
//! divided by the canvas scale.

const std = @import("std");

const skgeom = @import("skgeom.zig");
const skstroke = @import("skstroke.zig");

const Allocator = std.mem.Allocator;
const Builder = skgeom.Builder;
const Conic = skgeom.Conic;
const Point = skgeom.Point;

/// SkDashPath's kMaxDashCount.
const max_dash_count: f32 = 1000000;

const max_t: u32 = 0x3FFFFFFF;

fn scalarT(t: u32) f32 {
    const reciprocal: f32 = 1.0 / @as(f32, @floatFromInt(max_t));
    return @as(f32, @floatFromInt(t)) * reciprocal;
}

fn interp(a: f32, b: f32, t: f32) f32 {
    return a + (b - a) * t;
}

fn interpPoint(a: Point, b: Point, t: f32) Point {
    return .{ .x = interp(a.x, b.x, t), .y = interp(a.y, b.y, t) };
}

fn distance(a: Point, b: Point) f32 {
    const dx = b.x - a.x;
    const dy = b.y - a.y;
    const mag2 = dx * dx + dy * dy;
    if (std.math.isFinite(mag2)) return @sqrt(mag2);
    const xx: f64 = dx;
    const yy: f64 = dy;
    return @floatCast(@sqrt(xx * xx + yy * yy));
}

/// One contour of a path, measured.
const Contour = struct {
    allocator: Allocator,
    tolerance: f32,
    segments: std.ArrayList(Segment) = .empty,
    pieces: std.ArrayList(Piece) = .empty,
    length: f32 = 0,
    closed: bool = false,

    const Kind = enum { line, quad, conic, cubic };

    /// A line or curve of the contour.
    const Piece = struct {
        kind: Kind,
        pts: [4]Point,
        w: f32 = 1,

        fn at(self: *const Piece, t: f32) Point {
            return switch (self.kind) {
                .line => interpPoint(self.pts[0], self.pts[1], t),
                .quad => skstroke.evalQuadAt(self.pts[0..3].*, t),
                .conic => self.conic().evalAt(t),
                .cubic => skstroke.evalCubicAt(self.pts, t),
            };
        }

        fn conic(self: *const Piece) Conic {
            return .{ .pts = self.pts[0..3].*, .w = self.w };
        }
    };

    /// A chord: the length up to its end, and where on its piece it ends.
    const Segment = struct { distance: f32, piece: u32, t: u32 };

    fn reset(self: *Contour) void {
        self.segments.clearRetainingCapacity();
        self.pieces.clearRetainingCapacity();
        self.length = 0;
        self.closed = false;
    }

    fn chord(self: *Contour, a: Point, b: Point, t: u32) !void {
        const next = self.length + distance(a, b);
        if (!(next > self.length)) {
            // NaN and infinity end up in the length, as in Skia.
            self.length = next;
            return;
        }
        self.length = next;
        try self.segments.append(self.allocator, .{ .distance = next, .piece = @intCast(self.pieces.items.len), .t = t });
    }

    fn bigEnough(mint: u32, maxt: u32) bool {
        return (maxt - mint) >> 10 != 0;
    }

    fn quad(self: *Contour, p: [3]Point, mint: u32, maxt: u32) !void {
        const dx = p[1].x * 0.5 - (p[0].x + p[2].x) * 0.5 * 0.5;
        const dy = p[1].y * 0.5 - (p[0].y + p[2].y) * 0.5 * 0.5;
        if (bigEnough(mint, maxt) and @max(@abs(dx), @abs(dy)) > self.tolerance) {
            const half = (mint + maxt) >> 1;
            const c = skgeom.chopQuadAt(p, 0.5);
            try self.quad(c[0..3].*, mint, half);
            return self.quad(c[2..5].*, half, maxt);
        }
        try self.chord(p[0], p[2], maxt);
    }

    fn conic(self: *Contour, c: *const Conic, mint: u32, min_pt: Point, maxt: u32, max_pt: Point) !void {
        const half = (mint + maxt) >> 1;
        const half_pt = c.evalAt(scalarT(half));
        if (!half_pt.isFinite()) return;
        const dx = half_pt.x - (min_pt.x + max_pt.x) * 0.5;
        const dy = half_pt.y - (min_pt.y + max_pt.y) * 0.5;
        if (bigEnough(mint, maxt) and @max(@abs(dx), @abs(dy)) > self.tolerance) {
            try self.conic(c, mint, min_pt, half, half_pt);
            return self.conic(c, half, half_pt, maxt, max_pt);
        }
        try self.chord(min_pt, max_pt, maxt);
    }

    fn cubic(self: *Contour, p: [4]Point, mint: u32, maxt: u32) !void {
        const third = interpPoint(p[0], p[3], 1.0 / 3.0);
        const two_thirds = interpPoint(p[0], p[3], 2.0 / 3.0);
        const curvy = @max(@abs(third.x - p[1].x), @abs(third.y - p[1].y)) > self.tolerance or
            @max(@abs(two_thirds.x - p[2].x), @abs(two_thirds.y - p[2].y)) > self.tolerance;
        if (bigEnough(mint, maxt) and curvy) {
            const half = (mint + maxt) >> 1;
            var c: [7]Point = undefined;
            skgeom.chopCubicAt(p, 0.5, &c);
            try self.cubic(c[0..4].*, mint, half);
            return self.cubic(c[3..7].*, half, maxt);
        }
        try self.chord(p[0], p[3], maxt);
    }

    fn piece(self: *Contour, p: Piece) !void {
        const before = self.length;
        switch (p.kind) {
            .line => try self.chord(p.pts[0], p.pts[1], max_t),
            .quad => try self.quad(p.pts[0..3].*, 0, max_t),
            .conic => try self.conic(&p.conic(), 0, p.pts[0], max_t, p.pts[2]),
            .cubic => try self.cubic(p.pts, 0, max_t),
        }
        if (self.length > before) try self.pieces.append(self.allocator, p);
    }

    fn close(self: *Contour, last: Point, first: Point) !void {
        try self.piece(.{ .kind = .line, .pts = .{ last, first, first, first } });
        self.closed = true;
    }

    /// distanceToSegment: the chord a length falls in, and where on its
    /// piece that is.
    fn locate(self: *const Contour, d: f32) struct { usize, f32 } {
        const segs = self.segments.items;
        // SkTSearch: the first chord ending at or past it.
        var lo: usize = 0;
        var hi: usize = segs.len - 1;
        while (lo < hi) {
            const mid = lo + ((hi - lo) >> 1);
            if (segs[mid].distance < d) lo = mid + 1 else hi = mid;
        }
        const seg = segs[lo];
        var start_t: f32 = 0;
        var start_d: f32 = 0;
        if (lo > 0) {
            const prev = segs[lo - 1];
            start_d = prev.distance;
            if (prev.piece == seg.piece) start_t = scalarT(prev.t);
        }
        return .{ lo, start_t + (scalarT(seg.t) - start_t) * (d - start_d) / (seg.distance - start_d) };
    }

    /// SkContourMeasure::getSegment.
    fn getSegment(self: *const Contour, start_: f32, stop_: f32, dst: *Builder, start_with_move: bool) !void {
        const start = if (start_ < 0) 0 else start_;
        const stop = if (stop_ > self.length) self.length else stop_;
        if (!(start <= stop) or self.segments.items.len == 0) return;
        const from, var start_t = self.locate(start);
        if (!std.math.isFinite(start_t)) return;
        const to, const stop_t = self.locate(stop);
        var p = self.segments.items[from].piece;
        const last = self.segments.items[to].piece;
        if (start_with_move) try dst.moveTo(self.allocator, self.pieces.items[p].at(start_t));
        while (p < last) : (p += 1) {
            try self.segTo(&self.pieces.items[p], start_t, 1, dst);
            start_t = 0;
        }
        try self.segTo(&self.pieces.items[p], start_t, stop_t, dst);
    }

    /// SkContourMeasure_segTo.
    fn segTo(self: *const Contour, p: *const Piece, t0: f32, t1: f32, dst: *Builder) !void {
        const a = self.allocator;
        if (t0 == t1) {
            // A dash of no length keeps its point, for the caps.
            if (dst.lastPoint()) |last| try dst.lineTo(a, last);
            return;
        }
        switch (p.kind) {
            .line => try dst.lineTo(a, if (t1 == 1) p.pts[1] else interpPoint(p.pts[0], p.pts[1], t1)),
            .quad => {
                var q = p.pts[0..3].*;
                if (t0 == 0) {
                    if (t1 != 1) q = skgeom.chopQuadAt(q, t1)[0..3].*;
                } else {
                    q = skgeom.chopQuadAt(q, t0)[2..5].*;
                    if (t1 != 1) q = skgeom.chopQuadAt(q, (t1 - t0) / (1 - t0))[0..3].*;
                }
                try dst.quadTo(a, q[1], q[2]);
            },
            .conic => {
                const c = p.conic();
                const part = if (t0 == 0 and t1 == 1)
                    c
                else if (t0 == 0)
                    (c.chopAt(t1) orelse return)[0]
                else if (t1 == 1)
                    (c.chopAt(t0) orelse return)[1]
                else
                    c.between2(t0, t1);
                try dst.conicTo(a, part.pts[1], part.pts[2], part.w);
            },
            .cubic => {
                var c = p.pts;
                var tmp: [7]Point = undefined;
                if (t0 == 0) {
                    if (t1 != 1) {
                        skgeom.chopCubicAt(c, t1, &tmp);
                        c = tmp[0..4].*;
                    }
                } else {
                    skgeom.chopCubicAt(c, t0, &tmp);
                    c = tmp[3..7].*;
                    if (t1 != 1) {
                        skgeom.chopCubicAt(c, (t1 - t0) / (1 - t0), &tmp);
                        c = tmp[0..4].*;
                    }
                }
                try dst.cubicTo(a, c[1], c[2], c[3]);
            },
        }
    }
};

/// The dash pattern as a path effect holds it (CalcDashParameters).
const Pattern = struct {
    intervals: []const f32,
    total: f32,
    first_length: f32,
    first_index: usize,

    fn init(intervals: []const f32, phase_: f32) Pattern {
        var total: f32 = 0;
        for (intervals) |v| total += v;
        var phase = phase_;
        if (phase < 0) {
            phase = -phase;
            if (phase > total) phase = @rem(phase, total);
            phase = total - phase;
            if (phase == total) phase = 0;
        } else if (phase >= total) {
            phase = @rem(phase, total);
        }
        for (intervals, 0..) |gap, i| {
            if (phase > gap or (phase == gap and gap != 0)) {
                phase -= gap;
            } else {
                return .{ .intervals = intervals, .total = total, .first_length = gap - phase, .first_index = i };
            }
        }
        return .{ .intervals = intervals, .total = total, .first_length = intervals[0], .first_index = 0 };
    }
};

/// How the dashes are to be stroked: a line dashed with butt caps is
/// turned into rectangles straight away (SpecialLineRec).
pub const Stroke = struct {
    /// Null for a hairline.
    width: ?f32,
    cap: skstroke.Cap,
    res_scale: f32,
};

pub const Result = enum {
    /// The dashes, still to be stroked.
    dashes,
    /// The outline of the stroked dashes, to be filled.
    outline,
};

/// The dashes of `src`, appended to `dst`. `intervals` is not empty, of
/// even length and with a sum over 0.
pub fn dash(allocator: Allocator, src: skgeom.Path, intervals: []const f32, phase: f32, stroke: Stroke, dst: *Builder) !Result {
    const pattern: Pattern = .init(intervals, phase);
    if (stroke.width) |width| {
        if (stroke.cap == .butt and src.verbs.len == 2 and src.verbs[0] == .move and src.verbs[1] == .line) {
            if (try dashLine(allocator, src.points[0..2].*, &pattern, width, dst)) return .outline;
        }
    }

    var contour: Contour = .{ .allocator = allocator, .tolerance = 0.5 * (1 / stroke.res_scale) };
    defer contour.segments.deinit(allocator);
    defer contour.pieces.deinit(allocator);
    var dash_count: f32 = 0;
    var pi: usize = 0;
    var wi: usize = 0;
    var first: Point = .{ .x = 0, .y = 0 };
    var last = first;
    var saw_close = false;
    for (src.verbs) |verb| {
        const pts = src.points[pi..];
        switch (verb) {
            .move => {
                if (!try dashContour(&contour, saw_close, last, first, &pattern, &dash_count, dst)) return .dashes;
                contour.reset();
                saw_close = false;
                first = pts[0];
            },
            .line => try contour.piece(.{ .kind = .line, .pts = .{ last, pts[0], pts[0], pts[0] } }),
            .quad => try contour.piece(.{ .kind = .quad, .pts = .{ last, pts[0], pts[1], pts[1] } }),
            .conic => {
                try contour.piece(.{ .kind = .conic, .pts = .{ last, pts[0], pts[1], pts[1] }, .w = src.weights[wi] });
                wi += 1;
            },
            .cubic => try contour.piece(.{ .kind = .cubic, .pts = .{ last, pts[0], pts[1], pts[2] } }),
            .close => saw_close = true,
        }
        const n = skgeom.ptsInVerb(verb);
        pi += n;
        if (n > 0) last = pts[n - 1];
    }
    _ = try dashContour(&contour, saw_close, last, first, &pattern, &dash_count, dst);
    return .dashes;
}

/// Whether to go on with the next contour.
fn dashContour(contour: *Contour, saw_close: bool, last: Point, first: Point, pattern: *const Pattern, count: *f32, dst: *Builder) !bool {
    if (!std.math.isFinite(contour.length) or contour.segments.items.len == 0) return true;
    if (saw_close) try contour.close(last, first);
    var skip_first = contour.closed;
    var added = false;
    const length = contour.length;
    var index = pattern.first_index;
    count.* += length * @as(f32, @floatFromInt(pattern.intervals.len >> 1)) / pattern.total;
    if (count.* > max_dash_count) {
        dst.reset();
        return false;
    }
    var at: f64 = 0;
    var len: f64 = pattern.first_length;
    while (at < length) {
        added = false;
        if (index % 2 == 0 and !skip_first) {
            added = true;
            try contour.getSegment(@floatCast(at), @floatCast(at + len), dst, true);
        }
        at += len;
        skip_first = false;
        index += 1;
        if (index == pattern.intervals.len) index = 0;
        len = pattern.intervals[index];
    }
    // The dash the contour ends on joins the one it starts with.
    if (contour.closed and pattern.first_index % 2 == 0 and pattern.first_length >= 0) {
        try contour.getSegment(0, pattern.first_length, dst, !added);
    }
    return true;
}

/// SpecialLineRec: each dash as a rectangle around the line.
fn dashLine(allocator: Allocator, pts: [2]Point, pattern: *const Pattern, width: f32, dst: *Builder) !bool {
    const length = distance(pts[0], pts[1]);
    var tangent: Point = .{ .x = pts[1].x - pts[0].x, .y = pts[1].y - pts[0].y };
    if (tangent.x == 0 and tangent.y == 0) return false;
    const inv = 1 / length;
    tangent = .{ .x = tangent.x * inv, .y = tangent.y * inv };
    const half = width * 0.5;
    const normal: Point = .{ .x = tangent.y * half, .y = -tangent.x * half };
    if (length * @as(f32, @floatFromInt(pattern.intervals.len >> 1)) / pattern.total > max_dash_count) return true;
    var index = pattern.first_index;
    var at: f64 = 0;
    var len: f64 = pattern.first_length;
    while (at < length) {
        if (index % 2 == 0) {
            const d0: f32 = @floatCast(at);
            const d1 = @min(@as(f32, @floatCast(at + len)), length);
            const a: Point = .{ .x = pts[0].x + tangent.x * d0, .y = pts[0].y + tangent.y * d0 };
            const b: Point = .{ .x = pts[0].x + tangent.x * d1, .y = pts[0].y + tangent.y * d1 };
            try dst.moveTo(allocator, .{ .x = a.x + normal.x, .y = a.y + normal.y });
            try dst.lineTo(allocator, .{ .x = b.x + normal.x, .y = b.y + normal.y });
            try dst.lineTo(allocator, .{ .x = b.x - normal.x, .y = b.y - normal.y });
            try dst.lineTo(allocator, .{ .x = a.x - normal.x, .y = a.y - normal.y });
        }
        at += len;
        index += 1;
        if (index == pattern.intervals.len) index = 0;
        len = pattern.intervals[index];
    }
    return true;
}

const testing = std.testing;

test "skdash: a line dashed with butt caps is rectangles" {
    var src: Builder = .{};
    defer src.deinit(testing.allocator);
    try src.moveTo(testing.allocator, .{ .x = 0, .y = 0 });
    try src.lineTo(testing.allocator, .{ .x = 10, .y = 0 });
    var out: Builder = .{};
    defer out.deinit(testing.allocator);
    const result = try dash(testing.allocator, src.path(), &.{ 3, 2 }, 0, .{ .width = 2, .cap = .butt, .res_scale = 1 }, &out);
    try testing.expectEqual(.outline, result);
    try testing.expectEqual(@as(usize, 8), out.points.items.len);
    try testing.expectEqual(@as(f32, 3), out.points.items[1].x);
}

test "skdash: a closed contour's last dash joins its first" {
    var src: Builder = .{};
    defer src.deinit(testing.allocator);
    try src.addRect(testing.allocator, .{ .left = 0, .top = 0, .right = 10, .bottom = 10 }, .cw, 0);
    var out: Builder = .{};
    defer out.deinit(testing.allocator);
    const result = try dash(testing.allocator, src.path(), &.{ 4, 2 }, 0, .{ .width = 2, .cap = .butt, .res_scale = 1 }, &out);
    try testing.expectEqual(.dashes, result);
    // 40 units in steps of 6: the dash at 36 ends where the first starts.
    var moves: usize = 0;
    for (out.verbs.items) |v| {
        if (v == .move) moves += 1;
    }
    try testing.expectEqual(@as(usize, 6), moves);
}
