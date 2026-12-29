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

const std = @import("std");

const js = @import("../../js/js.zig");
const image_dimensions = @import("../../image_dimensions.zig");
const paint = @import("paint.zig");
const context2d = @import("context2d.zig");

const Blob = @import("../Blob.zig");
const Surface = @import("Surface.zig");
const ImageData = @import("../ImageData.zig");
const Image = @import("../element/html/Image.zig");
const Canvas = @import("../element/html/Canvas.zig");
const OffscreenCanvas = @import("OffscreenCanvas.zig");

const Execution = js.Execution;

/// https://html.spec.whatwg.org/multipage/imagebitmap-and-animations.html#imagebitmap
/// The pixels of a canvas, ImageData or another bitmap, copied when the
/// bitmap is made. Images and blobs aren't decoded: their bitmaps have the
/// right size but are transparent.
const ImageBitmap = @This();

_width: u32,
_height: u32,
/// Premultiplied RGBA8, or empty for a transparent bitmap.
_pixels: []const u8 = &.{},
_closed: bool = false,

pub const Source = union(enum) {
    image: *Image,
    canvas: *Canvas,
    offscreen_canvas: *OffscreenCanvas,
    image_bitmap: *ImageBitmap,
    image_data: *ImageData,
    blob: *Blob,
};

const Options = struct {
    resizeHeight: ?u32 = null,
    resizeQuality: []const u8 = "low",
    resizeWidth: ?u32 = null,
};

/// createImageBitmap(source, options) or
/// createImageBitmap(source, sx, sy, sw, sh, options)
pub fn createImageBitmap(
    source: Source,
    sx_or_options: ?js.Value,
    sy_: ?js.Value,
    sw_: ?js.Value,
    sh_: ?js.Value,
    options_: ?js.Value,
    exec: *Execution,
) !js.Promise {
    // The source's own pixels, premultiplied (empty: transparent).
    const src_w: u32, const src_h: u32, const pixels: []const u8 = switch (source) {
        .image => |i| .{ i.getNaturalWidth(), i.getNaturalHeight(), &.{} },
        .image_bitmap => |b| blk: {
            if (b._closed) return error.InvalidStateError;
            break :blk .{ b._width, b._height, b._pixels };
        },
        .canvas => |c| blk: {
            const snap = (try context2d.snapshot(.{ .canvas = c }, exec)).?;
            break :blk .{ snap.width, snap.height, snap.pixels };
        },
        .offscreen_canvas => |c| blk: {
            const snap = (try context2d.snapshot(.{ .offscreen_canvas = c }, exec)).?;
            break :blk .{ snap.width, snap.height, snap.pixels };
        },
        .image_data => |d| blk: {
            const data = try d.bytes(exec.js.local.?, exec.local_arena);
            const copy = try exec.local_arena.alloc(u8, data.len);
            var i: usize = 0;
            while (i + 4 <= data.len) : (i += 4) copy[i..][0..4].* = Surface.premul(data[i..][0..4].*);
            break :blk .{ d._width, d._height, copy };
        },
        .blob => |b| blk: {
            const dimensions = image_dimensions.parse(b._slice) orelse return error.InvalidStateError;
            break :blk .{ dimensions.width, dimensions.height, &.{} };
        },
    };
    // A closed bitmap, an image that isn't loaded, an empty canvas.
    if (src_w == 0 or src_h == 0) {
        return error.InvalidStateError;
    }
    if (pixels.len == 0 and (source == .image or source == .blob)) {
        // We can't decode it: the bitmap stays transparent.
        exec.page.status.noteUnsupported(.canvas2d);
    }

    // The crop rectangle, in source pixels.
    var crop_x: i64 = 0;
    var crop_y: i64 = 0;
    var width = src_w;
    var height = src_h;
    var options_value = sx_or_options;
    if (sh_) |sh| {
        const sx = try sx_or_options.?.toI32();
        const sy = try sy_.?.toI32();
        const sw = try sw_.?.toI32();
        const shv = try sh.toI32();
        if (sw == 0 or shv == 0) return error.RangeError;
        crop_x = if (sw < 0) @as(i64, sx) + sw else sx;
        crop_y = if (shv < 0) @as(i64, sy) + shv else sy;
        width = @abs(sw);
        height = @abs(shv);
        options_value = options_;
    }

    var out_w = width;
    var out_h = height;
    var smooth = true;
    if (options_value) |value| {
        if (value.isObject()) {
            const options = try value.toZig(Options);
            if (options.resizeWidth == 0 or options.resizeHeight == 0) {
                return error.InvalidStateError;
            }
            if (options.resizeWidth) |w| {
                out_w = w;
                out_h = options.resizeHeight orelse scale(height, w, width);
            } else if (options.resizeHeight) |h| {
                out_h = h;
                out_w = scale(width, h, height);
            }
            smooth = !std.mem.eql(u8, options.resizeQuality, "pixelated");
        }
    }

    const bitmap = try exec._factory.create(ImageBitmap{ ._width = out_w, ._height = out_h });
    if (pixels.len > 0 and Surface.hasBitmap(out_w, out_h) and @as(u64, out_w) * out_h <= 32 * 1024 * 1024) {
        const allocator = exec._factory.storageAllocator();
        const out = try allocator.alloc(u8, @as(usize, out_w) * out_h * 4);
        @memset(out, 0);
        const sx_scale = @as(f64, @floatFromInt(width)) / @as(f64, @floatFromInt(out_w));
        const sy_scale = @as(f64, @floatFromInt(height)) / @as(f64, @floatFromInt(out_h));
        const image: paint.ImageSource = .{
            .image = .{ .width = src_w, .height = src_h, .pixels = pixels },
            .inverse = .{ .a = sx_scale, .b = 0, .c = 0, .d = sy_scale, .e = @floatFromInt(crop_x), .f = @floatFromInt(crop_y) },
            .tile_x = .decal,
            .tile_y = .decal,
            .smooth = smooth and (out_w != width or out_h != height),
            .alpha = 255,
        };
        const src: paint.Source = .{ .image = image };
        const full = try exec.local_arena.alloc(u8, out_w);
        @memset(full, 255);
        for (0..out_h) |y| {
            const row = out[y * out_w * 4 ..][0 .. out_w * 4];
            paint.compositeSpan(row, @intCast(y), 0, full, &src, .copy, false);
        }
        bitmap._pixels = out;
    }
    return exec.js.local.?.resolvePromise(bitmap);
}

