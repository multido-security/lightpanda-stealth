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

//! Builds the box tree of a document and lays it out the way Chrome does:
//! block flow with margin collapsing, inline formatting with shaped text,
//! floats, flex, grid, tables and positioned boxes. Each box's x/y are
//! relative to its `origin` box; Layout places them in the document.

const std = @import("std");

const Box = @import("Box.zig");
const Style = @import("Style.zig");
const fonts = @import("fonts.zig");
const flex = @import("flex.zig");
const table = @import("table.zig");
const grid = @import("grid.zig");
const controls = @import("controls.zig");

const Frame = @import("../Frame.zig");
const StyleManager = @import("../StyleManager.zig");
const Node = @import("../webapi/Node.zig");
const Element = @import("../webapi/Element.zig");
const TreeWalker = @import("../webapi/TreeWalker.zig");

const Allocator = std.mem.Allocator;

const Engine = @This();

arena: Allocator,
scratch: Allocator,
sm: *StyleManager,
frame: *Frame,
font_cache: *fonts.Cache,
/// The initial containing block: the viewport, less a scrollbar.
icb_w: f64,
icb_h: f64,
boxes: std.AutoHashMapUnmanaged(*Element, *Box) = .empty,
texts: std.AutoHashMapUnmanaged(*Node, *Box) = .empty,
/// Absolutely positioned and fixed boxes, in tree order, placed once their
/// containing blocks are.
positioned: std.ArrayList(*Box) = .empty,
depth: u32 = 0,
/// The box that stands for the initial containing block.
canvas: *Box = undefined,

const max_depth = 400;

pub const Strut = struct {
    pos: f64 = 0,
    neg: f64 = 0,

    pub fn add(self: *Strut, m: f64) void {
        if (m > 0) self.pos = @max(self.pos, m) else self.neg = @min(self.neg, m);
    }
    pub fn merge(self: *Strut, o: Strut) void {
        self.pos = @max(self.pos, o.pos);
        self.neg = @min(self.neg, o.neg);
    }
    pub fn resolve(self: Strut) f64 {
        return self.pos + self.neg;
    }
};

/// What a block-level box hands its parent for margin collapsing.
pub const BlockResult = struct {
    /// Its top margin and those it collapses with.
    top: Strut = .{},
    bottom: Strut = .{},
    /// It has no content: its top and bottom margins adjoin.
    empty: bool = false,
};

/// Floats of a block formatting context, in its content box's coordinates.
pub const Floats = struct {
    items: std.ArrayList(Item) = .empty,

    pub const Item = struct { left: bool, x: f64, y: f64, w: f64, h: f64 };

    /// The free band at y of height h: from left to right.
    pub fn band(self: *const Floats, y: f64, h: f64, left0: f64, right0: f64) [2]f64 {
        var l = left0;
        var r = right0;
        for (self.items.items) |f| {
            if (f.y + f.h <= y or f.y >= y + @max(h, 0.01)) continue;
            if (f.left) l = @max(l, f.x + f.w) else r = @min(r, f.x);
        }
        return .{ l, r };
    }

    pub fn bottom(self: *const Floats, which: Style.Clear) f64 {
        var b: f64 = -std.math.inf(f64);
        for (self.items.items) |f| {
            const match = switch (which) {
                .none => false,
                .left => f.left,
                .right => !f.left,
                .both => true,
            };
            if (match) b = @max(b, f.y + f.h);
        }
        return b;
    }

    pub fn lowest(self: *const Floats) f64 {
        return self.bottom(.both);
    }
};

/// Where a box being laid out sits in its block formatting context.
pub const Bfc = struct {
    floats: *Floats,
    /// The content box's offset from the BFC root's content box.
    x: f64,
    y: f64,
};

// ---------------------------------------------------------------- building

pub fn build(self: *Engine, root: *Element) !?*Box {
    const canvas_style = try self.arena.create(Style);
    canvas_style.* = .{ .display = .block };
    self.canvas = try self.newBox(.block, canvas_style, null);
    try self.buildElement(self.canvas, root, true);
    return self.canvas.first;
}

fn newBox(self: *Engine, kind: Box.Kind, style: *const Style, el: ?*Element) !*Box {
    const box = try self.arena.create(Box);
    box.* = .{ .kind = kind, .style = style, .el = el };
    return box;
}

fn styleOf(self: *Engine, el: *Element, parent: *const Box) !*Style {
    const item = switch (parent.style.display) {
        .flex, .inline_flex, .grid, .inline_grid => true,
        else => false,
    };
    const s = try self.arena.create(Style);
    s.* = try Style.compute(self.arena, self.sm, el, item);
    return s;
}

