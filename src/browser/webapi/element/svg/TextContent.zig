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

const js = @import("../../../js/js.zig");
const Frame = @import("../../../Frame.zig");
const text_measure = @import("../../../text_measure.zig");
const canvas_text = @import("../../canvas/text.zig");
const fonts = @import("../../../layout/fonts.zig");
const StyleManager = @import("../../../StyleManager.zig");

const Node = @import("../../Node.zig");
const Element = @import("../../Element.zig");
const Factory = @import("../../../Factory.zig");
const TreeWalker = @import("../../TreeWalker.zig");

const Length = @import("../../svg/Length.zig");
const PathData = @import("../../svg/PathData.zig");
const AnimatedLength = @import("../../svg/AnimatedLength.zig");
const AnimatedEnumeration = @import("../../svg/AnimatedEnumeration.zig");

const SvgElement = @import("../Svg.zig");

const DOMRect = @import("../../DOMRect.zig");
const DOMPoint = @import("../../DOMPoint.zig");
const DOMPointInit = @import("../../DOMPointReadOnly.zig").DOMPointInit;

const Graphics = @import("Graphics.zig");
pub const TextPath = @import("TextPath.zig");
pub const TextPositioning = @import("TextPositioning.zig");

const TextContent = @This();

pub const Proto = Graphics;
_type: Type,
_proto_canary: if (lp.IS_DEBUG) *Graphics else void = undefined,

pub const Type = enum(u8) {
    positioning,
    text_path,
};

pub fn Subtype(comptime tag: Type) type {
    return switch (tag) {
        .positioning => TextPositioning,
        .text_path => TextPath,
    };
}

pub fn subtype(self: *const TextContent, comptime T: type) *T {
    const offset = comptime Factory.chainOffsetOf(T, T) - Factory.chainOffsetOf(T, TextContent);
    const sub: *T = @ptrFromInt(@intFromPtr(self) + offset);
    if (comptime lp.IS_DEBUG) {
        // This pointer dance only works because the factory allocates the chain
        // in a contiguous block of memory. In debug, we assert this holds via
        // the _proto_canary back pointer.
        std.debug.assert(Factory.protoOf(sub) == self);
    }
    return sub;
}

pub fn is(self: *TextContent, comptime T: type) ?*T {
    switch (self._type) {
        inline else => |tag| {
            if (Subtype(tag) == T) {
                return self.subtype(T);
            }
        },
    }
    if (self._type == .positioning) return self.subtype(TextPositioning).is(T);
    return null;
}

pub fn asElement(self: *TextContent) *Element {
    return Factory.protoOf(self).asElement();
}
pub fn asNode(self: *TextContent) *Node {
    return self.asElement().asNode();
}

/// One Text node's share of a text element's characters, laid out as a
/// Blink fragment: shaped in its parent's font, its advance in LayoutUnits.
const Fragment = struct {
    node: *Node,
    /// The node's characters, whitespace processed as rendered.
    str: []const u8,
    /// For each byte of `str`, the offset in the node's data it came from.
    source: []const u32,
    run: canvas_text.Run,
    /// px
    font_size: f64,
    /// The advance of the root's fragments before this one.
    offset: f64,
    width: f64,
    /// Blink's screen font scaling factor: `run` is shaped at `font_size`
    /// times this, and divided back by it.
    scale: f32 = 1,
};

/// The fragments of this element's characters (those of the Text nodes in
/// it), laid out as its outermost text element lays them out.
fn fragments(self: *TextContent, frame: *Frame) []Fragment {
    const all = self.textRoot().layoutFragments(frame) catch return &.{};
    const node = self.asNode();
    var first: usize = 0;
    while (first < all.len and !node.contains(all[first].node)) first += 1;
    var last = first;
    while (last < all.len and node.contains(all[last].node)) last += 1;
    return all[first..last];
}

