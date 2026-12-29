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

//! The device a Lightpanda process presents as: hardware and screen values
//! that real desktop Chrome installs commonly report. The profile is set
//! once per process (App.init, --device-profile), and everything a single
//! instance reports, in every frame and worker, stays consistent. By default
//! it is the machine Lightpanda runs on, read the way Chrome reads it, so
//! every run from one machine is the same device, as Chrome's visits are.
//! "random" instead picks a common profile per process, so that separate
//! instances don't share an identical fingerprint. Values are drawn from
//! common real-world configurations rather than noise: implausible or
//! self-contradicting values are what fingerprinting scripts look for.

const std = @import("std");
const builtin = @import("builtin");
const lp = @import("lightpanda");

const Fingerprint = @This();

hardware_concurrency: u32,
// navigator.deviceMemory: Chrome reports a power of two, 8 or 16 on most machines.
device_memory: f64,
// Picks among the screens that fit the viewport, see screenFor.
screen_seed: u32,
// Index into `gpus`.
gpu_index: usize,

/// What a process reports until randomize() runs (and what tests use).
pub const default: Fingerprint = .{
    .hardware_concurrency = 8,
    .device_memory = 8,
    .screen_seed = 0,
    .gpu_index = 0,
};

var current: Fingerprint = default;

pub fn get() *const Fingerprint {
    return &current;
}

/// Where a process's profile comes from (--device-profile).
pub const Source = enum {
    /// The machine Lightpanda runs on, as Chrome reports it.
    host,
    /// A common desktop profile, picked at random per process.
    random,
};

/// Sets this process's profile. Call once, before any page runs.
pub fn init(source: Source) void {
    var seed: u64 = undefined;
    lp.io.random(std.mem.asBytes(&seed));
    current = generate(seed);
    if (source == .host) current.takeHost();
}

/// Replaces the generated values with the machine's own where it can read
/// them the way Chrome does, and keeps the screen choice stable.
fn takeHost(self: *Fingerprint) void {
    // navigator.hardwareConcurrency is base::SysInfo::NumberOfProcessors.
    if (std.Thread.getCpuCount()) |count| {
        self.hardware_concurrency = std.math.lossyCast(u32, count);
    } else |_| {}
    if (std.process.totalSystemMemory()) |bytes| {
        self.device_memory = approximateDeviceMemory(bytes / (1024 * 1024));
    } else |_| {}
    if (hostGpu()) |index| self.gpu_index = index;
    // The same screen on every run: the most common one that holds the
    // window (see screenFor).
    self.screen_seed = 0;
}

/// navigator.deviceMemory for `physical_mib` of RAM, as Blink's
/// ApproximatedDeviceMemory computes it (Chrome 155): the nearer power of
/// two in MiB (the lower one on a tie), in GiB, clamped to Chrome's desktop
/// limits of 2 and 32.
fn approximateDeviceMemory(physical_mib: u64) f64 {
    if (physical_mib == 0) return default.device_memory;
    const power: u6 = @intCast(63 - @clz(physical_mib));
    // 2^62 MiB is far past the clamp, and doubling it would overflow.
    if (power >= 62) return 32;
    const lower = @as(u64, 1) << power;
    const upper = lower << 1;
    const nearest = if (physical_mib - lower <= upper - physical_mib) lower else upper;
    return std.math.clamp(@as(f64, @floatFromInt(nearest)) / 1024.0, 2, 32);
}

