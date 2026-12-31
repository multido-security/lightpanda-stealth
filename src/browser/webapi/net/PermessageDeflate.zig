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

//! The permessage-deflate WebSocket extension (RFC 7692), compressing as
//! Chrome does: every message, whether or not it gets shorter
//! (net::WebSocketDeflateStream, net::WebSocketDeflater).

const std = @import("std");

const zlib = @import("../../../sys/zlib.zig");

const Allocator = std.mem.Allocator;

const PermessageDeflate = @This();

/// What Chrome asks for in Sec-WebSocket-Extensions.
pub const offer = "permessage-deflate; client_max_window_bits";

/// A sync flush ends with these, which the wire leaves out.
const flush_tail = "\x00\x00\xff\xff";

params: Params,

// zlib keeps pointers to its stream: once these are active, the
// PermessageDeflate can't move.
_deflate: ?zlib.z_stream = null,
_inflate: ?zlib.z_stream = null,

// Whether the message being compressed has any bytes yet.
_started: bool = false,

pub const Params = struct {
    server_no_context_takeover: bool = false,
    client_no_context_takeover: bool = false,
    server_max_window_bits: ?u4 = null,
    client_max_window_bits: ?u4 = null,

    /// The server's Sec-WebSocket-Extensions. Anything but a valid answer to
    /// `offer` fails the connection.
    pub fn parse(header: []const u8) error{InvalidExtension}!Params {
        // One extension was offered, so only one can be accepted.
        if (std.mem.findScalar(u8, header, ',') != null) {
            return error.InvalidExtension;
        }
        var it = std.mem.splitScalar(u8, header, ';');
        if (std.mem.eql(u8, trim(it.first()), "permessage-deflate") == false) {
            return error.InvalidExtension;
        }

        var params: Params = .{};
        while (it.next()) |part| {
            const eq = std.mem.findScalar(u8, part, '=');
            const name = trim(part[0 .. eq orelse part.len]);
            const value: ?[]const u8 = if (eq) |i| std.mem.trim(u8, trim(part[i + 1 ..]), "\"") else null;

            if (std.mem.eql(u8, name, "server_no_context_takeover")) {
                try setFlag(&params.server_no_context_takeover, value);
            } else if (std.mem.eql(u8, name, "client_no_context_takeover")) {
                try setFlag(&params.client_no_context_takeover, value);
            } else if (std.mem.eql(u8, name, "server_max_window_bits")) {
                try setBits(&params.server_max_window_bits, value);
            } else if (std.mem.eql(u8, name, "client_max_window_bits")) {
                try setBits(&params.client_max_window_bits, value);
            } else {
                return error.InvalidExtension;
            }
        }
        return params;
    }

    fn trim(s: []const u8) []const u8 {
        return std.mem.trim(u8, s, " \t");
    }

    fn setFlag(flag: *bool, value: ?[]const u8) !void {
        if (flag.* or value != null) {
            return error.InvalidExtension;
        }
        flag.* = true;
    }

    fn setBits(bits: *?u4, value: ?[]const u8) !void {
        const str = value orelse return error.InvalidExtension;
        if (bits.* != null or str.len == 0 or str[0] == '0') {
            return error.InvalidExtension;
        }
        const parsed = std.fmt.parseInt(u4, str, 10) catch return error.InvalidExtension;
        if (parsed < 8) {
            return error.InvalidExtension;
        }
        bits.* = parsed;
    }
};

pub fn deinit(self: *PermessageDeflate) void {
    if (self._deflate) |*stream| {
        _ = zlib.deflateEnd(stream);
        self._deflate = null;
    }
    if (self._inflate) |*stream| {
        _ = zlib.inflateEnd(stream);
        self._inflate = null;
    }
}

