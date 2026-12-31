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
//! The canvas' `filter`: CSS filter functions, run over a layer as Blink
//! and Skia do. Color functions wait for the next draw and run in its
//! pipeline; a blur or a drop shadow makes a new 8-bit image.

const std = @import("std");

const blur = @import("blur.zig");
const paint = @import("paint.zig");
const style_color = @import("style_color.zig");

const Allocator = std.mem.Allocator;

pub const Stage = union(enum) {
    /// Row-major 4x5, colors in 0-1 (FEColorMatrix).
    matrix: [20]f32,
    /// FEComponentTransfer, on unpremultiplied bytes.
    table: Table,
    blur: f32,
    drop_shadow: DropShadow,
    /// A url(), which has nothing to refer to here.
    reference,

    const Table = struct { rgb: [256]u8, alpha: [256]u8 };

    pub const DropShadow = struct {
        dx: f32,
        dy: f32,
        sigma: f32,
        /// Unpremultiplied.
        color: [4]f32,
        /// Whether that is `currentcolor`, spelled out or left out.
        current_color: bool = false,
        /// Without the draw itself on top.
        only: bool = false,
    };
};

/// The stages of a filter value; none for `none`. The strings Blink's
/// setter ignores are invalid.
pub fn parse(arena: Allocator, value: []const u8, em: f64) error{ Invalid, OutOfMemory }![]Stage {
    var parser: Parser = .{ .text = try withoutComments(arena, value), .em = em };
    parser.skipSpace();
    if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, parser.rest(), whitespace), "none")) return &.{};
    var stages: std.ArrayList(Stage) = .empty;
    while (parser.rest().len > 0) : (parser.skipSpace()) {
        const text = parser.rest();
        const open = std.mem.indexOfScalar(u8, text, '(') orelse return error.Invalid;
        var buf: [16]u8 = undefined;
        if (open > buf.len) return error.Invalid;
        const function = std.meta.stringToEnum(Function, std.ascii.lowerString(&buf, text[0..open])) orelse return error.Invalid;
        parser.pos += open + 1;
        const args = parser.untilClose();
        try stages.append(arena, try stage(function, args, em));
    }
    if (stages.items.len == 0) return error.Invalid;
    return stages.items;
}

const whitespace = " \t\n\r\x0c";

const Function = enum {
    url,
    blur,
    brightness,
    contrast,
    @"drop-shadow",
    grayscale,
    @"hue-rotate",
    invert,
    opacity,
    saturate,
    sepia,
};

fn withoutComments(arena: Allocator, value: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = value;
    while (std.mem.indexOf(u8, rest, "/*")) |at| {
        try out.appendSlice(arena, rest[0..at]);
        const end = std.mem.indexOfPos(u8, rest, at + 2, "*/") orelse return out.items;
        rest = rest[end + 2 ..];
    }
    try out.appendSlice(arena, rest);
    return out.items;
}

const Quantity = struct {
    v: f64,
    unit: Unit,

    const Unit = enum { number, percent, length, angle };
};

