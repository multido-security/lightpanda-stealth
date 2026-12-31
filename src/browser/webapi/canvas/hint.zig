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

//! Glyph boxes from Chrome's hinted outlines (src/rust/hint): Chrome on
//! Linux measures a glyph by its lightly autohinted path, rounded out to
//! whole pixels, and canvas measureText and SVG text report those boxes.

const std = @import("std");
const skgeom = @import("skgeom.zig");

const Allocator = std.mem.Allocator;

/// One font face, as skrifa reads it.
pub const Face = opaque {};

extern "c" fn lp_hint_font_new(data: [*]const u8, len: usize, index: u32) ?*Face;
extern "c" fn lp_hint_font_free(face: *Face) void;
extern "c" fn lp_hint_glyph_box(face: *const Face, size: f32, skew_x: f32, hinted: bool, glyph: u16, out: *[4]f32) bool;
extern "c" fn lp_hint_glyph_path(face: *const Face, size: f32, hinted: bool, glyph: u16, verbs: [*]u8, verbs_cap: usize, points: [*]f32, points_cap: usize, counts: *[2]usize) bool;

/// A glyph of shaped text, in 16.16 px, y up.
pub const Shaped = extern struct {
    id: u32,
    /// The byte its cluster starts at.
    cluster: u32,
    advance: i32,
    x: i32,
    y: i32,
};

pub const ShapeOptions = struct { rtl: bool, kerning: bool, ligatures: bool };

extern "c" fn lp_hint_shape(face: *const Face, text: [*]const u8, len: usize, size: f32, rtl: bool, kerning: bool, ligatures: bool, out: [*]Shaped, cap: usize) usize;

extern "c" fn lp_bidi_levels(text: [*]const u8, len: usize, rtl: bool, out: [*]u8) bool;

/// The bidi embedding level of each byte of `text`, one paragraph.
pub fn bidiLevels(allocator: Allocator, text: []const u8, rtl: bool) ![]u8 {
    const out = try allocator.alloc(u8, text.len);
    if (!lp_bidi_levels(text.ptr, text.len, rtl, out.ptr)) @memset(out, @intFromBool(rtl));
    return out;
}

/// `text`, all in one direction and script, as HarfBuzz shapes it at `size`
/// px, in visual order. Empty when the font can't be read.
pub fn shape(allocator: Allocator, face: *const Face, text: []const u8, size: f32, opts: ShapeOptions) ![]Shaped {
    // Few scripts have more glyphs than bytes.
    var out = try allocator.alloc(Shaped, text.len + 8);
    errdefer allocator.free(out);
    while (true) {
        const n = lp_hint_shape(face, text.ptr, text.len, size, opts.rtl, opts.kerning, opts.ligatures, out.ptr, out.len);
        const fits = n <= out.len;
        out = try allocator.realloc(out, n);
        if (fits) return out;
    }
}

/// A handle on the face at `index` of the file `data`, or null when it has
/// no outlines. `data` must outlive it.
pub fn open(data: []const u8, index: u32) ?*Face {
    return lp_hint_font_new(data.ptr, data.len, index);
}

pub fn close(face: *Face) void {
    lp_hint_font_free(face);
}

/// A glyph's box in y-down px around its origin, the way Skia makes it.
pub const Box = struct {
    left: f32,
    top: f32,
    right: f32,
    bottom: f32,

    pub fn isEmpty(self: Box) bool {
        return !(self.right > self.left and self.bottom > self.top);
    }
};

/// Glyph `id`'s box at `size` px, x skewed by `skew_x` per px down (Skia's
/// fake italic is -1/4, and turns hinting off), or null when the face has no
/// outline for it.
pub fn glyphBox(face: *const Face, size: f32, skew_x: f32, hinted: bool, id: u16) ?Box {
    var out: [4]f32 = undefined;
    if (!lp_hint_glyph_box(face, size, skew_x, hinted, id, &out)) return null;
    return .{ .left = out[0], .top = out[1], .right = out[2], .bottom = out[3] };
}

/// Glyph `id`'s outline at `size` px, y down, as Skia's Fontations scaler
/// makes its path (VerbsPointsPen): lightly hinted, as its box is, when
/// `hinted`, as designed otherwise. Replaces what `out` held; false when the
/// face has no outline for it.
pub fn glyphPath(allocator: Allocator, face: *const Face, size: f32, hinted: bool, id: u16, out: *skgeom.Builder) !bool {
    out.reset();
    var verbs: [256]u8 = undefined;
    var points: [512][2]f32 = undefined;
    var counts: [2]usize = undefined;
    if (!lp_hint_glyph_path(face, size, hinted, id, &verbs, verbs.len, @ptrCast(&points), points.len, &counts)) return false;
    if (counts[0] <= verbs.len and counts[1] <= points.len) {
        try appendPath(allocator, verbs[0..counts[0]], points[0..counts[1]], out);
        return true;
    }
    // A big glyph: again, with room for it.
    const big_verbs = try allocator.alloc(u8, counts[0]);
    defer allocator.free(big_verbs);
    const big_points = try allocator.alloc([2]f32, counts[1]);
    defer allocator.free(big_points);
    if (!lp_hint_glyph_path(face, size, hinted, id, big_verbs.ptr, big_verbs.len, @ptrCast(big_points.ptr), big_points.len, &counts)) return false;
    if (counts[0] > big_verbs.len or counts[1] > big_points.len) return false;
    try appendPath(allocator, big_verbs[0..counts[0]], big_points[0..counts[1]], out);
    return true;
}

/// SkPath::Make over the scaler's verbs and points, taken as they are.
fn appendPath(allocator: Allocator, verbs: []const u8, points: []const [2]f32, out: *skgeom.Builder) !void {
    try out.verbs.ensureUnusedCapacity(allocator, verbs.len);
    try out.points.ensureUnusedCapacity(allocator, points.len);
    var need: usize = 0;
    for (verbs) |v| {
        const verb: skgeom.Verb = switch (v) {
            0 => .move,
            1 => .line,
            2 => .quad,
            4 => .cubic,
            5 => .close,
            else => {
                out.reset();
                return;
            },
        };
        need += skgeom.ptsInVerb(verb);
        out.verbs.appendAssumeCapacity(verb);
    }
    if (need != points.len) {
        out.reset();
        return;
    }
    for (points) |p| out.points.appendAssumeCapacity(.{ .x = p[0], .y = p[1] });
}
