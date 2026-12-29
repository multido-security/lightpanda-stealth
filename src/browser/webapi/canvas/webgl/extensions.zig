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

//! The extension methods that do something (webgl_generated.zig makes the
//! others no-ops). An extension object's `_ctx` is its context's State.
//! Also: vertex array objects, shared by WebGL 2 and OES_vertex_array_object.

const std = @import("std");
const limits = @import("limits.zig");

const gl = @import("gl.zig");
const gen = @import("../webgl_generated.zig");
const raster = @import("raster.zig");
const texture = @import("texture.zig");
const objects = @import("objects.zig");
const State = @import("State.zig");

fn state(ext: anytype) ?*State {
    const ptr = ext._ctx orelse return null;
    return @ptrCast(@alignCast(ptr));
}

/// What getExtension turns on, by extension name.
pub fn enable(s: *State, name: []const u8) void {
    const map = .{
        .{ "EXT_blend_minmax", "blend_minmax" },
        .{ "OES_element_index_uint", "element_index_uint" },
        .{ "OES_texture_float", "texture_float" },
        .{ "OES_texture_half_float", "texture_half_float" },
        .{ "OES_texture_float_linear", "texture_float_linear" },
        .{ "OES_texture_half_float_linear", "texture_half_float_linear" },
        .{ "EXT_color_buffer_float", "color_buffer_float" },
        .{ "WEBGL_color_buffer_float", "color_buffer_float" },
        .{ "EXT_color_buffer_half_float", "color_buffer_half_float" },
        .{ "OES_standard_derivatives", "standard_derivatives" },
        .{ "EXT_frag_depth", "frag_depth" },
        .{ "EXT_shader_texture_lod", "shader_texture_lod" },
        .{ "WEBGL_draw_buffers", "draw_buffers" },
        .{ "WEBGL_depth_texture", "depth_texture" },
        .{ "EXT_sRGB", "srgb" },
        .{ "EXT_texture_norm16", "texture_norm16" },
        .{ "EXT_float_blend", "float_blend" },
    };
    inline for (map) |entry| {
        if (std.mem.eql(u8, entry[0], name)) @field(s.ext, entry[1]) = true;
    }
    const formats = limits.compressedFormats(name);
    if (formats.len == 0) return;
    const listed = s.compressed_formats[0..s.compressed_format_count];
    if (std.mem.indexOfScalar(u32, listed, formats[0]) != null) return;
    @memcpy(s.compressed_formats[s.compressed_format_count..][0..formats.len], formats);
    s.compressed_format_count += @intCast(formats.len);
}

// == Vertex array objects ==

pub fn createVertexArray(s: *State, comptime T: type) !*T {
    return s.factory.create(T{ ._owner = s });
}

pub fn deleteVertexArray(s: *State, vao: anytype) void {
    const v = vao orelse return;
    if (!s.owns(v) or v._deleted) return;
    v._deleted = true;
    s.unbindVertexArray(&v._vao);
}

pub fn isVertexArray(s: *State, vao: anytype) bool {
    const v = vao orelse return false;
    return v._owner == s and !v._deleted and v._bound;
}

pub fn bindVertexArray(s: *State, vao: anytype) void {
    const v = vao orelse return s.bindVertexArray(null, null);
    if (!s.ownsAlive(v)) return;
    v._bound = true;
    s.bindVertexArray(v, &v._vao);
}

pub const OES_vertex_array_object = struct {
    const Ext = gen.OES_vertex_array_object;
    const VAO = objects.WebGLVertexArrayObjectOES;

    pub fn createVertexArrayOES(ext: *Ext) !?*VAO {
        const s = state(ext) orelse return null;
        return try createVertexArray(s, VAO);
    }

    pub fn deleteVertexArrayOES(ext: *Ext, vao: ?*VAO) void {
        const s = state(ext) orelse return;
        deleteVertexArray(s, vao);
    }

    pub fn isVertexArrayOES(ext: *Ext, vao: ?*VAO) bool {
        const s = state(ext) orelse return false;
        return isVertexArray(s, vao);
    }

    pub fn bindVertexArrayOES(ext: *Ext, vao: ?*VAO) void {
        const s = state(ext) orelse return;
        bindVertexArray(s, vao);
    }
};

pub const ANGLE_instanced_arrays = struct {
    const Ext = gen.ANGLE_instanced_arrays;

    pub fn drawArraysInstancedANGLE(ext: *Ext, mode: u32, first: i32, count: i32, primcount: i32) !void {
        const s = state(ext) orelse return;
        try raster.drawArrays(s, mode, first, count, primcount);
    }

    pub fn drawElementsInstancedANGLE(ext: *Ext, mode: u32, count: i32, type_: u32, offset: i64, primcount: i32) !void {
        const s = state(ext) orelse return;
        try raster.drawElements(s, mode, count, type_, offset, primcount);
    }

    pub fn vertexAttribDivisorANGLE(ext: *Ext, index: u32, divisor: u32) void {
        const s = state(ext) orelse return;
        s.vertexAttribDivisor(index, divisor);
    }
};

// Chrome's profiles on the GPUs Fingerprint.zig names: low dynamic range
// only.
pub const WEBGL_compressed_texture_astc = struct {
    pub fn getSupportedProfiles(_: *gen.WEBGL_compressed_texture_astc) []const []const u8 {
        return &.{"ldr"};
    }
};

pub const WEBGL_lose_context = struct {
    /// The context is lost at once (State.lose). Chrome also dispatches
    /// webglcontextlost on a task; Turnstile, which calls this, adds no
    /// listener for it, and it isn't sent here.
    pub fn loseContext(ext: *gen.WEBGL_lose_context) void {
        const s = state(ext) orelse return;
        s.lose();
    }

    /// Chrome restores only after a webglcontextlost listener called
    /// preventDefault, which can't happen here: as in Chrome without one,
    /// lost or not, an INVALID_OPERATION.
    pub fn restoreContext(ext: *gen.WEBGL_lose_context) void {
        const s = state(ext) orelse return;
        s.setError(gl.INVALID_OPERATION);
    }
};

pub const WEBGL_draw_buffers = struct {
    const Ext = gen.WEBGL_draw_buffers;

    pub fn drawBuffersWEBGL(ext: *Ext, buffers: []const u32) void {
        const s = state(ext) orelse return;
        texture.drawBuffers(s, buffers);
    }
};
