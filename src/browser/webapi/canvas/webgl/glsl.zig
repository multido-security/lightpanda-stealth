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

//! GLSL ES 1.00 and 3.00 for the software WebGL: a compiler whose info logs
//! read like Chrome's (ANGLE), a linker, and an interpreter that runs one
//! vertex or fragment at a time.
//!
//! Values are 32-bit words: floats as their bits, bools as 0/1, matrices
//! column-major (word col*rows + row). Arithmetic is f32 with deterministic
//! math functions (no platform libm), so results don't depend on the host.
//!
//! Derivatives (dFdx, dFdy, fwidth) return 0: fragments run one at a time.

const std = @import("std");
const Allocator = std.mem.Allocator;

const limits = @import("limits.zig");
const std140 = @import("glsl/std140.zig");
const types = @import("glsl/types.zig");
const Compiler = @import("glsl/Compiler.zig");
const Diag = @import("glsl/Diag.zig");
const Preprocessor = @import("glsl/Preprocessor.zig");
const interp = @import("glsl/interp.zig");

pub const Stage = Compiler.Stage;
pub const Base = types.Base;
pub const Type = types.Type;
pub const SamplerDim = types.SamplerDim;
pub const Sampler = interp.Sampler;

pub const Options = struct {
    // A WebGL2 context: #version 300 es is accepted.
    webgl2: bool = false,
    max_draw_buffers: u32 = 1,
    // WebGL1 extensions the page enabled with getExtension.
    derivatives: bool = false, // OES_standard_derivatives
    frag_depth: bool = false, // EXT_frag_depth
    shader_texture_lod: bool = false, // EXT_shader_texture_lod
    draw_buffers: bool = false, // WEBGL_draw_buffers
};

pub const CompileResult = struct {
    shader: ?*Shader,
    // The info log, allocated with the gpa passed to compile.
    log: []const u8,
};

pub const Shader = struct {
    gpa: Allocator,
    stage: Stage,
    opts: Options,
    version: u32,
    source: []const u8,

    pub fn deinit(self: *Shader) void {
        const gpa = self.gpa;
        gpa.free(self.source);
        gpa.destroy(self);
    }
};

fn compilerOptions(stage: Stage, opts: Options) Compiler.Options {
    var supported: std.EnumSet(Preprocessor.Ext) = .empty;
    if (opts.derivatives) supported.insert(.derivatives);
    if (opts.frag_depth) supported.insert(.frag_depth);
    if (opts.shader_texture_lod) supported.insert(.shader_texture_lod);
    if (opts.draw_buffers) supported.insert(.draw_buffers);
    return .{
        .stage = stage,
        .webgl2 = opts.webgl2,
        .max_draw_buffers = opts.max_draw_buffers,
        .supported = supported,
    };
}

pub fn compile(gpa: Allocator, stage: Stage, source: []const u8, opts: Options) Allocator.Error!CompileResult {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag: Diag = .init(arena);
    const r = try Compiler.compile(arena, &diag, source, compilerOptions(stage, opts), null);
    const log = try diag.render(gpa);
    errdefer gpa.free(log);
    if (!r.ok) return .{ .shader = null, .log = log };
    const sh = try gpa.create(Shader);
    errdefer gpa.destroy(sh);
    sh.* = .{ .gpa = gpa, .stage = stage, .opts = opts, .version = r.version, .source = try gpa.dupe(u8, source) };
    return .{ .shader = sh, .log = log };
}

pub const AttribBinding = struct { name: []const u8, location: u32 };

pub const LinkResult = struct {
    program: ?*Program,
    // Allocated with the gpa passed to link.
    log: []const u8,
};

pub const Attribute = struct {
    name: []const u8,
    type: Type,
    // A matN takes N consecutive locations.
    location: u32,
};

pub const Uniform = struct {
    // Struct members are flattened ("s.f", "a[1].f"); arrays keep their bare
    // name ("u" for `uniform vec4 u[4]`).
    name: []const u8,
    type: Type,
    // 0: not an array.
    array_len: u32,
    // Element i's first word in the uniform storage: offset + i*components.
    offset: u32,
    // A uniform block's member: where a buffer holds it.
    member: ?Member = null,

    pub const Member = struct {
        // Index in Program.blocks (an array of blocks' first).
        block: u32,
        offset: u32,
        array_stride: u32,
        matrix_stride: u32,
        row_major: bool,
    };
};

pub const Block = struct {
    // "B", or "B[1]" in an array of blocks.
    name: []const u8,
    // Bytes a buffer must have for it.
    size: u32,
    // Its members in Program.uniforms.
    first_uniform: u32,
    uniform_count: u32,
    in_vertex: bool,
    in_fragment: bool,
    // Its words in the uniform storage.
    offset: u32,
    words: u32,
    copies: []const std140.Copy,

    /// Takes the block's values from a buffer, `bytes`, into the program's
    /// uniform storage.
    pub fn read(self: *const Block, bytes: []const u8, storage: []u32) void {
        std140.read(self.copies, bytes, storage[self.offset..][0..self.words]);
    }
};

/// What transform feedback captures for a vertex.
pub const Captured = struct {
    name: []const u8,
    type: Type,
    from: union(enum) {
        position,
        point_size,
        // First word in VertexOut.varyings.
        varying: u32,
    },
};

pub const Output = struct {
    name: []const u8,
    type: Type,
    location: u32,
    array_len: u32,
};

pub const Interp = enum { smooth, flat };

pub const UniformRef = struct { index: u32, element: u32 };

pub const Program = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    // Active attributes, in getActiveAttrib order.
    attributes: []const Attribute,
    // Active uniforms, in getActiveUniform order: members of uniform blocks
    // are last.
    uniforms: []const Uniform,
    blocks: []const Block = &.{},
    // transformFeedbackVaryings', in order.
    captured: []const Captured = &.{},
    // Fragment outputs: ESSL 3.00's, or gl_FragColor (array_len 0) /
    // gl_FragData (array_len: its length) when the shader uses them.
    outputs: []const Output,
    // The words of uniform storage VertexIn/FragmentIn.uniforms must hold.
    uniform_slots: u32,
    // Words of VertexOut.varyings / FragmentIn.varyings.
    varying_slots: u32,
    // Per varying word.
    varying_interp: []const Interp,
    writes_frag_depth: bool,
    vs: Compiler.Code,
    fs: Compiler.Code,

    pub fn deinit(self: *Program) void {
        const gpa = self.gpa;
        self.arena.deinit();
        gpa.destroy(self);
    }

    /// -1 if `name` isn't an active attribute.
    pub fn attribLocation(self: *const Program, name: []const u8) i32 {
        for (self.attributes) |a| {
            if (std.mem.eql(u8, a.name, name)) return @intCast(a.location);
        }
        return -1;
    }

    pub fn fragDataLocation(self: *const Program, name: []const u8) i32 {
        if (std.mem.startsWith(u8, name, "gl_")) return -1;
        const base, const element = splitIndex(name);
        for (self.outputs) |o| {
            if (!std.mem.eql(u8, o.name, base)) continue;
            if (element) |e| {
                if (o.array_len == 0 or e >= o.array_len) return -1;
                return @intCast(o.location + e);
            }
            return @intCast(o.location);
        }
        return -1;
    }

    /// "u", "u[0]", "u[3]", "s.f", "s[1].f".
    pub fn uniformLocation(self: *const Program, name: []const u8) ?UniformRef {
        for (self.uniforms, 0..) |u, k| {
            if (u.member == null and std.mem.eql(u8, u.name, name)) return .{ .index = @intCast(k), .element = 0 };
        }
        const base, const element = splitIndex(name);
        const e = element orelse return null;
        for (self.uniforms, 0..) |u, k| {
            if (u.member != null or u.array_len == 0 or !std.mem.eql(u8, u.name, base)) continue;
            if (e >= u.array_len) return null;
            return .{ .index = @intCast(k), .element = e };
        }
        return null;
    }
};

/// "a[3]" -> ("a", 3).
fn splitIndex(name: []const u8) struct { []const u8, ?u32 } {
    if (name.len < 3 or name[name.len - 1] != ']') return .{ name, null };
    const open = std.mem.lastIndexOfScalar(u8, name, '[') orelse return .{ name, null };
    const digits = name[open + 1 .. name.len - 1];
    if (digits.len == 0) return .{ name, null };
    // No sign, no leading zeros (except "0").
    if (digits.len > 1 and digits[0] == '0') return .{ name, null };
    const v = std.fmt.parseInt(u32, digits, 10) catch return .{ name, null };
    return .{ name[0..open], v };
}

fn deepEql(a: types.Ty, b: types.Ty) bool {
    if (a.kind != b.kind or a.len != b.len) return false;
    return switch (a.kind) {
        .void => true,
        .basic => a.basic == b.basic,
        .structure => {
            const x = a.st.?;
            const y = b.st.?;
            if (!std.mem.eql(u8, x.name, y.name) or x.fields.len != y.fields.len) return false;
            for (x.fields, y.fields) |fa, fb| {
                if (!std.mem.eql(u8, fa.name, fb.name) or !deepEql(fa.ty, fb.ty)) return false;
            }
            return true;
        },
    };
}

fn findIface(list: []const Compiler.IVar, kind: Compiler.IKind, name: []const u8) ?*const Compiler.IVar {
    for (list) |*v| {
        if (v.kind == kind and std.mem.eql(u8, v.name, name)) return v;
    }
    return null;
}

fn locations(ty: types.Ty) u32 {
    if (ty.kind != .basic) return 1;
    return ty.basic.columns() * @max(ty.len, 1);
}

/// Whether Mesa stores the uniform in 16 bits (which moves it ahead).
fn lowerable(ty: types.Ty, prec: types.Precision) bool {
    return switch (ty.kind) {
        .void => false,
        .basic => ty.basic.base() == .bool or prec == .low or prec == .medium,
        .structure => false,
    };
}

pub const LinkOptions = struct {
    // bindAttribLocation's.
    bindings: []const AttribBinding = &.{},
    max_vertex_attribs: u32,
    // transformFeedbackVaryings'.
    captured: []const []const u8 = &.{},
    separate: bool = false,
};

const BlockVar = struct { v: *const Compiler.IVar, vertex: bool, fragment: bool };

/// The active blocks, the vertex shader's first, checked against each other.
fn matchBlocks(arena: Allocator, log: *std.ArrayList(u8), vs: []const Compiler.IVar, fs: []const Compiler.IVar) Allocator.Error![]BlockVar {
    var out: std.ArrayList(BlockVar) = .empty;
    for (vs) |*v| {
        if (v.kind != .block) continue;
        const twin = findIface(fs, .block, v.name);
        try out.append(arena, .{ .v = v, .vertex = true, .fragment = twin != null });
        const f = twin orelse continue;
        const a = v.block.?;
        const b = f.block.?;
        const what = if (a.members.len != b.members.len) "Field numbers" else if (a.len != b.len) "Array sizes" else for (a.members, b.members, a.row_major, b.row_major) |x, y, rx, ry| {
            if (!std.mem.eql(u8, x.name, y.name)) break "Field names";
            if (!deepEql(x.ty, y.ty)) {
                try log.print(arena, "Types of uniform block '{s}' member '{s}.{s}' differ between VERTEX and FRAGMENT shaders.\n", .{ v.name, v.name, x.name });
                return out.items;
            }
            if (rx != ry and x.ty.kind == .basic and x.ty.basic.isMatrix()) break "Matrix packings";
        } else continue;
        try log.print(arena, "{s} of uniform block '{s}' differ between VERTEX and FRAGMENT shaders.\n", .{ what, v.name });
        return out.items;
    }
    for (fs) |*f| {
        if (f.kind != .block or findIface(vs, .block, f.name) != null) continue;
        try out.append(arena, .{ .v = f, .vertex = false, .fragment = true });
    }
    // Members without an instance name are global names.
    for (out.items, 0..) |x, i| {
        if (x.v.block.?.instance.len > 0) continue;
        for (x.v.block.?.members) |m| {
            for (out.items[0..i]) |y| {
                if (y.v.block.?.instance.len > 0) continue;
                for (y.v.block.?.members) |n| {
                    if (!std.mem.eql(u8, m.name, n.name)) continue;
                    try log.print(arena, "Ambiguous field '{s}' in blocks '{s}' (VERTEX shader) and '{s}' (FRAGMENT shader) which don't have instance names.\n", .{ m.name, x.v.name, y.v.name });
                    return out.items;
                }
            }
            if (findIface(vs, .uniform, m.name) != null or findIface(fs, .uniform, m.name) != null) {
                try log.print(arena, "Name conflicts between a uniform and a uniform block field: {s}\n", .{m.name});
                return out.items;
            }
        }
    }
    return out.items;
}

