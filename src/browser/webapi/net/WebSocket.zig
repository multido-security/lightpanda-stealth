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
const lp = @import("lightpanda");

const http = @import("../../../network/http.zig");

const js = @import("../../js/js.zig");
const Blob = @import("../Blob.zig");
const URL = @import("../../URL.zig");
const PermessageDeflate = @import("PermessageDeflate.zig");

const Page = @import("../../Page.zig");
const HttpClient = @import("../../../network/HttpClient.zig");

const Event = @import("../Event.zig");
const EventTarget = @import("../EventTarget.zig");
const CloseEvent = @import("../event/CloseEvent.zig");
const MessageEvent = @import("../event/MessageEvent.zig");

const log = lp.log;
const Execution = js.Execution;

const WebSocket = @This();

pub const Proto = EventTarget;

_rc: lp.RC = .{},
_exec: *const Execution,
_proto: *EventTarget,
_arena: *lp.Arena,

// Connection state
_ready_state: ReadyState = .connecting,
_url: [:0]const u8 = "",
_binary_type: BinaryType = .blob,

// Handshake tracking
_got_101: bool = false,
_got_upgrade: bool = false,

_conn: ?*http.Connection,
_http_client: *HttpClient,

_owner_node: std.DoublyLinkedList.Node = .{},

// buffered outgoing messages
_send_queue: std.ArrayList(Message) = .empty,
// Where we are in the first one: its frame, and how much of its payload (all
// frames together) is sent.
_send_frame: usize = 0,
_send_offset: usize = 0,
_send_pipe: SendPipe = .{},

// buffered incoming message, whose frames a control frame can come between
_recv_buffer: std.ArrayList(u8) = .empty,
_recv_control: std.ArrayList(u8) = .empty,

// permessage-deflate, once the server has accepted it
_deflate: ?PermessageDeflate = null,

// Incoming events, buffered and delivered by HttpClient's dispatcher. We never
// run JS inside a libcurl callback. Too many things can go wrong.
_events: std.ArrayList(RecvEvent) = .empty,

// data is dupe'd by the _batch_arena and re-used after every delivery
_batch_arena: ?*lp.Arena = null,
_batch_bytes: usize = 0,

// Linked into the client's ws_dispatch_queue while events await delivery.
// Queue membership holds a self-reference (released by deliverEvents /
// unlinkDispatch).
_dispatch_node: std.DoublyLinkedList.Node = .{},
_dispatch_queued: bool = false,

// deliverEvents is running, events appended during delivery can be picked up
// immediately without being queued.
_delivering: bool = false,

// Holds the base self-reference and the owner-list membership. Cleared
// exactly once, by deactivate().
_active: bool = true,

// What our close frame says: no code sends none.
_close_code: ?u16 = null,
_close_reason: []const u8 = "",

// The server's close frame, which is what the close event reports.
_received_close: ?ReceivedClose = null,

// When we stop waiting for the server to close, in ms (.boot).
_close_deadline: ?u64 = null,

// negotiated protocol and extensions
_protocol: []const u8 = "",
_extensions: []const u8 = "",

// Event handlers

const ReadyState = enum(u8) {
    connecting = 0,
    open = 1,
    closing = 2,
    closed = 3,
};

// A buffered incoming event.
const RecvEvent = union(enum) {
    // handshake completed
    open,

    // a complete text/binary frame; data lives in _batch_arena
    message: Incoming,

    // code/reason stored on self
    close_frame,

    // close() before the handshake completed
    local_close,

    // the transport is gone (server closed, error, ...)
    disconnected: ?anyerror,

    const Incoming = struct {
        data: []const u8,
        frame_type: http.WsFrameType,
    };
};

const BinaryType = enum {
    blob,
    arraybuffer,
};

const ReceivedClose = struct {
    code: u16,
    reason: []const u8,
};

/// RFC 6455 7.4.1: a close frame without a code. Never sent.
const no_status_received = 1005;

/// How long Chrome waits for the server's close frame, and then for the server
/// to close the connection. Closing it is the server's to do (RFC 6455 7.1.1),
/// and the close event waits for that too.
const close_timeout_ms = 2000;

/// Which frames Chrome cuts a message into. It gets from the page's process to
/// the network's through a ring buffer, and what's contiguous there becomes a
/// frame. Measured with Chrome 155: tools/chrome-parity/tcp, scenarios ws3 and
/// ws4.
const SendPipe = struct {
    const capacity = 131000;
    /// Up to this long, a message is put back together.
    const whole = 64 * 1024;

    pos: usize = 0,

    const Iterator = struct {
        pipe: *SendPipe,
        whole: bool,
        remaining: usize,
        /// The writer fills the buffer, and refills it once it's empty.
        filled: usize = capacity,

        fn next(self: *Iterator) ?usize {
            if (self.remaining == 0) {
                return null;
            }
            const pipe = self.pipe;
            const n = if (self.whole) self.remaining else @min(self.remaining, self.filled, capacity - pipe.pos);
            self.remaining -= n;
            self.filled = if (n == self.filled) capacity else self.filled -| n;
            pipe.pos = (pipe.pos + n) % capacity;
            return n;
        }
    };

    fn cut(self: *SendPipe, len: usize) Iterator {
        return .{ .pipe = self, .whole = len <= whole, .remaining = len };
    }
};

