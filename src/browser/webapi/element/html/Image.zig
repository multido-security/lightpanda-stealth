// Copyright (C) 2023-2025  Lightpanda (Selecy SAS)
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

const js = @import("../../../js/js.zig");
const Frame = @import("../../../Frame.zig");
const Factory = @import("../../../Factory.zig");

const Node = @import("../../Node.zig");
const Element = @import("../../Element.zig");
const HtmlElement = @import("../Html.zig");

const Picture = @import("Picture.zig");
const DOMException = @import("../../DOMException.zig");
const ImageResource = @import("../../../ImageResource.zig");
const image_codec = @import("../../canvas/image_codec.zig");
const Source = @import("Source.zig");

const log = lp.log;
const String = lp.String;

const Image = @This();

pub const Proto = HtmlElement;

_generation: u32 = 0,
// Per spec, false only while a fetch is in flight.
_complete: bool = true,
_natural_width: u32 = 0,
_natural_height: u32 = 0,
// The last load failed: Chrome then renders its 16x16 broken-image icon.
_broken: bool = false,
// The file it shows, once loaded.
_resource: ?*ImageResource = null,
// decode() calls waiting for the load.
_decodes: std.ArrayList(js.PromiseResolver.Global) = .empty,
// Hash of the URL the last update selected, so a <picture> mutation that
// leaves the selection unchanged doesn't restart the load.
_selected_hash: u64 = 0,

_proto_canary: if (lp.IS_DEBUG) *HtmlElement else void = undefined,

pub fn constructor(w_: ?u32, h_: ?u32, frame: *Frame) !*Image {
    const node = try Frame.node_factory.createElementNS(frame.document, .html, "img", null);
    const el = node.as(Element);

    if (w_) |w| {
        const w_string = try frame.local_arena.print("{d}", .{w});
        try el.setAttributeSafe(comptime .wrap("width"), .wrap(w_string), frame);
    }
    if (h_) |h| {
        const h_string = try frame.local_arena.print("{d}", .{h});
        try el.setAttributeSafe(comptime .wrap("height"), .wrap(h_string), frame);
    }
    return el.as(Image);
}

pub fn asElement(self: *Image) *Element {
    return Factory.protoOf(self).asElement();
}
pub fn asConstElement(self: *const Image) *const Element {
    return Factory.protoOf(self).asElement();
}
pub fn asNode(self: *Image) *Node {
    return self.asElement().asNode();
}

pub fn getSrc(self: *const Image, frame: *Frame) ![]const u8 {
    const element = self.asConstElement();
    const src = element.getAttributeInterned("src") orelse return "";
    if (src.len == 0) {
        return "";
    }
    return element.asConstNode().resolveURLReflect(src, frame, .{});
}

fn getCurrentSrc(self: *Image, frame: *Frame) ![]const u8 {
    const src = self.selectSource(frame);
    if (src.len == 0) {
        return "";
    }
    return self.asNode().resolveURLReflect(src, frame, .{});
}

fn setSrc(self: *Image, value: []const u8, frame: *Frame) !void {
    return self.asElement().setAttributeSafe(comptime .wrap("src"), .wrap(value), frame);
}

fn getLoading(self: *const Image) []const u8 {
    return self.asConstElement().getAttributeInterned("loading") orelse "eager";
}

fn setLoading(self: *Image, value: []const u8, frame: *Frame) !void {
    try self.asElement().setAttributeSafe(comptime .wrap("loading"), .wrap(value), frame);
}

pub fn getNaturalWidth(self: *const Image) u32 {
    return self._natural_width;
}

pub fn getNaturalHeight(self: *const Image) u32 {
    return self._natural_height;
}

// The size of the broken-image icon Chrome draws for an image that failed.
const broken_icon_size = 16;

/// img.width/height: Chrome's rendered size, which without a width/height
/// attribute is the natural size, or the broken-image icon's once the load
/// failed. Headless browsers report 0 there, a known check.
fn renderedDimension(self: *const Image, comptime attr: []const u8, natural: u32) u32 {
    if (self.asConstElement().getAttributeSafe(.wrap(attr))) |value| {
        if (HtmlElement.parseInteger(value)) |parsed| {
            if (parsed >= 0) return @intCast(parsed);
        }
    }
    if (self._broken and self.asConstElement().asConstNode().isConnected()) {
        return broken_icon_size;
    }
    return natural;
}

