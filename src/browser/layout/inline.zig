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

//! The inline formatting context: white-space processing, line breaking at
//! the opportunities of shaped text, line box heights from each inline's
//! font metrics and line-height, vertical-align and text-align.

const std = @import("std");

const Box = @import("Box.zig");
const Style = @import("Style.zig");
const fonts = @import("fonts.zig");
const Engine = @import("Engine.zig");

const Allocator = std.mem.Allocator;

const Item = struct {
    kind: Kind,
    box: *Box,
    str: []const u8 = "",
    shaped: ?fonts.Shaped = null,

    const Kind = enum { text, open, close, atomic, br, float, abs, block };
};

fn collect(e: *Engine, container: *Box, items: *std.ArrayList(Item)) !void {
    var prev_space = true;
    _ = try collectInto(e, container, items, &prev_space);
}

/// What an inline box's contents say about whether it needs a fragment.
const Contents = struct {
    /// Anything that takes part in a line: text, an atomic, a non-empty box.
    content: bool = false,
    /// A direct atomic child, or a child box Chrome can't fold into it.
    needs_box: bool = false,
};

fn collectInto(e: *Engine, parent: *Box, items: *std.ArrayList(Item), prev_space: *bool) !Contents {
    var info: Contents = .{};
    var c = parent.first;
    while (c) |child| : (c = child.next) {
        // Laid out again (a flex measure, a scrollbar): this layout's lines
        // replace the last one's.
        child.fragments = .empty;
        if (child.out_of_flow) {
            try items.append(e.arena, .{ .kind = if (child.style.float != .none) .float else .abs, .box = child });
            continue;
        }
        switch (child.kind) {
            .text => {
                try process(e.arena, child, prev_space);
                const shaped = try e.font_cache.shape(e.scratch, child.rendered, child.style);
                try items.append(e.arena, .{ .kind = .text, .box = child, .str = child.rendered, .shaped = shaped });
                if (child.rendered.len > 0) info.content = true;
            },
            .br => {
                prev_space.* = true;
                try items.append(e.arena, .{ .kind = .br, .box = child });
            },
            .inline_box => {
                try items.append(e.arena, .{ .kind = .open, .box = child });
                const inner = try collectInto(e, child, items, prev_space);
                try items.append(e.arena, .{ .kind = .close, .box = child });
                // An empty one keeps a box, to have a place.
                child.culled = inner.content and !inner.needs_box and !ownsFragment(child);
                if (inner.content) info.content = true;
                if (parent.kind == .inline_box and foldsInto(e, child, parent)) info.needs_box = true;
            },
            else => {
                info.content = true;
                if (child.inline_level) {
                    prev_space.* = false;
                    try items.append(e.arena, .{ .kind = .atomic, .box = child });
                    // The box's height can differ from the atomic's.
                    info.needs_box = true;
                } else {
                    prev_space.* = true;
                    try items.append(e.arena, .{ .kind = .block, .box = child });
                }
            },
        }
    }
    return info;
}

/// Whether an inline box draws or offsets something, so Chrome gives it a
/// fragment of its own.
fn ownsFragment(b: *const Box) bool {
    const s = b.style;
    if (s.paints_box or s.position != .static) return true;
    for (0..4) |i| {
        if (s.border[i] != 0) return true;
        if (!isZero(s.padding[i]) or !isZero(s.margin[i])) return true;
    }
    return false;
}

fn isZero(l: Style.Length) bool {
    return switch (l) {
        .px => |v| v == 0,
        .percent => |v| v == 0,
        else => false,
    };
}

/// Whether `child` can't be folded into `parent`'s rects: it has inline
/// margins, or sits on other font metrics or another baseline.
fn foldsInto(e: *Engine, child: *const Box, parent: *const Box) bool {
    if (!isZero(child.style.margin[Style.left]) or !isZero(child.style.margin[Style.right])) return true;
    if (child.style.vertical_align != .baseline) return true;
    const a = e.font_cache.metricsFor(child.style);
    const b = e.font_cache.metricsFor(parent.style);
    return @abs(a.ascent - b.ascent) > 1e-6 or @abs(a.descent - b.descent) > 1e-6;
}

