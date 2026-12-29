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

//! A frame's layout: run when a geometry query finds it stale (the page's
//! style version or the viewport changed), then queried for boxes, client
//! rects, scroll sizes and hit tests.

const std = @import("std");
const lp = @import("lightpanda");

const Box = @import("Box.zig");
const Style = @import("Style.zig");
const Engine = @import("Engine.zig");
const fonts = @import("fonts.zig");

const Frame = @import("../Frame.zig");
const Node = @import("../webapi/Node.zig");
const Element = @import("../webapi/Element.zig");

const log = lp.log;
const Allocator = std.mem.Allocator;

pub const Rect = Box.Rect;

const Layout = @This();

allocator: Allocator,
arena: std.heap.ArenaAllocator,
font_cache: fonts.Cache,
valid: bool = false,
running: bool = false,
version: usize = 0,
vw: f64 = 0,
vh: f64 = 0,
boxes: std.AutoHashMapUnmanaged(*Element, *Box) = .empty,
texts: std.AutoHashMapUnmanaged(*Node, *Box) = .empty,
canvas: ?*Box = null,
root: ?*Box = null,
/// The layout viewport, less its scrollbars.
icb_w: f64 = 0,
icb_h: f64 = 0,
scrollbar_x: bool = false,
scrollbar_y: bool = false,
/// What the viewport scrolls over.
doc_w: f64 = 0,
doc_h: f64 = 0,
/// Boxes in paint order, bottom first.
paint: []*Box = &.{},

pub fn init(allocator: Allocator) Layout {
    return .{
        .allocator = allocator,
        .arena = .init(allocator),
        .font_cache = .init(allocator),
    };
}

pub fn deinit(self: *Layout) void {
    self.font_cache.deinit();
    self.arena.deinit();
}

/// The viewport a frame lays out in: the page's, or its iframe's content
/// box.
pub fn frameViewport(frame: *Frame) [2]f64 {
    if (frame.iframe) |iframe| {
        if (frame.parent) |parent| {
            if (parent._layout.update(parent)) |pl| {
                if (pl.boxes.get(iframe.asElement())) |b| {
                    return .{ b.contentWidth(), b.contentHeight() };
                }
                return .{ 0, 0 };
            }
            return .{ 300, 150 };
        }
    }
    const v = frame.page.getViewport();
    return .{ @floatFromInt(v.width), @floatFromInt(v.height) };
}

/// The frame's layout, brought up to date; null when it can't be laid out.
pub fn of(frame: *Frame) ?*Layout {
    return frame._layout.update(frame);
}

pub fn update(self: *Layout, frame: *Frame) ?*Layout {
    if (self.running) return if (self.valid) self else null;
    const vp = frameViewport(frame);
    const version = frame.page.style_version;
    if (self.valid and self.version == version and self.vw == vp[0] and self.vh == vp[1]) return self;

    self.running = true;
    defer self.running = false;
    self.run(frame, vp) catch |err| {
        log.err(.browser, "layout", .{ .err = err });
        self.valid = false;
        self.root = null;
        return null;
    };
    self.valid = true;
    self.version = version;
    self.vw = vp[0];
    self.vh = vp[1];
    return self;
}

