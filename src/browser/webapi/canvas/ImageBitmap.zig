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
const Page = @import("../../Page.zig");
const paint = @import("paint.zig");
const image_codec = @import("image_codec.zig");

const Blob = @import("../Blob.zig");
const Surface = @import("Surface.zig");
const ImageData = @import("../ImageData.zig");
const Image = @import("../element/html/Image.zig");
const Video = @import("../element/html/Video.zig");
const Canvas = @import("../element/html/Canvas.zig");
const OffscreenCanvas = @import("OffscreenCanvas.zig");

const Execution = js.Execution;

/// https://html.spec.whatwg.org/multipage/imagebitmap-and-animations.html#imagebitmap
/// The pixels of a canvas, image, image file, ImageData or another bitmap,
/// copied when the bitmap is made.
const ImageBitmap = @This();

_width: u32,
_height: u32,
/// RGBA8 in the storage allocator, or empty for a transparent bitmap.
_pixels: []const u8 = &.{},
_premultiplied: bool = true,
_color_space: image_codec.ColorSpace = .srgb,
_closed: bool = false,
/// Has pixels from another origin.
_tainted: bool = false,
/// In the transfer list of the message being cloned.
_transferring: bool = false,

/// Pointer fields only: anything else is refused with a TypeError.
const Source = union(enum) {
    image: *Image,
    video: *Video,
    canvas: *Canvas,
    offscreen_canvas: *OffscreenCanvas,
    image_bitmap: *ImageBitmap,
    image_data: *ImageData,
    blob: *Blob,
};

const Options = struct {
    colorSpaceConversion: []const u8 = "default",
    imageOrientation: []const u8 = "from-image",
    premultiplyAlpha: []const u8 = "default",
    resizeHeight: ?u32 = null,
    resizeQuality: []const u8 = "low",
    resizeWidth: ?u32 = null,

    fn check(value: []const u8, comptime property: []const u8, comptime type_name: []const u8, comptime valid: []const []const u8, exec: *Execution) !void {
        for (valid) |v| {
            if (std.mem.eql(u8, value, v)) return;
        }
        return exec.js.fail(error.TypeError, "Failed to read the '" ++ property ++ "' property from 'ImageBitmapOptions': The provided value '{s}' is not a valid enum value of type " ++ type_name ++ ".", .{value});
    }

    fn parse(value: ?js.Value, exec: *Execution) !Options {
        const v = value orelse return .{};
        if (!v.isObject()) return .{};
        const o = try v.toZig(Options);
        try check(o.colorSpaceConversion, "colorSpaceConversion", "ColorSpaceConversion", &.{ "none", "default" }, exec);
        try check(o.imageOrientation, "imageOrientation", "ImageOrientation", &.{ "from-image", "none", "flipY" }, exec);
        try check(o.premultiplyAlpha, "premultiplyAlpha", "PremultiplyAlpha", &.{ "none", "premultiply", "default" }, exec);
        try check(o.resizeQuality, "resizeQuality", "ResizeQuality", &.{ "pixelated", "low", "medium", "high" }, exec);
        return o;
    }
};

const not_usable = "The image source is not usable.";
const not_decoded = "The source image could not be decoded.";

