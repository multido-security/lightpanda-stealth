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

//! PNG encoding of canvas pixels for toDataURL, toBlob and convertToBlob:
//! 8-bit RGBA, every row with the Up filter, deflated in one zlib stream
//! that is sync-flushed into one IDAT and finished in a second, which is
//! how Chrome lays its canvas PNGs out.
//!
//! Also decoding, for the PNGs color fonts hold (CBDT glyphs).

const std = @import("std");

const zlib = @import("../../../sys/zlib.zig");

const Allocator = std.mem.Allocator;

const Z_SYNC_FLUSH: c_int = 2;

/// Encodes unpremultiplied RGBA rows (`width * 4` bytes each).
pub fn encode(allocator: Allocator, width: u32, height: u32, rgba: []const u8) ![]u8 {
    std.debug.assert(rgba.len == @as(usize, width) * height * 4);
    const stride = @as(usize, width) * 4;

    // Filtered scanlines: a filter byte, then each byte minus the one above.
    const raw = try allocator.alloc(u8, (stride + 1) * height);
    defer allocator.free(raw);
    for (0..height) |y| {
        const out = raw[y * (stride + 1) ..][0 .. stride + 1];
        out[0] = 2;
        const row = rgba[y * stride ..][0..stride];
        if (y == 0) {
            @memcpy(out[1..], row);
        } else {
            const above = rgba[(y - 1) * stride ..][0..stride];
            for (out[1..], row, above) |*o, r, a| o.* = r -% a;
        }
    }

    var stream: zlib.z_stream = .{};
    if (zlib.deflateInit2_(&stream, 1, zlib.Z_DEFLATED, zlib.MAX_WBITS, 8, zlib.Z_DEFAULT_STRATEGY, zlib.zlibVersion(), @sizeOf(zlib.z_stream)) != zlib.Z_OK) {
        return error.OutOfMemory;
    }
    defer _ = zlib.deflateEnd(&stream);

    const bound = raw.len + raw.len / 8 + 128;
    const deflated = try allocator.alloc(u8, bound);
    defer allocator.free(deflated);
    stream.next_in = raw.ptr;
    stream.avail_in = @intCast(raw.len);
    stream.next_out = deflated.ptr;
    stream.avail_out = @intCast(deflated.len);
    if (zlib.deflate(&stream, Z_SYNC_FLUSH) != zlib.Z_OK) return error.OutOfMemory;
    const first_len = deflated.len - stream.avail_out;
    if (zlib.deflate(&stream, zlib.Z_FINISH) != zlib.Z_STREAM_END) return error.OutOfMemory;
    const total_len = deflated.len - stream.avail_out;

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("\x89PNG\r\n\x1a\n");
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = 8; // bit depth
    ihdr[9] = 6; // RGBA
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    try chunk(w, "IHDR", &ihdr);
    try chunk(w, "IDAT", deflated[0..first_len]);
    try chunk(w, "IDAT", deflated[first_len..total_len]);
    try chunk(w, "IEND", "");
    return out.toOwnedSlice();
}

fn chunk(w: *std.Io.Writer, kind: *const [4]u8, data: []const u8) !void {
    try w.writeInt(u32, @intCast(data.len), .big);
    try w.writeAll(kind);
    try w.writeAll(data);
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);
    try w.writeInt(u32, crc.final(), .big);
}

pub const Decoded = struct {
    width: u32,
    height: u32,
    /// RGBA8, not premultiplied.
    pixels: []u8,

    pub fn deinit(self: *Decoded, allocator: Allocator) void {
        allocator.free(self.pixels);
    }
};

pub const DecodeError = error{ InvalidPng, UnsupportedPng, OutOfMemory };

/// Largest image decoded (in pixels): color glyphs are small.
const max_decode_pixels = 16 * 1024 * 1024;