/// White-space processing and text-transform of a text box, into
/// `rendered` and `src_map`.
fn process(arena: Allocator, box: *Box, prev_space: *bool) !void {
    const ws = box.style.white_space;
    const src = box.text;
    var out: std.ArrayList(u8) = try .initCapacity(arena, src.len);
    var map: std.ArrayList(u32) = try .initCapacity(arena, src.len + 1);
    var changed = false;
    var i: usize = 0;
    while (i < src.len) : (i += 1) {
        var ch = src[i];
        if (ch == '\r') {
            changed = true;
            if (i + 1 < src.len and src[i + 1] == '\n') continue;
            ch = '\n';
        }
        if (ws.collapse) {
            const is_nl = ch == '\n';
            if (is_nl and ws.newlines) {
                // Spaces before a preserved newline go.
                while (out.items.len > 0 and out.items[out.items.len - 1] == ' ') {
                    out.items.len -= 1;
                    map.items.len -= 1;
                }
                try out.append(arena, '\n');
                try map.append(arena, @intCast(i));
                prev_space.* = true;
                changed = true;
                continue;
            }
            if (ch == ' ' or ch == '\t' or is_nl or ch == 0x0c) {
                if (prev_space.*) {
                    changed = true;
                    continue;
                }
                if (ch != ' ') changed = true;
                try out.append(arena, ' ');
                try map.append(arena, @intCast(i));
                prev_space.* = true;
                continue;
            }
        } else if (ch == '\t') {
            // A tab stop every 8 spaces, measured from nothing better.
            for (0..8) |_| {
                try out.append(arena, ' ');
                try map.append(arena, @intCast(i));
            }
            changed = true;
            prev_space.* = false;
            continue;
        }
        try out.append(arena, ch);
        try map.append(arena, @intCast(i));
        prev_space.* = false;
    }
    try map.append(arena, @intCast(src.len));

    switch (box.style.text_transform) {
        .none => {},
        .uppercase => for (out.items) |*ch| {
            ch.* = std.ascii.toUpper(ch.*);
        },
        .lowercase => for (out.items) |*ch| {
            ch.* = std.ascii.toLower(ch.*);
        },
        .capitalize => {
            var start = true;
            for (out.items) |*ch| {
                if (std.ascii.isAlphanumeric(ch.*) or ch.* >= 0x80) {
                    if (start) ch.* = std.ascii.toUpper(ch.*);
                    start = false;
                } else {
                    start = true;
                }
            }
        },
    }
    box.rendered = out.items;
    box.src_map = if (changed) map.items else null;
}

fn isCjk(cp: u21) bool {
    return (cp >= 0x2E80 and cp <= 0x9FFF) or (cp >= 0xAC00 and cp <= 0xD7AF) or
        (cp >= 0xF900 and cp <= 0xFAFF) or (cp >= 0xFF00 and cp <= 0xFFEF) or
        (cp >= 0x20000 and cp <= 0x2FFFF);
}

fn cpAt(s: []const u8, i: usize) struct { cp: u21, len: usize } {
    const len = std.unicode.utf8ByteSequenceLength(s[i]) catch return .{ .cp = s[i], .len = 1 };
    if (i + len > s.len) return .{ .cp = s[i], .len = 1 };
    const cp = std.unicode.utf8Decode(s[i .. i + len]) catch return .{ .cp = s[i], .len = 1 };
    return .{ .cp = cp, .len = len };
}

/// The end of the unbreakable run that starts at i: up to a space, a
/// newline or a break opportunity (after a hyphen, around CJK).
fn wordEnd(s: []const u8, i_: usize) usize {
    var i = i_;
    while (i < s.len) {
        const ch = s[i];
        if (ch == ' ' or ch == '\n') return i;
        const c = cpAt(s, i);
        if (isCjk(c.cp)) {
            return if (i == i_) i + c.len else i;
        }
        i += c.len;
        if (ch == '-' and i < s.len and i - i_ > 1 and std.ascii.isAlphanumeric(s[i])) return i;
        if (i < s.len and isCjk(cpAt(s, i).cp)) return i;
    }
    return i;
}

const Piece = struct {
    item: u32,
    start: u32 = 0,
    end: u32 = 0,
    x: f64,
    w: f64,
    /// Trailing spaces, which hang past the line's end.
    trailing: f64 = 0,
};

