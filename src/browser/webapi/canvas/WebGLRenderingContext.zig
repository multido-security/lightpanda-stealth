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

//! A WebGL 1 context rendered in software, see webgl_impl.zig and webgl/.

const Canvas = @import("../element/html/Canvas.zig");
const gen = @import("webgl_generated.zig");
const impl = @import("webgl_impl.zig");
const State = @import("webgl/State.zig");

pub fn registerTypes() []const type {
    return &.{ WebGLRenderingContext, impl.WebGLShaderPrecisionFormat };
}

const WebGLRenderingContext = @This();

_canvas: impl.Owner,
// getExtension's objects, by index in gen.webgl1_extensions.
_extensions: [gen.webgl1_extensions.len]?*anyopaque = @splat(null),
// The GL state and drawing buffer, set up on first use.
_gl: State = .{},

const C = impl.Common(WebGLRenderingContext, 1);

/// getContext's options (WebGLContextAttributes), before first use.
pub const setAttributes = C.setAttributes;
/// The drawing buffer as top-down, unpremultiplied RGBA8.
pub const drawingBuffer = C.drawingBuffer;

pub const JsApi = gen.WebGLRenderingContextApi(WebGLRenderingContext, C);

const testing = @import("../../../testing.zig");
test "WebApi: WebGL" {
    try testing.htmlRunner("canvas/webgl.html", .{});
}

test "WebApi: WebGL rendering" {
    try testing.htmlRunner("canvas/webgl_render.html", .{});
}

test "WebApi: WebGL state" {
    try testing.htmlRunner("canvas/webgl_state.html", .{});
}
