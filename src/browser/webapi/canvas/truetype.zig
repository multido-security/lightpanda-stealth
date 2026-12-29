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

//! A small, allocation-free TrueType / OpenType reader for canvas text:
//! table directory (.ttf/.otf and .ttc collections), metrics (head, hhea,
//! OS/2, post), cmap, hmtx, glyf outlines (simple and composite), GPOS pair
//! kerning with a legacy `kern` fallback, and the name table.
//!
//! Every read is bounds-checked. Malformed data makes the fallible functions
//! return `error.InvalidFont` and the infallible lookups return 0 / null; it
//! never crashes. CFF (`OTTO`) fonts parse fine for metrics and cmap, but
//! `outline` returns `error.NoOutlines` for them.

const std = @import("std");
const hint = @import("hint.zig");

const Allocator = std.mem.Allocator;

pub const Error = error{InvalidFont};

pub const Box = struct {
    x_min: i16,
    y_min: i16,
    x_max: i16,
    y_max: i16,
};

/// A codepoint range, both ends inclusive.
pub const Range = struct {
    first: u21,
    last: u21,
};

pub fn tag(comptime s: *const [4]u8) u32 {
    return std.mem.readInt(u32, s, .big);
}

// Bounds-checked big-endian readers. They take `usize` offsets so callers can
// add table-relative offsets without worrying about u16/u32 overflow.

fn rdU8(d: []const u8, off: usize) ?u8 {
    if (off >= d.len) return null;
    return d[off];
}

fn rdI8(d: []const u8, off: usize) ?i8 {
    return @bitCast(rdU8(d, off) orelse return null);
}

fn rdU16(d: []const u8, off: usize) ?u16 {
    if (off > d.len or d.len - off < 2) return null;
    return std.mem.readInt(u16, d[off..][0..2], .big);
}

fn rdI16(d: []const u8, off: usize) ?i16 {
    return @bitCast(rdU16(d, off) orelse return null);
}

fn rdU32(d: []const u8, off: usize) ?u32 {
    if (off > d.len or d.len - off < 4) return null;
    return std.mem.readInt(u32, d[off..][0..4], .big);
}

fn rdF2Dot14(d: []const u8, off: usize) ?f32 {
    const v = rdI16(d, off) orelse return null;
    return @as(f32, @floatFromInt(v)) / 16384.0;
}

/// `d[off..]`, or empty when `off` is out of range.
fn tail(d: []const u8, off: usize) []const u8 {
    if (off >= d.len) return &.{};
    return d[off..];
}

// ---------------------------------------------------------------------------
// Table directory

pub const TableRecord = struct {
    offset: u32,
    length: u32,
};

pub fn isSfntVersion(v: u32) bool {
    return v == 0x00010000 or v == tag("true") or v == tag("OTTO");
}

/// Number of faces in the file: the collection size for a `ttcf`, else 1.
pub fn faceCount(data: []const u8) u32 {
    const t = rdU32(data, 0) orelse return 1;
    if (t != tag("ttcf")) return 1;
    const n = rdU32(data, 8) orelse return 0;
    const fits = (data.len -| 12) / 4;
    return @intCast(@min(n, fits));
}

/// Byte offset of the offset table (sfnt header) of face `face_index`.
pub fn faceOffset(data: []const u8, face_index: u32) Error!u32 {
    const t = rdU32(data, 0) orelse return error.InvalidFont;
    if (t == tag("ttcf")) {
        if (face_index >= faceCount(data)) return error.InvalidFont;
        return rdU32(data, 12 + 4 * @as(usize, face_index)) orelse error.InvalidFont;
    }
    if (face_index != 0) return error.InvalidFont;
    return 0;
}

/// Size in bytes of the offset table plus its table records, given at least
/// the first 12 bytes of the offset table. Null if it isn't an sfnt.
pub fn directorySize(header: []const u8) ?usize {
    const version = rdU32(header, 0) orelse return null;
    if (!isSfntVersion(version)) return null;
    const n = rdU16(header, 4) orelse return null;
    return 12 + 16 * @as(usize, n);
}

/// Looks up table `t` in a face directory (`dir` starts at the offset table).
/// The returned offset is relative to the start of the file.
pub fn findTable(dir: []const u8, t: u32) ?TableRecord {
    const n = rdU16(dir, 4) orelse return null;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const rec = 12 + 16 * i;
        const rt = rdU32(dir, rec) orelse return null;
        if (rt != t) continue;
        return .{
            .offset = rdU32(dir, rec + 8) orelse return null,
            .length = rdU32(dir, rec + 12) orelse return null,
        };
    }
    return null;
}

fn tableSlice(data: []const u8, dir: []const u8, t: u32) ?[]const u8 {
    const rec = findTable(dir, t) orelse return null;
    if (rec.offset > data.len or data.len - rec.offset < rec.length) return null;
    return data[rec.offset..][0..rec.length];
}

// ---------------------------------------------------------------------------
// head / OS/2 (exposed so font_index can parse them from partial reads)

pub const Head = struct {
    units_per_em: u16,
    x_min: i16,
    y_min: i16,
    x_max: i16,
    y_max: i16,
    mac_style: u16,
    index_to_loc_format: i16,
};

pub fn parseHead(t: []const u8) ?Head {
    if (t.len < 54) return null;
    const upem = rdU16(t, 18).?;
    if (upem == 0) return null;
    return .{
        .units_per_em = upem,
        .x_min = rdI16(t, 36).?,
        .y_min = rdI16(t, 38).?,
        .x_max = rdI16(t, 40).?,
        .y_max = rdI16(t, 42).?,
        .mac_style = rdU16(t, 44).?,
        .index_to_loc_format = rdI16(t, 50).?,
    };
}

pub const Os2 = struct {
    version: u16 = 0,
    x_avg_char_width: i16 = 0,
    weight_class: u16 = 400,
    width_class: u16 = 5,
    strikeout_size: i16 = 0,
    strikeout_position: i16 = 0,
    fs_selection: u16 = 0,
    typo_ascender: i16 = 0,
    typo_descender: i16 = 0,
    typo_line_gap: i16 = 0,
    win_ascent: u16 = 0,
    win_descent: u16 = 0,
    x_height: i16 = 0,
    cap_height: i16 = 0,

    pub const fs_italic: u16 = 1 << 0;
    pub const fs_bold: u16 = 1 << 5;
    pub const fs_use_typo_metrics: u16 = 1 << 7;
    pub const fs_oblique: u16 = 1 << 9;
};

/// Parses as many OS/2 fields as the table holds (old fonts ship short tables).
pub fn parseOs2(t: []const u8) ?Os2 {
    if (t.len < 8) return null;
    var os2: Os2 = .{
        .version = rdU16(t, 0).?,
        .weight_class = normalizeWeight(rdU16(t, 4).?),
        .width_class = rdU16(t, 6).?,
    };
    if (os2.width_class < 1 or os2.width_class > 9) os2.width_class = 5;
    os2.x_avg_char_width = rdI16(t, 2) orelse 0;
    os2.strikeout_size = rdI16(t, 26) orelse 0;
    os2.strikeout_position = rdI16(t, 28) orelse 0;
    os2.fs_selection = rdU16(t, 62) orelse 0;
    os2.typo_ascender = rdI16(t, 68) orelse 0;
    os2.typo_descender = rdI16(t, 70) orelse 0;
    os2.typo_line_gap = rdI16(t, 72) orelse 0;
    os2.win_ascent = rdU16(t, 74) orelse 0;
    os2.win_descent = rdU16(t, 76) orelse 0;
    if (os2.version >= 2) {
        os2.x_height = rdI16(t, 86) orelse 0;
        os2.cap_height = rdI16(t, 88) orelse 0;
    }
    return os2;
}

/// usWeightClass as a CSS weight: some old fonts use 1..9, a few use 0.
pub fn normalizeWeight(w: u16) u16 {
    if (w == 0) return 400;
    if (w < 10) return w * 100;
    return @min(w, 1000);
}

// ---------------------------------------------------------------------------
// name table

pub const name_id = struct {
    pub const family: u16 = 1;
    pub const subfamily: u16 = 2;
    pub const full: u16 = 4;
    pub const postscript: u16 = 6;
    pub const typographic_family: u16 = 16;
    pub const typographic_subfamily: u16 = 17;
};

fn nameRecordScore(platform: u16, encoding: u16, language: u16) ?u8 {
    switch (platform) {
        3 => {
            if (encoding != 0 and encoding != 1 and encoding != 10) return null;
            if (language == 0x409) return 0;
            if (language & 0xFF == 0x09) return 1;
            return 4;
        },
        0 => return 2,
        1 => {
            if (encoding != 0) return null;
            return if (language == 0) 3 else 5;
        },
        else => return null,
    }
}

/// Decodes name `id` from a `name` table into `buf` as UTF-8. Prefers Windows
/// English (UTF-16BE), then Unicode, then Mac Roman (read as Latin-1).
/// Truncates to `buf` at a codepoint boundary; null when absent or empty.
pub fn nameString(name_table: []const u8, id: u16, buf: []u8) ?[]const u8 {
    const count = rdU16(name_table, 2) orelse return null;
    const strings = rdU16(name_table, 4) orelse return null;
    var best: ?usize = null;
    var best_score: u8 = 255;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const rec = 6 + 12 * i;
        // The record's last field: once it is in range, the others are too.
        _ = rdU16(name_table, rec + 10) orelse break;
        const nid = rdU16(name_table, rec + 6).?;
        if (nid != id) continue;
        const platform = rdU16(name_table, rec).?;
        const encoding = rdU16(name_table, rec + 2).?;
        const language = rdU16(name_table, rec + 4).?;
        const score = nameRecordScore(platform, encoding, language) orelse continue;
        const len = rdU16(name_table, rec + 8).?;
        if (len == 0) continue;
        if (score < best_score) {
            best_score = score;
            best = rec;
        }
    }
    const rec = best orelse return null;
    const platform = rdU16(name_table, rec).?;
    const len = rdU16(name_table, rec + 8).?;
    const off = @as(usize, strings) + rdU16(name_table, rec + 10).?;
    if (off > name_table.len or name_table.len - off < len) return null;
    const raw = name_table[off..][0..len];
    const out = if (platform == 1) latin1ToUtf8(raw, buf) else utf16beToUtf8(raw, buf);
    const trimmed = std.mem.trim(u8, out, " \x00");
    if (trimmed.len == 0) return null;
    return trimmed;
}

