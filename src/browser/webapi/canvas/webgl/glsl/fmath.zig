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

//! Deterministic f32 math for shaders: the transcendental functions are
//! computed here in f64 with plain arithmetic (never the platform's libm) and
//! rounded to f32, so every machine gets the same bits. The functions GPUs
//! derive from others (exp, log, pow, the hyperbolic ones) are derived the
//! same way, with f32 intermediates.

const std = @import("std");
const math = std.math;

const ln2: f64 = 0.693147180559945309417232121458176568;
const log2e: f64 = 1.442695040888963407359924681001892137;

// sin/cos: fdlibm's kernels on [-pi/4, pi/4].
const S1 = -1.66666666666666324348e-01;
const S2 = 8.33333333332248946124e-03;
const S3 = -1.98412698298579493134e-04;
const S4 = 2.75573137070700676789e-06;
const S5 = -2.50507602534068634195e-08;
const S6 = 1.58969099521155010221e-10;
const C1 = 4.16666666666666019037e-02;
const C2 = -1.38888888888741095749e-03;
const C3 = 2.48015872894767294178e-05;
const C4 = -2.75573143513906633035e-07;
const C5 = 2.08757232129817482790e-09;
const C6 = -1.13596475577881948265e-11;

fn ksin(y: f64) f64 {
    const z = y * y;
    return y + y * z * (S1 + z * (S2 + z * (S3 + z * (S4 + z * (S5 + z * S6)))));
}

fn kcos(y: f64) f64 {
    const z = y * y;
    return 1.0 - 0.5 * z + z * z * (C1 + z * (C2 + z * (C3 + z * (C4 + z * (C5 + z * C6)))));
}

const Reduced = struct { n: u2, y: f64 };

// x = n*pi/2 + y, |y| <= ~pi/4.
fn reduce(x: f64) Reduced {
    const invpio2 = 6.36619772367581382433e-01;
    const pio2_1 = 1.57079632673412561417e+00;
    const pio2_2 = 6.07710050630396597660e-11;
    const pio2_3 = 2.02226624871116645580e-21;
    var v = x;
    if (@abs(v) > 823549.0) {
        // Beyond where the three-part reduction is exact: reduce by 2*pi
        // first (less precise, still deterministic).
        const two_pi = 6.28318530717958647692;
        v = v - two_pi * @trunc(v / two_pi);
    }
    const f = @round(v * invpio2);
    const y = ((v - f * pio2_1) - f * pio2_2) - f * pio2_3;
    const n: i64 = @intFromFloat(f);
    return .{ .n = @truncate(@as(u64, @bitCast(n))), .y = y };
}

pub fn sin64(x: f64) f64 {
    if (!math.isFinite(x)) return math.nan(f64);
    const r = reduce(x);
    return switch (r.n) {
        0 => ksin(r.y),
        1 => kcos(r.y),
        2 => -ksin(r.y),
        3 => -kcos(r.y),
    };
}

pub fn cos64(x: f64) f64 {
    if (!math.isFinite(x)) return math.nan(f64);
    const r = reduce(x);
    return switch (r.n) {
        0 => kcos(r.y),
        1 => -ksin(r.y),
        2 => -kcos(r.y),
        3 => ksin(r.y),
    };
}

pub fn exp2_64(x: f64) f64 {
    if (math.isNan(x)) return x;
    if (x > 1024.0) return math.inf(f64);
    if (x < -1080.0) return 0;
    const k = @round(x);
    const t = (x - k) * ln2;
    // e^t, |t| <= 0.35: Taylor to t^14.
    var sum: f64 = 1.0;
    var term: f64 = 1.0;
    var i: f64 = 1.0;
    while (i <= 14.0) : (i += 1.0) {
        term = term * t / i;
        sum += term;
    }
    return math.ldexp(sum, @intFromFloat(k));
}

pub fn log2_64(x: f64) f64 {
    if (math.isNan(x) or x < 0) return math.nan(f64);
    if (x == 0) return -math.inf(f64);
    if (math.isInf(x)) return x;
    const fr = math.frexp(x);
    var m = fr.significand;
    var e: f64 = @floatFromInt(fr.exponent);
    if (m < 0.70710678118654752440) {
        m *= 2.0;
        e -= 1.0;
    }
    // ln(m) = 2*atanh(s), s = (m-1)/(m+1), |s| <= 0.1716.
    const s = (m - 1.0) / (m + 1.0);
    const s2 = s * s;
    var sum: f64 = 0;
    var p = s;
    var k: f64 = 1.0;
    while (k <= 27.0) : (k += 2.0) {
        sum += p / k;
        p *= s2;
    }
    return e + 2.0 * sum * log2e;
}

pub fn sin(x: f32) f32 {
    return @floatCast(sin64(x));
}

pub fn cos(x: f32) f32 {
    return @floatCast(cos64(x));
}

pub fn tan(x: f32) f32 {
    return @floatCast(sin64(x) / cos64(x));
}

