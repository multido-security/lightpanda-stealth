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

// https://drafts.csswg.org/css-view-transitions-2/
//
// document.startViewTransition() and the element-scoped
// element.startViewTransition(). Nothing is captured or animated: the update
// callback runs at the next frame, then updateCallbackDone, ready and
// finished settle in that order, as they do in Chrome when no animation
// applies.

const std = @import("std");
const lp = @import("lightpanda");

const js = @import("../js/js.zig");
const IteratorParent = @import("collections/iterator.zig").IteratorPrototype;
const Frame = @import("../Frame.zig");
const Element = @import("Element.zig");
const Document = @import("Document.zig");
const DOMException = @import("DOMException.zig");
const Highlight = @import("css/Highlight.zig");
const GenericIterator = @import("collections/iterator.zig").Entry;

const log = lp.log;
const Execution = js.Execution;

pub fn registerTypes() []const type {
    return &.{
        ViewTransition,
        ViewTransitionTypeSet,
        ViewTransitionTypeSet.ValueIterator,
        ViewTransitionTypeSet.EntryIterator,
    };
}

// Each element's active scoped transition.
pub const Lookup = std.AutoHashMapUnmanaged(*Element, *ViewTransition);

// How long until the "next frame" runs the update callback, as for
// requestAnimationFrame.
const frame_delay_ms = 5;

const ViewTransition = @This();

_frame: *Frame,
_scope: Scope,
_root: *Element,
_types: *ViewTransitionTypeSet,
_update: ?js.Function.Global,
_update_done: js.PromiseResolver.Global,
_ready: js.PromiseResolver.Global,
_finished: js.PromiseResolver.Global,
_phase: Phase = .scheduled,
_ready_settled: bool = false,

const Scope = union(enum) {
    document: *Document,
    element: *Element,
};

const Phase = enum {
    // waiting for the next frame to run the update callback
    scheduled,
    // the update callback's promise is pending
    updating,
    done,
};

// document.startViewTransition(callbackOptions)
pub fn startForDocument(document: *Document, options: ?js.Value, frame: *Frame) !*ViewTransition {
    const root = document.getDocumentElement() orelse {
        return frame.js.fail(error.InvalidStateError, "The document has no root element.", .{});
    };
    return start(.{ .document = document }, root, options, frame);
}

// element.startViewTransition(callbackOptions)
pub fn startForElement(element: *Element, options: ?js.Value, frame: *Frame) !*ViewTransition {
    return start(.{ .element = element }, element, options, frame);
}

pub fn activeForDocument(document: *const Document) ?*ViewTransition {
    return document._active_view_transition;
}

pub fn activeForElement(element: *Element, frame: *Frame) ?*ViewTransition {
    return frame.page.view_transitions.get(element);
}

fn start(scope: Scope, root: *Element, options: ?js.Value, frame: *Frame) !*ViewTransition {
    const local = frame.js.local.?;

    var update: ?js.Function = null;
    const types = try ViewTransitionTypeSet.init(frame);
    if (options) |value| {
        if (value.isFunction()) {
            update = try value.toZig(js.Function);
        } else if (value.isObject()) {
            // dictionary members, in lexicographic order
            const object = value.toObject();
            const types_value = try object.get("types");
            if (!types_value.isNullOrUndefined()) {
                for (try types_value.toZig([]const []const u8)) |name| {
                    _ = try types.add(name, frame);
                }
            }
            const update_value = try object.get("update");
            if (!update_value.isNullOrUndefined()) {
                update = update_value.toZig(js.Function) catch {
                    return frame.js.fail(error.TypeError, "Failed to read the 'update' property from 'StartViewTransitionOptions': The provided value is not of type 'ViewTransitionUpdateCallback'.", .{});
                };
            }
        } else if (!value.isNullOrUndefined()) {
            return frame.js.fail(error.TypeError, "The provided value is not of type '(StartViewTransitionOptions or ViewTransitionUpdateCallback)'.", .{});
        }
    }

    const update_done = local.createPromiseResolver();
    const ready = local.createPromiseResolver();
    const finished = local.createPromiseResolver();
    // ready rejects whenever a transition is skipped; nobody has to listen
    ready.promise().markAsHandled();

    const self = try frame._factory.create(ViewTransition{
        ._frame = frame,
        ._scope = scope,
        ._root = root,
        ._types = types,
        ._update = if (update) |f| try f.persist() else null,
        ._update_done = try update_done.persist(),
        ._ready = try ready.persist(),
        ._finished = try finished.persist(),
    });

    // A new transition aborts the one it replaces.
    if (self.active()) |previous| {
        previous.skip(DOMException.init("Old view transition aborted by new view transition.", "AbortError"));
    }
    switch (scope) {
        .document => |document| document._active_view_transition = self,
        .element => |element| try frame.page.view_transitions.put(frame.page.arena, element, self),
    }

    try frame.js.scheduler.add(self, run, frame_delay_ms, .{
        .name = "ViewTransition.update",
        .finalizer = cancelled,
    });
    return self;
}

