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

//! Anti-aliased polygon rasterization with exact area coverage: every edge
//! adds the signed area it sweeps to an accumulation buffer, and a running
//! sum along each row gives the winding-weighted coverage of each pixel (the
//! approach of font rasterizers such as font-rs). Rows are processed in
//! bands so memory stays proportional to the width, not the area.

const std = @import("std");

const geom = @import("geom.zig");
const Path = @import("Path.zig");

const Point = geom.Point;
const Polygons = Path.Polygons;
const Allocator = std.mem.Allocator;

pub const FillRule = enum { nonzero, evenodd };

pub const IntRect = struct {
    x0: i32,
    y0: i32,
    x1: i32,
    y1: i32,

    pub fn isEmpty(r: IntRect) bool {
        return r.x1 <= r.x0 or r.y1 <= r.y0;
    }

    pub fn intersect(a: IntRect, b: IntRect) IntRect {
        return .{ .x0 = @max(a.x0, b.x0), .y0 = @max(a.y0, b.y0), .x1 = @min(a.x1, b.x1), .y1 = @min(a.y1, b.y1) };
    }

    pub fn width(r: IntRect) usize {
        return @intCast(@max(0, r.x1 - r.x0));
    }

    pub fn height(r: IntRect) usize {
        return @intCast(@max(0, r.y1 - r.y0));
    }
};

const band_rows = 16;

const Edge = struct {
    x0: f64,
    y0: f64,
    x1: f64,
    y1: f64,
};

/// The pixel rows a polygon set covers, clipped to `area`, or null.
pub fn coverageBounds(polys: *const Polygons, area: IntRect) ?IntRect {
    const b = polys.bounds() orelse return null;
    if (!(b.x0 <= b.x1 and b.y0 <= b.y1)) return null;
    const r: IntRect = .{
        .x0 = clampToInt(@floor(b.x0)),
        .y0 = clampToInt(@floor(b.y0)),
        .x1 = clampToInt(@ceil(b.x1)),
        .y1 = clampToInt(@ceil(b.y1)),
    };
    const out = r.intersect(area);
    if (out.isEmpty()) return null;
    return out;
}

fn clampToInt(v: f64) i32 {
    if (!(v > -1e9)) return -1_000_000_000;
    if (!(v < 1e9)) return 1_000_000_000;
    return @intFromFloat(v);
}

/// Vertices on Skia's analytic-AA grid: y to the nearest quarter pixel, x
/// to 1/256.
fn snap(p: Point) Point {
    return .{ .x = @trunc(p.x * 256) / 256, .y = @floor(p.y * 4 + 0.5) / 4 };
}

/// Rasterizes the polygons (each implicitly closed) and calls
/// `sink.row(y, x0, coverage)` for every row of their bounds inside
/// `area`, with coverage in [0, 1] for the pixels x0.. x0 + coverage.len.
/// `snap` puts the vertices on Skia's analytic-AA grid (paths); rectangles
/// are drawn exactly.
pub fn fill(allocator: Allocator, polys: *const Polygons, rule: FillRule, area: IntRect, snap_vertices: bool, sink: anytype) !void {
    const bounds = coverageBounds(polys, area) orelse return;
    // Edges reach the band only through their x extent to the right of
    // the left bound: everything left of it is folded onto that column.
    const bx0 = bounds.x0;
    const width = bounds.width();
    const stride = width + 2;

    var edges: std.ArrayList(Edge) = .empty;
    defer edges.deinit(allocator);
    for (polys.contours.items) |c| {
        if (c.len < 2) continue;
        const pts = polys.contourPoints(c);
        for (pts, 0..) |p, i| {
            const q = if (i + 1 == pts.len) pts[0] else pts[i + 1];
            if (!p.isFinite() or !q.isFinite()) continue;
            const a = if (snap_vertices) snap(p) else p;
            const b = if (snap_vertices) snap(q) else q;
            if (a.y == b.y) continue;
            // Edges entirely right of the bounds affect nothing we draw.
            if (a.x >= @as(f64, @floatFromInt(bounds.x1)) and b.x >= @as(f64, @floatFromInt(bounds.x1))) continue;
            try edges.append(allocator, .{ .x0 = a.x, .y0 = a.y, .x1 = b.x, .y1 = b.y });
        }
    }
    if (edges.items.len == 0) {
        return emitEmpty(allocator, bounds, sink);
    }

    const acc = try allocator.alloc(f32, stride * band_rows);
    defer allocator.free(acc);
    const cov = try allocator.alloc(f32, width);
    defer allocator.free(cov);

    var band_y = bounds.y0;
    while (band_y < bounds.y1) : (band_y += band_rows) {
        const rows: usize = @intCast(@min(band_rows, bounds.y1 - band_y));
        @memset(acc[0 .. stride * rows], 0);
        const top: f64 = @floatFromInt(band_y);
        const bottom = top + @as(f64, @floatFromInt(rows));
        const left: f64 = @floatFromInt(bx0);
        const right = left + @as(f64, @floatFromInt(width));
        for (edges.items) |e| {
            addEdge(acc, stride, rows, e, top, bottom, left, right);
        }
        for (0..rows) |r| {
            const line = acc[r * stride ..][0..stride];
            var sum: f32 = 0;
            for (cov, 0..) |*c, i| {
                sum += line[i];
                c.* = coverage(sum, rule);
            }
            sink.row(band_y + @as(i32, @intCast(r)), bx0, cov);
        }
    }
}