// HTMLImageElement::width(): a rendered image's content box, pixel
// snapped; else the attribute, else the natural size.
fn getWidth(self: *Image, frame: *Frame) u32 {
    if (self.asElement().laidOut(frame)) |lo| {
        const b = lo.box;
        return snappedLength(b.border[3] + b.padding[3], b.contentWidth());
    }
    return self.renderedDimension("width", self._natural_width);
}

fn getHeight(self: *Image, frame: *Frame) u32 {
    if (self.asElement().laidOut(frame)) |lo| {
        const b = lo.box;
        return snappedLength(b.border[0] + b.padding[0], b.contentHeight());
    }
    return self.renderedDimension("height", self._natural_height);
}

/// PixelSnappedWidth of a span starting `at`: both ends rounded.
fn snappedLength(at: f64, len: f64) u32 {
    const v = @round(at + len) - @round(at);
    return if (v > 0) @intFromFloat(v) else 0;
}

fn setWidth(self: *Image, value: u32, frame: *Frame) !void {
    const str = try frame.local_arena.print("{d}", .{value});
    try self.asElement().setAttributeSafe(comptime .wrap("width"), .wrap(str), frame);
}

fn setHeight(self: *Image, value: u32, frame: *Frame) !void {
    const str = try frame.local_arena.print("{d}", .{value});
    try self.asElement().setAttributeSafe(comptime .wrap("height"), .wrap(str), frame);
}

fn getComplete(self: *const Image) bool {
    return self._complete;
}

/// Resolves once the image has loaded (after its load event), rejects when it
/// can't be, or when it gets another source first.
pub fn decode(self: *Image, frame: *Frame) !js.Promise {
    const local = frame.js.local.?;
    if (!self._complete) {
        const resolver = local.createPromiseResolver();
        try self._decodes.append(frame.page_arena, try resolver.persist());
        return resolver.promise();
    }
    if (self._broken or self.selectSource(frame).len == 0) {
        const resolver = local.createPromiseResolver();
        resolver.reject("Image.decode", DOMException.init(undecodable, "EncodingError"));
        return resolver.promise();
    }
    return local.resolvePromise(js.Undefined{});
}

const undecodable = "The source image cannot be decoded.";

/// The decode() calls that waited for the load.
pub fn settleDecodes(self: *Image, frame: *Frame) void {
    if (self._decodes.items.len == 0) return;
    const pending = self._decodes;
    self._decodes = .empty;

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    for (pending.items) |global| {
        const resolver = global.local(&ls.local);
        if (self._complete and !self._broken) {
            resolver.resolve("Image.decode", js.Undefined{});
        } else {
            resolver.reject("Image.decode", DOMException.init(undecodable, "EncodingError"));
        }
        global.release();
    }
}

/// What the element shows from now on: takes over the reference. Null for an
/// image that has no file here (image loading is off).
pub fn show(self: *Image, resource: ?*ImageResource) void {
    if (self._resource) |old| old.release();
    self._resource = resource;
    self._complete = true;
    self._broken = false;
    self._natural_width = if (resource) |r| r.width else 0;
    self._natural_height = if (resource) |r| r.height else 0;
}

/// The load failed.
pub fn showBroken(self: *Image) void {
    self.show(null);
    self._broken = true;
}

pub fn isTainted(self: *const Image) bool {
    const r = self._resource orelse return false;
    return r.cross_origin;
}

/// The image's pixels, for a canvas. Null when there are none to read.
pub fn contents(self: *const Image, exec: *const js.Execution) !?image_codec.Bitmap {
    const r = self._resource orelse {
        // Loaded for the page's sake only: whatever it draws stays blank.
        if (self._selected_hash != empty_hash) exec.page.status.noteUnsupported(.canvas2d);
        return null;
    };
    if (try r.bitmap(exec.local_arena, exec)) |b| return b;
    exec.page.status.noteUnsupported(.canvas2d);
    return null;
}

