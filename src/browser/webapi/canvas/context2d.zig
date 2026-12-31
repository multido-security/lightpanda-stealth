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

//! State and behaviour shared by the on-screen and offscreen 2D contexts:
//! the drawing state and its stack, the current path, and every drawing
//! operation, rendered into the context's bitmap (Surface.zig) with the
//! rasterizer in raster.zig. `Methods(Ctx)` wraps all of it for the bridge.

const std = @import("std");
const lp = @import("lightpanda");

const js = @import("../../js/js.zig");
const geom = @import("geom.zig");
const text = @import("text.zig");
const blur = @import("blur.zig");
const bitmap_glyph = @import("bitmap_glyph.zig");
const paint = @import("paint.zig");
const raster = @import("raster.zig");
const rectscan = @import("rectscan.zig");
const stroker = @import("stroker.zig");
const style_color = @import("style_color.zig");
const image_codec = @import("image_codec.zig");

const aaa = @import("aaa.zig");
const skdash = @import("skdash.zig");
const skgeom = @import("skgeom.zig");
const filters = @import("filter.zig");
const gradient = @import("gradient.zig");
const hairline = @import("hairline.zig");
const glyph_mask = @import("glyph_mask.zig");
const skstroke = @import("skstroke.zig");

const Path = @import("Path.zig");
const Path2D = @import("Path2D.zig");
const BlinkPath = @import("blink_path.zig");
const Surface = @import("Surface.zig");
const SvgImage = @import("SvgImage.zig");
const ImageData = @import("../ImageData.zig");
const DOMMatrix = @import("../DOMMatrix.zig");
const DOMMatrixReadOnly = @import("../DOMMatrixReadOnly.zig");
const TextMetrics = @import("TextMetrics.zig");
const ImageBitmap = @import("ImageBitmap.zig");
const CanvasGradient = @import("CanvasGradient.zig");
const CanvasPattern = @import("CanvasPattern.zig");
const OffscreenCanvas = @import("OffscreenCanvas.zig");
const Canvas = @import("../element/html/Canvas.zig");
const Image = @import("../element/html/Image.zig");
const Video = @import("../element/html/Video.zig");

const Allocator = std.mem.Allocator;
const Execution = js.Execution;
const Point = geom.Point;
const Transform = geom.Transform;
const Polygons = Path.Polygons;
const Color = style_color.Color;

const default_font = "10px sans-serif";

// Chart libraries flip font and dash per label per animation frame, so these
// are stored inline: a page-arena copy per change never comes back. Only a
// value that doesn't fit falls back to the arena. 256 covers the long
// framework font stacks (Bootstrap's is ~200 bytes); 8 covers any real dash
// pattern after the odd-count doubling.
const font_capacity = 256;
const dash_capacity = 8;

/// How far a flattened curve may stray from the true one, in device pixels.
const tolerance = 0.02;

pub const Style = union(enum) {
    color: Color,
    gradient: *CanvasGradient,
    pattern: *CanvasPattern,
};

/// Pointer fields first: the bridge probes them for an exact match before
/// falling back to string coercion.
pub const StyleInput = union(enum) {
    gradient: *CanvasGradient,
    pattern: *CanvasPattern,
    color: []const u8,
};

/// -Dapi_trace: which gradient a style gets, so that a drawing can be
/// replayed (the call trace shows the gradient only as "obj").
fn traceStyle(comptime which: []const u8, value: StyleInput) void {
    const g = switch (value) {
        .gradient => |g| g,
        else => return,
    };
    switch (g._kind) {
        .linear => |l| std.debug.print("API-CANVAS-STYLE " ++ which ++ " linear {d} {d} {d} {d}", .{ l.x0, l.y0, l.x1, l.y1 }),
        .radial => |r| std.debug.print("API-CANVAS-STYLE " ++ which ++ " radial {d} {d} {d} {d} {d} {d}", .{ r.x0, r.y0, r.r0, r.x1, r.y1, r.r1 }),
        .conic => |c| std.debug.print("API-CANVAS-STYLE " ++ which ++ " conic {d} {d} {d}", .{ c.angle, c.x, c.y }),
    }
    for (g._stops.items) |stop| {
        std.debug.print(" | {d} {d},{d},{d},{d}", .{ stop.offset, stop.color[0], stop.color[1], stop.color[2], stop.color[3] });
    }
    std.debug.print("\n", .{});
}

pub const StyleOutput = union(enum) {
    color: []const u8,
    gradient: *CanvasGradient,
    pattern: *CanvasPattern,
};

pub const TextAlign = enum { start, end, left, right, center };
pub const TextBaseline = enum { top, hanging, middle, alphabetic, ideographic, bottom };
pub const Direction = enum { ltr, rtl, inherit };
pub const FontKerning = enum { auto, normal, none };
const FontVariantCaps = text.Caps;
pub const TextRendering = enum { auto, optimizeSpeed, optimizeLegibility, geometricPrecision };
pub const SmoothingQuality = enum { low, medium, high };

/// A short string kept inline (filter, lang, letterSpacing, wordSpacing).
fn Inline(comptime capacity: usize) type {
    return struct {
        const Self = @This();
        buf: [capacity]u8 = undefined,
        len: u8 = 0,

        fn init(comptime value: []const u8) Self {
            var self: Self = .{};
            @memcpy(self.buf[0..value.len], value);
            self.len = value.len;
            return self;
        }

        fn get(self: *const Self) []const u8 {
            return self.buf[0..self.len];
        }

        /// False when the value doesn't fit.
        fn set(self: *Self, value: []const u8) bool {
            if (value.len > capacity) return false;
            @memcpy(self.buf[0..value.len], value);
            self.len = @intCast(value.len);
            return true;
        }
    };
}

/// An antialiased clip: one coverage byte per pixel. Shared between the
/// saved states that have it, and freed with the last.
const Clip = struct {
    refs: u32,
    mask: []u8,
    /// How Skia's rasterizer sees the clip: the bounds of its coverage,
    /// and whether it is anti-aliased (not one whole-pixel rectangle).
    bounds: aaa.IRect = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 },
    soft: bool = true,

    fn measure(self: *Clip, width: u32, height: u32) void {
        var b: aaa.IRect = .{ .left = std.math.maxInt(i32), .top = std.math.maxInt(i32), .right = 0, .bottom = 0 };
        for (0..height) |y| {
            const row = self.mask[y * width ..][0..width];
            for (row, 0..) |m, x| {
                if (m == 0) continue;
                const xi: i32 = @intCast(x);
                const yi: i32 = @intCast(y);
                b.left = @min(b.left, xi);
                b.top = @min(b.top, yi);
                b.right = @max(b.right, xi + 1);
                b.bottom = @max(b.bottom, yi + 1);
            }
        }
        if (b.left > b.right) b = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
        self.bounds = b;
        self.soft = false;
        var y = b.top;
        while (y < b.bottom) : (y += 1) {
            const row = self.mask[@as(usize, @intCast(y)) * width ..][@intCast(b.left)..@intCast(b.right)];
            for (row) |m| {
                if (m != 255) {
                    self.soft = true;
                    return;
                }
            }
        }
    }
};

/// SkScalarFloorToInt and SkScalarCeilToInt (saturating).
fn floorToInt(v: f32) i32 {
    return saturate(@floor(v));
}

fn ceilToInt(v: f32) i32 {
    return saturate(@ceil(v));
}

fn saturate(v: f32) i32 {
    if (std.math.isNan(v)) return 0;
    if (v >= 2147483520.0) return std.math.maxInt(i32);
    if (v <= -2147483648.0) return std.math.minInt(i32);
    return @intFromFloat(v);
}

fn affine(t: Transform) BlinkPath.Affine {
    return .{ .a = t.a, .b = t.b, .c = t.c, .d = t.d, .e = t.e, .f = t.f };
}

/// What a draw covers.
const Shape = union(enum) {
    /// Device-space polygons, for LP's own rasterizer.
    polys: Polys,
    /// A path as Chrome builds it, under the canvas matrix it is drawn
    /// with, filled the way Skia's analytic rasterizer fills it.
    sk: Sk,
    /// A stroke Skia draws as a hairline: the path as Chrome built it,
    /// under the canvas matrix, each segment one pixel wide.
    hair: Hair,
    /// A rectangle that stays one on the canvas.
    rect: Box,

    const Polys = struct {
        polys: *const Polygons,
        rule: FillRule,
        snap: bool,
    };

    const Sk = struct {
        path: *const BlinkPath,
        ctm: skgeom.Matrix,
        rule: FillRule,
    };

    const Hair = struct {
        path: *const BlinkPath,
        ctm: skgeom.Matrix,
        cap: hairline.Cap,

        /// The path in device space, or null for nothing to draw.
        fn device(self: Hair, scratch: Allocator, ctm: skgeom.Matrix, out: *skgeom.Builder) !?skgeom.Path {
            if (!try self.path.strokeDevicePath(scratch, ctm, out)) return null;
            if (out.points.items.len == 0) return null;
            return out.path();
        }
    };

    const Box = struct {
        /// In device space, sorted.
        rect: skgeom.Rect,
        /// The width of its frame in device space, or null for a fill.
        frame: ?skgeom.Point,
        /// The same draw as a path, which a blurred one takes.
        path: Sk,
    };

    fn of(polys: *const Polygons, rule: FillRule, snap: bool) Shape {
        return .{ .polys = .{ .polys = polys, .rule = rule, .snap = snap } };
    }

    /// Device-space bounds, or null for nothing.
    fn bounds(self: Shape, scratch: Allocator) !?Polygons.Bounds {
        switch (self) {
            .polys => |p| return p.polys.bounds(),
            .sk => |s| {
                var dev: skgeom.Builder = .{};
                _ = (try s.path.devicePath(scratch, s.ctm, &dev)) orelse return null;
                const pts = dev.points.items;
                if (pts.len == 0) return null;
                var b: Polygons.Bounds = .{ .x0 = pts[0].x, .y0 = pts[0].y, .x1 = pts[0].x, .y1 = pts[0].y };
                for (pts[1..]) |pt| {
                    b.x0 = @min(b.x0, pt.x);
                    b.y0 = @min(b.y0, pt.y);
                    b.x1 = @max(b.x1, pt.x);
                    b.y1 = @max(b.y1, pt.y);
                }
                return b;
            },
            .rect => |b| {
                const o: skgeom.Point = b.frame orelse .{ .x = 0, .y = 0 };
                return .{ .x0 = b.rect.left - o.x, .y0 = b.rect.top - o.y, .x1 = b.rect.right + o.x, .y1 = b.rect.bottom + o.y };
            },
            .hair => |h| {
                var dev: skgeom.Builder = .{};
                const path = (try h.device(scratch, h.ctm, &dev)) orelse return null;
                const r = skgeom.Rect.bounds(path.points);
                // A hairline reaches a pixel past its points (two with a
                // cap).
                const out: f64 = if (h.cap == .butt) 1 else 2;
                return .{ .x0 = r.left - out, .y0 = r.top - out, .x1 = r.right + out, .y1 = r.bottom + out };
            },
        }
    }
};

pub const State = struct {
    /// The current transform as scripts see it (Blink's AffineTransform).
    transform: Transform = .{},
    /// The same transform as Chrome draws with: the SkCanvas matrix, in
    /// floats, built by the same steps.
    sk_ctm: skgeom.Matrix = .{},
    fill_style: Style = .{ .color = .black },
    stroke_style: Style = .{ .color = .black },
    global_alpha: f64 = 1,
    op: paint.Op = .@"source-over",
    image_smoothing: bool = true,
    smoothing_quality: SmoothingQuality = .low,

    line_width: f64 = 1,
    line_cap: stroker.Cap = .butt,
    line_join: stroker.Join = .miter,
    miter_limit: f64 = 10,
    dash_offset: f64 = 0,
    dash_buf: [dash_capacity]f64 = undefined,
    dash_len: u8 = 0,
    dash_overflow: ?[]const f64 = null,

    shadow_blur: f64 = 0,
    shadow_color: Color = .transparent,
    shadow_offset_x: f64 = 0,
    shadow_offset_y: f64 = 0,
    filter: Inline(255) = .init("none"),

    font: text.Font = .{},
    font_buf: [font_capacity]u8 = default_font.* ++ @as([font_capacity - default_font.len]u8, @splat(0)),
    font_len: u16 = default_font.len,
    font_overflow: ?[]const u8 = null,
    text_align: TextAlign = .start,
    text_baseline: TextBaseline = .alphabetic,
    direction: Direction = .inherit,
    font_kerning: FontKerning = .auto,
    font_stretch: text.Stretch = .normal,
    font_variant_caps: FontVariantCaps = .normal,
    text_rendering: TextRendering = .auto,
    letter_spacing: Inline(32) = .init("0px"),
    letter_gap: text.Spacing = .{},
    word_spacing: Inline(32) = .init("0px"),
    word_gap: text.Spacing = .{},
    lang: Inline(32) = .init("inherit"),
    lang_overflow: ?[]const u8 = null,

    clip: ?*Clip = null,

    pub fn fontString(self: *const State) []const u8 {
        return self.font_overflow orelse self.font_buf[0..self.font_len];
    }

    /// The line dash, or null for a solid line.
    fn dashes(self: *const State) ?[]const f64 {
        const segments = self.lineDash();
        var total: f64 = 0;
        for (segments) |d| total += d;
        return if (total > 0) segments else null;
    }

    /// Skia's settings for a stroke drawn under `ctm` (null: text's own).
    fn strokeStyle(self: *const State, ctm: ?skgeom.Matrix) skstroke.Style {
        return .{
            .width = @floatCast(self.line_width),
            .miter_limit = @floatCast(self.miter_limit),
            .cap = switch (self.line_cap) {
                .butt => .butt,
                .round => .round,
                .square => .square,
            },
            .join = switch (self.line_join) {
                .miter => .miter,
                .round => .round,
                .bevel => .bevel,
            },
            .res_scale = if (ctm) |m| m.strokeScale() else 1,
        };
    }

    pub fn lineDash(self: *const State) []const f64 {
        return self.dash_overflow orelse self.dash_buf[0..self.dash_len];
    }
};

pub const Attributes = struct {
    alpha: bool = true,
    colorSpace: []const u8 = "srgb",
    colorType: []const u8 = "unorm8",
    desynchronized: bool = false,
    willReadFrequently: bool = false,
};

/// -Dapi_trace: the options a page asked a 2D context for, as read (the
/// trace shows the dictionary only as "obj").
pub fn traceAttributes(where: []const u8, a: Attributes) void {
    if (comptime !lp.build_config.api_trace) return;
    std.debug.print("API-ATTRS {s} alpha={} colorSpace={s} desynchronized={} willReadFrequently={}\n", .{ where, a.alpha, a.colorSpace, a.desynchronized, a.willReadFrequently });
}

const ToneMapping = struct { mode: []const u8 = "standard" };
const ContextAttributes = struct {
    alpha: bool,
    colorSpace: []const u8,
    colorType: []const u8 = "unorm8",
    desynchronized: bool,
    toneMapping: ToneMapping = .{},
    willReadFrequently: bool,
};