fn buildChildren(self: *Engine, parent: *Box, node: *Node, text_style: *const Style) anyerror!void {
    var it: TreeWalker.FlatChildren = .init(node, .{ .frame = self.frame });
    while (it.next()) |child| {
        if (child.is(Element)) |el| {
            try self.buildElement(parent, el, false);
        } else if (child.is(Node.CData.Text)) |t| {
            const data = t.ownData();
            if (data.len == 0) continue;
            const box = try self.newBox(.text, text_style, null);
            box.node = child;
            box.text = data;
            box.inline_level = true;
            parent.appendChild(box);
            try self.texts.put(self.arena, child, box);
        }
    }
}

fn buildElement(self: *Engine, parent: *Box, el: *Element, is_root: bool) anyerror!void {
    if (self.depth >= max_depth) return;
    self.depth += 1;
    defer self.depth -= 1;

    const tag = el.getTag();
    switch (tag) {
        .script, .style, .template, .head, .title, .meta, .link, .base => return,
        else => {},
    }
    if (tag == .input and controls.inputType(el) == .hidden) return;
    if (tag == .dialog and el.getAttributeSafe(comptime .wrap("open")) == null) return;

    const style = try self.styleOf(el, parent);
    if (style.display == .none) return;

    const replaced = controls.isReplaced(el, tag);
    // The root can't give its box away: contents computes to block there.
    if (is_root and style.display == .contents) style.display = .block;
    // Transforms don't apply to a non-replaced inline box.
    if (style.display == .@"inline" and !replaced) {
        style.translate_x = 0;
        style.translate_y = 0;
        style.translate_fx = 0;
        style.translate_fy = 0;
        style.contains_absolute = false;
    }
    if (style.display == .contents) {
        // A replaced element can't drop its box: it has none to give.
        if (replaced) return;
        return self.buildChildren(parent, el.asNode(), style);
    }

    const in_flex = parent.kind == .flex or parent.kind == .grid;
    if (in_flex) style.float = .none;
    const out_of_flow = style.position == .absolute or style.position == .fixed;
    if (out_of_flow) style.float = .none;
    if (is_root or in_flex or out_of_flow or style.float != .none) {
        style.display = style.display.blockified();
    }

    var kind: Box.Kind = if (replaced) .replaced else switch (style.display) {
        .block, .flow_root, .list_item, .inline_block => .block,
        .flex, .inline_flex => .flex,
        .grid, .inline_grid => .grid,
        .table, .inline_table => .table,
        .table_row_group, .table_header_group, .table_footer_group => .row_group,
        .table_row => .row,
        .table_cell => .cell,
        .table_caption => .caption,
        .table_column, .table_column_group => return,
        .@"inline", .ruby, .ruby_text => .inline_box,
        .none, .contents => unreachable,
    };
    if (tag == .br) kind = .br;
    if (controls.isButtonLike(el, tag) and kind == .inline_box) kind = .block;
    // Table parts outside a table get an anonymous one: a shrink-to-fit box.
    var shrink = false;
    switch (kind) {
        .row_group, .row, .caption => if (parent.kind != .table and parent.kind != .row_group) {
            kind = .block;
            shrink = kind == .row;
        },
        .cell => if (parent.kind != .row) {
            kind = .block;
            shrink = true;
        },
        else => {},
    }

    const box = try self.newBox(kind, style, el);
    box.inline_level = style.display.isInlineLevel() and !out_of_flow and style.float == .none;
    box.shrink_to_fit = shrink;
    box.out_of_flow = out_of_flow or style.float != .none;
    parent.appendChild(box);
    try self.boxes.put(self.arena, el, box);
    if (out_of_flow) try self.positioned.append(self.arena, box);

    switch (kind) {
        .replaced, .br => {},
        else => {
            if (controls.buttonLabel(el, tag)) |label| {
                const t = try self.newBox(.text, style, null);
                t.text = label;
                t.inline_level = true;
                box.appendChild(t);
            } else if (tag == .details and el.getAttributeSafe(comptime .wrap("open")) == null) {
                // A closed details shows its summary only.
                var it: TreeWalker.FlatChildren = .init(el.asNode(), .{ .frame = self.frame });
                while (it.next()) |child| {
                    const c = child.is(Element) orelse continue;
                    if (c.getTag() == .summary) {
                        try self.buildElement(box, c, false);
                        break;
                    }
                }
            } else {
                try self.buildChildren(box, el.asNode(), style);
            }
            try self.normalize(box);
        },
    }
}

