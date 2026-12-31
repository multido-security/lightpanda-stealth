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

//! Shaders, programs and uniforms. Compiling and linking are glsl.zig's.

const std = @import("std");

const gl = @import("gl.zig");
const glsl = @import("glsl.zig");
const State = @import("State.zig");
const objects = @import("objects.zig");
const feedback = @import("feedback.zig");
const limits = @import("limits.zig");

const WebGLShader = objects.WebGLShader;
const WebGLProgram = objects.WebGLProgram;
const WebGLUniformLocation = objects.WebGLUniformLocation;
const WebGLActiveInfo = objects.WebGLActiveInfo;

// == Shaders ==

pub fn createShader(s: *State, type_: u32) !?*WebGLShader {
    if (type_ != gl.VERTEX_SHADER and type_ != gl.FRAGMENT_SHADER) {
        s.setError(gl.INVALID_ENUM);
        return null;
    }
    return try s.factory.create(WebGLShader{ ._owner = s, ._type = type_ });
}

/// A program or shader argument: another context's is an INVALID_OPERATION,
/// a deleted one an INVALID_VALUE (as Blink reports them).
fn usable(s: *State, object: anytype) bool {
    if (object._owner != s) {
        s.setError(gl.INVALID_OPERATION);
        return false;
    }
    if (object._deleted) {
        s.setError(gl.INVALID_VALUE);
        return false;
    }
    return true;
}

pub fn shaderSource(s: *State, shader: *WebGLShader, source: []const u8) !void {
    if (!usable(s, shader)) return;
    const copy = try s.gpa.dupe(u8, source);
    s.gpa.free(shader._source);
    shader._source = copy;
}

fn options(s: *const State) glsl.Options {
    return .{
        .webgl2 = s.isWebGL2(),
        .max_draw_buffers = if (s.isWebGL2() or s.ext.draw_buffers) objects.max_color_attachments else 1,
        .derivatives = s.ext.standard_derivatives,
        .frag_depth = s.ext.frag_depth,
        .shader_texture_lod = s.ext.shader_texture_lod,
        .draw_buffers = s.ext.draw_buffers,
    };
}

pub fn compileShader(s: *State, shader: *WebGLShader) !void {
    if (!usable(s, shader)) return;
    const stage: glsl.Stage = if (shader._type == gl.VERTEX_SHADER) .vertex else .fragment;
    const result = try glsl.compile(s.gpa, stage, shader._source, options(s));
    if (shader._compiled) |old| old.deinit();
    s.gpa.free(shader._log);
    shader._compiled = result.shader;
    shader._log = result.log;
    shader._compile_status = result.shader != null;
}

pub const ShaderParameter = union(enum) { int: i64, bool: bool };

pub fn getShaderParameter(s: *State, shader: *WebGLShader, pname: u32) ?ShaderParameter {
    if (shader._owner != s) {
        s.setError(gl.INVALID_OPERATION);
        return null;
    }
    return switch (pname) {
        gl.SHADER_TYPE => .{ .int = shader._type },
        gl.DELETE_STATUS => .{ .bool = shader._deleted },
        gl.COMPILE_STATUS => .{ .bool = shader._compile_status },
        else => {
            s.setError(gl.INVALID_ENUM);
            return null;
        },
    };
}

pub fn getShaderInfoLog(s: *State, shader: *WebGLShader) ?[]const u8 {
    if (!usable(s, shader)) return null;
    return shader._log;
}

pub fn getShaderSource(s: *State, shader: *WebGLShader) ?[]const u8 {
    if (!usable(s, shader)) return null;
    return shader._source;
}

pub fn deleteShader(s: *State, shader: ?*WebGLShader) void {
    const sh = shader orelse return;
    if (!s.owns(sh) or sh._deleted) return;
    sh._deleted = true;
}

pub fn isShader(s: *State, shader: ?*WebGLShader) bool {
    const sh = shader orelse return false;
    if (sh._owner != s) return false;
    // A deleted shader lives while a program holds it.
    return !sh._deleted or sh._attachments > 0;
}

// == Programs ==

pub fn createProgram(s: *State) !*WebGLProgram {
    return s.factory.create(WebGLProgram{ ._owner = s });
}

pub fn deleteProgram(s: *State, program: ?*WebGLProgram) void {
    const p = program orelse return;
    if (!s.owns(p) or p._deleted) return;
    p._deleted = true;
    // The current program stays in use until another replaces it.
    if (s.program != p) release(s, p);
}