const Line = struct {
    e: *Engine,
    container: *Box,
    items: []Item,
    content_w: f64,
    own_h: ?f64,
    bfc: Engine.Bfc,
    ox: f64,
    oy: f64,

    pieces: std.ArrayList(Piece) = .empty,
    /// Inline boxes open where the line starts (they continue on it).
    open_at_start: std.ArrayList(*Box) = .empty,
    open: std.ArrayList(*Box) = .empty,
    x: f64 = 0,
    y: f64 = 0,
    left: f64 = 0,
    right: f64 = 0,
    lines: u32 = 0,
    first_baseline: ?f64 = null,
    last_baseline: ?f64 = null,
    first: bool = true,
    has_content: bool = false,

    fn band(self: *Line) void {
        const m = self.e.font_cache.metricsFor(self.container.style);
        const h = fonts.lineHeight(m, self.container.style);
        const b = self.bfc.floats.band(self.bfc.y + self.y, h, self.bfc.x, self.bfc.x + self.content_w);
        self.left = b[0] - self.bfc.x;
        self.right = b[1] - self.bfc.x;
        if (self.first) {
            self.left += self.container.style.text_indent.resolveOr0(self.content_w);
        }
    }

    fn avail(self: *const Line) f64 {
        return self.right - self.left;
    }

    fn wraps(self: *const Line, style: *const Style) bool {
        _ = self;
        return style.white_space.wrap;
    }

    fn addText(self: *Line, idx: u32, item: *Item) !void {
        const s = item.str;
        const style = item.box.style;
        const collapse = style.white_space.collapse;
        const wrap = self.wraps(style);
        var i: usize = 0;
        while (i < s.len) {
            if (collapse and !self.has_content and self.onlyOpenPieces()) {
                // A collapsible space at the start of a line goes.
                while (i < s.len and s[i] == ' ') i += 1;
                if (i >= s.len) break;
            }
            if (s[i] == '\n') {
                try self.extend(idx, i, i + 1, i);
                try self.finish(true);
                i += 1;
                continue;
            }
            const we = wordEnd(s, i);
            var j = we;
            while (j < s.len and s[j] == ' ') j += 1;
            if (wrap and self.has_content and self.xIfExtended(idx, i, we) > self.avail() + 0.01) {
                try self.finish(false);
                continue;
            }
            try self.extend(idx, i, j, we);
            if (we > i) self.has_content = true;
            if (!collapse and j > i) self.has_content = true;
            i = j;
        }
    }

    fn onlyOpenPieces(self: *const Line) bool {
        for (self.pieces.items) |p| {
            const k = self.items[p.item].kind;
            if (k != .open and k != .close) return false;
        }
        return true;
    }

    /// The piece of text item `idx` that [start, end) would join: the last
    /// one when it ends at `start`.
    fn joins(self: *Line, idx: u32, start: usize) ?*Piece {
        if (self.pieces.items.len == 0) return null;
        const last = &self.pieces.items[self.pieces.items.len - 1];
        if (last.item == idx and last.end == start) return last;
        return null;
    }

    /// Where the line would end with text [start, end) of item `idx` on it.
    fn xIfExtended(self: *Line, idx: u32, start: usize, end: usize) f64 {
        const sh = self.items[idx].shaped.?;
        if (self.joins(idx, start)) |last| {
            return last.x + fonts.snap(sh.width(last.start, end));
        }
        return self.x + fonts.snap(sh.width(start, end));
    }

    /// Adds text [start, end) of item `idx`, whose glyphs end at
    /// `content_end` (spaces follow). A piece is as wide as Chrome's: its
    /// width rounded up to a LayoutUnit.
    fn extend(self: *Line, idx: u32, start: usize, end: usize, content_end: usize) !void {
        const sh = self.items[idx].shaped.?;
        const piece = self.joins(idx, start) orelse blk: {
            try self.pieces.append(self.e.arena, .{ .item = idx, .start = @intCast(start), .end = @intCast(start), .x = self.x, .w = 0 });
            break :blk &self.pieces.items[self.pieces.items.len - 1];
        };
        piece.end = @intCast(end);
        piece.w = fonts.snap(sh.width(piece.start, end));
        piece.trailing = piece.w - fonts.snap(sh.width(piece.start, @max(piece.start, content_end)));
        self.x = piece.x + piece.w;
    }

    fn inlineStart(box: *const Box) f64 {
        return box.margin[Style.left] + box.border[Style.left] + box.padding[Style.left];
    }

    fn inlineEnd(box: *const Box) f64 {
        return box.margin[Style.right] + box.border[Style.right] + box.padding[Style.right];
    }

    /// Ends the line: its height from what it holds, then everything on it
    /// placed.
    fn finish(self: *Line, forced: bool) !void {
        const e = self.e;
        if (self.pieces.items.len == 0 and self.open_at_start.items.len == 0 and !forced) return;

        // Trailing spaces hang: the line ends at the last text's last glyph.
        var hang: f64 = 0;
        var last_text: ?*Piece = null;
        {
            var k = self.pieces.items.len;
            while (k > 0) {
                k -= 1;
                const p = &self.pieces.items[k];
                const kind = self.items[p.item].kind;
                if (kind == .close or kind == .open) continue;
                if (kind == .text and self.items[p.item].box.style.white_space.collapse) {
                    hang = p.trailing;
                    last_text = p;
                }
                break;
            }
        }
        const line_w = self.x - hang;

        var visible = forced;
        for (self.pieces.items) |p| {
            const it = self.items[p.item];
            switch (it.kind) {
                .text => if (p.w - p.trailing > 0 or !it.box.style.white_space.collapse and p.end > p.start) {
                    visible = true;
                },
                .atomic, .br => visible = true,
                .open => if (inlineStart(it.box) != 0) {
                    visible = true;
                },
                .close => if (inlineEnd(it.box) != 0) {
                    visible = true;
                },
                else => {},
            }
        }

        const cs = self.container.style;
        const cm = e.font_cache.metricsFor(cs);
        var max_a: f64 = 0;
        var max_d: f64 = 0;
        if (visible) {
            const ad = fonts.ascentDescent(cm, fonts.lineHeight(cm, cs));
            max_a = ad[0];
            max_d = ad[1];
        }
        // Inline boxes on the line contribute their own strut.
        for (self.open_at_start.items) |b| contribute(e, b, &max_a, &max_d, visible);
        var deferred_h: f64 = 0;
        for (self.pieces.items) |p| {
            const it = self.items[p.item];
            switch (it.kind) {
                .text => if (visible) {
                    const m = e.font_cache.metricsFor(it.box.style);
                    const ad = fonts.ascentDescent(m, fonts.lineHeight(m, it.box.style));
                    const shift = shiftOf(e, it.box.parent);
                    max_a = @max(max_a, ad[0] - shift);
                    max_d = @max(max_d, ad[1] + shift);
                },
                .open => contribute(e, it.box, &max_a, &max_d, visible),
                .atomic => {
                    const ad = atomicAD(e, it.box);
                    switch (it.box.style.vertical_align) {
                        .top, .bottom => deferred_h = @max(deferred_h, ad[0] + ad[1]),
                        else => {
                            max_a = @max(max_a, ad[0]);
                            max_d = @max(max_d, ad[1]);
                        },
                    }
                },
                else => {},
            }
        }
        var line_h = if (visible) max_a + max_d else 0;
        if (deferred_h > line_h) {
            max_d += deferred_h - line_h;
            line_h = deferred_h;
        }
        const baseline = self.y + max_a;

        const free = self.avail() - line_w;
        const offset = self.left + switch (cs.text_align) {
            .left, .justify => 0,
            .center => @max(0, free) / 2,
            .right => @max(0, free),
        };

        // Fragments of the inline boxes: from where they open on the line
        // (or its start) to where they close (or its end).
        var starts: std.AutoHashMapUnmanaged(*Box, f64) = .empty;
        for (self.open_at_start.items) |b| try starts.put(e.arena, b, 0);
        for (self.pieces.items) |*p| {
            const it = self.items[p.item];
            const x = self.ox + offset + p.x;
            switch (it.kind) {
                .text => {
                    const m = e.font_cache.metricsFor(it.box.style);
                    const shift = shiftOf(e, it.box.parent);
                    const w = if (p == last_text) p.w - p.trailing else p.w;
                    // Only spaces the line end collapses: nothing is drawn.
                    if (p == last_text and p.trailing > 0 and w <= 1e-6) continue;
                    it.box.frag_origin = self.container;
                    try it.box.fragments.append(e.arena, .{
                        .rect = .{ .x = x, .y = self.oy + baseline - m.ascent + shift, .w = @max(0, w), .h = m.ascent + m.descent },
                        .start = p.start,
                        .end = p.end,
                        .baseline = self.oy + baseline + shift,
                    });
                },
                .open => try starts.put(e.arena, it.box, p.x + it.box.margin[Style.left]),
                .close => {
                    const s = starts.get(it.box) orelse 0;
                    _ = starts.remove(it.box);
                    try inlineFragment(e, self, it.box, offset, s, p.x + p.w - it.box.margin[Style.right], baseline);
                },
                .atomic => {
                    const b = it.box;
                    const ad = atomicAD(e, b);
                    const mh = ad[0] + ad[1];
                    const top = switch (b.style.vertical_align) {
                        .top => self.y,
                        .bottom => self.y + line_h - mh,
                        else => baseline - ad[0],
                    };
                    b.origin = self.container;
                    b.x = x + b.margin[Style.left];
                    b.y = self.oy + top + b.margin[Style.top];
                },
                .br => {
                    const b = it.box;
                    b.origin = self.container;
                    b.x = x;
                    b.y = self.oy + baseline - cm.ascent;
                    b.w = 0;
                    b.h = cm.ascent + cm.descent;
                },
                else => {},
            }
        }
        // Still open at the line's end: up to it.
        var sit = starts.iterator();
        while (sit.next()) |entry| {
            try inlineFragment(e, self, entry.key_ptr.*, offset, entry.value_ptr.*, line_w, baseline);
        }

        if (visible) {
            if (self.first_baseline == null) self.first_baseline = self.oy + baseline;
            self.last_baseline = self.oy + baseline;
            self.y += line_h;
            self.lines += 1;
        }
        self.open_at_start.clearRetainingCapacity();
        try self.open_at_start.appendSlice(e.arena, self.open.items);
        self.pieces.clearRetainingCapacity();
        self.x = 0;
        self.has_content = false;
        self.first = false;
        self.band();
    }
};

