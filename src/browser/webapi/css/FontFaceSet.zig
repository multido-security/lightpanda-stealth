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
const Frame = @import("../../Frame.zig");

const Event = @import("../Event.zig");
const EventTarget = @import("../EventTarget.zig");

const FontFace = @import("FontFace.zig");
const Slots = @import("Highlight.zig").Slots;
const GenericIterator = @import("../collections/iterator.zig").Entry;
const IteratorParent = @import("../collections/iterator.zig").IteratorPrototype;

const log = lp.log;
const Execution = js.Execution;

const FontFaceSet = @This();

pub fn registerTypes() []const type {
    return &.{ FontFaceSet, ValueIterator, EntryIterator };
}

pub const Proto = EventTarget;

_rc: lp.RC = .{},
_proto: *EventTarget,
_arena: *lp.Arena,
// The FontFaces added, by identity, in insertion order (a setlike).
_faces: Slots(js.Value.Global) = .{},

pub fn init(frame: *Frame) !*FontFaceSet {
    const arena = try frame.getArena(.tiny, "FontFaceSet");
    errdefer arena.release();

    return frame._factory.eventTargetWithAllocator(arena.allocator(), FontFaceSet{
        ._proto = undefined,
        ._arena = arena,
    });
}

pub fn deinit(self: *FontFaceSet, page: *Page) void {
    page.event_listeners.removeTarget(self.asEventTarget());
    self._arena.release();
}

pub fn releaseRef(self: *FontFaceSet, page: *Page) void {
    self._rc.release(self, page);
}

pub fn acquireRef(self: *FontFaceSet) void {
    self._rc.acquire();
}

pub fn asEventTarget(self: *FontFaceSet) *EventTarget {
    return self._proto;
}

// FontFaceSet.ready - returns an already-resolved Promise.
// In a headless browser there is no font loading, so fonts are always ready.
pub fn getReady(_: *FontFaceSet, frame: *Frame) !js.Promise {
    return frame.js.local.?.resolvePromise({});
}

// check(font, text?) - always true; headless has no real fonts to check.
pub fn check(_: *const FontFaceSet, font: []const u8) bool {
    _ = font;
    return true;
}

// load(font, text?) - resolves immediately with an empty array.
pub fn load(self: *FontFaceSet, font: []const u8, frame: *Frame) !js.Promise {
    // TODO parse font to check if the font has been added before dispatching
    // events.
    _ = font;

    // Dispatch loading event
    const target = self.asEventTarget();
    if (frame._event_manager.hasDirectListeners(target, "loading")) {
        const event = try Event.initTrusted(comptime .wrap("loading"), .{}, frame.page);
        try frame._event_manager.dispatchDirect(target, event, .{ .context = "load font face set" });
    }

    // Dispatch loadingdone event
    if (frame._event_manager.hasDirectListeners(target, "loadingdone")) {
        const event = try Event.initTrusted(comptime .wrap("loadingdone"), .{}, frame.page);
        try frame._event_manager.dispatchDirect(target, event, .{ .context = "load font face set" });
    }

    return frame.js.local.?.resolvePromise({});
}

fn indexOf(self: *const FontFaceSet, face: js.Value) ?usize {
    for (self._faces.items.items, 0..) |item, i| {
        const existing = item orelse continue;
        if (existing.local(face.local).strictEquals(face)) return i;
    }
    return null;
}

// add(fontFace): a setlike add. Nothing is loaded from it.
pub fn add(self: *FontFaceSet, face: js.Value) !*FontFaceSet {
    _ = try face.toZig(*FontFace);
    if (self.indexOf(face) == null) {
        try self._faces.append(self._arena.allocator(), try face.persist());
    }
    return self;
}

fn getSize(self: *const FontFaceSet) u32 {
    return self._faces.size;
}

fn has(self: *const FontFaceSet, face: js.Value) bool {
    return self.indexOf(face) != null;
}

fn delete(self: *FontFaceSet, face: js.Value) bool {
    self._faces.remove(self.indexOf(face) orelse return false);
    return true;
}

fn clear(self: *FontFaceSet) void {
    self._faces.clear();
}

fn values(self: *FontFaceSet, exec: *const Execution) !*ValueIterator {
    return .init(.{ .set = self }, exec);
}

fn entries(self: *FontFaceSet, exec: *const Execution) !*EntryIterator {
    return .init(.{ .set = self }, exec);
}

fn forEach(self: *FontFaceSet, cb_: js.Function, js_this_: ?js.Object, exec: *const Execution) !void {
    const cb = if (js_this_) |js_this| try cb_.withThis(js_this) else cb_;
    var it = Iterator{ .set = self };
    it.acquireRef();
    defer it.releaseRef(exec.page);
    while (it.next(exec)) |entry| {
        var caught: js.TryCatch.Caught = .{};
        cb.tryCall(void, .{ entry.@"0", entry.@"1", self }, &caught) catch {
            log.debug(.js, "forEach callback", .{ .caught = caught, .source = "FontFaceSet" });
        };
    }
}

pub const Iterator = struct {
    pub const iterator_tag = "FontFaceSet Iterator";
    pub const iterator_parent: IteratorParent = .set;

    index: usize = 0,
    done: bool = false,
    set: *FontFaceSet,

    pub const Entry = struct { js.Value, js.Value };

    pub fn next(self: *Iterator, exec: *const Execution) ?Iterator.Entry {
        const face = self.set._faces.next(&self.index, &self.done) orelse return null;
        const value = face.local(exec.js.local.?);
        return .{ value, value };
    }

    pub fn acquireRef(self: *Iterator) void {
        self.set._faces.iterators += 1;
    }

    pub fn releaseRef(self: *Iterator, _: *Page) void {
        self.set._faces.iterators -= 1;
    }
};

const ValueIterator = GenericIterator(Iterator, "0");
const EntryIterator = GenericIterator(Iterator, null);

pub const JsApi = struct {
    pub const bridge = js.Bridge(FontFaceSet);

    pub const Meta = struct {
        pub const name = "FontFaceSet";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const onloading = EventTarget.handlerAccessor(FontFaceSet, "loading");
    pub const onloadingdone = EventTarget.handlerAccessor(FontFaceSet, "loadingdone");
    pub const onloadingerror = EventTarget.handlerAccessor(FontFaceSet, "loadingerror");
    pub const ready = bridge.accessor(FontFaceSet.getReady, null, .{});
    pub const status = bridge.fixed("loaded", .{});
    pub const size = bridge.accessor(FontFaceSet.getSize, null, .{});
    pub const check = bridge.function(FontFaceSet.check, .{});
    pub const load = bridge.function(FontFaceSet.load, .{});
    pub const add = bridge.function(FontFaceSet.add, .{});
    pub const clear = bridge.function(FontFaceSet.clear, .{});
    pub const delete = bridge.function(FontFaceSet.delete, .{});
    pub const entries = bridge.function(FontFaceSet.entries, .{});
    pub const forEach = bridge.function(FontFaceSet.forEach, .{});
    pub const has = bridge.function(FontFaceSet.has, .{});
    // A setlike's keys is its values.
    pub const keys = bridge.function(FontFaceSet.values, .{});
    pub const values = bridge.function(FontFaceSet.values, .{});
};

const testing = @import("../../../testing.zig");
test "WebApi: FontFaceSet" {
    try testing.htmlRunner("css/font_face_set.html", .{});
}