fn run(self: *Layout, frame: *Frame, vp: [2]f64) !void {
    var w = vp[0];
    const h = vp[1];
    self.scrollbar_y = false;
    self.scrollbar_x = false;
    var attempt: u32 = 0;
    while (true) : (attempt += 1) {
        _ = self.arena.reset(.retain_capacity);
        self.boxes = .empty;
        self.texts = .empty;
        self.root = null;
        self.canvas = null;
        self.paint = &.{};

        const doc_el = frame.document.getDocumentElement() orelse {
            self.icb_w = w;
            self.icb_h = h;
            self.doc_w = w;
            self.doc_h = h;
            return;
        };
        var e: Engine = .{
            .arena = self.arena.allocator(),
            .scratch = self.allocator,
            .sm = &frame._style_manager,
            .frame = frame,
            .font_cache = &self.font_cache,
            .icb_w = w,
            .icb_h = h,
        };
        const root = try e.build(doc_el);
        const canvas = e.canvas;
        canvas.w = w;
        canvas.h = h;
        canvas.placed = true;
        self.canvas = canvas;
        if (root) |r| {
            _ = try e.layoutBlockBox(r, w, h, null, .{});
            r.origin = canvas;
            r.x = r.margin[Style.left];
            r.y = r.margin[Style.top];
        }
        self.root = root;
        self.boxes = e.boxes;
        self.texts = e.texts;
        try self.place(&e);
        const extent = overflowOf(canvas);
        self.doc_w = @max(w, extent[0]);
        self.doc_h = @max(h, extent[1]);

        // Classic scrollbars: a page taller than the viewport loses 15px of
        // width to one, and is laid out again at that width.
        const ov = self.viewportOverflow();
        const wants_y = switch (ov[1]) {
            .scroll => true,
            .hidden, .clip => false,
            else => self.doc_h > h + 0.5,
        };
        if (wants_y and !self.scrollbar_y and attempt == 0 and w > Box.scrollbar_size) {
            self.scrollbar_y = true;
            w -= Box.scrollbar_size;
            continue;
        }
        self.scrollbar_x = switch (ov[0]) {
            .scroll => true,
            .hidden, .clip => false,
            else => self.doc_w > w + 0.5,
        };
        self.icb_w = w;
        self.icb_h = if (self.scrollbar_x) @max(0, h - Box.scrollbar_size) else h;
        try self.buildPaint();
        return;
    }
}

/// The overflow that applies to the viewport: the root's, or body's when
/// the root's is visible.
fn viewportOverflow(self: *const Layout) [2]Style.Overflow {
    const root = self.root orelse return .{ .visible, .visible };
    const rs = root.style;
    if (rs.overflow_x != .visible or rs.overflow_y != .visible) return .{ rs.overflow_x, rs.overflow_y };
    var c = root.first;
    while (c) |child| : (c = child.next) {
        if (child.el) |el| if (el.getTag() == .body) return .{ child.style.overflow_x, child.style.overflow_y };
    }
    return .{ .visible, .visible };
}

/// Whether `b` clips and scrolls its content (the viewport scrolls the
/// root's and body's).
pub fn isScroller(b: *const Box) bool {
    const s = b.style;
    if (s.overflow_x == .visible and s.overflow_y == .visible) return false;
    if (s.overflow_x == .clip and s.overflow_y == .clip) return false;
    if (b.el) |el| switch (el.getTag()) {
        .html => return false,
        .body => {
            // Body's overflow goes to the viewport when the root's is visible.
            const p = b.parent orelse return true;
            return p.style.overflow_x != .visible or p.style.overflow_y != .visible;
        },
        else => {},
    };
    return true;
}

fn clips(b: *const Box) bool {
    if (b.kind == .replaced) return false;
    if (b.style.overflow_x == .visible and b.style.overflow_y == .visible) return false;
    return isScroller(b) or b.style.overflow_x == .clip or b.style.overflow_y == .clip;
}

// ---------------------------------------------------------------- placement

fn place(self: *Layout, e: *Engine) !void {
    const canvas = self.canvas.?;
    canvas.abs_x = 0;
    canvas.abs_y = 0;
    self.placeTree(canvas);
    for (e.positioned.items) |b| {
        try self.placePositioned(e, b);
        self.placeTree(b);
    }
}

fn placeTree(self: *Layout, parent: *Box) void {
    var c = parent.first;
    while (c) |b| : (c = b.next) {
        if (b.out_of_flow and b.style.float == .none) continue;
        self.placeOne(b, parent);
        self.placeTree(b);
    }
}

