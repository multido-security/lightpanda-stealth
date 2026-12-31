// Copyright (C) 2023-2026 Lightpanda (Selecy SAS)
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

//! Canvas pixels to PNG, JPEG or WebP files, and image files to pixels, with
//! the libraries Chrome has and set up as Blink sets them up: the same pixels
//! give Chrome's own bytes. The `png` crate for PNG (src/rust/image),
//! libjpeg-turbo and libwebp (src/sys/image_codecs.c) for the others.

const std = @import("std");

const Surface = @import("Surface.zig");
const image_dimensions = @import("../../image_dimensions.zig");

const Allocator = std.mem.Allocator;

const Output = extern struct {
    ptr: [*]u8,
    len: usize,
    width: u32,
    height: u32,
};

extern "c" fn lp_png_encode(rgba: [*]const u8, width: u32, height: u32, is_opaque: bool, icc: [*]const u8, icc_len: usize, out: *Output) bool;
extern "c" fn lp_image_decode(data: [*]const u8, len: usize, out: *Output) bool;
extern "c" fn lp_image_free(ptr: [*]u8, len: usize) void;

extern "c" fn lp_jpeg_encode(rgba: [*]const u8, width: u32, height: u32, quality: c_int, icc: [*]const u8, icc_len: u32, len: *usize) ?[*]u8;
extern "c" fn lp_webp_encode(rgba: [*]const u8, width: u32, height: u32, quality: f32, lossless: c_int, len: *usize) ?[*]u8;
extern "c" fn lp_jpeg_decode(data: [*]const u8, len: usize, max_pixels: u32, width: *u32, height: *u32) ?[*]u8;
extern "c" fn lp_webp_decode(data: [*]const u8, len: usize, max_pixels: u32, premultiply: c_int, width: *u32, height: *u32) ?[*]u8;
extern "c" fn lp_codec_free(ptr: [*]u8) void;

pub const ColorSpace = enum {
    srgb,
    display_p3,

    /// The profile Skia writes for it.
    fn icc(self: ColorSpace) []const u8 {
        return switch (self) {
            .srgb => @embedFile("icc/srgb.icc"),
            .display_p3 => @embedFile("icc/display_p3.icc"),
        };
    }
};

/// Top-down RGBA8 rows.
pub const Bitmap = struct {
    width: u32,
    height: u32,
    /// Empty when nothing was drawn: transparent.
    pixels: []const u8,
    premultiplied: bool = true,
    color_space: ColorSpace = .srgb,
    /// Known to have no transparency, which makes the PNG an RGB one.
    is_opaque: bool = false,

    /// The colors as `premultiplied` or not, in `allocator`.
    fn converted(self: Bitmap, allocator: Allocator, premultiplied: bool) ![]u8 {
        const out = try allocator.alloc(u8, @as(usize, self.width) * self.height * 4);
        if (self.pixels.len == 0) {
            @memset(out, 0);
            return out;
        }
        @memcpy(out, self.pixels[0..out.len]);
        if (self.premultiplied == premultiplied) return out;
        var i: usize = 0;
        while (i < out.len) : (i += 4) {
            const p = out[i..][0..4];
            p.* = if (premultiplied) Surface.premul(p.*) else Surface.unpremul(p.*);
        }
        return out;
    }
};

pub const Format = enum {
    png,
    jpeg,
    webp,

    /// toDataURL's and toBlob's `type`: PNG for any Chrome can't write.
    pub fn parse(type_: ?[]const u8) Format {
        const t = type_ orelse return .png;
        if (std.ascii.eqlIgnoreCase(t, "image/jpeg")) return .jpeg;
        if (std.ascii.eqlIgnoreCase(t, "image/webp")) return .webp;
        return .png;
    }

    pub fn mime(self: Format) []const u8 {
        return switch (self) {
            .png => "image/png",
            .jpeg => "image/jpeg",
            .webp => "image/webp",
        };
    }
};

/// Larger bitmaps don't encode (256 MB of pixels).
const max_encoded_area = 64 * 1024 * 1024;