/// Anonymous boxes: a block container holds block-level boxes only or
/// inline-level ones only, a flex or grid container wraps its text in
/// anonymous items, tables drop their whitespace.
fn normalize(self: *Engine, box: *Box) !void {
    switch (box.kind) {
        .flex, .grid => {
            var child = box.first;
            box.first = null;
            box.last = null;
            var run: ?*Box = null;
            while (child) |c| {
                const next = c.next;
                if (c.kind == .text and !c.out_of_flow) {
                    if (run == null) {
                        if (isCollapsibleSpace(c)) {
                            child = next;
                            continue;
                        }
                        run = try self.anonymousBlock(box);
                        box.appendChild(run.?);
                    }
                    run.?.appendChild(c);
                } else {
                    run = null;
                    c.inline_level = false;
                    box.appendChild(c);
                }
                child = next;
            }
        },
        .table, .row_group, .row => {
            // What isn't a part of its own goes in an anonymous cell (and
            // row), one per run; whitespace between parts renders nothing.
            var child = box.first;
            box.first = null;
            box.last = null;
            var run: ?*Box = null;
            while (child) |c| {
                const next = c.next;
                const proper = c.out_of_flow or switch (box.kind) {
                    .table => c.kind == .row_group or c.kind == .row or c.kind == .caption,
                    .row_group => c.kind == .row,
                    else => c.kind == .cell,
                };
                if (proper) {
                    run = null;
                    box.appendChild(c);
                } else if (run == null and c.kind == .text and isCollapsibleSpace(c)) {
                    // dropped
                } else {
                    if (run == null) {
                        const cell = try self.anonymousBox(box, .cell);
                        if (box.kind == .row) {
                            box.appendChild(cell);
                        } else {
                            const row = try self.anonymousBox(box, .row);
                            row.appendChild(cell);
                            box.appendChild(row);
                        }
                        run = cell;
                    }
                    run.?.appendChild(c);
                }
                child = next;
            }
            // Each anonymous cell is a block container like any.
            var r = box.first;
            while (r) |b| : (r = b.next) {
                if (!b.anonymous) continue;
                if (b.kind == .cell) try self.normalize(b) else if (b.first) |cell| try self.normalize(cell);
            }
        },
        .block, .cell, .caption => {
            var has_block = false;
            var has_inline = false;
            var c = box.first;
            while (c) |b| : (c = b.next) {
                if (b.out_of_flow) continue;
                if (b.isInlineContent()) {
                    if (!(b.kind == .text and isCollapsibleSpace(b))) has_inline = true;
                } else {
                    has_block = true;
                }
            }
            if (!has_block) return;
            var child = box.first;
            box.first = null;
            box.last = null;
            var run: ?*Box = null;
            while (child) |b| {
                const next = b.next;
                if (b.isInlineContent() or (b.out_of_flow and run != null)) {
                    if (run == null) {
                        if (!has_inline or (b.kind == .text and isCollapsibleSpace(b))) {
                            // Whitespace between blocks renders nothing.
                            if (b.kind == .text) {
                                child = next;
                                continue;
                            }
                        }
                        run = try self.anonymousBlock(box);
                        box.appendChild(run.?);
                    }
                    run.?.appendChild(b);
                } else {
                    run = null;
                    box.appendChild(b);
                }
                child = next;
            }
        },
        else => {},
    }
}

/// How far right a box's in-flow content reaches, from its border box's left.
fn contentRight(b: *const Box) f64 {
    var r: f64 = 0;
    var c = b.first;
    while (c) |child| : (c = child.next) {
        if (child.out_of_flow and child.style.float == .none) continue;
        switch (child.kind) {
            .text, .inline_box => for (child.fragments.items) |f| {
                r = @max(r, f.rect.x + f.rect.w);
            },
            else => {
                r = @max(r, child.x + child.w + child.margin[Style.right]);
                if (child.style.overflow_x == .visible) r = @max(r, child.x + contentRight(child));
            },
        }
    }
    return r;
}

fn anonymousBlock(self: *Engine, parent: *Box) !*Box {
    return self.anonymousBox(parent, .block);
}

fn anonymousBox(self: *Engine, parent: *Box, kind: Box.Kind) !*Box {
    const style = try self.arena.create(Style);
    style.* = Style.anonymous(parent.style);
    const b = try self.newBox(kind, style, null);
    b.anonymous = true;
    return b;
}

