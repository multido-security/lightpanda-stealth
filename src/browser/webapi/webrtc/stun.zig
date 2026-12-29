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

//! STUN Binding requests (RFC 5389), as Chrome's ICE agent sends them to
//! learn the public address each UDP socket maps to: its srflx candidate.
//!
//! The page binds the sockets (their ports are its host candidates) and
//! hands them to a `Gatherer`, whose thread resolves the servers, sends the
//! requests and waits for the answers. The page polls `Gatherer.results`
//! and never blocks on the network.

const std = @import("std");
const c = std.c;

pub const max_sockets = 8;
pub const max_servers = 8;

pub const Address = struct {
    ip: [4]u8,
    port: u16,
};

pub const Server = struct {
    host: []const u8,
    port: u16,
};

/// A `stun:` URL's host and port (3478 unless given). Null for anything
/// else, including `stuns:` (STUN over TLS, which Chrome doesn't gather
/// from either) and IPv6 literals.
pub fn parseUrl(url: []const u8) ?Server {
    if (!std.ascii.startsWithIgnoreCase(url, "stun:")) return null;
    var rest = url["stun:".len..];
    if (std.mem.indexOfScalar(u8, rest, '?')) |q| rest = rest[0..q];
    if (rest.len == 0 or rest[0] == '[') return null;
    if (std.mem.lastIndexOfScalar(u8, rest, ':')) |colon| {
        const port = std.fmt.parseUnsigned(u16, rest[colon + 1 ..], 10) catch return null;
        if (colon == 0 or port == 0) return null;
        return .{ .host = rest[0..colon], .port = port };
    }
    return .{ .host = rest, .port = 3478 };
}

const magic_cookie: u32 = 0x2112A442;
const binding_request: u16 = 0x0001;
const binding_success: u16 = 0x0101;
const attr_mapped_address: u16 = 0x0001;
const attr_xor_mapped_address: u16 = 0x0020;

/// A Binding request with no attributes, as Chrome sends to a STUN server.
pub fn encodeRequest(tid: *const [12]u8) [20]u8 {
    var out: [20]u8 = undefined;
    std.mem.writeInt(u16, out[0..2], binding_request, .big);
    std.mem.writeInt(u16, out[2..4], 0, .big);
    std.mem.writeInt(u32, out[4..8], magic_cookie, .big);
    @memcpy(out[8..20], tid);
    return out;
}

/// The IPv4 address a Binding success response to `tid` reports: its
/// XOR-MAPPED-ADDRESS, else its MAPPED-ADDRESS. Null for anything else.
pub fn parseResponse(msg: []const u8, tid: *const [12]u8) ?Address {
    if (msg.len < 20) return null;
    if (std.mem.readInt(u16, msg[0..2], .big) != binding_success) return null;
    if (std.mem.readInt(u32, msg[4..8], .big) != magic_cookie) return null;
    if (!std.mem.eql(u8, msg[8..20], tid)) return null;
    const end = 20 + @as(usize, std.mem.readInt(u16, msg[2..4], .big));
    if (end > msg.len) return null;

    var cookie: [4]u8 = undefined;
    std.mem.writeInt(u32, &cookie, magic_cookie, .big);
    var mapped: ?Address = null;
    var i: usize = 20;
    while (i + 4 <= end) {
        const typ = std.mem.readInt(u16, msg[i..][0..2], .big);
        const len = std.mem.readInt(u16, msg[i + 2 ..][0..2], .big);
        const start = i + 4;
        if (start + len > end) break;
        const value = msg[start .. start + len];
        // Family 0x01 is IPv4.
        if ((typ == attr_xor_mapped_address or typ == attr_mapped_address) and len >= 8 and value[1] == 0x01) {
            var address: Address = .{
                .ip = value[4..8].*,
                .port = std.mem.readInt(u16, value[2..4], .big),
            };
            if (typ == attr_xor_mapped_address) {
                address.port ^= @truncate(magic_cookie >> 16);
                for (&address.ip, cookie) |*b, k| b.* ^= k;
                return address;
            }
            mapped = address;
        }
        i = start + ((@as(usize, len) + 3) & ~@as(usize, 3));
    }
    return mapped;
}

