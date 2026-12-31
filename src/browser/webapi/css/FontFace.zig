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
const data_url = @import("../../data_url.zig");
const lp = @import("lightpanda");

const js = @import("../../js/js.zig");
const Page = @import("../../Page.zig");
const Frame = @import("../../Frame.zig");
const font_index = @import("../canvas/font_index.zig");
const hint = @import("../canvas/hint.zig");
const DOMException = @import("../DOMException.zig");

const FontFace = @This();

_rc: lp.RC = .{},
_arena: *lp.Arena,
_family: []const u8,
_source: []const u8,
_descriptors: Descriptors = .{},
_status: Status = .unloaded,
// Made from an ArrayBuffer or a view: Blink parses the data in the
// constructor (FontFace::InitCSSFontFace), so the status is final from the
// start and `loaded` is born settled.
_binary: bool = false,
// The promise load() and `loaded` return, made on the first of them; its
// resolver until load() settles it.
_promise: ?js.Promise.Global = null,
_resolver: ?js.PromiseResolver.Global = null,

const Status = enum { unloaded, loading, loaded, @"error" };

// The descriptors' values, as given (Chrome's defaults when not).
const Descriptors = struct {
    style: []const u8 = "normal",
    weight: []const u8 = "normal",
    stretch: []const u8 = "normal",
    unicodeRange: []const u8 = "U+0-10FFFF",
    variant: []const u8 = "normal",
    featureSettings: []const u8 = "normal",
    variationSettings: []const u8 = "normal",
    display: []const u8 = "auto",
    ascentOverride: []const u8 = "normal",
    descentOverride: []const u8 = "normal",
    lineGapOverride: []const u8 = "normal",
    sizeAdjust: []const u8 = "100%",
};

// FontFaceDescriptors; `width` is another name for stretch.
const DescriptorsInit = struct {
    ascentOverride: ?[]const u8 = null,
    descentOverride: ?[]const u8 = null,
    display: ?[]const u8 = null,
    featureSettings: ?[]const u8 = null,
    lineGapOverride: ?[]const u8 = null,
    sizeAdjust: ?[]const u8 = null,
    stretch: ?[]const u8 = null,
    style: ?[]const u8 = null,
    unicodeRange: ?[]const u8 = null,
    variant: ?[]const u8 = null,
    variationSettings: ?[]const u8 = null,
    weight: ?[]const u8 = null,
    width: ?[]const u8 = null,
};

// The constructor's `source`: (ArrayBuffer or ArrayBufferView) or DOMString.
pub const Source = union(enum) {
    buffer: js.BufferSource,
    string: []const u8, // last: anything else converts to a string
};

pub fn init(family: []const u8, source: Source, descriptors_: ?DescriptorsInit, frame: *Frame) !*FontFace {
    const arena = try frame.getArena(.tiny, "FontFace");
    errdefer arena.release();

    const self = try arena.create(FontFace);
    self.* = .{
        ._arena = arena,
        ._family = try arena.dupe(u8, family),
        ._source = switch (source) {
            .string => |string| try arena.dupe(u8, string),
            .buffer => "",
        },
    };
    if (source == .buffer) {
        self._binary = true;
        self._status = if (validFontData(source.buffer.bytes)) .loaded else .@"error";
    }
    if (descriptors_) |init_| {
        inline for (@typeInfo(Descriptors).@"struct".field_names) |name| {
            if (@field(init_, name)) |value| {
                @field(self._descriptors, name) = try arena.dupe(u8, value);
            }
        }
        if (init_.width) |value| {
            self._descriptors.stretch = try arena.dupe(u8, value);
        }
    }
    return self;
}

fn Descriptor(comptime field: []const u8) type {
    return struct {
        fn get(self: *const FontFace) []const u8 {
            return @field(self._descriptors, field);
        }
        fn set(self: *FontFace, value: []const u8) !void {
            @field(self._descriptors, field) = try self._arena.dupe(u8, value);
        }
    };
}

pub fn deinit(self: *FontFace, _: *Page) void {
    self._arena.release();
}

pub fn releaseRef(self: *FontFace, page: *Page) void {
    self._rc.release(self, page);
}

pub fn acquireRef(self: *FontFace) void {
    self._rc.acquire();
}

fn getFamily(self: *const FontFace) []const u8 {
    return self._family;
}

fn setFamily(self: *FontFace, family: []const u8) !void {
    self._family = try self._arena.dupe(u8, family);
}

fn getStatus(self: *const FontFace) []const u8 {
    return @tagName(self._status);
}

fn statusPromise(self: *FontFace, local: *const js.Local) !js.Promise {
    if (self._promise) |promise| {
        return promise.local(local);
    }
    const resolver = local.createPromiseResolver();
    const promise = resolver.promise();
    self._promise = try promise.persist();
    if (self._binary) {
        // Already loaded or failed when constructed.
        if (self._status == .loaded) {
            resolver.resolve("FontFace.loaded", self);
        } else {
            resolver.reject("FontFace.loaded", DOMException.init("Invalid font data in ArrayBuffer.", "SyntaxError"));
        }
        return promise;
    }
    self._resolver = try resolver.persist();
    return promise;
}