const empty_hash = std.hash.Wyhash.hash(0, "");

/// The one funnel for "this element's selected source may have changed":
/// parser-created images, `img.src = ...`, `setAttribute`/`removeAttribute`
/// of src/srcset and <picture> mutations all land here.
fn imageAddedCallback(self: *Image, frame: *Frame) !void {
    // if we're planning on navigating to another frame, don't trigger a load event
    // or start fetching a resource.
    if (frame.isGoingAway()) {
        return;
    }

    // A document without a browsing context (DOMParser et al.) loads nothing.
    if (self.asElement().getDocument(frame)._frame == null) {
        return;
    }

    self._generation +%= 1;
    if (self._decodes.items.len > 0) {
        self._broken = true;
        self.settleDecodes(frame);
    }
    self.show(null);

    const src = self.selectSource(frame);
    self._selected_hash = std.hash.Wyhash.hash(0, src);
    if (src.len == 0) {
        return;
    }

    // In the page already: nothing to load.
    if (std.mem.startsWith(u8, src, "data:")) {
        return Frame.resource_load.dataImage(frame, self, src);
    }

    // If image loading not desired, we just do fake "load" event.
    if (frame._session.load_resources.image == false and !std.mem.startsWith(u8, src, "blob:")) {
        frame.page.status.noteSkipped(.image);
        return frame.queueImageEvent(self, .load);
    }

    Frame.resource_load.image(frame, self, src) catch |err| {
        log.debug(.http, "image fetch", .{ .err = err, .src = src });
        self.showBroken();
        return frame.queueImageEvent(self, .@"error");
    };
}

/// An insertion or <picture> mutation: only restart the load if it changed the
/// selection. A parser-created image has selected nothing until its insertion.
pub fn sourceChanged(self: *Image, frame: *Frame) !void {
    // Yes, we can get collisions, but even if it happens, the impact is low.
    if (std.hash.Wyhash.hash(0, self.selectSource(frame)) == self._selected_hash) {
        return;
    }
    return self.imageAddedCallback(frame);
}

fn selectSource(self: *Image, frame: *Frame) []const u8 {
    const node = self.asNode();
    const viewport_width = frame.page.getViewport().width;

    if (node._parent) |parent| {
        if (parent.is(Picture) != null) {
            var it = parent.childrenIterator();
            while (it.next()) |child| {
                if (child == node) {
                    break;
                }
                const source = child.is(Source) orelse continue;
                const srcset = source.selectableSrcset(frame) orelse continue;
                if (pickCandidate(srcset, "", viewport_width)) |url| {
                    return url;
                }
            }
        }
    }

    const element = self.asElement();
    const src = element.getAttributeInterned("src") orelse "";
    if (element.getAttributeInterned("srcset")) |srcset| {
        if (pickCandidate(srcset, src, viewport_width)) |url| {
            return url;
        }
    }
    return src;
}

// Picks the candidate with the smallest density that is still >= 1, falling
// back to the densest one. `sizes` isn't parsed: a width descriptor is always
// measured against the full viewport width (the 100vw default).
pub fn pickCandidate(srcset: []const u8, src: []const u8, viewport_width: u32) ?[]const u8 {
    var best: ?Candidate = null;
    var densest: ?Candidate = null;
    var has_1x = false;
    var has_width = false;

    var it: SrcsetIterator = .{ .input = srcset };
    while (it.next()) |candidate| {
        const density = switch (candidate.descriptor) {
            .density => |d| d,
            .width => |w| blk: {
                has_width = true;
                break :blk @as(f64, @floatFromInt(w)) / @as(f64, @floatFromInt(@max(viewport_width, 1)));
            },
        };
        if (density == 1) {
            has_1x = true;
        }
        if (density >= 1 and (best == null or density < best.?.density)) {
            best = .{ .url = candidate.url, .density = density };
        }
        if (densest == null or density > densest.?.density) {
            densest = .{ .url = candidate.url, .density = density };
        }
    }

    if (src.len > 0 and !has_1x and !has_width) {
        // src is the 1x candidate, nothing in srcset can beat it.
        return src;
    }
    const chosen = best orelse densest orelse return null;
    return chosen.url;
}