// By default, newlines and tabs become spaces, runs collapse to one across
// the nodes, and the text's edges are trimmed. `xml:space="preserve"` only
// does the first.
fn layoutFragments(self: *TextContent, frame: *Frame) ![]Fragment {
    const arena = frame.local_arena;
    const preserve = self.preservesSpaces();
    const sm: ?*StyleManager = if (self.asElement().ownerFrame(frame)) |owner| &owner._style_manager else null;
    var list: std.ArrayList(Fragment) = .empty;
    var prev_space = true;
    var walker = TreeWalker.FullExcludeSelf.init(self.asNode(), .{});
    while (walker.next()) |node| {
        const text_node = node.is(Node.CData.Text) orelse continue;
        if (!rendersIn(node, self.asElement(), sm, frame)) continue;
        const raw = text_node.asCData()._data.str();
        const out = try arena.alloc(u8, raw.len);
        const source = try arena.alloc(u32, raw.len);
        var len: usize = 0;
        for (raw, 0..) |c, i| {
            const char: u8 = switch (c) {
                '\n', '\r', '\t' => ' ',
                else => c,
            };
            if (!preserve and char == ' ' and prev_space) continue;
            out[len] = char;
            source[len] = @intCast(i);
            len += 1;
            prev_space = char == ' ';
        }
        if (len == 0) continue;
        try list.append(arena, .{ .node = node, .str = out[0..len], .source = source[0..len], .run = undefined, .font_size = 0, .offset = 0, .width = 0 });
    }
    if (!preserve and list.items.len > 0) {
        const tail = &list.items[list.items.len - 1];
        if (tail.str[tail.str.len - 1] == ' ') {
            tail.str = tail.str[0 .. tail.str.len - 1];
            tail.source = tail.source[0..tail.str.len];
        }
        if (tail.str.len == 0) _ = list.pop();
    }
    const scale = Factory.protoOf(self).screenFontScale(frame);
    var offset: f64 = 0;
    for (list.items) |*f| {
        const owner = f.node.parentElement() orelse self.asElement();
        f.font_size = fontSizeOf(owner, frame);
        f.scale = scale;
        // Blink's scaled font size: the computed one times the factor, as floats.
        const scaled_size: f64 = if (scale == 1) f.font_size else @as(f32, @floatCast(f.font_size)) * scale;
        f.run = shape(owner, scaled_size, f.str, frame);
        f.offset = offset;
        f.width = unscale(fonts.snap(f.run.width), scale);
        offset += f.width;
    }
    return list.items;
}

/// A length of text laid out at the scaled font size, in user units: divided
/// by the factor as a float, as Blink does.
fn unscale(value: f64, scale: f32) f64 {
    if (scale == 1) return value;
    return @as(f32, @floatCast(value)) / scale;
}

/// The element's characters as the methods that count them see them: none
/// without a layout object (see `laidOut`).
fn renderedFragments(self: *TextContent, frame: *Frame) []Fragment {
    if (!self.laidOut(frame)) {
        return &.{};
    }
    return self.fragments(frame);
}

fn totalWidth(frags: []const Fragment) f64 {
    var width: f64 = 0;
    for (frags) |f| width += f.width;
    return width;
}

fn preservesSpaces(self: *TextContent) bool {
    var current: ?*Element = self.asElement();
    while (current) |element| : (current = element.parentElement()) {
        const value = element.getAttributeSafe(comptime .wrap("xml:space")) orelse continue;
        return std.mem.eql(u8, value, "preserve");
    }
    return false;
}

/// `str` shaped in the font `element`'s computed style gives it, as Blink
/// shapes SVG text. Without fonts the run's metrics are estimates.
fn shape(element: *Element, size: f64, str: []const u8, frame: *Frame) canvas_text.Run {
    const owner = element.ownerFrame(frame) orelse return estimate(str, size);
    const sm = &owner._style_manager;
    const weight = std.fmt.parseFloat(f64, sm.computedValue(element, "font-weight")) catch 400;
    const font: canvas_text.Font = .{
        .size = size,
        .weight = @intFromFloat(std.math.clamp(@round(weight), 1, 1000)),
        .style = if (std.mem.eql(u8, sm.computedValue(element, "font-style"), "normal")) .normal else .italic,
    };
    const families = sm.computedValue(element, "font-family");
    return canvas_text.layout(frame.local_arena, lp.io, str, font, families, .{
        .letter_spacing = spacing(sm.computedValue(element, "letter-spacing")),
        .word_spacing = spacing(sm.computedValue(element, "word-spacing")),
    }) catch estimate(str, size);
}

fn estimate(str: []const u8, size: f64) canvas_text.Run {
    return .{
        .width = text_measure.width(str, size),
        .ascent = size * text_measure.ASCENT,
        .descent = size * text_measure.DESCENT,
        .em_ascent = size * text_measure.ASCENT,
        .em_descent = size * text_measure.DESCENT,
        .estimated = true,
    };
}

fn spacing(value: []const u8) f64 {
    if (!std.mem.endsWith(u8, value, "px")) return 0;
    return std.fmt.parseFloat(f64, value[0 .. value.len - 2]) catch 0;
}