/// A UDP socket on an ephemeral port of every IPv4 interface, as Chrome binds
/// one per ICE transport. Null if the system won't give one.
pub fn openSocket() ?struct { fd: c.fd_t, port: u16 } {
    const fd = c.socket(c.AF.INET, c.SOCK.DGRAM | c.SOCK.NONBLOCK | c.SOCK.CLOEXEC, 0);
    if (fd < 0) return null;
    var addr: c.sockaddr.in = .{ .port = 0, .addr = 0 };
    if (c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in)) != 0) {
        _ = c.close(fd);
        return null;
    }
    var len: c.socklen_t = @sizeOf(c.sockaddr.in);
    if (c.getsockname(fd, @ptrCast(&addr), &len) != 0) {
        _ = c.close(fd);
        return null;
    }
    return .{ .fd = fd, .port = std.mem.bigToNative(u16, addr.port) };
}

pub fn closeSocket(fd: c.fd_t) void {
    _ = c.close(fd);
}

pub const Result = struct {
    ready: std.atomic.Value(bool) = .init(false),
    address: Address = undefined,
    // Index into the servers `start` was given: the one that answered.
    server: u8 = 0,
};

/// One Binding exchange per socket with every server; the first answer for
/// a socket is its result. Shared by the page and the exchange's thread,
/// and freed by whichever lets go of it last.
pub const Gatherer = struct {
    io: std.Io,
    refs: std.atomic.Value(u8) = .init(2),
    done: std.atomic.Value(bool) = .init(false),
    socket_count: usize,
    sockets: [max_sockets]c.fd_t,
    results: [max_sockets]Result = @splat(.{}),
    server_count: usize,
    hosts: [max_servers][256:0]u8 = undefined,
    ports: [max_servers]u16 = undefined,
    // One transaction per socket and server.
    tids: [max_sockets][max_servers][12]u8 = undefined,

    // Chrome's STUN retransmissions: RFC 5389's doubling from 250ms; then
    // it waits for the last one before giving up.
    const resend_ms = [_]u32{ 0, 250, 750, 1750, 3750, 7750 };
    const give_up_ms = 9500;

    /// Takes ownership of `sockets`.
    pub fn start(io: std.Io, sockets: []const c.fd_t, servers: []const Server) !*Gatherer {
        std.debug.assert(sockets.len <= max_sockets);
        const self = try std.heap.page_allocator.create(Gatherer);
        self.* = .{ .io = io, .socket_count = sockets.len, .sockets = undefined, .server_count = 0 };
        @memcpy(self.sockets[0..sockets.len], sockets);
        for (servers) |server| {
            if (self.server_count == max_servers) break;
            if (server.host.len >= 256) continue;
            const slot = &self.hosts[self.server_count];
            @memcpy(slot[0..server.host.len], server.host);
            slot[server.host.len] = 0;
            self.ports[self.server_count] = server.port;
            self.server_count += 1;
        }
        for (self.tids[0..self.socket_count]) |*per_socket| {
            for (per_socket[0..self.server_count]) |*tid| io.random(tid);
        }
        const thread = std.Thread.spawn(.{}, run, .{self}) catch |err| {
            for (self.sockets[0..self.socket_count]) |fd| closeSocket(fd);
            std.heap.page_allocator.destroy(self);
            return err;
        };
        thread.detach();
        return self;
    }

    pub fn release(self: *Gatherer) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        for (self.sockets[0..self.socket_count]) |fd| closeSocket(fd);
        std.heap.page_allocator.destroy(self);
    }

    pub fn isDone(self: *const Gatherer) bool {
        return self.done.load(.acquire);
    }

    fn run(self: *Gatherer) void {
        defer self.release();
        defer self.done.store(true, .release);

        var destinations: [max_servers]?c.sockaddr.in = @splat(null);
        for (0..self.server_count) |i| destinations[i] = resolve(&self.hosts[i], self.ports[i]);

        const t0: std.Io.Timestamp = .now(self.io, .boot);
        var next_send: usize = 0;
        while (true) {
            const elapsed: u32 = @intCast(@max(0, t0.untilNow(self.io, .boot).toMilliseconds()));
            if (elapsed >= give_up_ms or self.allAnswered()) return;
            if (next_send < resend_ms.len and elapsed >= resend_ms[next_send]) {
                self.send(&destinations);
                next_send += 1;
            }
            const until: u32 = if (next_send < resend_ms.len) resend_ms[next_send] else give_up_ms;
            self.receive(@intCast(@max(1, until -| elapsed)));
        }
    }

    fn allAnswered(self: *const Gatherer) bool {
        for (self.results[0..self.socket_count]) |*r| {
            if (!r.ready.load(.acquire)) return false;
        }
        return true;
    }

    // A request from every unanswered socket to every server.
    fn send(self: *Gatherer, destinations: *const [max_servers]?c.sockaddr.in) void {
        for (self.sockets[0..self.socket_count], 0..) |fd, s| {
            if (self.results[s].ready.load(.acquire)) continue;
            for (destinations[0..self.server_count], 0..) |dest_, k| {
                const dest = dest_ orelse continue;
                const msg = encodeRequest(&self.tids[s][k]);
                _ = c.sendto(fd, &msg, msg.len, 0, @ptrCast(&dest), @sizeOf(c.sockaddr.in));
            }
        }
    }

    fn receive(self: *Gatherer, timeout_ms: u32) void {
        var fds: [max_sockets]std.posix.pollfd = undefined;
        for (self.sockets[0..self.socket_count], 0..) |fd, i| {
            fds[i] = .{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 };
        }
        const ready = std.posix.poll(fds[0..self.socket_count], @intCast(timeout_ms)) catch return;
        if (ready == 0) return;
        for (fds[0..self.socket_count], 0..) |pfd, s| {
            if (pfd.revents & std.posix.POLL.IN == 0) continue;
            var buf: [548]u8 = undefined;
            while (true) {
                const n = c.recvfrom(pfd.fd, &buf, buf.len, 0, null, null);
                if (n <= 0) break;
                const msg = buf[0..@intCast(n)];
                const result = &self.results[s];
                if (result.ready.load(.acquire)) continue;
                for (0..self.server_count) |k| {
                    const address = parseResponse(msg, &self.tids[s][k]) orelse continue;
                    result.address = address;
                    result.server = @intCast(k);
                    result.ready.store(true, .release);
                    break;
                }
            }
        }
    }

    // The server's first IPv4 address.
    fn resolve(host: [*:0]const u8, port: u16) ?c.sockaddr.in {
        var hints = std.mem.zeroes(c.addrinfo);
        hints.family = c.AF.INET;
        hints.socktype = c.SOCK.DGRAM;
        var res: ?*c.addrinfo = null;
        if (@backingInt(c.getaddrinfo(host, null, &hints, &res)) != 0) return null;
        const list = res orelse return null;
        defer c.freeaddrinfo(list);
        var it: ?*c.addrinfo = list;
        while (it) |ai| : (it = ai.next) {
            const sa = ai.addr orelse continue;
            if (sa.family != c.AF.INET) continue;
            var in: c.sockaddr.in = @as(*const c.sockaddr.in, @ptrCast(@alignCast(sa))).*;
            in.port = std.mem.nativeToBig(u16, port);
            return in;
        }
        return null;
    }
};