// WebIDL: `optional (DOMString or sequence<DOMString>) protocols = []`
const Protocols = union(enum) {
    list: []const []const u8,
    one: []const u8,
};

pub fn init(url: []const u8, protocols_: ?Protocols, exec: *const Execution) !*WebSocket {
    var one: [1][]const u8 = undefined;
    const protocols: []const []const u8 = if (protocols_) |p| switch (p) {
        .list => |list| list,
        .one => |protocol| blk: {
            one[0] = protocol;
            break :blk &one;
        },
    } else &.{};

    {
        if (std.mem.findScalar(u8, url, '#') != null) {
            // Fragments are not allowed in WebSocket URLs.
            return error.SyntaxError;
        }
        for (protocols) |protocol| {
            if (!isValidProtocol(protocol)) {
                return error.SyntaxError;
            }
        }
    }

    const arena = try exec.getArena(.medium, "WebSocket");
    errdefer arena.release();

    const resolved_url = blk: {
        // Always UTF-8, never the document's charse
        const resolved = URL.resolve(arena.allocator(), exec.base(), url, .{ .encoding = "UTF-8" }) catch |err| switch (err) {
            error.TypeError => return error.SyntaxError,
            else => return err,
        };

        const scheme = URL.getProtocol(resolved);
        if (std.mem.eql(u8, scheme, "ws:") or std.mem.eql(u8, scheme, "wss:")) {
            // normal case
            break :blk resolved;
        }

        // yup, this is what we're supposed to do.
        if (std.mem.eql(u8, scheme, "http:")) {
            break :blk try arena.allocator().printSentinel("ws{s}", .{resolved["http".len..]}, 0);
        }
        if (std.mem.eql(u8, scheme, "https:")) {
            break :blk try arena.allocator().printSentinel("wss{s}", .{resolved["https".len..]}, 0);
        }

        return error.SyntaxError;
    };

    const http_client = &exec.session.browser.http_client;

    const self = try exec._factory.eventTargetWithAllocator(arena.allocator(), WebSocket{
        ._exec = exec,
        ._conn = null,
        ._arena = arena,
        ._proto = undefined,
        ._url = resolved_url,
        ._http_client = http_client,
    });

    // This ensures that if we fail to connect, we have at least 1 event slot
    // to register the close+error
    try self._events.ensureTotalCapacity(arena.allocator(), 1);

    exec.httpOwner().addWS(self);

    // Unlike an XHR object where we only selectively reference the instance
    // while the request is actually inflight, WS connection is "inflight" from
    // the moment it's created. deactivate() releases this reference.
    self.acquireRef();

    if (comptime lp.IS_DEBUG) {
        log.info(.websocket, "connecting", .{ .url = url });
    }

    // "Establish a WebSocket connection" only ever fails the connection, it
    // never throws: the object is returned in CONNECTING and the failure
    // surfaces as an error event followed by close. That covers a blocked
    // port as much as it covers running out of connections.
    self.connect(protocols) catch |err| {
        self.transportClosed(err);
    };

    return self;
}

fn connect(self: *WebSocket, protocols: []const []const u8) !void {
    const exec = self._exec;
    const arena = self._arena;
    const resolved_url = self._url;
    const http_client = self._http_client;

    if (isBlockedPort(resolved_url)) {
        return error.BlockedPort;
    }

    const conn = http_client.network.newConnection() orelse {
        return error.NoFreeConnection;
    };

    errdefer http_client.network.releaseConnection(conn);

    if (http_client.isStealth()) {
        try http_client.setWebSocketPartition(conn, exec.httpOwner(), arena.allocator(), resolved_url);
    }
    try conn.setURL(resolved_url);
    try conn.setConnectOnly(false);
    // receivedHeaderCallback reads the first status line as the upgrade's,
    // so a proxy's CONNECT response must not reach it.
    try conn.setSuppressConnectHeaders();

    try conn.setReadCallback(sendDataCallback, true);
    try conn.setWriteCallback(receivedDataCallback);
    try conn.setHeaderCallback(receivedHeaderCallback);

    const allocator = arena.allocator();
    // The upgrade is a browser-initiated HTTP request and must carry the
    // document's origin (RFC 6455 §4.1). Origin-checking endpoints (CSRF
    // protection on WS servers) reject upgrades that arrive without it.
    // Non-tuple origins (about:blank, data:) serialize to "null", like
    // Chrome sends for opaque origins.
    const origin = (try URL.getOrigin(allocator, exec.url.*)) orelse "null";

    var cookies: std.Io.Writer.Allocating = .init(allocator);
    try exec.session.cookie_jar.forRequest(resolved_url, &cookies.writer, .{
        .is_http = true,
        .kind = .subresource,
        .origin_url = exec.siteForCookies(),
    });

    if (http_client.isStealth()) {
        // Chrome's headers, in its order. libcurl leaves out the ones of its
        // own that are given here; Host and Connection are already in place.
        var key: [16]u8 = undefined;
        try lp.io.randomSecure(&key);
        var key_buf: [std.base64.standard.Encoder.calcSize(key.len)]u8 = undefined;

        try conn.addRawHeader("Accept:");
        try conn.addHeader(allocator, "Pragma", "no-cache");
        try conn.addHeader(allocator, "Cache-Control", "no-cache");
        try conn.addHeader(allocator, "User-Agent", http_client.getUserAgent());
        try conn.addHeader(allocator, "Upgrade", "websocket");
        try conn.addHeader(allocator, "Origin", origin);
        try conn.addHeader(allocator, "Sec-WebSocket-Version", "13");
        try conn.addHeader(allocator, "Accept-Encoding", if (URL.isPotentiallyTrustworthy(resolved_url)) HttpClient.ChromeHeaderOrder.accept_encoding else HttpClient.ChromeHeaderOrder.accept_encoding_insecure);
        try conn.addHeader(allocator, "Accept-Language", http_client.getAcceptLanguage());
        if (cookies.written().len > 0) {
            try conn.addHeader(allocator, "Cookie", cookies.written());
        }
        try conn.addHeader(allocator, "Sec-WebSocket-Key", std.base64.standard.Encoder.encode(&key_buf, &key));
        try conn.addHeader(allocator, "Sec-WebSocket-Extensions", PermessageDeflate.offer);
        // A whole frame of SendPipe's in one write, as in Chrome.
        try conn.setUploadBufferSize(256 * 1024);
    } else {
        const baseline = http_client.baselineHeaders();
        for (baseline.slice()) |hdr| {
            try conn.addHeader(allocator, hdr.name, hdr.value);
        }
        try conn.addHeader(allocator, "Origin", origin);
        if (cookies.written().len > 0) {
            try conn.setCookies(try allocator.dupeSentinel(u8, cookies.written(), 0));
        }
    }
    if (protocols.len > 0) {
        try conn.addHeader(allocator, "Sec-WebSocket-Protocol", try std.mem.join(allocator, ", ", protocols));
    }

    try conn.commitHeaders();

    conn.transport = .{ .websocket = self };
    try http_client.trackConn(conn);

    self._conn = conn;
}