fn emitEmpty(allocator: Allocator, bounds: IntRect, sink: anytype) !void {
    const cov = try allocator.alloc(f32, bounds.width());
    defer allocator.free(cov);
    @memset(cov, 0);
    var y = bounds.y0;
    while (y < bounds.y1) : (y += 1) sink.row(y, bounds.x0, cov);
}

inline fn coverage(sum: f32, rule: FillRule) f32 {
    const a = @abs(sum);
    return switch (rule) {
        .nonzero => @min(a, 1),
        .evenodd => blk: {
            const v = @mod(a, 2);
            break :blk if (v > 1) 2 - v else v;
        },
    };
}

/// Clips the edge to the band and to the right bound, folds what's left of
/// the left bound onto it, and accumulates the pieces.
fn addEdge(acc: []f32, stride: usize, rows: usize, e: Edge, top: f64, bottom: f64, left: f64, right: f64) void {
    if (@max(e.y0, e.y1) <= top or @min(e.y0, e.y1) >= bottom) return;
    // Work top to bottom; `dir` keeps the edge's winding.
    const down = e.y0 < e.y1;
    var ax = if (down) e.x0 else e.x1;
    var ay = if (down) e.y0 else e.y1;
    var bx = if (down) e.x1 else e.x0;
    var by = if (down) e.y1 else e.y0;
    const dxdy = (bx - ax) / (by - ay);
    if (ay < top) {
        ax += (top - ay) * dxdy;
        ay = top;
    }
    if (by > bottom) {
        bx -= (by - bottom) * dxdy;
        by = bottom;
    }
    if (by <= ay) return;
    const dir: f32 = if (down) 1 else -1;

    // Split at the left and right bounds.
    var pts: [4]Point = undefined;
    var n: usize = 0;
    pts[n] = .{ .x = ax, .y = ay };
    n += 1;
    const xs = [_]f64{ left, right };
    var splits: [2]f64 = undefined;
    var ns: usize = 0;
    for (xs) |sx| {
        if ((ax < sx and bx > sx) or (ax > sx and bx < sx)) {
            const t = (sx - ax) / (bx - ax);
            splits[ns] = t;
            ns += 1;
        }
    }
    if (ns == 2 and splits[0] > splits[1]) std.mem.swap(f64, &splits[0], &splits[1]);
    for (splits[0..ns]) |t| {
        pts[n] = .{ .x = ax + (bx - ax) * t, .y = ay + (by - ay) * t };
        n += 1;
    }
    pts[n] = .{ .x = bx, .y = by };
    n += 1;

    for (0..n - 1) |i| {
        const p = pts[i];
        const q = pts[i + 1];
        const mid = (p.x + q.x) / 2;
        if (mid >= right) continue;
        const px = if (mid <= left) 0 else @max(0, p.x - left);
        const qx = if (mid <= left) 0 else @max(0, q.x - left);
        drawLine(acc, stride, rows, @floatCast(px), @floatCast(p.y - top), @floatCast(qx), @floatCast(q.y - top), dir);
    }
}