fn isCollapsibleSpace(b: *const Box) bool {
    if (!b.style.white_space.collapse) return false;
    for (b.text) |c| {
        switch (c) {
            ' ', '\t', '\n', '\r', 0x0c => {},
            else => return false,
        }
    }
    return true;
}

// ---------------------------------------------------------------- sizing

pub fn edges(box: *Box, cb_w: f64) void {
    const s = box.style;
    for (0..4) |i| {
        box.padding[i] = Box.lu(@max(0, s.padding[i].resolveOr0(cb_w)));
        box.border[i] = s.border[i];
        box.margin[i] = Box.lu(s.margin[i].resolveOr0(cb_w));
    }
}

/// A width or height property as a content-box size.
fn specified(box: *const Box, len: Style.Length, base: ?f64, comptime horizontal: bool) ?f64 {
    const v = Box.lu(len.resolve(base) orelse return null);
    if (box.style.border_box) {
        const e = if (horizontal) box.horizontalEdges() else box.verticalEdges();
        return @max(0, v - e);
    }
    return @max(0, v);
}

pub fn clampWidth(box: *const Box, w: f64, cb_w: ?f64) f64 {
    var v = w;
    if (specified(box, box.style.max_width, cb_w, true)) |mx| v = @min(v, mx);
    if (specified(box, box.style.min_width, cb_w, true)) |mn| v = @max(v, mn);
    return @max(0, v);
}

pub fn clampHeight(box: *const Box, h: f64, cb_h: ?f64) f64 {
    var v = h;
    if (specified(box, box.style.max_height, cb_h, false)) |mx| v = @min(v, mx);
    if (specified(box, box.style.min_height, cb_h, false)) |mn| v = @max(v, mn);
    return @max(0, v);
}

pub fn specifiedWidth(box: *const Box, cb_w: ?f64) ?f64 {
    return specified(box, box.style.width, cb_w, true);
}

pub fn specifiedHeight(box: *const Box, cb_h: ?f64) ?f64 {
    return specified(box, box.style.height, cb_h, false);
}

fn scrollbarY(box: *const Box) f64 {
    return if (box.scrollbar_y) Box.scrollbar_size else 0;
}

/// The min-content and max-content widths of a box's content box.
pub fn intrinsic(self: *Engine, box: *Box) anyerror![2]f64 {
    if (box.min_content) |mn| return .{ mn, box.max_content.? };
    var r: [2]f64 = undefined;
    if (box.style.width == .px) {
        const w = specifiedWidth(box, null).?;
        r = .{ w, w };
    } else {
        r = try self.contentSizes(box);
    }
    r[0] = clampWidth(box, r[0], null);
    r[1] = clampWidth(box, @max(r[1], r[0]), null);
    box.min_content = r[0];
    box.max_content = r[1];
    return r;
}

/// The min-content and max-content widths of what's in a box, whatever its
/// own width and limits.
pub fn contentSizes(self: *Engine, box: *Box) anyerror![2]f64 {
    if (self.depth >= max_depth) return .{ 0, 0 };
    self.depth += 1;
    defer self.depth -= 1;

    var r: [2]f64 = .{ 0, 0 };
    switch (box.kind) {
        .replaced => {
            const w = (try controls.replacedSize(self, box, null, null))[0];
            r = .{ w, w };
        },
        .flex => r = try flex.intrinsic(self, box),
        .grid => r = try grid.intrinsic(self, box),
        .table => r = try table.intrinsic(self, box),
        .text, .inline_box, .br => {},
        else => {
            if (hasInlineChildren(box)) {
                r = try self.inlineIntrinsic(box);
            } else {
                var c = box.first;
                while (c) |child| : (c = child.next) {
                    if (child.out_of_flow and child.style.float == .none) continue;
                    const cr = try self.outerIntrinsic(child, null);
                    r[0] = @max(r[0], cr[0]);
                    r[1] = @max(r[1], cr[1]);
                }
            }
            // A scroll container's scrollbar takes room of its own.
            if (box.style.overflow_y == .scroll) {
                r[0] += Box.scrollbar_size;
                r[1] += Box.scrollbar_size;
            }
        },
    }
    return .{ r[0], @max(r[0], r[1]) };
}

/// A child's contribution to its parent's intrinsic widths: its margin box.
pub fn outerIntrinsic(self: *Engine, child: *Box, cb_w: ?f64) ![2]f64 {
    edges(child, cb_w orelse 0);
    const r = try self.intrinsic(child);
    var extra = child.horizontalEdges();
    const s = child.style;
    if (s.margin[Style.left] != .auto) extra += child.margin[Style.left];
    if (s.margin[Style.right] != .auto) extra += child.margin[Style.right];
    if (specifiedWidth(child, cb_w)) |w| {
        const ww = clampWidth(child, w, cb_w);
        return .{ ww + extra, ww + extra };
    }
    return .{ r[0] + extra, r[1] + extra };
}

