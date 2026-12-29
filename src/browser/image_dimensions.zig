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
    return svg(bytes);
}

/// An SVG document's size: its root element's width and height, a missing
/// one following from the viewBox's ratio. Only absolute lengths count; a
/// percentage or a font-relative length leaves the size unknown.
fn svg(bytes: []const u8) ?Dimensions {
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
    var it: AttrIterator = .{ .input = tag };
    while (it.next()) |attr| {
        if (std.mem.eql(u8, attr.name, "width")) {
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
    if (width == null and height != null) {
        if (ratio) |r| width = height.? * r;
    } else if (height == null and width != null) {
        if (ratio) |r| height = width.? / r;
    }
    const w = width orelse return null;
    const h = height orelse return null;
    if (!(w >= 0.5 and h >= 0.5 and w < 1e7 and h < 1e7)) return null;
    return valid(@intFromFloat(@round(w)), @intFromFloat(@round(h)));
}

/// An SVG length in px, when it's absolute.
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
    var orientation: u16 = 1;
    var pos: usize = 2;
    while (pos < bytes.len) {
        if (bytes[pos] != 0xff) {
            return null;
        }
        while (pos < bytes.len and bytes[pos] == 0xff) : (pos += 1) {}
        if (pos >= bytes.len) {
            return null;
        }

        const marker = bytes[pos];
        pos += 1;
        if (marker == 0xd9 or marker == 0xda) {
            return null; // EOI or scan data
        }
        if (marker == 0x01 or (marker >= 0xd0 and marker <= 0xd7)) {
            continue;
        }

        if (bytes.len - pos < 2) {
            return null;
        }
        const len = std.mem.readInt(u16, bytes[pos..][0..2], .big);
        if (len < 2 or len > bytes.len - pos) {
            return null;
        }

        const segment = bytes[pos + 2 .. pos + len];
        if (marker == 0xe1 and orientation == 1) {
            orientation = exifOrientation(segment);
        }
        // SOF markers (except the non-frame DHT, JPG and DAC markers).
        if ((marker >= 0xc0 and marker <= 0xcf) and marker != 0xc4 and marker != 0xc8 and marker != 0xcc) {
            if (segment.len < 5) {
                return null;
            }
            const height = std.mem.readInt(u16, segment[1..3], .big);
            const width = std.mem.readInt(u16, segment[3..5], .big);
            // Browsers apply EXIF orientation by default (image-orientation:
            // from-image); 5-8 are the orientations that rotate by 90°.
            if (orientation >= 5 and orientation <= 8) {
                return valid(height, width);
            }
            return valid(width, height);
        }
        pos += len;
    }
    return null;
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

test "image dimensions: truncated or invalid headers" {
    try testing.expectEqual(null, parse("\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00"));
    try testing.expectEqual(null, parse("\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x00\x00\x00\x00\x01"));
    try testing.expectEqual(null, parse("\xff\xd8\xff\xe1\x00\xff\x00"));
}

test "image dimensions: SVG" {
    try testing.expectEqual(Dimensions{ .width = 10, .height = 20 }, parse("<svg width='10' height='20'></svg>").?);
    try testing.expectEqual(Dimensions{ .width = 86, .height = 40 }, parse("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<svg width=\"86px\" height=\"40px\" viewBox=\"0 0 86 40\" version=\"1.1\" xmlns=\"http://www.w3.org/2000/svg\">").?);
    try testing.expectEqual(Dimensions{ .width = 200, .height = 100 }, parse("<!-- a --><svg viewBox='0,0,40,20' width='200'/>").?);
    try testing.expectEqual(Dimensions{ .width = 96, .height = 48 }, parse("<svg width='1in' height='36pt'>").?);
    try testing.expectEqual(null, parse("<svg width='100%' height='20'>"));
    try testing.expectEqual(null, parse("<svg viewBox='0 0 10 10'>"));
    try testing.expectEqual(null, parse("<svgx width='10' height='20'>"));
    try testing.expectEqual(null, parse("<html><svg width='10' height='20'>"));
}
