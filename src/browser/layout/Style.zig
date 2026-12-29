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

//! The computed values layout reads, parsed once per box from the
//! StyleManager's computed strings.

const std = @import("std");

const StyleManager = @import("../StyleManager.zig");
const text_measure = @import("../text_measure.zig");
const Element = @import("../webapi/Element.zig");

const Allocator = std.mem.Allocator;

const Style = @This();

pub const Length = union(enum) {
    auto,
    none,
    px: f64,
    /// A fraction of the reference size (50% is 0.5).
    percent: f64,
    calc: struct { px: f64, fraction: f64 },
    min_content,
    max_content,
    fit_content,

    /// The length against `base`; null when it is auto, a keyword, or a
    /// percentage of an unknown size.
    pub fn resolve(self: Length, base: ?f64) ?f64 {
        return switch (self) {
            .px => |v| v,
            .percent => |f| if (base) |b| f * b else null,
            .calc => |c| if (base) |b| c.px + c.fraction * b else if (c.fraction == 0) c.px else null,
            else => null,
        };
    }

    /// For margins and paddings, where a percentage of nothing is 0.
    pub fn resolveOr0(self: Length, base: ?f64) f64 {
        return self.resolve(base orelse 0) orelse 0;
    }

    pub fn isAuto(self: Length) bool {
        return self == .auto;
    }

    pub fn dependsOnBase(self: Length) bool {
        return switch (self) {
            .percent => true,
            .calc => |c| c.fraction != 0,
            else => false,
        };
    }
};

pub const Display = enum {
    none,
    contents,
    block,
    @"inline",
    inline_block,
    flow_root,
    list_item,
    flex,
    inline_flex,
    grid,
    inline_grid,
    table,
    inline_table,
    table_row_group,
    table_header_group,
    table_footer_group,
    table_row,
    table_cell,
    table_caption,
    table_column,
    table_column_group,
    ruby,
    ruby_text,

    pub fn isInlineLevel(self: Display) bool {
        return switch (self) {
            .@"inline", .inline_block, .inline_flex, .inline_grid, .inline_table, .ruby, .ruby_text => true,
            else => false,
        };
    }

    /// The block-level display an element takes when it is a flex item, a
    /// float, absolutely positioned or the root.
    pub fn blockified(self: Display) Display {
        return switch (self) {
            .@"inline", .inline_block, .ruby, .ruby_text => .block,
            .inline_flex => .flex,
            .inline_grid => .grid,
            .inline_table => .table,
            .table_row_group, .table_header_group, .table_footer_group, .table_row, .table_cell, .table_caption, .table_column, .table_column_group => .block,
            else => self,
        };
    }
};

pub const Position = enum { static, relative, absolute, fixed, sticky };
pub const Float = enum { none, left, right };
pub const Clear = enum { none, left, right, both };
pub const Overflow = enum {
    visible,
    hidden,
    clip,
    scroll,
    auto,

    pub fn scrolls(self: Overflow) bool {
        return self == .scroll or self == .auto or self == .hidden;
    }
};
pub const TextAlign = enum { left, right, center, justify };
pub const LineHeight = union(enum) {
    normal,
    px: f64,
    number: f64,
};
pub const VerticalAlign = union(enum) {
    baseline,
    middle,
    top,
    bottom,
    text_top,
    text_bottom,
    sub,
    super,
    px: f64,
    percent: f64,
};
pub const FlexDirection = enum {
    row,
    row_reverse,
    column,
    column_reverse,

    pub fn isRow(self: FlexDirection) bool {
        return self == .row or self == .row_reverse;
    }
    pub fn isReverse(self: FlexDirection) bool {
        return self == .row_reverse or self == .column_reverse;
    }
};
pub const FlexWrap = enum { nowrap, wrap, wrap_reverse };
pub const Justify = enum { start, end, center, space_between, space_around, space_evenly };
pub const Align = enum { auto, stretch, start, end, center, baseline };