pub fn hasInlineChildren(box: *const Box) bool {
    var c = box.first;
    while (c) |child| : (c = child.next) {
        if (child.out_of_flow) continue;
        return child.isInlineContent();
    }
    return false;
}

/// Shrink-to-fit: the available width, between min- and max-content.
pub fn shrinkToFit(self: *Engine, box: *Box, avail: f64) !f64 {
    const r = try self.intrinsic(box);
    return @min(@max(r[0], avail), r[1]);
}

// ---------------------------------------------------------------- block flow

/// Lays out a block-level box in normal flow (or as a float, an
/// inline-block, a flex or grid item with its width given): sets its size
/// and margins, and lays its content out.
pub fn layoutBlockBox(self: *Engine, box: *Box, cb_w: f64, cb_h: ?f64, bfc: ?Bfc, opts: BoxOpts) anyerror!BlockResult {
    if (self.depth >= max_depth) return .{};
    self.depth += 1;
    defer self.depth -= 1;

    edges(box, cb_w);
    const s = box.style;
    const bp = box.horizontalEdges();

    if (box.kind == .replaced) {
        const size = try controls.replacedSize(self, box, cb_w, cb_h);
        box.w = size[0] + bp;
        box.h = size[1] + box.verticalEdges();
        if (opts.width) |w| box.w = w;
        if (opts.height) |h| box.h = h;
        if (!opts.shrink and opts.width == null) self.autoMargins(box, cb_w);
        box.scrollbar_y = controls.isListBox(box);
        controls.baseline(self, box);
        return .{ .top = strutOf(box.margin[Style.top]), .bottom = strutOf(box.margin[Style.bottom]) };
    }

    // The content width.
    var content_w: f64 = undefined;
    if (opts.width) |w| {
        content_w = @max(0, w - bp);
    } else if (specifiedWidth(box, cb_w)) |w| {
        content_w = clampWidth(box, w, cb_w);
    } else if (box.style.width == .min_content or box.style.width == .max_content or box.style.width == .fit_content) {
        // A width keyword sizes it to its content as a float would be.
        const avail = cb_w - box.margin[Style.left] - box.margin[Style.right] - bp;
        const r = try self.intrinsic(box);
        const w = switch (box.style.width) {
            .min_content => r[0],
            .max_content => r[1],
            else => try self.shrinkToFit(box, @max(0, avail)),
        };
        content_w = clampWidth(box, w, cb_w);
    } else if (opts.shrink or box.shrink_to_fit or box.kind == .table) {
        const avail = cb_w - box.margin[Style.left] - box.margin[Style.right] - bp;
        content_w = clampWidth(box, if (box.kind == .table) try table.autoWidth(self, box, avail) else try self.shrinkToFit(box, @max(0, avail)), cb_w);
    } else {
        var avail = cb_w - box.margin[Style.left] - box.margin[Style.right] - bp;
        // A box that makes a formatting context of its own sits beside the
        // floats instead of under them.
        if (bfc) |ctx| if (makesBfc(box) and ctx.floats.items.items.len > 0) {
            const b = ctx.floats.band(ctx.y + opts.est_y, 1, ctx.x, ctx.x + cb_w);
            avail -= (b[0] - ctx.x) + (ctx.x + cb_w - b[1]);
            box.float_shift = b[0] - ctx.x;
        };
        content_w = clampWidth(box, @max(0, avail), cb_w);
    }
    box.w = content_w + bp;
    if (opts.width == null and !opts.shrink) self.autoMargins(box, cb_w);

    // Its own definite height, the base of its children's percentages.
    const own_h: ?f64 = if (opts.height) |h| @max(0, h - box.verticalEdges()) else if (specifiedHeight(box, cb_h)) |h| clampHeight(box, h, cb_h) else null;

    if (!opts.relayout) {
        box.scrollbar_y = s.overflow_y == .scroll;
        box.scrollbar_x = s.overflow_x == .scroll;
    }
    // What's left for the content beside a vertical scrollbar.
    const inner_w = @max(0, content_w - scrollbarY(box));
    box.legend_extra = 0;
    if (renderedLegend(box)) |lg| try self.layoutLegend(box, lg, inner_w);

    var result: BlockResult = .{};
    var content_h: f64 = 0;
    switch (box.kind) {
        .flex => content_h = try flex.layout(self, box, inner_w, own_h, opts.stretch_h),
        .grid => content_h = try grid.layout(self, box, inner_w, own_h),
        .table => content_h = try table.layout(self, box, inner_w, own_h),
        else => {
            const r = try self.layoutContainer(box, inner_w, own_h, bfc, opts.est_y);
            content_h = r.height;
            result = r.result;
        },
    }

    // A horizontal one under content that's too wide.
    if (!opts.relayout and s.overflow_x == .auto and contentRight(box) > box.border[Style.left] + box.padding[Style.left] + inner_w + 0.5) {
        box.scrollbar_x = true;
    }
    const bar_x: f64 = if (box.scrollbar_x) Box.scrollbar_size else 0;

    // Scrollbars of an overflow:auto box that overflows take room from it:
    // lay it out again narrower.
    if (!opts.relayout and s.overflow_y == .auto and box.kind != .flex and box.kind != .grid and box.kind != .table) {
        if (own_h) |h| if (content_h > h - bar_x + 0.5 and content_w >= Box.scrollbar_size) {
            box.scrollbar_y = true;
            var again = opts;
            again.relayout = true;
            again.width = box.w;
            self.clearChildren(box);
            return self.layoutBlockBox(box, cb_w, cb_h, bfc, again);
        };
    }
    var h = own_h orelse clampHeight(box, content_h, cb_h);
    if (opts.stretch_h) |sh| if (own_h == null and s.height == .auto) {
        h = @max(h, sh - box.verticalEdges());
    };
    box.h = h + box.verticalEdges() + box.legend_extra + if (own_h == null) bar_x else 0;

    // Margins collapse through a box with no border, padding or height
    // between them.
    const own_top = strutOf(box.margin[Style.top]);
    const own_bottom = strutOf(box.margin[Style.bottom]);
    if (makesBfc(box) or box.kind != .block) {
        return .{ .top = own_top, .bottom = own_bottom };
    }
    var top = own_top;
    if (box.border[Style.top] == 0 and box.padding[Style.top] == 0) top.merge(result.top);
    var bottom = own_bottom;
    const bottom_open = box.border[Style.bottom] == 0 and box.padding[Style.bottom] == 0 and own_h == null and s.height == .auto;
    if (bottom_open and !result.empty) bottom.merge(result.bottom);
    const empty = result.empty and box.h == 0 and box.verticalEdges() == 0;
    if (empty) {
        // Everything adjoins: the top takes it all.
        top.merge(result.bottom);
        top.merge(own_bottom);
    }
    return .{ .top = top, .bottom = bottom, .empty = empty };
}

