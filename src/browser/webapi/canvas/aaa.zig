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

//! Skia's analytic anti-aliasing, the scan converter Chrome's software
//! canvas fills every antialiased path with (SkScan::AAAFillPath in
//! SkScan_AAAPath.cpp), and the edges it walks (SkAnalyticEdge, the edge
//! builder, SkEdgeClipper and SkLineClipper). It is ported operation by
//! operation, in Skia's 16.16 fixed point, so that both the coverage and
//! the order it reaches the blitter in match Chrome's: Skia sometimes
//! blits a pixel twice, and the result depends on that order.
//!
//! Integer overflow wraps here, as it does in Chrome's build.

const std = @import("std");

const skgeom = @import("skgeom.zig");

const Allocator = std.mem.Allocator;
const Point = skgeom.Point;
const Rect = skgeom.Rect;

pub const FillType = enum { winding, even_odd };

pub const IRect = struct {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,

    pub fn width(r: IRect) i32 {
        return r.right -% r.left;
    }

    pub fn height(r: IRect) i32 {
        return r.bottom -% r.top;
    }

    /// SkIRect::isEmpty, with the size computed in 64 bits.
    pub fn isEmpty(r: IRect) bool {
        const w = @as(i64, r.right) - r.left;
        const h = @as(i64, r.bottom) - r.top;
        return w <= 0 or h <= 0 or w > std.math.maxInt(i32) or h > std.math.maxInt(i32);
    }

    pub fn intersect(a: IRect, b: IRect) ?IRect {
        const r: IRect = .{
            .left = @max(a.left, b.left),
            .top = @max(a.top, b.top),
            .right = @min(a.right, b.right),
            .bottom = @min(a.bottom, b.bottom),
        };
        if (r.left >= r.right or r.top >= r.bottom) return null;
        return r;
    }

    pub fn contains(a: IRect, b: IRect) bool {
        return !b.isEmpty() and !a.isEmpty() and a.left <= b.left and a.top <= b.top and a.right >= b.right and a.bottom >= b.bottom;
    }
};

// Fixed point (SkFixed.h, SkFDot6.h).

const fixed1: i32 = 1 << 16;
const fixed_half: i32 = 1 << 15;
const max_s32: i32 = std.math.maxInt(i32);
const min_s32: i32 = -max_s32;

fn leftShift(v: i32, s: anytype) i32 {
    return @bitCast(@as(u32, @bitCast(v)) << @intCast(s));
}

fn shr(v: i32, s: anytype) i32 {
    return v >> @intCast(s);
}

fn abs32(v: i32) i32 {
    return if (v < 0) 0 -% v else v;
}

fn intToFixed(n: i32) i32 {
    return leftShift(n, 16);
}

fn fixedFloorToInt(x: i32) i32 {
    return x >> 16;
}

fn fixedCeilToInt(x: i32) i32 {
    return (x +% (fixed1 - 1)) >> 16;
}

fn fixedRoundToInt(x: i32) i32 {
    return (x +% fixed_half) >> 16;
}

fn fixedFloorToFixed(x: i32) i32 {
    return @bitCast(@as(u32, @bitCast(x)) & 0xFFFF0000);
}

fn fixedCeilToFixed(x: i32) i32 {
    return @bitCast(@as(u32, @bitCast(x +% (fixed1 - 1))) & 0xFFFF0000);
}

fn fixedRoundToFixed(x: i32) i32 {
    return @bitCast(@as(u32, @bitCast(x +% fixed_half)) & 0xFFFF0000);
}

fn fixedMul(a: i32, b: i32) i32 {
    return @truncate((@as(i64, a) * b) >> 16);
}

fn fixedDiv(numer: i32, denom: i32) i32 {
    const q = @divTrunc(@as(i64, numer) << 16, denom);
    return @intCast(std.math.clamp(q, min_s32, max_s32));
}

fn satAdd(a: i32, b: i32) i32 {
    return @intCast(std.math.clamp(@as(i64, a) + b, std.math.minInt(i32), max_s32));
}

fn satSub(a: i32, b: i32) i32 {
    return @intCast(std.math.clamp(@as(i64, a) - b, std.math.minInt(i32), max_s32));
}

fn fdot6ToFixed(x: i32) i32 {
    return leftShift(x, 10);
}

fn fixedToFDot6(x: i32) i32 {
    return x >> 10;
}

fn fdot6Round(x: i32) i32 {
    return (x +% 32) >> 6;
}

fn fdot6Div(a: i32, b: i32) i32 {
    if (a >= std.math.minInt(i16) and a <= std.math.maxInt(i16)) {
        return @divTrunc(leftShift(a, 16), b);
    }
    return fixedDiv(a, b);
}

/// A float to int the way x86's truncating conversion does it, out of
/// range giving INT_MIN.
fn floatToInt(f: f32) i32 {
    if (!(f >= -2147483648.0 and f < 2147483648.0)) return std.math.minInt(i32);
    return @intFromFloat(f);
}

/// SkScalarToFDot6.
fn scalarToFDot6(x: f32) i32 {
    return floatToInt(x * 64);
}

// Edges (SkAnalyticEdge.cpp).

const default_accuracy = 2;

/// SkAnalyticEdge::SnapY: to a quarter pixel.
fn snapY(y: i32) i32 {
    const u: u32 = @bitCast(y);
    return @bitCast(((u +% (@as(u32, 1) << 13)) >> 14) << 14);
}

const inverse_table = [1025]i32{
    -4096,    -4100,    -4104,    -4108,    -4112,   -4116,   -4120,   -4124,   -4128,   -4132,
    -4136,    -4140,    -4144,    -4148,    -4152,   -4156,   -4161,   -4165,   -4169,   -4173,
    -4177,    -4181,    -4185,    -4190,    -4194,   -4198,   -4202,   -4206,   -4211,   -4215,
    -4219,    -4223,    -4228,    -4232,    -4236,   -4240,   -4245,   -4249,   -4253,   -4258,
    -4262,    -4266,    -4271,    -4275,    -4279,   -4284,   -4288,   -4293,   -4297,   -4301,
    -4306,    -4310,    -4315,    -4319,    -4324,   -4328,   -4332,   -4337,   -4341,   -4346,
    -4350,    -4355,    -4359,    -4364,    -4369,   -4373,   -4378,   -4382,   -4387,   -4391,
    -4396,    -4401,    -4405,    -4410,    -4415,   -4419,   -4424,   -4429,   -4433,   -4438,
    -4443,    -4447,    -4452,    -4457,    -4462,   -4466,   -4471,   -4476,   -4481,   -4485,
    -4490,    -4495,    -4500,    -4505,    -4510,   -4514,   -4519,   -4524,   -4529,   -4534,
    -4539,    -4544,    -4549,    -4554,    -4559,   -4563,   -4568,   -4573,   -4578,   -4583,
    -4588,    -4593,    -4599,    -4604,    -4609,   -4614,   -4619,   -4624,   -4629,   -4634,
    -4639,    -4644,    -4650,    -4655,    -4660,   -4665,   -4670,   -4675,   -4681,   -4686,
    -4691,    -4696,    -4702,    -4707,    -4712,   -4718,   -4723,   -4728,   -4733,   -4739,
    -4744,    -4750,    -4755,    -4760,    -4766,   -4771,   -4777,   -4782,   -4788,   -4793,
    -4798,    -4804,    -4809,    -4815,    -4821,   -4826,   -4832,   -4837,   -4843,   -4848,
    -4854,    -4860,    -4865,    -4871,    -4877,   -4882,   -4888,   -4894,   -4899,   -4905,
    -4911,    -4917,    -4922,    -4928,    -4934,   -4940,   -4946,   -4951,   -4957,   -4963,
    -4969,    -4975,    -4981,    -4987,    -4993,   -4999,   -5005,   -5011,   -5017,   -5023,
    -5029,    -5035,    -5041,    -5047,    -5053,   -5059,   -5065,   -5071,   -5077,   -5084,
    -5090,    -5096,    -5102,    -5108,    -5115,   -5121,   -5127,   -5133,   -5140,   -5146,
    -5152,    -5159,    -5165,    -5171,    -5178,   -5184,   -5190,   -5197,   -5203,   -5210,
    -5216,    -5223,    -5229,    -5236,    -5242,   -5249,   -5256,   -5262,   -5269,   -5275,
    -5282,    -5289,    -5295,    -5302,    -5309,   -5315,   -5322,   -5329,   -5336,   -5343,
    -5349,    -5356,    -5363,    -5370,    -5377,   -5384,   -5391,   -5398,   -5405,   -5412,
    -5418,    -5426,    -5433,    -5440,    -5447,   -5454,   -5461,   -5468,   -5475,   -5482,
    -5489,    -5497,    -5504,    -5511,    -5518,   -5526,   -5533,   -5540,   -5548,   -5555,
    -5562,    -5570,    -5577,    -5584,    -5592,   -5599,   -5607,   -5614,   -5622,   -5629,
    -5637,    -5645,    -5652,    -5660,    -5667,   -5675,   -5683,   -5691,   -5698,   -5706,
    -5714,    -5722,    -5729,    -5737,    -5745,   -5753,   -5761,   -5769,   -5777,   -5785,
    -5793,    -5801,    -5809,    -5817,    -5825,   -5833,   -5841,   -5849,   -5857,   -5866,
    -5874,    -5882,    -5890,    -5899,    -5907,   -5915,   -5924,   -5932,   -5940,   -5949,
    -5957,    -5966,    -5974,    -5983,    -5991,   -6000,   -6009,   -6017,   -6026,   -6034,
    -6043,    -6052,    -6061,    -6069,    -6078,   -6087,   -6096,   -6105,   -6114,   -6123,
    -6132,    -6141,    -6150,    -6159,    -6168,   -6177,   -6186,   -6195,   -6204,   -6213,
    -6223,    -6232,    -6241,    -6250,    -6260,   -6269,   -6278,   -6288,   -6297,   -6307,
    -6316,    -6326,    -6335,    -6345,    -6355,   -6364,   -6374,   -6384,   -6393,   -6403,
    -6413,    -6423,    -6432,    -6442,    -6452,   -6462,   -6472,   -6482,   -6492,   -6502,
    -6512,    -6523,    -6533,    -6543,    -6553,   -6563,   -6574,   -6584,   -6594,   -6605,
    -6615,    -6626,    -6636,    -6647,    -6657,   -6668,   -6678,   -6689,   -6700,   -6710,
    -6721,    -6732,    -6743,    -6754,    -6765,   -6775,   -6786,   -6797,   -6808,   -6820,
    -6831,    -6842,    -6853,    -6864,    -6875,   -6887,   -6898,   -6909,   -6921,   -6932,
    -6944,    -6955,    -6967,    -6978,    -6990,   -7002,   -7013,   -7025,   -7037,   -7049,
    -7061,    -7073,    -7084,    -7096,    -7108,   -7121,   -7133,   -7145,   -7157,   -7169,
    -7182,    -7194,    -7206,    -7219,    -7231,   -7244,   -7256,   -7269,   -7281,   -7294,
    -7307,    -7319,    -7332,    -7345,    -7358,   -7371,   -7384,   -7397,   -7410,   -7423,
    -7436,    -7449,    -7463,    -7476,    -7489,   -7503,   -7516,   -7530,   -7543,   -7557,
    -7570,    -7584,    -7598,    -7612,    -7626,   -7639,   -7653,   -7667,   -7681,   -7695,
    -7710,    -7724,    -7738,    -7752,    -7767,   -7781,   -7796,   -7810,   -7825,   -7839,
    -7854,    -7869,    -7884,    -7898,    -7913,   -7928,   -7943,   -7958,   -7973,   -7989,
    -8004,    -8019,    -8035,    -8050,    -8065,   -8081,   -8097,   -8112,   -8128,   -8144,
    -8160,    -8176,    -8192,    -8208,    -8224,   -8240,   -8256,   -8272,   -8289,   -8305,
    -8322,    -8338,    -8355,    -8371,    -8388,   -8405,   -8422,   -8439,   -8456,   -8473,
    -8490,    -8507,    -8525,    -8542,    -8559,   -8577,   -8594,   -8612,   -8630,   -8648,
    -8665,    -8683,    -8701,    -8719,    -8738,   -8756,   -8774,   -8793,   -8811,   -8830,
    -8848,    -8867,    -8886,    -8905,    -8924,   -8943,   -8962,   -8981,   -9000,   -9020,
    -9039,    -9058,    -9078,    -9098,    -9118,   -9137,   -9157,   -9177,   -9198,   -9218,
    -9238,    -9258,    -9279,    -9300,    -9320,   -9341,   -9362,   -9383,   -9404,   -9425,
    -9446,    -9467,    -9489,    -9510,    -9532,   -9554,   -9576,   -9597,   -9619,   -9642,
    -9664,    -9686,    -9709,    -9731,    -9754,   -9776,   -9799,   -9822,   -9845,   -9868,
    -9892,    -9915,    -9939,    -9962,    -9986,   -10010,  -10034,  -10058,  -10082,  -10106,
    -10131,   -10155,   -10180,   -10205,   -10230,  -10255,  -10280,  -10305,  -10330,  -10356,
    -10381,   -10407,   -10433,   -10459,   -10485,  -10512,  -10538,  -10564,  -10591,  -10618,
    -10645,   -10672,   -10699,   -10727,   -10754,  -10782,  -10810,  -10837,  -10866,  -10894,
    -10922,   -10951,   -10979,   -11008,   -11037,  -11066,  -11096,  -11125,  -11155,  -11184,
    -11214,   -11244,   -11275,   -11305,   -11335,  -11366,  -11397,  -11428,  -11459,  -11491,
    -11522,   -11554,   -11586,   -11618,   -11650,  -11683,  -11715,  -11748,  -11781,  -11814,
    -11848,   -11881,   -11915,   -11949,   -11983,  -12018,  -12052,  -12087,  -12122,  -12157,
    -12192,   -12228,   -12264,   -12300,   -12336,  -12372,  -12409,  -12446,  -12483,  -12520,
    -12557,   -12595,   -12633,   -12671,   -12710,  -12748,  -12787,  -12826,  -12865,  -12905,
    -12945,   -12985,   -13025,   -13066,   -13107,  -13148,  -13189,  -13231,  -13273,  -13315,
    -13357,   -13400,   -13443,   -13486,   -13530,  -13573,  -13617,  -13662,  -13706,  -13751,
    -13797,   -13842,   -13888,   -13934,   -13981,  -14027,  -14074,  -14122,  -14169,  -14217,
    -14266,   -14315,   -14364,   -14413,   -14463,  -14513,  -14563,  -14614,  -14665,  -14716,
    -14768,   -14820,   -14873,   -14926,   -14979,  -15033,  -15087,  -15141,  -15196,  -15252,
    -15307,   -15363,   -15420,   -15477,   -15534,  -15592,  -15650,  -15709,  -15768,  -15827,
    -15887,   -15947,   -16008,   -16070,   -16131,  -16194,  -16256,  -16320,  -16384,  -16448,
    -16513,   -16578,   -16644,   -16710,   -16777,  -16844,  -16912,  -16980,  -17050,  -17119,
    -17189,   -17260,   -17331,   -17403,   -17476,  -17549,  -17623,  -17697,  -17772,  -17848,
    -17924,   -18001,   -18078,   -18157,   -18236,  -18315,  -18396,  -18477,  -18558,  -18641,
    -18724,   -18808,   -18893,   -18978,   -19065,  -19152,  -19239,  -19328,  -19418,  -19508,
    -19599,   -19691,   -19784,   -19878,   -19972,  -20068,  -20164,  -20262,  -20360,  -20460,
    -20560,   -20661,   -20763,   -20867,   -20971,  -21076,  -21183,  -21290,  -21399,  -21509,
    -21620,   -21732,   -21845,   -21959,   -22075,  -22192,  -22310,  -22429,  -22550,  -22671,
    -22795,   -22919,   -23045,   -23172,   -23301,  -23431,  -23563,  -23696,  -23831,  -23967,
    -24105,   -24244,   -24385,   -24528,   -24672,  -24818,  -24966,  -25115,  -25266,  -25420,
    -25575,   -25731,   -25890,   -26051,   -26214,  -26379,  -26546,  -26715,  -26886,  -27060,
    -27235,   -27413,   -27594,   -27776,   -27962,  -28149,  -28339,  -28532,  -28728,  -28926,
    -29127,   -29330,   -29537,   -29746,   -29959,  -30174,  -30393,  -30615,  -30840,  -31068,
    -31300,   -31536,   -31775,   -32017,   -32263,  -32513,  -32768,  -33026,  -33288,  -33554,
    -33825,   -34100,   -34379,   -34663,   -34952,  -35246,  -35544,  -35848,  -36157,  -36472,
    -36792,   -37117,   -37449,   -37786,   -38130,  -38479,  -38836,  -39199,  -39568,  -39945,
    -40329,   -40721,   -41120,   -41527,   -41943,  -42366,  -42799,  -43240,  -43690,  -44150,
    -44620,   -45100,   -45590,   -46091,   -46603,  -47127,  -47662,  -48210,  -48770,  -49344,
    -49932,   -50533,   -51150,   -51781,   -52428,  -53092,  -53773,  -54471,  -55188,  -55924,
    -56679,   -57456,   -58254,   -59074,   -59918,  -60787,  -61680,  -62601,  -63550,  -64527,
    -65536,   -66576,   -67650,   -68759,   -69905,  -71089,  -72315,  -73584,  -74898,  -76260,
    -77672,   -79137,   -80659,   -82241,   -83886,  -85598,  -87381,  -89240,  -91180,  -93206,
    -95325,   -97541,   -99864,   -102300,  -104857, -107546, -110376, -113359, -116508, -119837,
    -123361,  -127100,  -131072,  -135300,  -139810, -144631, -149796, -155344, -161319, -167772,
    -174762,  -182361,  -190650,  -199728,  -209715, -220752, -233016, -246723, -262144, -279620,
    -299593,  -322638,  -349525,  -381300,  -419430, -466033, -524288, -599186, -699050, -838860,
    -1048576, -1398101, -2097152, -4194304, 0,
};