const Parser = struct {
    text: []const u8,
    pos: usize = 0,
    em: f64,

    fn rest(self: *const Parser) []const u8 {
        return self.text[self.pos..];
    }

    fn skipSpace(self: *Parser) void {
        while (self.pos < self.text.len and std.mem.indexOfScalar(u8, whitespace, self.text[self.pos]) != null) self.pos += 1;
    }

    /// The text up to the parenthesis that closes one already open, which
    /// the end of the string does too.
    fn untilClose(self: *Parser) []const u8 {
        const start = self.pos;
        var depth: usize = 1;
        while (self.pos < self.text.len) : (self.pos += 1) switch (self.text[self.pos]) {
            '(' => depth += 1,
            ')' => {
                depth -= 1;
                if (depth == 0) {
                    self.pos += 1;
                    return self.text[start .. self.pos - 1];
                }
            },
            else => {},
        };
        return self.text[start..];
    }

    /// The next space-separated piece, functions kept whole.
    fn piece(self: *Parser) ?[]const u8 {
        self.skipSpace();
        if (self.pos == self.text.len) return null;
        const start = self.pos;
        while (self.pos < self.text.len) {
            const c = self.text[self.pos];
            if (std.mem.indexOfScalar(u8, whitespace, c) != null) break;
            self.pos += 1;
            if (c == '(') {
                _ = self.untilClose();
                break;
            }
        }
        return self.text[start..self.pos];
    }

    fn quantity(self: *Parser) error{Invalid}!Quantity {
        self.skipSpace();
        const text = self.rest();
        if (std.ascii.startsWithIgnoreCase(text, "calc(")) {
            self.pos += 5;
            var inner: Parser = .{ .text = self.untilClose(), .em = self.em };
            const q = try inner.sum();
            inner.skipSpace();
            if (inner.pos != inner.text.len) return error.Invalid;
            return q;
        }
        var i: usize = 0;
        if (i < text.len and (text[i] == '+' or text[i] == '-')) i += 1;
        var digits: usize = 0;
        while (i < text.len and std.ascii.isDigit(text[i])) : (i += 1) digits += 1;
        if (i < text.len and text[i] == '.') {
            i += 1;
            while (i < text.len and std.ascii.isDigit(text[i])) : (i += 1) digits += 1;
        }
        if (digits == 0) return error.Invalid;
        if (i + 1 < text.len and (text[i] == 'e' or text[i] == 'E')) {
            var j = i + 1;
            if (text[j] == '+' or text[j] == '-') j += 1;
            if (j < text.len and std.ascii.isDigit(text[j])) {
                while (j < text.len and std.ascii.isDigit(text[j])) j += 1;
                i = j;
            }
        }
        const v = std.fmt.parseFloat(f64, text[0..i]) catch return error.Invalid;
        const unit_start = i;
        while (i < text.len and (std.ascii.isAlphabetic(text[i]) or text[i] == '%')) i += 1;
        self.pos += i;
        const unit = text[unit_start..i];
        if (unit.len == 0) return .{ .v = v, .unit = .number };
        if (std.mem.eql(u8, unit, "%")) return .{ .v = v / 100, .unit = .percent };
        const units = [_]struct { []const u8, f64, Quantity.Unit }{
            .{ "px", 1, .length },                   .{ "em", self.em, .length },
            .{ "rem", 16, .length },                 .{ "ex", self.em * 0.5, .length },
            .{ "ch", self.em * 0.5, .length },       .{ "in", 96, .length },
            .{ "cm", 96.0 / 2.54, .length },         .{ "mm", 96.0 / 25.4, .length },
            .{ "q", 96.0 / 101.6, .length },         .{ "pt", 96.0 / 72.0, .length },
            .{ "pc", 16, .length },                  .{ "deg", 1, .angle },
            .{ "rad", 180.0 / std.math.pi, .angle }, .{ "grad", 0.9, .angle },
            .{ "turn", 360, .angle },
        };
        for (units) |u| {
            if (std.ascii.eqlIgnoreCase(unit, u[0])) return .{ .v = v * u[1], .unit = u[2] };
        }
        return error.Invalid;
    }

    fn sum(self: *Parser) error{Invalid}!Quantity {
        var a = try self.product();
        while (true) {
            self.skipSpace();
            const text = self.rest();
            if (text.len == 0 or (text[0] != '+' and text[0] != '-')) return a;
            self.pos += 1;
            const b = try self.product();
            if (a.unit != b.unit) return error.Invalid;
            a.v = if (text[0] == '+') a.v + b.v else a.v - b.v;
        }
    }

    fn product(self: *Parser) error{Invalid}!Quantity {
        var a = try self.term();
        while (true) {
            self.skipSpace();
            const text = self.rest();
            if (text.len == 0 or (text[0] != '*' and text[0] != '/')) return a;
            self.pos += 1;
            const b = try self.term();
            if (text[0] == '/') {
                if (b.unit != .number) return error.Invalid;
                a.v /= b.v;
            } else {
                if (a.unit != .number and b.unit != .number) return error.Invalid;
                a = .{ .v = a.v * b.v, .unit = if (a.unit == .number) b.unit else a.unit };
            }
        }
    }

    fn term(self: *Parser) error{Invalid}!Quantity {
        self.skipSpace();
        if (std.mem.startsWith(u8, self.rest(), "(")) {
            self.pos += 1;
            var inner: Parser = .{ .text = self.untilClose(), .em = self.em };
            return inner.sum();
        }
        return self.quantity();
    }

    /// A length, a plain zero included.
    fn length(self: *Parser) error{Invalid}!f32 {
        const q = try self.quantity();
        if (q.unit != .length and !(q.unit == .number and q.v == 0)) return error.Invalid;
        return floatOf(q.v);
    }

    fn end(self: *Parser) error{Invalid}!void {
        self.skipSpace();
        if (self.pos != self.text.len) return error.Invalid;
    }
};

