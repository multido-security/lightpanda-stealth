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

//! Runs ir.Node trees (see ir.zig for the memory model). All float math is
//! f32, integer math wraps.

const std = @import("std");

const ir = @import("ir.zig");
const types = @import("types.zig");
const fmath = @import("fmath.zig");
const builtins = @import("builtins.zig");

const Node = ir.Node;

pub const Sampler = struct {
    ctx: *anyopaque,
    // `ref`: a shadow lookup's, compared to each texel; the result is x.
    sample: *const fn (ctx: *anyopaque, unit: u32, dim: types.SamplerDim, coord: [3]f32, lod: ?f32, bias: f32, ref: ?f32) [4]u32,
    fetch: *const fn (ctx: *anyopaque, unit: u32, dim: types.SamplerDim, coord: [3]i32, lod: i32) [4]u32,
    size: *const fn (ctx: *anyopaque, unit: u32, dim: types.SamplerDim, lod: i32) [3]i32,
};

/// Screen-space derivatives, from whoever runs the fragment's 2x2 quad:
/// called once per component of each dFdx/dFdy/fwidth operand, in execution
/// order, with `site` counting those calls within the invocation. Returns
/// {d/dx, d/dy} of `value`.
pub const Deriv = struct {
    ctx: *anyopaque,
    op: *const fn (ctx: *anyopaque, site: u32, value: f32) [2]f32,
};

pub const Flow = enum { normal, brk, cont, ret, discard, abort };

// Loop iterations one invocation may run before it's abandoned.
pub const invocation_budget: u32 = 1 << 18;

pub const Machine = struct {
    mem: [*]u32,
    uni: [*]const u32,
    // null while the compiler folds constants (no texture is reachable then).
    sampler: ?Sampler = null,
    // null: derivatives are 0.
    deriv: ?Deriv = null,
    deriv_site: u32 = 0,
    // Argument pointers of the calls in progress (Code.arg_slots of them).
    args: [][*]u32 = &.{},
    args_top: u32 = 0,
    budget: u32 = invocation_budget,
    // Set when a function called from an expression discards or runs out of
    // budget: the statement around it stops the shader.
    halt: Flow = .normal,
};

pub inline fn f(x: u32) f32 {
    return @bitCast(x);
}

pub inline fn w(x: f32) u32 {
    return @bitCast(x);
}

pub inline fn i(x: u32) i32 {
    return @bitCast(x);
}

pub inline fn wi(x: i32) u32 {
    return @bitCast(x);
}

pub fn conv(c: ir.Conv, x: u32) u32 {
    return switch (c) {
        .none => x,
        .f2i => wi(fmath.toI32(f(x))),
        .f2u => fmath.toU32(f(x)),
        .i2f => w(@floatFromInt(i(x))),
        .u2f => w(@floatFromInt(x)),
        .b2f => w(if (x != 0) 1.0 else 0.0),
        .f2b => @intFromBool(f(x) != 0),
        .i2b, .u2b => @intFromBool(x != 0),
        .b2i, .b2u => @intFromBool(x != 0),
    };
}

fn move(dst: [*]u32, src: [*]const u32, len: u32) void {
    if (dst == src or len == 0) return;
    if (@intFromPtr(dst) < @intFromPtr(src)) {
        std.mem.copyForwards(u32, dst[0..len], src[0..len]);
    } else {
        std.mem.copyBackwards(u32, dst[0..len], src[0..len]);
    }
}

fn binary(m: *Machine, n: *const Node, comptime op: fn (u32, u32) u32) [*]u32 {
    const a = eval(m, n.a.?);
    const b = eval(m, n.b.?);
    const d = m.mem + n.off;
    const sa: usize = if (n.flags & 1 != 0) 0 else 1;
    const sb: usize = if (n.flags & 2 != 0) 0 else 1;
    for (0..n.len) |k| d[k] = op(a[k * sa], b[k * sb]);
    return d;
}

fn unary(m: *Machine, n: *const Node, comptime op: fn (u32) u32) [*]u32 {
    const a = eval(m, n.a.?);
    const d = m.mem + n.off;
    for (0..n.len) |k| d[k] = op(a[k]);
    return d;
}

fn compare(m: *Machine, n: *const Node, comptime op: fn (u32, u32) bool) [*]u32 {
    const a = eval(m, n.a.?);
    const b = eval(m, n.b.?);
    const d = m.mem + n.off;
    d[0] = @intFromBool(op(a[0], b[0]));
    return d;
}

