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

//! Parses, type-checks and lowers one GLSL ES shader to ir.Node trees, in one
//! pass (GLSL declares before use). Errors are ANGLE's: a syntax error ends
//! the parse, semantic errors are collected.
//!
//! Compiling happens twice: compileShader checks the source and records its
//! interface (which variables are active, ANGLE-style: statically used in
//! code reachable from main, after dropping declarations nothing reads);
//! linkProgram compiles it again with the program's layout (uniform offsets,
//! attribute locations, varying slots) to get the code that runs.

const std = @import("std");
const limits = @import("../limits.zig");
const Allocator = std.mem.Allocator;

const Diag = @import("Diag.zig");
const Lexer = @import("Lexer.zig");
const Preprocessor = @import("Preprocessor.zig");
const types = @import("types.zig");
const ir = @import("ir.zig");
const interp = @import("interp.zig");
const builtins = @import("builtins.zig");

const Token = Lexer.Token;
const Ty = types.Ty;
const Type = types.Type;
const Base = types.Base;
const Precision = types.Precision;
const StructDef = types.StructDef;
const Node = ir.Node;

const Compiler = @This();

pub const Stage = builtins.Stage;

pub const Options = struct {
    stage: Stage,
    webgl2: bool = false,
    max_draw_buffers: u32 = 1,
    supported: std.EnumSet(Preprocessor.Ext) = .empty,
};

pub const Named = struct { name: []const u8, value: u32 };

/// Where linkProgram put the interface.
pub const Layout = struct {
    uniforms: []const Named = &.{}, // offset in the uniform storage
    attribs: []const Named = &.{}, // location
    varyings: []const Named = &.{}, // first slot
    outputs: []const Named = &.{}, // location
    blocks: []const Named = &.{}, // first word in the uniform storage

    pub fn find(list: []const Named, name: []const u8) ?u32 {
        for (list) |n| {
            if (std.mem.eql(u8, n.name, name)) return n.value;
        }
        return null;
    }
};

pub const IKind = enum { uniform, attribute, varying_out, varying_in, frag_out, block };

/// A uniform block. Its members are laid out in the uniform storage in
/// declaration order, element after element for an array of blocks.
pub const Block = struct {
    // "" without one: the members are then global names.
    instance: []const u8,
    members: []const StructDef.Field,
    // Per member.
    row_major: []const bool,
    words: u32,
    // 0: not an array.
    len: u32,
};

pub const IVar = struct {
    name: []const u8,
    ty: Ty,
    prec: Precision,
    kind: IKind,
    location: i32 = -1,
    flat: bool = false,
    active: bool = false,
    var_id: u32 = 0,
    line: u32 = 0,
    file: u32 = 0,
    // A block's; its `name` is the block's, `ty` means nothing.
    block: ?*const Block = null,
};

pub const Copy = struct { off: u32, slot: u32, len: u32 };
pub const AttribCopy = struct { off: u32, location: u32, cols: u32, rows: u32 };
// count outputs from location on, `stride` words apart (0: gl_FragColor's
// broadcast to every draw buffer).
pub const OutCopy = struct { off: u32, location: u32, comps: u32, count: u32, stride: u32 };
pub const Range = struct { off: u32, len: u32 };

/// The code of a linked stage.
pub const Code = struct {
    image: []const u32,
    main: *const Node,
    attribs: []const AttribCopy = &.{},
    varyings: []const Copy = &.{},
    outputs: []const OutCopy = &.{},
    resets: []const Range = &.{},
    position: ?u32 = null,
    point_size: ?u32 = null,
    vertex_id: ?u32 = null,
    instance_id: ?u32 = null,
    frag_coord: ?u32 = null,
    front_facing: ?u32 = null,
    point_coord: ?u32 = null,
    frag_depth: ?u32 = null,
    depth_range: ?u32 = null,
    // Room the interpreter needs for call arguments (Machine.args).
    arg_slots: u32 = 0,
};

pub const Result = struct {
    ok: bool,
    version: u32,
    iface: []IVar,
    writes_frag_depth: bool,
    // ESSL 1.00: gl_FragColor / gl_FragData are used (by code main reaches).
    uses_frag_color: bool = false,
    uses_frag_data: u32 = 0, // gl_FragData's length when used
    code: ?Code,
};

const Error = Allocator.Error || error{Syntax};

pub const Q = enum { temp, global, const_, uniform, attribute, varying_in, varying_out, frag_out, param_in, param_out, param_inout, param_const, builtin_in, builtin_out, builtin_uniform };

const Var = struct {
    id: u32,
    name: []const u8,
    ty: Ty,
    q: Q,
    prec: Precision,
    uni: bool = false,
    off: u32 = 0,
    constant: bool = false,
    loop_index: bool = false,
    removable: bool = false,
    iface: ?u32 = null,
    qname: ?[]const u8 = null,
    // A local or plain global: its declaration can be dropped if unread.
    decl: ?u32 = null,
};

const Expr = struct {
    node: *Node,
    ty: Ty,
    q: Q = .temp,
    prec: Precision = .none,
    // The value is known: node is a .mem leaf into the image.
    constant: bool = false,
    // The root variable of an lvalue; null for rvalues.
    lv: ?*Var = null,
    dup_swizzle: bool = false,
    // A bare variable reference: its name (for l-value messages).
    sym: ?[]const u8 = null,
    // ANGLE's qualifier word for built-ins ("FragColor").
    qname: ?[]const u8 = null,
};

const Param = struct {
    name: []const u8,
    ty: Ty,
    dir: ir.Dir,
    prec: Precision,
    is_const: bool,
    var_: ?*Var = null,
};

const Func = struct {
    id: u32,
    name: []const u8,
    ret: Ty,
    ret_prec: Precision,
    params: []Param,
    defined: bool = false,
    code: ir.Func,
    refs: std.ArrayList(u32) = .empty,
    decls: std.ArrayList(u32) = .empty,
    calls: std.ArrayList(u32) = .empty,
    line: u32,
    has_return: bool = false,
};

const Decl = struct {
    var_id: u32,
    refs: []const u32,
    side_effects: bool,
};

const Sym = struct {
    name: []const u8,
    v: union(enum) {
        variable: *Var,
        funcs: *std.ArrayList(*Func),
        structure: *const StructDef,
    },
};

const Scope = struct {
    start: usize,
    float_p: Precision,
    int_p: Precision,
    samplers: [15]Precision,
};

const LoopCtx = struct {
    index: ?*Var,
};

arena: Allocator,
diag: *Diag,
opts: Options,
layout: ?*const Layout,
version: u32 = 100,
enabled: std.EnumSet(Preprocessor.Ext) = .empty,
toks: []const Token = &.{},
pos: usize = 0,

image: std.ArrayList(u32) = .empty,
syms: std.ArrayList(Sym) = .empty,
scopes: std.ArrayList(Scope) = .empty,
vars: std.ArrayList(*Var) = .empty,
funcs: std.ArrayList(*Func) = .empty,
decls: std.ArrayList(Decl) = .empty,
iface: std.ArrayList(IVar) = .empty,

cur_fn: ?*Func = null,
global_refs: std.ArrayList(u32) = .empty,
global_decls: std.ArrayList(u32) = .empty,
// While compiling an initializer: where its references go.
sink: ?*std.ArrayList(u32) = null,
side_effects: bool = false,
dead: u32 = 0,
loops: std.ArrayList(LoopCtx) = .empty,
switch_depth: u32 = 0,

prologue: std.ArrayList(*Node) = .empty,
resets: std.ArrayList(Range) = .empty,
attrib_copies: std.ArrayList(AttribCopy) = .empty,
varying_copies: std.ArrayList(Copy) = .empty,
out_copies: std.ArrayList(OutCopy) = .empty,

builtin_vars: struct {
    position: ?*Var = null,
    point_size: ?*Var = null,
    vertex_id: ?*Var = null,
    instance_id: ?*Var = null,
    frag_coord: ?*Var = null,
    front_facing: ?*Var = null,
    point_coord: ?*Var = null,
    frag_color: ?*Var = null,
    frag_data: ?*Var = null,
    frag_depth: ?*Var = null,
    depth_range: ?*Var = null,
} = .{},
used_frag_color: ?Token = null,
used_frag_data: ?Token = null,
user_outputs: u32 = 0,
active_counts: []u32 = &.{},
nesting: u32 = 0,
// `layout(row_major) uniform;`
row_major: bool = false,
// Struct definitions being parsed (one inside another is an error).
struct_depth: u32 = 0,
// Pointers interp.call keeps per argument, summed over the call sites: a
// site is active at most once at a time, with no recursion.
arg_slots: u32 = 0,
// Calls in global initializers: they run before main, so count as its.
global_calls: std.ArrayList(u32) = .empty,
// Function ids in the order their bodies appear.
def_order: std.ArrayList(u32) = .empty,

pub fn compile(arena: Allocator, diag: *Diag, source: []const u8, opts: Options, layout: ?*const Layout) Allocator.Error!Result {
    var self: Compiler = .{ .arena = arena, .diag = diag, .opts = opts, .layout = layout };
    const pp = try Preprocessor.run(arena, diag, source, .{
        .webgl2 = opts.webgl2,
        .fragment = opts.stage == .fragment,
        .supported = opts.supported,
    });
    self.version = pp.version;
    self.enabled = pp.enabled;
    if (pp.fatal) return self.failed();
    self.toks = pp.tokens;
    if (self.toks.len == 0 or self.toks[0].kind == .eof) {
        try diag.bare("1:1: '' : syntax error");
        return self.failed();
    }
    return self.run() catch |e| switch (e) {
        error.Syntax => self.failed(),
        error.OutOfMemory => error.OutOfMemory,
    };
}

fn run(self: *Compiler) Error!Result {
    try self.pushScope();
    try self.declareBuiltins();
    try self.pushScope();
    try self.translationUnit();
    try self.analyze();
    if (self.diag.hasErrors()) return self.failed();
    return .{
        .ok = true,
        .version = self.version,
        .iface = self.iface.items,
        .writes_frag_depth = self.builtin_vars.frag_depth != null and self.isActive(self.builtin_vars.frag_depth.?),
        .uses_frag_color = if (self.builtin_vars.frag_color) |v| self.isActive(v) else false,
        .uses_frag_data = if (self.builtin_vars.frag_data) |v| (if (self.isActive(v)) v.ty.len else 0) else 0,
        .code = if (self.layout != null) try self.buildCode() else null,
    };
}

fn failed(self: *Compiler) Result {
    return .{ .ok = false, .version = self.version, .iface = self.iface.items, .writes_frag_depth = false, .code = null };
}

// Tokens.

const eof_tok: Token = .{ .kind = .eof, .text = "", .line = 0 };

fn peek(self: *const Compiler) Token {
    if (self.pos < self.toks.len) return self.toks[self.pos];
    var t = eof_tok;
    if (self.toks.len > 0) {
        t.line = self.toks[self.toks.len - 1].line;
        t.file = self.toks[self.toks.len - 1].file;
    }
    return t;
}

fn peekAt(self: *const Compiler, k: usize) Token {
    if (self.pos + k < self.toks.len) return self.toks[self.pos + k];
    return eof_tok;
}

fn advance(self: *Compiler) Token {
    const t = self.peek();
    if (self.pos < self.toks.len) self.pos += 1;
    return t;
}

fn accept(self: *Compiler, text: []const u8) bool {
    if (self.peek().is(text)) {
        self.pos += 1;
        return true;
    }
    return false;
}

noinline fn syntax(self: *Compiler, t: Token) Error {
    try self.diag.err(t.line, t.file, t.text, "syntax error");
    return error.Syntax;
}

fn expect(self: *Compiler, text: []const u8) Error!Token {
    const t = self.peek();
    if (!t.is(text)) return self.syntax(t);
    self.pos += 1;
    return t;
}

noinline fn report(self: *Compiler, t: Token, token: []const u8, msg: []const u8) Error!void {
    try self.diag.err(t.line, t.file, token, msg);
}

noinline fn errFmt(self: *Compiler, t: Token, token: []const u8, comptime fmt: []const u8, args: anytype) Error!void {
    try self.diag.errFmt(t.line, t.file, token, fmt, args);
}

// Keywords.

const keywords1 = [_][]const u8{ "attribute", "const", "uniform", "varying", "break", "continue", "do", "for", "while", "if", "else", "in", "out", "inout", "float", "int", "void", "bool", "true", "false", "lowp", "mediump", "highp", "precision", "invariant", "discard", "return", "mat2", "mat3", "mat4", "vec2", "vec3", "vec4", "ivec2", "ivec3", "ivec4", "bvec2", "bvec3", "bvec4", "sampler2D", "samplerCube", "struct" };
const keywords3 = [_][]const u8{ "const", "uniform", "layout", "centroid", "flat", "smooth", "break", "continue", "do", "for", "while", "switch", "case", "default", "if", "else", "in", "out", "inout", "float", "int", "void", "bool", "true", "false", "invariant", "discard", "return", "mat2", "mat3", "mat4", "mat2x2", "mat2x3", "mat2x4", "mat3x2", "mat3x3", "mat3x4", "mat4x2", "mat4x3", "mat4x4", "vec2", "vec3", "vec4", "ivec2", "ivec3", "ivec4", "bvec2", "bvec3", "bvec4", "uint", "uvec2", "uvec3", "uvec4", "lowp", "mediump", "highp", "precision", "sampler2D", "sampler3D", "samplerCube", "sampler2DShadow", "samplerCubeShadow", "sampler2DArray", "sampler2DArrayShadow", "isampler2D", "isampler3D", "isamplerCube", "isampler2DArray", "usampler2D", "usampler3D", "usamplerCube", "usampler2DArray", "struct" };
const reserved1 = [_][]const u8{ "asm", "class", "union", "enum", "typedef", "template", "this", "packed", "goto", "switch", "default", "inline", "noinline", "volatile", "public", "static", "extern", "external", "interface", "flat", "long", "short", "double", "half", "fixed", "unsigned", "superp", "input", "output", "hvec2", "hvec3", "hvec4", "dvec2", "dvec3", "dvec4", "fvec2", "fvec3", "fvec4", "sampler1D", "sampler3D", "sampler1DShadow", "sampler2DShadow", "sampler2DRect", "sampler3DRect", "sampler2DRectShadow", "sizeof", "cast", "namespace", "using" };
const reserved3 = [_][]const u8{ "attribute", "varying", "coherent", "volatile", "restrict", "readonly", "writeonly", "resource", "atomic_uint", "noperspective", "patch", "sample", "subroutine", "common", "partition", "active", "asm", "class", "union", "enum", "typedef", "template", "this", "goto", "inline", "noinline", "public", "static", "extern", "external", "interface", "long", "short", "double", "half", "fixed", "unsigned", "superp", "input", "output", "hvec2", "hvec3", "hvec4", "dvec2", "dvec3", "dvec4", "fvec2", "fvec3", "fvec4", "sampler3DRect", "filter", "image1D", "image2D", "image3D", "imageCube", "iimage1D", "iimage2D", "iimage3D", "iimageCube", "uimage1D", "uimage2D", "uimage3D", "uimageCube", "image1DArray", "image2DArray", "iimage1DArray", "iimage2DArray", "uimage1DArray", "uimage2DArray", "image1DShadow", "image2DShadow", "image1DArrayShadow", "image2DArrayShadow", "imageBuffer", "iimageBuffer", "uimageBuffer", "sampler1D", "sampler1DShadow", "sampler1DArray", "sampler1DArrayShadow", "isampler1D", "isampler1DArray", "usampler1D", "usampler1DArray", "sampler2DRect", "sampler2DRectShadow", "isampler2DRect", "usampler2DRect", "samplerBuffer", "isamplerBuffer", "usamplerBuffer", "sampler2DMS", "isampler2DMS", "usampler2DMS", "sampler2DMSArray", "isampler2DMSArray", "usampler2DMSArray", "sizeof", "cast", "namespace", "using" };

fn inList(list: []const []const u8, s: []const u8) bool {
    for (list) |x| {
        if (std.mem.eql(u8, x, s)) return true;
    }
    return false;
}

fn isKeyword(self: *const Compiler, s: []const u8) bool {
    return inList(if (self.version == 100) &keywords1 else &keywords3, s);
}

fn isReserved(self: *const Compiler, s: []const u8) bool {
    return inList(if (self.version == 100) &reserved1 else &reserved3, s);
}