/// The box Blink gives this element: its glyphs start at the first x/y,
/// shifted by the first dx/dy and by text-anchor, and advance along the
/// baseline; each fragment's box is its font's ascent to descent over its
/// advance, grown to its glyphs' ink (an emoji's bitmap, a synthetic
/// italic's slant). Per-glyph positions, textPath geometry and bidi are not
/// modelled.
/// The object bounding box, as Blink computes it in floats: each fragment's
/// box in the scaled font (its LayoutUnit advance by its rounded ascent and
/// descent, united with its glyphs' ink) scaled back by the factor. Null
/// without a layout box.
pub fn objectBoundingBox(self: *TextContent, frame: *Frame) ?PathData.FloatRect {
    if (!self.laidOut(frame)) {
        return null;
    }

    const frags = self.fragments(frame);
    if (frags.len == 0) {
        return null;
    }
    const origin = self.baselineOrigin(frags, frame);
    var bbox: PathData.FloatRect = .{};
    for (frags) |*f| {
        const x: f32 = @floatCast(origin.x + (f.offset - frags[0].offset));
        const y: f32 = @floatCast(origin.y);
        const ascent: f32 = @floatCast(f.run.ascent);
        const descent: f32 = @floatCast(f.run.descent);
        const logical: PathData.FloatRect = .init(x * f.scale, y * f.scale - ascent, @floatCast(fonts.snap(f.run.width)), ascent + descent);
        var box = logical;
        const ink = canvas_text.inkBounds(&f.run);
        if (ink.left <= ink.right) {
            box = .init(@floatCast(ink.left), -@as(f32, @floatCast(ink.ascent)), @floatCast(ink.right - ink.left), @floatCast(ink.ascent + ink.descent));
            box.offset(0, ascent);
            box.offset(logical.x, logical.y);
            box.unite(logical);
        }
        box.scale(1 / f.scale);
        bbox.unite(box);
    }
    return bbox;
}

/// Whether Blink gives the element a layout object. Without one it has no
/// characters: getNumberOfChars() and getComputedTextLength() are 0, the
/// per-character methods throw and its box is empty. That is so off the
/// document, in a template, in a document whose frame is gone (its iframe
/// removed), and wherever a step up to the outermost <svg>
/// can't hold the next (see `holds`), fails its conditional processing, or
/// is display:none or display:contents, which Blink takes from a <g> only
/// (keeping it as a hidden container, as it does <defs>) and lets a nested
/// <svg> unbox.
fn laidOut(self: *TextContent, frame: *Frame) bool {
    const element = self.asElement();
    if (element.asNode().isConnected() == false) {
        return false;
    }
    const owner = element.ownerFrame(frame) orelse return false;
    if (owner.window._closed) {
        return false;
    }
    const sm = &owner._style_manager;
    if (sm.hasDisplayNone(element) or sm.hasDisplayContents(element) or !passesTests(element, frame)) {
        return false;
    }
    var child = element;
    while (true) {
        const parent = child.parentElement() orelse return false;
        if (parent._namespace != .svg or !holds(parent, child, frame)) {
            return false;
        }
        if (isOutermostSvg(parent)) {
            return passesTests(parent, frame) and !sm.hasDisplayContents(parent) and sm.rendering(parent) != .none;
        }
        if (!keepsBox(parent, sm, frame)) {
            return false;
        }
        child = parent;
    }
}

/// Whether Blink lays out the text of a node in `root`, its text root: each
/// element between them is inline content its parent holds, with a box or a
/// <tspan>'s display:contents.
fn rendersIn(node: *Node, root: *Element, sm: ?*StyleManager, frame: *Frame) bool {
    var child = node.parentElement() orelse return false;
    while (child != root) {
        const parent = child.parentElement() orelse return false;
        if (child._namespace != .svg or parent._namespace != .svg or !holds(parent, child, frame)) {
            return false;
        }
        if (sm) |s| if (!keepsBox(child, s, frame)) return false;
        child = parent;
    }
    return true;
}

/// Whether an SVG element above a text content element lets it keep its
/// box: it passes its conditional processing and isn't display:none or
/// display:contents, except a <g> (a hidden container when display:none)
/// and the nested <svg> and <tspan> that display:contents unboxes.
fn keepsBox(element: *Element, sm: *StyleManager, frame: *Frame) bool {
    if (!passesTests(element, frame)) {
        return false;
    }
    if (isSvgElement(element, "g")) {
        return true;
    }
    if (sm.hasDisplayNone(element)) {
        return false;
    }
    if (sm.hasDisplayContents(element)) {
        return isSvgElement(element, "svg") or isSvgElement(element, "tspan");
    }
    return true;
}

/// The SVG elements whose layout objects hold a <text>: Blink's containers.
/// Shapes, gradients, filters, <image>, <use>, <foreignObject> and unknown
/// elements lay none of their SVG children out.
const text_holders = [_][]const u8{ "svg", "g", "a", "defs", "symbol", "switch", "clipPath", "mask", "pattern", "marker" };