const Candidate = struct {
    url: []const u8,
    density: f64,
};

// Candidates with invalid descriptors are skipped.
const SrcsetIterator = struct {
    input: []const u8,
    pos: usize = 0,

    const Parsed = struct {
        url: []const u8,
        descriptor: union(enum) {
            density: f64,
            width: u32,
        },
    };

    fn next(self: *SrcsetIterator) ?Parsed {
        const input = self.input;
        while (true) {
            while (self.pos < input.len and (std.ascii.isWhitespace(input[self.pos]) or input[self.pos] == ',')) {
                self.pos += 1;
            }
            if (self.pos >= input.len) {
                return null;
            }

            const url_start = self.pos;
            while (self.pos < input.len and !std.ascii.isWhitespace(input[self.pos])) {
                self.pos += 1;
            }
            var url = input[url_start..self.pos];

            var descriptors: []const u8 = "";
            if (url[url.len - 1] == ',') {
                url = std.mem.trimEnd(u8, url, ",");
            } else {
                const start = self.pos;
                var in_parens = false;
                while (self.pos < input.len) : (self.pos += 1) {
                    switch (input[self.pos]) {
                        '(' => in_parens = true,
                        ')' => in_parens = false,
                        ',' => if (!in_parens) break,
                        else => {},
                    }
                }
                descriptors = input[start..self.pos];
            }

            if (url.len == 0) {
                continue;
            }
            if (parseDescriptors(descriptors)) |descriptor| {
                return .{ .url = url, .descriptor = descriptor };
            }
        }
    }

    fn parseDescriptors(input: []const u8) ?@FieldType(Parsed, "descriptor") {
        var density: ?f64 = null;
        var width: ?u32 = null;
        var has_height = false;

        var it = std.mem.tokenizeAny(u8, input, " \t\n\r\x0c");
        while (it.next()) |token| {
            const value = token[0 .. token.len - 1];
            switch (token[token.len - 1]) {
                'x' => {
                    if (density != null or width != null or has_height) {
                        return null;
                    }
                    const d = std.fmt.parseFloat(f64, value) catch return null;
                    if (!std.math.isFinite(d) or d < 0 or !isFloatSyntax(value)) {
                        return null;
                    }
                    density = d;
                },
                'w' => {
                    if (density != null or width != null) {
                        return null;
                    }
                    const w = parseNonNegativeInt(value) orelse return null;
                    if (w == 0) {
                        return null;
                    }
                    width = w;
                },
                'h' => {
                    if (density != null or has_height) {
                        return null;
                    }
                    _ = parseNonNegativeInt(value) orelse return null;
                    has_height = true;
                },
                else => return null,
            }
        }

        if (width) |w| {
            return .{ .width = w };
        }
        if (has_height) {
            return null;
        }
        return .{ .density = density orelse 1 };
    }

    // parseInt also accepts a sign and '_' separators.
    fn parseNonNegativeInt(value: []const u8) ?u32 {
        for (value) |c| {
            if (!std.ascii.isDigit(c)) {
                return null;
            }
        }
        return std.fmt.parseInt(u32, value, 10) catch null;
    }

    // parseFloat also accepts "inf", "nan", hex and a leading '+'.
    fn isFloatSyntax(value: []const u8) bool {
        if (value.len == 0 or value[0] == '+') {
            return false;
        }
        for (value) |c| {
            switch (c) {
                '0'...'9', '.', 'e', 'E', '-', '+' => {},
                else => return false,
            }
        }
        return true;
    }
};

// x and y: where the image's box sits in the page, in CSS pixels.
fn getX(self: *Image, frame: *Frame) i32 {
    const el = self.asElement();
    if (!el.asNode().isConnected()) return 0;
    const rect = el.boundingClientRectValues(frame);
    return @intFromFloat(@trunc(rect.x + @as(f64, @floatFromInt(frame.window.getScrollX()))));
}