/// Checks what transform feedback is to capture (ANGLE's messages).
fn checkCaptured(arena: Allocator, log: *std.ArrayList(u8), vs: []const Compiler.IVar, opts: LinkOptions) Allocator.Error!void {
    for (opts.captured) |name| {
        if (std.mem.indexOfScalar(u8, name, '[') != null) return log.appendSlice(arena, "Capture of array elements is undefined and not supported.\n");
    }
    var total: u32 = 0;
    for (opts.captured, 0..) |name, i| {
        const comps: u32 = if (builtinCapture(name)) |t| t.components() else blk: {
            const v = findIface(vs, .varying_out, name) orelse return log.print(arena, "Transform feedback varying {s} does not exist in the vertex shader.\n", .{name});
            if (v.ty.len > 0 or v.ty.kind != .basic) return log.appendSlice(arena, "Capture of arrays is undefined and not supported.\n");
            break :blk v.ty.basic.components();
        };
        for (opts.captured[0..i]) |other| {
            if (std.mem.eql(u8, name, other)) return log.print(arena, "Two transform feedback varyings specify the same output variable ({s}).\n", .{name});
        }
        if (opts.separate and comps > 4) return log.print(arena, "Transform feedback varying {s} components ({d}) exceed the maximum separate components (4).\n", .{ name, comps });
        total += comps;
    }
    const max: u32 = @intCast(limits.current.max_transform_feedback_interleaved_components);
    if (!opts.separate and total > max) return log.print(arena, "Transform feedback varying total components ({d}) exceed the maximum interleaved components ({d}).\n", .{ total, max });
}

fn builtinCapture(name: []const u8) ?Type {
    if (std.mem.eql(u8, name, "gl_Position")) return .vec4;
    if (std.mem.eql(u8, name, "gl_PointSize")) return .float;
    return null;
}

pub fn link(gpa: Allocator, vs: *const Shader, fs: *const Shader, link_opts: LinkOptions) Allocator.Error!LinkResult {
    var tmp_state: std.heap.ArenaAllocator = .init(gpa);
    defer tmp_state.deinit();
    const tmp = tmp_state.allocator();
    var log: std.ArrayList(u8) = .empty;

    const fail = struct {
        fn f(g: Allocator, l: []const u8) Allocator.Error!LinkResult {
            return .{ .program = null, .log = try g.dupe(u8, l) };
        }
    }.f;

    if (vs.version != fs.version) {
        try log.appendSlice(tmp, "Fragment shader version does not match other shader versions.\n");
        return fail(gpa, log.items);
    }

    // The interfaces, and which of their variables are active.
    var check_diag: Diag = .init(tmp);
    const vr = try Compiler.compile(tmp, &check_diag, vs.source, compilerOptions(.vertex, vs.opts), null);
    const fr = try Compiler.compile(tmp, &check_diag, fs.source, compilerOptions(.fragment, fs.opts), null);
    if (!vr.ok or !fr.ok) {
        try log.appendSlice(tmp, "Internal compiler error.\n");
        return fail(gpa, log.items);
    }

    // Varyings: every one the fragment shader uses must come from the
    // vertex shader.
    for (fr.iface) |v| {
        if (v.kind != .varying_in or !v.active) continue;
        const out = findIface(vr.iface, .varying_out, v.name);
        if (out) |o| {
            if (deepEql(o.ty, v.ty)) continue;
            try log.print(tmp, "Types of varying '{s}' differ between VERTEX and FRAGMENT shaders.\n", .{v.name});
        }
        try log.print(tmp, "FRAGMENT varying {s} does not match any VERTEX varying\n", .{v.name});
    }
    // Uniforms declared in both stages.
    for (fr.iface) |u| {
        if (u.kind != .uniform) continue;
        const other = findIface(vr.iface, .uniform, u.name) orelse continue;
        if (!deepEql(other.ty, u.ty)) {
            try log.print(tmp, "Types of uniform '{s}' differ between VERTEX and FRAGMENT shaders.\n", .{u.name});
        } else if (u.active and other.active and u.prec != other.prec and u.ty.kind == .basic) {
            try log.print(tmp, "Precisions of uniform '{s}' differ between VERTEX and FRAGMENT shaders.\n", .{u.name});
        }
    }
    if (log.items.len > 0) return fail(gpa, log.items);
    const blocks = try matchBlocks(tmp, &log, vr.iface, fr.iface);
    if (log.items.len == 0) try checkCaptured(tmp, &log, vr.iface, link_opts);
    if (log.items.len > 0) return fail(gpa, log.items);

    // Attribute locations, as ANGLE assigns them: fixed ones (layout or
    // bindAttribLocation) first, then the first free run of locations.
    var attribs: std.ArrayList(Compiler.IVar) = .empty;
    for (vr.iface) |v| {
        if (v.kind == .attribute and v.active) try attribs.append(tmp, v);
    }
    const max = @min(link_opts.max_vertex_attribs, 64);
    var used = try tmp.alloc(?usize, max);
    @memset(used, null);
    var free_mask: u64 = 0;
    for (attribs.items, 0..) |*a, k| {
        if (a.location < 0) {
            var bound: ?u32 = null;
            for (link_opts.bindings) |b| {
                if (std.mem.eql(u8, b.name, a.name)) bound = b.location;
            }
            if (bound) |b| a.location = @intCast(b);
        }
        if (a.location < 0) continue;
        const regs = locations(a.ty);
        const loc: u32 = @intCast(a.location);
        if (loc + regs > max) {
            try log.print(tmp, "Attribute ({s}) at location {d} is too big to fit\n", .{ a.name, loc });
            return fail(gpa, log.items);
        }
        for (loc..loc + regs) |r| {
            if (used[r]) |other| {
                try log.print(tmp, "Attribute '{s}' aliases attribute '{s}' at location {d}\n", .{ a.name, attribs.items[other].name, r });
                return fail(gpa, log.items);
            }
            used[r] = k;
            free_mask |= @as(u64, 1) << @intCast(r);
        }
    }
    for (attribs.items) |*a| {
        if (a.location >= 0) continue;
        const regs = locations(a.ty);
        var found: ?u32 = null;
        var start: u32 = 0;
        while (start + regs <= max) : (start += 1) {
            const run = ((@as(u64, 1) << @intCast(regs)) - 1) << @intCast(start);
            if (free_mask & run == 0) {
                found = start;
                free_mask |= run;
                break;
            }
        }
        const loc = found orelse {
            try log.print(tmp, "Too many attributes ({s})\n", .{a.name});
            return fail(gpa, log.items);
        };
        a.location = @intCast(loc);
    }

    // Everything from here on lives as long as the program.
    const program = try gpa.create(Program);
    errdefer gpa.destroy(program);
    program.* = .{
        .gpa = gpa,
        .arena = .init(gpa),
        .attributes = &.{},
        .uniforms = &.{},
        .outputs = &.{},
        .uniform_slots = 0,
        .varying_slots = 0,
        .varying_interp = &.{},
        .writes_frag_depth = false,
        .vs = undefined,
        .fs = undefined,
    };
    errdefer program.arena.deinit();
    const arena = program.arena.allocator();

    // Uniforms, in the order Chrome (ANGLE on Mesa) reports them: per stage
    // (vertex, then those only the fragment shader declares), the ones that
    // can be lowered to 16 bits (bools, mediump and lowp) by size, then the
    // structs, then the highp ones, both in declaration order; samplers last.
    var order: std.ArrayList(Compiler.IVar) = .empty;
    {
        var samplers: std.ArrayList(Compiler.IVar) = .empty;
        for ([_][]const Compiler.IVar{ vr.iface, fr.iface }, 0..) |list, stage| {
            var low: std.ArrayList(Compiler.IVar) = .empty;
            var structs: std.ArrayList(Compiler.IVar) = .empty;
            var high: std.ArrayList(Compiler.IVar) = .empty;
            for (list) |u| {
                if (u.kind != .uniform) continue;
                if (stage == 0) {
                    const fs_twin = findIface(fr.iface, .uniform, u.name);
                    if (!u.active and !(fs_twin != null and fs_twin.?.active)) continue;
                } else if (!u.active or findIface(vr.iface, .uniform, u.name) != null) continue;
                const dst = if (u.ty.hasSampler())
                    &samplers
                else if (u.ty.kind == .structure)
                    &structs
                else if (lowerable(u.ty, u.prec)) &low else &high;
                try dst.append(tmp, u);
            }
            std.sort.insertion(Compiler.IVar, low.items, {}, struct {
                fn lt(_: void, a: Compiler.IVar, b: Compiler.IVar) bool {
                    return a.ty.words() < b.ty.words();
                }
            }.lt);
            try order.appendSlice(tmp, low.items);
            try order.appendSlice(tmp, structs.items);
            try order.appendSlice(tmp, high.items);
        }
        try order.appendSlice(tmp, samplers.items);
    }
    var uniform_layout: std.ArrayList(Compiler.Named) = .empty;
    var uniforms: std.ArrayList(Uniform) = .empty;
    var slots: u32 = 0;
    for (order.items) |u| {
        const name = try arena.dupe(u8, u.name);
        try uniform_layout.append(arena, .{ .name = name, .value = slots });
        try flattenUniform(arena, &uniforms, name, u.ty, slots);
        slots += u.ty.words();
    }

    // Uniform blocks: their members' values follow the other uniforms'.
    var block_layout: std.ArrayList(Compiler.Named) = .empty;
    var linked_blocks: std.ArrayList(Block) = .empty;
    for (blocks) |b| {
        const block = b.v.block.?;
        var layout: std140.Layout = .{ .arena = arena };
        for (block.members, block.row_major) |m, row_major| {
            const name = if (block.instance.len > 0)
                try std.fmt.allocPrint(arena, "{s}.{s}", .{ b.v.name, m.name })
            else
                try arena.dupe(u8, m.name);
            try layout.add(name, m.ty, row_major);
        }
        const name = try arena.dupe(u8, b.v.name);
        try block_layout.append(arena, .{ .name = name, .value = slots });
        const first: u32 = @intCast(uniforms.items.len);
        for (layout.members.items) |m| {
            try uniforms.append(arena, .{ .name = m.name, .type = m.type, .array_len = m.array_len, .offset = slots + m.word, .member = .{
                .block = @intCast(linked_blocks.items.len),
                .offset = m.offset,
                .array_stride = m.array_stride,
                .matrix_stride = m.matrix_stride,
                .row_major = m.row_major,
            } });
        }
        for (0..@max(block.len, 1)) |k| {
            try linked_blocks.append(arena, .{
                .name = if (block.len > 0) try std.fmt.allocPrint(arena, "{s}[{d}]", .{ name, k }) else name,
                .size = std.mem.alignForward(u32, layout.size, limits.current.uniform_block_size_alignment),
                .first_uniform = first,
                .uniform_count = @intCast(layout.members.items.len),
                .in_vertex = b.vertex,
                .in_fragment = b.fragment,
                .offset = slots,
                .words = block.words,
                .copies = layout.copies.items,
            });
            slots += block.words;
        }
    }

    // Varyings: a slot range per vertex output the fragment shader reads, or
    // transform feedback captures.
    var varying_layout: std.ArrayList(Compiler.Named) = .empty;
    var interp_list: std.ArrayList(Interp) = .empty;
    var vslots: u32 = 0;
    for (vr.iface) |v| {
        if (v.kind != .varying_out) continue;
        const in = if (findIface(fr.iface, .varying_in, v.name)) |in| (if (deepEql(in.ty, v.ty)) in else null) else null;
        const is_captured = for (link_opts.captured) |name| {
            if (std.mem.eql(u8, name, v.name)) break true;
        } else false;
        if (in == null and !is_captured) continue;
        try varying_layout.append(arena, .{ .name = try arena.dupe(u8, v.name), .value = vslots });
        const n = v.ty.words();
        try interp_list.appendNTimes(arena, if (in == null or in.?.flat or v.flat) .flat else .smooth, n);
        vslots += n;
    }
    var captured: std.ArrayList(Captured) = .empty;
    for (link_opts.captured) |name| {
        try captured.append(arena, .{
            .name = try arena.dupe(u8, name),
            .type = builtinCapture(name) orelse findIface(vr.iface, .varying_out, name).?.ty.basic,
            .from = if (std.mem.eql(u8, name, "gl_Position"))
                .position
            else if (std.mem.eql(u8, name, "gl_PointSize"))
                .point_size
            else
                .{ .varying = Compiler.Layout.find(varying_layout.items, name).? },
        });
    }

    var attrib_layout: std.ArrayList(Compiler.Named) = .empty;
    var attributes: std.ArrayList(Attribute) = .empty;
    for (attribs.items) |a| {
        const name = try arena.dupe(u8, a.name);
        try attrib_layout.append(arena, .{ .name = name, .value = @intCast(a.location) });
        try attributes.append(arena, .{ .name = name, .type = a.ty.basic, .location = @intCast(a.location) });
    }

    var output_layout: std.ArrayList(Compiler.Named) = .empty;
    var outputs: std.ArrayList(Output) = .empty;
    for (fr.iface) |o| {
        if (o.kind != .frag_out) continue;
        const name = try arena.dupe(u8, o.name);
        const loc: u32 = if (o.location >= 0) @intCast(o.location) else 0;
        try output_layout.append(arena, .{ .name = name, .value = loc });
        try outputs.append(arena, .{ .name = name, .type = o.ty.basic, .location = loc, .array_len = o.ty.len });
    }
    // ESSL 1.00's built-in outputs.
    if (fr.uses_frag_color) try outputs.append(arena, .{ .name = "gl_FragColor", .type = .vec4, .location = 0, .array_len = 0 });
    if (fr.uses_frag_data > 0) try outputs.append(arena, .{ .name = "gl_FragData", .type = .vec4, .location = 0, .array_len = fr.uses_frag_data });

    // The code that runs.
    var diag: Diag = .init(tmp);
    const vlayout: Compiler.Layout = .{ .uniforms = uniform_layout.items, .attribs = attrib_layout.items, .varyings = varying_layout.items, .blocks = block_layout.items };
    const flayout: Compiler.Layout = .{ .uniforms = uniform_layout.items, .varyings = varying_layout.items, .outputs = output_layout.items, .blocks = block_layout.items };
    const vc = try Compiler.compile(arena, &diag, vs.source, compilerOptions(.vertex, vs.opts), &vlayout);
    const fc = try Compiler.compile(arena, &diag, fs.source, compilerOptions(.fragment, fs.opts), &flayout);
    if (vc.code == null or fc.code == null) {
        try log.appendSlice(tmp, "Internal compiler error.\n");
        program.arena.deinit();
        gpa.destroy(program);
        return fail(gpa, log.items);
    }
    program.vs = vc.code.?;
    program.fs = fc.code.?;
    // gl_PointSize reads 1 until the shader writes it.
    if (program.vs.point_size) |o| @constCast(program.vs.image)[o] = @bitCast(@as(f32, 1.0));

    program.attributes = attributes.items;
    program.uniforms = uniforms.items;
    program.outputs = outputs.items;
    program.blocks = linked_blocks.items;
    program.captured = captured.items;
    program.uniform_slots = slots;
    program.varying_slots = vslots;
    program.varying_interp = interp_list.items;
    program.writes_frag_depth = fc.writes_frag_depth;
    return .{ .program = program, .log = try gpa.dupe(u8, "") };
}

