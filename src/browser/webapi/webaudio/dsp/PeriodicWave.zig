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

// Band-limited wavetables for OscillatorNode, ported from Chromium's
// modules/webaudio/periodic_wave.cc (Copyright (C) 2012 Google Inc., BSD
// license). Each table holds one period; table `r` drops the partials that
// would alias for fundamentals in pitch range `r` (three ranges per octave).
// The inverse FFT is Chrome 155's own (RustFFT, src/rust/webaudio), so the
// tables, and the oscillator samples a fingerprint hashes, are Chrome's.

const std = @import("std");
const math = @import("math.zig");

const Allocator = std.mem.Allocator;

const PeriodicWave = @This();

const octave_bands = 3;
const cents_per_range: f32 = 1200 / octave_bands;

size: u32,
number_of_ranges: u32,
lowest_fundamental: f32,
// table index per sample of frequency: size / sample_rate
rate_scale: f32,
tables: []const []const f32,

pub const Shape = enum { sine, square, sawtooth, triangle };

pub fn initBasic(allocator: Allocator, sample_rate: f32, shape: Shape) !PeriodicWave {
    const size = waveSize(sample_rate);
    const half = size / 2;
    const imag = try allocator.alloc(f32, half);
    defer allocator.free(imag);

    imag[0] = 0;
    for (1..half) |n| {
        const pi_factor: f32 = 2 / (@as(f32, @floatFromInt(n)) * math.pi_f32);
        const odd = n & 1 == 1;
        // Fourier sine coefficients; all four shapes are odd functions.
        imag[n] = switch (shape) {
            .sine => if (n == 1) 1 else 0,
            .square => if (odd) 2 * pi_factor else 0,
            .sawtooth => pi_factor * @as(f32, if (odd) 1 else -1),
            .triangle => if (odd) 2 * (pi_factor * pi_factor) * @as(f32, if (((n - 1) >> 1) & 1 == 1) -1 else 1) else 0,
        };
    }
    return initCoefficients(allocator, sample_rate, null, imag, false);
}

// `real` null means all-zero cosine terms.
pub fn initCoefficients(allocator: Allocator, sample_rate: f32, real: ?[]const f32, imag: []const f32, disable_normalization: bool) !PeriodicWave {
    const size = waveSize(sample_rate);
    const half = size / 2;
    const nyquist: f32 = 0.5 * sample_rate;
    const number_of_ranges: u32 = @intFromFloat(0.5 + octave_bands * math.log2f(@floatFromInt(size)));
    const components: u32 = @intCast(@min(imag.len, half));

    const tables = try allocator.alloc([]const f32, number_of_ranges);
    const fft = InverseFft.init(size) orelse return error.OutOfMemory;
    defer fft.deinit();
    const bins_real = try allocator.alloc(f32, half);
    defer allocator.free(bins_real);
    const bins_imag = try allocator.alloc(f32, half);
    defer allocator.free(bins_imag);
    // The bins are scaled by the size, which the inverse FFT divides out, and
    // conjugated, for the transform's sign.
    const scale: f32 = @floatFromInt(size);

    var normalization: f32 = 0.5;
    var previous_cutoff: ?u32 = null;
    for (0..number_of_ranges) |range| {
        // Bins [1, cutoff) survive; DC and Nyquist never do.
        const cutoff = @min(components, partialsForRange(half, @intCast(range)) + 1);
        if (previous_cutoff == cutoff) {
            tables[range] = tables[range - 1];
            continue;
        }
        previous_cutoff = cutoff;

        // As Blink: every given bin scaled (a zero sine term becomes -0),
        // then the culled ones, DC and the packed Nyquist set to +0.
        for (0..components) |k| {
            bins_real[k] = (if (real) |r| r[k] else 0) * scale;
            bins_imag[k] = imag[k] * -scale;
        }
        @memset(bins_real[cutoff..], 0);
        @memset(bins_imag[cutoff..], 0);
        bins_real[0] = 0;
        bins_imag[0] = 0;

        const table = try allocator.alloc(f32, size);
        fft.run(bins_real, bins_imag, table);
        if (range == 0 and disable_normalization == false) {
            var max: f32 = 0;
            for (table) |t| max = @max(max, @abs(t));
            if (max != 0) normalization = 1.0 / max;
        }
        for (table) |*t| t.* *= normalization;
        tables[range] = table;
    }

    return .{
        .size = size,
        .number_of_ranges = number_of_ranges,
        .lowest_fundamental = nyquist / @as(f32, @floatFromInt(half)),
        .rate_scale = @as(f32, @floatFromInt(size)) / sample_rate,
        .tables = tables,
    };
}

// Shorter tables at low rates keep the FFTs small; 4096 around 44.1kHz.
fn waveSize(sample_rate: f32) u32 {
    if (sample_rate <= 24000) return 2048;
    if (sample_rate <= 88200) return 4096;
    return 16384;
}