// Whether Chrome would take `data` as a font: OTS sanitizes it and Skia
// makes a typeface of it. Here, whether skrifa reads a face with outlines
// at index 0. WOFF and WOFF2, which OTS decodes first, aren't read.
fn validFontData(data: []const u8) bool {
    const face = hint.open(data, 0) orelse return false;
    hint.close(face);
    return true;
}

// Resolves with the face when a source is available: a local() source names
// an installed face, as in Chrome (its full or PostScript name); a url() one
// is taken as loaded, as nothing is fetched. Otherwise rejects with a
// NetworkError.
pub fn load(self: *FontFace, frame: *Frame) !js.Promise {
    const local = frame.js.local.?;
    const promise = try self.statusPromise(local);
    const pending = self._resolver orelse return promise;
    self._resolver = null;
    defer pending.release();
    const resolver = pending.local(local);
    if (sourceAvailable(frame.local_arena, self._source)) {
        self._status = .loaded;
        resolver.resolve("FontFace.load", self);
    } else {
        self._status = .@"error";
        resolver.rejectError("FontFace.load", .{ .dom_exception = .{ .err = error.NetworkError } });
    }
    return promise;
}

// The same promise as load()'s, pending until load() is called.
fn getLoaded(self: *FontFace, frame: *Frame) !js.Promise {
    return self.statusPromise(frame.js.local.?);
}

/// The data: URL a source starts with.
fn dataUrlOf(source: []const u8) ?[]const u8 {
    const open = std.mem.findScalar(u8, source, '(') orelse return null;
    var url = std.mem.trimStart(u8, source[open + 1 ..], &std.ascii.whitespace);
    const quote: u8 = if (url.len > 0 and (url[0] == '"' or url[0] == '\'')) url[0] else ')';
    if (quote != ')') url = url[1..];
    if (!std.ascii.startsWithIgnoreCase(url, "data:")) return null;
    return url[0 .. std.mem.findScalar(u8, url, quote) orelse url.len];
}

/// Whether a data: URL can hold a font: one that reads, or a WOFF whose
/// header says as much as the file has.
fn isFontFile(allocator: std.mem.Allocator, url: []const u8) bool {
    const parsed = data_url.parse(allocator, url) catch return false;
    const data = parsed.body;
    if (std.mem.startsWith(u8, data, "wOFF") or std.mem.startsWith(u8, data, "wOF2")) {
        return data.len >= 48 and std.mem.readInt(u32, data[8..12], .big) == data.len;
    }
    return validFontData(data);
}

fn sourceAvailable(allocator: std.mem.Allocator, source: []const u8) bool {
    if (std.ascii.startsWithIgnoreCase(std.mem.trim(u8, source, &std.ascii.whitespace), "url(")) {
        if (dataUrlOf(source)) |url| return isFontFile(allocator, url);
    }
    var items = std.mem.splitScalar(u8, source, ',');
    while (items.next()) |raw| {
        const item = std.mem.trim(u8, raw, &std.ascii.whitespace);
        if (std.ascii.startsWithIgnoreCase(item, "url(")) {
            return true;
        }
        if (!std.ascii.startsWithIgnoreCase(item, "local(") or item[item.len - 1] != ')') {
            continue;
        }
        var name = std.mem.trim(u8, item["local(".len .. item.len - 1], &std.ascii.whitespace);
        if (name.len >= 2 and (name[0] == '"' or name[0] == '\'') and name[name.len - 1] == name[0]) {
            name = name[1 .. name.len - 1];
        }
        if (font_index.hasLocalFace(lp.io, name)) {
            return true;
        }
    }
    return false;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(FontFace);

    pub const Meta = struct {
        pub const name = "FontFace";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const constructor = bridge.constructor(FontFace.init, .{});

    pub const family = bridge.accessor(FontFace.getFamily, FontFace.setFamily, .{});
    pub const style = descriptor("style");
    pub const weight = descriptor("weight");
    pub const width = descriptor("stretch");
    pub const stretch = descriptor("stretch");
    pub const unicodeRange = descriptor("unicodeRange");
    pub const variant = descriptor("variant");
    pub const featureSettings = descriptor("featureSettings");
    pub const display = descriptor("display");
    pub const ascentOverride = descriptor("ascentOverride");
    pub const descentOverride = descriptor("descentOverride");
    pub const lineGapOverride = descriptor("lineGapOverride");
    pub const sizeAdjust = descriptor("sizeAdjust");
    pub const status = bridge.accessor(FontFace.getStatus, null, .{});
    pub const loaded = bridge.accessor(FontFace.getLoaded, null, .{});
    pub const load = bridge.function(FontFace.load, .{});
    pub const variationSettings = descriptor("variationSettings");

    fn descriptor(comptime field: []const u8) @import("../../js/bridge.zig").Accessor {
        return bridge.accessor(Descriptor(field).get, Descriptor(field).set, .{});
    }
};

const testing = @import("../../../testing.zig");
test "WebApi: FontFace" {
    try testing.htmlRunner("css/font_face.html", .{});
}