/// Adds `input`, a part of the current message, to its compressed form in
/// `out`. zlib holds back what it can still improve until `last`.
pub fn compress(self: *PermessageDeflate, allocator: Allocator, out: *std.ArrayList(u8), input: []const u8, last: bool) !void {
    const stream = try self.deflateStream();

    if (input.len > 0) {
        self._started = true;
        try run(zlib.deflate, stream, allocator, out, input, zlib.Z_NO_FLUSH, null);
    }
    if (last == false) {
        return;
    }

    if (self._started == false) {
        // zlib won't flush nothing, so an empty message is written by hand.
        try out.append(allocator, 0);
        return;
    }
    self._started = false;

    try run(zlib.deflate, stream, allocator, out, "", zlib.Z_SYNC_FLUSH, null);
    if (std.mem.endsWith(u8, out.items, flush_tail)) {
        out.items.len -= flush_tail.len;
    } else {
        try out.append(allocator, 0);
    }

    if (self.params.client_no_context_takeover) {
        _ = zlib.deflateReset(stream);
    }
}

/// A whole message's payload, of at most `max` bytes once decompressed.
pub fn decompress(self: *PermessageDeflate, allocator: Allocator, payload: []const u8, max: usize) ![]const u8 {
    const stream = try self.inflateStream();
    var out: std.ArrayList(u8) = .empty;
    try run(zlib.inflate, stream, allocator, &out, payload, zlib.Z_SYNC_FLUSH, max);
    try run(zlib.inflate, stream, allocator, &out, flush_tail, zlib.Z_SYNC_FLUSH, max);
    return out.items;
}

fn deflateStream(self: *PermessageDeflate) !*zlib.z_stream {
    if (self._deflate == null) {
        // zlib can't compress with a window of 256 bytes.
        const bits: c_int = @max(9, self.params.client_max_window_bits orelse zlib.MAX_WBITS);
        self._deflate = .{};
        errdefer self._deflate = null;
        const level = -1; // Z_DEFAULT_COMPRESSION
        try check(zlib.deflateInit2_(&self._deflate.?, level, zlib.Z_DEFLATED, -bits, 8, zlib.Z_DEFAULT_STRATEGY, zlib.zlibVersion(), @sizeOf(zlib.z_stream)));
    }
    return &self._deflate.?;
}

fn inflateStream(self: *PermessageDeflate) !*zlib.z_stream {
    if (self._inflate == null) {
        const bits: c_int = self.params.server_max_window_bits orelse zlib.MAX_WBITS;
        self._inflate = .{};
        errdefer self._inflate = null;
        try check(zlib.inflateInit2_(&self._inflate.?, -bits, zlib.zlibVersion(), @sizeOf(zlib.z_stream)));
    }
    return &self._inflate.?;
}

const Step = fn (*zlib.z_stream, c_int) callconv(.c) c_int;

/// Feeds `input` to zlib and appends what comes out to `out`.
fn run(comptime step: Step, stream: *zlib.z_stream, allocator: Allocator, out: *std.ArrayList(u8), input: []const u8, flush: c_int, max: ?usize) !void {
    stream.next_in = @constCast(input.ptr);
    stream.avail_in = std.math.cast(zlib.uInt, input.len) orelse return error.MessageTooLarge;
    while (true) {
        // Chrome's steps: a flush that ends right where one does is repeated,
        // which the peer can see.
        const step_size = 4096;
        try out.ensureUnusedCapacity(allocator, step_size);
        stream.next_out = out.unusedCapacitySlice().ptr;
        stream.avail_out = step_size;

        const rc = step(stream, flush);
        out.items.len += step_size - stream.avail_out;
        if (max) |m| {
            if (out.items.len > m) {
                return error.MessageTooLarge;
            }
        }

        switch (rc) {
            zlib.Z_OK => {},
            // Nothing left to do.
            zlib.Z_BUF_ERROR => return,
            // A block marked final, which a message may contain. What follows
            // starts afresh.
            zlib.Z_STREAM_END => try check(zlib.inflateReset(stream)),
            else => try check(rc),
        }
    }
}