fn quickInverse(x: i32) i32 {
    if (x > 0) return -inverse_table[@intCast(1024 - x)];
    return inverse_table[@intCast(1024 + x)];
}

fn quickDiv(a: i32, b: i32) i32 {
    const abs_a = abs32(a);
    const abs_b = abs32(b);
    if (abs_b >= 8 and abs_b < 1024 and abs_a < 4096) {
        return (a *% quickInverse(b)) >> 6;
    }
    return fdot6Div(a, b);
}

fn cheapDistance(dx_: i32, dy_: i32) i32 {
    var dx = abs32(dx_);
    const dy = abs32(dy_);
    if (dx > dy) {
        dx += dy >> 1;
    } else {
        dx = dy + (dx >> 1);
    }
    return dx;
}

fn diffToShift(dx: i32, dy: i32, shift_aa: u5) i32 {
    var dist = cheapDistance(dx, dy);
    dist = (dist +% leftShift(1, 2 + shift_aa)) >> (3 + shift_aa);
    return (32 - @as(i32, @clz(@as(u32, @bitCast(dist))))) >> 1;
}

const max_coeff_shift = 6;

const EdgeType = enum { line, quad, cubic };

const Edge = struct {
    next: ?*Edge = null,
    prev: ?*Edge = null,
    x: i32 = 0,
    dx: i32 = 0,
    upper_x: i32 = 0,
    y: i32 = 0,
    upper_y: i32 = 0,
    lower_y: i32 = 0,
    dy: i32 = 0,
    edge_type: EdgeType = .line,
    curve_count: i8 = 0,
    curve_shift: u8 = 0,
    winding: i8 = 1,

    // SkAnalyticQuadraticEdge
    qx: i32 = 0,
    qy: i32 = 0,
    qdx: i32 = 0,
    qdy: i32 = 0,
    qddx: i32 = 0,
    qddy: i32 = 0,
    qlast_x: i32 = 0,
    qlast_y: i32 = 0,
    snapped_x: i32 = 0,
    snapped_y: i32 = 0,

    // SkAnalyticCubicEdge
    cx: i32 = 0,
    cy: i32 = 0,
    cdx: i32 = 0,
    cdy: i32 = 0,
    cddx: i32 = 0,
    cddy: i32 = 0,
    cdddx: i32 = 0,
    cdddy: i32 = 0,
    clast_x: i32 = 0,
    clast_y: i32 = 0,
    c_snapped_y: i32 = 0,
    to_fixed_shift: u8 = 0,

    fn goY(e: *Edge, y: i32) void {
        if (y == e.y +% fixed1) {
            e.x +%= e.dx;
            e.y = y;
        } else if (y != e.y) {
            e.x = e.upper_x +% fixedMul(e.dx, y -% e.upper_y);
            e.y = y;
        }
    }

    fn goYShift(e: *Edge, y: i32, y_shift: u5) void {
        e.y = y;
        e.x +%= e.dx >> y_shift;
    }

    fn setLine(e: *Edge, p0: Point, p1: Point) bool {
        var x0 = fdot6ToFixed(scalarToFDot6(p0.x * 4)) >> default_accuracy;
        var y0 = snapY(fdot6ToFixed(scalarToFDot6(p0.y * 4)) >> default_accuracy);
        var x1 = fdot6ToFixed(scalarToFDot6(p1.x * 4)) >> default_accuracy;
        var y1 = snapY(fdot6ToFixed(scalarToFDot6(p1.y * 4)) >> default_accuracy);
        var winding: i8 = 1;
        if (y0 > y1) {
            std.mem.swap(i32, &x0, &x1);
            std.mem.swap(i32, &y0, &y1);
            winding = -1;
        }
        const dy = fixedToFDot6(y1 -% y0);
        if (dy == 0) return false;
        const dx = fixedToFDot6(x1 -% x0);
        const slope = quickDiv(dx, dy);
        const abs_slope = abs32(slope);
        e.x = x0;
        e.dx = slope;
        e.upper_x = x0;
        e.y = y0;
        e.upper_y = y0;
        e.lower_y = y1;
        e.dy = if (dx == 0 or slope == 0) max_s32 else if (abs_slope < 1024) quickInverse(abs_slope) else abs32(quickDiv(dy, dx));
        e.edge_type = .line;
        e.curve_count = 0;
        e.winding = winding;
        e.curve_shift = 0;
        return true;
    }

    fn updateLine(e: *Edge, x0_: i32, y0_: i32, x1_: i32, y1_: i32, slope: i32) bool {
        var x0 = x0_;
        var y0 = y0_;
        var x1 = x1_;
        var y1 = y1_;
        if (y0 > y1) {
            std.mem.swap(i32, &x0, &x1);
            std.mem.swap(i32, &y0, &y1);
            e.winding = -e.winding;
        }
        const dx = fixedToFDot6(x1 -% x0);
        const dy = fixedToFDot6(y1 -% y0);
        if (dy == 0) return false;
        const abs_slope = abs32(fixedToFDot6(slope));
        e.x = x0;
        e.dx = slope;
        e.upper_x = x0;
        e.y = y0;
        e.upper_y = y0;
        e.lower_y = y1;
        e.dy = if (dx == 0 or slope == 0) max_s32 else if (abs_slope < 1024) quickInverse(abs_slope) else abs32(quickDiv(dy, dx));
        return true;
    }

    fn update(e: *Edge) bool {
        if (e.curve_count < 0) return e.updateCubic();
        if (e.curve_count > 0) return e.updateQuadratic();
        return false;
    }

    fn setQuadratic(e: *Edge, pts: [3]Point) bool {
        var x0 = floatToInt(pts[0].x * 256);
        var y0 = floatToInt(pts[0].y * 256);
        const x1 = floatToInt(pts[1].x * 256);
        const y1 = floatToInt(pts[1].y * 256);
        var x2 = floatToInt(pts[2].x * 256);
        var y2 = floatToInt(pts[2].y * 256);
        var winding: i8 = 1;
        if (y0 > y2) {
            std.mem.swap(i32, &x0, &x2);
            std.mem.swap(i32, &y0, &y2);
            winding = -1;
        }
        if (fdot6Round(y0) == fdot6Round(y2)) return false;

        var shift: i32 = blk: {
            const dx = (leftShift(x1, 1) -% x0 -% x2) >> 2;
            const dy = (leftShift(y1, 1) -% y0 -% y2) >> 2;
            break :blk diffToShift(dx, dy, 2);
        };
        if (shift == 0) {
            shift = 1;
        } else if (shift > max_coeff_shift) {
            shift = max_coeff_shift;
        }
        e.winding = winding;
        e.edge_type = .quad;
        e.curve_count = @intCast(leftShift(1, shift));
        e.curve_shift = @intCast(shift - 1);

        var a = leftShift(x0 -% x1 -% x1 +% x2, 9);
        var b = fdot6ToFixed(x1 -% x0);
        e.qx = fdot6ToFixed(x0);
        e.qdx = b +% shr(a, shift);
        e.qddx = shr(a, shift - 1);

        a = leftShift(y0 -% y1 -% y1 +% y2, 9);
        b = fdot6ToFixed(y1 -% y0);
        e.qy = fdot6ToFixed(y0);
        e.qdy = b +% shr(a, shift);
        e.qddy = shr(a, shift - 1);

        e.qlast_x = fdot6ToFixed(x2);
        e.qlast_y = fdot6ToFixed(y2);

        e.qx >>= default_accuracy;
        e.qy >>= default_accuracy;
        e.qdx >>= default_accuracy;
        e.qdy >>= default_accuracy;
        e.qddx >>= default_accuracy;
        e.qddy >>= default_accuracy;
        e.qlast_x >>= default_accuracy;
        e.qlast_y >>= default_accuracy;
        e.qy = snapY(e.qy);
        e.qlast_y = snapY(e.qlast_y);
        e.snapped_x = e.qx;
        e.snapped_y = e.qy;
        return e.updateQuadratic();
    }

    fn updateQuadratic(e: *Edge) bool {
        var success = false;
        var count: i32 = e.curve_count;
        var oldx = e.qx;
        var oldy = e.qy;
        var dx = e.qdx;
        var dy = e.qdy;
        var newx: i32 = undefined;
        var newy: i32 = undefined;
        var new_snapped_x: i32 = undefined;
        var new_snapped_y: i32 = undefined;
        const shift: u5 = @intCast(e.curve_shift);
        while (true) {
            var slope: i32 = undefined;
            count -= 1;
            if (count > 0) {
                newx = oldx +% (dx >> shift);
                newy = oldy +% (dy >> shift);
                if (abs32(dy >> shift) >= fixed1 * 2 and (@as(i64, abs32(dy)) << 6) > abs32(dx)) {
                    const diff_y = fixedToFDot6(newy -% e.snapped_y);
                    slope = if (diff_y != 0) quickDiv(fixedToFDot6(newx -% e.snapped_x), diff_y) else max_s32;
                    new_snapped_y = @min(e.qlast_y, fixedRoundToFixed(newy));
                    new_snapped_x = newx -% fixedMul(slope, newy -% new_snapped_y);
                } else {
                    new_snapped_y = @min(e.qlast_y, snapY(newy));
                    new_snapped_x = newx;
                    const diff_y = fixedToFDot6(new_snapped_y -% e.snapped_y);
                    slope = if (diff_y != 0) quickDiv(fixedToFDot6(newx -% e.snapped_x), diff_y) else max_s32;
                }
                dx +%= e.qddx;
                dy +%= e.qddy;
            } else {
                newx = e.qlast_x;
                newy = e.qlast_y;
                new_snapped_y = newy;
                new_snapped_x = newx;
                const diff_y = fixedToFDot6(newy -% e.snapped_y);
                slope = if (diff_y != 0) quickDiv(fixedToFDot6(newx -% e.snapped_x), diff_y) else max_s32;
            }
            if (slope < max_s32) {
                success = e.updateLine(e.snapped_x, e.snapped_y, new_snapped_x, new_snapped_y, slope);
            }
            oldx = newx;
            oldy = newy;
            if (!(count > 0 and !success)) break;
        }
        e.qx = newx;
        e.qy = newy;
        e.qdx = dx;
        e.qdy = dy;
        e.snapped_x = new_snapped_x;
        e.snapped_y = new_snapped_y;
        e.curve_count = @intCast(count);
        return success;
    }

    fn keepContinuousQuad(e: *Edge) void {
        e.snapped_x = e.x;
        e.snapped_y = e.y;
    }

    fn setCubic(e: *Edge, pts: [4]Point) bool {
        var x0 = floatToInt(pts[0].x * 256);
        var y0 = floatToInt(pts[0].y * 256);
        var x1 = floatToInt(pts[1].x * 256);
        var y1 = floatToInt(pts[1].y * 256);
        var x2 = floatToInt(pts[2].x * 256);
        var y2 = floatToInt(pts[2].y * 256);
        var x3 = floatToInt(pts[3].x * 256);
        var y3 = floatToInt(pts[3].y * 256);
        var winding: i8 = 1;
        if (y0 > y3) {
            std.mem.swap(i32, &x0, &x3);
            std.mem.swap(i32, &x1, &x2);
            std.mem.swap(i32, &y0, &y3);
            std.mem.swap(i32, &y1, &y2);
            winding = -1;
        }
        if (fdot6Round(y0) == fdot6Round(y3)) return false;

        var shift: i32 = blk: {
            const dx = cubicDeltaFromLine(x0, x1, x2, x3);
            const dy = cubicDeltaFromLine(y0, y1, y2, y3);
            break :blk diffToShift(dx, dy, 2) + 1;
        };
        if (shift > max_coeff_shift) shift = max_coeff_shift;
        var up_shift: i32 = 6;
        var down_shift = shift + up_shift - 10;
        if (down_shift < 0) {
            down_shift = 0;
            up_shift = 10 - shift;
        }
        e.winding = winding;
        e.edge_type = .cubic;
        e.curve_count = @intCast(leftShift(-1, shift));
        e.curve_shift = @intCast(shift);
        e.to_fixed_shift = @intCast(down_shift);

        var b = leftShift(3 *% (x1 -% x0), up_shift);
        var c = leftShift(3 *% (x0 -% x1 -% x1 +% x2), up_shift);
        var d = leftShift(x3 +% 3 *% (x1 -% x2) -% x0, up_shift);
        e.cx = fdot6ToFixed(x0);
        e.cdx = b +% shr(c, shift) +% shr(d, 2 * shift);
        e.cddx = @truncate(2 * @as(i64, c) + ((3 * @as(i64, d)) >> @intCast(shift - 1)));
        e.cdddx = @truncate((3 * @as(i64, d)) >> @intCast(shift - 1));

        b = leftShift(3 *% (y1 -% y0), up_shift);
        c = leftShift(3 *% (y0 -% y1 -% y1 +% y2), up_shift);
        d = leftShift(y3 +% 3 *% (y1 -% y2) -% y0, up_shift);
        e.cy = fdot6ToFixed(y0);
        e.cdy = b +% shr(c, shift) +% shr(d, 2 * shift);
        e.cddy = @truncate(2 * @as(i64, c) + ((3 * @as(i64, d)) >> @intCast(shift - 1)));
        e.cdddy = @truncate((3 * @as(i64, d)) >> @intCast(shift - 1));

        e.clast_x = fdot6ToFixed(x3);
        e.clast_y = fdot6ToFixed(y3);

        e.cx >>= default_accuracy;
        e.cy >>= default_accuracy;
        e.cdx >>= default_accuracy;
        e.cdy >>= default_accuracy;
        e.cddx >>= default_accuracy;
        e.cddy >>= default_accuracy;
        e.cdddx >>= default_accuracy;
        e.cdddy >>= default_accuracy;
        e.clast_x >>= default_accuracy;
        e.clast_y >>= default_accuracy;
        e.cy = snapY(e.cy);
        e.c_snapped_y = e.cy;
        e.clast_y = snapY(e.clast_y);
        return e.updateCubic();
    }

    fn updateCubic(e: *Edge) bool {
        var success = false;
        var count: i32 = e.curve_count;
        var oldx = e.cx;
        var oldy = e.cy;
        var newx: i32 = undefined;
        var newy: i32 = undefined;
        const ddshift: u5 = @intCast(e.curve_shift);
        const dshift: u5 = @intCast(e.to_fixed_shift);
        while (true) {
            count += 1;
            if (count < 0) {
                newx = oldx +% (e.cdx >> dshift);
                e.cdx +%= e.cddx >> ddshift;
                e.cddx +%= e.cdddx;
                newy = oldy +% (e.cdy >> dshift);
                e.cdy +%= e.cddy >> ddshift;
                e.cddy +%= e.cdddy;
            } else {
                newx = e.clast_x;
                newy = e.clast_y;
            }
            if (newy < oldy) newy = oldy;
            var new_snapped_y = snapY(newy);
            if (e.clast_y < new_snapped_y) {
                new_snapped_y = e.clast_y;
                count = 0;
            }
            const slope = if (fixedToFDot6(new_snapped_y -% e.c_snapped_y) == 0)
                max_s32
            else
                fdot6Div(fixedToFDot6(newx -% oldx), fixedToFDot6(new_snapped_y -% e.c_snapped_y));
            success = e.updateLine(oldx, e.c_snapped_y, newx, new_snapped_y, slope);
            oldx = newx;
            oldy = newy;
            e.c_snapped_y = new_snapped_y;
            if (!(count < 0 and !success)) break;
        }
        e.cx = newx;
        e.cy = newy;
        e.curve_count = @intCast(count);
        return success;
    }

    fn keepContinuousCubic(e: *Edge) void {
        e.cx = e.x;
        e.c_snapped_y = e.y;
    }
};

fn cubicDeltaFromLine(a: i32, b: i32, c: i32, d: i32) i32 {
    const one_third = ((a *% 8 -% b *% 15 +% 6 *% c +% d) *% 19) >> 9;
    const two_third = ((a +% 6 *% b -% c *% 15 +% d *% 8) *% 19) >> 9;
    return @max(abs32(one_third), abs32(two_third));
}

// Building the edge list (SkEdgeBuilder.cpp, SkEdgeClipper.cpp,
// SkLineClipper.cpp).

const Segment = struct {
    verb: skgeom.Verb,
    pts: [4]Point,
    w: f32 = 1,
};

