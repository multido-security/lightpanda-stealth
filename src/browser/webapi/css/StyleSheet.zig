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

//! CSSStyleSheet's parent interface. Chrome has no other kind of style sheet,
//! so each member is the CSS sheet's.

const js = @import("../../js/js.zig");
const Frame = @import("../../Frame.zig");

const Element = @import("../Element.zig");
const CSSStyleSheet = @import("CSSStyleSheet.zig");
const MediaList = @import("MediaList.zig");

const StyleSheet = @This();

_type: Type,

pub const Type = union(enum) {
    css: *CSSStyleSheet,
};

fn css(self: *const StyleSheet) *CSSStyleSheet {
    return switch (self._type) {
        .css => |sheet| sheet,
    };
}

fn getType(_: *const StyleSheet) []const u8 {
    return "text/css";
}

fn getHref(self: *const StyleSheet) ?[]const u8 {
    return self.css().getHref();
}

fn getOwnerNode(self: *const StyleSheet) ?*Element {
    return self.css().getOwnerNode();
}

// An @import's sheet would name the importing one; those aren't made.
fn getParentStyleSheet(_: *const StyleSheet) ?*CSSStyleSheet {
    return null;
}

fn getTitle(self: *const StyleSheet) ?[]const u8 {
    return self.css().getTitle();
}

fn getMedia(self: *const StyleSheet, frame: *Frame) !*MediaList {
    return self.css().getMedia(frame);
}

// [PutForwards=mediaText]
fn setMedia(self: *const StyleSheet, value: js.Value, frame: *Frame) !void {
    const media = try self.css().getMedia(frame);
    return media.setMediaText(value, frame);
}

fn getDisabled(self: *const StyleSheet) bool {
    return self.css()._disabled;
}

fn setDisabled(self: *const StyleSheet, disabled: bool) void {
    self.css()._disabled = disabled;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(StyleSheet);

    pub const Meta = struct {
        pub const name = "StyleSheet";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const @"type" = bridge.accessor(StyleSheet.getType, null, .{});
    pub const href = bridge.accessor(StyleSheet.getHref, null, .{});
    pub const ownerNode = bridge.accessor(StyleSheet.getOwnerNode, null, .{});
    pub const parentStyleSheet = bridge.accessor(StyleSheet.getParentStyleSheet, null, .{});
    pub const title = bridge.accessor(StyleSheet.getTitle, null, .{});
    pub const media = bridge.accessor(StyleSheet.getMedia, StyleSheet.setMedia, .{});
    pub const disabled = bridge.accessor(StyleSheet.getDisabled, StyleSheet.setDisabled, .{});
};