fn check(rc: c_int) !void {
    return switch (rc) {
        zlib.Z_OK => {},
        zlib.Z_MEM_ERROR => error.OutOfMemory,
        else => error.InvalidData,
    };
}

const testing = @import("../../../testing.zig");

test "PermessageDeflate: params" {
    try testing.expectEqual(Params{}, try Params.parse("permessage-deflate"));
    try testing.expectEqual(Params{
        .server_no_context_takeover = true,
        .client_no_context_takeover = true,
        .server_max_window_bits = 10,
        .client_max_window_bits = 15,
    }, try Params.parse("permessage-deflate; server_no_context_takeover ;client_no_context_takeover; server_max_window_bits=10; client_max_window_bits=\"15\""));

    for ([_][]const u8{
        "",
        "x-webkit-deflate-frame",
        "permessage-deflate, permessage-deflate",
        "permessage-deflate; unknown",
        "permessage-deflate; client_max_window_bits",
        "permessage-deflate; client_max_window_bits=7",
        "permessage-deflate; client_max_window_bits=16",
        "permessage-deflate; client_max_window_bits=09",
        "permessage-deflate; server_max_window_bits=8; server_max_window_bits=8",
        "permessage-deflate; server_no_context_takeover=1",
    }) |header| {
        try testing.expectError(error.InvalidExtension, Params.parse(header));
    }
}

// The payloads Chrome 155 sent for these messages, in this order
// (tools/chrome-parity/tcp, scenario ws2).
test "PermessageDeflate: compresses like Chrome" {
    defer testing.reset();
    const allocator = testing.arena_allocator;

    var client: PermessageDeflate = .{ .params = .{} };
    defer client.deinit();
    var server: PermessageDeflate = .{ .params = .{} };
    defer server.deinit();

    const zeros: [200000]u8 = @splat(0);
    const ys: [300]u8 = @splat('y');
    const messages = [_]struct { []const u8, usize }{
        .{ "hello", 7 },
        .{ &ys, 7 },
        .{ "hello", 5 },
        .{ "", 1 },
        .{ &zeros, 211 },
    };
    for (messages) |message| {
        var out: std.ArrayList(u8) = .empty;
        try client.compress(allocator, &out, message[0], true);
        try testing.expectEqual(message[1], out.items.len);
        try testing.expectEqual(message[0], try server.decompress(allocator, out.items, zeros.len));
    }

    var out: std.ArrayList(u8) = .empty;
    try client.compress(allocator, &out, &zeros, true);
    try testing.expectError(error.MessageTooLarge, server.decompress(allocator, out.items, zeros.len - 1));
}

test "PermessageDeflate: without context takeover" {
    defer testing.reset();
    const allocator = testing.arena_allocator;

    var client: PermessageDeflate = .{ .params = .{ .client_no_context_takeover = true, .client_max_window_bits = 8 } };
    defer client.deinit();

    var first: std.ArrayList(u8) = .empty;
    try client.compress(allocator, &first, "hello", true);
    var second: std.ArrayList(u8) = .empty;
    try client.compress(allocator, &second, "hello", true);
    try testing.expectEqual(first.items, second.items);
}

// A message in parts, as WebSocket.zig feeds a long one: the first part's
// output may come later.
test "PermessageDeflate: message in parts" {
    defer testing.reset();
    const allocator = testing.arena_allocator;

    var client: PermessageDeflate = .{ .params = .{} };
    defer client.deinit();
    var server: PermessageDeflate = .{ .params = .{} };
    defer server.deinit();

    var out: std.ArrayList(u8) = .empty;
    try client.compress(allocator, &out, "over ", false);
    try testing.expectEqual(0, out.items.len);
    try client.compress(allocator, &out, "and over", true);
    try testing.expectEqual("over and over", try server.decompress(allocator, out.items, 100));
}
