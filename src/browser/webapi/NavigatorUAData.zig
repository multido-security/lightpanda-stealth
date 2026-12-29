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

const std = @import("std");
const builtin = @import("builtin");

const Config = @import("../../Config.zig");
const js = @import("../js/js.zig");
const Execution = js.Execution;

const NavigatorUAData = @This();

_pad: bool = false,

const Brand = struct {
    brand: []const u8,
    version: []const u8,
};

fn getBrands(_: *const NavigatorUAData, exec: *const Execution) []const Brand {
    return brandList(isStealth(exec));
}

fn getMobile(_: *const NavigatorUAData) bool {
    return false;
}

fn getPlatform(_: *const NavigatorUAData, exec: *const Execution) []const u8 {
    return uaPlatform(isStealth(exec));
}

pub fn toJSON(_: *const NavigatorUAData, exec: *const Execution) struct {
    brands: []const Brand,
    mobile: bool,
    platform: []const u8,
} {
    const stealth = isStealth(exec);
    return .{
        .mobile = false,
        .brands = brandList(stealth),
        .platform = uaPlatform(stealth),
    };
}

fn isStealth(exec: *const Execution) bool {
    return exec.session.browser.http_client.isStealth();
}

fn getHighEntropyValues(_: *const NavigatorUAData, hints: []const []const u8, exec: *const Execution) !js.Promise {
    const stealth = isStealth(exec);
    const full_versions = fullVersionList(stealth);
    // Not the first brand's: Chrome's list may start with the GREASE one.
    const full_version = if (stealth) Config.HttpHeaders.Chrome.full_version else if (full_versions.len > 0) full_versions[0].version else "1.0.0.0";

    // The low-entropy values, plus only what was asked for.
    const values = .{
        .{ "architecture", uaArchitecture(), true },
        .{ "bitness", uaBitness(), true },
        .{ "brands", brandList(stealth), false },
        .{ "formFactors", @as([]const []const u8, &.{"Desktop"}), true },
        .{ "fullVersionList", full_versions, true },
        .{ "mobile", false, false },
        .{ "model", "", true },
        .{ "platform", uaPlatform(stealth), false },
        .{ "platformVersion", uaPlatformVersion(stealth), true },
        .{ "uaFullVersion", full_version, true },
        .{ "wow64", false, true },
    };

    const local = exec.js.local.?;
    const result = local.newObject();
    inline for (values) |entry| {
        const name, const value, const on_request = entry;
        if (on_request == false or contains(hints, name)) {
            _ = try result.set(name, value, .{});
        }
    }
    return local.resolvePromise(result);
}

fn contains(hints: []const []const u8, name: []const u8) bool {
    for (hints) |hint| {
        if (std.mem.eql(u8, hint, name)) return true;
    }
    return false;
}

// Chrome's `brands` carry the major version; Lightpanda's own historically
// carry the full one.
fn brandList(stealth: bool) []const Brand {
    if (stealth) {
        return comptime toBrands(Config.HttpHeaders.Chrome.hints, .major);
    }
    return comptime toBrands(Config.HttpHeaders.lightpanda_hints, .full);
}

fn fullVersionList(stealth: bool) []const Brand {
    if (stealth) {
        return comptime toBrands(Config.HttpHeaders.Chrome.hints, .full);
    }
    return comptime toBrands(Config.HttpHeaders.lightpanda_hints, .full);
}

fn toBrands(comptime hints: Config.HttpHeaders.ClientHints, comptime version: enum { major, full }) []const Brand {
    const src = hints.brands;
    var arr: [src.len]Brand = undefined;
    for (src, 0..) |b, i| {
        arr[i] = .{ .brand = b.brand, .version = if (version == .major) b.version else b.full_version };
    }
    const final = arr;
    return &final;
}

fn uaPlatform(stealth: bool) []const u8 {
    if (stealth) {
        return Config.HttpHeaders.Chrome.ua_platform;
    }
    return switch (builtin.target.os.tag) {
        .macos => "macOS",
        .windows => "Windows",
        .linux => "Linux",
        .freebsd => "FreeBSD",
        else => "Unknown",
    };
}

// A typical current OS release: Windows 11 reports 13.0.0 or later, macOS its
// own version. Chrome doesn't report one on Linux.
pub fn uaPlatformVersion(stealth: bool) []const u8 {
    if (!stealth) {
        return "";
    }
    return switch (builtin.target.os.tag) {
        .macos => "15.5.0",
        .windows => "19.0.0",
        else => "",
    };
}

pub fn uaArchitecture() []const u8 {
    return switch (builtin.target.cpu.arch) {
        .x86, .x86_64 => "x86",
        .aarch64, .aarch64_be, .arm, .armeb => "arm",
        else => "",
    };
}

pub fn uaBitness() []const u8 {
    return switch (builtin.target.cpu.arch) {
        .x86_64, .aarch64, .aarch64_be, .powerpc64, .powerpc64le, .riscv64 => "64",
        else => "32",
    };
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(NavigatorUAData);

    pub const Meta = struct {
        pub const name = "NavigatorUAData";
        pub var class_id: bridge.ClassId = undefined;
        pub const empty_with_no_proto = true;
    };

    pub const brands = bridge.accessor(NavigatorUAData.getBrands, null, .{});
    pub const mobile = bridge.accessor(NavigatorUAData.getMobile, null, .{});
    pub const platform = bridge.accessor(NavigatorUAData.getPlatform, null, .{});
    pub const getHighEntropyValues = bridge.function(NavigatorUAData.getHighEntropyValues, .{});
    pub const toJSON = bridge.function(NavigatorUAData.toJSON, .{});
};