/// The bitmap as a file. `quality` counts from 0 to 1, any other is the
/// format's default. Null when there is no bitmap (zero or too large a size).
pub fn encode(allocator: Allocator, bitmap: Bitmap, format: Format, quality_: ?f64) !?[]u8 {
    if (!Surface.hasBitmap(bitmap.width, bitmap.height)) return null;
    if (@as(u64, bitmap.width) * bitmap.height > max_encoded_area) return null;

    const quality: ?f64 = if (quality_) |q| (if (q >= 0 and q <= 1) q else null) else null;
    // JPEG has no alpha: Blink lays the picture on black.
    const rgba = try bitmap.converted(allocator, format == .jpeg);
    defer allocator.free(rgba);
    const icc = bitmap.color_space.icc();

    switch (format) {
        .png => {
            var out: Output = undefined;
            // An sRGB canvas' PNG has no profile.
            const profile = if (bitmap.color_space == .srgb) "" else icc;
            if (!lp_png_encode(rgba.ptr, bitmap.width, bitmap.height, bitmap.is_opaque, profile.ptr, profile.len, &out)) return error.EncodingFailed;
            defer lp_image_free(out.ptr, out.len);
            return try allocator.dupe(u8, out.ptr[0..out.len]);
        },
        .jpeg => {
            var len: usize = 0;
            const q: c_int = if (quality) |q| @intFromFloat(q * 100 + 0.5) else 92;
            // The format's limit.
            if (bitmap.width > 65500 or bitmap.height > 65500) return null;
            const file = lp_jpeg_encode(rgba.ptr, bitmap.width, bitmap.height, q, icc.ptr, @intCast(icc.len), &len) orelse return error.EncodingFailed;
            defer lp_codec_free(file);
            return try allocator.dupe(u8, file[0..len]);
        },
        .webp => {
            var len: usize = 0;
            const q = quality orelse 0.8;
            if (bitmap.width > 16383 or bitmap.height > 16383) return null;
            const file = lp_webp_encode(rgba.ptr, bitmap.width, bitmap.height, @floatCast(q * 100), @intFromBool(q == 1), &len) orelse return error.EncodingFailed;
            defer lp_codec_free(file);
            return try extendedWebp(allocator, bitmap.width, bitmap.height, file[0..len], icc);
        },
    }
}

/// libwebp's file with a color profile, as Skia muxes it: VP8X, ICCP, then
/// the image's own chunks.
fn extendedWebp(allocator: Allocator, width: u32, height: u32, file: []const u8, icc: []const u8) ![]u8 {
    var body = file[12..];
    var has_alpha = false;
    if (std.mem.eql(u8, body[0..4], "VP8X")) {
        body = body[18..];
        has_alpha = true;
    } else if (std.mem.eql(u8, body[0..4], "VP8L")) {
        // alpha_is_used, after the signature byte and two 14-bit sizes
        has_alpha = body[8 + 4] & 0x10 != 0;
    }
    std.debug.assert(icc.len % 2 == 0);

    var out: std.Io.Writer.Allocating = try .initCapacity(allocator, file.len + icc.len + 64);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("RIFF");
    try w.writeInt(u32, @intCast(4 + 18 + 8 + icc.len + body.len), .little);
    try w.writeAll("WEBPVP8X");
    try w.writeInt(u32, 10, .little);
    try w.writeInt(u32, @as(u32, 0x20) | @as(u32, if (has_alpha) 0x10 else 0), .little);
    try w.writeInt(u24, @intCast(width - 1), .little);
    try w.writeInt(u24, @intCast(height - 1), .little);
    try w.writeAll("ICCP");
    try w.writeInt(u32, @intCast(icc.len), .little);
    try w.writeAll(icc);
    try w.writeAll(body);
    return out.toOwnedSlice();
}

/// A `data:` URL for the bitmap, or "data:," when there is none.
pub fn dataUrl(allocator: Allocator, bitmap: Bitmap, format: Format, quality: ?f64) ![]const u8 {
    const bytes = (try encode(allocator, bitmap, format, quality)) orelse return "data:,";
    defer allocator.free(bytes);
    const encoder = std.base64.standard.Encoder;
    const mime = format.mime();
    const out = try allocator.alloc(u8, "data:;base64,".len + mime.len + encoder.calcSize(bytes.len));
    const prefix = std.fmt.bufPrint(out, "data:{s};base64,", .{mime}) catch unreachable;
    _ = encoder.encode(out[prefix.len..], bytes);
    return out;
}

/// The largest image decoded, in pixels: what a canvas may hold.
const max_decoded_area = 32 * 1024 * 1024;

pub const Decoded = struct {
    width: u32,
    height: u32,
    pixels: []u8,
    premultiplied: bool,

    pub fn deinit(self: Decoded, allocator: Allocator) void {
        allocator.free(self.pixels);
    }

    fn premultiply(self: *Decoded) void {
        if (self.premultiplied) return;
        self.premultiplied = true;
        var i: usize = 0;
        while (i < self.pixels.len) : (i += 4) {
            const p = self.pixels[i..][0..4];
            p.* = Surface.premul(p.*);
        }
    }
};

/// The pixels of a PNG, JPEG, WebP, GIF, BMP or ICO file, an animation's
/// first frame. Null when it isn't one, or doesn't decode.
pub fn decode(allocator: Allocator, file: []const u8, premultiply: bool) !?Decoded {
    var out = (try decodeAny(allocator, file, premultiply)) orelse return null;
    if (premultiply) out.premultiply();
    return out;
}

