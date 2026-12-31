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

//! The WebGL objects that carry state (webgl_generated.zig aliases them).
//! Each belongs to the State that created it (`_owner`); using it with
//! another context is an INVALID_OPERATION.

const std = @import("std");

const js = @import("../../../js/js.zig");
const gl = @import("gl.zig");
const glsl = @import("glsl.zig");
const Image = @import("Image.zig");
const State = @import("State.zig");

fn Api(comptime T: type, comptime class_name: []const u8, comptime exposed: bool) type {
    return struct {
        pub const bridge = js.Bridge(T);
        pub const Meta = struct {
            pub const name = class_name;
            pub const no_interface_object = !exposed;
            pub var class_id: bridge.ClassId = undefined;
        };
    };
}

// The IDL's WebGLObject subclasses: JS sees WebGLObject in their prototype
// chain, though no instance holds one (it has no members).
fn ObjectApi(comptime T: type, comptime class_name: []const u8, comptime exposed: bool) type {
    return struct {
        pub const bridge = js.Bridge(T);
        pub const Meta = struct {
            pub const name = class_name;
            pub const no_interface_object = !exposed;
            pub const js_proto = @import("../webgl_generated.zig").WebGLObject.JsApi;
            pub var class_id: bridge.ClassId = undefined;
        };
    };
}

pub const WebGLBuffer = struct {
    _owner: ?*State = null,
    _deleted: bool = false,
    // ARRAY_BUFFER or ELEMENT_ARRAY_BUFFER once bound: WebGL forbids
    // rebinding a buffer to the other kind of target.
    _target: u32 = 0,
    _usage: u32 = gl.STATIC_DRAW,
    _data: []u8 = &.{},

    pub const JsApi = ObjectApi(WebGLBuffer, "WebGLBuffer", true);
};

pub const WebGLShader = struct {
    _owner: ?*State = null,
    _deleted: bool = false,
    _type: u32 = 0,
    _source: []const u8 = "",
    _log: []const u8 = "",
    _compiled: ?*glsl.Shader = null,
    _compile_status: bool = false,
    // Programs it's attached to: a deleted shader lives until detached.
    _attachments: u32 = 0,

    pub const JsApi = ObjectApi(WebGLShader, "WebGLShader", true);
};

pub const WebGLProgram = struct {
    _owner: ?*State = null,
    _deleted: bool = false,
    _vs: ?*WebGLShader = null,
    _fs: ?*WebGLShader = null,
    _bindings: std.ArrayList(glsl.AttribBinding) = .empty,
    // transformFeedbackVaryings', for the next link, and whether the last one
    // captures them to separate buffers.
    _captured: []const []const u8 = &.{},
    _separate: bool = false,
    _captured_separate: bool = false,
    // uniformBlockBinding's, by block.
    _block_bindings: []u32 = &.{},
    _linked: ?*glsl.Program = null,
    _link_status: bool = false,
    _validate_status: bool = false,
    _log: []const u8 = "",
    // Uniform values of the linked program (glsl.Program.uniform_slots).
    _uniforms: []u32 = &.{},
    // Bumped by each successful link: older uniform locations are invalid.
    _generation: u32 = 0,
    // Locations handed out by getUniformLocation, for re-use.
    _locations: std.ArrayList(*WebGLUniformLocation) = .empty,

    pub const JsApi = ObjectApi(WebGLProgram, "WebGLProgram", true);
};

pub const WebGLUniformLocation = struct {
    _program: ?*WebGLProgram = null,
    _generation: u32 = 0,
    _ref: glsl.UniformRef = .{ .index = 0, .element = 0 },

    pub const JsApi = Api(WebGLUniformLocation, "WebGLUniformLocation", true);
};

pub const Sampling = struct {
    min_filter: u32 = gl.NEAREST_MIPMAP_LINEAR,
    mag_filter: u32 = gl.LINEAR,
    wrap_s: u32 = gl.REPEAT,
    wrap_t: u32 = gl.REPEAT,
    wrap_r: u32 = gl.REPEAT,
    min_lod: f32 = -1000,
    max_lod: f32 = 1000,
    compare_mode: u32 = gl.NONE,
    compare_func: u32 = gl.LEQUAL,
    max_anisotropy: f32 = 1,
};

pub const max_levels = 15; // 16384 = 2^14

pub const WebGLTexture = struct {
    _owner: ?*State = null,
    _deleted: bool = false,
    // TEXTURE_2D, TEXTURE_CUBE_MAP, ... once bound.
    _target: u32 = 0,
    // [face][level]; faces > 0 only for cube maps. 3D / 2D-array levels
    // are layered images.
    _images: [6][max_levels]Image = @splat(@splat(.{})),
    _sampling: Sampling = .{},
    _base_level: u32 = 0,
    _max_level: u32 = 1000,
    _immutable: bool = false,
    _immutable_levels: u32 = 0,

    pub const JsApi = ObjectApi(WebGLTexture, "WebGLTexture", true);
};

pub const WebGLRenderbuffer = struct {
    _owner: ?*State = null,
    _deleted: bool = false,
    _bound: bool = false,
    _internal_format: u32 = gl.RGBA4,
    _samples: u32 = 0,
    // A layer per sample.
    _image: Image = .{},

    pub const JsApi = ObjectApi(WebGLRenderbuffer, "WebGLRenderbuffer", true);
};

pub const Attachment = union(enum) {
    none,
    texture: struct { tex: *WebGLTexture, level: u32, face: u32, layer: u32 },
    renderbuffer: *WebGLRenderbuffer,
};