/// Builds paths for the context (in device space, through the current
/// transform) and for Path2D (in its own space).
pub const PathBuilder = struct {
    path: *Path,
    allocator: Allocator,
    transform: Transform,

    fn finite(values: anytype) bool {
        inline for (values) |v| {
            if (!std.math.isFinite(v)) return false;
        }
        return true;
    }

    fn map(self: *const PathBuilder, x: f64, y: f64) Point {
        return self.transform.apply(.{ .x = x, .y = y });
    }

    /// The Blink-built copy of the path, or null when the transform is
    /// singular (Blink then maps points itself; not modeled).
    fn sk(self: *const PathBuilder) ?*BlinkPath {
        if (self.transform.invert() == null) {
            self.path.sk.markInexact();
            return null;
        }
        return &self.path.sk;
    }

    pub fn closePath(self: PathBuilder) !void {
        try self.path.close(self.allocator);
        if (self.sk()) |p| try p.closePath(self.allocator);
    }

    pub fn moveTo(self: PathBuilder, x: f64, y: f64) !void {
        if (!finite(.{ x, y })) return;
        try self.path.moveTo(self.allocator, self.map(x, y));
        if (self.sk()) |p| try p.moveTo(self.allocator, x, y);
    }

    pub fn lineTo(self: PathBuilder, x: f64, y: f64) !void {
        if (!finite(.{ x, y })) return;
        try self.path.lineTo(self.allocator, self.map(x, y));
        if (self.sk()) |p| try p.lineTo(self.allocator, x, y);
    }

    pub fn quadraticCurveTo(self: PathBuilder, cpx: f64, cpy: f64, x: f64, y: f64) !void {
        if (!finite(.{ cpx, cpy, x, y })) return;
        try self.path.quadTo(self.allocator, self.map(cpx, cpy), self.map(x, y));
        if (self.sk()) |p| try p.quadTo(self.allocator, cpx, cpy, x, y);
    }

    pub fn bezierCurveTo(self: PathBuilder, cp1x: f64, cp1y: f64, cp2x: f64, cp2y: f64, x: f64, y: f64) !void {
        if (!finite(.{ cp1x, cp1y, cp2x, cp2y, x, y })) return;
        try self.path.cubicTo(self.allocator, self.map(cp1x, cp1y), self.map(cp2x, cp2y), self.map(x, y));
        if (self.sk()) |p| try p.cubicTo(self.allocator, cp1x, cp1y, cp2x, cp2y, x, y);
    }

    pub fn arc(self: PathBuilder, x: f64, y: f64, r: f64, start: f64, end: f64, ccw: bool) !void {
        if (!finite(.{ x, y, r, start, end })) return;
        if (r < 0) return error.IndexSizeError;
        const sweep = Path.arcSweep(start, end, ccw);
        try self.path.ellipseArc(self.allocator, self.transform, x, y, r, r, 0, sweep.start, sweep.end);
        if (self.sk()) |p| try p.arc(self.allocator, x, y, r, start, end, ccw);
    }

    pub fn ellipse(self: PathBuilder, x: f64, y: f64, rx: f64, ry: f64, rotation: f64, start: f64, end: f64, ccw: bool) !void {
        if (!finite(.{ x, y, rx, ry, rotation, start, end })) return;
        if (rx < 0 or ry < 0) return error.IndexSizeError;
        const sweep = Path.arcSweep(start, end, ccw);
        try self.path.ellipseArc(self.allocator, self.transform, x, y, rx, ry, rotation, sweep.start, sweep.end);
        if (self.sk()) |p| try p.ellipse(self.allocator, x, y, rx, ry, rotation, start, end, ccw);
    }

    pub fn arcTo(self: PathBuilder, x1: f64, y1: f64, x2: f64, y2: f64, r: f64) !void {
        if (!finite(.{ x1, y1, x2, y2, r })) return;
        if (r < 0) return error.IndexSizeError;
        if (self.sk()) |p| try p.arcTo(self.allocator, x1, y1, x2, y2, r);
        const p1: Point = .{ .x = x1, .y = y1 };
        const p2: Point = .{ .x = x2, .y = y2 };
        if (!self.path.has_subpath) {
            return self.path.moveTo(self.allocator, self.transform.apply(p1));
        }
        const inverse = self.transform.invert() orelse return;
        const p0 = inverse.apply(self.path.last);
        if (p0.eql(p1) or p1.eql(p2) or r == 0) {
            return self.path.lineTo(self.allocator, self.transform.apply(p1));
        }
        try self.path.arcTo(self.allocator, self.transform, p0, p1, p2, r);
    }

    pub fn rect(self: PathBuilder, x: f64, y: f64, w: f64, h: f64) !void {
        if (!finite(.{ x, y, w, h })) return;
        try self.path.rect(self.allocator, self.transform, x, y, w, h);
        if (self.sk()) |p| try p.rect(self.allocator, x, y, w, h);
    }

    pub fn roundRect(self: PathBuilder, x: f64, y: f64, w: f64, h: f64, radii_: ?js.Value) !void {
        if (!finite(.{ x, y, w, h })) return;
        var list: [4]Point = undefined;
        var n: usize = 1;
        list[0] = .{ .x = 0, .y = 0 };
        if (radii_) |radii| {
            if (radii.isArray()) {
                const array = radii.toArray();
                const len = array.len();
                if (len < 1 or len > 4) return error.RangeError;
                n = len;
                for (0..len) |i| {
                    list[i] = (try radius(try array.get(@intCast(i)))) orelse return;
                }
            } else if (!radii.isUndefined()) {
                list[0] = (try radius(radii)) orelse return;
            }
        }
        var corners: [4]Point = switch (n) {
            1 => .{ list[0], list[0], list[0], list[0] },
            2 => .{ list[0], list[1], list[0], list[1] },
            3 => .{ list[0], list[1], list[2], list[1] },
            else => .{ list[0], list[1], list[2], list[3] },
        };
        if (self.sk()) |p| {
            var radii: [4]skgeom.Point = undefined;
            for (&radii, corners) |*o, c| o.* = .{ .x = BlinkPath.toFloat(c.x), .y = BlinkPath.toFloat(c.y) };
            try p.roundRect(self.allocator, x, y, w, h, radii);
        }
        // The path is mirrored for a negative size, so the radii follow.
        if (w < 0) {
            std.mem.swap(Point, &corners[0], &corners[1]);
            std.mem.swap(Point, &corners[2], &corners[3]);
        }
        if (h < 0) {
            std.mem.swap(Point, &corners[0], &corners[3]);
            std.mem.swap(Point, &corners[1], &corners[2]);
        }
        const aw = @abs(w);
        const ah = @abs(h);
        const top = corners[0].x + corners[1].x;
        const right = corners[1].y + corners[2].y;
        const bottom = corners[2].x + corners[3].x;
        const left = corners[3].y + corners[0].y;
        var s: f64 = 1;
        if (top > 0) s = @min(s, aw / top);
        if (right > 0) s = @min(s, ah / right);
        if (bottom > 0) s = @min(s, aw / bottom);
        if (left > 0) s = @min(s, ah / left);
        if (s < 1) {
            for (&corners) |*c| c.* = c.scale(s);
        }
        try self.path.roundRect(self.allocator, self.transform, x, y, w, h, corners);
    }

    fn radius(value: js.Value) !?Point {
        if (value.isObject()) {
            const p = try value.toZig(struct { x: f64 = 0, y: f64 = 0 });
            if (!finite(.{ p.x, p.y })) return null;
            if (p.x < 0 or p.y < 0) return error.RangeError;
            return .{ .x = p.x, .y = p.y };
        }
        const r = try value.toF64();
        if (!std.math.isFinite(r)) return null;
        if (r < 0) return error.RangeError;
        return .{ .x = r, .y = r };
    }
};

/// The CanvasImageSource types. Pointer fields only: the bridge rejects
/// anything else with a TypeError.
pub const ImageSource = union(enum) {
    canvas: *Canvas,
    offscreen_canvas: *OffscreenCanvas,
    image_bitmap: *ImageBitmap,
    image: *Image,
    video: *Video,
};

/// The source's current pixels, premultiplied. Null when it has nothing to
/// draw yet (an image still loading, a video), an error when it's unusable.
pub fn snapshot(source: ImageSource, comptime operation: enum { drawImage, createPattern }, exec: *const Execution) !?Snapshot {
    const arena = exec.local_arena;
    var tainted = false;
    var b: image_codec.Bitmap = switch (source) {
        inline .canvas, .offscreen_canvas => |c| blk: {
            if (c.getWidth() == 0 or c.getHeight() == 0) {
                return exec.js.fail(error.InvalidStateError, "The image argument is " ++
                    (if (@TypeOf(c) == *Canvas) "a canvas element" else "an OffscreenCanvas element") ++ " with a width or height of 0.", .{});
            }
            tainted = c.isTainted();
            break :blk try c.contents(arena);
        },
        .image_bitmap => |i| blk: {
            if (i._closed) return exec.js.fail(error.InvalidStateError, "The image source is detached", .{});
            tainted = i._tainted;
            break :blk i.contents();
        },
        .image => |img| blk: {
            if (img._broken) {
                return exec.js.fail(error.InvalidStateError, if (operation == .drawImage)
                    "The HTMLImageElement provided is in the 'broken' state."
                else
                    "Source image is in the 'broken' state.", .{});
            }
            if (img.getNaturalWidth() == 0 or img.getNaturalHeight() == 0) return null;
            tainted = img.isTainted();
            if (operation == .drawImage) if (img._resource) |r| if (r.kind == .svg) {
                const svg = try arena.create(SvgImage);
                svg.* = (try r.svg(arena)) orelse return null;
                return .{ .bitmap = .{ .width = r.width, .height = r.height, .pixels = &.{} }, .tainted = tainted, .decoded = true, .svg = svg };
            };
            break :blk (try img.contents(exec)) orelse return null;
        },
        .video => return null,
    };
    if (b.width == 0 or b.height == 0) return null;
    b.pixels = try b.as(arena, true);
    b.premultiplied = true;
    b.format = .rgba8;
    return .{ .bitmap = b, .tainted = tainted, .decoded = source == .image };
}

/// Pixels a drawImage or createPattern reads.
pub const Snapshot = struct {
    /// Premultiplied; no pixels for a transparent source.
    bitmap: image_codec.Bitmap,
    tainted: bool,
    /// An image's, opaque when none of its pixels has any transparency.
    decoded: bool,
    /// An SVG image, which is drawn rather than resampled.
    svg: ?*SvgImage = null,

    fn isOpaque(self: *const Snapshot) bool {
        if (self.bitmap.is_opaque) return true;
        if (!self.decoded or self.bitmap.pixels.len == 0) return false;
        var i: usize = 3;
        while (i < self.bitmap.pixels.len) : (i += 4) {
            if (self.bitmap.pixels[i] != 255) return false;
        }
        return true;
    }

    /// Its pixels in a canvas' color space.
    fn pixelsIn(self: *const Snapshot, space: image_codec.ColorSpace, allocator: Allocator) ![]const u8 {
        const b = &self.bitmap;
        if (b.pixels.len == 0 or b.color_space == space) return b.pixels;
        const out = try allocator.dupe(u8, b.pixels);
        var i: usize = 0;
        while (i < out.len) : (i += 4) out[i..][0..4].* = Surface.convertPixel(out[i..][0..4].*, b.color_space, space);
        return out;
    }
};

const not_an_image = "The provided value is not of type '(CSSImageValue or HTMLCanvasElement or HTMLImageElement or HTMLVideoElement or ImageBitmap or OffscreenCanvas or SVGImageElement or VideoFrame)'.";

fn imageSource(value: js.Value, exec: *const Execution) !ImageSource {
    if (value.isObject()) {
        if (value.toZig(ImageSource)) |source| return source else |_| {}
    }
    return exec.js.fail(error.TypeError, not_an_image, .{});
}

pub const FillRule = raster.FillRule;

/// A Web IDL [EnforceRange] long, with Blink's TypeErrors.
fn enforceLong(value: f64, exec: *Execution) !i32 {
    if (std.math.isNan(value)) {
        return exec.js.fail(error.TypeError, "Value is not of type 'long'.", .{});
    }
    if (std.math.isInf(value)) {
        return exec.js.fail(error.TypeError, "Value is infinite and not of type 'long'.", .{});
    }
    const t = @trunc(value);
    if (t < std.math.minInt(i32) or t > std.math.maxInt(i32)) {
        return exec.js.fail(error.TypeError, "Value is outside the 'long' value range.", .{});
    }
    return @intFromFloat(t);
}

fn parseRule(value: ?[]const u8) !FillRule {
    const v = value orelse return .nonzero;
    if (std.mem.eql(u8, v, "nonzero")) return .nonzero;
    if (std.mem.eql(u8, v, "evenodd")) return .evenodd;
    return error.TypeError;
}