/// A grid item's grid-*-start or grid-*-end. A named line counts as auto:
/// line names aren't resolved.
pub const GridLine = union(enum) {
    auto,
    /// A line number: from the start when positive, the end when negative.
    line: i32,
    span: u32,
};
pub const TextTransform = enum { none, uppercase, lowercase, capitalize };

/// top, right, bottom, left
pub const Edges = [4]Length;
pub const top = 0;
pub const right = 1;
pub const bottom = 2;
pub const left = 3;

display: Display = .@"inline",
position: Position = .static,
float: Float = .none,
clear: Clear = .none,
border_box: bool = false,
width: Length = .auto,
height: Length = .auto,
min_width: Length = .auto,
min_height: Length = .auto,
max_width: Length = .none,
max_height: Length = .none,
margin: Edges = .{ .{ .px = 0 }, .{ .px = 0 }, .{ .px = 0 }, .{ .px = 0 } },
padding: Edges = .{ .{ .px = 0 }, .{ .px = 0 }, .{ .px = 0 }, .{ .px = 0 } },
border: [4]f64 = .{ 0, 0, 0, 0 },
inset: Edges = .{ .auto, .auto, .auto, .auto },
overflow_x: Overflow = .visible,
overflow_y: Overflow = .visible,

families: []const u8 = "",
font_size: f64 = 16,
font_weight: u16 = 400,
italic: bool = false,
line_height: LineHeight = .normal,
letter_spacing: f64 = 0,
word_spacing: f64 = 0,
text_align: TextAlign = .left,
text_indent: Length = .{ .px = 0 },
white_space: text_measure.WhiteSpace = .{},
text_transform: TextTransform = .none,
vertical_align: VerticalAlign = .baseline,

flex_direction: FlexDirection = .row,
flex_wrap: FlexWrap = .nowrap,
justify_content: Justify = .start,
align_items: Align = .stretch,
align_self: Align = .auto,
justify_items: Align = .stretch,
justify_self: Align = .auto,
/// justify-content is normal or stretch: a grid's auto columns take the
/// free space.
justify_content_stretch: bool = true,
align_content: Justify = .start,
align_content_stretch: bool = true,
flex_grow: f64 = 0,
flex_shrink: f64 = 1,
flex_basis: Length = .auto,
order: i32 = 0,
row_gap: f64 = 0,
column_gap: f64 = 0,
row_gap_percent: ?f64 = null,
column_gap_percent: ?f64 = null,

z_index: ?i32 = null,
grid_columns: []const u8 = "none",
grid_rows: []const u8 = "none",
grid_auto_flow_column: bool = false,
grid_auto_flow_dense: bool = false,
grid_auto_columns: []const u8 = "auto",
grid_auto_rows: []const u8 = "auto",
/// start, end
grid_row: [2]GridLine = .{ .auto, .auto },
grid_column: [2]GridLine = .{ .auto, .auto },
border_spacing: [2]f64 = .{ 0, 0 },
border_collapse: bool = false,
box_sizing_set: bool = false,

visibility_hidden: bool = false,
pointer_events_none: bool = false,
/// An inline box that paints something of its own or is a layer (see
/// paintsInlineBox).
paints_box: bool = false,
/// The translation of its transform and translate: px, plus a fraction of
/// its border box's width and height.
translate_x: f64 = 0,
translate_y: f64 = 0,
translate_fx: f64 = 0,
translate_fy: f64 = 0,
/// A transform or the like makes it the containing block of its absolutely
/// positioned descendants.
contains_absolute: bool = false,