pub const max_color_attachments = 8;

pub const WebGLFramebuffer = struct {
    _owner: ?*State = null,
    _deleted: bool = false,
    _bound: bool = false,
    _color: [max_color_attachments]Attachment = @splat(.none),
    _depth: Attachment = .none,
    _stencil: Attachment = .none,
    // WebGL 1's DEPTH_STENCIL_ATTACHMENT is its own attachment point.
    _depth_stencil: Attachment = .none,
    _draw_buffers: [max_color_attachments]u32 = .{ gl.COLOR_ATTACHMENT0, 0, 0, 0, 0, 0, 0, 0 },
    _read_buffer: u32 = gl.COLOR_ATTACHMENT0,

    pub const JsApi = ObjectApi(WebGLFramebuffer, "WebGLFramebuffer", true);
};

pub const max_vertex_attribs = 16;

pub const VertexAttrib = struct {
    enabled: bool = false,
    size: u32 = 4,
    type: u32 = gl.FLOAT,
    normalized: bool = false,
    integer: bool = false,
    stride: u32 = 0,
    offset: u32 = 0,
    divisor: u32 = 0,
    buffer: ?*WebGLBuffer = null,
};

/// What a vertex array object holds (the default one is in State).
pub const VertexArray = struct {
    attribs: [max_vertex_attribs]VertexAttrib = @splat(.{}),
    element_buffer: ?*WebGLBuffer = null,
};

pub const WebGLVertexArrayObject = struct {
    _owner: ?*State = null,
    _deleted: bool = false,
    _bound: bool = false,
    _vao: VertexArray = .{},

    pub const JsApi = ObjectApi(WebGLVertexArrayObject, "WebGLVertexArrayObject", true);
};

/// OES_vertex_array_object's objects: the same, under another name.
pub const WebGLVertexArrayObjectOES = struct {
    _owner: ?*State = null,
    _deleted: bool = false,
    _bound: bool = false,
    _vao: VertexArray = .{},

    pub const JsApi = ObjectApi(WebGLVertexArrayObjectOES, "WebGLVertexArrayObjectOES", false);
};

/// ANY_SAMPLES_PASSED and the like. The draws are done when they are made,
/// but a result only shows once the page has gone back to its event loop.
pub const WebGLQuery = struct {
    _owner: ?*State = null,
    _deleted: bool = false,
    // The target of the first beginQuery; not a query before it.
    _target: u32 = 0,
    _active: bool = false,
    // The task the query ended in, and State.flushes then.
    _ended_in: u64 = 0,
    _flushes: u64 = 0,
    _available: bool = false,
    _result: u64 = 0,
    // TIME_ELAPSED_EXT's start.
    _started: u64 = 0,

    pub const JsApi = ObjectApi(WebGLQuery, "WebGLQuery", true);
};

/// EXT_disjoint_timer_query's.
pub const WebGLTimerQueryEXT = struct {
    _query: WebGLQuery = .{},

    pub const JsApi = ObjectApi(WebGLTimerQueryEXT, "WebGLTimerQueryEXT", false);
};

pub const WebGLSampler = struct {
    _owner: ?*State = null,
    _deleted: bool = false,
    _sampling: Sampling = .{},

    pub const JsApi = ObjectApi(WebGLSampler, "WebGLSampler", true);
};

pub const WebGLSync = struct {
    _owner: ?*State = null,
    _deleted: bool = false,
    // The task fenceSync was called in: signaled in a later one.
    _made_in: u64 = 0,
    _signaled: bool = false,

    pub const JsApi = ObjectApi(WebGLSync, "WebGLSync", true);
};

pub const max_transform_feedback_buffers = 4;

/// Part of a buffer: bindBufferBase (size 0, all of it) and bindBufferRange.
pub const BufferRange = struct {
    buffer: ?*WebGLBuffer = null,
    offset: u64 = 0,
    size: u64 = 0,

    pub fn bytes(self: BufferRange) []u8 {
        const b = self.buffer orelse return &.{};
        const start: usize = @intCast(@min(self.offset, b._data.len));
        const rest = b._data[start..];
        return if (self.size == 0) rest else rest[0..@intCast(@min(self.size, rest.len))];
    }
};

pub const WebGLTransformFeedback = struct {
    _owner: ?*State = null,
    _deleted: bool = false,
    _bound: bool = false,
    _buffers: [max_transform_feedback_buffers]BufferRange = @splat(.{}),
    _active: bool = false,
    _paused: bool = false,
    _mode: u32 = 0,
    _program: ?*WebGLProgram = null,
    // Vertices written since beginTransformFeedback.
    _written: usize = 0,

    pub const JsApi = ObjectApi(WebGLTransformFeedback, "WebGLTransformFeedback", true);
};

pub const WebGLActiveInfo = struct {
    _size: i32,
    _type: u32,
    _name: []const u8,

    fn getSize(self: *const WebGLActiveInfo) i32 {
        return self._size;
    }
    fn getType(self: *const WebGLActiveInfo) u32 {
        return self._type;
    }
    fn getName(self: *const WebGLActiveInfo) []const u8 {
        return self._name;
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(WebGLActiveInfo);
        pub const Meta = struct {
            pub const name = "WebGLActiveInfo";
            pub var class_id: bridge.ClassId = undefined;
        };
        pub const size = bridge.accessor(WebGLActiveInfo.getSize, null, .{});
        pub const @"type" = bridge.accessor(WebGLActiveInfo.getType, null, .{});
        pub const name = bridge.accessor(WebGLActiveInfo.getName, null, .{});
    };
};