pub const Core = struct {
    allocator: Allocator,
    surface: Surface = .{},
    state: State = .{},
    stack: std.ArrayList(State) = .empty,
    /// The current default path, in device space.
    path: Path = .{},
    attributes: Attributes = .{},
    /// Whose system colors a color string takes.
    system_colors: style_color.Scheme = .document,
    /// See paint.Source.
    origin: [2]i32 = .{ 0, 0 },
    /// Pixels from another origin were drawn on it: they can't be read back.
    tainted: bool = false,

    /// The canvas' pixels, for whoever draws or encodes them.
    pub fn bitmap(self: *const Core) image_codec.Bitmap {
        return .{ .width = self.surface.width, .height = self.surface.height, .pixels = self.surface.pixels, .color_space = self.colorSpace(), .is_opaque = self.surface.opaque_, .format = self.surface.format };
    }

    fn colorSpace(self: *const Core) image_codec.ColorSpace {
        return if (self.isP3()) .display_p3 else .srgb;
    }

    pub fn init(allocator: Allocator, width: u32, height: u32, attributes_: Attributes) Core {
        var attributes = attributes_;
        // The string came from a JS call: keep a static copy.
        attributes.colorSpace = if (std.mem.eql(u8, attributes.colorSpace, "display-p3")) "display-p3" else "srgb";
        attributes.colorType = if (std.mem.eql(u8, attributes.colorType, "float16")) "float16" else "unorm8";
        var surface: Surface = .{ .width = width, .height = height };
        surface.opaque_ = !attributes.alpha;
        if (attributes.colorType[0] == 'f') surface.format = .rgba16f;
        return .{ .allocator = allocator, .surface = surface, .attributes = attributes };
    }

    /// The canvas got new dimensions (or had them set again): a cleared
    /// bitmap and a fresh drawing state.
    pub fn resize(self: *Core, width: u32, height: u32) void {
        self.surface.resize(self.allocator, width, height);
        self.resetState();
    }

    fn resetState(self: *Core) void {
        releaseClip(self.allocator, self.state.clip);
        for (self.stack.items) |s| releaseClip(self.allocator, s.clip);
        self.stack.clearRetainingCapacity();
        self.state = .{};
        self.path.reset();
    }

    fn releaseClip(allocator: Allocator, clip_: ?*Clip) void {
        const c = clip_ orelse return;
        c.refs -= 1;
        if (c.refs == 0) {
            allocator.free(c.mask);
            allocator.destroy(c);
        }
    }

    fn builder(self: *Core) PathBuilder {
        return .{ .path = &self.path, .allocator = self.allocator, .transform = self.state.transform };
    }

    fn area(self: *const Core) raster.IntRect {
        const s = &self.surface;
        return .{ .x0 = s.x0, .y0 = s.y0, .x1 = s.x0 + @as(i32, @intCast(s.width)), .y1 = s.y0 + @as(i32, @intCast(s.height)) };
    }

    // State ----------------------------------------------------------------

    pub fn save(self: *Core) !void {
        // Chrome caps the stack well above anything real; so do we.
        if (self.stack.items.len >= 1024 * 16) return;
        try self.stack.append(self.allocator, self.state);
        if (self.state.clip) |c| c.refs += 1;
    }

    pub fn restore(self: *Core) !void {
        const prev = self.stack.pop() orelse return;
        // Blink's PopStateStack: the path back to the canvas, then into
        // the restored transform's space.
        const old = self.state.transform;
        if (old.invert() != null and !old.isIdentity()) {
            try self.path.sk.transform(self.allocator, affine(old));
        }
        if (prev.transform.invert() != null and !prev.transform.isIdentity()) {
            try self.path.sk.transform(self.allocator, affine(prev.transform).inverse());
        }
        releaseClip(self.allocator, self.state.clip);
        self.state = prev;
    }

    // The transform methods, as Blink runs them: float arguments, the
    // transform scripts read back (in doubles), the float SkCanvas matrix
    // the pixels are drawn with, and the path moved so it stays put.

    /// The new transform, or null when it doesn't change.
    fn nextTransform(self: *const Core, t: Transform) ?Transform {
        const old = self.state.transform;
        const next = old.multiply(t);
        if (!next.isFinite() or std.meta.eql(next, old)) return null;
        return next;
    }

    /// GetModifiablePath().Transform(delta) once the transform changed.
    fn followTransform(self: *Core, delta: BlinkPath.Affine) !void {
        if (self.state.transform.invert() == null) return;
        try self.path.sk.transform(self.allocator, delta);
    }

    fn scaleBy(self: *Core, sx: f64, sy: f64) !void {
        if (!std.math.isFinite(sx) or !std.math.isFinite(sy)) return;
        const fsx = BlinkPath.toFloat(sx);
        const fsy = BlinkPath.toFloat(sy);
        self.state.transform = self.nextTransform(.scale(fsx, fsy)) orelse return;
        self.state.sk_ctm = self.state.sk_ctm.preScale(fsx, fsy);
        try self.followTransform(.{ .a = 1.0 / @as(f64, fsx), .d = 1.0 / @as(f64, fsy) });
    }

    fn rotateBy(self: *Core, angle: f64) !void {
        if (!std.math.isFinite(angle)) return;
        self.state.transform = self.nextTransform(.rotate(angle)) orelse return;
        // c->rotate(angle * (180.0 / kPiFloat)): SkMatrix::setRotate, concat.
        const degrees = BlinkPath.toFloat(angle * (180.0 / @as(f64, skgeom.pi)));
        const r = skgeom.Matrix.rotate(degrees);
        if (!r.isIdentity()) self.state.sk_ctm = BlinkPath.CanvasMatrix.preConcat(self.state.sk_ctm, r);
        const back = Transform.rotate(-angle);
        try self.followTransform(.{ .a = back.a, .b = back.b, .c = back.c, .d = back.d });
    }

    fn translateBy(self: *Core, tx: f64, ty: f64) !void {
        if (self.state.transform.invert() == null) return;
        if (!std.math.isFinite(tx) or !std.math.isFinite(ty)) return;
        const ftx = BlinkPath.toFloat(tx);
        const fty = BlinkPath.toFloat(ty);
        self.state.transform = self.nextTransform(.translate(ftx, fty)) orelse return;
        if (ftx != 0 or fty != 0) self.state.sk_ctm = BlinkPath.CanvasMatrix.preTranslate(self.state.sk_ctm, ftx, fty);
        try self.followTransform(.{ .e = -@as(f64, ftx), .f = -@as(f64, fty) });
    }

    pub fn transformBy(self: *Core, a: f64, b: f64, c: f64, d: f64, e: f64, f: f64) !void {
        if (!PathBuilder.finite(.{ a, b, c, d, e, f })) return;
        const m: Transform = .{
            .a = BlinkPath.toFloat(a),
            .b = BlinkPath.toFloat(b),
            .c = BlinkPath.toFloat(c),
            .d = BlinkPath.toFloat(d),
            .e = BlinkPath.toFloat(e),
            .f = BlinkPath.toFloat(f),
        };
        self.state.transform = self.nextTransform(m) orelse return;
        const sk: skgeom.Matrix = .{ .sx = @floatCast(m.a), .ky = @floatCast(m.b), .kx = @floatCast(m.c), .sy = @floatCast(m.d), .tx = @floatCast(m.e), .ty = @floatCast(m.f) };
        self.state.sk_ctm = BlinkPath.CanvasMatrix.preConcat(self.state.sk_ctm, sk);
        try self.followTransform(affine(m).inverse());
    }

    fn resetTransform(self: *Core) !void {
        const ctm = self.state.transform;
        const invertible = ctm.invert() != null;
        if (std.meta.eql(ctm, Transform{}) and invertible) return;
        self.state.transform = .{};
        self.state.sk_ctm = .{};
        if (invertible) {
            try self.path.sk.transform(self.allocator, affine(ctm));
        } else {
            // The path was built through a singular transform: not modeled.
            self.path.sk.markInexact();
        }
    }

    fn setTransform(self: *Core, a: f64, b: f64, c: f64, d: f64, e: f64, f: f64) !void {
        if (!PathBuilder.finite(.{ a, b, c, d, e, f })) return;
        try self.resetTransform();
        try self.transformBy(a, b, c, d, e, f);
    }

    pub fn setFont(self: *Core, value: []const u8, exec: *const Execution) !void {
        const viewport: [2]f64 = blk: {
            const v = exec.page.getViewport();
            break :blk .{ @floatFromInt(v.width), @floatFromInt(v.height) };
        };
        var w: std.Io.Writer.Allocating = .init(exec.local_arena);
        const parsed = text.parseFont(value, 10, viewport, &w.writer) orelse return;
        const serialized = w.written();
        const state = &self.state;
        if (serialized.len <= font_capacity) {
            @memcpy(state.font_buf[0..serialized.len], serialized);
            state.font_len = @intCast(serialized.len);
            state.font_overflow = null;
        } else {
            state.font_overflow = try exec.page_arena.dupe(u8, serialized);
        }
        state.font = parsed;
        state.font_stretch = parsed.stretch;
        state.font_variant_caps = if (parsed.small_caps) .@"small-caps" else .normal;
    }

    /// Negative or non-finite segments leave the list unchanged; an odd count
    /// is repeated, per the spec.
    pub fn setLineDash(self: *Core, segments: []const f64, exec: *const Execution) !void {
        const state = &self.state;
        for (segments) |s| {
            if (!(s >= 0) or std.math.isInf(s)) return;
        }
        const repeat: usize = if (segments.len % 2 == 0) 1 else 2;
        const len = segments.len * repeat;
        if (len <= dash_capacity) {
            for (0..repeat) |i| @memcpy(state.dash_buf[i * segments.len ..][0..segments.len], segments);
            state.dash_len = @intCast(len);
            state.dash_overflow = null;
            return;
        }
        const dash = try exec.page_arena.alloc(f64, len);
        for (0..repeat) |i| @memcpy(dash[i * segments.len ..][0..segments.len], segments);
        state.dash_overflow = dash;
    }

    fn setStyle(self: *Core, comptime field: enum { fill, stroke }, value: StyleInput) void {
        const style: *Style = if (field == .fill) &self.state.fill_style else &self.state.stroke_style;
        switch (value) {
            .gradient => |g| style.* = .{ .gradient = g },
            .pattern => |p| {
                style.* = .{ .pattern = p };
                // As Blink: with the style, drawn with or not.
                if (p._tainted) self.tainted = true;
            },
            .color => |c| {
                // An unparseable color keeps the current style, per the spec.
                const parsed = style_color.parseIn(c, .black, self.system_colors) orelse return;
                style.* = .{ .color = parsed };
            },
        }
    }

    fn getStyle(self: *const Core, comptime field: enum { fill, stroke }, exec: *const Execution) !StyleOutput {
        const style = if (field == .fill) &self.state.fill_style else &self.state.stroke_style;
        switch (style.*) {
            .gradient => |g| return .{ .gradient = g },
            .pattern => |p| return .{ .pattern = p },
            .color => |*c| {
                var w = std.Io.Writer.Allocating.init(exec.local_arena);
                try c.format(&w.writer);
                return .{ .color = w.written() };
            },
        }
    }

    // Painting -------------------------------------------------------------

    /// Whether the bitmap holds Display P3 rather than sRGB.
    fn isP3(self: *const Core) bool {
        return std.mem.eql(u8, self.attributes.colorSpace, "display-p3");
    }

    /// A color's channels in the canvas' color space.
    fn channels(self: *const Core, c: *const Color) [3]f32 {
        return image_codec.ColorSpace.srgb.convert(self.colorSpace(), c.extended());
    }

    /// The paint for `style`, or null when it paints nothing (a gradient
    /// with no stops, a degenerate one, a singular transform).
    fn source(self: *const Core, scratch: Allocator, style: *const Style) !?paint.Source {
        const state = &self.state;
        const alpha: f32 = @floatCast(state.global_alpha);
        switch (style.*) {
            .color => |*c| return .{ .solid = .of(self.channels(c), c.a * alpha) },
            .gradient => |g| {
                const shader = try scratch.create(gradient.Shader);
                const ctm = if (g._local.isIdentity()) state.sk_ctm else state.sk_ctm.concat(g._local);
                shader.* = (try gradient.Shader.init(scratch, g._kind, g.stops(), self.colorSpace(), ctm)) orelse return null;
                shader.spread = g._spread;
                return .{ .gradient = .{ .shader = shader, .alpha = alpha, .origin = &self.origin } };
            },
            .pattern => |p| {
                const inverse = state.transform.multiply(p._transform).invert() orelse return null;
                const x_repeats = p._repetition == .repeat or p._repetition == .@"repeat-x";
                const y_repeats = p._repetition == .repeat or p._repetition == .@"repeat-y";
                // Repeating a single row or column is clamping to it.
                const img: paint.ImageSource = .{
                    .image = p.image(),
                    .inverse = inverse,
                    .tile_x = if (!x_repeats) .decal else if (p._width == 1) .clamp else .repeat,
                    .tile_y = if (!y_repeats) .decal else if (p._height == 1) .clamp else .repeat,
                    .smooth = true,
                    .alpha = alpha,
                };
                // Never bicubic.
                const q = self.quality();
                return .{ .image = try img.withQuality(scratch, if (q == .high) .medium else q, .legacy) };
            },
        }
    }

    fn noteEffects(self: *const Core, exec: *const Execution) void {
        // Nothing resolves a url() filter.
        if (std.ascii.findIgnoreCase(self.state.filter.get(), "url(") != null) {
            exec.page.status.noteUnsupported(.canvas2d);
        }
    }

    /// Whether draws cast a shadow, per the spec.
    fn hasShadow(self: *const Core) bool {
        const state = &self.state;
        return state.shadow_color.a > 0 and (state.shadow_blur > 0 or state.shadow_offset_x != 0 or state.shadow_offset_y != 0);
    }

    /// One draw call.
    const Draw = union(enum) {
        shape: struct {
            shape: Shape,
            src: ?paint.Source,
            /// What the shadow is cast by, when not quite the same.
            shadow: ?Shape = null,
            /// An image that isn't opaque.
            translucent: bool = false,
        },
        text: Text,

        const Text = struct {
            run: *const text.Run,
            device: skgeom.Matrix,
            origin: skgeom.Point,
            frame: ?skstroke.Style,
            src: ?paint.Source,
            /// The gamma correction for the paint's luminance.
            lut: *const [256]u8,
        };
    };

    fn paintPolygons(self: *Core, scratch: Allocator, shape: Shape, src: ?paint.Source) !void {
        try self.paintDraw(scratch, &.{ .shape = .{ .shape = shape, .src = src } });
    }

    /// Draws, after the shadow, as Blink's DrawInternal does: straight onto
    /// the bitmap, or, through a filter or with an operation that reaches
    /// past the draw, each as a layer composited over the whole canvas
    /// (CompositedDraw).
    fn paintDraw(self: *Core, scratch: Allocator, draw: *const Draw) !void {
        if (self.surface.ensure(self.allocator) == null) return;
        const op = self.state.op;
        const paints = switch (draw.*) {
            inline else => |*d| d.src != null,
        };
        if (op == .copy) self.clearClip();
        // A copy leaves only the shape.
        const has_shadow = paints and op != .copy and self.hasShadow();
        const stages = try self.filterStages(scratch);
        // An image's shadow follows its alpha: a drop shadow filter.
        const by_alpha = has_shadow and draw.* == .shape and draw.shape.translucent;
        if (stages.len == 0 and !by_alpha) {
            const passes = [2]bool{ true, false };
            for (passes[if (has_shadow) 0 else 1..]) |is_shadow| {
                // With a shadow, nearly any operation takes layers.
                if (op.isUnbounded() or (has_shadow and op != .@"source-over" and op != .@"source-atop")) {
                    try self.layerPass(scratch, draw, is_shadow, &.{});
                } else {
                    try self.paintPass(scratch, draw, is_shadow);
                }
            }
            return;
        }
        if (has_shadow) try self.shadowPass(scratch, draw, stages);
        try self.layerPass(scratch, draw, false, stages);
    }

    /// The shadow alone, as a filter after `stages`.
    fn shadowPass(self: *Core, scratch: Allocator, draw: *const Draw, stages: []const filters.Stage) !void {
        const state = &self.state;
        const rgb = self.channels(&state.shadow_color);
        const all = try scratch.alloc(filters.Stage, stages.len + 1);
        @memcpy(all[0..stages.len], stages);
        all[stages.len] = .{ .drop_shadow = .{
            .dx = @floatCast(state.shadow_offset_x),
            .dy = @floatCast(state.shadow_offset_y),
            .sigma = @floatCast(state.shadow_blur * 0.5),
            .color = .{ rgb[0], rgb[1], rgb[2], state.shadow_color.a },
            .only = true,
        } };
        try self.layerPass(scratch, draw, false, all);
    }

    /// One of a draw's passes on a layer of its own, filtered, then
    /// composited over the canvas through the clip.
    fn layerPass(self: *Core, scratch: Allocator, draw: *const Draw, is_shadow: bool, stages: []const filters.Stage) !void {
        const saved = self.surface;
        const clip_ = self.state.clip;
        const op = self.state.op;
        const reach = filters.reach(stages);
        const wide = @as(f64, @floatFromInt(saved.width)) + 2 * reach;
        const high = @as(f64, @floatFromInt(saved.height)) + 2 * reach;
        const margin: u32 = if (wide * high <= max_shadow_pixels) @intFromFloat(reach) else 0;
        var layer: Surface = .{
            .width = saved.width + 2 * margin,
            .height = saved.height + 2 * margin,
            .x0 = -@as(i32, @intCast(margin)),
            .y0 = -@as(i32, @intCast(margin)),
            .format = if (stages.len > 0) .rgba8 else saved.format,
        };
        layer.pixels = try scratch.alloc(u8, @as(usize, layer.width) * layer.height * layer.format.bytes());
        @memset(layer.pixels, 0);
        {
            self.surface = layer;
            self.origin = filters.layerOrigin(stages);
            defer self.origin = .{ 0, 0 };
            self.state.op = .@"source-over";
            self.state.clip = null;
            defer {
                self.surface = saved;
                self.state.op = op;
                self.state.clip = clip_;
            }
            try self.paintPass(scratch, draw, is_shadow);
        }
        const filtered = try filters.run(scratch, stages, layer.pixels, layer.width, layer.height);
        layer.pixels = filtered.pixels;
        // A tint after other filters is left to the final composite.
        const sprite = filtered.tint == null or stages.len == 1;
        const floats = try scratch.alloc([4]f32, if (filtered.pending.len > 0) saved.width else 0);
        for (0..saved.height) |y| {
            const step = layer.format.bytes();
            const row = layer.row(y + margin)[margin * step ..][0 .. saved.width * step];
            if (filtered.pending.len > 0) {
                for (floats, 0..) |*f, x| f.* = filtered.shade(row[x * 4 ..][0..4]);
                paint.compositeFloats(self.surface.row(y), saved.format, floats, self.clipRow(y), op, saved.opaque_);
                continue;
            }
            if (filtered.tint) |*color| {
                for (0..saved.width) |x| color.tint(row[x * 4 ..][0..4]);
            }
            paint.compositeLayerSpan(self.surface.row(y), saved.format, row, layer.format, self.clipRow(y), op, sprite, saved.opaque_);
        }
    }

    /// The current filter's stages, none when it has nothing to draw.
    fn filterStages(self: *Core, scratch: Allocator) ![]const filters.Stage {
        const value = self.state.filter.get();
        if (std.mem.eql(u8, value, "none")) return &.{};
        const stages = filters.parse(scratch, value, self.state.font.size) catch |err| switch (err) {
            error.Invalid => return &.{},
            else => |e| return e,
        };
        var draws = false;
        for (stages) |s| switch (s) {
            .reference => {},
            // The current color could give a visited link away.
            .drop_shadow => |d| {
                if (d.current_color) self.tainted = true;
                draws = true;
            },
            else => draws = true,
        };
        return if (draws) stages else &.{};
    }

    fn paintPass(self: *Core, scratch: Allocator, draw: *const Draw, is_shadow: bool) !void {
        switch (draw.*) {
            .shape => |*d| {
                const src = &(d.src orelse return);
                if (is_shadow) try self.drawShadow(scratch, d.shadow orelse d.shape, src) else try self.drawPolygons(scratch, d.shape, src);
            },
            .text => |*t| {
                const src = &(t.src orelse return);
                if (is_shadow) try self.glyphShadow(scratch, t, src) else {
                    var sink = try self.sinkFor(scratch, src);
                    try self.blitGlyphs(scratch, t, t.device, .{ .gamma = t.lut }, &sink);
                }
                try self.drawColorGlyphs(scratch, t, src, is_shadow);
            },
        }
    }

    fn clipRow(self: *const Core, y: usize) ?[]const u8 {
        const c = self.state.clip orelse return null;
        const width: usize = self.surface.width;
        return c.mask[y * width ..][0..width];
    }

    /// SkCanvas::clear under the clip.
    fn clearClip(self: *Core) void {
        for (0..self.surface.height) |y| {
            paint.clearSpan(self.surface.row(y), self.surface.format, self.clipRow(y), self.surface.opaque_);
        }
    }

    /// Skia's legacy blitter for a draw, which Chrome's software canvas
    /// takes for a solid sRGB color under source-over.
    fn legacyBlitter(self: *const Core, op: paint.Op, src: *const paint.Source) ?paint.Legacy {
        if (op != .@"source-over" or self.isP3() or self.surface.format != .rgba8) return null;
        return switch (src.*) {
            .solid => |*c| if (c.isInGamut()) paint.Legacy.init(c.pm) else null,
            else => null,
        };
    }

    /// Fills `shape` into `sink` within `area`. A Skia-built path is
    /// clipped as Skia clips it: to the anti-aliased clip's bounds, in
    /// run-length mode, when `clipped` (the draw goes through the clip).
    fn rasterize(self: *const Core, scratch: Allocator, shape: Shape, within: raster.IntRect, clipped: bool, sink: anytype) !void {
        switch (shape) {
            .polys => |p| try raster.fill(scratch, p.polys, p.rule, within, p.snap, sink),
            .sk => |s| {
                var dev: skgeom.Builder = .{};
                const convex = (try s.path.devicePath(scratch, s.ctm, &dev)) orelse return;
                try self.fillDevice(scratch, dev.path(), convex, s, within, clipped, sink);
            },
            .hair => |h| {
                var dev: skgeom.Builder = .{};
                const path = (try h.device(scratch, h.ctm, &dev)) orelse return;
                const b, const soft = self.clipBounds(within, clipped);
                const bounds: hairline.IRect = .{ .left = b.left, .top = b.top, .right = b.right, .bottom = b.bottom };
                const T = @typeInfo(@TypeOf(sink)).pointer.child;
                if (comptime @hasDecl(T, "blitAntiV2")) {
                    hairline.drawPath(path, h.cap, bounds, !soft, sink);
                } else {
                    var cov = aaa.coverage(sink);
                    hairline.drawPath(path, h.cap, bounds, !soft, &cov);
                }
            },
            .rect => |r| {
                const bounds = self.clipBounds(within, clipped)[0];
                if (bounds.isEmpty()) return;
                const T = @typeInfo(@TypeOf(sink)).pointer.child;
                if (comptime @hasDecl(T, "blitAntiV2")) {
                    if (r.frame) |f| rectscan.frame(r.rect, f, bounds, sink) else rectscan.fill(r.rect, bounds, sink);
                } else {
                    var cov = aaa.coverage(sink);
                    if (r.frame) |f| rectscan.frame(r.rect, f, bounds, &cov) else rectscan.fill(r.rect, bounds, &cov);
                }
            },
        }
    }

    /// What a draw's blits are kept within, and whether an anti-aliased
    /// clip is behind that.
    fn clipBounds(self: *const Core, within: raster.IntRect, clipped: bool) struct { aaa.IRect, bool } {
        const area_: aaa.IRect = .{ .left = within.x0, .top = within.y0, .right = within.x1, .bottom = within.y1 };
        const c = (if (clipped) self.state.clip else null) orelse return .{ area_, false };
        return .{ area_.intersect(c.bounds) orelse .{ .left = 0, .top = 0, .right = 0, .bottom = 0 }, c.soft };
    }

    fn fillDevice(self: *const Core, scratch: Allocator, dev: skgeom.Path, convex: bool, s: Shape.Sk, within: raster.IntRect, clipped: bool, sink: anytype) !void {
        const bounds, const force_rle = self.clipBounds(within, clipped);
        if (bounds.isEmpty()) return;
        // A lone arc is drawn with drawArc or drawOval, which take no fill
        // rule.
        const fill_type: aaa.FillType = if (s.path.lone_arc != null or s.rule == .nonzero) .winding else .even_odd;
        const opts: aaa.FillOptions = .{ .fill = fill_type, .convex = convex, .clip = bounds, .force_rle = force_rle };
        const T = @typeInfo(@TypeOf(sink)).pointer.child;
        if (comptime @hasDecl(T, "blitAntiRun")) {
            try aaa.fillPath(scratch, dev, opts, sink);
        } else {
            try aaa.fillPath(scratch, dev, opts, aaa.coverage(sink));
        }
    }

    /// The shadow as Chrome's software canvas draws it (a draw looper): the
    /// same draw moved by the offset (in device space, whatever the
    /// transform), its coverage blurred with sigma = blur / 2 (Skia's mask
    /// blur), in the shadow color times the source's alpha, with the
    /// current operation and clip.
    fn drawShadow(self: *Core, scratch: Allocator, shape: Shape, src: *const paint.Source) !void {
        const state = &self.state;
        const width: usize = self.surface.width;
        const height: usize = self.surface.height;
        // Skia's sigma is a float.
        const sigma: f32 = @floatCast(state.shadow_blur * 0.5);
        if (sigma == 0 and src.* == .solid) {
            if (moved(shape, @floatCast(state.shadow_offset_x), @floatCast(state.shadow_offset_y))) |s| {
                return self.drawPolygons(scratch, s, &self.shadowPaint(src).src);
            }
        }
        if (try self.rectShadow(scratch, shape, src, sigma)) return;
        const plan = blur.Plan.init(sigma);
        // What lies within the blur's reach of the canvas counts.
        const margin: usize = plan.border();
        const mw = width + 2 * margin;
        const mh = height + 2 * margin;
        if (mw * mh > max_shadow_pixels) return;
        const mask = try scratch.alloc(u8, mw * mh);
        @memset(mask, 0);

        const m: i32 = @intCast(margin);
        const mask_area: raster.IntRect = .{ .x0 = -m, .y0 = -m, .x1 = @intCast(width + margin), .y1 = @intCast(height + margin) };
        switch (shape) {
            .polys => |p| {
                var shifted: Polygons = .{};
                try shifted.points.appendSlice(scratch, p.polys.points.items);
                try shifted.contours.appendSlice(scratch, p.polys.contours.items);
                shifted.transform(.translate(state.shadow_offset_x, state.shadow_offset_y));
                var sink: OffsetMaskSink = .{ .mask = mask, .width = mw, .x0 = -m, .y0 = -m };
                try raster.fill(scratch, &shifted, p.rule, mask_area, p.snap, &sink);
            },
            .sk => |s| try self.shadowMask(scratch, s, margin, mask_area, mask, mw),
            .rect => |r| try self.shadowMask(scratch, r.path, margin, mask_area, mask, mw),
            .hair => |h| try self.hairShadowMask(scratch, h, margin, mask_area, mask, mw),
        }
        try plan.blur(scratch, mask, mw, mh);

        const op = state.op;
        const shadow = self.shadowPaint(src);
        const row_cov = try scratch.alloc(u8, width);
        const format = self.surface.format;
        for (0..height) |y| {
            const yi: i32 = @intCast(y);
            @memcpy(row_cov, mask[(y + margin) * mw + margin ..][0..width]);
            shadow.blend(self, src, self.surface.row(y), format, 0, yi, row_cov, op, .mask);
        }
    }

    /// A Skia-built shape, under the canvas matrix moved by a shadow's
    /// offset.
    fn moved(shape: Shape, dx: f32, dy: f32) ?Shape {
        const move = BlinkPath.CanvasMatrix.postTranslate;
        switch (shape) {
            .polys => return null,
            .sk => |s| return .{ .sk = .{ .path = s.path, .ctm = move(s.ctm, dx, dy), .rule = s.rule } },
            .hair => |h| return .{ .hair = .{ .path = h.path, .ctm = move(h.ctm, dx, dy), .cap = h.cap } },
            .rect => |r| {
                const path: Shape.Sk = .{ .path = r.path.path, .ctm = move(r.path.ctm, dx, dy), .rule = r.path.rule };
                const b = r.rect;
                return .{ .rect = .{ .rect = .{ .left = b.left + dx, .top = b.top + dy, .right = b.right + dx, .bottom = b.bottom + dy }, .frame = r.frame, .path = path } };
            },
        }
    }

    /// The shadow of a rectangle with room for its blurred edges, which Skia
    /// works out from the blur's profile and stretches (filterRectsToNine):
    /// corners and sides are blitted as masks, the rest as runs. False for
    /// any other shape.
    fn rectShadow(self: *Core, scratch: Allocator, shape: Shape, src: *const paint.Source, sigma: f32) !bool {
        const profile = blur.Rect.init(sigma) orelse return false;
        const sk = switch (shape) {
            .sk => |s| s,
            .rect => |r| r.path,
            else => return false,
        };
        const state = &self.state;
        var dev: skgeom.Builder = .{};
        _ = (try sk.path.devicePath(scratch, BlinkPath.CanvasMatrix.postTranslate(sk.ctm, @floatCast(state.shadow_offset_x), @floatCast(state.shadow_offset_y)), &dev)) orelse return false;
        const rect = dev.path().asRect() orelse return false;
        inline for (.{ rect.left, rect.top, rect.right, rect.bottom }) |v| {
            if (!(@abs(v) <= 32767)) return false;
        }
        const pad: f32 = @floatFromInt(profile.pad());
        const left = floorToInt(rect.left - pad + 0.5);
        const top = floorToInt(rect.top - pad + 0.5);
        const w = floorToInt(rect.right + pad + 0.5) - left;
        const h = floorToInt(rect.bottom + pad + 0.5) - top;
        const sw = ceilToInt(rect.right) - floorToInt(rect.left);
        const sh = ceilToInt(rect.bottom) - floorToInt(rect.top);
        // The corners' sizes: this and two more left and above.
        const gx = w - sw;
        const gy = h - sh;
        if (sw < gx + 3 or sh < gy + 3) return false;
        // What the smallest such rectangle leaves out of the middle.
        const cut_x = sw - (gx + 3);
        const cut_y = sh - (gy + 3);
        if (rect.width() - @as(f32, @floatFromInt(cut_x)) < 2 or rect.height() - @as(f32, @floatFromInt(cut_y)) < 2) return false;
        const squeezed = struct {
            fn f(at: i32, center: i32, cut: i32) i32 {
                return if (at <= center) at else @max(center, at - cut);
            }
        }.f;

        const width: i32 = @intCast(self.surface.width);
        const height: i32 = @intCast(self.surface.height);
        const shadow = self.shadowPaint(src);
        const cov = try scratch.alloc(u8, self.surface.width);
        const format = self.surface.format;
        const step = format.bytes();
        var y = @max(top, 0);
        while (y < @min(top + h, height)) : (y += 1) {
            const vertical = profile.at(squeezed(y - top, gy + 2, cut_y), h - cut_y);
            const inner = y - top >= gy + 2 and y - top < h - gy;
            const spans = [3]struct { i32, i32, ShadowPaint.Blit }{
                .{ left, left + gx + 2, .mask },
                .{ left + gx + 2, left + w - gx, if (inner) .full else .run },
                .{ left + w - gx, left + w, .mask },
            };
            for (spans) |span| {
                const x0 = @max(span[0], 0);
                const x1 = @min(span[1], width);
                if (x0 >= x1) continue;
                const ux: usize = @intCast(x0);
                const out = cov[0..@intCast(x1 - x0)];
                for (out, 0..) |*c, i| c.* = paint.mulDiv255Round(profile.at(squeezed(x0 - left + @as(i32, @intCast(i)), gx + 2, cut_x), w - cut_x), vertical);
                const px = self.surface.row(@intCast(y))[ux * step ..][0 .. out.len * step];
                shadow.blend(self, src, px, format, ux, y, out, state.op, span[2]);
            }
        }
        return true;
    }

    /// What a shadow is painted with: the shadow color filtered by the
    /// source's alpha (a solid one's folded in, the others' per pixel).
    const ShadowPaint = struct {
        src: paint.Source,
        /// A solid color's shadow (the color filter folded into the paint's
        /// color) goes through Skia's legacy blitter, as an A8 mask.
        legacy: ?paint.Legacy,
        /// A gradient's shadow stays in the raster pipeline, dithered: the
        /// shadow color, premultiplied.
        gradient_color: ?[4]f32,

        /// The blitter call a row stands for.
        const Blit = enum { mask, run, full };

        /// A row of the shadow's coverage onto `px`, whose first pixel is
        /// (x, y).
        fn blend(self: *const ShadowPaint, core: *const Core, of: *const paint.Source, px: []u8, format: paint.Format, x: usize, y: i32, cov: []u8, op: paint.Op, blit: Blit) void {
            const state = &core.state;
            const x0: i32 = @intCast(x);
            const clip_row = if (core.clipRow(@intCast(y))) |cl| cl[x..][0..cov.len] else null;
            if (clip_row) |cl| {
                for (cov, cl) |*cv, mv| cv.* = paint.mulDiv255Round(cv.*, mv);
            }
            if (self.gradient_color) |gc| {
                paint.gradientShadowSpan(px, format, y, x0, cov, of, gc, @floatCast(state.shadow_offset_x), @floatCast(state.shadow_offset_y), op);
                if (core.surface.opaque_) format.makeOpaque(px);
                return;
            }
            if (of.* == .image) {
                const py = @as(f64, @floatFromInt(y)) + 0.5 - state.shadow_offset_y;
                const step = format.bytes();
                for (cov, 0..) |*cv, i| {
                    if (cv.* == 0) continue;
                    const xi = x0 + @as(i32, @intCast(i));
                    const sx = @as(f64, @floatFromInt(xi)) + 0.5 - state.shadow_offset_x;
                    var s: [4]u8 = .{ 0, 0, 0, paint.sampleAlpha(of, sx, py, xi, y) };
                    self.src.solid.tint(&s);
                    paint.compositeLayerSpan(px[i * step ..][0..step], format, &s, .rgba8, cv[0..1], op, false, core.surface.opaque_);
                }
                return;
            }
            if (self.legacy) |l| {
                if (blit == .full and clip_row == null) {
                    l.full(px);
                } else if (blit == .mask) {
                    l.maskRow(px, cov);
                } else {
                    for (cov, 0..) |a, i| l.antiRun(px[i * 4 ..][0..4], a);
                }
                if (core.surface.opaque_) format.makeOpaque(px);
                return;
            }
            paint.compositeSpan(px, format, y, x0, cov, &self.src, op, core.surface.opaque_);
        }
    };

    fn shadowPaint(self: *const Core, src: *const paint.Source) ShadowPaint {
        const c = &self.state.shadow_color;
        const rgb = self.channels(c);
        const solid = src.* == .solid;
        const alpha: f32 = c.a * (if (solid) @as(f32, @floatFromInt(src.solid.pm[3])) / 255 else 1);
        var out: ShadowPaint = .{ .src = .{ .solid = .of(rgb, alpha) }, .legacy = null, .gradient_color = null };
        if (solid) out.legacy = self.legacyBlitter(self.state.op, &out.src);
        if (src.* == .gradient) out.gradient_color = .{ rgb[0] * c.a, rgb[1] * c.a, rgb[2] * c.a, c.a };
        return out;
    }

    /// A shadow's coverage for a Skia-built path, made as Skia makes it
    /// for a blurred draw (SkDraw::DrawToMask): the path under the canvas
    /// matrix moved by the offset, then moved to the origin of a mask
    /// over its bounds (within the clip's reach) and filled there. The
    /// result lands in `mask`, which covers `mask_area`.
    fn shadowMask(self: *const Core, scratch: Allocator, s: Shape.Sk, margin: usize, mask_area: raster.IntRect, mask: []u8, mw: usize) !void {
        const state = &self.state;
        const dx: f32 = @floatCast(state.shadow_offset_x);
        const dy: f32 = @floatCast(state.shadow_offset_y);
        var dev: skgeom.Builder = .{};
        var convex = (try s.path.devicePath(scratch, BlinkPath.CanvasMatrix.postTranslate(s.ctm, dx, dy), &dev)) orelse return;
        const pts = dev.points.items;
        if (pts.len == 0) return;
        var l = pts[0].x;
        var t = pts[0].y;
        var r = l;
        var b = t;
        for (pts[1..]) |pt| {
            l = @min(l, pt.x);
            t = @min(t, pt.y);
            r = @max(r, pt.x);
            b = @max(b, pt.y);
        }
        // compute_bounds: outset by half a pixel and rounded out, then
        // within the clip's bounds outset by the blur's margin (at most
        // 128).
        const half: f32 = 0.5;
        var mb: aaa.IRect = .{
            .left = floorToInt(l - half),
            .top = floorToInt(t - half),
            .right = ceilToInt(r + half),
            .bottom = ceilToInt(b + half),
        };
        const cb: aaa.IRect = if (state.clip) |c| c.bounds else .{ .left = 0, .top = 0, .right = @intCast(self.surface.width), .bottom = @intCast(self.surface.height) };
        const mg: i32 = @intCast(@min(margin, 128));
        mb.left = @max(mb.left, cb.left - mg);
        mb.top = @max(mb.top, cb.top - mg);
        mb.right = @min(mb.right, cb.right + mg);
        mb.bottom = @min(mb.bottom, cb.bottom + mg);
        if (mb.left >= mb.right or mb.top >= mb.bottom) return;
        if (mb.left != 0 or mb.top != 0) {
            dev.transform(.{ .tx = @floatFromInt(-mb.left), .ty = @floatFromInt(-mb.top) });
            convex = skgeom.isConvex(dev.path());
        }
        var sink: OffsetMaskSink = .{ .mask = mask, .width = mw, .x0 = mask_area.x0 - mb.left, .y0 = mask_area.y0 - mb.top };
        const fill_type: aaa.FillType = if (s.path.lone_arc != null or s.rule == .nonzero) .winding else .even_odd;
        try aaa.fillPath(scratch, dev.path(), .{
            .fill = fill_type,
            .convex = convex,
            .clip = .{ .left = 0, .top = 0, .right = mb.right - mb.left, .bottom = mb.bottom - mb.top },
        }, aaa.coverage(&sink));
    }

    /// A hairline's shadow coverage, as Skia makes it for a blurred
    /// hairline (DrawToMask with the hairline style): the path under the
    /// canvas matrix moved by the offset, moved to the origin of a mask
    /// over its bounds (within the clip's reach), and drawn there as a
    /// hairline clipped to the mask.
    fn hairShadowMask(self: *const Core, scratch: Allocator, h: Shape.Hair, margin: usize, mask_area: raster.IntRect, mask: []u8, mw: usize) !void {
        const state = &self.state;
        const dx: f32 = @floatCast(state.shadow_offset_x);
        const dy: f32 = @floatCast(state.shadow_offset_y);
        var dev: skgeom.Builder = .{};
        const path = (try h.device(scratch, BlinkPath.CanvasMatrix.postTranslate(h.ctm, dx, dy), &dev)) orelse return;
        const r = skgeom.Rect.bounds(path.points);
        const half: f32 = 0.5;
        var mb: aaa.IRect = .{
            .left = floorToInt(r.left - half),
            .top = floorToInt(r.top - half),
            .right = ceilToInt(r.right + half),
            .bottom = ceilToInt(r.bottom + half),
        };
        const cb: aaa.IRect = if (state.clip) |c| c.bounds else .{ .left = 0, .top = 0, .right = @intCast(self.surface.width), .bottom = @intCast(self.surface.height) };
        const mg: i32 = @intCast(@min(margin, 128));
        mb.left = @max(mb.left, cb.left - mg);
        mb.top = @max(mb.top, cb.top - mg);
        mb.right = @min(mb.right, cb.right + mg);
        mb.bottom = @min(mb.bottom, cb.bottom + mg);
        if (mb.left >= mb.right or mb.top >= mb.bottom) return;
        if (mb.left != 0 or mb.top != 0) {
            dev.transform(.{ .tx = @floatFromInt(-mb.left), .ty = @floatFromInt(-mb.top) });
        }
        var sink: OffsetMaskSink = .{ .mask = mask, .width = mw, .x0 = mask_area.x0 - mb.left, .y0 = mask_area.y0 - mb.top };
        var cov = aaa.coverage(&sink);
        hairline.drawPath(dev.path(), h.cap, .{ .left = 0, .top = 0, .right = mb.right - mb.left, .bottom = mb.bottom - mb.top }, true, &cov);
    }

    /// The blitter for `src` with the current operation and clip.
    fn sinkFor(self: *Core, scratch: Allocator, src: *const paint.Source) !BoundedSink {
        const clip_state = self.state.clip;
        const op = self.state.op;
        return .{
            .surface = &self.surface,
            .src = src,
            .op = op,
            .clip = if (clip_state) |c| c.mask else null,
            .buf = try scratch.alloc(u8, self.surface.width),
            .legacy = self.legacyBlitter(op, src),
            .soft = if (clip_state) |c| c.soft else false,
        };
    }

    /// Composites `src` through a shape's coverage onto the bitmap.
    fn drawPolygons(self: *Core, scratch: Allocator, shape: Shape, src: *const paint.Source) !void {
        var sink = try self.sinkFor(scratch, src);
        try self.rasterize(scratch, shape, self.area(), true, &sink);
    }

    fn fillWith(self: *Core, scratch: Allocator, shape: Shape, style: *const Style, exec: *const Execution) !void {
        self.noteEffects(exec);
        try self.paintPolygons(scratch, shape, try self.source(scratch, style));
    }

    /// Strokes polygons in user space with the current line style, then
    /// fills the outline through the current transform.
    fn strokeUser(self: *Core, scratch: Allocator, user: *const Polygons, exec: *const Execution) !void {
        const state = &self.state;
        var input = user;
        var dashed: Polygons = .{};
        const dash = state.lineDash();
        if (dash.len > 0) {
            var total: f64 = 0;
            for (dash) |d| total += d;
            if (total > 0) {
                try stroker.dash(scratch, user, dash, state.dash_offset, &dashed);
                input = &dashed;
            }
        }
        var outline: Polygons = .{};
        const scale = state.transform.maxScale();
        try stroker.stroke(scratch, input, .{
            .width = state.line_width,
            .cap = state.line_cap,
            .join = state.line_join,
            .miter_limit = state.miter_limit,
            .tolerance = if (scale > 0) tolerance / scale else tolerance,
            // Flattened in user space: only right when that is device space.
            .skia_arcs = @abs(scale - 1) < 1e-9,
        }, &outline);
        outline.transform(state.transform);
        try self.fillWith(scratch, .of(&outline, .nonzero, true), &state.stroke_style, exec);
    }

    /// The default path (device space) or a Path2D under the current
    /// transform, flattened in device space.
    fn devicePolygons(self: *const Core, scratch: Allocator, path2d: ?*const Path2D) !Polygons {
        var polys: Polygons = .{};
        if (path2d) |p| {
            try p.path().flattenForFill(scratch, self.state.transform, &polys);
        } else {
            try self.path.flattenForFill(scratch, .{}, &polys);
        }
        return polys;
    }

    /// The same, in user space (for strokes). Null under a singular
    /// transform, which strokes nothing.
    fn userPolygons(self: *const Core, scratch: Allocator, path2d: ?*const Path2D) !?Polygons {
        const scale = self.state.transform.maxScale();
        const tol = if (scale > 0) tolerance / scale else tolerance;
        var polys: Polygons = .{};
        if (path2d) |p| {
            if (self.state.transform.invert() == null) return null;
            try p.path().flatten(scratch, .{}, tol, &polys);
        } else {
            const inverse = self.state.transform.invert() orelse return null;
            try self.path.flatten(scratch, inverse, tol, &polys);
        }
        return polys;
    }

    /// A rectangle's fill, as skcpu::Draw::drawRect takes it: from its
    /// edges when the matrix keeps it a rectangle, else as a path.
    fn rectShape(self: *const Core, scratch: Allocator, x: f64, y: f64, w: f64, h: f64) !Shape {
        const ctm = self.state.sk_ctm;
        const path = try scratch.create(BlinkPath);
        path.* = .{};
        const l = BlinkPath.toFloat(@min(x, x + w));
        const t = BlinkPath.toFloat(@min(y, y + h));
        const r = l + BlinkPath.toFloat(@abs(w));
        const b = t + BlinkPath.toFloat(@abs(h));
        const rect: skgeom.Rect = .{ .left = l, .top = t, .right = r, .bottom = b };
        try path.builder.addRect(scratch, rect, .cw, 0);
        const sk: Shape.Sk = .{ .path = path, .ctm = ctm, .rule = .nonzero };
        if (!ctm.keepsRects()) return .{ .sk = sk };
        return .{ .rect = .{ .rect = ctm.mapRect(rect), .frame = null, .path = sk } };
    }

    pub fn fillRect(self: *Core, scratch: Allocator, x: f64, y: f64, w: f64, h: f64, exec: *const Execution) !void {
        if (!PathBuilder.finite(.{ x, y, w, h }) or w == 0 or h == 0) return;
        try self.fillWith(scratch, try self.rectShape(scratch, x, y, w, h), &self.state.fill_style, exec);
    }

    fn clearRect(self: *Core, scratch: Allocator, x: f64, y: f64, w: f64, h: f64) !void {
        if (!PathBuilder.finite(.{ x, y, w, h }) or w == 0 or h == 0) return;
        if (self.surface.pixels.len == 0) return;
        // Not anti-aliased: the pixels whose centers it covers.
        const shape = try self.rectShape(scratch, x, y, w, h);
        const surface = &self.surface;
        const bounds = self.clipBounds(self.area(), true)[0];
        const box: aaa.IRect, const corners: ?[4]skgeom.Point = switch (shape) {
            .rect => |b| .{ roundedRect(b.rect), null },
            .sk => |sk| blk: {
                var pts = sk.path.builder.points.items[0..4].*;
                for (&pts) |*p| p.* = sk.ctm.mapPoint(p.*);
                break :blk .{ roundedRect(skgeom.Rect.bounds(&pts)), pts };
            },
            else => unreachable,
        };
        const within = box.intersect(bounds) orelse return;
        var row = within.top;
        while (row < within.bottom) : (row += 1) {
            var left = within.left;
            var right = within.right;
            if (corners) |pts| {
                // SkEdge::setLine's arithmetic, in 26.6 then 16.16.
                var lo: i64 = std.math.maxInt(i64);
                var hi: i64 = std.math.minInt(i64);
                for (0..4) |i| {
                    var a = fdot6(pts[i]);
                    var b = fdot6(pts[(i + 1) % 4]);
                    if (a[1] > b[1]) std.mem.swap([2]i64, &a, &b);
                    const top = (a[1] + 32) >> 6;
                    if (row < top or row >= (b[1] + 32) >> 6) continue;
                    const slope = @divTrunc((b[0] - a[0]) << 16, b[1] - a[1]);
                    const dy = ((top << 6) + 32) - a[1];
                    const x0 = ((a[0] + ((slope * dy) >> 16)) << 10) + slope * (row - top);
                    lo = @min(lo, x0);
                    hi = @max(hi, x0);
                }
                if (lo >= hi) continue;
                left = @intCast(@max(left, (lo + 0x8000) >> 16));
                right = @intCast(@min(right, (hi + 0x8000) >> 16));
            }
            if (left >= right) continue;
            const ux: usize = @intCast(left);
            const n: usize = @intCast(right - left);
            const step = surface.format.bytes();
            const mask = if (self.clipRow(@intCast(row))) |m| m[ux..][0..n] else null;
            paint.clearSpan(surface.row(@intCast(row))[ux * step ..][0 .. n * step], surface.format, mask, surface.opaque_);
        }
    }

    fn fdot6(p: skgeom.Point) [2]i64 {
        const f = struct {
            fn f(v: f32) i64 {
                return @intFromFloat(std.math.clamp(v, -32767, 32767) * 64);
            }
        }.f;
        return .{ f(p.x), f(p.y) };
    }

    /// SkRect::round.
    fn roundedRect(r: skgeom.Rect) aaa.IRect {
        return .{
            .left = floorToInt(r.left + 0.5),
            .top = floorToInt(r.top + 0.5),
            .right = floorToInt(r.right + 0.5),
            .bottom = floorToInt(r.bottom + 0.5),
        };
    }

    pub fn strokeRect(self: *Core, scratch: Allocator, x_: f64, y_: f64, w_: f64, h_: f64, exec: *const Execution) !void {
        if (!PathBuilder.finite(.{ x_, y_, w_, h_ })) return;
        if (w_ == 0 and h_ == 0) return;
        const x = BlinkPath.toFloat(@min(x_, x_ + w_));
        const y = BlinkPath.toFloat(@min(y_, y_ + h_));
        const w = BlinkPath.toFloat(@abs(w_));
        const h = BlinkPath.toFloat(@abs(h_));
        var path: BlinkPath = .{};
        if (w == 0 or h == 0) {
            // A zero-size side is a line there and back.
            try path.builder.moveTo(scratch, .{ .x = x, .y = y });
            try path.builder.lineTo(scratch, .{ .x = x + w, .y = y + h });
            try path.builder.close(scratch);
            return self.strokePath(scratch, &path, null, exec);
        }
        const rect: skgeom.Rect = .{ .left = x, .top = y, .right = x + w, .bottom = y + h };
        try path.builder.addRect(scratch, rect, .cw, 0);
        const state = &self.state;
        const ctm = state.sk_ctm;
        const framed = ctm.keepsRects() and state.line_join == .miter and
            @as(f32, @floatCast(state.miter_limit)) >= @as(f32, std.math.sqrt2) and state.dashes() == null;
        if (!framed) return self.strokePath(scratch, &path, null, exec);
        // skcpu::Draw::drawRect's stroke: the rectangle's edges, wide.
        const width: f32 = @floatCast(state.line_width);
        try self.strokePath(scratch, &path, .{ .rect = ctm.mapRect(rect), .size = .{
            .x = @abs(width * ctm.sx + width * ctm.kx),
            .y = @abs(width * ctm.ky + width * ctm.sy),
        } }, exec);
    }

    pub fn fill(self: *Core, scratch: Allocator, path2d: ?*const Path2D, rule: FillRule, exec: *const Execution) !void {
        // The path as Chrome built it, when every step of it was modeled.
        const sk = if (path2d) |p| &p.path().sk else &self.path.sk;
        if (!sk.inexact) {
            return self.fillWith(scratch, .{ .sk = .{ .path = sk, .ctm = self.state.sk_ctm, .rule = rule } }, &self.state.fill_style, exec);
        }
        var polys = try self.devicePolygons(scratch, path2d);
        try self.fillWith(scratch, .of(&polys, rule, true), &self.state.fill_style, exec);
    }

    pub fn stroke(self: *Core, scratch: Allocator, path2d: ?*const Path2D, exec: *const Execution) !void {
        const sk = if (path2d) |p| &p.path().sk else &self.path.sk;
        if (!sk.inexact) {
            // Blink draws nothing for a stroke whose points all coincide.
            if (sk.isPoint()) return;
            return self.strokePath(scratch, sk, null, exec);
        }
        const user = (try self.userPolygons(scratch, path2d)) orelse return;
        try self.strokeUser(scratch, &user, exec);
    }

    const Frame = struct { rect: skgeom.Rect, size: skgeom.Point };

    /// Strokes a path as skcpu::Draw::drawPath does: dashed first, then
    /// outlined and filled, or, when it is at most a device pixel wide,
    /// drawn as a hairline with its paint's alpha scaled by its width.
    /// `frame` is set for a rectangle Skia strokes by its edges.
    fn strokePath(self: *Core, scratch: Allocator, path: *const BlinkPath, frame: ?Frame, exec: *const Execution) !void {
        const state = &self.state;
        const ctm = state.sk_ctm;
        const width: f32 = @floatCast(state.line_width);
        // An operation that can't take coverage as alpha strokes it as
        // wide as it is.
        const hair: ?f32 = if (frame != null) null else if (hairline.coverage(width, ctm)) |c|
            (if (c != 1 and !hairline.coverageAsAlpha(state.op)) null else c)
        else
            null;
        self.noteEffects(exec);
        const src = if (hair) |c|
            try self.hairSource(scratch, &state.stroke_style, c)
        else
            try self.source(scratch, &state.stroke_style);

        const style = state.strokeStyle(ctm);
        var input = path;
        var dashed: BlinkPath = .{};
        if (state.dashes()) |dash| {
            const intervals = try scratch.alloc(f32, dash.len);
            for (intervals, dash) |*o, d| o.* = BlinkPath.toFloat(d);
            var user: skgeom.Builder = .{};
            if (!try path.strokeDevicePath(scratch, .{}, &user)) return;
            const result = try skdash.dash(scratch, user.path(), intervals, BlinkPath.toFloat(state.dash_offset), .{
                .width = if (hair != null) null else width,
                .cap = style.cap,
                .res_scale = style.res_scale,
            }, &dashed.builder);
            if (dashed.builder.points.items.len == 0) return;
            if (result == .outline) {
                return self.paintPolygons(scratch, .{ .sk = .{ .path = &dashed, .ctm = ctm, .rule = .nonzero } }, src);
            }
            input = &dashed;
        }
        if (hair != null) {
            const cap: hairline.Cap = switch (state.line_cap) {
                .butt => .butt,
                .round => .round,
                .square => .square,
            };
            return self.paintPolygons(scratch, .{ .hair = .{ .path = input, .ctm = ctm, .cap = cap } }, src);
        }
        var user: skgeom.Builder = .{};
        if (!try input.strokeDevicePath(scratch, .{}, &user)) return;
        var outline: BlinkPath = .{};
        try skstroke.strokePath(scratch, user.path(), style, &outline.builder);
        const sk: Shape.Sk = .{ .path = &outline, .ctm = ctm, .rule = .nonzero };
        if (frame) |f| {
            return self.paintPolygons(scratch, .{ .rect = .{ .rect = f.rect, .frame = f.size, .path = sk } }, src);
        }
        if (outline.builder.points.items.len == 0) return;
        try self.paintPolygons(scratch, .{ .sk = sk }, src);
    }

    /// The paint for a hairline of `style`: its alpha scaled by the
    /// hairline's coverage (modifyPaintForHairlines).
    fn hairSource(self: *const Core, scratch: Allocator, style: *const Style, cov: f32) !?paint.Source {
        var src = (try self.source(scratch, style)) orelse return null;
        if (cov == 1) return src;
        const scaled = struct {
            fn f(a: f32, by: f32) f32 {
                return @as(f32, @floatFromInt(hairline.scaleAlpha(style_color.toByte(a), by))) * (1.0 / 255.0);
            }
        }.f;
        switch (src) {
            .solid => |*c| c.* = .of(self.channels(&style.color), scaled(c.color[3], cov)),
            inline else => |*o| o.alpha = scaled(o.alpha, cov),
        }
        return src;
    }

    pub fn clip(self: *Core, scratch: Allocator, path2d: ?*const Path2D, rule: FillRule) !void {
        const width = self.surface.width;
        const height = self.surface.height;
        if (!Surface.hasBitmap(width, height)) return;
        const len = @as(usize, width) * height;
        const mask = try self.allocator.alloc(u8, len);
        errdefer self.allocator.free(mask);
        @memset(mask, 0);
        var sink: MaskSink = .{ .mask = mask, .width = width };
        const sk = if (path2d) |p| &p.path().sk else &self.path.sk;
        if (!sk.inexact) {
            self.allocator.free(mask);
            // Only an element's context clips with anti-aliasing.
            return self.clipTo(scratch, sk, rule, self.system_colors == .offscreen);
        }
        var polys = try self.devicePolygons(scratch, path2d);
        try raster.fill(scratch, &polys, rule, self.area(), true, &sink);
        try self.narrowClip(mask);
    }

    fn clipTo(self: *Core, scratch: Allocator, sk: *const BlinkPath, rule: FillRule, hard: bool) !void {
        if (!Surface.hasBitmap(self.surface.width, self.surface.height)) return;
        const mask = try self.allocator.alloc(u8, @as(usize, self.surface.width) * self.surface.height);
        errdefer self.allocator.free(mask);
        @memset(mask, 0);
        var sink: MaskSink = .{ .mask = mask, .width = self.surface.width };
        try self.clipMask(scratch, sk, rule, hard, &sink);
        try self.narrowClip(mask);
    }

    /// Clips to `mask` as well, which the clip takes over.
    fn narrowClip(self: *Core, mask: []u8) !void {
        const width = self.surface.width;
        const height = self.surface.height;
        if (self.state.clip) |old| {
            for (mask, old.mask) |*m, o| m.* = paint.mulDiv255Round(m.*, o);
        }
        const c = try self.allocator.create(Clip);
        c.* = .{ .refs = 1, .mask = mask };
        c.measure(width, height);
        releaseClip(self.allocator, self.state.clip);
        self.state.clip = c;
    }

    /// SkRasterClip::op(path): a rectangle close to whole pixels is one;
    /// others are filled in run-length mode within the clip's bounds.
    fn clipMask(self: *const Core, scratch: Allocator, sk: *const BlinkPath, rule: FillRule, hard: bool, sink: *MaskSink) !void {
        var dev: skgeom.Builder = .{};
        const convex = (try sk.devicePath(scratch, self.state.sk_ctm, &dev)) orelse return;
        const clip_bounds = self.clipBounds(self.area(), true)[0];
        if (skstroke.closedRect(dev.path())) |r| {
            const near = struct {
                fn near(v: f32) bool {
                    const x = v + 0.125;
                    return x - @floor(x) < 0.25;
                }
            }.near;
            const b = r.rect;
            if (hard or near(b.left) and near(b.top) and near(b.right) and near(b.bottom)) {
                const h = roundedRect(b).intersect(clip_bounds) orelse return;
                var y = h.top;
                while (y < h.bottom) : (y += 1) sink.blitRun(h.left, y, h.width(), 255);
                return;
            }
        }
        const pb = skgeom.Rect.bounds(dev.points.items);
        const ir: aaa.IRect = .{ .left = floorToInt(pb.left), .top = floorToInt(pb.top), .right = ceilToInt(pb.right), .bottom = ceilToInt(pb.bottom) };
        if (ir.isEmpty()) return;
        const snug = ir.intersect(clip_bounds) orelse return;
        const fill_type: aaa.FillType = if (rule == .nonzero) .winding else .even_odd;
        if (hard) return aaa.fillPathCenters(scratch, dev.path(), fill_type, snug, sink);
        try aaa.fillPath(scratch, dev.path(), .{ .fill = fill_type, .convex = convex, .clip = snug, .force_rle = true }, aaa.coverage(sink));
    }

    fn isPointInPath(self: *const Core, scratch: Allocator, path2d: ?*const Path2D, x: f64, y: f64, rule: FillRule) !bool {
        if (!PathBuilder.finite(.{ x, y })) return false;
        var polys = try self.devicePolygons(scratch, path2d);
        return raster.contains(&polys, rule, .{ .x = x, .y = y });
    }

    fn isPointInStroke(self: *const Core, scratch: Allocator, path2d: ?*const Path2D, x: f64, y: f64) !bool {
        if (!PathBuilder.finite(.{ x, y })) return false;
        const user = (try self.userPolygons(scratch, path2d)) orelse return false;
        const state = &self.state;
        var input = &user;
        var dashed: Polygons = .{};
        const dash = state.lineDash();
        if (dash.len > 0) {
            var total: f64 = 0;
            for (dash) |d| total += d;
            if (total > 0) {
                try stroker.dash(scratch, &user, dash, state.dash_offset, &dashed);
                input = &dashed;
            }
        }
        var outline: Polygons = .{};
        try stroker.stroke(scratch, input, .{
            .width = state.line_width,
            .cap = state.line_cap,
            .join = state.line_join,
            .miter_limit = state.miter_limit,
        }, &outline);
        outline.transform(state.transform);
        return raster.contains(&outline, .nonzero, .{ .x = x, .y = y });
    }

    // Images ---------------------------------------------------------------

    fn quality(self: *const Core) paint.Quality {
        if (!self.state.image_smoothing) return .pixelated;
        return switch (self.state.smoothing_quality) {
            .low => .low,
            .medium => .medium,
            .high => .high,
        };
    }

    fn f32From(v: f64) f32 {
        return BlinkPath.toFloat(v);
    }

    /// SkMatrix::invert for an affine matrix.
    fn invertedMatrix(m: skgeom.Matrix) ?Transform {
        if (m.kx == 0 and m.ky == 0) {
            if (m.sx == 0 or m.sy == 0) return null;
            const ix = 1 / m.sx;
            const iy = 1 / m.sy;
            return .{ .a = ix, .b = 0, .c = 0, .d = iy, .e = -m.tx * ix, .f = -m.ty * iy };
        }
        const sx: f64 = m.sx;
        const sy: f64 = m.sy;
        const kx: f64 = m.kx;
        const ky: f64 = m.ky;
        const det = sx * sy - kx * ky;
        if (det == 0 or !std.math.isFinite(det)) return null;
        const k = 1 / det;
        return .{
            .a = f32From(sy * k),
            .b = f32From(-ky * k),
            .c = f32From(-kx * k),
            .d = f32From(sx * k),
            .e = f32From((kx * m.ty - sy * m.tx) * k),
            .f = f32From((ky * m.tx - sx * m.ty) * k),
        };
    }

    pub fn drawImage(self: *Core, scratch: Allocator, snap: Snapshot, sx_: f64, sy_: f64, sw_: f64, sh_: f64, dx_: f64, dy_: f64, dw_: f64, dh_: f64, exec: *const Execution) !void {
        if (!PathBuilder.finite(.{ sx_, sy_, sw_, sh_, dx_, dy_, dw_, dh_ })) return;
        if (sw_ == 0 or sh_ == 0 or dw_ == 0 or dh_ == 0) return;
        var sx = sx_;
        var sy = sy_;
        var sw = sw_;
        var sh = sh_;
        var dx = dx_;
        var dy = dy_;
        var dw = dw_;
        var dh = dh_;
        if (sw < 0) {
            sx += sw;
            sw = -sw;
        }
        if (sh < 0) {
            sy += sh;
            sh = -sh;
        }
        if (dw < 0) {
            dx += dw;
            dw = -dw;
        }
        if (dh < 0) {
            dy += dh;
            dh = -dh;
        }
        // Clip the source rectangle to the image, and the destination with it.
        const image = &snap.bitmap;
        const iw: f64 = @floatFromInt(image.width);
        const ih: f64 = @floatFromInt(image.height);
        const kx = dw / sw;
        const ky = dh / sh;
        if (sx < 0) {
            dx -= sx * kx;
            dw += sx * kx;
            sw += sx;
            sx = 0;
        }
        if (sy < 0) {
            dy -= sy * ky;
            dh += sy * ky;
            sh += sy;
            sy = 0;
        }
        if (sx + sw > iw) {
            dw -= (sx + sw - iw) * kx;
            sw = iw - sx;
        }
        if (sy + sh > ih) {
            dh -= (sy + sh - ih) * ky;
            sh = ih - sy;
        }
        if (!(sw > 0 and sh > 0 and dw > 0 and dh > 0)) return;

        if (snap.tainted) self.tainted = true;
        if (snap.svg) |svg| return self.drawPicture(scratch, svg, .{ sx, sy, sw, sh }, .{ dx, dy, dw, dh }, exec);
        var pixels = try snap.pixelsIn(self.colorSpace(), scratch);
        if (pixels.len > 0 and pixels.ptr == self.surface.pixels.ptr) {
            // Drawing the canvas onto itself reads the pixels from before.
            pixels = try scratch.dupe(u8, pixels);
        }
        const state = &self.state;
        const t = state.transform;
        // Device -> user -> image, the way Skia gets it: the inverse of the
        // float matrix from the image's rectangle to the canvas.
        const kw = f32From(dw) / f32From(sw);
        const kh = f32From(dh) / f32From(sh);
        const placed: skgeom.Matrix = .{ .sx = kw, .sy = kh, .tx = f32From(dx) - f32From(sx) * kw, .ty = f32From(dy) - f32From(sy) * kh };
        const to_image = invertedMatrix(BlinkPath.CanvasMatrix.preConcat(state.sk_ctm, placed)) orelse return;
        var device_rect: ?[4]f64 = null;
        // Chrome draws images without antialiasing unless the transform
        // rotates or skews, or the image covers less than a device pixel.
        if (t.isAxisAligned() and @abs(dw * t.a) >= 1 and @abs(dh * t.d) >= 1) {
            const round = struct {
                fn f(v: f64) f64 {
                    return @floor(v + 0.5);
                }
            }.f;
            // The rectangle's edges round to whole pixels; the image is
            // still sampled where it lands.
            const x0 = t.a * dx + t.e;
            const x1 = t.a * (dx + dw) + t.e;
            const y0 = t.d * dy + t.f;
            const y1 = t.d * (dy + dh) + t.f;
            device_rect = .{ round(@min(x0, x1)), round(@min(y0, y1)), round(@max(x0, x1)), round(@max(y0, y1)) };
        }
        const hard = if (state.clip) |c| !c.soft else true;
        const src: paint.Source = .{
            .image = try (paint.ImageSource{
                .image = .{ .width = image.width, .height = image.height, .pixels = pixels },
                .inverse = to_image,
                .tile_x = .clamp,
                .tile_y = .clamp,
                .smooth = state.image_smoothing,
                // An image's paint has its alpha in 8 bits.
                .alpha = @as(f32, @floatFromInt(style_color.toByte(@floatCast(state.global_alpha)))) * (1.0 / 255.0),
                .sprite = hard and to_image.isWholeMove(),
            }).withQuality(scratch, self.quality(), .legacy),
        };
        self.noteEffects(exec);
        if (device_rect) |r| {
            if (!(r[2] > r[0] and r[3] > r[1])) return;
            var path: Path = .{};
            try path.rect(scratch, .{}, r[0], r[1], r[2] - r[0], r[3] - r[1]);
            var polys: Polygons = .{};
            try path.flatten(scratch, .{}, tolerance, &polys);
            return self.paintDraw(scratch, &.{ .shape = .{ .shape = .of(&polys, .nonzero, false), .shadow = try self.rectShape(scratch, dx, dy, dw, dh), .src = src, .translucent = self.hasShadow() and !snap.isOpaque() } });
        }
        try self.paintDraw(scratch, &.{ .shape = .{ .shape = try self.rectShape(scratch, dx, dy, dw, dh), .src = src, .translucent = self.hasShadow() and !snap.isOpaque() } });
    }

    /// Plays an SVG image back onto the canvas (SVGImage::DrawInternal):
    /// clipped to whole pixels around `d`, the transform taking `s` to it.
    /// Anything but a plain draw takes a layer first.
    fn drawPicture(self: *Core, scratch: Allocator, svg: *const SvgImage, s: [4]f64, d: [4]f64, exec: *const Execution) !void {
        if (self.surface.ensure(self.allocator) == null) return;
        const state = &self.state;
        const alpha = style_color.toByte(@floatCast(state.global_alpha));
        const direct = state.op == .@"source-over" and alpha == 255 and std.mem.eql(u8, state.filter.get(), "none");
        if (direct and self.hasShadow()) try self.playPicture(scratch, svg, s, d, .shadow, exec);
        try self.playPicture(scratch, svg, s, d, if (direct) .straight else .layer, exec);
    }

    fn playPicture(self: *Core, scratch: Allocator, svg: *const SvgImage, s: [4]f64, d: [4]f64, how: enum { straight, layer, shadow }, exec: *const Execution) !void {
        const state = &self.state;
        const plain = how == .straight;
        var inner = try self.beginGroup(scratch);
        inner.state = .{ .transform = state.transform, .sk_ctm = state.sk_ctm };
        inner.system_colors = .document;
        if (plain) {
            inner.surface = self.surface;
            if (state.clip) |c| {
                // One for the state, one so that it isn't freed from there.
                c.refs += 2;
                inner.state.clip = c;
            }
        }
        defer if (plain) if (state.clip) |c| {
            releaseClip(scratch, inner.state.clip);
            c.refs -= 1;
        };
        var bounds: BlinkPath = .{};
        const left = @floor(f32From(d[0]));
        const top = @floor(f32From(d[1]));
        try bounds.rect(scratch, left, top, @ceil(f32From(d[0]) + f32From(d[2])) - left, @ceil(f32From(d[1]) + f32From(d[3])) - top);
        try inner.clipTo(scratch, &bounds, .nonzero, true);
        // SkMatrix::RectToRect, of edges.
        const kw = (f32From(d[0]) + f32From(d[2]) - f32From(d[0])) / (f32From(s[0]) + f32From(s[2]) - f32From(s[0]));
        const kh = (f32From(d[1]) + f32From(d[3]) - f32From(d[1])) / (f32From(s[1]) + f32From(s[3]) - f32From(s[1]));
        try inner.transformBy(kw, 0, 0, kh, f32From(d[0]) - f32From(s[0]) * kw, f32From(d[1]) - f32From(s[1]) * kh);
        try svg.paint(&inner, exec);
        if (plain) return;

        self.noteEffects(exec);
        const layer = &inner.surface;
        var path: Path = .{};
        try path.rect(scratch, .{}, 0, 0, @floatFromInt(layer.width), @floatFromInt(layer.height));
        var polys: Polygons = .{};
        try path.flatten(scratch, .{}, tolerance, &polys);
        const draw: Draw = .{ .shape = .{ .shape = .of(&polys, .nonzero, false), .src = .{ .image = .{
            .image = .{ .width = layer.width, .height = layer.height, .pixels = layer.pixels },
            .inverse = .{},
            .tile_x = .decal,
            .tile_y = .decal,
            .smooth = false,
            .alpha = @as(f32, @floatFromInt(style_color.toByte(@floatCast(state.global_alpha)))) * (1.0 / 255.0),
            .sprite = true,
        } }, .translucent = self.hasShadow() } };
        try if (how == .shadow) self.shadowPass(scratch, &draw, &.{}) else self.paintDraw(scratch, &draw);
    }

    /// A core that draws on a clear layer the size of the canvas, everything
    /// it allocates in `arena`.
    pub fn beginGroup(self: *const Core, arena: Allocator) !Core {
        var group = self.*;
        group.allocator = arena;
        group.stack = .empty;
        group.path = .{};
        group.state.clip = null;
        group.state.global_alpha = 1;
        const layer = &group.surface;
        layer.format = .rgba8;
        layer.opaque_ = false;
        layer.pixels = try arena.alloc(u8, @as(usize, layer.width) * layer.height * 4);
        @memset(layer.pixels, 0);
        return group;
    }

    /// Puts the layer on the canvas through the clip, `opacity` strong.
    pub fn endGroup(self: *Core, group: *const Core, opacity: f64) !void {
        const alpha = style_color.toByte(@floatCast(opacity));
        const mask = try group.allocator.alloc(u8, self.surface.width);
        for (0..self.surface.height) |y| {
            if (self.clipRow(y)) |row| {
                for (mask, row) |*m, c| m.* = paint.mulDiv255Round(c, alpha);
            } else @memset(mask, alpha);
            paint.compositeLayerSpan(self.surface.row(y), self.surface.format, group.surface.row(y), .rgba8, mask, .@"source-over", true, self.surface.opaque_);
        }
    }

    /// The space of image data asked for without one.
    fn dataSpace(self: *const Core) ImageData.ColorSpace {
        return if (self.isP3()) .@"display-p3" else .srgb;
    }

    fn getImageData(self: *const Core, sx_: i32, sy_: i32, sw_: i32, sh_: i32, settings_: ?ImageData.ConstructorSettings, exec: *Execution) !*ImageData {
        // Web IDL converts the settings before the body runs.
        const settings = try ImageData.checkSettings(settings_, self.dataSpace(), exec);
        if (sw_ == 0) return exec.js.fail(error.IndexSizeError, "The source width is 0.", .{});
        if (sh_ == 0) return exec.js.fail(error.IndexSizeError, "The source height is 0.", .{});
        if (self.tainted) return exec.js.fail(error.SecurityError, "The canvas has been tainted by cross-origin data.", .{});
        var sx: i64 = sx_;
        var sy: i64 = sy_;
        var sw: i64 = sw_;
        var sh: i64 = sh_;
        if (sw < 0) {
            sx += sw;
            sw = -sw;
        }
        if (sh < 0) {
            sy += sh;
            sh = -sh;
        }
        const image_data = try ImageData.create(@intCast(sw), @intCast(sh), settings, exec) orelse {
            return exec.js.fail(error.RangeError, "Out of memory at ImageData creation", .{});
        };
        const to: image_codec.ColorSpace = if (image_data._color_space == .@"display-p3") .display_p3 else .srgb;
        switch (image_data._data) {
            .@"rgba-unorm8" => |d| self.surface.read(u8, sx, sy, @intCast(sw), @intCast(sh), self.colorSpace(), to, d.local(exec.js.local.?).slice()),
            .@"rgba-float16" => |d| self.surface.read(f16, sx, sy, @intCast(sw), @intCast(sh), self.colorSpace(), to, d.local(exec.js.local.?).slice()),
        }
        return image_data;
    }

    fn putImageData(self: *Core, image_data: *ImageData, dx: i32, dy: i32, dirty: ?[4]i32, exec: *const Execution) !void {
        const iw: i64 = image_data._width;
        const ih: i64 = image_data._height;
        const local = exec.js.local.?;
        const len = switch (image_data._data) {
            inline else => |d| d.local(local).slice().len,
        };
        if (len < iw * ih * 4) return error.InvalidStateError;
        var x: i64 = 0;
        var y: i64 = 0;
        var w: i64 = iw;
        var h: i64 = ih;
        if (dirty) |d| {
            x = d[0];
            y = d[1];
            w = d[2];
            h = d[3];
            if (w < 0) {
                x += w;
                w = -w;
            }
            if (h < 0) {
                y += h;
                h = -h;
            }
            if (x < 0) {
                w += x;
                x = 0;
            }
            if (y < 0) {
                h += y;
                y = 0;
            }
            if (x + w > iw) w = iw - x;
            if (y + h > ih) h = ih - y;
            if (w <= 0 or h <= 0) return;
        }
        const from: image_codec.ColorSpace = if (image_data._color_space == .@"display-p3") .display_p3 else .srgb;
        const to_x = @as(i64, dx) + x;
        const to_y = @as(i64, dy) + y;
        switch (image_data._data) {
            .@"rgba-unorm8" => |d| self.surface.write(self.allocator, u8, d.local(local).slice(), @intCast(iw), from, self.colorSpace(), @intCast(x), @intCast(y), @intCast(w), @intCast(h), to_x, to_y),
            .@"rgba-float16" => |d| self.surface.write(self.allocator, f16, d.local(local).slice(), @intCast(iw), from, self.colorSpace(), @intCast(x), @intCast(y), @intCast(w), @intCast(h), to_x, to_y),
        }
    }

    // Text -----------------------------------------------------------------

    pub fn layoutText(self: *const Core, scratch: Allocator, value: []const u8) !text.Run {
        const state = &self.state;
        const families = text.familiesOf(state.fontString());
        return text.layout(scratch, lp.io, value, state.font, families, .{
            .letter_spacing = state.letter_gap.px(lp.io, state.font, families),
            .word_spacing = state.word_gap.px(lp.io, state.font, families),
            .kerning = state.font_kerning != .none,
            .kern_spaces = state.font_kerning == .normal or state.text_rendering == .geometricPrecision or state.text_rendering == .optimizeLegibility,
            .caps = state.font_variant_caps,
            .rtl = self.isRtl(),
        });
    }

    fn isRtl(self: *const Core) bool {
        return self.state.direction == .rtl;
    }

    /// Where the run starts relative to the x passed in, for textAlign.
    fn alignOffset(self: *const Core, width: f64) f64 {
        const rtl = self.isRtl();
        return switch (self.state.text_align) {
            .left => 0,
            .right => -width,
            .center => -width / 2,
            .start => if (rtl) -width else 0,
            .end => if (rtl) 0 else -width,
        };
    }

    /// How far the textBaseline line sits above the alphabetic baseline.
    fn baselineShift(self: *const Core, run: *const text.Run) f64 {
        return switch (self.state.text_baseline) {
            .alphabetic => 0,
            .top => run.em_ascent,
            .hanging => run.ascent * 0.8,
            .middle => (run.em_ascent - run.em_descent) / 2,
            .ideographic => -run.descent,
            .bottom => -run.em_descent,
        };
    }

    fn measureText(self: *const Core, scratch: Allocator, value: []const u8) !TextMetrics.Values {
        var run = try self.layoutText(scratch, value);
        const ink = text.inkBounds(&run);
        const ax = self.alignOffset(run.width);
        const base = self.baselineShift(&run);
        return .{
            .width = run.width,
            .actual_left = -(ax + ink.left),
            .actual_right = ax + ink.right,
            .actual_ascent = ink.ascent - base,
            .actual_descent = ink.descent + base,
            .font_ascent = run.ascent - base,
            .font_descent = run.descent + base,
            .hanging = run.ascent * 0.8 - base,
            .alphabetic = -base,
            .ideographic = -run.descent - base,
        };
    }

    pub fn drawText(self: *Core, scratch: Allocator, value: []const u8, x: f64, y: f64, max_width: ?f64, comptime mode: enum { fill, stroke }, exec: *const Execution) !void {
        if (!PathBuilder.finite(.{ x, y })) return;
        if (max_width) |mw| {
            if (!(mw > 0)) return;
        }
        var run = try self.layoutText(scratch, value);
        if (run.estimated) {
            // No font to draw with.
            exec.page.status.noteUnsupported(.canvas2d);
            return;
        }
        var x_scale: f64 = 1;
        if (max_width) |mw| {
            if (run.width > mw) x_scale = mw / run.width;
        }
        const ox = x + self.alignOffset(run.width) * x_scale;
        const oy = y + self.baselineShift(&run);
        var path: Path = .{};
        switch (mode) {
            .fill => {
                if (try self.drawGlyphMasks(scratch, &run, ox, oy, x_scale, &self.state.fill_style, null, exec)) return;
                const t = self.state.transform.multiply(.translate(ox, oy));
                try text.appendOutlines(&run, scratch, &path, t, x_scale);
                var polys: Polygons = .{};
                try path.flatten(scratch, .{}, tolerance, &polys);
                try self.fillWith(scratch, .of(&polys, .nonzero, false), &self.state.fill_style, exec);
            },
            .stroke => {
                if (self.state.transform.invert() == null) return;
                if (self.textFrame()) |frame| {
                    if (try self.drawGlyphMasks(scratch, &run, ox, oy, x_scale, &self.state.stroke_style, frame, exec)) return;
                }
                try text.appendOutlines(&run, scratch, &path, .translate(ox, oy), x_scale);
                const scale = self.state.transform.maxScale();
                var polys: Polygons = .{};
                try path.flatten(scratch, .{}, if (scale > 0) tolerance / scale else tolerance, &polys);
                try self.strokeUser(scratch, &polys, exec);
            },
        }
    }

    /// Text as Chrome's software canvas draws it: each glyph's mask
    /// (glyph_mask.zig) blitted at its whole-pixel position, after the
    /// shadow's masks. False where Chrome draws text some other way, which
    /// the polygon fill stands in for: as paths (past 256px), or in a font
    /// skrifa has no outlines for.
    fn drawGlyphMasks(self: *Core, scratch: Allocator, run: *const text.Run, ox: f64, oy: f64, x_scale: f64, style: *const Style, frame: ?skstroke.Style, exec: *const Execution) !bool {
        const state = &self.state;
        // Blink draws a squeezed run (maxWidth) at its origin, the canvas
        // moved there and scaled.
        var device = state.sk_ctm;
        var origin: skgeom.Point = .{ .x = @floatCast(ox), .y = @floatCast(oy) };
        if (x_scale != 1) {
            device = BlinkPath.CanvasMatrix.preTranslate(device, origin.x, origin.y).preScale(@floatCast(x_scale), 1);
            origin = .{ .x = 0, .y = 0 };
        }
        for (run.glyphs.items) |g| {
            if (text.isBitmapOnly(g.font)) continue;
            if (g.font.hinted == null) return false;
            if (glyph_mask.Strike.drawsAsPath(device, g.size, glyphSkew(g))) return false;
        }
        self.noteEffects(exec);
        // The gamma correction for the paint's luminance (mid gray for
        // anything but a color).
        const class: u3 = switch (style.*) {
            .color => |c| glyph_mask.luminanceClass(c.r8(), c.g8(), c.b8()),
            else => glyph_mask.gray_class,
        };
        const lut = glyph_mask.gammaTable(class);
        try self.paintDraw(scratch, &.{ .text = .{
            .run = run,
            .device = device,
            .origin = origin,
            .frame = frame,
            .src = try self.source(scratch, style),
            .lut = &lut,
        } });
        return true;
    }

    /// strokeText's stroke, as the paint carries it to the glyph scaler
    /// (its frame). Null under a line dash, a path effect the polygon
    /// stroke stands in for.
    fn textFrame(self: *const Core) ?skstroke.Style {
        if (self.state.dashes() != null) return null;
        return self.state.strokeStyle(null);
    }

    /// The text's shadow, as the draw looper paints it: the run drawn
    /// with the canvas matrix moved by the offset, each glyph's mask
    /// blurred on its own (or, unblurred, corrected for the shadow's
    /// color), in the shadow color times the source's alpha.
    fn glyphShadow(self: *Core, scratch: Allocator, t: *const Draw.Text, src: *const paint.Source) !void {
        const state = &self.state;
        const device = BlinkPath.CanvasMatrix.postTranslate(t.device, @floatCast(state.shadow_offset_x), @floatCast(state.shadow_offset_y));
        const c = &state.shadow_color;
        var lut: [256]u8 = undefined;
        const finish: glyph_mask.Finish = if (state.shadow_blur > 0) .{
            .blur = blur.Plan.init(@as(f32, @floatCast(state.shadow_blur * 0.5))),
        } else blk: {
            lut = glyph_mask.gammaTable(if (src.* == .solid) glyph_mask.luminanceClass(c.r8(), c.g8(), c.b8()) else glyph_mask.gray_class);
            break :blk .{ .gamma = &lut };
        };
        var sink: GlyphShadowSink = .{
            .core = self,
            .src = src,
            .shadow = self.shadowPaint(src),
            .buf = try scratch.alloc(u8, self.surface.width),
        };
        try self.blitGlyphs(scratch, t, device, finish, &sink);
    }

    /// Each glyph's mask under `device`, the run starting at its origin, cut
    /// to the clip's bounds and blitted into `sink` row by row
    /// (SkDraw::paintMasks).
    fn blitGlyphs(self: *const Core, scratch: Allocator, t: *const Draw.Text, device: skgeom.Matrix, finish: glyph_mask.Finish, sink: anytype) !void {
        const run = t.run;
        const origin = t.origin;
        // SkMatrix::preTranslate (positionMatrix in drawForBitmapDevice).
        var position = device;
        position.tx += device.sx * origin.x + device.kx * origin.y;
        position.ty += device.ky * origin.x + device.sy * origin.y;
        const bounds = self.clipBounds(self.area(), true)[0];
        for (run.glyphs.items) |g| {
            if (text.isBitmapOnly(g.font)) continue;
            const face = g.font.hinted orelse continue;
            var strike = glyph_mask.Strike.init(device, g.size, glyphSkew(g)) orelse continue;
            if (g.unhinted) strike.hinted = false;
            const placed = strike.place(position, .{ .x = @floatCast(g.x), .y = @floatCast(g.y) }) orelse continue;
            const glyph = (try glyph_mask.make(scratch, &strike, face, g.id, placed.sub, frameOf(g, t.frame), finish)) orelse continue;
            defer scratch.free(glyph.alpha);
            const gx = placed.x + glyph.left;
            const gy = placed.y + glyph.top;
            const gw: i32 = @intCast(glyph.width);
            const gh: i32 = @intCast(glyph.height);
            const x0 = @max(gx, bounds.left);
            const x1 = @min(gx + gw, bounds.right);
            const y0 = @max(gy, bounds.top);
            const y1 = @min(gy + gh, bounds.bottom);
            if (x0 >= x1 or y0 >= y1) continue;
            var y = y0;
            while (y < y1) : (y += 1) {
                const start = @as(usize, @intCast(y - gy)) * glyph.width + @as(usize, @intCast(x0 - gx));
                sink.blitMaskRow(x0, y, glyph.alpha[start..][0..@intCast(x1 - x0)]);
            }
        }
    }

    /// Color bitmap glyphs (emoji): each one's image as Chrome's glyph cache
    /// makes it, drawn as a sprite with the fill's alpha.
    fn drawColorGlyphs(self: *Core, scratch: Allocator, d: *const Draw.Text, src_: *const paint.Source, is_shadow: bool) !void {
        const run = d.run;
        const m2 = d.device;
        const t: Transform = .{ .a = m2.sx, .b = m2.ky, .c = m2.kx, .d = m2.sy, .e = m2.tx, .f = m2.ty };
        const alpha: f32 = switch (src_.*) {
            .solid => |*c| @as(f32, @floatFromInt(c.pm[3])) / 255,
            else => @floatCast(self.state.global_alpha),
        };
        for (run.glyphs.items) |g| {
            if (!text.isBitmapOnly(g.font)) continue;
            const size = g.scale * @as(f64, @floatFromInt(g.font.units_per_em));
            const glyph_bitmap = g.font.colorBitmap(g.id, size) orelse continue;
            if (glyph_bitmap.ppem == 0) continue;
            const k = f32From(size / @as(f64, @floatFromInt(glyph_bitmap.ppem)));
            const origin = t.apply(.{ .x = d.origin.x + g.x, .y = d.origin.y });
            if (!(@abs(origin.x) < 1e7 and @abs(origin.y) < 1e7)) continue;
            // Skia positions axis-aligned text to a quarter pixel across
            // (rounded with an eighth's bias), to whole pixels otherwise.
            var whole_x = @floor(origin.x + 0.5);
            var sub_x: f64 = 0;
            if (!g.whole and t.b == 0 and t.c == 0) {
                const px = origin.x + 0.125;
                whole_x = @floor(px);
                sub_x = @floor((px - whole_x) * 4) / 4;
            }
            const whole_y = @floor(origin.y + 0.5);
            const skew = glyphSkew(g);
            const m: [4]f64 = .{ t.a * k, t.b * k, (t.c + t.a * skew) * k, (t.d + t.b * skew) * k };
            const img = try bitmap_glyph.render(scratch, scratch, glyph_bitmap, m, sub_x) orelse continue;
            const gx = whole_x + @as(f64, @floatFromInt(img.left));
            const gy = whole_y + @as(f64, @floatFromInt(img.top));
            const src: paint.Source = .{ .image = .{
                .image = .{ .width = img.width, .height = img.height, .pixels = img.pixels },
                .inverse = .translate(-gx, -gy),
                .tile_x = .decal,
                .tile_y = .decal,
                .smooth = false,
                .alpha = alpha,
            } };
            var path: Path = .{};
            try path.rect(scratch, .{}, gx, gy, @floatFromInt(img.width), @floatFromInt(img.height));
            var polys: Polygons = .{};
            try path.flatten(scratch, .{}, tolerance, &polys);
            const shape: Shape = .of(&polys, .nonzero, false);
            if (is_shadow) try self.drawShadow(scratch, shape, &src) else try self.drawPolygons(scratch, shape, &src);
        }
    }
};