fn flattenUniform(arena: Allocator, out: *std.ArrayList(Uniform), name: []const u8, ty: types.Ty, off: u32) Allocator.Error!void {
    switch (ty.kind) {
        .void => {},
        .basic => try out.append(arena, .{ .name = name, .type = ty.basic, .array_len = ty.len, .offset = off }),
        .structure => {
            const st = ty.st.?;
            if (ty.len > 0) {
                for (0..ty.len) |k| {
                    const n = try std.fmt.allocPrint(arena, "{s}[{d}]", .{ name, k });
                    try flattenUniform(arena, out, n, ty.elem(), off + @as(u32, @intCast(k)) * st.words);
                }
                return;
            }
            for (st.fields) |f| {
                const n = try std.fmt.allocPrint(arena, "{s}.{s}", .{ name, f.name });
                try flattenUniform(arena, out, n, f.ty, off + f.offset);
            }
        },
    }
}

// Running.

pub const VertexIn = struct {
    // Per attribute location, as raw words (the caller converts).
    attribs: []const [4]u32,
    uniforms: []const u32,
    vertex_id: i32 = 0,
    instance_id: i32 = 0,
    depth_range: [2]f32 = .{ 0, 1 },
};

pub const VertexOut = struct {
    position: [4]f32,
    // 1 when the shader doesn't write gl_PointSize.
    point_size: f32,
    // program.varying_slots words.
    varyings: []u32,
};

pub const Deriv = interp.Deriv;

pub const FragmentIn = struct {
    varyings: []const u32,
    frag_coord: [4]f32,
    front_facing: bool = true,
    point_coord: [2]f32 = .{ 0.5, 0.5 },
    uniforms: []const u32,
    depth_range: [2]f32 = .{ 0, 1 },
    // dFdx/dFdy/fwidth; null: they return 0.
    deriv: ?Deriv = null,
};

pub const FragmentOut = struct {
    // Per draw buffer, raw words (floats as bits for float outputs).
    colors: [8][4]u32 = std.mem.zeroes([8][4]u32),
    // Set when the shader writes gl_FragDepth / gl_FragDepthEXT.
    depth: ?f32 = null,
};

/// Loop iterations all the invocations of one Exec may run together: past
/// it, every loop stops at once (vertices collapse, fragments discard), so a
/// hostile shader costs a bounded amount of time.
pub const total_budget: u64 = 1 << 23;

pub const Exec = struct {
    gpa: Allocator,
    program: *const Program,
    sampler: Sampler,
    vmem: []u32,
    fmem: []u32,
    args: [][*]u32,
    budget: u64 = total_budget,

    pub fn init(gpa: Allocator, program: *const Program, sampler: Sampler) Allocator.Error!Exec {
        const vmem = try gpa.dupe(u32, program.vs.image);
        errdefer gpa.free(vmem);
        const fmem = try gpa.dupe(u32, program.fs.image);
        errdefer gpa.free(fmem);
        const args = try gpa.alloc([*]u32, @max(program.vs.arg_slots, program.fs.arg_slots));
        return .{ .gpa = gpa, .program = program, .sampler = sampler, .vmem = vmem, .fmem = fmem, .args = args };
    }

    pub fn deinit(self: *Exec) void {
        self.gpa.free(self.vmem);
        self.gpa.free(self.fmem);
        self.gpa.free(self.args);
    }

    fn machine(self: *Exec, mem: []u32, uniforms: []const u32) interp.Machine {
        return .{
            .mem = mem.ptr,
            .uni = uniforms.ptr,
            .args = self.args,
            .sampler = self.sampler,
            .budget = @intCast(@min(self.budget, interp.invocation_budget)),
        };
    }

    fn run(self: *Exec, m: *interp.Machine, code: *const Compiler.Code) interp.Flow {
        const start = m.budget;
        var flow = interp.exec(m, code.main);
        if (m.halt != .normal) flow = m.halt;
        self.budget -= start - m.budget;
        // A loop that ran out stops everything after it too.
        if (flow == .abort) self.budget -|= 1;
        return flow;
    }

    fn reset(mem: []u32, code: *const Compiler.Code, depth_range: [2]f32) void {
        for (code.resets) |r| @memcpy(mem[r.off..][0..r.len], code.image[r.off..][0..r.len]);
        if (code.depth_range) |o| {
            mem[o] = @bitCast(depth_range[0]);
            mem[o + 1] = @bitCast(depth_range[1]);
            mem[o + 2] = @bitCast(depth_range[1] - depth_range[0]);
        }
    }

    pub fn runVertex(self: *Exec, in: *const VertexIn, out: *VertexOut) void {
        const code = &self.program.vs;
        const mem = self.vmem;
        reset(mem, code, in.depth_range);
        for (code.attribs) |a| {
            for (0..a.cols) |c| {
                const loc = a.location + c;
                const dst = mem[a.off + c * a.rows ..][0..a.rows];
                if (loc < in.attribs.len) {
                    @memcpy(dst, in.attribs[loc][0..a.rows]);
                } else @memset(dst, 0);
            }
        }
        if (code.vertex_id) |o| mem[o] = @bitCast(in.vertex_id);
        if (code.instance_id) |o| mem[o] = @bitCast(in.instance_id);
        var m = self.machine(mem, in.uniforms);
        const flow = self.run(&m, code);
        if (flow == .abort or flow == .discard) {
            out.position = .{ 0, 0, 0, 0 };
            out.point_size = 1;
            @memset(out.varyings[0..self.program.varying_slots], 0);
            return;
        }
        if (code.position) |o| {
            for (0..4) |k| out.position[k] = @bitCast(mem[o + k]);
        } else out.position = .{ 0, 0, 0, 0 };
        out.point_size = if (code.point_size) |o| @bitCast(mem[o]) else 1;
        for (code.varyings) |v| @memcpy(out.varyings[v.slot..][0..v.len], mem[v.off..][0..v.len]);
    }

    /// false: the fragment is discarded.
    pub fn runFragment(self: *Exec, in: *const FragmentIn, out: *FragmentOut) bool {
        const code = &self.program.fs;
        const mem = self.fmem;
        reset(mem, code, in.depth_range);
        for (code.varyings) |v| @memcpy(mem[v.off..][0..v.len], in.varyings[v.slot..][0..v.len]);
        if (code.frag_coord) |o| {
            for (0..4) |k| mem[o + k] = @bitCast(in.frag_coord[k]);
        }
        if (code.front_facing) |o| mem[o] = @intFromBool(in.front_facing);
        if (code.point_coord) |o| {
            mem[o] = @bitCast(in.point_coord[0]);
            mem[o + 1] = @bitCast(in.point_coord[1]);
        }
        if (code.frag_depth) |o| mem[o] = @bitCast(in.frag_coord[2]);
        var m = self.machine(mem, in.uniforms);
        m.deriv = in.deriv;
        const flow = self.run(&m, code);
        if (flow == .abort or flow == .discard) return false;
        out.colors = std.mem.zeroes([8][4]u32);
        for (code.outputs) |o| {
            for (0..o.count) |k| {
                const loc = o.location + k;
                if (loc >= 8) break;
                @memcpy(out.colors[loc][0..o.comps], mem[o.off + k * o.stride ..][0..o.comps]);
            }
        }
        out.depth = null;
        if (self.program.writes_frag_depth) {
            if (code.frag_depth) |o| out.depth = @bitCast(mem[o]);
        }
        return true;
    }
};

