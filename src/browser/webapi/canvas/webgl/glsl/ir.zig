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

//! The tree the compiler produces and Interp runs.
//!
//! A shader stage runs on one flat array of 32-bit words (its "memory"):
//! constants, globals, every function's locals and parameters (recursion is
//! not allowed, so each function has one static frame), and one temporary per
//! node that computes a value. Uniforms are read from a second, read-only
//! array. Evaluating an expression node returns a pointer to its value: a
//! variable's own words for variable references, the node's temporary
//! otherwise. Statements return a Flow.

const types = @import("types.zig");

pub const Op = enum(u8) {
    // Expressions.
    mem, // &mem[off]
    uni, // &uni[off]
    offset, // eval(a) + off
    index, // eval(a) + clamp(eval(b)[0] as i32, 0, imm - 1) * off
    swizzle, // dst[i] = eval(a)[sw[i]], i < len
    copy, // dst[0..len] = eval(a)[0..len]
    convert, // dst[i] = conv(eval(a)[i]), i < len; aux: Conv
    splat, // dst[i] = conv(eval(a)[0]), i < len; aux: Conv
    ctor, // args concatenated, each converted with data[k] (a Conv), len words
    mat_diag, // len = cols*rows, imm = rows: diagonal from conv(eval(a)[0])
    mat_resize, // from matrix a (data[0] cols, data[1] rows) to len words, imm rows

    add_f,
    sub_f,
    mul_f,
    div_f,
    add_i,
    sub_i,
    mul_i,
    div_i,
    mod_i,
    div_u,
    mod_u,
    band,
    bor,
    bxor,
    shl,
    shr_i,
    shr_u,
    // eval(a): r x k, eval(b): k x c, column-major; imm = r | k << 8 | c << 16.
    matmul,
    neg_f,
    neg_i,
    bnot,
    lnot,
    lt_f,
    le_f,
    gt_f,
    ge_f,
    lt_i,
    le_i,
    gt_i,
    ge_i,
    lt_u,
    le_u,
    gt_u,
    ge_u,
    eq, // len words, mask8[i]: compare word i as a float
    ne,
    land,
    lor,
    lxor,
    select, // eval(a)[0] ? eval(b) : eval(c), copied to dst (len words)
    assign, // eval(a)[0..len] = eval(b)[0..len]; returns eval(a)
    assign_swz, // base = eval(a); v = eval(b); base[sw[i]] = v[i]; dst = v
    inc, // aux: Inc flags; a: lvalue (or swizzle node); len comps
    comma, // eval(a); return eval(b)
    call,
    builtin, // aux: Builtin, list: args
    texture, // aux: TexOp, list: args

    // Statements.
    block, // list
    expr_stmt, // a
    if_stmt, // a ? b : c
    loop, // a: init stmt, b: cond expr, c: step expr, d: body; flags & 1: do-while
    ret, // a: value or null; off/len: return slot
    brk,
    cont,
    discard,
    zero, // mem[off..off+len] = 0
    switch_stmt, // a: selector; list: statements; data: (value, index) pairs; imm: default index
    nop,
};

pub const Conv = enum(u8) { none, f2i, f2u, i2f, u2f, b2f, f2b, i2b, u2b, b2i, b2u };

pub const Inc = struct {
    pub const post: u16 = 1;
    pub const dec: u16 = 2;
    pub const int: u16 = 4;
};

/// The values of a texture node's aux.
pub const TexOp = enum(u8) { sample, fetch, size };

/// Texture node flags.
pub const Tex = struct {
    pub const proj: u8 = 1;
    pub const bias: u8 = 2;
    pub const lod: u8 = 4;
    pub const offset: u8 = 8;
    pub const grad: u8 = 16;
    pub const shadow: u8 = 32;
};

pub const Node = struct {
    op: Op,
    flags: u8 = 0,
    aux: u16 = 0,
    // The value's offset: the variable for mem/uni, the temporary otherwise.
    off: u32 = 0,
    // Word count.
    len: u32 = 0,
    imm: u32 = 0,
    a: ?*Node = null,
    b: ?*Node = null,
    c: ?*Node = null,
    d: ?*Node = null,
    list: []const *Node = &.{},
    sw: [4]u8 = .{ 0, 0, 0, 0 },
    data: []const u32 = &.{},
    mask8: []const u8 = &.{},
    func: ?*const Func = null,
    // texture: sampler dimension
    dim: types.SamplerDim = .tex2d,
    // Edges on the longest path down to a leaf, counted like ANGLE counts
    // its AST (saturating).
    depth: u16 = 0,
};

pub const Dir = enum(u8) { in, out, inout };

pub const Func = struct {
    name: []const u8,
    body: ?*Node = null,
    params: []const Param = &.{},
    ret_off: u32 = 0,
    ret_len: u32 = 0,

    pub const Param = struct {
        off: u32,
        len: u32,
        dir: Dir,
    };
};