fn floatOf(v: f64) f32 {
    if (std.math.isNan(v)) return 0;
    return @floatCast(std.math.clamp(v, -std.math.floatMax(f32), std.math.floatMax(f32)));
}

fn stage(function: Function, args: []const u8, em: f64) error{Invalid}!Stage {
    var parser: Parser = .{ .text = args, .em = em };
    parser.skipSpace();
    const empty = parser.rest().len == 0;
    switch (function) {
        .url => return .reference,
        .blur => {
            const sigma = if (empty) 0 else try parser.length();
            try parser.end();
            if (sigma < 0) return error.Invalid;
            return .{ .blur = sigma };
        },
        .@"hue-rotate" => {
            const q: Quantity = if (empty) .{ .v = 0, .unit = .angle } else try parser.quantity();
            try parser.end();
            if (q.unit != .angle and !(q.unit == .number and q.v == 0)) return error.Invalid;
            return .{ .matrix = hueRotate(floatOf(q.v)) };
        },
        .@"drop-shadow" => return .{ .drop_shadow = try dropShadow(&parser) },
        else => {},
    }
    const q: Quantity = if (empty) .{ .v = 1, .unit = .number } else try parser.quantity();
    try parser.end();
    if ((q.unit != .number and q.unit != .percent) or !(q.v >= 0)) return error.Invalid;
    const amount = q.v;
    return switch (function) {
        .grayscale => .{ .matrix = grayscale(@min(amount, 1)) },
        .sepia => .{ .matrix = sepia(@min(amount, 1)) },
        .saturate => .{ .matrix = saturate(floatOf(amount)) },
        .brightness => .{ .table = .{ .rgb = linear(floatOf(amount), 0), .alpha = identity } },
        .contrast => .{ .table = .{ .rgb = linear(floatOf(amount), -0.5 * floatOf(amount) + 0.5), .alpha = identity } },
        .invert => .{ .table = .{ .rgb = between(@floatCast(@min(amount, 1)), @floatCast(1 - @min(amount, 1))), .alpha = identity } },
        .opacity => .{ .table = .{ .rgb = identity, .alpha = between(0, @floatCast(@min(amount, 1))) } },
        else => unreachable,
    };
}

fn dropShadow(parser: *Parser) error{Invalid}!Stage.DropShadow {
    var color: ?style_color.Color = null;
    var lengths: [3]f32 = @splat(0);
    var count: usize = 0;
    var color_after = false;
    var current = true;
    while (parser.piece()) |p| {
        var one: Parser = .{ .text = p, .em = parser.em };
        if (one.length()) |v| {
            try one.end();
            if (count == 3 or color_after) return error.Invalid;
            lengths[count] = v;
            count += 1;
        } else |_| {
            if (color != null) return error.Invalid;
            color = style_color.parse(p, .black) orelse return error.Invalid;
            color_after = count > 0;
            current = std.ascii.eqlIgnoreCase(p, "currentcolor");
        }
    }
    if (count < 2 or lengths[2] < 0) return error.Invalid;
    const c = color orelse style_color.Color.black;
    return .{ .dx = lengths[0], .dy = lengths[1], .sigma = lengths[2], .color = .{ c.r, c.g, c.b, c.a }, .current_color = current };
}

const identity: [256]u8 = blk: {
    var out: [256]u8 = undefined;
    for (&out, 0..) |*o, i| o.* = i;
    break :blk out;
};

/// FEComponentTransfer's linear function.
fn linear(slope: f32, intercept: f32) [256]u8 {
    var out: [256]u8 = undefined;
    for (&out, 0..) |*o, i| {
        const v = slope * @as(f32, @floatFromInt(i)) + 255 * intercept;
        o.* = @intFromFloat(std.math.clamp(v, 0, 255));
    }
    return out;
}

