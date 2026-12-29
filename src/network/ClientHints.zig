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

//! User-agent client hints a site opts into with Accept-CH.
//! https://wicg.github.io/client-hints-infrastructure/
//!
//! Chrome volunteers three low-entropy Sec-CH-UA headers (see
//! HttpClient.baselineHeaders). A page can ask for more with Accept-CH, and from
//! the next request on Chrome sends those to that origin. A client that claims
//! to be Chrome in Sec-CH-UA but ignores Accept-CH contradicts itself.

const std = @import("std");
const lp = @import("lightpanda");

const URL = @import("../browser/URL.zig");
const Fingerprint = @import("../browser/Fingerprint.zig");
const Viewport = @import("../browser/Viewport.zig");
const NavigatorUAData = @import("../browser/webapi/NavigatorUAData.zig");

const Chrome = lp.Config.HttpHeaders.Chrome;
const Allocator = std.mem.Allocator;

const ClientHints = @This();

allocator: Allocator,
// By origin. Keys are owned.
origins: std.StringHashMapUnmanaged(Set) = .empty,

pub const Set = std.EnumSet(Hint);

/// The ones Chrome doesn't send by default, in the order it sends them.
pub const Hint = enum {
    @"device-memory",
    dpr,
    @"viewport-width",
    @"sec-ch-viewport-height",
    rtt,
    downlink,
    ect,
    @"sec-ch-ua-full-version",
    @"sec-ch-ua-arch",
    @"sec-ch-ua-platform-version",
    @"sec-ch-ua-model",
    @"sec-ch-ua-bitness",
    @"sec-ch-ua-wow64",
    @"sec-ch-ua-full-version-list",
    @"sec-ch-ua-form-factors",
    @"sec-ch-prefers-color-scheme",
    @"sec-ch-prefers-reduced-motion",

    /// `viewport` is that of the page making the request.
    pub fn value(self: Hint, viewport: Viewport, buf: *[32]u8) ![]const u8 {
        return switch (self) {
            .@"device-memory" => std.mem.print(buf, "{d}", .{Fingerprint.get().device_memory}),
            .dpr => std.mem.print(buf, "{d}", .{viewport.scale}),
            .@"viewport-width" => std.mem.print(buf, "{d}", .{viewport.width}),
            .@"sec-ch-viewport-height" => std.mem.print(buf, "{d}", .{viewport.height}),
            // As navigator.connection has them.
            .rtt => "50",
            .downlink => "10",
            .ect => "4g",
            .@"sec-ch-ua-full-version" => "\"" ++ Chrome.full_version ++ "\"",
            .@"sec-ch-ua-arch" => "\"" ++ comptime NavigatorUAData.uaArchitecture() ++ "\"",
            .@"sec-ch-ua-platform-version" => "\"" ++ comptime NavigatorUAData.uaPlatformVersion(true) ++ "\"",
            .@"sec-ch-ua-model" => "\"\"",
            .@"sec-ch-ua-bitness" => "\"" ++ comptime NavigatorUAData.uaBitness() ++ "\"",
            .@"sec-ch-ua-wow64" => "?0",
            .@"sec-ch-ua-full-version-list" => Chrome.hints.sec_ch_ua_full_version_list,
            .@"sec-ch-ua-form-factors" => "\"Desktop\"",
            .@"sec-ch-prefers-color-scheme" => "light",
            .@"sec-ch-prefers-reduced-motion" => "no-preference",
        };
    }
};

pub fn init(allocator: Allocator) ClientHints {
    return .{ .allocator = allocator };
}

pub fn deinit(self: *ClientHints) void {
    self.clear();
    self.origins.deinit(self.allocator);
}

/// Forgets every origin's hints.
pub fn clear(self: *ClientHints) void {
    var it = self.origins.keyIterator();
    while (it.next()) |key| {
        self.allocator.free(key.*);
    }
    self.origins.clearRetainingCapacity();
}

/// Remembers what a top-level document asks for with its Accept-CH headers. It
/// replaces what the origin asked for before, so an empty one clears it.
pub fn accept(self: *ClientHints, url: [:0]const u8, set: Set) !void {
    var buf: [origin_max]u8 = undefined;
    const origin = getOrigin(&buf, url) orelse return;
    const gop = try self.origins.getOrPut(self.allocator, origin);
    if (gop.found_existing == false) {
        errdefer self.origins.removeByPtr(gop.key_ptr);
        gop.key_ptr.* = try self.allocator.dupe(u8, origin);
    }
    gop.value_ptr.* = set;
}

pub fn get(self: *const ClientHints, url: [:0]const u8) Set {
    if (self.origins.count() == 0) {
        return .empty;
    }
    var buf: [origin_max]u8 = undefined;
    const origin = getOrigin(&buf, url) orelse return .empty;
    return self.origins.get(origin) orelse .empty;
}

// Room for the scheme, a host name (at most 253) and a port, twice over.
const origin_max = 1024;

fn getOrigin(buf: *[origin_max]u8, url: [:0]const u8) ?[]const u8 {
    var fba: std.heap.FixedBufferAllocator = .init(buf);
    return URL.getOrigin(fba.allocator(), url) catch null;
}

/// One Accept-CH header. A response may have several, each adding to the set.
pub fn parse(accept_ch: []const u8) Set {
    var set: Set = .empty;
    var it = std.mem.tokenizeAny(u8, accept_ch, ", \t\r\n");
    while (it.next()) |token| {
        var buf: [64]u8 = undefined;
        if (token.len > buf.len) continue;
        // The ones we don't know, and the ones always sent.
        const hint = std.meta.stringToEnum(Hint, std.ascii.lowerString(&buf, token)) orelse continue;
        set.insert(hint);
    }
    return set;
}

const testing = @import("../testing.zig");

test "ClientHints: by origin, replaced by the latest Accept-CH" {
    var hints: ClientHints = .init(testing.allocator);
    defer hints.deinit();

    try testing.expectEqual(0, (hints.get("https://a.test/")).count());

    try hints.accept("https://a.test/x?y", parse("Sec-CH-Prefers-Color-Scheme, RTT,downlink, Sec-CH-UA, Nope"));
    const set = hints.get("https://a.test/other");
    try testing.expectEqual(3, set.count());
    try testing.expect(set.contains(.rtt));
    try testing.expect(set.contains(.@"sec-ch-prefers-color-scheme"));

    try testing.expectEqual(0, (hints.get("https://b.a.test/")).count());
    try testing.expectEqual(0, (hints.get("http://a.test/")).count());

    try hints.accept("https://a.test/", parse(""));
    try testing.expectEqual(0, (hints.get("https://a.test/")).count());
}

test "WebApi: ClientHints Accept-CH" {
    try testing.htmlRunner("net/client_hints.html", .{ .stealth = true });
}

test "WebApi: ClientHints Critical-CH restart" {
    try testing.htmlRunner("net/critical_ch.html", .{ .stealth = true });
}
