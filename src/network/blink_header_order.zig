// Copyright (C) 2023-2026  Lightpanda (Selecy SAS)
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

//! The order of Blink's HTTPHeaderMap, which is the order Chrome sends a
//! subresource request's headers in (XHR, fetch, scripts, images...).
//!
//! The map is a WTF::HashMap keyed by DeprecatedCaseFoldingHashTraits, and
//! the request takes its headers in iteration order, i.e. by bucket. Ported
//! from Chrome 155 (branch 8059): third_party/rapidhash/rapidhash.h,
//! wtf/text/string_hasher.h, wtf/text/case_folding_hash.h and
//! wtf/hash_table.h.
//! - The hash is rapidhash over the name case-folded to UTF-16, with its top
//!   8 bits cleared (0 becomes 0x800000).
//! - The table starts at 8 buckets and doubles once half full; a rehash
//!   reinserts in bucket order.
//! - A collision probes triangularly: i, i+1, i+3, i+6...

const std = @import("std");

const rapid_seed: u64 = 0xbdd89aa982704029;
const rapid_secret = [3]u64{ 0x2d358dccaa6c78a5, 0x8bb84b93962eacc9, 0x4b33a62ed433d4a3 };

fn mul128(a: u64, b: u64) [2]u64 {
    const r = @as(u128, a) * b;
    return .{ @truncate(r), @truncate(r >> 64) };
}

fn mix(a: u64, b: u64) u64 {
    const r = mul128(a, b);
    return r[0] ^ r[1];
}

// Header names are tokens, so ASCII folding is Latin-1's here.
fn fold(name: []const u8, i: usize) u64 {
    return std.ascii.toLower(name[i]);
}

fn read32(name: []const u8, i: usize) u64 {
    return fold(name, i) | (fold(name, i + 1) << 16);
}

fn read64(name: []const u8, i: usize) u64 {
    return read32(name, i) | (read32(name, i + 2) << 32);
}

/// Blink's case-folding hash of a header name.
pub fn hash(name: []const u8) u32 {
    // Lengths are of the UTF-16 data: two bytes a character.
    const len: u64 = name.len * 2;
    var seed = rapid_seed;
    seed ^= mix(seed ^ rapid_secret[0], rapid_secret[1]) ^ len;
    var a: u64 = 0;
    var b: u64 = 0;
    if (len <= 16) {
        if (len >= 4) {
            const last: usize = @intCast((len - 4) / 2);
            a = (read32(name, 0) << 32) | read32(name, last);
            const delta: usize = @intCast(((len & 24) >> @intCast(len >> 3)) / 2);
            b = (read32(name, delta) << 32) | read32(name, last - delta);
        } else if (len > 0) {
            a = fold(name, 0);
        }
    } else {
        var p: usize = 0;
        var i: u64 = len;
        if (i > 48) {
            var see1 = seed;
            var see2 = seed;
            while (true) {
                seed = mix(read64(name, p) ^ rapid_secret[0], read64(name, p + 4) ^ seed);
                see1 = mix(read64(name, p + 8) ^ rapid_secret[1], read64(name, p + 12) ^ see1);
                see2 = mix(read64(name, p + 16) ^ rapid_secret[2], read64(name, p + 20) ^ see2);
                p += 24;
                i -= 48;
                if (i < 48) break;
            }
            seed ^= see1 ^ see2;
        }
        if (i > 16) {
            seed = mix(read64(name, p) ^ rapid_secret[2], read64(name, p + 4) ^ seed ^ rapid_secret[1]);
            if (i > 32) {
                seed = mix(read64(name, p + 8) ^ rapid_secret[2], read64(name, p + 12) ^ seed);
            }
        }
        // The last 16 bytes, which after the 48-byte rounds may start
        // before `p` (signed in C too). `i` is even, so the halves are exact.
        const at: isize = @as(isize, @intCast(p)) + @divExact(@as(isize, @intCast(i)) - 16, 2);
        a = read64(name, @intCast(at));
        b = read64(name, @intCast(at + 4));
    }
    a ^= rapid_secret[1];
    b ^= seed;
    const r = mul128(a, b);
    const h: u32 = @truncate(mix(r[0] ^ rapid_secret[0] ^ len, r[1] ^ rapid_secret[1]) & 0xFFFFFF);
    return if (h == 0) 0x800000 else h;
}

/// The most names `Map` holds; past it, callers keep their own order.
pub const max_names = 64;

/// A WTF::HashMap of header names, holding indices into the caller's list.
pub const Map = struct {
    // 64 names grow the table to 256 buckets.
    buckets: [256]?u8 = @splat(null),
    size: usize = 0,
    count: usize = 0,

    pub const Insert = enum { inserted, duplicate, full };

    /// Inserts `names[index]`, unless a name equal to it ignoring case is
    /// already in.
    pub fn insert(self: *Map, names: []const []const u8, index: usize) Insert {
        if (self.count == max_names) return .full;
        if (self.size == 0) self.size = 8;
        const name = names[index];
        const mask = self.size - 1;
        var i = hash(name) & mask;
        var probe: usize = 0;
        while (self.buckets[i]) |other| {
            if (std.ascii.eqlIgnoreCase(names[other], name)) return .duplicate;
            probe += 1;
            i = (i + probe) & mask;
        }
        self.buckets[i] = @intCast(index);
        self.count += 1;
        if (self.count * 2 >= self.size) self.rehash(names, self.size * 2);
        return .inserted;
    }

    fn rehash(self: *Map, names: []const []const u8, size: usize) void {
        const old = self.buckets;
        const old_size = self.size;
        self.buckets = @splat(null);
        self.size = size;
        const mask = size - 1;
        for (old[0..old_size]) |slot| {
            const index = slot orelse continue;
            var i = hash(names[index]) & mask;
            var probe: usize = 0;
            while (self.buckets[i] != null) {
                probe += 1;
                i = (i + probe) & mask;
            }
            self.buckets[i] = index;
        }
    }

    /// The indices, in iteration order, into `out`; returns how many.
    pub fn order(self: *const Map, out: []u8) usize {
        var n: usize = 0;
        for (self.buckets[0..self.size]) |slot| {
            out[n] = slot orelse continue;
            n += 1;
        }
        return n;
    }
};

