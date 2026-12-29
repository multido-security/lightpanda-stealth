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

// https://drafts.csswg.org/css-pseudo-4/#csspseudoelement
//
// element.pseudo(type): the same object for each element and type, for the
// pseudo-elements Chrome hands out.

const std = @import("std");

const js = @import("../../js/js.zig");
const Frame = @import("../../Frame.zig");
const Element = @import("../Element.zig");

const CSSPseudoElement = @This();

_kind: Kind,
// the ultimate originating element
_element: *Element,
_parent: Parent,

pub const Kind = enum {
    before,
    after,
    marker,
    backdrop,
    @"view-transition",
    @"scroll-marker",
};

const Parent = union(enum) {
    element: *Element,
    pseudo: *CSSPseudoElement,
};

const Key = struct {
    parent: *anyopaque,
    kind: Kind,
};

pub const Lookup = std.AutoHashMapUnmanaged(Key, *CSSPseudoElement);

// "::before" and the like: case-insensitive, surrounding whitespace allowed.
fn parseKind(text: []const u8) ?Kind {
    const trimmed = std.mem.trim(u8, text, &std.ascii.whitespace);
    if (!std.mem.startsWith(u8, trimmed, "::")) return null;
    const name = trimmed[2..];
    inline for (@typeInfo(Kind).@"enum".field_names) |field| {
        if (std.ascii.eqlIgnoreCase(name, field)) return @field(Kind, field);
    }
    return null;
}

fn forParent(parent: Parent, element: *Element, kind: Kind, frame: *Frame) !*CSSPseudoElement {
    const page = frame.page;
    const key_parent: *anyopaque = switch (parent) {
        inline else => |p| p,
    };
    const gop = try page.pseudo_elements.getOrPut(page.arena, .{ .parent = key_parent, .kind = kind });
    if (!gop.found_existing) {
        gop.value_ptr.* = try frame._factory.create(CSSPseudoElement{
            ._kind = kind,
            ._element = element,
            ._parent = parent,
        });
    }
    return gop.value_ptr.*;
}

// element.pseudo(type)
pub fn forElement(element: *Element, text: []const u8, frame: *Frame) !?*CSSPseudoElement {
    const kind = parseKind(text) orelse return null;
    return try forParent(.{ .element = element }, element, kind, frame);
}

// A ::before or ::after has a ::marker of its own; nothing else nests.
fn pseudo(self: *CSSPseudoElement, text: []const u8, frame: *Frame) !?*CSSPseudoElement {
    if (self._kind != .before and self._kind != .after) return null;
    const kind = parseKind(text) orelse return null;
    if (kind != .marker) return null;
    return try forParent(.{ .pseudo = self }, self._element, kind, frame);
}

fn getType(self: *const CSSPseudoElement) []const u8 {
    return switch (self._kind) {
        inline else => |kind| "::" ++ @tagName(kind),
    };
}

fn getElement(self: *const CSSPseudoElement) *Element {
    return self._element;
}

fn getParent(self: *const CSSPseudoElement) Parent {
    return self._parent;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(CSSPseudoElement);

    pub const Meta = struct {
        pub const name = "CSSPseudoElement";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const @"type" = bridge.accessor(CSSPseudoElement.getType, null, .{});
    pub const element = bridge.accessor(CSSPseudoElement.getElement, null, .{});
    pub const parent = bridge.accessor(CSSPseudoElement.getParent, null, .{});
    pub const pseudo = bridge.function(CSSPseudoElement.pseudo, .{});
};