/// createImageBitmap(source, options) or
/// createImageBitmap(source, sx, sy, sw, sh, options)
pub fn createImageBitmap(
    source_: js.Value,
    sx_or_options: ?js.Value,
    sy_: ?js.Value,
    sw_: ?js.Value,
    sh_: ?js.Value,
    options_: ?js.Value,
    exec: *Execution,
) !js.Promise {
    const source = source_.toZig(Source) catch {
        return exec.js.fail(error.TypeError, "The provided value is not of type '(Blob or HTMLCanvasElement or HTMLImageElement or HTMLVideoElement or ImageBitmap or ImageData or OffscreenCanvas or SVGImageElement or VideoFrame)'.", .{});
    };
    if (sh_ == null and sy_ != null) return exec.js.fail(error.TypeError, "Overload resolution failed.", .{});

    // The crop rectangle, in source pixels.
    var crop: ?[4]i32 = null;
    if (sh_) |sh| {
        crop = .{ try sx_or_options.?.toI32(), try sy_.?.toI32(), try sw_.?.toI32(), try sh.toI32() };
        if (crop.?[2] == 0) return exec.js.fail(error.RangeError, "The crop rect width is 0.", .{});
        if (crop.?[3] == 0) return exec.js.fail(error.RangeError, "The crop rect height is 0.", .{});
    }
    const options = try Options.parse(if (sh_ != null) options_ else sx_or_options, exec);
    const straight = std.mem.eql(u8, options.premultiplyAlpha, "none");

    const arena = exec.local_arena;
    var tainted = false;
    const src: image_codec.Bitmap = switch (source) {
        .image_bitmap => |b| blk: {
            if (b._closed) return exec.js.fail(error.InvalidStateError, not_usable, .{});
            tainted = b._tainted;
            break :blk b.contents();
        },
        inline .canvas, .offscreen_canvas => |c| blk: {
            tainted = c.isTainted();
            const b = try c.contents(arena);
            if (b.width == 0) return exec.js.fail(error.InvalidStateError, "The source image width is 0.", .{});
            if (b.height == 0) return exec.js.fail(error.InvalidStateError, "The source image height is 0.", .{});
            break :blk b;
        },
        .image_data => |d| .{
            .width = d._width,
            .height = d._height,
            .pixels = try d.bytes(exec.js.local.?, arena),
            .premultiplied = false,
            .color_space = if (d._color_space == .@"display-p3") .display_p3 else .srgb,
        },
        .image => |i| blk: {
            if (i.getNaturalWidth() == 0 or i.getNaturalHeight() == 0) {
                return exec.js.fail(error.InvalidStateError, not_usable, .{});
            }
            tainted = i.isTainted();
            if (straight) {
                if (i._resource) |r| {
                    if (try r.straight(arena)) |b| break :blk b;
                }
            }
            break :blk (try i.contents(exec)) orelse .{ .width = i.getNaturalWidth(), .height = i.getNaturalHeight(), .pixels = &.{} };
        },
        .video => return exec.js.fail(error.InvalidStateError, not_usable, .{}),
        .blob => |b| blk: {
            const decoded = (try image_codec.decode(arena, b._slice, !straight)) orelse {
                return exec.js.failBare(error.InvalidStateError, not_decoded, .{});
            };
            if (!decoded.complete) return exec.js.failBare(error.InvalidStateError, not_decoded, .{});
            break :blk .{ .width = decoded.width, .height = decoded.height, .pixels = decoded.pixels, .premultiplied = decoded.premultiplied };
        },
    };

    var crop_x: i64 = 0;
    var crop_y: i64 = 0;
    var width = src.width;
    var height = src.height;
    if (crop) |c| {
        crop_x = if (c[2] < 0) @as(i64, c[0]) + c[2] else c[0];
        crop_y = if (c[3] < 0) @as(i64, c[1]) + c[3] else c[1];
        width = @abs(c[2]);
        height = @abs(c[3]);
    }
    var out_w = width;
    var out_h = height;
    if (options.resizeWidth == 0 or options.resizeHeight == 0) {
        return exec.js.fail(error.InvalidStateError, "The options's resizeWidth or resizeHeight is 0.", .{});
    }
    if (options.resizeWidth) |w| {
        out_w = w;
        out_h = options.resizeHeight orelse scale(height, w, width);
    } else if (options.resizeHeight) |h| {
        out_h = h;
        out_w = scale(width, h, height);
    }
    const flip = std.mem.eql(u8, options.imageOrientation, "flipY");

    const bitmap = try exec._factory.create(ImageBitmap{
        ._width = out_w,
        ._height = out_h,
        ._premultiplied = !straight,
        ._color_space = src.color_space,
        ._tainted = tainted,
    });
    const len = @as(u64, out_w) * out_h * 4;
    if (src.pixels.len == 0 or !Surface.hasBitmap(out_w, out_h) or len > 128 * 1024 * 1024) {
        return exec.js.local.?.resolvePromise(bitmap);
    }
    const storage = exec._factory.storageAllocator();
    const out = try storage.alloc(u8, @intCast(len));
    errdefer storage.free(out);
    if (out_w == width and out_h == height) {
        // Copied as it is, colors under a zero alpha too.
        const from = try src.as(arena, !straight);
        @memset(out, 0);
        for (0..out_h) |y| {
            const sy = crop_y + @as(i64, @intCast(if (flip) out_h - 1 - y else y));
            if (sy < 0 or sy >= src.height) continue;
            const x0 = @max(crop_x, 0);
            const x1 = @min(crop_x + width, src.width);
            if (x1 <= x0) continue;
            const n: usize = @intCast((x1 - x0) * 4);
            const at: usize = @intCast((sy * src.width + x0) * 4);
            @memcpy(out[(y * out_w + @as(usize, @intCast(x0 - crop_x))) * 4 ..][0..n], from[at..][0..n]);
        }
    } else {
        const kx = @as(f64, @floatFromInt(width)) / @as(f64, @floatFromInt(out_w));
        const ky = @as(f64, @floatFromInt(height)) / @as(f64, @floatFromInt(out_h));
        try paint.resize(arena, .{ .width = src.width, .height = src.height, .pixels = try src.as(arena, true) }, .{
            .a = kx,
            .b = 0,
            .c = 0,
            .d = if (flip) -ky else ky,
            .e = @floatFromInt(crop_x),
            .f = @floatFromInt(if (flip) crop_y + height else crop_y),
        }, std.meta.stringToEnum(paint.Quality, options.resizeQuality).?, out, out_w, out_h);
        if (straight) {
            const converted = try (image_codec.Bitmap{ .width = out_w, .height = out_h, .pixels = out }).as(arena, false);
            @memcpy(out, converted);
        }
    }
    bitmap._pixels = out;
    return exec.js.local.?.resolvePromise(bitmap);
}

