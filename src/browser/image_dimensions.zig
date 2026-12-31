// Copyright (C) 2026 Lightpanda (Selecy SAS)
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU Affero General Public License as published
// by the Free Software Foundation, either version 3 of the License, or
// (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU Affero General Public License for more details.
//
// You should have received a copy of the GNU Affero General Public License
// along with this program.  If not, see <https://www.gnu.org/licenses/>.

const std = @import("std");

pub const Dimensions = struct { width: u32, height: u32 };

/// Read only the image header. The caller supplies a bounded prefix; an
/// unsupported format or a JPEG with its SOF beyond that prefix has no known
/// dimensions. No bitmap data is decoded.
pub fn parse(bytes: []const u8) ?Dimensions {
    if (bytes.len >= 24 and std.mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n") and
        std.mem.eql(u8, bytes[8..12], "\x00\x00\x00\x0d") and std.mem.eql(u8, bytes[12..16], "IHDR"))
    {
        return valid(std.mem.readInt(u32, bytes[16..20], .big), std.mem.readInt(u32, bytes[20..24], .big));
    }

    if (bytes.len >= 10 and (std.mem.eql(u8, bytes[0..6], "GIF87a") or std.mem.eql(u8, bytes[0..6], "GIF89a"))) {
        return valid(std.mem.readInt(u16, bytes[6..8], .little), std.mem.readInt(u16, bytes[8..10], .little));
    }

    if (bytes.len >= 4 and bytes[0] == 0xff and bytes[1] == 0xd8) {
        return jpeg(bytes);
    }

    if (bytes.len >= 25 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP")) {
        if (bytes.len >= 30 and std.mem.eql(u8, bytes[12..16], "VP8X")) {
            const width = @as(u32, bytes[24]) | @as(u32, bytes[25]) << 8 | @as(u32, bytes[26]) << 16;
            const height = @as(u32, bytes[27]) | @as(u32, bytes[28]) << 8 | @as(u32, bytes[29]) << 16;
            return valid(width + 1, height + 1);
        }
        if (bytes.len >= 30 and std.mem.eql(u8, bytes[12..16], "VP8 ") and std.mem.eql(u8, bytes[23..26], "\x9d\x01\x2a")) {
            return valid(std.mem.readInt(u16, bytes[26..28], .little) & 0x3fff, std.mem.readInt(u16, bytes[28..30], .little) & 0x3fff);
        }
        if (std.mem.eql(u8, bytes[12..16], "VP8L") and bytes[20] == 0x2f) {
            const width = @as(u32, bytes[21]) | (@as(u32, bytes[22]) & 0x3f) << 8;
            const height = @as(u32, bytes[22]) >> 6 | @as(u32, bytes[23]) << 2 | (@as(u32, bytes[24]) & 0x0f) << 10;
            return valid(width + 1, height + 1);
        }
    }

    if (bytes.len >= 26 and std.mem.eql(u8, bytes[0..2], "BM") and std.mem.readInt(u32, bytes[14..18], .little) >= 40) {
        // Rows run upwards, unless the height is negative.
        return valid(@abs(std.mem.readInt(i32, bytes[18..22], .little)), @abs(std.mem.readInt(i32, bytes[22..26], .little)));
    }

    if (bytes.len >= 22 and std.mem.eql(u8, bytes[0..4], "\x00\x00\x01\x00")) {
        return ico(bytes);
    }

    if (isUnsupported(bytes)) {
        return avif(bytes);
    }
    return null;
}

