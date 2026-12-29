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

// https://webaudio.github.io/web-audio-api/#AudioListener
//
// The listener's position and orientation. No panner reads it yet.

const js = @import("../../js/js.zig");
const Page = @import("../../Page.zig");

const AudioParam = @import("AudioParam.zig");
const BaseAudioContext = @import("BaseAudioContext.zig");

const AudioListener = @This();

// Lives in its context's arena; a wrapper keeps the whole context alive.
_context: *BaseAudioContext,
_position_x: *AudioParam,
_position_y: *AudioParam,
_position_z: *AudioParam,
_forward_x: *AudioParam,
_forward_y: *AudioParam,
_forward_z: *AudioParam,
_up_x: *AudioParam,
_up_y: *AudioParam,
_up_z: *AudioParam,

pub fn create(context: *BaseAudioContext) !*AudioListener {
    const self = try context._arena.allocator().create(AudioListener);
    self.* = .{
        ._context = context,
        ._position_x = try AudioParam.init(context, .{ .default = 0 }),
        ._position_y = try AudioParam.init(context, .{ .default = 0 }),
        ._position_z = try AudioParam.init(context, .{ .default = 0 }),
        ._forward_x = try AudioParam.init(context, .{ .default = 0 }),
        ._forward_y = try AudioParam.init(context, .{ .default = 0 }),
        ._forward_z = try AudioParam.init(context, .{ .default = -1 }),
        ._up_x = try AudioParam.init(context, .{ .default = 0 }),
        ._up_y = try AudioParam.init(context, .{ .default = 1 }),
        ._up_z = try AudioParam.init(context, .{ .default = 0 }),
    };
    return self;
}

pub fn acquireRef(self: *AudioListener) void {
    self._context.acquireRef();
}

pub fn releaseRef(self: *AudioListener, page: *Page) void {
    self._context.releaseRef(page);
}

fn param(comptime field: []const u8) js.bridge.Accessor {
    return js.Bridge(AudioListener).accessor(struct {
        fn get(self: *const AudioListener) *AudioParam {
            return @field(self, field);
        }
    }.get, null, .{});
}

// The legacy setters move the params' values now.
fn setPosition(self: *AudioListener, x: f32, y: f32, z: f32) !void {
    try self._position_x.setInitial(x);
    try self._position_y.setInitial(y);
    try self._position_z.setInitial(z);
}

fn setOrientation(self: *AudioListener, x: f32, y: f32, z: f32, x_up: f32, y_up: f32, z_up: f32) !void {
    try self._forward_x.setInitial(x);
    try self._forward_y.setInitial(y);
    try self._forward_z.setInitial(z);
    try self._up_x.setInitial(x_up);
    try self._up_y.setInitial(y_up);
    try self._up_z.setInitial(z_up);
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(AudioListener);

    pub const Meta = struct {
        pub const name = "AudioListener";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const positionX = param("_position_x");
    pub const positionY = param("_position_y");
    pub const positionZ = param("_position_z");
    pub const forwardX = param("_forward_x");
    pub const forwardY = param("_forward_y");
    pub const forwardZ = param("_forward_z");
    pub const upX = param("_up_x");
    pub const upY = param("_up_y");
    pub const upZ = param("_up_z");
    pub const setOrientation = bridge.function(AudioListener.setOrientation, .{});
    pub const setPosition = bridge.function(AudioListener.setPosition, .{});
};