/// Frees a deleted program's resources (once it's no longer current).
fn release(s: *State, p: *WebGLProgram) void {
    for ([_]?*WebGLShader{ p._vs, p._fs }) |maybe| {
        const sh = maybe orelse continue;
        sh._attachments -|= 1;
    }
    p._vs = null;
    p._fs = null;
    _ = s;
}

pub fn isProgram(s: *State, program: ?*WebGLProgram) bool {
    const p = program orelse return false;
    if (p._owner != s) return false;
    return !p._deleted or s.program == p;
}

pub fn attachShader(s: *State, program: *WebGLProgram, shader: *WebGLShader) void {
    if (!usable(s, program) or !usable(s, shader)) return;
    const slot = if (shader._type == gl.VERTEX_SHADER) &program._vs else &program._fs;
    if (slot.* != null) return s.setError(gl.INVALID_OPERATION);
    slot.* = shader;
    shader._attachments += 1;
}

pub fn detachShader(s: *State, program: *WebGLProgram, shader: *WebGLShader) void {
    if (!usable(s, program)) return;
    if (shader._owner != s) return s.setError(gl.INVALID_OPERATION);
    const slot = if (shader._type == gl.VERTEX_SHADER) &program._vs else &program._fs;
    if (slot.* != shader) return s.setError(gl.INVALID_OPERATION);
    slot.* = null;
    shader._attachments -|= 1;
}

pub fn getAttachedShaders(s: *State, program: *WebGLProgram) ?[2]?*WebGLShader {
    if (!usable(s, program)) return null;
    return .{ program._vs, program._fs };
}

fn reservedName(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "webgl_") or std.mem.startsWith(u8, name, "_webgl_");
}

pub fn bindAttribLocation(s: *State, program: *WebGLProgram, index: u32, name: []const u8) !void {
    if (!usable(s, program)) return;
    if (index >= objects.max_vertex_attribs) return s.setError(gl.INVALID_VALUE);
    if (name.len > 256) return s.setError(gl.INVALID_VALUE);
    if (reservedName(name)) return s.setError(gl.INVALID_OPERATION);
    for (program._bindings.items) |*b| {
        if (std.mem.eql(u8, b.name, name)) {
            b.location = index;
            return;
        }
    }
    try program._bindings.append(s.gpa, .{ .name = try s.gpa.dupe(u8, name), .location = index });
}

/// Chrome's (ANGLE's) log when the attached shaders can't be linked at all.
fn linkPrecheck(vs: ?*WebGLShader, fs: ?*WebGLShader) ?[]const u8 {
    if (vs) |v| if (v._compiled == null) return "Vertex shader is not compiled.\n";
    if (fs) |f| if (f._compiled == null) return "Fragment shader is not compiled.\n";
    if (vs == null and fs == null) return "No compiled shaders.\n";
    if (vs == null or fs == null) return "The program must contain objects to form both a vertex and fragment shader.\n";
    return null;
}

pub fn linkProgram(s: *State, program: *WebGLProgram) !void {
    if (!usable(s, program)) return;
    if (feedback.uses(s, program)) return s.setError(gl.INVALID_OPERATION);
    if (program._linked) |old| old.deinit();
    program._linked = null;
    program._link_status = false;
    s.gpa.free(program._log);
    program._log = "";

    const vs = program._vs;
    const fs = program._fs;
    if (linkPrecheck(vs, fs)) |log| {
        program._log = try s.gpa.dupe(u8, log);
        return;
    }
    const result = try glsl.link(s.gpa, vs.?._compiled.?, fs.?._compiled.?, .{
        .bindings = program._bindings.items,
        .max_vertex_attribs = objects.max_vertex_attribs,
        .captured = program._captured,
        .separate = program._separate,
    });
    program._log = result.log;
    const linked = result.program orelse return;
    program._linked = linked;
    program._link_status = true;
    program._generation +%= 1;
    s.gpa.free(program._uniforms);
    program._uniforms = &.{};
    const uniforms = try s.gpa.alloc(u32, linked.uniform_slots);
    @memset(uniforms, 0);
    program._uniforms = uniforms;
    program._captured_separate = program._separate;
    s.gpa.free(program._block_bindings);
    program._block_bindings = &.{};
    program._block_bindings = try s.gpa.alloc(u32, linked.blocks.len);
    @memset(program._block_bindings, 0);
}