/// SkPathEdgeIter: a path's segments, with a closing line for each contour
/// that needs one.
const EdgeIter = struct {
    path: skgeom.Path,
    vi: usize = 0,
    pi: usize = 0,
    wi: usize = 0,
    move_pt: Point = .{ .x = 0, .y = 0 },
    needs_close: bool = false,

    fn closeLine(self: *EdgeIter) Segment {
        self.needs_close = false;
        return .{ .verb = .line, .pts = .{ self.path.points[self.pi - 1], self.move_pt, undefined, undefined } };
    }

    fn next(self: *EdgeIter) ?Segment {
        while (true) {
            if (self.vi == self.path.verbs.len) {
                return if (self.needs_close) self.closeLine() else null;
            }
            const verb = self.path.verbs[self.vi];
            self.vi += 1;
            switch (verb) {
                .move => {
                    if (self.needs_close) {
                        const s = self.closeLine();
                        self.move_pt = self.path.points[self.pi];
                        self.pi += 1;
                        return s;
                    }
                    self.move_pt = self.path.points[self.pi];
                    self.pi += 1;
                },
                .close => if (self.needs_close) return self.closeLine(),
                else => {
                    const n = skgeom.ptsInVerb(verb);
                    var s: Segment = .{ .verb = verb, .pts = undefined };
                    s.pts[0] = self.path.points[self.pi - 1];
                    for (0..n) |i| s.pts[i + 1] = self.path.points[self.pi + i];
                    self.pi += n;
                    if (verb == .conic) {
                        s.w = self.path.weights[self.wi];
                        self.wi += 1;
                    }
                    self.needs_close = true;
                    return s;
                },
            }
        }
    }
};

const conic_tolerance: f32 = 0.25;

const EdgeBuilder = EdgeBuilderOf(Edge);

/// The edges are the rasterizer's own: the analytic one's, or the one that
/// samples pixel centers.
fn EdgeBuilderOf(comptime E: type) type {
    return struct {
        const Self = @This();

        edges: std.ArrayList(E) = .empty,
        allocator: Allocator,

        fn addLine(self: *Self, p0: Point, p1: Point) !void {
            var e: E = .{};
            if (!e.setLine(p0, p1)) return;
            if (E != Edge) return self.edges.append(self.allocator, e);
            const items = self.edges.items;
            const combine: Combine = if (e.dx == 0 and items.len > 0) combineVertical(&e, &items[items.len - 1]) else .no;
            switch (combine) {
                .total => _ = self.edges.pop(),
                .partial => {},
                .no => try self.edges.append(self.allocator, e),
            }
        }

        fn addQuad(self: *Self, pts: [3]Point) !void {
            var e: E = .{};
            if (e.setQuadratic(pts)) try self.edges.append(self.allocator, e);
        }

        fn addCubic(self: *Self, pts: [4]Point) !void {
            var e: E = .{};
            if (e.setCubic(pts)) try self.edges.append(self.allocator, e);
        }

        fn addMonoQuads(self: *Self, pts: [3]Point) !void {
            var mono: [5]Point = undefined;
            const n = skgeom.chopQuadAtExtrema(pts, .y, &mono);
            for (0..n + 1) |i| try self.addQuad(mono[i * 2 ..][0..3].*);
        }

        /// SkEdgeBuilder::build: the edges of `path`, clipped to `clip` when
        /// given. Returns false when clipping met a non-finite point, which
        /// leaves no edges.
        fn build(self: *Self, path: skgeom.Path, clip: ?Rect, can_cull_to_the_right: bool) !bool {
            var iter: EdgeIter = .{ .path = path };
            var quads: [65]Point = undefined;
            if (clip) |c| {
                var clipper: Clipper = .{ .cull_right = can_cull_to_the_right };
                var finite = true;
                while (iter.next()) |s| {
                    switch (s.verb) {
                        .line => clipper.clipLine(s.pts[0], s.pts[1], c),
                        .quad => clipper.clipQuad(s.pts[0..3].*, c),
                        .conic => {
                            const n = skgeom.conicToQuads(s.pts[0..3].*, s.w, conic_tolerance, &quads);
                            for (0..n) |i| {
                                clipper.clipQuad(quads[i * 2 ..][0..3].*, c);
                                if (!try self.consume(&clipper)) finite = false;
                            }
                            continue;
                        },
                        .cubic => clipper.clipCubic(s.pts, c),
                        else => unreachable,
                    }
                    if (!try self.consume(&clipper)) finite = false;
                }
                if (!finite) self.edges.clearRetainingCapacity();
                return finite;
            }
            while (iter.next()) |s| {
                switch (s.verb) {
                    .line => try self.addLine(s.pts[0], s.pts[1]),
                    .quad => try self.addMonoQuads(s.pts[0..3].*),
                    .conic => {
                        const n = skgeom.conicToQuads(s.pts[0..3].*, s.w, conic_tolerance, &quads);
                        for (0..n) |i| try self.addMonoQuads(quads[i * 2 ..][0..3].*);
                    },
                    .cubic => {
                        var mono: [10]Point = undefined;
                        const n = skgeom.chopCubicAtExtrema(s.pts, .y, &mono);
                        for (0..n + 1) |i| try self.addCubic(mono[i * 3 ..][0..4].*);
                    },
                    else => unreachable,
                }
            }
            return true;
        }

        /// The clipper's output for one segment, stopping at a non-finite
        /// point (false).
        fn consume(self: *Self, clipper: *Clipper) !bool {
            defer clipper.count = 0;
            for (clipper.out[0..clipper.count]) |s| {
                const n = skgeom.ptsInVerb(s.verb) + 1;
                for (s.pts[0..n]) |p| {
                    if (!std.math.isFinite(p.x) or !std.math.isFinite(p.y)) return false;
                }
                switch (s.verb) {
                    .line => try self.addLine(s.pts[0], s.pts[1]),
                    .quad => try self.addQuad(s.pts[0..3].*),
                    .cubic => try self.addCubic(s.pts),
                    else => {},
                }
            }
            return true;
        }
    };
}

const Combine = enum { no, partial, total };

/// SkAnalyticEdgeBuilder::combineVertical.
fn combineVertical(edge: *const Edge, last: *Edge) Combine {
    const approx = struct {
        fn eq(a: i32, b: i32) bool {
            return abs32(a -% b) < 0x100;
        }
    }.eq;
    if (last.edge_type != .line or last.dx != 0 or edge.x != last.x) return .no;
    if (edge.winding == last.winding) {
        if (edge.lower_y == last.upper_y) {
            last.upper_y = edge.upper_y;
            last.y = last.upper_y;
            return .partial;
        }
        if (approx(edge.upper_y, last.lower_y)) {
            last.lower_y = edge.lower_y;
            return .partial;
        }
        return .no;
    }
    if (approx(edge.upper_y, last.upper_y)) {
        if (approx(edge.lower_y, last.lower_y)) return .total;
        if (edge.lower_y < last.lower_y) {
            last.upper_y = edge.lower_y;
            last.y = last.upper_y;
            return .partial;
        }
        last.upper_y = last.lower_y;
        last.y = last.upper_y;
        last.lower_y = edge.lower_y;
        last.winding = edge.winding;
        return .partial;
    }
    if (approx(edge.lower_y, last.lower_y)) {
        if (edge.upper_y > last.upper_y) {
            last.lower_y = edge.upper_y;
            return .partial;
        }
        last.lower_y = last.upper_y;
        last.upper_y = edge.upper_y;
        last.y = last.upper_y;
        last.winding = edge.winding;
        return .partial;
    }
    return .no;
}

/// SkEdgeClipper: one segment at a time, into monotonic pieces inside the
/// clip, with vertical lines along its left (and, unless culled, right)
/// side standing in for what is outside.
const Clipper = struct {
    cull_right: bool,
    out: [32]Segment = undefined,
    count: usize = 0,

    fn appendLine(self: *Clipper, p0: Point, p1: Point) void {
        self.out[self.count] = .{ .verb = .line, .pts = .{ p0, p1, undefined, undefined } };
        self.count += 1;
    }

    fn appendVLine(self: *Clipper, x: f32, y0_: f32, y1_: f32, reverse: bool) void {
        var y0 = y0_;
        var y1 = y1_;
        if (reverse) std.mem.swap(f32, &y0, &y1);
        self.appendLine(.{ .x = x, .y = y0 }, .{ .x = x, .y = y1 });
    }

    fn appendQuad(self: *Clipper, pts: []const Point, reverse: bool) void {
        var s: Segment = .{ .verb = .quad, .pts = undefined };
        s.pts[0] = if (reverse) pts[2] else pts[0];
        s.pts[1] = pts[1];
        s.pts[2] = if (reverse) pts[0] else pts[2];
        self.out[self.count] = s;
        self.count += 1;
    }

    fn appendCubic(self: *Clipper, pts: []const Point, reverse: bool) void {
        var s: Segment = .{ .verb = .cubic, .pts = undefined };
        for (0..4) |i| s.pts[i] = if (reverse) pts[3 - i] else pts[i];
        self.out[self.count] = s;
        self.count += 1;
    }

    fn clipLine(self: *Clipper, p0: Point, p1: Point, clip: Rect) void {
        var lines: [4]Point = undefined;
        const n = clipLineSegments(.{ p0, p1 }, clip, &lines, self.cull_right);
        for (0..n) |i| self.appendLine(lines[i], lines[i + 1]);
    }

    fn clipQuad(self: *Clipper, src: [3]Point, clip: Rect) void {
        const b = boundsOrEmpty(&src);
        if (b.top >= clip.bottom or b.bottom <= clip.top) return;
        var mono_y: [5]Point = undefined;
        const count_y = skgeom.chopQuadAtExtrema(src, .y, &mono_y);
        for (0..count_y + 1) |yi| {
            var mono_x: [5]Point = undefined;
            const count_x = skgeom.chopQuadAtExtrema(mono_y[yi * 2 ..][0..3].*, .x, &mono_x);
            for (0..count_x + 1) |xi| self.clipMonoQuad(mono_x[xi * 2 ..][0..3].*, clip);
        }
    }

    fn clipMonoQuad(self: *Clipper, src: [3]Point, clip: Rect) void {
        var pts = src;
        var reverse = false;
        if (src[0].y > src[2].y) {
            pts = .{ src[2], src[1], src[0] };
            reverse = true;
        }
        if (pts[2].y <= clip.top or pts[0].y >= clip.bottom) return;
        chopQuadInY(&pts, clip);
        if (pts[0].x > pts[2].x) {
            std.mem.swap(Point, &pts[0], &pts[2]);
            reverse = !reverse;
        }
        if (pts[2].x <= clip.left) {
            self.appendVLine(clip.left, pts[0].y, pts[2].y, reverse);
            return;
        }
        if (pts[0].x >= clip.right) {
            if (!self.cull_right) self.appendVLine(clip.right, pts[0].y, pts[2].y, reverse);
            return;
        }
        if (pts[0].x < clip.left) {
            if (chopMonoQuadAt(pts, .x, clip.left)) |t| {
                var tmp = skgeom.chopQuadAt(pts, t);
                self.appendVLine(clip.left, tmp[0].y, tmp[2].y, reverse);
                tmp[2].x = clip.left;
                if (tmp[3].x < clip.left) tmp[3].x = clip.left;
                pts[0] = tmp[2];
                pts[1] = tmp[3];
            } else {
                self.appendVLine(clip.left, pts[0].y, pts[2].y, reverse);
                return;
            }
        }
        if (pts[2].x > clip.right) {
            if (chopMonoQuadAt(pts, .x, clip.right)) |t| {
                var tmp = skgeom.chopQuadAt(pts, t);
                if (tmp[1].x > clip.right) tmp[1].x = clip.right;
                tmp[2].x = clip.right;
                self.appendQuad(tmp[0..3], reverse);
                self.appendVLine(clip.right, tmp[2].y, tmp[4].y, reverse);
            } else {
                pts[1].x = @min(pts[1].x, clip.right);
                pts[2].x = @min(pts[2].x, clip.right);
                self.appendQuad(&pts, reverse);
            }
        } else {
            self.appendQuad(&pts, reverse);
        }
    }

    fn clipCubic(self: *Clipper, src: [4]Point, clip: Rect) void {
        const b = boundsOrEmpty(&src);
        if (!(b.bottom > clip.top and b.top < clip.bottom)) return;
        const limit: f32 = 1 << 22;
        if (b.left < -limit or b.top < -limit or b.right > limit or b.bottom > limit) {
            return self.clipLine(src[0], src[3], clip);
        }
        var mono_y: [10]Point = undefined;
        const count_y = skgeom.chopCubicAtExtrema(src, .y, &mono_y);
        for (0..count_y + 1) |yi| {
            var mono_x: [10]Point = undefined;
            const count_x = skgeom.chopCubicAtExtrema(mono_y[yi * 3 ..][0..4].*, .x, &mono_x);
            for (0..count_x + 1) |xi| self.clipMonoCubic(mono_x[xi * 3 ..][0..4].*, clip);
        }
    }

    fn clipMonoCubic(self: *Clipper, src: [4]Point, clip: Rect) void {
        var pts = src;
        var reverse = false;
        if (src[0].y > src[3].y) {
            pts = .{ src[3], src[2], src[1], src[0] };
            reverse = true;
        }
        if (pts[3].y <= clip.top or pts[0].y >= clip.bottom) return;
        chopCubicInY(&pts, clip);
        if (pts[0].x > pts[3].x) {
            std.mem.swap(Point, &pts[0], &pts[3]);
            std.mem.swap(Point, &pts[1], &pts[2]);
            reverse = !reverse;
        }
        if (pts[3].x <= clip.left) {
            self.appendVLine(clip.left, pts[0].y, pts[3].y, reverse);
            return;
        }
        if (pts[0].x >= clip.right) {
            if (!self.cull_right) self.appendVLine(clip.right, pts[0].y, pts[3].y, reverse);
            return;
        }
        if (pts[0].x < clip.left) {
            var tmp: [7]Point = undefined;
            chopMonoCubicAtOrClosest(pts, .x, clip.left, &tmp);
            self.appendVLine(clip.left, tmp[0].y, tmp[3].y, reverse);
            tmp[3].x = clip.left;
            if (tmp[4].x < clip.left) tmp[4].x = clip.left;
            pts[0] = tmp[3];
            pts[1] = tmp[4];
            pts[2] = tmp[5];
        }
        if (pts[3].x > clip.right) {
            var tmp: [7]Point = undefined;
            chopMonoCubicAtOrClosest(pts, .x, clip.right, &tmp);
            tmp[3].x = clip.right;
            if (tmp[2].x > clip.right) tmp[2].x = clip.right;
            self.appendCubic(tmp[0..4], reverse);
            self.appendVLine(clip.right, tmp[3].y, tmp[6].y, reverse);
        } else {
            self.appendCubic(&pts, reverse);
        }
    }
};

