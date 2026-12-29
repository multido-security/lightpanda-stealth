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

//! Replaced elements and form controls: the intrinsic sizes and baselines
//! Chrome 155 on Linux gives them (measured against it).

const std = @import("std");

const Box = @import("Box.zig");
const Style = @import("Style.zig");
const fonts = @import("fonts.zig");
const Engine = @import("Engine.zig");

const Node = @import("../webapi/Node.zig");
const Element = @import("../webapi/Element.zig");
const Input = Element.Html.Input;
const Image = Element.Html.Image;
const Canvas = Element.Html.Canvas;
const TreeWalker = @import("../webapi/TreeWalker.zig");

pub fn inputType(el: *Element) Input.Type {
    const input = el.is(Input) orelse return .text;
    return input._input_type;
}

pub fn isReplaced(el: *Element, tag: Element.Tag) bool {
    return switch (tag) {
        .img, .iframe, .canvas, .video, .embed, .object, .select, .textarea, .progress, .meter => true,
        .audio => el.getAttributeSafe(comptime .wrap("controls")) != null,
        .svg => blk: {
            // The outer svg: what's inside it isn't CSS boxes.
            const parent = el.asNode().parentNode() orelse break :blk true;
            const p = parent.is(Element) orelse break :blk true;
            break :blk p.getTag() != .svg;
        },
        .input => switch (inputType(el)) {
            .submit, .reset, .button => false,
            else => true,
        },
        else => false,
    };
}

pub fn isButtonLike(el: *Element, tag: Element.Tag) bool {
    return switch (tag) {
        .button => true,
        .input => switch (inputType(el)) {
            .submit, .reset, .button => true,
            else => false,
        },
        else => false,
    };
}

/// The text an input button shows.
pub fn buttonLabel(el: *Element, tag: Element.Tag) ?[]const u8 {
    if (tag != .input) return null;
    const t = inputType(el);
    const value = el.getAttributeSafe(comptime .wrap("value"));
    return switch (t) {
        .submit => value orelse "Submit",
        .reset => value orelse "Reset",
        .button => value orelse "",
        else => null,
    };
}

fn attrPx(el: *Element, comptime name: []const u8) ?f64 {
    const v = el.getAttributeSafe(comptime .wrap(name)) orelse return null;
    const t = std.mem.trim(u8, v, &std.ascii.whitespace);
    var end: usize = 0;
    while (end < t.len and (std.ascii.isDigit(t[end]) or t[end] == '.')) end += 1;
    if (end == 0) return null;
    const n = std.fmt.parseFloat(f64, t[0..end]) catch return null;
    if (end < t.len and t[end] == '%') return null;
    return n;
}

fn attrInt(el: *Element, comptime name: []const u8, default: u32) u32 {
    const v = el.getAttributeSafe(comptime .wrap(name)) orelse return default;
    const n = std.fmt.parseInt(u32, std.mem.trim(u8, v, &std.ascii.whitespace), 10) catch return default;
    return if (n == 0) default else n;
}

const Intrinsic = struct { w: f64, h: f64, ratio: ?f64 = null };

fn textWidth(e: *Engine, str: []const u8, style: *const Style) f64 {
    const shaped = e.font_cache.shape(e.scratch, str, style) catch return 0;
    return shaped.total();
}

fn optionText(e: *Engine, option: *Element) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    var tw: TreeWalker.FullExcludeSelf = .init(option.asNode(), .{});
    var pending = false;
    while (tw.next()) |node| {
        const t = node.is(Node.CData.Text) orelse continue;
        for (t.ownData()) |ch| {
            if (std.ascii.isWhitespace(ch)) {
                pending = out.items.len > 0;
                continue;
            }
            if (pending) out.append(e.arena, ' ') catch return out.items;
            pending = false;
            out.append(e.arena, ch) catch return out.items;
        }
    }
    if (out.items.len == 0) {
        if (option.getAttributeSafe(comptime .wrap("label"))) |l| return l;
    }
    return out.items;
}