pub const BoxOpts = struct {
    /// The border-box width, decided by a flex, grid or table algorithm.
    width: ?f64 = null,
    /// The border-box height, the same way.
    height: ?f64 = null,
    /// A border-box height to stretch an auto height to.
    stretch_h: ?f64 = null,
    /// Size to content: floats, inline-blocks, positioned boxes.
    shrink: bool = false,
    /// Where it will sit in its parent's content box, for floats.
    est_y: f64 = 0,
    relayout: bool = false,
};

fn strutOf(m: f64) Strut {
    var s: Strut = .{};
    s.add(m);
    return s;
}

fn clearChildren(self: *Engine, box: *Box) void {
    _ = self;
    var c = box.first;
    while (c) |child| : (c = child.next) {
        child.fragments = .empty;
        child.min_content = null;
        child.max_content = null;
    }
}

/// A fieldset's first child legend, drawn over its top border.
fn renderedLegend(box: *Box) ?*Box {
    const el = box.el orelse return null;
    if (el.getTag() != .fieldset or box.kind != .block) return null;
    var c = box.first;
    while (c) |child| : (c = child.next) {
        if (child.out_of_flow) continue;
        const cel = child.el orelse continue;
        if (cel.getTag() == .legend) return child;
    }
    return null;
}

/// The legend: shrink-to-fit at the content box's start, centered on the
/// top border, which the fieldset's content then starts below.
fn layoutLegend(self: *Engine, box: *Box, lg: *Box, avail: f64) !void {
    lg.legend = true;
    lg.origin = box;
    _ = try self.layoutBlockBox(lg, avail, null, null, .{ .shrink = specifiedWidth(lg, avail) == null });
    const outer_h = lg.margin[Style.top] + lg.h + lg.margin[Style.bottom];
    const bt = box.border[Style.top];
    var x = box.border[Style.left] + box.padding[Style.left] + lg.margin[Style.left];
    const free = avail - lg.w - lg.margin[Style.left] - lg.margin[Style.right];
    const ls = lg.style;
    if (ls.margin[Style.left] == .auto and ls.margin[Style.right] == .auto) {
        x += @max(0, free / 2);
    } else if (ls.margin[Style.left] == .auto) {
        x += @max(0, free);
    }
    lg.x = x;
    lg.y = (if (outer_h >= bt) 0 else (bt - outer_h) / 2) + lg.margin[Style.top];
    box.legend_extra = @max(0, outer_h - bt);
}