/// A basic type keyword, for this version.
fn basicType(self: *const Compiler, s: []const u8) ?Type {
    const t1 = [_]struct { []const u8, Type }{
        .{ "float", .float },         .{ "int", .int },                 .{ "bool", .bool },   .{ "vec2", .vec2 },   .{ "vec3", .vec3 },
        .{ "vec4", .vec4 },           .{ "ivec2", .ivec2 },             .{ "ivec3", .ivec3 }, .{ "ivec4", .ivec4 }, .{ "bvec2", .bvec2 },
        .{ "bvec3", .bvec3 },         .{ "bvec4", .bvec4 },             .{ "mat2", .mat2 },   .{ "mat3", .mat3 },   .{ "mat4", .mat4 },
        .{ "sampler2D", .sampler2D }, .{ "samplerCube", .samplerCube },
    };
    for (t1) |e| {
        if (std.mem.eql(u8, e[0], s)) return e[1];
    }
    if (self.version == 100) return null;
    const t3 = [_]struct { []const u8, Type }{
        .{ "uint", .uint },                           .{ "uvec2", .uvec2 },                               .{ "uvec3", .uvec3 },                   .{ "uvec4", .uvec4 },
        .{ "mat2x2", .mat2 },                         .{ "mat2x3", .mat2x3 },                             .{ "mat2x4", .mat2x4 },                 .{ "mat3x2", .mat3x2 },
        .{ "mat3x3", .mat3 },                         .{ "mat3x4", .mat3x4 },                             .{ "mat4x2", .mat4x2 },                 .{ "mat4x3", .mat4x3 },
        .{ "mat4x4", .mat4 },                         .{ "sampler3D", .sampler3D },                       .{ "sampler2DArray", .sampler2DArray }, .{ "sampler2DShadow", .sampler2DShadow },
        .{ "samplerCubeShadow", .samplerCubeShadow }, .{ "sampler2DArrayShadow", .sampler2DArrayShadow }, .{ "isampler2D", .isampler2D },         .{ "isampler3D", .isampler3D },
        .{ "isamplerCube", .isamplerCube },           .{ "isampler2DArray", .isampler2DArray },           .{ "usampler2D", .usampler2D },         .{ "usampler3D", .usampler3D },
        .{ "usamplerCube", .usamplerCube },           .{ "usampler2DArray", .usampler2DArray },
    };
    for (t3) |e| {
        if (std.mem.eql(u8, e[0], s)) return e[1];
    }
    return null;
}

fn precisionKeyword(s: []const u8) ?Precision {
    if (std.mem.eql(u8, s, "highp")) return .high;
    if (std.mem.eql(u8, s, "mediump")) return .medium;
    if (std.mem.eql(u8, s, "lowp")) return .low;
    return null;
}

// Memory.

fn alloc(self: *Compiler, n: u32) Allocator.Error!u32 {
    const off: u32 = @intCast(self.image.items.len);
    try self.image.appendNTimes(self.arena, 0, n);
    return off;
}

fn constWords(self: *Compiler, words: []const u32) Allocator.Error!u32 {
    const off: u32 = @intCast(self.image.items.len);
    try self.image.appendSlice(self.arena, words);
    return off;
}

noinline fn newNode(self: *Compiler, n: Node) Allocator.Error!*Node {
    const p = try self.arena.create(Node);
    p.* = n;
    p.depth = nodeDepth(p);
    return p;
}

/// ANGLE's AST depth, from the children: an expression statement is the
/// expression itself there, and an if or loop body is always a block.
fn nodeDepth(n: *const Node) u16 {
    var d: u32 = 0;
    var any = n.list.len > 0;
    for ([_]?*Node{ n.a, n.b, n.c, n.d }, 0..) |child, k| {
        const c = child orelse continue;
        any = true;
        var cd: u32 = c.depth;
        const body = (n.op == .if_stmt and k > 0) or (n.op == .loop and k == 3);
        if (body and c.op != .block) cd += 1;
        d = @max(d, cd);
    }
    for (n.list) |c| d = @max(d, c.depth);
    if (!any) return 0;
    if (n.op != .expr_stmt) d += 1;
    return @intCast(@min(d, std.math.maxInt(u16)));
}

/// A node computing `len` words into a temporary of its own.
noinline fn computed(self: *Compiler, n: Node) Allocator.Error!*Node {
    var v = n;
    v.off = try self.alloc(@max(v.len, 1));
    return self.newNode(v);
}

fn leaf(self: *Compiler, off: u32, uni: bool) Allocator.Error!*Node {
    return self.newNode(.{ .op = if (uni) .uni else .mem, .off = off });
}

noinline fn constExpr(self: *Compiler, words: []const u32, ty: Ty) Allocator.Error!Expr {
    const off = try self.constWords(words);
    return .{ .node = try self.leaf(off, false), .ty = ty, .q = .const_, .constant = true };
}

fn constValue(self: *const Compiler, e: Expr) []const u32 {
    std.debug.assert(e.constant);
    return self.image.items[e.node.off .. e.node.off + e.ty.words()];
}

/// Evaluates `node` now (its operands are all constant).
fn fold(self: *Compiler, node: *Node, ty: Ty, prec: Precision) Allocator.Error!Expr {
    var m: interp.Machine = .{ .mem = self.image.items.ptr, .uni = &no_uniforms };
    const p = interp.eval(&m, node);
    const n = ty.words();
    const tmp = try self.arena.dupe(u32, p[0..n]);
    var e = try self.constExpr(tmp, ty);
    // Constants keep their operation's precision (literals have none).
    e.prec = if (ty.isBase(.bool)) .none else prec;
    return e;
}

const no_uniforms = [_]u32{0};

// Scopes and symbols.

fn pushScope(self: *Compiler) Allocator.Error!void {
    var s: Scope = .{
        .start = self.syms.items.len,
        .float_p = .none,
        .int_p = .none,
        .samplers = @splat(.none),
    };
    if (self.scopes.items.len > 0) {
        const prev = self.scopes.items[self.scopes.items.len - 1];
        s.float_p = prev.float_p;
        s.int_p = prev.int_p;
        s.samplers = prev.samplers;
    } else {
        s.float_p = if (self.opts.stage == .vertex) .high else .none;
        s.int_p = if (self.opts.stage == .vertex) .high else .medium;
        s.samplers[samplerIndex(.sampler2D)] = .low;
        s.samplers[samplerIndex(.samplerCube)] = .low;
    }
    try self.scopes.append(self.arena, s);
}

fn popScope(self: *Compiler) void {
    const s = self.scopes.pop().?;
    self.syms.shrinkRetainingCapacity(s.start);
}

fn samplerIndex(t: Type) usize {
    return @backingInt(t) - @backingInt(Type.sampler2D);
}

fn scope(self: *Compiler) *Scope {
    return &self.scopes.items[self.scopes.items.len - 1];
}

fn lookup(self: *const Compiler, name: []const u8) ?Sym {
    var k = self.syms.items.len;
    while (k > 0) {
        k -= 1;
        if (std.mem.eql(u8, self.syms.items[k].name, name)) return self.syms.items[k];
    }
    return null;
}

fn lookupStruct(self: *const Compiler, name: []const u8) ?*const StructDef {
    const s = self.lookup(name) orelse return null;
    return switch (s.v) {
        .structure => |d| d,
        else => null,
    };
}

fn inCurrentScope(self: *Compiler, name: []const u8) bool {
    const s = self.scope();
    for (self.syms.items[s.start..]) |sym| {
        if (std.mem.eql(u8, sym.name, name)) return true;
    }
    return false;
}

fn defaultPrecision(self: *Compiler, ty: Ty) Precision {
    if (ty.kind != .basic) return .none;
    const s = self.scope();
    return switch (ty.basic.base()) {
        .float => s.float_p,
        .int, .uint => s.int_p,
        .bool => .none,
        .sampler => s.samplers[samplerIndex(ty.basic)],
    };
}

/// Checks a declared name: reserved prefixes and words.
fn checkName(self: *Compiler, t: Token) Error!bool {
    const name = t.text;
    if (std.mem.startsWith(u8, name, "gl_") or std.mem.startsWith(u8, name, "webgl_") or std.mem.startsWith(u8, name, "_webgl_")) {
        try self.report(t, name, "reserved built-in name");
        return false;
    }
    if (std.mem.indexOf(u8, name, "__") != null) {
        try self.report(t, name, "identifiers containing two consecutive underscores (__) are reserved as possible future keywords");
        return false;
    }
    return true;
}

fn newVar(self: *Compiler, v: Var) Allocator.Error!*Var {
    const p = try self.arena.create(Var);
    p.* = v;
    p.id = @intCast(self.vars.items.len);
    try self.vars.append(self.arena, p);
    return p;
}

fn addVarSym(self: *Compiler, v: *Var) Allocator.Error!void {
    try self.syms.append(self.arena, .{ .name = v.name, .v = .{ .variable = v } });
}

fn noteRef(self: *Compiler, v: *Var) Allocator.Error!void {
    if (self.dead > 0) return;
    const list = self.sink orelse if (self.cur_fn) |f| &f.refs else &self.global_refs;
    try list.append(self.arena, v.id);
}

// Messages.

fn qualName(self: *const Compiler, q: Q) []const u8 {
    return switch (q) {
        .temp, .global => "",
        .const_, .param_const => "const",
        .uniform, .builtin_uniform => "uniform",
        .attribute => if (self.version == 100) "attribute" else "in",
        .varying_in => if (self.version == 100) "varying" else "in",
        .varying_out => if (self.version == 100) "varying" else "out",
        .frag_out => "out",
        .param_in => "in",
        .param_out => "out",
        .param_inout => "inout",
        .builtin_in => "in",
        .builtin_out => "out",
    };
}

fn describe(self: *Compiler, q: Q, prec: Precision, ty: Ty) Allocator.Error![]const u8 {
    const qn = self.qualName(q);
    const pn = prec.name();
    const tn = try ty.describe(self.arena);
    return std.fmt.allocPrint(self.arena, "{s}{s}{s}{s}{s}", .{ qn, if (qn.len > 0) " " else "", pn, if (pn.len > 0) " " else "", tn });
}

fn describeExpr(self: *Compiler, e: Expr) Allocator.Error![]const u8 {
    if (e.qname) |qn| {
        const pn = e.prec.name();
        return std.fmt.allocPrint(self.arena, "{s} {s}{s}{s}", .{ qn, pn, if (pn.len > 0) " " else "", try e.ty.describe(self.arena) });
    }
    return self.describe(e.q, e.prec, e.ty);
}

/// The placeholder ANGLE continues with after an error: a const float.
noinline fn errExpr(self: *Compiler) Error!Expr {
    const off = try self.constWords(&.{0});
    return .{
        .node = try self.leaf(off, false),
        .ty = Ty.of(.float),
        .q = .const_,
        .prec = .high,
        .constant = true,
    };
}

/// What ANGLE continues with after a call it couldn't resolve: a const
/// mediump float, whatever the defaults.
fn noMatch(self: *Compiler) Error!Expr {
    var e = try self.errExpr();
    e.prec = .medium;
    return e;
}

/// ANGLE's result for a constructor it rejected: a constant zero.
fn zeroOf(self: *Compiler, ty: Ty) Error!Expr {
    const words = try self.arena.alloc(u32, @max(ty.words(), 1));
    @memset(words, 0);
    return self.constExpr(words, ty);
}

// Built-in variables.

/// ANGLE's name for a built-in's qualifier, as its messages print it.
fn builtinQualifier(name: []const u8) ?[]const u8 {
    const names = [_]struct { []const u8, []const u8 }{
        .{ "gl_Position", "Position" },
        .{ "gl_PointSize", "PointSize" },
        .{ "gl_VertexID", "VertexId" },
        .{ "gl_InstanceID", "InstanceId" },
        .{ "gl_FragCoord", "FragCoord" },
        .{ "gl_FrontFacing", "FrontFacing" },
        .{ "gl_PointCoord", "PointCoord" },
        .{ "gl_FragDepth", "FragDepth" },
        .{ "gl_FragColor", "FragColor" },
        .{ "gl_FragData", "FragData" },
        .{ "gl_FragDepthEXT", "FragDepth" },
    };
    for (names) |n| {
        if (std.mem.eql(u8, n[0], name)) return n[1];
    }
    return null;
}

fn builtinVar(self: *Compiler, name: []const u8, ty: Ty, q: Q, prec: Precision) Allocator.Error!*Var {
    const v = try self.newVar(.{ .id = 0, .name = name, .ty = ty, .q = q, .prec = prec, .qname = builtinQualifier(name) });
    v.off = try self.alloc(ty.words());
    try self.addVarSym(v);
    if (q == .builtin_out) try self.resets.append(self.arena, .{ .off = v.off, .len = ty.words() });
    return v;
}

fn builtinConst(self: *Compiler, name: []const u8, value: i32) Allocator.Error!void {
    const v = try self.newVar(.{ .id = 0, .name = name, .ty = Ty.of(.int), .q = .const_, .prec = .high, .constant = true });
    v.off = try self.constWords(&.{@bitCast(value)});
    try self.addVarSym(v);
}

fn declareBuiltins(self: *Compiler) Error!void {
    const b = &self.builtin_vars;
    const v3 = self.version == 300;
    if (self.opts.stage == .vertex) {
        b.position = try self.builtinVar("gl_Position", Ty.of(.vec4), .builtin_out, .high);
        b.point_size = try self.builtinVar("gl_PointSize", Ty.of(.float), .builtin_out, if (v3) .high else .medium);
        if (v3) {
            b.vertex_id = try self.builtinVar("gl_VertexID", Ty.of(.int), .builtin_in, .high);
            b.instance_id = try self.builtinVar("gl_InstanceID", Ty.of(.int), .builtin_in, .high);
        }
    } else {
        b.frag_coord = try self.builtinVar("gl_FragCoord", Ty.of(.vec4), .builtin_in, if (v3) .high else .medium);
        b.front_facing = try self.builtinVar("gl_FrontFacing", Ty.of(.bool), .builtin_in, .none);
        b.point_coord = try self.builtinVar("gl_PointCoord", Ty.of(.vec2), .builtin_in, .medium);
        if (v3) {
            b.frag_depth = try self.builtinVar("gl_FragDepth", Ty.of(.float), .builtin_out, .high);
        } else {
            b.frag_color = try self.builtinVar("gl_FragColor", Ty.of(.vec4), .builtin_out, .medium);
            const n: u32 = if (self.enabled.contains(.draw_buffers)) self.opts.max_draw_buffers else 1;
            b.frag_data = try self.builtinVar("gl_FragData", .{ .basic = .vec4, .len = n }, .builtin_out, .medium);
            if (self.enabled.contains(.frag_depth)) {
                b.frag_depth = try self.builtinVar("gl_FragDepthEXT", Ty.of(.float), .builtin_out, .high);
            }
        }
    }
    // gl_DepthRange.
    const fields = try self.arena.alloc(StructDef.Field, 3);
    fields[0] = .{ .name = "near", .ty = Ty.of(.float), .offset = 0, .prec = .high };
    fields[1] = .{ .name = "far", .ty = Ty.of(.float), .offset = 1, .prec = .high };
    fields[2] = .{ .name = "diff", .ty = Ty.of(.float), .offset = 2, .prec = .high };
    const st = try self.arena.create(StructDef);
    st.* = .{ .name = "gl_DepthRangeParameters", .fields = fields, .words = 3 };
    try self.syms.append(self.arena, .{ .name = st.name, .v = .{ .structure = st } });
    b.depth_range = try self.builtinVar("gl_DepthRange", .{ .kind = .structure, .st = st }, .builtin_uniform, .high);

    try self.builtinConst("gl_MaxVertexAttribs", 16);
    try self.builtinConst("gl_MaxVertexUniformVectors", limits.current.max_vertex_uniform_vectors);
    try self.builtinConst("gl_MaxVertexTextureImageUnits", limits.current.max_vertex_texture_image_units);
    try self.builtinConst("gl_MaxCombinedTextureImageUnits", limits.current.max_combined_texture_image_units);
    try self.builtinConst("gl_MaxTextureImageUnits", limits.current.max_texture_image_units);
    try self.builtinConst("gl_MaxFragmentUniformVectors", limits.current.max_fragment_uniform_vectors);
    if (v3) {
        try self.builtinConst("gl_MaxVertexOutputVectors", @divExact(limits.current.max_vertex_output_components, 4));
        try self.builtinConst("gl_MaxFragmentInputVectors", @divExact(limits.current.max_fragment_input_components, 4));
        try self.builtinConst("gl_MinProgramTexelOffset", -8);
        try self.builtinConst("gl_MaxProgramTexelOffset", 7);
        try self.builtinConst("gl_MaxDrawBuffers", @intCast(self.opts.max_draw_buffers));
    } else {
        try self.builtinConst("gl_MaxVaryingVectors", limits.current.max_varying_vectors);
        try self.builtinConst("gl_MaxDrawBuffers", if (self.enabled.contains(.draw_buffers)) @intCast(self.opts.max_draw_buffers) else 1);
    }
}

