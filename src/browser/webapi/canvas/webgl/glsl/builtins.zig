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

//! The built-in functions of GLSL ES 1.00 and 3.00: overload resolution for
//! the compiler, and evaluation for the interpreter.

const std = @import("std");

const ir = @import("ir.zig");
const types = @import("types.zig");
const fmath = @import("fmath.zig");
const interp = @import("interp.zig");

const Ty = types.Ty;
const Type = types.Type;
const Node = ir.Node;
const Machine = interp.Machine;
const f = interp.f;
const w = interp.w;
const i = interp.i;
const wi = interp.wi;

pub const Builtin = enum(u16) {
    radians,
    degrees,
    sin,
    cos,
    tan,
    asin,
    acos,
    atan,
    atan2,
    sinh,
    cosh,
    tanh,
    asinh,
    acosh,
    atanh,
    pow,
    exp,
    log,
    exp2,
    log2,
    sqrt,
    inversesqrt,
    abs_f,
    abs_i,
    sign_f,
    sign_i,
    floor,
    ceil,
    trunc,
    round,
    round_even,
    fract,
    mod,
    modf,
    min_f,
    min_i,
    min_u,
    max_f,
    max_i,
    max_u,
    clamp_f,
    clamp_i,
    clamp_u,
    mix_f,
    mix_b,
    step,
    smoothstep,
    isnan,
    isinf,
    bits, // floatBitsToInt and friends: the same bits
    pack_snorm,
    unpack_snorm,
    pack_unorm,
    unpack_unorm,
    pack_half,
    unpack_half,
    length,
    distance,
    dot,
    cross,
    normalize,
    faceforward,
    reflect,
    refract,
    matrix_comp_mult,
    outer_product,
    transpose,
    determinant,
    inverse,
    less_than,
    less_equal,
    greater_than,
    greater_equal,
    equal,
    not_equal,
    any,
    all,
    not_,
    dfdx,
    dfdy,
    fwidth,
};

pub const Stage = enum { vertex, fragment };

pub const Ctx = struct {
    version: u32,
    stage: Stage,
    // OES_standard_derivatives: supported by the context, enabled by the shader.
    derivatives_supported: bool = false,
    derivatives_enabled: bool = false,
    lod_supported: bool = false,
    lod_enabled: bool = false,
};

pub const Resolved = struct {
    id: Builtin,
    ret: Ty,
    // Bit k: argument k is a scalar applied to every component.
    flags: u8 = 0,
    // Per builtin: the operand base, matrix shape...
    imm: u32 = 0,
    // The generic size: the component count of the vector arguments.
    n: u32 = 1,
};

pub const TexResolved = struct {
    op: ir.TexOp,
    flags: u8,
    dim: types.SamplerDim,
    ret: Ty,
    // Coordinate components.
    coord_n: u32,
    result: types.Base,
};

pub const Result = union(enum) {
    // Not the name of a built-in function (for this version and stage).
    none,
    // A built-in, but no overload takes these arguments.
    no_match,
    // A function of an extension the shader didn't enable.
    disabled: []const u8,
    func: Resolved,
    tex: TexResolved,
};

const Entry = struct { []const u8, Builtin, []const u8, u16, u32 };