/// Decodes a PNG that isn't interlaced: grayscale, RGB, palette, each with
/// or without alpha (tRNS included), at any bit depth (16-bit samples keep
/// their high byte, as libpng's strip does).
pub fn decode(allocator: Allocator, data: []const u8) DecodeError!Decoded {
    if (data.len < 8 or !std.mem.eql(u8, data[0..8], "\x89PNG\r\n\x1a\n")) return error.InvalidPng;
    var pos: usize = 8;
    var width: u32 = 0;
    var height: u32 = 0;
    var depth: u8 = 0;
    var color: u8 = 0;
    var palette: []const u8 = &.{};
    var trns: []const u8 = &.{};
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(allocator);
    var seen_header = false;
    while (true) {
        if (data.len - pos < 12) return error.InvalidPng;
        const len = std.mem.readInt(u32, data[pos..][0..4], .big);
        const kind = data[pos + 4 ..][0..4];
        if (len > data.len - pos - 12) return error.InvalidPng;
        const body = data[pos + 8 ..][0..len];
        pos += 12 + len;
        if (std.mem.eql(u8, kind, "IHDR")) {
            if (len < 13) return error.InvalidPng;
            width = std.mem.readInt(u32, body[0..4], .big);
            height = std.mem.readInt(u32, body[4..8], .big);
            depth = body[8];
            color = body[9];
            if (body[12] != 0) return error.UnsupportedPng;
            seen_header = true;
        } else if (std.mem.eql(u8, kind, "PLTE")) {
            palette = body;
        } else if (std.mem.eql(u8, kind, "tRNS")) {
            trns = body;
        } else if (std.mem.eql(u8, kind, "IDAT")) {
            try idat.appendSlice(allocator, body);
        } else if (std.mem.eql(u8, kind, "IEND")) {
            break;
        }
    }
    if (!seen_header or width == 0 or height == 0) return error.InvalidPng;
    if (@as(u64, width) * height > max_decode_pixels) return error.UnsupportedPng;
    const channels: u32 = switch (color) {
        0 => 1,
        2 => 3,
        3 => 1,
        4 => 2,
        6 => 4,
        else => return error.InvalidPng,
    };
    const depth_ok = switch (color) {
        0 => depth == 1 or depth == 2 or depth == 4 or depth == 8 or depth == 16,
        3 => depth == 1 or depth == 2 or depth == 4 or depth == 8,
        else => depth == 8 or depth == 16,
    };
    if (!depth_ok) return error.InvalidPng;
    if (color == 3 and palette.len < 3) return error.InvalidPng;

    const bits_per_pixel = channels * depth;
    const stride: usize = (@as(usize, width) * bits_per_pixel + 7) / 8;
    // Bytes per complete pixel, at least 1: the filters' left neighbor.
    const bpp: usize = @max(1, bits_per_pixel / 8);
    const raw = try allocator.alloc(u8, (stride + 1) * height);
    defer allocator.free(raw);
    try inflateAll(idat.items, raw);

    const pixels = try allocator.alloc(u8, @as(usize, width) * height * 4);
    errdefer allocator.free(pixels);
    const line = try allocator.alloc(u8, stride);
    defer allocator.free(line);
    const prev = try allocator.alloc(u8, stride);
    defer allocator.free(prev);
    @memset(prev, 0);
    for (0..height) |y| {
        const filter = raw[y * (stride + 1)];
        @memcpy(line, raw[y * (stride + 1) + 1 ..][0..stride]);
        try unfilter(filter, line, prev, bpp);
        const out = pixels[y * width * 4 ..][0 .. @as(usize, width) * 4];
        expandRow(out, line, width, color, depth, palette, trns);
        @memcpy(prev, line);
    }
    return .{ .width = width, .height = height, .pixels = pixels };
}