// Declarations.

const Storage = enum { none, const_, uniform, attribute, varying, in, out, inout, buffer };

const Quals = struct {
    storage: Storage = .none,
    storage_tok: ?Token = null,
    prec: ?Precision = null,
    invariant: bool = false,
    flat: bool = false,
    smooth: bool = false,
    centroid: bool = false,
    location: i32 = -1,
    has_layout: bool = false,
    row_major: ?bool = null,
    any: bool = false,
};

fn parseQualifiers(self: *Compiler) Error!Quals {
    var q: Quals = .{};
    while (true) {
        const t = self.peek();
        if (t.kind != .ident) break;
        const s = t.text;
        if (std.mem.eql(u8, s, "layout") and self.version == 300) {
            self.pos += 1;
            _ = try self.expect("(");
            while (!self.peek().is(")")) {
                const id = self.advance();
                if (id.kind != .ident) return self.syntax(id);
                if (self.accept("=")) {
                    const v = self.advance();
                    if (v.kind != .int_lit) return self.syntax(v);
                    if (std.mem.eql(u8, id.text, "location")) q.location = @intCast(Preprocessor.parseInt(v.text) orelse 0);
                } else if (id.is("row_major") or id.is("column_major")) {
                    q.row_major = id.is("row_major");
                } else if (id.is("shared") or id.is("packed")) {
                    try self.report(id, id.text, "Only std140 layout is allowed in WebGL");
                }
                if (!self.accept(",")) break;
            }
            _ = try self.expect(")");
            q.has_layout = true;
        } else if (std.mem.eql(u8, s, "invariant")) {
            self.pos += 1;
            q.invariant = true;
        } else if (self.version == 300 and std.mem.eql(u8, s, "flat")) {
            self.pos += 1;
            q.flat = true;
        } else if (self.version == 300 and std.mem.eql(u8, s, "smooth")) {
            self.pos += 1;
            q.smooth = true;
        } else if (self.version == 300 and std.mem.eql(u8, s, "centroid")) {
            self.pos += 1;
            q.centroid = true;
        } else if (precisionKeyword(s)) |p| {
            self.pos += 1;
            q.prec = p;
        } else {
            const storage: ?Storage = if (std.mem.eql(u8, s, "const")) .const_ else if (std.mem.eql(u8, s, "uniform")) .uniform else if (std.mem.eql(u8, s, "attribute") and self.version == 100) .attribute else if (std.mem.eql(u8, s, "varying") and self.version == 100) .varying else if (std.mem.eql(u8, s, "in")) .in else if (std.mem.eql(u8, s, "out")) .out else if (std.mem.eql(u8, s, "inout")) .inout else null;
            const st = storage orelse break;
            self.pos += 1;
            q.storage = st;
            q.storage_tok = t;
        }
        q.any = true;
    }
    return q;
}

/// A type specifier: a basic type, void, a struct name or a struct definition.
fn parseType(self: *Compiler) Error!?Ty {
    const t = self.peek();
    if (t.kind != .ident) return null;
    if (std.mem.eql(u8, t.text, "void")) {
        self.pos += 1;
        return Ty.void_;
    }
    if (self.basicType(t.text)) |bt| {
        self.pos += 1;
        return Ty.of(bt);
    }
    if (std.mem.eql(u8, t.text, "struct")) {
        self.pos += 1;
        return try self.structDef();
    }
    if (self.lookupStruct(t.text)) |st| {
        self.pos += 1;
        return .{ .kind = .structure, .st = st };
    }
    return null;
}

fn isTypeStart(self: *const Compiler, t: Token) bool {
    if (t.kind != .ident) return false;
    if (std.mem.eql(u8, t.text, "void") or std.mem.eql(u8, t.text, "struct")) return true;
    if (self.basicType(t.text) != null) return true;
    return self.lookupStruct(t.text) != null;
}

fn structDef(self: *Compiler) Error!Ty {
    try self.enter();
    defer self.nesting -= 1;
    if (self.struct_depth > 0) try self.report(self.toks[self.pos - 1], "struct", "Embedded struct definitions are not allowed");
    self.struct_depth += 1;
    defer self.struct_depth -= 1;
    var nesting: u32 = 1;
    var name: []const u8 = "";
    const name_tok = self.peek();
    if (name_tok.kind == .ident and !name_tok.is("{")) {
        self.pos += 1;
        name = name_tok.text;
        _ = try self.checkName(name_tok);
    }
    _ = try self.expect("{");
    var fields: std.ArrayList(StructDef.Field) = .empty;
    var words: u32 = 0;
    while (!self.peek().is("}")) {
        const q = try self.parseQualifiers();
        const fty = (try self.parseType()) orelse return self.syntax(self.peek());
        if (fty.isVoid()) try self.report(self.peek(), self.peek().text, "illegal use of type 'void'");
        while (true) {
            const fname = self.advance();
            if (fname.kind != .ident) return self.syntax(fname);
            var ty = fty;
            if (self.peek().is("[")) ty.len = try self.arraySize();
            for (fields.items) |f| {
                if (std.mem.eql(u8, f.name, fname.text)) try self.report(fname, fname.text, "duplicate field name in structure");
            }
            if (ty.kind == .structure) {
                const inner = ty.st.?;
                if (inner.nesting + 1 > max_struct_nesting) try self.errFmt(fname, fname.text, "Reference of struct type {s} exceeds maximum allowed nesting level of {d}", .{ inner.name, max_struct_nesting });
                nesting = @max(nesting, inner.nesting + 1);
            }
            try fields.append(self.arena, .{ .name = fname.text, .ty = ty, .offset = words, .prec = q.prec orelse self.defaultPrecision(ty.elem()) });
            words += ty.words();
            if (!self.accept(",")) break;
        }
        _ = try self.expect(";");
    }
    _ = try self.expect("}");
    const st = try self.arena.create(StructDef);
    st.* = .{ .name = name, .fields = fields.items, .words = words, .nesting = nesting };
    if (name.len > 0) {
        if (self.inCurrentScope(name)) try self.report(name_tok, name, "redefinition of a struct");
        try self.syms.append(self.arena, .{ .name = name, .v = .{ .structure = st } });
    }
    return .{ .kind = .structure, .st = st };
}

const max_struct_nesting = 4;

/// `[N]`, N a positive constant integer.
fn arraySize(self: *Compiler) Error!u32 {
    const open = try self.expect("[");
    if (self.peek().is("]")) {
        if (self.version == 100) return self.syntax(self.peek());
        self.pos += 1;
        return 0;
    }
    const e = try self.expression();
    _ = try self.expect("]");
    if (!e.constant or !(e.ty.is(.int) or e.ty.is(.uint))) {
        if (!e.constant) try self.report(open, "", "constant expression required");
        try self.report(open, "", "array size must be a constant integer expression");
        return 1;
    }
    const v: i32 = @bitCast(self.constValue(e)[0]);
    if (v <= 0) {
        try self.report(open, "", "array size must be greater than zero");
        return 1;
    }
    return @intCast(v);
}

fn translationUnit(self: *Compiler) Error!void {
    while (self.peek().kind != .eof) {
        try self.externalDeclaration();
    }
}

noinline fn precisionStatement(self: *Compiler) Error!void {
    _ = self.advance(); // precision
    const pt = self.advance();
    const p = precisionKeyword(pt.text) orelse return self.syntax(pt);
    const tt = self.advance();
    const t = self.basicType(tt.text) orelse return self.syntax(tt);
    _ = try self.expect(";");
    const s = self.scope();
    if (t == .float) {
        s.float_p = p;
    } else if (t == .int) {
        s.int_p = p;
    } else if (t.isSampler()) {
        s.samplers[samplerIndex(t)] = p;
    } else {
        try self.report(tt, tt.text, "illegal type argument for default precision qualifier");
    }
}

fn externalDeclaration(self: *Compiler) Error!void {
    const start = self.peek();
    if (start.is("precision")) return self.precisionStatement();
    if (start.is(";")) {
        self.pos += 1;
        return;
    }
    const q = try self.parseQualifiers();
    // invariant gl_Position; / invariant v;
    if (q.invariant and q.storage == .none and q.prec == null and self.peek().kind == .ident and !self.isTypeStart(self.peek()) and self.peekAt(1).is(";")) {
        const name = self.advance();
        _ = self.advance();
        if (self.lookup(name.text) == null) try self.report(name, name.text, "undeclared identifier");
        return;
    }
    // A uniform block.
    if (q.storage == .uniform and self.version == 300 and self.peek().kind == .ident and self.peekAt(1).is("{") and !self.isTypeStart(self.peek())) {
        return self.uniformBlock(q);
    }
    const type_tok = self.peek();
    var ty = (try self.parseType()) orelse {
        if (q.has_layout and self.peek().is(";")) {
            self.pos += 1;
            if (q.row_major) |r| self.row_major = r;
            return;
        }
        if (type_tok.kind == .ident and !self.isKeyword(type_tok.text)) {
            if (self.isReserved(type_tok.text)) {
                try self.report(type_tok, type_tok.text, "Illegal use of reserved word");
            }
        } else if (type_tok.kind == .ident and self.isReserved(type_tok.text)) {
            try self.report(type_tok, type_tok.text, "Illegal use of reserved word");
        }
        return self.syntax(type_tok);
    };
    if (self.peek().is("[") and self.version == 300) ty.len = try self.arraySize();
    if (self.accept(";")) return; // a struct definition alone
    const name = self.peek();
    if (name.kind != .ident) {
        if (name.kind == .ident or self.isReserved(name.text)) {}
        return self.syntax(name);
    }
    if (self.isKeyword(name.text) or self.isReserved(name.text)) {
        if (self.isReserved(name.text)) try self.report(name, name.text, "Illegal use of reserved word");
        return self.syntax(name);
    }
    if (self.peekAt(1).is("(")) {
        self.pos += 1;
        return self.functionDeclaration(q, ty, name);
    }
    const node = try self.declaratorList(q, ty, type_tok, true);
    _ = node;
}

fn uniformBlock(self: *Compiler, q: Quals) Error!void {
    const block_name = self.advance();
    _ = try self.expect("{");
    const row_major = q.row_major orelse self.row_major;
    var members: std.ArrayList(StructDef.Field) = .empty;
    var majors: std.ArrayList(bool) = .empty;
    var words: u32 = 0;
    while (!self.peek().is("}")) {
        const mq = try self.parseQualifiers();
        var mty = (try self.parseType()) orelse return self.syntax(self.peek());
        if (self.peek().is("[")) mty.len = try self.arraySize();
        while (true) {
            const mname = self.advance();
            if (mname.kind != .ident) return self.syntax(mname);
            var ty = mty;
            try majors.append(self.arena, mq.row_major orelse row_major);
            if (self.peek().is("[")) ty.len = try self.arraySize();
            try members.append(self.arena, .{ .name = mname.text, .ty = ty, .offset = words, .prec = mq.prec orelse self.defaultPrecision(ty) });
            words += ty.words();
            if (!self.accept(",")) break;
        }
        _ = try self.expect(";");
    }
    _ = try self.expect("}");
    const base = if (self.layout) |l| Layout.find(l.blocks, block_name.text) else null;
    var id: u32 = 0;
    var block: Block = .{ .instance = "", .members = members.items, .row_major = majors.items, .words = words, .len = 0 };
    if (self.peek().kind == .ident) {
        const inst = self.advance();
        const st = try self.arena.create(StructDef);
        st.* = .{ .name = inst.text, .fields = members.items, .words = words };
        var ty: Ty = .{ .kind = .structure, .st = st };
        if (self.peek().is("[")) ty.len = try self.arraySize();
        const v = try self.newVar(.{ .id = 0, .name = inst.text, .ty = ty, .q = .uniform, .prec = .none });
        v.uni = base != null;
        v.off = base orelse try self.alloc(ty.words());
        try self.addVarSym(v);
        id = v.id;
        block.instance = inst.text;
        block.len = ty.len;
    } else {
        for (members.items) |mem| {
            const v = try self.newVar(.{ .id = 0, .name = mem.name, .ty = mem.ty, .q = .uniform, .prec = mem.prec });
            v.uni = base != null;
            v.off = if (base) |b| b + mem.offset else try self.alloc(mem.ty.words());
            try self.addVarSym(v);
            id = v.id;
        }
    }
    const kept = try self.arena.create(Block);
    kept.* = block;
    try self.iface.append(self.arena, .{
        .name = block_name.text,
        .ty = .void_,
        .prec = .none,
        .kind = .block,
        .var_id = id,
        .line = block_name.line,
        .file = block_name.file,
        .block = kept,
    });
    _ = try self.expect(";");
}

fn checkPrecision(self: *Compiler, t: Token, ty: Ty, prec: Precision) Error!void {
    if (prec != .none or ty.kind != .basic) return;
    const b = ty.basic.base();
    switch (b) {
        .float => try self.report(t, "", "No precision specified for (float)"),
        .int, .uint => try self.report(t, "", "No precision specified for (int)"),
        .sampler => try self.report(t, @tagName(ty.basic), "No precision specified"),
        .bool => {},
    }
}

/// `name [= init], name2 ...;` after the qualifiers and type.
noinline fn declaratorList(self: *Compiler, q: Quals, base_ty: Ty, type_tok: Token, global: bool) Error!?*Node {
    var stmts: std.ArrayList(*Node) = .empty;
    while (true) {
        const name = self.advance();
        if (name.kind != .ident) return self.syntax(name);
        if (self.isReserved(name.text)) {
            try self.report(name, name.text, "Illegal use of reserved word");
            return self.syntax(name);
        }
        var ty = base_ty;
        if (self.peek().is("[")) {
            if (ty.len > 0) return self.syntax(self.peek());
            ty.len = try self.arraySize();
        }
        var init_: ?Expr = null;
        var init_refs: std.ArrayList(u32) = .empty;
        var init_side = false;
        var eq_tok: Token = name;
        if (self.peek().is("=")) {
            eq_tok = self.advance();
            const saved_sink = self.sink;
            const saved_side = self.side_effects;
            self.sink = &init_refs;
            self.side_effects = false;
            init_ = try self.assignment();
            init_side = self.side_effects;
            self.sink = saved_sink;
            self.side_effects = saved_side or init_side;
            // float[] a = float[](...)
            if (ty.len == 0 and base_ty.len == 0 and init_.?.ty.len > 0 and self.peek().is(",") == false and self.version == 300 and ty.isArray()) {}
        }
        if (ty.isArray() and ty.len == 0) {
            // An unsized array takes its initializer's size.
            if (init_) |e| ty.len = e.ty.len;
            if (ty.len == 0) {
                try self.report(name, name.text, "implicitly sized arrays need to be initialized");
                ty.len = 1;
            }
        }
        if (try self.checkName(name)) {
            if (self.inCurrentScope(name.text)) {
                try self.report(name, name.text, "redefinition");
            } else {
                if (try self.declareVar(q, ty, name, eq_tok, init_, init_refs.items, init_side, global)) |n| try stmts.append(self.arena, n);
            }
        }
        _ = type_tok;
        if (!self.accept(",")) break;
    }
    _ = try self.expect(";");
    if (stmts.items.len == 0) return null;
    if (stmts.items.len == 1) return stmts.items[0];
    return try self.newNode(.{ .op = .block, .list = stmts.items });
}

fn storageQ(self: *Compiler, q: Quals, global: bool) Q {
    return switch (q.storage) {
        .none => if (global) .global else .temp,
        .const_ => .const_,
        .uniform => .uniform,
        .attribute => .attribute,
        .varying => if (self.opts.stage == .vertex) .varying_out else .varying_in,
        .in => if (self.opts.stage == .vertex) .attribute else .varying_in,
        .out => if (self.opts.stage == .vertex) .varying_out else .frag_out,
        else => .temp,
    };
}