/// The style an anonymous box (an anonymous block around inline content, an
/// anonymous flex item) takes from its parent: the inherited properties.
pub fn anonymous(parent: *const Style) Style {
    return .{
        .display = .block,
        .families = parent.families,
        .font_size = parent.font_size,
        .font_weight = parent.font_weight,
        .italic = parent.italic,
        .line_height = parent.line_height,
        .letter_spacing = parent.letter_spacing,
        .word_spacing = parent.word_spacing,
        .text_align = parent.text_align,
        .text_indent = parent.text_indent,
        .white_space = parent.white_space,
        .text_transform = parent.text_transform,
        .visibility_hidden = parent.visibility_hidden,
        .pointer_events_none = parent.pointer_events_none,
    };
}

/// Reads `el`'s computed values. Strings are copied into `arena`.
/// `item`: whether `el` lays out in a flex or grid container, the only place
/// the flex item properties apply.
pub fn compute(arena: Allocator, sm: *StyleManager, el: *Element, item: bool) !Style {
    var s: Style = .{};
    s.display = parseDisplay(sm.computedValue(el, "display"));
    s.position = std.meta.stringToEnum(Position, sm.computedValue(el, "position")) orelse .static;
    s.float = std.meta.stringToEnum(Float, sm.computedValue(el, "float")) orelse .none;
    s.clear = std.meta.stringToEnum(Clear, sm.computedValue(el, "clear")) orelse .none;
    s.border_box = std.mem.eql(u8, sm.computedValue(el, "box-sizing"), "border-box");

    s.width = parseLength(sm.computedValue(el, "width"));
    s.height = parseLength(sm.computedValue(el, "height"));
    s.min_width = parseLength(sm.computedValue(el, "min-width"));
    s.min_height = parseLength(sm.computedValue(el, "min-height"));
    s.max_width = parseLength(sm.computedValue(el, "max-width"));
    s.max_height = parseLength(sm.computedValue(el, "max-height"));

    const sides = [4][]const u8{ "top", "right", "bottom", "left" };
    inline for (sides, 0..) |side, i| {
        s.margin[i] = parseLength(sm.computedValue(el, "margin-" ++ side));
        s.padding[i] = parseLength(sm.computedValue(el, "padding-" ++ side));
        // Only a positioned box is offset.
        if (s.position != .static) s.inset[i] = parseLength(sm.computedValue(el, side));
        const style = sm.computedValue(el, "border-" ++ side ++ "-style");
        s.border[i] = if (std.mem.eql(u8, style, "none") or std.mem.eql(u8, style, "hidden"))
            0
        else
            parsePx(sm.computedValue(el, "border-" ++ side ++ "-width")) orelse 0;
    }
    s.overflow_x = parseOverflow(sm.computedValue(el, "overflow-x"));
    s.overflow_y = parseOverflow(sm.computedValue(el, "overflow-y"));

    s.families = try arena.dupe(u8, sm.computedValue(el, "font-family"));
    s.font_size = sm.computedFontSize(el);
    s.font_weight = parseWeight(sm.computedValue(el, "font-weight"));
    s.italic = !std.mem.eql(u8, sm.computedValue(el, "font-style"), "normal");
    s.line_height = parseLineHeight(sm.computedValue(el, "line-height"), s.font_size);
    s.letter_spacing = parsePx(sm.computedValue(el, "letter-spacing")) orelse 0;
    s.word_spacing = parsePx(sm.computedValue(el, "word-spacing")) orelse 0;
    s.text_align = parseTextAlign(sm.computedValue(el, "text-align"));
    s.text_indent = parseLength(sm.computedValue(el, "text-indent"));
    s.white_space = sm.whiteSpace(el);
    s.text_transform = std.meta.stringToEnum(TextTransform, sm.computedValue(el, "text-transform")) orelse .none;
    s.vertical_align = parseVerticalAlign(sm.computedValue(el, "vertical-align"));

    if (s.display == .flex or s.display == .inline_flex or s.display == .grid or s.display == .inline_grid) {
        s.flex_direction = parseDirection(sm.computedValue(el, "flex-direction"));
        s.flex_wrap = parseWrap(sm.computedValue(el, "flex-wrap"));
        const justify_content = sm.computedValue(el, "justify-content");
        s.justify_content = parseJustify(justify_content);
        s.justify_content_stretch = std.mem.eql(u8, justify_content, "normal") or std.mem.eql(u8, justify_content, "stretch");
        s.justify_items = parseJustifyAlign(sm.computedValue(el, "justify-items"));
        s.align_items = parseAlign(sm.computedValue(el, "align-items"));
        const align_content = sm.computedValue(el, "align-content");
        s.align_content = parseJustify(align_content);
        s.align_content_stretch = std.mem.eql(u8, align_content, "normal") or std.mem.eql(u8, align_content, "stretch");
        s.row_gap, s.row_gap_percent = parseGap(sm.computedValue(el, "row-gap"));
        s.column_gap, s.column_gap_percent = parseGap(sm.computedValue(el, "column-gap"));
    }
    if (item) {
        s.align_self = parseAlign(sm.computedValue(el, "align-self"));
        s.justify_self = parseJustifyAlign(sm.computedValue(el, "justify-self"));
        s.grid_row = .{ parseGridLine(sm.computedValue(el, "grid-row-start")), parseGridLine(sm.computedValue(el, "grid-row-end")) };
        s.grid_column = .{ parseGridLine(sm.computedValue(el, "grid-column-start")), parseGridLine(sm.computedValue(el, "grid-column-end")) };
        s.flex_grow = std.fmt.parseFloat(f64, sm.computedValue(el, "flex-grow")) catch 0;
        s.flex_shrink = std.fmt.parseFloat(f64, sm.computedValue(el, "flex-shrink")) catch 1;
        s.flex_basis = parseLength(sm.computedValue(el, "flex-basis"));
        s.order = std.fmt.parseInt(i32, sm.computedValue(el, "order"), 10) catch 0;
    }

    if (s.position != .static) {
        s.z_index = std.fmt.parseInt(i32, sm.computedValue(el, "z-index"), 10) catch null;
    }
    if (s.display == .grid or s.display == .inline_grid) {
        s.grid_columns = try arena.dupe(u8, sm.computedValue(el, "grid-template-columns"));
        s.grid_rows = try arena.dupe(u8, sm.computedValue(el, "grid-template-rows"));
        const flow = sm.computedValue(el, "grid-auto-flow");
        s.grid_auto_flow_column = std.mem.find(u8, flow, "column") != null;
        s.grid_auto_flow_dense = std.mem.find(u8, flow, "dense") != null;
        s.grid_auto_columns = try arena.dupe(u8, sm.computedValue(el, "grid-auto-columns"));
        s.grid_auto_rows = try arena.dupe(u8, sm.computedValue(el, "grid-auto-rows"));
    }
    if (s.display == .table or s.display == .inline_table) {
        s.border_collapse = std.mem.eql(u8, sm.computedValue(el, "border-collapse"), "collapse");
        var it = std.mem.tokenizeScalar(u8, sm.computedValue(el, "border-spacing"), ' ');
        const h = parsePx(it.next() orelse "0") orelse 0;
        const v = if (it.next()) |t| parsePx(t) orelse h else h;
        s.border_spacing = if (s.border_collapse) .{ 0, 0 } else .{ h, v };
    }

    if (s.display == .@"inline") s.paints_box = paintsInlineBox(sm, el);
    s.visibility_hidden = !std.mem.eql(u8, sm.computedValue(el, "visibility"), "visible");
    s.pointer_events_none = std.mem.eql(u8, sm.computedValue(el, "pointer-events"), "none");
    const t = parseTranslate(sm.computedValue(el, "transform"));
    s.translate_x, s.translate_y, s.translate_fx, s.translate_fy = t;
    if (parseTranslateProperty(sm.computedValue(el, "translate"))) |p| {
        s.translate_x += p[0];
        s.translate_y += p[1];
        s.translate_fx += p[2];
        s.translate_fy += p[3];
    }
    s.contains_absolute = sm.containsAbsolute(el);
    return s;
}