// == Transform feedback ==

pub fn transformFeedbackVaryings(s: *State, program: *WebGLProgram, names: []const []const u8, mode: u32) !void {
    if (!usable(s, program)) return;
    if (mode != gl.INTERLEAVED_ATTRIBS and mode != gl.SEPARATE_ATTRIBS) return s.setError(gl.INVALID_ENUM);
    if (mode == gl.SEPARATE_ATTRIBS and names.len > objects.max_transform_feedback_buffers) return s.setError(gl.INVALID_VALUE);
    const copy = try s.gpa.alloc([]const u8, names.len);
    for (copy, names) |*c, name| c.* = try s.gpa.dupe(u8, name);
    for (program._captured) |name| s.gpa.free(name);
    s.gpa.free(program._captured);
    program._captured = copy;
    program._separate = mode == gl.SEPARATE_ATTRIBS;
}

pub fn getTransformFeedbackVarying(s: *State, program: *WebGLProgram, index: u32) !?*WebGLActiveInfo {
    const linked = linkedProgram(s, program) orelse return null;
    if (index >= linked.captured.len) {
        s.setError(gl.INVALID_VALUE);
        return null;
    }
    const c = linked.captured[index];
    return try s.factory.create(WebGLActiveInfo{ ._size = 1, ._type = c.type.glEnum(), ._name = c.name });
}

// == Uniform blocks ==

pub fn getUniformBlockIndex(s: *State, program: *WebGLProgram, name: []const u8) u32 {
    if (!usable(s, program)) return gl.INVALID_INDEX;
    const linked = program._linked orelse return gl.INVALID_INDEX;
    for (linked.blocks, 0..) |b, i| {
        if (std.mem.eql(u8, b.name, name)) return @intCast(i);
    }
    return gl.INVALID_INDEX;
}

fn block(s: *State, program: *WebGLProgram, index: u32) ?*const glsl.Block {
    if (!usable(s, program)) return null;
    const blocks = if (program._linked) |l| l.blocks else &.{};
    if (index >= blocks.len) {
        s.setError(gl.INVALID_VALUE);
        return null;
    }
    return &blocks[index];
}

pub fn getActiveUniformBlockName(s: *State, program: *WebGLProgram, index: u32) ?[]const u8 {
    return (block(s, program, index) orelse return null).name;
}

pub fn uniformBlockBinding(s: *State, program: *WebGLProgram, index: u32, binding: u32) void {
    _ = block(s, program, index) orelse return;
    if (binding >= s.uniform_bindings.len) return s.setError(gl.INVALID_VALUE);
    program._block_bindings[index] = binding;
}

pub const BlockParameter = union(enum) { int: i64, bool: bool, indices: []const u32 };

pub fn getActiveUniformBlockParameter(s: *State, allocator: std.mem.Allocator, program: *WebGLProgram, index: u32, pname: u32) !?BlockParameter {
    const b = block(s, program, index) orelse return null;
    switch (pname) {
        gl.UNIFORM_BLOCK_BINDING => return .{ .int = program._block_bindings[index] },
        gl.UNIFORM_BLOCK_DATA_SIZE => return .{ .int = std.mem.alignForward(u32, b.size, limits.current.uniform_block_size_alignment) },
        gl.UNIFORM_BLOCK_ACTIVE_UNIFORMS => return .{ .int = b.uniform_count },
        gl.UNIFORM_BLOCK_ACTIVE_UNIFORM_INDICES => {
            const out = try allocator.alloc(u32, b.uniform_count);
            for (out, 0..) |*o, i| o.* = b.first_uniform + @as(u32, @intCast(i));
            return .{ .indices = out };
        },
        gl.UNIFORM_BLOCK_REFERENCED_BY_VERTEX_SHADER => return .{ .bool = b.in_vertex },
        gl.UNIFORM_BLOCK_REFERENCED_BY_FRAGMENT_SHADER => return .{ .bool = b.in_fragment },
        else => {
            s.setError(gl.INVALID_ENUM);
            return null;
        },
    }
}