fn isBlockedPort(url: [:0]const u8) bool {
    const port = URL.getPort(url);
    if (port.len == 0) {
        // the default port for ws/wss is never blocked
        return false;
    }
    return http.isBadPort(std.fmt.parseInt(u16, port, 10) catch return false);
}

pub fn deinit(self: *WebSocket, page: *Page) void {
    self.releaseTransport();

    for (self._send_queue.items) |msg| {
        msg.deinit(page);
    }

    if (self._batch_arena) |arena| {
        arena.release();
    }

    if (self._deflate) |*deflate| {
        deflate.deinit();
    }

    page.removeTarget(self.asEventTarget());
    self._arena.release();
}

pub fn releaseRef(self: *WebSocket, page: *Page) void {
    self._rc.release(self, page);
}

pub fn acquireRef(self: *WebSocket) void {
    self._rc.acquire();
}

pub fn asEventTarget(self: *WebSocket) *EventTarget {
    return self._proto;
}

// we're being aborted internally (e.g. frame shutting down). Must not run
// user JS: buffered events are dropped, not delivered.
pub fn kill(self: *WebSocket) void {
    self.unlinkDispatch();
    self.clearEvents();
    self.deactivate();
}

// The pump saw this connection complete (server closed, error, or the tail
// of our close handshake). Release the transport now — the conn goes back
// to the network layer immediately — and buffer the JS-facing close/error
// events for the dispatcher.
pub fn transportClosed(self: *WebSocket, err: ?anyerror) void {
    self.releaseTransport();
    self.bufferEvent(.{ .disconnected = err }) catch |err2| {
        log.debug(.websocket, "close failure", .{ .err = err2 });
        // Can't buffer. Drop the socket without running JS.
        self.kill();
    };
}

// Deliver buffered events. Called only by the client's dispatchCompleted at
// a tick(.all) safe point — the only place WebSocket runs user JS. A
// callback can close() us, kill us (navigation -> owner teardown), or make
// us buffer more events (nested pump via a syncRequest); the index loop and
// the _active check keep all of that safe.
pub fn deliverEvents(self: *WebSocket) void {
    // The dispatch queue's reference. Runs last (LIFO defers): keeps self
    // alive even when a terminal event releases the base reference.
    defer self.releaseRef(self._exec.page);

    const page_scope = self._exec.page.logScope();
    defer page_scope.exit();

    self._delivering = true;
    defer self._delivering = false;

    var i: usize = 0;
    while (i < self._events.items.len) : (i += 1) {
        if (!self._active) {
            // a terminal event or a re-entrant kill got us; drop the rest
            break;
        }
        switch (self._events.items[i]) {
            .open => {
                self._ready_state = .open;
                self.dispatchOpenEvent() catch |err| {
                    log.debug(.websocket, "open event fail", .{ .err = err });
                };
            },
            .message => |msg| {
                // a close() mid-batch flips us to .closing; no message
                // events after that
                if (self._ready_state == .open) {
                    self.dispatchMessageEvent(msg.data, msg.frame_type) catch |err| {
                        log.debug(.websocket, "message event dispatch failed", .{ .err = err });
                    };
                }
            },
            .close_frame => self.handleCloseFrame(),
            .local_close => {
                self.dispatchCloseEvent(self._close_code orelse 1000, self._close_reason, false) catch |err| {
                    log.debug(.websocket, "close event dispatch failed", .{ .err = err });
                };
                self.deactivate();
            },
            .disconnected => |err| self.disconnected(err),
        }
    }

    self.clearEvents();
}