/// Accumulates the signed area of a downward segment (y0 < y1) whose
/// coordinates are relative to the band, x in [0, width], y in [0, rows].
fn drawLine(acc: []f32, stride: usize, rows: usize, x0: f32, y0: f32, x1: f32, y1: f32, dir: f32) void {
    if (!(y1 > y0)) return;
    const dxdy = (x1 - x0) / (y1 - y0);
    var x = x0;
    const y_start: usize = @intFromFloat(@max(0, @floor(y0)));
    const y_end: usize = @min(rows, @as(usize, @intFromFloat(@max(0, @ceil(y1)))));
    const max_index = stride - 1;
    var y = y_start;
    while (y < y_end) : (y += 1) {
        const line = acc[y * stride ..][0..stride];
        const fy: f32 = @floatFromInt(y);
        const dy = @min(fy + 1, y1) - @max(fy, y0);
        const xnext = x + dxdy * dy;
        const d = dy * dir;
        const xa = @max(0, @min(x, xnext));
        const xb = @max(0, @max(x, xnext));
        const xa_floor = @floor(xa);
        const xai: usize = @min(max_index - 1, @as(usize, @intFromFloat(xa_floor)));
        const xb_ceil = @ceil(xb);
        const xbi: usize = @min(max_index, @as(usize, @intFromFloat(xb_ceil)));
        if (xbi <= xai + 1) {
            const xmf = 0.5 * (x + xnext) - xa_floor;
            line[xai] += d - d * xmf;
            line[xai + 1] += d * xmf;
        } else {
            const s = 1 / (xb - xa);
            const x0f = xa - xa_floor;
            const a0 = 0.5 * s * (1 - x0f) * (1 - x0f);
            const x1f = xb - xb_ceil + 1;
            const am = 0.5 * s * x1f * x1f;
            line[xai] += d * a0;
            if (xbi == xai + 2) {
                line[xai + 1] += d * (1 - a0 - am);
            } else {
                const a1 = s * (1.5 - x0f);
                line[xai + 1] += d * (a1 - a0);
                var xi = xai + 2;
                while (xi < xbi - 1) : (xi += 1) line[xi] += d * s;
                const a2 = a1 + @as(f32, @floatFromInt(xbi - xai - 3)) * s;
                line[xbi - 1] += d * (1 - a2 - am);
            }
            line[xbi] += d * am;
        }
        x = xnext;
    }
}

/// Whether `p` is inside the polygons under `rule`, counting points on an
/// edge as inside (isPointInPath).
pub fn contains(polys: *const Polygons, rule: FillRule, p: Point) bool {
    var winding: i32 = 0;
    // Edges through the point, as SkPath::contains counts them.
    var on_count: u32 = 0;
    var tangents: Point = .{ .x = 0, .y = 0 };
    for (polys.contours.items) |c| {
        if (c.len == 0) continue;
        const pts = polys.contourPoints(c);
        for (pts, 0..) |a, i| {
            const b = if (i + 1 == pts.len) pts[0] else pts[i + 1];
            if (onSegment(a, b, p)) {
                on_count += 1;
                const d = b.sub(a);
                const len = @sqrt(d.dot(d));
                if (len > 0) tangents = tangents.add(d.scale(1 / len));
                continue;
            }
            if (a.y <= p.y) {
                if (b.y > p.y and b.sub(a).cross(p.sub(a)) > 0) winding += 1;
            } else if (b.y <= p.y and b.sub(a).cross(p.sub(a)) < 0) {
                winding -= 1;
            }
        }
    }
    const inside = switch (rule) {
        .nonzero => winding != 0,
        .evenodd => @mod(winding, 2) != 0,
    };
    if (inside or on_count == 0) return inside;
    // On the outline: inside unless it is an even number of edges that
    // cancel out (a zero-area path, like a line there and back).
    if (on_count % 2 == 1 or rule == .evenodd) return on_count % 2 == 1;
    return @abs(tangents.x) > 1e-9 or @abs(tangents.y) > 1e-9;
}

