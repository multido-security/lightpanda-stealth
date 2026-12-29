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

// https://wicg.github.io/scroll-to-text-fragment/#feature-detectability
//
// document.fragmentDirective: there for feature detection, with no members.

const js = @import("../js/js.zig");

const FragmentDirective = @This();

// a zero-sized type would share one address with every other
_unused: u8 = 0,

pub const JsApi = struct {
    pub const bridge = js.Bridge(FragmentDirective);

    pub const Meta = struct {
        pub const name = "FragmentDirective";
        pub var class_id: bridge.ClassId = undefined;
    };
};
