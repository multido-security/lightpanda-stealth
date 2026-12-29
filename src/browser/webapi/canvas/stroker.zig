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

//! Turns flattened contours into the polygons of their stroke, to be
//! filled with the nonzero rule: each contour's offset outline (left side
//! forward, right side back) with the canvas joins and caps, the way Skia's
//! stroker builds it. Dashing splits contours into dashes beforehand.

const std = @import("std");

const geom = @import("geom.zig");
const Path = @import("Path.zig");

const Point = geom.Point;
const Polygons = Path.Polygons;
const Allocator = std.mem.Allocator;

pub const Cap = enum { butt, round, square };
pub const Join = enum { round, bevel, miter };

pub const Style = struct {
    width: f64 = 1,
    cap: Cap = .butt,
    join: Join = .miter,
    miter_limit: f64 = 10,
    /// Maximum distance between a round join's true arc and its polygon,
    /// in the same units as the points.
    tolerance: f64 = 0.05,
    /// Round caps and joins as Skia draws them (see Path.appendArc).
    skia_arcs: bool = false,
};

pub fn stroke(allocator: Allocator, input: *const Polygons, style: Style, out: *Polygons) !void {
    var s: Stroker = .{
        .allocator = allocator,
        .out = out,
        .style = style,
        .hw = style.width / 2,
        .arc_step = arcStep(style.width / 2, style.tolerance),
    };
    var pts: std.ArrayList(Point) = .empty;
    defer pts.deinit(allocator);
    for (input.contours.items) |c| {
        pts.clearRetainingCapacity();
        for (input.contourPoints(c)) |p| {
            if (!p.isFinite()) continue;
            if (pts.items.len > 0 and pts.items[pts.items.len - 1].eql(p)) continue;
            try pts.append(allocator, p);
        }
        if (c.closed and pts.items.len > 1 and pts.items[0].eql(pts.items[pts.items.len - 1])) {
            _ = pts.pop();
        }
        switch (pts.items.len) {
            0 => {},
            // A zero-length subpath that had a segment draws its caps.
            1 => if (c.len >= 2) try s.dot(pts.items[0]),
            else => if (c.closed) try s.closed(pts.items) else try s.open(pts.items),
        }
    }
}

fn arcStep(radius: f64, tolerance: f64) f64 {
    if (!(radius > tolerance)) return std.math.pi / 2.0;
    return @max(0.02, 2 * std.math.acos(1 - tolerance / radius));
}

fn normal(d: Point) Point {
    return .{ .x = -d.y, .y = d.x };
}

fn direction(a: Point, b: Point) Point {
    const v = b.sub(a);
    return v.scale(1 / v.length());
}