test {
    _ = @import("glsl/fmath.zig");
    _ = @import("glsl/Lexer.zig");
    _ = @import("glsl/Preprocessor.zig");
    _ = @import("glsl/std140.zig");
    _ = @import("glsl/types.zig");
    _ = @import("glsl/builtins.zig");
    _ = @import("glsl/Compiler.zig");
    _ = @import("glsl/shaders_test.zig");
}

// Tests.

const testing = std.testing;

var log_failures: u32 = 0;

fn expectCompileLog(stage: Stage, src: []const u8, opts: Options, expected: []const u8) !void {
    const r = try compile(testing.allocator, stage, src, opts);
    defer testing.allocator.free(r.log);
    defer if (r.shader) |s| s.deinit();
    const ok = expected.len == 0 or std.mem.indexOf(u8, expected, "ERROR") == null;
    if (!std.mem.eql(u8, expected, r.log) or ok != (r.shader != null)) {
        std.debug.print("\n--- source:\n{s}\n--- expected:\n{s}--- got:\n{s}", .{ src, expected, r.log });
        log_failures += 1;
    }
}

test "glsl: compile logs match Chrome" {
    const fs = Stage.fragment;
    const vs = Stage.vertex;
    const o: Options = .{};
    const o2: Options = .{ .webgl2 = true };
    try expectCompileLog(vs, "void main() { gl_Position = vec4(q); }", o, "ERROR: 0:1: 'q' : undeclared identifier\n");
    try expectCompileLog(vs, "void main() {\n gl_Position = vec4(1.0)\n\n}", o, "ERROR: 0:4: '}' : syntax error\n");
    try expectCompileLog(vs, "void main() { float x = 1; }", o, "ERROR: 0:1: '=' : cannot convert from 'const int' to 'highp float'\n");
    try expectCompileLog(vs, "void main() { float x = 1.0 + 1; }", o, "ERROR: 0:1: '+' : wrong operand types - no operation '+' exists that takes a left-hand operand of type 'const float' and a right operand of type 'const int' (or there is no acceptable conversion)\n");
    try expectCompileLog(fs, "void main() { gl_FragColor = vec4(1.0); }", o, "");
    try expectCompileLog(fs, "void main() { float x = 1.0; gl_FragColor = vec4(x); }", o, "ERROR: 0:1: '' : No precision specified for (float)\n");
    try expectCompileLog(fs, "precision mediump float;\nvoid f() {}", o, "ERROR: -1:-1: '' : Missing main()\n");
    try expectCompileLog(vs, "void f();\nvoid f() { f(); }\nvoid main() { f(); }", o, "ERROR: Recursive function call in the following call chain: f\n");
    try expectCompileLog(vs, "void g();\nvoid f() { g(); }\nvoid g() { f(); }\nvoid main() { f(); }", o, "ERROR: Recursive function call in the following call chain: f <- g <- f\n");
    try expectCompileLog(vs, "void main() { gl_Position = vec4(sin(1)); }", o, "ERROR: 0:1: 'sin' : no matching overloaded function found\n");
    try expectCompileLog(vs, "void main() { vec3 v = vec4(1.0); }", o, "ERROR: 0:1: '=' : dimension mismatch\nERROR: 0:1: '=' : cannot convert from 'const 4-component vector of float' to 'highp 3-component vector of float'\n");
    try expectCompileLog(vs, "void main() { vec2 v = vec2(1.0, 2.0, 3.0); }", o, "ERROR: 0:1: 'constructor' : too many arguments\n");
    try expectCompileLog(vs, "void main() { vec2 v = vec2(1.0); float z = v.z; }", o, "ERROR: 0:1: 'z' : vector field selection out of range\n");
    try expectCompileLog(vs, "void main() { vec2 v = vec2(1.0); vec2 z = v.xg; }", o, "ERROR: 0:1: 'xg' : illegal - vector component fields not from the same set\nERROR: 0:1: '=' : dimension mismatch\nERROR: 0:1: '=' : cannot convert from 'highp float' to 'highp 2-component vector of float'\n");
    try expectCompileLog(vs, "void main() { float x; float x; }", o, "ERROR: 0:1: 'x' : redefinition\n");
    try expectCompileLog(vs, "void main() { float x = 1.0f; }", o, "ERROR: 0:1: '1.0f' : Floating-point suffix unsupported prior to GLSL ES 3.00\nERROR: 0:1: '1.0f' : syntax error\n");
    try expectCompileLog(vs, "void main() { int x = 5 % 2; }", o, "ERROR: 0:1: '%' : integer modulus operator supported in GLSL ES 3.00 and above only\n");
    try expectCompileLog(vs, "void main() { const float x; }", o, "ERROR: 0:1: 'x' : variables with qualifier 'const' must be initialized\n");
    try expectCompileLog(vs, "void main() { int i = 0; while (i < 4) { i++; } }", o, "ERROR: 0:1: 'while' : This type of loop is not allowed\nERROR: 0:1: 'for' : Missing init declaration\nERROR: 0:1: 'i' : Expected loop index\n");
    try expectCompileLog(vs, "uniform int n;\nvoid main() { for (int i = 0; i < n; i++) {} }", o, "ERROR: 0:2: 'i' : Loop index cannot be compared with non-constant expression\n");
    try expectCompileLog(vs, "void main() { for (int i = 0; i < 4; i++) { i = 2; } }", o, "ERROR: 0:1: 'i' : Loop index cannot be statically assigned to within the body of the loop\n");
    try expectCompileLog(vs, "void main() { for (int i = 0; i < 4; i *= 2) {} }", o, "ERROR: 0:1: '*=' : Invalid operator\n");
    try expectCompileLog(vs, "void main() { for (float f = 0.0; f < 4.0; f += 1.0) {} }", o, "");
    try expectCompileLog(fs, "precision mediump float;\nvoid main() { gl_FragColor = vec4(dFdx(1.0)); }", o, "ERROR: 0:2: 'dFdx' : no matching overloaded function found\n");
    try expectCompileLog(fs, "precision mediump float;\nvoid main() { gl_FragColor = vec4(dFdx(1.0)); }", .{ .derivatives = true }, "ERROR: 0:2: 'GL_OES_standard_derivatives' : extension is disabled\n");
    try expectCompileLog(fs, "#extension GL_OES_standard_derivatives : enable\nprecision mediump float;\nvoid main() { gl_FragColor = vec4(dFdx(1.0)); }", .{ .derivatives = true }, "");
    try expectCompileLog(vs, "", o, "ERROR: 1:1: '' : syntax error\n");
    try expectCompileLog(vs, "void main() { void x; }", o, "ERROR: 0:1: 'x' : illegal use of type 'void'\n");
    try expectCompileLog(vs, "float f() { }\nvoid main() { f(); }", o, "ERROR: 0:1: 'f' : Function does not return a value\n");
    try expectCompileLog(vs, "float f() { return 1; }\nvoid main() { f(); }", o, "ERROR: 0:1: 'return' : function return is not matching type:\n");
    try expectCompileLog(vs, "void main() { foo x; }", o, "ERROR: 0:1: 'foo' : undeclared identifier\nERROR: 0:1: 'x' : syntax error\n");
    try expectCompileLog(vs, "#version 300 es\nattribute vec4 a;\nvoid main() {}", o2, "ERROR: 0:2: 'attribute' : Illegal use of reserved word\nERROR: 0:2: 'attribute' : syntax error\n");
    try expectCompileLog(vs, "void main() { switch (1) { default: break; } }", o, "ERROR: 0:1: 'switch' : Illegal use of reserved word\nERROR: 0:1: 'switch' : syntax error\n");
    try expectCompileLog(fs, "#version 300 es\nprecision mediump float;\nout vec4 a;\nout vec4 b;\nvoid main() { a = vec4(1.0); b = a; }", o2, "ERROR: 0:3: 'a' : when EXT_blend_func_extended extension is not enabled, must explicitly specify all locations when using multiple fragment outputs\nERROR: 0:4: 'b' : when EXT_blend_func_extended extension is not enabled, must explicitly specify all locations when using multiple fragment outputs\n");
    try expectCompileLog(vs, "#version 300 es\nvoid main() { uint u = 1u + 1; }", o2, "ERROR: 0:2: '+' : wrong operand types - no operation '+' exists that takes a left-hand operand of type 'const uint' and a right operand of type 'const int' (or there is no acceptable conversion)\n");
    try expectCompileLog(vs, "void main() { float a__b = 1.0; }", o, "ERROR: 0:1: 'a__b' : identifiers containing two consecutive underscores (__) are reserved as possible future keywords\n");
    try expectCompileLog(vs, "void main() { float gl_x = 1.0; }", o, "ERROR: 0:1: 'gl_x' : reserved built-in name\n");
    try expectCompileLog(vs, "float sin(float x) { return x; }\nvoid main() {}", o, "ERROR: 0:1: 'sin' : built-in functions cannot be redefined\n");
    try expectCompileLog(vs, "void f();\nvoid main() { f(); }", o, "ERROR: Function f() called by main() is undefined\n");
    try expectCompileLog(vs, "void main() { float a[2]; a[2] = 1.0; }", o, "ERROR: 0:1: '[]' : array index out of range\n");
    try expectCompileLog(vs, "void main() { vec2 v; v[2] = 1.0; }", o, "ERROR: 0:1: '[]' : vector field selection out of range\n");
    try expectCompileLog(vs, "#line 10\nvoid main() { q; }", o, "ERROR: 0:10: 'q' : undeclared identifier\n");
    try expectCompileLog(vs, "#line 10 5\nvoid main() { q; }", o, "ERROR: 5:10: 'q' : undeclared identifier\n");
    try expectCompileLog(vs, "void main() {}\n#error yes", o, "ERROR: 0:2: '' :  yes\nWARNING: 0:2: '' : unexpected end of file found in directive\n");
    try expectCompileLog(vs, "void main() { gl_FragColor = vec4(1.0); }", o, "ERROR: 0:1: 'gl_FragColor' : undeclared identifier\nERROR: 0:1: 'assign' : l-value required (can't modify a const)\nERROR: 0:1: '=' : dimension mismatch\nERROR: 0:1: 'assign' : cannot convert from 'const 4-component vector of float' to 'const highp float'\n");
    try testing.expectEqual(@as(u32, 0), log_failures);
}