fn placeOne(self: *Layout, b: *Box, parent: *Box) void {
    _ = self;
    const o = b.origin orelse parent;
    b.rel_x = 0;
    b.rel_y = 0;
    if (b.style.position == .relative or b.style.position == .sticky) {
        const cw = o.contentWidth();
        const ch = o.contentHeight();
        if (b.style.inset[Style.left].resolve(cw)) |l| {
            b.rel_x = l;
        } else if (b.style.inset[Style.right].resolve(cw)) |r| {
            b.rel_x = -r;
        }
        if (b.style.inset[Style.top].resolve(ch)) |t| {
            b.rel_y = t;
        } else if (b.style.inset[Style.bottom].resolve(ch)) |bt| {
            b.rel_y = -bt;
        }
    }
    b.abs_x = o.abs_x + b.x + b.rel_x;
    b.abs_y = o.abs_y + o.content_dy + b.y + b.rel_y;
    b.t_x = o.t_x + b.style.translate_x + b.style.translate_fx * b.w;
    b.t_y = o.t_y + b.style.translate_y + b.style.translate_fy * b.h;
    b.fixed = o.fixed;
    b.placed = true;
    if (b.kind == .text or b.kind == .inline_box) {
        // Their place is their first fragment.
        if (b.fragments.items.len > 0) {
            const fo = b.frag_origin orelse o;
            const f = b.fragments.items[0].rect;
            b.abs_x = fo.abs_x + f.x + b.rel_x;
            b.abs_y = fo.abs_y + fo.content_dy + f.y + b.rel_y;
        }
    }
}

fn containingBlock(self: *Layout, b: *Box) *Box {
    if (b.style.position == .fixed) return self.canvas.?;
    var p = b.parent;
    while (p) |a| : (p = a.parent) {
        if (a == self.canvas.?) break;
        if (a.style.position != .static and a.kind != .inline_box and a.kind != .text) return a;
        // A transform makes a containing block too.
        if (a.style.contains_absolute) return a;
    }
    return self.canvas.?;
}

fn placePositioned(self: *Layout, e: *Engine, b: *Box) !void {
    const cb = self.containingBlock(b);
    const is_canvas = cb == self.canvas.?;
    const cb_x = cb.abs_x + if (is_canvas) 0 else cb.border[Style.left];
    const cb_y = cb.abs_y + if (is_canvas) 0 else cb.border[Style.top];
    const cbw = if (is_canvas) self.canvasWidth() else @max(0, cb.w - cb.border[Style.left] - cb.border[Style.right]);
    const cbh = if (is_canvas) cb.h else @max(0, cb.h - cb.border[Style.top] - cb.border[Style.bottom]);

    // Where it would have been in the flow.
    var sx = cb_x;
    var sy = cb_y;
    if (b.static_origin) |so| if (so.placed) {
        sx = so.abs_x + so.content_dy * 0 + b.static_x;
        sy = so.abs_y + so.content_dy + b.static_y;
    };

    Engine.edges(b, cbw);
    const s = b.style;
    const l = s.inset[Style.left].resolve(cbw);
    const r = s.inset[Style.right].resolve(cbw);
    const t = s.inset[Style.top].resolve(cbh);
    const bt = s.inset[Style.bottom].resolve(cbh);
    const bp = b.horizontalEdges();
    const ml = b.margin[Style.left];
    const mr = b.margin[Style.right];

    var width: ?f64 = null;
    if (Engine.specifiedWidth(b, cbw)) |w| {
        width = Engine.clampWidth(b, w, cbw) + bp;
    } else if (l != null and r != null) {
        width = Engine.clampWidth(b, @max(0, cbw - l.? - r.? - ml - mr - bp), cbw) + bp;
    } else {
        const left_room = l orelse (sx - cb_x);
        const avail = cbw - left_room - (r orelse 0) - ml - mr - bp;
        width = Engine.clampWidth(b, try e.shrinkToFit(b, @max(0, avail)), cbw) + bp;
    }
    _ = try e.layoutBlockBox(b, cbw, cbh, null, .{ .width = width });
    if (Engine.specifiedHeight(b, cbh) == null and t != null and bt != null and s.height == .auto) {
        const hh = @max(0, cbh - t.? - bt.? - b.margin[Style.top] - b.margin[Style.bottom]);
        _ = try e.layoutBlockBox(b, cbw, cbh, null, .{ .width = width, .height = hh });
    }

    // Auto margins center a box pinned on both sides.
    if (l != null and r != null and s.margin[Style.left] == .auto and s.margin[Style.right] == .auto) {
        const free = cbw - l.? - r.? - b.w;
        b.margin[Style.left] = @max(0, free / 2);
    }
    if (t != null and bt != null and s.margin[Style.top] == .auto and s.margin[Style.bottom] == .auto) {
        const free = cbh - t.? - bt.? - b.h;
        b.margin[Style.top] = @max(0, free / 2);
    }

    const x = if (l) |lv| cb_x + lv + b.margin[Style.left] else if (r) |rv| cb_x + cbw - rv - b.w - b.margin[Style.right] else sx + b.margin[Style.left];
    const y = if (t) |tv| cb_y + tv + b.margin[Style.top] else if (bt) |bv| cb_y + cbh - bv - b.h - b.margin[Style.bottom] else sy + b.margin[Style.top];
    b.origin = cb;
    b.x = x - cb.abs_x;
    b.y = y - cb.abs_y - cb.content_dy;
    b.abs_x = x;
    b.abs_y = y;
    b.rel_x = 0;
    b.rel_y = 0;
    b.t_x = cb.t_x + s.translate_x + s.translate_fx * b.w;
    b.t_y = cb.t_y + s.translate_y + s.translate_fy * b.h;
    b.fixed = s.position == .fixed or cb.fixed;
    b.placed = true;
}

