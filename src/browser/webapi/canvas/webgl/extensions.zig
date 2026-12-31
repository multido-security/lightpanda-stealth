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
const waits = @import("waits.zig");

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
        .{ "WEBGL_debug_renderer_info", "debug_renderer_info" },
        .{ "EXT_texture_filter_anisotropic", "texture_filter_anisotropic" },
        .{ "EXT_clip_control", "clip_control" },
        .{ "EXT_depth_clamp", "depth_clamp" },
        .{ "EXT_polygon_offset_clamp", "polygon_offset_clamp" },
        .{ "WEBGL_clip_cull_distance", "clip_cull_distance" },
        .{ "OES_shader_multisample_interpolation", "multisample_interpolation" },
        .{ "EXT_disjoint_timer_query", "disjoint_timer_query" },
        .{ "EXT_disjoint_timer_query_webgl2", "disjoint_timer_query" },
        .{ "WEBGL_blend_func_extended", "blend_func_extended" },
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

pub const EXT_clip_control = struct {
    pub fn clipControlEXT(ext: *gen.EXT_clip_control, origin: u32, depth: u32) void {
        const s = state(ext) orelse return;
        if (origin != gl.LOWER_LEFT_EXT and origin != gl.UPPER_LEFT_EXT) return s.setError(gl.INVALID_ENUM);
        if (depth != gl.NEGATIVE_ONE_TO_ONE_EXT and depth != gl.ZERO_TO_ONE_EXT) return s.setError(gl.INVALID_ENUM);
        s.clip_origin = origin;
        s.clip_depth_mode = depth;
    }
};

pub const EXT_polygon_offset_clamp = struct {
    pub fn polygonOffsetClampEXT(ext: *gen.EXT_polygon_offset_clamp, factor: f32, units: f32, clamp: f32) void {
        const s = state(ext) orelse return;
        s.polygon_offset_factor = factor;
        s.polygon_offset_units = units;
        s.polygon_offset_clamp = clamp;
    }
};

pub const EXT_disjoint_timer_query = struct {
    const Ext = gen.EXT_disjoint_timer_query;
    const Query = objects.WebGLTimerQueryEXT;

    pub fn createQueryEXT(ext: *Ext) !?*Query {
        const s = state(ext) orelse return null;
        return try s.factory.create(Query{ ._query = .{ ._owner = s } });
    }

    pub fn deleteQueryEXT(ext: *Ext, query: ?*Query) void {
        const q = query orelse return;
        waits.deleteQuery(state(ext) orelse return, &q._query);
    }

    pub fn isQueryEXT(ext: *Ext, query: ?*Query) bool {
        const q = query orelse return false;
        return waits.isQuery(state(ext) orelse return false, &q._query);
    }

    pub fn beginQueryEXT(ext: *Ext, target: u32, q: *Query) void {
        const s = state(ext) orelse return;
        if (target != gl.TIME_ELAPSED_EXT) return s.setError(gl.INVALID_ENUM);
        waits.beginQuery(s, target, &q._query);
    }

    pub fn endQueryEXT(ext: *Ext, target: u32) void {
        const s = state(ext) orelse return;
        if (target != gl.TIME_ELAPSED_EXT) return s.setError(gl.INVALID_ENUM);
        waits.endQuery(s, target);
    }

    pub fn queryCounterEXT(ext: *Ext, q: *Query, target: u32) void {
        waits.queryCounter(state(ext) orelse return, &q._query, target);
    }

    pub const Result = union(enum) { query: *Query, int: i64 };

    pub fn getQueryEXT(ext: *Ext, target: u32, pname: u32) ?Result {
        const s = state(ext) orelse return null;
        if (pname == gl.QUERY_COUNTER_BITS_EXT) return .{ .int = waits.counterBits(s, target) orelse return null };
        if (target != gl.TIME_ELAPSED_EXT) {
            s.setError(gl.INVALID_ENUM);
            return null;
        }
        const q = waits.getQuery(s, target, pname) orelse return null;
        return .{ .query = @fieldParentPtr("_query", q) };
    }

    pub const Value = union(enum) { int: i64, bool: bool };

    pub fn getQueryObjectEXT(ext: *Ext, q: *Query, pname: u32) ?Value {
        return switch (waits.getQueryParameter(state(ext) orelse return null, &q._query, pname) orelse return null) {
            .int => |i| .{ .int = i },
            .bool => |b| .{ .bool = b },
        };
    }
};