const BoundedSink = struct {
    surface: *Surface,
    src: *const paint.Source,
    op: paint.Op,
    clip: ?[]const u8,
    buf: []u8,
    /// The blitter Skia would pick, when it is a legacy one.
    legacy: ?paint.Legacy = null,
    /// Whether the clip is anti-aliased (a hard one is all rectangle).
    soft: bool = false,

    pub fn row(self: *BoundedSink, y: i32, x0: i32, coverage: []const f32) void {
        const n = coverage.len;
        const out = self.buf[0..n];
        for (coverage, out) |c, *o| o.* = raster.coverageAlpha(c);
        self.clipRow(x0, y, out);
        const pixels = self.span(x0, y, @intCast(n));
        paint.compositeSpan(pixels, self.surface.format, y, x0, out, self.src, self.op, self.surface.opaque_);
    }

    // Skia's blits (aaa.fillPath), each blended as Chrome's blitter
    // blends that kind of blit: Skia's legacy blitters for a solid color
    // under source-over, else the coverage composited per pixel.

    pub fn blitH(self: *BoundedSink, x: i32, y: i32, w: i32) void {
        if (self.legacy) |l| {
            if (!self.soft) return l.full(self.span(x, y, w));
        }
        self.covered(x, y, w, 255);
    }

    pub fn blitAntiRun(self: *BoundedSink, x: i32, y: i32, w: i32, alpha: u8) void {
        if (alpha == 0) return;
        if (self.legacy) |l| {
            if (!self.soft) return l.antiRun(self.span(x, y, w), alpha);
        }
        self.covered(x, y, w, alpha);
    }

    pub fn blitAntiRow(self: *BoundedSink, x: i32, y: i32, alphas: []const u8) void {
        if (self.legacy) |l| {
            if (!self.soft) {
                const px = self.span(x, y, @intCast(alphas.len));
                for (alphas, 0..) |a, i| l.antiRun(px[i * 4 ..][0..4], a);
                return;
            }
        }
        self.coveredRow(x, y, alphas);
    }

    pub fn blitV(self: *BoundedSink, x: i32, y: i32, h: i32, alpha: u8) void {
        var i: i32 = 0;
        while (i < h) : (i += 1) {
            if (self.legacy) |l| {
                const px = self.span(x, y + i, 1)[0..4];
                l.column(px, self.clipped(x, y + i, alpha));
                self.keepOpaque(px);
            } else {
                self.covered(x, y + i, 1, alpha);
            }
        }
    }

    pub fn blitRect(self: *BoundedSink, x: i32, y: i32, w: i32, h: i32) void {
        var i: i32 = 0;
        while (i < h) : (i += 1) self.blitH(x, y + i, w);
    }

    pub fn blitAntiH2(self: *BoundedSink, x: i32, y: i32, a0: u8, a1: u8) void {
        if (self.legacy) |l| {
            if (!self.soft) {
                const px = self.span(x, y, 2);
                l.anti2(px[0..4], a0);
                l.anti2(px[4..8], a1);
                return;
            }
        }
        self.coveredRow(x, y, &.{ a0, a1 });
    }

    /// blitAntiV2: two pixels one above the other (a hairline's).
    pub fn blitAntiV2(self: *BoundedSink, x: i32, y: i32, a0: u8, a1: u8) void {
        if (self.legacy) |l| {
            if (!self.soft) {
                l.anti2(self.span(x, y, 1)[0..4], a0);
                l.anti2(self.span(x, y + 1, 1)[0..4], a1);
                return;
            }
        }
        self.coveredRow(x, y, &.{a0});
        self.coveredRow(x, y + 1, &.{a1});
    }

    pub fn blitMaskRow(self: *BoundedSink, x: i32, y: i32, alphas: []const u8) void {
        if (self.legacy) |l| {
            const out = self.buf[0..alphas.len];
            @memcpy(out, alphas);
            self.clipRow(x, y, out);
            const px = self.span(x, y, @intCast(alphas.len));
            l.maskRow(px, out);
            self.keepOpaque(px);
            return;
        }
        self.coveredRow(x, y, alphas);
    }

    fn span(self: *BoundedSink, x: i32, y: i32, w: i32) []u8 {
        const ux: usize = @intCast(x - self.surface.x0);
        const step = self.surface.format.bytes();
        return self.surface.row(@intCast(y - self.surface.y0))[ux * step ..][0 .. @as(usize, @intCast(w)) * step];
    }

    fn keepOpaque(self: *BoundedSink, px: []u8) void {
        if (!self.surface.opaque_) return;
        var i: usize = 3;
        while (i < px.len) : (i += 4) px[i] = 255;
    }

    /// An alpha through the clip (SkAAClipBlitter; a hard clip is 255
    /// wherever a blit reaches).
    fn clipped(self: *const BoundedSink, x: i32, y: i32, alpha: u8) u8 {
        const mask = self.clip orelse return alpha;
        const i = @as(usize, @intCast(y)) * self.surface.width + @as(usize, @intCast(x));
        return paint.mulDiv255Round(alpha, mask[i]);
    }

    fn clipRow(self: *const BoundedSink, x: i32, y: i32, out: []u8) void {
        const mask = self.clip orelse return;
        const m = mask[@as(usize, @intCast(y)) * self.surface.width + @as(usize, @intCast(x)) ..][0..out.len];
        for (out, m) |*o, mv| o.* = paint.mulDiv255Round(o.*, mv);
    }

    fn covered(self: *BoundedSink, x: i32, y: i32, w: i32, alpha: u8) void {
        const out = self.buf[0..@intCast(w)];
        @memset(out, alpha);
        self.blend(x, y, out);
    }

    fn coveredRow(self: *BoundedSink, x: i32, y: i32, alphas: []const u8) void {
        const out = self.buf[0..alphas.len];
        @memcpy(out, alphas);
        self.blend(x, y, out);
    }

    /// Coverage through the clip, composited (or, for a legacy blitter
    /// behind an anti-aliased clip, blitAntiH's arithmetic).
    fn blend(self: *BoundedSink, x0: i32, y: i32, out: []u8) void {
        self.clipRow(x0, y, out);
        const px = self.span(x0, y, @intCast(out.len));
        if (self.legacy) |l| {
            for (out, 0..) |a, i| l.antiRun(px[i * 4 ..][0..4], a);
            self.keepOpaque(px);
            return;
        }
        paint.compositeSpan(px, self.surface.format, y, x0, out, self.src, self.op, self.surface.opaque_);
    }
};