fn declareVar(self: *Compiler, quals: Quals, ty: Ty, name: Token, eq_tok: Token, init_: ?Expr, init_refs: []const u32, init_side: bool, global: bool) Error!?*Node {
    const q = self.storageQ(quals, global);
    // Qualifier checks.
    if (quals.storage_tok) |st| {
        const s = quals.storage;
        if (!global and s != .const_) {
            try self.report(st, st.text, "only const and default qualifiers can be used for local variables");
        }
        if (self.version == 100 and (s == .in or s == .out)) {
            try self.report(st, st.text, "storage qualifier supported in GLSL ES 3.00 and above only");
        }
        if (s == .attribute and self.opts.stage != .vertex) {
            try self.report(st, st.text, "supported in vertex shaders only");
        }
        if ((q == .attribute or q == .varying_in or q == .varying_out or q == .frag_out) and ty.kind == .structure) {
            try self.report(name, name.text, "cannot be used with a structure");
        }
        if (q == .attribute and self.version == 100 and (ty.isArray() or ty.basic.base() != .float)) {
            try self.report(name, name.text, "cannot be bool or int");
        }
    }
    if (ty.isVoid()) {
        try self.report(name, name.text, "illegal use of type 'void'");
        return null;
    }
    if (ty.hasSampler() and q != .uniform) {
        try self.report(name, name.text, "samplers must be uniform");
    }
    var prec = quals.prec orelse self.defaultPrecision(ty.elem());
    if (ty.kind == .structure) prec = .none;
    try self.checkPrecision(name, ty.elem(), prec);

    const v = try self.newVar(.{ .id = 0, .name = name.text, .ty = ty, .q = q, .prec = prec });
    const words = ty.words();

    switch (q) {
        .const_ => {
            const e = init_ orelse {
                try self.report(name, name.text, "variables with qualifier 'const' must be initialized");
                v.off = try self.alloc(words);
                try self.addVarSym(v);
                return null;
            };
            if (!try self.checkInit(eq_tok, v, e)) {
                v.off = try self.alloc(words);
            } else if (!e.constant) {
                try self.errFmt(eq_tok, "=", "assigning non-constant to '{s}'", .{try self.describe(.const_, prec, ty)});
                v.off = try self.alloc(words);
            } else {
                v.off = e.node.off;
                v.constant = true;
            }
            try self.addVarSym(v);
            return null;
        },
        .uniform => {
            if (init_ != null) try self.report(eq_tok, "=", "cannot initialize this type of qualifier ");
            if (self.layout) |l| {
                if (Layout.find(l.uniforms, name.text)) |off| {
                    v.uni = true;
                    v.off = off;
                }
            }
            if (!v.uni) v.off = try self.alloc(words);
            try self.addVarSym(v);
            try self.addIface(v, .uniform, quals, name);
            return null;
        },
        .attribute, .varying_in => {
            if (init_ != null) try self.report(eq_tok, "=", "cannot initialize this type of qualifier ");
            v.off = try self.alloc(words);
            try self.addVarSym(v);
            const kind: IKind = if (q == .attribute) .attribute else .varying_in;
            try self.addIface(v, kind, quals, name);
            if (self.layout) |l| {
                if (q == .attribute) {
                    if (Layout.find(l.attribs, name.text)) |loc| {
                        const cols = if (ty.kind == .basic) ty.basic.columns() else 1;
                        const rows = if (ty.kind == .basic) ty.basic.rows() else 1;
                        try self.attrib_copies.append(self.arena, .{ .off = v.off, .location = loc, .cols = cols, .rows = rows });
                    }
                } else if (Layout.find(l.varyings, name.text)) |slot| {
                    try self.varying_copies.append(self.arena, .{ .off = v.off, .slot = slot, .len = words });
                }
            }
            return null;
        },
        .varying_out, .frag_out => {
            if (init_ != null) try self.report(eq_tok, "=", "cannot initialize this type of qualifier ");
            v.off = try self.alloc(words);
            try self.addVarSym(v);
            try self.resets.append(self.arena, .{ .off = v.off, .len = words });
            const kind: IKind = if (q == .varying_out) .varying_out else .frag_out;
            try self.addIface(v, kind, quals, name);
            if (q == .frag_out) {
                self.user_outputs += 1;
                if (ty.kind != .basic or ty.basic.isMatrix() or ty.basic.isSampler() or ty.basic.base() == .bool) {
                    try self.report(name, name.text, "cannot be bool or matrix");
                }
            }
            if (self.layout) |l| {
                if (q == .varying_out) {
                    if (Layout.find(l.varyings, name.text)) |slot| {
                        try self.varying_copies.append(self.arena, .{ .off = v.off, .slot = slot, .len = words });
                    }
                } else if (Layout.find(l.outputs, name.text)) |loc| {
                    try self.out_copies.append(self.arena, .{ .off = v.off, .location = loc, .comps = ty.basic.rows(), .count = @max(ty.len, 1), .stride = ty.basic.rows() });
                }
            }
            return null;
        },
        .global, .temp => {
            v.off = try self.alloc(words);
            v.removable = true;
            try self.addVarSym(v);
            // The declaration, for dropping it if nothing reads the variable.
            const decl_id: u32 = @intCast(self.decls.items.len);
            try self.decls.append(self.arena, .{ .var_id = v.id, .refs = try self.arena.dupe(u32, init_refs), .side_effects = init_side });
            v.decl = decl_id;
            if (self.dead == 0) {
                if (self.cur_fn) |f| try f.decls.append(self.arena, decl_id) else try self.global_decls.append(self.arena, decl_id);
            }
            if (q == .global) try self.resets.append(self.arena, .{ .off = v.off, .len = words });
            const target: Expr = .{ .node = try self.leaf(v.off, false), .ty = ty, .q = q, .prec = prec, .lv = v };
            if (init_) |e| {
                if (!try self.checkInit(eq_tok, v, e)) return null;
                if (q == .global and e.constant) {
                    @memcpy(self.image.items[v.off .. v.off + words], self.constValue(e));
                    return null;
                }
                if (q == .global and self.version == 300 and !e.constant) {
                    try self.report(eq_tok, "=", "global variable initializers must be constant expressions");
                    return null;
                }
                if (q == .global) {
                    try self.diag.warn(eq_tok.line, eq_tok.file, "=", "global variable initializers should be constant expressions (uniforms and globals are allowed in global initializers for legacy compatibility)");
                }
                const n = try self.newNode(.{ .op = .assign, .a = target.node, .b = e.node, .len = words });
                if (q == .global) {
                    try self.prologue.append(self.arena, try self.newNode(.{ .op = .expr_stmt, .a = n }));
                    return null;
                }
                return try self.newNode(.{ .op = .expr_stmt, .a = n });
            }
            if (q == .temp) return try self.newNode(.{ .op = .zero, .off = v.off, .len = words });
            return null;
        },
        else => unreachable,
    }
}

fn addIface(self: *Compiler, v: *Var, kind: IKind, quals: Quals, at: Token) Allocator.Error!void {
    v.iface = @intCast(self.iface.items.len);
    try self.iface.append(self.arena, .{
        .name = v.name,
        .ty = v.ty,
        .prec = v.prec,
        .kind = kind,
        .location = quals.location,
        .flat = quals.flat or (v.ty.kind == .basic and (v.ty.basic.base() == .int or v.ty.basic.base() == .uint)),
        .var_id = v.id,
        .line = at.line,
        .file = at.file,
    });
}

/// An initializer's type check ("=" errors).
fn checkInit(self: *Compiler, eq_tok: Token, v: *Var, e: Expr) Error!bool {
    if (e.ty.eql(v.ty)) return true;
    if (dimensionsDiffer(e.ty, v.ty)) try self.report(eq_tok, "=", "dimension mismatch");
    if (e.ty.isArray() != v.ty.isArray()) try self.report(eq_tok, "=", "array / non-array mismatch");
    try self.errFmt(eq_tok, "=", "cannot convert from '{s}' to '{s}'", .{ try self.describeExpr(e), try self.describe(v.q, v.prec, v.ty) });
    return false;
}

fn dimensionsDiffer(a: Ty, b: Ty) bool {
    if (a.kind != .basic or b.kind != .basic or a.len != b.len or a.basic.base() != b.basic.base()) return false;
    return a.basic.rows() != b.basic.rows() or a.basic.columns() != b.basic.columns();
}

// Functions.

fn functionDeclaration(self: *Compiler, q: Quals, ret: Ty, name: Token) Error!void {
    if (self.scopes.items.len > 2) return self.syntax(name);
    _ = try self.expect("(");
    var params: std.ArrayList(Param) = .empty;
    if (self.peek().is("void") and self.peekAt(1).is(")")) {
        self.pos += 1;
    } else if (!self.peek().is(")")) {
        while (true) {
            const pq = try self.parseQualifiers();
            const ptt = self.peek();
            var pty = (try self.parseType()) orelse return self.syntax(self.peek());
            var pname: []const u8 = "";
            const pname_tok = self.peek();
            if (self.peek().kind == .ident and !self.peek().is(",") and !self.peek().is(")")) {
                pname = self.advance().text;
            }
            if (self.peek().is("[")) pty.len = try self.arraySize();
            if (pty.isVoid()) try self.report(ptt, ptt.text, "illegal use of type 'void'");
            const dir: ir.Dir = switch (pq.storage) {
                .out => .out,
                .inout => .inout,
                else => .in,
            };
            var prec = pq.prec orelse self.defaultPrecision(pty.elem());
            if (pty.kind == .structure) prec = .none;
            if (pname.len > 0) try self.checkPrecision(pname_tok, pty.elem(), prec);
            try params.append(self.arena, .{ .name = pname, .ty = pty, .dir = dir, .prec = prec, .is_const = pq.storage == .const_ });
            if (!self.accept(",")) break;
        }
    }
    _ = try self.expect(")");
    _ = q;

    if (builtins.isName(name.text, self.version)) {
        try self.report(name, name.text, "built-in functions cannot be redefined");
    } else if (std.mem.startsWith(u8, name.text, "gl_") or std.mem.startsWith(u8, name.text, "webgl_") or std.mem.startsWith(u8, name.text, "_webgl_")) {
        try self.report(name, name.text, "reserved built-in name");
    }
    const ret_prec = self.defaultPrecision(ret);
    if (!ret.isVoid()) try self.checkPrecision(name, ret, ret_prec);

    // Find or create the overload.
    const set = try self.funcSet(name.text);
    var func: ?*Func = null;
    for (set.items) |f| {
        if (sameParams(f.params, params.items)) {
            func = f;
            break;
        }
    }
    if (func) |f| {
        if (!f.ret.eql(ret)) try self.report(name, name.text, "function must have the same return type in all of its declarations");
    } else {
        const f = try self.arena.create(Func);
        f.* = .{
            .id = @intCast(self.funcs.items.len),
            .name = name.text,
            .ret = ret,
            .ret_prec = ret_prec,
            .params = params.items,
            .code = .{ .name = name.text },
            .line = name.line,
        };
        const ps = try self.arena.alloc(ir.Func.Param, params.items.len);
        for (params.items, ps) |p, *ip| {
            ip.* = .{ .off = try self.alloc(p.ty.words()), .len = p.ty.words(), .dir = p.dir };
        }
        f.code.params = ps;
        f.code.ret_len = ret.words();
        f.code.ret_off = try self.alloc(@max(ret.words(), 1));
        try self.funcs.append(self.arena, f);
        try set.append(self.arena, f);
        func = f;
    }
    const f = func.?;
    if (self.accept(";")) return;
    if (!self.peek().is("{")) return self.syntax(self.peek());
    if (f.defined) try self.report(name, name.text, "function already has a body");
    if (std.mem.eql(u8, name.text, "main")) {
        if (params.items.len > 0) try self.report(name, "main", "function cannot take any parameter(s)");
        if (!ret.isVoid()) try self.report(name, "main", "main function cannot return a value");
    }
    f.defined = true;
    try self.def_order.append(self.arena, f.id);
    // The body, with the parameters in its scope.
    try self.pushScope();
    for (params.items, f.code.params) |*p, ip| {
        if (p.name.len == 0) continue;
        const pq: Q = if (p.is_const) .param_const else switch (p.dir) {
            .in => .param_in,
            .out => .param_out,
            .inout => .param_inout,
        };
        const v = try self.newVar(.{ .id = 0, .name = p.name, .ty = p.ty, .q = pq, .prec = p.prec, .off = ip.off });
        p.var_ = v;
        if (try self.checkName(.{ .kind = .ident, .text = p.name, .line = name.line, .file = name.file })) {
            if (self.inCurrentScope(p.name)) {
                try self.report(name, p.name, "redefinition");
            } else try self.addVarSym(v);
        }
    }
    const saved = self.cur_fn;
    self.cur_fn = f;
    self.pos += 1; // {
    var stmts: std.ArrayList(*Node) = .empty;
    while (!self.peek().is("}")) {
        if (self.peek().kind == .eof) return self.syntax(self.peek());
        if (try self.statement()) |s| try stmts.append(self.arena, s);
    }
    self.pos += 1;
    self.cur_fn = saved;
    self.popScope();
    f.code.body = try self.newNode(.{ .op = .block, .list = stmts.items });
    if (!ret.isVoid() and !f.has_return) {
        try self.report(name, name.text, "Function does not return a value");
    }
}

fn sameParams(a: []const Param, b: []const Param) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!x.ty.eql(y.ty)) return false;
    }
    return true;
}

fn funcSet(self: *Compiler, name: []const u8) Error!*std.ArrayList(*Func) {
    // Functions live in the global scope.
    const gs = self.scopes.items[1];
    for (self.syms.items[gs.start..]) |s| {
        if (std.mem.eql(u8, s.name, name)) {
            switch (s.v) {
                .funcs => |set| return set,
                else => {
                    try self.report(self.peek(), name, "redefinition");
                    break;
                },
            }
        }
    }
    const set = try self.arena.create(std.ArrayList(*Func));
    set.* = .empty;
    const sym: Sym = .{ .name = name, .v = .{ .funcs = set } };
    // Insert at the end of the global scope (function declarations only
    // happen there).
    try self.syms.append(self.arena, sym);
    return set;
}

// Statements.

fn statement(self: *Compiler) Error!?*Node {
    try self.enter();
    defer self.nesting -= 1;
    const t = self.peek();
    if (t.is("{")) return self.blockStatement();
    if (t.is(";")) {
        self.pos += 1;
        return null;
    }
    if (t.is("if")) return self.ifStatement();
    if (t.is("for")) return self.forStatement();
    if (t.is("while")) return self.whileStatement();
    if (t.is("do")) return self.doStatement();
    if (t.is("switch") and self.version == 300) return self.switchStatement();
    if (t.is("break") or t.is("continue") or t.is("discard")) return self.jumpStatement();
    if (t.is("return")) return self.returnStatement();
    if (t.is("precision")) {
        try self.precisionStatement();
        return null;
    }
    if (t.is("case") or t.is("default")) {
        if (self.switch_depth == 0) return self.syntax(t);
        return null;
    }
    if (self.startsDeclaration()) return self.localDeclaration();
    return self.expressionStatement();
}

noinline fn blockStatement(self: *Compiler) Error!?*Node {
    self.pos += 1;
    try self.pushScope();
    defer self.popScope();
    return try self.blockBody();
}

noinline fn expressionStatement(self: *Compiler) Error!?*Node {
    const e = try self.expression();
    _ = try self.expect(";");
    return try self.newNode(.{ .op = .expr_stmt, .a = e.node });
}

noinline fn jumpStatement(self: *Compiler) Error!?*Node {
    const t = self.advance();
    _ = try self.expect(";");
    if (t.is("break")) {
        if (self.loops.items.len == 0 and self.switch_depth == 0) try self.report(t, "", "break statement only allowed in loops and switch statements");
        return try self.newNode(.{ .op = .brk });
    }
    if (t.is("continue")) {
        if (self.loops.items.len == 0) try self.report(t, "", "continue statement only allowed in loops");
        return try self.newNode(.{ .op = .cont });
    }
    if (self.opts.stage != .fragment) try self.report(t, "discard", "discard supported in fragment shaders only");
    return try self.newNode(.{ .op = .discard });
}

fn blockBody(self: *Compiler) Error!*Node {
    var stmts: std.ArrayList(*Node) = .empty;
    while (!self.peek().is("}")) {
        if (self.peek().kind == .eof) return self.syntax(self.peek());
        if (try self.statement()) |s| try stmts.append(self.arena, s);
    }
    self.pos += 1;
    return try self.newNode(.{ .op = .block, .list = stmts.items });
}