// name, id, "ret:params", minimum version, imm.
// Codes: g genType (float..vec4), f float, gi/gu/gb genIType/genUType/genBType,
// i/u/b scalars, vf/vi/vu/vb vectors of 2..4, m any matrix, sm square
// matrix, mT the transposed matrix, v2/v3 exact vectors.
const table = [_]Entry{
    .{ "radians", .radians, "g:g", 100, 0 },
    .{ "degrees", .degrees, "g:g", 100, 0 },
    .{ "sin", .sin, "g:g", 100, 0 },
    .{ "cos", .cos, "g:g", 100, 0 },
    .{ "tan", .tan, "g:g", 100, 0 },
    .{ "asin", .asin, "g:g", 100, 0 },
    .{ "acos", .acos, "g:g", 100, 0 },
    .{ "atan", .atan2, "g:g,g", 100, 0 },
    .{ "atan", .atan, "g:g", 100, 0 },
    .{ "sinh", .sinh, "g:g", 300, 0 },
    .{ "cosh", .cosh, "g:g", 300, 0 },
    .{ "tanh", .tanh, "g:g", 300, 0 },
    .{ "asinh", .asinh, "g:g", 300, 0 },
    .{ "acosh", .acosh, "g:g", 300, 0 },
    .{ "atanh", .atanh, "g:g", 300, 0 },
    .{ "pow", .pow, "g:g,g", 100, 0 },
    .{ "exp", .exp, "g:g", 100, 0 },
    .{ "log", .log, "g:g", 100, 0 },
    .{ "exp2", .exp2, "g:g", 100, 0 },
    .{ "log2", .log2, "g:g", 100, 0 },
    .{ "sqrt", .sqrt, "g:g", 100, 0 },
    .{ "inversesqrt", .inversesqrt, "g:g", 100, 0 },
    .{ "abs", .abs_f, "g:g", 100, 0 },
    .{ "abs", .abs_i, "gi:gi", 300, 0 },
    .{ "sign", .sign_f, "g:g", 100, 0 },
    .{ "sign", .sign_i, "gi:gi", 300, 0 },
    .{ "floor", .floor, "g:g", 100, 0 },
    .{ "ceil", .ceil, "g:g", 100, 0 },
    .{ "trunc", .trunc, "g:g", 300, 0 },
    .{ "round", .round, "g:g", 300, 0 },
    .{ "roundEven", .round_even, "g:g", 300, 0 },
    .{ "fract", .fract, "g:g", 100, 0 },
    .{ "mod", .mod, "g:g,g", 100, 0 },
    .{ "mod", .mod, "g:g,f", 100, 0 },
    .{ "modf", .modf, "g:g,g", 300, 0 },
    .{ "min", .min_f, "g:g,g", 100, 0 },
    .{ "min", .min_f, "g:g,f", 100, 0 },
    .{ "min", .min_i, "gi:gi,gi", 300, 0 },
    .{ "min", .min_i, "gi:gi,i", 300, 0 },
    .{ "min", .min_u, "gu:gu,gu", 300, 0 },
    .{ "min", .min_u, "gu:gu,u", 300, 0 },
    .{ "max", .max_f, "g:g,g", 100, 0 },
    .{ "max", .max_f, "g:g,f", 100, 0 },
    .{ "max", .max_i, "gi:gi,gi", 300, 0 },
    .{ "max", .max_i, "gi:gi,i", 300, 0 },
    .{ "max", .max_u, "gu:gu,gu", 300, 0 },
    .{ "max", .max_u, "gu:gu,u", 300, 0 },
    .{ "clamp", .clamp_f, "g:g,g,g", 100, 0 },
    .{ "clamp", .clamp_f, "g:g,f,f", 100, 0 },
    .{ "clamp", .clamp_i, "gi:gi,gi,gi", 300, 0 },
    .{ "clamp", .clamp_i, "gi:gi,i,i", 300, 0 },
    .{ "clamp", .clamp_u, "gu:gu,gu,gu", 300, 0 },
    .{ "clamp", .clamp_u, "gu:gu,u,u", 300, 0 },
    .{ "mix", .mix_f, "g:g,g,g", 100, 0 },
    .{ "mix", .mix_f, "g:g,g,f", 100, 0 },
    .{ "mix", .mix_b, "g:g,g,gb", 300, 0 },
    .{ "step", .step, "g:g,g", 100, 0 },
    .{ "step", .step, "g:f,g", 100, 0 },
    .{ "smoothstep", .smoothstep, "g:g,g,g", 100, 0 },
    .{ "smoothstep", .smoothstep, "g:f,f,g", 100, 0 },
    .{ "isnan", .isnan, "gb:g", 300, 0 },
    .{ "isinf", .isinf, "gb:g", 300, 0 },
    .{ "floatBitsToInt", .bits, "gi:g", 300, 0 },
    .{ "floatBitsToUint", .bits, "gu:g", 300, 0 },
    .{ "intBitsToFloat", .bits, "g:gi", 300, 0 },
    .{ "uintBitsToFloat", .bits, "g:gu", 300, 0 },
    .{ "packSnorm2x16", .pack_snorm, "u:v2", 300, 0 },
    .{ "unpackSnorm2x16", .unpack_snorm, "v2:u", 300, 0 },
    .{ "packUnorm2x16", .pack_unorm, "u:v2", 300, 0 },
    .{ "unpackUnorm2x16", .unpack_unorm, "v2:u", 300, 0 },
    .{ "packHalf2x16", .pack_half, "u:v2", 300, 0 },
    .{ "unpackHalf2x16", .unpack_half, "v2:u", 300, 0 },
    .{ "length", .length, "f:g", 100, 0 },
    .{ "distance", .distance, "f:g,g", 100, 0 },
    .{ "dot", .dot, "f:g,g", 100, 0 },
    .{ "cross", .cross, "v3:v3,v3", 100, 0 },
    .{ "normalize", .normalize, "g:g", 100, 0 },
    .{ "faceforward", .faceforward, "g:g,g,g", 100, 0 },
    .{ "reflect", .reflect, "g:g,g", 100, 0 },
    .{ "refract", .refract, "g:g,g,f", 100, 0 },
    .{ "matrixCompMult", .matrix_comp_mult, "m:m,m", 100, 0 },
    .{ "transpose", .transpose, "mT:m", 300, 0 },
    .{ "determinant", .determinant, "f:sm", 300, 0 },
    .{ "inverse", .inverse, "sm:sm", 300, 0 },
    .{ "lessThan", .less_than, "vb:vf,vf", 100, 0 },
    .{ "lessThan", .less_than, "vb:vi,vi", 100, 1 },
    .{ "lessThan", .less_than, "vb:vu,vu", 300, 2 },
    .{ "lessThanEqual", .less_equal, "vb:vf,vf", 100, 0 },
    .{ "lessThanEqual", .less_equal, "vb:vi,vi", 100, 1 },
    .{ "lessThanEqual", .less_equal, "vb:vu,vu", 300, 2 },
    .{ "greaterThan", .greater_than, "vb:vf,vf", 100, 0 },
    .{ "greaterThan", .greater_than, "vb:vi,vi", 100, 1 },
    .{ "greaterThan", .greater_than, "vb:vu,vu", 300, 2 },
    .{ "greaterThanEqual", .greater_equal, "vb:vf,vf", 100, 0 },
    .{ "greaterThanEqual", .greater_equal, "vb:vi,vi", 100, 1 },
    .{ "greaterThanEqual", .greater_equal, "vb:vu,vu", 300, 2 },
    .{ "equal", .equal, "vb:vf,vf", 100, 0 },
    .{ "equal", .equal, "vb:vi,vi", 100, 1 },
    .{ "equal", .equal, "vb:vu,vu", 300, 2 },
    .{ "equal", .equal, "vb:vb,vb", 100, 3 },
    .{ "notEqual", .not_equal, "vb:vf,vf", 100, 0 },
    .{ "notEqual", .not_equal, "vb:vi,vi", 100, 1 },
    .{ "notEqual", .not_equal, "vb:vu,vu", 300, 2 },
    .{ "notEqual", .not_equal, "vb:vb,vb", 100, 3 },
    .{ "any", .any, "b:vb", 100, 0 },
    .{ "all", .all, "b:vb", 100, 0 },
    .{ "not", .not_, "vb:vb", 100, 0 },
    .{ "dFdx", .dfdx, "g:g", 100, 0 },
    .{ "dFdy", .dfdy, "g:g", 100, 0 },
    .{ "fwidth", .fwidth, "g:g", 100, 0 },
};