/// Whether an inline box draws a background, shadow or outline, or is a
/// paint layer: Chrome gives one a box fragment, where it culls a plain one.
fn paintsInlineBox(sm: *StyleManager, el: *Element) bool {
    const bg = sm.computedValue(el, "background-color");
    const transparent = std.mem.eql(u8, bg, "transparent") or (std.mem.startsWith(u8, bg, "rgba(") and std.mem.endsWith(u8, bg, ", 0)"));
    if (!transparent) return true;
    const none_unless = [_][]const u8{ "background-image", "box-shadow", "filter", "clip-path", "mask-image", "backdrop-filter" };
    for (none_unless) |name| {
        if (!std.mem.eql(u8, sm.computedValue(el, name), "none")) return true;
    }
    if (!std.mem.eql(u8, sm.computedValue(el, "outline-style"), "none") and (parsePx(sm.computedValue(el, "outline-width")) orelse 0) > 0) return true;
    if ((std.fmt.parseFloat(f64, sm.computedValue(el, "opacity")) catch 1) < 1) return true;
    return !std.mem.eql(u8, sm.computedValue(el, "mix-blend-mode"), "normal");
}

pub fn parseDisplay(value: []const u8) Display {
    const map: std.StaticStringMap(Display) = comptime .initComptime(.{
        .{ "none", .none },                             .{ "contents", .contents },
        .{ "block", .block },                           .{ "inline", .@"inline" },
        .{ "inline-block", .inline_block },             .{ "flow-root", .flow_root },
        .{ "list-item", .list_item },                   .{ "flex", .flex },
        .{ "inline-flex", .inline_flex },               .{ "grid", .grid },
        .{ "inline-grid", .inline_grid },               .{ "table", .table },
        .{ "inline-table", .inline_table },             .{ "table-row-group", .table_row_group },
        .{ "table-header-group", .table_header_group }, .{ "table-footer-group", .table_footer_group },
        .{ "table-row", .table_row },                   .{ "table-cell", .table_cell },
        .{ "table-caption", .table_caption },           .{ "table-column", .table_column },
        .{ "table-column-group", .table_column_group }, .{ "ruby", .ruby },
        .{ "ruby-text", .ruby_text },                   .{ "block flow", .block },
        .{ "inline flow", .@"inline" },                 .{ "inline flow-root", .inline_block },
        .{ "block flow-root", .flow_root },             .{ "block flex", .flex },
        .{ "inline flex", .inline_flex },               .{ "block grid", .grid },
        .{ "inline grid", .inline_grid },               .{ "block flow list-item", .list_item },
        .{ "-webkit-box", .flex },                      .{ "-webkit-inline-box", .inline_flex },
    });
    const trimmed = std.mem.trim(u8, value, &std.ascii.whitespace);
    if (map.get(trimmed)) |d| return d;
    if (std.mem.indexOf(u8, trimmed, "list-item") != null) return .list_item;
    return .@"inline";
}