fn compileOk(stage: Stage, src: []const u8, opts: Options) !*Shader {
    const r = try compile(testing.allocator, stage, src, opts);
    defer testing.allocator.free(r.log);
    if (r.shader == null) {
        std.debug.print("unexpected compile failure:\n{s}\n", .{r.log});
        return error.TestUnexpectedResult;
    }
    return r.shader.?;
}

fn expectLinkLog(vsrc: []const u8, fsrc: []const u8, opts: Options, bindings: []const AttribBinding, expected: []const u8) !void {
    const v = try compileOk(.vertex, vsrc, opts);
    defer v.deinit();
    const f = try compileOk(.fragment, fsrc, opts);
    defer f.deinit();
    const r = try link(testing.allocator, v, f, .{ .bindings = bindings, .max_vertex_attribs = 16 });
    defer testing.allocator.free(r.log);
    defer if (r.program) |p| p.deinit();
    try testing.expectEqualStrings(expected, r.log);
    try testing.expectEqual(expected.len == 0, r.program != null);
}

fn linkOk(vsrc: []const u8, fsrc: []const u8, opts: Options, bindings: []const AttribBinding) !*Program {
    const v = try compileOk(.vertex, vsrc, opts);
    defer v.deinit();
    const f = try compileOk(.fragment, fsrc, opts);
    defer f.deinit();
    const r = try link(testing.allocator, v, f, .{ .bindings = bindings, .max_vertex_attribs = 16 });
    defer testing.allocator.free(r.log);
    if (r.program == null) {
        std.debug.print("unexpected link failure:\n{s}\n", .{r.log});
        return error.TestUnexpectedResult;
    }
    return r.program.?;
}

const fs_red = "precision mediump float;\nvoid main() { gl_FragColor = vec4(1.0, 0.0, 0.0, 1.0); }";

test "glsl: link logs match Chrome" {
    try expectLinkLog("void main() { gl_Position = vec4(0.0); }", "precision mediump float;\nvarying vec2 v;\nvoid main() { gl_FragColor = vec4(v, 0.0, 1.0); }", .{}, &.{}, "FRAGMENT varying v does not match any VERTEX varying\n");
    // Declared but unused: no error.
    try expectLinkLog("void main() { gl_Position = vec4(0.0); }", "precision mediump float;\nvarying vec2 v;\nvoid main() { gl_FragColor = vec4(1.0); }", .{}, &.{}, "");
    try expectLinkLog("varying vec3 v;\nvoid main() { v = vec3(1.0); gl_Position = vec4(0.0); }", "precision mediump float;\nvarying vec2 v;\nvoid main() { gl_FragColor = vec4(v, 0.0, 1.0); }", .{}, &.{}, "Types of varying 'v' differ between VERTEX and FRAGMENT shaders.\nFRAGMENT varying v does not match any VERTEX varying\n");
    try expectLinkLog("uniform vec2 u;\nvoid main() { gl_Position = vec4(0.0); }", "precision mediump float;\nuniform vec3 u;\nvoid main() { gl_FragColor = vec4(1.0); }", .{}, &.{}, "Types of uniform 'u' differ between VERTEX and FRAGMENT shaders.\n");
    try expectLinkLog("uniform float u;\nvoid main() { gl_Position = vec4(u); }", "precision mediump float;\nuniform float u;\nvoid main() { gl_FragColor = vec4(u); }", .{}, &.{}, "Precisions of uniform 'u' differ between VERTEX and FRAGMENT shaders.\n");
    try expectLinkLog("attribute vec4 a;\nattribute vec4 b;\nvoid main() { gl_Position = a + b; }", fs_red, .{}, &.{ .{ .name = "a", .location = 3 }, .{ .name = "b", .location = 3 } }, "Attribute 'b' aliases attribute 'a' at location 3\n");
    try expectLinkLog("attribute mat4 m;\nvoid main() { gl_Position = m[0]; }", fs_red, .{}, &.{.{ .name = "m", .location = 14 }}, "Attribute (m) at location 14 is too big to fit\n");
    try expectLinkLog("uniform vec4 a;\nvoid main() { gl_Position = a; }", "precision mediump float;\nuniform vec4 a;\nvoid main() { gl_FragColor = a; }", .{}, &.{}, "Precisions of uniform 'a' differ between VERTEX and FRAGMENT shaders.\n");
}

test "glsl: attribute locations" {
    {
        const p = try linkOk("attribute vec4 b;\nattribute vec4 a;\nattribute mat2 m;\nattribute vec4 z;\nattribute mat4 m4;\nvoid main() { gl_Position = b + a + vec4(m[0], m[1]) + z + m4[3]; }", fs_red, .{}, &.{});
        defer p.deinit();
        try testing.expectEqual(@as(usize, 5), p.attributes.len);
        try testing.expectEqualStrings("b", p.attributes[0].name);
        try testing.expectEqual(@as(i32, 0), p.attribLocation("b"));
        try testing.expectEqual(@as(i32, 1), p.attribLocation("a"));
        try testing.expectEqual(@as(i32, 2), p.attribLocation("m"));
        try testing.expectEqual(@as(i32, 4), p.attribLocation("z"));
        try testing.expectEqual(@as(i32, 5), p.attribLocation("m4"));
    }
    {
        const p = try linkOk("attribute vec4 b;\nattribute vec4 a;\nattribute mat2 m;\nattribute vec4 z;\nvoid main() { gl_Position = b + a + vec4(m[0], m[1]) + z; }", fs_red, .{}, &.{.{ .name = "z", .location = 0 }});
        defer p.deinit();
        try testing.expectEqual(@as(i32, 1), p.attribLocation("b"));
        try testing.expectEqual(@as(i32, 2), p.attribLocation("a"));
        try testing.expectEqual(@as(i32, 3), p.attribLocation("m"));
        try testing.expectEqual(@as(i32, 0), p.attribLocation("z"));
    }
    {
        const p = try linkOk("attribute vec4 a0; attribute vec4 a1; attribute vec4 a2; attribute vec4 a3; attribute vec4 a4; attribute vec4 a5; attribute vec4 a6; attribute vec4 a7;\nattribute mat4 m0; attribute mat4 m1;\nvoid main() { gl_Position = a0+a1+a2+a3+a4+a5+a6+a7+m0[0]+m1[0]; }", fs_red, .{}, &.{});
        defer p.deinit();
        try testing.expectEqual(@as(i32, 8), p.attribLocation("m0"));
        try testing.expectEqual(@as(i32, 12), p.attribLocation("m1"));
    }
    {
        // Unused attributes aren't active.
        const p = try linkOk("attribute vec4 a;\nattribute vec4 b;\nvoid main() { float x = b.x; gl_Position = a; }", fs_red, .{}, &.{});
        defer p.deinit();
        try testing.expectEqual(@as(usize, 1), p.attributes.len);
        try testing.expectEqual(@as(i32, -1), p.attribLocation("b"));
    }
    {
        const p = try linkOk("#version 300 es\nlayout(location = 3) in vec4 p;\nin vec4 c;\nin mat2 m;\nvoid main() { gl_Position = p + c + vec4(m[0], m[1]); }", "#version 300 es\nprecision mediump float;\nout vec4 o;\nvoid main() { o = vec4(1.0); }", .{ .webgl2 = true }, &.{});
        defer p.deinit();
        try testing.expectEqual(@as(i32, 3), p.attribLocation("p"));
        try testing.expectEqual(@as(i32, 0), p.attribLocation("c"));
        try testing.expectEqual(@as(i32, 1), p.attribLocation("m"));
        try testing.expectEqual(@as(i32, 0), p.fragDataLocation("o"));
        try testing.expectEqual(@as(i32, -1), p.fragDataLocation("q"));
    }
    {
        const p = try linkOk("void main() { gl_Position = vec4(0.0); }", fs_red, .{}, &.{});
        defer p.deinit();
        try testing.expectEqual(@as(usize, 1), p.outputs.len);
        try testing.expectEqualStrings("gl_FragColor", p.outputs[0].name);
        try testing.expectEqual(@as(i32, -1), p.fragDataLocation("gl_FragColor"));
    }
    {
        const p = try linkOk("void main() { gl_Position = vec4(0.0); }", "#extension GL_EXT_draw_buffers : require\nprecision mediump float;\nvoid main() { gl_FragData[1] = vec4(1.0); }", .{ .draw_buffers = true, .max_draw_buffers = 4 }, &.{});
        defer p.deinit();
        try testing.expectEqual(@as(usize, 1), p.outputs.len);
        try testing.expectEqualStrings("gl_FragData", p.outputs[0].name);
        try testing.expectEqual(@as(u32, 4), p.outputs[0].array_len);
    }
}

test "glsl: uniforms" {
    const p = try linkOk(
        \\struct S { float f; vec2 g; };
        \\uniform S s;
        \\uniform S sa[2];
        \\uniform vec4 u[4];
        \\uniform mat3 m;
        \\uniform float unused;
        \\uniform bool flag;
        \\void main() { gl_Position = u[1] + vec4(s.f + sa[1].g.x) + vec4(m[0], 1.0) + vec4(flag ? 1.0 : 0.0); }
    ,
        \\precision mediump float;
        \\uniform sampler2D tex;
        \\uniform vec4 color;
        \\void main() { gl_FragColor = texture2D(tex, vec2(0.5)) * color; }
    , .{}, &.{});
    defer p.deinit();
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(testing.allocator);
    for (p.uniforms) |u| {
        try names.appendSlice(testing.allocator, u.name);
        try names.append(testing.allocator, ' ');
    }
    try testing.expectEqualStrings("flag s.f s.g sa[0].f sa[0].g sa[1].f sa[1].g u m color tex ", names.items);
    const u = p.uniformLocation("u[3]").?;
    try testing.expectEqualStrings("u", p.uniforms[u.index].name);
    try testing.expectEqual(@as(u32, 3), u.element);
    try testing.expectEqual(@as(u32, 0), p.uniformLocation("u").?.element);
    try testing.expectEqual(@as(u32, 0), p.uniformLocation("u[0]").?.element);
    try testing.expect(p.uniformLocation("u[4]") == null);
    try testing.expect(p.uniformLocation("unused") == null);
    try testing.expect(p.uniformLocation("s") == null);
    try testing.expectEqualStrings("sa[1].g", p.uniforms[p.uniformLocation("sa[1].g").?.index].name);
    try testing.expectEqualStrings("s.f", p.uniforms[p.uniformLocation("s.f").?.index].name);
    try testing.expectEqual(Type.vec4, p.uniforms[u.index].type);
    try testing.expectEqual(@as(u32, 4), p.uniforms[u.index].array_len);
    // 1 + 3 + 6 + 16 + 9 + 4 + 1 words.
    try testing.expectEqual(@as(u32, 40), p.uniform_slots);
}