pub const EXT_disjoint_timer_query_webgl2 = struct {
    pub fn queryCounterEXT(ext: *gen.EXT_disjoint_timer_query_webgl2, q: *objects.WebGLQuery, target: u32) void {
        waits.queryCounter(state(ext) orelse return, q, target);
    }
};

pub const WEBGL_multi_draw = struct {
    const Ext = gen.WEBGL_multi_draw;

    /// `n` values of a list from `offset` on, null (with an error) if it
    /// hasn't got them.
    fn part(s: *State, list: []const i32, offset: u32, n: i32) ?[]const i32 {
        const count: usize = @intCast(n);
        if (offset > list.len or list.len - offset < count) {
            s.setError(gl.INVALID_OPERATION);
            return null;
        }
        return list[offset..][0..count];
    }

    fn valid(s: *State, draws: i32) bool {
        if (draws < 0) s.setError(gl.INVALID_VALUE);
        return draws >= 0 and !s.lost;
    }

    pub fn multiDrawArraysWEBGL(ext: *Ext, mode: u32, firsts: []const i32, firsts_offset: u32, counts: []const i32, counts_offset: u32, draws: i32) !void {
        const s = state(ext) orelse return;
        if (!valid(s, draws)) return;
        const f = part(s, firsts, firsts_offset, draws) orelse return;
        const c = part(s, counts, counts_offset, draws) orelse return;
        for (f, c) |first, count| try raster.drawArrays(s, mode, first, count, 1);
    }

    pub fn multiDrawArraysInstancedWEBGL(ext: *Ext, mode: u32, firsts: []const i32, firsts_offset: u32, counts: []const i32, counts_offset: u32, instances: []const i32, instances_offset: u32, draws: i32) !void {
        const s = state(ext) orelse return;
        if (!valid(s, draws)) return;
        const f = part(s, firsts, firsts_offset, draws) orelse return;
        const c = part(s, counts, counts_offset, draws) orelse return;
        const n = part(s, instances, instances_offset, draws) orelse return;
        for (f, c, n) |first, count, times| try raster.drawArrays(s, mode, first, count, times);
    }

    pub fn multiDrawElementsWEBGL(ext: *Ext, mode: u32, counts: []const i32, counts_offset: u32, type_: u32, offsets: []const i32, offsets_offset: u32, draws: i32) !void {
        const s = state(ext) orelse return;
        if (!valid(s, draws)) return;
        const c = part(s, counts, counts_offset, draws) orelse return;
        const o = part(s, offsets, offsets_offset, draws) orelse return;
        for (c, o) |count, offset| try raster.drawElements(s, mode, count, type_, offset, 1);
    }

    pub fn multiDrawElementsInstancedWEBGL(ext: *Ext, mode: u32, counts: []const i32, counts_offset: u32, type_: u32, offsets: []const i32, offsets_offset: u32, instances: []const i32, instances_offset: u32, draws: i32) !void {
        const s = state(ext) orelse return;
        if (!valid(s, draws)) return;
        const c = part(s, counts, counts_offset, draws) orelse return;
        const o = part(s, offsets, offsets_offset, draws) orelse return;
        const n = part(s, instances, instances_offset, draws) orelse return;
        for (c, o, n) |count, offset, times| try raster.drawElements(s, mode, count, type_, offset, times);
    }
};
