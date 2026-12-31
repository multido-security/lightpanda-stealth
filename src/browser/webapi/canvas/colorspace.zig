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

//! Pixels from one of a canvas' color spaces to another, with the raster
//! pipeline's own approximations (SkColorSpaceXformSteps, skcms).

const std = @import("std");

pub const ColorSpace = enum {
    srgb,
    display_p3,

    /// SkNamedGamut: to XYZ D50.
    fn toXyz(self: ColorSpace) [3][3]f64 {
        return switch (self) {
            .srgb => .{
                .{ 0.436065674, 0.385147095, 0.143066406 },
                .{ 0.222488403, 0.716873169, 0.060607910 },
                .{ 0.013916016, 0.097076416, 0.714096069 },
            },
            .display_p3 => .{
                .{ 0.515102, 0.291965, 0.157153 },
                .{ 0.241182, 0.692236, 0.0665819 },
                .{ -0.00104941, 0.0418818, 0.784378 },
            },
        };
    }

    fn matrix(comptime from: ColorSpace, comptime to: ColorSpace) [3][3]f32 {
        const a = from.toXyz();
        const b = inverse(to.toXyz());
        var out: [3][3]f32 = undefined;
        for (0..3) |i| {
            for (0..3) |j| {
                const v = b[i][0] * a[0][j] + b[i][1] * a[1][j] + b[i][2] * a[2][j];
                out[i][j] = @floatCast(v);
            }
        }
        return out;
    }

    /// An unpremultiplied color of this space, in `to`.
    pub fn convert(self: ColorSpace, to: ColorSpace, rgb: [3]f32) [3]f32 {
        if (self == to) return rgb;
        return self.fromLinear(to, .{ decode(rgb[0]), decode(rgb[1]), decode(rgb[2]) });
    }

    /// The same for a color in linear light.
    fn fromLinear(self: ColorSpace, to: ColorSpace, l: [3]f32) [3]f32 {
        if (self == to) return .{ encode(l[0]), encode(l[1]), encode(l[2]) };
        const m = switch (self) {
            .srgb => comptime matrix(.srgb, .display_p3),
            .display_p3 => comptime matrix(.display_p3, .srgb),
        };
        var out: [3]f32 = undefined;
        for (&out, m) |*o, r| {
            o.* = encode(@mulAdd(f32, l[0], r[0], @mulAdd(f32, l[1], r[1], l[2] * r[2])));
        }
        return out;
    }
};

fn inverse(m: [3][3]f64) [3][3]f64 {
    const c = struct {
        fn c(n: [3][3]f64, i: usize, j: usize) f64 {
            const a = (i + 1) % 3;
            const b = (i + 2) % 3;
            const d = (j + 1) % 3;
            const e = (j + 2) % 3;
            return n[a][d] * n[b][e] - n[a][e] * n[b][d];
        }
    }.c;
    const det = m[0][0] * c(m, 0, 0) + m[0][1] * c(m, 0, 1) + m[0][2] * c(m, 0, 2);
    var out: [3][3]f64 = undefined;
    for (0..3) |i| {
        for (0..3) |j| out[i][j] = c(m, j, i) / det;
    }
    return out;
}

/// SkGradientBaseShader's Oklab, for gradients between CSS Color 4 colors.
pub fn srgbToOklab(c: [3]f32) [3]f32 {
    const r = decode(c[0]);
    const g = decode(c[1]);
    const b = decode(c[2]);
    const l = std.math.cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b);
    const m = std.math.cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b);
    const s = std.math.cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b);
    return .{
        0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
        1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
        0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s,
    };
}

/// The css_oklab_to_linear_srgb stage, and on to the canvas' space.
pub fn oklabTo(space: ColorSpace, c: [3]f32) [3]f32 {
    const l_ = @mulAdd(f32, 0.2158037573, c[2], @mulAdd(f32, 0.3963377774, c[1], c[0]));
    const m_ = @mulAdd(f32, -0.0638541728, c[2], @mulAdd(f32, -0.1055613458, c[1], c[0]));
    const s_ = @mulAdd(f32, -1.2914855480, c[2], @mulAdd(f32, -0.0894841775, c[1], c[0]));
    const l = l_ * l_ * l_;
    const m = m_ * m_ * m_;
    const s = s_ * s_ * s_;
    return ColorSpace.srgb.fromLinear(space, .{
        @mulAdd(f32, 0.2309699292, s, @mulAdd(f32, 4.0767416621, l, -3.3077115913 * m)),
        @mulAdd(f32, -0.3413193965, s, @mulAdd(f32, -1.2684380046, l, 2.6097574011 * m)),
        @mulAdd(f32, 1.7076147010, s, @mulAdd(f32, -0.0041960863, l, -0.7034186147 * m)),
    });
}

pub fn decode(v: f32) f32 {
    const x = @abs(v);
    const y = if (x < 0.04045) x * @as(f32, 1.0 / 12.92) else approxPow(@mulAdd(f32, x, 1.0 / 1.055, 0.055 / 1.055), 2.4);
    return std.math.copysign(y, v);
}

/// skcms_TransferFunction_invert of the above: exactly 1 at 1.
const encode_a: f32 = 1.1371189600487;
const encode_e: f32 = 1 - approxPow(encode_a, 1.0 / 2.4);

pub fn encode(v: f32) f32 {
    const x = @abs(v);
    const y = if (x < 0.0031308) x * 12.92 else approxPow(x * encode_a, 1.0 / 2.4) + encode_e;
    return std.math.copysign(y, v);
}

fn approxLog2(x: f32) f32 {
    const bits: u32 = @bitCast(x);
    const e = @as(f32, @floatFromInt(bits)) * (1.0 / 8388608.0);
    const m: f32 = @bitCast((bits & 0x007fffff) | 0x3f000000);
    return @mulAdd(f32, -m, 1.498030302, e - 124.225514990) - 1.725879990 / (0.3520887068 + m);
}

fn approxPow2(x: f32) f32 {
    const f = x - @floor(x);
    const a = @mulAdd(f32, -f, 1.490129070, x + 121.274057500) + 27.728023300 / (4.84252568 - f);
    const bits = std.math.clamp(a * 8388608.0, 0, 2139095040.0);
    return @bitCast(@as(u32, @intFromFloat(@round(bits))));
}

fn approxPow(x: f32, y: f32) f32 {
    if (x == 0 or x == 1) return x;
    return approxPow2(approxLog2(x) * y);
}

const testing = std.testing;
test "canvas.colorspace: there and back" {
    const p3 = ColorSpace.srgb.convert(.display_p3, .{ 1, 27.0 / 255.0, 127.0 / 255.0 });
    try testing.expectApproxEqAbs(234.0 / 255.0, p3[0], 0.003);
    try testing.expectApproxEqAbs(59.0 / 255.0, p3[1], 0.003);
    try testing.expectApproxEqAbs(127.0 / 255.0, p3[2], 0.003);
    const back = ColorSpace.display_p3.convert(.srgb, p3);
    try testing.expectApproxEqAbs(1, back[0], 0.002);
    try testing.expectApproxEqAbs(27.0 / 255.0, back[1], 0.002);
}