// The scope's current active transition.
fn active(self: *const ViewTransition) ?*ViewTransition {
    return switch (self._scope) {
        .document => |document| document._active_view_transition,
        .element => |element| self._frame.page.view_transitions.get(element),
    };
}

fn clearActive(self: *ViewTransition) void {
    if (self.active() != self) return;
    switch (self._scope) {
        .document => |document| document._active_view_transition = null,
        .element => |element| _ = self._frame.page.view_transitions.remove(element),
    }
}

// The resolvers stay: the promise getters read through them for as long as
// the transition lives.
fn release(self: *ViewTransition) void {
    if (self._update) |update| update.release();
    self._update = null;
}

// The page went away before the next frame.
fn cancelled(ctx: *anyopaque) void {
    const self: *ViewTransition = @ptrCast(@alignCast(ctx));
    self._phase = .done;
    self.release();
}

// The next frame: run the update callback.
fn run(ctx: *anyopaque) anyerror!?u32 {
    const self: *ViewTransition = @ptrCast(@alignCast(ctx));

    var ls: js.Local.Scope = undefined;
    self._frame.js.localScope(&ls);
    defer ls.deinit();
    const local = &ls.local;

    self._phase = .updating;
    const update = self._update orelse {
        self.updated();
        return null;
    };

    var try_catch: js.TryCatch = undefined;
    try_catch.init(local);
    defer try_catch.deinit();

    const result = ls.toLocal(update).callRethrow(js.Value, .{}) catch |err| {
        if (err == error.ExecutionTerminated) {
            return err;
        }
        if (try_catch.exceptionValue()) |exception| {
            self.updateFailed(exception);
        } else {
            self.updateFailed(try local.zigValueToJs(DOMException.init("The update callback failed.", "AbortError"), .{}));
        }
        return null;
    };

    if (result.isPromise() == false) {
        self.updated();
        return null;
    }
    const on_fulfilled = local.newCallback(onUpdateFulfilled, self);
    const on_rejected = local.newCallback(onUpdateRejected, self);
    _ = result.toPromise().thenAndCatch(on_fulfilled, on_rejected) catch {
        self.updated();
    };
    return null;
}

fn onUpdateFulfilled(self: *ViewTransition, _: ?js.Value) void {
    self.updated();
}

fn onUpdateRejected(self: *ViewTransition, reason: ?js.Value) void {
    var ls: js.Local.Scope = undefined;
    self._frame.js.localScope(&ls);
    defer ls.deinit();
    self.updateFailed(reason orelse (ls.local.zigValueToJs(js.Undefined{}, .{}) catch return));
}