/// FEComponentTransfer's table function, with two values.
fn between(from: f32, to: f32) [256]u8 {
    var out: [256]u8 = undefined;
    for (&out, 0..) |*o, i| {
        const c = @as(f64, @floatFromInt(i)) / 255.0;
        const v = if (i == 255) 255.0 * @as(f64, to) else 255.0 * (from + c * (@as(f64, to) - from));
        o.* = @intFromFloat(std.math.clamp(v, 0, 255));
    }
    return out;
}

fn matrixOf(m: [9]f64) [20]f32 {
    const f = struct {
        fn f(v: f64) f32 {
            return @floatCast(v);
        }
    }.f;
    return .{
        f(m[0]), f(m[1]), f(m[2]), 0, 0,
        f(m[3]), f(m[4]), f(m[5]), 0, 0,
        f(m[6]), f(m[7]), f(m[8]), 0, 0,
        0,       0,       0,       1, 0,
    };
}

/// A coefficient: the float `a` plus the float `b` times k, in double.
fn mix(a: f32, b: f32, k: f64) f64 {
    return @as(f64, a) + @as(f64, b) * k;
}

fn grayscale(amount: f64) [20]f32 {
    const k = 1 - amount;
    return matrixOf(.{
        mix(0.2126, 0.7874, k),  mix(0.7152, -0.7152, k), mix(0.0722, -0.0722, k),
        mix(0.2126, -0.2126, k), mix(0.7152, 0.2848, k),  mix(0.0722, -0.0722, k),
        mix(0.2126, -0.2126, k), mix(0.7152, -0.7152, k), mix(0.0722, 0.9278, k),
    });
}

fn sepia(amount: f64) [20]f32 {
    const k = 1 - amount;
    return matrixOf(.{
        mix(0.393, 0.607, k),  mix(0.769, -0.769, k), mix(0.189, -0.189, k),
        mix(0.349, -0.349, k), mix(0.686, 0.314, k),  mix(0.168, -0.168, k),
        mix(0.272, -0.272, k), mix(0.534, -0.534, k), mix(0.131, 0.869, k),
    });
}

fn saturate(s: f32) [20]f32 {
    return matrixOf(.{
        mix(0.213, 0.787, s),  mix(0.715, -0.715, s), mix(0.072, -0.072, s),
        mix(0.213, -0.213, s), mix(0.715, 0.285, s),  mix(0.072, -0.072, s),
        mix(0.213, -0.213, s), mix(0.715, -0.715, s), mix(0.072, 0.928, s),
    });
}

fn hueRotate(degrees: f32) [20]f32 {
    const radians: f32 = degrees * (skPi / 180.0);
    const c: f32 = @cos(radians);
    const s: f32 = @sin(radians);
    const f = struct {
        fn f(a: f32, b: f32, d: f32, cos: f32, sin: f32) f64 {
            return a + cos * b + sin * d;
        }
    }.f;
    return matrixOf(.{
        f(0.213, 0.787, -0.213, c, s),  f(0.715, -0.715, -0.715, c, s), f(0.072, -0.072, 0.928, c, s),
        f(0.213, -0.213, 0.143, c, s),  f(0.715, 0.285, 0.140, c, s),   f(0.072, -0.072, -0.283, c, s),
        f(0.213, -0.213, -0.787, c, s), f(0.715, -0.715, 0.715, c, s),  f(0.072, 0.928, 0.072, c, s),
    });
}

const skPi: f32 = 3.14159265;

/// How far past the canvas a draw can still reach it through `stages`.
pub fn reach(stages: []const Stage) f64 {
    var out: f64 = 0;
    for (stages) |s| switch (s) {
        .blur => |sigma| out += @floatFromInt(blur.imageRadius(sigma)),
        .drop_shadow => |d| {
            out += @floatFromInt(blur.imageRadius(d.sigma));
            out += @ceil(@max(@abs(d.dx), @abs(d.dy))) + 1;
        },
        else => {},
    };
    return out;
}