/// A computed length: px, a percentage, calc(a% + bpx), or a keyword.
pub fn parseLength(value_: []const u8) Length {
    const value = std.mem.trim(u8, value_, &std.ascii.whitespace);
    if (value.len == 0 or std.mem.eql(u8, value, "auto") or std.mem.eql(u8, value, "normal")) return .auto;
    if (std.mem.eql(u8, value, "none")) return .none;
    if (std.mem.eql(u8, value, "min-content")) return .min_content;
    if (std.mem.eql(u8, value, "max-content")) return .max_content;
    if (std.mem.eql(u8, value, "fit-content") or std.mem.startsWith(u8, value, "fit-content(")) return .fit_content;
    if (std.mem.eql(u8, value, "-webkit-fill-available") or std.mem.eql(u8, value, "stretch")) return .auto;
    if (std.mem.endsWith(u8, value, "%")) {
        const n = std.fmt.parseFloat(f64, value[0 .. value.len - 1]) catch return .auto;
        return .{ .percent = n / 100 };
    }
    if (parsePx(value)) |px| return .{ .px = px };
    if (std.mem.startsWith(u8, value, "calc(")) {
        if (parseCalc(value[5..])) |c| return c;
    }
    return .auto;
}

/// "12px", "0", or a bare number (unitless 0).
pub fn parsePx(value_: []const u8) ?f64 {
    const value = std.mem.trim(u8, value_, &std.ascii.whitespace);
    if (std.mem.endsWith(u8, value, "px")) {
        return std.fmt.parseFloat(f64, value[0 .. value.len - 2]) catch null;
    }
    if (std.mem.eql(u8, value, "0")) return 0;
    return null;
}