fn isDerivative(id: Builtin) bool {
    return id == .dfdx or id == .dfdy or id == .fwidth;
}

/// Whether `name` names a built-in function in this version (for "built-in
/// functions cannot be redefined").
pub fn isName(name: []const u8, version: u32) bool {
    for (table) |e| {
        if (e[3] <= version and std.mem.eql(u8, e[0], name)) return true;
    }
    return isTextureName(name, version) or (version >= 300 and std.mem.eql(u8, name, "outerProduct"));
}

pub fn resolve(name: []const u8, args: []const Ty, ctx: Ctx) Result {
    if (resolveTexture(name, args, ctx)) |r| return r;
    if (std.mem.eql(u8, name, "outerProduct") and ctx.version >= 300) {
        if (args.len != 2 or !isFloatVec(args[0]) or !isFloatVec(args[1])) return .no_match;
        return .{ .func = .{
            .id = .outer_product,
            .ret = Ty.of(Type.mat(args[1].basic.rows(), args[0].basic.rows())),
            .imm = args[0].basic.rows() | (args[1].basic.rows() << 8),
        } };
    }
    var known = false;
    for (table) |e| {
        if (e[3] > ctx.version or !std.mem.eql(u8, e[0], name)) continue;
        if (isDerivative(e[1])) {
            if (ctx.stage != .fragment) continue;
            if (ctx.version == 100) {
                if (!ctx.derivatives_supported) continue;
                if (!ctx.derivatives_enabled) return .{ .disabled = "GL_OES_standard_derivatives" };
            }
        }
        known = true;
        if (match(e[2], args)) |m| {
            var r = m;
            r.id = e[1];
            r.imm = if (e[4] != 0 or r.imm == 0) e[4] else r.imm;
            return .{ .func = r };
        }
    }
    return if (known) .no_match else .none;
}

fn isFloatVec(t: Ty) bool {
    return t.isBasic() and t.basic.base() == .float and t.basic.isVector();
}