const testing = std.testing;

test "stun: parseUrl" {
    try testing.expectEqualDeep(Server{ .host = "stun.cloudflare.com", .port = 3478 }, parseUrl("stun:stun.cloudflare.com:3478").?);
    try testing.expectEqualDeep(Server{ .host = "stun.l.google.com", .port = 19302 }, parseUrl("stun:stun.l.google.com:19302").?);
    try testing.expectEqualDeep(Server{ .host = "example.com", .port = 3478 }, parseUrl("stun:example.com").?);
    try testing.expectEqualDeep(Server{ .host = "example.com", .port = 3478 }, parseUrl("STUN:example.com?transport=udp").?);
    try testing.expectEqual(null, parseUrl("turn:example.com:3478"));
    try testing.expectEqual(null, parseUrl("stuns:example.com"));
    try testing.expectEqual(null, parseUrl("stun:[::1]:3478"));
    try testing.expectEqual(null, parseUrl("stun:example.com:x"));
    try testing.expectEqual(null, parseUrl("stun:"));
}

// A Binding success response as a server sends it: XOR-MAPPED-ADDRESS
// after a SOFTWARE attribute whose length needs padding.
fn testResponse(tid: *const [12]u8, ip: [4]u8, port: u16) [48]u8 {
    var out: [48]u8 = @splat(0);
    std.mem.writeInt(u16, out[0..2], binding_success, .big);
    std.mem.writeInt(u16, out[2..4], 28, .big);
    std.mem.writeInt(u32, out[4..8], magic_cookie, .big);
    @memcpy(out[8..20], tid);
    // SOFTWARE, 5 bytes, padded to 8.
    std.mem.writeInt(u16, out[20..22], 0x8022, .big);
    std.mem.writeInt(u16, out[22..24], 5, .big);
    @memcpy(out[24..29], "lpstn");
    std.mem.writeInt(u16, out[32..34], attr_xor_mapped_address, .big);
    std.mem.writeInt(u16, out[34..36], 8, .big);
    out[37] = 0x01;
    std.mem.writeInt(u16, out[38..40], port ^ @as(u16, @truncate(magic_cookie >> 16)), .big);
    var cookie: [4]u8 = undefined;
    std.mem.writeInt(u32, &cookie, magic_cookie, .big);
    for (out[40..44], ip, cookie) |*o, b, k| o.* = b ^ k;
    return out;
}