fn inlineFragment(e: *Engine, line: *Line, b: *Box, offset: f64, x0: f64, x1: f64, baseline: f64) !void {
    const m = e.font_cache.metricsFor(b.style);
    const shift = shiftOf(e, b);
    b.frag_origin = line.container;
    const top = baseline + shift - m.ascent - b.padding[Style.top] - b.border[Style.top];
    const h = m.ascent + m.descent + b.verticalEdges();
    try b.fragments.append(e.arena, .{
        .rect = .{ .x = line.ox + offset + x0, .y = line.oy + top, .w = @max(0, x1 - x0), .h = h },
        .baseline = line.oy + baseline + shift,
    });
}

fn contribute(e: *Engine, b: *Box, max_a: *f64, max_d: *f64, visible: bool) void {
    if (!visible) return;
    const m = e.font_cache.metricsFor(b.style);
    const ad = fonts.ascentDescent(m, fonts.lineHeight(m, b.style));
    const shift = shiftOf(e, b);
    max_a.* = @max(max_a.*, ad[0] - shift);
    max_d.* = @max(max_d.*, ad[1] + shift);
}

/// How far vertical-align moves an inline box's baseline down from its
/// parent's, added up through the inline boxes around it.
fn shiftOf(e: *Engine, box_: ?*Box) f64 {
    var total: f64 = 0;
    var box = box_;
    while (box) |b| : (box = b.parent) {
        if (b.kind != .inline_box) break;
        const parent_style = if (b.parent) |p| p.style else b.style;
        total += ownShift(e, b.style, parent_style);
    }
    return total;
}

