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

// https://drafts.csswg.org/cssom-view/#caretposition
//
// document.caretPositionFromPoint() and the older caretRangeFromPoint(): the
// caret goes at the start of the first text under the element at the point,
// or else before the element's first child that isn't a script or style.

const std = @import("std");

const js = @import("../js/js.zig");
const Frame = @import("../Frame.zig");
const Node = @import("Node.zig");
const Element = @import("Element.zig");
const Document = @import("Document.zig");
const DOMRect = @import("DOMRect.zig");
const Text = @import("cdata/Text.zig");

const CaretPosition = @This();

_node: *Node,
_offset: u32,

pub const Point = struct {
    node: *Node,
    offset: u32,
};

pub fn find(document: *Document, x: f64, y: f64, frame: *Frame) !?Point {
    const hit = try document.elementFromPointIn(document.asNode(), x, y, frame) orelse
        (if (inViewport(x, y, frame)) document.getDocumentElement() else null) orelse return null;
    if (isReplaced(hit)) {
        if (hit.asNode().parentNode()) |parent| {
            return .{ .node = parent, .offset = indexOf(hit.asNode()) };
        }
    }
    if (firstText(hit.asNode())) |text| {
        return .{ .node = text, .offset = 0 };
    }
    var offset: u32 = 0;
    var child = hit.asNode().firstChild();
    while (child) |node| : (child = node.nextSibling()) {
        if (!skipped(node)) break;
        offset += 1;
    }
    return .{ .node = hit.asNode(), .offset = offset };
}

// Nothing at the point but the page itself: the root takes it.
fn inViewport(x: f64, y: f64, frame: *Frame) bool {
    const viewport = frame.page.getViewport();
    return x >= 0 and y >= 0 and
        x < @as(f64, @floatFromInt(viewport.width)) and
        y < @as(f64, @floatFromInt(viewport.height));
}

fn isReplaced(element: *Element) bool {
    return switch (element.getTag()) {
        .iframe, .img, .video, .audio, .canvas, .embed, .object, .input, .select, .textarea, .button => true,
        else => false,
    };
}

fn indexOf(node: *Node) u32 {
    var index: u32 = 0;
    var sibling = node.previousSibling();
    while (sibling) |s| : (sibling = s.previousSibling()) index += 1;
    return index;
}

fn skipped(node: *Node) bool {
    const element = node.is(Element) orelse return node.is(Text) == null;
    return switch (element.getTag()) {
        .script, .style, .template, .noscript => true,
        else => false,
    };
}

// The first text node with something besides whitespace, outside scripts
// and styles.
fn firstText(root: *Node) ?*Node {
    var child = root.firstChild();
    while (child) |node| : (child = node.nextSibling()) {
        if (node.is(Element)) |element| {
            switch (element.getTag()) {
                .script, .style, .template, .noscript => continue,
                else => {},
            }
            if (firstText(node)) |text| return text;
            continue;
        }
        if (node.is(Text) == null) continue;
        if (std.mem.trim(u8, node.getData().str(), &std.ascii.whitespace).len > 0) return node;
    }
    return null;
}

pub fn init(point: Point, frame: *Frame) !*CaretPosition {
    return frame._factory.create(CaretPosition{ ._node = point.node, ._offset = point.offset });
}

fn getOffsetNode(self: *const CaretPosition) *Node {
    return self._node;
}

fn getOffset(self: *const CaretPosition) u32 {
    return self._offset;
}

// An empty rect where the caret would be drawn: nothing is laid out at a
// caret's width.
fn getClientRect(_: *const CaretPosition, frame: *Frame) !*DOMRect {
    return DOMRect.init(0, 0, 0, 0, &frame.js.execution);
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(CaretPosition);

    pub const Meta = struct {
        pub const name = "CaretPosition";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const offsetNode = bridge.accessor(CaretPosition.getOffsetNode, null, .{});
    pub const offset = bridge.accessor(CaretPosition.getOffset, null, .{});
    pub const getClientRect = bridge.function(CaretPosition.getClientRect, .{});
};