fn getY(self: *Image, frame: *Frame) i32 {
    const el = self.asElement();
    if (!el.asNode().isConnected()) return 0;
    const rect = el.boundingClientRectValues(frame);
    return @intFromFloat(@trunc(rect.y + @as(f64, @floatFromInt(frame.window.getScrollY()))));
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(Image);

    pub const Meta = struct {
        pub const name = "HTMLImageElement";
        pub const constructor_alias = "Image";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const constructor = bridge.constructor(Image.constructor, .{});

    pub const alt = reflect.string("alt");
    pub const src = bridge.accessor(Image.getSrc, Image.setSrc, .{ .ce_reactions = true });
    pub const srcset = reflect.string("srcset");
    pub const sizes = reflect.string("sizes");
    pub const crossOrigin = reflect.enumerated("crossorigin", &.{ "anonymous", "use-credentials" }, .{ .missing = null, .nullable = true, .invalid = "anonymous" });
    pub const useMap = reflect.string("usemap");
    pub const isMap = reflect.boolean("ismap");
    pub const width = bridge.accessor(Image.getWidth, Image.setWidth, .{ .ce_reactions = true });
    pub const height = bridge.accessor(Image.getHeight, Image.setHeight, .{ .ce_reactions = true });
    pub const naturalWidth = bridge.accessor(Image.getNaturalWidth, null, .{});
    pub const naturalHeight = bridge.accessor(Image.getNaturalHeight, null, .{});
    pub const complete = bridge.accessor(Image.getComplete, null, .{});
    pub const currentSrc = bridge.accessor(Image.getCurrentSrc, null, .{});
    pub const referrerPolicy = reflect.referrerPolicy();
    pub const decoding = reflect.enumerated("decoding", &.{ "async", "sync", "auto" }, .{ .missing = "auto" });
    pub const fetchPriority = reflect.enumerated("fetchpriority", &.{ "high", "low", "auto" }, .{ .missing = "auto" });

    pub const loading = bridge.accessor(Image.getLoading, Image.setLoading, .{ .ce_reactions = true });
    const reflect = Element.Reflect(Image);

    // Obsolete
    pub const name = reflect.string("name");

    pub const lowsrc = reflect.url("lowsrc");
    pub const @"align" = reflect.string("align");
    pub const hspace = reflect.unsignedLong("hspace", .{});
    pub const vspace = reflect.unsignedLong("vspace", .{});
    pub const longDesc = reflect.url("longdesc");
    pub const border = reflect.stringNullToEmpty("border");
    pub const x = bridge.accessor(Image.getX, null, .{});
    pub const y = bridge.accessor(Image.getY, null, .{});
    pub const decode = bridge.function(Image.decode, .{});
};

pub const Build = struct {
    // The parser's images wait until they're inserted (sourceChanged), so a
    // <picture> parent's <source> elements take part in the selection.
    pub const parser_created_on_insert = true;

    pub fn created(node: *Node, frame: *Frame) !void {
        const self = node.as(Image);
        return self.imageAddedCallback(frame);
    }

    pub fn attributeChange(element: *Element, name: String, _: String, frame: *Frame) !void {
        if (!isSourceAttribute(name)) {
            return;
        }
        return element.as(Image).imageAddedCallback(frame);
    }

    // Removing the src leaves no request to make, but any in-flight one still
    // has to be invalidated.
    pub fn attributeRemove(element: *Element, name: String, frame: *Frame) !void {
        if (!isSourceAttribute(name)) {
            return;
        }
        return element.as(Image).imageAddedCallback(frame);
    }

    fn isSourceAttribute(name: String) bool {
        return name.eql(comptime .wrap("src")) or name.eql(comptime .wrap("srcset"));
    }
};

const testing = @import("../../../../testing.zig");
test "WebApi: HTML.Image" {
    try testing.htmlRunner("element/html/image.html", .{});
}

test "WebApi: HTML.Image srcset" {
    try testing.htmlRunner("element/html/image_srcset.html", .{});
}

test "WebApi: HTML.Image frameless load listener" {
    try testing.htmlRunner("element/html/image_frameless_load.html", .{});
}

test "WebApi: HTML.Image fetch" {
    try testing.htmlRunner("element/html/image_fetch.html", .{ .load_resources = .{ .image = true } });
}