/// Whether Blink lays `child` out in `parent`, both SVG elements, as its
/// LayoutObjectIsNeeded and the parent's IsChildAllowed decide. Inside text
/// content an element is inline: a <tspan>, a <textPath> (in a <text> or an
/// <a> only) or an <a> (not in an <a>). Outside it a <tspan> or <textPath>
/// has no box, and a <text> needs a container. A <switch> holds its first
/// SVG child that passes conditional processing, and no other.
fn holds(parent: *Element, child: *Element, frame: *Frame) bool {
    const name = child.getLocalName();
    if (holdsInline(parent)) {
        if (std.mem.eql(u8, name, "tspan")) return true;
        if (std.mem.eql(u8, name, "textPath")) return isSvgElement(parent, "text") or isSvgElement(parent, "a");
        if (std.mem.eql(u8, name, "a")) return !isSvgElement(parent, "a");
        return false;
    }
    if (std.mem.eql(u8, name, "tspan") or std.mem.eql(u8, name, "textPath")) {
        return false;
    }
    const held = inline for (text_holders) |holder| {
        if (isSvgElement(parent, holder)) break true;
    } else false;
    if (!held) {
        return false;
    }
    if (isSvgElement(parent, "switch")) {
        return switchChoice(parent, frame) == child;
    }
    return true;
}

/// A <text>, <tspan> or <textPath>, or an <a> in one: an element whose
/// layout object holds inline content.
fn holdsInline(element: *Element) bool {
    if (isTextContent(element)) return true;
    if (!isSvgElement(element, "a")) return false;
    const parent = element.parentElement() orelse return false;
    return isTextContent(parent);
}

fn isTextContent(element: *Element) bool {
    return isSvgElement(element, "text") or isSvgElement(element, "tspan") or isSvgElement(element, "textPath");
}

/// The child a <switch> renders: its first SVG child element that passes
/// conditional processing, whatever its display.
fn switchChoice(element: *Element, frame: *Frame) ?*Element {
    var child = element.firstElementChild();
    while (child) |c| : (child = c.nextElementSibling()) {
        if (c._namespace == .svg and passesTests(c, frame)) return c;
    }
    return null;
}

/// An <svg> Blink lays out as a root: one whose parent isn't an SVG element,
/// or is a <foreignObject>.
fn isOutermostSvg(element: *Element) bool {
    if (!isSvgElement(element, "svg")) return false;
    const parent = element.parentElement() orelse return true;
    return parent._namespace != .svg or isSvgElement(parent, "foreignObject");
}

fn isSvgElement(element: *Element, comptime name: []const u8) bool {
    return element._namespace == .svg and std.mem.eql(u8, element.getLocalName(), name);
}

/// SVGTests: whether an element's requiredExtensions and systemLanguage let
/// it render, as Blink evaluates them. requiredExtensions lists namespaces,
/// of which Blink supports XHTML and MathML; empty, it fails.
/// systemLanguage lists language tags, one of which must have the UA
/// language's primary subtag. <symbol> and <marker> don't take the tests.
fn passesTests(element: *Element, frame: *Frame) bool {
    if (isSvgElement(element, "symbol") or isSvgElement(element, "marker")) {
        return true;
    }
    if (element.getAttributeSafe(.wrap("requiredExtensions"))) |value| {
        var tokens = std.mem.tokenizeAny(u8, value, " \t\r\n\x0c");
        if (tokens.peek() == null) return false;
        while (tokens.next()) |token| {
            if (!std.mem.eql(u8, token, "http://www.w3.org/1999/xhtml") and !std.mem.eql(u8, token, "http://www.w3.org/1998/Math/MathML")) {
                return false;
            }
        }
    }
    if (element.getAttributeSafe(.wrap("systemLanguage"))) |value| {
        const languages = frame._session.browser.http_client.getLanguages();
        const ua = primarySubtag(if (languages.len == 0) "en-US" else languages[0]);
        var tags = std.mem.splitScalar(u8, value, ',');
        while (tags.next()) |raw| {
            const tag = std.mem.trim(u8, raw, " \t\r\n\x0c");
            if (tag.len > 0 and std.ascii.eqlIgnoreCase(primarySubtag(tag), ua)) break;
        } else return false;
    }
    return true;
}

fn primarySubtag(tag: []const u8) []const u8 {
    return tag[0 .. std.mem.indexOfScalar(u8, tag, '-') orelse tag.len];
}