fn startsDeclaration(self: *const Compiler) bool {
    const t = self.peek();
    if (t.kind != .ident) return false;
    if (precisionKeyword(t.text) != null) return true;
    if (t.is("const") or t.is("invariant") or t.is("struct") or t.is("in") or t.is("out") or t.is("inout") or t.is("uniform") or t.is("attribute") or t.is("varying") or t.is("flat") or t.is("smooth") or t.is("layout") or t.is("centroid")) return true;
    if (!self.isTypeStart(t)) return false;
    // `vec4(...)` / `S(...)` are constructors; `float[2](...)` too.
    const n = self.peekAt(1);
    if (n.kind == .ident) return true;
    if (n.is("[")) {
        // Find the matching ']' and look past it.
        var k: usize = 2;
        var depth: u32 = 1;
        while (self.pos + k < self.toks.len) : (k += 1) {
            const x = self.peekAt(k);
            if (x.is("[")) depth += 1;
            if (x.is("]")) {
                depth -= 1;
                if (depth == 0) return self.peekAt(k + 1).kind == .ident;
            }
        }
    }
    return false;
}

noinline fn localDeclaration(self: *Compiler) Error!?*Node {
    const q = try self.parseQualifiers();
    const type_tok = self.peek();
    var ty = (try self.parseType()) orelse {
        if (self.isReserved(type_tok.text)) try self.report(type_tok, type_tok.text, "Illegal use of reserved word");
        return self.syntax(type_tok);
    };
    if (self.peek().is("[")) ty.len = try self.arraySize();
    if (self.accept(";")) return null;
    return self.declaratorList(q, ty, type_tok, false);
}

fn condition(self: *Compiler, kw: Token) Error!Expr {
    const e = try self.expression();
    if (!e.ty.is(.bool)) try self.report(kw, "", "boolean expression expected");
    return e;
}

noinline fn ifStatement(self: *Compiler) Error!?*Node {
    const kw = self.advance();
    _ = try self.expect("(");
    const c = try self.condition(kw);
    _ = try self.expect(")");
    // ANGLE checks the condition twice.
    if (!c.ty.is(.bool)) try self.report(kw, "", "boolean expression expected");
    // A constant condition: the other branch is dead (ANGLE folds it away).
    const known: ?bool = if (c.constant and c.ty.is(.bool)) self.constValue(c)[0] != 0 else null;
    if (known != null and !known.?) self.dead += 1;
    const then_ = try self.scopedStatement();
    if (known != null and !known.?) self.dead -= 1;
    var else_: ?*Node = null;
    if (self.accept("else")) {
        if (known != null and known.?) self.dead += 1;
        else_ = try self.scopedStatement();
        if (known != null and known.?) self.dead -= 1;
    }
    if (known) |k| {
        return if (k) then_ else else_;
    }
    return try self.newNode(.{
        .op = .if_stmt,
        .a = c.node,
        .b = then_ orelse try self.newNode(.{ .op = .nop }),
        .c = else_,
    });
}

/// A statement with its own scope (if/loop bodies).
fn scopedStatement(self: *Compiler) Error!?*Node {
    try self.pushScope();
    defer self.popScope();
    return self.statement();
}

fn loopBody(self: *Compiler, index: ?*Var) Error!*Node {
    try self.loops.append(self.arena, .{ .index = index });
    defer _ = self.loops.pop();
    const body = try self.scopedStatement();
    return body orelse try self.newNode(.{ .op = .nop });
}

noinline fn whileStatement(self: *Compiler) Error!?*Node {
    const kw = self.advance();
    _ = try self.expect("(");
    try self.pushScope();
    defer self.popScope();
    const c = try self.condition(kw);
    _ = try self.expect(")");
    if (self.version == 100) {
        try self.report(kw, "while", "This type of loop is not allowed");
        try self.report(kw, "for", "Missing init declaration");
        try self.expectedLoopIndex(c, kw);
    }
    const body = try self.loopBody(null);
    return try self.newNode(.{ .op = .loop, .b = c.node, .d = body });
}

fn expectedLoopIndex(self: *Compiler, c: Expr, kw: Token) Error!void {
    _ = c;
    // ANGLE names the condition's first symbol.
    var k = self.pos;
    while (k > 0) {
        k -= 1;
        if (self.toks[k].is("(")) break;
    }
    if (k + 1 < self.toks.len and self.toks[k + 1].kind == .ident) {
        try self.report(kw, self.toks[k + 1].text, "Expected loop index");
    }
}

noinline fn doStatement(self: *Compiler) Error!?*Node {
    const kw = self.advance();
    const body = try self.loopBody(null);
    _ = try self.expect("while");
    _ = try self.expect("(");
    const c = try self.condition(kw);
    _ = try self.expect(")");
    _ = try self.expect(";");
    if (self.version == 100) {
        try self.report(kw, "do", "This type of loop is not allowed");
    }
    return try self.newNode(.{ .op = .loop, .b = c.node, .d = body, .flags = 1 });
}

noinline fn forStatement(self: *Compiler) Error!?*Node {
    const kw = self.advance();
    _ = try self.expect("(");
    try self.pushScope();
    defer self.popScope();
    var init_: ?*Node = null;
    var index: ?*Var = null;
    const init_tok = self.peek();
    var init_is_decl = false;
    if (!self.accept(";")) {
        if (self.startsDeclaration()) {
            init_is_decl = true;
            const before = self.vars.items.len;
            init_ = try self.localDeclaration();
            if (self.vars.items.len == before + 1) index = self.vars.items[before];
        } else {
            const e = try self.expression();
            _ = try self.expect(";");
            init_ = try self.newNode(.{ .op = .expr_stmt, .a = e.node });
        }
    }
    var cond: ?Expr = null;
    const cond_start = self.pos;
    if (!self.peek().is(";")) cond = try self.condition(kw);
    _ = try self.expect(";");
    var step: ?Expr = null;
    const step_start = self.pos;
    if (!self.peek().is(")")) step = try self.expression();
    _ = try self.expect(")");

    if (self.version == 100) {
        // ESSL 1.00 Appendix A: for (int i = c; i op c; i++).
        if (!init_is_decl or index == null) {
            try self.report(init_tok, "for", "Missing init declaration");
            index = null;
        } else if (!(index.?.ty.is(.int) or index.?.ty.is(.float))) {
            try self.report(init_tok, index.?.name, "Invalid type for loop index");
        }
        if (index) |idx| {
            idx.loop_index = true;
            try self.checkLoopCondition(idx, cond, cond_start);
            try self.checkLoopStep(idx, step, step_start);
        }
    }
    const body = try self.loopBody(if (self.version == 100) index else null);
    if (index) |idx| idx.loop_index = false;
    return try self.newNode(.{
        .op = .loop,
        .a = init_,
        .b = if (cond) |c| c.node else null,
        .c = if (step) |s| s.node else null,
        .d = body,
    });
}

fn checkLoopCondition(self: *Compiler, idx: *Var, cond: ?Expr, start: usize) Error!void {
    const c = cond orelse {
        try self.report(self.toks[@min(start, self.toks.len - 1)], idx.name, "Invalid condition");
        return;
    };
    _ = c;
    // The tokens: index relop constant-expression.
    const first = self.toks[start];
    if (first.kind != .ident or !std.mem.eql(u8, first.text, idx.name)) {
        try self.report(first, first.text, "Expected loop index");
        return;
    }
    const op = self.toks[start + 1];
    const rel = [_][]const u8{ "<", ">", "<=", ">=", "==", "!=" };
    if (op.kind != .punct or !inList(&rel, op.text)) {
        try self.report(op, op.text, "Invalid relational operator");
        return;
    }
    // Re-parse the right-hand side to see whether it's constant.
    const saved = self.pos;
    const saved_dead = self.dead;
    self.dead += 1;
    self.pos = start + 2;
    const rhs = self.shiftExpr() catch |e| {
        self.pos = saved;
        self.dead = saved_dead;
        return e;
    };
    self.pos = saved;
    self.dead = saved_dead;
    if (!rhs.constant) try self.report(first, idx.name, "Loop index cannot be compared with non-constant expression");
}

fn checkLoopStep(self: *Compiler, idx: *Var, step: ?Expr, start: usize) Error!void {
    if (step == null) {
        try self.report(self.toks[start], idx.name, "Missing expression");
        return;
    }
    const a = self.toks[start];
    const b = self.toks[start + 1];
    if (a.kind == .ident and std.mem.eql(u8, a.text, idx.name)) {
        if (b.is("++") or b.is("--")) return;
        if (b.is("+=") or b.is("-=")) {
            const saved = self.pos;
            const saved_dead = self.dead;
            self.dead += 1;
            self.pos = start + 2;
            const rhs = self.assignment() catch |e| {
                self.pos = saved;
                self.dead = saved_dead;
                return e;
            };
            self.pos = saved;
            self.dead = saved_dead;
            if (!rhs.constant) try self.report(b, b.text, "Loop index cannot be modified by non-constant expression");
            return;
        }
        try self.report(b, b.text, "Invalid operator");
        return;
    }
    if ((a.is("++") or a.is("--")) and b.kind == .ident and std.mem.eql(u8, b.text, idx.name)) return;
    try self.report(a, a.text, "Invalid expression");
}

noinline fn switchStatement(self: *Compiler) Error!?*Node {
    const kw = self.advance();
    _ = try self.expect("(");
    const sel = try self.expression();
    _ = try self.expect(")");
    if (!(sel.ty.is(.int) or sel.ty.is(.uint))) try self.report(kw, "switch", "init-expression in a switch statement must be a scalar integer");
    _ = try self.expect("{");
    try self.pushScope();
    defer self.popScope();
    self.switch_depth += 1;
    defer self.switch_depth -= 1;
    var stmts: std.ArrayList(*Node) = .empty;
    var labels: std.ArrayList(u32) = .empty;
    var default_index: u32 = std.math.maxInt(u32);
    var seen_label = false;
    while (!self.peek().is("}")) {
        const t = self.peek();
        if (t.kind == .eof) return self.syntax(t);
        if (t.is("case")) {
            self.pos += 1;
            const v = try self.expression();
            _ = try self.expect(":");
            if (!v.constant or !(v.ty.is(.int) or v.ty.is(.uint))) {
                try self.report(t, "case", "case label must be a constant integer expression");
                continue;
            }
            const val = self.constValue(v)[0];
            var k: usize = 0;
            while (k < labels.items.len) : (k += 2) {
                if (labels.items[k] == val) try self.report(t, "case", "duplicate case label");
            }
            try labels.append(self.arena, val);
            try labels.append(self.arena, @intCast(stmts.items.len));
            seen_label = true;
            continue;
        }
        if (t.is("default")) {
            self.pos += 1;
            _ = try self.expect(":");
            if (default_index != std.math.maxInt(u32)) try self.report(t, "default", "duplicate default label");
            default_index = @intCast(stmts.items.len);
            seen_label = true;
            continue;
        }
        if (!seen_label) try self.report(t, "switch", "statement before the first label");
        if (try self.statement()) |s| try stmts.append(self.arena, s);
    }
    self.pos += 1;
    return try self.newNode(.{ .op = .switch_stmt, .a = sel.node, .list = stmts.items, .data = labels.items, .imm = default_index });
}

noinline fn returnStatement(self: *Compiler) Error!?*Node {
    const kw = self.advance();
    const f = self.cur_fn.?;
    if (self.dead == 0) f.has_return = true else f.has_return = true;
    if (self.accept(";")) {
        if (!f.ret.isVoid()) try self.report(kw, "return", "non-void function must return a value");
        return try self.newNode(.{ .op = .ret });
    }
    const e = try self.expression();
    _ = try self.expect(";");
    if (f.ret.isVoid()) {
        try self.report(kw, "return", "void function cannot return a value");
        return try self.newNode(.{ .op = .ret });
    }
    if (!e.ty.eql(f.ret)) {
        try self.report(kw, "return", "function return is not matching type:");
        return try self.newNode(.{ .op = .ret });
    }
    return try self.newNode(.{ .op = .ret, .a = e.node, .off = f.code.ret_off, .len = f.code.ret_len });
}

// Expressions.

// The parser's recursive spine (expression down to primary) keeps its
// frames small: Debug builds don't share stack slots, and every level of
// parentheses goes through all of it.

/// Nesting the parser recurses through (parentheses, arguments, nested
/// statements). Past it a shader is too complex, which keeps hostile input
/// from exhausting the stack; Chrome rejects ASTs deeper than 256 too.
const max_nesting = 256;

fn enter(self: *Compiler) Error!void {
    self.nesting += 1;
    if (self.nesting > max_nesting) {
        try self.diag.bare("Expression too complex.");
        return error.Syntax;
    }
}

fn expression(self: *Compiler) Error!Expr {
    var e = try self.assignment();
    while (self.peek().is(",")) e = try self.commaRest(e);
    return e;
}

noinline fn commaRest(self: *Compiler, lhs: Expr) Error!Expr {
    self.pos += 1;
    const r = try self.assignment();
    return .{ .node = try self.newNode(.{ .op = .comma, .a = lhs.node, .b = r.node }), .ty = r.ty, .prec = r.prec };
}

const assign_ops = [_][]const u8{ "=", "+=", "-=", "*=", "/=", "%=", "<<=", ">>=", "&=", "^=", "|=" };

fn assignment(self: *Compiler) Error!Expr {
    try self.enter();
    defer self.nesting -= 1;
    const lhs = try self.conditional();
    const t = self.peek();
    if (t.kind != .punct or !inList(&assign_ops, t.text)) return lhs;
    return self.assignmentRest(lhs);
}

noinline fn assignmentRest(self: *Compiler, lhs: Expr) Error!Expr {
    const t = self.advance();
    const rhs = try self.assignment();
    return self.finishAssignment(t, lhs, rhs);
}

noinline fn finishAssignment(self: *Compiler, t: Token, lhs: Expr, rhs: Expr) Error!Expr {
    if (t.is("=")) return self.assign(t, lhs, rhs);
    // a op= b: a = a op b, with a's type.
    const op = t.text[0 .. t.text.len - 1];
    const value = try self.binary(t, op, lhs, rhs);
    if (!value.ty.eql(lhs.ty)) {
        try self.errFmt(t, t.text, "cannot convert from '{s}' to '{s}'", .{ try self.describeExpr(value), try self.describeExpr(lhs) });
        return self.errExpr();
    }
    return self.assignWith(t, t.text, lhs, value);
}

fn lvalueCheck(self: *Compiler, t: Token, token: []const u8, lhs: Expr) Error!bool {
    const why: ?[]const u8 = switch (lhs.q) {
        .const_, .param_const => "can't modify a const",
        .uniform, .builtin_uniform => "can't modify a uniform",
        .attribute => if (self.version == 100) "can't modify an attribute" else "can't modify an input",
        .varying_in => if (self.version == 100) "can't modify a varying" else "can't modify an input",
        .builtin_in => try std.fmt.allocPrint(self.arena, "can't modify {s}", .{if (lhs.lv) |v| v.name else "an input"}),
        else => null,
    };
    if (why) |w| {
        // ANGLE names the variable unless it was folded to a constant.
        if (lhs.lv != null and !lhs.constant) {
            try self.errFmt(t, token, "l-value required ({s} \"{s}\")", .{ w, lhs.lv.?.name });
        } else try self.errFmt(t, token, "l-value required ({s})", .{w});
        return false;
    }
    const v = lhs.lv orelse {
        // ANGLE words it differently for a binary operation (index and
        // field selection look through to their operand).
        var root = lhs.node;
        while (root.op == .index or root.op == .offset or root.op == .swizzle) root = root.a orelse break;
        try self.report(t, token, if (isBinaryOp(root.op)) " l-value required" else "l-value required");
        return false;
    };
    if (lhs.dup_swizzle) {
        try self.report(t, token, " l-value of swizzle cannot have duplicate components");
        return false;
    }
    if (self.version == 100 and v.loop_index) {
        for (self.loops.items) |l| {
            if (l.index == v) {
                try self.report(t, v.name, "Loop index cannot be statically assigned to within the body of the loop");
                return false;
            }
        }
    }
    return true;
}