const ops = struct {
    fn addF(a: u32, b: u32) u32 {
        return w(f(a) + f(b));
    }
    fn subF(a: u32, b: u32) u32 {
        return w(f(a) - f(b));
    }
    fn mulF(a: u32, b: u32) u32 {
        return w(f(a) * f(b));
    }
    fn divF(a: u32, b: u32) u32 {
        return w(f(a) / f(b));
    }
    fn addI(a: u32, b: u32) u32 {
        return a +% b;
    }
    fn subI(a: u32, b: u32) u32 {
        return a -% b;
    }
    fn mulI(a: u32, b: u32) u32 {
        return a *% b;
    }
    fn divI(a: u32, b: u32) u32 {
        if (b == 0) return 0xFFFFFFFF;
        if (i(a) == std.math.minInt(i32) and i(b) == -1) return a;
        return wi(@divTrunc(i(a), i(b)));
    }
    fn modI(a: u32, b: u32) u32 {
        if (b == 0) return 0;
        if (i(b) == -1) return 0;
        return wi(@rem(i(a), i(b)));
    }
    fn divU(a: u32, b: u32) u32 {
        if (b == 0) return 0xFFFFFFFF;
        return a / b;
    }
    fn modU(a: u32, b: u32) u32 {
        if (b == 0) return 0;
        return a % b;
    }
    fn band(a: u32, b: u32) u32 {
        return a & b;
    }
    fn bor(a: u32, b: u32) u32 {
        return a | b;
    }
    fn bxor(a: u32, b: u32) u32 {
        return a ^ b;
    }
    fn shl(a: u32, b: u32) u32 {
        return a << @as(u5, @truncate(b));
    }
    fn shrI(a: u32, b: u32) u32 {
        return wi(i(a) >> @as(u5, @truncate(b)));
    }
    fn shrU(a: u32, b: u32) u32 {
        return a >> @as(u5, @truncate(b));
    }
    fn negF(a: u32) u32 {
        return w(-f(a));
    }
    fn negI(a: u32) u32 {
        return 0 -% a;
    }
    fn bnot(a: u32) u32 {
        return ~a;
    }
    fn lnot(a: u32) u32 {
        return @intFromBool(a == 0);
    }
    fn ltF(a: u32, b: u32) bool {
        return f(a) < f(b);
    }
    fn leF(a: u32, b: u32) bool {
        return f(a) <= f(b);
    }
    fn gtF(a: u32, b: u32) bool {
        return f(a) > f(b);
    }
    fn geF(a: u32, b: u32) bool {
        return f(a) >= f(b);
    }
    fn ltI(a: u32, b: u32) bool {
        return i(a) < i(b);
    }
    fn leI(a: u32, b: u32) bool {
        return i(a) <= i(b);
    }
    fn gtI(a: u32, b: u32) bool {
        return i(a) > i(b);
    }
    fn geI(a: u32, b: u32) bool {
        return i(a) >= i(b);
    }
    fn ltU(a: u32, b: u32) bool {
        return a < b;
    }
    fn leU(a: u32, b: u32) bool {
        return a <= b;
    }
    fn gtU(a: u32, b: u32) bool {
        return a > b;
    }
    fn geU(a: u32, b: u32) bool {
        return a >= b;
    }
};

fn equal(a: [*]const u32, b: [*]const u32, n: *const Node) bool {
    for (0..n.len) |k| {
        if (n.mask8[k] != 0) {
            if (f(a[k]) != f(b[k])) return false;
        } else if (a[k] != b[k]) return false;
    }
    return true;
}