/// SkRect::BoundsOrEmpty.
fn boundsOrEmpty(pts: []const Point) Rect {
    for (pts) |p| {
        if (!std.math.isFinite(p.x) or !std.math.isFinite(p.y)) return .{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
    }
    return Rect.bounds(pts);
}

fn chopMonoQuadAt(pts: [3]Point, axis: skgeom.Axis, target: f32) ?f32 {
    const c0 = if (axis == .x) pts[0].x else pts[0].y;
    const c1 = if (axis == .x) pts[1].x else pts[1].y;
    const c2 = if (axis == .x) pts[2].x else pts[2].y;
    const a = c0 - c1 - c1 + c2;
    const b = 2 * (c1 - c0);
    const c = c0 - target;
    var roots: [2]f32 = undefined;
    if (skgeom.findUnitQuadRoots(a, b, c, &roots) == 0) return null;
    return roots[0];
}

fn chopQuadInY(pts: *[3]Point, clip: Rect) void {
    if (pts[0].y < clip.top) {
        if (chopMonoQuadAt(pts.*, .y, clip.top)) |t| {
            var tmp = skgeom.chopQuadAt(pts.*, t);
            tmp[2].y = clip.top;
            if (tmp[3].y < clip.top) tmp[3].y = clip.top;
            pts[0] = tmp[2];
            pts[1] = tmp[3];
        } else {
            for (pts) |*p| {
                if (p.y < clip.top) p.y = clip.top;
            }
        }
    }
    if (pts[2].y > clip.bottom) {
        if (chopMonoQuadAt(pts.*, .y, clip.bottom)) |t| {
            var tmp = skgeom.chopQuadAt(pts.*, t);
            if (tmp[1].y > clip.bottom) tmp[1].y = clip.bottom;
            tmp[2].y = clip.bottom;
            pts[1] = tmp[1];
            pts[2] = tmp[2];
        } else {
            for (pts) |*p| {
                if (p.y > clip.bottom) p.y = clip.bottom;
            }
        }
    }
}

/// mono_cubic_closestT.
fn monoCubicClosestT(src: [4]Point, axis: skgeom.Axis, x_: f32) f32 {
    var c: [4]f32 = undefined;
    for (src, 0..) |p, i| c[i] = if (axis == .x) p.x else p.y;
    var t: f32 = 0.5;
    var last_t: f32 = undefined;
    var best_t: f32 = 0.5;
    var step: f32 = 0.25;
    const d = c[0];
    const a = c[3] + 3 * (c[1] - c[2]) - d;
    const b = 3 * (c[2] - c[1] - c[1] + d);
    const cc = 3 * (c[1] - d);
    const x = x_ - d;
    var closest = std.math.floatMax(f32);
    while (true) {
        const loc = ((a * t + b) * t + cc) * t;
        const dist = @abs(loc - x);
        if (closest > dist) {
            closest = dist;
            best_t = t;
        }
        last_t = t;
        t += if (loc < x) step else -step;
        step *= 0.5;
        if (!(closest > 0.25 and last_t != t)) break;
    }
    return best_t;
}

fn chopMonoCubicAtOrClosest(src: [4]Point, axis: skgeom.Axis, value: f32, dst: *[7]Point) void {
    if (skgeom.chopMonoCubicAt(src, axis, value, dst)) return;
    skgeom.chopCubicAt(src, monoCubicClosestT(src, axis, value), dst);
}

fn chopCubicInY(pts: *[4]Point, clip: Rect) void {
    if (pts[0].y < clip.top) {
        var tmp: [7]Point = undefined;
        chopMonoCubicAtOrClosest(pts.*, .y, clip.top, &tmp);
        if (tmp[3].y < clip.top and tmp[4].y < clip.top and tmp[5].y < clip.top) {
            const tmp2 = tmp[3..7].*;
            chopMonoCubicAtOrClosest(tmp2, .y, clip.top, &tmp);
        }
        tmp[3].y = clip.top;
        if (tmp[4].y < clip.top) tmp[4].y = clip.top;
        pts[0] = tmp[3];
        pts[1] = tmp[4];
        pts[2] = tmp[5];
    }
    if (pts[3].y > clip.bottom) {
        var tmp: [7]Point = undefined;
        chopMonoCubicAtOrClosest(pts.*, .y, clip.bottom, &tmp);
        tmp[3].y = clip.bottom;
        if (tmp[2].y > clip.bottom) tmp[2].y = clip.bottom;
        pts[1] = tmp[1];
        pts[2] = tmp[2];
        pts[3] = tmp[3];
    }
}

fn pinUnsorted(comptime T: type, value: T, limit0_: T, limit1_: T) T {
    var limit0 = limit0_;
    var limit1 = limit1_;
    if (limit1 < limit0) std.mem.swap(T, &limit0, &limit1);
    if (value < limit0) return limit0;
    if (value > limit1) return limit1;
    return value;
}

fn sectWithHorizontal(src: [2]Point, y: f32) f32 {
    const dy = src[1].y - src[0].y;
    if (@abs(dy) <= skgeom.nearly_zero) return skgeom.midpoint(src[0].x, src[1].x);
    const x0: f64 = src[0].x;
    const y0: f64 = src[0].y;
    const x1: f64 = src[1].x;
    const y1: f64 = src[1].y;
    const result = x0 + (@as(f64, y) - y0) * (x1 - x0) / (y1 - y0);
    return @floatCast(pinUnsorted(f64, result, x0, x1));
}

fn sectWithVertical(src: [2]Point, x: f32) f32 {
    const dx = src[1].x - src[0].x;
    if (@abs(dx) <= skgeom.nearly_zero) return skgeom.midpoint(src[0].y, src[1].y);
    const x0: f64 = src[0].x;
    const y0: f64 = src[0].y;
    const x1: f64 = src[1].x;
    const y1: f64 = src[1].y;
    const result = y0 + (@as(f64, x) - x0) * (y1 - y0) / (x1 - x0);
    return @floatCast(result);
}

fn sectClampWithVertical(src: [2]Point, x: f32) f32 {
    return pinUnsorted(f32, sectWithVertical(src, x), src[0].y, src[1].y);
}

/// SkLineClipper::ClipLine: a polyline of up to three segments in
/// `lines` (their count returned).
fn clipLineSegments(pts: [2]Point, clip: Rect, lines: *[4]Point, can_cull_to_the_right: bool) usize {
    var index0: usize = 0;
    var index1: usize = 1;
    if (!(pts[0].y < pts[1].y)) {
        index0 = 1;
        index1 = 0;
    }
    if (pts[index1].y <= clip.top) return 0;
    if (pts[index0].y >= clip.bottom) return 0;

    var tmp = pts;
    if (pts[index0].y < clip.top) tmp[index0] = .{ .x = sectWithHorizontal(pts, clip.top), .y = clip.top };
    if (tmp[index1].y > clip.bottom) tmp[index1] = .{ .x = sectWithHorizontal(pts, clip.bottom), .y = clip.bottom };

    var storage: [4]Point = undefined;
    var result: []Point = undefined;
    var line_count: usize = 1;
    var reverse: bool = undefined;
    if (pts[0].x < pts[1].x) {
        index0 = 0;
        index1 = 1;
        reverse = false;
    } else {
        index0 = 1;
        index1 = 0;
        reverse = true;
    }
    if (tmp[index1].x <= clip.left) {
        tmp[0].x = clip.left;
        tmp[1].x = clip.left;
        result = &tmp;
        reverse = false;
    } else if (tmp[index0].x >= clip.right) {
        if (can_cull_to_the_right) return 0;
        tmp[0].x = clip.right;
        tmp[1].x = clip.right;
        result = &tmp;
        reverse = false;
    } else {
        var r: usize = 0;
        if (tmp[index0].x < clip.left) {
            storage[r] = .{ .x = clip.left, .y = tmp[index0].y };
            r += 1;
            storage[r] = .{ .x = clip.left, .y = sectClampWithVertical(tmp, clip.left) };
        } else {
            storage[r] = tmp[index0];
        }
        r += 1;
        if (tmp[index1].x > clip.right) {
            storage[r] = .{ .x = clip.right, .y = sectClampWithVertical(tmp, clip.right) };
            r += 1;
            storage[r] = .{ .x = clip.right, .y = tmp[index1].y };
        } else {
            storage[r] = tmp[index1];
        }
        line_count = r;
        result = &storage;
    }
    if (reverse) {
        for (0..line_count + 1) |i| lines[line_count - i] = result[i];
    } else {
        @memcpy(lines[0 .. line_count + 1], result[0 .. line_count + 1]);
    }
    return line_count;
}

// Blitting: the real blitter behind a rect clip, and the additive ones
// that collect coverage in front of it (MaskAdditiveBlitter,
// RunBasedAdditiveBlitter, SafeRLEAdditiveBlitter).

/// The blitter the scan converter draws into: Skia's SkRectClipBlitter
/// when the path reaches past the clip, else the sink itself. Calls reach
/// the sink with their kind kept, since Skia's blitters blend each kind
/// with its own arithmetic:
///
///   blitH(x, y, w)                  full coverage (blitH)
///   blitAntiRun(x, y, w, alpha)     one run of blitAntiH
///   blitAntiRow(x, y, alphas)       blitAntiH, one run per pixel
///   blitV(x, y, h, alpha)           a column (blitV)
///   blitRect(x, y, w, h)            full coverage (blitRect)
///   blitAntiH2(x, y, a0, a1)        two pixels (blitAntiH2)
///   blitMaskRow(x, y, alphas)       a row of an A8 mask (blitMask)
///
/// Every call lies within the clip.
fn RealBlitter(comptime Sink: type) type {
    return struct {
        sink: Sink,
        clip: ?IRect,
        /// Whether the shape reaches past the clip's sides, where
        /// SkScanClipper puts an SkRectClipBlitter in between.
        cut_x: bool,

        const Self = @This();

        fn blitH(self: *Self, x_: i32, y: i32, w: i32) void {
            var x0 = x_;
            var x1 = x_ +% w;
            if (self.clip) |c| {
                if (y < c.top or y >= c.bottom) return;
                x0 = @max(x0, c.left);
                x1 = @min(x1, c.right);
            }
            if (x1 > x0) self.sink.blitH(x0, y, x1 - x0);
        }

        /// blitAntiH with the runs of one constant alpha.
        fn antiRun(self: *Self, x_: i32, y: i32, w: i32, alpha: u8) void {
            if (w <= 0) return;
            var x0 = x_;
            var x1 = x_ +% w;
            if (self.clip) |c| {
                if (y < c.top or y >= c.bottom) return;
                x0 = @max(x0, c.left);
                x1 = @min(x1, c.right);
                if (x0 >= x1) return;
            }
            self.sink.blitAntiRun(x0, y, x1 - x0, alpha);
        }

        /// blitAntiH(x, y, alphas, runs) with every run one pixel long.
        fn blitAntiRow(self: *Self, x_: i32, y: i32, alphas: []const u8) void {
            var x0 = x_;
            var start: usize = 0;
            var end: usize = alphas.len;
            if (self.clip) |c| {
                if (y < c.top or y >= c.bottom) return;
                if (x0 < c.left) {
                    start = @intCast(@min(@as(i64, c.left) - x0, @as(i64, @intCast(alphas.len))));
                    x0 = c.left;
                }
                const right = @as(i64, x_) + @as(i64, @intCast(alphas.len));
                if (right > c.right) end = @intCast(@max(@as(i64, c.right) - x_, 0));
                if (start >= end) return;
            }
            self.sink.blitAntiRow(x0, y, alphas[start..end]);
        }

        fn blitV(self: *Self, x: i32, y: i32, h: i32, alpha: u8) void {
            var y0 = y;
            var y1 = y +% h;
            if (self.clip) |c| {
                if (x < c.left or x >= c.right) return;
                y0 = @max(y0, c.top);
                y1 = @min(y1, c.bottom);
            }
            if (y1 > y0) self.sink.blitV(x, y0, y1 - y0, alpha);
        }

        fn blitRect(self: *Self, x: i32, y: i32, w: i32, h: i32) void {
            var r: IRect = .{ .left = x, .top = y, .right = x +% w, .bottom = y +% h };
            if (self.clip) |c| r = r.intersect(c) orelse return;
            if (r.left >= r.right or r.top >= r.bottom) return;
            self.sink.blitRect(r.left, r.top, r.right - r.left, r.bottom - r.top);
        }

        fn blitAntiH2(self: *Self, x: i32, y: i32, a0: u8, a1: u8) void {
            if (self.clip) |c| {
                if (y < c.top or y >= c.bottom) return;
                if (self.cut_x) {
                    // SkRectClipBlitter leaves it to SkBlitter::blitAntiH2:
                    // two runs through blitAntiH, which some blitters round
                    // differently.
                    self.antiRun(x, y, 1, a0);
                    self.antiRun(x + 1, y, 1, a1);
                    return;
                }
            }
            self.sink.blitAntiH2(x, y, a0, a1);
        }

        /// SkBlitter::blitAntiRect, or SkRectClipBlitter's.
        fn blitAntiRect(self: *Self, x: i32, y: i32, w: i32, h: i32, left_alpha_: u8, right_alpha_: u8) void {
            var left_alpha = left_alpha_;
            var right_alpha = right_alpha_;
            var lx = x;
            var width = w;
            var top = y;
            var height = h;
            if (self.clip) |c| {
                const full: IRect = .{ .left = x, .top = y, .right = x +% w +% 2, .bottom = y +% h };
                const r = full.intersect(c) orelse return;
                if (r.left >= r.right or r.top >= r.bottom) return;
                if (r.left != full.left) left_alpha = 255;
                if (r.right != full.right) right_alpha = 255;
                if (left_alpha == 255 and right_alpha == 255) {
                    return self.sink.blitRect(r.left, r.top, r.right - r.left, r.bottom - r.top);
                }
                if (r.right - r.left == 1) {
                    return self.sink.blitV(r.left, r.top, r.bottom - r.top, if (r.left == x) left_alpha else right_alpha);
                }
                lx = r.left;
                width = r.right - r.left - 2;
                top = r.top;
                height = r.bottom - r.top;
            }
            // The default: the columns and the middle.
            if (left_alpha > 0) self.sink.blitV(lx, top, height, left_alpha);
            if (width > 0) self.sink.blitRect(lx + 1, top, width, height);
            if (right_alpha > 0) self.sink.blitV(lx + 1 + width, top, height, right_alpha);
        }

        /// blitMask(mask, clip_rect): the mask's rows within the clip.
        fn blitMaskRow(self: *Self, x_: i32, y: i32, alphas: []const u8) void {
            var x0 = x_;
            var start: usize = 0;
            var end: usize = alphas.len;
            if (self.clip) |c| {
                if (y < c.top or y >= c.bottom) return;
                if (x0 < c.left) {
                    start = @intCast(@min(@as(i64, c.left) - x0, @as(i64, @intCast(alphas.len))));
                    x0 = c.left;
                }
                const right = @as(i64, x_) + @as(i64, @intCast(alphas.len));
                if (right > c.right) end = @intCast(@max(@as(i64, c.right) - x_, 0));
                if (start >= end) return;
            }
            self.sink.blitMaskRow(x0, y, alphas[start..end]);
        }

        /// SkBlitter::blitFatAntiRect.
        fn blitFatAntiRect(self: *Self, rect: Rect) void {
            const bounds = roundOut(rect);
            if (bounds.height() == 0) return;
            const w = bounds.width();
            const partial_l = @as(f32, @floatFromInt(bounds.left + 1)) - rect.left;
            const partial_r = rect.right - @as(f32, @floatFromInt(bounds.right - 1));
            var partial_t = @as(f32, @floatFromInt(bounds.top + 1)) - rect.top;
            const partial_b = rect.bottom - @as(f32, @floatFromInt(bounds.bottom - 1));
            if (bounds.height() == 1) partial_t = rect.bottom - rect.top;

            // blitAntiH with runs {1, w - 2, 1}.
            self.antiRun(bounds.left, bounds.top, 1, scalarToAlpha(partial_l * partial_t));
            self.antiRun(bounds.left + 1, bounds.top, w - 2, scalarToAlpha(partial_t));
            self.antiRun(bounds.left + w - 1, bounds.top, 1, scalarToAlpha(partial_r * partial_t));
            if (bounds.height() > 2) {
                self.blitAntiRect(bounds.left, bounds.top + 1, w - 2, bounds.height() - 2, scalarToAlpha(partial_l), scalarToAlpha(partial_r));
            }
            if (bounds.height() > 1) {
                const y = bounds.bottom - 1;
                self.antiRun(bounds.left, y, 1, scalarToAlpha(partial_l * partial_b));
                self.antiRun(bounds.left + 1, y, w - 2, scalarToAlpha(partial_b));
                self.antiRun(bounds.left + w - 1, y, 1, scalarToAlpha(partial_r * partial_b));
            }
        }

        fn blitRuns(self: *Self, x: i32, y: i32, alphas: []const u8, runs: []const i16) void {
            var i: usize = 0;
            while (runs[i] > 0) {
                const n: usize = @intCast(runs[i]);
                // The legacy blitters skip a run of nothing.
                if (alphas[i] != 0) self.antiRun(x + @as(i32, @intCast(i)), y, @intCast(n), alphas[i]);
                i += n;
            }
        }
    };
}

/// A sink that takes coverage only (blitRun and blitRow), seen as the
/// full blitter: for destinations whose blending ignores the call's kind.
pub fn Coverage(comptime Inner: type) type {
    return struct {
        inner: Inner,

        const Self = @This();

        pub fn blitH(self: *Self, x: i32, y: i32, w: i32) void {
            self.inner.blitRun(x, y, w, 255);
        }
        pub fn blitAntiRun(self: *Self, x: i32, y: i32, w: i32, alpha: u8) void {
            if (alpha != 0) self.inner.blitRun(x, y, w, alpha);
        }
        pub fn blitAntiRow(self: *Self, x: i32, y: i32, alphas: []const u8) void {
            self.inner.blitRow(x, y, alphas);
        }
        pub fn blitV(self: *Self, x: i32, y: i32, h: i32, alpha: u8) void {
            if (alpha == 0) return;
            var i: i32 = 0;
            while (i < h) : (i += 1) self.inner.blitRun(x, y + i, 1, alpha);
        }
        pub fn blitRect(self: *Self, x: i32, y: i32, w: i32, h: i32) void {
            var i: i32 = 0;
            while (i < h) : (i += 1) self.inner.blitRun(x, y + i, w, 255);
        }
        pub fn blitAntiH2(self: *Self, x: i32, y: i32, a0: u8, a1: u8) void {
            self.inner.blitRow(x, y, &.{ a0, a1 });
        }
        pub fn blitAntiV2(self: *Self, x: i32, y: i32, a0: u8, a1: u8) void {
            self.inner.blitRow(x, y, &.{a0});
            self.inner.blitRow(x, y + 1, &.{a1});
        }
        pub fn blitMaskRow(self: *Self, x: i32, y: i32, alphas: []const u8) void {
            self.inner.blitRow(x, y, alphas);
        }
    };
}

pub fn coverage(inner: anytype) Coverage(@TypeOf(inner)) {
    return .{ .inner = inner };
}

/// scalar_to_alpha in SkBlitter.cpp.
fn scalarToAlpha(a: f32) u8 {
    const alpha: u8 = @truncate(@as(u32, @bitCast(floatToInt(a * 255))));
    return if (alpha > 247) 0xFF else if (alpha < 8) 0 else alpha;
}

/// rect_make_dir in SkPathPriv.cpp.
fn rectMakeDir(dx: f32, dy: f32) i8 {
    return @as(i8, @intFromBool(dx != 0)) | (@as(i8, @intFromBool(dx > 0 or dy > 0)) << 1);
}

/// SkPathRaw::isRect: SkPathPriv::IsRectContour without allowPartial.
fn isRect(path: skgeom.Path) ?Rect {
    for (path.verbs) |v| switch (v) {
        .quad, .conic, .cubic => return null,
        else => {},
    };
    // segmentMask must be lines only: a path with no line has none.
    var has_line = false;
    for (path.verbs) |v| {
        if (v == .line) has_line = true;
    }
    if (!has_line or path.points.len < 4 or path.verbs.len < 4) return null;

    const pts_all = path.points;
    if (pts_all.len == 4 and path.verbs.len == 5 and path.verbs[0] == .move and path.verbs[1] == .line and
        path.verbs[2] == .line and path.verbs[3] == .line and path.verbs[4] == .close)
    trivial: {
        const sub = struct {
            fn f(a: Point, b: Point) Point {
                return .{ .x = a.x - b.x, .y = a.y - b.y };
            }
        }.f;
        const v0 = sub(pts_all[1], pts_all[0]);
        const v1 = sub(pts_all[2], pts_all[1]);
        const v2 = sub(pts_all[3], pts_all[2]);
        const v3 = sub(pts_all[0], pts_all[3]);
        const ortho = struct {
            fn f(a: Point, b: Point) bool {
                return ((a.x == 0) != (b.x == 0)) and ((a.y == 0) != (b.y == 0));
            }
        }.f;
        if (!(((v0.x == 0) != (v0.y == 0)) and ortho(v0, v1) and ortho(v1, v2) and ortho(v2, v3))) break :trivial;
        return sortedRect(pts_all[0], pts_all[2]);
    }

    var corners: usize = 0;
    var line_start: Point = .{ .x = 0, .y = 0 };
    var first_pt: ?usize = null;
    var last_pt: ?usize = null;
    var first_corner: Point = undefined;
    var third_corner: Point = undefined;
    var directions = [_]i8{ -1, -1, -1, -1, -1 };
    var closed_or_moved = false;
    var auto_close = false;
    var pi: usize = 0;
    for (path.verbs) |verb| {
        switch (verb) {
            .close, .line => {
                if (verb == .close) auto_close = true;
                if (verb != .close) last_pt = pi;
                const line_end = if (verb == .close) pts_all[first_pt orelse return null] else blk: {
                    const p = pts_all[pi];
                    pi += 1;
                    break :blk p;
                };
                const dx = line_end.x - line_start.x;
                const dy = line_end.y - line_start.y;
                if (dx != 0 and dy != 0) return null;
                if (!std.math.isFinite(dx) or !std.math.isFinite(dy)) return null;
                if (line_start.x == line_end.x and line_start.y == line_end.y) continue;
                const next_direction = rectMakeDir(dx, dy);
                if (corners == 0) {
                    directions[0] = next_direction;
                    corners = 1;
                    closed_or_moved = false;
                    line_start = line_end;
                    continue;
                }
                if (closed_or_moved) return null;
                if (auto_close and next_direction == directions[0]) continue;
                closed_or_moved = auto_close;
                if (directions[corners - 1] == next_direction) {
                    if (corners == 3 and verb == .line) third_corner = line_end;
                    line_start = line_end;
                    continue;
                }
                if (corners >= 4) return null;
                directions[corners] = next_direction;
                corners += 1;
                switch (corners) {
                    2 => first_corner = line_start,
                    3 => {
                        if ((directions[0] ^ directions[2]) != 2) return null;
                        third_corner = line_end;
                    },
                    4 => if ((directions[1] ^ directions[3]) != 2) return null,
                    else => return null,
                }
                line_start = line_end;
            },
            .move => {
                if (corners == 0) {
                    first_pt = pi;
                } else {
                    const f = pts_all[first_pt.?];
                    const l = pts_all[last_pt orelse first_pt.?];
                    if (f.x - l.x != 0 and f.y - l.y != 0) return null;
                }
                line_start = pts_all[pi];
                pi += 1;
                closed_or_moved = true;
            },
            else => return null,
        }
    }
    if (corners < 3 or corners > 4) return null;
    const f = pts_all[first_pt orelse return null];
    const l = pts_all[last_pt orelse first_pt.?];
    if (f.x - l.x != 0 and f.y - l.y != 0) return null;
    return sortedRect(first_corner, third_corner);
}

fn sortedRect(a: Point, b: Point) Rect {
    return .{ .left = @min(a.x, b.x), .top = @min(a.y, b.y), .right = @max(a.x, b.x), .bottom = @max(a.y, b.y) };
}

fn addAlpha(a: *u8, delta: u8) void {
    const v: u32 = @as(u32, a.*) + delta;
    a.* = @truncate(v - (v >> 8));
}

fn safelyAddAlpha(a: *u8, delta: u8) void {
    a.* = @intCast(@min(@as(u32, 0xFF), @as(u32, a.*) + delta));
}

fn catchOverflow(alpha: u32) u8 {
    return @truncate(alpha - (alpha >> 8));
}

fn snapAlpha(alpha: u8) u8 {
    return if (alpha > 247) 0xFF else if (alpha < 8) 0 else alpha;
}

fn u8Trunc(v: i32) u8 {
    return @truncate(@as(u32, @bitCast(v)));
}

/// get_partial_alpha(SkAlpha, SkFixed).
fn partialAlphaFixed(alpha: u8, partial_height: i32) u8 {
    return u8Trunc(fixedRoundToInt(@as(i32, alpha) *% partial_height));
}

/// get_partial_alpha(SkAlpha, SkAlpha).
fn partialAlpha(alpha: u8, full_alpha: u8) u8 {
    return @intCast((@as(u32, alpha) * full_alpha) >> 8);
}

fn fixedToAlpha(f: i32) u8 {
    return partialAlphaFixed(0xFF, f);
}

fn trapezoidToAlpha(l1: i32, l2: i32) u8 {
    const area = @divTrunc(l1 +% l2, 2);
    return u8Trunc(area >> 8);
}

fn partialTriangleToAlpha(a: i32, b: i32) u8 {
    const area = (a >> 11) *% (a >> 11) *% (b >> 11);
    return u8Trunc((area >> 8) & 0xFF);
}

fn approximateIntersection(l1_: i32, r1_: i32, l2_: i32, r2_: i32) i32 {
    var l1 = l1_;
    var r1 = r1_;
    var l2 = l2_;
    var r2 = r2_;
    if (l1 > r1) std.mem.swap(i32, &l1, &r1);
    if (l2 > r2) std.mem.swap(i32, &l2, &r2);
    return @divTrunc(@max(l1, l2) +% @min(r1, r2), 2);
}

fn computeAlphaAboveLine(alphas: []u8, l: i32, r: i32, dy: i32, full_alpha: u8) void {
    const big_r = fixedCeilToInt(r);
    if (big_r == 0) return;
    if (big_r == 1) {
        alphas[0] = partialAlpha(u8Trunc((leftShift(big_r, 17) -% l -% r) >> 9), full_alpha);
        return;
    }
    const n: usize = @intCast(big_r);
    const first = fixed1 - l;
    const last = r - leftShift(big_r - 1, 16);
    const first_h = fixedMul(first, dy);
    alphas[0] = u8Trunc(fixedMul(first, first_h) >> 9);
    var alpha16 = satAdd(first_h, dy >> 1);
    for (1..n - 1) |i| {
        alphas[i] = u8Trunc(alpha16 >> 8);
        alpha16 = satAdd(alpha16, dy);
    }
    alphas[n - 1] = u8Trunc(@as(i32, full_alpha) - partialTriangleToAlpha(last, dy));
}

fn computeAlphaBelowLine(alphas: []u8, l: i32, r: i32, dy: i32, full_alpha: u8) void {
    const big_r = fixedCeilToInt(r);
    if (big_r == 0) return;
    if (big_r == 1) {
        alphas[0] = partialAlpha(trapezoidToAlpha(l, r), full_alpha);
        return;
    }
    const n: usize = @intCast(big_r);
    const first = fixed1 - l;
    const last = r - leftShift(big_r - 1, 16);
    const last_h = fixedMul(last, dy);
    alphas[n - 1] = u8Trunc(fixedMul(last, last_h) >> 9);
    var alpha16 = satAdd(last_h, dy >> 1);
    var i: usize = n - 2;
    while (i > 0) : (i -= 1) {
        alphas[i] = u8Trunc((alpha16 >> 8) & 0xFF);
        alpha16 = satAdd(alpha16, dy);
    }
    alphas[0] = u8Trunc(@as(i32, full_alpha) - partialTriangleToAlpha(first, dy));
}

const Kind = enum { mask, run_based, safe_rle };

const mask_max_width = 32;
const mask_max_storage = 1024;

/// MaskAdditiveBlitter::CanHandleRect.
fn canHandleRect(bounds: IRect) bool {
    const w = bounds.width();
    if (w > mask_max_width) return false;
    const rb: i64 = (@as(i64, w) + 3) & ~@as(i64, 3);
    return rb * bounds.height() <= mask_max_storage;
}

fn Scanner(comptime Sink: type) type {
    return struct {
        kind: Kind,
        real: *RealBlitter(Sink),
        allocator: Allocator,
        /// blit_aaa_trapezoid_row's alphas and temporary alphas.
        scratch: std.ArrayList(u8) = .empty,

        // MaskAdditiveBlitter: the mask image starts one byte in, so a
        // write one pixel past either end lands in the neighbouring row,
        // as in Skia's buffer.
        mask: []u8 = &.{},
        mask_bounds: IRect = undefined,
        clip_rect: IRect = undefined,

        // RunBasedAdditiveBlitter
        runs: []i16 = &.{},
        alpha: []u8 = &.{},
        width: i32 = 0,
        left: i32 = 0,
        top: i32 = 0,
        curr_y: i32 = 0,
        offset_x: i32 = 0,

        const Self = @This();

        fn initMask(self: *Self, ir: IRect, clip: IRect) !void {
            self.mask_bounds = ir;
            self.clip_rect = ir.intersect(clip) orelse .{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
            const size: usize = @intCast(@as(i64, ir.height()) * ir.width() + 2);
            self.mask = try self.allocator.alloc(u8, size);
            @memset(self.mask, 0);
        }

        fn initRuns(self: *Self, ir: IRect, clip: IRect) !void {
            const sect = ir.intersect(clip) orelse IRect{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
            self.left = sect.left;
            self.width = sect.right - sect.left;
            self.top = sect.top;
            self.curr_y = self.top - 1;
            const n: usize = @intCast(self.width + 2);
            self.runs = try self.allocator.alloc(i16, n);
            self.alpha = try self.allocator.alloc(u8, n);
            @memset(self.runs, 0);
            @memset(self.alpha, 0);
            self.resetRuns();
            self.offset_x = 0;
        }

        fn deinit(self: *Self) void {
            self.scratch.deinit(self.allocator);
            self.allocator.free(self.mask);
            self.allocator.free(self.runs);
            self.allocator.free(self.alpha);
        }

        /// The blitter's destructor: the mask blitted once, or the last
        /// row of runs flushed.
        fn finish(self: *Self) void {
            switch (self.kind) {
                .mask => {
                    const c = self.clip_rect;
                    if (c.left >= c.right or c.top >= c.bottom) return;
                    var y = c.top;
                    while (y < c.bottom) : (y += 1) {
                        const start: usize = @intCast(1 + @as(i64, y - self.mask_bounds.top) * self.mask_bounds.width() + (c.left - self.mask_bounds.left));
                        self.real.blitMaskRow(c.left, y, self.mask[start..][0..@intCast(c.right - c.left)]);
                    }
                },
                .run_based, .safe_rle => self.flush(),
            }
        }

        fn maskAt(self: *Self, x: i32, y: i32) ?*u8 {
            const b = self.mask_bounds;
            const idx = 1 + @as(i64, y - b.top) * b.width() + (@as(i64, x) - b.left);
            if (idx < 0 or idx >= self.mask.len) return null;
            return &self.mask[@intCast(idx)];
        }

        // SkAlphaRuns

        fn resetRuns(self: *Self) void {
            self.runs[0] = @intCast(self.width);
            self.runs[@intCast(self.width)] = 0;
            self.alpha[0] = 0;
        }

        fn runsEmpty(self: *const Self) bool {
            return self.alpha[0] == 0 and self.runs[@intCast(self.runs[0])] == 0;
        }

        fn breakRuns(self: *Self, base: usize, x_: i32, count: i32) void {
            const runs = self.runs;
            const alpha = self.alpha;
            var r = base;
            var x = x_;
            while (x > 0) {
                const n: i32 = runs[r];
                if (x < n) {
                    alpha[r + @as(usize, @intCast(x))] = alpha[r];
                    runs[r] = @intCast(x);
                    runs[r + @as(usize, @intCast(x))] = @intCast(n - x);
                    break;
                }
                r += @intCast(n);
                x -= n;
            }
            r = base + @as(usize, @intCast(x_));
            x = count;
            while (true) {
                const n: i32 = runs[r];
                if (x < n) {
                    alpha[r + @as(usize, @intCast(x))] = alpha[r];
                    runs[r] = @intCast(x);
                    runs[r + @as(usize, @intCast(x))] = @intCast(n - x);
                    break;
                }
                x -= n;
                if (x <= 0) break;
                r += @intCast(n);
            }
        }

        /// SkAlphaRuns::add; returns the new offsetX.
        fn runsAdd(self: *Self, x_: i32, start_alpha: u8, middle_count_: i32, stop_alpha: u8, max_value: u8, offset_x: i32) i32 {
            var base: usize = @intCast(offset_x);
            var last_alpha = base;
            var x = x_ - offset_x;
            var middle = middle_count_;
            if (start_alpha != 0) {
                self.breakRuns(base, x, 1);
                const i = base + @as(usize, @intCast(x));
                const tmp: u32 = @as(u32, self.alpha[i]) + start_alpha;
                self.alpha[i] = @truncate(tmp - (tmp >> 8));
                base = i + 1;
                x = 0;
            }
            if (middle != 0) {
                self.breakRuns(base, x, middle);
                base += @intCast(x);
                x = 0;
                while (true) {
                    self.alpha[base] = catchOverflow(@as(u32, self.alpha[base]) + max_value);
                    const n: i32 = self.runs[base];
                    base += @intCast(n);
                    middle -= n;
                    if (middle <= 0) break;
                }
                last_alpha = base;
            }
            if (stop_alpha != 0) {
                self.breakRuns(base, x, 1);
                base += @intCast(x);
                self.alpha[base] +%= stop_alpha;
                last_alpha = base;
            }
            return @intCast(last_alpha);
        }

        fn flush(self: *Self) void {
            if (self.curr_y < self.top) return;
            var x: usize = 0;
            while (self.runs[x] != 0) : (x += @intCast(self.runs[x])) {
                self.alpha[x] = snapAlpha(self.alpha[x]);
            }
            if (!self.runsEmpty()) {
                self.real.blitRuns(self.left, self.curr_y, self.alpha, self.runs);
                self.resetRuns();
                self.offset_x = 0;
            }
            self.curr_y = self.top - 1;
        }

        fn checkY(self: *Self, y: i32) void {
            if (y != self.curr_y) {
                self.flush();
                self.curr_y = y;
            }
        }

        fn check(self: *const Self, x: i32, w: i32) bool {
            return x >= 0 and x + w <= self.width;
        }

        fn flushIfYChanged(self: *Self, y: i32, next_y: i32) void {
            if (self.kind == .mask) return;
            if (fixedFloorToInt(y) != fixedFloorToInt(next_y)) self.flush();
        }

        // AdditiveBlitter's blitAntiH overloads.

        fn addRow(self: *Self, x_: i32, y: i32, antialias_: []const u8) void {
            std.debug.assert(self.kind != .mask);
            self.checkY(y);
            var x = x_ - self.left;
            var antialias = antialias_;
            var len: i32 = @intCast(antialias.len);
            if (x < 0) {
                len += x;
                antialias = antialias[@intCast(@min(-x, @as(i32, @intCast(antialias.len))))..];
                x = 0;
            }
            len = @min(len, self.width - x);
            if (len <= 0) return;
            if (x < self.offset_x) self.offset_x = 0;
            self.offset_x = self.runsAdd(x, 0, len, 0, 0, self.offset_x);
            const ux: usize = @intCast(x);
            const ulen: usize = @intCast(len);
            var i: usize = 0;
            while (i < ulen) {
                const n: usize = @intCast(self.runs[ux + i]);
                for (1..n) |j| {
                    self.runs[ux + i + j] = 1;
                    self.alpha[ux + i + j] = self.alpha[ux + i];
                }
                self.runs[ux + i] = 1;
                i += n;
            }
            for (0..ulen) |k| {
                if (self.kind == .safe_rle) {
                    safelyAddAlpha(&self.alpha[ux + k], antialias[k]);
                } else {
                    addAlpha(&self.alpha[ux + k], antialias[k]);
                }
            }
        }

        fn addOne(self: *Self, x: i32, y: i32, alpha: u8) void {
            switch (self.kind) {
                .mask => if (self.maskAt(x, y)) |p| addAlpha(p, alpha),
                .run_based => {
                    self.checkY(y);
                    const rx = x - self.left;
                    if (rx < self.offset_x) self.offset_x = 0;
                    if (self.check(rx, 1)) self.offset_x = self.runsAdd(rx, 0, 1, 0, alpha, self.offset_x);
                },
                .safe_rle => {
                    self.checkY(y);
                    const rx = x - self.left;
                    if (rx < self.offset_x) self.offset_x = 0;
                    if (self.check(rx, 1)) {
                        self.offset_x = self.runsAdd(rx, 0, 1, 0, 0, self.offset_x);
                        safelyAddAlpha(&self.alpha[@intCast(rx)], alpha);
                    }
                },
            }
        }

        fn addWidth(self: *Self, x: i32, y: i32, w: i32, alpha: u8) void {
            switch (self.kind) {
                .mask => {
                    var i: i32 = 0;
                    while (i < w) : (i += 1) {
                        if (self.maskAt(x + i, y)) |p| addAlpha(p, alpha);
                    }
                },
                .run_based => {
                    self.checkY(y);
                    const rx = x - self.left;
                    if (rx < self.offset_x) self.offset_x = 0;
                    if (self.check(rx, w)) self.offset_x = self.runsAdd(rx, 0, w, 0, alpha, self.offset_x);
                },
                .safe_rle => {
                    self.checkY(y);
                    const rx = x - self.left;
                    if (rx < self.offset_x) self.offset_x = 0;
                    if (self.check(rx, w)) {
                        self.offset_x = self.runsAdd(rx, 0, w, 0, 0, self.offset_x);
                        var i: usize = @intCast(rx);
                        const end: usize = @intCast(rx + w);
                        while (i < end) : (i += @intCast(self.runs[i])) safelyAddAlpha(&self.alpha[i], alpha);
                    }
                },
            }
        }

        // getRealBlitter(): the mask blitter stands in for the real one.

        fn realBlitV(self: *Self, x: i32, y: i32, h: i32, alpha: u8) void {
            if (self.kind != .mask) return self.real.blitV(x, y, h, alpha);
            if (alpha == 0) return;
            var i: i32 = 0;
            while (i < h) : (i += 1) {
                if (self.maskAt(x, y + i)) |p| p.* = alpha;
            }
        }

        fn realBlitRect(self: *Self, x: i32, y: i32, w: i32, h: i32) void {
            if (self.kind != .mask) return self.real.blitRect(x, y, w, h);
            var i: i32 = 0;
            while (i < h) : (i += 1) {
                var j: i32 = 0;
                while (j < w) : (j += 1) {
                    if (self.maskAt(x + j, y + i)) |p| p.* = 0xFF;
                }
            }
        }

        fn realBlitAntiRect(self: *Self, x: i32, y: i32, w: i32, h: i32, left_alpha: u8, right_alpha: u8) void {
            if (self.kind != .mask) return self.real.blitAntiRect(x, y, w, h, left_alpha, right_alpha);
            self.realBlitV(x, y, h, left_alpha);
            self.realBlitV(x + 1 + w, y, h, right_alpha);
            self.realBlitRect(x + 1, y, w, h);
        }

        // The mask blitter has no blitH, blitAntiH with runs or blitAntiH2
        // of its own: those do nothing (they're never reached with a mask).

        fn realBlitH(self: *Self, x: i32, y: i32, w: i32) void {
            if (self.kind != .mask) self.real.blitH(x, y, w);
        }

        fn realBlitRow(self: *Self, x: i32, y: i32, alphas: []const u8) void {
            if (self.kind != .mask) self.real.blitAntiRow(x, y, alphas);
        }

        fn realBlitAntiH2(self: *Self, x: i32, y: i32, a0: u8, a1: u8) void {
            if (self.kind != .mask) self.real.blitAntiH2(x, y, a0, a1);
        }

        // Trapezoids.

        fn blitSingleAlpha(self: *Self, y: i32, x: i32, alpha: u8, full_alpha: u8, use_mask: bool, no_real: bool) void {
            if (use_mask) {
                const p = self.maskAt(x, y) orelse return;
                if (full_alpha == 0xFF and !no_real) {
                    p.* = alpha;
                } else {
                    safelyAddAlpha(p, partialAlpha(alpha, full_alpha));
                }
            } else if (full_alpha == 0xFF and !no_real) {
                self.realBlitV(x, y, 1, alpha);
            } else {
                self.addOne(x, y, partialAlpha(alpha, full_alpha));
            }
        }

        fn blitTwoAlphas(self: *Self, y: i32, x: i32, a1: u8, a2: u8, full_alpha: u8, use_mask: bool, no_real: bool) void {
            if (use_mask) {
                if (self.maskAt(x, y)) |p| safelyAddAlpha(p, a1);
                if (self.maskAt(x + 1, y)) |p| safelyAddAlpha(p, a2);
            } else if (full_alpha == 0xFF and !no_real) {
                self.realBlitAntiH2(x, y, a1, a2);
            } else {
                self.addOne(x, y, a1);
                self.addOne(x + 1, y, a2);
            }
        }

        fn blitFullAlpha(self: *Self, y: i32, x: i32, len: i32, full_alpha: u8, use_mask: bool, no_real: bool) void {
            if (use_mask) {
                var i: i32 = 0;
                while (i < len) : (i += 1) {
                    if (self.maskAt(x + i, y)) |p| safelyAddAlpha(p, full_alpha);
                }
            } else if (full_alpha == 0xFF and !no_real) {
                self.realBlitH(x, y, len);
            } else {
                self.addWidth(x, y, len, full_alpha);
            }
        }

        fn blitAaaTrapezoidRow(self: *Self, y: i32, ul: i32, ur: i32, ll: i32, lr: i32, l_dy: i32, r_dy: i32, full_alpha: u8, use_mask: bool, no_real: bool) !void {
            const big_l = fixedFloorToInt(ul);
            const big_r = fixedCeilToInt(lr);
            const len = big_r - big_l;
            if (len == 1) {
                const alpha = trapezoidToAlpha(ur - ul, lr - ll);
                self.blitSingleAlpha(y, big_l, alpha, full_alpha, use_mask, no_real);
                return;
            }
            if (len <= 0) return;
            const n: usize = @intCast(len);
            try self.scratch.resize(self.allocator, 2 * (n + 1));
            const alphas = self.scratch.items[0 .. n + 1];
            const temp = self.scratch.items[n + 1 ..][0 .. n + 1];
            @memset(alphas[0..n], full_alpha);

            const u_l = fixedFloorToInt(ul);
            const l_l = fixedCeilToInt(ll);
            if (u_l + 2 == l_l) {
                const first = intToFixed(u_l) + fixed1 - ul;
                const second = ll - ul - first;
                const a1 = u8Trunc(@as(i32, full_alpha) - partialTriangleToAlpha(first, l_dy));
                const a2 = partialTriangleToAlpha(second, l_dy);
                alphas[0] = if (alphas[0] > a1) alphas[0] - a1 else 0;
                alphas[1] = if (alphas[1] > a2) alphas[1] - a2 else 0;
            } else {
                computeAlphaBelowLine(temp[@intCast(u_l - big_l)..], ul - intToFixed(u_l), ll - intToFixed(u_l), l_dy, full_alpha);
                var i = u_l;
                while (i < l_l) : (i += 1) {
                    const k: usize = @intCast(i - big_l);
                    alphas[k] = if (alphas[k] > temp[k]) alphas[k] - temp[k] else 0;
                }
            }

            const u_r = fixedFloorToInt(ur);
            const l_r = fixedCeilToInt(lr);
            if (u_r + 2 == l_r) {
                const first = intToFixed(u_r) + fixed1 - ur;
                const second = lr - ur - first;
                const a1 = partialTriangleToAlpha(first, r_dy);
                const a2 = u8Trunc(@as(i32, full_alpha) - partialTriangleToAlpha(second, r_dy));
                alphas[n - 2] = if (alphas[n - 2] > a1) alphas[n - 2] - a1 else 0;
                alphas[n - 1] = if (alphas[n - 1] > a2) alphas[n - 1] - a2 else 0;
            } else {
                computeAlphaAboveLine(temp[@intCast(u_r - big_l)..], ur - intToFixed(u_r), lr - intToFixed(u_r), r_dy, full_alpha);
                var i = u_r;
                while (i < l_r) : (i += 1) {
                    const k: usize = @intCast(i - big_l);
                    alphas[k] = if (alphas[k] > temp[k]) alphas[k] - temp[k] else 0;
                }
            }

            if (use_mask) {
                for (0..n) |i| {
                    if (self.maskAt(big_l + @as(i32, @intCast(i)), y)) |p| safelyAddAlpha(p, alphas[i]);
                }
            } else if (full_alpha == 0xFF and !no_real) {
                self.realBlitRow(big_l, y, alphas[0..n]);
            } else {
                self.addRow(big_l, y, alphas[0..n]);
            }
        }

        fn blitTrapezoidRow(self: *Self, y: i32, ul_: i32, ur_: i32, ll_: i32, lr_: i32, l_dy: i32, r_dy: i32, full_alpha: u8, use_mask: bool, no_real: bool) !void {
            var ul = ul_;
            var ur = ur_;
            var ll = ll_;
            var lr = lr_;
            if (ul > ur) return;
            if (ll > lr) {
                ll = approximateIntersection(ul, ll, ur, lr);
                lr = ll;
            }
            if (ul == ur and ll == lr) return;
            if (ul > ll) std.mem.swap(i32, &ul, &ll);
            if (ur > lr) std.mem.swap(i32, &ur, &lr);

            const join_left = fixedCeilToFixed(ll);
            const join_rite = fixedFloorToFixed(ur);
            if (join_left <= join_rite) {
                if (ul < join_left) {
                    const len = fixedCeilToInt(join_left - ul);
                    if (len == 1) {
                        const alpha = trapezoidToAlpha(join_left - ul, join_left - ll);
                        self.blitSingleAlpha(y, ul >> 16, alpha, full_alpha, use_mask, no_real);
                    } else if (len == 2) {
                        const first = join_left - fixed1 - ul;
                        const second = ll - ul - first;
                        const a1 = partialTriangleToAlpha(first, l_dy);
                        const a2 = u8Trunc(@as(i32, full_alpha) - partialTriangleToAlpha(second, l_dy));
                        self.blitTwoAlphas(y, ul >> 16, a1, a2, full_alpha, use_mask, no_real);
                    } else {
                        try self.blitAaaTrapezoidRow(y, ul, join_left, ll, join_left, l_dy, max_s32, full_alpha, use_mask, no_real);
                    }
                }
                if (join_left < join_rite) {
                    self.blitFullAlpha(y, fixedFloorToInt(join_left), fixedFloorToInt(join_rite - join_left), full_alpha, use_mask, no_real);
                }
                if (lr > join_rite) {
                    const len = fixedCeilToInt(lr - join_rite);
                    if (len == 1) {
                        const alpha = trapezoidToAlpha(ur - join_rite, lr - join_rite);
                        self.blitSingleAlpha(y, join_rite >> 16, alpha, full_alpha, use_mask, no_real);
                    } else if (len == 2) {
                        const first = join_rite + fixed1 - ur;
                        const second = lr - ur - first;
                        const a1 = u8Trunc(@as(i32, full_alpha) - partialTriangleToAlpha(first, r_dy));
                        const a2 = partialTriangleToAlpha(second, r_dy);
                        self.blitTwoAlphas(y, join_rite >> 16, a1, a2, full_alpha, use_mask, no_real);
                    } else {
                        try self.blitAaaTrapezoidRow(y, join_rite, ur, join_rite, lr, max_s32, r_dy, full_alpha, use_mask, no_real);
                    }
                }
            } else {
                try self.blitAaaTrapezoidRow(y, ul, ur, ll, lr, l_dy, r_dy, full_alpha, use_mask, no_real);
            }
        }

        // aaa_walk_convex_edges.
        fn walkConvex(self: *Self, prev_head: *Edge, stop_y: i32, left_bound: i32, rite_bound: i32) !void {
            const use_mask = self.kind == .mask;
            var left_e = prev_head.next.?;
            var rite_e = left_e.next.?;
            var curr_e = rite_e.next.?;
            var y = @max(left_e.upper_y, rite_e.upper_y);

            while (true) {
                while (left_e.lower_y <= y) {
                    if (!left_e.update()) {
                        if (fixedFloorToInt(curr_e.upper_y) >= stop_y) return;
                        left_e = curr_e;
                        curr_e = curr_e.next.?;
                    }
                }
                while (rite_e.lower_y <= y) {
                    if (!rite_e.update()) {
                        if (fixedFloorToInt(curr_e.upper_y) >= stop_y) return;
                        rite_e = curr_e;
                        curr_e = curr_e.next.?;
                    }
                }
                if (fixedFloorToInt(y) >= stop_y) return;

                left_e.goY(y);
                rite_e.goY(y);
                if (left_e.x > rite_e.x or (left_e.x == rite_e.x and left_e.dx > rite_e.dx)) {
                    std.mem.swap(*Edge, &left_e, &rite_e);
                }

                var local_bot_fixed = @min(left_e.lower_y, rite_e.lower_y);
                if (isSmoothEnough3(left_e, rite_e, curr_e, stop_y)) {
                    local_bot_fixed = fixedCeilToFixed(local_bot_fixed);
                }
                local_bot_fixed = @min(local_bot_fixed, intToFixed(stop_y));

                var left = @max(left_bound, left_e.x);
                const d_left = left_e.dx;
                var rite = @min(rite_bound, rite_e.x);
                const d_rite = rite_e.dx;
                if ((d_left | d_rite) == 0) {
                    const full_left = fixedCeilToInt(left);
                    const full_rite = fixedFloorToInt(rite);
                    const partial_left = intToFixed(full_left) -% left;
                    const partial_rite = rite -% intToFixed(full_rite);
                    const full_top = fixedCeilToInt(y);
                    const full_bot = fixedFloorToInt(local_bot_fixed);
                    var partial_top = intToFixed(full_top) -% y;
                    var partial_bot = local_bot_fixed -% intToFixed(full_bot);
                    if (full_top > full_bot) {
                        partial_top -%= fixed1 -% partial_bot;
                        partial_bot = 0;
                    }

                    if (full_rite >= full_left) {
                        if (partial_top > 0) {
                            if (partial_left > 0) {
                                self.addOne(full_left - 1, full_top - 1, fixedToAlpha(fixedMul(partial_top, partial_left)));
                            }
                            self.addWidth(full_left, full_top - 1, full_rite - full_left, fixedToAlpha(partial_top));
                            if (partial_rite > 0) {
                                self.addOne(full_rite, full_top - 1, fixedToAlpha(fixedMul(partial_top, partial_rite)));
                            }
                            self.flushIfYChanged(y, y +% partial_top);
                        }
                        if (full_bot > full_top and (full_rite > full_left or fixedToAlpha(partial_left) > 0 or fixedToAlpha(partial_rite) > 0)) {
                            self.realBlitAntiRect(full_left - 1, full_top, full_rite - full_left, full_bot - full_top, fixedToAlpha(partial_left), fixedToAlpha(partial_rite));
                        }
                        if (partial_bot > 0) {
                            if (partial_left > 0) {
                                self.addOne(full_left - 1, full_bot, fixedToAlpha(fixedMul(partial_bot, partial_left)));
                            }
                            self.addWidth(full_left, full_bot, full_rite - full_left, fixedToAlpha(partial_bot));
                            if (partial_rite > 0) {
                                self.addOne(full_rite, full_bot, fixedToAlpha(fixedMul(partial_bot, partial_rite)));
                            }
                        }
                    } else {
                        const width = rite -% left;
                        if (width > 0) {
                            if (partial_top > 0) {
                                self.addWidth(full_left - 1, full_top - 1, 1, fixedToAlpha(fixedMul(partial_top, width)));
                                self.flushIfYChanged(y, y +% partial_top);
                            }
                            if (full_bot > full_top) {
                                self.realBlitV(full_left - 1, full_top, full_bot - full_top, fixedToAlpha(width));
                            }
                            if (partial_bot > 0) {
                                self.addWidth(full_left - 1, full_bot, 1, fixedToAlpha(fixedMul(partial_bot, width)));
                            }
                        }
                    }
                    y = local_bot_fixed;
                } else {
                    const snap_digit: i32 = fixed1 >> 4;
                    const snap_half: i32 = snap_digit >> 1;
                    const snap_mask: i32 = -1 ^ (snap_digit - 1);
                    left +%= snap_half;
                    rite +%= snap_half;

                    var count = fixedCeilToInt(local_bot_fixed) - fixedFloorToInt(y);
                    if (count > 1) {
                        if (fixedFloorToFixed(y) != y) {
                            count -= 1;
                            const next_y = fixedCeilToFixed(y +% 1);
                            const d_y = next_y -% y;
                            const next_left = left +% fixedMul(d_left, d_y);
                            const next_rite = rite +% fixedMul(d_rite, d_y);
                            try self.blitTrapezoidRow(y >> 16, left & snap_mask, rite & snap_mask, next_left & snap_mask, next_rite & snap_mask, left_e.dy, rite_e.dy, partialAlphaFixed(0xFF, d_y), use_mask, false);
                            self.flushIfYChanged(y, next_y);
                            left = next_left;
                            rite = next_rite;
                            y = next_y;
                        }
                        while (count > 1) {
                            count -= 1;
                            const next_y = y +% fixed1;
                            const next_left = left +% d_left;
                            const next_rite = rite +% d_rite;
                            try self.blitTrapezoidRow(y >> 16, left & snap_mask, rite & snap_mask, next_left & snap_mask, next_rite & snap_mask, left_e.dy, rite_e.dy, 0xFF, use_mask, false);
                            self.flushIfYChanged(y, next_y);
                            left = next_left;
                            rite = next_rite;
                            y = next_y;
                        }
                    }
                    const d_y = local_bot_fixed -% y;
                    const next_left = @max(left +% fixedMul(d_left, d_y), left_bound +% snap_half);
                    const next_rite = @min(rite +% fixedMul(d_rite, d_y), rite_bound +% snap_half);
                    try self.blitTrapezoidRow(y >> 16, left & snap_mask, rite & snap_mask, next_left & snap_mask, next_rite & snap_mask, left_e.dy, rite_e.dy, partialAlphaFixed(0xFF, d_y), use_mask, false);
                    self.flushIfYChanged(y, local_bot_fixed);
                    left = next_left -% snap_half;
                    rite = next_rite -% snap_half;
                    y = local_bot_fixed;
                }
                left_e.x = left;
                rite_e.x = rite;
                left_e.y = y;
                rite_e.y = y;
            }
        }

        // aaa_walk_edges, for paths that are not convex (canvas has no
        // inverse fills).
        fn walkEdges(self: *Self, prev_head: *Edge, next_tail: *Edge, fill: FillType, start_y: i32, stop_y: i32, left_clip: i32, right_clip: i32, force_rle: bool, skip_intersect: bool) !void {
            const use_mask = self.kind == .mask;
            prev_head.x = left_clip;
            prev_head.upper_x = left_clip;
            next_tail.x = right_clip;
            next_tail.upper_x = right_clip;
            var y = @max(prev_head.next.?.upper_y, intToFixed(start_y));
            var next_next_y: i32 = max_s32;
            {
                var edge = prev_head.next.?;
                while (edge.upper_y <= y) : (edge = edge.next.?) {
                    edge.goY(y);
                    updateNextNextY(edge.lower_y, y, &next_next_y);
                }
                updateNextNextY(edge.upper_y, y, &next_next_y);
            }
            const winding_mask: i32 = if (fill == .even_odd) 1 else -1;

            while (true) {
                var w: i32 = 0;
                var in_interval = false;
                var prev_x = prev_head.x;
                var next_y = @min(next_next_y, fixedCeilToFixed(y +% 1));
                var curr_e = prev_head.next.?;
                var left_e = prev_head;
                var left = left_clip;
                var left_dy: i32 = 0;
                var prev_rite = fixedFloorToInt(left_clip);
                next_next_y = max_s32;

                var y_shift: u5 = 0;
                if (((next_y -% y) & (fixed1 >> 2)) != 0) {
                    y_shift = 2;
                    next_y = y +% (fixed1 >> 2);
                } else if (((next_y -% y) & (fixed1 >> 1)) != 0) {
                    y_shift = 1;
                }
                const full_alpha = fixedToAlpha(next_y -% y);
                const no_real_blitter = force_rle;

                while (curr_e.upper_y <= y) {
                    w +%= curr_e.winding;
                    const prev_in_interval = in_interval;
                    in_interval = (w & winding_mask) != 0;
                    const is_left = in_interval and !prev_in_interval;
                    const is_rite = !in_interval and prev_in_interval;

                    if (is_rite) {
                        var rite = curr_e.x;
                        curr_e.goYShift(next_y, y_shift);
                        const next_left = @max(left_clip, left_e.x);
                        rite = @min(right_clip, rite);
                        const next_rite = @min(right_clip, curr_e.x);
                        const too_close = no_real_blitter or (full_alpha == 0xFF and
                            (edgesTooCloseRite(prev_rite, left, left_e.x) or edgesTooClose(curr_e, curr_e.next, next_y)));
                        try self.blitTrapezoidRow(y >> 16, left, rite, next_left, next_rite, left_dy, curr_e.dy, full_alpha, use_mask, too_close);
                        prev_rite = fixedCeilToInt(@max(rite, curr_e.x));
                    } else {
                        if (is_left) {
                            left = @max(curr_e.x, left_clip);
                            left_dy = curr_e.dy;
                            left_e = curr_e;
                        }
                        curr_e.goYShift(next_y, y_shift);
                    }

                    const next = curr_e.next.?;
                    while (curr_e.lower_y <= next_y) {
                        if (curr_e.curve_count < 0) {
                            curr_e.keepContinuousCubic();
                            if (!curr_e.updateCubic()) break;
                        } else if (curr_e.curve_count > 0) {
                            curr_e.keepContinuousQuad();
                            if (!curr_e.updateQuadratic()) break;
                        } else {
                            break;
                        }
                    }
                    if (curr_e.lower_y <= next_y) {
                        removeEdge(curr_e);
                    } else {
                        updateNextNextY(curr_e.lower_y, next_y, &next_next_y);
                        const new_x = curr_e.x;
                        if (new_x < prev_x) {
                            backwardInsertEdgeBasedOnX(curr_e);
                        } else {
                            prev_x = new_x;
                        }
                        if (!skip_intersect) checkIntersection(curr_e, next_y, &next_next_y);
                    }
                    curr_e = next;
                }

                if (in_interval) {
                    const too_close = no_real_blitter or (full_alpha == 0xFF and edgesTooClose(left_e.prev, left_e, next_y));
                    try self.blitTrapezoidRow(y >> 16, left, right_clip, @max(left_clip, left_e.x), right_clip, left_dy, 0, full_alpha, use_mask, too_close);
                }
                if (force_rle) self.flushIfYChanged(y, next_y);

                y = next_y;
                if (y >= intToFixed(stop_y)) return;
                insertNewEdges(curr_e, y, &next_next_y);
            }
        }
    };
}

fn isSmoothEnough(this_edge: *const Edge, next_edge: *const Edge) bool {
    if (this_edge.curve_count < 0) {
        const ddshift: u5 = @intCast(this_edge.curve_shift);
        return abs32(this_edge.cdx) >> 1 >= abs32(this_edge.cddx) >> ddshift and
            abs32(this_edge.cdy) >> 1 >= abs32(this_edge.cddy) >> ddshift and
            (this_edge.cdy -% (this_edge.cddy >> ddshift)) >> @intCast(this_edge.to_fixed_shift) >= fixed1;
    }
    if (this_edge.curve_count > 0) {
        return abs32(this_edge.qdx) >> 1 >= abs32(this_edge.qddx) and
            abs32(this_edge.qdy) >> 1 >= abs32(this_edge.qddy) and
            (this_edge.qdy -% this_edge.qddy) >> @intCast(this_edge.curve_shift) >= fixed1;
    }
    return abs32(satSub(next_edge.dx, this_edge.dx)) <= fixed1 and
        next_edge.lower_y -% next_edge.upper_y >= fixed1;
}

fn isSmoothEnough3(left_e: *const Edge, rite_e: *const Edge, curr_e_: *const Edge, stop_y: i32) bool {
    var curr_e = curr_e_;
    if (curr_e.upper_y >= leftShift(stop_y, 16)) return false;
    if (left_e.lower_y +% fixed1 < rite_e.lower_y) return isSmoothEnough(left_e, curr_e);
    if (left_e.lower_y > rite_e.lower_y +% fixed1) return isSmoothEnough(rite_e, curr_e);
    var next_curr_e: *const Edge = curr_e.next.?;
    if (next_curr_e.upper_y >= leftShift(stop_y, 16)) return false;
    if (next_curr_e.upper_x < curr_e.upper_x) std.mem.swap(*const Edge, &curr_e, &next_curr_e);
    return isSmoothEnough(left_e, curr_e) and isSmoothEnough(rite_e, next_curr_e);
}

fn updateNextNextY(y: i32, next_y: i32, next_next_y: *i32) void {
    if (y > next_y and y < next_next_y.*) next_next_y.* = y;
}

fn checkIntersection(edge: *const Edge, next_y: i32, next_next_y: *i32) void {
    const prev = edge.prev.?;
    if (prev.prev != null and prev.x +% prev.dx > edge.x +% edge.dx) {
        next_next_y.* = next_y +% (fixed1 >> default_accuracy);
    }
}

fn checkIntersectionFwd(edge: *const Edge, next_y: i32, next_next_y: *i32) void {
    const next = edge.next.?;
    if (next.next != null and edge.x +% edge.dx > next.x +% next.dx) {
        next_next_y.* = next_y +% (fixed1 >> default_accuracy);
    }
}

fn removeEdge(edge: *Edge) void {
    edge.prev.?.next = edge.next;
    edge.next.?.prev = edge.prev;
}

fn insertEdgeAfter(edge: *Edge, after_me: *Edge) void {
    edge.prev = after_me;
    edge.next = after_me.next;
    after_me.next.?.prev = edge;
    after_me.next = edge;
}

fn backwardInsertEdgeBasedOnX(edge: *Edge) void {
    const x = edge.x;
    var prev = edge.prev.?;
    while (prev.prev != null and prev.x > x) prev = prev.prev.?;
    if (prev.next != edge) {
        removeEdge(edge);
        insertEdgeAfter(edge, prev);
    }
}

fn backwardInsertStart(prev_: *Edge, x: i32) *Edge {
    var prev = prev_;
    while (prev.prev != null and prev.x > x) prev = prev.prev.?;
    return prev;
}

fn insertNewEdges(new_edge_: *Edge, y: i32, next_next_y: *i32) void {
    var new_edge = new_edge_;
    if (new_edge.upper_y > y) {
        updateNextNextY(new_edge.upper_y, y, next_next_y);
        return;
    }
    const prev = new_edge.prev.?;
    if (prev.x <= new_edge.x) {
        while (new_edge.upper_y <= y) {
            checkIntersection(new_edge, y, next_next_y);
            updateNextNextY(new_edge.lower_y, y, next_next_y);
            new_edge = new_edge.next.?;
        }
        updateNextNextY(new_edge.upper_y, y, next_next_y);
        return;
    }
    var start = backwardInsertStart(prev, new_edge.x);
    while (true) {
        const next = new_edge.next.?;
        const already_placed = while (true) {
            if (start.next == new_edge) break true;
            const after = start.next.?;
            if (after.x >= new_edge.x) break false;
            start = after;
        };
        if (!already_placed) {
            removeEdge(new_edge);
            insertEdgeAfter(new_edge, start);
        }
        checkIntersection(new_edge, y, next_next_y);
        checkIntersectionFwd(new_edge, y, next_next_y);
        updateNextNextY(new_edge.lower_y, y, next_next_y);
        start = new_edge;
        new_edge = next;
        if (!(new_edge.upper_y <= y)) break;
    }
    updateNextNextY(new_edge.upper_y, y, next_next_y);
}

fn edgesTooClose(prev_: ?*const Edge, next_: ?*const Edge, lower_y: i32) bool {
    const prev = prev_ orelse return false;
    const next = next_ orelse return false;
    return next.upper_y < lower_y and prev.x +% fixed1 >= next.x -% abs32(next.dx);
}

fn edgesTooCloseRite(prev_rite: i32, ul: i32, ll: i32) bool {
    return prev_rite > fixedFloorToInt(ul) or prev_rite > fixedFloorToInt(ll);
}

// Sorting (SkTSort.h's introsort, with compare_edges).

fn edgeLess(a: *const Edge, b: *const Edge) bool {
    if (a.upper_y != b.upper_y) return a.upper_y < b.upper_y;
    if (a.x != b.x) return a.x < b.x;
    return a.dx < b.dx;
}

fn heapSiftUp(array: []*Edge, root_: usize, bottom: usize) void {
    var root = root_;
    const x = array[root - 1];
    const start = root;
    var j = root << 1;
    while (j <= bottom) {
        if (j < bottom and edgeLess(array[j - 1], array[j])) j += 1;
        array[root - 1] = array[j - 1];
        root = j;
        j = root << 1;
    }
    j = root >> 1;
    while (j >= start) {
        if (edgeLess(array[j - 1], x)) {
            array[root - 1] = array[j - 1];
            root = j;
            j = root >> 1;
        } else break;
    }
    array[root - 1] = x;
}

fn heapSiftDown(array: []*Edge, root_: usize, bottom: usize) void {
    var root = root_;
    const x = array[root - 1];
    var child = root << 1;
    while (child <= bottom) {
        if (child < bottom and edgeLess(array[child - 1], array[child])) child += 1;
        if (edgeLess(x, array[child - 1])) {
            array[root - 1] = array[child - 1];
            root = child;
            child = root << 1;
        } else break;
    }
    array[root - 1] = x;
}

fn heapSort(array: []*Edge) void {
    const count = array.len;
    var i = count >> 1;
    while (i > 0) : (i -= 1) heapSiftDown(array, i, count);
    i = count - 1;
    while (i > 0) : (i -= 1) {
        std.mem.swap(*Edge, &array[0], &array[i]);
        heapSiftUp(array, 1, i);
    }
}

fn insertionSort(array: []*Edge) void {
    var next: usize = 1;
    while (next < array.len) : (next += 1) {
        if (!edgeLess(array[next], array[next - 1])) continue;
        const insert = array[next];
        var hole = next;
        while (true) {
            array[hole] = array[hole - 1];
            hole -= 1;
            if (!(0 < hole and edgeLess(insert, array[hole - 1]))) break;
        }
        array[hole] = insert;
    }
}

fn partition(array: []*Edge, pivot: usize) usize {
    const right = array.len - 1;
    const pivot_value = array[pivot];
    std.mem.swap(*Edge, &array[pivot], &array[right]);
    var new_pivot: usize = 0;
    var left: usize = 0;
    while (left < right) : (left += 1) {
        if (edgeLess(array[left], pivot_value)) {
            std.mem.swap(*Edge, &array[left], &array[new_pivot]);
            new_pivot += 1;
        }
    }
    std.mem.swap(*Edge, &array[new_pivot], &array[right]);
    return new_pivot;
}

fn introSort(depth_: i32, array_: []*Edge) void {
    var depth = depth_;
    var array = array_;
    while (true) {
        if (array.len <= 32) return insertionSort(array);
        if (depth == 0) return heapSort(array);
        depth -= 1;
        const middle = (array.len - 1) >> 1;
        const pivot = partition(array, middle);
        introSort(depth, array[0..pivot]);
        array = array[pivot + 1 ..];
    }
}

fn sortEdges(list: []*Edge) void {
    const n = list.len;
    if (n <= 1) return;
    const v: u32 = @intCast(n - 1);
    const depth: i32 = 2 * (32 - @as(i32, @clz(v - 1)));
    introSort(depth, list);
}

// The entry point (SkScan::AntiFillPath and SkScan::AAAFillPath).

// Pixel centers (SkEdge.cpp, SkScan_Path.cpp).

/// SkEdge, SkQuadraticEdge and SkCubicEdge: an edge stepped a row at a time
/// at pixel centers.
const CenterEdge = struct {
    x: i32 = 0,
    dx: i32 = 0,
    first_y: i32 = 0,
    last_y: i32 = 0,
    winding: i32 = 1,
    /// Positive for the lines left of a quadratic, negative for a cubic's.
    curve_count: i32 = 0,
    curve_shift: u5 = 0,
    d_shift: u5 = 0,
    cx: Forward = .{},
    cy: Forward = .{},

    /// One coordinate's forward differences.
    const Forward = struct {
        at: i32 = 0,
        d: i32 = 0,
        dd: i32 = 0,
        ddd: i32 = 0,
        last: i32 = 0,

        fn quad(a: i32, b: i32, c: i32, shift: u5) Forward {
            const k = leftShift(a -% b -% b +% c, 9);
            const m = fdot6ToFixed(b -% a);
            return .{ .at = fdot6ToFixed(a), .d = m +% (k >> shift), .dd = k >> (shift - 1), .last = fdot6ToFixed(c) };
        }

        fn cubic(p: [4]i32, shift: u5, up: u5) Forward {
            const b = leftShift(3 *% (p[1] -% p[0]), up);
            const c = leftShift(3 *% (p[0] -% p[1] -% p[1] +% p[2]), up);
            const d = leftShift(p[3] +% 3 *% (p[1] -% p[2]) -% p[0], up);
            return .{
                .at = fdot6ToFixed(p[0]),
                .d = b +% (c >> shift) +% (d >> (2 * shift)),
                .dd = 2 *% c +% ((3 *% d) >> (shift - 1)),
                .ddd = (3 *% d) >> (shift - 1),
                .last = fdot6ToFixed(p[3]),
            };
        }
    };

    fn fdot6(v: f32) i32 {
        return floatToInt(v * 64);
    }

    /// The rows whose centers the line crosses, and x at the first of them.
    fn setSpan(e: *CenterEdge, x0: i32, y0: i32, x1: i32, y1: i32) bool {
        const top = fdot6Round(y0);
        const bottom = fdot6Round(y1);
        if (top >= bottom) return false;
        const slope = fdot6Div(x1 -% x0, y1 -% y0);
        const dy = (leftShift(top, 6) +% 32) -% y0;
        e.x = fdot6ToFixed(x0 +% fixedMul(slope, dy));
        e.dx = slope;
        e.first_y = top;
        e.last_y = bottom - 1;
        return true;
    }

    fn setLine(e: *CenterEdge, p0: Point, p1: Point) bool {
        const y0 = fdot6(p0.y);
        const y1 = fdot6(p1.y);
        if (y0 <= y1) return e.setSpan(fdot6(p0.x), y0, fdot6(p1.x), y1);
        e.winding = -1;
        return e.setSpan(fdot6(p1.x), y1, fdot6(p0.x), y0);
    }

    fn setQuadratic(e: *CenterEdge, pts: [3]Point) bool {
        var x: [3]i32 = undefined;
        var y: [3]i32 = undefined;
        for (pts, 0..) |p, i| {
            x[i] = fdot6(p.x);
            y[i] = fdot6(p.y);
        }
        if (y[0] > y[2]) {
            std.mem.swap(i32, &x[0], &x[2]);
            std.mem.swap(i32, &y[0], &y[2]);
            e.winding = -1;
        }
        if (fdot6Round(y[0]) == fdot6Round(y[2])) return false;
        const dx = (leftShift(x[1], 1) -% x[0] -% x[2]) >> 2;
        const dy = (leftShift(y[1], 1) -% y[0] -% y[2]) >> 2;
        const shift: u5 = @intCast(std.math.clamp(diffToShift(dx, dy, 0), 1, max_coeff_shift));
        e.curve_count = @as(i32, 1) << shift;
        e.curve_shift = shift - 1;
        e.cx = .quad(x[0], x[1], x[2], shift);
        e.cy = .quad(y[0], y[1], y[2], shift);
        return e.update();
    }

    fn setCubic(e: *CenterEdge, pts: [4]Point) bool {
        var x: [4]i32 = undefined;
        var y: [4]i32 = undefined;
        for (pts, 0..) |p, i| {
            x[i] = fdot6(p.x);
            y[i] = fdot6(p.y);
        }
        if (y[0] > y[3]) {
            std.mem.reverse(i32, &x);
            std.mem.reverse(i32, &y);
            e.winding = -1;
        }
        if (fdot6Round(y[0]) == fdot6Round(y[3])) return false;
        const dx = cubicDeltaFromLine(x[0], x[1], x[2], x[3]);
        const dy = cubicDeltaFromLine(y[0], y[1], y[2], y[3]);
        const shift: u5 = @intCast(@min(diffToShift(dx, dy, 2) + 1, max_coeff_shift));
        // Up as far as the coefficients allow, the rest taken back per step.
        const up: u5 = if (shift < 4) 10 - shift else 6;
        e.curve_count = -(@as(i32, 1) << shift);
        e.curve_shift = shift;
        e.d_shift = if (shift < 4) 0 else shift - 4;
        e.cx = .cubic(x, shift, up);
        e.cy = .cubic(y, shift, up);
        return e.update();
    }

    /// The curve's next line that crosses a pixel center, if any is left.
    fn update(e: *CenterEdge) bool {
        while (e.curve_count != 0) {
            const x = e.cx.at;
            const y = e.cy.at;
            const cubic = e.curve_count < 0;
            e.curve_count += if (cubic) 1 else -1;
            for ([_]*Forward{ &e.cx, &e.cy }) |f| {
                if (e.curve_count == 0) {
                    f.at = f.last;
                } else if (cubic) {
                    f.at +%= f.d >> e.d_shift;
                    f.d +%= f.dd >> e.curve_shift;
                    f.dd +%= f.ddd;
                } else {
                    f.at +%= f.d >> e.curve_shift;
                    f.d +%= f.dd;
                }
            }
            if (cubic and e.cy.at < y) e.cy.at = y;
            if (e.setSpan(x >> 10, y >> 10, e.cx.at >> 10, e.cy.at >> 10)) return true;
        }
        return false;
    }

    fn startsBefore(_: void, a: CenterEdge, b: CenterEdge) bool {
        return a.first_y < b.first_y;
    }
};

/// SkScan::FillPath: the pixels whose centers are inside `path`, whole.
pub fn fillPathCenters(allocator: Allocator, path: skgeom.Path, fill: FillType, clip: IRect, sink: anytype) !void {
    if (path.points.len == 0) return;
    const bounds = Rect.bounds(path.points);
    if (!std.math.isFinite(bounds.left) or !std.math.isFinite(bounds.top) or
        !std.math.isFinite(bounds.right) or !std.math.isFinite(bounds.bottom)) return;
    const ir = safeRoundOut(bounds);
    if (ir.intersect(clip) == null) return;

    var builder: EdgeBuilderOf(CenterEdge) = .{ .allocator = allocator };
    defer builder.edges.deinit(allocator);
    _ = try builder.build(path, if (clip.contains(ir)) null else .{
        .left = @floatFromInt(clip.left),
        .top = @floatFromInt(clip.top),
        .right = @floatFromInt(clip.right),
        .bottom = @floatFromInt(clip.bottom),
    }, false);
    const edges = builder.edges.items;
    std.mem.sort(CenterEdge, edges, {}, CenterEdge.startsBefore);

    var active: std.ArrayList(*CenterEdge) = .empty;
    defer active.deinit(allocator);
    const mask: i32 = if (fill == .even_odd) 1 else -1;
    var waiting: usize = 0;
    var y = @max(ir.top, clip.top);
    while (y < @min(ir.bottom, clip.bottom)) : (y += 1) {
        while (waiting < edges.len and edges[waiting].first_y <= y) : (waiting += 1) {
            try active.append(allocator, &edges[waiting]);
        }
        // Nearly in order already.
        const row = active.items;
        for (1..@max(row.len, 1)) |i| {
            var j = i;
            while (j > 0 and row[j - 1].x > row[j].x) : (j -= 1) std.mem.swap(*CenterEdge, &row[j - 1], &row[j]);
        }
        var winding: i32 = 0;
        var left: i32 = 0;
        for (row) |e| {
            const x = std.math.clamp(fixedRoundToInt(e.x), clip.left, clip.right);
            if (winding & mask == 0) left = x;
            winding += e.winding;
            if (winding & mask == 0 and x > left) sink.blitRun(left, y, x - left, 255);
        }
        if (winding & mask != 0 and clip.right > left) sink.blitRun(left, y, clip.right - left, 255);
        var kept: usize = 0;
        for (row) |e| {
            if (e.last_y > y) {
                e.x +%= e.dx;
            } else if (!e.update()) continue;
            row[kept] = e;
            kept += 1;
        }
        active.shrinkRetainingCapacity(kept);
    }
}

pub const FillOptions = struct {
    fill: FillType = .winding,
    /// The path's convexity as Skia computes it.
    convex: bool,
    /// The device clip: the canvas bounds, or a clip rectangle.
    clip: IRect,
    /// Set when an antialiased clip path is in effect (SkAAClip asks for
    /// run-length coverage).
    force_rle: bool = false,
};

/// Fills `path` (device space) the way Skia's software rasterizer does
/// with anti-aliasing on, making `sink` the same blitter calls (see
/// RealBlitter; `coverage` adapts a sink that takes coverage only).
pub fn fillPath(allocator: Allocator, path: skgeom.Path, opts: FillOptions, sink: anytype) !void {
    if (path.points.len == 0) return;
    const bounds = Rect.bounds(path.points);
    if (!std.math.isFinite(bounds.left) or !std.math.isFinite(bounds.top) or
        !std.math.isFinite(bounds.right) or !std.math.isFinite(bounds.bottom)) return;
    // SkScan::AntiFillPath: safeRoundOut, then the clip.
    const ir = safeRoundOut(bounds);
    if (ir.isEmpty()) return;
    const clipped_ir = ir.intersect(opts.clip) orelse return;
    // Coordinates that don't fit 16.16 with two bits of supersampling
    // take Skia's non-AA path; canvases are never that large.
    if (overflowsShortShift(clipped_ir)) return;

    const contained = opts.clip.contains(ir);
    var real: RealBlitter(@TypeOf(sink)) = .{
        .sink = sink,
        .clip = if (contained) null else opts.clip,
        .cut_x = ir.left < opts.clip.left or ir.right > opts.clip.right,
    };

    const kind: Kind = if (canHandleRect(ir) and !opts.force_rle)
        .mask
    else if (opts.convex) .run_based else .safe_rle;

    // try_blit_fat_anti_rect, tried only where the mask would be used.
    if (kind == .mask) {
        if (isRect(path)) |rect| {
            const c: Rect = .{
                .left = @max(rect.left, @as(f32, @floatFromInt(opts.clip.left))),
                .top = @max(rect.top, @as(f32, @floatFromInt(opts.clip.top))),
                .right = @min(rect.right, @as(f32, @floatFromInt(opts.clip.right))),
                .bottom = @min(rect.bottom, @as(f32, @floatFromInt(opts.clip.bottom))),
            };
            if (!(c.left < c.right and c.top < c.bottom)) return;
            if (roundOut(c).width() >= 3) {
                real.blitFatAntiRect(c);
                return;
            }
        }
    }

    var scanner: Scanner(@TypeOf(sink)) = .{ .kind = kind, .real = &real, .allocator = allocator };
    defer scanner.deinit();
    switch (kind) {
        .mask => try scanner.initMask(ir, opts.clip),
        .run_based, .safe_rle => try scanner.initRuns(ir, opts.clip),
    }

    var builder: EdgeBuilder = .{ .allocator = allocator };
    defer builder.edges.deinit(allocator);
    const clip_rect: Rect = .{
        .left = @floatFromInt(opts.clip.left),
        .top = @floatFromInt(opts.clip.top),
        .right = @floatFromInt(opts.clip.right),
        .bottom = @floatFromInt(opts.clip.bottom),
    };
    _ = try builder.build(path, if (contained) null else clip_rect, !opts.convex);
    const count = builder.edges.items.len;
    if (count > 0) {
        const list = try allocator.alloc(*Edge, count);
        defer allocator.free(list);
        for (builder.edges.items, 0..) |*e, i| list[i] = e;
        sortEdges(list);
        for (1..count) |i| {
            list[i - 1].next = list[i];
            list[i].prev = list[i - 1];
        }
        var head: Edge = .{ .upper_y = min_s32, .lower_y = min_s32, .x = min_s32, .dx = 0, .dy = max_s32, .upper_x = min_s32 };
        var tail: Edge = .{ .upper_y = max_s32, .lower_y = max_s32, .x = max_s32, .dx = 0, .dy = max_s32, .upper_x = max_s32 };
        head.next = list[0];
        list[0].prev = &head;
        tail.prev = list[count - 1];
        list[count - 1].next = &tail;

        var start_y = ir.top;
        var stop_y = ir.bottom;
        if (!contained and start_y < opts.clip.top) start_y = opts.clip.top;
        if (!contained and stop_y > opts.clip.bottom) stop_y = opts.clip.bottom;

        var left_bound = intToFixed(opts.clip.left);
        var right_bound = intToFixed(opts.clip.right);
        if (kind == .mask) {
            const rir = roundOut(bounds);
            left_bound = @max(left_bound, intToFixed(rir.left));
            right_bound = @min(right_bound, intToFixed(rir.right));
        }
        if (opts.convex and count >= 2) {
            try scanner.walkConvex(&head, stop_y, left_bound, right_bound);
        } else {
            const skip_intersect = path.points.len > @as(usize, @intCast(@max(0, (stop_y - start_y) * 2)));
            try scanner.walkEdges(&head, &tail, opts.fill, start_y, stop_y, left_bound, right_bound, opts.force_rle, skip_intersect);
        }
    }
    scanner.finish();
}

/// SkRect::roundOut.
fn roundOut(r: Rect) IRect {
    return .{
        .left = floatToInt(@floor(r.left)),
        .top = floatToInt(@floor(r.top)),
        .right = floatToInt(@ceil(r.right)),
        .bottom = floatToInt(@ceil(r.bottom)),
    };
}

/// SkScan's safeRoundOut: roundOut (saturating), kept inside
/// +-(SK_MaxS32 >> 2) so a huge rect is not taken for an empty one.
fn safeRoundOut(r: Rect) IRect {
    const limit: i32 = max_s32 >> 2;
    const sat = struct {
        fn f(v: f32) i32 {
            if (std.math.isNan(v)) return 0;
            if (v >= 2147483647.0) return max_s32;
            if (v <= -2147483648.0) return std.math.minInt(i32);
            return @intFromFloat(v);
        }
    }.f;
    return .{
        .left = @max(sat(@floor(r.left)), -limit),
        .top = @max(sat(@floor(r.top)), -limit),
        .right = @min(sat(@ceil(r.right)), limit),
        .bottom = @min(sat(@ceil(r.bottom)), limit),
    };
}

/// rect_overflows_short_shift with SK_SUPERSAMPLE_SHIFT.
fn overflowsShortShift(r: IRect) bool {
    const f = struct {
        fn f(v: i32) bool {
            return v < -8192 or v > 8191;
        }
    }.f;
    return f(r.left) or f(r.top) or f(r.right) or f(r.bottom);
}

const testing = std.testing;

/// Coverage, composited source-over into an alpha-only image, as an
/// opaque black fill on a transparent canvas leaves it.
const TestImage = struct {
    width: i32,
    height: i32,
    alpha: []u8,

    fn blend(self: *TestImage, x: i32, y: i32, a: u8) void {
        if (x < 0 or y < 0 or x >= self.width or y >= self.height) return;
        const d = &self.alpha[@intCast(y * self.width + x)];
        const inv: u32 = 255 - @as(u32, a);
        const prod = @as(u32, d.*) * inv + 128;
        d.* = @intCast(@as(u32, a) + ((prod + (prod >> 8)) >> 8));
    }

    pub fn blitRun(self: *TestImage, x: i32, y: i32, w: i32, a: u8) void {
        var i: i32 = 0;
        while (i < w) : (i += 1) self.blend(x + i, y, a);
    }

    pub fn blitRow(self: *TestImage, x: i32, y: i32, alphas: []const u8) void {
        for (alphas, 0..) |a, i| self.blend(x + @as(i32, @intCast(i)), y, a);
    }
};

fn fillTest(builder: *const skgeom.Builder, w: i32, h: i32, fill: FillType) ![]u8 {
    const alpha = try testing.allocator.alloc(u8, @intCast(w * h));
    @memset(alpha, 0);
    var img: TestImage = .{ .width = w, .height = h, .alpha = alpha };
    const path = builder.path();
    try fillPath(testing.allocator, path, .{
        .fill = fill,
        .convex = skgeom.isConvex(path),
        .clip = .{ .left = 0, .top = 0, .right = w, .bottom = h },
    }, coverage(&img));
    return alpha;
}

test "aaa: quick inverse" {
    try testing.expectEqual(@as(i32, -4096), quickInverse(-1024));
    try testing.expectEqual(@as(i32, 1 << 16), quickInverse(64));
}

test "aaa: rectangle with whole pixel edges" {
    var b: skgeom.Builder = .{};
    defer b.deinit(testing.allocator);
    try b.moveTo(testing.allocator, .{ .x = 1, .y = 1 });
    try b.lineTo(testing.allocator, .{ .x = 3, .y = 1 });
    try b.lineTo(testing.allocator, .{ .x = 3, .y = 3 });
    try b.lineTo(testing.allocator, .{ .x = 1, .y = 3 });
    try b.close(testing.allocator);
    const a = try fillTest(&b, 4, 4, .winding);
    defer testing.allocator.free(a);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 0, 255, 255, 0, 0, 255, 255, 0, 0, 0, 0, 0 }, a);
}

test "aaa: circle" {
    var b: skgeom.Builder = .{};
    defer b.deinit(testing.allocator);
    try b.addOval(testing.allocator, .{ .left = 2, .top = 2, .right = 18, .bottom = 18 }, .cw, 1);
    const a = try fillTest(&b, 20, 20, .winding);
    defer testing.allocator.free(a);
    try testing.expectEqual(@as(u8, 255), a[10 * 20 + 10]);
    try testing.expectEqual(@as(u8, 0), a[0]);
}

test "aaa: big star, both fill rules" {
    var b: skgeom.Builder = .{};
    defer b.deinit(testing.allocator);
    const pts = [_]Point{ .{ .x = 50, .y = 5 }, .{ .x = 77, .y = 90 }, .{ .x = 5, .y = 35 }, .{ .x = 95, .y = 35 }, .{ .x = 23, .y = 90 } };
    try b.moveTo(testing.allocator, pts[0]);
    for (pts[1..]) |p| try b.lineTo(testing.allocator, p);
    try b.close(testing.allocator);
    const nz = try fillTest(&b, 100, 100, .winding);
    defer testing.allocator.free(nz);
    const eo = try fillTest(&b, 100, 100, .even_odd);
    defer testing.allocator.free(eo);
    try testing.expectEqual(@as(u8, 255), nz[50 * 100 + 50]);
    try testing.expectEqual(@as(u8, 0), eo[50 * 100 + 50]);
}
