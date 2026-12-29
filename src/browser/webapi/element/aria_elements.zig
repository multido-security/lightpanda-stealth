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

// https://html.spec.whatwg.org/multipage/common-dom-interfaces.html#reflecting-content-attributes-in-idl-attributes:element
//
// ariaLabelledByElements and the other element-reflecting ARIA attributes:
// the elements set from script, or else the ones the attribute's IDs name in
// the element's tree.

const std = @import("std");

const js = @import("../../js/js.zig");
const Frame = @import("../../Frame.zig");
const Node = @import("../Node.zig");
const Element = @import("../Element.zig");
const Document = @import("../Document.zig");
const ShadowRoot = @import("../ShadowRoot.zig");

pub const Attribute = enum {
    actions,
    activedescendant,
    controls,
    describedby,
    details,
    errormessage,
    flowto,
    labelledby,

    fn name(comptime self: Attribute) []const u8 {
        return "aria-" ++ @tagName(self);
    }

    fn fromName(attribute_name: []const u8) ?Attribute {
        if (!std.mem.startsWith(u8, attribute_name, "aria-")) return null;
        return std.meta.stringToEnum(Attribute, attribute_name[5..]);
    }
};

const Key = struct {
    element: *Element,
    attribute: Attribute,
};

const State = struct {
    // set from script; null when the attribute's IDs decide
    explicit: ?[]*Element = null,
    // the frozen array last handed out, and what it holds
    cached: ?js.Object.Global = null,
    cached_elements: []*Element = &.{},
};

pub const Lookup = std.AutoHashMapUnmanaged(Key, State);

// The page set the attribute itself: its IDs decide again.
pub fn attributeChanged(element: *Element, attribute_name: []const u8, frame: *Frame) void {
    const page = frame.page;
    if (page.aria_element_lists.count() == 0) return;
    const attribute = Attribute.fromName(attribute_name) orelse return;
    const state = page.aria_element_lists.getPtr(.{ .element = element, .attribute = attribute }) orelse return;
    state.explicit = null;
}

// The element with this ID in `element`'s tree.
fn byId(element: *Element, id: []const u8, frame: *Frame) ?*Element {
    if (id.len == 0) return null;
    const root = element.asNode().getRootNode(.{});
    if (root.is(Document)) |document| return document.getElementById(id);
    if (root.is(ShadowRoot)) |shadow| return shadow.getElementById(id);
    _ = frame;
    return null;
}

fn resolve(element: *Element, comptime attribute: Attribute, frame: *Frame) !?[]*Element {
    const page = frame.page;
    if (page.aria_element_lists.get(.{ .element = element, .attribute = attribute })) |state| {
        if (state.explicit) |explicit| return explicit;
    }
    const value = element.getAttributeSafe(.wrap(attribute.name())) orelse return null;
    var list: std.ArrayList(*Element) = .empty;
    var it = std.mem.tokenizeAny(u8, value, &std.ascii.whitespace);
    while (it.next()) |id| {
        const found = byId(element, id, frame) orelse continue;
        try list.append(frame.call_arena, found);
    }
    return list.items;
}

pub fn freeze(array: js.Array, frame: *Frame) !void {
    const local = frame.js.local.?;
    const object_ctor = (try frame.js.globalObject(local).get("Object")).toObject();
    const function = try object_ctor.getFunction("freeze") orelse return;
    _ = try function.callWithThisRethrow(js.Value, object_ctor, .{array.toValue()});
}