fn inflateAll(input: []const u8, out: []u8) DecodeError!void {
    var stream: zlib.z_stream = .{};
    if (zlib.inflateInit2_(&stream, zlib.MAX_WBITS, zlib.zlibVersion(), @sizeOf(zlib.z_stream)) != zlib.Z_OK) return error.OutOfMemory;
    defer _ = zlib.inflateEnd(&stream);
    stream.next_in = @constCast(input.ptr);
    stream.avail_in = @intCast(input.len);
    stream.next_out = out.ptr;
    stream.avail_out = @intCast(out.len);
    const rc = zlib.inflate(&stream, zlib.Z_FINISH);
    // The image data must fill every row (more is ignored).
    if (stream.avail_out != 0) return error.InvalidPng;
    if (rc != zlib.Z_STREAM_END and rc != zlib.Z_OK and rc != zlib.Z_BUF_ERROR) return error.InvalidPng;
}

fn unfilter(filter: u8, line: []u8, prev: []const u8, bpp: usize) DecodeError!void {
    switch (filter) {
        0 => {},
        1 => for (bpp..line.len) |i| {
            line[i] +%= line[i - bpp];
        },
        2 => for (line, prev) |*v, b| {
            v.* +%= b;
        },
        3 => for (line, 0..) |*v, i| {
            const a: u16 = if (i >= bpp) line[i - bpp] else 0;
            v.* +%= @intCast((a + prev[i]) / 2);
        },
        4 => for (line, 0..) |*v, i| {
            const a: i16 = if (i >= bpp) line[i - bpp] else 0;
            const b: i16 = prev[i];
            const c: i16 = if (i >= bpp) prev[i - bpp] else 0;
            const p = a + b - c;
            const pa = @abs(p - a);
            const pb = @abs(p - b);
            const pc = @abs(p - c);
            const pred: i16 = if (pa <= pb and pa <= pc) a else if (pb <= pc) b else c;
            v.* +%= @intCast(pred);
        },
        else => return error.InvalidPng,
    }
}

/// One row of samples to RGBA8.
fn expandRow(out: []u8, line: []const u8, width: u32, color: u8, depth: u8, palette: []const u8, trns: []const u8) void {
    for (0..width) |x| {
        const px = out[x * 4 ..][0..4];
        switch (color) {
            0, 3 => {
                const v = subSample(line, x, depth);
                if (color == 3) {
                    const i: usize = v;
                    if (i * 3 + 2 < palette.len) {
                        px.* = .{ palette[i * 3], palette[i * 3 + 1], palette[i * 3 + 2], if (i < trns.len) trns[i] else 255 };
                    } else {
                        px.* = .{ 0, 0, 0, 255 };
                    }
                } else {
                    const max: u16 = if (depth == 16) 255 else (@as(u16, 1) << @intCast(depth)) - 1;
                    const g: u8 = @intCast(@as(u16, v) * 255 / max);
                    var a: u8 = 255;
                    if (trns.len >= 2) {
                        const key = std.mem.readInt(u16, trns[0..2], .big);
                        if (depth == 16) {
                            if (std.mem.readInt(u16, line[x * 2 ..][0..2], .big) == key) a = 0;
                        } else if (v == key) a = 0;
                    }
                    px.* = .{ g, g, g, a };
                }
            },
            2 => {
                const n: usize = if (depth == 16) 2 else 1;
                const s = line[x * 3 * n ..][0 .. 3 * n];
                px.* = .{ s[0], s[n], s[2 * n], 255 };
                if (trns.len >= 6) {
                    const same = if (depth == 16)
                        std.mem.eql(u8, s, trns[0..6])
                    else
                        s[0] == trns[1] and s[1] == trns[3] and s[2] == trns[5] and trns[0] == 0 and trns[2] == 0 and trns[4] == 0;
                    if (same) px[3] = 0;
                }
            },
            4 => {
                const n: usize = if (depth == 16) 2 else 1;
                const s = line[x * 2 * n ..][0 .. 2 * n];
                px.* = .{ s[0], s[0], s[0], s[n] };
            },
            6 => {
                const n: usize = if (depth == 16) 2 else 1;
                const s = line[x * 4 * n ..][0 .. 4 * n];
                px.* = .{ s[0], s[n], s[2 * n], s[3 * n] };
            },
            else => unreachable,
        }
    }
}