/// Whether a file that ends here is an image to Blink (a load event), however
/// little of it draws. A PNG must reach its pixels, a GIF its first frame, a
/// JPEG its first scan, and a WebP must be whole.
pub fn loads(bytes: []const u8) bool {
    if (std.mem.startsWith(u8, bytes, "\x89PNG")) {
        var at: usize = 8;
        while (at + 8 <= bytes.len) {
            const len = std.mem.readInt(u32, bytes[at..][0..4], .big);
            const name = bytes[at + 4 ..][0..4];
            if (std.mem.eql(u8, name, "IDAT")) return at > 8;
            if (std.mem.eql(u8, name, "IEND")) return false;
            const next = at + 12 + @as(usize, len);
            if (next > bytes.len) return false;
            // A chunk the pixels need (its name starts with a capital).
            if (std.ascii.isUpper(name[0]) and std.hash.Crc32.hash(bytes[at + 4 .. next - 4]) != std.mem.readInt(u32, bytes[next - 4 ..][0..4], .big)) return false;
            at = next;
        }
        return false;
    }
    if (std.mem.startsWith(u8, bytes, "\xff\xd8")) {
        // Up to its first scan's header.
        var at: usize = 2;
        while (at + 4 <= bytes.len) {
            if (bytes[at] != 0xff) return true;
            const marker = bytes[at + 1];
            if (marker == 0xff) {
                at += 1;
                continue;
            }
            const next = at + 2 + @as(usize, std.mem.readInt(u16, bytes[at + 2 ..][0..2], .big));
            if (marker == 0xda) return next <= bytes.len;
            at = next;
        }
        return false;
    }
    if (std.mem.startsWith(u8, bytes, "GIF8")) {
        if (bytes.len < 13) return false;
        var at: usize = 13 + colorTable(bytes[10]);
        while (at < bytes.len) switch (bytes[at]) {
            0x2c => return at + 10 <= bytes.len,
            0x21 => {
                at += 2;
                while (at < bytes.len and bytes[at] != 0) at += 1 + @as(usize, bytes[at]);
                at += 1;
            },
            else => return false,
        };
        return false;
    }
    if (bytes.len >= 12 and std.mem.startsWith(u8, bytes, "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP")) {
        return bytes.len >= @as(u64, std.mem.readInt(u32, bytes[4..8], .little)) + 8;
    }
    return true;
}

/// The size in bytes of the color table that a GIF's flags announce.
fn colorTable(flags: u8) usize {
    return if (flags & 0x80 == 0) 0 else @as(usize, 6) << @as(u3, @truncate(flags));
}

/// Whether a PNG goes on to its end, its pixels undamaged. Any other fails to
/// become an ImageBitmap, though an <img> draws what there is of it.
pub fn isWholePng(bytes: []const u8) bool {
    var at: usize = 8;
    while (at + 12 <= bytes.len) {
        const next = at + 12 + @as(usize, std.mem.readInt(u32, bytes[at..][0..4], .big));
        const name = bytes[at + 4 ..][0..4];
        if (next > bytes.len) return false;
        if (std.mem.eql(u8, name, "IEND")) return true;
        if (std.ascii.isUpper(name[0]) and std.hash.Crc32.hash(bytes[at + 4 .. next - 4]) != std.mem.readInt(u32, bytes[next - 4 ..][0..4], .big)) return false;
        at = next;
    }
    return false;
}

/// An AVIF: its size is known, its pixels aren't decoded.
pub fn isUnsupported(bytes: []const u8) bool {
    return bytes.len >= 12 and std.mem.eql(u8, bytes[4..8], "ftyp") and
        (std.mem.eql(u8, bytes[8..12], "avif") or std.mem.eql(u8, bytes[8..12], "avis"));
}

/// The largest `ispe` (image spatial extents) property: a grid's tiles have
/// smaller ones.
fn avif(bytes: []const u8) ?Dimensions {
    var best: ?Dimensions = null;
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, bytes, at, "ispe")) |i| {
        at = i + 4;
        if (bytes.len < i + 16) break;
        const size = valid(std.mem.readInt(u32, bytes[i + 8 ..][0..4], .big), std.mem.readInt(u32, bytes[i + 12 ..][0..4], .big)) orelse continue;
        if (best == null or @as(u64, size.width) * size.height > @as(u64, best.?.width) * best.?.height) best = size;
    }
    return best;
}

/// The largest picture of an icon.
fn ico(bytes: []const u8) ?Dimensions {
    var best: ?Dimensions = null;
    for (0..std.mem.readInt(u16, bytes[4..6], .little)) |i| {
        const at = 6 + i * 16;
        if (at + 16 > bytes.len) break;
        // 0 stands for 256.
        const width: u32 = if (bytes[at] == 0) 256 else bytes[at];
        const height: u32 = if (bytes[at + 1] == 0) 256 else bytes[at + 1];
        if (best == null or width * height > best.?.width * best.?.height) {
            best = .{ .width = width, .height = height };
        }
    }
    return best;
}