fn appendCodepoint(buf: []u8, n: usize, cp: u21) ?usize {
    var tmp: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(cp, &tmp) catch std.unicode.utf8Encode(0xFFFD, &tmp) catch unreachable;
    if (n + len > buf.len) return null;
    @memcpy(buf[n..][0..len], tmp[0..len]);
    return n + len;
}

fn latin1ToUtf8(raw: []const u8, buf: []u8) []const u8 {
    var n: usize = 0;
    for (raw) |c| n = appendCodepoint(buf, n, c) orelse break;
    return buf[0..n];
}

fn utf16beToUtf8(raw: []const u8, buf: []u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i + 1 < raw.len) {
        const hi: u21 = std.mem.readInt(u16, raw[i..][0..2], .big);
        i += 2;
        var cp: u21 = hi;
        if (hi >= 0xD800 and hi <= 0xDBFF) {
            cp = 0xFFFD;
            if (i + 1 < raw.len) {
                const lo: u21 = std.mem.readInt(u16, raw[i..][0..2], .big);
                if (lo >= 0xDC00 and lo <= 0xDFFF) {
                    cp = 0x10000 + ((hi - 0xD800) << 10) + (lo - 0xDC00);
                    i += 2;
                }
            }
        } else if (hi >= 0xDC00 and hi <= 0xDFFF) {
            cp = 0xFFFD;
        }
        n = appendCodepoint(buf, n, cp) orelse break;
    }
    return buf[0..n];
}

// ---------------------------------------------------------------------------
// cmap

pub const Cmap = struct {
    /// The selected subtable, starting at its format field.
    sub: []const u8 = &.{},
    format: u16 = 0,
    kind: Kind = .none,

    pub const Kind = enum { none, unicode, symbol, mac_roman };

    /// Picks the best subtable of a `cmap` table: (3,10) format 12, then other
    /// Unicode format 12, Unicode format 4, format 6, symbol, Mac Roman.
    pub fn init(cmap: []const u8) Cmap {
        const count = rdU16(cmap, 2) orelse return .{};
        var best: Cmap = .{};
        var best_score: u8 = 255;
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const rec = 4 + 8 * i;
            const off = rdU32(cmap, rec + 4) orelse break;
            const platform = rdU16(cmap, rec).?;
            const encoding = rdU16(cmap, rec + 2).?;
            const format = rdU16(cmap, off) orelse continue;
            const kind: Kind = if (platform == 0 or (platform == 3 and (encoding == 1 or encoding == 10)))
                .unicode
            else if (platform == 3 and encoding == 0)
                .symbol
            else if (platform == 1 and encoding == 0)
                .mac_roman
            else
                continue;
            const score: u8 = switch (kind) {
                .unicode => switch (format) {
                    12 => if (platform == 3) 0 else 1,
                    4 => if (platform == 3) 2 else 3,
                    6 => 4,
                    0 => 5,
                    13 => 6,
                    else => continue,
                },
                .symbol => switch (format) {
                    4, 12, 6, 0 => 7,
                    else => continue,
                },
                .mac_roman => switch (format) {
                    0, 6 => 8,
                    else => continue,
                },
                .none => unreachable,
            };
            if (score >= best_score) continue;
            const sub = subtableSlice(cmap, off, format) orelse continue;
            best_score = score;
            best = .{ .sub = sub, .format = format, .kind = kind };
        }
        return best;
    }

    fn subtableSlice(cmap: []const u8, off: u32, format: u16) ?[]const u8 {
        const rest = tail(cmap, off);
        if (rest.len == 0) return null;
        const len: usize = switch (format) {
            0, 4, 6 => rdU16(rest, 2) orelse return null,
            else => rdU32(rest, 4) orelse return null,
        };
        // Some fonts store a bogus (too large) length: clamp to the table.
        return rest[0..@min(len, rest.len)];
    }

    /// Raw glyph id for `cp` (not checked against numGlyphs).
    pub fn lookup(self: Cmap, cp: u21) u32 {
        switch (self.kind) {
            .none => return 0,
            .unicode => return lookupRaw(self.sub, self.format, cp),
            .mac_roman => return if (cp < 0x80) lookupRaw(self.sub, self.format, cp) else 0,
            .symbol => {
                const g = lookupRaw(self.sub, self.format, cp);
                if (g != 0 or cp > 0xFF) return g;
                // Symbol fonts map their glyphs at U+F000..U+F0FF.
                return lookupRaw(self.sub, self.format, 0xF000 + cp);
            },
        }
    }

    fn lookupRaw(sub: []const u8, format: u16, cp: u21) u32 {
        switch (format) {
            0 => {
                if (cp > 0xFF) return 0;
                return rdU8(sub, 6 + @as(usize, cp)) orelse 0;
            },
            4 => return lookupFormat4(sub, cp),
            6 => {
                const first = rdU16(sub, 6) orelse return 0;
                const count = rdU16(sub, 8) orelse return 0;
                if (cp < first or cp - first >= count) return 0;
                return rdU16(sub, 10 + 2 * @as(usize, cp - first)) orelse 0;
            },
            12, 13 => {
                const n = groupCount(sub);
                var lo: usize = 0;
                var hi: usize = n;
                while (lo < hi) {
                    const mid = lo + (hi - lo) / 2;
                    const g = 16 + 12 * mid;
                    const start = rdU32(sub, g).?;
                    const end = rdU32(sub, g + 4).?;
                    if (cp < start) {
                        hi = mid;
                    } else if (cp > end) {
                        lo = mid + 1;
                    } else {
                        const glyph = rdU32(sub, g + 8).?;
                        return if (format == 12) glyph +% (cp - start) else glyph;
                    }
                }
                return 0;
            },
            else => return 0,
        }
    }

    fn groupCount(sub: []const u8) usize {
        const n = rdU32(sub, 12) orelse return 0;
        return @min(n, (sub.len -| 16) / 12);
    }

    const Format4 = struct {
        seg_count: usize,
        ends: usize,
        starts: usize,
        deltas: usize,
        ranges: usize,

        fn init(sub: []const u8) ?Format4 {
            const seg_x2 = rdU16(sub, 6) orelse return null;
            const seg_count: usize = seg_x2 / 2;
            const ranges = 16 + 3 * @as(usize, seg_x2);
            if (ranges + 2 * seg_count > sub.len) return null;
            return .{
                .seg_count = seg_count,
                .ends = 14,
                .starts = 16 + @as(usize, seg_x2),
                .deltas = 16 + 2 * @as(usize, seg_x2),
                .ranges = ranges,
            };
        }

        fn glyph(f: Format4, sub: []const u8, seg: usize, cp: u21) u32 {
            const start = rdU16(sub, f.starts + 2 * seg).?;
            const delta = rdU16(sub, f.deltas + 2 * seg).?;
            const ro_pos = f.ranges + 2 * seg;
            const ro = rdU16(sub, ro_pos).?;
            const c: u16 = @intCast(cp);
            if (ro == 0) return c +% delta;
            const g = rdU16(sub, ro_pos + ro + 2 * @as(usize, c -% start)) orelse return 0;
            if (g == 0) return 0;
            return g +% delta;
        }
    };

    fn lookupFormat4(sub: []const u8, cp: u21) u32 {
        if (cp > 0xFFFF) return 0;
        const f = Format4.init(sub) orelse return 0;
        // First segment whose endCode >= cp.
        var lo: usize = 0;
        var hi: usize = f.seg_count;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (rdU16(sub, f.ends + 2 * mid).? < cp) lo = mid + 1 else hi = mid;
        }
        if (lo >= f.seg_count) return 0;
        const start = rdU16(sub, f.starts + 2 * lo).?;
        if (cp < start) return 0;
        return f.glyph(sub, lo, cp);
    }

    /// Codepoints mapped to a glyph in [1, num_glyphs), as sorted, merged
    /// ranges. Caller owns the slice.
    pub fn coverage(self: Cmap, gpa: Allocator, num_glyphs: u32) Allocator.Error![]Range {
        var list: RangeList = .{ .gpa = gpa };
        errdefer list.items.deinit(gpa);
        const valid = struct {
            fn f(g: u32, n: u32) bool {
                return g != 0 and g < n;
            }
        }.f;
        switch (self.format) {
            0 => {
                var cp: u21 = 0;
                while (cp <= 0xFF) : (cp += 1) {
                    if (self.kind == .mac_roman and cp >= 0x80) break;
                    if (valid(lookupRaw(self.sub, 0, cp), num_glyphs)) try list.add(cp, cp);
                }
            },
            4 => if (Format4.init(self.sub)) |f| {
                var seg: usize = 0;
                while (seg < f.seg_count) : (seg += 1) {
                    const start = rdU16(self.sub, f.starts + 2 * seg).?;
                    const end = rdU16(self.sub, f.ends + 2 * seg).?;
                    if (end < start) continue;
                    var cp: u21 = start;
                    while (cp <= end) : (cp += 1) {
                        if (valid(f.glyph(self.sub, seg, cp), num_glyphs)) try list.add(cp, cp);
                    }
                }
            },
            6 => {
                const first = rdU16(self.sub, 6) orelse 0;
                const count = rdU16(self.sub, 8) orelse 0;
                var i: u21 = 0;
                while (i < count) : (i += 1) {
                    const cp = first + i;
                    if (cp > 0xFFFF) break;
                    if (valid(lookupRaw(self.sub, 6, cp), num_glyphs)) try list.add(cp, cp);
                }
            },
            12, 13 => {
                const n = groupCount(self.sub);
                var i: usize = 0;
                while (i < n) : (i += 1) {
                    const g = 16 + 12 * i;
                    const start = rdU32(self.sub, g).?;
                    var end = rdU32(self.sub, g + 4).?;
                    const glyph = rdU32(self.sub, g + 8).?;
                    if (start > end or start > 0x10FFFF) continue;
                    end = @min(end, 0x10FFFF);
                    var first = start;
                    if (self.format == 12) {
                        if (glyph == 0) first += 1;
                        if (glyph >= num_glyphs) continue;
                        end = @min(end, start + (num_glyphs - 1 - glyph));
                    } else if (!valid(glyph, num_glyphs)) continue;
                    if (first > end) continue;
                    try list.add(@intCast(first), @intCast(end));
                }
            },
            else => {},
        }
        if (self.kind == .symbol) {
            // Mirror `lookup`: U+0000..U+00FF reach the U+F000 block.
            const n = list.items.items.len;
            var i: usize = 0;
            while (i < n) : (i += 1) {
                const r = list.items.items[i];
                if (r.last < 0xF000 or r.first > 0xF0FF) continue;
                try list.add(@max(r.first, 0xF000) - 0xF000, @min(r.last, 0xF0FF) - 0xF000);
            }
        }
        return list.finish();
    }

    const RangeList = struct {
        gpa: Allocator,
        items: std.ArrayList(Range) = .empty,

        fn add(self: *RangeList, first: u21, last: u21) !void {
            if (self.items.items.len > 0) {
                const prev = &self.items.items[self.items.items.len - 1];
                if (first >= prev.first and first <= prev.last +| 1) {
                    prev.last = @max(prev.last, last);
                    return;
                }
            }
            try self.items.append(self.gpa, .{ .first = first, .last = last });
        }

        fn finish(self: *RangeList) ![]Range {
            const items = self.items.items;
            std.mem.sort(Range, items, {}, struct {
                fn lt(_: void, a: Range, b: Range) bool {
                    return a.first < b.first;
                }
            }.lt);
            var n: usize = 0;
            for (items) |r| {
                if (n > 0 and r.first <= items[n - 1].last +| 1) {
                    items[n - 1].last = @max(items[n - 1].last, r.last);
                } else {
                    items[n] = r;
                    n += 1;
                }
            }
            self.items.shrinkRetainingCapacity(n);
            return self.items.toOwnedSlice(self.gpa);
        }
    };
};