/// The widest option of a select and how many there are.
fn options(e: *Engine, select: *Element, style: *const Style) struct { widest: f64, count: u32 } {
    var widest: f64 = 0;
    var count: u32 = 0;
    var tw: TreeWalker.FullExcludeSelf = .init(select.asNode(), .{});
    while (tw.next()) |node| {
        const el = node.is(Element) orelse continue;
        switch (el.getTag()) {
            .option => {
                count += 1;
                widest = @max(widest, textWidth(e, optionText(e, el), style));
            },
            .optgroup => {
                count += 1;
                if (el.getAttributeSafe(comptime .wrap("label"))) |l| widest = @max(widest, textWidth(e, l, style));
            },
            else => {},
        }
    }
    return .{ .widest = widest, .count = count };
}

fn intrinsicOf(e: *Engine, box: *Box) Intrinsic {
    const el = box.el orelse return .{ .w = 0, .h = 0 };
    const style = box.style;
    switch (el.getTag()) {
        .img => {
            const img = el.is(Image) orelse return .{ .w = 0, .h = 0 };
            const nw: f64 = @floatFromInt(img._natural_width);
            const nh: f64 = @floatFromInt(img._natural_height);
            if (nw > 0 and nh > 0) return .{ .w = nw, .h = nh, .ratio = nw / nh };
            if (img._broken) return .{ .w = 16, .h = 16 };
            return .{ .w = 0, .h = 0 };
        },
        .canvas => {
            const canvas = el.is(Canvas) orelse return .{ .w = 300, .h = 150, .ratio = 2 };
            const w: f64 = @floatFromInt(canvas.getWidth());
            const h: f64 = @floatFromInt(canvas.getHeight());
            return .{ .w = w, .h = h, .ratio = if (h > 0) w / h else null };
        },
        .svg => return .{ .w = 300, .h = 150 },
        .video, .iframe, .embed, .object => return .{ .w = 300, .h = 150 },
        .audio => return .{ .w = 300, .h = 54 },
        .progress => return .{ .w = 160, .h = 16 },
        .meter => return .{ .w = 80, .h = 16 },
        .textarea => {
            const m = e.font_cache.metricsFor(style);
            const cols: f64 = @floatFromInt(attrInt(el, "cols", 20));
            const rows: f64 = @floatFromInt(attrInt(el, "rows", 2));
            const zero = textWidth(e, "0", style);
            return .{ .w = @ceil(zero * cols) + Box.scrollbar_size, .h = rows * fonts.lineHeight(m, style) };
        },
        .select => {
            const m = e.font_cache.metricsFor(style);
            const o = options(e, el, style);
            const line = fonts.lineHeight(m, style);
            const multiple = el.getAttributeSafe(comptime .wrap("multiple")) != null;
            const size = attrInt(el, "size", if (multiple) 4 else 1);
            if (multiple or size > 1) {
                // A list box: rows of options (2px side padding, 1px below,
                // at least 1.2em tall) beside a scrollbar.
                const rows: f64 = @floatFromInt(size);
                const row = Box.lu(@max(line, style.font_size * 1.2)) + 1;
                return .{ .w = fonts.snap(o.widest) + 4 + Box.scrollbar_size, .h = rows * row };
            }
            // A menu list: the text, then the drop-down arrow.
            return .{ .w = @ceil(o.widest) + 4 + 16, .h = line + 2 };
        },
        .input => {
            const m = e.font_cache.metricsFor(style);
            const line = fonts.lineHeight(m, style);
            switch (inputType(el)) {
                .checkbox, .radio => return .{ .w = 13, .h = 13 },
                .range => return .{ .w = 129, .h = 16 },
                .color => return .{ .w = 44, .h = 23 },
                .file => return .{ .w = 253, .h = 21 },
                .image => return .{ .w = 0, .h = 0 },
                .date, .time, .month, .week, .@"datetime-local" => return .{ .w = Box.lu(117.33), .h = Box.lu(15.33) },
                else => {
                    // LayoutTextControlSingleLine: `size` average characters,
                    // plus the widest glyph's overhang.
                    const size: f64 = @floatFromInt(attrInt(el, "size", 20));
                    const avg = @round(m.avg_char_width);
                    return .{ .w = avg * size + (m.max_char_width - avg), .h = line };
                },
            }
        },
        else => return .{ .w = 300, .h = 150 },
    }
}