fn canvasWidth(self: *const Layout) f64 {
    return self.canvas.?.w;
}

/// The right and bottom of what a box and what's in it cover, in document
/// coordinates; it keeps them for scrollWidth and scrollHeight.
fn overflowOf(b: *Box) [2]f64 {
    var r = b.abs_x + b.w;
    var bt = b.abs_y + b.h;
    if (b.kind == .text or b.kind == .inline_box) {
        r = b.abs_x;
        bt = b.abs_y;
        if (b.frag_origin) |fo| for (b.fragments.items) |f| {
            r = @max(r, fo.abs_x + f.rect.x + f.rect.w);
            bt = @max(bt, fo.abs_y + fo.content_dy + f.rect.y + f.rect.h);
        };
    }
    // What it scrolls over: its padding box and what's in it.
    const pr = b.paddingRect();
    const bar_y: f64 = if (b.scrollbar_y) Box.scrollbar_size else 0;
    const bar_x: f64 = if (b.scrollbar_x) Box.scrollbar_size else 0;
    var inner_r = if (b.kind == .text or b.kind == .inline_box) r else pr.x + pr.w - bar_y;
    var inner_b = if (b.kind == .text or b.kind == .inline_box) bt else pr.y + pr.h - bar_x;
    var c = b.first;
    while (c) |child| : (c = child.next) {
        if (!child.placed) continue;
        const ext = overflowOf(child);
        inner_r = @max(inner_r, ext[0]);
        inner_b = @max(inner_b, ext[1]);
    }
    b.overflow_right = inner_r;
    b.overflow_bottom = inner_b;
    if (clips(b)) return .{ r, bt };
    return .{ @max(r, inner_r), @max(bt, inner_b) };
}

// ---------------------------------------------------------------- paint

const PaintKey = struct { box: *Box, z: i32, positioned: bool, order: u32 };

fn buildPaint(self: *Layout) !void {
    var list: std.ArrayList(PaintKey) = .empty;
    const a = self.arena.allocator();
    var order: u32 = 0;
    if (self.root) |r| try collectPaint(a, r, 0, false, &list, &order);
    std.mem.sort(PaintKey, list.items, {}, struct {
        fn lt(_: void, x: PaintKey, y: PaintKey) bool {
            if (x.z != y.z) return x.z < y.z;
            if (x.positioned != y.positioned) return !x.positioned;
            return x.order < y.order;
        }
    }.lt);
    const out = try a.alloc(*Box, list.items.len);
    for (list.items, 0..) |k, i| out[i] = k.box;
    self.paint = out;
}

fn collectPaint(a: Allocator, b: *Box, z_in: i32, pos_in: bool, list: *std.ArrayList(PaintKey), order: *u32) !void {
    if (!b.placed) return;
    var z = z_in;
    var pos = pos_in;
    if (b.style.position != .static) {
        pos = true;
        if (b.style.z_index) |zi| z = zi;
    }
    try list.append(a, .{ .box = b, .z = z, .positioned = pos, .order = order.* });
    order.* += 1;
    var c = b.first;
    while (c) |child| : (c = child.next) try collectPaint(a, child, z, pos, list, order);
}

