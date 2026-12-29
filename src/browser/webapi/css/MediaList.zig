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
const js = @import("../../js/js.zig");
const Frame = @import("../../Frame.zig");
const media_list = @import("../../css/media_list.zig");

const Element = @import("../Element.zig");
const GenericIterator = @import("../collections/iterator.zig").Entry;

const MediaList = @This();

pub fn registerTypes() []const type {
    return &.{ MediaList, ValueIterator };
}

// The serialized queries, in the page arena.
_queries: []const []const u8 = &.{},
// A style sheet's list follows its element's `media` attribute, as in
// Chrome: a new attribute value replaces the list. Setting mediaText leaves
// the attribute alone.
_owner: ?*Element = null,
_owner_text: ?[]const u8 = null,

pub fn init(text: []const u8, owner: ?*Element, frame: *Frame) !*MediaList {
    const self = try frame._factory.create(MediaList{ ._owner = owner });
    try self.setText(text, frame);
    if (owner) |element| {
        self._owner_text = try frame.dupeString(element.getAttributeSafe(comptime .wrap("media")) orelse "");
    }
    return self;
}

fn sync(self: *MediaList, frame: *Frame) void {
    const owner = self._owner orelse return;
    const text = owner.getAttributeSafe(comptime .wrap("media")) orelse "";
    if (self._owner_text) |seen| {
        if (std.mem.eql(u8, seen, text)) return;
    }
    self._owner_text = frame.dupeString(text) catch return;
    self.setText(text, frame) catch {};
}

fn setText(self: *MediaList, text: []const u8, frame: *Frame) !void {
    const queries = try media_list.parseList(frame.local_arena, text);
    const kept = try frame.page_arena.alloc([]const u8, queries.len);
    for (queries, 0..) |query, i| {
        kept[i] = try frame.page_arena.dupe(u8, query);
    }
    self._queries = kept;
}

pub fn getMediaText(self: *MediaList, frame: *Frame) ![]const u8 {
    self.sync(frame);
    return media_list.join(frame.local_arena, self._queries);
}

/// `[LegacyNullToEmptyString] attribute DOMString mediaText`
pub fn setMediaText(self: *MediaList, value: js.Value, frame: *Frame) !void {
    self.sync(frame);
    const text = if (value.isNull()) "" else try value.toDomString();
    try self.setText(text, frame);
}

pub fn length(self: *MediaList, frame: *Frame) u32 {
    self.sync(frame);
    return @intCast(self._queries.len);
}

pub fn item(self: *MediaList, index: u32, frame: *Frame) ?[]const u8 {
    self.sync(frame);
    if (index >= self._queries.len) return null;
    return self._queries[index];
}

// A medium that doesn't parse as one query is ignored; one already listed
// isn't added twice.
fn appendMedium(self: *MediaList, medium: []const u8, frame: *Frame) !void {
    self.sync(frame);
    const query = (try media_list.parseOne(frame.local_arena, medium)) orelse return;
    for (self._queries) |q| {
        if (std.mem.eql(u8, q, query)) return;
    }
    const kept = try frame.page_arena.alloc([]const u8, self._queries.len + 1);
    @memcpy(kept[0..self._queries.len], self._queries);
    kept[self._queries.len] = try frame.page_arena.dupe(u8, query);
    self._queries = kept;
}

fn deleteMedium(self: *MediaList, medium: []const u8, frame: *Frame) !void {
    self.sync(frame);
    const query = (try media_list.parseOne(frame.local_arena, medium)) orelse "";
    for (self._queries, 0..) |q, i| {
        if (!std.mem.eql(u8, q, query)) continue;
        const kept = try frame.page_arena.alloc([]const u8, self._queries.len - 1);
        @memcpy(kept[0..i], self._queries[0..i]);
        @memcpy(kept[i..], self._queries[i + 1 ..]);
        self._queries = kept;
        return;
    }
    return frame.js.fail(error.NotFound, "Failed to delete '{s}'.", .{medium});
}

fn values(self: *MediaList, frame: *Frame) !*ValueIterator {
    return .init(.{ .list = self }, frame);
}

const ValueIterator = GenericIterator(Iterator, null);

const Iterator = struct {
    index: u32 = 0,
    list: *MediaList,

    pub fn next(self: *Iterator, frame: *Frame) ?[]const u8 {
        const query = self.list.item(self.index, frame) orelse return null;
        self.index += 1;
        return query;
    }
};

pub const JsApi = struct {
    pub const bridge = js.Bridge(MediaList);

    pub const Meta = struct {
        pub const name = "MediaList";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const length = bridge.accessor(MediaList.length, null, .{});
    pub const mediaText = bridge.accessor(MediaList.getMediaText, MediaList.setMediaText, .{});
    pub const appendMedium = bridge.function(MediaList.appendMedium, .{});
    pub const deleteMedium = bridge.function(MediaList.deleteMedium, .{});
    pub const item = bridge.function(MediaList.item, .{});
    pub const toString = bridge.function(MediaList.getMediaText, .{});
    pub const @"[]" = bridge.indexed(MediaList.item, null, .{ .null_as_undefined = true });
    pub const symbol_iterator = bridge.iterator(MediaList.values, .{});
};

const testing = @import("../../../testing.zig");
test "WebApi: StyleSheet and MediaList" {
    try testing.htmlRunner("css/style_sheet.html", .{});
}
