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

//! The Window's browser interface elements: its bars, and `external`.

const js = @import("../js/js.zig");

pub fn registerTypes() []const type {
    return &.{ BarProp, External };
}

/// https://html.spec.whatwg.org/multipage/nav-history-apis.html#barprop
pub const BarProp = struct {
    // Padding to avoid zero-size struct, which causes identity_map pointer collisions.
    _pad: bool = false,

    // False only in a popup, which we never open as such.
    fn getVisible(_: *const BarProp) bool {
        return true;
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(BarProp);

        pub const Meta = struct {
            pub const name = "BarProp";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const visible = bridge.accessor(BarProp.getVisible, null, .{});
    };
};

/// https://html.spec.whatwg.org/multipage/obsolete.html#external
pub const External = struct {
    _pad: bool = false,

    fn noop(_: *const External) void {}

    pub const JsApi = struct {
        pub const bridge = js.Bridge(External);

        pub const Meta = struct {
            pub const name = "External";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const AddSearchProvider = bridge.function(External.noop, .{});
        pub const IsSearchProviderInstalled = bridge.function(External.noop, .{});
    };
};

pub const Bars = struct {
    locationbar: BarProp = .{},
    menubar: BarProp = .{},
    personalbar: BarProp = .{},
    scrollbars: BarProp = .{},
    statusbar: BarProp = .{},
    toolbar: BarProp = .{},
};
