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

//! An image file and what it decodes to, shared by the elements that show it.
//! The file is kept as it came and only decoded when something reads its
//! pixels (drawImage, a texture, createImageBitmap).

const std = @import("std");

const Page = @import("Page.zig");
const image_dimensions = @import("image_dimensions.zig");
const js = @import("js/js.zig");
const context2d = @import("webapi/canvas/context2d.zig");
const image_codec = @import("webapi/canvas/image_codec.zig");
const SvgImage = @import("webapi/canvas/SvgImage.zig");

const Allocator = std.mem.Allocator;

const ImageResource = @This();

/// How much a page's images may keep, files and pixels together. A file past
/// it draws as transparent, pixels past it are decoded again for each draw.
const max_page_bytes = 64 * 1024 * 1024;

_refs: u32 = 1,
allocator: Allocator,
page: *Page,
/// Empty when it didn't fit.
file: []const u8,
kind: Kind,
/// The size scripts see (naturalWidth), any EXIF orientation applied.
width: u32,
height: u32,
/// From another origin, without CORS: a canvas it's drawn on is tainted.
cross_origin: bool,
_pixels: ?image_codec.Decoded = null,
_undecodable: bool = false,

pub const Kind = enum { raster, svg, unsupported };

pub const Options = struct {
    /// The response's Content-Type. Only an SVG image goes by it: the others
    /// are told apart by their first bytes.
    mime: []const u8 = "",
    cross_origin: bool = false,
};

/// Null when `file` isn't an image (an error event, in a browser). It is
/// copied.
pub fn init(allocator: Allocator, page: *Page, file: []const u8, opts: Options) !?*ImageResource {
    var kind: Kind = .raster;
    const essence = std.mem.trim(u8, opts.mime[0 .. std.mem.findScalar(u8, opts.mime, ';') orelse opts.mime.len], " \t");
    const size = if (std.ascii.eqlIgnoreCase(essence, "image/svg+xml")) blk: {
        kind = .svg;
        break :blk image_dimensions.svgImage(file) orelse return null;
    } else blk: {
        if (!image_dimensions.loads(file)) return null;
        if (image_dimensions.isUnsupported(file)) kind = .unsupported;
        break :blk image_dimensions.parse(file) orelse return null;
    };

    const self = try allocator.create(ImageResource);
    errdefer allocator.destroy(self);
    const fits = page.image_bytes + file.len <= max_page_bytes;
    self.* = .{
        .allocator = allocator,
        .page = page,
        .file = if (fits) try allocator.dupe(u8, file) else &.{},
        .kind = kind,
        .width = size.width,
        .height = size.height,
        .cross_origin = opts.cross_origin,
    };
    page.image_bytes += self.file.len;
    return self;
}

pub fn acquire(self: *ImageResource) *ImageResource {
    self._refs += 1;
    return self;
}

pub fn release(self: *ImageResource) void {
    self._refs -= 1;
    if (self._refs > 0) return;
    const allocator = self.allocator;
    self.page.image_bytes -= self.file.len;
    if (self._pixels) |p| {
        self.page.image_bytes -= p.pixels.len;
        p.deinit(allocator);
    }
    if (self.file.len > 0) allocator.free(self.file);
    allocator.destroy(self);
}

/// The pixels, premultiplied. `scratch` holds them when the page's budget is
/// spent. Null when they don't decode.
pub fn bitmap(self: *ImageResource, scratch: Allocator, exec: *const js.Execution) !?image_codec.Bitmap {
    if (self._pixels == null) {
        if (self._undecodable or self.kind == .unsupported) return null;
        var decoded = (try self.decode(scratch, exec)) orelse {
            self._undecodable = true;
            return null;
        };
        if (self.page.image_bytes + decoded.pixels.len > max_page_bytes) return bitmapOf(decoded);
        decoded.pixels = try self.allocator.dupe(u8, decoded.pixels);
        self.page.image_bytes += decoded.pixels.len;
        self._pixels = decoded;
    }
    return bitmapOf(self._pixels.?);
}

fn decode(self: *const ImageResource, scratch: Allocator, exec: *const js.Execution) !?image_codec.Decoded {
    if (self.kind == .raster) return image_codec.decode(scratch, self.file, true);
    const image = (try self.svg(scratch)) orelse return null;
    var core: context2d.Core = .init(scratch, self.width, self.height, .{});
    const surface = core.surface.ensure(scratch) orelse return null;
    try image.paint(&core, exec);
    return .{ .width = self.width, .height = self.height, .pixels = surface, .premultiplied = true };
}

/// An SVG image's document, read into `arena`.
pub fn svg(self: *const ImageResource, arena: Allocator) !?SvgImage {
    // Whatever canvas keeps of it outlives the element's next image.
    return SvgImage.parse(arena, try arena.dupe(u8, self.file), self.width, self.height);
}

/// The pixels as the file has them, unpremultiplied (WebGL textures, and
/// createImageBitmap with premultiplyAlpha "none").
pub fn straight(self: *const ImageResource, scratch: Allocator) !?image_codec.Bitmap {
    if (self.kind != .raster) return null;
    return bitmapOf((try image_codec.decode(scratch, self.file, false)) orelse return null);
}

fn bitmapOf(d: image_codec.Decoded) image_codec.Bitmap {
    return .{ .width = d.width, .height = d.height, .pixels = d.pixels, .premultiplied = d.premultiplied };
}

/// A page's data: and blob: images by a hash of their URL: the next element
/// to show one has it at once, as from Blink's memory cache.
pub const Cache = std.AutoHashMapUnmanaged(u64, *ImageResource);