fn match(sig: []const u8, args: []const Ty) ?Resolved {
    const colon = std.mem.indexOfScalar(u8, sig, ':').?;
    const ret_code = sig[0..colon];
    var it = std.mem.splitScalar(u8, sig[colon + 1 ..], ',');
    var n: ?u32 = null;
    var mt: ?Type = null;
    var flags: u8 = 0;
    var k: usize = 0;
    while (it.next()) |code| : (k += 1) {
        if (k >= args.len) return null;
        const a = args[k];
        if (!a.isBasic()) return null;
        const t = a.basic;
        if (t.isSampler()) return null;
        const ok = blk: {
            if (eq(code, "g") or eq(code, "gi") or eq(code, "gu") or eq(code, "gb")) {
                const want: types.Base = if (eq(code, "g")) .float else if (eq(code, "gi")) .int else if (eq(code, "gu")) .uint else .bool;
                if (t.base() != want or t.isMatrix()) break :blk false;
                if (n) |nn| {
                    if (nn != t.rows()) break :blk false;
                } else n = t.rows();
                break :blk true;
            }
            if (eq(code, "vf") or eq(code, "vi") or eq(code, "vu") or eq(code, "vb")) {
                const want: types.Base = if (eq(code, "vf")) .float else if (eq(code, "vi")) .int else if (eq(code, "vu")) .uint else .bool;
                if (t.base() != want or !t.isVector()) break :blk false;
                if (n) |nn| {
                    if (nn != t.rows()) break :blk false;
                } else n = t.rows();
                break :blk true;
            }
            if (eq(code, "f")) {
                if (t != .float) break :blk false;
                flags |= @as(u8, 1) << @intCast(k);
                break :blk true;
            }
            if (eq(code, "i")) {
                if (t != .int) break :blk false;
                flags |= @as(u8, 1) << @intCast(k);
                break :blk true;
            }
            if (eq(code, "u")) {
                if (t != .uint) break :blk false;
                flags |= @as(u8, 1) << @intCast(k);
                break :blk true;
            }
            if (eq(code, "b")) break :blk t == .bool;
            if (eq(code, "m") or eq(code, "sm")) {
                if (!t.isMatrix()) break :blk false;
                if (eq(code, "sm") and t.columns() != t.rows()) break :blk false;
                if (mt) |x| {
                    if (x != t) break :blk false;
                } else mt = t;
                break :blk true;
            }
            if (eq(code, "v2")) break :blk t == .vec2;
            if (eq(code, "v3")) break :blk t == .vec3;
            unreachable;
        };
        if (!ok) return null;
    }
    if (k != args.len) return null;
    const size = n orelse 1;
    const ret: Type = if (eq(ret_code, "g")) Type.vec(.float, size) else if (eq(ret_code, "gi")) Type.vec(.int, size) else if (eq(ret_code, "gu")) Type.vec(.uint, size) else if (eq(ret_code, "gb") or eq(ret_code, "vb")) Type.vec(.bool, size) else if (eq(ret_code, "f")) .float else if (eq(ret_code, "u")) .uint else if (eq(ret_code, "b")) .bool else if (eq(ret_code, "m") or eq(ret_code, "sm")) mt.? else if (eq(ret_code, "mT")) mt.?.transposed() else if (eq(ret_code, "v2")) .vec2 else if (eq(ret_code, "v3")) .vec3 else unreachable;
    // A scalar argument only broadcasts when the others are vectors.
    if (size == 1) flags = 0;
    return .{
        .id = .radians,
        .ret = Ty.of(ret),
        .flags = flags,
        .n = size,
        .imm = if (mt) |x| x.columns() | (x.rows() << 8) else 0,
    };
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

// Texture functions.

const TexName = struct { []const u8, ir.TexOp, u8, u16 };
const tex_names = [_]TexName{
    .{ "texture2D", .sample, 0, 100 },
    .{ "texture2DProj", .sample, ir.Tex.proj, 100 },
    .{ "texture2DLod", .sample, ir.Tex.lod, 100 },
    .{ "texture2DProjLod", .sample, ir.Tex.proj | ir.Tex.lod, 100 },
    .{ "textureCube", .sample, 0, 100 },
    .{ "textureCubeLod", .sample, ir.Tex.lod, 100 },
    .{ "texture2DLodEXT", .sample, ir.Tex.lod, 100 },
    .{ "texture2DProjLodEXT", .sample, ir.Tex.proj | ir.Tex.lod, 100 },
    .{ "textureCubeLodEXT", .sample, ir.Tex.lod, 100 },
    .{ "texture2DGradEXT", .sample, ir.Tex.grad, 100 },
    .{ "texture2DProjGradEXT", .sample, ir.Tex.proj | ir.Tex.grad, 100 },
    .{ "textureCubeGradEXT", .sample, ir.Tex.grad, 100 },
    .{ "texture", .sample, 0, 300 },
    .{ "textureProj", .sample, ir.Tex.proj, 300 },
    .{ "textureLod", .sample, ir.Tex.lod, 300 },
    .{ "textureOffset", .sample, ir.Tex.offset, 300 },
    .{ "textureProjOffset", .sample, ir.Tex.proj | ir.Tex.offset, 300 },
    .{ "textureLodOffset", .sample, ir.Tex.lod | ir.Tex.offset, 300 },
    .{ "textureProjLod", .sample, ir.Tex.proj | ir.Tex.lod, 300 },
    .{ "textureProjLodOffset", .sample, ir.Tex.proj | ir.Tex.lod | ir.Tex.offset, 300 },
    .{ "textureGrad", .sample, ir.Tex.grad, 300 },
    .{ "textureGradOffset", .sample, ir.Tex.grad | ir.Tex.offset, 300 },
    .{ "textureProjGrad", .sample, ir.Tex.proj | ir.Tex.grad, 300 },
    .{ "textureProjGradOffset", .sample, ir.Tex.proj | ir.Tex.grad | ir.Tex.offset, 300 },
    .{ "texelFetch", .fetch, ir.Tex.lod, 300 },
    .{ "texelFetchOffset", .fetch, ir.Tex.lod | ir.Tex.offset, 300 },
    .{ "textureSize", .size, ir.Tex.lod, 300 },
};

fn isTextureName(name: []const u8, version: u32) bool {
    for (tex_names) |t| {
        if ((t[3] == 100) == (version == 100) and std.mem.eql(u8, t[0], name)) return true;
    }
    return false;
}

fn resolveTexture(name: []const u8, args: []const Ty, ctx: Ctx) ?Result {
    var entry: ?TexName = null;
    for (tex_names) |t| {
        // ESSL 1.00's names are gone in 3.00 and vice versa.
        if ((t[3] == 100) != (ctx.version == 100)) continue;
        if (std.mem.eql(u8, t[0], name)) entry = t;
    }
    const e = entry orelse return null;
    var flags = e[2];
    const is_ext = std.mem.endsWith(u8, name, "EXT");
    if (ctx.version == 100) {
        if (is_ext) {
            if (ctx.stage != .fragment or !ctx.lod_supported) return .none;
            if (!ctx.lod_enabled) return .{ .disabled = "GL_EXT_shader_texture_lod" };
        } else if (flags & ir.Tex.lod != 0 and ctx.stage != .vertex) {
            return .none;
        }
    }
    if (args.len < 2) return .no_match;
    const s = args[0];
    if (!s.isBasic() or !s.basic.isSampler()) return .no_match;
    const st = s.basic;
    const info = st.samplerInfo();
    const ver1_ok = st == .sampler2D or st == .samplerCube;
    if (ctx.version == 100) {
        if (!ver1_ok) return .no_match;
        const cube = std.mem.indexOf(u8, name, "Cube") != null;
        if (cube != (st == .samplerCube)) return .no_match;
    }
    const proj = flags & ir.Tex.proj != 0;
    const p = args[1];
    if (!p.isBasic()) return .no_match;
    const pn = p.basic.rows();

    if (e[1] == .size) {
        if (args.len != 2 or !args[1].is(.int)) return .no_match;
        const n: u32 = switch (info.dim) {
            .tex2d, .cube => 2,
            .tex3d, .tex2d_array => 3,
        };
        return .{ .tex = .{ .op = .size, .flags = flags, .dim = info.dim, .ret = Ty.of(Type.vec(.int, n)), .coord_n = 0, .result = .int } };
    }

    if (e[1] == .fetch) {
        if (info.shadow or info.dim == .cube) return .no_match;
        const n: u32 = if (info.dim == .tex2d) 2 else 3;
        if (!p.is(Type.vec(.int, n))) return .no_match;
        var want: usize = 3;
        if (args.len < 3 or !args[2].is(.int)) return .no_match;
        if (flags & ir.Tex.offset != 0) {
            want = 4;
            if (args.len < 4 or !args[3].is(Type.vec(.int, if (info.dim == .tex3d) 3 else 2))) return .no_match;
        }
        if (args.len != want) return .no_match;
        return .{ .tex = .{ .op = .fetch, .flags = flags, .dim = info.dim, .ret = Ty.of(Type.vec(info.result, 4)), .coord_n = n, .result = info.result } };
    }

    // The coordinate's size.
    if (p.basic.base() != .float or p.basic.isMatrix()) return .no_match;
    const base_n: u32 = switch (st) {
        .sampler2D, .isampler2D, .usampler2D => 2,
        .sampler3D, .isampler3D, .usampler3D, .samplerCube, .isamplerCube, .usamplerCube => 3,
        .sampler2DArray, .isampler2DArray, .usampler2DArray, .sampler2DShadow => 3,
        .samplerCubeShadow, .sampler2DArrayShadow => 4,
        else => return .no_match,
    };
    if (proj) {
        if (info.dim == .cube or info.dim == .tex2d_array) return .no_match;
        const ok = switch (st) {
            .sampler2D, .isampler2D, .usampler2D => pn == 3 or pn == 4,
            else => pn == 4,
        };
        if (!ok) return .no_match;
    } else if (pn != base_n) return .no_match;
    if (flags & ir.Tex.offset != 0 and info.dim == .cube) return .no_match;

    var k: usize = 2;
    if (flags & ir.Tex.lod != 0) {
        if (k >= args.len or !args[k].is(.float)) return .no_match;
        k += 1;
    }
    if (flags & ir.Tex.grad != 0) {
        const gn: u32 = switch (info.dim) {
            .tex2d, .tex2d_array => 2,
            .tex3d, .cube => 3,
        };
        if (k + 1 >= args.len or !args[k].is(Type.vec(.float, gn)) or !args[k + 1].is(Type.vec(.float, gn))) return .no_match;
        k += 2;
    }
    if (flags & ir.Tex.offset != 0) {
        const on: u32 = if (info.dim == .tex3d) 3 else 2;
        if (k >= args.len or !args[k].is(Type.vec(.int, on))) return .no_match;
        k += 1;
    }
    if (k < args.len) {
        // An optional bias, fragment shaders only.
        if (flags & (ir.Tex.lod | ir.Tex.grad) != 0 or ctx.stage != .fragment or !args[k].is(.float)) return .no_match;
        if (info.shadow and info.dim != .tex2d) return .no_match;
        flags |= ir.Tex.bias;
        k += 1;
    }
    if (k != args.len) return .no_match;
    if (info.shadow) flags |= ir.Tex.shadow;
    const ret: Ty = if (info.shadow) Ty.of(.float) else Ty.of(Type.vec(info.result, 4));
    return .{ .tex = .{ .op = .sample, .flags = flags, .dim = info.dim, .ret = ret, .coord_n = pn, .result = info.result } };
}

// Evaluation.

inline fn arg(a: [*]const u32, k: usize, scalar: bool) u32 {
    return a[if (scalar) 0 else k];
}

fn map1(d: [*]u32, a: [*]const u32, n: u32, comptime op: fn (f32) f32) void {
    for (0..n) |k| d[k] = w(op(f(a[k])));
}

fn radians(x: f32) f32 {
    return x * 0.017453292;
}
fn degrees(x: f32) f32 {
    return x * 57.29578;
}
fn absF(x: f32) f32 {
    return @abs(x);
}
fn signF(x: f32) f32 {
    return if (x > 0) 1.0 else if (x < 0) -1.0 else 0.0;
}
fn floorF(x: f32) f32 {
    return @floor(x);
}
fn ceilF(x: f32) f32 {
    return @ceil(x);
}
fn truncF(x: f32) f32 {
    return @trunc(x);
}
fn fractF(x: f32) f32 {
    return x - @floor(x);
}
fn zero(_: f32) f32 {
    return 0;
}

fn dotN(a: [*]const u32, b: [*]const u32, n: u32) f32 {
    var s: f32 = f(a[0]) * f(b[0]);
    for (1..n) |k| s += f(a[k]) * f(b[k]);
    return s;
}

fn det2(m: [4]f32) f32 {
    return m[0] * m[3] - m[2] * m[1];
}

fn det3(m: [9]f32) f32 {
    return m[0] * (m[4] * m[8] - m[7] * m[5]) - m[3] * (m[1] * m[8] - m[7] * m[2]) + m[6] * (m[1] * m[5] - m[4] * m[2]);
}

fn minor3(m: []const f32, skip_c: usize, skip_r: usize) [9]f32 {
    var out: [9]f32 = undefined;
    var k: usize = 0;
    for (0..4) |c| {
        if (c == skip_c) continue;
        for (0..4) |r| {
            if (r == skip_r) continue;
            out[k] = m[c * 4 + r];
            k += 1;
        }
    }
    return out;
}

fn det4(m: []const f32) f32 {
    var s: f32 = 0;
    for (0..4) |c| {
        const sign: f32 = if (c % 2 == 0) 1 else -1;
        s += sign * m[c * 4] * det3(minor3(m, c, 0));
    }
    return s;
}

fn loadF(a: [*]const u32, comptime n: usize) [n]f32 {
    var out: [n]f32 = undefined;
    for (0..n) |k| out[k] = f(a[k]);
    return out;
}

fn determinant(a: [*]const u32, n: u32) f32 {
    return switch (n) {
        2 => det2(loadF(a, 4)),
        3 => det3(loadF(a, 9)),
        else => det4(&loadF(a, 16)),
    };
}

fn inverse(d: [*]u32, a: [*]const u32, n: u32) void {
    switch (n) {
        2 => {
            const m = loadF(a, 4);
            const inv = 1.0 / det2(m);
            d[0] = w(m[3] * inv);
            d[1] = w(-m[1] * inv);
            d[2] = w(-m[2] * inv);
            d[3] = w(m[0] * inv);
        },
        3 => {
            const m = loadF(a, 9);
            const inv = 1.0 / det3(m);
            // Cofactor (c, r) of the transpose.
            for (0..3) |c| {
                for (0..3) |r| {
                    var sub: [4]f32 = undefined;
                    var k: usize = 0;
                    for (0..3) |cc| {
                        if (cc == r) continue;
                        for (0..3) |rr| {
                            if (rr == c) continue;
                            sub[k] = m[cc * 3 + rr];
                            k += 1;
                        }
                    }
                    const sign: f32 = if ((c + r) % 2 == 0) 1 else -1;
                    d[c * 3 + r] = w(sign * det2(sub) * inv);
                }
            }
        },
        else => {
            const m = loadF(a, 16);
            const inv = 1.0 / det4(&m);
            for (0..4) |c| {
                for (0..4) |r| {
                    const sign: f32 = if ((c + r) % 2 == 0) 1 else -1;
                    d[c * 4 + r] = w(sign * det3(minor3(&m, r, c)) * inv);
                }
            }
        },
    }
}

fn snorm(x: f32) u32 {
    const c = std.math.clamp(x, -1.0, 1.0);
    const v: i16 = @intFromFloat(fmath.roundEven(c * 32767.0));
    return @as(u16, @bitCast(v));
}

fn unorm(x: f32) u32 {
    const c = std.math.clamp(x, 0.0, 1.0);
    const v: u16 = @intFromFloat(fmath.roundEven(c * 65535.0));
    return v;
}

fn half(x: f32) u32 {
    const h: f16 = @floatCast(x);
    return @as(u16, @bitCast(h));
}

fn derivative(m: *Machine, id: Builtin, d: [*]u32, a: [*]const u32, len: u32) void {
    const hook = m.deriv orelse return map1(d, a, len, zero);
    for (0..len) |k| {
        const dxy = hook.op(hook.ctx, m.deriv_site, f(a[k]));
        m.deriv_site +%= 1;
        d[k] = w(switch (id) {
            .dfdx => dxy[0],
            .dfdy => dxy[1],
            else => @abs(dxy[0]) + @abs(dxy[1]),
        });
    }
}

pub fn eval(m: *Machine, n: *const Node) [*]u32 {
    var args: [4][*]u32 = undefined;
    for (n.list, 0..) |a, k| {
        if (k < 4) args[k] = interp.eval(m, a);
    }
    const d = m.mem + n.off;
    const id: Builtin = @fromBackingInt(@intCast(n.aux));
    const len = n.len;
    const s0 = n.flags & 1 != 0;
    const s1 = n.flags & 2 != 0;
    const s2 = n.flags & 4 != 0;
    const a = args[0];
    switch (id) {
        .radians => map1(d, a, len, radians),
        .degrees => map1(d, a, len, degrees),
        .sin => map1(d, a, len, fmath.sin),
        .cos => map1(d, a, len, fmath.cos),
        .tan => map1(d, a, len, fmath.tan),
        .asin => map1(d, a, len, fmath.asin),
        .acos => map1(d, a, len, fmath.acos),
        .atan => map1(d, a, len, fmath.atan),
        .sinh => map1(d, a, len, fmath.sinh),
        .cosh => map1(d, a, len, fmath.cosh),
        .tanh => map1(d, a, len, fmath.tanh),
        .asinh => map1(d, a, len, fmath.asinh),
        .acosh => map1(d, a, len, fmath.acosh),
        .atanh => map1(d, a, len, fmath.atanh),
        .exp => map1(d, a, len, fmath.exp),
        .log => map1(d, a, len, fmath.log),
        .exp2 => map1(d, a, len, fmath.exp2),
        .log2 => map1(d, a, len, fmath.log2),
        .sqrt => map1(d, a, len, fmath.sqrt),
        .inversesqrt => map1(d, a, len, fmath.inversesqrt),
        .abs_f => map1(d, a, len, absF),
        .sign_f => map1(d, a, len, signF),
        .floor => map1(d, a, len, floorF),
        .ceil => map1(d, a, len, ceilF),
        .trunc => map1(d, a, len, truncF),
        .round, .round_even => map1(d, a, len, fmath.roundEven),
        .fract => map1(d, a, len, fractF),
        .dfdx, .dfdy, .fwidth => derivative(m, id, d, a, len),
        .abs_i => for (0..len) |k| {
            const v = i(a[k]);
            d[k] = wi(if (v < 0) 0 -% v else v);
        },
        .sign_i => for (0..len) |k| {
            const v = i(a[k]);
            d[k] = wi(if (v > 0) 1 else if (v < 0) -1 else 0);
        },
        .atan2 => for (0..len) |k| {
            d[k] = w(fmath.atan2(f(a[k]), f(args[1][k])));
        },
        .pow => for (0..len) |k| {
            d[k] = w(fmath.pow(f(a[k]), f(args[1][k])));
        },
        .mod => for (0..len) |k| {
            const x = f(a[k]);
            const y = f(arg(args[1], k, s1));
            d[k] = w(x - y * @floor(x / y));
        },
        .modf => for (0..len) |k| {
            const x = f(a[k]);
            const whole = @trunc(x);
            args[1][k] = w(whole);
            d[k] = w(x - whole);
        },
        .min_f => for (0..len) |k| {
            d[k] = w(fmath.fmin(f(a[k]), f(arg(args[1], k, s1))));
        },
        .max_f => for (0..len) |k| {
            d[k] = w(fmath.fmax(f(a[k]), f(arg(args[1], k, s1))));
        },
        .min_i => for (0..len) |k| {
            d[k] = wi(@min(i(a[k]), i(arg(args[1], k, s1))));
        },
        .max_i => for (0..len) |k| {
            d[k] = wi(@max(i(a[k]), i(arg(args[1], k, s1))));
        },
        .min_u => for (0..len) |k| {
            d[k] = @min(a[k], arg(args[1], k, s1));
        },
        .max_u => for (0..len) |k| {
            d[k] = @max(a[k], arg(args[1], k, s1));
        },
        .clamp_f => for (0..len) |k| {
            const lo = f(arg(args[1], k, s1));
            const hi = f(arg(args[2], k, s2));
            d[k] = w(fmath.fmin(fmath.fmax(f(a[k]), lo), hi));
        },
        .clamp_i => for (0..len) |k| {
            const lo = i(arg(args[1], k, s1));
            const hi = i(arg(args[2], k, s2));
            d[k] = wi(@min(@max(i(a[k]), lo), hi));
        },
        .clamp_u => for (0..len) |k| {
            const lo = arg(args[1], k, s1);
            const hi = arg(args[2], k, s2);
            d[k] = @min(@max(a[k], lo), hi);
        },
        .mix_f => for (0..len) |k| {
            const x = f(a[k]);
            const y = f(args[1][k]);
            const t = f(arg(args[2], k, s2));
            d[k] = w(x * (1.0 - t) + y * t);
        },
        .mix_b => for (0..len) |k| {
            d[k] = if (args[2][k] != 0) args[1][k] else a[k];
        },
        .step => for (0..len) |k| {
            const edge = f(arg(a, k, s0));
            d[k] = w(if (f(args[1][k]) < edge) 0.0 else 1.0);
        },
        .smoothstep => for (0..len) |k| {
            const e0 = f(arg(a, k, s0));
            const e1 = f(arg(args[1], k, s1));
            const x = f(args[2][k]);
            const t = std.math.clamp((x - e0) / (e1 - e0), 0.0, 1.0);
            d[k] = w(t * t * (3.0 - 2.0 * t));
        },
        .isnan => for (0..len) |k| {
            d[k] = @intFromBool(std.math.isNan(f(a[k])));
        },
        .isinf => for (0..len) |k| {
            d[k] = @intFromBool(std.math.isInf(f(a[k])));
        },
        .bits => @memcpy(d[0..len], a[0..len]),
        .pack_snorm => d[0] = snorm(f(a[0])) | (snorm(f(a[1])) << 16),
        .pack_unorm => d[0] = unorm(f(a[0])) | (unorm(f(a[1])) << 16),
        .pack_half => d[0] = half(f(a[0])) | (half(f(a[1])) << 16),
        .unpack_snorm => for (0..2) |k| {
            const v: i16 = @bitCast(@as(u16, @truncate(a[0] >> @intCast(k * 16))));
            const x: f32 = @as(f32, @floatFromInt(v)) / 32767.0;
            d[k] = w(std.math.clamp(x, -1.0, 1.0));
        },
        .unpack_unorm => for (0..2) |k| {
            const v: u16 = @truncate(a[0] >> @intCast(k * 16));
            d[k] = w(@as(f32, @floatFromInt(v)) / 65535.0);
        },
        .unpack_half => for (0..2) |k| {
            const h: f16 = @bitCast(@as(u16, @truncate(a[0] >> @intCast(k * 16))));
            d[k] = w(@floatCast(h));
        },
        .length => d[0] = w(@sqrt(dotN(a, a, n.imm))),
        .distance => {
            var s: f32 = 0;
            for (0..n.imm) |k| {
                const x = f(a[k]) - f(args[1][k]);
                s += x * x;
            }
            d[0] = w(@sqrt(s));
        },
        .dot => d[0] = w(dotN(a, args[1], n.imm)),
        .cross => {
            const x = loadF(a, 3);
            const y = loadF(args[1], 3);
            d[0] = w(x[1] * y[2] - y[1] * x[2]);
            d[1] = w(x[2] * y[0] - y[2] * x[0]);
            d[2] = w(x[0] * y[1] - y[0] * x[1]);
        },
        .normalize => {
            const r = fmath.inversesqrt(dotN(a, a, len));
            for (0..len) |k| d[k] = w(f(a[k]) * r);
        },
        .faceforward => {
            const neg = dotN(args[2], args[1], len) < 0;
            for (0..len) |k| d[k] = w(if (neg) f(a[k]) else -f(a[k]));
        },
        .reflect => {
            const dn = dotN(args[1], a, len);
            for (0..len) |k| d[k] = w(f(a[k]) - 2.0 * dn * f(args[1][k]));
        },
        .refract => {
            const eta = f(args[2][0]);
            const dn = dotN(args[1], a, len);
            const kk = 1.0 - eta * eta * (1.0 - dn * dn);
            if (kk < 0) {
                @memset(d[0..len], 0);
            } else {
                const t = eta * dn + @sqrt(kk);
                for (0..len) |k| d[k] = w(eta * f(a[k]) - t * f(args[1][k]));
            }
        },
        .matrix_comp_mult => for (0..len) |k| {
            d[k] = w(f(a[k]) * f(args[1][k]));
        },
        .outer_product => {
            const rows = n.imm & 0xFF;
            const cols = n.imm >> 8;
            for (0..cols) |c| {
                for (0..rows) |r| d[c * rows + r] = w(f(a[r]) * f(args[1][c]));
            }
        },
        .transpose => {
            const cols = n.imm & 0xFF;
            const rows = n.imm >> 8;
            for (0..cols) |c| {
                for (0..rows) |r| d[r * cols + c] = a[c * rows + r];
            }
        },
        .determinant => d[0] = w(determinant(a, n.imm & 0xFF)),
        .inverse => inverse(d, a, n.imm & 0xFF),
        .less_than, .less_equal, .greater_than, .greater_equal, .equal, .not_equal => for (0..len) |k| {
            const x = a[k];
            const y = args[1][k];
            const ord: std.math.Order = switch (n.imm) {
                0 => blk: {
                    const fx = f(x);
                    const fy = f(y);
                    if (std.math.isNan(fx) or std.math.isNan(fy)) {
                        d[k] = @intFromBool(id == .not_equal);
                        continue;
                    }
                    break :blk std.math.order(fx, fy);
                },
                1 => std.math.order(i(x), i(y)),
                else => std.math.order(x, y),
            };
            d[k] = @intFromBool(switch (id) {
                .less_than => ord == .lt,
                .less_equal => ord != .gt,
                .greater_than => ord == .gt,
                .greater_equal => ord != .lt,
                .equal => ord == .eq,
                else => ord != .eq,
            });
        },
        .any => {
            var r: u32 = 0;
            for (0..n.imm) |k| r |= @intFromBool(a[k] != 0);
            d[0] = r;
        },
        .all => {
            var r: u32 = 1;
            for (0..n.imm) |k| r &= @intFromBool(a[k] != 0);
            d[0] = r;
        },
        .not_ => for (0..len) |k| {
            d[k] = @intFromBool(a[k] == 0);
        },
    }
    return d;
}

pub fn texture(m: *Machine, n: *const Node) [*]u32 {
    const d = m.mem + n.off;
    const sampler = m.sampler orelse {
        @memset(d[0..n.len], 0);
        return d;
    };
    const unit = interp.eval(m, n.list[0])[0];
    const op: ir.TexOp = @fromBackingInt(@intCast(n.aux));
    const dim = n.dim;
    if (op == .size) {
        const s = sampler.size(sampler.ctx, unit, dim, i(interp.eval(m, n.list[1])[0]));
        for (0..n.len) |c| d[c] = wi(s[c]);
        return d;
    }
    const p = interp.eval(m, n.list[1]);
    var k: usize = 2;
    var lod: ?f32 = null;
    var lod_i: i32 = 0;
    if (n.flags & ir.Tex.lod != 0) {
        const v = interp.eval(m, n.list[k])[0];
        if (op == .fetch) lod_i = i(v) else lod = f(v);
        k += 1;
    }
    if (n.flags & ir.Tex.grad != 0) {
        const dx = interp.eval(m, n.list[k]);
        const dy = interp.eval(m, n.list[k + 1]);
        k += 2;
        const gn: usize = if (dim == .tex2d or dim == .tex2d_array) 2 else 3;
        const size = sampler.size(sampler.ctx, unit, dim, 0);
        var lx: f32 = 0;
        var ly: f32 = 0;
        for (0..gn) |c| {
            const sz: f32 = @floatFromInt(@max(size[@min(c, 2)], 1));
            lx += (f(dx[c]) * sz) * (f(dx[c]) * sz);
            ly += (f(dy[c]) * sz) * (f(dy[c]) * sz);
        }
        lod = 0.5 * fmath.log2(@max(lx, ly));
    }
    var offset: [3]i32 = .{ 0, 0, 0 };
    if (n.flags & ir.Tex.offset != 0) {
        const o = interp.eval(m, n.list[k]);
        k += 1;
        const on: usize = if (dim == .tex3d) 3 else 2;
        for (0..on) |c| offset[c] = i(o[c]);
    }
    var bias: f32 = 0;
    if (n.flags & ir.Tex.bias != 0) {
        bias = f(interp.eval(m, n.list[k])[0]);
    }

    if (op == .fetch) {
        var c: [3]i32 = .{ 0, 0, 0 };
        const cn: usize = if (dim == .tex2d) 2 else 3;
        for (0..cn) |x| c[x] = i(p[x]) +% offset[x];
        const r = sampler.fetch(sampler.ctx, unit, dim, c, lod_i);
        @memcpy(d[0..4], &r);
        return d;
    }

    const pn = n.imm;
    var coord: [4]f32 = .{ 0, 0, 0, 0 };
    for (0..pn) |x| coord[x] = f(p[x]);
    var ref: f32 = 0;
    if (n.flags & ir.Tex.proj != 0) {
        const q = coord[pn - 1];
        for (0..3) |x| coord[x] /= q;
        if (pn == 4 and dim == .tex2d and n.flags & ir.Tex.shadow == 0) coord[2] = 0;
    }
    if (n.flags & ir.Tex.shadow != 0) {
        ref = switch (dim) {
            .tex2d => coord[2],
            else => coord[3],
        };
    }
    if (dim == .tex2d) coord[2] = 0;
    if (n.flags & ir.Tex.offset != 0) {
        const size = sampler.size(sampler.ctx, unit, dim, if (lod) |l| fmath.toI32(l) else 0);
        const on: usize = if (dim == .tex3d) 3 else 2;
        for (0..on) |x| {
            const sz: f32 = @floatFromInt(@max(size[x], 1));
            coord[x] += @as(f32, @floatFromInt(offset[x])) / sz;
        }
    }
    const r = sampler.sample(sampler.ctx, unit, dim, .{ coord[0], coord[1], coord[2] }, lod, bias);
    if (n.flags & ir.Tex.shadow != 0) {
        d[0] = w(if (ref <= f(r[0])) 1.0 else 0.0);
        return d;
    }
    @memcpy(d[0..4], &r);
    return d;
}