fn ownShift(e: *Engine, s: *const Style, parent: *const Style) f64 {
    return switch (s.vertical_align) {
        .baseline, .top, .bottom => 0,
        // Chrome's LayoutUnit math: the font size over 5 or 3, then plus 1.
        .sub => @trunc(Box.lu(parent.font_size) * 64 / 5) / 64 + 1,
        .super => -(@trunc(Box.lu(parent.font_size) * 64 / 3) / 64 + 1),
        .px => |px| -px,
        .percent => |f| blk: {
            const m = e.font_cache.metricsFor(s);
            break :blk -f * fonts.lineHeight(m, s);
        },
        .middle => blk: {
            const m = e.font_cache.metricsFor(s);
            const pm = e.font_cache.metricsFor(parent);
            break :blk (m.ascent - m.descent) / 2 - pm.x_height / 2;
        },
        .text_top => blk: {
            const m = e.font_cache.metricsFor(s);
            const pm = e.font_cache.metricsFor(parent);
            break :blk m.ascent - pm.ascent;
        },
        .text_bottom => blk: {
            const m = e.font_cache.metricsFor(s);
            const pm = e.font_cache.metricsFor(parent);
            break :blk pm.descent - m.descent;
        },
    };
}

/// An atomic inline's extent above and below the baseline, margins in.
fn atomicAD(e: *Engine, b: *Box) [2]f64 {
    const mh = b.margin[Style.top] + b.h + b.margin[Style.bottom];
    var a = mh;
    if (b.last_baseline) |base| a = b.margin[Style.top] + base;
    var d = mh - a;
    const parent_style = if (b.parent) |p| p.style else b.style;
    switch (b.style.vertical_align) {
        .middle => {
            const pm = e.font_cache.metricsFor(parent_style);
            a = mh / 2 + pm.x_height / 2;
            d = mh - a;
        },
        .text_top => {
            const pm = e.font_cache.metricsFor(parent_style);
            a = pm.ascent;
            d = mh - a;
        },
        .text_bottom => {
            const pm = e.font_cache.metricsFor(parent_style);
            d = pm.descent;
            a = mh - d;
        },
        .baseline, .top, .bottom => {},
        else => {
            const shift = ownShift(e, b.style, parent_style);
            a -= shift;
            d += shift;
        },
    }
    return .{ a, d };
}