pub fn makesBfc(box: *const Box) bool {
    const s = box.style;
    if (box.kind != .block) return true;
    if (box.inline_level or box.out_of_flow or box.shrink_to_fit) return true;
    if (s.display == .flow_root or s.display == .inline_block) return true;
    if (s.overflow_x != .visible and s.overflow_x != .clip) return true;
    if (box.parent) |p| if (p.kind == .flex or p.kind == .grid or p.kind == .cell) return true;
    // The root (the canvas's child) and fieldsets; a nested <html> is a
    // plain block.
    const parent = box.parent orelse return true;
    if (parent.parent == null) return true;
    if (box.el) |el| if (el.getTag() == .fieldset) return true;
    return false;
}

fn autoMargins(self: *Engine, box: *Box, cb_w: f64) void {
    _ = self;
    const s = box.style;
    const free = cb_w - box.w - box.margin[Style.left] - box.margin[Style.right];
    const la = s.margin[Style.left] == .auto;
    const ra = s.margin[Style.right] == .auto;
    if (la and ra) {
        box.margin[Style.left] = @max(0, free / 2);
        box.margin[Style.right] = @max(0, free / 2);
    } else if (la) {
        box.margin[Style.left] = @max(0, free);
    } else if (ra) {
        box.margin[Style.right] = box.margin[Style.right] + free;
    }
}

const ContainerResult = struct { height: f64, result: BlockResult };

/// The content of a block container: block children or lines.
fn layoutContainer(self: *Engine, box: *Box, content_w: f64, own_h: ?f64, outer: ?Bfc, est_y: f64) !ContainerResult {
    // A box that makes a block formatting context has floats of its own.
    var own_floats: Floats = .{};
    const bfc: Bfc = if (makesBfc(box) or outer == null)
        .{ .floats = &own_floats, .x = 0, .y = 0 }
    else
        .{
            .floats = outer.?.floats,
            .x = outer.?.x + box.margin[Style.left] + box.float_shift + box.border[Style.left] + box.padding[Style.left],
            .y = outer.?.y + est_y + box.border[Style.top] + box.legend_extra + box.padding[Style.top],
        };

    const ox = box.border[Style.left] + box.padding[Style.left];
    const oy = box.border[Style.top] + box.legend_extra + box.padding[Style.top];
    var height: f64 = 0;
    var result: BlockResult = .{};
    if (hasInlineChildren(box) or box.first == null) {
        const r = try self.layoutLines(box, content_w, own_h, bfc, ox, oy);
        height = r.height;
        result.empty = r.lines == 0 and height == 0;
        if (r.first_baseline) |b| box.first_baseline = b;
        if (r.last_baseline) |b| box.last_baseline = b;
    } else {
        const r = try self.layoutBlocks(box, content_w, own_h, bfc, ox, oy);
        height = r.height;
        result = r.result;
    }
    if (makesBfc(box) or outer == null) {
        // A formatting context holds its floats.
        const fb = own_floats.lowest();
        if (fb > height) height = fb;
    }
    return .{ .height = height, .result = result };
}

const BlocksResult = struct { height: f64, result: BlockResult };