/// The entry of `gpus` that names the machine's own GPU, if one does. On
/// Linux, Chrome's renderer string is Mesa's name for the Intel device:
/// "Mesa <marketing name> (<codename>)". Which device ids get which name is
/// Mesa's include/pci_ids/iris_pci_ids.h; only the ids whose name is exactly
/// one of the entries are listed.
fn hostGpu() ?usize {
    if (comptime builtin.target.os.tag != .linux) return null;
    const known = [_]struct { id: u16, index: usize }{
        // CFL GT2, "Intel(R) UHD Graphics 630".
        .{ .id = 0x3e91, .index = 0 }, .{ .id = 0x3e92, .index = 0 },
        .{ .id = 0x3e98, .index = 0 }, .{ .id = 0x3e9b, .index = 0 },
        // ADL GT2, "Intel(R) Graphics".
        .{ .id = 0x4626, .index = 2 }, .{ .id = 0x4628, .index = 2 },
        .{ .id = 0x462a, .index = 2 }, .{ .id = 0x46a0, .index = 2 },
        .{ .id = 0x46a1, .index = 2 }, .{ .id = 0x46a2, .index = 2 },
        .{ .id = 0x46a3, .index = 2 }, .{ .id = 0x46b0, .index = 2 },
        .{ .id = 0x46b1, .index = 2 }, .{ .id = 0x46b2, .index = 2 },
        .{ .id = 0x46b3, .index = 2 }, .{ .id = 0x46c0, .index = 2 },
        .{ .id = 0x46c1, .index = 2 }, .{ .id = 0x46c2, .index = 2 },
        .{ .id = 0x46c3, .index = 2 },
        // RPL-P, "Intel(R) Graphics".
        .{ .id = 0xa720, .index = 3 },
        .{ .id = 0xa7a8, .index = 3 }, .{ .id = 0xa7aa, .index = 3 },
        .{ .id = 0xa7ab, .index = 3 },
    };
    var card: u32 = 0;
    while (card < 8) : (card += 1) {
        const vendor = readSysfsId(card, "vendor") orelse continue;
        if (vendor != 0x8086) continue;
        const device = readSysfsId(card, "device") orelse continue;
        for (known) |k| {
            if (k.id == device) return k.index;
        }
    }
    return null;
}

/// A PCI id ("0x8086\n") from /sys/class/drm/card<card>/device/<name>.
fn readSysfsId(card: u32, name: []const u8) ?u16 {
    var path_buf: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/sys/class/drm/card{d}/device/{s}", .{ card, name }) catch return null;
    var buf: [16]u8 = undefined;
    const text = std.Io.Dir.cwd().readFile(lp.io, path, &buf) catch return null;
    const trimmed = std.mem.trim(u8, text, " \n");
    const digits = if (std.mem.startsWith(u8, trimmed, "0x")) trimmed[2..] else trimmed;
    return std.fmt.parseInt(u16, digits, 16) catch null;
}

/// Restores the deterministic profile (tests).
pub fn reset() void {
    current = default;
}

fn generate(seed: u64) Fingerprint {
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();

    // Weighted towards the most common desktop core counts.
    const cores = [_]u32{ 4, 8, 8, 8, 12, 12, 16, 16 };
    const hardware_concurrency = cores[random.uintLessThan(usize, cores.len)];

    // RAM goes with the core count.
    const device_memory: f64 = switch (hardware_concurrency) {
        0...4 => if (random.boolean()) 4 else 8,
        5...8 => if (random.boolean()) 8 else 16,
        else => 16,
    };

    return .{
        .hardware_concurrency = hardware_concurrency,
        .device_memory = device_memory,
        .screen_seed = random.int(u32),
        .gpu_index = random.uintLessThan(usize, gpus.len),
    };
}

/// The GPU as WEBGL_debug_renderer_info reports it. Chrome renders through
/// ANGLE, so both strings name ANGLE's backend for the platform.
pub const Gpu = struct {
    vendor: []const u8,
    renderer: []const u8,
};

pub fn gpu(self: *const Fingerprint) Gpu {
    return gpus[self.gpu_index];
}