/// A blit into a coverage mask: source-over, as an A8 layer takes it.
fn maskBlit(m: *u8, alpha: u8) void {
    m.* +|= paint.mulDiv255Round(alpha, 255 - m.*);
}

/// A mask whose (0, 0) is at (-origin, -origin) on the canvas.
/// Coverage into a mask whose first pixel is (x0, y0).
const OffsetMaskSink = struct {
    mask: []u8,
    width: usize,
    x0: i32,
    y0: i32,

    pub fn row(self: *OffsetMaskSink, y: i32, x0: i32, coverage: []const f32) void {
        const start = @as(usize, @intCast(y - self.y0)) * self.width + @as(usize, @intCast(x0 - self.x0));
        for (coverage, self.mask[start..][0..coverage.len]) |c, *m| m.* = raster.coverageAlpha(c);
    }

    pub fn blitRun(self: *OffsetMaskSink, x: i32, y: i32, w: i32, alpha: u8) void {
        const start = @as(usize, @intCast(y - self.y0)) * self.width + @as(usize, @intCast(x - self.x0));
        for (self.mask[start..][0..@intCast(w)]) |*m| maskBlit(m, alpha);
    }

    pub fn blitRow(self: *OffsetMaskSink, x: i32, y: i32, alphas: []const u8) void {
        const start = @as(usize, @intCast(y - self.y0)) * self.width + @as(usize, @intCast(x - self.x0));
        for (self.mask[start..][0..alphas.len], alphas) |*m, a| maskBlit(m, a);
    }
};

