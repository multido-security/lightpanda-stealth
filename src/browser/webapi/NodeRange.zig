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

//! Chrome 155's parent of Range and StaticRange, between them and
//! AbstractRange: the ranges whose boundaries are nodes, which an OpaqueRange
//! doesn't expose. AbstractRange's `_type` names the Range or StaticRange
//! itself, so this level holds nothing but the link.

const js = @import("../js/js.zig");

const Node = @import("Node.zig");
const AbstractRange = @import("AbstractRange.zig");

const NodeRange = @This();

pub const Proto = AbstractRange;

_proto: *AbstractRange,

fn getStartContainer(self: *const NodeRange) *Node {
    return self._proto._start_container;
}

fn getEndContainer(self: *const NodeRange) *Node {
    return self._proto._end_container;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(NodeRange);

    pub const Meta = struct {
        pub const name = "NodeRange";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const startContainer = bridge.accessor(NodeRange.getStartContainer, null, .{});
    pub const endContainer = bridge.accessor(NodeRange.getEndContainer, null, .{});
};
