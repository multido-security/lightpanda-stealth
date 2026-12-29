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

const js = @import("../../js/js.zig");

// https://html.spec.whatwg.org/multipage/nav-history-apis.html#the-navigationprecommitcontroller-interface
//
// Handed to NavigateEvent.intercept()'s precommitHandler, which isn't
// supported, so no instance is ever created.
const NavigationPrecommitController = @This();

_pad: bool = false,

fn redirect(_: *const NavigationPrecommitController, _: []const u8, _: ?js.Value) !void {
    return error.InvalidStateError;
}

fn addHandler(_: *const NavigationPrecommitController, _: js.Function) !void {
    return error.InvalidStateError;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(NavigationPrecommitController);

    pub const Meta = struct {
        pub const name = "NavigationPrecommitController";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const addHandler = bridge.function(NavigationPrecommitController.addHandler, .{});
    pub const redirect = bridge.function(NavigationPrecommitController.redirect, .{});
};