// ---------------------------------------------------------------- queries

pub fn boxOf(self: *const Layout, el: *Element) ?*Box {
    return self.boxes.get(el);
}

pub fn textBox(self: *const Layout, node: *Node) ?*Box {
    return self.texts.get(node);
}

fn scrollOf(frame: *Frame, el: *Element) [2]f64 {
    const pos = frame.page.element_scroll_positions.get(el) orelse return .{ 0, 0 };
    return .{ @floatFromInt(pos.x), @floatFromInt(pos.y) };
}

/// What document coordinates move by to become viewport ones: scroll
/// containers it's in, the window's scroll unless it's fixed, transforms.
pub fn viewportShift(self: *const Layout, frame: *Frame, b: *const Box) [2]f64 {
    _ = self;
    var dx: f64 = b.t_x;
    var dy: f64 = b.t_y;
    var o = b.origin orelse b.parent;
    if (b.kind == .text or b.kind == .inline_box) o = b.frag_origin orelse o;
    while (o) |a| : (o = a.origin orelse a.parent) {
        if (a.el) |el| if (isScroller(a)) {
            const sc = scrollOf(frame, el);
            dx -= sc[0];
            dy -= sc[1];
        };
    }
    if (!b.fixed) {
        dx -= @floatFromInt(frame.window.getScrollX());
        dy -= @floatFromInt(frame.window.getScrollY());
    }
    return .{ dx, dy };
}

/// The border box in document coordinates (relative positioning in,
/// transforms out); an inline box's or text's is its fragments' union.
pub fn docRect(b: *const Box) Rect {
    if (b.kind == .text or b.kind == .inline_box) {
        var u: Union = .{};
        eachRect(b, &u) catch unreachable;
        return u.r orelse .{ .x = b.abs_x, .y = b.abs_y };
    }
    return .{ .x = b.abs_x, .y = b.abs_y, .w = b.w, .h = b.h };
}

const Union = struct {
    r: ?Rect = null,
    fn add(self: *Union, r: Rect) !void {
        self.r = if (self.r) |u| u.unite(r) else r;
    }
};

/// Each client rect of `b` in document coordinates, to `sink.add`: a
/// fragment per line, or for a culled inline box its descendants' rects.
fn eachRect(b: *const Box, sink: anytype) !void {
    if (b.kind == .inline_box and b.culled) {
        var c = b.first;
        while (c) |child| : (c = child.next) {
            if (child.out_of_flow) continue;
            switch (child.kind) {
                .br => {},
                .text, .inline_box => try eachRect(child, sink),
                else => try sink.add(docRect(child)),
            }
        }
        return;
    }
    if (b.kind == .text or b.kind == .inline_box) {
        const fo = b.frag_origin orelse return;
        for (b.fragments.items) |f| try sink.add(fragRect(fo, f.rect, b));
        return;
    }
    try sink.add(docRect(b));
}

fn fragRect(fo: *const Box, f: Rect, b: *const Box) Rect {
    return .{ .x = fo.abs_x + f.x + b.rel_x, .y = fo.abs_y + fo.content_dy + f.y + b.rel_y, .w = f.w, .h = f.h };
}

pub fn clientRect(self: *const Layout, frame: *Frame, b: *const Box) Rect {
    const r = docRect(b);
    const s = self.viewportShift(frame, b);
    return .{ .x = r.x + s[0], .y = r.y + s[1], .w = r.w, .h = r.h };
}

/// getClientRects: one per fragment of an inline box, else the border box.
pub fn clientRects(self: *const Layout, frame: *Frame, b: *const Box, out: *std.ArrayList(Rect), allocator: Allocator) !void {
    const Sink = struct {
        out: *std.ArrayList(Rect),
        allocator: Allocator,
        s: [2]f64,
        fn add(sink: *@This(), r: Rect) !void {
            try sink.out.append(sink.allocator, .{ .x = r.x + sink.s[0], .y = r.y + sink.s[1], .w = r.w, .h = r.h });
        }
    };
    var sink: Sink = .{ .out = out, .allocator = allocator, .s = self.viewportShift(frame, b) };
    try eachRect(b, &sink);
}