fn decodeAny(allocator: Allocator, file: []const u8, premultiply: bool) !?Decoded {
    if (file.len < 12) return null;
    if (std.mem.eql(u8, file[0..4], "\x89PNG") or std.mem.eql(u8, file[0..4], "GIF8")) {
        var out: Output = undefined;
        if (!lp_image_decode(file.ptr, file.len, &out)) return null;
        defer lp_image_free(out.ptr, out.len);
        return .{ .width = out.width, .height = out.height, .pixels = try allocator.dupe(u8, out.ptr[0..out.len]), .premultiplied = false };
    }
    if (file[0] == 0xff and file[1] == 0xd8) {
        var width: u32 = 0;
        var height: u32 = 0;
        const pixels = lp_jpeg_decode(file.ptr, file.len, max_decoded_area, &width, &height) orelse return null;
        defer lp_codec_free(pixels);
        return try oriented(allocator, width, height, pixels[0 .. @as(usize, width) * height * 4], image_dimensions.orientation(file));
    }
    if (std.mem.eql(u8, file[0..4], "RIFF") and std.mem.eql(u8, file[8..12], "WEBP")) {
        var width: u32 = 0;
        var height: u32 = 0;
        const pixels = lp_webp_decode(file.ptr, file.len, max_decoded_area, @intFromBool(premultiply), &width, &height) orelse return null;
        defer lp_codec_free(pixels);
        return .{ .width = width, .height = height, .pixels = try allocator.dupe(u8, pixels[0 .. @as(usize, width) * height * 4]), .premultiplied = premultiply };
    }
    if (file[0] == 'B' and file[1] == 'M') {
        if (file.len < 14) return null;
        return decodeDib(allocator, file[14..], .{ .offset = std.mem.readInt(u32, file[10..14], .little) -| 14 });
    }
    if (std.mem.eql(u8, file[0..4], "\x00\x00\x01\x00")) return decodeIco(allocator, file, premultiply);
    return null;
}

/// A JPEG turned the way its Exif orientation says (1 to 8).
fn oriented(allocator: Allocator, w: u32, h: u32, src: []const u8, orientation: u8) !Decoded {
    const out = try allocator.alloc(u8, src.len);
    const swapped = orientation >= 5;
    const out_w = if (swapped) h else w;
    const out_h = if (swapped) w else h;
    if (orientation <= 1) {
        @memcpy(out, src);
    } else for (0..out_h) |y| {
        for (0..out_w) |x| {
            const rx = out_w - 1 - x;
            const ry = out_h - 1 - y;
            const sx, const sy = switch (orientation) {
                2 => .{ rx, y },
                3 => .{ rx, ry },
                4 => .{ x, ry },
                5 => .{ y, x },
                6 => .{ y, rx },
                7 => .{ ry, rx },
                else => .{ ry, x },
            };
            out[(y * out_w + x) * 4 ..][0..4].* = src[(sy * w + sx) * 4 ..][0..4].*;
        }
    }
    return .{ .width = out_w, .height = out_h, .pixels = out, .premultiplied = true };
}

const DibOptions = struct {
    /// Where the pixels start, from the header (0: right after it).
    offset: u32 = 0,
    /// Inside an ICO: twice as high, an AND mask below the colors.
    icon: bool = false,
};