// The server's close frame, at delivery time.
fn handleCloseFrame(self: *WebSocket) void {
    const received = self._received_close.?;
    if (self._ready_state == .open) {
        // Server-initiated: send the reciprocal close frame per RFC 6455
        // §5.5.1.
        self._ready_state = .closing;
        self._close_code = if (received.code == no_status_received) null else received.code;
        self._close_reason = received.reason;
        self.queueMessage(.close) catch |err| {
            log.debug(.websocket, "reciprocal close", .{ .err = err, .url = self._url });
        };
    }
    // The connection ends when the server closes it (.disconnected follows).
    self.waitForClose();
}

/// Gives the server close_timeout_ms from now to take the next step. Called
/// from inside libcurl too, so it mustn't touch the transport.
fn waitForClose(self: *WebSocket) void {
    const waiting = self._close_deadline != null;
    self._close_deadline = lp.datetime.milliTimestamp(.boot) + close_timeout_ms;
    if (waiting) {
        // closeTimeout is scheduled, and sees the new deadline.
        return;
    }

    const Task = struct {
        fn run(ctx: *anyopaque) anyerror!?u32 {
            const ws: *WebSocket = @ptrCast(@alignCast(ctx));
            if (ws._active) {
                const now = lp.datetime.milliTimestamp(.boot);
                const deadline = ws._close_deadline.?;
                if (now < deadline) {
                    return @intCast(deadline - now);
                }
                ws.transportClosed(null);
            }
            ws.releaseRef(ws._exec.page);
            return null;
        }
        fn finalize(ctx: *anyopaque) void {
            const ws: *WebSocket = @ptrCast(@alignCast(ctx));
            ws.releaseRef(ws._exec.page);
        }
    };

    self.acquireRef();
    self._exec._scheduler.add(self, Task.run, close_timeout_ms, .{
        .name = "WebSocket.close",
        .blocks_done = false,
        .finalizer = Task.finalize,
    }) catch |err| {
        // Then it's up to the server alone.
        log.debug(.websocket, "close timeout", .{ .err = err, .url = self._url });
        self.releaseRef(self._exec.page);
    };
}

fn disconnected(self: *WebSocket, err_: ?anyerror) void {
    const received = self._received_close;
    self._ready_state = .closed;

    if (err_) |err| {
        log.debug(.websocket, "disconnected", .{ .err = err, .url = self._url });
    } else {
        log.info(.websocket, "disconnected", .{ .url = self._url, .reason = "closed" });
    }

    defer self.deactivate();

    // Use 1006 (abnormal closure) if connection wasn't cleanly closed
    const close_event: ReceivedClose = received orelse .{ .code = 1006, .reason = "" };

    // Spec requires error event before close on abnormal closure.
    if (received == null) {
        self.dispatchErrorEvent() catch |err| {
            log.debug(.websocket, "error event dispatch failed", .{ .err = err });
        };
    }

    self.dispatchCloseEvent(close_event.code, close_event.reason, received != null) catch |err| {
        log.debug(.websocket, "close event dispatch failed", .{ .err = err });
    };
}

// Release the base self-reference and unlink from the owner. Idempotent.
fn deactivate(self: *WebSocket) void {
    if (!self._active) {
        return;
    }
    self._active = false;
    self.releaseTransport();
    self._exec.httpOwner().removeWS(self);
    self.releaseRef(self._exec.page);
}

// Unlink the connection from the http client. Queued outgoing messages are
// kept: their arenas are released in deinit, and bufferedAmount keeps
// reporting them, as the spec wants.
fn releaseTransport(self: *WebSocket) void {
    const conn = self._conn orelse return;
    self._conn = null;
    self._http_client.removeConn(conn);
}

// Pump-side: record an event for delivery. Errors propagate to libcurl's
// callback return value — never tear down from here, the pump may still be
// inside curl.
fn bufferEvent(self: *WebSocket, event: RecvEvent) !void {
    try self._events.append(self._arena.allocator(), event);
    self.enqueueDispatch();
}

fn bufferMessage(self: *WebSocket, message: []const u8, frame_type: http.WsFrameType) !void {
    // Cap the undelivered batch, not the stream: a blocking window can hold
    // delivery across many frames, and these copies are what occupy memory.
    const total_len = self._batch_bytes + message.len;
    if (total_len > self._http_client.max_response_size) {
        return error.MessageTooLarge;
    }
    const arena = self._batch_arena orelse blk: {
        const arena = try self._exec.getArena(message.len, "WebSocket.recv");
        self._batch_arena = arena;
        break :blk arena;
    };
    self._batch_bytes = total_len;
    try self.bufferEvent(.{ .message = .{
        .data = try arena.dupe(u8, message),
        .frame_type = frame_type,
    } });
}

fn enqueueDispatch(self: *WebSocket) void {
    if (self._dispatch_queued or self._delivering) {
        // already queued, or deliverEvents' own loop will consume it
        return;
    }
    self._dispatch_queued = true;
    // the queue holds a reference until deliverEvents / unlinkDispatch
    self.acquireRef();
    self._http_client.wsEnqueue(&self._dispatch_node);
}

fn unlinkDispatch(self: *WebSocket) void {
    if (!self._dispatch_queued) {
        return;
    }
    self._dispatch_queued = false;
    self._http_client.wsDequeue(&self._dispatch_node);
    self.releaseRef(self._exec.page);
}