noinline fn isBinaryOp(op: ir.Op) bool {
    return switch (op) {
        .add_f, .sub_f, .mul_f, .div_f, .add_i, .sub_i, .mul_i, .div_i, .mod_i, .div_u, .mod_u => true,
        .band, .bor, .bxor, .shl, .shr_i, .shr_u, .matmul => true,
        .lt_f, .le_f, .gt_f, .ge_f, .lt_i, .le_i, .gt_i, .ge_i, .lt_u, .le_u, .gt_u, .ge_u => true,
        .eq, .ne, .land, .lor, .lxor, .comma, .assign, .assign_swz => true,
        else => false,
    };
}

fn assign(self: *Compiler, t: Token, lhs: Expr, rhs: Expr) Error!Expr {
    return self.assignWith(t, "assign", lhs, rhs);
}

noinline fn assignWith(self: *Compiler, t: Token, token: []const u8, lhs: Expr, rhs: Expr) Error!Expr {
    const ok = try self.lvalueCheck(t, token, lhs);
    if (!rhs.ty.eql(lhs.ty)) {
        if (dimensionsDiffer(rhs.ty, lhs.ty)) try self.report(t, "=", "dimension mismatch");
        if (rhs.ty.isArray() != lhs.ty.isArray()) try self.report(t, "=", "array / non-array mismatch");
        try self.errFmt(t, token, "cannot convert from '{s}' to '{s}'", .{ try self.describeExpr(rhs), try self.describeExpr(lhs) });
        return lhs;
    }
    if (!ok) return lhs;
    self.side_effects = true;
    if (lhs.ty.hasSampler()) try self.report(t, token, "l-value required (can't modify a sampler)");
    const len = lhs.ty.words();
    const node = if (lhs.node.op == .swizzle)
        try self.computed(.{ .op = .assign_swz, .a = lhs.node.a, .b = rhs.node, .sw = lhs.node.sw, .len = len })
    else
        try self.newNode(.{ .op = .assign, .a = lhs.node, .b = rhs.node, .len = len });
    return .{ .node = node, .ty = lhs.ty, .prec = lhs.prec };
}

fn conditional(self: *Compiler) Error!Expr {
    const c = try self.binaryExpr(1);
    if (!self.peek().is("?")) return c;
    return self.ternary(c);
}

noinline fn ternary(self: *Compiler, c: Expr) Error!Expr {
    const q = self.advance();
    if (!c.ty.is(.bool)) try self.report(q, "", "boolean expression expected");
    const known: ?bool = if (c.constant and c.ty.is(.bool)) self.constValue(c)[0] != 0 else null;
    if (known != null and !known.?) self.dead += 1;
    const a = try self.expression();
    if (known != null and !known.?) self.dead -= 1;
    _ = try self.expect(":");
    if (known != null and known.?) self.dead += 1;
    const b = try self.assignment();
    if (known != null and known.?) self.dead -= 1;
    return self.finishTernary(q, c, a, b, known);
}

noinline fn finishTernary(self: *Compiler, q: Token, c: Expr, a: Expr, b: Expr, known: ?bool) Error!Expr {
    if (!a.ty.eql(b.ty)) {
        try self.errFmt(q, "?:", "mismatching ternary operator operand types '{s} and '{s}'", .{ try self.describeExpr(a), try self.describeExpr(b) });
        return b;
    }
    if (known) |k| return if (k) a else b;
    const node = try self.computed(.{ .op = .select, .a = c.node, .b = a.node, .c = b.node, .len = a.ty.words() });
    return .{ .node = node, .ty = a.ty, .prec = maxPrec(a.prec, b.prec) };
}

fn maxPrec(a: Precision, b: Precision) Precision {
    return if (@backingInt(a) > @backingInt(b)) a else b;
}

/// Binary operator precedence, loosest first; null: not one.
fn binaryPrec(t: Token) ?u8 {
    if (t.kind != .punct) return null;
    const table = [_]struct { []const u8, u8 }{
        .{ "||", 1 }, .{ "^^", 2 }, .{ "&&", 3 }, .{ "|", 4 },  .{ "^", 5 },  .{ "&", 6 },
        .{ "==", 7 }, .{ "!=", 7 }, .{ "<", 8 },  .{ ">", 8 },  .{ "<=", 8 }, .{ ">=", 8 },
        .{ "<<", 9 }, .{ ">>", 9 }, .{ "+", 10 }, .{ "-", 10 }, .{ "*", 11 }, .{ "/", 11 },
        .{ "%", 11 },
    };
    for (table) |e| {
        if (std.mem.eql(u8, e[0], t.text)) return e[1];
    }
    return null;
}

/// A shift expression (or tighter): the right side of a relation.
fn shiftExpr(self: *Compiler) Error!Expr {
    return self.binaryExpr(9);
}

/// Precedence climbing over operators binding at least as tight as `min`.
fn binaryExpr(self: *Compiler, min: u8) Error!Expr {
    var lhs = try self.unary();
    while (binaryPrec(self.peek())) |prec| {
        if (prec < min) break;
        lhs = try self.binaryRest(lhs, prec);
    }
    return lhs;
}

noinline fn binaryRest(self: *Compiler, lhs: Expr, prec: u8) Error!Expr {
    const t = self.advance();
    const rhs = try self.binaryExpr(prec + 1);
    return self.binary(t, t.text, lhs, rhs);
}

noinline fn wrongOperands(self: *Compiler, t: Token, op: []const u8, a: Expr, b: Expr) Error!Expr {
    try self.errFmt(t, op, "wrong operand types - no operation '{s}' exists that takes a left-hand operand of type '{s}' and a right operand of type '{s}' (or there is no acceptable conversion)", .{ op, try self.describeExpr(a), try self.describeExpr(b) });
    return self.opFailed(op, a);
}

/// What ANGLE continues with after a rejected binary operator: false for
/// the boolean ones, the left operand otherwise.
fn opFailed(self: *Compiler, op: []const u8, a: Expr) Error!Expr {
    const boolean = [_][]const u8{ "==", "!=", "<", ">", "<=", ">=", "&&", "||", "^^" };
    if (inList(&boolean, op)) {
        return self.constExpr(&.{0}, Ty.of(.bool));
    }
    return a;
}

fn result(self: *Compiler, node: *Node, ty: Ty, a: Expr, b: ?Expr) Error!Expr {
    const all_const = a.constant and (b == null or b.?.constant);
    const prec = maxPrec(a.prec, if (b) |x| x.prec else .none);
    if (all_const) return self.fold(node, ty, prec);
    return .{ .node = node, .ty = ty, .prec = prec };
}

noinline fn binary(self: *Compiler, t: Token, op: []const u8, a: Expr, b: Expr) Error!Expr {
    const eqs = std.mem.eql;
    if (eqs(u8, op, "&&") or eqs(u8, op, "||") or eqs(u8, op, "^^")) {
        if (!a.ty.is(.bool) or !b.ty.is(.bool)) return self.wrongOperands(t, op, a, b);
        const code: ir.Op = if (eqs(u8, op, "&&")) .land else if (eqs(u8, op, "||")) .lor else .lxor;
        return self.result(try self.computed(.{ .op = code, .a = a.node, .b = b.node, .len = 1 }), Ty.of(.bool), a, b);
    }
    if (eqs(u8, op, "==") or eqs(u8, op, "!=")) {
        if (!a.ty.eql(b.ty) or a.ty.isVoid() or a.ty.hasSampler() or (self.version == 100 and a.ty.hasArray())) return self.wrongOperands(t, op, a, b);
        const node = try self.computed(.{ .op = if (eqs(u8, op, "==")) .eq else .ne, .a = a.node, .b = b.node, .len = a.ty.words(), .mask8 = try a.ty.floatMask(self.arena) });
        // The temporary is the bool result; len is the compared words.
        return self.result(node, Ty.of(.bool), a, b);
    }
    if (!a.ty.isBasic() or !b.ty.isBasic() or a.ty.basic.isSampler() or b.ty.basic.isSampler()) return self.wrongOperands(t, op, a, b);
    const ta = a.ty.basic;
    const tb = b.ty.basic;
    const ba = ta.base();
    const bb = tb.base();

    if (op.len == 1 and (op[0] == '<' or op[0] == '>') or eqs(u8, op, "<=") or eqs(u8, op, ">=")) {
        if (ta != tb or !ta.isScalar() or ba == .bool) return self.wrongOperands(t, op, a, b);
        const code: ir.Op = switch (ba) {
            .float => if (eqs(u8, op, "<")) .lt_f else if (eqs(u8, op, "<=")) .le_f else if (eqs(u8, op, ">")) .gt_f else .ge_f,
            .int => if (eqs(u8, op, "<")) .lt_i else if (eqs(u8, op, "<=")) .le_i else if (eqs(u8, op, ">")) .gt_i else .ge_i,
            else => if (eqs(u8, op, "<")) .lt_u else if (eqs(u8, op, "<=")) .le_u else if (eqs(u8, op, ">")) .gt_u else .ge_u,
        };
        return self.result(try self.computed(.{ .op = code, .a = a.node, .b = b.node, .len = 1 }), Ty.of(.bool), a, b);
    }

    if (eqs(u8, op, "<<") or eqs(u8, op, ">>")) {
        if (self.version == 100) {
            try self.report(t, op, "bit-wise operator supported in GLSL ES 3.00 and above only");
            return a;
        }
        if ((ba != .int and ba != .uint) or (bb != .int and bb != .uint) or ta.isMatrix() or tb.isMatrix()) return self.wrongOperands(t, op, a, b);
        if (!tb.isScalar() and tb.rows() != ta.rows()) return self.wrongOperands(t, op, a, b);
        const code: ir.Op = if (eqs(u8, op, "<<")) .shl else if (ba == .int) .shr_i else .shr_u;
        const flags: u8 = if (tb.isScalar() and !ta.isScalar()) 2 else 0;
        return self.result(try self.computed(.{ .op = code, .a = a.node, .b = b.node, .len = ta.components(), .flags = flags }), a.ty, a, b);
    }

    if (ba != bb or ba == .bool) return self.wrongOperands(t, op, a, b);
    const is_bitwise = op.len == 1 and (op[0] == '&' or op[0] == '|' or op[0] == '^');
    if (is_bitwise or op[0] == '%') {
        if (self.version == 100) {
            if (op[0] == '%') {
                try self.report(t, op, "integer modulus operator supported in GLSL ES 3.00 and above only");
            } else try self.report(t, op, "bit-wise operator supported in GLSL ES 3.00 and above only");
            return a;
        }
        if (ba == .float or ta.isMatrix() or tb.isMatrix()) return self.wrongOperands(t, op, a, b);
    }

    // Matrix products.
    if (op[0] == '*' and (ta.isMatrix() or tb.isMatrix()) and !(ta.isScalar() or tb.isScalar())) {
        var r: u32 = undefined;
        var k: u32 = undefined;
        var c: u32 = undefined;
        var rt: Type = undefined;
        if (ta.isMatrix() and tb.isMatrix()) {
            if (ta.columns() != tb.rows()) return self.wrongOperands(t, op, a, b);
            r = ta.rows();
            k = ta.columns();
            c = tb.columns();
            rt = if (c == 1) Type.vec(.float, r) else Type.mat(c, r);
        } else if (ta.isMatrix()) {
            if (ta.columns() != tb.rows()) return self.wrongOperands(t, op, a, b);
            r = ta.rows();
            k = ta.columns();
            c = 1;
            rt = Type.vec(.float, r);
        } else {
            if (ta.rows() != tb.rows()) return self.wrongOperands(t, op, a, b);
            r = 1;
            k = tb.rows();
            c = tb.columns();
            rt = Type.vec(.float, c);
        }
        const node = try self.computed(.{ .op = .matmul, .a = a.node, .b = b.node, .len = rt.components(), .imm = r | (k << 8) | (c << 16) });
        return self.result(node, Ty.of(rt), a, b);
    }

    // Component-wise: same shape, or one scalar.
    var rt: Type = ta;
    var flags: u8 = 0;
    if (ta == tb) {} else if (ta.isScalar()) {
        rt = tb;
        flags = 1;
    } else if (tb.isScalar()) {
        flags = 2;
    } else return self.wrongOperands(t, op, a, b);
    const code: ir.Op = switch (op[0]) {
        '+' => if (ba == .float) .add_f else .add_i,
        '-' => if (ba == .float) .sub_f else .sub_i,
        '*' => if (ba == .float) .mul_f else .mul_i,
        '/' => if (ba == .float) .div_f else if (ba == .int) .div_i else .div_u,
        '%' => if (ba == .int) .mod_i else .mod_u,
        '&' => .band,
        '|' => .bor,
        '^' => .bxor,
        else => unreachable,
    };
    return self.result(try self.computed(.{ .op = code, .a = a.node, .b = b.node, .len = rt.components(), .flags = flags }), Ty.of(rt), a, b);
}

fn isPrefix(t: Token) bool {
    return t.kind == .punct and (t.is("+") or t.is("-") or t.is("!") or t.is("~") or t.is("++") or t.is("--"));
}

/// Prefix operators, innermost applied first; a loop rather than recursion,
/// so a long run of them can't exhaust the stack.
fn unary(self: *Compiler) Error!Expr {
    const first = self.pos;
    while (isPrefix(self.peek())) self.pos += 1;
    const ops = self.toks[first..self.pos];
    var e = try self.postfix();
    var k = ops.len;
    while (k > 0) {
        k -= 1;
        e = try self.prefix(ops[k], e);
    }
    return e;
}

noinline fn prefix(self: *Compiler, t: Token, e: Expr) Error!Expr {
    if (t.is("++") or t.is("--")) return self.incDec(t, e, false);
    if (t.is("+")) {
        if (!e.ty.isBasic() or e.ty.basic.base() == .bool or e.ty.basic.isSampler()) return self.wrongUnary(t, e);
        return e;
    }
    if (t.is("-")) {
        if (!e.ty.isBasic() or e.ty.basic.base() == .bool or e.ty.basic.isSampler()) return self.wrongUnary(t, e);
        const code: ir.Op = if (e.ty.basic.base() == .float) .neg_f else .neg_i;
        return self.result(try self.computed(.{ .op = code, .a = e.node, .len = e.ty.words() }), e.ty, e, null);
    }
    if (t.is("!")) {
        if (!e.ty.is(.bool)) return self.wrongUnary(t, e);
        return self.result(try self.computed(.{ .op = .lnot, .a = e.node, .len = 1 }), e.ty, e, null);
    }
    if (self.version == 100) {
        try self.report(t, "~", "bit-wise operator supported in GLSL ES 3.00 and above only");
        return e;
    }
    if (!e.ty.isBasic() or (e.ty.basic.base() != .int and e.ty.basic.base() != .uint) or e.ty.basic.isMatrix()) return self.wrongUnary(t, e);
    return self.result(try self.computed(.{ .op = .bnot, .a = e.node, .len = e.ty.words() }), e.ty, e, null);
}

noinline fn wrongUnary(self: *Compiler, t: Token, e: Expr) Error!Expr {
    try self.errFmt(t, t.text, "wrong operand type - no operation '{s}' exists that takes an operand of type {s} (or there is no acceptable conversion)", .{ t.text, try self.describeExpr(e) });
    return e;
}

noinline fn incDec(self: *Compiler, t: Token, e: Expr, post: bool) Error!Expr {
    if (!e.ty.isBasic() or e.ty.basic.base() == .bool or e.ty.basic.isSampler()) return self.wrongUnary(t, e);
    // ANGLE keeps the operation even when it can't apply: an enclosing ++
    // then sees a plain rvalue.
    const ok = try self.lvalueCheck(t, t.text, e);
    if (ok) self.side_effects = true;
    var flags: u16 = 0;
    if (post) flags |= ir.Inc.post;
    if (t.is("--")) flags |= ir.Inc.dec;
    if (e.ty.basic.base() != .float) flags |= ir.Inc.int;
    const node = try self.computed(.{ .op = .inc, .a = e.node, .aux = flags, .len = e.ty.words() });
    return .{ .node = node, .ty = e.ty, .prec = e.prec };
}

fn postfix(self: *Compiler) Error!Expr {
    var e = try self.primary();
    while (true) {
        const t = self.peek();
        if (t.is("[")) {
            e = try self.postfixIndex(e);
        } else if (t.is(".")) {
            e = try self.postfixField(e);
        } else if (t.is("++") or t.is("--")) {
            self.pos += 1;
            e = try self.incDec(t, e, true);
        } else break;
    }
    return e;
}

noinline fn postfixIndex(self: *Compiler, base: Expr) Error!Expr {
    const t = self.advance();
    const idx = try self.expression();
    _ = try self.expect("]");
    return self.indexExpr(t, base, idx);
}