// The DOM was updated: with nothing to animate, the transition is ready and
// then finished.
fn updated(self: *ViewTransition) void {
    if (self._phase == .done) return;
    self._phase = .done;

    var ls: js.Local.Scope = undefined;
    self._frame.js.localScope(&ls);
    defer ls.deinit();
    const local = &ls.local;

    self._update_done.local(local).resolve("ViewTransition.updateCallbackDone", js.Undefined{});
    if (!self._ready_settled) {
        self._ready_settled = true;
        self._ready.local(local).resolve("ViewTransition.ready", js.Undefined{});
    }
    self.clearActive();
    self._finished.local(local).resolve("ViewTransition.finished", js.Undefined{});
    self.release();
}

// The update callback threw or its promise rejected: every promise rejects
// with its reason.
fn updateFailed(self: *ViewTransition, reason: js.Value) void {
    if (self._phase == .done) return;
    self._phase = .done;

    var ls: js.Local.Scope = undefined;
    self._frame.js.localScope(&ls);
    defer ls.deinit();
    const local = &ls.local;

    self._update_done.local(local).reject("ViewTransition.updateCallbackDone", reason);
    if (!self._ready_settled) {
        self._ready_settled = true;
        self._ready.local(local).reject("ViewTransition.ready", reason);
    }
    self.clearActive();
    self._finished.local(local).reject("ViewTransition.finished", reason);
    self.release();
}

// Skipped before it was ready: ready rejects, but the update callback still
// runs and finished follows it.
fn skip(self: *ViewTransition, reason: DOMException) void {
    if (self._phase == .done or self._ready_settled) return;
    self._ready_settled = true;

    var ls: js.Local.Scope = undefined;
    self._frame.js.localScope(&ls);
    defer ls.deinit();
    self._ready.local(&ls.local).reject("ViewTransition.ready", reason);
}

fn skipTransition(self: *ViewTransition) void {
    self.skip(DOMException.init("Transition was skipped. skipTransition() called", "AbortError"));
}

fn getFinished(self: *const ViewTransition, frame: *Frame) !js.Promise {
    return self.promiseOf(self._finished, frame);
}

fn getReady(self: *const ViewTransition, frame: *Frame) !js.Promise {
    return self.promiseOf(self._ready, frame);
}

fn getUpdateCallbackDone(self: *const ViewTransition, frame: *Frame) !js.Promise {
    return self.promiseOf(self._update_done, frame);
}

fn promiseOf(_: *const ViewTransition, resolver: js.PromiseResolver.Global, frame: *Frame) !js.Promise {
    return resolver.local(frame.js.local.?).promise();
}

fn getTypes(self: *const ViewTransition) *ViewTransitionTypeSet {
    return self._types;
}

fn getTransitionRoot(self: *const ViewTransition) *Element {
    return self._root;
}

// Extends the transition until the promise settles; with nothing animating
// there is nothing to extend.
fn waitUntil(_: *ViewTransition, _: js.Value) void {}

