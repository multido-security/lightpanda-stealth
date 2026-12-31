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

//! Glyph masks the way Chrome's software canvas draws text. Skia's scaler
//! (SkScalerContext over Fontations) makes each glyph's 8-bit mask from its
//! outline, lightly hinted at the size the device matrix gives it, filled
//! with the analytic rasterizer and gamma-corrected for the text's
//! luminance (no correction under a blur, which is applied per glyph). The
//! device then blits the masks at whole pixels, the glyph's position
//! rounded to a quarter pixel along the baseline and whole pixels across
//! it (SkGlyphRunPainter::drawForBitmapDevice, SkScalerContext::getImage).

const std = @import("std");

const aaa = @import("aaa.zig");
const blur = @import("blur.zig");
const hint = @import("hint.zig");
const paint = @import("paint.zig");
const skgeom = @import("skgeom.zig");
const skstroke = @import("skstroke.zig");

const Allocator = std.mem.Allocator;
const Matrix = skgeom.Matrix;
const Point = skgeom.Point;

extern "c" fn powf(x: f32, y: f32) f32;

/// Past this size (in device pixels along either axis) Skia draws glyphs
/// as paths rather than masks (SkStrikeSpec::ShouldDrawAsPath).
const max_mask_size: f32 = 256;

/// sk_relax: the scaler's matrix, each entry rounded to 1/1024.
fn relax(x: f32) f32 {
    return @floor(x * 1024 + 0.5) / 1024;
}

/// Which way glyph positions keep a fraction of a pixel
/// (SkAxisAlignment, for horizontal text with baseline snapping).
const Alignment = enum { x, y, none };

/// One font at one size under one device matrix: what Skia's
/// SkScalerContextRec and the Fontations scaler work out from them.
pub const Strike = struct {
    /// The size the outline is made at (fScale.y).
    size: f32,
    /// Whether hinting stays on (not for a skewed or rotated strike).
    hinted: bool,
    /// What takes the outline at `size` to device axes (fRemainingMatrix).
    remaining: Matrix,
    /// The relaxed device 2x2 (fPost2x2), which a stroke is made under.
    post: Matrix,
    alignment: Alignment,

    /// The strike for text `text_size` px, `skew_x` its fake italic (0 or
    /// -1/4), under device matrix `device`. Null for a singular one, which
    /// draws nothing (SkScalerContextRec::computeMatrices).
    pub fn init(device: Matrix, text_size: f32, skew_x: f32) ?Strike {
        const post: Matrix = .{ .sx = relax(device.sx), .kx = relax(device.kx), .ky = relax(device.ky), .sy = relax(device.sy) };
        // SkFontPriv::MakeTextMatrix, then the 2x2 after it.
        const local: Matrix = .{ .sx = text_size, .kx = skew_x * text_size, .sy = text_size };
        const a = Matrix.concat(post, local);

        const skewed_or_flipped = a.kx != 0 or a.ky != 0 or a.sx < 0 or a.sy < 0;
        var ga = a;
        if (skewed_or_flipped) ga = Matrix.concat(givens(a.sx, a.ky), a);
        const nearly_zero: f32 = 1.0 / 4096.0;
        if (@abs(ga.sx) <= nearly_zero or @abs(ga.sy) <= nearly_zero or !finite(ga)) return null;

        // PreMatrixScale::kVertical: the outline at the vertical scale.
        const s = @abs(ga.sy);
        var remaining: Matrix = .{};
        if (!skewed_or_flipped and a.sx == a.sy) {
            // Nothing left.
        } else if (!skewed_or_flipped) {
            remaining.sx = a.sx / s;
        } else {
            remaining = a.preScale(1 / s, 1 / s);
        }

        // SkTypeface_Fontations::onFilterRec: hinting needs the strike axis
        // aligned.
        const axis_aligned = skew_x == 0 and ((post.kx == 0 and post.ky == 0) or (post.sx == 0 and post.sy == 0));
        const alignment: Alignment = if (post.ky == 0) .x else if (post.sx == 0) .y else .none;
        return .{ .size = s, .hinted = axis_aligned, .remaining = remaining, .post = post, .alignment = alignment };
    }

    /// Whether Skia draws text `text_size` px (skewed by `skew_x`) under
    /// `position` as paths instead (SkStrikeSpec::ShouldDrawAsPath).
    pub fn drawsAsPath(position: Matrix, text_size: f32, skew_x: f32) bool {
        const local: Matrix = .{ .sx = text_size, .kx = skew_x * text_size, .sy = text_size };
        const m = Matrix.concat(position, local);
        const limit = max_mask_size * max_mask_size;
        return m.sx * m.sx + m.ky * m.ky > limit or m.kx * m.kx + m.sy * m.sy > limit;
    }

    /// Where a glyph at `pos` (the run's space) lands under `position`
    /// (the device matrix after the run's origin): its whole-pixel origin
    /// and the fraction of a pixel its outline is moved by
    /// (prepare_for_direct_mask_drawing, SkPackedGlyphID).
    pub fn place(self: *const Strike, position: Matrix, pos: Point) ?Placement {
        // Skia keeps four positions per pixel along the baseline.
        const quarter: f32 = 1.0 / 8.0;
        const half_x: f32 = if (self.alignment == .y) 0.5 else quarter;
        const half_y: f32 = if (self.alignment == .x) 0.5 else quarter;
        var rounding = position;
        rounding.tx += half_x;
        rounding.ty += half_y;
        const mapped = rounding.mapPoint(pos);
        if (!mapped.isFinite()) return null;
        const fx = @floor(mapped.x);
        const fy = @floor(mapped.y);
        if (!(@abs(fx) < 1e9 and @abs(fy) < 1e9)) return null;
        const sub_x: f32 = if (self.alignment == .y) 0 else subField(mapped.x);
        const sub_y: f32 = if (self.alignment == .x) 0 else subField(mapped.y);
        return .{ .x = @intFromFloat(fx), .y = @intFromFloat(fy), .sub = .{ .x = sub_x, .y = sub_y } };
    }
};

