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

//! Skia's anti-aliased rectangles (SkScan_Antihair.cpp): a rectangle that
//! stays one on the canvas is filled (AntiFillRect) or framed with miter
//! joins (AntiFrameRect) from its edges in 1/256ths of a pixel, rather
//! than as a path. A sink takes Skia's blits, as hairline.zig's does.

const std = @import("std");

const aaa = @import("aaa.zig");
const skgeom = @import("skgeom.zig");

const Rect = skgeom.Rect;
const Point = skgeom.Point;
const IRect = aaa.IRect;

/// Coordinates past this take no part in a canvas; keeps the integers
/// from overflowing.
const limit: f32 = 32767;

/// SkScalarToFDot8 as AntiFillRect gets there: through 16.16, rounded.
fn roundDot8(v: f32) i32 {
    const fixed: i64 = @intFromFloat(@as(f64, std.math.clamp(v, -limit, limit)) * 65536);
    return @intCast((fixed + 0x80) >> 8);
}

/// SkScalarToFDot8: truncated.
fn dot8(v: f32) i32 {
    return @intFromFloat(std.math.clamp(v, -limit, limit) * 256);
}

fn alphaMul(value: i32, alpha256: i32) u8 {
    return @intCast((value * alpha256) >> 8);
}

/// The coverage left out of a pixel by two edges: a + b - a*b.
fn invAlphaMul(a: i32, b: i32) u8 {
    const prod = a * b + 128;
    return @intCast(a + b - ((prod + (prod >> 8)) >> 8));
}

/// Fills `r` (device space, sorted) within `clip`.
pub fn fill(r: Rect, clip: IRect, sink: anytype) void {
    const c: Rect = .{
        .left = @max(r.left, @as(f32, @floatFromInt(clip.left))),
        .top = @max(r.top, @as(f32, @floatFromInt(clip.top))),
        .right = @min(r.right, @as(f32, @floatFromInt(clip.right))),
        .bottom = @min(r.bottom, @as(f32, @floatFromInt(clip.bottom))),
    };
    if (c.isEmpty()) return;
    fillDot8(roundDot8(c.left), roundDot8(c.top), roundDot8(c.right), roundDot8(c.bottom), sink, true);
}

fn fillDot8(l: i32, t: i32, r: i32, b: i32, sink: anytype, inner: bool) void {
    if (l >= r or t >= b) return;
    var top = t >> 8;
    if (top == (b - 1) >> 8) return scanline(l, top, r, b - t - 1, sink);
    if (t & 0xFF != 0) {
        scanline(l, top, r, 256 - (t & 0xFF), sink);
        top += 1;
    }
    const bottom = b >> 8;
    const height = bottom - top;
    if (height > 0) {
        var left = l >> 8;
        if (left == (r - 1) >> 8) {
            sink.blitV(left, top, height, @as(u8, @intCast(r - l - 1)));
        } else {
            if (l & 0xFF != 0) {
                sink.blitV(left, top, height, @as(u8, @intCast(256 - (l & 0xFF))));
                left += 1;
            }
            const right = r >> 8;
            if (right > left and inner) sink.blitRect(left, top, right - left, height);
            if (r & 0xFF != 0) sink.blitV(right, top, height, @as(u8, @intCast(r & 0xFF)));
        }
    }
    if (b & 0xFF != 0) scanline(l, bottom, r, b & 0xFF, sink);
}

fn scanline(l: i32, y: i32, r: i32, alpha: i32, sink: anytype) void {
    var left = l >> 8;
    if (left == (r - 1) >> 8) return sink.blitV(left, y, 1, alphaMul(alpha, r - l));
    if (l & 0xFF != 0) {
        sink.blitV(left, y, 1, alphaMul(alpha, 256 - (l & 0xFF)));
        left += 1;
    }
    const right = r >> 8;
    if (right > left) sink.blitAntiRun(left, y, right - left, @as(u8, @intCast(@min(alpha, 255))));
    if (r & 0xFF != 0) sink.blitV(right, y, 1, alphaMul(alpha, r & 0xFF));
}

/// Frames `r` with a line `size` wide (device space).
pub fn frame(r: Rect, size: Point, clip: IRect, sink: anytype) void {
    const T = @typeInfo(@TypeOf(sink)).pointer.child;
    var clipped: Clipped(T) = .{ .inner = sink, .clip = clip };
    frameInto(r, size, &clipped);
}