fn layoutBlocks(self: *Engine, box: *Box, content_w: f64, own_h: ?f64, bfc: Bfc, ox: f64, oy: f64) !BlocksResult {
    const collapse_top = !makesBfc(box) and box.border[Style.top] == 0 and box.padding[Style.top] == 0;
    var at_top = collapse_top;
    var top: Strut = .{};
    var strut: Strut = .{};
    var cursor: f64 = 0;
    var any = false;

    var c = box.first;
    while (c) |child| : (c = child.next) {
        if (child.legend) continue;
        child.origin = box;
        if (child.out_of_flow) {
            if (child.style.float != .none) {
                const y = cursor + strut.resolve();
                try self.placeFloat(child, content_w, own_h, bfc, ox, oy, y, 0, content_w);
            } else {
                child.static_origin = box;
                child.static_x = ox;
                child.static_y = oy + cursor + strut.resolve();
            }
            continue;
        }
        const pending = if (at_top) top else strut;
        var est = pending;
        est.add(child.style.margin[Style.top].resolveOr0(content_w));
        const r = try self.layoutBlockBox(child, content_w, own_h, bfc, .{ .est_y = cursor + est.resolve() });
        var y: f64 = undefined;
        if (at_top) {
            top.merge(r.top);
        } else {
            strut.merge(r.top);
        }
        // Clearance puts the box under the floats it clears.
        var cleared = false;
        if (child.style.clear != .none) {
            const fb = bfc.floats.bottom(child.style.clear) - bfc.y;
            const natural = cursor + (if (at_top) 0 else strut.resolve());
            if (fb > natural) {
                cursor = fb;
                strut = .{};
                at_top = false;
                cleared = true;
            }
        }
        if (r.empty and !cleared) {
            child.x = ox + child.margin[Style.left];
            child.y = oy + cursor + (if (at_top) 0 else strut.resolve()) - child.margin[Style.top];
            if (at_top) top.merge(r.bottom) else strut.merge(r.bottom);
            continue;
        }
        if (at_top and !cleared) {
            y = cursor;
            at_top = false;
        } else {
            y = cursor + if (cleared) 0 else strut.resolve();
        }
        child.x = ox + child.float_shift + child.margin[Style.left];
        // The border box goes where its collapsed margin ends.
        child.y = oy + y;
        cursor = y + child.h;
        strut = r.bottom;
        any = true;
    }

    var result: BlockResult = .{ .top = top, .bottom = strut, .empty = !any };
    var height = cursor;
    const closes = makesBfc(box) or box.border[Style.bottom] != 0 or box.padding[Style.bottom] != 0 or own_h != null or box.style.height != .auto;
    if (any and closes) {
        height += strut.resolve();
        result.bottom = .{};
    }
    if (!any) {
        result.bottom = strut;
        height = 0;
    }
    if (!collapse_top) result.top = .{};
    return .{ .height = height, .result = result };
}

pub fn placeFloat(self: *Engine, f: *Box, content_w: f64, own_h: ?f64, bfc: Bfc, ox: f64, oy: f64, y_in: f64, line_left: f64, line_right: f64) !void {
    _ = line_left;
    _ = line_right;
    _ = try self.layoutBlockBox(f, content_w, own_h, null, .{ .shrink = true });
    const mw = f.w + f.margin[Style.left] + f.margin[Style.right];
    const mh = f.h + f.margin[Style.top] + f.margin[Style.bottom];
    var y = bfc.y + y_in;
    if (f.style.clear != .none) y = @max(y, bfc.floats.bottom(f.style.clear));
    // Not above an earlier float.
    for (bfc.floats.items.items) |o| y = @max(y, o.y);
    var tries: u32 = 0;
    while (tries < 200) : (tries += 1) {
        const b = bfc.floats.band(y, mh, bfc.x, bfc.x + content_w);
        if (b[1] - b[0] >= mw or (b[0] == bfc.x and b[1] == bfc.x + content_w)) {
            const left = f.style.float == .left;
            const fx = if (left) b[0] else b[1] - mw;
            try bfc.floats.items.append(self.arena, .{ .left = left, .x = fx, .y = y, .w = mw, .h = mh });
            f.x = ox + (fx - bfc.x) + f.margin[Style.left];
            f.y = oy + (y - bfc.y) + f.margin[Style.top];
            return;
        }
        // Down to the next float's bottom.
        var next: f64 = std.math.inf(f64);
        for (bfc.floats.items.items) |o| {
            const ob = o.y + o.h;
            if (ob > y) next = @min(next, ob);
        }
        if (next == std.math.inf(f64)) break;
        y = next;
    }
    f.x = ox + f.margin[Style.left];
    f.y = oy + (y - bfc.y) + f.margin[Style.top];
}

// ---------------------------------------------------------------- inline

pub const LinesResult = struct {
    height: f64,
    lines: u32,
    first_baseline: ?f64 = null,
    last_baseline: ?f64 = null,
};

const inline_layout = @import("inline.zig");

fn layoutLines(self: *Engine, box: *Box, content_w: f64, own_h: ?f64, bfc: Bfc, ox: f64, oy: f64) !LinesResult {
    return inline_layout.layout(self, box, content_w, own_h, bfc, ox, oy);
}

fn inlineIntrinsic(self: *Engine, box: *Box) ![2]f64 {
    return inline_layout.intrinsic(self, box);
}