// Every case with locals lives in a function of its own: Debug builds
// give each local its own stack slot, and eval recurses.
pub fn eval(m: *Machine, n: *const Node) [*]u32 {
    switch (n.op) {
        .mem => return m.mem + n.off,
        .uni => return @constCast(m.uni) + n.off,
        .offset => return eval(m, n.a.?) + n.off,
        .index => return evalIndex(m, n),
        .swizzle => return evalSwizzle(m, n),
        .copy => return evalCopy(m, n),
        .convert => return evalConvert(m, n),
        .splat => return evalSplat(m, n),
        .ctor => return evalCtor(m, n),
        .mat_diag => return evalMatDiag(m, n),
        .mat_resize => return evalMatResize(m, n),
        .add_f => return binary(m, n, ops.addF),
        .sub_f => return binary(m, n, ops.subF),
        .mul_f => return binary(m, n, ops.mulF),
        .div_f => return binary(m, n, ops.divF),
        .add_i => return binary(m, n, ops.addI),
        .sub_i => return binary(m, n, ops.subI),
        .mul_i => return binary(m, n, ops.mulI),
        .div_i => return binary(m, n, ops.divI),
        .mod_i => return binary(m, n, ops.modI),
        .div_u => return binary(m, n, ops.divU),
        .mod_u => return binary(m, n, ops.modU),
        .band => return binary(m, n, ops.band),
        .bor => return binary(m, n, ops.bor),
        .bxor => return binary(m, n, ops.bxor),
        .shl => return binary(m, n, ops.shl),
        .shr_i => return binary(m, n, ops.shrI),
        .shr_u => return binary(m, n, ops.shrU),
        .matmul => return evalMatmul(m, n),
        .neg_f => return unary(m, n, ops.negF),
        .neg_i => return unary(m, n, ops.negI),
        .bnot => return unary(m, n, ops.bnot),
        .lnot => return unary(m, n, ops.lnot),
        .lt_f => return compare(m, n, ops.ltF),
        .le_f => return compare(m, n, ops.leF),
        .gt_f => return compare(m, n, ops.gtF),
        .ge_f => return compare(m, n, ops.geF),
        .lt_i => return compare(m, n, ops.ltI),
        .le_i => return compare(m, n, ops.leI),
        .gt_i => return compare(m, n, ops.gtI),
        .ge_i => return compare(m, n, ops.geI),
        .lt_u => return compare(m, n, ops.ltU),
        .le_u => return compare(m, n, ops.leU),
        .gt_u => return compare(m, n, ops.gtU),
        .ge_u => return compare(m, n, ops.geU),
        .eq, .ne => return evalEq(m, n),
        .land => return evalLand(m, n),
        .lor => return evalLor(m, n),
        .lxor => return evalLxor(m, n),
        .select => return evalSelect(m, n),
        .assign => return evalAssign(m, n),
        .assign_swz => return evalAssignSwz(m, n),
        .inc => return evalInc(m, n),
        .comma => return evalComma(m, n),
        .call => return call(m, n),
        .builtin => return builtins.eval(m, n),
        .texture => return builtins.texture(m, n),
        else => unreachable,
    }
}

fn evalIndex(m: *Machine, n: *const Node) [*]u32 {
    const base = eval(m, n.a.?);
    const raw = eval(m, n.b.?)[0];
    var k: i64 = if (n.flags & 1 != 0) raw else i(raw);
    if (k < 0) k = 0;
    if (k >= n.imm) k = n.imm - 1;
    return base + @as(usize, @intCast(k)) * n.off;
}

fn evalSwizzle(m: *Machine, n: *const Node) [*]u32 {
    const a = eval(m, n.a.?);
    const d = m.mem + n.off;
    for (0..n.len) |k| d[k] = a[n.sw[k]];
    return d;
}

fn evalCopy(m: *Machine, n: *const Node) [*]u32 {
    const a = eval(m, n.a.?);
    const d = m.mem + n.off;
    @memcpy(d[0..n.len], a[0..n.len]);
    return d;
}

fn evalConvert(m: *Machine, n: *const Node) [*]u32 {
    const a = eval(m, n.a.?);
    const d = m.mem + n.off;
    const c: ir.Conv = @fromBackingInt(@intCast(n.aux));
    for (0..n.len) |k| d[k] = conv(c, a[k]);
    return d;
}

fn evalSplat(m: *Machine, n: *const Node) [*]u32 {
    const a = eval(m, n.a.?);
    const d = m.mem + n.off;
    const v = conv(@fromBackingInt(@intCast(n.aux)), a[0]);
    @memset(d[0..n.len], v);
    return d;
}

fn evalCtor(m: *Machine, n: *const Node) [*]u32 {
    const d = m.mem + n.off;
    var at: u32 = 0;
    for (n.list, 0..) |arg, k| {
        const a = eval(m, arg);
        const c: ir.Conv = @fromBackingInt(@intCast(n.data[k * 2]));
        const alen = n.data[k * 2 + 1];
        var j: u32 = 0;
        while (j < alen and at < n.len) : (j += 1) {
            d[at] = conv(c, a[j]);
            at += 1;
        }
    }
    return d;
}