// Runs a program over one vertex and one fragment.
const Harness = struct {
    program: *Program,
    exec: Exec,
    uniforms: [256]u32 = std.mem.zeroes([256]u32),
    varyings: [64]u32 = std.mem.zeroes([64]u32),

    fn init(self: *Harness, vsrc: []const u8, fsrc: []const u8, opts: Options) !void {
        self.* = .{ .program = try linkOk(vsrc, fsrc, opts, &.{}), .exec = undefined };
        self.exec = try Exec.init(testing.allocator, self.program, fake_sampler);
    }

    fn deinit(self: *Harness) void {
        self.exec.deinit();
        self.program.deinit();
    }

    fn setF(self: *Harness, name: []const u8, values: []const f32) void {
        const ref = self.program.uniformLocation(name).?;
        const u = self.program.uniforms[ref.index];
        const off = u.offset + ref.element * u.type.components();
        for (values, 0..) |v, k| self.uniforms[off + k] = @bitCast(v);
    }

    fn setI(self: *Harness, name: []const u8, v: i32) void {
        const ref = self.program.uniformLocation(name).?;
        const u = self.program.uniforms[ref.index];
        self.uniforms[u.offset + ref.element * u.type.components()] = @bitCast(v);
    }

    fn vertex(self: *Harness, attribs: []const [4]u32) VertexOut {
        var out: VertexOut = .{ .position = undefined, .point_size = 0, .varyings = &self.varyings };
        self.exec.runVertex(&.{ .attribs = attribs, .uniforms = &self.uniforms }, &out);
        return out;
    }

    fn fragment(self: *Harness, frag_coord: [4]f32) ?[4]f32 {
        var out: FragmentOut = .{};
        if (!self.exec.runFragment(&.{ .varyings = &self.varyings, .frag_coord = frag_coord, .uniforms = &self.uniforms }, &out)) return null;
        var c: [4]f32 = undefined;
        for (0..4) |k| c[k] = @bitCast(out.colors[0][k]);
        return c;
    }
};

fn fv(v: [4]f32) [4]u32 {
    return @bitCast(v);
}

// A 4x2 texture: texel (x, y) is (x/4, y/2, unit, 1).
const fake_sampler: Sampler = .{
    .ctx = @ptrFromInt(0x1000),
    .sample = struct {
        fn f(_: *anyopaque, unit: u32, _: SamplerDim, coord: [3]f32, _: ?f32, _: f32, _: ?f32) [4]u32 {
            const x = @floor(std.math.clamp(coord[0], 0, 0.999) * 4);
            const y = @floor(std.math.clamp(coord[1], 0, 0.999) * 2);
            return fv(.{ x / 4, y / 2, @floatFromInt(unit), 1 });
        }
    }.f,
    .fetch = struct {
        fn f(_: *anyopaque, unit: u32, _: SamplerDim, coord: [3]i32, _: i32) [4]u32 {
            return fv(.{ @as(f32, @floatFromInt(coord[0])) / 4, @as(f32, @floatFromInt(coord[1])) / 2, @floatFromInt(unit), 1 });
        }
    }.f,
    .size = struct {
        fn f(_: *anyopaque, _: u32, _: SamplerDim, _: i32) [3]i32 {
            return .{ 4, 2, 1 };
        }
    }.f,
};

fn expectColor(expected: [4]f32, got: ?[4]f32) !void {
    const c = got orelse return error.TestUnexpectedResult;
    for (0..4) |k| {
        if (@abs(expected[k] - c[k]) > 1e-5) {
            std.debug.print("expected {any}, got {any}\n", .{ expected, c });
            return error.TestUnexpectedResult;
        }
    }
}

test "glsl: run vertex and fragment" {
    var h: Harness = undefined;
    try h.init(
        \\attribute vec2 pos;
        \\attribute vec3 color;
        \\uniform mat4 mvp;
        \\varying vec3 v_color;
        \\varying float v_x;
        \\void main() {
        \\  v_color = color;
        \\  v_x = pos.x;
        \\  gl_Position = mvp * vec4(pos, 0.0, 1.0);
        \\}
    ,
        \\precision mediump float;
        \\varying vec3 v_color;
        \\varying float v_x;
        \\uniform float scale;
        \\void main() {
        \\  if (v_x < 0.0) discard;
        \\  gl_FragColor = vec4(v_color * scale, 1.0);
        \\}
    , .{});
    defer h.deinit();
    // mvp: scale by 2, translate x by 1 (column-major).
    h.setF("mvp", &.{ 2, 0, 0, 0, 0, 2, 0, 0, 0, 0, 2, 0, 1, 0, 0, 1 });
    h.setF("scale", &.{0.5});
    const out = h.vertex(&.{ fv(.{ 0.25, 0.5, 0, 0 }), fv(.{ 0.2, 0.4, 0.8, 0 }) });
    try testing.expectEqual([4]f32{ 1.5, 1.0, 0.0, 1.0 }, out.position);
    try testing.expectEqual(@as(f32, 1), out.point_size);
    try testing.expectEqual(@as(u32, 4), h.program.varying_slots);
    try expectColor(.{ 0.1, 0.2, 0.4, 1 }, h.fragment(.{ 0.5, 0.5, 0.5, 1 }));
    // A negative v_x discards.
    _ = h.vertex(&.{ fv(.{ -1, 0, 0, 0 }), fv(.{ 0, 0, 0, 0 }) });
    try testing.expect(h.fragment(.{ 0.5, 0.5, 0.5, 1 }) == null);
}

test "glsl: derivatives go through the hook" {
    var h: Harness = undefined;
    try h.init(
        \\attribute vec2 pos;
        \\varying vec2 v;
        \\void main() { v = pos; gl_Position = vec4(pos, 0.0, 1.0); }
    ,
        \\#extension GL_OES_standard_derivatives : enable
        \\precision mediump float;
        \\varying vec2 v;
        \\void main() {
        \\  vec2 a = dFdx(v);
        \\  gl_FragColor = vec4(a, dFdy(v.y), fwidth(v.x)) + dFdx(vec4(1.0));
        \\}
    , .{ .derivatives = true });
    defer h.deinit();
    _ = h.vertex(&.{fv(.{ 3, 5, 0, 0 })});
    // Without a hook derivatives are 0.
    try expectColor(.{ 0, 0, 0, 0 }, h.fragment(.{ 0.5, 0.5, 0.5, 1 }));

    const Rec = struct {
        sites: [8]u32 = undefined,
        values: [8]f32 = undefined,
        n: usize = 0,
        fn op(ctx: *anyopaque, site: u32, value: f32) [2]f32 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.sites[self.n] = site;
            self.values[self.n] = value;
            self.n += 1;
            return .{ value * 2, -value * 3 };
        }
    };
    var rec: Rec = .{};
    var out: FragmentOut = .{};
    try testing.expect(h.exec.runFragment(&.{
        .varyings = &h.varyings,
        .frag_coord = .{ 0.5, 0.5, 0.5, 1 },
        .uniforms = &h.uniforms,
        .deriv = .{ .ctx = &rec, .op = Rec.op },
    }, &out));
    var c: [4]f32 = undefined;
    for (0..4) |k| c[k] = @bitCast(out.colors[0][k]);
    // dFdx(v) = (6, 10); dFdy(v.y) = -15; fwidth(v.x) = 6 + 9; dFdx of the
    // constant goes through the hook too (ANGLE doesn't fold it): + 2 each.
    try expectColor(.{ 8, 12, -13, 17 }, c);
    try testing.expectEqual(@as(usize, 8), rec.n);
    try testing.expectEqualSlices(u32, &.{ 0, 1, 2, 3, 4, 5, 6, 7 }, &rec.sites);
    try testing.expectEqualSlices(f32, &.{ 3, 5, 5, 3, 1, 1, 1, 1 }, &rec.values);
}

test "glsl: statements, functions and builtins" {
    var h: Harness = undefined;
    try h.init("attribute vec4 p; void main() { gl_Position = p; }",
        \\precision highp float;
        \\uniform int n;
        \\struct L { vec3 dir; float k; };
        \\float sq(float x) { return x * x; }
        \\void twice(inout float x, out float y) { x = x * 2.0; y = x + 1.0; }
        \\vec3 shade(L l) { return l.dir * l.k; }
        \\const float PI = 3.14159265;
        \\float g = 2.0;
        \\void main() {
        \\  float acc = 0.0;
        \\  for (int i = 0; i < 10; i++) {
        \\    if (i == 2) continue;
        \\    if (i >= 5) break;
        \\    acc += float(i);
        \\  }
        \\  float a = 1.5; float b;
        \\  twice(a, b);
        \\  vec2 v = vec2(3.0, 4.0);
        \\  mat2 m = mat2(1.0, 2.0, 3.0, 4.0);
        \\  vec2 mv = m * v;
        \\  L l = L(vec3(1.0, 0.0, 0.0), 0.25);
        \\  g += 1.0;
        \\  float s = sin(PI / 2.0) + cos(0.0) + length(v) + sq(2.0) + pow(2.0, 3.0);
        \\  gl_FragColor = vec4(acc, a + b, mv.x + mv.y, s) + vec4(shade(l), g) * 0.0 + vec4(0.0, 0.0, 0.0, float(n) * 0.0);
        \\}
    , .{});
    defer h.deinit();
    _ = h.vertex(&.{fv(.{ 0, 0, 0, 1 })});
    // acc: 0+1+3+4 = 8; a = 3, b = 4; m*v = (1*3+3*4, 2*3+4*4) = (15, 22);
    // s = 1 + 1 + 5 + 4 + 8.
    try expectColor(.{ 8, 7, 37, 19 }, h.fragment(.{ 0, 0, 0, 1 }));
    // The global resets per invocation.
    try expectColor(.{ 8, 7, 37, 19 }, h.fragment(.{ 0, 0, 0, 1 }));
}

// Builds `head`, `open` n times, `mid`, `close` n times, `tail`.
fn nested(head: []const u8, open: []const u8, n: usize, mid: []const u8, close: []const u8, tail: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(testing.allocator);
    try out.appendSlice(testing.allocator, head);
    for (0..n) |_| try out.appendSlice(testing.allocator, open);
    try out.appendSlice(testing.allocator, mid);
    for (0..n) |_| try out.appendSlice(testing.allocator, close);
    try out.appendSlice(testing.allocator, tail);
    return out.toOwnedSlice(testing.allocator);
}