pub fn layout(e: *Engine, container: *Box, content_w: f64, own_h: ?f64, bfc: Engine.Bfc, ox: f64, oy: f64) !Engine.LinesResult {
    var items: std.ArrayList(Item) = .empty;
    try collect(e, container, &items);

    var line: Line = .{
        .e = e,
        .container = container,
        .items = items.items,
        .content_w = content_w,
        .own_h = own_h,
        .bfc = bfc,
        .ox = ox,
        .oy = oy,
    };
    line.band();

    // A forced break ends its line after the close tags that follow it, so
    // `<span>a<br></span>` closes the span on the first line.
    var forced = false;
    for (items.items, 0..) |*item, i| {
        const idx: u32 = @intCast(i);
        if (forced and item.kind != .close) {
            forced = false;
            try line.finish(true);
        }
        switch (item.kind) {
            .text => try line.addText(idx, item),
            .open => {
                const b = item.box;
                Engine.edges(b, content_w);
                const w = Line.inlineStart(b);
                try line.pieces.append(e.arena, .{ .item = idx, .x = line.x, .w = w });
                line.x += w;
                try line.open.append(e.arena, b);
            },
            .close => {
                const b = item.box;
                const w = Line.inlineEnd(b);
                try line.pieces.append(e.arena, .{ .item = idx, .x = line.x, .w = w });
                line.x += w;
                // Pop it, wherever it is.
                var k = line.open.items.len;
                while (k > 0) {
                    k -= 1;
                    if (line.open.items[k] == b) {
                        _ = line.open.orderedRemove(k);
                        break;
                    }
                }
            },
            .atomic => {
                const b = item.box;
                _ = try e.layoutBlockBox(b, content_w, own_h, null, .{ .shrink = true });
                const mw = b.margin[Style.left] + b.w + b.margin[Style.right];
                const parent_style = if (b.parent) |p| p.style else container.style;
                if (parent_style.white_space.wrap and line.has_content and line.x + mw > line.avail() + 0.01) {
                    try line.finish(false);
                }
                try line.pieces.append(e.arena, .{ .item = idx, .x = line.x, .w = mw });
                line.x += mw;
                line.has_content = true;
            },
            .br => {
                try line.pieces.append(e.arena, .{ .item = idx, .x = line.x, .w = 0 });
                forced = true;
            },
            .float => {
                try e.placeFloat(item.box, content_w, own_h, bfc, ox, oy, line.y, line.left, line.right);
                // The line narrows around it.
                const keep_first = line.first;
                line.band();
                line.first = keep_first;
            },
            .abs => {
                const b = item.box;
                b.static_origin = container;
                b.static_x = ox + line.left + line.x;
                b.static_y = oy + line.y;
            },
            .block => {
                if (line.pieces.items.len > 0) try line.finish(false);
                const b = item.box;
                _ = try e.layoutBlockBox(b, content_w, own_h, null, .{});
                b.origin = container;
                b.x = ox + b.margin[Style.left];
                b.y = oy + line.y + b.margin[Style.top];
                line.y += b.margin[Style.top] + b.h + b.margin[Style.bottom];
                line.band();
            },
        }
    }
    if (forced) {
        try line.finish(true);
    } else if (line.pieces.items.len > 0 or line.open_at_start.items.len > 0) {
        try line.finish(false);
    }

    return .{
        .height = line.y,
        .lines = line.lines,
        .first_baseline = line.first_baseline,
        .last_baseline = line.last_baseline,
    };
}