fn evalMatDiag(m: *Machine, n: *const Node) [*]u32 {
    const a = eval(m, n.a.?);
    const d = m.mem + n.off;
    const v = conv(@fromBackingInt(@intCast(n.aux)), a[0]);
    @memset(d[0..n.len], 0);
    const rows = n.imm;
    const cols = n.len / rows;
    for (0..@min(rows, cols)) |k| d[k * rows + k] = v;
    return d;
}

fn evalMatResize(m: *Machine, n: *const Node) [*]u32 {
    const a = eval(m, n.a.?);
    const d = m.mem + n.off;
    const sc = n.data[0];
    const sr = n.data[1];
    const dr = n.imm;
    const dc = n.len / dr;
    for (0..dc) |c| {
        for (0..dr) |r| {
            d[c * dr + r] = if (c < sc and r < sr) a[c * sr + r] else if (c == r) w(1.0) else 0;
        }
    }
    return d;
}

fn evalMatmul(m: *Machine, n: *const Node) [*]u32 {
    const a = eval(m, n.a.?);
    const b = eval(m, n.b.?);
    const d = m.mem + n.off;
    const r = n.imm & 0xFF;
    const k = (n.imm >> 8) & 0xFF;
    const c = n.imm >> 16;
    for (0..c) |col| {
        for (0..r) |row| {
            var sum: f32 = f(a[row]) * f(b[col * k]);
            for (1..k) |x| sum += f(a[x * r + row]) * f(b[col * k + x]);
            d[col * r + row] = w(sum);
        }
    }
    return d;
}

fn evalEq(m: *Machine, n: *const Node) [*]u32 {
    const a = eval(m, n.a.?);
    const b = eval(m, n.b.?);
    const d = m.mem + n.off;
    const same = equal(a, b, n);
    d[0] = @intFromBool(if (n.op == .eq) same else !same);
    return d;
}

fn evalLand(m: *Machine, n: *const Node) [*]u32 {
    const d = m.mem + n.off;
    d[0] = if (eval(m, n.a.?)[0] != 0) @intFromBool(eval(m, n.b.?)[0] != 0) else 0;
    return d;
}

fn evalLor(m: *Machine, n: *const Node) [*]u32 {
    const d = m.mem + n.off;
    d[0] = if (eval(m, n.a.?)[0] != 0) 1 else @intFromBool(eval(m, n.b.?)[0] != 0);
    return d;
}

fn evalLxor(m: *Machine, n: *const Node) [*]u32 {
    const d = m.mem + n.off;
    const a = eval(m, n.a.?)[0] != 0;
    const b = eval(m, n.b.?)[0] != 0;
    d[0] = @intFromBool(a != b);
    return d;
}

fn evalSelect(m: *Machine, n: *const Node) [*]u32 {
    const d = m.mem + n.off;
    const src = if (eval(m, n.a.?)[0] != 0) eval(m, n.b.?) else eval(m, n.c.?);
    move(d, src, n.len);
    return d;
}

fn evalAssign(m: *Machine, n: *const Node) [*]u32 {
    const dst = eval(m, n.a.?);
    const src = eval(m, n.b.?);
    move(dst, src, n.len);
    return dst;
}

fn evalAssignSwz(m: *Machine, n: *const Node) [*]u32 {
    const base = eval(m, n.a.?);
    const src = eval(m, n.b.?);
    const d = m.mem + n.off;
    var tmp: [4]u32 = undefined;
    for (0..n.len) |k| tmp[k] = src[k];
    for (0..n.len) |k| {
        base[n.sw[k]] = tmp[k];
        d[k] = tmp[k];
    }
    return d;
}

fn evalInc(m: *Machine, n: *const Node) [*]u32 {
    const flags = n.aux;
    const d = m.mem + n.off;
    if (n.a.?.op == .swizzle) {
        // v.xy++: read-modify-write through the component map.
        const sw = n.a.?;
        const base = eval(m, sw.a.?);
        for (0..n.len) |k| {
            const p = &base[sw.sw[k]];
            const old = p.*;
            p.* = step(old, flags);
            d[k] = if (flags & ir.Inc.post != 0) old else p.*;
        }
        return d;
    }
    const p = eval(m, n.a.?);
    for (0..n.len) |k| {
        const old = p[k];
        p[k] = step(old, flags);
        d[k] = if (flags & ir.Inc.post != 0) old else p[k];
    }
    return d;
}

fn evalComma(m: *Machine, n: *const Node) [*]u32 {
    _ = eval(m, n.a.?);
    return eval(m, n.b.?);
}