pub fn getUniformIndices(s: *State, allocator: std.mem.Allocator, program: *WebGLProgram, names: []const []const u8) !?[]const u32 {
    if (!usable(s, program)) return null;
    const uniforms = if (program._linked) |l| l.uniforms else &.{};
    const out = try allocator.alloc(u32, names.len);
    for (out, names) |*o, name| {
        o.* = gl.INVALID_INDEX;
        for (uniforms, 0..) |u, i| {
            const bare = if (u.array_len > 0 and std.mem.endsWith(u8, name, "[0]")) name[0 .. name.len - 3] else name;
            if (std.mem.eql(u8, u.name, bare)) o.* = @intCast(i);
        }
    }
    return out;
}

pub const UniformProperties = union(enum) { ints: []const i64, bools: []const bool };

pub fn getActiveUniforms(s: *State, allocator: std.mem.Allocator, program: *WebGLProgram, indices: []const u32, pname: u32) !?UniformProperties {
    if (!usable(s, program)) return null;
    switch (pname) {
        gl.UNIFORM_TYPE, gl.UNIFORM_SIZE, gl.UNIFORM_BLOCK_INDEX, gl.UNIFORM_OFFSET, gl.UNIFORM_ARRAY_STRIDE, gl.UNIFORM_MATRIX_STRIDE, gl.UNIFORM_IS_ROW_MAJOR => {},
        else => {
            s.setError(gl.INVALID_ENUM);
            return null;
        },
    }
    const uniforms = if (program._linked) |l| l.uniforms else &.{};
    for (indices) |i| if (i >= uniforms.len) {
        s.setError(gl.INVALID_VALUE);
        return null;
    };
    if (pname == gl.UNIFORM_IS_ROW_MAJOR) {
        const out = try allocator.alloc(bool, indices.len);
        for (out, indices) |*o, i| o.* = if (uniforms[i].member) |m| m.row_major else false;
        return .{ .bools = out };
    }
    const out = try allocator.alloc(i64, indices.len);
    for (out, indices) |*o, i| {
        const u = uniforms[i];
        o.* = switch (pname) {
            gl.UNIFORM_TYPE => u.type.glEnum(),
            gl.UNIFORM_SIZE => @max(u.array_len, 1),
            else => if (u.member) |m| switch (pname) {
                gl.UNIFORM_BLOCK_INDEX => m.block,
                gl.UNIFORM_OFFSET => m.offset,
                gl.UNIFORM_ARRAY_STRIDE => m.array_stride,
                else => m.matrix_stride,
            } else -1,
        };
    }
    return .{ .ints = out };
}

pub fn useProgram(s: *State, program: ?*WebGLProgram) void {
    const f = s.feedback();
    if (f._active and !f._paused) return s.setError(gl.INVALID_OPERATION);
    if (program) |p| {
        if (!s.ownsAlive(p)) return;
        if (!p._link_status) return s.setError(gl.INVALID_OPERATION);
    }
    const old = s.program;
    s.program = program;
    if (old) |o| {
        if (o != program and o._deleted) release(s, o);
    }
}

pub fn validateProgram(s: *State, program: *WebGLProgram) void {
    if (!usable(s, program)) return;
    program._validate_status = program._link_status;
}

pub fn getProgramParameter(s: *State, program: *WebGLProgram, pname: u32) ?ShaderParameter {
    if (program._owner != s) {
        s.setError(gl.INVALID_OPERATION);
        return null;
    }
    const linked = program._linked;
    switch (pname) {
        gl.DELETE_STATUS => return .{ .bool = program._deleted },
        gl.LINK_STATUS => return .{ .bool = program._link_status },
        gl.VALIDATE_STATUS => return .{ .bool = program._validate_status },
        gl.ATTACHED_SHADERS => return .{ .int = @as(i64, @intFromBool(program._vs != null)) + @intFromBool(program._fs != null) },
        gl.ACTIVE_ATTRIBUTES => return .{ .int = if (linked) |l| @intCast(l.attributes.len) else 0 },
        gl.ACTIVE_UNIFORMS => return .{ .int = if (linked) |l| @intCast(l.uniforms.len) else 0 },
        else => {},
    }
    if (s.isWebGL2()) switch (pname) {
        gl.ACTIVE_UNIFORM_BLOCKS => return .{ .int = if (linked) |l| @intCast(l.blocks.len) else 0 },
        gl.TRANSFORM_FEEDBACK_VARYINGS => return .{ .int = if (linked) |l| @intCast(l.captured.len) else 0 },
        // ANGLE: 0 with nothing captured.
        gl.TRANSFORM_FEEDBACK_BUFFER_MODE => return .{ .int = if (linked == null or linked.?.captured.len == 0) 0 else if (program._captured_separate) gl.SEPARATE_ATTRIBS else gl.INTERLEAVED_ATTRIBS },
        else => {},
    };
    s.setError(gl.INVALID_ENUM);
    return null;
}

