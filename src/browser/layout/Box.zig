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

//! A layout box: what an element, a text node or an anonymous wrapper
//! generates, and where layout put it.

const std = @import("std");

const Style = @import("Style.zig");
const Node = @import("../webapi/Node.zig");
const Element = @import("../webapi/Element.zig");

const Box = @This();

pub const Kind = enum {
    /// A block container: its children are all block-level, or all
    /// inline-level (an inline formatting context).
    block,
    /// A non-atomic inline box (a span).
    inline_box,
    text,
    br,
    flex,
    grid,
    table,
    row_group,
    row,
    cell,
    caption,
    /// An atomic leaf sized by its content or the UA: images, form
    /// controls, iframes, canvases.
    replaced,
};

pub const Rect = struct {
    x: f64 = 0,
    y: f64 = 0,
    w: f64 = 0,
    h: f64 = 0,

    pub fn right(self: Rect) f64 {
        return self.x + self.w;
    }
    pub fn bottom(self: Rect) f64 {
        return self.y + self.h;
    }
    pub fn contains(self: Rect, px: f64, py: f64) bool {
        return px >= self.x and px < self.x + self.w and py >= self.y and py < self.y + self.h;
    }
    pub fn unite(self: Rect, other: Rect) Rect {
        const x0 = @min(self.x, other.x);
        const y0 = @min(self.y, other.y);
        return .{ .x = x0, .y = y0, .w = @max(self.right(), other.right()) - x0, .h = @max(self.bottom(), other.bottom()) - y0 };
    }
};

/// A piece of an inline box or of a text on one line. Text pieces know
/// which bytes of the text node they hold.
pub const Fragment = struct {
    rect: Rect,
    start: u32 = 0,
    end: u32 = 0,
    /// The line's baseline, for the text's metrics.
    baseline: f64 = 0,
};

kind: Kind,
style: *const Style,
el: ?*Element = null,
/// The text node of a text box.
node: ?*Node = null,
text: []const u8 = "",
/// Outer display inline: laid out on a line. For a box other than a text,
/// a br or an inline box, an atomic inline.
inline_level: bool = false,
anonymous: bool = false,
/// Moves everything laid out in it down (a table cell's vertical-align).
content_dy: f64 = 0,
/// A fieldset's rendered legend, out of its block flow.
legend: bool = false,
/// An inline box Chrome culls: no fragment of its own, its client rects are
/// its descendants'.
culled: bool = false,
/// How far a fieldset's legend pushes its content below the top border.
legend_extra: f64 = 0,
/// Floats and absolutely positioned boxes leave the flow.
out_of_flow: bool = false,
/// Sized to its content: a table part with no table around it.
shrink_to_fit: bool = false,
/// How far floats pushed a formatting context root to the right.
float_shift: f64 = 0,
/// A text after white-space processing and text-transform, and for each of
/// its bytes the byte of `text` it came from (null when they're the same).
rendered: []const u8 = "",
src_map: ?[]const u32 = null,

parent: ?*Box = null,
first: ?*Box = null,
last: ?*Box = null,
next: ?*Box = null,

/// The box x/y are relative to (its border box's top left); null for the
/// canvas.
origin: ?*Box = null,
/// The border box.
x: f64 = 0,
y: f64 = 0,
w: f64 = 0,
h: f64 = 0,
margin: [4]f64 = .{ 0, 0, 0, 0 },
border: [4]f64 = .{ 0, 0, 0, 0 },
padding: [4]f64 = .{ 0, 0, 0, 0 },
/// The top waits on a margin that may collapse with what comes next.
y_pending: bool = false,
/// The first and last baselines, from the border box's top.
first_baseline: ?f64 = null,
last_baseline: ?f64 = null,
/// A vertical scrollbar takes room from the content box.
scrollbar_y: bool = false,
scrollbar_x: bool = false,

/// Inline boxes and texts: one piece per line, relative to `frag_origin`.
fragments: std.ArrayList(Fragment) = .empty,
frag_origin: ?*Box = null,

/// Where an absolutely positioned box would be in the flow, relative to
/// `static_origin`.
static_origin: ?*Box = null,
static_x: f64 = 0,
static_y: f64 = 0,

/// Filled once everything is placed: the border box in document
/// coordinates, with relative positioning but without transforms.
abs_x: f64 = 0,
abs_y: f64 = 0,
rel_x: f64 = 0,
rel_y: f64 = 0,
/// The transforms' translation down to this box.
t_x: f64 = 0,
t_y: f64 = 0,
/// In a fixed-position subtree: placed against the viewport.
fixed: bool = false,
placed: bool = false,
/// The right and bottom of what the box and its descendants cover, in
/// document coordinates (scrollable overflow).
overflow_right: f64 = 0,
overflow_bottom: f64 = 0,

min_content: ?f64 = null,
max_content: ?f64 = null,

pub fn appendChild(self: *Box, child: *Box) void {
    child.parent = self;
    child.next = null;
    if (self.last) |l| {
        l.next = child;
    } else {
        self.first = child;
    }
    self.last = child;
}

pub fn isAtomicInline(self: *const Box) bool {
    return self.inline_level and switch (self.kind) {
        .inline_box, .text, .br => false,
        else => true,
    };
}

/// An in-flow inline-level child: text, inline box, br or atomic inline.
pub fn isInlineContent(self: *const Box) bool {
    return self.inline_level or self.kind == .text or self.kind == .br or self.kind == .inline_box;
}

pub fn horizontalEdges(self: *const Box) f64 {
    return self.border[Style.left] + self.border[Style.right] + self.padding[Style.left] + self.padding[Style.right];
}

pub fn verticalEdges(self: *const Box) f64 {
    return self.border[Style.top] + self.border[Style.bottom] + self.padding[Style.top] + self.padding[Style.bottom];
}

/// A length as a LayoutUnit keeps it: 1/64px, truncated. The slack absorbs
/// computed values that come rounded (13.3333px for 40/3).
pub fn lu(v: f64) f64 {
    return @trunc(v * 64 + if (v >= 0) @as(f64, 0.01) else -0.01) / 64;
}

pub fn borderRect(self: *const Box) Rect {
    return .{ .x = self.abs_x, .y = self.abs_y, .w = self.w, .h = self.h };
}

pub fn paddingRect(self: *const Box) Rect {
    return .{
        .x = self.abs_x + self.border[Style.left],
        .y = self.abs_y + self.border[Style.top],
        .w = @max(0, self.w - self.border[Style.left] - self.border[Style.right]),
        .h = @max(0, self.h - self.border[Style.top] - self.border[Style.bottom]),
    };
}

pub fn contentWidth(self: *const Box) f64 {
    return @max(0, self.w - self.horizontalEdges() - if (self.scrollbar_y) scrollbar_size else 0);
}

pub fn contentHeight(self: *const Box) f64 {
    return @max(0, self.h - self.verticalEdges() - if (self.scrollbar_x) scrollbar_size else 0);
}

/// Chrome's classic scrollbars on Linux.
pub const scrollbar_size: f64 = 15;
