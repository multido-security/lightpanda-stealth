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
const png = @import("png.zig");
const text = @import("text.zig");
const blur = @import("blur.zig");
const bitmap_glyph = @import("bitmap_glyph.zig");
const paint = @import("paint.zig");
const raster = @import("raster.zig");
const stroker = @import("stroker.zig");
const style_color = @import("style_color.zig");

const aaa = @import("aaa.zig");
const skgeom = @import("skgeom.zig");
const hairline = @import("hairline.zig");
const glyph_mask = @import("glyph_mask.zig");
const skstroke = @import("skstroke.zig");

const Path = @import("Path.zig");
const Path2D = @import("Path2D.zig");
const BlinkPath = @import("blink_path.zig");
const Surface = @import("Surface.zig");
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
pub const FontVariantCaps = enum { normal, @"small-caps", @"all-small-caps", @"petite-caps", @"all-petite-caps", unicase, @"titling-caps" };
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
    filter: Inline(64) = .init("none"),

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
    letter_spacing_px: f64 = 0,
    word_spacing: Inline(32) = .init("0px"),
    word_spacing_px: f64 = 0,
    lang: Inline(32) = .init("inherit"),
    lang_overflow: ?[]const u8 = null,

    clip: ?*Clip = null,

    pub fn fontString(self: *const State) []const u8 {
        return self.font_overflow orelse self.font_buf[0..self.font_len];
    }

    pub fn lineDash(self: *const State) []const f64 {
        return self.dash_overflow orelse self.dash_buf[0..self.dash_len];
    }
};

