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
const IteratorParent = @import("../collections/iterator.zig").IteratorPrototype;
const Page = @import("../../Page.zig");
const AbstractRange = @import("../AbstractRange.zig");
const GenericIterator = @import("../collections/iterator.zig").Entry;

const log = lp.log;
const Execution = js.Execution;

pub fn registerTypes() []const type {
    return &.{
        Highlight,
        Highlight.ValueIterator,
        Highlight.EntryIterator,
        HighlightRegistry,
        HighlightRegistry.KeyIterator,
        HighlightRegistry.ValueIterator,
        HighlightRegistry.EntryIterator,
    };
}

/// Insertion-ordered storage behind the setlike Highlight and the maplike
/// HighlightRegistry. Deleting leaves a hole while an iterator is live, so
/// that the iterator's position stays valid.
pub fn Slots(comptime T: type) type {
    return struct {
        items: std.ArrayList(?T) = .empty,
        size: u32 = 0,
        iterators: u32 = 0,

        const Self = @This();

        pub fn append(self: *Self, allocator: std.mem.Allocator, value: T) !void {
            if (self.iterators == 0 and self.items.items.len > self.size) {
                var len: usize = 0;
                for (self.items.items) |item| {
                    if (item != null) {
                        self.items.items[len] = item;
                        len += 1;
                    }
                }
                self.items.shrinkRetainingCapacity(len);
            }
            try self.items.append(allocator, value);
            self.size += 1;
        }

        pub fn remove(self: *Self, index: usize) void {
            self.items.items[index] = null;
            self.size -= 1;
        }

        pub fn clear(self: *Self) void {
            @memset(self.items.items, null);
            self.size = 0;
        }

        // Once exhausted, an iterator stays exhausted.
        pub fn next(self: *const Self, index: *usize, done: *bool) ?T {
            if (done.*) return null;
            while (index.* < self.items.items.len) {
                defer index.* += 1;
                if (self.items.items[index.*]) |item| return item;
            }
            done.* = true;
            return null;
        }
    };
}