/// PackIDSkPoint's sub-pixel field, as the offset getSubXFixed gives back.
fn subField(v: f32) f32 {
    const f = (v - @floor(v)) + 1.0;
    const field: u32 = @as(u32, @intFromFloat(f * 4)) & 3;
    return @as(f32, @floatFromInt(field)) / 4;
}

pub const Placement = struct {
    x: i32,
    y: i32,
    sub: Point,
};

fn finite(m: Matrix) bool {
    return std.math.isFinite(m.sx) and std.math.isFinite(m.kx) and std.math.isFinite(m.ky) and std.math.isFinite(m.sy);
}

/// SkComputeGivensRotation: the rotation taking `(a, b)` onto the x axis.
fn givens(a: f32, b: f32) Matrix {
    var c: f32 = undefined;
    var s: f32 = undefined;
    if (b == 0) {
        c = std.math.copysign(@as(f32, 1), a);
        s = 0;
    } else if (a == 0) {
        c = 0;
        s = -std.math.copysign(@as(f32, 1), b);
    } else if (@abs(b) > @abs(a)) {
        const t = a / b;
        const u = std.math.copysign(@sqrt(1 + t * t), b);
        s = -1 / u;
        c = -s * t;
    } else {
        const t = b / a;
        const u = std.math.copysign(@sqrt(1 + t * t), a);
        c = 1 / u;
        s = -c * t;
    }
    // SkMatrix::setSinCos.
    return .{ .sx = c, .kx = -s, .ky = s, .sy = c };
}

/// A glyph's mask: `width` x `height` alphas, its top-left at (left, top)
/// from the glyph's whole-pixel origin.
pub const Glyph = struct {
    left: i32,
    top: i32,
    width: usize,
    height: usize,
    alpha: []u8,
};

/// What a glyph's mask goes through after it is filled.
pub const Finish = union(enum) {
    /// The gamma correction for the text's luminance (fPreBlend).
    gamma: *const [256]u8,
    /// A blur, for a shadow (the mask filter, which takes no correction).
    blur: blur.Plan,
    none,
};