test "glsl: limits match Chrome, hostile nesting fails cleanly" {
    const vs = Stage.vertex;
    const too_complex = "ERROR: Expression too complex.\n";
    const Case = struct { head: []const u8, open: []const u8, n: usize, mid: []const u8, close: []const u8, tail: []const u8, log: []const u8 };
    const u = "uniform float u;\nvoid main(){ gl_Position = vec4(";
    const cases = [_]Case{
        // ANGLE's AST depth limit (256).
        .{ .head = u ++ "u", .open = "+u", .n = 251, .mid = "", .close = "", .tail = "); }", .log = "" },
        .{ .head = u ++ "u", .open = "+u", .n = 252, .mid = "", .close = "", .tail = "); }", .log = too_complex },
        .{ .head = "void main(){ ", .open = "{", .n = 252, .mid = " gl_Position = vec4(0.0); ", .close = "}", .tail = " }", .log = "" },
        .{ .head = "void main(){ ", .open = "{", .n = 253, .mid = " gl_Position = vec4(0.0); ", .close = "}", .tail = " }", .log = too_complex },
        .{ .head = u, .open = "-(", .n = 250, .mid = "u", .close = ")", .tail = "); }", .log = "" },
        .{ .head = u, .open = "-(", .n = 252, .mid = "u", .close = ")", .tail = "); }", .log = too_complex },
        // A nesting no real shader reaches, rejected before it can exhaust
        // the stack (Chrome accepts parentheses this deep).
        .{ .head = u, .open = "(", .n = 100000, .mid = "u", .close = ")", .tail = "); }", .log = too_complex },
        .{ .head = u, .open = "- ", .n = 100000, .mid = "u", .close = "", .tail = "); }", .log = too_complex },
        .{ .head = u ++ "u", .open = "+u", .n = 100000, .mid = "", .close = "", .tail = "); }", .log = too_complex },
        // The preprocessor's limits.
        .{ .head = "#define F(x) x\nvoid main() { float y = ", .open = "F(", .n = 1000, .mid = "1.0", .close = ")", .tail = "; gl_Position = vec4(y); }", .log = "" },
        .{ .head = "#define F(x) x\nvoid main() { float y = ", .open = "F(", .n = 1001, .mid = "1.0", .close = ")", .tail = "; gl_Position = vec4(y); }", .log = "ERROR: 0:2: ')' : macro invocation chain too deep\nERROR: 0:2: ';' : syntax error\n" },
        .{ .head = "#if ", .open = "(", .n = 9995, .mid = "1", .close = ")", .tail = "\n#endif\nvoid main() { gl_Position = vec4(0.0); }", .log = "" },
        .{ .head = "#if ", .open = "(", .n = 9998, .mid = "1", .close = ")", .tail = "\n#endif\nvoid main() { gl_Position = vec4(0.0); }", .log = "ERROR: 0:1: 'memory exhausted' : invalid expression\nERROR: 0:1: '' : out of memory\nERROR: 0:1: '1' : unexpected token after conditional expression\n" },
        .{ .head = "#if ", .open = "!", .n = 10002, .mid = "1", .close = "", .tail = "\n#endif\nvoid main() { gl_Position = vec4(0.0); }", .log = "ERROR: 0:1: 'memory exhausted' : invalid expression\nERROR: 0:1: '' : out of memory\nERROR: 0:1: '!' : unexpected token after conditional expression\n" },
        .{ .head = "", .open = "#if 1\n", .n = 20000, .mid = "void main() { gl_Position = vec4(0.0); }\n", .close = "#endif\n", .tail = "", .log = "" },
    };
    for (cases) |c| {
        const src = try nested(c.head, c.open, c.n, c.mid, c.close, c.tail);
        defer testing.allocator.free(src);
        try expectCompileLog(vs, src, .{}, c.log);
    }
    // Twenty thousand chained macros.
    {
        var src: std.ArrayList(u8) = .empty;
        defer src.deinit(testing.allocator);
        for (0..20000) |k| try src.print(testing.allocator, "#define M{d} M{d}\n", .{ k, k + 1 });
        try src.appendSlice(testing.allocator, "void main() { float M0 = 1.0; gl_Position = vec4(M0); }");
        try expectCompileLog(vs, src.items, .{}, "");
    }
    // Call depth: f256 is the first function 256 calls deep.
    {
        var src: std.ArrayList(u8) = .empty;
        defer src.deinit(testing.allocator);
        try src.appendSlice(testing.allocator, "float f0() { return 1.0; }\n");
        for (1..300) |k| try src.print(testing.allocator, "float f{d}() {{ return f{d}(); }}\n", .{ k, k - 1 });
        try src.appendSlice(testing.allocator, "void main() { gl_Position = vec4(f299()); }");
        try expectCompileLog(vs, src.items, .{}, "ERROR: Call stack too deep (larger than 256) in function: f256\n");
    }
    try testing.expectEqual(@as(usize, 0), log_failures);
}

test "glsl: many parameters, nested calls of one function" {
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(testing.allocator);
    try src.appendSlice(testing.allocator, "precision highp float;\nfloat f(");
    for (0..70) |k| try src.print(testing.allocator, "{s}float a{d}", .{ if (k > 0) ", " else "", k });
    try src.appendSlice(testing.allocator, ") { return a0 + a69 * 2.0; }\nfloat g(float x, float y) { return x - y; }\n");
    try src.appendSlice(testing.allocator, "void main() { gl_FragColor = vec4(f(");
    for (0..70) |k| try src.print(testing.allocator, "{s}{d}.0", .{ if (k > 0) ", " else "", k });
    // g(g(10, 3), g(4, 1)): the inner calls reuse g's parameters.
    try src.appendSlice(testing.allocator, "), g(g(10.0, 3.0), g(4.0, 1.0)), 0.0, 1.0); }");
    var h: Harness = undefined;
    try h.init("attribute vec4 p; void main() { gl_Position = p; }", src.items, .{});
    defer h.deinit();
    _ = h.vertex(&.{fv(.{ 0, 0, 0, 1 })});
    try expectColor(.{ 138, 4, 0, 1 }, h.fragment(.{ 0, 0, 0, 1 }));
}

test "glsl: textures and loop budget" {
    var h: Harness = undefined;
    try h.init("attribute vec4 p; varying vec2 uv; void main() { uv = p.xy; gl_Position = p; }",
        \\precision mediump float;
        \\uniform sampler2D t0;
        \\uniform sampler2D t1;
        \\varying vec2 uv;
        \\void main() { gl_FragColor = texture2D(t0, uv) + texture2D(t1, uv) * vec4(0.0, 0.0, 1.0, 0.0); }
    , .{});
    defer h.deinit();
    h.setI("t0", 0);
    h.setI("t1", 3);
    _ = h.vertex(&.{fv(.{ 0.6, 0.7, 0, 1 })});
    try expectColor(.{ 0.5, 0.5, 3, 1 }, h.fragment(.{ 0, 0, 0, 1 }));

    var h2: Harness = undefined;
    try h2.init("#version 300 es\nin vec4 p; void main() { gl_Position = p; }",
        \\#version 300 es
        \\precision highp float;
        \\uniform int n;
        \\out vec4 o;
        \\void main() {
        \\  int i = 0;
        \\  while (i < n) { i++; }
        \\  o = vec4(float(i), 0.0, 0.0, 1.0);
        \\}
    , .{ .webgl2 = true });
    defer h2.deinit();
    h2.setI("n", 1000);
    _ = h2.vertex(&.{fv(.{ 0, 0, 0, 1 })});
    try expectColor(.{ 1000, 0, 0, 1 }, h2.fragment(.{ 0, 0, 0, 1 }));
    // An endless loop discards.
    h2.setI("n", std.math.maxInt(i32));
    try testing.expect(h2.fragment(.{ 0, 0, 0, 1 }) == null);
}