/// Where the first glyph sits on the baseline. A <tspan> or <textPath> without
/// its own x/y continues its <text>, after the text that precedes it.
fn baselineOrigin(self: *TextContent, frags: []const Fragment, frame: *Frame) PathData.Point {
    const element = self.asElement();
    const own_x = firstLength(element, "x", .horizontal, frame);
    const own_y = firstLength(element, "y", .vertical, frame);
    const dx = firstLength(element, "dx", .horizontal, frame) orelse 0;
    const dy = firstLength(element, "dy", .vertical, frame) orelse 0;

    const root = self.textRoot();
    if (root == self) {
        return .{
            .x = (own_x orelse 0) + dx - anchorShift(element, totalWidth(frags), frame),
            .y = (own_y orelse 0) + dy,
        };
    }

    const root_origin = root.baselineOrigin(root.fragments(frame), frame);
    const x = if (own_x) |value|
        value - anchorShift(element, totalWidth(frags), frame)
    else
        root_origin.x + (if (frags.len > 0) frags[0].offset else 0);
    return .{ .x = x + dx, .y = (own_y orelse root_origin.y) + dy };
}

/// The outermost text content element this one is nested in, or itself.
fn textRoot(self: *TextContent) *TextContent {
    var root = self;
    var parent = self.asElement().parentElement();
    while (parent) |element| : (parent = element.parentElement()) {
        if (element._namespace != .svg) {
            break;
        }
        const graphics = element.as(SvgElement).is(Graphics) orelse break;
        root = graphics.is(TextContent) orelse break;
    }
    return root;
}

/// The first entry of a length-list attribute such as x="10 20 30".
fn firstLength(element: *Element, comptime name: []const u8, direction: Length.Direction, frame: *Frame) ?f64 {
    const raw = element.getAttributeSafe(comptime .wrap(name)) orelse return null;
    var entries = std.mem.tokenizeAny(u8, raw, " \t\r\n,");
    const first = entries.next() orelse return null;
    const value = Length.resolve(first, element, direction, frame) orelse return null;
    return if (std.math.isFinite(value)) value else null;
}

/// How far text-anchor moves a run of `width` back from its x. Like
/// computedFontSize, only inline styles and attributes are consulted.
fn anchorShift(element: *Element, width: f64, frame: *Frame) f64 {
    const owner = element.ownerFrame(frame) orelse return 0;
    const style_manager = &owner._style_manager;
    var current: ?*Element = element;
    while (current) |el| : (current = el.asNode().flatTreeParentElement(owner)) {
        const raw = style_manager.inlineStyleValue(el, comptime .wrap("text-anchor")) orelse
            el.getAttributeSafe(comptime .wrap("text-anchor")) orelse continue;
        const value = std.mem.trim(u8, raw, " \t\r\n\x0c");
        if (std.ascii.eqlIgnoreCase(value, "start")) {
            return 0;
        }
        if (std.ascii.eqlIgnoreCase(value, "middle")) {
            return width / 2;
        }
        if (std.ascii.eqlIgnoreCase(value, "end")) {
            return width;
        }
        // inherit, or a value the cascade would drop: keep looking up.
    }
    return 0;
}

fn fontSizeOf(element: *Element, frame: *Frame) f64 {
    const owner = element.ownerFrame(frame) orelse return StyleManager.DEFAULT_FONT_SIZE;
    return owner._style_manager.computedFontSize(element);
}

fn getTextLength(self: *TextContent, frame: *Frame) !*AnimatedLength {
    const animated = try AnimatedLength.getOrCreate(self.asElement(), .text_length, frame);
    // Without the attribute, Blink sets it to the computed text length
    // whenever it's read.
    if (self.asElement().getAttributeSafe(comptime .wrap("textLength")) == null) {
        const length = self.getComputedTextLength(frame);
        animated._base_val._default_value = length;
        animated._anim_val._default_value = length;
    }
    return animated;
}

fn getLengthAdjust(self: *TextContent, frame: *Frame) !*AnimatedEnumeration {
    return AnimatedEnumeration.getOrCreate(self.asElement(), .length_adjust, frame);
}

fn getNumberOfChars(self: *TextContent, frame: *Frame) u32 {
    return unitCount(self.renderedFragments(frame));
}

fn getComputedTextLength(self: *TextContent, frame: *Frame) f64 {
    return totalWidth(self.renderedFragments(frame));
}

/// The advance of the characters (UTF-16 code units) charnum to
/// charnum + nchars, as Blink's SvgTextQuery sums it: each fragment's share
/// is its item's local rect for the range, in the scaled font, divided back
/// by the factor. A glyph counts when any of its units is in range: either
/// half of a surrogate pair, any character of a cluster, measures it whole.
fn getSubStringLength(self: *TextContent, charnum: u32, nchars: u32, frame: *Frame) !f64 {
    const frags = self.renderedFragments(frame);
    const total_units = unitCount(frags);
    if (charnum >= total_units) return boundError(charnum, total_units, frame);

    if (nchars == 0) return 0;
    const end = charnum +| nchars;
    var total: f32 = 0;
    var unit: u32 = 0;
    for (frags) |*f| {
        const units = text_measure.utf16Length(f.str);
        defer unit += units;
        if (unit + units <= charnum or end <= unit) continue;
        const span = scaledSpan(f, @max(charnum, unit) - unit, @min(end, unit + units) - unit);
        total += @as(f32, @floatCast(span.end - span.start)) / f.scale;
    }
    return total;
}