/// https://drafts.csswg.org/css-highlight-api-1/#highlight
/// Nothing is painted: this only keeps the ranges it's given.
pub const Highlight = struct {
    // The JS objects rather than the *AbstractRange, which keeps them alive.
    _ranges: Slots(js.Value.Global) = .{},
    _priority: i32 = 0,
    _type: Type = .highlight,

    const Type = enum {
        highlight,
        @"spelling-error",
        @"grammar-error",
        pub const js_enum_from_string = true;
    };

    pub fn init(ranges: js.Variadic(js.Value), exec: *Execution) !*Highlight {
        const self = try exec._factory.create(Highlight{});
        for (ranges.values) |range| {
            _ = try self.add(range, exec);
        }
        return self;
    }

    fn indexOf(self: *const Highlight, range: js.Value) ?usize {
        for (self._ranges.items.items, 0..) |item, i| {
            const existing = item orelse continue;
            if (existing.local(range.local).strictEquals(range)) return i;
        }
        return null;
    }

    fn getSize(self: *const Highlight) u32 {
        return self._ranges.size;
    }

    fn getPriority(self: *const Highlight) i32 {
        return self._priority;
    }

    fn setPriority(self: *Highlight, value: i32) void {
        self._priority = value;
    }

    fn getType(self: *const Highlight) []const u8 {
        return @tagName(self._type);
    }

    fn setType(self: *Highlight, value: []const u8) void {
        // An invalid enum value is ignored by an attribute setter.
        self._type = std.meta.stringToEnum(Type, value) orelse return;
    }

    fn has(self: *const Highlight, range: js.Value) bool {
        return self.indexOf(range) != null;
    }

    fn add(self: *Highlight, range: js.Value, exec: *Execution) !*Highlight {
        // Type check only: throws a TypeError on anything but a range.
        _ = try range.toZig(*AbstractRange);
        if (self.indexOf(range) == null) {
            try self._ranges.append(exec.page_arena, try range.persist());
        }
        return self;
    }

    fn delete(self: *Highlight, range: js.Value) bool {
        self._ranges.remove(self.indexOf(range) orelse return false);
        return true;
    }

    fn clear(self: *Highlight) void {
        self._ranges.clear();
    }

    fn values(self: *Highlight, exec: *const Execution) !*Highlight.ValueIterator {
        return .init(.{ .highlight = self }, exec);
    }

    fn entries(self: *Highlight, exec: *const Execution) !*Highlight.EntryIterator {
        return .init(.{ .highlight = self }, exec);
    }

    fn forEach(self: *Highlight, cb_: js.Function, js_this_: ?js.Object, exec: *const Execution) !void {
        const cb = if (js_this_) |js_this| try cb_.withThis(js_this) else cb_;
        var it = Highlight.Iterator{ .highlight = self };
        it.acquireRef();
        defer it.releaseRef(exec.page);
        while (it.next(exec)) |entry| {
            var caught: js.TryCatch.Caught = .{};
            cb.tryCall(void, .{ entry.@"0", entry.@"1", self }, &caught) catch {
                log.debug(.js, "forEach callback", .{ .caught = caught, .source = "Highlight" });
            };
        }
    }

    pub const Iterator = struct {
        pub const iterator_tag = "Highlight Iterator";
        pub const iterator_parent: IteratorParent = .set;

        index: usize = 0,
        done: bool = false,
        highlight: *Highlight,

        pub const Entry = struct { js.Value, js.Value };

        pub fn next(self: *Highlight.Iterator, exec: *const Execution) ?Highlight.Iterator.Entry {
            const range = self.highlight._ranges.next(&self.index, &self.done) orelse return null;
            const value = range.local(exec.js.local.?);
            return .{ value, value };
        }

        pub fn acquireRef(self: *Highlight.Iterator) void {
            self.highlight._ranges.iterators += 1;
        }

        pub fn releaseRef(self: *Highlight.Iterator, _: *Page) void {
            self.highlight._ranges.iterators -= 1;
        }
    };

    pub const ValueIterator = GenericIterator(Highlight.Iterator, "0");
    pub const EntryIterator = GenericIterator(Highlight.Iterator, null);

    pub const JsApi = struct {
        pub const bridge = js.Bridge(Highlight);

        pub const Meta = struct {
            pub const name = "Highlight";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const constructor = bridge.constructor(Highlight.init, .{});
        pub const priority = bridge.accessor(Highlight.getPriority, Highlight.setPriority, .{});
        pub const @"type" = bridge.accessor(Highlight.getType, Highlight.setType, .{});
        pub const size = bridge.accessor(Highlight.getSize, null, .{});
        pub const add = bridge.function(Highlight.add, .{});
        pub const clear = bridge.function(Highlight.clear, .{});
        pub const delete = bridge.function(Highlight.delete, .{});
        pub const entries = bridge.function(Highlight.entries, .{});
        pub const forEach = bridge.function(Highlight.forEach, .{});
        pub const has = bridge.function(Highlight.has, .{});
        pub const keys = bridge.function(Highlight.values, .{});
        pub const values = bridge.function(Highlight.values, .{});
        pub const symbol_iterator = bridge.iterator(Highlight.values, .{});
    };
};

/// https://drafts.csswg.org/css-highlight-api-1/#highlightregistry
/// CSS.highlights
pub const HighlightRegistry = struct {
    _entries: Slots(Item) = .{},

    const Item = struct { name: []const u8, highlight: *Highlight };

    fn indexOf(self: *const HighlightRegistry, name: []const u8) ?usize {
        for (self._entries.items.items, 0..) |item, i| {
            const entry = item orelse continue;
            if (std.mem.eql(u8, entry.name, name)) return i;
        }
        return null;
    }

    fn getSize(self: *const HighlightRegistry) u32 {
        return self._entries.size;
    }

    fn get(self: *const HighlightRegistry, name: []const u8) ?*Highlight {
        const index = self.indexOf(name) orelse return null;
        return self._entries.items.items[index].?.highlight;
    }

    fn has(self: *const HighlightRegistry, name: []const u8) bool {
        return self.indexOf(name) != null;
    }

    fn set(self: *HighlightRegistry, name: []const u8, highlight: *Highlight, exec: *Execution) !*HighlightRegistry {
        if (self.indexOf(name)) |index| {
            self._entries.items.items[index].?.highlight = highlight;
        } else {
            try self._entries.append(exec.page_arena, .{
                .name = try exec.page_arena.dupe(u8, name),
                .highlight = highlight,
            });
        }
        return self;
    }

    fn delete(self: *HighlightRegistry, name: []const u8) bool {
        self._entries.remove(self.indexOf(name) orelse return false);
        return true;
    }

    fn clear(self: *HighlightRegistry) void {
        self._entries.clear();
    }

    // Hit testing needs a layout: nothing is ever highlighted on screen.
    fn highlightsFromPoint(_: *const HighlightRegistry, _: f64, _: f64, _: ?js.Value) []const *Highlight {
        return &.{};
    }

    fn keys(self: *HighlightRegistry, exec: *const Execution) !*HighlightRegistry.KeyIterator {
        return .init(.{ .registry = self }, exec);
    }

    fn values(self: *HighlightRegistry, exec: *const Execution) !*HighlightRegistry.ValueIterator {
        return .init(.{ .registry = self }, exec);
    }

    fn entries(self: *HighlightRegistry, exec: *const Execution) !*HighlightRegistry.EntryIterator {
        return .init(.{ .registry = self }, exec);
    }

    fn forEach(self: *HighlightRegistry, cb_: js.Function, js_this_: ?js.Object, exec: *const Execution) !void {
        const cb = if (js_this_) |js_this| try cb_.withThis(js_this) else cb_;
        var it = HighlightRegistry.Iterator{ .registry = self };
        it.acquireRef();
        defer it.releaseRef(exec.page);
        while (it.next(exec)) |entry| {
            var caught: js.TryCatch.Caught = .{};
            cb.tryCall(void, .{ entry.@"1", entry.@"0", self }, &caught) catch {
                log.debug(.js, "forEach callback", .{ .caught = caught, .source = "HighlightRegistry" });
            };
        }
    }

    pub const Iterator = struct {
        pub const iterator_tag = "HighlightRegistry Iterator";
        pub const iterator_parent: IteratorParent = .map;

        index: usize = 0,
        done: bool = false,
        registry: *HighlightRegistry,

        pub const Entry = struct { []const u8, *Highlight };

        pub fn next(self: *HighlightRegistry.Iterator, _: *const Execution) ?HighlightRegistry.Iterator.Entry {
            const item = self.registry._entries.next(&self.index, &self.done) orelse return null;
            return .{ item.name, item.highlight };
        }

        pub fn acquireRef(self: *HighlightRegistry.Iterator) void {
            self.registry._entries.iterators += 1;
        }

        pub fn releaseRef(self: *HighlightRegistry.Iterator, _: *Page) void {
            self.registry._entries.iterators -= 1;
        }
    };

    pub const KeyIterator = GenericIterator(HighlightRegistry.Iterator, "0");
    pub const ValueIterator = GenericIterator(HighlightRegistry.Iterator, "1");
    pub const EntryIterator = GenericIterator(HighlightRegistry.Iterator, null);

    pub const JsApi = struct {
        pub const bridge = js.Bridge(HighlightRegistry);

        pub const Meta = struct {
            pub const name = "HighlightRegistry";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const size = bridge.accessor(HighlightRegistry.getSize, null, .{});
        pub const clear = bridge.function(HighlightRegistry.clear, .{});
        pub const delete = bridge.function(HighlightRegistry.delete, .{});
        pub const entries = bridge.function(HighlightRegistry.entries, .{});
        pub const forEach = bridge.function(HighlightRegistry.forEach, .{});
        pub const get = bridge.function(HighlightRegistry.get, .{ .null_as_undefined = true });
        pub const has = bridge.function(HighlightRegistry.has, .{});
        pub const keys = bridge.function(HighlightRegistry.keys, .{});
        pub const set = bridge.function(HighlightRegistry.set, .{});
        pub const values = bridge.function(HighlightRegistry.values, .{});
        pub const highlightsFromPoint = bridge.function(HighlightRegistry.highlightsFromPoint, .{});
        pub const symbol_iterator = bridge.iterator(HighlightRegistry.entries, .{});
    };
};

const testing = @import("../../../testing.zig");
test "WebApi: Highlight" {
    try testing.htmlRunner("css/highlight.html", .{});
}