/// The content-box size of a replaced box, from its intrinsic size and its
/// width/height properties (or attributes).
pub fn replacedSize(e: *Engine, box: *Box, cb_w: ?f64, cb_h: ?f64) ![2]f64 {
    if (box.el) |el| if (el.getTag() == .svg) return svgSize(box, el, cb_w, cb_h);
    const in = intrinsicOf(e, box);
    var w = Engine.specifiedWidth(box, cb_w);
    var h = Engine.specifiedHeight(box, cb_h);
    if (box.el) |el| switch (el.getTag()) {
        .img, .video, .iframe, .embed, .object, .svg, .canvas => {
            if (w == null and box.style.width == .auto) w = attrPx(el, "width");
            if (h == null and box.style.height == .auto) h = attrPx(el, "height");
        },
        else => {},
    };
    const ratio = in.ratio;
    var rw: f64 = undefined;
    var rh: f64 = undefined;
    if (w != null and h != null) {
        rw = w.?;
        rh = h.?;
    } else if (w) |ww| {
        // The ratio's side in layout units, rounded down, as Blink's
        // LayoutUnit MulDiv gives it.
        rw = ww;
        rh = if (ratio) |r| Box.lu(ww / r) else in.h;
    } else if (h) |hh| {
        rh = hh;
        rw = if (ratio) |r| Box.lu(hh * r) else in.w;
    } else {
        rw = in.w;
        rh = in.h;
    }
    return .{ Engine.clampWidth(box, rw, cb_w), Engine.clampHeight(box, rh, cb_h) };
}

/// An outer svg's content-box size, as Chrome sizes it. Its width and height
/// attributes are lengths standing in for the CSS properties; the viewBox
/// gives the aspect ratio, from which a missing side follows (in layout
/// units, rounded down). With a ratio but neither size, the width is the
/// containing block's (none in an intrinsic pass, so a shrink-to-fit
/// parent collapses it), the height following from it and the width from
/// that height again. Without a ratio a missing side is 300 wide or 150
/// tall.
fn svgSize(box: *Box, el: *Element, cb_w: ?f64, cb_h: ?f64) [2]f64 {
    const fs = box.style.font_size;
    var w = Engine.specifiedWidth(box, cb_w);
    var h = Engine.specifiedHeight(box, cb_h);
    if (w == null and box.style.width == .auto) w = svgLength(el.getAttributeSafe(comptime .wrap("width")), cb_w, fs);
    if (h == null and box.style.height == .auto) h = svgLength(el.getAttributeSafe(comptime .wrap("height")), cb_h, fs);
    const ratio = viewBoxRatio(el.getAttributeSafe(comptime .wrap("viewBox")));
    var rw: f64 = undefined;
    var rh: f64 = undefined;
    if (w != null and h != null) {
        rw = w.?;
        rh = h.?;
    } else if (w) |ww| {
        rw = ww;
        rh = if (ratio) |r| Box.lu(ww / r) else 150;
    } else if (h) |hh| {
        rh = hh;
        rw = if (ratio) |r| Box.lu(hh * r) else 300;
    } else if (ratio) |r| {
        rh = Box.lu((cb_w orelse 0) / r);
        rw = Box.lu(rh * r);
    } else {
        rw = 300;
        rh = 150;
    }
    return .{ Engine.clampWidth(box, rw, cb_w), Engine.clampHeight(box, rh, cb_h) };
}