/// Where Skia's layer for `stages` has its first pixel: as far out as the
/// filters read, and a pixel more.
pub fn layerOrigin(stages: []const Stage) [2]i32 {
    if (stages.len == 0) return .{ 0, 0 };
    var out: [2]f64 = .{ 0, 0 };
    var i = stages.len;
    while (i > 0) {
        i -= 1;
        switch (stages[i]) {
            .blur => |sigma| for (&out) |*v| {
                v.* -= @ceil(3 * @as(f64, sigma));
            },
            .drop_shadow => |d| for (&out, [2]f64{ d.dx, d.dy }) |*v, by| {
                v.* = @min(v.*, @floor(v.* - by) - 1 - @ceil(3 * @as(f64, d.sigma)));
            },
            else => {},
        }
    }
    return .{ @intFromFloat(std.math.clamp(out[0], -1e6, 0) - 1), @intFromFloat(std.math.clamp(out[1], -1e6, 0) - 1) };
}

/// What filtering a layer left: 8-bit premultiplied pixels, and the color
/// stages their draw still has to run.
pub const Result = struct {
    pixels: []u8,
    pending: []const Stage = &.{},
    /// A drop shadow's color, premultiplied, which replaces the pixels'.
    tint: ?paint.Solid = null,

    /// A pixel through the pending stages.
    pub fn shade(self: *const Result, px: *const [4]u8) [4]f32 {
        var c = paint.Format.rgba8.load(px);
        for (self.pending) |*s| c = colorStage(s, c);
        return c;
    }
};

/// Runs `stages` over a layer (RGBA8, premultiplied), whose pixels it may
/// overwrite.
pub fn run(arena: Allocator, stages: []const Stage, pixels: []u8, width: usize, height: usize) !Result {
    var out: Result = .{ .pixels = pixels };
    var first: usize = 0;
    for (stages, 0..) |*s, i| {
        switch (s.*) {
            .matrix, .table => {
                out.pending = stages[first .. i + 1];
                continue;
            },
            .reference => {
                resolve(&out);
            },
            .blur => |sigma| {
                resolve(&out);
                try blur.image(arena, sigma, out.pixels, width, height);
            },
            .drop_shadow => |d| {
                const shadow = try arena.alloc(u8, out.pixels.len);
                for (0..shadow.len / 4) |k| {
                    const px = out.pixels[k * 4 ..][0..4];
                    if (out.pending.len == 0) @memcpy(shadow[k * 4 ..][0..4], px) else paint.Format.rgba8.store(shadow[k * 4 ..][0..4], out.shade(px));
                }
                try blur.image(arena, d.sigma, shadow, width, height);
                const moved = try translated(arena, shadow, width, height, d.dx, d.dy);
                const color: paint.Solid = .of(d.color[0..3].*, d.color[3]);
                if (d.only) return .{ .pixels = moved, .tint = color };
                for (0..moved.len / 4) |k| {
                    const px = moved[k * 4 ..][0..4];
                    color.tint(px);
                    const over = out.pixels[k * 4 ..][0..4];
                    if (out.pending.len == 0) paint.layerPixel(px, over) else paint.layerPixelFloat(px, out.shade(over));
                }
                out = .{ .pixels = moved };
            },
        }
        first = i + 1;
    }
    return out;
}

fn resolve(r: *Result) void {
    if (r.pending.len == 0) return;
    var i: usize = 0;
    while (i < r.pixels.len) : (i += 4) {
        const px = r.pixels[i..][0..4];
        paint.Format.rgba8.store(px, r.shade(px));
    }
    r.pending = &.{};
}

/// The image moved, linearly filtered between pixels.
fn translated(arena: Allocator, src: []const u8, width: usize, height: usize, dx: f32, dy: f32) ![]u8 {
    const out = try arena.alloc(u8, src.len);
    const wx: f32 = dx - @floor(dx);
    const wy: f32 = dy - @floor(dy);
    const ox: i64 = @intFromFloat(std.math.clamp(@floor(dx), -1e6, 1e6));
    const oy: i64 = @intFromFloat(std.math.clamp(@floor(dy), -1e6, 1e6));
    for (0..height) |y| {
        for (0..width) |x| {
            var acc: [4]f32 = @splat(0);
            for ([_]struct { i64, i64, f32 }{ .{ 0, 0, (1 - wx) * (1 - wy) }, .{ 1, 0, wx * (1 - wy) }, .{ 0, 1, (1 - wx) * wy }, .{ 1, 1, wx * wy } }) |tap| {
                if (tap[2] == 0) continue;
                const sx = @as(i64, @intCast(x)) - ox - tap[0];
                const sy = @as(i64, @intCast(y)) - oy - tap[1];
                if (sx < 0 or sy < 0 or sx >= width or sy >= height) continue;
                const p = src[(@as(usize, @intCast(sy)) * width + @as(usize, @intCast(sx))) * 4 ..][0..4];
                for (&acc, p) |*a, v| a.* += tap[2] * @as(f32, @floatFromInt(v));
            }
            for (acc, 0..) |a, k| out[(y * width + x) * 4 + k] = @intFromFloat(@min(255, a + 0.5));
        }
    }
    return out;
}