// A FrozenArray: the same array while its elements stay the same.
pub fn getList(element: *Element, comptime attribute: Attribute, frame: *Frame) !?js.Value {
    const elements = try resolve(element, attribute, frame) orelse return null;
    const page = frame.page;
    const local = frame.js.local.?;
    const gop = try page.aria_element_lists.getOrPut(page.arena, .{ .element = element, .attribute = attribute });
    if (!gop.found_existing) gop.value_ptr.* = .{};
    const state = gop.value_ptr;
    if (state.cached) |cached| {
        if (std.mem.eql(*Element, state.cached_elements, elements)) {
            return cached.local(local).toValue();
        }
        cached.release();
        state.cached = null;
    }
    const array = local.newArray(@intCast(elements.len));
    for (elements, 0..) |found, i| {
        _ = try array.set(@intCast(i), found, .{});
    }
    try freeze(array, frame);
    state.cached = try array.toObject().persist();
    state.cached_elements = try page.arena.dupe(*Element, elements);
    return array.toValue();
}

pub fn setList(element: *Element, comptime attribute: Attribute, value: js.Value, frame: *Frame) !void {
    if (value.isNullOrUndefined()) {
        try element.removeAttribute(.wrap(attribute.name()), frame);
        if (frame.page.aria_element_lists.getPtr(.{ .element = element, .attribute = attribute })) |state| {
            state.explicit = null;
        }
        return;
    }
    if (!value.isObject()) {
        return frame.js.fail(error.TypeError, "The provided value cannot be converted to a sequence.", .{});
    }
    const items = value.toZig([]const js.Value) catch {
        return frame.js.fail(error.TypeError, "The provided value cannot be converted to a sequence.", .{});
    };
    const elements = try frame.page.arena.alloc(*Element, items.len);
    for (items, elements) |item, *slot| {
        slot.* = item.toZig(*Element) catch {
            return frame.js.fail(error.TypeError, "Failed to convert value to 'Element'.", .{});
        };
    }
    try store(element, attribute, elements, frame);
}

pub fn getSingle(element: *Element, comptime attribute: Attribute, frame: *Frame) !?*Element {
    const page = frame.page;
    if (page.aria_element_lists.get(.{ .element = element, .attribute = attribute })) |state| {
        if (state.explicit) |explicit| return if (explicit.len > 0) explicit[0] else null;
    }
    const value = element.getAttributeSafe(.wrap(attribute.name())) orelse return null;
    return byId(element, value, frame);
}

pub fn setSingle(element: *Element, comptime attribute: Attribute, value: js.Value, frame: *Frame) !void {
    if (value.isNullOrUndefined()) {
        return setList(element, attribute, value, frame);
    }
    const target = value.toZig(*Element) catch {
        return frame.js.fail(error.TypeError, "Failed to convert value to 'Element'.", .{});
    };
    const elements = try frame.page.arena.alloc(*Element, 1);
    elements[0] = target;
    try store(element, attribute, elements, frame);
}

// The attribute reads "" once elements are set from script.
fn store(element: *Element, comptime attribute: Attribute, elements: []*Element, frame: *Frame) !void {
    try element.setAttributeSafe(.wrap(attribute.name()), .wrap(""), frame);
    const page = frame.page;
    const gop = try page.aria_element_lists.getOrPut(page.arena, .{ .element = element, .attribute = attribute });
    if (!gop.found_existing) gop.value_ptr.* = .{};
    gop.value_ptr.explicit = elements;
}

pub fn listAccessor(comptime attribute: Attribute) js.bridge.Accessor {
    const bridge = js.Bridge(Element);
    const R = struct {
        fn get(self: *Element, frame: *Frame) !?js.Value {
            return getList(self, attribute, frame);
        }
        fn set(self: *Element, value: js.Value, frame: *Frame) !void {
            return setList(self, attribute, value, frame);
        }
    };
    return bridge.accessor(R.get, R.set, .{ .ce_reactions = true });
}

pub fn singleAccessor(comptime attribute: Attribute) js.bridge.Accessor {
    const bridge = js.Bridge(Element);
    const R = struct {
        fn get(self: *Element, frame: *Frame) !?*Element {
            return getSingle(self, attribute, frame);
        }
        fn set(self: *Element, value: js.Value, frame: *Frame) !void {
            return setSingle(self, attribute, value, frame);
        }
    };
    return bridge.accessor(R.get, R.set, .{ .ce_reactions = true });
}
