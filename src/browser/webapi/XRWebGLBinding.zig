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

const js = @import("../js/js.zig");

// https://immersive-web.github.io/layers/#XRWebGLBindingtype
//
// Binds an XRSession to a WebGL context. No XR device is ever available, so
// there is no session to construct one with.
const XRWebGLBinding = @This();

_pad: bool = false,

pub fn init(_: js.Value, _: js.Value, exec: *const js.Execution) !*XRWebGLBinding {
    return exec.js.local.?.typeError("Failed to construct 'XRWebGLBinding': parameter 1 is not of type 'XRSession'.");
}

fn getNativeProjectionScaleFactor(_: *const XRWebGLBinding) f64 {
    return 1;
}

fn getUsesDepthValues(_: *const XRWebGLBinding) bool {
    return false;
}

fn unsupported(_: *const XRWebGLBinding, _: ?js.Value) !void {
    return error.InvalidStateError;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(XRWebGLBinding);

    pub const Meta = struct {
        pub const name = "XRWebGLBinding";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const constructor = bridge.constructor(XRWebGLBinding.init, .{});

    pub const nativeProjectionScaleFactor = bridge.accessor(XRWebGLBinding.getNativeProjectionScaleFactor, null, .{});
    pub const usesDepthValues = bridge.accessor(XRWebGLBinding.getUsesDepthValues, null, .{});
    pub const createCubeLayer = bridge.function(XRWebGLBinding.unsupported, .{ .length = 1 });
    pub const createCylinderLayer = bridge.function(XRWebGLBinding.unsupported, .{ .length = 1 });
    pub const createEquirectLayer = bridge.function(XRWebGLBinding.unsupported, .{ .length = 1 });
    pub const createProjectionLayer = bridge.function(XRWebGLBinding.unsupported, .{});
    pub const createQuadLayer = bridge.function(XRWebGLBinding.unsupported, .{ .length = 1 });
    pub const getSubImage = bridge.function(XRWebGLBinding.unsupported, .{ .length = 2 });
    pub const getViewSubImage = bridge.function(XRWebGLBinding.unsupported, .{ .length = 2 });
    pub const getCameraImage = bridge.function(XRWebGLBinding.unsupported, .{ .length = 1 });
    pub const getDepthInformation = bridge.function(XRWebGLBinding.unsupported, .{ .length = 1 });
    pub const getReflectionCubeMap = bridge.function(XRWebGLBinding.unsupported, .{ .length = 1 });
};