pub fn rangesContain(ranges: []const Range, cp: u21) bool {
    var lo: usize = 0;
    var hi: usize = ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const r = ranges[mid];
        if (cp < r.first) {
            hi = mid;
        } else if (cp > r.last) {
            lo = mid + 1;
        } else {
            return true;
        }
    }
    return false;
}

// ---------------------------------------------------------------------------
// Font

pub const max_kern_lookups = 32;
const max_component_depth = 8;
/// Upper bound on points decoded for one `outline` call (composites can
/// reference the same glyph many times).
const max_outline_points = 1 << 20;

pub const Font = struct {
    /// Whole file bytes (not owned).
    data: []const u8,
    face_index: u32 = 0,
    /// Chrome's hinted outlines of this face, for glyph boxes: set (and
    /// closed) by the font index that loaded it.
    hinted: ?*hint.Face = null,

    // head
    units_per_em: u16 = 0,
    x_min: i16 = 0,
    y_min: i16 = 0,
    x_max: i16 = 0,
    y_max: i16 = 0,
    mac_style: u16 = 0,
    index_to_loc_format: i16 = 0,

    // maxp
    num_glyphs: u16 = 0,

    // hhea
    ascender: i16 = 0,
    descender: i16 = 0,
    line_gap: i16 = 0,
    advance_width_max: u16 = 0,
    num_hmetrics: u16 = 0,

    // OS/2 (zero / false when the table is missing)
    has_os2: bool = false,
    x_avg_char_width: i16 = 0,
    typo_ascender: i16 = 0,
    typo_descender: i16 = 0,
    typo_line_gap: i16 = 0,
    win_ascent: u16 = 0,
    win_descent: u16 = 0,
    x_height: i16 = 0,
    cap_height: i16 = 0,
    weight_class: u16 = 400,
    width_class: u16 = 5,
    fs_selection: u16 = 0,
    strikeout_size: i16 = 0,
    strikeout_position: i16 = 0,
    use_typo_metrics: bool = false,
    /// OS/2 fsSelection ITALIC or OBLIQUE, or head macStyle italic.
    italic: bool = false,
    /// OS/2 fsSelection OBLIQUE.
    oblique: bool = false,
    /// OS/2 fsSelection BOLD or head macStyle bold.
    bold: bool = false,

    // post
    underline_position: i16 = 0,
    underline_thickness: i16 = 0,
    is_fixed_pitch: bool = false,

    // outline / color flavors
    has_glyf: bool = false,
    has_cff: bool = false,
    has_cbdt: bool = false,
    /// The first CBLC strike: its size and line metrics, in its pixels.
    bitmap_ppem: u8 = 0,
    bitmap_ascender: i8 = 0,
    bitmap_descender: i8 = 0,
    has_colr: bool = false,
    has_sbix: bool = false,
    has_svg: bool = false,

    // table slices into `data`
    hmtx: []const u8 = &.{},
    loca: []const u8 = &.{},
    glyf: []const u8 = &.{},
    name_table: []const u8 = &.{},
    kern_table: []const u8 = &.{},
    gpos: []const u8 = &.{},
    gsub: []const u8 = &.{},
    cblc: []const u8 = &.{},
    cbdt: []const u8 = &.{},
    cmap: Cmap = .{},

    /// Offsets (into `gpos`) of the Lookup tables of the 'kern' feature, in
    /// lookup-list order. Only meaningful when `gpos_kern` is set.
    kern_lookups: [max_kern_lookups]u32 = undefined,
    kern_lookup_count: u8 = 0,
    /// GPOS has a 'kern' feature for latn/DFLT: the legacy kern table is then
    /// ignored (as HarfBuzz does).
    gpos_kern: bool = false,

    pub fn init(data: []const u8, face_index: u32) Error!Font {
        const base = try faceOffset(data, face_index);
        const dir = tail(data, base);
        const dir_size = directorySize(dir) orelse return error.InvalidFont;
        if (dir_size > dir.len) return error.InvalidFont;

        var font: Font = .{ .data = data, .face_index = face_index };

        const head = parseHead(tableSlice(data, dir, tag("head")) orelse return error.InvalidFont) orelse return error.InvalidFont;
        font.units_per_em = head.units_per_em;
        font.x_min = head.x_min;
        font.y_min = head.y_min;
        font.x_max = head.x_max;
        font.y_max = head.y_max;
        font.mac_style = head.mac_style;
        font.index_to_loc_format = head.index_to_loc_format;

        const maxp = tableSlice(data, dir, tag("maxp")) orelse return error.InvalidFont;
        font.num_glyphs = rdU16(maxp, 4) orelse return error.InvalidFont;

        const hhea = tableSlice(data, dir, tag("hhea")) orelse return error.InvalidFont;
        if (hhea.len < 36) return error.InvalidFont;
        font.ascender = rdI16(hhea, 4).?;
        font.descender = rdI16(hhea, 6).?;
        font.line_gap = rdI16(hhea, 8).?;
        font.advance_width_max = rdU16(hhea, 10).?;
        font.num_hmetrics = @min(rdU16(hhea, 34).?, font.num_glyphs);

        font.hmtx = tableSlice(data, dir, tag("hmtx")) orelse return error.InvalidFont;
        if (font.hmtx.len < 4 * @as(usize, font.num_hmetrics)) {
            font.num_hmetrics = @intCast(font.hmtx.len / 4);
        }

        if (tableSlice(data, dir, tag("OS/2"))) |t| {
            if (parseOs2(t)) |os2| {
                font.has_os2 = true;
                font.x_avg_char_width = os2.x_avg_char_width;
                font.typo_ascender = os2.typo_ascender;
                font.typo_descender = os2.typo_descender;
                font.typo_line_gap = os2.typo_line_gap;
                font.win_ascent = os2.win_ascent;
                font.win_descent = os2.win_descent;
                font.x_height = os2.x_height;
                font.cap_height = os2.cap_height;
                font.weight_class = os2.weight_class;
                font.width_class = os2.width_class;
                font.fs_selection = os2.fs_selection;
                font.strikeout_size = os2.strikeout_size;
                font.strikeout_position = os2.strikeout_position;
            }
        }
        const fs = font.fs_selection;
        font.use_typo_metrics = fs & Os2.fs_use_typo_metrics != 0;
        font.oblique = fs & Os2.fs_oblique != 0;
        font.italic = fs & (Os2.fs_italic | Os2.fs_oblique) != 0 or head.mac_style & 2 != 0;
        font.bold = fs & Os2.fs_bold != 0 or head.mac_style & 1 != 0;
        if (!font.has_os2 and font.bold) font.weight_class = 700;

        if (tableSlice(data, dir, tag("post"))) |post| {
            font.underline_position = rdI16(post, 8) orelse 0;
            font.underline_thickness = rdI16(post, 10) orelse 0;
            font.is_fixed_pitch = (rdU32(post, 12) orelse 0) != 0;
        }

        if (tableSlice(data, dir, tag("cmap"))) |t| font.cmap = .init(t);
        font.name_table = tableSlice(data, dir, tag("name")) orelse &.{};
        font.kern_table = tableSlice(data, dir, tag("kern")) orelse &.{};
        font.gpos = tableSlice(data, dir, tag("GPOS")) orelse &.{};
        font.gsub = tableSlice(data, dir, tag("GSUB")) orelse &.{};

        if (tableSlice(data, dir, tag("loca"))) |loca| {
            if (tableSlice(data, dir, tag("glyf"))) |glyf| {
                const entry: usize = if (head.index_to_loc_format == 0) 2 else 4;
                if (loca.len >= entry * (@as(usize, font.num_glyphs) + 1)) {
                    font.loca = loca;
                    font.glyf = glyf;
                    font.has_glyf = true;
                }
            }
        }
        font.has_cff = findTable(dir, tag("CFF ")) != null or findTable(dir, tag("CFF2")) != null;
        font.has_cbdt = findTable(dir, tag("CBDT")) != null and findTable(dir, tag("CBLC")) != null;
        if (font.has_cbdt) {
            font.cbdt = tableSlice(data, dir, tag("CBDT")) orelse &.{};
            if (tableSlice(data, dir, tag("CBLC"))) |cblc| {
                font.cblc = cblc;
                // BitmapSize records start at 8: hori line metrics at 16,
                // ppemY at 45.
                if ((rdU32(cblc, 4) orelse 0) > 0 and cblc.len >= 8 + 48) {
                    font.bitmap_ascender = @bitCast(cblc[8 + 16]);
                    font.bitmap_descender = @bitCast(cblc[8 + 17]);
                    font.bitmap_ppem = cblc[8 + 45];
                }
            }
        }
        font.has_colr = findTable(dir, tag("COLR")) != null and findTable(dir, tag("CPAL")) != null;
        font.has_sbix = findTable(dir, tag("sbix")) != null;
        font.has_svg = findTable(dir, tag("SVG ")) != null;

        font.initGposKern();
        return font;
    }

    /// Whether the font draws color glyphs (bitmap or layered).
    pub fn hasColorGlyphs(self: *const Font) bool {
        return self.has_cbdt or self.has_colr or self.has_sbix or self.has_svg;
    }

    // -- color bitmaps (CBLC / CBDT) ----------------------------------------

    /// A glyph's color bitmap: its PNG, and where it sits, in the strike's
    /// pixels (y up from the baseline, as FreeType reports it).
    pub const ColorBitmap = struct {
        ppem: u8,
        bearing_x: i8,
        bearing_y: i8,
        png: []const u8,
    };

    /// The strike Skia's FreeType backend picks for a size in px: an exact
    /// one, else the smallest larger one, else the largest.
    fn bitmapStrike(self: *const Font, size: f64) ?usize {
        const cblc = self.cblc;
        const count = rdU32(cblc, 4) orelse return null;
        const wanted: i64 = @intFromFloat(@trunc(std.math.clamp(size, 0, 1e6) * 64));
        var chosen: ?usize = null;
        var chosen_ppem: i64 = 0;
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const ppem: i64 = @as(i64, rdU8(cblc, 8 + 48 * i + 45) orelse return chosen) * 64;
            if (ppem == wanted) return i;
            if (chosen_ppem < wanted) {
                if (chosen_ppem < ppem) {
                    chosen_ppem = ppem;
                    chosen = i;
                }
            } else if (wanted < ppem and ppem < chosen_ppem) {
                chosen_ppem = ppem;
                chosen = i;
            }
        }
        return chosen;
    }

    pub fn colorBitmap(self: *const Font, glyph: u16, size: f64) ?ColorBitmap {
        const cblc = self.cblc;
        const cbdt = self.cbdt;
        const strike = self.bitmapStrike(size) orelse return null;
        const rec = 8 + 48 * strike;
        const array: usize = rdU32(cblc, rec) orelse return null;
        const tables = rdU32(cblc, rec + 8) orelse return null;
        const ppem = rdU8(cblc, rec + 45) orelse return null;
        var t: usize = 0;
        while (t < tables) : (t += 1) {
            const entry = array + 8 * t;
            const first = rdU16(cblc, entry) orelse return null;
            const last = rdU16(cblc, entry + 2) orelse return null;
            if (glyph < first or glyph > last) continue;
            const sub = array + (rdU32(cblc, entry + 4) orelse return null);
            const index_format = rdU16(cblc, sub) orelse return null;
            const image_format = rdU16(cblc, sub + 2) orelse return null;
            const image_base: usize = rdU32(cblc, sub + 4) orelse return null;
            const n: usize = glyph - first;
            // The glyph's data in CBDT, and metrics the index may hold.
            var start: usize = 0;
            var end: usize = 0;
            var index_metrics: ?usize = null;
            switch (index_format) {
                1 => {
                    start = rdU32(cblc, sub + 8 + 4 * n) orelse return null;
                    end = rdU32(cblc, sub + 12 + 4 * n) orelse return null;
                },
                3 => {
                    start = rdU16(cblc, sub + 8 + 2 * n) orelse return null;
                    end = rdU16(cblc, sub + 10 + 2 * n) orelse return null;
                },
                2 => {
                    const size_each: usize = rdU32(cblc, sub + 8) orelse return null;
                    start = n * size_each;
                    end = start + size_each;
                    index_metrics = sub + 12;
                },
                4, 5 => {
                    const fixed = index_format == 5;
                    const size_each: usize = if (fixed) rdU32(cblc, sub + 8) orelse return null else 0;
                    const ids = if (fixed) sub + 20 else sub + 8;
                    const num = rdU32(cblc, ids) orelse return null;
                    var k: usize = 0;
                    const found: usize = while (k < num) : (k += 1) {
                        const at = if (fixed) ids + 4 + 2 * k else ids + 4 + 4 * k;
                        if ((rdU16(cblc, at) orelse return null) == glyph) break k;
                    } else return null;
                    if (fixed) {
                        start = found * size_each;
                        end = start + size_each;
                        index_metrics = sub + 12;
                    } else {
                        start = rdU16(cblc, ids + 4 + 4 * found + 2) orelse return null;
                        end = rdU16(cblc, ids + 4 + 4 * (found + 1) + 2) orelse return null;
                    }
                },
                else => return null,
            }
            if (end <= start) return null;
            const at = image_base + start;
            if (at > cbdt.len or image_base + end > cbdt.len) return null;
            const glyph_data = cbdt[at .. image_base + end];
            // Formats 17 (small metrics), 18 (big) and 19 (the index's).
            const metrics_len: usize = switch (image_format) {
                17 => 5,
                18 => 8,
                19 => 0,
                else => return null,
            };
            const metrics_at: struct { data: []const u8, off: usize } = if (image_format == 19)
                .{ .data = cblc, .off = index_metrics orelse return null }
            else
                .{ .data = glyph_data, .off = 0 };
            const bearing_x = rdI8(metrics_at.data, metrics_at.off + 2) orelse return null;
            const bearing_y = rdI8(metrics_at.data, metrics_at.off + 3) orelse return null;
            const len = rdU32(glyph_data, metrics_len) orelse return null;
            if (len > glyph_data.len - metrics_len - 4) return null;
            return .{
                .ppem = ppem,
                .bearing_x = bearing_x,
                .bearing_y = bearing_y,
                .png = glyph_data[metrics_len + 4 ..][0..len],
            };
        }
        return null;
    }

    // -- GSUB ligatures ----------------------------------------------------

    pub const Ligature = struct { glyph: u16, len: usize };

    /// The ligature (GSUB type 4, also in type 7 extensions) that starts
    /// `glyphs`: from the first lookup that has one, its first match.
    pub fn ligature(self: *const Font, glyphs: []const u16) ?Ligature {
        if (glyphs.len < 2) return null;
        const gsub = self.gsub;
        const list: usize = rdU16(gsub, 8) orelse return null;
        if (list == 0) return null;
        const count = rdU16(gsub, list) orelse return null;
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const lookup = list + (rdU16(gsub, list + 2 + 2 * i) orelse return null);
            const kind = rdU16(gsub, lookup) orelse continue;
            if (kind != 4 and kind != 7) continue;
            const subtables = rdU16(gsub, lookup + 4) orelse continue;
            var j: usize = 0;
            while (j < subtables) : (j += 1) {
                var sub: usize = lookup + (rdU16(gsub, lookup + 6 + 2 * j) orelse break);
                if (kind == 7) {
                    if ((rdU16(gsub, sub + 2) orelse break) != 4) continue;
                    sub += rdU32(gsub, sub + 4) orelse break;
                }
                if (ligatureIn(gsub, sub, glyphs)) |lig| return lig;
            }
        }
        return null;
    }

    fn ligatureIn(gsub: []const u8, sub: usize, glyphs: []const u16) ?Ligature {
        if ((rdU16(gsub, sub) orelse return null) != 1) return null;
        const cov_off = rdU16(gsub, sub + 2) orelse return null;
        if (sub + cov_off > gsub.len) return null;
        const ci = coverageIndex(gsub[sub + cov_off ..], glyphs[0]) orelse return null;
        const sets = rdU16(gsub, sub + 4) orelse return null;
        if (ci >= sets) return null;
        const set = sub + (rdU16(gsub, sub + 6 + 2 * ci) orelse return null);
        const n = rdU16(gsub, set) orelse return null;
        var k: usize = 0;
        while (k < n) : (k += 1) {
            const lig = set + (rdU16(gsub, set + 2 + 2 * k) orelse return null);
            const out = rdU16(gsub, lig) orelse return null;
            const components = rdU16(gsub, lig + 2) orelse return null;
            if (components < 2 or components > glyphs.len) continue;
            var m: usize = 1;
            while (m < components) : (m += 1) {
                if ((rdU16(gsub, lig + 4 + 2 * (m - 1)) orelse return null) != glyphs[m]) break;
            } else return .{ .glyph = out, .len = components };
        }
        return null;
    }

    // -- cmap / hmtx -------------------------------------------------------

    pub fn glyphIndex(self: *const Font, codepoint: u21) u16 {
        const g = self.cmap.lookup(codepoint);
        if (g == 0 or g >= self.num_glyphs) return 0;
        return @intCast(g);
    }

    /// Codepoint coverage of the font's cmap (caller owns the slice).
    pub fn coverage(self: *const Font, gpa: Allocator) Allocator.Error![]Range {
        return self.cmap.coverage(gpa, self.num_glyphs);
    }

    pub fn advanceWidth(self: *const Font, glyph: u16) u16 {
        if (self.num_hmetrics == 0) return 0;
        const i: usize = @min(glyph, self.num_hmetrics - 1);
        return rdU16(self.hmtx, 4 * i) orelse 0;
    }

    pub fn leftSideBearing(self: *const Font, glyph: u16) i16 {
        if (glyph < self.num_hmetrics) return rdI16(self.hmtx, 4 * @as(usize, glyph) + 2) orelse 0;
        const extra = @as(usize, glyph) - self.num_hmetrics;
        return rdI16(self.hmtx, 4 * @as(usize, self.num_hmetrics) + 2 * extra) orelse 0;
    }

    // -- name --------------------------------------------------------------

    pub fn name(self: *const Font, id: u16, buf: []u8) ?[]const u8 {
        return nameString(self.name_table, id, buf);
    }

    /// Typographic family (nameID 16), else family (nameID 1).
    pub fn familyName(self: *const Font, buf: []u8) ?[]const u8 {
        return self.name(name_id.typographic_family, buf) orelse self.name(name_id.family, buf);
    }

    /// Typographic subfamily (nameID 17), else subfamily (nameID 2).
    pub fn subfamilyName(self: *const Font, buf: []u8) ?[]const u8 {
        return self.name(name_id.typographic_subfamily, buf) orelse self.name(name_id.subfamily, buf);
    }

    pub fn fullName(self: *const Font, buf: []u8) ?[]const u8 {
        return self.name(name_id.full, buf);
    }

    // -- glyf --------------------------------------------------------------

    /// The glyph's glyf record, null for empty glyphs (or no glyf table).
    fn glyphData(self: *const Font, glyph: u16) Error!?[]const u8 {
        if (!self.has_glyf or glyph >= self.num_glyphs) return null;
        const g: usize = glyph;
        var start: usize = undefined;
        var end: usize = undefined;
        if (self.index_to_loc_format == 0) {
            start = 2 * @as(usize, rdU16(self.loca, 2 * g) orelse return error.InvalidFont);
            end = 2 * @as(usize, rdU16(self.loca, 2 * g + 2) orelse return error.InvalidFont);
        } else {
            start = rdU32(self.loca, 4 * g) orelse return error.InvalidFont;
            end = rdU32(self.loca, 4 * g + 4) orelse return error.InvalidFont;
        }
        if (end <= start) return null;
        if (end > self.glyf.len) return error.InvalidFont;
        if (end - start < 10) return error.InvalidFont;
        return self.glyf[start..end];
    }

    /// Glyph bounds in font units: the glyf header for simple glyphs, the
    /// transformed outline for composites. Null for empty glyphs or without
    /// glyf outlines.
    pub fn glyphBox(self: *const Font, glyph: u16) ?Box {
        const g = (self.glyphData(glyph) catch return null) orelse return null;
        const contours = rdI16(g, 0).?;
        if (contours == 0) return null;
        if (contours > 0) {
            return .{ .x_min = rdI16(g, 2).?, .y_min = rdI16(g, 4).?, .x_max = rdI16(g, 6).?, .y_max = rdI16(g, 8).? };
        }
        var bounds: BoundsSink = .{};
        self.outline(glyph, &bounds) catch return null;
        return bounds.box();
    }

    /// Streams the glyph outline to `sink` in font units, y up:
    /// `moveTo(x, y)`, `lineTo(x, y)`, `quadTo(cx, cy, x, y)`, `close()`.
    /// Sink methods may return void or an error union. Every contour ends with
    /// `close()`; the closing segment back to the start point is implied.
    pub fn outline(self: *const Font, glyph: u16, sink: anytype) !void {
        if (!self.has_glyf) return error.NoOutlines;
        var budget: u32 = max_outline_points;
        const root = (try self.glyphData(glyph)) orelse return;
        if (rdI16(root, 0).? >= 0) return emitSimple(root, .identity, &budget, sink);

        // Composite: walk components with an explicit stack (no recursion).
        const Frame = struct { data: []const u8, pos: usize, xf: Xform, done: bool };
        var stack: [max_component_depth]Frame = undefined;
        stack[0] = .{ .data = root, .pos = 10, .xf = .identity, .done = false };
        var depth: usize = 1;
        while (depth > 0) {
            const top = &stack[depth - 1];
            if (top.done) {
                depth -= 1;
                continue;
            }
            if (budget == 0) return error.InvalidFont;
            budget -= 1;
            const comp = try parseComponent(top.data, &top.pos);
            if (!comp.more) top.done = true;
            const xf = top.xf.mul(comp.xf);
            const child = (try self.glyphData(comp.glyph)) orelse continue;
            if (rdI16(child, 0).? >= 0) {
                try emitSimple(child, xf, &budget, sink);
                continue;
            }
            if (depth == max_component_depth) return error.InvalidFont;
            if (budget < 16) return error.InvalidFont;
            budget -= 16;
            stack[depth] = .{ .data = child, .pos = 10, .xf = xf, .done = false };
            depth += 1;
        }
    }

    // -- kerning -----------------------------------------------------------

    fn initGposKern(self: *Font) void {
        const gpos = self.gpos;
        const script_list: usize = rdU16(gpos, 4) orelse return;
        const feature_list: usize = rdU16(gpos, 6) orelse return;
        const lookup_list: usize = rdU16(gpos, 8) orelse return;
        if (script_list == 0 or feature_list == 0 or lookup_list == 0) return;
        const langsys = findLangSys(gpos, script_list) orelse return;

        var indices: [max_kern_lookups]u16 = undefined;
        var count: usize = 0;
        const feature_count = rdU16(gpos, feature_list) orelse return;
        const required = rdU16(gpos, langsys + 2) orelse return;
        const n = rdU16(gpos, langsys + 4) orelse return;
        var i: usize = 0;
        while (i <= n) : (i += 1) {
            const fi = if (i == n) required else rdU16(gpos, langsys + 6 + 2 * i) orelse return;
            if (fi == 0xFFFF or fi >= feature_count) continue;
            const frec = feature_list + 2 + 6 * @as(usize, fi);
            if ((rdU32(gpos, frec) orelse return) != tag("kern")) continue;
            self.gpos_kern = true;
            const feature = feature_list + (rdU16(gpos, frec + 4) orelse return);
            const lookup_count = rdU16(gpos, feature + 2) orelse return;
            var j: usize = 0;
            while (j < lookup_count) : (j += 1) {
                const li = rdU16(gpos, feature + 4 + 2 * j) orelse return;
                // Insert sorted, unique: lookups apply in lookup-list order.
                var k: usize = 0;
                while (k < count and indices[k] < li) k += 1;
                if (k < count and indices[k] == li) continue;
                if (count == max_kern_lookups) continue;
                std.mem.copyBackwards(u16, indices[k + 1 .. count + 1], indices[k..count]);
                indices[k] = li;
                count += 1;
            }
        }

        const total = rdU16(gpos, lookup_list) orelse return;
        for (indices[0..count]) |li| {
            if (li >= total) continue;
            const lookup = lookup_list + (rdU16(gpos, lookup_list + 2 + 2 * @as(usize, li)) orelse continue);
            const kind = rdU16(gpos, lookup) orelse continue;
            if (kind != 2 and kind != 9) continue;
            self.kern_lookups[self.kern_lookup_count] = @intCast(lookup);
            self.kern_lookup_count += 1;
        }
    }

    fn findLangSys(gpos: []const u8, script_list: usize) ?usize {
        const count = rdU16(gpos, script_list) orelse return null;
        for ([_]u32{ tag("latn"), tag("DFLT"), tag("dflt") }) |want| {
            var i: usize = 0;
            while (i < count) : (i += 1) {
                const rec = script_list + 2 + 6 * i;
                if ((rdU32(gpos, rec) orelse return null) != want) continue;
                const script = script_list + (rdU16(gpos, rec + 4) orelse return null);
                const default = rdU16(gpos, script) orelse return null;
                // A script without a default LangSys has no default features.
                if (default == 0) return null;
                return script + default;
            }
        }
        return null;
    }

    /// Horizontal kerning between two glyphs in font units (negative = closer).
    pub fn kerning(self: *const Font, left: u16, right: u16) i16 {
        if (self.gpos_kern) return self.gposKerning(left, right);
        return self.legacyKerning(left, right);
    }

    fn gposKerning(self: *const Font, left: u16, right: u16) i16 {
        const gpos = self.gpos;
        var total: i32 = 0;
        for (self.kern_lookups[0..self.kern_lookup_count]) |lookup| {
            const kind = rdU16(gpos, lookup) orelse continue;
            const sub_count = rdU16(gpos, lookup + 4) orelse continue;
            var i: usize = 0;
            while (i < sub_count) : (i += 1) {
                var sub: usize = lookup + (rdU16(gpos, lookup + 6 + 2 * i) orelse break);
                if (kind == 9) {
                    if ((rdU16(gpos, sub + 2) orelse break) != 2) continue;
                    sub += rdU32(gpos, sub + 4) orelse break;
                }
                if (pairAdjustment(tail(gpos, sub), left, right)) |v| {
                    total += v;
                    break; // the first applicable subtable ends the lookup
                }
            }
        }
        return @intCast(std.math.clamp(total, std.math.minInt(i16), std.math.maxInt(i16)));
    }

    fn legacyKerning(self: *const Font, left: u16, right: u16) i16 {
        const k = self.kern_table;
        const version = rdU16(k, 0) orelse return 0;
        var total: i32 = 0;
        if (version == 0) {
            const n = rdU16(k, 2) orelse return 0;
            var pos: usize = 4;
            var i: usize = 0;
            while (i < n) : (i += 1) {
                const len = rdU16(k, pos + 2) orelse break;
                const cov = rdU16(k, pos + 4) orelse break;
                const format = cov >> 8;
                // horizontal, not minimum, not cross-stream
                if (format == 0 and cov & 0x7 == 0x1) {
                    const v = kernFormat0(k, pos + 6, left, right);
                    if (cov & 0x8 != 0) total = v else total += v;
                }
                // The u16 length overflows for big subtables: trust it only
                // when there is a next subtable to find.
                if (len < 6) break;
                pos += len;
            }
        } else if ((rdU32(k, 0) orelse return 0) == 0x00010000) {
            const n = rdU32(k, 4) orelse return 0;
            var pos: usize = 8;
            var i: usize = 0;
            while (i < n) : (i += 1) {
                const len = rdU32(k, pos) orelse break;
                const cov = rdU16(k, pos + 4) orelse break;
                if (cov & 0xFF == 0 and cov & 0xE000 == 0) total += kernFormat0(k, pos + 8, left, right);
                if (len < 8) break;
                pos += len;
            }
        }
        return @intCast(std.math.clamp(total, std.math.minInt(i16), std.math.maxInt(i16)));
    }
};

