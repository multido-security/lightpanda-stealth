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

const lp = @import("lightpanda");

const js = @import("../../../js/js.zig");
const Factory = @import("../../../Factory.zig");

const Node = @import("../../Node.zig");
const Element = @import("../../Element.zig");
const collections = @import("../../collections.zig");
const ValidityState = @import("ValidityState.zig");
const Form = @import("Form.zig");
const Frame = @import("../../../Frame.zig");

const HtmlElement = @import("../Html.zig");

const FieldSet = @This();

pub const Proto = HtmlElement;

_pad: bool = false,
_proto_canary: if (lp.IS_DEBUG) *HtmlElement else void = undefined,
_custom_validity: ?[]const u8 = null,
_validity: ?*ValidityState = null,

pub fn asElement(self: *FieldSet) *Element {
    return Factory.protoOf(self).asElement();
}
pub fn asNode(self: *FieldSet) *Node {
    return self.asElement().asNode();
}

// Barred from constraint validation: it never validates, yet keeps a custom
// validity message (validity.customError) as Chrome does.
pub fn getForm(self: *FieldSet) ?*Form {
    return Form.ownerOf(self.asElement());
}

fn getWillValidate(_: *const FieldSet) bool {
    return false;
}

fn getValidity(self: *FieldSet, frame: *Frame) !*ValidityState {
    if (self._validity) |v| return v;
    const v = try frame._factory.create(ValidityState{ ._owner = self.asElement() });
    self._validity = v;
    return v;
}

fn getValidationMessage(_: *const FieldSet) []const u8 {
    return "";
}

fn checkValidity(_: *const FieldSet) bool {
    return true;
}

fn setCustomValidity(self: *FieldSet, message: []const u8, frame: *Frame) !void {
    self._custom_validity = if (message.len == 0) null else try frame.dupeString(message);
}

pub fn hasCustomValidity(self: *const FieldSet) bool {
    return self._custom_validity != null;
}

fn getElements(self: *FieldSet, frame: *Frame) !collections.NodeLive(.listed) {
    return collections.NodeLive(.listed).init(self.asNode(), {}, frame);
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(FieldSet);

    pub const Meta = struct {
        pub const name = "HTMLFieldSetElement";
        pub var class_id: bridge.ClassId = undefined;
    };

    const reflect = Element.Reflect(FieldSet);

    pub const disabled = reflect.boolean("disabled");
    pub const form = bridge.accessor(FieldSet.getForm, null, .{});
    pub const name = reflect.string("name");
    pub const @"type" = bridge.fixed("fieldset", .{});
    pub const elements = bridge.accessor(FieldSet.getElements, null, .{ .cache = .{ .private = "elements" } });
    pub const willValidate = bridge.accessor(FieldSet.getWillValidate, null, .{});
    pub const validity = bridge.accessor(FieldSet.getValidity, null, .{});
    pub const validationMessage = bridge.accessor(FieldSet.getValidationMessage, null, .{});
    pub const checkValidity = bridge.function(FieldSet.checkValidity, .{});
    pub const reportValidity = bridge.function(FieldSet.checkValidity, .{});
    pub const setCustomValidity = bridge.function(FieldSet.setCustomValidity, .{});
};

const testing = @import("../../../../testing.zig");
test "WebApi: HTML.FieldSet" {
    try testing.htmlRunner("element/html/fieldset.html", .{});
}