/// A bitmap that takes over `pixels` (from the storage allocator).
pub fn initWithPixels(width: u32, height: u32, pixels: []const u8, exec: *Execution) !*ImageBitmap {
    return exec._factory.create(ImageBitmap{ ._width = width, ._height = height, ._pixels = pixels });
}

// Keeps the aspect ratio, rounding up, as the spec asks.
fn scale(value: u32, numerator: u32, denominator: u32) u32 {
    const scaled = std.math.divCeil(u64, @as(u64, value) * numerator, denominator) catch unreachable;
    return std.math.lossyCast(u32, scaled);
}

fn getWidth(self: *const ImageBitmap) u32 {
    return if (self._closed) 0 else self._width;
}

fn getHeight(self: *const ImageBitmap) u32 {
    return if (self._closed) 0 else self._height;
}

fn close(self: *ImageBitmap, exec: *const Execution) void {
    if (self._closed) return;
    self._closed = true;
    if (self._pixels.len > 0) {
        exec._factory.storageAllocator().free(self._pixels);
        self._pixels = &.{};
    }
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(ImageBitmap);

    pub const Meta = struct {
        pub const name = "ImageBitmap";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const width = bridge.accessor(ImageBitmap.getWidth, null, .{});
    pub const height = bridge.accessor(ImageBitmap.getHeight, null, .{});
    pub const close = bridge.function(ImageBitmap.close, .{});
};

const testing = @import("../../../testing.zig");
test "WebApi: ImageBitmap" {
    try testing.htmlRunner("canvas/image_bitmap.html", .{});
}