/// Sample `x` of a one-channel row: the high byte at 16 bits.
fn subSample(line: []const u8, x: usize, depth: u8) u8 {
    return switch (depth) {
        8 => line[x],
        16 => line[x * 2],
        else => blk: {
            const per_byte = 8 / depth;
            const byte = line[x / per_byte];
            const shift: u3 = @intCast(8 - depth * (1 + x % per_byte));
            const mask: u8 = @intCast((@as(u16, 1) << @intCast(depth)) - 1);
            break :blk (byte >> shift) & mask;
        },
    };
}

const testing = std.testing;

test "png: decodes what it encodes" {
    const rgba = [_]u8{ 255, 0, 0, 255, 0, 255, 0, 128, 0, 0, 255, 0, 10, 20, 30, 40, 50, 60, 70, 80, 90, 100, 110, 120 };
    const encoded = try encode(testing.allocator, 3, 2, &rgba);
    defer testing.allocator.free(encoded);
    var d = try decode(testing.allocator, encoded);
    defer d.deinit(testing.allocator);
    try testing.expectEqual(3, d.width);
    try testing.expectEqual(2, d.height);
    try testing.expectEqualSlices(u8, &rgba, d.pixels);
}

test "png: palette, transparency and filters" {
    // A 4x2 two-bit palette image with tRNS: rows filtered None and Paeth.
    const palette = [_]u8{ 255, 0, 0, 0, 255, 0, 0, 0, 255, 9, 9, 9 };
    const trns = [_]u8{ 255, 128 };
    // Indices 0,1,2,3 then 3,2,1,0; Paeth over the row above.
    const row0 = [_]u8{ 0, 0b00_01_10_11 };
    const target1: u8 = 0b11_10_01_00;
    // Paeth's predictor for the first byte is the byte above (no left).
    const row1 = [_]u8{ 4, target1 -% row0[1] };
    var raw: [4]u8 = undefined;
    @memcpy(raw[0..2], &row0);
    @memcpy(raw[2..4], &row1);
    var deflated: [64]u8 = undefined;
    var stream: zlib.z_stream = .{};
    try testing.expectEqual(zlib.Z_OK, zlib.deflateInit2_(&stream, 6, zlib.Z_DEFLATED, zlib.MAX_WBITS, 8, zlib.Z_DEFAULT_STRATEGY, zlib.zlibVersion(), @sizeOf(zlib.z_stream)));
    stream.next_in = &raw;
    stream.avail_in = raw.len;
    stream.next_out = &deflated;
    stream.avail_out = deflated.len;
    try testing.expectEqual(zlib.Z_STREAM_END, zlib.deflate(&stream, zlib.Z_FINISH));
    const n = deflated.len - stream.avail_out;
    _ = zlib.deflateEnd(&stream);

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll("\x89PNG\r\n\x1a\n");
    const ihdr = [_]u8{ 0, 0, 0, 4, 0, 0, 0, 2, 2, 3, 0, 0, 0 };
    try chunk(w, "IHDR", &ihdr);
    try chunk(w, "PLTE", &palette);
    try chunk(w, "tRNS", &trns);
    try chunk(w, "IDAT", deflated[0..n]);
    try chunk(w, "IEND", "");

    var d = try decode(testing.allocator, out.written());
    defer d.deinit(testing.allocator);
    try testing.expectEqualSlices(u8, &.{
        255, 0, 0, 255, 0, 255, 0,   128, 0, 0,   255, 255, 9,   9, 9, 255,
        9,   9, 9, 255, 0, 0,   255, 255, 0, 255, 0,   128, 255, 0, 0, 255,
    }, d.pixels);
    try testing.expectError(error.InvalidPng, decode(testing.allocator, "nope"));
}