pub fn asin(x: f32) f32 {
    return @floatCast(math.asin(@as(f64, x)));
}

pub fn acos(x: f32) f32 {
    return @floatCast(math.acos(@as(f64, x)));
}

pub fn atan(x: f32) f32 {
    return @floatCast(math.atan(@as(f64, x)));
}

pub fn atan2(y: f32, x: f32) f32 {
    return @floatCast(math.atan2(@as(f64, y), @as(f64, x)));
}

pub fn exp2(x: f32) f32 {
    return @floatCast(exp2_64(x));
}

pub fn log2(x: f32) f32 {
    return @floatCast(log2_64(x));
}

// What GPUs do: exp(x) = exp2(x * log2(e)), log(x) = log2(x) * ln(2).
pub fn exp(x: f32) f32 {
    return exp2(x * @as(f32, @floatCast(log2e)));
}

pub fn log(x: f32) f32 {
    return log2(x) * @as(f32, @floatCast(ln2));
}

pub fn pow(x: f32, y: f32) f32 {
    return exp2(y * log2(x));
}

pub fn sqrt(x: f32) f32 {
    return @sqrt(x);
}

pub fn inversesqrt(x: f32) f32 {
    return 1.0 / @sqrt(x);
}

pub fn sinh(x: f32) f32 {
    return 0.5 * (exp(x) - exp(-x));
}

pub fn cosh(x: f32) f32 {
    return 0.5 * (exp(x) + exp(-x));
}

pub fn tanh(x: f32) f32 {
    // Saturates instead of computing inf/inf.
    if (x > 10.0) return 1.0;
    if (x < -10.0) return -1.0;
    const a = exp(x);
    const b = exp(-x);
    return (a - b) / (a + b);
}

pub fn asinh(x: f32) f32 {
    const ax = @abs(x);
    const r = log(ax + sqrt(ax * ax + 1.0));
    return if (x < 0) -r else r;
}

pub fn acosh(x: f32) f32 {
    return log(x + sqrt(x * x - 1.0));
}

pub fn atanh(x: f32) f32 {
    return 0.5 * log((1.0 + x) / (1.0 - x));
}

pub fn roundEven(x: f32) f32 {
    const r = @round(x);
    if (@abs(x - @trunc(x)) == 0.5) {
        // A tie: @round went away from zero; take the even neighbour.
        const half = r * 0.5;
        if (half != @trunc(half)) return r - math.copysign(@as(f32, 1.0), x);
    }
    return r;
}

/// min/max as GPUs do them: a NaN operand loses.
pub fn fmin(a: f32, b: f32) f32 {
    if (math.isNan(a)) return b;
    if (math.isNan(b)) return a;
    return if (b < a) b else a;
}

pub fn fmax(a: f32, b: f32) f32 {
    if (math.isNan(a)) return b;
    if (math.isNan(b)) return a;
    return if (b > a) b else a;
}

/// float -> int as GPUs do it: truncation, saturating, NaN -> 0.
pub fn toI32(x: f32) i32 {
    if (math.isNan(x)) return 0;
    if (x >= 2147483647.0) return math.maxInt(i32);
    if (x <= -2147483648.0) return math.minInt(i32);
    return @intFromFloat(x);
}

pub fn toU32(x: f32) u32 {
    if (math.isNan(x) or x <= 0) return 0;
    if (x >= 4294967295.0) return math.maxInt(u32);
    return @intFromFloat(x);
}

test "fmath: accuracy" {
    const testing = std.testing;
    for ([_]f32{ 0, 0.5, 1, 2, 3, -1, 10, 100, 1000.25, 43758.5453, 1e5, 3.14159, 7e5 }) |x| {
        try testing.expectEqual(@as(f32, @floatCast(@sin(@as(f64, x)))), sin(x));
        try testing.expectEqual(@as(f32, @floatCast(@cos(@as(f64, x)))), cos(x));
    }
    try testing.expectEqual(@as(f32, 0.84147096), sin(1.0));
    try testing.expectEqual(@as(f32, 0.5403023), cos(1.0));
    try testing.expectEqual(@as(f32, 8.0), exp2(3.0));
    try testing.expectEqual(@as(f32, 3.0), log2(8.0));
    try testing.expectEqual(@as(f32, 0.5), exp2(-1.0));
    try testing.expectEqual(@as(f32, 2.0), roundEven(2.5));
    try testing.expectEqual(@as(f32, 4.0), roundEven(3.5));
    try testing.expectEqual(@as(f32, -2.0), roundEven(-2.5));
    for ([_]f32{ 0.1, 0.7, 1.5, 3.0, 17.0, 1e-3, 123456.0 }) |x| {
        const want: f32 = @floatCast(@log2(@as(f64, x)));
        try testing.expectApproxEqRel(want, log2(x), 1e-7);
        const want2: f32 = @floatCast(@exp2(@as(f64, x) / 10));
        try testing.expectApproxEqRel(want2, exp2(x / 10), 1e-7);
    }
}