const testing = std.testing;

fn expectOrder(inserted: []const []const u8, expected: []const []const u8) !void {
    var map: Map = .{};
    for (0..inserted.len) |i| _ = map.insert(inserted, i);
    var out: [max_names]u8 = undefined;
    const n = map.order(&out);
    try testing.expectEqual(expected.len, n);
    for (expected, out[0..n]) |name, index| {
        try testing.expectEqualStrings(name, inserted[index]);
    }
}

test "blink_header_order: hash" {
    // Each of rapidhash's length paths, against the reference (Python port
    // of Chromium's rapidhash.h, checked against the orders below).
    try testing.expectEqual(0xb3eaed, hash("x"));
    try testing.expectEqual(0x6ecb20, hash("ab"));
    try testing.expectEqual(0x592219, hash("Accept"));
    try testing.expectEqual(0x592219, hash("accept"));
    try testing.expectEqual(0x8e047c, hash("cf-chl"));
    try testing.expectEqual(0x33f009, hash("sec-ch-ua"));
    try testing.expectEqual(0xca48d7, hash("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"));
    try testing.expectEqual(0x2f49ea, hash("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"));
}

test "blink_header_order: Chrome 155's XHR orders" {
    // Captured from Chrome 155 (an XHR POST like Cloudflare's challenge
    // makes, then a GET), with the script's headers inserted first, then
    // the client hints, then User-Agent.
    try expectOrder(
        &.{ "Content-Type", "cf-chl", "cf-chl-ra", "sec-ch-ua", "sec-ch-ua-mobile", "sec-ch-ua-platform", "User-Agent" },
        &.{ "sec-ch-ua-platform", "User-Agent", "sec-ch-ua", "Content-Type", "cf-chl", "cf-chl-ra", "sec-ch-ua-mobile" },
    );
    try expectOrder(
        &.{ "Content-Type", "cf-chl", "cf-chl-ra", "sec-ch-ua", "sec-ch-ua-mobile", "sec-ch-ua-platform", "sec-ch-ua-full-version", "sec-ch-ua-arch", "sec-ch-ua-platform-version", "sec-ch-ua-model", "sec-ch-ua-bitness", "sec-ch-ua-full-version-list", "User-Agent" },
        &.{ "sec-ch-ua-full-version-list", "sec-ch-ua-platform", "sec-ch-ua", "sec-ch-ua-bitness", "cf-chl-ra", "sec-ch-ua-mobile", "sec-ch-ua-model", "sec-ch-ua-arch", "sec-ch-ua-full-version", "User-Agent", "Content-Type", "cf-chl", "sec-ch-ua-platform-version" },
    );
    try expectOrder(
        &.{ "sec-ch-ua", "sec-ch-ua-mobile", "sec-ch-ua-platform", "user-agent" },
        &.{ "sec-ch-ua-platform", "user-agent", "sec-ch-ua", "sec-ch-ua-mobile" },
    );
    // Case doesn't matter, and a name is in once.
    try expectOrder(
        &.{ "SEC-CH-UA", "sec-ch-ua-mobile", "Sec-Ch-Ua-Platform", "USER-AGENT", "sec-ch-ua" },
        &.{ "Sec-Ch-Ua-Platform", "USER-AGENT", "SEC-CH-UA", "sec-ch-ua-mobile" },
    );
}

test "blink_header_order: collisions and growth" {
    // 26 script headers and the three hints: the table grows to 64 and
    // x-b and x-u collide (Chrome 155).
    const names = [_][]const u8{
        "x-a", "x-b", "x-c", "x-d", "x-e", "x-f", "x-g", "x-h", "x-i", "x-j", "x-k", "x-l", "x-m",
        "x-n", "x-o", "x-p", "x-q", "x-r", "x-s", "x-t", "x-u", "x-v", "x-w", "x-x", "x-y", "x-z",
    };
    // The script's own map first: what it iterates in is the insertion order.
    var own: Map = .{};
    for (0..names.len) |i| try testing.expectEqual(.inserted, own.insert(&names, i));
    var own_order: [max_names]u8 = undefined;
    const own_n = own.order(&own_order);
    var inserted: [29][]const u8 = undefined;
    for (own_order[0..own_n], 0..) |index, i| inserted[i] = names[index];
    inserted[26] = "sec-ch-ua";
    inserted[27] = "sec-ch-ua-mobile";
    inserted[28] = "sec-ch-ua-platform";
    var with_ua: [30][]const u8 = undefined;
    @memcpy(with_ua[0..29], &inserted);
    with_ua[29] = "user-agent";
    try expectOrder(&with_ua, &.{
        "x-g", "x-k", "sec-ch-ua-platform", "x-y", "sec-ch-ua", "x-a", "x-e", "sec-ch-ua-mobile", "x-r", "x-m",
        "x-x", "x-s", "x-u",                "x-b", "x-h",       "x-d", "x-n", "x-c",              "x-f", "x-o",
        "x-i", "x-p", "x-w",                "x-l", "x-t",       "x-j", "x-z", "x-v",              "x-q", "user-agent",
    });
}

test "WebApi: subresource header order" {
    try @import("../testing.zig").htmlRunner("net/header_order.html", .{ .stealth = true });
}