/// How a glyph is thickened: strokeText's stroke, and the fake bold.
fn frameOf(g: text.Glyph, stroke: ?skstroke.Style) ?skstroke.Style {
    if (g.synthetic_bold) return glyph_mask.boldFrame(stroke, g.size);
    return stroke;
}

/// Skia's fake italic for a glyph (SkFont::setSkewX(-1/4)).
fn glyphSkew(g: text.Glyph) f32 {
    return if (g.synthetic_italic) -0.25 else 0;
}

/// A text shadow's masks onto the bitmap, as drawShadow blends a shape's:
/// a solid color's shadow through the legacy blitter, a gradient's in the
/// raster pipeline, any other source's alpha sampled per pixel.
const GlyphShadowSink = struct {
    core: *Core,
    /// The draw's own source.
    src: *const paint.Source,
    shadow: Core.ShadowPaint,
    buf: []u8,

    pub fn blitMaskRow(self: *GlyphShadowSink, x: i32, y: i32, alphas: []const u8) void {
        const surface = &self.core.surface;
        const out = self.buf[0..alphas.len];
        @memcpy(out, alphas);
        const ux: usize = @intCast(x);
        const step = surface.format.bytes();
        const px = surface.row(@intCast(y))[ux * step ..][0 .. out.len * step];
        self.shadow.blend(self.core, self.src, px, surface.format, ux, y, out, self.core.state.op, .mask);
    }
};