const gpus: []const Gpu = switch (builtin.target.os.tag) {
    .macos => &.{
        .{ .vendor = "Google Inc. (Apple)", .renderer = "ANGLE (Apple, ANGLE Metal Renderer: Apple M1, Unspecified Version)" },
        .{ .vendor = "Google Inc. (Apple)", .renderer = "ANGLE (Apple, ANGLE Metal Renderer: Apple M2, Unspecified Version)" },
        .{ .vendor = "Google Inc. (Apple)", .renderer = "ANGLE (Apple, ANGLE Metal Renderer: Apple M3, Unspecified Version)" },
    },
    .windows => &.{
        .{ .vendor = "Google Inc. (Intel)", .renderer = "ANGLE (Intel, Intel(R) UHD Graphics 630 (0x00003E92) Direct3D11 vs_5_0 ps_5_0, D3D11)" },
        .{ .vendor = "Google Inc. (Intel)", .renderer = "ANGLE (Intel, Intel(R) Iris(R) Xe Graphics (0x00009A49) Direct3D11 vs_5_0 ps_5_0, D3D11)" },
        .{ .vendor = "Google Inc. (NVIDIA)", .renderer = "ANGLE (NVIDIA, NVIDIA GeForce RTX 3060 (0x00002504) Direct3D11 vs_5_0 ps_5_0, D3D11)" },
        .{ .vendor = "Google Inc. (AMD)", .renderer = "ANGLE (AMD, AMD Radeon(TM) Graphics (0x00001638) Direct3D11 vs_5_0 ps_5_0, D3D11)" },
    },
    // ANGLE over the OpenGL ES that Mesa's Intel driver gives: GPUs that
    // share the limits webgl/limits.zig reports for Linux.
    else => &.{
        .{ .vendor = "Google Inc. (Intel)", .renderer = "ANGLE (Intel, Mesa Intel(R) UHD Graphics 630 (CFL GT2), OpenGL ES 3.2)" },
        .{ .vendor = "Google Inc. (Intel)", .renderer = "ANGLE (Intel, Mesa Intel(R) Xe Graphics (TGL GT2), OpenGL ES 3.2)" },
        .{ .vendor = "Google Inc. (Intel)", .renderer = "ANGLE (Intel, Mesa Intel(R) Graphics (ADL GT2), OpenGL ES 3.2)" },
        .{ .vendor = "Google Inc. (Intel)", .renderer = "ANGLE (Intel, Mesa Intel(R) Graphics (RPL-P), OpenGL ES 3.2)" },
    },
};

/// window.outerHeight minus window.innerHeight for a restored (neither
/// maximized nor fullscreen) window: the tab strip and toolbar, and on Linux
/// the shadow Chrome draws around its own frame, which its outer bounds hold
/// (12px a side). Measured on Chrome 155 under GNOME on Wayland, where a
/// maximized window gives 87 and no shadow.
pub const window_chrome_height: u32 = switch (builtin.target.os.tag) {
    .macos => 80,
    .windows => 87,
    else => 112,
};

/// window.outerWidth minus window.innerWidth for a restored window: the
/// frame shadow's left and right sides on Linux.
pub const window_frame_width: u32 = switch (builtin.target.os.tag) {
    .macos, .windows => 0,
    else => 24,
};

/// Where the viewport's top-left corner sits in a restored window's outer
/// bounds, which a mouse event's screenX/screenY count from: on Linux the
/// frame shadow's left side, and above the viewport the shadow's top, the
/// tab strip and the toolbar. Chrome 155 under GNOME on Wayland puts it at
/// 12, 97 of the 24 x 112 around the viewport: the shadow is deeper below.
pub const viewport_inset_left: u32 = switch (builtin.target.os.tag) {
    .macos, .windows => 0,
    else => 12,
};
pub const viewport_inset_top: u32 = switch (builtin.target.os.tag) {
    .macos => window_chrome_height,
    .windows => window_chrome_height,
    else => 97,
};

/// Space the OS keeps for itself (taskbar, menu bar, top panel): screen.height
/// minus screen.availHeight. A Wayland compositor doesn't tell Chrome about
/// its panels: Chrome on Linux reports the whole screen as available.
pub const os_reserved_height: u32 = switch (builtin.target.os.tag) {
    .macos => 25,
    .windows => 48,
    else => 0,
};