fn frameInto(r: Rect, size: Point, sink: anytype) void {
    var rx = size.x * 0.5;
    var ry = size.y * 0.5;
    var ol = dot8(r.left - rx);
    var ot = dot8(r.top - ry);
    var or_ = dot8(r.right + rx);
    var ob = dot8(r.bottom + ry);
    rx = size.x - rx;
    ry = size.y - ry;
    var il = dot8(r.left + rx);
    var it = dot8(r.top + ry);
    var ir = dot8(r.right - rx);
    var ib = dot8(r.bottom - ry);
    if (size.x < 1 or size.y < 1) {
        alignThin(&ol, &il);
        alignThin(&ot, &it);
        alignThin(&ir, &or_);
        alignThin(&ib, &ob);
    }
    fillDot8(ol, ot, or_, ob, sink, false);
    const outer: IRect = .{ .left = ceil8(ol), .top = ceil8(ot), .right = or_ >> 8, .bottom = ob >> 8 };
    if (il >= ir or it >= ib) return rectIfAny(outer.left, outer.top, outer.right, outer.bottom, sink);
    const inner: IRect = .{ .left = il >> 8, .top = it >> 8, .right = ceil8(ir), .bottom = ceil8(ib) };
    rectIfAny(outer.left, outer.top, outer.right, inner.top, sink);
    rectIfAny(outer.left, inner.top, inner.left, inner.bottom, sink);
    rectIfAny(inner.right, inner.top, outer.right, inner.bottom, sink);
    rectIfAny(outer.left, inner.bottom, outer.right, outer.bottom, sink);
    innerDot8(il, it, ir, ib, sink);
}

fn ceil8(v: i32) i32 {
    return (v + 0xFF) >> 8;
}

/// align_thin_stroke: an edge narrower than a pixel stays in one.
fn alignThin(a: *i32, b: *i32) void {
    if (a.* >> 8 == b.* >> 8) {
        b.* -= a.* & 0xFF;
        a.* &= ~@as(i32, 0xFF);
    }
}

fn rectIfAny(l: i32, t: i32, r: i32, b: i32, sink: anytype) void {
    if (l < r and t < b) sink.blitRect(l, t, r - l, b - t);
}

/// innerstrokedot8: the partly covered pixels around the hole.
fn innerDot8(l: i32, t: i32, r: i32, b: i32, sink: anytype) void {
    var top = t >> 8;
    if (top == (b - 1) >> 8) {
        const alpha = 256 - (b - t);
        if (alpha != 0) innerScanline(l, top, r, alpha, sink);
        return;
    }
    if (t & 0xFF != 0) {
        innerScanline(l, top, r, t & 0xFF, sink);
        top += 1;
    }
    const bottom = b >> 8;
    const height = bottom - top;
    if (height > 0) {
        if (l & 0xFF != 0) sink.blitV(l >> 8, top, height, @as(u8, @intCast(l & 0xFF)));
        if (r & 0xFF != 0) sink.blitV(r >> 8, top, height, @as(u8, @intCast(~r & 0xFF)));
    }
    if (b & 0xFF != 0) innerScanline(l, bottom, r, ~b & 0xFF, sink);
}

fn innerScanline(l: i32, y: i32, r: i32, alpha: i32, sink: anytype) void {
    var left = l >> 8;
    if (left == (r - 1) >> 8) {
        var width = r - l;
        width -= width >> 8;
        return sink.blitV(left, y, 1, invAlphaMul(alpha, width));
    }
    if (l & 0xFF != 0) {
        sink.blitV(left, y, 1, invAlphaMul(alpha, l & 0xFF));
        left += 1;
    }
    const right = r >> 8;
    if (right > left) sink.blitAntiRun(left, y, right - left, @as(u8, @intCast(@min(alpha, 255))));
    if (r & 0xFF != 0) sink.blitV(right, y, 1, invAlphaMul(alpha, ~r & 0xFF));
}

/// SkRectClipBlitter, for the blits above.
fn Clipped(comptime Inner: type) type {
    return struct {
        const Self = @This();
        inner: *Inner,
        clip: IRect,

        fn blitV(self: *Self, x: i32, y: i32, h: i32, alpha: u8) void {
            if (alpha == 0 or x < self.clip.left or x >= self.clip.right) return;
            const top = @max(y, self.clip.top);
            const bottom = @min(y + h, self.clip.bottom);
            if (top < bottom) self.inner.blitV(x, top, bottom - top, alpha);
        }

        fn blitAntiRun(self: *Self, x: i32, y: i32, w: i32, alpha: u8) void {
            if (y < self.clip.top or y >= self.clip.bottom) return;
            const left = @max(x, self.clip.left);
            const right = @min(x + w, self.clip.right);
            if (left < right) self.inner.blitAntiRun(left, y, right - left, alpha);
        }

        fn blitRect(self: *Self, x: i32, y: i32, w: i32, h: i32) void {
            const r = (IRect{ .left = x, .top = y, .right = x + w, .bottom = y + h }).intersect(self.clip) orelse return;
            self.inner.blitRect(r.left, r.top, r.width(), r.height());
        }
    };
}
