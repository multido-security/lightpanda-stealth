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
const lp = @import("lightpanda");

const js = @import("../../js/js.zig");
const Page = @import("../../Page.zig");

const Event = @import("../Event.zig");

const String = lp.String;

const PromiseRejectionEvent = @This();

pub const Proto = Event;

_proto: *Event,
_reason: ?js.Value.Global = null,
_promise: ?js.Promise.Global = null,

const PromiseRejectionEventOptions = struct {
    promise: ?js.Promise.Global = null,
    reason: ?js.Value.Global = null,
};

const Options = Event.inheritOptions(PromiseRejectionEvent, PromiseRejectionEventOptions);

// new PromiseRejectionEvent(type, init): the dictionary is required, and so
// is its promise.
fn construct(typ: []const u8, opts: Options, exec: *const js.Execution) !*PromiseRejectionEvent {
    if (opts.promise == null) {
        if (opts.reason) |r| r.release();
        return exec.js.fail(error.TypeError, "Failed to construct 'PromiseRejectionEvent': Failed to read the 'promise' property from 'PromiseRejectionEventInit': Required member is undefined.", .{});
    }
    return init(typ, opts, false, exec.page);
}

// unhandledrejection and rejectionhandled come from the browser: trusted.
pub fn initTrusted(typ: []const u8, opts: Options, page: *Page) !*PromiseRejectionEvent {
    return init(typ, opts, true, page);
}

fn init(typ: []const u8, opts: Options, trusted: bool, page: *Page) !*PromiseRejectionEvent {
    const arena = try page.getArena(.tiny, "PromiseRejectionEvent");
    errdefer arena.release();
    const type_string = try String.init(arena.allocator(), typ, .{});

    const event = try page.factory.event(
        arena,
        type_string,
        PromiseRejectionEvent{
            ._proto = undefined,
            ._reason = opts.reason,
            ._promise = opts.promise,
        },
    );

    Event.populatePrototypes(event, opts, trusted);
    return event;
}

pub fn deinit(self: *PromiseRejectionEvent, _: *Page) void {
    if (self._reason) |r| {
        r.release();
    }
    if (self._promise) |p| {
        p.release();
    }
}

pub fn asEvent(self: *PromiseRejectionEvent) *Event {
    return self._proto;
}

fn getReason(self: *const PromiseRejectionEvent) ?js.Value.Global {
    return self._reason;
}

fn getPromise(self: *const PromiseRejectionEvent) ?js.Promise.Global {
    return self._promise;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(PromiseRejectionEvent);

    pub const Meta = struct {
        pub const name = "PromiseRejectionEvent";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const constructor = bridge.constructor(PromiseRejectionEvent.construct, .{});

    pub const promise = bridge.accessor(PromiseRejectionEvent.getPromise, null, .{});
    pub const reason = bridge.accessor(PromiseRejectionEvent.getReason, null, .{ .null_as_undefined = true });
};

const testing = @import("../../../testing.zig");
test "WebApi: PromiseRejectionEvent" {
    try testing.htmlRunner("event/promise_rejection.html", .{});
}