/// An SVG document's size as an image: its root element's width and height. A
/// missing one follows from the viewBox's ratio, or else is the CSS default
/// for a replaced element's (300 by 150). Null when it isn't an SVG.
pub fn svgImage(bytes: []const u8) ?Dimensions {
    return svgImageIn(bytes, 300, 150);
}

/// The same with a default size of its own: a canvas has its size for one.
pub fn svgImageIn(bytes: []const u8, default_width: f64, default_height: f64) ?Dimensions {
    var rest = bytes;
    if (std.mem.startsWith(u8, rest, "\xef\xbb\xbf")) rest = rest[3..];
    // The prolog: an XML declaration, comments, a doctype.
    while (true) {
        rest = std.mem.trimStart(u8, rest, " \t\r\n");
        const close: []const u8 = if (std.mem.startsWith(u8, rest, "<?"))
            "?>"
        else if (std.mem.startsWith(u8, rest, "<!--"))
            "-->"
        else if (std.mem.startsWith(u8, rest, "<!"))
            ">"
        else
            break;
        const end = std.mem.indexOf(u8, rest, close) orelse return null;
        rest = rest[end + close.len ..];
    }
    if (!std.mem.startsWith(u8, rest, "<svg") or rest.len < 5) return null;
    switch (rest[4]) {
        ' ', '\t', '\r', '\n', '/', '>' => {},
        else => return null,
    }
    const tag_end = std.mem.indexOfScalar(u8, rest, '>') orelse return null;
    const tag = rest[4..tag_end];

    var width: ?f64 = null;
    var height: ?f64 = null;
    var ratio: ?f64 = null;
    var has_namespace = false;
    var it: AttrIterator = .{ .input = tag };
    while (it.next()) |attr| {
        if (std.mem.eql(u8, attr.name, "xmlns")) {
            has_namespace = std.mem.eql(u8, attr.value, "http://www.w3.org/2000/svg");
        } else if (std.mem.eql(u8, attr.name, "width")) {
            width = length(attr.value);
        } else if (std.mem.eql(u8, attr.name, "height")) {
            height = length(attr.value);
        } else if (std.mem.eql(u8, attr.name, "viewBox")) {
            var nums: [4]f64 = undefined;
            var n: usize = 0;
            var parts = std.mem.tokenizeAny(u8, attr.value, " ,\t\r\n");
            while (parts.next()) |part| : (n += 1) {
                if (n == 4) break;
                nums[n] = std.fmt.parseFloat(f64, part) catch break;
            }
            if (n == 4 and nums[2] > 0 and nums[3] > 0) ratio = nums[2] / nums[3];
        }
    }
    if (!has_namespace) return null;
    if (width == null and height == null) {
        if (ratio) |r| {
            // The largest box of that ratio inside the default one.
            width = @min(default_width, default_height * r);
            height = width.? / r;
        }
    } else if (ratio) |r| {
        if (width == null) width = height.? * r;
        if (height == null) height = width.? / r;
    }
    const w = width orelse default_width;
    const h = height orelse default_height;
    if (!(w < 1e7 and h < 1e7)) return null;
    return .{ .width = @intFromFloat(@round(@max(w, 0))), .height = @intFromFloat(@round(@max(h, 0))) };
}

/// An SVG length in px; null for a percentage. The em is the default font's.
fn length(value: []const u8) ?f64 {
    const v = std.mem.trim(u8, value, " \t\r\n");
    var end: usize = 0;
    while (end < v.len and (std.ascii.isDigit(v[end]) or v[end] == '.' or v[end] == '-' or v[end] == '+' or v[end] == 'e' or v[end] == 'E')) : (end += 1) {}
    // An exponent's "e" is part of the number only when digits follow it.
    while (end > 0 and (v[end - 1] == 'e' or v[end - 1] == 'E')) end -= 1;
    const num = std.fmt.parseFloat(f64, v[0..end]) catch return null;
    const unit = v[end..];
    const scale: f64 = if (unit.len == 0 or std.mem.eql(u8, unit, "px"))
        1
    else if (std.mem.eql(u8, unit, "pt"))
        4.0 / 3.0
    else if (std.mem.eql(u8, unit, "pc"))
        16
    else if (std.mem.eql(u8, unit, "in"))
        96
    else if (std.mem.eql(u8, unit, "cm"))
        96.0 / 2.54
    else if (std.mem.eql(u8, unit, "mm"))
        96.0 / 25.4
    else if (std.mem.eql(u8, unit, "em") or std.mem.eql(u8, unit, "rem"))
        16
    else if (std.mem.eql(u8, unit, "ex") or std.mem.eql(u8, unit, "ch"))
        8
    else
        return null;
    return num * scale;
}