/// The rects of bytes [start, end) of a text node, for Range.
pub fn textRects(self: *const Layout, frame: *Frame, b: *const Box, start: u32, end: u32, out: *std.ArrayList(Rect), allocator: Allocator) !void {
    const fo = b.frag_origin orelse return;
    const shaped = self.fonts_shapedFor(b) orelse return;
    const s = self.viewportShift(frame, b);
    const rs = renderedOffset(b, start);
    const re = renderedOffset(b, end);
    for (b.fragments.items) |f| {
        const a = @max(rs, f.start);
        const z = @min(re, f.end);
        if (a >= z) continue;
        // Trailing spaces of a line aren't drawn.
        var zz = z;
        if (z == f.end and b.style.white_space.collapse) {
            while (zz > a and b.rendered[zz - 1] == ' ') : (zz -= 1) {}
        }
        const r = fragRect(fo, f.rect, b);
        // The whole line is its fragment; a part runs between glyph edges
        // as LayoutUnits.
        const x0 = if (a == f.start) 0 else Box.lu(shaped.width(f.start, a));
        const x1 = if (zz >= f.end or (a == f.start and fonts.snap(shaped.width(f.start, zz)) >= r.w)) r.w else fonts.snap(shaped.width(f.start, zz));
        try out.append(allocator, .{ .x = r.x + x0 + s[0], .y = r.y + s[1], .w = @max(0, x1 - x0), .h = r.h });
    }
}

fn fonts_shapedFor(self: *const Layout, b: *const Box) ?fonts.Shaped {
    const cache: *fonts.Cache = @constCast(&self.font_cache);
    return cache.shape(self.allocator, b.rendered, b.style) catch null;
}

fn renderedOffset(b: *const Box, dom: u32) u32 {
    const map = b.src_map orelse return @min(dom, @as(u32, @intCast(b.rendered.len)));
    // The first rendered byte at or after the DOM offset.
    var i: u32 = 0;
    while (i < b.rendered.len and map[i] < dom) : (i += 1) {}
    return i;
}

/// The deepest element at a viewport point, by paint order.
pub fn hitTest(self: *const Layout, frame: *Frame, x: f64, y: f64) ?*Element {
    var i = self.paint.len;
    while (i > 0) {
        i -= 1;
        const b = self.paint[i];
        if (b.style.visibility_hidden or b.style.pointer_events_none) continue;
        if (!self.boxHit(frame, b, x, y)) continue;
        if (self.clippedOut(frame, b, x, y)) continue;
        var cur: ?*Box = b;
        while (cur) |c| : (cur = c.parent) {
            if (c.el) |el| return el;
        }
    }
    return null;
}

fn boxHit(self: *const Layout, frame: *Frame, b: *const Box, x: f64, y: f64) bool {
    const s = self.viewportShift(frame, b);
    if (b.kind == .text or b.kind == .inline_box) {
        const Hit = struct {
            x: f64,
            y: f64,
            fn add(hit: *@This(), r: Rect) !void {
                if (hit.x >= r.x and hit.x < r.x + r.w and hit.y >= r.y and hit.y < r.y + r.h) return error.Hit;
            }
        };
        var hit: Hit = .{ .x = x - s[0], .y = y - s[1] };
        eachRect(b, &hit) catch return true;
        return false;
    }
    if (b.w <= 0 or b.h <= 0) return false;
    return x >= b.abs_x + s[0] and x < b.abs_x + s[0] + b.w and y >= b.abs_y + s[1] and y < b.abs_y + s[1] + b.h;
}

fn clippedOut(self: *const Layout, frame: *Frame, b: *const Box, x: f64, y: f64) bool {
    var o = b.origin orelse b.parent;
    if (b.kind == .text or b.kind == .inline_box) o = b.frag_origin orelse o;
    while (o) |a| : (o = a.origin orelse a.parent) {
        if (!clips(a)) continue;
        const s = self.viewportShift(frame, a);
        const r = a.paddingRect();
        if (x < r.x + s[0] or x >= r.x + s[0] + r.w or y < r.y + s[1] or y >= r.y + s[1] + r.h) return true;
    }
    return false;
}