// calc(<percent> [+|-] <px>) and the other orders Chrome serializes.
fn parseCalc(inner_: []const u8) ?Length {
    const inner = std.mem.trimEnd(u8, inner_, ")");
    var px: f64 = 0;
    var fraction: f64 = 0;
    var sign: f64 = 1;
    var it = std.mem.tokenizeScalar(u8, inner, ' ');
    while (it.next()) |token| {
        if (std.mem.eql(u8, token, "+")) {
            sign = 1;
        } else if (std.mem.eql(u8, token, "-")) {
            sign = -1;
        } else if (std.mem.endsWith(u8, token, "%")) {
            const n = std.fmt.parseFloat(f64, token[0 .. token.len - 1]) catch return null;
            fraction += sign * n / 100;
        } else if (parsePx(token)) |v| {
            px += sign * v;
        } else {
            return null;
        }
    }
    return .{ .calc = .{ .px = px, .fraction = fraction } };
}

fn parseOverflow(value: []const u8) Overflow {
    return std.meta.stringToEnum(Overflow, value) orelse if (std.mem.eql(u8, value, "overlay")) .auto else .visible;
}

fn parseWeight(value: []const u8) u16 {
    if (std.fmt.parseFloat(f64, value)) |w| {
        return @intFromFloat(std.math.clamp(@round(w), 1, 1000));
    } else |_| {}
    if (std.mem.eql(u8, value, "bold")) return 700;
    return 400;
}

fn parseLineHeight(value: []const u8, font_size: f64) LineHeight {
    if (std.mem.eql(u8, value, "normal")) return .normal;
    if (parsePx(value)) |px| return .{ .px = px };
    if (std.mem.endsWith(u8, value, "%")) {
        const n = std.fmt.parseFloat(f64, value[0 .. value.len - 1]) catch return .normal;
        return .{ .px = n / 100 * font_size };
    }
    if (std.fmt.parseFloat(f64, value)) |n| return .{ .number = n } else |_| {}
    return .normal;
}

fn parseTextAlign(value: []const u8) TextAlign {
    if (std.mem.eql(u8, value, "center") or std.mem.eql(u8, value, "-webkit-center") or std.mem.eql(u8, value, "-internal-center")) return .center;
    if (std.mem.eql(u8, value, "right") or std.mem.eql(u8, value, "end") or std.mem.eql(u8, value, "-webkit-right")) return .right;
    if (std.mem.eql(u8, value, "justify")) return .justify;
    return .left;
}

fn parseVerticalAlign(value: []const u8) VerticalAlign {
    const map: std.StaticStringMap(VerticalAlign) = comptime .initComptime(.{
        .{ "baseline", .baseline }, .{ "middle", .middle },
        .{ "top", .top },           .{ "bottom", .bottom },
        .{ "text-top", .text_top }, .{ "text-bottom", .text_bottom },
        .{ "sub", .sub },           .{ "super", .super },
    });
    if (map.get(value)) |v| return v;
    if (parsePx(value)) |px| return .{ .px = px };
    if (std.mem.endsWith(u8, value, "%")) {
        const n = std.fmt.parseFloat(f64, value[0 .. value.len - 1]) catch return .baseline;
        return .{ .percent = n / 100 };
    }
    return .baseline;
}