const AttrIterator = struct {
    input: []const u8,
    pos: usize = 0,

    const Attr = struct { name: []const u8, value: []const u8 };

    fn next(self: *AttrIterator) ?Attr {
        const in = self.input;
        while (true) {
            while (self.pos < in.len and std.ascii.isWhitespace(in[self.pos])) self.pos += 1;
            if (self.pos >= in.len or in[self.pos] == '/') return null;
            const name_start = self.pos;
            while (self.pos < in.len and !std.ascii.isWhitespace(in[self.pos]) and in[self.pos] != '=' and in[self.pos] != '/') self.pos += 1;
            const name = in[name_start..self.pos];
            while (self.pos < in.len and std.ascii.isWhitespace(in[self.pos])) self.pos += 1;
            if (self.pos >= in.len or in[self.pos] != '=') {
                if (name.len == 0) return null;
                continue;
            }
            self.pos += 1;
            while (self.pos < in.len and std.ascii.isWhitespace(in[self.pos])) self.pos += 1;
            if (self.pos >= in.len) return null;
            const quote = in[self.pos];
            if (quote != '"' and quote != '\'') return null;
            self.pos += 1;
            const value_start = self.pos;
            const close = std.mem.indexOfScalarPos(u8, in, self.pos, quote) orelse return null;
            self.pos = close + 1;
            return .{ .name = name, .value = in[value_start..close] };
        }
    }
};

fn jpeg(bytes: []const u8) ?Dimensions {
    const header = jpegHeader(bytes);
    const size = header.size orelse return null;
    // Browsers apply EXIF orientation by default (image-orientation:
    // from-image); 5-8 are the orientations that rotate by 90°.
    if (header.orientation >= 5) return valid(size.height, size.width);
    return valid(size.width, size.height);
}

/// A JPEG's Exif orientation, 1 (upright) to 8.
pub fn orientation(bytes: []const u8) u8 {
    return jpegHeader(bytes).orientation;
}

const JpegHeader = struct {
    /// As stored, before the orientation applies.
    size: ?Dimensions = null,
    orientation: u8 = 1,
};

/// What a JPEG's segments up to its frame header say.
fn jpegHeader(bytes: []const u8) JpegHeader {
    var out: JpegHeader = .{};
    var pos: usize = 2;
    while (pos < bytes.len) {
        if (bytes[pos] != 0xff) {
            return out;
        }
        while (pos < bytes.len and bytes[pos] == 0xff) : (pos += 1) {}
        if (pos >= bytes.len) {
            return out;
        }

        const marker = bytes[pos];
        pos += 1;
        if (marker == 0xd9 or marker == 0xda) {
            return out; // EOI or scan data
        }
        if (marker == 0x01 or (marker >= 0xd0 and marker <= 0xd7)) {
            continue;
        }

        if (bytes.len - pos < 2) {
            return out;
        }
        const len = std.mem.readInt(u16, bytes[pos..][0..2], .big);
        if (len < 2 or len > bytes.len - pos) {
            return out;
        }

        const segment = bytes[pos + 2 .. pos + len];
        if (marker == 0xe1 and out.orientation == 1) {
            const value = exifOrientation(segment);
            if (value >= 1 and value <= 8) out.orientation = @intCast(value);
        }
        // SOF markers (except the non-frame DHT, JPG and DAC markers).
        if ((marker >= 0xc0 and marker <= 0xcf) and marker != 0xc4 and marker != 0xc8 and marker != 0xcc) {
            if (segment.len < 5) {
                return out;
            }
            out.size = .{
                .width = std.mem.readInt(u16, segment[3..5], .big),
                .height = std.mem.readInt(u16, segment[1..3], .big),
            };
            return out;
        }
        pos += len;
    }
    return out;
}