pub const Attributes = struct {
    alpha: bool = true,
    colorSpace: []const u8 = "srgb",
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
        self.path.sk.markInexact();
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
        self.path.sk.markInexact();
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

/// Pixels a drawImage, createPattern or createImageBitmap reads.
pub const Snapshot = struct {
    width: u32,
    height: u32,
    /// Premultiplied; empty when the source has no pixels (transparent).
    pixels: []const u8,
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

/// The source's current pixels. Null when it has nothing to draw yet (an
/// image we can't decode, a video), an error when it's unusable.
pub fn snapshot(source: ImageSource, exec: *const Execution) !?Snapshot {
    switch (source) {
        .canvas => |c| {
            const w = c.getWidth();
            const h = c.getHeight();
            if (w == 0 or h == 0) return error.InvalidStateError;
            const pixels: []const u8 = if (c._cached) |cached| switch (cached) {
                .@"2d" => |ctx| ctx._core.surface.pixels,
                else => &.{},
            } else &.{};
            return .{ .width = w, .height = h, .pixels = pixels };
        },
        .offscreen_canvas => |c| {
            if (c._width == 0 or c._height == 0) return error.InvalidStateError;
            const pixels: []const u8 = if (c._cached) |cached| switch (cached) {
                .@"2d" => |ctx| ctx._core.surface.pixels,
                .webgl, .webgl2 => &.{},
            } else &.{};
            return .{ .width = c._width, .height = c._height, .pixels = pixels };
        },
        .image_bitmap => |b| {
            if (b._closed) return error.InvalidStateError;
            return .{ .width = b._width, .height = b._height, .pixels = b._pixels };
        },
        .image => |img| {
            if (img.getNaturalWidth() == 0) return null;
            // We don't decode images: whatever the page draws stays blank.
            exec.page.status.noteUnsupported(.canvas2d);
            return null;
        },
        .video => return null,
    }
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

    pub fn init(allocator: Allocator, width: u32, height: u32, attributes_: Attributes) Core {
        var attributes = attributes_;
        // The string came from a JS call: keep a static copy.
        attributes.colorSpace = if (std.mem.eql(u8, attributes.colorSpace, "display-p3")) "display-p3" else "srgb";
        var surface: Surface = .{ .width = width, .height = height };
        surface.opaque_ = !attributes.alpha;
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
        return .{ .x0 = 0, .y0 = 0, .x1 = @intCast(self.surface.width), .y1 = @intCast(self.surface.height) };
    }

    // State ----------------------------------------------------------------

    fn save(self: *Core) !void {
        // Chrome caps the stack well above anything real; so do we.
        if (self.stack.items.len >= 1024 * 16) return;
        try self.stack.append(self.allocator, self.state);
        if (self.state.clip) |c| c.refs += 1;
    }

    fn restore(self: *Core) !void {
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

    fn transformBy(self: *Core, a: f64, b: f64, c: f64, d: f64, e: f64, f: f64) !void {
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

    fn setFont(self: *Core, value: []const u8, exec: *const Execution) !void {
        var w: std.Io.Writer.Allocating = .init(exec.local_arena);
        const parsed = text.parseFont(value, 10, &w.writer) orelse return;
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
    fn setLineDash(self: *Core, segments: []const f64, exec: *const Execution) !void {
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
            .pattern => |p| style.* = .{ .pattern = p },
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

    fn alpha8(self: *const Core, a: f32) u8 {
        return style_color.toByte(@floatCast(@as(f64, a) * self.state.global_alpha));
    }

    /// The paint for `style`, or null when it paints nothing (a gradient
    /// with no stops, a degenerate one, a singular transform).
    /// Whether the bitmap holds Display P3 rather than sRGB.
    fn isP3(self: *const Core) bool {
        return std.mem.eql(u8, self.attributes.colorSpace, "display-p3");
    }

    fn source(self: *const Core, style: *const Style, gradient_storage: *paint.Gradient) ?paint.Source {
        const state = &self.state;
        switch (style.*) {
            .color => |c| {
                const rgb: [3]u8 = if (self.isP3()) style_color.displayP3Bytes(&c) else .{ c.r8(), c.g8(), c.b8() };
                return .{ .solid = paint.premulColor(rgb[0], rgb[1], rgb[2], self.alpha8(c.a)) };
            },
            .gradient => |g| {
                gradient_storage.* = g.gradient();
                if (!gradient_storage.isPaintable()) return null;
                const inverse = state.transform.invert() orelse return null;
                return .{ .gradient = .{ .gradient = gradient_storage, .inverse = inverse, .alpha = @floatCast(state.global_alpha) } };
            },
            .pattern => |p| {
                const inverse = state.transform.multiply(p._transform).invert() orelse return null;
                const x_repeats = p._repetition == .repeat or p._repetition == .@"repeat-x";
                const y_repeats = p._repetition == .repeat or p._repetition == .@"repeat-y";
                return .{ .image = .{
                    .image = p.image(),
                    .inverse = inverse,
                    .tile_x = if (x_repeats) .repeat else .decal,
                    .tile_y = if (y_repeats) .repeat else .decal,
                    .smooth = state.image_smoothing,
                    .alpha = self.alpha8(1),
                } };
            },
        }
    }

    fn noteEffects(self: *const Core, exec: *const Execution) void {
        if (parseFilter(self.state.filter.get()) == .unsupported) {
            exec.page.status.noteUnsupported(.canvas2d);
        }
    }

    /// Whether draws cast a shadow, per the spec.
    fn hasShadow(self: *const Core) bool {
        const state = &self.state;
        return state.shadow_color.a > 0 and (state.shadow_blur > 0 or state.shadow_offset_x != 0 or state.shadow_offset_y != 0);
    }

    /// Paints `src` through `polys`, after its shadow.
    fn paintPolygons(self: *Core, scratch: Allocator, shape: Shape, src: ?paint.Source) !void {
        if (src) |*s| {
            if (self.hasShadow()) try self.drawShadow(scratch, shape, s);
            switch (parseFilter(self.state.filter.get())) {
                .color => |*f| return self.drawFiltered(scratch, shape, s, f),
                .none, .unsupported => {},
            }
        }
        try self.drawPolygons(scratch, shape, src);
    }

    /// Skia's legacy blitter for a draw, which Chrome's software canvas
    /// takes for a solid sRGB color under source-over.
    fn legacyBlitter(self: *const Core, op: paint.Op, src: *const paint.Source) ?paint.Legacy {
        if (op != .@"source-over" or self.isP3()) return null;
        return switch (src.*) {
            .solid => |c| paint.Legacy.init(c),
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
                var bounds: hairline.IRect = .{ .left = within.x0, .top = within.y0, .right = within.x1, .bottom = within.y1 };
                var is_rect = true;
                if (clipped) {
                    if (self.state.clip) |c| {
                        const b = c.bounds;
                        bounds = .{
                            .left = @max(bounds.left, b.left),
                            .top = @max(bounds.top, b.top),
                            .right = @min(bounds.right, b.right),
                            .bottom = @min(bounds.bottom, b.bottom),
                        };
                        is_rect = !c.soft;
                    }
                }
                const T = @typeInfo(@TypeOf(sink)).pointer.child;
                if (comptime @hasDecl(T, "blitAntiV2")) {
                    hairline.drawPath(path, h.cap, bounds, is_rect, sink);
                } else {
                    var cov = aaa.coverage(sink);
                    hairline.drawPath(path, h.cap, bounds, is_rect, &cov);
                }
            },
        }
    }

    fn fillDevice(self: *const Core, scratch: Allocator, dev: skgeom.Path, convex: bool, s: Shape.Sk, within: raster.IntRect, clipped: bool, sink: anytype) !void {
        var bounds: aaa.IRect = .{ .left = within.x0, .top = within.y0, .right = within.x1, .bottom = within.y1 };
        var force_rle = false;
        if (clipped) {
            if (self.state.clip) |c| {
                const b = c.bounds;
                bounds = .{
                    .left = @max(bounds.left, b.left),
                    .top = @max(bounds.top, b.top),
                    .right = @min(bounds.right, b.right),
                    .bottom = @min(bounds.bottom, b.bottom),
                };
                if (bounds.left >= bounds.right or bounds.top >= bounds.bottom) return;
                force_rle = c.soft;
            }
        }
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

    /// A draw through a color filter, the way Skia applies one: the draw
    /// into a transparent layer (8 bits), the filter run on the layer's
    /// pixels, then the layer composited with the operation and clip.
    fn drawFiltered(self: *Core, scratch: Allocator, shape: Shape, src: *const paint.Source, filter: *const ColorFilter) !void {
        if (self.surface.ensure(self.allocator) == null) return;
        const width: usize = self.surface.width;
        const height: usize = self.surface.height;
        const op = self.state.op;
        const clip_state = self.state.clip;
        // The layer covers the draw's bounds (the whole canvas for an
        // operation that reaches past them).
        var rect = self.area();
        if (!op.isUnbounded()) {
            const b = (try shape.bounds(scratch)) orelse return;
            if (!(b.x1 > 0 and b.y1 > 0 and b.x0 < @as(f64, @floatFromInt(width)) and b.y0 < @as(f64, @floatFromInt(height)))) return;
            rect = .{
                .x0 = @intFromFloat(@max(0, @floor(b.x0))),
                .y0 = @intFromFloat(@max(0, @floor(b.y0))),
                .x1 = @intFromFloat(@min(@as(f64, @floatFromInt(width)), @ceil(b.x1))),
                .y1 = @intFromFloat(@min(@as(f64, @floatFromInt(height)), @ceil(b.y1))),
            };
            if (rect.x1 <= rect.x0 or rect.y1 <= rect.y0) return;
        }
        const lw: usize = @intCast(rect.x1 - rect.x0);
        const lh: usize = @intCast(rect.y1 - rect.y0);
        const coverage = try scratch.alloc(u8, lw * lh);
        @memset(coverage, 0);
        var sink: OffsetMaskSink = .{ .mask = coverage, .width = lw, .x0 = rect.x0, .y0 = rect.y0 };
        try self.rasterize(scratch, shape, rect, false, &sink);

        // The layer, in canvas coordinates (rows outside it stay empty).
        const layer = try scratch.alloc(u8, width * height * 4);
        for (0..lh) |ly| {
            const y = @as(usize, @intCast(rect.y0)) + ly;
            const row = layer[(y * width + @as(usize, @intCast(rect.x0))) * 4 ..][0 .. lw * 4];
            for (coverage[ly * lw ..][0..lw], 0..) |c, lx| {
                const px = row[lx * 4 ..][0..4];
                if (c == 0) {
                    px.* = .{ 0, 0, 0, 0 };
                    continue;
                }
                const x: i32 = rect.x0 + @as(i32, @intCast(lx));
                px.* = filter.apply(paint.layerPixel(src, x, @intCast(y), c));
            }
        }
        const layer_src: paint.Source = .{ .image = .{
            .image = .{ .width = @intCast(width), .height = @intCast(height), .pixels = layer },
            .inverse = .{},
            .tile_x = .decal,
            .tile_y = .decal,
            .smooth = false,
            .alpha = 255,
        } };
        const row_cov = try scratch.alloc(u8, width);
        for (0..height) |y| {
            const yi: i32 = @intCast(y);
            const clip_row: ?[]const u8 = if (clip_state) |cl| cl.mask[y * width ..][0..width] else null;
            const in_layer = yi >= rect.y0 and yi < rect.y1;
            if (op.isUnbounded()) {
                // Outside the layer it is transparent.
                if (!in_layer) {
                    @memset(row_cov, 0);
                    paint.compositeLayerSpan(self.surface.row(y), yi, 0, row_cov, clip_row, null, op, self.surface.opaque_);
                    continue;
                }
                const lrow = coverage[@as(usize, @intCast(yi - rect.y0)) * lw ..][0..lw];
                for (row_cov, lrow) |*cv, c| cv.* = if (c != 0) 255 else 0;
                paint.compositeLayerSpan(self.surface.row(y), yi, 0, row_cov, clip_row, &layer_src, op, self.surface.opaque_);
                continue;
            }
            if (!in_layer) continue;
            const x0: usize = @intCast(rect.x0);
            const lrow = coverage[@as(usize, @intCast(yi - rect.y0)) * lw ..][0..lw];
            const span = row_cov[x0..][0..lw];
            for (span, lrow, 0..) |*cv, c, i| {
                cv.* = if (c == 0) 0 else if (clip_row) |cl| cl[x0 + i] else 255;
            }
            paint.compositeSpan(self.surface.row(y)[x0 * 4 ..][0 .. lw * 4], yi, @intCast(x0), span, &layer_src, op, self.surface.opaque_);
        }
    }

    /// The shadow as Chrome's software canvas draws it (a draw looper): the
    /// same draw moved by the offset (in device space, whatever the
    /// transform), its coverage blurred with sigma = blur / 2 (Skia's mask
    /// blur), in the shadow color times the source's alpha, with the
    /// current operation and clip.
    fn drawShadow(self: *Core, scratch: Allocator, shape: Shape, src: *const paint.Source) !void {
        const state = &self.state;
        if (self.surface.ensure(self.allocator) == null) return;
        const width: usize = self.surface.width;
        const height: usize = self.surface.height;
        // Skia's sigma is a float.
        const sigma: f32 = @floatCast(state.shadow_blur * 0.5);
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
                var moved: Polygons = .{};
                try moved.points.appendSlice(scratch, p.polys.points.items);
                try moved.contours.appendSlice(scratch, p.polys.contours.items);
                moved.transform(.translate(state.shadow_offset_x, state.shadow_offset_y));
                var sink: OffsetMaskSink = .{ .mask = mask, .width = mw, .x0 = -m, .y0 = -m };
                try raster.fill(scratch, &moved, p.rule, mask_area, p.snap, &sink);
            },
            .sk => |s| try self.shadowMask(scratch, s, margin, mask_area, mask, mw),
            .hair => |h| try self.hairShadowMask(scratch, h, margin, mask_area, mask, mw),
        }
        try plan.blur(scratch, mask, mw, mh);

        // The shadow's color: the shadow color filtered by the source's
        // alpha (a solid one's folded in, the others' per pixel).
        const c = &state.shadow_color;
        const rgb: [3]u8 = if (self.isP3()) style_color.displayP3Bytes(c) else .{ c.r8(), c.g8(), c.b8() };
        const solid_alpha: ?u8 = switch (src.*) {
            .solid => |v| v[3],
            else => null,
        };
        const alpha: f32 = c.a * (if (solid_alpha) |a| @as(f32, @floatFromInt(a)) / 255 else 1);
        const shadow_src: paint.Source = .{ .solid = paint.premulColor(rgb[0], rgb[1], rgb[2], style_color.toByte(alpha)) };

        const op = state.op;
        const clip_state = state.clip;
        // A solid color's shadow (the color filter folded into the paint's
        // color) goes through Skia's legacy blitter, as an A8 mask.
        const legacy: ?paint.Legacy = if (solid_alpha != null) self.legacyBlitter(op, &shadow_src) else null;
        // A gradient's shadow stays in the raster pipeline, dithered.
        const gradient_color: ?[4]f32 = if (src.* == .gradient and !op.isUnbounded() and !self.isP3()) .{
            @as(f32, @floatFromInt(rgb[0])) / 255 * c.a,
            @as(f32, @floatFromInt(rgb[1])) / 255 * c.a,
            @as(f32, @floatFromInt(rgb[2])) / 255 * c.a,
            c.a,
        } else null;
        const row_cov = try scratch.alloc(u8, width);
        for (0..height) |y| {
            const yi: i32 = @intCast(y);
            @memcpy(row_cov, mask[(y + margin) * mw + margin ..][0..width]);
            if (gradient_color) |gc| {
                if (clip_state) |cl| {
                    for (row_cov, cl.mask[y * width ..][0..width]) |*cv, mv| cv.* = paint.mulDiv255Round(cv.*, mv);
                }
                const row = self.surface.row(y);
                paint.gradientShadowSpan(row, yi, 0, row_cov, src, gc, state.shadow_offset_x, state.shadow_offset_y, op);
                if (self.surface.opaque_) {
                    var i: usize = 3;
                    while (i < row.len) : (i += 4) row[i] = 255;
                }
                continue;
            }
            if (solid_alpha == null) {
                const py = @as(f64, @floatFromInt(y)) + 0.5 - state.shadow_offset_y;
                for (row_cov, 0..) |*cv, x| {
                    if (cv.* == 0) continue;
                    const px = @as(f64, @floatFromInt(x)) + 0.5 - state.shadow_offset_x;
                    cv.* = paint.mulDiv255Round(cv.*, paint.sampleAlpha(src, px, py, @intCast(x), yi));
                }
            }
            const clip_row: ?[]const u8 = if (clip_state) |cl| cl.mask[y * width ..][0..width] else null;
            if (op.isUnbounded()) {
                paint.compositeLayerSpan(self.surface.row(y), yi, 0, row_cov, clip_row, &shadow_src, op, self.surface.opaque_);
                continue;
            }
            if (clip_row) |cl| {
                for (row_cov, cl) |*cv, mv| cv.* = paint.mulDiv255Round(cv.*, mv);
            }
            if (legacy) |l| {
                const row = self.surface.row(y);
                l.maskRow(row, row_cov);
                if (self.surface.opaque_) {
                    var i: usize = 3;
                    while (i < row.len) : (i += 4) row[i] = 255;
                }
                continue;
            }
            paint.compositeSpan(self.surface.row(y), yi, 0, row_cov, &shadow_src, op, self.surface.opaque_);
        }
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

    /// Composites `src` (null: transparent) through the coverage of
    /// `polys` (device space) onto the bitmap.
    fn drawPolygons(self: *Core, scratch: Allocator, shape: Shape, src: ?paint.Source) !void {
        const pixels = self.surface.ensure(self.allocator) orelse return;
        _ = pixels;
        const op = self.state.op;
        const width = self.surface.width;
        const clip_state = self.state.clip;
        if (!op.isUnbounded()) {
            const s = src orelse return;
            var sink: BoundedSink = .{
                .surface = &self.surface,
                .src = &s,
                .op = op,
                .clip = if (clip_state) |c| c.mask else null,
                .buf = try scratch.alloc(u8, width),
                .legacy = self.legacyBlitter(op, &s),
                .soft = if (clip_state) |c| c.soft else false,
            };
            return self.rasterize(scratch, shape, self.area(), true, &sink);
        }
        const coverage = try scratch.alloc(u8, @as(usize, width) * self.surface.height);
        @memset(coverage, 0);
        var sink: MaskSink = .{ .mask = coverage, .width = width };
        try self.rasterize(scratch, shape, self.area(), false, &sink);
        const src_ptr: ?*const paint.Source = if (src) |*s| s else null;
        for (0..self.surface.height) |y| {
            const row = coverage[y * width ..][0..width];
            const clip_row: ?[]const u8 = if (clip_state) |c| c.mask[y * width ..][0..width] else null;
            paint.compositeLayerSpan(self.surface.row(y), @intCast(y), 0, row, clip_row, src_ptr, op, self.surface.opaque_);
        }
    }

    fn fillWith(self: *Core, scratch: Allocator, shape: Shape, style: *const Style, exec: *const Execution) !void {
        self.noteEffects(exec);
        var storage: paint.Gradient = undefined;
        try self.paintPolygons(scratch, shape, self.source(style, &storage));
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

    fn rectPolygons(self: *const Core, scratch: Allocator, x: f64, y: f64, w: f64, h: f64) !Polygons {
        var path: Path = .{};
        try path.rect(scratch, self.state.transform, x, y, w, h);
        var polys: Polygons = .{};
        try path.flatten(scratch, .{}, tolerance, &polys);
        return polys;
    }

    fn fillRect(self: *Core, scratch: Allocator, x: f64, y: f64, w: f64, h: f64, exec: *const Execution) !void {
        if (!PathBuilder.finite(.{ x, y, w, h }) or w == 0 or h == 0) return;
        var polys = try self.rectPolygons(scratch, x, y, w, h);
        // Skia draws a rectangle that stays one exactly; others as paths.
        try self.fillWith(scratch, .of(&polys, .nonzero, !self.state.transform.isAxisAligned()), &self.state.fill_style, exec);
    }

    fn clearRect(self: *Core, scratch: Allocator, x: f64, y: f64, w: f64, h: f64) !void {
        if (!PathBuilder.finite(.{ x, y, w, h }) or w == 0 or h == 0) return;
        if (self.surface.pixels.len == 0) return;
        var polys = try self.rectPolygons(scratch, x, y, w, h);
        const op = self.state.op;
        const alpha = self.state.global_alpha;
        defer {
            self.state.op = op;
            self.state.global_alpha = alpha;
        }
        self.state.op = .@"destination-out";
        try self.drawPolygons(scratch, .of(&polys, .nonzero, !self.state.transform.isAxisAligned()), .{ .solid = .{ 0, 0, 0, 255 } });
    }

    fn strokeRect(self: *Core, scratch: Allocator, x: f64, y: f64, w: f64, h: f64, exec: *const Execution) !void {
        if (!PathBuilder.finite(.{ x, y, w, h })) return;
        if (w == 0 and h == 0) return;
        var path: Path = .{};
        if (w == 0 or h == 0) {
            // A zero-size side is a line.
            try path.moveTo(scratch, .{ .x = x, .y = y });
            try path.lineTo(scratch, .{ .x = x + w, .y = y + h });
        } else {
            try path.rect(scratch, .{}, x, y, w, h);
        }
        var user: Polygons = .{};
        const scale = self.state.transform.maxScale();
        try path.flatten(scratch, .{}, if (scale > 0) tolerance / scale else tolerance, &user);
        try self.strokeUser(scratch, &user, exec);
    }

    fn fill(self: *Core, scratch: Allocator, path2d: ?*const Path2D, rule: FillRule, exec: *const Execution) !void {
        // The path as Chrome built it, when every step of it was modeled.
        const sk = if (path2d) |p| &p.path().sk else &self.path.sk;
        if (!sk.inexact) {
            return self.fillWith(scratch, .{ .sk = .{ .path = sk, .ctm = self.state.sk_ctm, .rule = rule } }, &self.state.fill_style, exec);
        }
        var polys = try self.devicePolygons(scratch, path2d);
        try self.fillWith(scratch, .of(&polys, rule, true), &self.state.fill_style, exec);
    }

    fn stroke(self: *Core, scratch: Allocator, path2d: ?*const Path2D, exec: *const Execution) !void {
        const sk = if (path2d) |p| &p.path().sk else &self.path.sk;
        if (try self.strokeHairline(scratch, sk, exec)) return;
        const user = (try self.userPolygons(scratch, path2d)) orelse return;
        try self.strokeUser(scratch, &user, exec);
    }

    /// A stroke Chrome draws as a hairline (skcpu::Draw::drawPath): at
    /// most a device pixel wide, drawn one pixel wide with its paint's
    /// alpha scaled by its width. Returns whether the stroke was one.
    fn strokeHairline(self: *Core, scratch: Allocator, sk: *const BlinkPath, exec: *const Execution) !bool {
        const state = &self.state;
        if (sk.inexact) return false;
        // A dash is a path effect, applied before the hairline.
        if (state.lineDash().len > 0) {
            var total: f64 = 0;
            for (state.lineDash()) |d| total += d;
            if (total > 0) return false;
        }
        const cov = hairline.coverage(@floatCast(state.line_width), state.sk_ctm) orelse return false;
        // An operation that can't take coverage as alpha strokes it as
        // wide as it is.
        if (cov != 1 and !hairline.coverageAsAlpha(state.op)) return false;
        // Blink draws nothing for a stroke whose points all coincide.
        if (sk.isPoint()) return true;
        self.noteEffects(exec);
        var storage: paint.Gradient = undefined;
        const src = self.hairSource(&state.stroke_style, &storage, cov);
        const cap: hairline.Cap = switch (state.line_cap) {
            .butt => .butt,
            .round => .round,
            .square => .square,
        };
        try self.paintPolygons(scratch, .{ .hair = .{ .path = sk, .ctm = state.sk_ctm, .cap = cap } }, src);
        return true;
    }

    /// The paint for a hairline of `style`: its alpha scaled by the
    /// hairline's coverage (modifyPaintForHairlines).
    fn hairSource(self: *const Core, style: *const Style, gradient_storage: *paint.Gradient, cov: f32) ?paint.Source {
        var src = self.source(style, gradient_storage) orelse return null;
        if (cov == 1) return src;
        switch (src) {
            .solid => |*px| {
                const c = style.color;
                const rgb: [3]u8 = if (self.isP3()) style_color.displayP3Bytes(&c) else .{ c.r8(), c.g8(), c.b8() };
                px.* = paint.premulColor(rgb[0], rgb[1], rgb[2], hairline.scaleAlpha(px[3], cov));
            },
            .gradient => |*g| {
                // The paint's color is black at the global alpha.
                const a8 = style_color.toByte(@floatCast(self.state.global_alpha));
                g.alpha = @as(f32, @floatFromInt(hairline.scaleAlpha(a8, cov))) * (1.0 / 255.0);
            },
            .image => |*img| img.alpha = hairline.scaleAlpha(img.alpha, cov),
        }
        return src;
    }

    fn clip(self: *Core, scratch: Allocator, path2d: ?*const Path2D, rule: FillRule) !void {
        const width = self.surface.width;
        const height = self.surface.height;
        if (!Surface.hasBitmap(width, height)) return;
        const len = @as(usize, width) * height;
        const mask = try self.allocator.alloc(u8, len);
        errdefer self.allocator.free(mask);
        @memset(mask, 0);
        var polys = try self.devicePolygons(scratch, path2d);
        var sink: MaskSink = .{ .mask = mask, .width = width };
        try raster.fill(scratch, &polys, rule, self.area(), true, &sink);
        if (self.state.clip) |old| {
            for (mask, old.mask) |*m, o| m.* = paint.mulDiv255Round(m.*, o);
        }
        const c = try self.allocator.create(Clip);
        c.* = .{ .refs = 1, .mask = mask };
        c.measure(width, height);
        releaseClip(self.allocator, self.state.clip);
        self.state.clip = c;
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

    fn drawImage(self: *Core, scratch: Allocator, snap: Snapshot, sx_: f64, sy_: f64, sw_: f64, sh_: f64, dx_: f64, dy_: f64, dw_: f64, dh_: f64, exec: *const Execution) !void {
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
        const iw: f64 = @floatFromInt(snap.width);
        const ih: f64 = @floatFromInt(snap.height);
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

        var pixels = snap.pixels;
        if (pixels.len > 0 and pixels.ptr == self.surface.pixels.ptr) {
            // Drawing the canvas onto itself reads the pixels from before.
            pixels = try scratch.dupe(u8, pixels);
        }
        const state = &self.state;
        const t = state.transform;
        const inverse = t.invert() orelse return;
        // Device -> user -> image.
        const to_image: Transform = (Transform{ .a = sw / dw, .b = 0, .c = 0, .d = sh / dh, .e = sx - dx * sw / dw, .f = sy - dy * sh / dh }).multiply(inverse);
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
        const src: paint.Source = .{ .image = .{
            .image = .{ .width = snap.width, .height = snap.height, .pixels = pixels },
            .inverse = to_image,
            .tile_x = .clamp,
            .tile_y = .clamp,
            .smooth = state.image_smoothing,
            .alpha = self.alpha8(1),
            .bounds = .{
                .x0 = @intFromFloat(@floor(sx)),
                .y0 = @intFromFloat(@floor(sy)),
                .x1 = @intFromFloat(@ceil(sx + sw)),
                .y1 = @intFromFloat(@ceil(sy + sh)),
            },
        } };
        self.noteEffects(exec);
        if (device_rect) |r| {
            if (!(r[2] > r[0] and r[3] > r[1])) return;
            var path: Path = .{};
            try path.rect(scratch, .{}, r[0], r[1], r[2] - r[0], r[3] - r[1]);
            var polys: Polygons = .{};
            try path.flatten(scratch, .{}, tolerance, &polys);
            return self.paintPolygons(scratch, .of(&polys, .nonzero, false), src);
        }
        var polys = try self.rectPolygons(scratch, dx, dy, dw, dh);
        try self.paintPolygons(scratch, .of(&polys, .nonzero, true), src);
    }

    fn getImageData(self: *const Core, sx_: i32, sy_: i32, sw_: i32, sh_: i32, settings_: ?ImageData.ConstructorSettings, exec: *Execution) !*ImageData {
        // Web IDL converts the settings before the body runs.
        var settings = try ImageData.checkSettings(settings_, exec);
        if (sw_ == 0) return exec.js.fail(error.IndexSizeError, "The source width is 0.", .{});
        if (sh_ == 0) return exec.js.fail(error.IndexSizeError, "The source height is 0.", .{});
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
        // Without a color space, the data is in the canvas's.
        const p3 = self.isP3();
        if (settings_ == null and p3) settings.color_space = .@"display-p3";
        const image_data = try ImageData.create(@intCast(sw), @intCast(sh), settings, exec) orelse {
            return exec.js.fail(error.RangeError, "Out of memory at ImageData creation", .{});
        };
        const local = exec.js.local.?;
        const data = try image_data.bytes(local, exec.local_arena);
        defer image_data.storeBytes(local, data);
        self.surface.read(sx, sy, @intCast(sw), @intCast(sh), data);
        const want_p3 = image_data._color_space == .@"display-p3";
        if (want_p3 != p3) {
            var i: usize = 0;
            while (i < data.len) : (i += 4) {
                if (data[i + 3] == 0) continue;
                const rgb: [3]u8 = .{ data[i], data[i + 1], data[i + 2] };
                data[i..][0..3].* = if (want_p3) style_color.srgbToDisplayP3(rgb) else style_color.displayP3ToSrgb(rgb);
            }
        }
        return image_data;
    }

    fn putImageData(self: *Core, image_data: *ImageData, dx: i32, dy: i32, dirty: ?[4]i32, exec: *const Execution) !void {
        const data = try image_data.bytes(exec.js.local.?, exec.local_arena);
        const iw: i64 = image_data._width;
        const ih: i64 = image_data._height;
        if (data.len < iw * ih * 4) return error.InvalidStateError;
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
        var src = data;
        const from_p3 = image_data._color_space == .@"display-p3";
        if (from_p3 != self.isP3()) {
            const copy = try exec.local_arena.dupe(u8, data);
            var i: usize = 0;
            while (i < copy.len) : (i += 4) {
                const rgb = copy[i..][0..3].*;
                copy[i..][0..3].* = if (from_p3) style_color.displayP3ToSrgb(rgb) else style_color.srgbToDisplayP3(rgb);
            }
            src = copy;
        }
        self.surface.write(self.allocator, src, @intCast(iw), @intCast(x), @intCast(y), @intCast(w), @intCast(h), @as(i64, dx) + x, @as(i64, dy) + y);
    }

    // Text -----------------------------------------------------------------

    fn layoutText(self: *const Core, scratch: Allocator, value: []const u8) !text.Run {
        const state = &self.state;
        return text.layout(scratch, lp.io, value, state.font, text.familiesOf(state.fontString()), .{
            .letter_spacing = state.letter_spacing_px,
            .word_spacing = state.word_spacing_px,
            .kerning = state.font_kerning != .none,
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

    fn drawText(self: *Core, scratch: Allocator, value: []const u8, x: f64, y: f64, max_width: ?f64, comptime mode: enum { fill, stroke }, exec: *const Execution) !void {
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
                if (!try self.drawGlyphMasks(scratch, &run, ox, oy, x_scale, &self.state.fill_style, null, exec)) {
                    const t = self.state.transform.multiply(.translate(ox, oy));
                    try text.appendOutlines(&run, scratch, &path, t, x_scale);
                    var polys: Polygons = .{};
                    try path.flatten(scratch, .{}, tolerance, &polys);
                    try self.fillWith(scratch, .of(&polys, .nonzero, false), &self.state.fill_style, exec);
                }
                try self.drawColorGlyphs(scratch, &run, ox, oy, x_scale);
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
    /// the polygon fill stands in for: as paths (past 256px), through a
    /// filter or an operation that reaches past the glyphs, onto a Display
    /// P3 bitmap, or in a font skrifa has no outlines for.
    fn drawGlyphMasks(self: *Core, scratch: Allocator, run: *const text.Run, ox: f64, oy: f64, x_scale: f64, style: *const Style, frame: ?skstroke.Style, exec: *const Execution) !bool {
        const state = &self.state;
        if (state.op.isUnbounded() or self.isP3()) return false;
        if (parseFilter(state.filter.get()) != .none) return false;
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
            if (glyph_mask.Strike.drawsAsPath(device, run.font_size, glyphSkew(g))) return false;
        }
        self.noteEffects(exec);
        var storage: paint.Gradient = undefined;
        const src = self.source(style, &storage) orelse return true;
        if (self.surface.ensure(self.allocator) == null) return true;
        if (self.hasShadow()) try self.glyphShadow(scratch, run, device, origin, frame, &src);

        // The gamma correction for the paint's luminance (mid gray for
        // anything but a color).
        const class: u3 = switch (style.*) {
            .color => |c| glyph_mask.luminanceClass(c.r8(), c.g8(), c.b8()),
            else => glyph_mask.gray_class,
        };
        const lut = glyph_mask.gammaTable(class);
        const op = state.op;
        var sink: BoundedSink = .{
            .surface = &self.surface,
            .src = &src,
            .op = op,
            .clip = if (state.clip) |c| c.mask else null,
            .buf = try scratch.alloc(u8, self.surface.width),
            .legacy = self.legacyBlitter(op, &src),
            .soft = if (state.clip) |c| c.soft else false,
        };
        try self.blitGlyphs(scratch, run, device, origin, frame, .{ .gamma = &lut }, &sink);
        return true;
    }

    /// strokeText's stroke, as the paint carries it to the glyph scaler
    /// (its frame). Null under a line dash, a path effect the polygon
    /// stroke stands in for.
    fn textFrame(self: *const Core) ?skstroke.Style {
        const state = &self.state;
        const dash = state.lineDash();
        if (dash.len > 0) {
            var total: f64 = 0;
            for (dash) |d| total += d;
            if (total > 0) return null;
        }
        return .{
            .width = @floatCast(state.line_width),
            .miter_limit = @floatCast(state.miter_limit),
            .cap = switch (state.line_cap) {
                .butt => .butt,
                .round => .round,
                .square => .square,
            },
            .join = switch (state.line_join) {
                .miter => .miter,
                .round => .round,
                .bevel => .bevel,
            },
        };
    }

    /// The text's shadow, as the draw looper paints it: the run drawn
    /// with the canvas matrix moved by the offset, each glyph's mask
    /// blurred on its own (or, unblurred, corrected for the shadow's
    /// color), in the shadow color times the source's alpha.
    fn glyphShadow(self: *Core, scratch: Allocator, run: *const text.Run, device: skgeom.Matrix, origin: skgeom.Point, frame: ?skstroke.Style, src: *const paint.Source) !void {
        const state = &self.state;
        const moved = BlinkPath.CanvasMatrix.postTranslate(device, @floatCast(state.shadow_offset_x), @floatCast(state.shadow_offset_y));
        const c = &state.shadow_color;
        const rgb: [3]u8 = .{ c.r8(), c.g8(), c.b8() };
        var lut: [256]u8 = undefined;
        const finish: glyph_mask.Finish = if (state.shadow_blur > 0) .{
            .blur = blur.Plan.init(@as(f32, @floatCast(state.shadow_blur * 0.5))),
        } else blk: {
            lut = glyph_mask.gammaTable(if (src.* == .solid) glyph_mask.luminanceClass(rgb[0], rgb[1], rgb[2]) else glyph_mask.gray_class);
            break :blk .{ .gamma = &lut };
        };
        const solid_alpha: ?u8 = switch (src.*) {
            .solid => |v| v[3],
            else => null,
        };
        const alpha: f32 = c.a * (if (solid_alpha) |a| @as(f32, @floatFromInt(a)) / 255 else 1);
        var sink: GlyphShadowSink = .{
            .core = self,
            .src = src,
            .shadow_src = .{ .solid = paint.premulColor(rgb[0], rgb[1], rgb[2], style_color.toByte(alpha)) },
            .solid = solid_alpha != null,
            .buf = try scratch.alloc(u8, self.surface.width),
        };
        if (solid_alpha != null) sink.legacy = self.legacyBlitter(state.op, &sink.shadow_src);
        if (src.* == .gradient) sink.gradient_color = .{
            @as(f32, @floatFromInt(rgb[0])) / 255 * c.a,
            @as(f32, @floatFromInt(rgb[1])) / 255 * c.a,
            @as(f32, @floatFromInt(rgb[2])) / 255 * c.a,
            c.a,
        };
        try self.blitGlyphs(scratch, run, moved, origin, frame, finish, &sink);
    }

    /// Each glyph's mask under `device`, the run starting at `origin`, cut
    /// to the clip's bounds and blitted into `sink` row by row
    /// (SkDraw::paintMasks).
    fn blitGlyphs(self: *const Core, scratch: Allocator, run: *const text.Run, device: skgeom.Matrix, origin: skgeom.Point, frame: ?skstroke.Style, finish: glyph_mask.Finish, sink: anytype) !void {
        // SkMatrix::preTranslate (positionMatrix in drawForBitmapDevice).
        var position = device;
        position.tx += device.sx * origin.x + device.kx * origin.y;
        position.ty += device.ky * origin.x + device.sy * origin.y;
        var bounds: aaa.IRect = .{ .left = 0, .top = 0, .right = @intCast(self.surface.width), .bottom = @intCast(self.surface.height) };
        if (self.state.clip) |c| {
            bounds.left = @max(bounds.left, c.bounds.left);
            bounds.top = @max(bounds.top, c.bounds.top);
            bounds.right = @min(bounds.right, c.bounds.right);
            bounds.bottom = @min(bounds.bottom, c.bounds.bottom);
        }
        for (run.glyphs.items) |g| {
            if (text.isBitmapOnly(g.font)) continue;
            const face = g.font.hinted orelse continue;
            const strike = glyph_mask.Strike.init(device, run.font_size, glyphSkew(g)) orelse continue;
            const placed = strike.place(position, .{ .x = @floatCast(g.x), .y = 0 }) orelse continue;
            const glyph = (try glyph_mask.make(scratch, &strike, face, g.id, placed.sub, frame, finish)) orelse continue;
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
    fn drawColorGlyphs(self: *Core, scratch: Allocator, run: *const text.Run, ox: f64, oy: f64, x_scale: f64) !void {
        const t = self.state.transform;
        var storage: paint.Gradient = undefined;
        const alpha: u8 = if (self.source(&self.state.fill_style, &storage)) |src| switch (src) {
            .solid => |v| v[3],
            else => self.alpha8(1),
        } else return;
        for (run.glyphs.items) |g| {
            if (!text.isBitmapOnly(g.font)) continue;
            const size = g.scale * @as(f64, @floatFromInt(g.font.units_per_em));
            const bitmap = g.font.colorBitmap(g.id, size) orelse continue;
            if (bitmap.ppem == 0) continue;
            const k = size / @as(f64, @floatFromInt(bitmap.ppem));
            const origin = t.apply(.{ .x = ox + g.x * x_scale, .y = oy });
            if (!(@abs(origin.x) < 1e7 and @abs(origin.y) < 1e7)) continue;
            // Skia positions axis-aligned text to a quarter pixel across
            // (rounded with an eighth's bias), to whole pixels otherwise.
            var whole_x: f64 = undefined;
            var sub_x: f64 = 0;
            if (t.b == 0 and t.c == 0) {
                const px = origin.x + 0.125;
                whole_x = @floor(px);
                sub_x = @floor((px - whole_x) * 4) / 4;
            } else {
                whole_x = @floor(origin.x + 0.5);
            }
            const whole_y = @floor(origin.y + 0.5);
            const m: [4]f64 = .{ t.a * x_scale * k, t.b * x_scale * k, t.c * k, t.d * k };
            const img = try bitmap_glyph.render(scratch, bitmap, m, sub_x) orelse continue;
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
            try self.paintPolygons(scratch, .of(&polys, .nonzero, false), src);
        }
    }

    // Serialization --------------------------------------------------------

    /// The bitmap as a PNG, unpremultiplied. Null when the canvas has no
    /// bitmap at all (zero or too large a size).
    pub fn encodePng(self: *const Core, allocator: Allocator) !?[]u8 {
        return encodeSurface(allocator, &self.surface);
    }
};

/// A bitmap as a PNG. Null when there is no bitmap (zero or too large a
/// size).
pub fn encodeSurface(allocator: Allocator, surface: *const Surface) !?[]u8 {
    const width = surface.width;
    const height = surface.height;
    if (!Surface.hasBitmap(width, height)) return null;
    const len = @as(u64, width) * height * 4;
    if (len > 256 * 1024 * 1024) return null;
    const rgba = try allocator.alloc(u8, @intCast(len));
    defer allocator.free(rgba);
    surface.read(0, 0, width, height, rgba);
    return try png.encode(allocator, width, height, rgba);
}

/// A `data:image/png;base64,...` URL for the bitmap, or "data:," when
/// there is none.
pub fn dataUrl(allocator: Allocator, surface: *const Surface) ![]const u8 {
    const bytes = (try encodeSurface(allocator, surface)) orelse return "data:,";
    defer allocator.free(bytes);
    const prefix = "data:image/png;base64,";
    const encoder = std.base64.standard.Encoder;
    const out = try allocator.alloc(u8, prefix.len + encoder.calcSize(bytes.len));
    @memcpy(out[0..prefix.len], prefix);
    _ = encoder.encode(out[prefix.len..], bytes);
    return out;
}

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
        const ux: usize = @intCast(x0);
        const uy: usize = @intCast(y);
        if (self.clip) |mask| {
            const m = mask[uy * self.surface.width + ux ..][0..n];
            for (out, m) |*o, mv| o.* = paint.mulDiv255Round(o.*, mv);
        }
        const pixels = self.surface.row(uy)[ux * 4 ..][0 .. n * 4];
        paint.compositeSpan(pixels, y, x0, out, self.src, self.op, self.surface.opaque_);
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
        const ux: usize = @intCast(x);
        return self.surface.row(@intCast(y))[ux * 4 ..][0 .. @as(usize, @intCast(w)) * 4];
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
        paint.compositeSpan(px, y, x0, out, self.src, self.op, self.surface.opaque_);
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
    /// The shadow color times a solid source's alpha.
    shadow_src: paint.Source,
    solid: bool,
    buf: []u8,
    legacy: ?paint.Legacy = null,
    /// For a gradient: the shadow color, premultiplied.
    gradient_color: ?[4]f32 = null,

    pub fn blitMaskRow(self: *GlyphShadowSink, x: i32, y: i32, alphas: []const u8) void {
        const core = self.core;
        const state = &core.state;
        const out = self.buf[0..alphas.len];
        @memcpy(out, alphas);
        const ux: usize = @intCast(x);
        const uy: usize = @intCast(y);
        const width = core.surface.width;
        const clip_row: ?[]const u8 = if (state.clip) |cl| cl.mask[uy * width + ux ..][0..out.len] else null;
        const px = core.surface.row(uy)[ux * 4 ..][0 .. out.len * 4];
        defer if (core.surface.opaque_) {
            var i: usize = 3;
            while (i < px.len) : (i += 4) px[i] = 255;
        };
        if (clip_row) |cr| {
            for (out, cr) |*o, m| o.* = paint.mulDiv255Round(o.*, m);
        }
        if (self.gradient_color) |gc| {
            paint.gradientShadowSpan(px, y, x, out, self.src, gc, state.shadow_offset_x, state.shadow_offset_y, state.op);
            return;
        }
        if (!self.solid) {
            const py = @as(f64, @floatFromInt(y)) + 0.5 - state.shadow_offset_y;
            for (out, 0..) |*cv, i| {
                if (cv.* == 0) continue;
                const xi = x + @as(i32, @intCast(i));
                const sx = @as(f64, @floatFromInt(xi)) + 0.5 - state.shadow_offset_x;
                cv.* = paint.mulDiv255Round(cv.*, paint.sampleAlpha(self.src, sx, py, xi, y));
            }
        }
        if (self.legacy) |l| {
            l.maskRow(px, out);
            return;
        }
        paint.compositeSpan(px, y, x, out, &self.shadow_src, state.op, false);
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
        pub fn setFilter(self: *Ctx, value: []const u8) void {
            if (!isFilter(value)) return;
            _ = self._core.state.filter.set(value);
        }

        pub fn getFont(self: *const Ctx) []const u8 {
            return self._core.state.fontString();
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
        pub fn createPattern(_: *const Ctx, image: ImageSource, repetition_: js.Value, exec: *const Execution) !?*CanvasPattern {
            // [LegacyNullToEmptyString]
            const value: []const u8 = if (repetition_.isNull()) "" else try repetition_.toStringSlice();
            const repetition = CanvasPattern.parseRepetition(value) orelse return error.SyntaxError;
            const snap = (try snapshot(image, exec)) orelse return null;
            return try CanvasPattern.init(repetition, snap.width, snap.height, snap.pixels, exec);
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
            image: ImageSource,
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
            if (count != 0 and count != 2 and count != 6) return error.TypeError;
            const snap = (try snapshot(image, exec)) orelse return;
            const iw: f64 = @floatFromInt(snap.width);
            const ih: f64 = @floatFromInt(snap.height);
            const core = &self._core;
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

        pub fn createImageData(_: *const Ctx, first: WidthOrImageData, height_: ?i32, settings: ?ImageData.ConstructorSettings, exec: *Execution) !*ImageData {
            switch (first) {
                .width => |width| {
                    const height = height_ orelse return error.TypeError;
                    if (width == 0 or height == 0) return error.IndexSizeError;
                    return ImageData.init(@abs(width), @abs(height), settings, exec);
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
    const px = text.parseSpacing(value, state.font.size, &w) orelse return;
    switch (which) {
        .letter => {
            if (!state.letter_spacing.set(w.buffered())) return;
            state.letter_spacing_px = px;
        },
        .word => {
            if (!state.word_spacing.set(w.buffered())) return;
            state.word_spacing_px = px;
        },
    }
}

/// A plausible CSS filter value: "none" or a list of filter functions.
fn isFilter(value: []const u8) bool {
    const v = std.mem.trim(u8, value, " \t\n\r");
    if (std.mem.eql(u8, v, "none")) return true;
    if (v.len == 0 or v.len > 64) return false;
    const functions = [_][]const u8{ "url(", "blur(", "brightness(", "contrast(", "drop-shadow(", "grayscale(", "hue-rotate(", "invert(", "opacity(", "saturate(", "sepia(" };
    var rest = v;
    while (rest.len > 0) {
        var matched = false;
        for (functions) |f| {
            if (std.mem.startsWith(u8, rest, f)) {
                const close = std.mem.indexOfScalar(u8, rest, ')') orelse return false;
                rest = std.mem.trimStart(u8, rest[close + 1 ..], " ");
                matched = true;
                break;
            }
        }
        if (!matched) return false;
    }
    return true;
}

/// A filter as drawing sees it: none, a chain of color matrices (the ones
/// drawn), or one with a function that isn't drawn (ignored).
const Filter = union(enum) {
    none,
    color: ColorFilter,
    unsupported,
};

/// Color matrices (row-major 4x5, colors in 0-1) applied in turn.
const ColorFilter = struct {
    const max = 8;
    matrices: [max][20]f32 = undefined,
    len: usize = 0,

    /// A premultiplied pixel through the matrices, as Skia's raster
    /// pipeline runs them: unpremultiplied, the matrix (fused
    /// multiply-adds), clamped, premultiplied again, then stored rounded.
    fn apply(self: *const ColorFilter, p: [4]u8) [4]u8 {
        var c: [4]f32 = .{
            @as(f32, @floatFromInt(p[0])) * (1.0 / 255.0),
            @as(f32, @floatFromInt(p[1])) * (1.0 / 255.0),
            @as(f32, @floatFromInt(p[2])) * (1.0 / 255.0),
            @as(f32, @floatFromInt(p[3])) * (1.0 / 255.0),
        };
        for (self.matrices[0..self.len]) |*m| {
            const inv: f32 = if (1.0 / c[3] < std.math.inf(f32)) 1.0 / c[3] else 0;
            const u: [4]f32 = .{ c[0] * inv, c[1] * inv, c[2] * inv, c[3] };
            var out: [4]f32 = undefined;
            for (0..4) |row| {
                const r = m[row * 5 ..][0..5];
                const v = @mulAdd(f32, u[0], r[0], @mulAdd(f32, u[1], r[1], @mulAdd(f32, u[2], r[2], @mulAdd(f32, u[3], r[3], r[4]))));
                out[row] = std.math.clamp(v, 0, 1);
            }
            c = .{ out[0] * out[3], out[1] * out[3], out[2] * out[3], out[3] };
        }
        var result: [4]u8 = undefined;
        for (c, 0..) |v, k| result[k] = @intFromFloat(@round(v * 255));
        return result;
    }
};

fn parseFilter(value: []const u8) Filter {
    const whitespace = " \t\n\r";
    var rest = std.mem.trim(u8, value, whitespace);
    if (std.mem.eql(u8, rest, "none")) return .none;
    var filter: ColorFilter = .{};
    while (rest.len > 0) {
        const name = "grayscale(";
        if (!std.ascii.startsWithIgnoreCase(rest, name)) return .unsupported;
        const close = std.mem.indexOfScalar(u8, rest, ')') orelse return .unsupported;
        const amount = filterAmount(std.mem.trim(u8, rest[name.len..close], whitespace)) orelse return .unsupported;
        if (filter.len == ColorFilter.max) return .unsupported;
        filter.matrices[filter.len] = grayscaleMatrix(amount);
        filter.len += 1;
        rest = std.mem.trimStart(u8, rest[close + 1 ..], whitespace);
    }
    return .{ .color = filter };
}

/// A filter function's amount: a number or a percentage, 1 when left out,
/// at most 1. Null when negative or not a number.
fn filterAmount(arg: []const u8) ?f64 {
    if (arg.len == 0) return 1;
    const percent = arg[arg.len - 1] == '%';
    const digits = if (percent) arg[0 .. arg.len - 1] else arg;
    if (digits.len == 0) return null;
    // Only CSS number characters (no "inf" or "nan").
    for (digits) |ch| {
        if (!(std.ascii.isDigit(ch) or ch == '.' or ch == '+' or ch == '-' or ch == 'e' or ch == 'E')) return null;
    }
    var v = std.fmt.parseFloat(f64, digits) catch return null;
    if (percent) v /= 100;
    if (!(v >= 0) or !std.math.isFinite(v)) return null;
    return @min(v, 1);
}

/// Blink's grayscale() matrix: the Filter Effects spec's, with float
/// coefficients and the amount in double.
fn grayscaleMatrix(amount: f64) [20]f32 {
    const k = std.math.clamp(1 - amount, 0, 1);
    const f = struct {
        fn c(a: f32, b: f32, x: f64) f32 {
            return @floatCast(@as(f64, a) + @as(f64, b) * x);
        }
    }.c;
    return .{
        f(0.2126, 0.7874, k),  f(0.7152, -0.7152, k), f(0.0722, -0.0722, k), 0, 0,
        f(0.2126, -0.2126, k), f(0.7152, 0.2848, k),  f(0.0722, -0.0722, k), 0, 0,
        f(0.2126, -0.2126, k), f(0.7152, -0.7152, k), f(0.0722, 0.9278, k),  0, 0,
        0,                     0,                     0,                     1, 0,
    };
}

const testing = std.testing;
test "context2d: filter values" {
    try testing.expect(isFilter("none"));
    try testing.expect(isFilter("blur(2px)"));
    try testing.expect(isFilter("grayscale(50%) blur(1px)"));
    try testing.expect(!isFilter("bogus"));
}

test "context2d: drawn filters" {
    try testing.expect(parseFilter(" none ") == .none);
    try testing.expectEqual(2, parseFilter("grayscale(1) GRAYSCALE(50%)").color.len);
    try testing.expectEqual(1, parseFilter("grayscale()").color.len);
    // Not drawn: other functions, negative or non-numeric amounts.
    try testing.expect(parseFilter("blur(2px)") == .unsupported);
    try testing.expect(parseFilter("grayscale(1) blur(1px)") == .unsupported);
    try testing.expect(parseFilter("grayscale(-1)") == .unsupported);
    try testing.expect(parseFilter("grayscale(inf)") == .unsupported);
    // Amounts over 1 are 1.
    try testing.expectEqual(grayscaleMatrix(1), parseFilter("grayscale(300%)").color.matrices[0]);
}