const Stroker = struct {
    allocator: Allocator,
    out: *Polygons,
    style: Style,
    hw: f64,
    arc_step: f64,

    fn begin(self: *Stroker, p: Point) !void {
        try self.out.begin(self.allocator, p);
    }

    fn add(self: *Stroker, p: Point) !void {
        try self.out.add(self.allocator, p);
    }

    fn dot(self: *Stroker, p: Point) !void {
        const hw = self.hw;
        switch (self.style.cap) {
            .butt => {},
            .square => {
                try self.begin(.{ .x = p.x - hw, .y = p.y - hw });
                try self.add(.{ .x = p.x + hw, .y = p.y - hw });
                try self.add(.{ .x = p.x + hw, .y = p.y + hw });
                try self.add(.{ .x = p.x - hw, .y = p.y + hw });
                self.out.closeContour();
            },
            .round => {
                try self.begin(.{ .x = p.x + hw, .y = p.y });
                try self.arc(p, 0, 2 * std.math.pi);
                self.out.closeContour();
            },
        }
    }

    /// Points along the circle of radius hw around `center` from angle a0
    /// (exclusive) to a1 (inclusive).
    fn arc(self: *Stroker, center: Point, a0: f64, a1: f64) !void {
        // As Skia builds round caps and joins: conics, so they come out
        // the same as an arc() of the same radius.
        if (self.style.skia_arcs) return Path.appendArc(self.allocator, center, self.hw, a0, a1, self.out);
        const sweep = a1 - a0;
        const n: usize = @intFromFloat(@max(1, @min(1024, @ceil(@abs(sweep) / self.arc_step))));
        for (1..n + 1) |i| {
            const a = a0 + sweep * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n));
            try self.add(.{ .x = center.x + self.hw * @cos(a), .y = center.y + self.hw * @sin(a) });
        }
    }

    fn open(self: *Stroker, pts: []const Point) !void {
        const n = pts.len;
        const hw = self.hw;
        const d_first = direction(pts[0], pts[1]);
        const d_last = direction(pts[n - 2], pts[n - 1]);

        try self.begin(pts[0].add(normal(d_first).scale(hw)));
        for (1..n - 1) |i| {
            try self.join(pts[i], direction(pts[i - 1], pts[i]), direction(pts[i], pts[i + 1]));
        }
        try self.add(pts[n - 1].add(normal(d_last).scale(hw)));
        try self.cap(pts[n - 1], d_last);
        var i = n - 2;
        while (i >= 1) : (i -= 1) {
            try self.join(pts[i], direction(pts[i + 1], pts[i]), direction(pts[i], pts[i - 1]));
        }
        try self.add(pts[0].sub(normal(d_first).scale(hw)));
        try self.cap(pts[0], d_first.scale(-1));
        self.out.closeContour();
    }

    fn closed(self: *Stroker, pts: []const Point) !void {
        const n = pts.len;
        // Left side, forward.
        for (0..n) |i| {
            const prev = pts[(i + n - 1) % n];
            const next = pts[(i + 1) % n];
            const din = direction(prev, pts[i]);
            const dout = direction(pts[i], next);
            if (i == 0) try self.begin(pts[i].add(normal(din).scale(self.hw)));
            try self.join(pts[i], din, dout);
        }
        self.out.closeContour();
        // Right side, backward.
        var k: usize = 0;
        while (k < n) : (k += 1) {
            const i = (n - k) % n;
            const prev = pts[(i + 1) % n];
            const next = pts[(i + n - 1) % n];
            const din = direction(prev, pts[i]);
            const dout = direction(pts[i], next);
            if (k == 0) try self.begin(pts[i].add(normal(din).scale(self.hw)));
            try self.join(pts[i], din, dout);
        }
        self.out.closeContour();
    }

    /// The left-side points at vertex `p` between the incoming and outgoing
    /// directions. The previous point added is p + normal(din) * hw (or
    /// about to be); this adds the rest up to p + normal(dout) * hw.
    fn join(self: *Stroker, p: Point, din: Point, dout: Point) !void {
        const hw = self.hw;
        const n0 = normal(din).scale(hw);
        const n1 = normal(dout).scale(hw);
        const a = p.add(n0);
        const b = p.add(n1);
        const cross = din.cross(dout);
        const dot_ = din.dot(dout);
        if (@abs(cross) < 1e-12 and dot_ > 0) {
            try self.add(a);
            return;
        }
        // Turning towards this side: it's the inside of the corner. Going
        // through the pivot keeps short segments covered.
        if (cross > 0) {
            try self.add(a);
            try self.add(p);
            try self.add(b);
            return;
        }
        try self.add(a);
        switch (self.style.join) {
            .bevel => {},
            .miter => {
                // 1 / sin(half the angle between the segments).
                const sin_half = @sqrt(@max(0, (1 + dot_) / 2));
                if (sin_half > 0 and 1 / sin_half <= self.style.miter_limit) {
                    const bis = n0.add(n1);
                    const len = bis.length();
                    if (len > 0) {
                        try self.add(p.add(bis.scale(hw / sin_half / len)));
                    }
                }
            },
            .round => {
                const a0 = std.math.atan2(n0.y, n0.x);
                var a1 = std.math.atan2(n1.y, n1.x);
                // Outer side: the arc turns opposite to the corner.
                if (a1 > a0) a1 -= 2 * std.math.pi;
                try self.arc(p, a0, a1);
                return;
            },
        }
        try self.add(b);
    }

    /// The cap at `p` for a stroke ending in direction `d`, from the left
    /// side point (already added) round to the right side point.
    fn cap(self: *Stroker, p: Point, d: Point) !void {
        const hw = self.hw;
        const n = normal(d).scale(hw);
        switch (self.style.cap) {
            .butt => {},
            .square => {
                const ext = d.scale(hw);
                try self.add(p.add(n).add(ext));
                try self.add(p.sub(n).add(ext));
            },
            .round => {
                const a0 = std.math.atan2(n.y, n.x);
                try self.arc(p, a0, a0 - std.math.pi);
                return;
            },
        }
        try self.add(p.sub(n));
    }
};