// The Orientation tag (0x0112) from IFD0 of an APP1 Exif segment, or 1
// (upright) when there isn't one.
fn exifOrientation(segment: []const u8) u16 {
    if (segment.len < 14 or std.mem.eql(u8, segment[0..6], "Exif\x00\x00") == false) {
        return 1;
    }

    const tiff = segment[6..];
    const endian: std.lang.Endian = if (std.mem.eql(u8, tiff[0..2], "II"))
        .little
    else if (std.mem.eql(u8, tiff[0..2], "MM"))
        .big
    else
        return 1;

    if (std.mem.readInt(u16, tiff[2..4], endian) != 42) {
        return 1;
    }

    const ifd = std.mem.readInt(u32, tiff[4..8], endian);
    if (ifd > tiff.len - 2) {
        return 1;
    }
    const count = std.mem.readInt(u16, tiff[ifd..][0..2], endian);
    var entry: usize = ifd + 2;
    for (0..count) |_| {
        if (tiff.len - entry < 12) {
            return 1;
        }

        if (std.mem.readInt(u16, tiff[entry..][0..2], endian) == 0x0112) {
            // SHORT: the value sits in the first two bytes of the value field.
            if (std.mem.readInt(u16, tiff[entry + 2 ..][0..2], endian) != 3) {
                return 1;
            }
            return std.mem.readInt(u16, tiff[entry + 8 ..][0..2], endian);
        }
        entry += 12;
    }
    return 1;
}

fn valid(width: u32, height: u32) ?Dimensions {
    if (width == 0 or height == 0) return null;
    return .{ .width = width, .height = height };
}

const testing = std.testing;
test "image dimensions: PNG, GIF, JPEG, WebP" {
    try testing.expectEqual(Dimensions{ .width = 1000, .height = 750 }, parse("\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x03\xe8\x00\x00\x02\xee").?);
    try testing.expectEqual(Dimensions{ .width = 320, .height = 240 }, parse("GIF89a\x40\x01\xf0\x00").?);
    try testing.expectEqual(Dimensions{ .width = 1000, .height = 750 }, parse("\xff\xd8\xff\xe1\x00\x04\x00\x00\xff\xc0\x00\x0b\x08\x02\xee\x03\xe8\x01\x01\x11\x00").?);
    try testing.expectEqual(Dimensions{ .width = 1000, .height = 750 }, parse("RIFF\x00\x00\x00\x00WEBPVP8X\x0a\x00\x00\x00\x00\x00\x00\x00\xe7\x03\x00\xed\x02\x00").?);
    try testing.expectEqual(Dimensions{ .width = 1, .height = 1 }, parse("RIFF\x00\x00\x00\x00WEBPVP8L\x05\x00\x00\x00\x2f\x00\x00\x00\x00\x00").?);
}

test "image dimensions: JPEG EXIF orientation" {
    // APP1 Exif, big-endian, one IFD0 entry: Orientation (SHORT) = 6.
    const rotated = "\xff\xd8\xff\xe1\x00\x22Exif\x00\x00MM\x00\x2a\x00\x00\x00\x08\x00\x01\x01\x12\x00\x03\x00\x00\x00\x01\x00\x06\x00\x00\x00\x00\x00\x00" ++
        "\xff\xc0\x00\x0b\x08\x02\xee\x03\xe8\x01\x01\x11\x00";
    try testing.expectEqual(Dimensions{ .width = 750, .height = 1000 }, parse(rotated).?);

    // Same, little-endian, Orientation = 3 (180°): no swap.
    const flipped = "\xff\xd8\xff\xe1\x00\x22Exif\x00\x00II\x2a\x00\x08\x00\x00\x00\x01\x00\x12\x01\x03\x00\x01\x00\x00\x00\x03\x00\x00\x00\x00\x00\x00\x00" ++
        "\xff\xc0\x00\x0b\x08\x02\xee\x03\xe8\x01\x01\x11\x00";
    try testing.expectEqual(Dimensions{ .width = 1000, .height = 750 }, parse(flipped).?);

    // An IFD offset past the segment is ignored, not trusted.
    const bogus = "\xff\xd8\xff\xe1\x00\x10Exif\x00\x00MM\x00\x2a\xff\xff\xff\xff" ++
        "\xff\xc0\x00\x0b\x08\x02\xee\x03\xe8\x01\x01\x11\x00";
    try testing.expectEqual(Dimensions{ .width = 1000, .height = 750 }, parse(bogus).?);
}