noinline fn postfixField(self: *Compiler, base: Expr) Error!Expr {
    self.pos += 1;
    const field = self.advance();
    if (field.kind != .ident) return self.syntax(field);
    if (std.mem.eql(u8, field.text, "length") and self.peek().is("(") and base.ty.isArray()) {
        _ = try self.expect("(");
        _ = try self.expect(")");
        return self.constExpr(&.{base.ty.len}, Ty.of(.int));
    }
    return self.fieldAccess(field, base);
}

/// Offset `n` words into `base` (no copy).
fn offsetNode(self: *Compiler, base: *Node, n: u32) Allocator.Error!*Node {
    if (n == 0) return base;
    return switch (base.op) {
        .mem, .uni => self.newNode(.{ .op = base.op, .off = base.off + n }),
        .offset => self.newNode(.{ .op = .offset, .a = base.a, .off = base.off + n }),
        else => self.newNode(.{ .op = .offset, .a = base, .off = n }),
    };
}

noinline fn indexExpr(self: *Compiler, t: Token, base: Expr, idx: Expr) Error!Expr {
    if (!(idx.ty.is(.int) or idx.ty.is(.uint))) {
        try self.report(t, "[]", "integer expression required");
        return self.errExpr();
    }
    var elem: Ty = undefined;
    var count: u32 = undefined;
    var stride: u32 = undefined;
    var what: []const u8 = undefined;
    if (base.ty.isArray()) {
        elem = base.ty.elem();
        count = base.ty.len;
        stride = elem.words();
        what = "array index out of range";
    } else if (base.ty.isBasic() and base.ty.basic.isMatrix()) {
        elem = Ty.of(base.ty.basic.column());
        count = base.ty.basic.columns();
        stride = base.ty.basic.rows();
        what = "matrix field selection out of range";
    } else if (base.ty.isBasic() and base.ty.basic.isVector()) {
        elem = Ty.of(Type.vec(base.ty.basic.base(), 1));
        count = base.ty.basic.rows();
        stride = 1;
        what = "vector field selection out of range";
    } else {
        try self.report(t, "[", " left of '[' is not of type array, matrix, or vector  ");
        return self.errExpr();
    }
    var r: Expr = .{ .node = base.node, .ty = elem, .q = base.q, .prec = base.prec, .lv = base.lv, .dup_swizzle = base.dup_swizzle, .qname = base.qname };
    if (base.q != .const_ and base.q != .uniform and base.q != .attribute and base.q != .varying_in and base.q != .builtin_in and base.q != .builtin_uniform and base.q != .param_const) r.q = base.q;
    if (idx.constant) {
        var k: i32 = @bitCast(self.constValue(idx)[0]);
        if (k < 0 or k >= count) {
            // Reported, then clamped like ANGLE does.
            try self.report(t, "[]", what);
            k = std.math.clamp(k, 0, @as(i32, @intCast(count)) - 1);
        }
        if (base.node.op == .swizzle) {
            // One component of a swizzle.
            r.node = try self.newNode(.{ .op = .swizzle, .a = base.node.a, .sw = .{ base.node.sw[@intCast(k)], 0, 0, 0 }, .len = 1, .off = base.node.off + @as(u32, @intCast(k)) });
            if (base.constant) return self.fold(r.node, elem, base.prec);
            return r;
        }
        r.node = try self.offsetNode(base.node, @as(u32, @intCast(k)) * stride);
        r.constant = base.constant;
        return r;
    }
    var src = base.node;
    if (src.op == .swizzle) src = try self.computed(.{ .op = .copy, .a = src, .len = base.ty.words() });
    r.node = try self.newNode(.{ .op = .index, .a = src, .b = idx.node, .off = stride, .imm = count, .flags = if (idx.ty.is(.uint)) 1 else 0 });
    r.constant = false;
    if (base.constant and idx.constant) return self.fold(r.node, elem, base.prec);
    return r;
}

noinline fn fieldAccess(self: *Compiler, field: Token, base: Expr) Error!Expr {
    if (base.ty.isStruct()) {
        const f = base.ty.st.?.field(field.text) orelse {
            try self.report(field, field.text, " no such field in structure");
            return base;
        };
        var r = base;
        r.sym = null;
        r.ty = f.ty;
        r.node = try self.offsetNode(base.node, f.offset);
        if (f.prec != .none) r.prec = f.prec;
        if (base.node.op == .swizzle) unreachable;
        return r;
    }
    if (!base.ty.isBasic() or !base.ty.basic.isVector()) {
        if (base.ty.isBasic() and base.ty.basic.isScalar()) {
            try self.report(field, field.text, "field selection requires structure or vector on left hand side");
        } else {
            try self.report(field, field.text, "field selection requires structure or vector on left hand side");
        }
        return self.errExpr();
    }
    const n = base.ty.basic.rows();
    const s = field.text;
    if (s.len > 4) {
        try self.report(field, s, "illegal vector field selection");
        return self.badSwizzle(base);
    }
    const sets = [_][]const u8{ "xyzw", "rgba", "stpq" };
    var set: ?usize = null;
    var comps: [4]u8 = .{ 0, 0, 0, 0 };
    for (s, 0..) |c, k| {
        var found: ?usize = null;
        var pos: usize = 0;
        for (sets, 0..) |st, si| {
            if (std.mem.indexOfScalar(u8, st, c)) |p| {
                found = si;
                pos = p;
                break;
            }
        }
        const fs = found orelse {
            try self.report(field, s, "illegal vector field selection");
            return self.badSwizzle(base);
        };
        if (set) |prev| {
            if (prev != fs) {
                try self.report(field, s, "illegal - vector component fields not from the same set");
                return self.badSwizzle(base);
            }
        }
        set = fs;
        if (pos >= n) {
            try self.report(field, s, "vector field selection out of range");
            return self.badSwizzle(base);
        }
        comps[k] = @intCast(pos);
    }
    const len: u32 = @intCast(s.len);
    var dup = base.dup_swizzle;
    for (0..len) |x| {
        for (x + 1..len) |y| {
            if (comps[x] == comps[y]) dup = true;
        }
    }
    const ty = Ty.of(Type.vec(base.ty.basic.base(), len));
    var r: Expr = .{ .node = undefined, .ty = ty, .q = base.q, .prec = base.prec, .lv = base.lv, .dup_swizzle = dup, .constant = base.constant, .qname = base.qname };
    r.node = try self.swizzleNode(base.node, comps[0..len]);
    if (base.constant and r.node.op == .swizzle) {
        const folded = try self.fold(r.node, ty, base.prec);
        r.node = folded.node;
    }
    return r;
}

/// ANGLE goes on with the first component after a bad swizzle.
fn badSwizzle(self: *Compiler, base: Expr) Error!Expr {
    var r = base;
    r.sym = null;
    r.ty = Ty.of(Type.vec(base.ty.basic.base(), 1));
    r.node = try self.swizzleNode(base.node, &.{0});
    if (base.constant) {
        const folded = try self.fold(r.node, r.ty, base.prec);
        r.node = folded.node;
    }
    return r;
}

fn swizzleNode(self: *Compiler, base: *Node, comps: []const u8) Allocator.Error!*Node {
    // A swizzle of a swizzle composes.
    var src = base;
    var map: [4]u8 = .{ 0, 0, 0, 0 };
    for (comps, 0..) |c, k| map[k] = c;
    if (src.op == .swizzle) {
        for (comps, 0..) |c, k| map[k] = src.sw[c];
        src = src.a.?;
    }
    var contiguous = true;
    for (1..comps.len) |k| {
        if (map[k] != map[k - 1] + 1) contiguous = false;
    }
    if (contiguous) return self.offsetNode(src, map[0]);
    return self.computed(.{ .op = .swizzle, .a = src, .sw = map, .len = @intCast(comps.len) });
}

fn primary(self: *Compiler) Error!Expr {
    if (self.peek().is("(")) {
        self.pos += 1;
        const e = try self.expression();
        _ = try self.expect(")");
        return e;
    }
    return self.primaryOther();
}

noinline fn primaryOther(self: *Compiler) Error!Expr {
    const t = self.peek();
    switch (t.kind) {
        .int_lit => {
            self.pos += 1;
            return self.intLiteral(t);
        },
        .float_lit => {
            self.pos += 1;
            return self.floatLiteral(t);
        },
        .punct => {
            if (t.is("(")) {
                self.pos += 1;
                const e = try self.expression();
                _ = try self.expect(")");
                return e;
            }
            return self.syntax(t);
        },
        .ident => {},
        else => return self.syntax(t),
    }
    if (t.is("true") or t.is("false")) {
        self.pos += 1;
        return self.constExpr(&.{@intFromBool(t.is("true"))}, Ty.of(.bool));
    }
    // Constructors: basic types and struct names, optionally with [N].
    if (self.basicType(t.text) != null or self.lookupStruct(t.text) != null) return self.constructorExpr();
    if (self.isReserved(t.text)) {
        try self.report(t, t.text, "Illegal use of reserved word");
        return self.syntax(t);
    }
    if (self.isKeyword(t.text)) return self.syntax(t);
    self.pos += 1;
    if (self.peek().is("(")) return self.callExpr(t);
    const sym = self.lookup(t.text) orelse {
        try self.report(t, t.text, "undeclared identifier");
        return self.errExpr();
    };
    switch (sym.v) {
        .variable => |v| return self.varRef(t, v),
        else => {
            try self.report(t, t.text, "variable expected");
            return self.errExpr();
        },
    }
}

noinline fn callExpr(self: *Compiler, t: Token) Error!Expr {
    const args = try self.callArgs();
    return self.call(t, args);
}

noinline fn constructorExpr(self: *Compiler) Error!Expr {
    const t = self.peek();
    {
        const ty_tok = self.advance();
        var ty: Ty = if (self.basicType(t.text)) |bt| Ty.of(bt) else .{ .kind = .structure, .st = self.lookupStruct(t.text).? };
        var array = false;
        if (self.peek().is("[")) {
            if (self.version == 100) return self.syntax(self.peek());
            ty.len = try self.arraySize();
            array = true;
        }
        if (!self.peek().is("(")) return self.syntax(self.peek());
        const args = try self.callArgs();
        return self.construct(ty_tok, ty, array, args);
    }
}

noinline fn varRef(self: *Compiler, t: Token, v: *Var) Error!Expr {
    try self.noteRef(v);
    const b = &self.builtin_vars;
    if (b.frag_color == v and self.used_frag_color == null) self.used_frag_color = t;
    if (b.frag_data == v and self.used_frag_data == null) self.used_frag_data = t;
    const lv: ?*Var = switch (v.q) {
        .const_, .param_const => v,
        else => v,
    };
    return .{
        .node = try self.leaf(v.off, v.uni),
        .ty = v.ty,
        .q = v.q,
        .prec = v.prec,
        .constant = v.constant,
        .lv = lv,
        .sym = if (v.constant) null else v.name,
        .qname = v.qname,
    };
}

noinline fn intLiteral(self: *Compiler, t: Token) Error!Expr {
    var text = t.text;
    var unsigned = false;
    if (text.len > 0 and (text[text.len - 1] == 'u' or text[text.len - 1] == 'U')) {
        if (self.version == 100) {
            try self.report(t, text, "Unsigned integers are unsupported prior to GLSL ES 3.00");
            return self.syntax(t);
        }
        unsigned = true;
        text = text[0 .. text.len - 1];
    }
    const v: u64 = blk: {
        if (text.len > 2 and text[0] == '0' and (text[1] == 'x' or text[1] == 'X')) break :blk std.fmt.parseInt(u64, text[2..], 16) catch null;
        if (text.len > 1 and text[0] == '0') break :blk std.fmt.parseInt(u64, text[1..], 8) catch null;
        break :blk std.fmt.parseInt(u64, text, 10) catch null;
    } orelse {
        try self.report(t, t.text, "invalid integer literal");
        return self.errExpr();
    };
    if (v > 0xFFFFFFFF) {
        try self.report(t, t.text, "Integer overflow");
        return self.errExpr();
    }
    return self.constExpr(&.{@truncate(v)}, Ty.of(if (unsigned) .uint else .int));
}

noinline fn floatLiteral(self: *Compiler, t: Token) Error!Expr {
    var text = t.text;
    if (text.len > 0 and (text[text.len - 1] == 'f' or text[text.len - 1] == 'F')) {
        if (self.version == 100) {
            try self.report(t, text, "Floating-point suffix unsupported prior to GLSL ES 3.00");
            return self.syntax(t);
        }
        text = text[0 .. text.len - 1];
    }
    const v = std.fmt.parseFloat(f32, text) catch {
        try self.report(t, t.text, "invalid float literal");
        return self.errExpr();
    };
    return self.constExpr(&.{@bitCast(v)}, Ty.of(.float));
}

noinline fn callArgs(self: *Compiler) Error![]Expr {
    _ = try self.expect("(");
    var args: std.ArrayList(Expr) = .empty;
    if (self.peek().is("void") and self.peekAt(1).is(")")) self.pos += 1;
    if (!self.peek().is(")")) {
        while (true) {
            try args.append(self.arena, try self.assignment());
            if (!self.accept(",")) break;
        }
    }
    _ = try self.expect(")");
    return args.items;
}

fn convOf(from: Base, to: Base) ir.Conv {
    if (from == to) return .none;
    return switch (to) {
        .float => switch (from) {
            .int => .i2f,
            .uint => .u2f,
            .bool => .b2f,
            else => .none,
        },
        .int => switch (from) {
            .float => .f2i,
            .bool => .b2i,
            else => .none, // uint -> int keeps the bits
        },
        .uint => switch (from) {
            .float => .f2u,
            .bool => .b2u,
            else => .none,
        },
        .bool => switch (from) {
            .float => .f2b,
            .int => .i2b,
            .uint => .u2b,
            else => .none,
        },
        .sampler => .none,
    };
}