pub const Screen = struct {
    width: u32,
    height: u32,

    pub fn availHeight(self: Screen) u32 {
        return self.height -| os_reserved_height;
    }
};

// Common desktop resolutions (CSS px), most common first.
const screens = [_]Screen{
    .{ .width = 1920, .height = 1080 },
    .{ .width = 2560, .height = 1440 },
    .{ .width = 1536, .height = 864 },
    .{ .width = 1366, .height = 768 },
    .{ .width = 1440, .height = 900 },
    .{ .width = 1920, .height = 1200 },
    .{ .width = 2560, .height = 1600 },
    .{ .width = 1680, .height = 1050 },
    .{ .width = 3440, .height = 1440 },
};

/// The screen for a viewport of `width` x `height`: one of the common
/// resolutions large enough to hold a Chrome window of that size, picked by
/// the profile so that it is stable for a given viewport. A viewport too
/// large for all of them gets a screen just big enough.
pub fn screenFor(self: *const Fingerprint, width: u32, height: u32) Screen {
    const needed_width = width + window_frame_width;
    const needed_height = height + window_chrome_height + os_reserved_height;

    var fitting: [screens.len]Screen = undefined;
    var count: usize = 0;
    for (screens) |s| {
        if (s.width >= needed_width and s.height >= needed_height) {
            fitting[count] = s;
            count += 1;
        }
    }
    if (count == 0) {
        return .{ .width = width, .height = needed_height };
    }
    return fitting[self.screen_seed % count];
}

const testing = std.testing;

test "Fingerprint: generated profiles are plausible" {
    var seed: u64 = 0;
    while (seed < 256) : (seed += 1) {
        const fp = generate(seed);
        try testing.expect(fp.hardware_concurrency >= 4 and fp.hardware_concurrency <= 16);
        try testing.expect(fp.device_memory == 4 or fp.device_memory == 8 or fp.device_memory == 16);
    }
}

test "Fingerprint: approximateDeviceMemory follows Blink" {
    // Below the lower limit, ties going down, the nearer power, the upper
    // limit.
    try testing.expectEqual(2, approximateDeviceMemory(128));
    try testing.expectEqual(2, approximateDeviceMemory(1024));
    try testing.expectEqual(2, approximateDeviceMemory(1536));
    try testing.expectEqual(4, approximateDeviceMemory(3 * 1024 + 1));
    try testing.expectEqual(8, approximateDeviceMemory(8 * 1024 - 1));
    // A 16 GB machine whose kernel keeps some memory: 15155 MiB.
    try testing.expectEqual(16, approximateDeviceMemory(15155));
    try testing.expectEqual(16, approximateDeviceMemory(24 * 1024));
    try testing.expectEqual(32, approximateDeviceMemory(64 * 1024));
    try testing.expectEqual(8, approximateDeviceMemory(0));
}

test "Fingerprint: host profile" {
    defer reset();
    init(.host);
    const fp = get();
    try testing.expectEqual(std.math.lossyCast(u32, try std.Thread.getCpuCount()), fp.hardware_concurrency);
    try testing.expect(fp.device_memory >= 2 and fp.device_memory <= 32);
    try testing.expectEqual(0, fp.screen_seed);
    try testing.expect(fp.gpu_index < gpus.len);
}

test "Fingerprint: screenFor holds the window" {
    var fp = default;
    var seed: u32 = 0;
    while (seed < 64) : (seed += 1) {
        fp.screen_seed = seed;
        const s = fp.screenFor(1920, 1080);
        try testing.expect(s.width >= 1920);
        try testing.expect(s.availHeight() >= 1080 + window_chrome_height);

        const small = fp.screenFor(800, 600);
        try testing.expect(small.width >= 800);
    }
    // Larger than every candidate.
    const huge = fp.screenFor(5000, 3000);
    try testing.expectEqual(5000, huge.width);
    try testing.expectEqual(3000 + window_chrome_height + os_reserved_height, huge.height);
}
