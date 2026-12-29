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
const iterator = @import("../collections/iterator.zig");

const log = lp.log;
const Execution = js.Execution;
const GenericIterator = iterator.Entry;

pub fn registerTypes() []const type {
    return &.{ RTCStatsReport, KeyIterator, ValueIterator, EntryIterator };
}

// https://w3c.github.io/webrtc-pc/#rtcstatsreport-object
// A read-only maplike of stats id to stats dictionary. Chrome keeps it
// sorted by id.
const RTCStatsReport = @This();

_ids: []const []const u8,
_values: []const js.Value.Global,

pub const Stat = struct {
    id: []const u8,
    value: js.Object,
};

fn lessThan(_: void, a: Stat, b: Stat) bool {
    return std.mem.lessThan(u8, a.id, b.id);
}

pub fn create(stats: []Stat, exec: *Execution) !*RTCStatsReport {
    std.mem.sort(Stat, stats, {}, lessThan);
    const ids = try exec.page_arena.alloc([]const u8, stats.len);
    const globals = try exec.page_arena.alloc(js.Value.Global, stats.len);
    for (stats, ids, globals) |stat, *id, *global| {
        id.* = try exec.page_arena.dupe(u8, stat.id);
        global.* = try stat.value.toValue().persist();
    }
    return exec._factory.create(RTCStatsReport{ ._ids = ids, ._values = globals });
}

fn indexOf(self: *const RTCStatsReport, id: []const u8) ?usize {
    for (self._ids, 0..) |existing, i| {
        if (std.mem.eql(u8, existing, id)) return i;
    }
    return null;
}

fn getSize(self: *const RTCStatsReport) u32 {
    return @intCast(self._ids.len);
}

fn get(self: *const RTCStatsReport, id: []const u8, exec: *const Execution) ?js.Value {
    const i = self.indexOf(id) orelse return null;
    return self._values[i].local(exec.js.local.?);
}

fn has(self: *const RTCStatsReport, id: []const u8) bool {
    return self.indexOf(id) != null;
}

fn keys(self: *RTCStatsReport, exec: *const Execution) !*KeyIterator {
    return .init(.{ .report = self }, exec);
}

fn values(self: *RTCStatsReport, exec: *const Execution) !*ValueIterator {
    return .init(.{ .report = self }, exec);
}

fn entries(self: *RTCStatsReport, exec: *const Execution) !*EntryIterator {
    return .init(.{ .report = self }, exec);
}

fn forEach(self: *RTCStatsReport, cb_: js.Function, js_this_: ?js.Object, exec: *const Execution) !void {
    const cb = if (js_this_) |js_this| try cb_.withThis(js_this) else cb_;
    var it = Iterator{ .report = self };
    while (it.next(exec)) |entry| {
        var caught: js.TryCatch.Caught = .{};
        cb.tryCall(void, .{ entry.@"1", entry.@"0", self }, &caught) catch {
            log.debug(.js, "forEach callback", .{ .caught = caught, .source = "RTCStatsReport" });
        };
    }
}

pub const Iterator = struct {
    pub const iterator_tag = "RTCStatsReport Iterator";
    pub const iterator_parent: iterator.IteratorPrototype = .map;

    index: usize = 0,
    report: *RTCStatsReport,

    pub const Entry = struct { []const u8, js.Value };

    pub fn next(self: *Iterator, exec: *const Execution) ?Iterator.Entry {
        if (self.index >= self.report._ids.len) return null;
        defer self.index += 1;
        return .{ self.report._ids[self.index], self.report._values[self.index].local(exec.js.local.?) };
    }
};

const KeyIterator = GenericIterator(Iterator, "0");
const ValueIterator = GenericIterator(Iterator, "1");
const EntryIterator = GenericIterator(Iterator, null);

pub const JsApi = struct {
    pub const bridge = js.Bridge(RTCStatsReport);

    pub const Meta = struct {
        pub const name = "RTCStatsReport";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const size = bridge.accessor(RTCStatsReport.getSize, null, .{});
    pub const entries = bridge.function(RTCStatsReport.entries, .{});
    pub const forEach = bridge.function(RTCStatsReport.forEach, .{});
    pub const get = bridge.function(RTCStatsReport.get, .{ .null_as_undefined = true });
    pub const has = bridge.function(RTCStatsReport.has, .{});
    pub const keys = bridge.function(RTCStatsReport.keys, .{});
    pub const values = bridge.function(RTCStatsReport.values, .{});
};