test "stun: request and response" {
    const tid: [12]u8 = "abcdefghijkl".*;
    const req = encodeRequest(&tid);
    try testing.expectEqualSlices(u8, &.{ 0x00, 0x01, 0x00, 0x00, 0x21, 0x12, 0xA4, 0x42 }, req[0..8]);
    try testing.expectEqualSlices(u8, &tid, req[8..20]);

    const res = testResponse(&tid, .{ 104, 190, 224, 145 }, 36107);
    try testing.expectEqualDeep(Address{ .ip = .{ 104, 190, 224, 145 }, .port = 36107 }, parseResponse(&res, &tid).?);
    // Another transaction's answer, or a cut-short one, isn't.
    try testing.expectEqual(null, parseResponse(&res, "abcdefghijkm"));
    try testing.expectEqual(null, parseResponse(res[0..40], &tid));
    try testing.expectEqual(null, parseResponse(&req, &tid));
}

test "stun: a gatherer gets each socket's mapped address" {
    // A server on loopback that answers with a made-up public address.
    const server = openSocket() orelse return error.SkipZigTest;
    defer closeSocket(server.fd);
    const Responder = struct {
        fn run(fd: c.fd_t) void {
            var answered: usize = 0;
            var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
            while (answered < 2) {
                const ready = std.posix.poll(&fds, 3000) catch return;
                if (ready == 0) return;
                var buf: [548]u8 = undefined;
                var from: c.sockaddr.in = undefined;
                var from_len: c.socklen_t = @sizeOf(c.sockaddr.in);
                const n = c.recvfrom(fd, &buf, buf.len, 0, @ptrCast(&from), &from_len);
                if (n != 20) continue;
                const res = testResponse(buf[8..20], .{ 203, 0, 113, 7 }, std.mem.bigToNative(u16, from.port));
                _ = c.sendto(fd, &res, res.len, 0, @ptrCast(&from), from_len);
                answered += 1;
            }
        }
    };
    const responder = try std.Thread.spawn(.{}, Responder.run, .{server.fd});
    defer responder.join();

    const a = openSocket() orelse return error.SkipZigTest;
    const b = openSocket() orelse return error.SkipZigTest;
    const g = try Gatherer.start(testing.io, &.{ a.fd, b.fd }, &.{
        .{ .host = "127.0.0.1", .port = 1 },
        .{ .host = "127.0.0.1", .port = server.port },
    });
    defer g.release();

    var waited: u32 = 0;
    while (!g.isDone() and waited < 5000) : (waited += 5) {
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    try testing.expect(g.isDone());
    for (g.results[0..2], [_]u16{ a.port, b.port }) |*r, port| {
        try testing.expect(r.ready.load(.acquire));
        try testing.expectEqualDeep(Address{ .ip = .{ 203, 0, 113, 7 }, .port = port }, r.address);
        try testing.expectEqual(1, r.server);
    }
}
