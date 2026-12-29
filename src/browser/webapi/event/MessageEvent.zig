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

const js = @import("../../js/js.zig");
const Page = @import("../../Page.zig");

const Event = @import("../Event.zig");
const MessagePort = @import("../MessagePort.zig");
const Window = @import("../Window.zig");

const String = lp.String;

const MessageEvent = @This();

pub const Proto = Event;

_proto: *Event,
_data: ?Data = null,
_origin: []const u8 = "",
_last_event_id: []const u8 = "",
_source: ?Source = null,
_ports: []const *MessagePort = &.{},

pub const Source = union(enum) {
    window: *Window,
    port: *MessagePort,
};

const MessageEventOptions = struct {
    data: ?Data = null,
    lastEventId: ?[]const u8 = null,
    origin: ?[]const u8 = null,
    ports: []const *MessagePort = &.{},
    source: ?Source = null,
};

pub const Data = union(enum) {
    value: js.Value.Global,
    string: []const u8,
    arraybuffer: js.ArrayBuffer,
    blob: *@import("../Blob.zig"),
};

const Options = Event.inheritOptions(MessageEvent, MessageEventOptions);

pub fn init(typ: []const u8, opts_: ?Options, page: *Page) !*MessageEvent {
    const arena = try page.getArena(.small, "MessageEvent");
    errdefer arena.release();
    const type_string = try String.init(arena.allocator(), typ, .{});
    return initWithTrusted(arena, type_string, opts_, false, page);
}

pub fn initTrusted(typ: String, opts_: ?Options, page: *Page) !*MessageEvent {
    const arena = try page.getArena(.small, "MessageEvent.trusted");
    errdefer arena.release();
    return initWithTrusted(arena, typ, opts_, true, page);
}

fn initWithTrusted(arena: *lp.Arena, typ: String, opts_: ?Options, trusted: bool, page: *Page) !*MessageEvent {
    const opts = opts_ orelse Options{};

    const event = try page.factory.event(
        arena,
        typ,
        MessageEvent{
            ._proto = undefined,
            ._data = opts.data,
            ._origin = if (opts.origin) |str| try arena.dupe(u8, str) else "",
            ._last_event_id = if (opts.lastEventId) |str| try arena.dupe(u8, str) else "",
            ._source = opts.source,
            ._ports = if (opts.ports.len == 0) &.{} else try arena.dupe(*MessagePort, opts.ports),
        },
    );

    Event.populatePrototypes(event, opts, trusted);
    return event;
}

pub fn deinit(self: *MessageEvent, page: *Page) void {
    if (self._data) |d| {
        switch (d) {
            .value => |js_val| js_val.release(),
            .blob => |blob| blob.releaseRef(page),
            .string, .arraybuffer => {},
        }
    }
}

pub fn asEvent(self: *MessageEvent) *Event {
    return self._proto;
}

pub fn getData(self: *const MessageEvent) ?Data {
    return self._data;
}

pub fn getOrigin(self: *const MessageEvent) []const u8 {
    return self._origin;
}

fn getLastEventId(self: *const MessageEvent) []const u8 {
    return self._last_event_id;
}

const SourceAccess = union(enum) {
    window: Window.Access,
    port: *MessagePort,
};

fn getSource(self: *const MessageEvent, exec: *js.Execution) ?SourceAccess {
    const source = self._source orelse return null;
    switch (source) {
        .port => |port| return .{ .port = port },
        .window => |window| switch (exec.js.global) {
            .frame => |frame| return .{ .window = Window.Access.init(frame.window, window) },
            .worker => {
                // a window source should never reach a worker context
                if (comptime lp.IS_DEBUG) {
                    std.debug.assert(false);
                }
                return null;
            },
        },
    }
}

fn getPorts(self: *const MessageEvent) []const *MessagePort {
    return self._ports;
}

// Not sent by a user gesture's frame, so no activation is passed along.
fn getUserActivation(_: *const MessageEvent) ?*@import("../NavigatorFeatures.zig").UserActivation {
    return null;
}

fn initMessageEvent(
    self: *MessageEvent,
    typ: []const u8,
    bubbles: ?bool,
    cancelable: ?bool,
    data: ?js.Value,
    origin: ?[]const u8,
    last_event_id: ?[]const u8,
    source: ?Source,
    ports: ?[]const *MessagePort,
    page: *Page,
) !void {
    const event = self._proto;
    if (event._event_phase != .none) return;
    try event.initEvent(typ, bubbles, cancelable);
    const arena = event._arena.allocator();
    const new_data: ?Data = if (data) |value| .{ .value = try value.persist() } else null;
    if (self._data) |old| switch (old) {
        .value => |js_val| js_val.release(),
        .blob => |blob| blob.releaseRef(page),
        .string, .arraybuffer => {},
    };
    self._data = new_data;
    self._origin = try arena.dupe(u8, origin orelse "");
    self._last_event_id = try arena.dupe(u8, last_event_id orelse "");
    self._source = source;
    const p = ports orelse &.{};
    self._ports = if (p.len == 0) &.{} else try arena.dupe(*MessagePort, p);
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(MessageEvent);

    pub const Meta = struct {
        pub const name = "MessageEvent";
        pub var class_id: bridge.ClassId = undefined;
        pub const constructor_after = "initMessageEvent";
    };

    pub const constructor = bridge.constructor(MessageEvent.init, .{});
    pub const data = bridge.accessor(MessageEvent.getData, null, .{});
    pub const origin = bridge.accessor(MessageEvent.getOrigin, null, .{});
    pub const lastEventId = bridge.accessor(MessageEvent.getLastEventId, null, .{});
    pub const source = bridge.accessor(MessageEvent.getSource, null, .{});
    pub const ports = bridge.accessor(MessageEvent.getPorts, null, .{});
    pub const userActivation = bridge.accessor(MessageEvent.getUserActivation, null, .{});
    pub const initMessageEvent = bridge.function(MessageEvent.initMessageEvent, .{ .length = 1 });
};

const testing = @import("../../../testing.zig");
test "WebApi: MessageEvent" {
    try testing.htmlRunner("event/message.html", .{});
}