fn partialsForRange(max_partials: u32, range: u32) u32 {
    const cents_to_cull = @as(f32, @floatFromInt(range)) * cents_per_range;
    const culling_scale: f32 = @floatCast(math.powd(2, -cents_to_cull / 1200));
    return @intFromFloat(culling_scale * @as(f32, @floatFromInt(max_partials)));
}

pub const WaveData = struct {
    // fewer partials
    lower: []const f32,
    higher: []const f32,
    // 0 => higher, 1 => lower
    factor: f32,
};

pub fn waveData(self: *const PeriodicWave, fundamental: f32) WaveData {
    // negative frequencies alias to the positive one
    const frequency = @abs(fundamental);
    const ratio: f32 = if (frequency > 0) frequency / self.lowest_fundamental else 0.5;
    const cents_above_lowest = math.log2f(ratio) * 1200;
    // Plus one rounds up to the next range just before partials would alias.
    var pitch_range: f32 = 1 + cents_above_lowest / cents_per_range;
    pitch_range = @max(pitch_range, 0);
    pitch_range = @min(pitch_range, @as(f32, @floatFromInt(self.number_of_ranges - 1)));

    const index1: u32 = @intFromFloat(pitch_range);
    const index2 = if (index1 < self.number_of_ranges - 1) index1 + 1 else index1;
    return .{
        .lower = self.tables[index2],
        .higher = self.tables[index1],
        .factor = pitch_range - @as(f32, @floatFromInt(index1)),
    };
}

// Blink's FFTFrame::DoInverseFFT for one size (src/rust/webaudio/lib.rs).
const InverseFft = opaque {
    extern "c" fn lp_webaudio_inverse_fft_new(size: usize) ?*InverseFft;
    extern "c" fn lp_webaudio_inverse_fft_free(fft: *InverseFft) void;
    extern "c" fn lp_webaudio_inverse_fft(fft: *InverseFft, real: [*]const f32, imag: [*]const f32, out: [*]f32) void;
    extern "c" fn lp_webaudio_fft_kernels() u8;

    fn init(size: u32) ?*InverseFft {
        return lp_webaudio_inverse_fft_new(size);
    }

    fn deinit(self: *InverseFft) void {
        lp_webaudio_inverse_fft_free(self);
    }

    // RustFFT's AVX and FMA kernels, which most desktops' Chrome uses.
    fn avx() bool {
        return lp_webaudio_fft_kernels() == 2;
    }

    // `real` and `imag` hold size / 2 bins; `out` gets size samples.
    fn run(self: *InverseFft, real: []const f32, imag: []const f32, out: []f32) void {
        std.debug.assert(real.len == imag.len and out.len == 2 * real.len);
        lp_webaudio_inverse_fft(self, real.ptr, imag.ptr, out.ptr);
    }
};

const testing = std.testing;
test "PeriodicWave: sine table is a normalized sine" {
    const allocator = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();

    const wave = try initBasic(arena.allocator(), 44100, .sine);
    try testing.expectEqual(4096, wave.size);
    try testing.expectEqual(36, wave.number_of_ranges);
    const table = wave.tables[0];
    try testing.expectApproxEqAbs(@as(f32, 0), table[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 1), table[1024], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, -1), table[3072], 1e-6);
}

test "PeriodicWave: oscillator samples are Chrome's" {
    // RustFFT's other kernels round differently, as Chrome's do there.
    if (InverseFft.avx() == false) return error.SkipZigTest;
    const oscillator = @import("oscillator.zig");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    // Chrome 155's first samples of a fingerprint's 9998.123456 Hz oscillator.
    const cases = .{
        .{ 44100, Shape.triangle, [_]f32{ 0, 0.8020681738853455, 0.23385711014270782, -0.7338831424713135, -0.4478335678577423, 0.6033092737197876, 0.6237391233444214, -0.42144718766212463 } },
        .{ 44100, Shape.sine, [_]f32{ 0, 0.9893162250518799, 0.28845253586769104, -0.905212938785553, -0.5523832440376282, 0.7441558241844177, 0.7693549990653992, -0.5198367238044739 } },
        .{ 48000, Shape.triangle, [_]f32{ 0, 0.7830531597137451, 0.40570974349975586, -0.5728497505187988, -0.7025105953216553, 0.2088700830936432, 0.8107290267944336, 0.21117882430553436 } },
    };
    inline for (cases) |case| {
        const sample_rate, const shape, const expected = case;
        const wave = try initBasic(arena.allocator(), sample_rate, shape);
        // A whole render quantum, as the node runs it: setting `frequency.value`
        // schedules a setValueAtTime, so each frame has its phase increment.
        const frequency: f32 = @floatCast(@as(f64, 9998.123456));
        const increments: [128]f32 = @splat(frequency * wave.rate_scale);
        var samples: [128]f32 = undefined;
        _ = oscillator.processARate(&wave, &samples, 0, &increments);
        try testing.expectEqualSlices(f32, &expected, samples[0..expected.len]);
    }
}