/// A premultiplied color through a color stage, as Skia's raster pipeline
/// runs it: unpremultiplied, transformed, premultiplied again.
fn colorStage(s: *const Stage, c: [4]f32) [4]f32 {
    const inv: f32 = if (1.0 / c[3] < std.math.inf(f32)) 1.0 / c[3] else 0;
    const u: [4]f32 = .{ c[0] * inv, c[1] * inv, c[2] * inv, c[3] };
    var out: [4]f32 = undefined;
    switch (s.*) {
        .matrix => |*m| for (0..4) |row| {
            const r = m[row * 5 ..][0..5];
            const v = @mulAdd(f32, u[0], r[0], @mulAdd(f32, u[1], r[1], @mulAdd(f32, u[2], r[2], @mulAdd(f32, u[3], r[3], r[4]))));
            out[row] = std.math.clamp(v, 0, 1);
        },
        .table => |*t| for (0..4) |k| {
            const i = paint.storeUnorm(u[k]);
            out[k] = @as(f32, @floatFromInt(if (k == 3) t.alpha[i] else t.rgb[i])) * (1.0 / 255.0);
        },
        else => unreachable,
    }
    return .{ out[0] * out[3], out[1] * out[3], out[2] * out[3], out[3] };
}

const testing = std.testing;

test "filter: values" {
    var arena_: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_.deinit();
    const arena = arena_.allocator();
    const lengths = [_]struct { []const u8, usize }{
        .{ "none", 0 },
        .{ " none ", 0 },
        .{ "BLUR(2PX)", 1 },
        .{ "blur(2px", 1 },
        .{ "blur()", 1 },
        .{ "blur(calc(1px + 1px))", 1 },
        .{ "sepia(calc(1/2))", 1 },
        .{ "url(#a) blur(1px)", 2 },
        .{ "drop-shadow(red 1px 1px)", 1 },
        .{ "drop-shadow(0 0 0 rgb(1,2,3)) grayscale(50%)", 2 },
        .{ "sepia(1)blur(1px)/**/", 2 },
        .{ "hue-rotate(0)", 1 },
    };
    for (lengths) |c| try testing.expectEqual(c[1], (try parse(arena, c[0], 10)).len);
    const invalid = [_][]const u8{
        "",               "bogus",            "initial",                   "blur(-1px)",
        "blur(2)",        "grayscale(-1)",    "grayscale(inf)",            "drop-shadow(1px)",
        "drop-shadow()",  "hue-rotate(1)",    "drop-shadow(1px red 1px)",  "sepia(1),blur(1px)",
        "none blur(1px)", "brightness(-10%)", "drop-shadow(1px 1px -1px)", "drop-shadow(1px 1px 1px 1px)",
    };
    for (invalid) |v| try testing.expectError(error.Invalid, parse(arena, v, 10));
    try testing.expectEqual(2, (try parse(arena, "blur(.2em)", 10))[0].blur);
    try testing.expectEqual(grayscale(1), (try parse(arena, "grayscale(300%)", 10))[0].matrix);
}

test "filter: color stages wait for the draw" {
    var arena_: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_.deinit();
    const arena = arena_.allocator();
    var px = [_]u8{ 255, 0, 0, 255 };
    const stages = try parse(arena, "invert(1) opacity(.5)", 10);
    const r = try run(arena, stages, &px, 1, 1);
    try testing.expectEqual(2, r.pending.len);
    const c = r.shade(px[0..4]);
    try testing.expectEqual(0, c[0]);
    try testing.expectEqual(c[1], c[3]);
    try testing.expectEqual(@as(f32, 127) * (1.0 / 255.0), c[3]);
}