fn step(old: u32, flags: u16) u32 {
    const dec = flags & ir.Inc.dec != 0;
    if (flags & ir.Inc.int != 0) return if (dec) old -% 1 else old +% 1;
    return w(if (dec) f(old) - 1.0 else f(old) + 1.0);
}

fn call(m: *Machine, n: *const Node) [*]u32 {
    const func = n.func.?;
    const top = m.args_top;
    const vals = m.args[top..][0..n.list.len];
    const bases = m.args[top + n.list.len ..][0..n.list.len];
    m.args_top = top + 2 * @as(u32, @intCast(n.list.len));
    defer m.args_top = top;
    for (n.list, func.params, 0..) |arg, p, k| {
        if (p.dir != .in and arg.op == .swizzle) {
            // An out argument through a swizzle: write back via the map.
            bases[k] = eval(m, arg.a.?);
            vals[k] = if (p.dir == .inout) eval(m, arg) else bases[k];
        } else {
            vals[k] = eval(m, arg);
        }
    }
    for (n.list, func.params, 0..) |_, p, k| {
        const slot = m.mem + p.off;
        if (p.dir == .out) {
            @memset(slot[0..p.len], 0);
        } else {
            move(slot, vals[k], p.len);
        }
    }
    const flow = exec(m, func.body.?);
    if (flow == .discard or flow == .abort) m.halt = flow;
    for (n.list, func.params, 0..) |arg, p, k| {
        if (p.dir == .in) continue;
        const slot = m.mem + p.off;
        if (arg.op == .swizzle) {
            for (0..arg.len) |c| bases[k][arg.sw[c]] = slot[c];
        } else {
            move(vals[k], slot, p.len);
        }
    }
    const d = m.mem + n.off;
    if (func.ret_len > 0) move(d, m.mem + func.ret_off, func.ret_len);
    return d;
}

pub fn exec(m: *Machine, s: *const Node) Flow {
    switch (s.op) {
        .block => {
            for (s.list) |st| {
                const fl = exec(m, st);
                if (fl != .normal) return fl;
                if (m.halt != .normal) return m.halt;
            }
            return .normal;
        },
        .expr_stmt => {
            _ = eval(m, s.a.?);
            return m.halt;
        },
        .if_stmt => {
            const c = eval(m, s.a.?)[0];
            if (m.halt != .normal) return m.halt;
            if (c != 0) return exec(m, s.b.?);
            if (s.c) |e| return exec(m, e);
            return .normal;
        },
        .loop => {
            if (s.a) |init_| {
                const fl = exec(m, init_);
                if (fl != .normal) return fl;
            }
            const do_while = s.flags & 1 != 0;
            var first = true;
            while (true) {
                if (!(do_while and first)) {
                    if (s.b) |cond| {
                        const c = eval(m, cond)[0];
                        if (m.halt != .normal) return m.halt;
                        if (c == 0) break;
                    }
                }
                first = false;
                const fl = exec(m, s.d.?);
                switch (fl) {
                    .brk => break,
                    .normal, .cont => {},
                    else => return fl,
                }
                if (s.c) |stp| {
                    _ = eval(m, stp);
                    if (m.halt != .normal) return m.halt;
                }
                if (m.budget == 0) {
                    m.halt = .abort;
                    return .abort;
                }
                m.budget -= 1;
            }
            return .normal;
        },
        .ret => {
            if (s.a) |v| {
                const src = eval(m, v);
                if (m.halt != .normal) return m.halt;
                move(m.mem + s.off, src, s.len);
            }
            return .ret;
        },
        .brk => return .brk,
        .cont => return .cont,
        .discard => return .discard,
        .zero => {
            @memset(m.mem[s.off .. s.off + s.len], 0);
            return .normal;
        },
        .switch_stmt => {
            const sel = eval(m, s.a.?)[0];
            if (m.halt != .normal) return m.halt;
            var start: u32 = s.imm;
            var k: usize = 0;
            while (k + 1 < s.data.len) : (k += 2) {
                if (s.data[k] == sel) {
                    start = s.data[k + 1];
                    break;
                }
            }
            if (start == std.math.maxInt(u32)) return .normal;
            for (s.list[start..]) |st| {
                const fl = exec(m, st);
                if (fl == .brk) return .normal;
                if (fl != .normal) return fl;
                if (m.halt != .normal) return m.halt;
            }
            return .normal;
        },
        .nop => return .normal,
        else => {
            // An expression used as a statement.
            _ = eval(m, s);
            return m.halt;
        },
    }
}