fn clearEvents(self: *WebSocket) void {
    self._events.clearRetainingCapacity();
    self._batch_bytes = 0;
    if (self._batch_arena) |arena| {
        self._batch_arena = null;
        arena.release();
    }
}

fn queueMessage(self: *WebSocket, msg: Message) !void {
    const was_empty = self._send_queue.items.len == 0;
    try self._send_queue.append(self._arena.allocator(), msg);

    if (was_empty) {
        // Unpause the send callback so libcurl will request data
        if (self._conn) |conn| {
            conn.pause(.{ .cont = true }) catch |err| {
                // our caller is doing `errdefer errdefer arena.release();` which
                // will free msg. So we have to pop it out.
                _ = self._send_queue.pop();
                return err;
            };
        }
    }
}

fn isValidProtocol(protocol: []const u8) bool {
    if (protocol.len == 0) return false;
    for (protocol) |c| {
        // Control characters and non-ASCII
        if (c <= 31 or c >= 127) return false;
        // Separators per RFC 2616
        switch (c) {
            '(', ')', '<', '>', '@', ',', ';', ':', '\\', '"', '/', '[', ']', '?', '=', '{', '}', ' ', '\t' => return false,
            else => {},
        }
    }
    return true;
}

/// WebSocket send() accepts string, Blob, ArrayBuffer, or TypedArray
const SendData = union(enum) {
    blob: *Blob,
    js_val: js.Value,
};

pub fn send(self: *WebSocket, data: SendData) !void {
    if (self._ready_state != .open) {
        return error.InvalidStateError;
    }

    switch (data) {
        .blob => |blob| {
            const arena = try self._exec.getArena(blob._slice.len, "WebSocket.message");
            errdefer arena.release();
            try self.queueMessage(.{ .data = try self.frameMessage(arena, .binary, blob._slice, .borrowed) });
        },
        .js_val => |js_val| {
            if (js_val.isArrayBuffer() == false and js_val.isArrayBufferView() == false) {
                // Anything that isn't a buffer is sent as its string, as in Chrome
                const str = try js_val.toString();
                const arena = try self._exec.getArena(str.len(), "WebSocket.message");
                errdefer arena.release();
                const text = try str.toSliceWithAlloc(arena.allocator());
                try self.queueMessage(.{ .data = try self.frameMessage(arena, .text, text, .owned) });
            } else {
                const buffer = (try js_val.toZig(js.BufferSource)).bytes;

                const arena = try self._exec.getArena(buffer.len, "WebSocket.message");
                errdefer arena.release();
                try self.queueMessage(.{ .data = try self.frameMessage(arena, .binary, buffer, .borrowed) });
            }
        },
    }
}

/// The frames that carry `data`, `owned` when it lives in `arena` already.
fn frameMessage(self: *WebSocket, arena: *lp.Arena, frame_type: http.WsFrameType, data: []const u8, ownership: enum { owned, borrowed }) !Message.Data {
    const allocator = arena.allocator();
    var message: Message.Data = .{
        .arena = arena,
        .frame_type = frame_type,
        .len = data.len,
        .deflated = self._deflate != null,
        .payload = undefined,
        .frame_ends = undefined,
    };
    const stealth = self._http_client.isStealth();
    var frame_ends: std.ArrayList(usize) = .empty;

    if (self._deflate) |*deflate| {
        // Chrome lets the compressed bytes pile up to at least this many
        // before it makes a frame of them.
        const min_frame = 4096;
        var payload: std.ArrayList(u8) = .empty;
        var cut = self._send_pipe.cut(data.len);
        var framed: usize = 0;
        var rest = data;
        while (true) {
            const n = cut.next() orelse 0;
            const last = n == rest.len;
            try deflate.compress(allocator, &payload, rest[0..n], last);
            rest = rest[n..];
            if (last or payload.items.len - framed >= min_frame) {
                framed = payload.items.len;
                try frame_ends.append(allocator, framed);
            }
            if (last) break;
        }
        message.payload = payload.items;
    } else {
        message.payload = switch (ownership) {
            .owned => data,
            .borrowed => try allocator.dupe(u8, data),
        };
        if (stealth) {
            var cut = self._send_pipe.cut(data.len);
            var end: usize = 0;
            while (cut.next()) |n| {
                end += n;
                try frame_ends.append(allocator, end);
            }
        }
        if (frame_ends.items.len == 0) {
            try frame_ends.append(allocator, data.len);
        }
    }
    message.frame_ends = frame_ends.items;
    return message;
}

pub fn close(self: *WebSocket, code_: ?u16, reason_: ?[]const u8) !void {
    if (self._ready_state == .closing or self._ready_state == .closed) {
        return;
    }

    // Validate close code per spec: must be 1000 or in range 3000-4999
    if (code_) |code| {
        if (code != 1000 and (code < 3000 or code > 4999)) {
            return error.InvalidAccessError;
        }
    }

    // Without either, the close frame is empty.
    const code: ?u16 = code_ orelse if (reason_ == null) null else 1000;
    const reason = reason_ orelse "";

    if (self._ready_state == .connecting) {
        // Connection not yet established - fail it. The close event is
        // buffered like everything else; anything already received but
        // undelivered (open, messages) is dropped.
        self._ready_state = .closed;
        self._close_code = code;
        self._close_reason = try self._arena.dupe(u8, reason);
        self.releaseTransport();
        self.clearEvents();
        self.bufferEvent(.local_close) catch {
            self.unlinkDispatch();
            self.deactivate();
        };
        return;
    }

    self._ready_state = .closing;
    self._close_code = code;
    self._close_reason = try self._arena.dupe(u8, reason);
    // Once it's sent, waitForClose.
    try self.queueMessage(.close);
}