/// `stroke` (null to fill) for a face Skia makes bold itself, at `size` px
/// (SkScalerContext::MakeRecAndEffects).
pub fn boldFrame(stroke: ?skstroke.Style, size: f32) skstroke.Style {
    // kStdFakeBoldInterpKeys and Values.
    const share: f32 = if (size <= 9) 1.0 / 24.0 else if (size >= 36) 1.0 / 32.0 else 1.0 / 24.0 + (size - 9) / (36.0 - 9.0) * (1.0 / 32.0 - 1.0 / 24.0);
    const extra = size * share;
    if (stroke) |s| {
        var style = s;
        style.width += extra;
        return style;
    }
    return .{ .width = extra, .and_fill = true };
}

/// The bounds of a thickened glyph. Null when it covers nothing.
pub fn boundsOf(allocator: Allocator, strike: *const Strike, face: *const hint.Face, id: u16, frame: skstroke.Style) !?skgeom.Rect {
    var outline: skgeom.Builder = .{};
    defer outline.deinit(allocator);
    if (!try hint.glyphPath(allocator, face, strike.size, strike.hinted, id, &outline)) return null;
    if (outline.points.items.len == 0) return null;
    if (!strike.remaining.isIdentity()) outline.transform(strike.remaining);
    var stroked: skgeom.Builder = .{};
    defer stroked.deinit(allocator);
    try skstroke.strokePath(allocator, outline.path(), frame, &stroked);
    const r = skgeom.Rect.bounds(stroked.path().points);
    return if (r.isEmpty()) null else r;
}

/// Glyph `id`'s mask under `strike`, its outline moved by `sub`, stroked
/// with `frame` (strokeText) or filled, then finished. Null for a glyph
/// that covers nothing.
pub fn make(allocator: Allocator, strike: *const Strike, face: *const hint.Face, id: u16, sub: Point, frame: ?skstroke.Style, finish: Finish) !?Glyph {
    var outline: skgeom.Builder = .{};
    defer outline.deinit(allocator);
    if (!try hint.glyphPath(allocator, face, strike.size, strike.hinted, id, &outline)) return null;
    if (outline.points.items.len == 0) return null;
    if (!strike.remaining.isIdentity()) outline.transform(strike.remaining);
    // SkScalerContext::internalGetPath: the sub-pixel offset first.
    if (sub.x != 0 or sub.y != 0) outline.transform(.{ .tx = sub.x, .ty = sub.y });

    // Then the frame, stroked in the text's own space (the device path
    // through the inverse of the canvas's 2x2) and mapped back.
    var stroked: skgeom.Builder = .{};
    defer stroked.deinit(allocator);
    var path = outline.path();
    if (frame) |f| {
        const inverse = invert2x2(strike.post) orelse return null;
        if (!inverse.isIdentity()) outline.transform(inverse);
        try skstroke.strokePath(allocator, outline.path(), f, &stroked);
        if (!strike.post.isIdentity()) stroked.transform(strike.post);
        path = stroked.path();
        if (path.points.len == 0) return null;
    }

    // GenerateMetricsFromPath: the path's bounds, rounded out.
    const r = skgeom.Rect.bounds(path.points);
    if (r.isEmpty()) return null;
    const left = saturate16(@floor(r.left));
    const top = saturate16(@floor(r.top));
    const right = saturate16(@ceil(r.right));
    const bottom = saturate16(@ceil(r.bottom));
    if (right <= left or bottom <= top) return null;
    const w: usize = @intCast(right - left);
    const h: usize = @intCast(bottom - top);

    // A blur spreads the mask by its reach on every side.
    const border: usize = switch (finish) {
        .blur => |p| p.border(),
        else => 0,
    };
    const mw = w + 2 * border;
    const mh = h + 2 * border;
    const alpha = try allocator.alloc(u8, mw * mh);
    errdefer allocator.free(alpha);
    @memset(alpha, 0);

    // GenerateImageFromPath: the path moved to the mask's origin, filled
    // anti-aliased (winding) within it.
    const shifted = try allocator.alloc(Point, path.points.len);
    defer allocator.free(shifted);
    const dx: f32 = @floatFromInt(-left);
    const dy: f32 = @floatFromInt(-top);
    for (path.points, shifted) |p, *q| q.* = .{ .x = p.x + dx, .y = p.y + dy };
    const moved: skgeom.Path = .{ .verbs = path.verbs, .points = shifted, .weights = path.weights };
    var sink: MaskSink = .{ .mask = alpha, .width = mw, .x0 = -@as(i32, @intCast(border)), .y0 = -@as(i32, @intCast(border)) };
    try aaa.fillPath(allocator, moved, .{
        .fill = .winding,
        .convex = skgeom.isConvex(moved),
        .clip = .{ .left = 0, .top = 0, .right = @intCast(w), .bottom = @intCast(h) },
    }, aaa.coverage(&sink));

    switch (finish) {
        .gamma => |lut| for (alpha) |*a| {
            a.* = lut[a.*];
        },
        .blur => |p| try p.blur(allocator, alpha, mw, mh),
        .none => {},
    }
    const b: i32 = @intCast(border);
    return .{ .left = left - b, .top = top - b, .width = mw, .height = mh, .alpha = alpha };
}