fn kernFormat0(k: []const u8, base: usize, left: u16, right: u16) i16 {
    const n = rdU16(k, base) orelse return 0;
    const key = (@as(u32, left) << 16) | right;
    var lo: usize = 0;
    var hi: usize = n;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const rec = base + 8 + 6 * mid;
        const v = rdU32(k, rec) orelse return 0;
        if (v < key) {
            lo = mid + 1;
        } else if (v > key) {
            hi = mid;
        } else {
            return rdI16(k, rec + 4) orelse 0;
        }
    }
    return 0;
}

/// Coverage index of `glyph`, or null.
fn coverageIndex(cov: []const u8, glyph: u16) ?usize {
    const format = rdU16(cov, 0) orelse return null;
    const count = rdU16(cov, 2) orelse return null;
    var lo: usize = 0;
    var hi: usize = count;
    switch (format) {
        1 => while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const g = rdU16(cov, 4 + 2 * mid) orelse return null;
            if (g < glyph) lo = mid + 1 else if (g > glyph) hi = mid else return mid;
        },
        2 => while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const rec = 4 + 6 * mid;
            const start = rdU16(cov, rec) orelse return null;
            const end = rdU16(cov, rec + 2) orelse return null;
            if (glyph < start) {
                hi = mid;
            } else if (glyph > end) {
                lo = mid + 1;
            } else {
                const base = rdU16(cov, rec + 4) orelse return null;
                return @as(usize, base) + (glyph - start);
            }
        },
        else => {},
    }
    return null;
}