/// An svg width or height attribute: a length, a percentage of `base` (null
/// without one), or null when invalid or negative.
fn svgLength(value_: ?[]const u8, base: ?f64, font_size: f64) ?f64 {
    const value = std.mem.trim(u8, value_ orelse return null, &std.ascii.whitespace);
    var end: usize = 0;
    if (end < value.len and (value[end] == '+' or value[end] == '-')) end += 1;
    while (end < value.len and (std.ascii.isDigit(value[end]) or value[end] == '.')) end += 1;
    if (end < value.len and (value[end] == 'e' or value[end] == 'E') and end + 1 < value.len and (std.ascii.isDigit(value[end + 1]) or value[end + 1] == '-' or value[end + 1] == '+')) {
        end += 2;
        while (end < value.len and std.ascii.isDigit(value[end])) end += 1;
    }
    const n = std.fmt.parseFloat(f64, value[0..end]) catch return null;
    if (n < 0 or !std.math.isFinite(n)) return null;
    const unit = value[end..];
    const scale: ?f64 = if (unit.len == 0 or std.ascii.eqlIgnoreCase(unit, "px"))
        1
    else if (std.mem.eql(u8, unit, "%"))
        return if (base) |b| n / 100 * b else null
    else if (std.ascii.eqlIgnoreCase(unit, "em"))
        font_size
    else if (std.ascii.eqlIgnoreCase(unit, "rem"))
        16
    else if (std.ascii.eqlIgnoreCase(unit, "pt"))
        4.0 / 3.0
    else if (std.ascii.eqlIgnoreCase(unit, "pc"))
        16
    else if (std.ascii.eqlIgnoreCase(unit, "in"))
        96
    else if (std.ascii.eqlIgnoreCase(unit, "cm"))
        96.0 / 2.54
    else if (std.ascii.eqlIgnoreCase(unit, "mm"))
        96.0 / 25.4
    else if (std.ascii.eqlIgnoreCase(unit, "q"))
        96.0 / 101.6
    else
        null;
    return n * (scale orelse return null);
}

/// The width/height ratio of a viewBox; null unless both are positive.
fn viewBoxRatio(value: ?[]const u8) ?f64 {
    var it = std.mem.tokenizeAny(u8, value orelse return null, " \t\r\n,");
    var nums: [4]f64 = undefined;
    for (&nums) |*v| v.* = std.fmt.parseFloat(f64, it.next() orelse return null) catch return null;
    if (it.next() != null) return null;
    if (!(nums[2] > 0 and nums[3] > 0)) return null;
    return nums[2] / nums[3];
}

/// The baseline of a control that aligns its text with the line's.
/// A select drawn as a list box (multiple, or more than one row).
pub fn isListBox(box: *const Box) bool {
    const el = box.el orelse return false;
    if (el.getTag() != .select) return false;
    return el.getAttributeSafe(comptime .wrap("multiple")) != null or attrInt(el, "size", 1) > 1;
}

pub fn baseline(e: *Engine, box: *Box) void {
    box.first_baseline = null;
    box.last_baseline = null;
    const el = box.el orelse return;
    const tag = el.getTag();
    if (tag == .input) switch (inputType(el)) {
        // Themed: their border box's bottom.
        .checkbox, .radio, .range => {
            box.first_baseline = box.h;
            box.last_baseline = box.h;
            return;
        },
        // The bottom of the swatch, inside the wrapper's 4px padding.
        .color => {
            const b = box.h - box.border[Style.bottom] - box.padding[Style.bottom] - 4;
            box.first_baseline = b;
            box.last_baseline = b;
            return;
        },
        else => {},
    };
    const texty = switch (tag) {
        .select => el.getAttributeSafe(comptime .wrap("multiple")) == null and attrInt(el, "size", 1) <= 1,
        .input => switch (inputType(el)) {
            .image => false,
            else => true,
        },
        else => false,
    };
    if (!texty) return;
    const m = e.font_cache.metricsFor(box.style);
    const content_h = box.h - box.verticalEdges();
    const b = box.border[Style.top] + box.padding[Style.top] + Box.lu((content_h - (m.ascent + m.descent)) / 2) + m.ascent;
    box.first_baseline = b;
    box.last_baseline = b;
}
