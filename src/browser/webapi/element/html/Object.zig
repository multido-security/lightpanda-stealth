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
const ValidityState = @import("ValidityState.zig");
const Form = @import("Form.zig");
const Frame = @import("../../../Frame.zig");

const HtmlElement = @import("../Html.zig");

const Object = @This();

pub const Proto = HtmlElement;

_pad: bool = false,
_proto_canary: if (lp.IS_DEBUG) *HtmlElement else void = undefined,
_custom_validity: ?[]const u8 = null,
_validity: ?*ValidityState = null,

pub fn asElement(self: *Object) *Element {
    return Factory.protoOf(self).asElement();
}
pub fn asNode(self: *Object) *Node {
    return self.asElement().asNode();
}

// Barred from constraint validation: it never validates, yet keeps a custom
// validity message (validity.customError) as Chrome does.
pub fn getForm(self: *Object) ?*Form {
    return Form.ownerOf(self.asElement());
}

fn getWillValidate(_: *const Object) bool {
    return false;
}

fn getValidity(self: *Object, frame: *Frame) !*ValidityState {
    if (self._validity) |v| return v;
    const v = try frame._factory.create(ValidityState{ ._owner = self.asElement() });
    self._validity = v;
    return v;
}

fn getValidationMessage(_: *const Object) []const u8 {
    return "";
}

fn checkValidity(_: *const Object) bool {
    return true;
}

fn setCustomValidity(self: *Object, message: []const u8, frame: *Frame) !void {
    self._custom_validity = if (message.len == 0) null else try frame.dupeString(message);
}

pub fn hasCustomValidity(self: *const Object) bool {
    return self._custom_validity != null;
}

// No nested browsing context or SVG document is ever loaded.
fn getContentDocument(_: *const Object) ?*Element {
    return null;
}

fn getSVGDocument(_: *const Object) ?*Element {
    return null;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(Object);

    pub const Meta = struct {
        pub const name = "HTMLObjectElement";
        pub var class_id: bridge.ClassId = undefined;
    };

    const reflect = Element.Reflect(Object);

    pub const data = reflect.url("data");
    pub const @"type" = reflect.string("type");
    pub const name = reflect.string("name");
    pub const useMap = reflect.string("usemap");
    pub const form = bridge.accessor(Object.getForm, null, .{});
    pub const width = reflect.string("width");
    pub const height = reflect.string("height");
    pub const contentDocument = bridge.accessor(Object.getContentDocument, null, .{});
    pub const contentWindow = bridge.accessor(Object.getContentDocument, null, .{});
    pub const willValidate = bridge.accessor(Object.getWillValidate, null, .{});
    pub const validity = bridge.accessor(Object.getValidity, null, .{});
    pub const validationMessage = bridge.accessor(Object.getValidationMessage, null, .{});
    pub const @"align" = reflect.string("align");
    pub const archive = reflect.string("archive");
    pub const code = reflect.string("code");
    pub const declare = reflect.boolean("declare");
    pub const hspace = reflect.unsignedLong("hspace", .{});
    pub const standby = reflect.string("standby");
    pub const vspace = reflect.unsignedLong("vspace", .{});
    pub const codeBase = reflect.url("codebase");
    pub const codeType = reflect.string("codetype");
    pub const border = reflect.stringNullToEmpty("border");
    pub const checkValidity = bridge.function(Object.checkValidity, .{});
    pub const getSVGDocument = bridge.function(Object.getSVGDocument, .{});
    pub const reportValidity = bridge.function(Object.checkValidity, .{});
    pub const setCustomValidity = bridge.function(Object.setCustomValidity, .{});
};
