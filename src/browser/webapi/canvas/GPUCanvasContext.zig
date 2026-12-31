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
const Owner = @import("webgl_impl.zig").Owner;

const Execution = js.Execution;

/// https://developer.mozilla.org/en-US/docs/Web/API/GPUCanvasContext
/// getContext("webgpu"). There is no GPU adapter, so no device to configure
/// it with, and it stays unconfigured, as in a Chrome without WebGPU.
const GPUCanvasContext = @This();

_canvas: Owner,

fn getCanvas(self: *const GPUCanvasContext) Owner {
    return self._canvas;
}

fn configure(_: *GPUCanvasContext, configuration: js.Value, exec: *Execution) !void {
    if (!configuration.isNullOrUndefined()) {
        if (!configuration.isObject()) {
            return exec.js.fail(error.TypeError, "Failed to execute 'configure' on 'GPUCanvasContext': The provided value is not of type 'GPUCanvasConfiguration'.", .{});
        }
        const device = try configuration.toObject().get("device");
        if (!device.isUndefined()) {
            return exec.js.fail(error.TypeError, "Failed to execute 'configure' on 'GPUCanvasContext': Failed to read the 'device' property from 'GPUCanvasConfiguration': Failed to convert value to 'GPUDevice'.", .{});
        }
    }
    return exec.js.fail(error.TypeError, "Failed to execute 'configure' on 'GPUCanvasContext': Failed to read the 'device' property from 'GPUCanvasConfiguration': Required member is undefined.", .{});
}

fn unconfigure(_: *GPUCanvasContext) void {}

fn getConfiguration(_: *const GPUCanvasContext) ?js.Value {
    return null;
}

fn getCurrentTexture(_: *GPUCanvasContext, exec: *Execution) !js.Value {
    return exec.js.fail(error.InvalidStateError, "Failed to execute 'getCurrentTexture' on 'GPUCanvasContext': context is not configured", .{});
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(GPUCanvasContext);

    pub const Meta = struct {
        pub const name = "GPUCanvasContext";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const canvas = bridge.accessor(GPUCanvasContext.getCanvas, null, .{});
    pub const configure = bridge.function(GPUCanvasContext.configure, .{});
    pub const getConfiguration = bridge.function(GPUCanvasContext.getConfiguration, .{});
    pub const getCurrentTexture = bridge.function(GPUCanvasContext.getCurrentTexture, .{});
    pub const unconfigure = bridge.function(GPUCanvasContext.unconfigure, .{});
};