test "glsl: 300x150 quad performance" {
    var h: Harness = undefined;
    try h.init("attribute vec4 p; varying vec2 uv; void main() { uv = p.xy; gl_Position = p; }",
        \\precision mediump float;
        \\varying vec2 uv;
        \\uniform float t;
        \\void main() {
        \\  vec3 c = 0.5 + 0.5 * cos(t + uv.xyx + vec3(0.0, 2.0, 4.0));
        \\  gl_FragColor = vec4(c * fract(sin(dot(uv, vec2(12.9898, 78.233))) * 43758.5453), 1.0);
        \\}
    , .{});
    defer h.deinit();
    const start: std.Io.Timestamp = .now(testing.io, .awake);
    for (0..150) |y| {
        for (0..300) |x| {
            h.varyings[0] = @bitCast(@as(f32, @floatFromInt(x)) / 300);
            h.varyings[1] = @bitCast(@as(f32, @floatFromInt(y)) / 150);
            _ = h.fragment(.{ @floatFromInt(x), @floatFromInt(y), 0, 1 });
        }
    }
    const ms = start.durationTo(.now(testing.io, .awake)).toMilliseconds();
    try testing.expect(ms < 1000);
}
test "glsl: uniform order matches Chrome" {
    const Case = struct { vs: []const u8, fs: []const u8, gl2: bool, names: []const u8 };
    const cases = [_]Case{
        .{ .vs = "uniform float a; uniform float b; uniform float c;\nvoid main() { gl_Position = vec4(a, b, c, 1.0); }", .fs = "precision mediump float;\nvoid main() { gl_FragColor = vec4(1.0); }", .gl2 = false, .names = "a b c" },
        .{ .vs = "uniform float a; uniform float b; uniform float c;\nvoid main() { gl_Position = vec4(c, b, a, 1.0); }", .fs = "precision mediump float;\nvoid main() { gl_FragColor = vec4(1.0); }", .gl2 = false, .names = "a b c" },
        .{ .vs = "void main() { gl_Position = vec4(0.0); }", .fs = "precision mediump float;\nuniform float a; uniform float b; uniform float c;\nvoid main() { gl_FragColor = vec4(a, b, c, 1.0); }", .gl2 = false, .names = "a b c" },
        .{ .vs = "void main() { gl_Position = vec4(0.0); }", .fs = "precision mediump float;\nuniform float a; uniform float b; uniform float c;\nvoid main() { gl_FragColor = vec4(c, b, a, 1.0); }", .gl2 = false, .names = "a b c" },
        .{ .vs = "void main() { gl_Position = vec4(0.0); }", .fs = "precision mediump float;\nuniform vec3 lc; uniform float alpha;\nvoid main() { gl_FragColor = vec4(lc, alpha); }", .gl2 = false, .names = "alpha lc" },
        .{ .vs = "void main() { gl_Position = vec4(0.0); }", .fs = "precision mediump float;\nuniform float alpha; uniform vec3 lc;\nvoid main() { gl_FragColor = vec4(lc, alpha); }", .gl2 = false, .names = "alpha lc" },
        .{ .vs = "uniform vec3 lc; uniform float alpha;\nvoid main() { gl_Position = vec4(lc, alpha); }", .fs = "precision mediump float;\nvoid main() { gl_FragColor = vec4(1.0); }", .gl2 = false, .names = "lc alpha" },
        .{ .vs = "void main() { gl_Position = vec4(0.0); }", .fs = "precision mediump float;\nuniform vec4 x; uniform vec2 y; uniform float z;\nvoid main() { gl_FragColor = x + vec4(y, z, 0.0); }", .gl2 = false, .names = "z y x" },
        .{ .vs = "uniform vec4 x; uniform vec2 y; uniform float z;\nvoid main() { gl_Position = x + vec4(y, z, 0.0); }", .fs = "precision mediump float;\nvoid main() { gl_FragColor = vec4(1.0); }", .gl2 = false, .names = "x y z" },
        .{ .vs = "void main() { gl_Position = vec4(0.0); }", .fs = "precision mediump float;\nuniform float zz; uniform float aa;\nvoid main() { gl_FragColor = vec4(zz, aa, 0.0, 1.0); }", .gl2 = false, .names = "zz aa" },
        .{ .vs = "uniform float zz; uniform float aa;\nvoid main() { gl_Position = vec4(zz, aa, 0.0, 1.0); }", .fs = "precision mediump float;\nvoid main() { gl_FragColor = vec4(1.0); }", .gl2 = false, .names = "zz aa" },
        .{ .vs = "void main() { gl_Position = vec4(0.0); }", .fs = "precision mediump float;\nuniform mat4 m; uniform vec3 v; uniform int i; uniform float f; uniform vec2 w; uniform bool b;\nvoid main() { gl_FragColor = m[0] + vec4(v, float(i)) + vec4(f, w, b ? 1.0 : 0.0); }", .gl2 = false, .names = "i f b w v m" },
        .{ .vs = "uniform mat4 m; uniform vec3 v; uniform int i; uniform float f; uniform vec2 w; uniform bool b;\nvoid main() { gl_Position = m[0] + vec4(v, float(i)) + vec4(f, w, b ? 1.0 : 0.0); }", .fs = "precision mediump float;\nvoid main() { gl_FragColor = vec4(1.0); }", .gl2 = false, .names = "b m v i f w" },
        .{ .vs = "void main() { gl_Position = vec4(0.0); }", .fs = "precision mediump float;\nuniform bool b; uniform vec2 w; uniform float f; uniform int i; uniform vec3 v; uniform mat4 m;\nvoid main() { gl_FragColor = m[0] + vec4(v, float(i)) + vec4(f, w, b ? 1.0 : 0.0); }", .gl2 = false, .names = "b f i w v m" },
        .{ .vs = "uniform bool b; uniform vec2 w; uniform float f; uniform int i; uniform vec3 v; uniform mat4 m;\nvoid main() { gl_Position = m[0] + vec4(v, float(i)) + vec4(f, w, b ? 1.0 : 0.0); }", .fs = "precision mediump float;\nvoid main() { gl_FragColor = vec4(1.0); }", .gl2 = false, .names = "b w f i v m" },
        .{ .vs = "uniform float s1; uniform float v1;\nvoid main() { gl_Position = vec4(s1, v1, 0.0, 1.0); }", .fs = "precision highp float;\nuniform float f1; uniform float s1;\nvoid main() { gl_FragColor = vec4(f1, s1, 0.0, 1.0); }", .gl2 = false, .names = "s1 v1 f1" },
        .{ .vs = "#version 300 es\nuniform mat4 m; uniform vec3 v; uniform int i; uniform float f; uniform vec2 w; uniform bool b; uniform uint u;\nvoid main() { gl_Position = m[0] + vec4(v, float(i)) + vec4(f, w, b ? 1.0 : float(u)); }", .fs = "#version 300 es\nprecision mediump float; out vec4 o; void main() { o = vec4(1.0); }", .gl2 = true, .names = "b m v i f w u" },
        .{ .vs = "#version 300 es\nvoid main() { gl_Position = vec4(0.0); }", .fs = "#version 300 es\nprecision mediump float; out vec4 o;\nuniform mat4 m; uniform vec3 v; uniform int i; uniform float f; uniform vec2 w; uniform bool b; uniform uint u;\nvoid main() { o = m[0] + vec4(v, float(i)) + vec4(f, w, b ? 1.0 : float(u)); }", .gl2 = true, .names = "i f b u w v m" },
        .{ .vs = "void main() { gl_Position = vec4(0.0); }", .fs = "precision highp float;\nprecision highp int;\nuniform mat4 m; uniform vec3 v; uniform int i; uniform float f; uniform vec2 w; uniform bool b;\nvoid main() { gl_FragColor = m[0] + vec4(v, float(i)) + vec4(f, w, b ? 1.0 : 0.0); }", .gl2 = false, .names = "b m v i f w" },
        .{ .vs = "void main() { gl_Position = vec4(0.0); }", .fs = "precision highp float;\nuniform mat4 m; uniform vec3 v; uniform int i; uniform float f; uniform vec2 w; uniform bool b;\nvoid main() { gl_FragColor = m[0] + vec4(v, float(i)) + vec4(f, w, b ? 1.0 : 0.0); }", .gl2 = false, .names = "i b m v f w" },
        .{ .vs = "precision mediump float;\nprecision mediump int;\nuniform mat4 m; uniform vec3 v; uniform int i; uniform float f; uniform vec2 w; uniform bool b;\nvoid main() { gl_Position = m[0] + vec4(v, float(i)) + vec4(f, w, b ? 1.0 : 0.0); }", .fs = "precision mediump float;\nvoid main() { gl_FragColor = vec4(1.0); }", .gl2 = false, .names = "i f b w v m" },
        .{ .vs = "void main() { gl_Position = vec4(0.0); }", .fs = "precision mediump float;\nuniform highp mat4 m; uniform highp vec3 v; uniform int i; uniform float f; uniform vec2 w; uniform bool b;\nvoid main() { gl_FragColor = m[0] + vec4(v, float(i)) + vec4(f, w, b ? 1.0 : 0.0); }", .gl2 = false, .names = "i f b w m v" },
        .{ .vs = "void main() { gl_Position = vec4(0.0); }", .fs = "precision lowp float;\nprecision lowp int;\nuniform mat4 m; uniform vec3 v; uniform int i; uniform float f; uniform vec2 w; uniform bool b;\nvoid main() { gl_FragColor = m[0] + vec4(v, float(i)) + vec4(f, w, b ? 1.0 : 0.0); }", .gl2 = false, .names = "i f b w v m" },
        .{ .vs = "void main() { gl_Position = vec4(0.0); }", .fs = "precision mediump float;\nuniform vec4 a4[2]; uniform float f2[3]; uniform vec2 w; uniform float f;\nvoid main() { gl_FragColor = a4[1] + vec4(f2[2], w, f); }", .gl2 = false, .names = "f w f2 a4" },
        .{ .vs = "void main() { gl_Position = vec4(0.0); }", .fs = "precision mediump float;\nstruct S { vec3 p; float q; };\nuniform vec4 x; uniform S s; uniform float f;\nvoid main() { gl_FragColor = x + vec4(s.p, s.q + f); }", .gl2 = false, .names = "f x s.p s.q" },
        .{ .vs = "void main() { gl_Position = vec4(0.0); }", .fs = "precision mediump float;\nuniform sampler2D t2; uniform vec3 v; uniform samplerCube tc; uniform float f; uniform sampler2D t1;\nvoid main() { gl_FragColor = texture2D(t2, v.xy) + textureCube(tc, v) + texture2D(t1, vec2(f)); }", .gl2 = false, .names = "f v t2 tc t1" },
        .{ .vs = "uniform sampler2D t2; uniform vec3 v; uniform float f; uniform sampler2D t1;\nvoid main() { gl_Position = texture2D(t2, v.xy) + texture2D(t1, vec2(f)); }", .fs = "precision mediump float;\nvoid main() { gl_FragColor = vec4(1.0); }", .gl2 = false, .names = "v f t2 t1" },
        .{ .vs = "uniform bvec3 b3; uniform float f; uniform bool b; uniform bvec2 b2; uniform vec2 w;\nvoid main() { gl_Position = vec4(b3.x ? 1.0 : 0.0, b ? f : 0.0, b2.y ? 1.0 : 0.0, w.x); }", .fs = "precision mediump float;\nvoid main() { gl_FragColor = vec4(1.0); }", .gl2 = false, .names = "b b2 b3 f w" },
        .{ .vs = "uniform ivec2 i2; uniform float f; uniform int i; uniform ivec4 i4;\nvoid main() { gl_Position = vec4(float(i2.x), f, float(i), float(i4.w)); }", .fs = "precision mediump float;\nvoid main() { gl_FragColor = vec4(1.0); }", .gl2 = false, .names = "i2 f i i4" },
        .{ .vs = "struct S { float f; vec2 g; };\nuniform S s;\nuniform S sa[2];\nuniform vec4 u[4];\nuniform mat3 m;\nuniform float unused;\nuniform bool flag;\nvoid main() { gl_Position = u[1] + vec4(s.f + sa[1].g.x) + vec4(m[0], 1.0) + vec4(flag ? 1.0 : 0.0); }", .fs = "precision mediump float;\nuniform sampler2D tex;\nuniform vec4 color;\nvoid main() { gl_FragColor = texture2D(tex, vec2(0.5)) * color; }", .gl2 = false, .names = "flag s.f s.g sa[0].f sa[0].g sa[1].f sa[1].g u m color tex" },
        .{ .vs = "uniform mat3 m; uniform float a[3];\nvoid main() { gl_Position = vec4(m[0], a[2]); }", .fs = "precision mediump float;\nstruct S{vec2 x;float y;}; uniform S s; uniform sampler2D t; uniform bool b; uniform ivec3 iv;\nvoid main() { gl_FragColor = vec4(s.x, s.y, b ? 1.0 : float(iv.z)) + texture2D(t, s.x); }", .gl2 = false, .names = "m a b iv s.x s.y t" },
        .{ .vs = "void main() { gl_Position = vec4(0.0); }", .fs = "precision mediump float;\nstruct S{float y;}; uniform S s; uniform highp vec4 h; uniform float f;\nvoid main() { gl_FragColor = h + vec4(s.y, f, 0.0, 0.0); }", .gl2 = false, .names = "f s.y h" },
        .{ .vs = "void main() { gl_Position = vec4(0.0); }", .fs = "precision mediump float;\nstruct S{float y;}; uniform highp vec4 h; uniform S s; uniform float f;\nvoid main() { gl_FragColor = h + vec4(s.y, f, 0.0, 0.0); }", .gl2 = false, .names = "f s.y h" },
        .{ .vs = "struct S{mediump float y;}; uniform S s; uniform float f; uniform mediump vec2 w;\nvoid main() { gl_Position = vec4(s.y, f, w); }", .fs = "precision mediump float;\nvoid main() { gl_FragColor = vec4(1.0); }", .gl2 = false, .names = "w s.y f" },
        .{ .vs = "void main() { gl_Position = vec4(0.0); }", .fs = "precision mediump float;\nstruct S{float y;}; struct T{highp vec2 z;}; uniform T t; uniform S s; uniform vec3 v; uniform highp float h;\nvoid main() { gl_FragColor = vec4(t.z, s.y, h) + vec4(v, 1.0); }", .gl2 = false, .names = "v t.z s.y h" },
        .{ .vs = "void main() { gl_Position = vec4(0.0); }", .fs = "precision mediump float;\nstruct S{float y;}; uniform S sa[2]; uniform vec3 v;\nvoid main() { gl_FragColor = vec4(sa[1].y, v); }", .gl2 = false, .names = "v sa[0].y sa[1].y" },
        .{ .vs = "void main() { gl_Position = vec4(0.0); }", .fs = "precision mediump float;\nstruct S{float y;}; struct T{vec4 a; vec4 b;}; uniform S s; uniform T t;\nvoid main() { gl_FragColor = vec4(s.y) + t.a + t.b; }", .gl2 = false, .names = "s.y t.a t.b" },
        .{ .vs = "void main() { gl_Position = vec4(0.0); }", .fs = "precision mediump float;\nstruct S{float y;}; struct T{vec4 a; vec4 b;}; uniform T t; uniform S s;\nvoid main() { gl_FragColor = vec4(s.y) + t.a + t.b; }", .gl2 = false, .names = "t.a t.b s.y" },
        .{ .vs = "struct S{float y;}; uniform S s; uniform float f;\nvoid main() { gl_Position = vec4(s.y, f, 0.0, 1.0); }", .fs = "precision mediump float;\nstruct T{float z;}; uniform T t; uniform float g;\nvoid main() { gl_FragColor = vec4(t.z, g, 0.0, 1.0); }", .gl2 = false, .names = "s.y f g t.z" },
        .{ .vs = "#version 300 es\nstruct S{float y; int k;}; uniform S s; uniform mat2 m; uniform bool b;\nvoid main() { gl_Position = vec4(s.y, float(s.k), m[0]) * (b ? 1.0 : 0.0); }", .fs = "#version 300 es\nprecision mediump float; out vec4 o; void main() { o = vec4(1.0); }", .gl2 = true, .names = "b s.y s.k m" },
        .{ .vs = "uniform mat4 m; uniform vec3 v; uniform int i;\nattribute vec3 p;\nvoid main() { gl_Position = m * vec4(p + v, float(i)); }", .fs = "precision mediump float;\nuniform vec3 lc; uniform float alpha;\nvoid main() { gl_FragColor = vec4(lc, alpha); }", .gl2 = false, .names = "m v i alpha lc" },
    };
    for (cases) |c| {
        const p = try linkOk(c.vs, c.fs, .{ .webgl2 = c.gl2 }, &.{});
        defer p.deinit();
        var names: std.ArrayList(u8) = .empty;
        defer names.deinit(testing.allocator);
        for (p.uniforms, 0..) |u, k| {
            if (k > 0) try names.append(testing.allocator, ' ');
            try names.appendSlice(testing.allocator, u.name);
        }
        try testing.expectEqualStrings(c.names, names.items);
    }
}