pub fn getUrl(self: *const WebSocket) []const u8 {
    return self._url;
}

fn getReadyState(self: *const WebSocket) u16 {
    return @backingInt(self._ready_state);
}

fn getBufferedAmount(self: *const WebSocket) u32 {
    var buffered: u32 = 0;
    for (self._send_queue.items) |msg| {
        switch (msg) {
            .data => |data| buffered += @intCast(data.len),
            .close => buffered += @intCast(2 + self._close_reason.len),
        }
    }
    return buffered;
}

fn getBinaryType(self: *const WebSocket) []const u8 {
    return @tagName(self._binary_type);
}

pub fn getProtocol(self: *const WebSocket) []const u8 {
    return self._protocol;
}

pub fn getExtensions(self: *const WebSocket) []const u8 {
    return self._extensions;
}

fn setBinaryType(self: *WebSocket, value: []const u8) void {
    if (std.meta.stringToEnum(BinaryType, value)) |bt| {
        self._binary_type = bt;
    }
}

fn dispatchOpenEvent(self: *WebSocket) !void {
    const exec = self._exec;
    const target = self.asEventTarget();

    if (exec.hasDirectListeners(target, "open")) {
        const event = try Event.initTrusted(comptime .wrap("open"), .{}, exec.page);
        try exec.dispatch(target, event, .{ .context = "WebSocket open" });
    }
}

fn dispatchMessageEvent(self: *WebSocket, data: []const u8, frame_type: http.WsFrameType) !void {
    const exec = self._exec;
    const target = self.asEventTarget();

    if (exec.hasDirectListeners(target, "message")) {
        const msg_data: MessageEvent.Data = if (frame_type == .binary)
            switch (self._binary_type) {
                .arraybuffer => .{ .arraybuffer = .{ .values = data } },
                .blob => blk: {
                    const blob = try Blob.initFromBytes(data, "", exec);
                    blob.acquireRef();
                    break :blk .{ .blob = blob };
                },
            }
        else
            .{ .string = data };

        const event = try MessageEvent.initTrusted(comptime .wrap("message"), .{
            .data = msg_data,
            .origin = "",
        }, exec.page);
        try exec.dispatch(target, event.asEvent(), .{ .context = "WebSocket message" });
    }
}

fn dispatchErrorEvent(self: *WebSocket) !void {
    const exec = self._exec;
    const target = self.asEventTarget();

    if (exec.hasDirectListeners(target, "error")) {
        const event = try Event.initTrusted(comptime .wrap("error"), .{}, exec.page);
        try exec.dispatch(target, event, .{ .context = "WebSocket error" });
    }
}

fn dispatchCloseEvent(self: *WebSocket, code: u16, reason: []const u8, was_clean: bool) !void {
    const exec = self._exec;
    const target = self.asEventTarget();

    if (exec.hasDirectListeners(target, "close")) {
        const event = try CloseEvent.initTrusted(comptime .wrap("close"), .{
            .code = code,
            .reason = reason,
            .wasClean = was_clean,
        }, exec.page);
        try exec.dispatch(target, event.asEvent(), .{ .context = "WebSocket close" });
    }
}

fn sendDataCallback(buffer: [*]u8, buf_count: usize, buf_len: usize, data: *anyopaque) callconv(.c) usize {
    if (comptime lp.IS_DEBUG) {
        std.debug.assert(buf_count == 1);
    }
    const conn: *http.Connection = @ptrCast(@alignCast(data));
    return _sendDataCallback(conn, buffer[0..buf_len]) catch |err| {
        log.debug(.websocket, "send callback", .{ .err = err });
        return http.readfunc_pause;
    };
}

fn _sendDataCallback(conn: *http.Connection, buf: []u8) !usize {
    lp.assert(buf.len > 0, "WS short buffer", .{ .len = buf.len });

    const self = conn.transport.websocket;

    if (self._send_queue.items.len == 0) {
        // No data to send - pause until queueMessage is called
        return http.readfunc_pause;
    }

    const msg = &self._send_queue.items[0];

    switch (msg.*) {
        .close => {
            // Close frame: 2 bytes for code (big-endian) + optional reason
            // (max 123 bytes per spec), or nothing.
            var close_payload: [125]u8 = undefined;
            const payload: []const u8 = if (self._close_code) |code| blk: {
                const reason = self._close_reason[0..@min(self._close_reason.len, 123)];
                std.mem.writeInt(u16, close_payload[0..2], code, .big);
                @memcpy(close_payload[2..][0..reason.len], reason);
                break :blk close_payload[0 .. 2 + reason.len];
            } else "";

            if (self._send_offset == 0) {
                try conn.wsStartFrame(.close, payload.len, .{});
            }

            const remaining = payload[self._send_offset..];
            const to_copy = @min(remaining.len, buf.len);
            @memcpy(buf[0..to_copy], remaining[0..to_copy]);

            self._send_offset += to_copy;
            if (self._send_offset == payload.len) {
                _ = self._send_queue.orderedRemove(0);
                self._send_offset = 0;
                self.waitForClose();
            }
            return to_copy;
        },
        .data => |data| return self.writeFrame(conn, buf, data),
    }
}

