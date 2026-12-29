const std = @import("std");
const js = @import("../../js/js.zig");
const Frame = @import("../../Frame.zig");
const Document = @import("../Document.zig");
const CSSStyleSheet = @import("CSSStyleSheet.zig");
const GenericIterator = @import("../collections/iterator.zig").Entry;

const StyleSheetList = @This();

pub fn registerTypes() []const type {
    return &.{ StyleSheetList, ValueIterator };
}

_sheets: std.ArrayList(*CSSStyleSheet) = .empty,
/// Set for a document's `styleSheets`. The document's own list holds every
/// sheet its cascade takes, those of <style> elements in shadow trees
/// included, in the order they were made. Chrome's `document.styleSheets`
/// has only the document tree's sheets, in tree order, so this one is
/// gathered from that list on each read, which also keeps it live.
_document: ?*Document = null,

pub fn init(frame: *Frame) !*StyleSheetList {
    return frame._factory.create(StyleSheetList{});
}

pub fn initView(document: *Document, frame: *Frame) !*StyleSheetList {
    return frame._factory.create(StyleSheetList{ ._document = document });
}

pub fn length(self: *StyleSheetList, frame: *Frame) u32 {
    self.refresh(frame);
    return @intCast(self._sheets.items.len);
}

pub fn item(self: *StyleSheetList, index: usize, frame: *Frame) ?*CSSStyleSheet {
    self.refresh(frame);
    if (index >= self._sheets.items.len) return null;
    return self._sheets.items[index];
}

fn refresh(self: *StyleSheetList, frame: *Frame) void {
    const document = self._document orelse return;
    self._sheets.clearRetainingCapacity();
    const all = document._style_sheets orelse return;
    self._sheets.ensureTotalCapacity(frame.page_arena, all._sheets.items.len) catch return;
    const root = document.asNode();
    for (all._sheets.items) |sheet| {
        const owner = sheet.getOwnerNode() orelse continue;
        if (owner.asNode().getRootNode(.{}) != root) continue;
        self._sheets.appendAssumeCapacity(sheet);
    }
    std.sort.insertion(*CSSStyleSheet, self._sheets.items, {}, precedes);
}

fn precedes(_: void, a: *CSSStyleSheet, b: *CSSStyleSheet) bool {
    const following: u16 = 0x04;
    return a.getOwnerNode().?.asNode().compareDocumentPosition(b.getOwnerNode().?.asNode()) & following != 0;
}

pub fn add(self: *StyleSheetList, sheet: *CSSStyleSheet, frame: *Frame) !void {
    try self._sheets.append(frame.page_arena, sheet);
}

pub fn remove(self: *StyleSheetList, sheet: *CSSStyleSheet) void {
    for (self._sheets.items, 0..) |s, i| {
        if (s == sheet) {
            _ = self._sheets.orderedRemove(i);
            return;
        }
    }
}

fn values(self: *StyleSheetList, frame: *Frame) !*ValueIterator {
    return .init(.{ .list = self }, frame);
}

const ValueIterator = GenericIterator(Iterator, null);

const Iterator = struct {
    index: u32 = 0,
    list: *StyleSheetList,

    pub fn next(self: *Iterator, frame: *Frame) ?*CSSStyleSheet {
        const sheet = self.list.item(self.index, frame) orelse return null;
        self.index += 1;
        return sheet;
    }
};

pub const JsApi = struct {
    pub const bridge = js.Bridge(StyleSheetList);

    pub const Meta = struct {
        pub const name = "StyleSheetList";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const length = bridge.accessor(StyleSheetList.length, null, .{});
    pub const item = bridge.function(_item, .{});
    pub const @"[]" = bridge.indexed(StyleSheetList.item, null, .{ .null_as_undefined = true });

    // item(unsigned long index): a long wraps, and past the end is null
    fn _item(self: *StyleSheetList, index: u32, frame: *Frame) ?*CSSStyleSheet {
        return self.item(index, frame);
    }
    pub const symbol_iterator = bridge.iterator(StyleSheetList.values, .{});
};