fn parseDirection(value: []const u8) FlexDirection {
    if (std.mem.eql(u8, value, "row-reverse")) return .row_reverse;
    if (std.mem.eql(u8, value, "column")) return .column;
    if (std.mem.eql(u8, value, "column-reverse")) return .column_reverse;
    return .row;
}

fn parseWrap(value: []const u8) FlexWrap {
    if (std.mem.eql(u8, value, "wrap")) return .wrap;
    if (std.mem.eql(u8, value, "wrap-reverse")) return .wrap_reverse;
    return .nowrap;
}

fn parseJustify(value_: []const u8) Justify {
    // "safe center", "unsafe end": the position is the last word
    const value = if (std.mem.lastIndexOfScalar(u8, value_, ' ')) |i| value_[i + 1 ..] else value_;
    const map: std.StaticStringMap(Justify) = comptime .initComptime(.{
        .{ "flex-end", .end },                .{ "end", .end },
        .{ "right", .end },                   .{ "center", .center },
        .{ "space-between", .space_between }, .{ "space-around", .space_around },
        .{ "space-evenly", .space_evenly },
    });
    return map.get(value) orelse .start;
}

fn parseAlign(value_: []const u8) Align {
    const value = if (std.mem.lastIndexOfScalar(u8, value_, ' ')) |i| value_[i + 1 ..] else value_;
    const map: std.StaticStringMap(Align) = comptime .initComptime(.{
        .{ "auto", .auto },         .{ "normal", .stretch },
        .{ "stretch", .stretch },   .{ "flex-start", .start },
        .{ "start", .start },       .{ "self-start", .start },
        .{ "flex-end", .end },      .{ "end", .end },
        .{ "self-end", .end },      .{ "center", .center },
        .{ "baseline", .baseline },
    });
    return map.get(value) orelse .stretch;
}

/// justify-items and justify-self: align's values, and left and right.
fn parseJustifyAlign(value: []const u8) Align {
    const last = if (std.mem.lastIndexOfScalar(u8, value, ' ')) |i| value[i + 1 ..] else value;
    if (std.mem.eql(u8, last, "left")) return .start;
    if (std.mem.eql(u8, last, "right")) return .end;
    return parseAlign(value);
}

pub fn parseGridLine(value: []const u8) GridLine {
    var span = false;
    var number: ?i32 = null;
    var it = std.mem.tokenizeScalar(u8, value, ' ');
    while (it.next()) |t| {
        if (std.ascii.eqlIgnoreCase(t, "span")) {
            span = true;
        } else if (std.fmt.parseInt(i32, t, 10)) |v| {
            number = v;
        } else |_| {}
    }
    if (span) return .{ .span = @intCast(std.math.clamp(number orelse 1, 1, 10000)) };
    if (number) |v| if (v != 0) return .{ .line = std.math.clamp(v, -10000, 10000) };
    return .auto;
}

fn parseGap(value: []const u8) struct { f64, ?f64 } {
    if (std.mem.endsWith(u8, value, "%")) {
        const n = std.fmt.parseFloat(f64, value[0 .. value.len - 1]) catch return .{ 0, null };
        return .{ 0, n / 100 };
    }
    return .{ parsePx(value) orelse 0, null };
}

/// A translation length: px, or a fraction of the box when a percentage.
fn translateLength(tok: []const u8) ?[2]f64 {
    if (std.mem.endsWith(u8, tok, "%")) {
        const n = std.fmt.parseFloat(f64, tok[0 .. tok.len - 1]) catch return null;
        return .{ 0, n / 100 };
    }
    return .{ parsePx(tok) orelse (std.fmt.parseFloat(f64, tok) catch return null), 0 };
}