/// Past this, a shadow's mask (the canvas and the blur's reach) isn't drawn.
const max_shadow_pixels = 64 * 1024 * 1024;

const MaskSink = struct {
    mask: []u8,
    width: u32,

    pub fn row(self: *MaskSink, y: i32, x0: i32, coverage: []const f32) void {
        const start = @as(usize, @intCast(y)) * self.width + @as(usize, @intCast(x0));
        for (coverage, self.mask[start..][0..coverage.len]) |c, *m| m.* = raster.coverageAlpha(c);
    }

    pub fn blitRun(self: *MaskSink, x: i32, y: i32, w: i32, alpha: u8) void {
        const start = @as(usize, @intCast(y)) * self.width + @as(usize, @intCast(x));
        for (self.mask[start..][0..@intCast(w)]) |*m| maskBlit(m, alpha);
    }

    pub fn blitRow(self: *MaskSink, x: i32, y: i32, alphas: []const u8) void {
        const start = @as(usize, @intCast(y)) * self.width + @as(usize, @intCast(x));
        for (self.mask[start..][0..alphas.len], alphas) |*m, a| maskBlit(m, a);
    }
};

/// The JS-facing methods of a 2D context type with a `_core: Core` field.
pub fn Methods(comptime Ctx: type) type {
    return struct {
        // Attributes -------------------------------------------------------

        pub fn getFillStyle(self: *const Ctx, exec: *const Execution) !StyleOutput {
            return self._core.getStyle(.fill, exec);
        }
        pub fn setFillStyle(self: *Ctx, value: StyleInput) void {
            if (comptime lp.build_config.api_trace) traceStyle("fill", value);
            self._core.setStyle(.fill, value);
        }
        pub fn getStrokeStyle(self: *const Ctx, exec: *const Execution) !StyleOutput {
            return self._core.getStyle(.stroke, exec);
        }
        pub fn setStrokeStyle(self: *Ctx, value: StyleInput) void {
            if (comptime lp.build_config.api_trace) traceStyle("stroke", value);
            self._core.setStyle(.stroke, value);
        }

        pub fn getGlobalAlpha(self: *const Ctx) f64 {
            return self._core.state.global_alpha;
        }
        pub fn setGlobalAlpha(self: *Ctx, value: f64) void {
            if (!(value >= 0 and value <= 1)) return;
            self._core.state.global_alpha = value;
        }

        pub fn getGlobalCompositeOperation(self: *const Ctx) []const u8 {
            return @tagName(self._core.state.op);
        }
        pub fn setGlobalCompositeOperation(self: *Ctx, value: []const u8) void {
            self._core.state.op = paint.Op.parse(value) orelse return;
        }

        pub fn getImageSmoothingEnabled(self: *const Ctx) bool {
            return self._core.state.image_smoothing;
        }
        pub fn setImageSmoothingEnabled(self: *Ctx, value: bool) void {
            self._core.state.image_smoothing = value;
        }
        pub fn getImageSmoothingQuality(self: *const Ctx) []const u8 {
            return @tagName(self._core.state.smoothing_quality);
        }
        pub fn setImageSmoothingQuality(self: *Ctx, value: []const u8) void {
            self._core.state.smoothing_quality = std.meta.stringToEnum(SmoothingQuality, value) orelse return;
        }

        pub fn getLineWidth(self: *const Ctx) f64 {
            return self._core.state.line_width;
        }
        pub fn setLineWidth(self: *Ctx, value: f64) void {
            if (!(value > 0) or std.math.isInf(value)) return;
            self._core.state.line_width = value;
        }
        pub fn getLineCap(self: *const Ctx) []const u8 {
            return @tagName(self._core.state.line_cap);
        }
        pub fn setLineCap(self: *Ctx, value: []const u8) void {
            self._core.state.line_cap = std.meta.stringToEnum(stroker.Cap, value) orelse return;
        }
        pub fn getLineJoin(self: *const Ctx) []const u8 {
            return @tagName(self._core.state.line_join);
        }
        pub fn setLineJoin(self: *Ctx, value: []const u8) void {
            self._core.state.line_join = std.meta.stringToEnum(stroker.Join, value) orelse return;
        }
        pub fn getMiterLimit(self: *const Ctx) f64 {
            return self._core.state.miter_limit;
        }
        pub fn setMiterLimit(self: *Ctx, value: f64) void {
            if (!(value > 0) or std.math.isInf(value)) return;
            self._core.state.miter_limit = value;
        }
        pub fn getLineDashOffset(self: *const Ctx) f64 {
            return self._core.state.dash_offset;
        }
        pub fn setLineDashOffset(self: *Ctx, value: f64) void {
            if (!std.math.isFinite(value)) return;
            self._core.state.dash_offset = value;
        }
        pub fn setLineDash(self: *Ctx, segments: []const f64, exec: *const Execution) !void {
            return self._core.setLineDash(segments, exec);
        }
        pub fn getLineDash(self: *const Ctx) []const f64 {
            return self._core.state.lineDash();
        }

        pub fn getShadowBlur(self: *const Ctx) f64 {
            return self._core.state.shadow_blur;
        }
        pub fn setShadowBlur(self: *Ctx, value: f64) void {
            if (!(value >= 0) or std.math.isInf(value)) return;
            self._core.state.shadow_blur = value;
        }
        pub fn getShadowOffsetX(self: *const Ctx) f64 {
            return self._core.state.shadow_offset_x;
        }
        pub fn setShadowOffsetX(self: *Ctx, value: f64) void {
            if (!std.math.isFinite(value)) return;
            self._core.state.shadow_offset_x = value;
        }
        pub fn getShadowOffsetY(self: *const Ctx) f64 {
            return self._core.state.shadow_offset_y;
        }
        pub fn setShadowOffsetY(self: *Ctx, value: f64) void {
            if (!std.math.isFinite(value)) return;
            self._core.state.shadow_offset_y = value;
        }
        pub fn getShadowColor(self: *const Ctx, exec: *const Execution) ![]const u8 {
            var w = std.Io.Writer.Allocating.init(exec.local_arena);
            try self._core.state.shadow_color.format(&w.writer);
            return w.written();
        }
        pub fn setShadowColor(self: *Ctx, value: []const u8) void {
            self._core.state.shadow_color = style_color.parseIn(value, .black, self._core.system_colors) orelse return;
        }
        pub fn getFilter(self: *const Ctx) []const u8 {
            return self._core.state.filter.get();
        }
        pub fn setFilter(self: *Ctx, value: []const u8, exec: *const Execution) void {
            _ = filters.parse(exec.local_arena, value, self._core.state.font.size) catch return;
            _ = self._core.state.filter.set(value);
        }

        pub fn getFont(self: *const Ctx, exec: *const Execution) ![]const u8 {
            const state = &self._core.state;
            const font = state.fontString();
            if (state.font_variant_caps != .@"small-caps") return font;
            // After the style and weight, before the size.
            const px = std.mem.indexOf(u8, font, "px ") orelse return font;
            const at = if (std.mem.lastIndexOfScalar(u8, font[0..px], ' ')) |i| i + 1 else 0;
            return std.mem.concat(exec.local_arena, u8, &.{ font[0..at], "small-caps ", font[at..] });
        }
        pub fn setFont(self: *Ctx, value: []const u8, exec: *const Execution) !void {
            return self._core.setFont(value, exec);
        }
        pub fn getTextAlign(self: *const Ctx) []const u8 {
            return @tagName(self._core.state.text_align);
        }
        pub fn setTextAlign(self: *Ctx, value: []const u8) void {
            self._core.state.text_align = std.meta.stringToEnum(TextAlign, value) orelse return;
        }
        pub fn getTextBaseline(self: *const Ctx) []const u8 {
            return @tagName(self._core.state.text_baseline);
        }
        pub fn setTextBaseline(self: *Ctx, value: []const u8) void {
            self._core.state.text_baseline = std.meta.stringToEnum(TextBaseline, value) orelse return;
        }
        pub fn getDirection(self: *const Ctx) []const u8 {
            // "inherit" resolves to the canvas's direction: ltr.
            return if (self._core.state.direction == .rtl) "rtl" else "ltr";
        }
        pub fn setDirection(self: *Ctx, value: []const u8) void {
            self._core.state.direction = std.meta.stringToEnum(Direction, value) orelse return;
        }
        pub fn getFontKerning(self: *const Ctx) []const u8 {
            return @tagName(self._core.state.font_kerning);
        }
        pub fn setFontKerning(self: *Ctx, value: []const u8) void {
            self._core.state.font_kerning = std.meta.stringToEnum(FontKerning, value) orelse return;
        }
        pub fn getFontStretch(self: *const Ctx) []const u8 {
            return @tagName(self._core.state.font_stretch);
        }
        pub fn setFontStretch(self: *Ctx, value: []const u8) void {
            self._core.state.font_stretch = std.meta.stringToEnum(text.Stretch, value) orelse return;
        }
        pub fn getFontVariantCaps(self: *const Ctx) []const u8 {
            return @tagName(self._core.state.font_variant_caps);
        }
        pub fn setFontVariantCaps(self: *Ctx, value: []const u8) void {
            self._core.state.font_variant_caps = std.meta.stringToEnum(FontVariantCaps, value) orelse return;
        }
        pub fn getTextRendering(self: *const Ctx) []const u8 {
            return @tagName(self._core.state.text_rendering);
        }
        pub fn setTextRendering(self: *Ctx, value: []const u8) void {
            self._core.state.text_rendering = std.meta.stringToEnum(TextRendering, value) orelse return;
        }
        pub fn getLetterSpacing(self: *const Ctx) []const u8 {
            return self._core.state.letter_spacing.get();
        }
        pub fn setLetterSpacing(self: *Ctx, value: []const u8) void {
            setSpacing(&self._core.state, value, .letter);
        }
        pub fn getWordSpacing(self: *const Ctx) []const u8 {
            return self._core.state.word_spacing.get();
        }
        pub fn setWordSpacing(self: *Ctx, value: []const u8) void {
            setSpacing(&self._core.state, value, .word);
        }
        pub fn getLang(self: *const Ctx) []const u8 {
            const state = &self._core.state;
            return state.lang_overflow orelse state.lang.get();
        }
        pub fn setLang(self: *Ctx, value: []const u8, exec: *const Execution) !void {
            const state = &self._core.state;
            state.font_stretch = .normal;
            if (state.lang.set(value)) {
                state.lang_overflow = null;
            } else {
                state.lang_overflow = try exec.page_arena.dupe(u8, value);
            }
        }

        // State --------------------------------------------------------------

        pub fn save(self: *Ctx) !void {
            return self._core.save();
        }
        pub fn restore(self: *Ctx) !void {
            try self._core.restore();
        }
        pub fn reset(self: *Ctx) void {
            const core = &self._core;
            core.resize(core.surface.width, core.surface.height);
        }
        pub fn isContextLost(_: *const Ctx) bool {
            return false;
        }
        pub fn getContextAttributes(self: *const Ctx) ContextAttributes {
            const a = self._core.attributes;
            return .{
                .alpha = a.alpha,
                .colorSpace = if (std.mem.eql(u8, a.colorSpace, "display-p3")) "display-p3" else "srgb",
                .colorType = if (std.mem.eql(u8, a.colorType, "float16")) "float16" else "unorm8",
                .desynchronized = a.desynchronized,
                .willReadFrequently = a.willReadFrequently,
            };
        }

        // Transforms ---------------------------------------------------------

        pub fn scale(self: *Ctx, x: f64, y: f64) !void {
            try self._core.scaleBy(x, y);
        }
        pub fn rotate(self: *Ctx, angle: f64) !void {
            try self._core.rotateBy(angle);
        }
        pub fn translate(self: *Ctx, x: f64, y: f64) !void {
            try self._core.translateBy(x, y);
        }
        pub fn transform(self: *Ctx, a: f64, b: f64, c: f64, d: f64, e: f64, f: f64) !void {
            try self._core.transformBy(a, b, c, d, e, f);
        }
        pub fn setTransform(self: *Ctx, a_: ?js.Value, b: ?f64, c: ?f64, d: ?f64, e: ?f64, f: ?f64) !void {
            if (b != null) {
                if (c == null or d == null or e == null or f == null) return error.TypeError;
                const a = try (a_ orelse return error.TypeError).toF64();
                return self._core.setTransform(a, b.?, c.?, d.?, e.?, f.?);
            }
            const value = a_ orelse return self._core.setTransform(1, 0, 0, 1, 0, 0);
            if (value.isNullOrUndefined()) return self._core.setTransform(1, 0, 0, 1, 0, 0);
            if (!value.isObject()) return error.TypeError;
            const parsed = try DOMMatrixReadOnly.fixupDict(try value.toZig(DOMMatrixReadOnly.DOMMatrixInit));
            const m = parsed.m;
            try self._core.setTransform(m[0], m[1], m[4], m[5], m[12], m[13]);
        }
        pub fn resetTransform(self: *Ctx) !void {
            try self._core.resetTransform();
        }
        pub fn getTransform(self: *const Ctx, exec: *const Execution) !*DOMMatrix {
            const t = self._core.state.transform;
            return DOMMatrix.create(.{ t.a, t.b, 0, 0, t.c, t.d, 0, 0, 0, 0, 1, 0, t.e, t.f, 0, 1 }, true, exec.page);
        }

        // Styles ------------------------------------------------------------

        pub fn createLinearGradient(_: *const Ctx, x0: f64, y0: f64, x1: f64, y1: f64, exec: *const Execution) !*CanvasGradient {
            if (!PathBuilder.finite(.{ x0, y0, x1, y1 })) return error.TypeError;
            return CanvasGradient.init(.{ .linear = .{ .x0 = x0, .y0 = y0, .x1 = x1, .y1 = y1 } }, exec);
        }
        pub fn createRadialGradient(_: *const Ctx, x0: f64, y0: f64, r0: f64, x1: f64, y1: f64, r1: f64, exec: *const Execution) !*CanvasGradient {
            if (!PathBuilder.finite(.{ x0, y0, r0, x1, y1, r1 })) return error.TypeError;
            if (r0 < 0 or r1 < 0) return error.IndexSizeError;
            return CanvasGradient.init(.{ .radial = .{ .x0 = x0, .y0 = y0, .r0 = r0, .x1 = x1, .y1 = y1, .r1 = r1 } }, exec);
        }
        pub fn createConicGradient(_: *const Ctx, angle: f64, x: f64, y: f64, exec: *const Execution) !*CanvasGradient {
            if (!PathBuilder.finite(.{ angle, x, y })) return error.TypeError;
            return CanvasGradient.init(.{ .conic = .{ .angle = angle, .x = x, .y = y } }, exec);
        }
        pub fn createPattern(self: *const Ctx, image: js.Value, repetition_: js.Value, exec: *const Execution) !?*CanvasPattern {
            // [LegacyNullToEmptyString]
            const value: []const u8 = if (repetition_.isNull()) "" else try repetition_.toStringSlice();
            const source = try imageSource(image, exec);
            const repetition = CanvasPattern.parseRepetition(value) orelse {
                return exec.js.fail(error.SyntaxError, "The provided type ('{s}') is not one of 'repeat', 'no-repeat', 'repeat-x', or 'repeat-y'.", .{value});
            };
            const snap = (try snapshot(source, .createPattern, exec)) orelse return null;
            const pixels = try snap.pixelsIn(self._core.colorSpace(), exec.local_arena);
            const pattern = try CanvasPattern.init(repetition, snap.bitmap.width, snap.bitmap.height, pixels, exec);
            pattern._tainted = snap.tainted;
            return pattern;
        }

        // Rectangles --------------------------------------------------------

        pub fn clearRect(self: *Ctx, x: f64, y: f64, w: f64, h: f64, exec: *const Execution) !void {
            return self._core.clearRect(exec.local_arena, x, y, w, h);
        }
        pub fn fillRect(self: *Ctx, x: f64, y: f64, w: f64, h: f64, exec: *const Execution) !void {
            return self._core.fillRect(exec.local_arena, x, y, w, h, exec);
        }
        pub fn strokeRect(self: *Ctx, x: f64, y: f64, w: f64, h: f64, exec: *const Execution) !void {
            return self._core.strokeRect(exec.local_arena, x, y, w, h, exec);
        }

        // Paths -------------------------------------------------------------

        pub fn beginPath(self: *Ctx) void {
            self._core.path.reset();
        }
        pub fn closePath(self: *Ctx) !void {
            return self._core.builder().closePath();
        }
        pub fn moveTo(self: *Ctx, x: f64, y: f64) !void {
            return self._core.builder().moveTo(x, y);
        }
        pub fn lineTo(self: *Ctx, x: f64, y: f64) !void {
            return self._core.builder().lineTo(x, y);
        }
        pub fn quadraticCurveTo(self: *Ctx, cpx: f64, cpy: f64, x: f64, y: f64) !void {
            return self._core.builder().quadraticCurveTo(cpx, cpy, x, y);
        }
        pub fn bezierCurveTo(self: *Ctx, cp1x: f64, cp1y: f64, cp2x: f64, cp2y: f64, x: f64, y: f64) !void {
            return self._core.builder().bezierCurveTo(cp1x, cp1y, cp2x, cp2y, x, y);
        }
        pub fn arc(self: *Ctx, x: f64, y: f64, r: f64, start: f64, end: f64, ccw: ?bool) !void {
            return self._core.builder().arc(x, y, r, start, end, ccw orelse false);
        }
        pub fn arcTo(self: *Ctx, x1: f64, y1: f64, x2: f64, y2: f64, r: f64) !void {
            return self._core.builder().arcTo(x1, y1, x2, y2, r);
        }
        pub fn ellipse(self: *Ctx, x: f64, y: f64, rx: f64, ry: f64, rotation: f64, start: f64, end: f64, ccw: ?bool) !void {
            return self._core.builder().ellipse(x, y, rx, ry, rotation, start, end, ccw orelse false);
        }
        pub fn rect(self: *Ctx, x: f64, y: f64, w: f64, h: f64) !void {
            return self._core.builder().rect(x, y, w, h);
        }
        pub fn roundRect(self: *Ctx, x: f64, y: f64, w: f64, h: f64, radii: ?js.Value) !void {
            return self._core.builder().roundRect(x, y, w, h, radii);
        }

        pub const PathOrRule = union(enum) {
            path: *Path2D,
            rule: []const u8,
        };

        pub fn fill(self: *Ctx, first: ?PathOrRule, second: ?[]const u8, exec: *const Execution) !void {
            const path2d: ?*const Path2D, const rule = try splitRule(first, second);
            return self._core.fill(exec.local_arena, path2d, rule, exec);
        }
        pub fn stroke(self: *Ctx, path2d: ?*Path2D, exec: *const Execution) !void {
            return self._core.stroke(exec.local_arena, path2d, exec);
        }
        pub fn clip(self: *Ctx, first: ?PathOrRule, second: ?[]const u8, exec: *const Execution) !void {
            const path2d: ?*const Path2D, const rule = try splitRule(first, second);
            return self._core.clip(exec.local_arena, path2d, rule);
        }

        fn splitRule(first: ?PathOrRule, second: ?[]const u8) !struct { ?*const Path2D, FillRule } {
            const f = first orelse return .{ null, .nonzero };
            return switch (f) {
                .path => |p| .{ p, try parseRule(second) },
                .rule => |r| .{ null, try parseRule(r) },
            };
        }

        pub const PathOrNumber = union(enum) {
            path: *Path2D,
            number: f64,
        };

        pub fn isPointInPath(self: *const Ctx, first: PathOrNumber, second: f64, third: ?js.Value, fourth: ?[]const u8, exec: *const Execution) !bool {
            switch (first) {
                .path => |p| {
                    const y = try (third orelse return error.TypeError).toF64();
                    return self._core.isPointInPath(exec.local_arena, p, second, y, try parseRule(fourth));
                },
                .number => |x| {
                    const rule: ?[]const u8 = if (third) |v| if (v.isUndefined()) null else try v.toStringSlice() else null;
                    return self._core.isPointInPath(exec.local_arena, null, x, second, try parseRule(rule));
                },
            }
        }
        pub fn isPointInStroke(self: *const Ctx, first: PathOrNumber, second: f64, third: ?f64, exec: *const Execution) !bool {
            switch (first) {
                .path => |p| {
                    const y = third orelse return error.TypeError;
                    return self._core.isPointInStroke(exec.local_arena, p, second, y);
                },
                .number => |x| return self._core.isPointInStroke(exec.local_arena, null, x, second),
            }
        }

        // Text --------------------------------------------------------------

        pub fn fillText(self: *Ctx, value: []const u8, x: f64, y: f64, max_width: ?f64, exec: *const Execution) !void {
            return self._core.drawText(exec.local_arena, value, x, y, max_width, .fill, exec);
        }
        pub fn strokeText(self: *Ctx, value: []const u8, x: f64, y: f64, max_width: ?f64, exec: *const Execution) !void {
            return self._core.drawText(exec.local_arena, value, x, y, max_width, .stroke, exec);
        }
        pub fn measureText(self: *const Ctx, value: []const u8, exec: *const Execution) !*TextMetrics {
            return TextMetrics.init(try self._core.measureText(exec.local_arena, value), exec);
        }

        // Images ------------------------------------------------------------

        pub fn drawImage(
            self: *Ctx,
            image: js.Value,
            a: f64,
            b: f64,
            c: ?f64,
            d: ?f64,
            e: ?f64,
            f: ?f64,
            g: ?f64,
            h: ?f64,
            exec: *const Execution,
        ) !void {
            const optional = [_]?f64{ c, d, e, f, g, h };
            var count: usize = 0;
            for (optional) |o| {
                if (o != null) count += 1;
            }
            if (count != 0 and count != 2 and count != 6) {
                return exec.js.fail(error.TypeError, "Valid arities are: [3, 5, 9], but {d} arguments provided.", .{count + 3});
            }
            var snap = (try snapshot(try imageSource(image, exec), .drawImage, exec)) orelse return;
            const core = &self._core;
            if (snap.svg) |svg| {
                // An SVG image without a size of its own goes by the canvas'.
                const size = svg.sizeIn(core.surface.width, core.surface.height);
                svg.width = @floatFromInt(size.width);
                svg.height = @floatFromInt(size.height);
                snap.bitmap.width = size.width;
                snap.bitmap.height = size.height;
            }
            const iw: f64 = @floatFromInt(snap.bitmap.width);
            const ih: f64 = @floatFromInt(snap.bitmap.height);
            const scratch = exec.local_arena;
            switch (count) {
                0 => try core.drawImage(scratch, snap, 0, 0, iw, ih, a, b, iw, ih, exec),
                2 => try core.drawImage(scratch, snap, 0, 0, iw, ih, a, b, c.?, d.?, exec),
                else => try core.drawImage(scratch, snap, a, b, c.?, d.?, e.?, f.?, g.?, h.?, exec),
            }
        }

        pub const WidthOrImageData = union(enum) {
            image_data: *ImageData,
            width: i32,
        };

        pub fn createImageData(self: *const Ctx, first: WidthOrImageData, height_: ?i32, settings: ?ImageData.ConstructorSettings, exec: *Execution) !*ImageData {
            switch (first) {
                .width => |width| {
                    const height = height_ orelse return error.TypeError;
                    if (width == 0 or height == 0) return error.IndexSizeError;
                    return ImageData.initIn(@abs(width), @abs(height), settings, self._core.dataSpace(), exec);
                },
                .image_data => |image_data| {
                    return try ImageData.create(image_data._width, image_data._height, .{ .color_space = image_data._color_space }, exec) orelse error.IndexSizeError;
                },
            }
        }

        // The arguments are [EnforceRange] long.
        pub fn getImageData(self: *const Ctx, sx: f64, sy: f64, sw: f64, sh: f64, settings: ?ImageData.ConstructorSettings, exec: *Execution) !*ImageData {
            return self._core.getImageData(
                try enforceLong(sx, exec),
                try enforceLong(sy, exec),
                try enforceLong(sw, exec),
                try enforceLong(sh, exec),
                settings,
                exec,
            );
        }

        pub fn putImageData(self: *Ctx, image_data: *ImageData, dx: i32, dy: i32, dirty_x: ?i32, dirty_y: ?i32, dirty_w: ?i32, dirty_h: ?i32, exec: *const Execution) !void {
            var dirty: ?[4]i32 = null;
            if (dirty_x != null or dirty_y != null or dirty_w != null or dirty_h != null) {
                if (dirty_x == null or dirty_y == null or dirty_w == null or dirty_h == null) return error.TypeError;
                dirty = .{ dirty_x.?, dirty_y.?, dirty_w.?, dirty_h.? };
            }
            return self._core.putImageData(image_data, dx, dy, dirty, exec);
        }
    };
}

fn setSpacing(state: *State, value: []const u8, comptime which: enum { letter, word }) void {
    var buf: [32]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    const gap = text.parseSpacing(value, &w) orelse return;
    switch (which) {
        .letter => {
            if (!state.letter_spacing.set(w.buffered())) return;
            state.letter_gap = gap;
        },
        .word => {
            if (!state.word_spacing.set(w.buffered())) return;
            state.word_gap = gap;
        },
    }
}