fn classOf(def: []const u8, glyph: u16) u16 {
    const format = rdU16(def, 0) orelse return 0;
    switch (format) {
        1 => {
            const start = rdU16(def, 2) orelse return 0;
            const count = rdU16(def, 4) orelse return 0;
            if (glyph < start or glyph - start >= count) return 0;
            return rdU16(def, 6 + 2 * @as(usize, glyph - start)) orelse 0;
        },
        2 => {
            const count = rdU16(def, 2) orelse return 0;
            var lo: usize = 0;
            var hi: usize = count;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                const rec = 4 + 6 * mid;
                const start = rdU16(def, rec) orelse return 0;
                const end = rdU16(def, rec + 2) orelse return 0;
                if (glyph < start) {
                    hi = mid;
                } else if (glyph > end) {
                    lo = mid + 1;
                } else {
                    return rdU16(def, rec + 4) orelse 0;
                }
            }
            return 0;
        },
        else => return 0,
    }
}

fn valueRecordSize(format: u16) usize {
    return 2 * @as(usize, @popCount(format));
}

/// xAdvance of a value record, 0 when absent.
fn valueXAdvance(d: []const u8, rec: usize, format: u16) i16 {
    if (format & 0x4 == 0) return 0;
    const skip = 2 * @as(usize, @popCount(format & 0x3));
    return rdI16(d, rec + skip) orelse 0;
}