/// SkMatrix::invert, for a matrix without translation: the reciprocals
/// of a scale, or the adjugate over a double determinant.
fn invert2x2(m: Matrix) ?Matrix {
    if (m.kx == 0 and m.ky == 0) {
        const inv_x = 1 / m.sx;
        const inv_y = 1 / m.sy;
        if (!std.math.isFinite(inv_x) or !std.math.isFinite(inv_y)) return null;
        return .{ .sx = inv_x, .sy = inv_y };
    }
    const det = @as(f64, m.sx) * m.sy - @as(f64, m.kx) * m.ky;
    const tolerance = skgeom.nearly_zero * skgeom.nearly_zero * skgeom.nearly_zero;
    if (@abs(@as(f32, @floatCast(det))) <= tolerance) return null;
    const inv = 1.0 / det;
    const r: Matrix = .{
        .sx = @floatCast(@as(f64, m.sy) * inv),
        .kx = @floatCast(@as(f64, -m.kx) * inv),
        .ky = @floatCast(@as(f64, -m.ky) * inv),
        .sy = @floatCast(@as(f64, m.sx) * inv),
    };
    for ([_]f32{ r.sx, r.kx, r.ky, r.sy }) |v| {
        if (!std.math.isFinite(v)) return null;
    }
    return r;
}

fn saturate16(v: f32) i32 {
    if (std.math.isNan(v)) return 0;
    return @intFromFloat(std.math.clamp(v, -32768, 32767));
}

/// Coverage into a glyph's mask, whose first pixel is (x0, y0) of the
/// fill's space (an A8 source-over blit into the cleared mask).
const MaskSink = struct {
    mask: []u8,
    width: usize,
    x0: i32,
    y0: i32,

    pub fn blitRun(self: *MaskSink, x: i32, y: i32, w: i32, alpha: u8) void {
        const start = @as(usize, @intCast(y - self.y0)) * self.width + @as(usize, @intCast(x - self.x0));
        for (self.mask[start..][0..@intCast(w)]) |*m| blend(m, alpha);
    }

    pub fn blitRow(self: *MaskSink, x: i32, y: i32, alphas: []const u8) void {
        const start = @as(usize, @intCast(y - self.y0)) * self.width + @as(usize, @intCast(x - self.x0));
        for (self.mask[start..][0..alphas.len], alphas) |*m, a| blend(m, a);
    }

    /// Source-over, as Skia's A8 blitter blends into a mask.
    fn blend(m: *u8, alpha: u8) void {
        m.* +|= paint.mulDiv255Round(alpha, 255 - m.*);
    }
};

// Text gamma ------------------------------------------------------------------

/// Chrome's text gamma on Linux (SK_GAMMA_EXPONENT, SK_GAMMA_CONTRAST), as
/// the scaler's record keeps them: the exponent in 1/64ths, the contrast in
/// 1/255ths.
const gamma: f32 = @as(f32, @floatFromInt(@as(u8, @intFromFloat(1.2 * 64.0)))) / 64.0;
const contrast: f32 = @as(f32, @floatFromInt(@as(u8, @intFromFloat(0.2 * 255.0 + 0.5)))) / 255.0;