fn writeFrame(self: *WebSocket, conn: *http.Connection, buf: []u8, message: Message.Data) !usize {
    const start = if (self._send_frame == 0) 0 else message.frame_ends[self._send_frame - 1];
    const end = message.frame_ends[self._send_frame];
    const last = self._send_frame + 1 == message.frame_ends.len;

    var room = buf.len;
    if (self._send_offset == start) {
        if (comptime lp.IS_DEBUG) {
            log.debug(.websocket, "send frame", .{ .url = self._url, .len = end - start, .last = last });
        }
        try conn.wsStartFrame(message.frame_type, end - start, .{ .more = last == false, .deflated = message.deflated });
        // libcurl puts the frame's header in front of what we return. Leaving
        // room for it keeps the writes, hence the TLS records, full.
        const header_len: usize = if (end - start > 65535) 14 else if (end - start > 125) 8 else 6;
        room = @max(room -| header_len, 1);
    }

    const to_copy = @min(end - self._send_offset, room);
    @memcpy(buf[0..to_copy], message.payload[self._send_offset..][0..to_copy]);
    self._send_offset += to_copy;

    if (self._send_offset == end) {
        if (last) {
            const removed = self._send_queue.orderedRemove(0);
            removed.deinit(self._exec.page);
            self._send_frame = 0;
            self._send_offset = 0;
            if (comptime lp.IS_DEBUG) {
                log.debug(.websocket, "send complete", .{ .url = self._url, .queue = self._send_queue.items.len });
            }
        } else {
            self._send_frame += 1;
        }
    }

    return to_copy;
}

fn receivedDataCallback(buffer: [*]const u8, buf_count: usize, buf_len: usize, data: *anyopaque) callconv(.c) usize {
    if (comptime lp.IS_DEBUG) {
        std.debug.assert(buf_count == 1);
    }
    const conn: *http.Connection = @ptrCast(@alignCast(data));
    _receivedDataCallback(conn, buffer[0..buf_len]) catch |err| {
        log.debug(.websocket, "receive callback", .{ .err = err });
        // TODO: are there errors, like an invalid frame, that we shouldn't treat
        // as an error?
        return http.writefunc_error;
    };

    return buf_len;
}

fn _receivedDataCallback(conn: *http.Connection, data: []const u8) !void {
    const self = conn.transport.websocket;
    const meta = conn.wsMeta() orelse {
        log.err(.websocket, "missing meta", .{ .url = self._url });
        return error.NoFrameMeta;
    };

    const buffer = switch (meta.frame_type) {
        .text, .binary, .cont => &self._recv_buffer,
        .close, .ping, .pong => &self._recv_control,
    };

    if (meta.offset == 0) {
        if (comptime lp.IS_DEBUG) {
            log.debug(.websocket, "incoming frame", .{ .url = self._url, .len = meta.len, .bytes_left = meta.bytes_left, .type = meta.frame_type, .more = meta.opts.more, .deflated = meta.opts.deflated });
        }
        if (meta.opts.deflated and self._deflate == null) {
            return error.InvalidFrame;
        }
        // Start of new frame. Make room for it.
        const len = buffer.items.len + meta.len + meta.bytes_left;
        if (len > self._http_client.max_response_size) {
            return error.MessageTooLarge;
        }
        try buffer.ensureTotalCapacity(self._arena.allocator(), len);
    }

    try buffer.appendSlice(self._arena.allocator(), data);

    if (meta.bytes_left > 0 or meta.opts.more) {
        // still more data waiting for this frame, or frames for this message
        return;
    }

    const message = buffer.items;
    defer buffer.clearRetainingCapacity();
    switch (meta.frame_type) {
        .text, .binary => if (meta.opts.deflated) {
            const arena = try self._exec.getArena(message.len, "WebSocket.inflate");
            defer arena.release();
            const inflated = try self._deflate.?.decompress(arena.allocator(), message, self._http_client.max_response_size);
            try self.bufferMessage(inflated, meta.frame_type);
        } else {
            try self.bufferMessage(message, meta.frame_type);
        },
        .close => {
            if (self._received_close != null) {
                return;
            }
            // Parse close frame: 2-byte code (big-endian) + optional reason
            self._received_close = if (message.len >= 2) .{
                .code = std.mem.readInt(u16, message[0..2], .big),
                .reason = try self._arena.dupe(u8, message[2..]),
            } else .{
                .code = no_status_received,
                .reason = "",
            };
            try self.bufferEvent(.close_frame);
        },
        .ping, .pong, .cont => {},
    }
}

