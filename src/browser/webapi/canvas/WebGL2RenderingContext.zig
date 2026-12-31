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

//! A WebGL 2 context rendered in software, see webgl_impl.zig and webgl/.

const Canvas = @import("../element/html/Canvas.zig");
const gen = @import("webgl_generated.zig");
const impl = @import("webgl_impl.zig");
const State = @import("webgl/State.zig");

pub fn registerTypes() []const type {
    return &.{WebGL2RenderingContext};
}

const WebGL2RenderingContext = @This();

_canvas: impl.Owner,
// getExtension's objects, by index in gen.webgl2_extensions.
_extensions: [gen.webgl2_extensions.len]?*anyopaque = @splat(null),
// The GL state and drawing buffer, set up on first use.
_gl: State = .{},

const C = impl.Common(WebGL2RenderingContext, 2);

/// getContext's options (WebGLContextAttributes), before first use.
pub const setAttributes = C.setAttributes;
/// What the canvas shows, for whoever draws or encodes it.
pub const bitmap = C.bitmap;

pub const JsApi = gen.WebGL2RenderingContextApi(WebGL2RenderingContext, C);

const testing = @import("../../../testing.zig");
test "WebApi: WebGL2 rendering" {
    try testing.htmlRunner("canvas/webgl2_render.html", .{});
}

test "WebApi: WebGL 2 objects and multisampling" {
    try testing.htmlRunner("canvas/webgl2_features.html", .{});
}
