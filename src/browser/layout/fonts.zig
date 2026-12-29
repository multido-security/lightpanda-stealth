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

//! Text measurement for layout: the canvas shaper (font matching, fallback,
//! kerning) and the metrics Blink takes from a font, cached across layouts.

const std = @import("std");
const lp = @import("lightpanda");

const text = @import("../webapi/canvas/text.zig");
const Style = @import("Style.zig");

const Allocator = std.mem.Allocator;

pub const Metrics = text.LineMetrics;

/// A shaped string: the pen position before each byte, and after the last.
pub const Shaped = struct {
    pos: []const f32,

    pub fn width(self: Shaped, start: usize, end: usize) f64 {
        return @as(f64, self.pos[end]) - @as(f64, self.pos[start]);
    }

    pub fn total(self: Shaped) f64 {
        return self.pos[self.pos.len - 1];
    }
};

/// A text width as LayoutNG keeps it: rounded up to a LayoutUnit (1/64px).
pub fn snap(w: f64) f64 {
    if (w <= 0) return 0;
    return @ceil(w * 64 - 1e-3) / 64;
}

const FontKey = struct {
    families: []const u8,
    size: u64,
    weight: u16,
    italic: bool,
};

const FontKeyContext = struct {
    pub fn hash(_: FontKeyContext, k: FontKey) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(k.families);
        h.update(std.mem.asBytes(&k.size));
        h.update(std.mem.asBytes(&k.weight));
        h.update(std.mem.asBytes(&k.italic));
        return h.final();
    }
    pub fn eql(_: FontKeyContext, a: FontKey, b: FontKey) bool {
        return a.size == b.size and a.weight == b.weight and a.italic == b.italic and std.mem.eql(u8, a.families, b.families);
    }
};

const ShapeKey = struct {
    font: FontKey,
    letter_spacing: u64,
    word_spacing: u64,
    str: []const u8,
};

const ShapeKeyContext = struct {
    pub fn hash(_: ShapeKeyContext, k: ShapeKey) u64 {
        var h = std.hash.Wyhash.init(FontKeyContext.hash(.{}, k.font));
        h.update(std.mem.asBytes(&k.letter_spacing));
        h.update(std.mem.asBytes(&k.word_spacing));
        h.update(k.str);
        return h.final();
    }
    pub fn eql(_: ShapeKeyContext, a: ShapeKey, b: ShapeKey) bool {
        return FontKeyContext.eql(.{}, a.font, b.font) and a.letter_spacing == b.letter_spacing and
            a.word_spacing == b.word_spacing and std.mem.eql(u8, a.str, b.str);
    }
};

/// Shaped strings and font metrics, kept from one layout to the next: a
/// relayout after a small change reshapes nothing.
pub const Cache = struct {
    arena: std.heap.ArenaAllocator,
    metrics: std.HashMapUnmanaged(FontKey, Metrics, FontKeyContext, 80) = .empty,
    shaped: std.HashMapUnmanaged(ShapeKey, Shaped, ShapeKeyContext, 80) = .empty,
    bytes: usize = 0,

    /// Past this the cache starts over, which bounds a page that keeps
    /// changing its text.
    const max_bytes = 32 * 1024 * 1024;

    pub fn init(allocator: Allocator) Cache {
        return .{ .arena = .init(allocator) };
    }

    pub fn deinit(self: *Cache) void {
        self.arena.deinit();
    }

    fn reset(self: *Cache) void {
        self.metrics = .empty;
        self.shaped = .empty;
        self.bytes = 0;
        _ = self.arena.reset(.retain_capacity);
    }

    fn keyOf(style: *const Style) FontKey {
        return .{
            .families = style.families,
            .size = @bitCast(style.font_size),
            .weight = style.font_weight,
            .italic = style.italic,
        };
    }

    pub fn metricsFor(self: *Cache, style: *const Style) Metrics {
        const key = keyOf(style);
        if (self.metrics.get(key)) |m| return m;
        const m = text.lineMetrics(lp.io, style.fontOf(), style.families);
        const owned: FontKey = .{
            .families = self.arena.allocator().dupe(u8, key.families) catch return m,
            .size = key.size,
            .weight = key.weight,
            .italic = key.italic,
        };
        self.metrics.put(self.arena.allocator(), owned, m) catch {};
        return m;
    }

    /// `str` shaped in the style's font: whitespace already processed.
    pub fn shape(self: *Cache, scratch: Allocator, str: []const u8, style: *const Style) !Shaped {
        const key: ShapeKey = .{
            .font = keyOf(style),
            .letter_spacing = @bitCast(style.letter_spacing),
            .word_spacing = @bitCast(style.word_spacing),
            .str = str,
        };
        if (self.shaped.get(key)) |s| return s;
        if (self.bytes > max_bytes) self.reset();

        var run = try text.layout(scratch, lp.io, str, style.fontOf(), style.families, .{
            .letter_spacing = style.letter_spacing,
            .word_spacing = style.word_spacing,
        });
        defer run.deinit(scratch);

        const a = self.arena.allocator();
        const pos = try a.alloc(f32, str.len + 1);
        pos[str.len] = @floatCast(run.width);
        if (run.estimated) {
            // No font: spread the estimate over the bytes.
            const per = if (str.len == 0) 0 else run.width / @as(f64, @floatFromInt(str.len));
            for (pos[0..str.len], 0..) |*p, i| p.* = @floatCast(per * @as(f64, @floatFromInt(i)));
        } else {
            // A byte without a glyph of its own (inside a character, a
            // joiner, a cluster's tail) takes the next glyph's position.
            var starts = try scratch.alloc(f32, str.len);
            defer scratch.free(starts);
            var has = try scratch.alloc(bool, str.len);
            defer scratch.free(has);
            @memset(has, false);
            for (run.glyphs.items) |g| {
                if (g.byte < str.len and !has[g.byte]) {
                    has[g.byte] = true;
                    starts[g.byte] = @floatCast(g.x);
                }
            }
            var i = str.len;
            while (i > 0) {
                i -= 1;
                pos[i] = if (has[i]) starts[i] else pos[i + 1];
            }
        }
        const owned: ShapeKey = .{
            .font = .{
                .families = try a.dupe(u8, key.font.families),
                .size = key.font.size,
                .weight = key.font.weight,
                .italic = key.font.italic,
            },
            .letter_spacing = key.letter_spacing,
            .word_spacing = key.word_spacing,
            .str = try a.dupe(u8, str),
        };
        const shaped: Shaped = .{ .pos = pos };
        try self.shaped.put(a, owned, shaped);
        self.bytes += str.len * 5 + 64;
        return shaped;
    }
};

/// The half-leading split Blink makes: the ascent side gets the floor of
/// half the leading.
pub fn ascentDescent(m: Metrics, line_height: f64) [2]f64 {
    const content = m.ascent + m.descent;
    const leading = line_height - content;
    const top = @floor(leading / 2);
    return .{ m.ascent + top, line_height - m.ascent - top };
}

/// The used line-height of a style.
pub fn lineHeight(m: Metrics, style: *const Style) f64 {
    return switch (style.line_height) {
        .normal => m.lineSpacing(),
        .px => |px| px,
        .number => |n| n * style.font_size,
    };
}