pub const JsApi = struct {
    pub const bridge = js.Bridge(ViewTransition);

    pub const Meta = struct {
        pub const name = "ViewTransition";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const finished = bridge.accessor(ViewTransition.getFinished, null, .{});
    pub const ready = bridge.accessor(ViewTransition.getReady, null, .{});
    pub const updateCallbackDone = bridge.accessor(ViewTransition.getUpdateCallbackDone, null, .{});
    pub const types = bridge.accessor(ViewTransition.getTypes, null, .{});
    pub const transitionRoot = bridge.accessor(ViewTransition.getTransitionRoot, null, .{});
    pub const skipTransition = bridge.function(ViewTransition.skipTransition, .{});
    pub const waitUntil = bridge.function(ViewTransition.waitUntil, .{});
};

// https://drafts.csswg.org/css-view-transitions-2/#viewtransitiontypeset
pub const ViewTransitionTypeSet = struct {
    _types: Highlight.Slots([]const u8) = .{},

    fn init(frame: *Frame) !*ViewTransitionTypeSet {
        return frame._factory.create(ViewTransitionTypeSet{});
    }

    fn indexOf(self: *const ViewTransitionTypeSet, name: []const u8) ?usize {
        for (self._types.items.items, 0..) |item, i| {
            const existing = item orelse continue;
            if (std.mem.eql(u8, existing, name)) return i;
        }
        return null;
    }

    fn getSize(self: *const ViewTransitionTypeSet) u32 {
        return self._types.size;
    }

    fn add(self: *ViewTransitionTypeSet, name: []const u8, frame: *Frame) !*ViewTransitionTypeSet {
        if (self.indexOf(name) == null) {
            try self._types.append(frame.page_arena, try frame.page_arena.dupe(u8, name));
        }
        return self;
    }

    fn has(self: *const ViewTransitionTypeSet, name: []const u8) bool {
        return self.indexOf(name) != null;
    }

    fn delete(self: *ViewTransitionTypeSet, name: []const u8) bool {
        self._types.remove(self.indexOf(name) orelse return false);
        return true;
    }

    fn clear(self: *ViewTransitionTypeSet) void {
        self._types.clear();
    }

    fn values(self: *ViewTransitionTypeSet, exec: *const Execution) !*ValueIterator {
        return .init(.{ .set = self }, exec);
    }

    fn entries(self: *ViewTransitionTypeSet, exec: *const Execution) !*EntryIterator {
        return .init(.{ .set = self }, exec);
    }

    fn forEach(self: *ViewTransitionTypeSet, cb_: js.Function, js_this_: ?js.Object, exec: *const Execution) !void {
        const cb = if (js_this_) |js_this| try cb_.withThis(js_this) else cb_;
        var it = Iterator{ .set = self };
        it.acquireRef();
        defer it.releaseRef(exec.page);
        while (it.next(exec)) |entry| {
            var caught: js.TryCatch.Caught = .{};
            cb.tryCall(void, .{ entry.@"0", entry.@"1", self }, &caught) catch {
                log.debug(.js, "forEach callback", .{ .caught = caught, .source = "ViewTransitionTypeSet" });
            };
        }
    }

    pub const Iterator = struct {
        pub const iterator_tag = "ViewTransitionTypeSet Iterator";
        pub const iterator_parent: IteratorParent = .set;

        index: usize = 0,
        done: bool = false,
        set: *ViewTransitionTypeSet,

        pub const Entry = struct { []const u8, []const u8 };

        pub fn next(self: *Iterator, _: *const Execution) ?Entry {
            const name = self.set._types.next(&self.index, &self.done) orelse return null;
            return .{ name, name };
        }

        pub fn acquireRef(self: *Iterator) void {
            self.set._types.iterators += 1;
        }

        pub fn releaseRef(self: *Iterator, _: anytype) void {
            self.set._types.iterators -= 1;
        }
    };

    pub const ValueIterator = GenericIterator(Iterator, "0");
    pub const EntryIterator = GenericIterator(Iterator, null);

    pub const JsApi = struct {
        pub const bridge = js.Bridge(ViewTransitionTypeSet);

        pub const Meta = struct {
            pub const name = "ViewTransitionTypeSet";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const size = bridge.accessor(ViewTransitionTypeSet.getSize, null, .{});
        pub const add = bridge.function(ViewTransitionTypeSet.add, .{});
        pub const clear = bridge.function(ViewTransitionTypeSet.clear, .{});
        pub const delete = bridge.function(ViewTransitionTypeSet.delete, .{});
        pub const entries = bridge.function(ViewTransitionTypeSet.entries, .{});
        pub const forEach = bridge.function(ViewTransitionTypeSet.forEach, .{});
        pub const has = bridge.function(ViewTransitionTypeSet.has, .{});
        pub const keys = bridge.function(ViewTransitionTypeSet.values, .{});
        pub const values = bridge.function(ViewTransitionTypeSet.values, .{});
        pub const symbol_iterator = bridge.iterator(ViewTransitionTypeSet.values, .{});
    };
};

const testing = @import("../../testing.zig");
test "WebApi: ViewTransition" {
    try testing.htmlRunner("view_transition.html", .{});
}