/// A bitmap that takes over `b`, whose pixels are the storage allocator's.
pub fn initWithBitmap(b: image_codec.Bitmap, exec: *Execution) !*ImageBitmap {
    return exec._factory.create(ImageBitmap{
        ._width = b.width,
        ._height = b.height,
        ._pixels = b.pixels,
        ._premultiplied = b.premultiplied,
        ._color_space = b.color_space,
    });
}

pub fn contents(self: *const ImageBitmap) image_codec.Bitmap {
    return .{
        .width = self._width,
        .height = self._height,
        .pixels = self._pixels,
        .premultiplied = self._premultiplied,
        .color_space = self._color_space,
    };
}

pub fn structuredSerialize(self: *ImageBitmap, writer: *js.StructuredWriter) !void {
    if (self._closed or self._tainted) return error.DataClone;
    writer.writeUint32(self._width);
    writer.writeUint32(self._height);
    writer.writeUint32(@intFromBool(self._premultiplied));
    writer.writeUint32(@backingInt(self._color_space));
    writer.writeBytes(self._pixels);
    if (self._transferring) {
        self._transferring = false;
        self.close(&writer.local.ctx.execution);
    }
}

pub fn structuredDeserialize(reader: *js.StructuredReader, page: *Page) !*ImageBitmap {
    const width = try reader.readUint32();
    const height = try reader.readUint32();
    const premultiplied = try reader.readUint32() != 0;
    const color_space = std.enums.fromInt(image_codec.ColorSpace, try reader.readUint32()) orelse return error.DataClone;
    const pixels = try reader.readBytes();
    return page.factory.create(ImageBitmap{
        ._width = width,
        ._height = height,
        ._pixels = if (pixels.len > 0) try page.factory.storageAllocator().dupe(u8, pixels) else &.{},
        ._premultiplied = premultiplied,
        ._color_space = color_space,
    });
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

pub fn close(self: *ImageBitmap, exec: *const Execution) void {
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