/// PairPos subtable: the first glyph's xAdvance adjustment, or null when the
/// subtable doesn't apply to the pair (so the next subtable is tried).
fn pairAdjustment(sub: []const u8, left: u16, right: u16) ?i16 {
    const format = rdU16(sub, 0) orelse return null;
    const cov = tail(sub, rdU16(sub, 2) orelse return null);
    const index = coverageIndex(cov, left) orelse return null;
    const vf1 = rdU16(sub, 4) orelse return null;
    const vf2 = rdU16(sub, 6) orelse return null;
    switch (format) {
        1 => {
            const set_count = rdU16(sub, 8) orelse return null;
            if (index >= set_count) return null;
            const set: usize = rdU16(sub, 10 + 2 * index) orelse return null;
            const pair_count = rdU16(sub, set) orelse return null;
            const rec_size = 2 + valueRecordSize(vf1) + valueRecordSize(vf2);
            var lo: usize = 0;
            var hi: usize = pair_count;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                const rec = set + 2 + rec_size * mid;
                const second = rdU16(sub, rec) orelse return null;
                if (second < right) {
                    lo = mid + 1;
                } else if (second > right) {
                    hi = mid;
                } else {
                    return valueXAdvance(sub, rec + 2, vf1);
                }
            }
            return null;
        },
        2 => {
            const def1 = tail(sub, rdU16(sub, 8) orelse return null);
            const def2 = tail(sub, rdU16(sub, 10) orelse return null);
            const class1_count = rdU16(sub, 12) orelse return null;
            const class2_count = rdU16(sub, 14) orelse return null;
            const c1 = classOf(def1, left);
            const c2 = classOf(def2, right);
            if (c1 >= class1_count or c2 >= class2_count) return null;
            const rec_size = valueRecordSize(vf1) + valueRecordSize(vf2);
            const rec = 16 + (@as(usize, c1) * class2_count + c2) * rec_size;
            return valueXAdvance(sub, rec, vf1);
        },
        else => return null,
    }
}

// ---------------------------------------------------------------------------
// glyf decoding

const Xform = struct {
    a: f32,
    b: f32,
    c: f32,
    d: f32,
    e: f32,
    f: f32,

    const identity: Xform = .{ .a = 1, .b = 0, .c = 0, .d = 1, .e = 0, .f = 0 };

    fn apply(t: Xform, x: f32, y: f32) Point {
        return .{ .x = t.a * x + t.c * y + t.e, .y = t.b * x + t.d * y + t.f };
    }

    /// `t` after `u`: p -> t(u(p)).
    fn mul(t: Xform, u: Xform) Xform {
        return .{
            .a = t.a * u.a + t.c * u.b,
            .b = t.b * u.a + t.d * u.b,
            .c = t.a * u.c + t.c * u.d,
            .d = t.b * u.c + t.d * u.d,
            .e = t.a * u.e + t.c * u.f + t.e,
            .f = t.b * u.e + t.d * u.f + t.f,
        };
    }
};

const Point = struct {
    x: f32,
    y: f32,

    fn mid(p: Point, q: Point) Point {
        return .{ .x = (p.x + q.x) * 0.5, .y = (p.y + q.y) * 0.5 };
    }
};

const Component = struct {
    glyph: u16,
    xf: Xform,
    more: bool,
};

fn parseComponent(g: []const u8, pos: *usize) Error!Component {
    const ARG_1_AND_2_ARE_WORDS = 0x0001;
    const ARGS_ARE_XY_VALUES = 0x0002;
    const WE_HAVE_A_SCALE = 0x0008;
    const MORE_COMPONENTS = 0x0020;
    const WE_HAVE_AN_X_AND_Y_SCALE = 0x0040;
    const WE_HAVE_A_TWO_BY_TWO = 0x0080;
    const SCALED_COMPONENT_OFFSET = 0x0800;
    const UNSCALED_COMPONENT_OFFSET = 0x1000;

    var p = pos.*;
    const flags = rdU16(g, p) orelse return error.InvalidFont;
    const glyph = rdU16(g, p + 2) orelse return error.InvalidFont;
    p += 4;
    var dx: f32 = 0;
    var dy: f32 = 0;
    if (flags & ARG_1_AND_2_ARE_WORDS != 0) {
        const a = rdI16(g, p) orelse return error.InvalidFont;
        const b = rdI16(g, p + 2) orelse return error.InvalidFont;
        if (flags & ARGS_ARE_XY_VALUES != 0) {
            dx = @floatFromInt(a);
            dy = @floatFromInt(b);
        }
        p += 4;
    } else {
        const a = rdI8(g, p) orelse return error.InvalidFont;
        const b = rdI8(g, p + 1) orelse return error.InvalidFont;
        if (flags & ARGS_ARE_XY_VALUES != 0) {
            dx = @floatFromInt(a);
            dy = @floatFromInt(b);
        }
        // Point-matching anchors (args are point numbers) are approximated
        // as a zero offset.
        p += 2;
    }
    var xf: Xform = .identity;
    if (flags & WE_HAVE_A_SCALE != 0) {
        const s = rdF2Dot14(g, p) orelse return error.InvalidFont;
        xf.a = s;
        xf.d = s;
        p += 2;
    } else if (flags & WE_HAVE_AN_X_AND_Y_SCALE != 0) {
        xf.a = rdF2Dot14(g, p) orelse return error.InvalidFont;
        xf.d = rdF2Dot14(g, p + 2) orelse return error.InvalidFont;
        p += 4;
    } else if (flags & WE_HAVE_A_TWO_BY_TWO != 0) {
        xf.a = rdF2Dot14(g, p) orelse return error.InvalidFont;
        xf.b = rdF2Dot14(g, p + 2) orelse return error.InvalidFont;
        xf.c = rdF2Dot14(g, p + 4) orelse return error.InvalidFont;
        xf.d = rdF2Dot14(g, p + 6) orelse return error.InvalidFont;
        p += 8;
    }
    if (flags & SCALED_COMPONENT_OFFSET != 0 and flags & UNSCALED_COMPONENT_OFFSET == 0) {
        xf.e = xf.a * dx + xf.c * dy;
        xf.f = xf.b * dx + xf.d * dy;
    } else {
        xf.e = dx;
        xf.f = dy;
    }
    pos.* = p;
    return .{ .glyph = glyph, .xf = xf, .more = flags & MORE_COMPONENTS != 0 };
}

/// Calls a sink method, propagating its error if it returns an error union.
inline fn sinkCall(result: anytype) !void {
    if (@typeInfo(@TypeOf(result)) == .error_union) _ = try result;
}

/// Streaming decoder over a simple glyph's flag / x / y arrays.
const PointReader = struct {
    g: []const u8,
    flag_pos: usize,
    x_pos: usize,
    y_pos: usize,
    repeat: u8 = 0,
    flag: u8 = 0,
    x: i32 = 0,
    y: i32 = 0,

    const ON_CURVE = 0x01;
    const X_SHORT = 0x02;
    const Y_SHORT = 0x04;
    const REPEAT = 0x08;
    const X_SAME_OR_POSITIVE = 0x10;
    const Y_SAME_OR_POSITIVE = 0x20;

    /// Positions the reader: walks the flags once to find where the x and y
    /// coordinate arrays start.
    fn init(g: []const u8, flag_pos: usize, num_points: usize) Error!PointReader {
        var pos = flag_pos;
        var i: usize = 0;
        var x_bytes: usize = 0;
        while (i < num_points) {
            const f = rdU8(g, pos) orelse return error.InvalidFont;
            pos += 1;
            var count: usize = 1;
            if (f & REPEAT != 0) {
                count += rdU8(g, pos) orelse return error.InvalidFont;
                pos += 1;
            }
            count = @min(count, num_points - i);
            const size: usize = if (f & X_SHORT != 0) 1 else if (f & X_SAME_OR_POSITIVE != 0) 0 else 2;
            x_bytes += size * count;
            i += count;
        }
        return .{ .g = g, .flag_pos = flag_pos, .x_pos = pos, .y_pos = pos + x_bytes };
    }

    fn next(r: *PointReader) Error!struct { x: f32, y: f32, on: bool } {
        if (r.repeat > 0) {
            r.repeat -= 1;
        } else {
            r.flag = rdU8(r.g, r.flag_pos) orelse return error.InvalidFont;
            r.flag_pos += 1;
            if (r.flag & REPEAT != 0) {
                r.repeat = rdU8(r.g, r.flag_pos) orelse return error.InvalidFont;
                r.flag_pos += 1;
            }
        }
        const f = r.flag;
        if (f & X_SHORT != 0) {
            const v: i32 = rdU8(r.g, r.x_pos) orelse return error.InvalidFont;
            r.x_pos += 1;
            r.x += if (f & X_SAME_OR_POSITIVE != 0) v else -v;
        } else if (f & X_SAME_OR_POSITIVE == 0) {
            r.x += rdI16(r.g, r.x_pos) orelse return error.InvalidFont;
            r.x_pos += 2;
        }
        if (f & Y_SHORT != 0) {
            const v: i32 = rdU8(r.g, r.y_pos) orelse return error.InvalidFont;
            r.y_pos += 1;
            r.y += if (f & Y_SAME_OR_POSITIVE != 0) v else -v;
        } else if (f & Y_SAME_OR_POSITIVE == 0) {
            r.y += rdI16(r.g, r.y_pos) orelse return error.InvalidFont;
            r.y_pos += 2;
        }
        return .{ .x = @floatFromInt(r.x), .y = @floatFromInt(r.y), .on = f & ON_CURVE != 0 };
    }
};