fn unitCount(frags: []const Fragment) u32 {
    var units: u32 = 0;
    for (frags) |f| units += text_measure.utf16Length(f.str);
    return units;
}

/// Blink's IndexExceedsMaximumBound for a charnum out of range.
fn boundError(charnum: u32, bound: u32, frame: *Frame) error{IndexSizeError} {
    if (charnum == bound) {
        return frame.js.fail(error.IndexSizeError, "The charnum provided ({d}) is greater than or equal to the maximum bound ({d}).", .{ charnum, bound });
    }
    return frame.js.fail(error.IndexSizeError, "The charnum provided ({d}) is greater than the maximum bound ({d}).", .{ charnum, bound });
}

/// Where the UTF-16 unit `unit` of a fragment falls in its string: the start
/// of the code point it is in (`.floor`) or the end of it (`.ceil`).
fn byteOfUnit(str: []const u8, unit: u32, comptime mode: enum { floor, ceil }) usize {
    var iterator: std.unicode.Utf8Iterator = .{ .bytes = str, .i = 0 };
    var at: u32 = 0;
    while (true) {
        const byte = iterator.i;
        const codepoint = iterator.nextCodepoint() orelse return str.len;
        const units: u32 = if (codepoint >= 0x10000) 2 else 1;
        if (at == unit) return byte;
        if (unit < at + units) return if (mode == .floor) byte else iterator.i;
        at += units;
    }
}

/// Blink's FragmentItem::LocalRect along the baseline for units lo to hi of
/// a fragment, in the scaled font: the item's whole advance when the range
/// is all of it, else the range's ends, the start moved to its cluster's
/// start and the end to its cluster's end, rounded out to LayoutUnits.
fn scaledSpan(f: *const Fragment, lo: u32, hi: u32) struct { start: f64, end: f64 } {
    if (lo == 0 and hi >= text_measure.utf16Length(f.str)) {
        return .{ .start = 0, .end = fonts.snap(f.run.width) };
    }
    const x0 = scaledX(f, byteOfUnit(f.str, lo, .floor), .cluster);
    const x1 = scaledX(f, byteOfUnit(f.str, hi, .ceil), .start);
    const start = @floor(x0 * 64 + 1e-3) / 64;
    return .{ .start = start, .end = @max(start, @ceil(x1 * 64 - 1e-3) / 64) };
}

/// Where, in a fragment's scaled run, the character at `byte` starts:
/// `.cluster` gives the start of the cluster it's in, `.start` that of the
/// first cluster at or after it.
fn scaledX(f: *const Fragment, byte: usize, comptime mode: enum { cluster, start }) f64 {
    const run = &f.run;
    if (run.estimated or run.glyphs.items.len == 0) {
        const width = text_measure.width(f.str[0..byte], f.font_size);
        return if (f.scale == 1) width else width * f.scale;
    }
    var best: ?u32 = null;
    for (run.glyphs.items) |g| {
        switch (mode) {
            .cluster => if (g.byte <= byte and (best == null or g.byte > best.?)) {
                best = g.byte;
            },
            .start => if (g.byte >= byte and (best == null or g.byte < best.?)) {
                best = g.byte;
            },
        }
    }
    const b = best orelse return if (mode == .start) run.width else 0;
    var x = std.math.inf(f64);
    for (run.glyphs.items) |g| {
        if (g.byte == b) x = @min(x, g.x);
    }
    return x;
}

/// A character of the element: its fragment, and the UTF-16 units of the
/// code point it is in, counted from the fragment's start.
const Char = struct {
    frag: *const Fragment,
    /// The code point's first unit in the whole element.
    index: u32,
    lo: u32,
    hi: u32,
};

fn charAt(frags: []const Fragment, charnum: u32) ?Char {
    var unit: u32 = 0;
    for (frags) |*f| {
        var iterator: std.unicode.Utf8Iterator = .{ .bytes = f.str, .i = 0 };
        var local: u32 = 0;
        while (iterator.nextCodepoint()) |codepoint| {
            const units: u32 = if (codepoint >= 0x10000) 2 else 1;
            if (charnum < unit + local + units) {
                return .{ .frag = f, .index = unit + local, .lo = local, .hi = local + units };
            }
            local += units;
        }
        unit += local;
    }
    return null;
}