/// The luminance class (of eight) Skia corrects text in a color for:
/// the color reduced to three bits a channel, its luminance, then that
/// reduced again (SkScalerContextRec::setLuminanceColor, PreprocessRec,
/// SkTMaskGamma<3, 3, 3>::preBlend).
pub fn luminanceClass(r: u8, g: u8, b: u8) u3 {
    const rc: u32 = scale255(r >> 5);
    const gc: u32 = scale255(g >> 5);
    const bc: u32 = scale255(b >> 5);
    const lum = (rc * 54 + gc * 183 + bc * 19) >> 8;
    return @intCast(lum >> 5);
}

/// The class for a paint that isn't one color (SkPaintPriv::
/// ComputeLuminanceColor's mid gray).
pub const gray_class: u3 = luminanceClass(0x80, 0x80, 0x80);

/// sk_t_scale255<3>.
fn scale255(base: u8) u8 {
    const b: u8 = base << 5;
    return b | (b >> 3) | (b >> 6);
}

/// The correcting table for luminance class `class`
/// (SkTMaskGamma_build_correcting_lut).
pub fn gammaTable(class: u3) [256]u8 {
    var table: [256]u8 = undefined;
    const src: f32 = @as(f32, @floatFromInt(scale255(class))) / 255.0;
    const lin_src = powf(src, gamma);
    const dst: f32 = 1.0 - src;
    const lin_dst = powf(dst, gamma);
    const adjusted = contrast * lin_dst;
    var ii: f32 = 0;
    if (@abs(src - dst) < 1.0 / 256.0) {
        for (&table) |*t| {
            const srca = applyContrast(ii / 255.0, adjusted);
            t.* = toByte(255.0 * srca);
            ii += 1;
        }
        return table;
    }
    const inv_gamma = 1 / gamma;
    for (&table) |*t| {
        const srca = applyContrast(ii / 255.0, adjusted);
        const dsta = 1.0 - srca;
        const lin_out = lin_src * srca + dsta * lin_dst;
        const out = powf(lin_out, inv_gamma);
        const result = (out - dst) / (src - dst);
        t.* = toByte(255.0 * result);
        ii += 1;
    }
    return table;
}

fn applyContrast(srca: f32, c: f32) f32 {
    return srca + ((1.0 - srca) * c * srca);
}

/// sk_float_round2int, kept to a byte.
fn toByte(v: f32) u8 {
    const r = @floor(v + 0.5);
    return @intFromFloat(std.math.clamp(r, 0, 255));
}

const testing = std.testing;

test "glyph_mask: luminance classes" {
    try testing.expectEqual(@as(u3, 0), luminanceClass(0, 0, 0));
    try testing.expectEqual(@as(u3, 7), luminanceClass(255, 255, 255));
    try testing.expectEqual(@as(u3, 4), gray_class);
}

test "glyph_mask: gamma tables keep the ends" {
    for (0..8) |c| {
        const t = gammaTable(@intCast(c));
        try testing.expectEqual(@as(u8, 0), t[0]);
        try testing.expectEqual(@as(u8, 255), t[255]);
    }
    // With Linux's gamma (1.2) and contrast (0.2), half coverage comes out
    // lighter for black text and heavier for white.
    try testing.expect(gammaTable(0)[128] < 128);
    try testing.expect(gammaTable(7)[128] > 128);
}

test "glyph_mask: positions round to a quarter pixel along the baseline" {
    const strike = Strike.init(.{}, 20, 0).?;
    const p = strike.place(.{}, .{ .x = 10.75, .y = 20.5 }).?;
    try testing.expectEqual(@as(i32, 10), p.x);
    try testing.expectEqual(@as(i32, 21), p.y);
    try testing.expectEqual(@as(f32, 0.75), p.sub.x);
    try testing.expectEqual(@as(f32, 0), p.sub.y);
}