pub fn getProgramInfoLog(s: *State, program: *WebGLProgram) ?[]const u8 {
    if (!usable(s, program)) return null;
    return program._log;
}

fn linkedProgram(s: *State, program: *WebGLProgram) ?*glsl.Program {
    if (!usable(s, program)) return null;
    if (!program._link_status) {
        s.setError(gl.INVALID_OPERATION);
        return null;
    }
    return program._linked;
}

pub fn getAttribLocation(s: *State, program: *WebGLProgram, name: []const u8) i32 {
    if (name.len > 256) {
        s.setError(gl.INVALID_VALUE);
        return -1;
    }
    const linked = linkedProgram(s, program) orelse return -1;
    if (reservedName(name)) return -1;
    return linked.attribLocation(name);
}

pub fn getFragDataLocation(s: *State, program: *WebGLProgram, name: []const u8) i32 {
    const linked = linkedProgram(s, program) orelse return -1;
    if (reservedName(name)) return -1;
    return linked.fragDataLocation(name);
}

pub fn getUniformLocation(s: *State, program: *WebGLProgram, name: []const u8) !?*WebGLUniformLocation {
    if (name.len > 256) {
        s.setError(gl.INVALID_VALUE);
        return null;
    }
    const linked = linkedProgram(s, program) orelse return null;
    if (reservedName(name)) return null;
    const ref = linked.uniformLocation(name) orelse return null;
    return try s.factory.create(WebGLUniformLocation{ ._program = program, ._generation = program._generation, ._ref = ref });
}

fn activeName(s: *State, name: []const u8, array: bool) ![]const u8 {
    if (!array) return name;
    return std.fmt.allocPrint(s.gpa, "{s}[0]", .{name});
}

pub fn getActiveAttrib(s: *State, program: *WebGLProgram, index: u32) !?*WebGLActiveInfo {
    if (!usable(s, program)) return null;
    const attrs = if (program._linked) |l| l.attributes else &.{};
    if (index >= attrs.len) {
        s.setError(gl.INVALID_VALUE);
        return null;
    }
    const a = attrs[index];
    return try s.factory.create(WebGLActiveInfo{ ._size = 1, ._type = a.type.glEnum(), ._name = a.name });
}

pub fn getActiveUniform(s: *State, program: *WebGLProgram, index: u32) !?*WebGLActiveInfo {
    if (!usable(s, program)) return null;
    const uniforms = if (program._linked) |l| l.uniforms else &.{};
    if (index >= uniforms.len) {
        s.setError(gl.INVALID_VALUE);
        return null;
    }
    const u = uniforms[index];
    return try s.factory.create(WebGLActiveInfo{
        ._size = @intCast(@max(u.array_len, 1)),
        ._type = u.type.glEnum(),
        ._name = try activeName(s, u.name, u.array_len > 0),
    });
}

// == Uniform values ==

pub const Kind = enum { float, int, uint, matrix };

/// The uniform a location designates in the current program, checked.
fn target(s: *State, location: *WebGLUniformLocation) ?struct { u: glsl.Uniform, element: u32, slots: []u32 } {
    const p = s.program orelse {
        s.setError(gl.INVALID_OPERATION);
        return null;
    };
    if (location._program != p or location._generation != p._generation or !p._link_status) {
        s.setError(gl.INVALID_OPERATION);
        return null;
    }
    const linked = p._linked orelse {
        s.setError(gl.INVALID_OPERATION);
        return null;
    };
    const ref = location._ref;
    if (ref.index >= linked.uniforms.len) {
        s.setError(gl.INVALID_OPERATION);
        return null;
    }
    return .{ .u = linked.uniforms[ref.index], .element = ref.element, .slots = p._uniforms };
}

fn compatible(t: glsl.Type, kind: Kind, comps: u32) bool {
    if (kind == .matrix) return t.columns() > 1 and t.components() == comps;
    if (t.columns() > 1) return false;
    if (t.components() != comps) return false;
    return switch (t.base()) {
        .float => kind == .float,
        .int => kind == .int,
        .uint => kind == .uint,
        .bool => true,
        .sampler => kind == .int,
    };
}