/// The translation of a transform: translate(), translateX/Y(), or the e and
/// f of a matrix(), as px and fractions of the box's width and height. Other
/// functions are ignored.
fn parseTranslate(value: []const u8) struct { f64, f64, f64, f64 } {
    if (std.mem.eql(u8, value, "none") or value.len == 0) return .{ 0, 0, 0, 0 };
    var x: f64 = 0;
    var y: f64 = 0;
    var fx: f64 = 0;
    var fy: f64 = 0;
    var rest = value;
    while (std.mem.indexOfScalar(u8, rest, '(')) |open| {
        const name = std.mem.trim(u8, rest[0..open], " ");
        const close = std.mem.indexOfScalarPos(u8, rest, open, ')') orelse break;
        const args = rest[open + 1 .. close];
        rest = rest[close + 1 ..];
        var parts: [6][2]f64 = @splat(.{ 0, 0 });
        var n: usize = 0;
        var it = std.mem.tokenizeAny(u8, args, ", ");
        while (it.next()) |tok| : (n += 1) {
            if (n == parts.len) break;
            parts[n] = translateLength(tok) orelse .{ 0, 0 };
        }
        if (std.mem.eql(u8, name, "translate") or std.mem.eql(u8, name, "translate3d")) {
            x += parts[0][0];
            fx += parts[0][1];
            y += parts[1][0];
            fy += parts[1][1];
        } else if (std.mem.eql(u8, name, "translateX")) {
            x += parts[0][0];
            fx += parts[0][1];
        } else if (std.mem.eql(u8, name, "translateY")) {
            y += parts[0][0];
            fy += parts[0][1];
        } else if (std.mem.eql(u8, name, "matrix") and n == 6) {
            x += parts[4][0];
            y += parts[5][0];
        }
    }
    return .{ x, y, fx, fy };
}

/// The translate property: px x and y, then fractions of the width and height.
fn parseTranslateProperty(value: []const u8) ?[4]f64 {
    if (std.mem.eql(u8, value, "none") or value.len == 0) return null;
    var out: [4]f64 = .{ 0, 0, 0, 0 };
    var it = std.mem.tokenizeScalar(u8, value, ' ');
    var i: usize = 0;
    while (it.next()) |tok| : (i += 1) {
        if (i == 2) break;
        const l = translateLength(tok) orelse return null;
        out[i] = l[0];
        out[i + 2] = l[1];
    }
    return out;
}

/// The text controls take their size from.
pub fn fontOf(self: *const Style) @import("../webapi/canvas/text.zig").Font {
    return .{
        .size = self.font_size,
        .weight = self.font_weight,
        .style = if (self.italic) .italic else .normal,
    };
}

test "Style: parseLength" {
    try std.testing.expectEqual(Length{ .px = 12.5 }, parseLength("12.5px"));
    try std.testing.expectEqual(Length{ .percent = 0.5 }, parseLength("50%"));
    try std.testing.expectEqual(Length.auto, parseLength("auto"));
    try std.testing.expectEqual(Length.none, parseLength("none"));
    const c = parseLength("calc(50% - 10px)");
    try std.testing.expectEqual(@as(f64, 90), c.resolve(200).?);
    try std.testing.expectEqual(@as(?f64, null), parseLength("50%").resolve(null));
}

test "Style: parseTranslate" {
    try std.testing.expectEqual(.{ 10, 0, 0, 0 }, parseTranslate("translateX(10px)"));
    try std.testing.expectEqual(.{ 3, 4, 0, 0 }, parseTranslate("matrix(1, 0, 0, 1, 3, 4)"));
    try std.testing.expectEqual(.{ 0, 0, 0, 0 }, parseTranslate("none"));
    try std.testing.expectEqual(.{ 0, 5, -0.5, 0 }, parseTranslate("translateX(-50%) translateY(5px)"));
    try std.testing.expectEqual([4]f64{ 0, 10, 0.25, 0 }, parseTranslateProperty("25% 10px").?);
}