noinline fn construct(self: *Compiler, t: Token, ty: Ty, array: bool, args: []Expr) Error!Expr {
    var all_const = true;
    var prec: Precision = .none;
    for (args) |a| {
        all_const = all_const and a.constant;
        prec = maxPrec(prec, a.prec);
    }
    if (args.len == 0) {
        try self.report(t, "constructor", "constructor does not have any arguments");
        return self.zeroOf(ty);
    }
    const finish = struct {
        fn f(c: *Compiler, node: *Node, rty: Ty, cst: bool, p: Precision) Error!Expr {
            if (cst) return c.fold(node, rty, p);
            return .{ .node = node, .ty = rty, .prec = p };
        }
    }.f;

    if (array) {
        var aty = ty;
        if (aty.len == 0) aty.len = @intCast(args.len);
        if (args.len != aty.len) {
            try self.report(t, "constructor", "array constructor needs one argument per array element");
            return self.zeroOf(ty);
        }
        const data = try self.arena.alloc(u32, args.len * 2);
        const nodes = try self.arena.alloc(*Node, args.len);
        for (args, 0..) |a, k| {
            if (!a.ty.eql(aty.elem())) {
                try self.report(t, "constructor", "Array constructor argument has an incorrect type");
                return self.zeroOf(ty);
            }
            nodes[k] = a.node;
            data[k * 2] = @backingInt(ir.Conv.none);
            data[k * 2 + 1] = a.ty.words();
        }
        return finish(self, try self.computed(.{ .op = .ctor, .list = nodes, .data = data, .len = aty.words() }), aty, all_const, prec);
    }

    if (ty.kind == .structure) {
        const st = ty.st.?;
        if (args.len != st.fields.len) {
            try self.report(t, "constructor", "Number of constructor parameters does not match the number of structure fields");
            return self.zeroOf(ty);
        }
        const data = try self.arena.alloc(u32, args.len * 2);
        const nodes = try self.arena.alloc(*Node, args.len);
        for (args, st.fields, 0..) |a, fld, k| {
            if (!a.ty.eql(fld.ty)) {
                try self.report(t, "constructor", "Structure constructor arguments do not match structure fields");
                return self.zeroOf(ty);
            }
            nodes[k] = a.node;
            data[k * 2] = @backingInt(ir.Conv.none);
            data[k * 2 + 1] = a.ty.words();
        }
        return finish(self, try self.computed(.{ .op = .ctor, .list = nodes, .data = data, .len = st.words }), ty, all_const, prec);
    }

    const tt = ty.basic;
    if (tt.isSampler()) {
        try self.report(t, "constructor", "cannot construct opaque type");
        return self.zeroOf(ty);
    }
    for (args) |a| {
        const why: ?[]const u8 = if (a.ty.isVoid())
            "cannot convert a void"
        else if (a.ty.kind == .basic and a.ty.basic.isSampler())
            "cannot convert a sampler"
        else if (a.ty.kind == .structure)
            "a struct cannot be used as a constructor argument for this type"
        else if (a.ty.isArray())
            "constructing from a non-dereferenced array"
        else
            null;
        if (why) |w| {
            try self.report(t, "constructor", w);
            return self.zeroOf(ty);
        }
    }
    const want = tt.components();
    const to = tt.base();
    if (args.len == 1) {
        const a = args[0];
        const at = a.ty.basic;
        const c = convOf(at.base(), to);
        if (at.isScalar() and want > 1) {
            if (tt.isMatrix()) {
                return finish(self, try self.computed(.{ .op = .mat_diag, .a = a.node, .aux = @backingInt(c), .len = want, .imm = tt.rows() }), ty, all_const, prec);
            }
            return finish(self, try self.computed(.{ .op = .splat, .a = a.node, .aux = @backingInt(c), .len = want }), ty, all_const, prec);
        }
        if (tt.isMatrix() and at.isMatrix()) {
            const data = try self.arena.dupe(u32, &.{ at.columns(), at.rows() });
            return finish(self, try self.computed(.{ .op = .mat_resize, .a = a.node, .data = data, .len = want, .imm = tt.rows() }), ty, all_const, prec);
        }
        if (at.components() < want) {
            try self.report(t, "constructor", "not enough data provided for construction");
            return self.zeroOf(ty);
        }
        return finish(self, try self.computed(.{ .op = .convert, .a = a.node, .aux = @backingInt(c), .len = want }), ty, all_const, prec);
    }
    var total: u32 = 0;
    const data = try self.arena.alloc(u32, args.len * 2);
    const nodes = try self.arena.alloc(*Node, args.len);
    for (args, 0..) |a, k| {
        const at = a.ty.basic;
        if (total >= want) {
            try self.report(t, "constructor", "too many arguments");
            return self.zeroOf(ty);
        }
        if (tt.isMatrix() and at.isMatrix()) {
            try self.report(t, "constructor", "constructing matrix from matrix can only take one argument");
            return self.zeroOf(ty);
        }
        total += at.components();
        nodes[k] = a.node;
        data[k * 2] = @backingInt(convOf(at.base(), to));
        data[k * 2 + 1] = at.components();
    }
    if (total < want and total != 1) {
        try self.report(t, "constructor", "not enough data provided for construction");
        return self.zeroOf(ty);
    }
    return finish(self, try self.computed(.{ .op = .ctor, .list = nodes, .data = data, .len = want }), ty, all_const, prec);
}

noinline fn call(self: *Compiler, t: Token, args: []Expr) Error!Expr {
    // User functions first: they can't share a name with a built-in.
    if (self.lookup(t.text)) |sym| {
        switch (sym.v) {
            .funcs => |set| return self.userCall(t, set, args),
            .variable => {
                try self.report(t, t.text, "function name expected");
                return self.noMatch();
            },
            .structure => unreachable,
        }
    }
    const tys = try self.arena.alloc(Ty, args.len);
    for (args, tys) |a, *x| x.* = a.ty;
    const r = builtins.resolve(t.text, tys, .{
        .version = self.version,
        .stage = self.opts.stage,
        .derivatives_supported = self.opts.supported.contains(.derivatives) and !self.opts.webgl2,
        .derivatives_enabled = self.enabled.contains(.derivatives),
        .lod_supported = self.opts.supported.contains(.shader_texture_lod) and !self.opts.webgl2,
        .lod_enabled = self.enabled.contains(.shader_texture_lod),
    });
    var prec: Precision = .none;
    var all_const = true;
    for (args) |a| {
        prec = maxPrec(prec, a.prec);
        all_const = all_const and a.constant;
    }
    switch (r) {
        .none, .no_match => {
            try self.report(t, t.text, "no matching overloaded function found");
            return self.noMatch();
        },
        .disabled => |ext| {
            try self.report(t, ext, "extension is disabled");
            return self.noMatch();
        },
        .func => |f| {
            const nodes = try self.arena.alloc(*Node, args.len);
            for (args, nodes) |a, *n| n.* = a.node;
            if (f.id == .modf) {
                if (!try self.lvalueCheck(t, "modf", args[1])) return self.noMatch();
                self.side_effects = true;
                all_const = false;
            }
            const imm: u32 = switch (f.id) {
                .length, .distance, .dot, .any, .all => f.n,
                else => f.imm,
            };
            const node = try self.computed(.{ .op = .builtin, .aux = @backingInt(f.id), .list = nodes, .len = f.ret.words(), .flags = f.flags, .imm = imm });
            const derivative = f.id == .dfdx or f.id == .dfdy or f.id == .fwidth;
            if (all_const and !derivative and args.len > 0) return self.fold(node, f.ret, prec);
            return .{ .node = node, .ty = f.ret, .prec = if (f.ret.isBase(.bool)) .none else prec };
        },
        .tex => |x| {
            const nodes = try self.arena.alloc(*Node, args.len);
            for (args, nodes) |a, *n| n.* = a.node;
            const node = try self.computed(.{ .op = .texture, .aux = @backingInt(x.op), .list = nodes, .len = x.ret.words(), .flags = x.flags, .imm = x.coord_n, .dim = x.dim });
            const sp = args[0].prec;
            return .{ .node = node, .ty = x.ret, .prec = if (x.op == .sample) (if (sp != .none) sp else .low) else .high };
        },
    }
}

noinline fn userCall(self: *Compiler, t: Token, set: *std.ArrayList(*Func), args: []Expr) Error!Expr {
    var func: ?*Func = null;
    outer: for (set.items) |f| {
        if (f.params.len != args.len) continue;
        for (f.params, args) |p, a| {
            if (!p.ty.eql(a.ty)) continue :outer;
        }
        func = f;
        break;
    }
    const f = func orelse {
        try self.report(t, t.text, "no matching overloaded function found");
        return self.noMatch();
    };
    for (f.params, args) |p, a| {
        if (p.dir == .in) continue;
        if (!try self.lvalueCheck(t, t.text, a)) return self.errExpr();
        if (self.version == 100) {
            if (a.lv) |v| {
                for (self.loops.items) |l| {
                    if (l.index == v) try self.report(t, v.name, "Loop index cannot be used as argument to a function out or inout parameter");
                }
            }
        }
    }
    if (self.dead == 0) {
        if (self.cur_fn) |cf| {
            try cf.calls.append(self.arena, f.id);
        } else try self.global_calls.append(self.arena, f.id);
    }
    self.side_effects = true;
    const nodes = try self.arena.alloc(*Node, args.len);
    for (args, nodes) |a, *n| n.* = a.node;
    const node = try self.computed(.{ .op = .call, .list = nodes, .func = &f.code, .len = f.ret.words() });
    self.arg_slots += 2 * @as(u32, @intCast(nodes.len));
    return .{ .node = node, .ty = f.ret, .prec = f.ret_prec };
}

// After the parse.

fn analyze(self: *Compiler) Error!void {
    // main.
    var main: ?*Func = null;
    for (self.funcs.items) |f| {
        if (std.mem.eql(u8, f.name, "main") and f.defined) main = f;
    }
    if (main == null) {
        try self.diag.add(.err, .{ .file = -1, .line = -1 }, "", "Missing main()");
        return;
    }
    if (self.used_frag_color != null and self.used_frag_data != null) {
        const t = self.used_frag_data.?;
        _ = t;
        try self.diag.bare("cannot use both gl_FragData and gl_FragColor");
    }
    if (self.version == 300 and self.opts.stage == .fragment and self.user_outputs > 1) {
        for (self.iface.items) |iv| {
            if (iv.kind == .frag_out and iv.location < 0) {
                try self.diag.err(iv.line, iv.file, iv.name, "when EXT_blend_func_extended extension is not enabled, must explicitly specify all locations when using multiple fragment outputs");
            }
        }
    }
    try main.?.calls.appendSlice(self.arena, self.global_calls.items);
    // Recursion, in definition order like ANGLE.
    const n = self.funcs.items.len;
    const post = try self.callOrder() orelse return;
    // Reachable functions; undefined ones.
    const reach = try self.arena.alloc(bool, n);
    @memset(reach, false);
    var work: std.ArrayList(u32) = .empty;
    reach[main.?.id] = true;
    try work.append(self.arena, main.?.id);
    while (work.pop()) |id| {
        const f = self.funcs.items[id];
        for (f.calls.items) |c| {
            const callee = self.funcs.items[c];
            if (!callee.defined) {
                try self.diag.bare(try std.fmt.allocPrint(self.arena, "Function {s}() called by {s}() is undefined", .{ callee.name, f.name }));
                continue;
            }
            if (!reach[c]) {
                reach[c] = true;
                try work.append(self.arena, c);
            }
        }
    }
    if (self.diag.hasErrors()) return;
    if (!try self.checkComplexity(post, main.?)) return;
    try self.analyzeActive(reach);
}

const max_call_depth = 256;
const max_complexity = 256;
// The deepest the interpreter may nest expressions, summed down the call
// chain. Chrome has no such limit; it keeps the native stack bounded.
const max_eval_depth = 4096;

/// The functions in callee-first order (ANGLE's call DAG), or null after
/// reporting recursion. Iterative: a shader may chain thousands of calls.
fn callOrder(self: *Compiler) Error!?[]const u32 {
    const n = self.funcs.items.len;
    const state = try self.arena.alloc(u8, n); // 0 new, 1 on stack, 2 done
    @memset(state, 0);
    const Frame = struct { id: u32, next: u32 };
    var stack: std.ArrayList(Frame) = .empty;
    var post: std.ArrayList(u32) = .empty;
    for (self.def_order.items) |root| {
        if (state[root] != 0) continue;
        state[root] = 1;
        try stack.append(self.arena, .{ .id = root, .next = 0 });
        while (stack.items.len > 0) {
            const top = &stack.items[stack.items.len - 1];
            const calls = self.funcs.items[top.id].calls.items;
            if (top.next == calls.len) {
                state[top.id] = 2;
                try post.append(self.arena, top.id);
                _ = stack.pop();
                continue;
            }
            const c = calls[top.next];
            top.next += 1;
            if (state[c] == 1) {
                try self.reportRecursion(c, stack.items);
                return null;
            }
            if (state[c] == 0) {
                state[c] = 1;
                try stack.append(self.arena, .{ .id = c, .next = 0 });
            }
        }
    }
    return post.items;
}

fn reportRecursion(self: *Compiler, c: u32, stack: anytype) Error!void {
    var msg: std.ArrayList(u8) = .empty;
    try msg.appendSlice(self.arena, "Recursive function call in the following call chain: ");
    try msg.appendSlice(self.arena, self.funcs.items[c].name);
    if (c != stack[stack.len - 1].id) {
        var k = stack.len;
        while (k > 0) {
            k -= 1;
            try msg.appendSlice(self.arena, " <- ");
            try msg.appendSlice(self.arena, self.funcs.items[stack[k].id].name);
            if (stack[k].id == c) break;
        }
    }
    try self.diag.bare(msg.items);
}

/// ANGLE's call stack and expression complexity limits, then the
/// interpreter's own nesting bound. False after reporting.
fn checkComplexity(self: *Compiler, post: []const u32, main: *Func) Error!bool {
    const n = self.funcs.items.len;
    const call_depth = try self.arena.alloc(u32, n);
    const eval_depth = try self.arena.alloc(u32, n);
    @memset(call_depth, 0);
    @memset(eval_depth, 0);
    for (post) |id| {
        const f = self.funcs.items[id];
        var cd: u32 = 0;
        var ed: u32 = 0;
        for (f.calls.items) |c| {
            cd = @max(cd, call_depth[c] + 1);
            ed = @max(ed, eval_depth[c]);
        }
        call_depth[id] = cd;
        if (cd >= max_call_depth) {
            try self.diag.bare(try std.fmt.allocPrint(self.arena, "Call stack too deep (larger than {d}) in function: {s}", .{ max_call_depth, f.name }));
            return false;
        }
        // A call costs the interpreter a few expression levels of stack.
        const body: u32 = if (f.code.body) |b| b.depth else 0;
        eval_depth[id] = body + if (f.calls.items.len > 0) ed + 8 else 0;
    }
    // The root block and the function definition (or declaration) sit above
    // every body (or global initializer).
    var deepest: u32 = 0;
    for (self.funcs.items) |f| {
        if (f.code.body) |b| deepest = @max(deepest, b.depth);
    }
    var prologue_depth: u32 = 0;
    for (self.prologue.items) |p| prologue_depth = @max(prologue_depth, p.depth);
    if (2 + @max(deepest, prologue_depth) > max_complexity or eval_depth[main.id] + prologue_depth > max_eval_depth) {
        try self.diag.bare("Expression too complex.");
        return false;
    }
    return true;
}

/// ANGLE's notion of active: referenced in a function reachable from main,
/// once declarations of variables nothing reads are dropped (repeatedly).
fn analyzeActive(self: *Compiler, reach: []const bool) Error!void {
    const counts = try self.arena.alloc(u32, self.vars.items.len);
    @memset(counts, 0);
    var live_decls: std.ArrayList(u32) = .empty;
    for (self.global_refs.items) |r| counts[r] += 1;
    try live_decls.appendSlice(self.arena, self.global_decls.items);
    for (self.funcs.items) |f| {
        if (!reach[f.id]) continue;
        for (f.refs.items) |r| counts[r] += 1;
        try live_decls.appendSlice(self.arena, f.decls.items);
    }
    for (live_decls.items) |d| {
        for (self.decls.items[d].refs) |r| counts[r] += 1;
    }
    const removed = try self.arena.alloc(bool, self.decls.items.len);
    @memset(removed, false);
    var changed = true;
    while (changed) {
        changed = false;
        for (live_decls.items) |d| {
            if (removed[d]) continue;
            const decl = self.decls.items[d];
            const v = self.vars.items[decl.var_id];
            if (!v.removable or counts[v.id] > 0 or decl.side_effects) continue;
            removed[d] = true;
            changed = true;
            for (decl.refs) |r| counts[r] -= 1;
        }
    }
    // A std140 block is active used or not.
    for (self.iface.items) |*iv| iv.active = iv.kind == .block or counts[iv.var_id] > 0;
    self.active_counts = counts;
}

fn isActive(self: *const Compiler, v: *Var) bool {
    if (self.active_counts.len == 0) return false;
    return self.active_counts[v.id] > 0;
}

fn buildCode(self: *Compiler) Error!Code {
    var main: *Func = undefined;
    for (self.funcs.items) |f| {
        if (std.mem.eql(u8, f.name, "main") and f.defined) main = f;
    }
    var list: std.ArrayList(*Node) = .empty;
    try list.appendSlice(self.arena, self.prologue.items);
    try list.append(self.arena, main.code.body.?);
    const body = try self.newNode(.{ .op = .block, .list = list.items });
    const b = &self.builtin_vars;
    var outs = self.out_copies;
    if (b.frag_color) |v| {
        const n: u32 = if (self.enabled.contains(.draw_buffers)) self.opts.max_draw_buffers else 1;
        if (self.used_frag_color != null) try outs.append(self.arena, .{ .off = v.off, .location = 0, .comps = 4, .count = n, .stride = 0 });
    }
    if (b.frag_data) |v| {
        if (self.used_frag_data != null) try outs.append(self.arena, .{ .off = v.off, .location = 0, .comps = 4, .count = v.ty.len, .stride = 4 });
    }
    return .{
        .image = self.image.items,
        .main = body,
        .attribs = self.attrib_copies.items,
        .varyings = self.varying_copies.items,
        .outputs = outs.items,
        .resets = self.resets.items,
        .position = if (b.position) |v| v.off else null,
        .point_size = if (b.point_size) |v| v.off else null,
        .vertex_id = if (b.vertex_id) |v| v.off else null,
        .instance_id = if (b.instance_id) |v| v.off else null,
        .frag_coord = if (b.frag_coord) |v| v.off else null,
        .front_facing = if (b.front_facing) |v| v.off else null,
        .point_coord = if (b.point_coord) |v| v.off else null,
        .frag_depth = if (b.frag_depth) |v| v.off else null,
        .depth_range = if (b.depth_range) |v| v.off else null,
        .arg_slots = self.arg_slots,
    };
}