fn emitSimple(g: []const u8, xf: Xform, budget: *u32, sink: anytype) !void {
    const contours: usize = @intCast(rdI16(g, 0) orelse return error.InvalidFont);
    if (contours == 0) return;
    const ends = 10;
    const last_end = rdU16(g, ends + 2 * (contours - 1)) orelse return error.InvalidFont;
    const num_points: usize = @as(usize, last_end) + 1;
    if (num_points > budget.*) return error.InvalidFont;
    budget.* -= @intCast(num_points);
    const instr_len = rdU16(g, ends + 2 * contours) orelse return error.InvalidFont;
    const flags = ends + 2 * contours + 2 + @as(usize, instr_len);
    var reader: PointReader = try .init(g, flags, num_points);

    var first: usize = 0; // index of the contour's first point
    var c: usize = 0;
    while (c < contours) : (c += 1) {
        const end: usize = rdU16(g, ends + 2 * c).?;
        if (end + 1 < first) return error.InvalidFont;
        if (end + 1 == first) continue; // empty contour
        const n = end + 1 - first;
        first = end + 1;

        const p0 = try reader.next();
        const start_raw = xf.apply(p0.x, p0.y);
        var start = start_raw;
        // Off-curve point(s) that precede `start` in contour order, emitted on close.
        var first_ctrl: ?Point = null;
        var ctrl: ?Point = null;
        var i: usize = 1;
        if (!p0.on) {
            if (n == 1) {
                try sinkCall(sink.moveTo(start.x, start.y));
                try sinkCall(sink.close());
                continue;
            }
            const p1 = try reader.next();
            const q1 = xf.apply(p1.x, p1.y);
            i = 2;
            first_ctrl = start_raw;
            if (p1.on) {
                start = q1;
            } else {
                start = start_raw.mid(q1);
                ctrl = q1;
            }
        }
        try sinkCall(sink.moveTo(start.x, start.y));
        while (i < n) : (i += 1) {
            const p = try reader.next();
            const q = xf.apply(p.x, p.y);
            if (p.on) {
                if (ctrl) |cp| {
                    try sinkCall(sink.quadTo(cp.x, cp.y, q.x, q.y));
                    ctrl = null;
                } else {
                    try sinkCall(sink.lineTo(q.x, q.y));
                }
            } else {
                if (ctrl) |cp| {
                    const m = cp.mid(q);
                    try sinkCall(sink.quadTo(cp.x, cp.y, m.x, m.y));
                }
                ctrl = q;
            }
        }
        if (first_ctrl) |fc| {
            if (ctrl) |cp| {
                const m = cp.mid(fc);
                try sinkCall(sink.quadTo(cp.x, cp.y, m.x, m.y));
            }
            try sinkCall(sink.quadTo(fc.x, fc.y, start.x, start.y));
        } else if (ctrl) |cp| {
            try sinkCall(sink.quadTo(cp.x, cp.y, start.x, start.y));
        }
        try sinkCall(sink.close());
    }
}

/// An outline sink that accumulates the bounds of every point it receives.
pub const BoundsSink = struct {
    x_min: f32 = std.math.inf(f32),
    y_min: f32 = std.math.inf(f32),
    x_max: f32 = -std.math.inf(f32),
    y_max: f32 = -std.math.inf(f32),

    fn add(self: *BoundsSink, x: f32, y: f32) void {
        self.x_min = @min(self.x_min, x);
        self.y_min = @min(self.y_min, y);
        self.x_max = @max(self.x_max, x);
        self.y_max = @max(self.y_max, y);
    }

    pub fn moveTo(self: *BoundsSink, x: f32, y: f32) void {
        self.add(x, y);
    }

    pub fn lineTo(self: *BoundsSink, x: f32, y: f32) void {
        self.add(x, y);
    }

    pub fn quadTo(self: *BoundsSink, cx: f32, cy: f32, x: f32, y: f32) void {
        self.add(cx, cy);
        self.add(x, y);
    }

    pub fn close(_: *BoundsSink) void {}

    pub fn box(self: BoundsSink) ?Box {
        if (self.x_min > self.x_max) return null;
        const clamp = struct {
            fn f(v: f32) i16 {
                return @intFromFloat(std.math.clamp(v, -32768, 32767));
            }
        }.f;
        return .{
            .x_min = clamp(@floor(self.x_min)),
            .y_min = clamp(@floor(self.y_min)),
            .x_max = clamp(@ceil(self.x_max)),
            .y_max = clamp(@ceil(self.y_max)),
        };
    }
};

// ---------------------------------------------------------------------------
// Tests (use the system fonts when installed, skip otherwise)

const testing = std.testing;

/// Test details, printed when `verbose` is set.
const verbose = false;
fn note(comptime fmt: []const u8, args: anytype) void {
    if (verbose) std.debug.print(fmt, args);
}

const liberation_sans = "/usr/share/fonts/truetype/liberation/LiberationSans-Regular.ttf";
const dejavu_sans = "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf";

fn loadTestFont(path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(64 << 20)) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
}

/// Records an outline and checks its structure.
const TestSink = struct {
    contours: usize = 0,
    open: bool = false,
    segments: usize = 0,
    bounds: BoundsSink = .{},
    bad: bool = false,

    pub fn moveTo(self: *TestSink, x: f32, y: f32) void {
        if (self.open) self.bad = true;
        self.open = true;
        self.bounds.moveTo(x, y);
    }
    pub fn lineTo(self: *TestSink, x: f32, y: f32) void {
        if (!self.open) self.bad = true;
        self.segments += 1;
        self.bounds.lineTo(x, y);
    }
    pub fn quadTo(self: *TestSink, cx: f32, cy: f32, x: f32, y: f32) void {
        if (!self.open) self.bad = true;
        self.segments += 1;
        self.bounds.quadTo(cx, cy, x, y);
    }
    pub fn close(self: *TestSink) void {
        if (!self.open) self.bad = true;
        self.open = false;
        self.contours += 1;
    }
};

fn expectBoxNear(a: Box, b: Box) !void {
    try testing.expect(@abs(@as(i32, a.x_min) - b.x_min) <= 1);
    try testing.expect(@abs(@as(i32, a.y_min) - b.y_min) <= 1);
    try testing.expect(@abs(@as(i32, a.x_max) - b.x_max) <= 1);
    try testing.expect(@abs(@as(i32, a.y_max) - b.y_max) <= 1);
}

test "truetype: Liberation Sans metrics and advances" {
    const data = try loadTestFont(liberation_sans);
    defer testing.allocator.free(data);
    const font: Font = try .init(data, 0);

    try testing.expectEqual(1, faceCount(data));
    try testing.expectEqual(2048, font.units_per_em);
    try testing.expectEqual(1854, font.ascender);
    try testing.expectEqual(-434, font.descender);
    try testing.expect(font.has_glyf);
    try testing.expect(!font.italic and !font.bold);
    try testing.expectEqual(400, font.weight_class);

    var sum: u32 = 0;
    for ("Hwmqxli") |ch| {
        const g = font.glyphIndex(ch);
        try testing.expect(g != 0);
        const adv = font.advanceWidth(g);
        sum += adv;
        const box = font.glyphBox(g).?;
        note("LiberationSans '{c}' glyph={d} adv={d} lsb={d} box=({d},{d})-({d},{d})\n", .{
            ch, g, adv, font.leftSideBearing(g), box.x_min, box.y_min, box.x_max, box.y_max,
        });
    }
    try testing.expectEqual(7737, sum);
    // 10px: 7737 / 2048 * 10 = 37.7783203125, Chrome's measureText width.
    try testing.expectEqual(37.7783203125, @as(f64, @floatFromInt(sum)) / 2048.0 * 10.0);

    try testing.expectEqual(null, font.glyphBox(font.glyphIndex(' ')));
    try testing.expect(font.advanceWidth(font.glyphIndex(' ')) > 0);

    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("Liberation Sans", font.familyName(&buf).?);
    try testing.expectEqualStrings("Regular", font.subfamilyName(&buf).?);
    note("LiberationSans typo={d}/{d}/{d} win={d}/{d} xh={d} cap={d} use_typo={} line_gap={d}\n", .{
        font.typo_ascender, font.typo_descender, font.typo_line_gap, font.win_ascent,
        font.win_descent,   font.x_height,       font.cap_height,    font.use_typo_metrics,
        font.line_gap,
    });
}

test "truetype: simple and composite outlines" {
    const data = try loadTestFont(liberation_sans);
    defer testing.allocator.free(data);
    const font: Font = try .init(data, 0);

    {
        const g = font.glyphIndex('O');
        var sink: TestSink = .{};
        try font.outline(g, &sink);
        try testing.expect(!sink.bad and !sink.open);
        try testing.expectEqual(2, sink.contours);
        try expectBoxNear(sink.bounds.box().?, font.glyphBox(g).?);
    }

    // Find a composite among accented Latin letters.
    var found: ?u21 = null;
    for ([_]u21{ 0xC1, 0xE9, 0xC5, 0xF1, 0xFC, 0x10D, 0x1EA0 }) |cp| {
        const g = font.glyphIndex(cp);
        const gd = (font.glyphData(g) catch null) orelse continue;
        if (rdI16(gd, 0).? < 0) {
            found = cp;
            break;
        }
    }
    const cp = found orelse return error.SkipZigTest;
    const g = font.glyphIndex(cp);
    const gd = (try font.glyphData(g)).?;
    const header: Box = .{ .x_min = rdI16(gd, 2).?, .y_min = rdI16(gd, 4).?, .x_max = rdI16(gd, 6).?, .y_max = rdI16(gd, 8).? };
    var sink: TestSink = .{};
    try font.outline(g, &sink);
    try testing.expect(!sink.bad and !sink.open);
    try testing.expect(sink.contours >= 2);
    const box = font.glyphBox(g).?;
    try expectBoxNear(sink.bounds.box().?, box);
    try expectBoxNear(header, box);
    note("LiberationSans composite U+{X:0>4} glyph={d} contours={d} box=({d},{d})-({d},{d}) header=({d},{d})-({d},{d})\n", .{
        cp,           g,            sink.contours, box.x_min,    box.y_min, box.x_max, box.y_max,
        header.x_min, header.y_min, header.x_max,  header.y_max,
    });

    // Every glyph decodes and closes its contours; outline bounds match the
    // simple glyph headers.
    var glyph: u16 = 0;
    var checked: usize = 0;
    while (glyph < font.num_glyphs) : (glyph += 1) {
        var s: TestSink = .{};
        try font.outline(glyph, &s);
        try testing.expect(!s.bad and !s.open);
        if (font.glyphBox(glyph)) |b| {
            if (s.bounds.box()) |ob| {
                try expectBoxNear(ob, b);
                checked += 1;
            }
        }
    }
    try testing.expect(checked > 1000);
}