pub const Values = union(enum) {
    f32s: []const f32,
    i32s: []const i32,
    u32s: []const u32,
};

/// uniform{1,2,3,4}{f,i,ui}[v] and uniformMatrix*fv: `comps` components per
/// element, `values.len / comps` elements.
pub fn setUniform(s: *State, location: ?*WebGLUniformLocation, kind: Kind, comps: u32, values: Values, transpose: bool) void {
    const loc = location orelse return;
    const t = target(s, loc) orelse return;
    const len = switch (values) {
        inline else => |v| v.len,
    };
    // Type, count and sampler checks are the GL's, not WebGL's.
    if (!compatible(t.u.type, kind, comps)) return s.setGlError(gl.INVALID_OPERATION);
    if (len == 0 or len % comps != 0) return s.setError(gl.INVALID_VALUE);
    if (transpose and !s.isWebGL2()) return s.setError(gl.INVALID_VALUE);
    const count = len / comps;
    if (count > 1 and t.u.array_len == 0) return s.setGlError(gl.INVALID_OPERATION);
    const array_len = @max(t.u.array_len, 1);
    if (t.element >= array_len) return;
    const n = @min(count, array_len - t.element);
    const base = t.u.type.base();
    // Sampler units must exist.
    if (base == .sampler) {
        for (0..n) |i| {
            const unit = values.i32s[i];
            if (unit < 0 or unit >= State.max_texture_units) return s.setGlError(gl.INVALID_VALUE);
        }
    }
    const start = t.u.offset + t.element * comps;
    if (start + n * comps > t.slots.len) return;
    const dst = t.slots[start..][0 .. n * comps];
    const rows = t.u.type.rows();
    const cols = t.u.type.columns();
    for (0..n) |e| {
        for (0..comps) |c| {
            // Transposed input is row-major.
            const src_index = if (kind == .matrix and transpose) e * comps + (c % rows) * cols + c / rows else e * comps + c;
            dst[e * comps + c] = switch (values) {
                .f32s => |v| if (base == .bool) @intFromBool(v[src_index] != 0) else @bitCast(v[src_index]),
                .i32s => |v| if (base == .bool) @intFromBool(v[src_index] != 0) else @bitCast(v[src_index]),
                .u32s => |v| if (base == .bool) @intFromBool(v[src_index] != 0) else v[src_index],
            };
        }
    }
}

pub const UniformValue = union(enum) {
    float: f32,
    int: i32,
    uint: u32,
    bool: bool,
    f32s: []const f32,
    i32s: []const i32,
    u32s: []const u32,
    bools: []const bool,
};

/// Arrays are allocated with `allocator`.
pub fn getUniform(s: *State, allocator: std.mem.Allocator, program: *WebGLProgram, location: *WebGLUniformLocation) !?UniformValue {
    if (!usable(s, program)) return null;
    if (!program._link_status or location._program != program or location._generation != program._generation) {
        s.setError(gl.INVALID_OPERATION);
        return null;
    }
    const linked = program._linked orelse return null;
    const u = linked.uniforms[location._ref.index];
    const comps = u.type.components();
    const start = u.offset + location._ref.element * comps;
    const words = program._uniforms[start..][0..comps];
    const gpa = allocator;
    switch (u.type.base()) {
        .float => {
            if (comps == 1) return .{ .float = @bitCast(words[0]) };
            const out = try gpa.alloc(f32, comps);
            for (out, words) |*o, w| o.* = @bitCast(w);
            return .{ .f32s = out };
        },
        .int, .sampler => {
            if (comps == 1) return .{ .int = @bitCast(words[0]) };
            const out = try gpa.alloc(i32, comps);
            for (out, words) |*o, w| o.* = @bitCast(w);
            return .{ .i32s = out };
        },
        .uint => {
            if (comps == 1) return .{ .uint = words[0] };
            return .{ .u32s = try gpa.dupe(u32, words) };
        },
        .bool => {
            if (comps == 1) return .{ .bool = words[0] != 0 };
            const out = try gpa.alloc(bool, comps);
            for (out, words) |*o, w| o.* = w != 0;
            return .{ .bools = out };
        },
    }
}