/// Blink's ScaledCharacterRectInContainer: the character's box in the
/// scaled font, its fragment's box cut to the character's advance.
fn scaledCharRect(self: *TextContent, frags: []const Fragment, char: Char, frame: *Frame) PathData.FloatRect {
    const f = char.frag;
    const origin = self.baselineOrigin(frags, frame);
    const x: f32 = @floatCast(origin.x + (f.offset - frags[0].offset));
    const y: f32 = @floatCast(origin.y);
    const ascent: f32 = @floatCast(f.run.ascent);
    const descent: f32 = @floatCast(f.run.descent);
    const span = scaledSpan(f, char.lo, char.hi);
    return .init(x * f.scale + @as(f32, @floatCast(span.start)), y * f.scale - ascent, @floatCast(span.end - span.start), ascent + descent);
}

/// The character at charnum of an element's rendered fragments, or an
/// IndexSizeError for a charnum past them: any, without a layout object.
fn charFor(frags: []const Fragment, charnum: u32, frame: *Frame) !Char {
    const units = unitCount(frags);
    if (charnum >= units) return boundError(charnum, units, frame);
    return charAt(frags, charnum) orelse boundError(charnum, units, frame);
}

/// The character's cell in user units: from its start along the baseline
/// to its end, over its fragment's font's ascent and descent. Per-glyph
/// positions, rotate, textLength and vertical or right-to-left text are not
/// modelled.
fn extentOf(self: *TextContent, frags: []const Fragment, char: Char, frame: *Frame) PathData.FloatRect {
    var rect = self.scaledCharRect(frags, char, frame);
    rect.scale(1 / char.frag.scale);
    return rect;
}

fn getExtentOfChar(self: *TextContent, charnum: u32, frame: *Frame) !*DOMRect {
    const frags = self.renderedFragments(frame);
    const char = try charFor(frags, charnum, frame);
    const r = self.extentOf(frags, char, frame);
    return DOMRect.create(.{ .x = r.x, .y = r.y, .width = r.width, .height = r.height }, frame._factory);
}

/// Where the character starts (`.start`) or ends (`.end`) on the baseline.
fn positionOfChar(self: *TextContent, charnum: u32, comptime edge: enum { start, end }, frame: *Frame) !*DOMPoint {
    const frags = self.renderedFragments(frame);
    const char = try charFor(frags, charnum, frame);
    const rect = self.scaledCharRect(frags, char, frame);
    const inverse = 1 / char.frag.scale;
    const x = (if (edge == .start) rect.x else rect.right()) * inverse;
    const y = (rect.y + @as(f32, @floatCast(char.frag.run.ascent))) * inverse;
    const point = try DOMPoint.create(x, y, 0, 1, frame.page);
    point._proto.restrict();
    return point;
}

fn getStartPositionOfChar(self: *TextContent, charnum: u32, frame: *Frame) !*DOMPoint {
    return self.positionOfChar(charnum, .start, frame);
}

fn getEndPositionOfChar(self: *TextContent, charnum: u32, frame: *Frame) !*DOMPoint {
    return self.positionOfChar(charnum, .end, frame);
}

/// Glyphs are never rotated: the rotate attribute is not modelled.
fn getRotationOfChar(self: *TextContent, charnum: u32, frame: *Frame) !f64 {
    _ = try charFor(self.renderedFragments(frame), charnum, frame);
    return 0;
}

/// The character at a point, as Blink's SvgTextQuery finds it: the first
/// fragment whose box in the scaled font holds the point, edges included,
/// then the glyph under the point's x along it, rounded to a LayoutUnit. A
/// point past a fragment's last glyph is past its last character. -1 off
/// every fragment.
fn getCharNumAtPosition(self: *TextContent, point_: ?DOMPointInit, frame: *Frame) i32 {
    const point = point_ orelse DOMPointInit{};
    if (!self.laidOut(frame)) return -1;
    const frags = self.fragments(frame);
    if (frags.len == 0) return -1;
    const origin = self.baselineOrigin(frags, frame);
    var before: u32 = 0;
    for (frags) |*f| {
        defer before += text_measure.utf16Length(f.str);
        const x: f32 = @floatCast(origin.x + (f.offset - frags[0].offset));
        const y: f32 = @floatCast(origin.y);
        const ascent: f32 = @floatCast(f.run.ascent);
        const descent: f32 = @floatCast(f.run.descent);
        const box: PathData.FloatRect = .init(x * f.scale, y * f.scale - ascent, @floatCast(fonts.snap(f.run.width)), ascent + descent);
        const px = @as(f32, @floatCast(point.x)) * f.scale;
        const py = @as(f32, @floatCast(point.y)) * f.scale;
        if (px < box.x or px > box.right() or py < box.y or py > box.bottom()) continue;

        // The point in the fragment's LayoutUnit box, which encloses its
        // unscaled one, scaled back up to the run.
        const left = @floor(@as(f64, box.x / f.scale) * 64) / 64;
        const inline_offset: f32 = @floatCast(@round(point.x * 64) / 64 - left);
        const along: f64 = inline_offset * f.scale;
        return @intCast(before + text_measure.utf16Length(f.str[0..byteAtX(f, along)]));
    }
    return -1;
}