test "truetype: DejaVu Sans cmap format 12, composites, kerning" {
    const data = try loadTestFont(dejavu_sans);
    defer testing.allocator.free(data);
    const font: Font = try .init(data, 0);

    try testing.expectEqual(12, font.cmap.format);
    // U+1D538 MATHEMATICAL DOUBLE-STRUCK CAPITAL A (DejaVu Sans has no U+1D400).
    const bold_a = font.glyphIndex(0x1D538);
    try testing.expect(bold_a != 0);
    try testing.expect(font.glyphIndex('A') != bold_a);
    try testing.expectEqual(0, font.glyphIndex(0x10FFFD));
    try testing.expectEqual(0, font.glyphIndex(0xE0FF0));

    var glyph: u16 = 0;
    var composites: usize = 0;
    while (glyph < font.num_glyphs) : (glyph += 1) {
        var s: TestSink = .{};
        try font.outline(glyph, &s);
        try testing.expect(!s.bad and !s.open);
        const gd = (try font.glyphData(glyph)) orelse continue;
        if (rdI16(gd, 0).? >= 0) {
            if (s.bounds.box()) |ob| try expectBoxNear(ob, font.glyphBox(glyph).?);
            continue;
        }
        composites += 1;
        const header: Box = .{ .x_min = rdI16(gd, 2).?, .y_min = rdI16(gd, 4).?, .x_max = rdI16(gd, 6).?, .y_max = rdI16(gd, 8).? };
        try expectBoxNear(header, font.glyphBox(glyph).?);
    }
    note("DejaVuSans glyphs={d} composites={d} gpos_kern={} lookups={d} kern_table={d}B\n", .{
        font.num_glyphs, composites, font.gpos_kern, font.kern_lookup_count, font.kern_table.len,
    });
    try testing.expect(composites > 100);

    const pairs = [_][2]u8{ .{ 'A', 'V' }, .{ 'T', 'o' }, .{ 'V', 'a' }, .{ 'L', 'T' }, .{ 'A', 'A' } };
    for (pairs) |p| {
        const k = font.kerning(font.glyphIndex(p[0]), font.glyphIndex(p[1]));
        note("DejaVuSans kern '{c}{c}' = {d}\n", .{ p[0], p[1], k });
    }
    try testing.expect(font.kerning(font.glyphIndex('A'), font.glyphIndex('V')) < 0);
}

test "truetype: Liberation Sans kerning" {
    const data = try loadTestFont(liberation_sans);
    defer testing.allocator.free(data);
    const font: Font = try .init(data, 0);
    note("LiberationSans gpos={d}B gpos_kern={} lookups={d} kern_table={d}B\n", .{
        font.gpos.len, font.gpos_kern, font.kern_lookup_count, font.kern_table.len,
    });
    const pairs = [_][2]u8{ .{ 'A', 'V' }, .{ 'T', 'o' }, .{ 'V', 'a' }, .{ 'L', 'T' }, .{ 'A', 'A' }, .{ 'Y', 'o' } };
    var any = false;
    for (pairs) |p| {
        const k = font.kerning(font.glyphIndex(p[0]), font.glyphIndex(p[1]));
        if (k != 0) any = true;
        note("LiberationSans kern '{c}{c}' = {d}\n", .{ p[0], p[1], k });
    }
    try testing.expect(any);
    try testing.expectEqual(0, font.kerning(font.glyphIndex('A'), font.glyphIndex('A')));
}

test "truetype: color emoji cmap format 12" {
    const data = try loadTestFont("/usr/share/fonts/truetype/noto/NotoColorEmoji.ttf");
    defer testing.allocator.free(data);
    const font: Font = try .init(data, 0);
    try testing.expect(font.has_cbdt or font.has_colr);
    try testing.expect(font.glyphIndex(0x1F600) != 0);
    try testing.expectEqual(0, font.glyphIndex('Q'));
    var buf: [128]u8 = undefined;
    note("NotoColorEmoji family='{s}' glyf={} cbdt={} colr={} cmap_format={d} U+1F600 glyph={d}\n", .{
        font.familyName(&buf).?, font.has_glyf, font.has_cbdt, font.has_colr, font.cmap.format, font.glyphIndex(0x1F600),
    });
    var sink: BoundsSink = .{};
    try testing.expectError(error.NoOutlines, font.outline(font.glyphIndex(0x1F600), &sink));
}

test "truetype: ttc collection" {
    const data = loadTestFont("/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc") catch |err| switch (err) {
        error.SkipZigTest => try findAnyTtc(),
        else => return err,
    };
    defer testing.allocator.free(data);
    const count = faceCount(data);
    try testing.expect(count >= 2);
    var buf: [128]u8 = undefined;
    for (0..2) |i| {
        const font: Font = try .init(data, @intCast(i));
        const fam = font.familyName(&buf).?;
        note("TTC face {d}/{d}: family='{s}' glyf={} cff={} weight={d} 'A'={d} U+4E00={d}\n", .{
            i, count, fam, font.has_glyf, font.has_cff, font.weight_class, font.glyphIndex('A'), font.glyphIndex(0x4E00),
        });
    }
    try testing.expectError(error.InvalidFont, Font.init(data, count));
}

fn findAnyTtc() ![]u8 {
    const io = testing.io;
    var dir = std.Io.Dir.cwd().openDir(io, "/usr/share/fonts", .{ .iterate = true }) catch return error.SkipZigTest;
    defer dir.close(io);
    var walker = try dir.walk(testing.allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.ascii.endsWithIgnoreCase(entry.basename, ".ttc")) continue;
        return entry.dir.readFileAlloc(io, entry.basename, testing.allocator, .limited(64 << 20));
    }
    return error.SkipZigTest;
}

test "truetype: truncated name and cmap tables" {
    // name: count says 2 records, the table ends inside the second one.
    var name: [6 + 12 + 9]u8 = @splat(0);
    std.mem.writeInt(u16, name[2..4], 2, .big);
    std.mem.writeInt(u16, name[4..6], @intCast(name.len), .big);
    var buf: [32]u8 = undefined;
    for (0..name.len + 1) |len| _ = nameString(name[0..len], 1, &buf);
    // cmap: 2 encoding records, the table ends inside the second one.
    var cmap: [4 + 8 + 5]u8 = @splat(0);
    std.mem.writeInt(u16, cmap[2..4], 2, .big);
    for (0..cmap.len + 1) |len| try testing.expectEqual(0, Cmap.init(cmap[0..len]).lookup('A'));
}

test "truetype: malformed data never crashes" {
    const data = try loadTestFont(liberation_sans);
    defer testing.allocator.free(data);

    try testing.expectError(error.InvalidFont, Font.init(&.{}, 0));
    try testing.expectError(error.InvalidFont, Font.init("ttcf\x00\x01\x00\x00\x00\x00\x00\x05", 0));
    try testing.expectError(error.InvalidFont, Font.init(data, 1));

    // Truncations and byte corruption: everything must fail cleanly or work.
    const copy = try testing.allocator.dupe(u8, data);
    defer testing.allocator.free(copy);
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    const rand = prng.random();
    var round: usize = 0;
    while (round < 200) : (round += 1) {
        @memcpy(copy, data);
        const len = if (round % 4 == 0) rand.uintLessThan(usize, data.len) else data.len;
        var k: usize = 0;
        while (k < 64) : (k += 1) copy[rand.uintLessThan(usize, copy.len)] = rand.int(u8);
        const font = Font.init(copy[0..len], 0) catch continue;
        var buf: [64]u8 = undefined;
        _ = font.familyName(&buf);
        for ("AVTo1é") |ch| {
            const g = font.glyphIndex(ch);
            _ = font.advanceWidth(g);
            _ = font.leftSideBearing(g);
            _ = font.glyphBox(g);
            _ = font.kerning(g, font.glyphIndex('V'));
            var s: BoundsSink = .{};
            font.outline(g, &s) catch {};
        }
        var g: u16 = 0;
        while (g < font.num_glyphs) : (g += 97) {
            var s: BoundsSink = .{};
            font.outline(g, &s) catch {};
        }
        const cov = try font.coverage(testing.allocator);
        testing.allocator.free(cov);
    }
}

test "truetype: all declarations compile" {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(Font);
    std.testing.refAllDecls(Cmap);
    std.testing.refAllDecls(BoundsSink);
    const data = try loadTestFont(liberation_sans);
    defer testing.allocator.free(data);
    const font: Font = try .init(data, 0);
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("Liberation Sans", font.fullName(&buf).?);
    try testing.expect(!font.hasColorGlyphs());
}

/// A sink whose methods can fail: errors must propagate out of `outline`.
const FailingSink = struct {
    calls: usize = 0,
    limit: usize,

    fn step(self: *FailingSink) error{SinkFull}!void {
        self.calls += 1;
        if (self.calls > self.limit) return error.SinkFull;
    }
    pub fn moveTo(self: *FailingSink, _: f32, _: f32) !void {
        return self.step();
    }
    pub fn lineTo(self: *FailingSink, _: f32, _: f32) !void {
        return self.step();
    }
    pub fn quadTo(self: *FailingSink, _: f32, _: f32, _: f32, _: f32) !void {
        return self.step();
    }
    pub fn close(self: *FailingSink) !void {
        return self.step();
    }
};

test "truetype: sink errors propagate" {
    const data = try loadTestFont(liberation_sans);
    defer testing.allocator.free(data);
    const font: Font = try .init(data, 0);
    var sink: FailingSink = .{ .limit = 3 };
    try testing.expectError(error.SinkFull, font.outline(font.glyphIndex(0xC1), &sink));
    var ok: FailingSink = .{ .limit = 1000 };
    try font.outline(font.glyphIndex(0xC1), &ok);
}

test "truetype: coverage" {
    const data = try loadTestFont(liberation_sans);
    defer testing.allocator.free(data);
    const font: Font = try .init(data, 0);
    const cov = try font.coverage(testing.allocator);
    defer testing.allocator.free(cov);
    try testing.expect(rangesContain(cov, 'A'));
    try testing.expect(rangesContain(cov, 0xE9));
    try testing.expect(!rangesContain(cov, 0x0E20));
    for (cov, 0..) |r, i| {
        try testing.expect(r.first <= r.last);
        if (i > 0) try testing.expect(r.first > cov[i - 1].last + 1);
    }
    var cp: u21 = 0;
    while (cp < 0x3000) : (cp += 1) {
        try testing.expectEqual(font.glyphIndex(cp) != 0, rangesContain(cov, cp));
    }
}