fn onSegment(a: Point, b: Point, p: Point) bool {
    const ab = b.sub(a);
    const ap = p.sub(a);
    const len2 = ab.dot(ab);
    if (len2 == 0) return a.eql(p);
    const cross = ab.cross(ap);
    if (@abs(cross) > 1e-9 * @sqrt(len2)) return false;
    const t = ap.dot(ab) / len2;
    return t >= -1e-12 and t <= 1 + 1e-12;
}

/// Coverage as an 8-bit alpha. Skia scales coverage by 256 and clamps, so a
/// pixel three quarters covered gets 192.
pub inline fn coverageAlpha(c: f32) u8 {
    const v = @round(c * 256);
    if (v >= 255) return 255;
    if (!(v > 0)) return 0;
    return @intFromFloat(v);
}

const testing = std.testing;

const TestSink = struct {
    width: usize,
    out: []f32,

    pub fn row(self: *TestSink, y: i32, x0: i32, cov: []const f32) void {
        const yy: usize = @intCast(y);
        const xx: usize = @intCast(x0);
        @memcpy(self.out[yy * self.width + xx ..][0..cov.len], cov);
    }
};

fn rasterTest(polys: *const Polygons, rule: FillRule, w: usize, h: usize) ![]f32 {
    const out = try testing.allocator.alloc(f32, w * h);
    @memset(out, 0);
    var sink: TestSink = .{ .width = w, .out = out };
    try fill(testing.allocator, polys, rule, .{ .x0 = 0, .y0 = 0, .x1 = @intCast(w), .y1 = @intCast(h) }, false, &sink);
    return out;
}

test "canvas.raster: rect coverage" {
    var path: Path = .{};
    defer path.deinit(testing.allocator);
    try path.rect(testing.allocator, .{}, 0.5, 0.5, 2, 2);
    var polys: Polygons = .{};
    defer polys.deinit(testing.allocator);
    try path.flatten(testing.allocator, .{}, 0.1, &polys);
    const out = try rasterTest(&polys, .nonzero, 4, 4);
    defer testing.allocator.free(out);
    try testing.expectApproxEqAbs(0.25, out[0], 1e-6);
    try testing.expectApproxEqAbs(0.5, out[1], 1e-6);
    try testing.expectApproxEqAbs(1, out[5], 1e-6);
    try testing.expectApproxEqAbs(0, out[3], 1e-6);
    try testing.expectEqual(64, coverageAlpha(out[0]));
    try testing.expectEqual(128, coverageAlpha(out[1]));
    try testing.expectEqual(255, coverageAlpha(out[5]));
}

test "canvas.raster: evenodd and offscreen edges" {
    var path: Path = .{};
    defer path.deinit(testing.allocator);
    try path.rect(testing.allocator, .{}, -5, 1, 8, 8);
    try path.rect(testing.allocator, .{}, 1, 3, 1, 1);
    var polys: Polygons = .{};
    defer polys.deinit(testing.allocator);
    try path.flatten(testing.allocator, .{}, 0.1, &polys);
    const out = try rasterTest(&polys, .evenodd, 4, 4);
    defer testing.allocator.free(out);
    try testing.expectApproxEqAbs(0, out[0], 1e-6);
    try testing.expectApproxEqAbs(1, out[4], 1e-6);
    try testing.expectApproxEqAbs(1, out[6], 1e-6);
    try testing.expectApproxEqAbs(0, out[7], 1e-6);
    try testing.expectApproxEqAbs(0, out[13], 1e-6);
    try testing.expectApproxEqAbs(1, out[12], 1e-6);
    try testing.expect(contains(&polys, .evenodd, .{ .x = 0, .y = 2 }));
    try testing.expect(!contains(&polys, .evenodd, .{ .x = 1.5, .y = 3.5 }));
    try testing.expect(contains(&polys, .nonzero, .{ .x = 1.5, .y = 3.5 }));
}