/// The start of the cluster whose advance holds `x` in a fragment's scaled
/// run (ShapeResult::OffsetForPosition): the first, before the run, and the
/// end of the string, past it.
fn byteAtX(f: *const Fragment, x: f64) usize {
    if (x < 0) return 0;
    if (x >= f.run.width) return f.str.len;
    const run = &f.run;
    if (run.estimated or run.glyphs.items.len == 0) {
        var iterator: std.unicode.Utf8Iterator = .{ .bytes = f.str, .i = 0 };
        var last: usize = 0;
        while (true) {
            const at = iterator.i;
            if (iterator.nextCodepoint() == null or scaledX(f, at, .cluster) > x) break;
            last = at;
        }
        return last;
    }
    var best: u32 = 0;
    for (run.glyphs.items) |g| {
        if (g.x <= x and g.byte > best) best = g.byte;
    }
    return best;
}

/// Selects the characters charnum to charnum + nchars, cut to the text's
/// end. Characters count as UTF-16 code units of the rendered text, which
/// map back to the Text nodes they came from.
fn selectSubString(self: *TextContent, charnum: u32, nchars: u32, frame: *Frame) !void {
    const frags = self.renderedFragments(frame);
    const units = unitCount(frags);
    if (charnum >= units) return boundError(charnum, units, frame);
    const first = charAt(frags, charnum) orelse return;
    const end = charnum +| @min(nchars, units - charnum);
    const start = domPosition(first.frag, byteOfUnit(first.frag.str, first.lo, .floor), .start);
    const finish = if (charAt(frags, end)) |last|
        domPosition(last.frag, byteOfUnit(last.frag.str, last.lo, .floor), .start)
    else
        domPosition(&frags[frags.len - 1], frags[frags.len - 1].str.len, .end);
    const document = self.asNode().ownerDocument(frame) orelse return;
    try document._selection.setBaseAndExtent(start.node, start.offset, finish.node, finish.offset, frame);
}

/// The DOM position, in its Text node, of the rendered byte `byte` of a
/// fragment: where that byte came from, or for `.end` just past the byte
/// before it.
fn domPosition(f: *const Fragment, byte: usize, comptime edge: enum { start, end }) struct { node: *Node, offset: u32 } {
    const data = f.node.is(Node.CData.Text).?.asCData()._data.str();
    const source: usize = switch (edge) {
        .start => if (byte < f.source.len) f.source[byte] else data.len,
        .end => if (byte == 0) f.source[0] else f.source[byte - 1] + 1,
    };
    return .{ .node = f.node, .offset = text_measure.utf16Length(data[0..source]) };
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(TextContent);

    pub const Meta = struct {
        pub const name = "SVGTextContentElement";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const textLength = bridge.accessor(TextContent.getTextLength, null, .{});
    pub const lengthAdjust = bridge.accessor(TextContent.getLengthAdjust, null, .{});
    pub const LENGTHADJUST_UNKNOWN = bridge.property(0, .{ .template = true });
    pub const LENGTHADJUST_SPACING = bridge.property(1, .{ .template = true });
    pub const LENGTHADJUST_SPACINGANDGLYPHS = bridge.property(2, .{ .template = true });
    pub const getComputedTextLength = bridge.function(TextContent.getComputedTextLength, .{});
    pub const getNumberOfChars = bridge.function(TextContent.getNumberOfChars, .{});
    pub const getSubStringLength = bridge.function(TextContent.getSubStringLength, .{});
    pub const getStartPositionOfChar = bridge.function(TextContent.getStartPositionOfChar, .{});
    pub const getEndPositionOfChar = bridge.function(TextContent.getEndPositionOfChar, .{});
    pub const getExtentOfChar = bridge.function(TextContent.getExtentOfChar, .{});
    pub const getRotationOfChar = bridge.function(TextContent.getRotationOfChar, .{});
    pub const getCharNumAtPosition = bridge.function(TextContent.getCharNumAtPosition, .{ .length = 0 });
    pub const selectSubString = bridge.function(TextContent.selectSubString, .{});
};