test "image dimensions: BMP and ICO" {
    try testing.expectEqual(Dimensions{ .width = 3, .height = 2 }, parse("BM" ++ "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++ "\x28\x00\x00\x00\x03\x00\x00\x00\xfe\xff\xff\xff").?);
    const entry = "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00";
    try testing.expectEqual(Dimensions{ .width = 32, .height = 32 }, parse("\x00\x00\x01\x00\x02\x00\x10\x10" ++ entry ++ "\x20\x20" ++ entry).?);
}

test "image dimensions: truncated or invalid headers" {
    try testing.expectEqual(null, parse("\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00"));
    try testing.expectEqual(null, parse("\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x00\x00\x00\x00\x01"));
    try testing.expectEqual(null, parse("\xff\xd8\xff\xe1\x00\xff\x00"));
}

test "image dimensions: files cut short" {
    // 1x1 pixels, as Chrome 155 takes them when they end early.
    const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4\x89";
    try testing.expectEqual(false, loads(png));
    try testing.expectEqual(true, loads(png ++ "\x00\x00\x00\x0dIDAT"));
    try testing.expectEqual(false, loads(png[0 .. png.len - 1] ++ "x\x00\x00\x00\x0dIDAT"));
    try testing.expectEqual(false, isWholePng(png ++ "\x00\x00\x00\x0dIDAT"));
    try testing.expectEqual(true, isWholePng(png ++ "\x00\x00\x00\x00IEND\xae\x42\x60\x82"));

    const gif = "GIF89a\x01\x00\x01\x00\x80\x00\x00\x00\x00\x00\xff\xff\xff\x21\xf9\x04\x01\x00\x00\x00\x00\x2c\x00\x00\x00\x00\x01\x00\x01\x00\x00";
    try testing.expectEqual(true, loads(gif));
    for (0..gif.len) |n| {
        if (n >= 4) try testing.expectEqual(false, loads(gif[0..n]));
    }
}

test "image dimensions: SVG" {
    const ns = "xmlns='http://www.w3.org/2000/svg' ";
    try testing.expectEqual(Dimensions{ .width = 10, .height = 20 }, svgImage("<svg " ++ ns ++ "width='10' height='20'></svg>").?);
    try testing.expectEqual(Dimensions{ .width = 86, .height = 40 }, svgImage("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<svg width=\"86px\" height=\"40px\" viewBox=\"0 0 86 40\" version=\"1.1\" xmlns=\"http://www.w3.org/2000/svg\">").?);
    try testing.expectEqual(Dimensions{ .width = 200, .height = 100 }, svgImage("<!-- a --><svg " ++ ns ++ "viewBox='0,0,40,20' width='200'/>").?);
    try testing.expectEqual(Dimensions{ .width = 96, .height = 48 }, svgImage("<svg " ++ ns ++ "width='1in' height='36pt'>").?);
    // Chrome's sizes for these
    try testing.expectEqual(Dimensions{ .width = 300, .height = 150 }, svgImage("<svg " ++ ns ++ ">").?);
    try testing.expectEqual(Dimensions{ .width = 300, .height = 20 }, svgImage("<svg " ++ ns ++ "width='100%' height='20'>").?);
    try testing.expectEqual(Dimensions{ .width = 150, .height = 150 }, svgImage("<svg " ++ ns ++ "viewBox='0 0 10 10'>").?);
    try testing.expectEqual(Dimensions{ .width = 300, .height = 75 }, svgImage("<svg " ++ ns ++ "width='100%' height='100%' viewBox='0 0 40 10'>").?);
    try testing.expectEqual(Dimensions{ .width = 4, .height = 150 }, svgImage("<svg " ++ ns ++ "viewBox='0 0 10 400'>").?);
    try testing.expectEqual(Dimensions{ .width = 0, .height = 20 }, svgImage("<svg " ++ ns ++ "width='0' height='20'>").?);
    try testing.expectEqual(null, svgImage("<svg width='10' height='20'>"));
    try testing.expectEqual(null, svgImage("<svgx " ++ ns ++ "width='10' height='20'>"));
    try testing.expectEqual(null, svgImage("<html><svg " ++ ns ++ "width='10' height='20'>"));
}