/// A BMP's or icon's bitmap, uncompressed. Null for one that isn't.
fn decodeDib(allocator: Allocator, dib: []const u8, opts: DibOptions) !?Decoded {
    if (dib.len < 40) return null;
    const header = std.mem.readInt(u32, dib[0..4], .little);
    if (header < 40 or header > dib.len) return null;
    const signed_h = std.mem.readInt(i32, dib[8..12], .little);
    const w = std.math.cast(u32, std.mem.readInt(i32, dib[4..8], .little)) orelse return null;
    var h: u32 = @abs(signed_h);
    if (opts.icon) h /= 2;
    const bpp = std.mem.readInt(u16, dib[14..16], .little);
    const compression = std.mem.readInt(u32, dib[16..20], .little);
    if (w == 0 or h == 0 or @as(u64, w) * h > max_decoded_area) return null;
    // BI_RGB, and BI_BITFIELDS with the usual masks
    const bitfields = compression == 3 or compression == 6;
    if (compression != 0 and !bitfields) return null;

    var pos: usize = header;
    var masks: [4]u32 = if (bpp == 16) .{ 0x7c00, 0x3e0, 0x1f, 0 } else .{ 0xff0000, 0xff00, 0xff, if (opts.icon) 0xff000000 else 0 };
    if (bitfields) {
        const n: usize = if (compression == 6 or header >= 56) 4 else 3;
        if (dib.len < 40 + n * 4) return null;
        for (0..n) |i| masks[i] = std.mem.readInt(u32, dib[40 + i * 4 ..][0..4], .little);
        if (header == 40) pos += n * 4;
    }
    var palette: []const u8 = &.{};
    if (bpp <= 8) {
        const used = std.mem.readInt(u32, dib[32..36], .little);
        const count = if (used == 0) @as(u32, 1) << @intCast(bpp) else @min(used, 256);
        if (pos + count * 4 > dib.len) return null;
        palette = dib[pos..][0 .. count * 4];
        pos += count * 4;
    }
    if (opts.offset > 0) pos = opts.offset;
    const stride = (@as(usize, w) * bpp + 31) / 32 * 4;

    const out = try allocator.alloc(u8, @as(usize, w) * h * 4);
    @memset(out, 0);
    var any_alpha = false;
    for (0..h) |j| {
        const y = if (signed_h < 0) j else h - 1 - j;
        const at = pos + j * stride;
        // A file cut short keeps the rows it has.
        if (at + stride > dib.len) break;
        const row = dib[at..][0..stride];
        for (0..w) |x| {
            const o = out[(y * w + x) * 4 ..][0..4];
            switch (bpp) {
                1, 4, 8 => {
                    const bit = x * bpp;
                    const shift: u3 = @intCast(8 - bpp - bit % 8);
                    const index: usize = (row[bit / 8] >> shift) & @as(u8, @truncate((@as(u16, 1) << @intCast(bpp)) - 1));
                    if (index * 4 + 3 > palette.len) continue;
                    o.* = .{ palette[index * 4 + 2], palette[index * 4 + 1], palette[index * 4], 255 };
                },
                16 => {
                    const v: u32 = std.mem.readInt(u16, row[x * 2 ..][0..2], .little);
                    o.* = .{ masked(v, masks[0]), masked(v, masks[1]), masked(v, masks[2]), 255 };
                },
                24 => o.* = .{ row[x * 3 + 2], row[x * 3 + 1], row[x * 3], 255 },
                32 => {
                    const v = std.mem.readInt(u32, row[x * 4 ..][0..4], .little);
                    o.* = .{ masked(v, masks[0]), masked(v, masks[1]), masked(v, masks[2]), if (masks[3] == 0) 255 else masked(v, masks[3]) };
                    any_alpha = any_alpha or o[3] != 0;
                },
                else => {
                    allocator.free(out);
                    return null;
                },
            }
        }
    }
    if (bpp == 32 and masks[3] != 0 and !any_alpha) {
        // No alpha at all: the field is unused.
        var i: usize = 3;
        while (i < out.len) : (i += 4) out[i] = 255;
    }
    if (opts.icon and bpp < 32) {
        const mask_stride = (@as(usize, w) + 31) / 32 * 4;
        const mask = pos + stride * h;
        for (0..h) |j| {
            const at = mask + j * mask_stride;
            if (at + mask_stride > dib.len) break;
            for (0..w) |x| {
                if (dib[at + x / 8] >> @intCast(7 - x % 8) & 1 != 0) {
                    out[((h - 1 - j) * w + x) * 4 ..][0..4].* = @splat(0);
                }
            }
        }
    }
    return .{ .width = w, .height = h, .pixels = out, .premultiplied = false };
}

/// The bits of `v` under `mask`, as 8.
fn masked(v: u32, mask: u32) u8 {
    if (mask == 0) return 0;
    const max = mask >> @intCast(@ctz(mask));
    const bits = (v & mask) >> @intCast(@ctz(mask));
    return @intCast(@as(u64, bits) * 255 / max);
}

/// An icon's largest picture, the deepest of those.
fn decodeIco(allocator: Allocator, file: []const u8, premultiply: bool) error{OutOfMemory}!?Decoded {
    const count = std.mem.readInt(u16, file[4..6], .little);
    var best: ?[]const u8 = null;
    var best_rank: u64 = 0;
    for (0..count) |i| {
        const at = 6 + i * 16;
        if (at + 16 > file.len) break;
        const e = file[at..][0..16];
        const w: u64 = if (e[0] == 0) 256 else e[0];
        const h: u64 = if (e[1] == 0) 256 else e[1];
        const size = std.mem.readInt(u32, e[8..12], .little);
        const offset = std.mem.readInt(u32, e[12..16], .little);
        if (offset >= file.len or size > file.len - offset) continue;
        const rank = w * h * 256 + std.mem.readInt(u16, e[6..8], .little);
        if (best == null or rank > best_rank) {
            best = file[offset..][0..size];
            best_rank = rank;
        }
    }
    const picture = best orelse return null;
    if (std.mem.startsWith(u8, picture, "\x89PNG")) return decodeAny(allocator, picture, premultiply);
    return decodeDib(allocator, picture, .{ .icon = true });
}