/// Splits contours into dashes. `pattern` has an even number of entries
/// summing to more than zero; `offset` is lineDashOffset.
pub fn dash(allocator: Allocator, input: *const Polygons, pattern: []const f64, offset: f64, out: *Polygons) !void {
    var total: f64 = 0;
    for (pattern) |v| total += v;
    if (!(total > 0) or !std.math.isFinite(total)) return;

    for (input.contours.items) |c| {
        const pts = input.contourPoints(c);
        if (pts.len == 0) continue;
        // Phase: where in the pattern the contour starts.
        var index: usize = 0;
        var remaining: f64 = 0;
        {
            var phase = @mod(offset, total);
            if (!std.math.isFinite(phase)) phase = 0;
            while (phase >= pattern[index]) {
                phase -= pattern[index];
                index = (index + 1) % pattern.len;
            }
            remaining = pattern[index] - phase;
        }
        var on = index % 2 == 0;
        var drawing = false;
        if (on) {
            try out.begin(allocator, pts[0]);
            drawing = true;
        }
        const segments = if (c.closed) pts.len else pts.len - 1;
        for (0..segments) |i| {
            const a = pts[i];
            const b = pts[(i + 1) % pts.len];
            const len = b.sub(a).length();
            var pos: f64 = 0;
            while (len - pos > remaining) {
                pos += remaining;
                const p = a.lerp(b, pos / len);
                if (on) {
                    try out.add(allocator, p);
                    drawing = false;
                } else {
                    try out.begin(allocator, p);
                    drawing = true;
                }
                on = !on;
                index = (index + 1) % pattern.len;
                remaining = pattern[index];
            }
            remaining -= len - pos;
            if (drawing) try out.add(allocator, b);
        }
    }
}

const testing = std.testing;
const raster = @import("raster.zig");

test "canvas.stroker: horizontal line" {
    var input: Polygons = .{};
    defer input.deinit(testing.allocator);
    try input.begin(testing.allocator, .{ .x = 1, .y = 4 });
    try input.add(testing.allocator, .{ .x = 7, .y = 4 });
    var out: Polygons = .{};
    defer out.deinit(testing.allocator);
    try stroke(testing.allocator, &input, .{ .width = 2, .cap = .square }, &out);
    try testing.expect(raster.contains(&out, .nonzero, .{ .x = 0.5, .y = 4.5 }));
    try testing.expect(!raster.contains(&out, .nonzero, .{ .x = 8.5, .y = 4 }));
    try testing.expect(!raster.contains(&out, .nonzero, .{ .x = 4, .y = 5.5 }));
}

test "canvas.stroker: closed square has a hole" {
    var input: Polygons = .{};
    defer input.deinit(testing.allocator);
    try input.begin(testing.allocator, .{ .x = 2, .y = 2 });
    try input.add(testing.allocator, .{ .x = 6, .y = 2 });
    try input.add(testing.allocator, .{ .x = 6, .y = 6 });
    try input.add(testing.allocator, .{ .x = 2, .y = 6 });
    input.closeContour();
    var out: Polygons = .{};
    defer out.deinit(testing.allocator);
    try stroke(testing.allocator, &input, .{ .width = 2 }, &out);
    try testing.expect(raster.contains(&out, .nonzero, .{ .x = 1.5, .y = 1.5 }));
    try testing.expect(!raster.contains(&out, .nonzero, .{ .x = 4, .y = 4 }));
    try testing.expect(raster.contains(&out, .nonzero, .{ .x = 4, .y = 2.5 }));
}

test "canvas.stroker: dashes" {
    var input: Polygons = .{};
    defer input.deinit(testing.allocator);
    try input.begin(testing.allocator, .{ .x = 0, .y = 0 });
    try input.add(testing.allocator, .{ .x = 10, .y = 0 });
    var out: Polygons = .{};
    defer out.deinit(testing.allocator);
    try dash(testing.allocator, &input, &.{ 3, 2 }, 1, &out);
    // [0,2] [4,7] [9,10]
    try testing.expectEqual(3, out.contours.items.len);
    try testing.expectApproxEqAbs(2, out.contourPoints(out.contours.items[0])[1].x, 1e-9);
    try testing.expectApproxEqAbs(4, out.contourPoints(out.contours.items[1])[0].x, 1e-9);
    try testing.expectApproxEqAbs(7, out.contourPoints(out.contours.items[1])[1].x, 1e-9);
    try testing.expectApproxEqAbs(9, out.contourPoints(out.contours.items[2])[0].x, 1e-9);
}