/// min-content and max-content widths of an inline formatting context.
pub fn intrinsic(e: *Engine, container: *Box) ![2]f64 {
    var items: std.ArrayList(Item) = .empty;
    try collect(e, container, &items);

    var min: f64 = 0;
    var max: f64 = 0;
    var line: f64 = 0;
    var line_trailing: f64 = 0;
    var word: f64 = 0;
    for (items.items) |item| {
        switch (item.kind) {
            .text => {
                const s = item.str;
                const sh = item.shaped.?;
                const wrap = item.box.style.white_space.wrap;
                const collapse = item.box.style.white_space.collapse;
                // This item's part of the current line starts at seg, after
                // line_base of what came before it.
                var seg: usize = 0;
                var line_base = line;
                var i: usize = 0;
                while (i < s.len) {
                    if (collapse and line == 0) {
                        while (i < s.len and s[i] == ' ') i += 1;
                        if (i >= s.len) break;
                        seg = i;
                        line_base = 0;
                    }
                    if (s[i] == '\n') {
                        min = @max(min, word);
                        max = @max(max, line - line_trailing);
                        line = 0;
                        line_trailing = 0;
                        word = 0;
                        i += 1;
                        seg = i;
                        line_base = 0;
                        continue;
                    }
                    const we = wordEnd(s, i);
                    var j = we;
                    while (j < s.len and s[j] == ' ') j += 1;
                    const ww = fonts.snap(sh.width(i, we));
                    const full = fonts.snap(sh.width(seg, j));
                    const sw = full - fonts.snap(sh.width(seg, we));
                    line = line_base + full;
                    line_trailing = if (collapse) sw else 0;
                    if (wrap) {
                        word += ww;
                        min = @max(min, word);
                        word = if (j > we) 0 else word;
                        if (j > we and !collapse) min = @max(min, fonts.snap(sh.width(i, j)));
                    } else {
                        word = line;
                        min = @max(min, word - if (collapse) sw else 0);
                    }
                    i = j;
                }
            },
            .open => {
                Engine.edges(item.box, 0);
                const w = Line.inlineStart(item.box);
                line += w;
                word += w;
            },
            .close => {
                const w = Line.inlineEnd(item.box);
                line += w;
                word += w;
                min = @max(min, word);
            },
            .atomic => {
                const r = try e.outerIntrinsic(item.box, null);
                line += r[1];
                line_trailing = 0;
                min = @max(min, r[0]);
                word = 0;
            },
            .br => {
                max = @max(max, line - line_trailing);
                min = @max(min, word);
                line = 0;
                line_trailing = 0;
                word = 0;
            },
            .float => {
                const r = try e.outerIntrinsic(item.box, null);
                min = @max(min, r[0]);
                line += r[1];
            },
            .block => {
                max = @max(max, line - line_trailing);
                const r = try e.outerIntrinsic(item.box, null);
                min = @max(min, r[0]);
                max = @max(max, r[1]);
                line = 0;
                line_trailing = 0;
                word = 0;
            },
            .abs => {},
        }
    }
    max = @max(max, line - line_trailing);
    min = @max(min, word);
    return .{ min, @max(min, max) };
}