// libcurl has no mechanism to signal that the connection is established. The
// best option I could come up with was looking for an upgrade header response.
fn receivedHeaderCallback(buffer: [*]const u8, header_count: usize, buf_len: usize, data: *anyopaque) callconv(.c) usize {
    if (comptime lp.IS_DEBUG) {
        std.debug.assert(header_count == 1);
    }
    const conn: *http.Connection = @ptrCast(@alignCast(data));
    const self = conn.transport.websocket;
    const header = buffer[0..buf_len];

    if (self._got_101 == false and std.mem.startsWith(u8, header, "HTTP/")) {
        if (std.mem.find(u8, header, " 101 ")) |_| {
            self._got_101 = true;
        }
        return buf_len;
    }

    // Empty line = end of headers
    if (buf_len <= 2) {
        if (!self._got_101 or !self._got_upgrade) {
            return 0;
        }

        log.info(.websocket, "connected", .{ .url = self._url });

        // readyState flips to .open and onopen fires at delivery
        self.bufferEvent(.open) catch return 0;
        return buf_len;
    }

    const colon = std.mem.findScalarPos(u8, header, 0, ':') orelse {
        // weird, continue...
        return buf_len;
    };

    const header_name = header[0..colon];
    const value = std.mem.trim(u8, header[colon + 1 ..], " \t\r\n");

    if (std.ascii.eqlIgnoreCase(header_name, "upgrade")) {
        if (std.ascii.eqlIgnoreCase(value, "websocket")) {
            self._got_upgrade = true;
        }
    } else if (std.ascii.eqlIgnoreCase(header_name, "sec-websocket-protocol")) {
        // TODO, we should validate this against our sent list.
        self._protocol = self._arena.dupe(u8, value) catch |err| {
            log.err(.websocket, "dupe protocol", .{ .err = err });
            return 0;
        };
    } else if (std.ascii.eqlIgnoreCase(header_name, "sec-websocket-extensions") and self._http_client.isStealth()) {
        self.acceptExtensions(value) catch |err| {
            log.info(.websocket, "bad extensions", .{ .err = err, .value = value });
            return 0;
        };
    }

    return buf_len;
}

fn acceptExtensions(self: *WebSocket, value: []const u8) !void {
    if (self._deflate != null) {
        return error.InvalidExtension;
    }
    self._deflate = .{ .params = try .parse(value) };
    self._extensions = try self._arena.dupe(u8, value);
}

const Message = union(enum) {
    close,
    data: Data,

    const Data = struct {
        arena: *lp.Arena,
        frame_type: http.WsFrameType,
        /// Of the page's message, which `payload` may hold compressed.
        len: usize,
        deflated: bool,
        payload: []const u8,
        /// Where each frame ends in `payload`. There's at least one.
        frame_ends: []const usize,
    };

    fn deinit(self: Message, _: *Page) void {
        switch (self) {
            .data => |data| data.arena.release(),
            .close => {},
        }
    }
};

pub const JsApi = struct {
    pub const bridge = js.Bridge(WebSocket);

    pub const Meta = struct {
        pub const name = "WebSocket";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const constructor = bridge.constructor(WebSocket.init, .{});

    pub const url = bridge.accessor(WebSocket.getUrl, null, .{});
    pub const readyState = bridge.accessor(WebSocket.getReadyState, null, .{});
    pub const bufferedAmount = bridge.accessor(WebSocket.getBufferedAmount, null, .{});
    pub const onopen = EventTarget.handlerAccessor(WebSocket, "open");
    pub const onerror = EventTarget.handlerAccessor(WebSocket, "error");
    pub const onclose = EventTarget.handlerAccessor(WebSocket, "close");
    pub const extensions = bridge.accessor(WebSocket.getExtensions, null, .{});
    pub const protocol = bridge.accessor(WebSocket.getProtocol, null, .{});
    pub const onmessage = EventTarget.handlerAccessor(WebSocket, "message");
    pub const binaryType = bridge.accessor(WebSocket.getBinaryType, WebSocket.setBinaryType, .{});
    pub const CONNECTING = bridge.property(@backingInt(ReadyState.connecting), .{ .template = true });
    pub const OPEN = bridge.property(@backingInt(ReadyState.open), .{ .template = true });
    pub const CLOSING = bridge.property(@backingInt(ReadyState.closing), .{ .template = true });
    pub const CLOSED = bridge.property(@backingInt(ReadyState.closed), .{ .template = true });
    pub const close = bridge.function(WebSocket.close, .{});
    pub const send = bridge.function(WebSocket.send, .{});
};

const testing = @import("../../../testing.zig");
test "WebApi: WebSocket" {
    try testing.htmlRunner("net/websocket.html", .{});
}

test "WebApi: WebSocket in worker" {
    try testing.htmlRunner("net/websocket_worker.html", .{});
}

// Production crash (release overflow on unrelated pooled objects): send()
// released the message arena on a failed unpause while the message stayed in
// _send_queue, which released it again later — a pooled-arena double release.
test "WebApi: WebSocket send owns its message arena once when the unpause fails" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    const ws = try WebSocket.init("ws://127.0.0.1:9582/ws", null, &frame.js.execution);
    try testing.expect(ws._conn != null);

    // connect() tracked the easy handle but no tick has performed it, so
    // libcurl has no connection behind it and curl_easy_pause fails: the
    // same state as a send() on a socket the peer already closed, before
    // the close has been dispatched.
    ws._ready_state = .open;

    const message = try ls.local.exec("'hello'", null);
    try testing.expectError(error.BadFunctionArgument, ws.send(.{ .js_val = message }));

    // The queued message owns the arena. A failed send must not leave it
    // queued with its arena already released.
    try testing.expectEqual(0, ws._send_queue.items.len);
}
