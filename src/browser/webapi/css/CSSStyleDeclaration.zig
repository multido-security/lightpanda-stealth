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

const js = @import("../../js/js.zig");
const Frame = @import("../../Frame.zig");
const color = @import("../../color.zig");
const CssParser = @import("../../css/Parser.zig");
const CSSRule = @import("CSSRule.zig");
const properties = @import("../../css/properties.zig");
const shorthands = @import("../../css/shorthands.zig");
const keywords = @import("../../css/keywords.zig");
const canonical = @import("../../css/canonical.zig");
const font_family = @import("../../css/font_family.zig");
const cssom_names = @import("../../css/cssom_names.zig");
const CSSStyleProperties = @import("CSSStyleProperties.zig");
const computed = @import("../../css/computed.zig");
const computed_shorthands = @import("../../css/computed_shorthands.zig");
const StyleManager = @import("../../StyleManager.zig");

const Element = @import("../Element.zig");
const Node = @import("../Node.zig");
const ShadowRoot = @import("../ShadowRoot.zig");
const DOMMatrixReadOnly = @import("../DOMMatrixReadOnly.zig");

const String = lp.String;
const Allocator = std.mem.Allocator;
const Shorthand = shorthands.Shorthand;

const CSSStyleDeclaration = @This();

_element: ?*Element = null,
_properties: std.DoublyLinkedList = .{},
_is_computed: bool = false,
_syncing: bool = false,
// A computed style's custom properties, and the page versions they're of.
_customs: []const []const u8 = &.{},
_customs_key: ?[3]usize = null,

// Parse the element's existing style attribute into _properties so that
// subsequent JS reads and writes see all CSS properties, not just newly
// added ones.  Computed styles have no inline attribute to parse.
pub fn parseInlineStyle(self: *CSSStyleDeclaration, frame: *Frame) !void {
    if (self._is_computed) {
        return;
    }
    const el = self._element orelse return;
    const attr_value = el.getAttributeInterned("style") orelse return;
    try self.applyDeclarations(CssParser.parseDeclarationsList(attr_value), frame);
}

fn applyDeclarations(self: *CSSStyleDeclaration, declarations: CssParser.DeclarationsIterator, frame: *Frame) !void {
    var it = declarations;
    while (it.next()) |declaration| {
        try self.applyParsedDeclaration(declaration, frame);
    }
}

pub fn length(self: *const CSSStyleDeclaration) u32 {
    return @intCast(self._properties.len());
}

pub fn item(self: *const CSSStyleDeclaration, index: u32) []const u8 {
    var i: u32 = 0;
    var node = self._properties.first;
    while (node) |n| {
        if (i == index) {
            const prop = Property.fromNodeLink(n);
            return prop._name.str();
        }
        i += 1;
        node = n.next;
    }
    return "";
}

pub fn getPropertyValue(self: *const CSSStyleDeclaration, property_name: []const u8, frame: *Frame) []const u8 {
    const normalized = normalizePropertyName(frame.local_arena, property_name);
    const wrapped = String.wrap(normalized);
    const value = self.propertyValue(normalized, wrapped, frame);

    if (legacyBreakOf(property_name)) |legacy| {
        return legacy.fromModern(value, self._is_computed);
    }

    if (self._is_computed == false) {
        return value;
    }

    if (wrapped.eql(comptime .wrap("transform"))) {
        // The resolved transform is always a matrix: animation libraries
        // (popmotion) regex it as matrix()/matrix3d() and crash on anything
        // else.
        return resolvedTransform(value, frame);
    }

    if (comptime lp.build_config.api_trace) {
        if (std.mem.eql(u8, normalized, "font-family")) self.traceAncestors(value);
    }

    if (isColorProperty(normalized)) {
        const resolved = computedColor(value, frame);
        if (comptime lp.build_config.api_trace) self.traceColor("API-CS", normalized, resolved, frame);
        return resolved;
    }

    return value;
}

/// -Dapi_trace: a computed font-family read, with the element's ancestors, to
/// rebuild a cascade test outside Cloudflare.
fn traceAncestors(self: *const CSSStyleDeclaration, value: []const u8) void {
    var el = self._element orelse return;
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    while (true) {
        w.print("{s}#{s}.{s} < ", .{ el.getTagNameLower(), el.getId() orelse "", el.getClassName() orelse "" }) catch break;
        el = el.asNode().parentElement() orelse break;
    }
    std.debug.print("API-FF {s}= {s}\n", .{ w.buffered(), value });
}

/// -Dapi_trace: each color a script reads from a computed style or writes to
/// an inline one, every time, with the element it is of.
// Inline style writes on SVG elements, with the start of their text: what the
// challenge's SVG text test sets on each <text>.
fn traceSvgStyle(self: *const CSSStyleDeclaration, property: []const u8, value: []const u8) void {
    const el = self._element orelse return;
    if (el._namespace != .svg) return;
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    @constCast(el).asNode().getTextContent(&w) catch {};
    const text = w.buffered();
    std.debug.print("API-STYLE {s} {s} = {s} | text={s}\n", .{ el.getTagNameLower(), property, value, text[0..@min(text.len, 16)] });
}

fn traceColor(self: *const CSSStyleDeclaration, comptime label: []const u8, property: []const u8, value: []const u8, frame: *Frame) void {
    const el = self._element orelse return;
    // Which document the element is in: a frame's current one, or one with
    // no frame, and what the frame's iframe loads.
    const doc = el.asConstNode().getDocument(frame);
    var url: []const u8 = "-";
    var current = false;
    var src: []const u8 = "-";
    var srcdoc = false;
    if (doc._frame) |owner| {
        url = owner.url;
        current = owner.document == doc;
        if (owner.iframe) |iframe| {
            src = iframe.srcAttribute();
            srcdoc = iframe.hasSrcdoc();
        }
    }
    // The span's ancestors, across shadow roots, and what its tree ends in.
    var chain_buf: [512]u8 = undefined;
    var chain: std.Io.Writer = .fixed(&chain_buf);
    var node: ?*Node = @constCast(el).asNode().parentNode();
    var depth: usize = 0;
    while (node) |n| : (depth += 1) {
        if (depth > 12) break;
        if (n.is(Element)) |e| {
            const id: []const u8 = e.getId() orelse "";
            const class: []const u8 = e.getClassName() orelse "";
            chain.print("<{s}#{s}.{s}", .{ e.getTagNameLower(), id[0..@min(id.len, 8)], class[0..@min(class.len, 8)] }) catch break;
            node = n.parentNode();
        } else if (n.is(ShadowRoot)) |sr| {
            chain.print("<#shadow({s})", .{@tagName(sr._mode)}) catch break;
            node = sr.getHost().asNode();
        } else {
            chain.print("<{s}", .{@tagName(n._type)}) catch break;
            break;
        }
    }
    std.debug.print(label ++ " {s}.{s} {s} = {s} | frame={s} current={} src={s} srcdoc={} connected={} chain={s}\n", .{
        el.getTagNameLower(), el.getClassName() orelse "", property, value, url, current, src[0..@min(src.len, 80)], srcdoc, el.asConstNode().isConnected(), chain.buffered(),
    });
}

fn computedColor(value: []const u8, frame: *Frame) []const u8 {
    const parsed = switch (color.parse(value)) {
        .value => |v| v,
        .invalid, .unsupported => return value,
    };
    var buf = std.Io.Writer.Allocating.init(frame.local_arena);
    parsed.writeComputed(&buf.writer) catch return value;
    return buf.written();
}

fn propertyValue(self: *const CSSStyleDeclaration, normalized: []const u8, wrapped: String, frame: *Frame) []const u8 {
    if (!self._is_computed) {
        return self.declaredValue(wrapped, frame) orelse "";
    }
    const element = self._element orelse return initialValue(wrapped);
    const owner = computingFrame(element, frame) orelse {
        if (comptime lp.build_config.api_trace) {
            if (isColorProperty(normalized)) self.traceColor("API-CS", normalized, "<no frame>", frame);
        }
        return "";
    };
    // Chrome computes no style outside the flat tree, though such a style
    // still lists every property: an unslotted child of a shadow host, its
    // subtree, a shadow tree inside it.
    if (!element.asNode().isInFlatTree(owner)) {
        if (comptime lp.build_config.api_trace) {
            if (isColorProperty(normalized)) self.traceColor("API-CS", normalized, "<outside flat tree>", frame);
        }
        return "";
    }
    const style_manager = &owner._style_manager;

    // What aria tree builders (Playwright ariaSnapshot) consult on every
    // element, innerText applies and offsetParent consults, as the groups
    // the layout uses resolve them.
    if (wrapped.eql(comptime .wrap("display"))) {
        if (style_manager.hasDisplayNone(element)) {
            return "none";
        }
        if (style_manager.hasDisplayContents(element)) {
            return "contents";
        }
    } else if (wrapped.eql(comptime .wrap("visibility"))) {
        if (style_manager.hasVisibilityHiddenInherited(element)) {
            return "hidden";
        }
    } else if (wrapped.eqlSlice("pointer-events")) {
        if (style_manager.hasPointerEventsNone(element)) {
            return "none";
        }
    } else if (wrapped.eqlSlice("text-transform")) {
        // Inherited: the nearest declaration up the tree wins.
        return style_manager.textTransform(element).keyword();
    } else if (wrapped.eqlSlice("position")) {
        return style_manager.position(element).keyword();
    } else if (wrapped.eqlSlice("white-space")) {
        return style_manager.whiteSpaceKeyword(element);
    } else if (wrapped.eqlSlice("white-space-collapse")) {
        const ws = style_manager.whiteSpace(element);
        return if (!ws.collapse) "preserve" else if (ws.newlines) "preserve-breaks" else "collapse";
    } else if (wrapped.eqlSlice("text-wrap-mode")) {
        return if (style_manager.whiteSpace(element).wrap) "wrap" else "nowrap";
    }

    if (isCustomProperty(normalized)) {
        return style_manager.customPropertyValue(element, wrapped) orelse "";
    }

    // -webkit-flex reads flex, ...
    const name = computed_shorthands.alias(normalized) orelse normalized;

    // Width and height resolve to the laid out box's.
    const physical = computed.physical(name);
    if (std.mem.eql(u8, physical, "width")) {
        return resolvedDimension(element, .width, frame);
    }
    if (std.mem.eql(u8, physical, "height")) {
        return resolvedDimension(element, .height, frame);
    }

    if (computed_shorthands.find(name)) |spec| {
        return self.shorthandFromLonghands(style_manager, element, name, spec, frame);
    }
    if (shorthands.find(name)) |shorthand| {
        return resolvedShorthand(style_manager, element, shorthand, owner);
    }
    if (computed.cascade_shorthands.get(name)) |longhands| {
        return resolvedCascadeShorthand(style_manager, element, name, longhands, owner);
    }
    if (std.mem.eql(u8, physical, "display")) {
        return computedDisplay(style_manager, element, owner);
    }
    if (std.mem.eql(u8, physical, "transform-origin") or std.mem.eql(u8, physical, "perspective-origin")) {
        return resolvedOrigin(style_manager, element, physical, frame);
    }
    if (std.mem.eql(u8, physical, "background-position-x")) {
        return backgroundPositionAxis(style_manager, element, .x, frame);
    }
    if (std.mem.eql(u8, physical, "background-position-y")) {
        return backgroundPositionAxis(style_manager, element, .y, frame);
    }
    return resolvedLonghand(style_manager, element, physical, owner);
}

/// A shorthand Chrome writes from its longhands' resolved values, unless it
/// was declared whole (kept as one value, when we don't expand it).
fn shorthandFromLonghands(self: *const CSSStyleDeclaration, style_manager: *StyleManager, element: *Element, name: []const u8, spec: computed_shorthands.Spec, frame: *Frame) []const u8 {
    if (shorthands.find(name) == null) {
        const declared = style_manager.computedValue(element, name);
        if (declared.len > 0) {
            return declared;
        }
    }
    var values: [computed_shorthands.max_longhands][]const u8 = undefined;
    for (spec.longhands, 0..) |longhand, i| {
        values[i] = self.getPropertyValue(longhand, frame);
    }
    return computed_shorthands.serialize(frame.local_arena, spec, values[0..spec.longhands.len]) catch "";
}

/// transform-origin and perspective-origin in px of the border box, which is
/// empty for an inline box; as computed for an element with no box.
fn resolvedOrigin(style_manager: *StyleManager, element: *Element, name: []const u8, frame: *Frame) []const u8 {
    const value = style_manager.computedValue(element, name);
    const lo = element.laidOut(frame) orelse return value;
    const b = lo.box;
    const inline_box = b.kind == .inline_box or b.kind == .text or b.kind == .br;
    const w: f64 = if (inline_box) 0 else @max(0, b.w);
    const h: f64 = if (inline_box) 0 else @max(0, b.h);
    return (computed_shorthands.resolveOrigin(frame.local_arena, value, w, h) catch null) orelse value;
}

/// background-position-x / -y: as declared, or from background-position;
/// one item per background-image layer.
fn backgroundPositionAxis(style_manager: *StyleManager, element: *Element, axis: computed_shorthands.Axis, frame: *Frame) []const u8 {
    const layers = std.mem.count(u8, style_manager.computedValue(element, "background-image"), ", ") + 1;
    const declared = style_manager.computedValue(element, if (axis == .x) "background-position-x" else "background-position-y");
    if (declared.len > 0) {
        var items = std.mem.splitSequence(u8, declared, ", ");
        var end: usize = 0;
        var n: usize = 0;
        while (items.next()) |part| : (n += 1) {
            if (n == layers) break;
            end = @intFromPtr(part.ptr) - @intFromPtr(declared.ptr) + part.len;
        }
        return declared[0..end];
    }
    const position = style_manager.computedValue(element, "background-position");
    return computed_shorthands.backgroundPositionAxis(frame.local_arena, position, axis, layers) catch "";
}

// The root, an out-of-flow or floated box and a flex or grid item are
// blockified: an inline-level display computes to its block-level twin.
fn computedDisplay(style_manager: *StyleManager, element: *Element, frame: *Frame) []const u8 {
    const value = style_manager.computedValue(element, "display");
    const blockified = blk: {
        if (element.asNode().parentNode()) |parent| {
            if (parent._type == .document) break :blk true;
        }
        const position = style_manager.position(element);
        if (position == .absolute or position == .fixed) break :blk true;
        if (!std.mem.eql(u8, style_manager.computedValue(element, "float"), "none")) break :blk true;
        const parent = element.asNode().flatTreeParentElement(frame) orelse break :blk false;
        const parent_display = style_manager.computedValue(parent, "display");
        inline for (.{ "flex", "inline-flex", "grid", "inline-grid" }) |d| {
            if (std.mem.eql(u8, parent_display, d)) break :blk true;
        }
        break :blk false;
    };
    if (!blockified) {
        return value;
    }
    const map: std.StaticStringMap([]const u8) = .initComptime(.{
        .{ "inline", "block" },
        .{ "inline-block", "block" },
        .{ "contents", "block" },
        .{ "run-in", "block" },
        .{ "inline-flex", "flex" },
        .{ "inline-grid", "grid" },
        .{ "inline-table", "table" },
        .{ "table-row-group", "block" },
        .{ "table-column", "block" },
        .{ "table-column-group", "block" },
        .{ "table-header-group", "block" },
        .{ "table-footer-group", "block" },
        .{ "table-row", "block" },
        .{ "table-cell", "block" },
        .{ "table-caption", "block" },
        .{ "ruby", "block" },
    });
    return map.get(value) orelse value;
}

/// The resolved value getComputedStyle reports: the computed value, with
/// the used one where Chrome gives it (offsets of a relative box, margins
/// and paddings against the containing block, line-height in px).
fn resolvedLonghand(style_manager: *StyleManager, element: *Element, name: []const u8, frame: *Frame) []const u8 {
    const value = style_manager.computedValue(element, name);
    if (std.mem.eql(u8, name, "line-height")) {
        if (shorthands.parseDimension(value)) |dim| {
            if (dim.unit.len == 0) {
                return printPx(frame, dim.value * style_manager.computedFontSize(element));
            }
        }
        return value;
    }
    if (offsetOpposite(name)) |opposite| {
        if (style_manager.position(element) != .relative) {
            return value;
        }
        // A relative box moves by top and left; bottom and right follow them
        const leads = std.mem.eql(u8, name, "top") or std.mem.eql(u8, name, "left");
        const other = style_manager.computedValue(element, opposite);
        if (leads) {
            if (!std.mem.eql(u8, value, "auto")) return value;
            if (std.mem.eql(u8, other, "auto")) return "0px";
            return negateLength(frame, other);
        }
        if (!std.mem.eql(u8, other, "auto")) return negateLength(frame, other);
        if (std.mem.eql(u8, value, "auto")) return "0px";
        return value;
    }
    const is_margin = std.mem.startsWith(u8, name, "margin-");
    if (is_margin or std.mem.startsWith(u8, name, "padding-")) {
        if (std.mem.endsWith(u8, value, "%")) {
            const percent = std.fmt.parseFloat(f64, value[0 .. value.len - 1]) catch return value;
            return printPx(frame, percent / 100 * containingWidth(style_manager, element, frame));
        }
        if (is_margin and std.mem.eql(u8, value, "auto")) {
            return printPx(frame, usedAutoMargin(style_manager, element, name, frame));
        }
    }
    if (std.mem.startsWith(u8, name, "corner-") and std.mem.endsWith(u8, name, "-shape")) {
        return computed_shorthands.cornerShape(value);
    }
    return value;
}

fn offsetOpposite(name: []const u8) ?[]const u8 {
    const map: std.StaticStringMap([]const u8) = .initComptime(.{
        .{ "top", "bottom" },
        .{ "bottom", "top" },
        .{ "left", "right" },
        .{ "right", "left" },
    });
    return map.get(name);
}

fn negateLength(frame: *Frame, value: []const u8) []const u8 {
    const dim = shorthands.parseDimension(value) orelse return value;
    var buf = std.Io.Writer.Allocating.init(frame.local_arena);
    writeCssNumber(&buf.writer, -dim.value) catch return value;
    buf.writer.writeAll(dim.unit) catch return value;
    return buf.written();
}

fn printPx(frame: *Frame, px: f64) []const u8 {
    var buf = std.Io.Writer.Allocating.init(frame.local_arena);
    writeCssNumber(&buf.writer, px) catch return "0px";
    buf.writer.writeAll("px") catch return "0px";
    return buf.written();
}

fn containingWidth(style_manager: *StyleManager, element: *Element, frame: *Frame) f64 {
    const block = style_manager.containingBlock(element) orelse return @floatFromInt(frame.page.getViewport().width);
    return block.boxAxis(frame, .width);
}

// An auto margin as the synthetic layout uses it: a block's horizontal auto
// margins share what its width leaves of the containing block.
fn usedAutoMargin(style_manager: *StyleManager, element: *Element, name: []const u8, frame: *Frame) f64 {
    const horizontal = std.mem.eql(u8, name, "margin-left") or std.mem.eql(u8, name, "margin-right");
    if (!horizontal or !style_manager.isBlockLevel(element) or !element.isVisible(frame)) {
        return 0;
    }
    const other_name = if (std.mem.eql(u8, name, "margin-left")) "margin-right" else "margin-left";
    const other = style_manager.computedValue(element, other_name);
    const free = containingWidth(style_manager, element, frame) - element.boxAxis(frame, .width);
    if (std.mem.eql(u8, other, "auto")) {
        return @max(0, free / 2);
    }
    const other_px = blk: {
        const dim = shorthands.parseDimension(other) orelse break :blk 0;
        break :blk if (std.mem.eql(u8, dim.unit, "px")) dim.value else 0;
    };
    return @max(0, free - other_px);
}

// background, font, transition, animation
fn resolvedCascadeShorthand(style_manager: *StyleManager, element: *Element, name: []const u8, longhands: []const []const u8, frame: *Frame) []const u8 {
    if (std.mem.eql(u8, name, "background")) {
        // What Chrome gives for a single layer of nothing but a color and an
        // image; the other longhands aren't computed
        const image = style_manager.computedValue(element, "background-image");
        const repeat = style_manager.computedValue(element, "background-repeat");
        if (std.mem.findScalar(u8, repeat, ',') != null) {
            return "";
        }
        const background_color = computedColor(resolvedLonghand(style_manager, element, "background-color", frame), frame);
        return frame.local_arena.print("{s} {s} {s} scroll 0% 0% / auto padding-box border-box", .{ background_color, image, repeat }) catch "";
    }
    var values: [8][]const u8 = undefined;
    for (longhands, 0..) |longhand, i| {
        values[i] = resolvedLonghand(style_manager, element, longhand, frame);
    }
    return computed.serializeCascadeShorthand(frame.local_arena, name, values[0..longhands.len]) catch "";
}

/// A shorthand from its longhands' resolved values; "" when they have no
/// shorthand form (border with sides that differ).
fn resolvedShorthand(style_manager: *StyleManager, element: *Element, shorthand: *const Shorthand, frame: *Frame) []const u8 {
    var values: [shorthands.MAX_LONGHANDS][]const u8 = undefined;
    for (shorthand.longhands, 0..) |longhand, i| {
        const physical = computed.physical(longhand);
        values[i] = if (isColorProperty(physical))
            computedColor(resolvedLonghand(style_manager, element, physical, frame), frame)
        else
            resolvedLonghand(style_manager, element, physical, frame);
    }
    var buf = std.Io.Writer.Allocating.init(frame.local_arena);
    const ok = shorthands.serialize(shorthand, values[0..shorthand.longhands.len], .computed, &buf.writer) catch return "";
    return if (ok) buf.written() else "";
}

/// The value of a declared property, or null when it isn't declared. The
/// block stores only longhands: a shorthand reads as its longhands when they
/// are all present with the same priority and have a shorthand form, the way
/// the CSSOM serializes a shorthand.
pub fn declaredValue(self: *const CSSStyleDeclaration, name: String, frame: *Frame) ?[]const u8 {
    if (shorthands.find(name.str())) |shorthand| {
        var buf = std.Io.Writer.Allocating.init(frame.local_arena);
        const ok = self.serializeShorthand(shorthand, &buf.writer) catch return null;
        return if (ok) buf.written() else null;
    }
    const prop = self.findProperty(name) orelse return null;
    return prop.valueText();
}

/// The shorthand's value from the longhands declared here; false, with
/// nothing written, when they don't make one.
fn serializeShorthand(self: *const CSSStyleDeclaration, shorthand: *const Shorthand, writer: *std.Io.Writer) !bool {
    var declared: [shorthands.MAX_LONGHANDS]?shorthands.Declared = undefined;
    for (shorthand.longhands, 0..) |longhand, i| {
        const prop = self.findProperty(.wrap(longhand)) orelse return false;
        declared[i] = .{ .value = prop._value.str(), .important = prop._important, .pending = prop._pending };
    }
    return shorthands.serializeDeclared(shorthand, declared[0..shorthand.longhands.len], writer);
}

/// Whether every longhand of the shorthand is declared !important.
fn shorthandImportant(self: *const CSSStyleDeclaration, shorthand: *const Shorthand) bool {
    for (shorthand.longhands) |longhand| {
        const prop = self.findProperty(.wrap(longhand)) orelse return false;
        if (!prop._important) return false;
    }
    return true;
}

// "none", or the transform list collapsed into one matrix() / matrix3d(),
// like Chrome. A value that doesn't parse resolves to "none", as an invalid
// declaration never applies.
fn resolvedTransform(value: []const u8, frame: *Frame) []const u8 {
    var m = DOMMatrixReadOnly.identity();
    var is_2d = true;
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "none")) {
        return "none";
    }
    DOMMatrixReadOnly.parseTransformList(trimmed, &m, &is_2d) catch return "none";

    var buf = std.Io.Writer.Allocating.init(frame.local_arena);
    const writer = &buf.writer;
    const components: []const usize = if (is_2d) &.{ 0, 1, 4, 5, 12, 13 } else &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    writer.writeAll(if (is_2d) "matrix(" else "matrix3d(") catch return "none";
    for (components, 0..) |c, i| {
        if (i > 0) writer.writeAll(", ") catch return "none";
        // Chrome takes the sine and cosine of a multiple of 90deg exactly:
        // rotate(90deg) is matrix(0, 1, -1, 0, 0, 0)
        const v = if (@abs(m[c]) < 1e-15) 0 else m[c];
        writeCssNumber(writer, v) catch return "none";
    }
    writer.writeByte(')') catch return "none";
    return buf.written();
}

// Six significant digits with trailing zeros dropped, as Chrome serializes
// computed numbers (JS toPrecision(6), trimmed): 0.707107, 6.12323e-17.
const writeCssNumber = shorthands.writeNumber;

/// The resolved width or height: the used size of the box (its border box
/// under box-sizing: border-box), "auto" for an inline box, and the
/// computed value for an element without a box.
fn resolvedDimension(element: *Element, dimension: enum { width, height }, frame: *Frame) []const u8 {
    const lo = element.laidOut(frame) orelse {
        const owner = element.ownerFrame(frame) orelse return "auto";
        const name = if (dimension == .width) "width" else "height";
        return owner._style_manager.computedValue(element, name);
    };
    const b = lo.box;
    if (b.kind == .inline_box or b.kind == .text or b.kind == .br) return "auto";
    const value = switch (dimension) {
        .width => if (b.style.border_box) b.w else b.w - b.horizontalEdges(),
        .height => if (b.style.border_box) b.h else b.h - b.verticalEdges(),
    };
    var buf = std.Io.Writer.Allocating.init(frame.local_arena);
    writeCssNumber(&buf.writer, @max(0, value)) catch return "auto";
    buf.writer.writeAll("px") catch return "auto";
    return buf.written();
}

pub fn getPropertyPriority(self: *const CSSStyleDeclaration, property_name: []const u8, frame: *Frame) []const u8 {
    const normalized = normalizePropertyName(frame.local_arena, property_name);
    return if (self.declaredImportant(.wrap(normalized))) "important" else "";
}

/// Whether a declared property is !important; false when it isn't declared.
/// A shorthand is when all its longhands are.
pub fn declaredImportant(self: *const CSSStyleDeclaration, name: String) bool {
    if (shorthands.find(name.str())) |shorthand| {
        return self.shorthandImportant(shorthand);
    }
    const prop = self.findProperty(name) orelse return false;
    return prop._important;
}

pub fn setProperty(self: *CSSStyleDeclaration, property_name: []const u8, value: []const u8, priority_: ?[]const u8, frame: *Frame) !void {
    if (self._is_computed) {
        return readOnly(property_name, frame);
    }
    if (comptime lp.build_config.api_trace) {
        self.traceSvgStyle(property_name, value);
        if (std.mem.indexOf(u8, property_name, "olor") != null) {
            self.traceColor("API-SET", property_name, value, frame);
            // what the script does with it: each call, for a while
            if (value.len > 0) @import("../../js/Caller.zig").api_trace_burst.store(12, .monotonic);
        }
    }

    // Validate priority
    const priority = priority_ orelse "";
    const important = if (priority.len > 0) blk: {
        if (!std.ascii.eqlIgnoreCase(priority, "important")) {
            return;
        }
        break :blk true;
    } else false;

    if (try self.setPropertyImpl(property_name, value, important, .set, frame)) {
        try self.syncStyleAttribute(frame);
    }
}

/// Apply one declaration parsed from a `style=` block. Unlike the imperative
/// setProperty path, within a single declaration block a normal declaration must
/// not override an earlier !important one (CSS cascade precedence), and a
/// repeated property moves to where it was last declared.
fn applyParsedDeclaration(self: *CSSStyleDeclaration, declaration: CssParser.Declaration, frame: *Frame) !void {
    _ = try self.setPropertyImpl(declaration.name, declaration.value, declaration.important, .parse, frame);
}

// How a declaration lands in the block: setProperty updates a property where
// it is; a parsed block moves it to the end, and a normal declaration there
// doesn't replace an !important one.
const SetMode = enum { set, parse };

fn initOwnedString(allocator: Allocator, value: []const u8) !String {
    if (value.len <= 12) return String.wrap(value);
    if (value.len >= std.math.maxInt(i32)) return error.StringTooLarge;
    return String.wrap(try allocator.dupe(u8, value));
}

fn setPropertyImpl(self: *CSSStyleDeclaration, property_name: []const u8, value: []const u8, important: bool, mode: SetMode, frame: *Frame) !bool {
    if (value.len == 0) {
        return (try self.removePropertyImpl(property_name, frame)) != null;
    }
    // A script's value is a value alone: "150px !important" is invalid there,
    // unlike in a declaration block, where the parser takes the priority off.
    if (mode == .set and valueHasBang(value, isCustomProperty(property_name))) {
        return false;
    }

    const normalized = normalizePropertyName(frame.local_arena, property_name);
    const opts: shorthands.Options = .{ .quirks = self.inQuirksMode(frame) };

    // page-break-after: always sets break-after: page
    if (legacyBreakOf(property_name)) |legacy| {
        if (!shorthands.usesSubstitution(value) and shorthands.cssWideKeyword(std.mem.trim(u8, value, &std.ascii.whitespace)) == null) {
            const modern = legacy.toModern(value) orelse return false;
            return self.setPropertyImpl(normalized, modern, important, mode, frame);
        }
    }

    // A shorthand sets its longhands; an invalid value sets none of them.
    if (shorthands.find(normalized)) |shorthand| {
        const expanded = try shorthands.expand(frame.local_arena, shorthand, value, opts) orelse return false;
        const pending: ?*const Shorthand = if (expanded.pending) shorthand else null;
        var changed = false;
        for (expanded.names, 0..) |longhand, i| {
            if (try self.setLonghand(longhand, expanded.values[i], important, pending, mode, frame)) {
                changed = true;
            }
        }
        return changed;
    }

    // A declaration of a property we don't know is dropped, as in Chrome.
    if (isCustomProperty(normalized) == false and properties.isKnown(normalized) == false) {
        return false;
    }
    // So is one of a keyword property with another keyword.
    if (!shorthands.usesSubstitution(value) and shorthands.cssWideKeyword(std.mem.trim(u8, value, &std.ascii.whitespace)) == null) {
        if (keywords.check(normalized, value) == false) {
            return false;
        }
    }

    // The value Chrome computes with, when serializing rounds it.
    var exact: ?[]const u8 = null;
    // Normalize the value for canonical serialization
    const normalized_value = blk: {
        if (std.mem.eql(u8, normalized, "font-family") and !shorthands.usesSubstitution(value)) {
            if (shorthands.cssWideKeyword(std.mem.trim(u8, value, &std.ascii.whitespace))) |kw| break :blk kw;
            break :blk (try font_family.serialize(frame.local_arena, value)) orelse return false;
        }
        if (isColorProperty(normalized)) {
            switch (color.parse(value)) {
                // An invalid value leaves the declaration as it was.
                .invalid => return false,
                .value => |parsed| {
                    var buf = std.Io.Writer.Allocating.init(frame.local_arena);
                    try parsed.writeSpecified(&buf.writer);
                    break :blk buf.written();
                },
                .unsupported => {},
            }
        }
        switch (try canonical.value(frame.local_arena, normalized, value)) {
            .invalid => return false,
            .value => |v| {
                if (std.mem.eql(u8, normalized, "transform")) {
                    if (try canonical.exactTransform(frame.local_arena, value)) |e| {
                        if (!std.mem.eql(u8, e, v)) exact = e;
                    }
                }
                break :blk v;
            },
            .unchecked => {},
        }
        switch (try shorthands.parseLonghand(frame.local_arena, normalized, value, opts)) {
            .invalid => return false,
            .value => |v| break :blk v,
            .unchecked => {},
        }
        const v = try normalizePropertyValue(frame.local_arena, normalized, value);
        if (isLengthProperty(normalized)) {
            if (try shorthands.canonicalLength(frame.local_arena, v)) |canonical_length| {
                break :blk canonical_length;
            }
        }
        break :blk v;
    };
    return self.setLonghandExact(normalized, normalized_value, exact, important, null, mode, frame);
}

// `name` (normalized) to its already normalized value. `pending`: the
// shorthand with var() that set it, whose text `value` then is.
fn setLonghand(self: *CSSStyleDeclaration, name: []const u8, value: []const u8, important: bool, pending: ?*const Shorthand, mode: SetMode, frame: *Frame) !bool {
    return self.setLonghandExact(name, value, null, important, pending, mode, frame);
}

// setLonghand, with the exact value `value` serializes (rounded) from.
fn setLonghandExact(self: *CSSStyleDeclaration, name: []const u8, value: []const u8, exact: ?[]const u8, important: bool, pending: ?*const Shorthand, mode: SetMode, frame: *Frame) !bool {
    if (self.findProperty(.wrap(name))) |existing| {
        if (mode == .parse) {
            if (existing._important and !important) {
                return false;
            }
            self._properties.remove(&existing._node);
            self._properties.append(&existing._node);
        }
        const same_exact = if (existing._exact) |e| (if (exact) |x| e.eql(.wrap(x)) else false) else exact == null;
        if (existing._value.eql(.wrap(value)) and same_exact and existing._important == important and existing._pending == pending) return mode == .parse;
        const allocator = frame._factory.storageAllocator();
        const new_value = try initOwnedString(allocator, value);
        const new_exact: ?String = if (exact) |x| try initOwnedString(allocator, x) else null;
        existing._value.deinit(allocator);
        if (existing._exact) |*e| e.deinit(allocator);
        existing._value = new_value;
        existing._exact = new_exact;
        existing._important = important;
        existing._pending = pending;
        return true;
    }

    // Create new property
    const prop = try frame._factory.create(Property{
        ._node = .{},
        ._name = try String.init(frame.page_arena, name, .{}),
        ._value = try initOwnedString(frame._factory.storageAllocator(), value),
        ._exact = if (exact) |x| try initOwnedString(frame._factory.storageAllocator(), x) else null,
        ._important = important,
        ._pending = pending,
    });
    self._properties.append(&prop._node);
    return true;
}

// A unitless length is px in a quirks-mode document's inline styles.
fn inQuirksMode(self: *const CSSStyleDeclaration, frame: *Frame) bool {
    const element = self._element orelse return false;
    const doc = element.asNode().ownerDocument(frame) orelse return false;
    return doc.isQuirksMode();
}

pub fn removeProperty(self: *CSSStyleDeclaration, property_name: []const u8, frame: *Frame) ![]const u8 {
    if (self._is_computed) {
        return readOnly(property_name, frame);
    }
    const result = (try self.removePropertyImpl(property_name, frame)) orelse return "";
    try self.syncStyleAttribute(frame);
    return result;
}

fn removePropertyImpl(self: *CSSStyleDeclaration, property_name: []const u8, frame: *Frame) !?[]const u8 {
    const normalized = normalizePropertyName(frame.local_arena, property_name);
    // Removing a shorthand removes its longhands. Chrome returns "" for it,
    // even when the longhands made a value.
    if (shorthands.find(normalized)) |shorthand| {
        var removed = false;
        for (shorthand.longhands) |longhand| {
            if (try self.removePropertyImpl(longhand, frame) != null) {
                removed = true;
            }
        }
        return if (removed) "" else null;
    }
    const prop = self.findProperty(.wrap(normalized)) orelse return null;

    // the value might not be on the heap (it could be inlined in the small string
    // optimization), so we need to dupe it.
    const old_value = try frame.call_arena.dupe(u8, prop.valueText());
    self._properties.remove(&prop._node);
    prop.deinitValues(frame._factory.storageAllocator());
    frame._factory.destroy(prop);
    return old_value;
}

// Serialize current properties back to the element's style attribute so that
// DOM serialization (outerHTML, getAttribute) reflects JS-modified styles.
fn syncStyleAttribute(self: *CSSStyleDeclaration, frame: *Frame) !void {
    const element = self._element orelse return;
    const css_text = try self.getCssText(frame);
    self._syncing = true;
    defer self._syncing = false;
    try element.setAttributeSafe(comptime .wrap("style"), .wrap(css_text), frame);
}

// The element's style attribute changed (null: removed)
pub fn styleAttributeChanged(self: *CSSStyleDeclaration, text: ?[]const u8, frame: *Frame) !void {
    if (self._syncing) {
        // this was us making the change internally, automatically in-sync
        return;
    }
    // ok, this change was from the outside, e.g. via setAttribute('style', ....)
    // we need to get this declaration back in sync
    self.clearProperties(frame);
    if (text) |t| {
        try self.applyDeclarations(CssParser.parseDeclarationsList(t), frame);
    }
}

fn clearProperties(self: *CSSStyleDeclaration, frame: *Frame) void {
    var node = self._properties.first;
    while (node) |n| {
        const next = n.next;
        const prop = Property.fromNodeLink(n);
        self._properties.remove(n);
        prop.deinitValues(frame._factory.storageAllocator());
        frame._factory.destroy(prop);
        node = next;
    }
}

fn getFloat(self: *const CSSStyleDeclaration, frame: *Frame) []const u8 {
    return self.getPropertyValue("float", frame);
}

fn setFloat(self: *CSSStyleDeclaration, value: js.Value, frame: *Frame) !void {
    if (self._is_computed) {
        return readOnly("float", frame);
    }
    // `[LegacyNullToEmptyString] CSSOMString`: null becomes "", undefined becomes "undefined".
    const str = if (value.isNull()) "" else try value.toZig([]const u8);
    if (try self.setPropertyImpl("float", str, false, .set, frame)) {
        try self.syncStyleAttribute(frame);
    }
}

fn getCssText(self: *const CSSStyleDeclaration, frame: *Frame) ![]const u8 {
    var buf = std.Io.Writer.Allocating.init(frame.local_arena);
    try self.format(&buf.writer);
    return buf.written();
}

pub fn setCssText(self: *CSSStyleDeclaration, text: []const u8, frame: *Frame) !void {
    if (self._is_computed) {
        return frame.js.fail(error.NoModificationAllowed, "These styles are computed, and therefore read-only.", .{});
    }
    if (comptime lp.build_config.api_trace) self.traceSvgStyle("cssText", text);
    try self.replaceDeclarations(CssParser.parseDeclarationsList(text), frame);
}

// A CSSStyleRule's style, from the rule's block in a stylesheet. Unlike
// cssText, the block may nest rules (CSS Nesting); its declarations are the
// ones around them.
pub fn replaceStyleBlock(self: *CSSStyleDeclaration, block: []const u8, frame: *Frame) !void {
    try self.replaceDeclarations(CssParser.parseStyleBlock(block), frame);
}

fn replaceDeclarations(self: *CSSStyleDeclaration, declarations: CssParser.DeclarationsIterator, frame: *Frame) !void {
    self.clearProperties(frame);

    try self.applyDeclarations(declarations, frame);
    try self.syncStyleAttribute(frame);
}

/// The block as cssText, the way Chrome serializes it: at each longhand not
/// yet written, the shorthand with the most longhands that they all make,
/// else the longhand itself. A shorthand is tried once.
pub fn format(self: *const CSSStyleDeclaration, writer: *std.Io.Writer) !void {
    var serialized: std.StaticBitSet(shorthands.longhand_count) = .empty;
    var tried: std.StaticBitSet(shorthands.all.len) = .empty;
    var first = true;
    var it = self.iterator();
    props: while (it.next()) |prop| {
        const name = prop._name.str();
        const index = shorthands.longhandIndex(name);
        if (index) |i| {
            if (serialized.isSet(i)) {
                continue;
            }
        }
        if (!first) {
            try writer.writeByte(' ');
        }
        first = false;
        candidates: for (shorthands.shorthandsOf(name)) |candidate| {
            if (tried.isSet(candidate)) {
                continue;
            }
            tried.set(candidate);
            const shorthand = &shorthands.all[candidate];
            for (shorthand.longhands) |longhand| {
                if (serialized.isSet(shorthands.longhandIndex(longhand).?)) {
                    continue :candidates;
                }
            }
            var buf: [512]u8 = undefined;
            var value_writer = std.Io.Writer.fixed(&buf);
            const ok = self.serializeShorthand(shorthand, &value_writer) catch |err| switch (err) {
                // Too long to try here: the longhands serialize on their own.
                error.WriteFailed => false,
            };
            if (!ok) {
                continue;
            }
            try writer.writeAll(shorthand.name);
            try writer.writeAll(": ");
            try writer.writeAll(value_writer.buffered());
            try formatDeclarationEnd(prop._important, writer);
            for (shorthand.longhands) |longhand| {
                serialized.set(shorthands.longhandIndex(longhand).?);
            }
            continue :props;
        }
        try prop.format(writer);
    }
}

/// Whether a property holds a value more exact than it serializes.
pub fn hasExactValues(self: *const CSSStyleDeclaration) bool {
    var it = self.iterator();
    while (it.next()) |property| {
        if (property._exact != null) return true;
    }
    return false;
}

/// Gives this declaration, a clone's parsed from the source's style
/// attribute, the source's exact values, which the attribute serializes
/// rounded: Blink copies an element's inline style whole when cloning it.
pub fn copyExactValues(self: *CSSStyleDeclaration, source: *const CSSStyleDeclaration, frame: *Frame) !void {
    const allocator = frame._factory.storageAllocator();
    var it = source.iterator();
    while (it.next()) |from| {
        const exact = from._exact orelse continue;
        const property = self.findProperty(from._name) orelse continue;
        if (!property._value.eql(from._value)) continue;
        const copy = try initOwnedString(allocator, exact.str());
        if (property._exact) |*old| old.deinit(allocator);
        property._exact = copy;
    }
}

pub fn iterator(self: *const CSSStyleDeclaration) Iterator {
    return .{ .node = self._properties.first };
}

pub const Iterator = struct {
    node: ?*std.DoublyLinkedList.Node,

    pub fn next(self: *Iterator) ?*Property {
        const node = self.node orelse return null;
        self.node = node.next;
        return Property.fromNodeLink(node);
    }
};

pub fn findProperty(self: *const CSSStyleDeclaration, name: String) ?*Property {
    var node = self._properties.first;
    while (node) |n| {
        const prop = Property.fromNodeLink(n);
        if (prop._name.eql(name)) {
            return prop;
        }
        node = n.next;
    }
    return null;
}

fn legacyBreakOf(name: []const u8) ?shorthands.LegacyBreak {
    var buf: [32]u8 = undefined;
    if (name.len > buf.len) return null;
    return shorthands.LegacyBreak.of(std.ascii.lowerString(&buf, name));
}

fn normalizePropertyName(allocator: Allocator, name: []const u8) []const u8 {
    if (isCustomProperty(name)) {
        // Custom properties are case-sensitive
        return name;
    }

    // Internal lookups (layout, CDP) pass lowercase names, often outside of a
    // JS call where nothing resets local_arena.
    const lower = if (Element.Attribute.needsLowerCasing(name)) std.ascii.allocLowerString(allocator, name) catch name else name;
    // Legacy names of a longhand set and read the longhand itself
    return shorthands.longhandAlias(lower) orelse lower;
}

fn isColorProperty(name: []const u8) bool {
    const color_properties: std.StaticStringMap(void) = .initComptime(.{
        .{ "background-color", {} },
        .{ "border-block-end-color", {} },
        .{ "border-block-start-color", {} },
        .{ "border-bottom-color", {} },
        .{ "border-inline-end-color", {} },
        .{ "border-inline-start-color", {} },
        .{ "border-left-color", {} },
        .{ "border-right-color", {} },
        .{ "border-top-color", {} },
        .{ "color", {} },
        .{ "column-rule-color", {} },
        .{ "row-rule-color", {} },
        .{ "-webkit-text-stroke-color", {} },
        .{ "flood-color", {} },
        .{ "lighting-color", {} },
        .{ "outline-color", {} },
        .{ "stop-color", {} },
        .{ "text-decoration-color", {} },
        .{ "text-emphasis-color", {} },
    });
    return color_properties.has(name);
}

/// Whether a value has a "!" delim token no property's grammar accepts: one
/// outside any block for a custom property (<declaration-value> excludes it),
/// and one anywhere for the rest. Strings, comments and unquoted url()s don't
/// count.
fn valueHasBang(value: []const u8, custom: bool) bool {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < value.len) : (i += 1) {
        const c = value[i];
        switch (c) {
            '"', '\'' => {
                i += 1;
                while (i < value.len and value[i] != c) : (i += 1) {
                    if (value[i] == '\\') i += 1;
                }
            },
            '\\' => i += 1,
            '/' => if (i + 1 < value.len and value[i + 1] == '*') {
                const end = std.mem.indexOfPos(u8, value, i + 2, "*/") orelse return false;
                i = end + 1;
            },
            '(' => {
                const ident_start = blk: {
                    var j = i;
                    while (j > 0 and (std.ascii.isAlphanumeric(value[j - 1]) or value[j - 1] == '-' or value[j - 1] == '_')) j -= 1;
                    break :blk j;
                };
                if (std.ascii.eqlIgnoreCase(value[ident_start..i], "url")) {
                    var j = i + 1;
                    while (j < value.len and std.ascii.isWhitespace(value[j])) j += 1;
                    if (j < value.len and value[j] != '"' and value[j] != '\'') {
                        i = std.mem.indexOfScalarPos(u8, value, j, ')') orelse return false;
                        continue;
                    }
                }
                depth += 1;
            },
            '[', '{' => depth += 1,
            ')', ']', '}' => depth -|= 1,
            '!' => if (depth == 0 or !custom) return true,
            else => {},
        }
    }
    return false;
}

fn isCustomProperty(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "--");
}

// Normalize CSS property values for canonical serialization
fn normalizePropertyValue(arena: Allocator, property_name: []const u8, raw_value: []const u8) ![]const u8 {
    const value = try normalizeLeadingZeros(arena, raw_value);

    // Per CSSOM spec, unitless zero in length properties should serialize as "0px"
    if (std.mem.eql(u8, value, "0") and isLengthProperty(property_name)) {
        return "0px";
    }

    // "first baseline" serializes canonically as "baseline" (first is the default)
    if (std.ascii.startsWithIgnoreCase(value, "first baseline")) {
        if (value.len == 14) {
            // Exact match "first baseline"
            return "baseline";
        }
        if (value.len > 14 and value[14] == ' ') {
            // "first baseline X" -> "baseline X"
            return try std.mem.concat(arena, u8, &.{ "baseline", value[14..] });
        }
    }

    // For 2-value shorthand properties, collapse "X X" to "X"
    if (isTwoValueShorthand(property_name)) {
        if (collapseDuplicateValue(value)) |single| {
            return single;
        }
    }

    // Canonicalize anchor-size() function: anchor name (dashed ident) comes before size keyword
    if (std.mem.find(u8, value, "anchor-size(")) |idx| {
        return canonicalizeAnchorSize(arena, value, idx);
    }

    // Canonicalize anchor() function: anchor name (dashed ident) comes before position keyword
    // Note: indexOf finds first occurrence, so we check it's not part of "anchor-size("
    if (std.mem.find(u8, value, "anchor(")) |idx| {
        if (idx == 0 or value[idx - 1] != '-') {
            return canonicalizeAnchor(arena, value, idx);
        }
    }

    return value;
}

// Insert a leading "0" before any bare ".<digit>". A value might have multiple
// such bare digits
fn normalizeLeadingZeros(arena: Allocator, value: []const u8) ![]const u8 {
    // A bare ".<digit>" needs at least 2 chars, and a trailing "." can never be
    // followed by a digit. So we only ever scan up to value.len - 1, which lets
    // us index value[i + 1] without a bounds check.
    if (value.len < 2) {
        return value;
    }

    var inserts: usize = 0;
    for (value[0 .. value.len - 1], 0..) |c, i| {
        if (c != '.') {
            continue;
        }
        if (!std.ascii.isDigit(value[i + 1])) {
            // next value isn't a digit
            continue;
        }
        if (i > 0 and std.ascii.isDigit(value[i - 1])) {
            // previous value is a digit
            continue;
        }
        inserts += 1;
    }
    if (inserts == 0) {
        return value;
    }

    const buf = try arena.alloc(u8, value.len + inserts);
    var w: usize = 0;
    for (value[0 .. value.len - 1], 0..) |c, i| {
        if (c == '.' and std.ascii.isDigit(value[i + 1]) and (i == 0 or !std.ascii.isDigit(value[i - 1]))) {
            buf[w] = '0';
            w += 1;
        }
        buf[w] = c;
        w += 1;
    }
    // The last char is copied unconditionally: it can't start a bare ".<digit>".
    buf[w] = value[value.len - 1];
    w += 1;
    return buf[0..w];
}

// Canonicalize anchor-size() so that the dashed ident (anchor name) comes before the size keyword.
// e.g. "anchor-size(width --foo)" -> "anchor-size(--foo width)"
fn canonicalizeAnchorSize(arena: Allocator, value: []const u8, start_index: usize) ![]const u8 {
    var buf = std.Io.Writer.Allocating.init(arena);

    // Copy everything before the first anchor-size(
    try buf.writer.writeAll(value[0..start_index]);

    var i: usize = start_index;

    while (i < value.len) {
        // Look for "anchor-size("
        if (std.mem.startsWith(u8, value[i..], "anchor-size(")) {
            try buf.writer.writeAll("anchor-size(");
            i += "anchor-size(".len;

            // Parse and canonicalize the arguments
            i = try canonicalizeAnchorFnArgs(value, i, &buf.writer, .anchor_size);
        } else {
            try buf.writer.writeByte(value[i]);
            i += 1;
        }
    }

    return buf.written();
}

const AnchorFnKind = enum { anchor, anchor_size };

// Parse anchor/anchor-size arguments and write them in canonical order
fn canonicalizeAnchorFnArgs(value: []const u8, start: usize, writer: *std.Io.Writer, kind: AnchorFnKind) !usize {
    var i = start;
    var depth: usize = 1;

    // Skip leading whitespace
    while (i < value.len and value[i] == ' ') : (i += 1) {}

    var token_count: usize = 0;
    var comma_pos: ?usize = null;

    var first_token_end: usize = 0;
    var first_token_start: ?usize = null;

    var second_token_end: usize = 0;
    var second_token_start: ?usize = null;

    const args_start = i;
    var in_token = false;

    // First pass: find the structure of arguments before comma/closing paren at depth 1
    while (i < value.len and depth > 0) {
        const c = value[i];

        if (c == '(') {
            depth += 1;
            in_token = true;
            i += 1;
        } else if (c == ')') {
            depth -= 1;
            if (depth == 0) {
                if (in_token) {
                    if (token_count == 0) {
                        first_token_end = i;
                    } else if (token_count == 1) {
                        second_token_end = i;
                    }
                }
                break;
            }
            i += 1;
        } else if (c == ',' and depth == 1) {
            if (in_token) {
                if (token_count == 0) {
                    first_token_end = i;
                } else if (token_count == 1) {
                    second_token_end = i;
                }
            }
            comma_pos = i;
            break;
        } else if (c == ' ') {
            if (in_token and depth == 1) {
                if (token_count == 0) {
                    first_token_end = i;
                    token_count = 1;
                } else if (token_count == 1 and second_token_start != null) {
                    second_token_end = i;
                    token_count = 2;
                }
                in_token = false;
            }
            i += 1;
        } else {
            if (!in_token and depth == 1) {
                if (token_count == 0) {
                    first_token_start = i;
                } else if (token_count == 1) {
                    second_token_start = i;
                }
                in_token = true;
            }
            i += 1;
        }
    }

    // Handle end of tokens
    if (in_token and token_count == 1 and second_token_start != null) {
        second_token_end = i;
        token_count = 2;
    } else if (in_token and token_count == 0) {
        first_token_end = i;
        token_count = 1;
    }

    // Check if we have exactly two tokens that need reordering
    if (token_count == 2) {
        const first_start = first_token_start orelse args_start;
        const second_start = second_token_start orelse first_token_end;

        const first_token = value[first_start..first_token_end];
        const second_token = value[second_start..second_token_end];

        // If second token is a dashed ident, it should come first
        // For anchor-size, also check that first token is a size keyword
        const should_swap = std.mem.startsWith(u8, second_token, "--") and
            (kind == .anchor or isAnchorSizeKeyword(first_token));

        if (should_swap) {
            try writer.writeAll(second_token);
            try writer.writeByte(' ');
            try writer.writeAll(first_token);
        } else {
            try writer.writeAll(first_token);
            try writer.writeByte(' ');
            try writer.writeAll(second_token);
        }
    } else if (first_token_start) |fts| {
        // Single token, just copy it
        try writer.writeAll(value[fts..first_token_end]);
    }

    // Handle comma and fallback value (may contain nested functions)
    if (comma_pos) |cp| {
        try writer.writeAll(", ");
        i = cp + 1;
        // Skip whitespace after comma
        while (i < value.len and value[i] == ' ') : (i += 1) {}

        // Copy the fallback, recursively handling nested anchor/anchor-size
        while (i < value.len and depth > 0) {
            if (std.mem.startsWith(u8, value[i..], "anchor-size(")) {
                try writer.writeAll("anchor-size(");
                i += "anchor-size(".len;
                depth += 1;
                i = try canonicalizeAnchorFnArgs(value, i, writer, .anchor_size);
                depth -= 1;
            } else if (std.mem.startsWith(u8, value[i..], "anchor(")) {
                try writer.writeAll("anchor(");
                i += "anchor(".len;
                depth += 1;
                i = try canonicalizeAnchorFnArgs(value, i, writer, .anchor);
                depth -= 1;
            } else if (value[i] == '(') {
                depth += 1;
                try writer.writeByte(value[i]);
                i += 1;
            } else if (value[i] == ')') {
                depth -= 1;
                if (depth == 0) break;
                try writer.writeByte(value[i]);
                i += 1;
            } else {
                try writer.writeByte(value[i]);
                i += 1;
            }
        }
    }

    // Write closing paren
    try writer.writeByte(')');

    return i + 1; // Skip past the closing paren
}

fn isAnchorSizeKeyword(token: []const u8) bool {
    const anchor_sizes = std.StaticStringMap(void).initComptime(.{
        .{ "width", {} },
        .{ "height", {} },
        .{ "block", {} },
        .{ "inline", {} },
        .{ "self-block", {} },
        .{ "self-inline", {} },
    });
    return anchor_sizes.has(token);
}

// Canonicalize anchor() so that the dashed ident (anchor name) comes before the position keyword.
// e.g. "anchor(left --foo)" -> "anchor(--foo left)"
fn canonicalizeAnchor(arena: Allocator, value: []const u8, start_index: usize) ![]const u8 {
    var buf = std.Io.Writer.Allocating.init(arena);

    // Copy everything before the first anchor(
    try buf.writer.writeAll(value[0..start_index]);

    var i: usize = start_index;

    while (i < value.len) {
        // Look for "anchor(" but not "anchor-size("
        if (std.mem.startsWith(u8, value[i..], "anchor(") and (i == 0 or value[i - 1] != '-')) {
            try buf.writer.writeAll("anchor(");
            i += "anchor(".len;

            // Parse and canonicalize the arguments
            i = try canonicalizeAnchorFnArgs(value, i, &buf.writer, .anchor);
        } else {
            try buf.writer.writeByte(value[i]);
            i += 1;
        }
    }

    return buf.written();
}

// Check if a value is "X X" (duplicate) and return just "X"
fn collapseDuplicateValue(value: []const u8) ?[]const u8 {
    const space_idx = std.mem.findScalar(u8, value, ' ') orelse return null;
    if (space_idx == 0 or space_idx >= value.len - 1) return null;

    const first = value[0..space_idx];
    const rest = std.mem.trimStart(u8, value[space_idx + 1 ..], " ");

    // Check if there's only one more value (no additional spaces)
    if (std.mem.findScalar(u8, rest, ' ') != null) return null;

    if (std.mem.eql(u8, first, rest)) {
        return first;
    }
    return null;
}

// The shorthands of css/shorthands.zig never get here
fn isTwoValueShorthand(name: []const u8) bool {
    const two_value: std.StaticStringMap(void) = .initComptime(.{
        .{ "scroll-snap-align", {} },
        // Background/Mask
        .{ "background-size", {} },
        .{ "border-image-repeat", {} },
        .{ "mask-repeat", {} },
        .{ "mask-size", {} },
    });
    return two_value.has(name);
}

fn isLengthProperty(name: []const u8) bool {
    // Properties that accept <length> or <length-percentage> values
    const length_properties = std.StaticStringMap(void).initComptime(.{
        // Sizing
        .{ "width", {} },
        .{ "height", {} },
        .{ "min-width", {} },
        .{ "min-height", {} },
        .{ "max-width", {} },
        .{ "max-height", {} },
        // Margins
        .{ "margin", {} },
        .{ "margin-top", {} },
        .{ "margin-right", {} },
        .{ "margin-bottom", {} },
        .{ "margin-left", {} },
        .{ "margin-block", {} },
        .{ "margin-block-start", {} },
        .{ "margin-block-end", {} },
        .{ "margin-inline", {} },
        .{ "margin-inline-start", {} },
        .{ "margin-inline-end", {} },
        // Padding
        .{ "padding", {} },
        .{ "padding-top", {} },
        .{ "padding-right", {} },
        .{ "padding-bottom", {} },
        .{ "padding-left", {} },
        .{ "padding-block", {} },
        .{ "padding-block-start", {} },
        .{ "padding-block-end", {} },
        .{ "padding-inline", {} },
        .{ "padding-inline-start", {} },
        .{ "padding-inline-end", {} },
        // Positioning
        .{ "top", {} },
        .{ "right", {} },
        .{ "bottom", {} },
        .{ "left", {} },
        .{ "inset", {} },
        .{ "inset-block", {} },
        .{ "inset-block-start", {} },
        .{ "inset-block-end", {} },
        .{ "inset-inline", {} },
        .{ "inset-inline-start", {} },
        .{ "inset-inline-end", {} },
        // Border
        .{ "border-width", {} },
        .{ "border-top-width", {} },
        .{ "border-right-width", {} },
        .{ "border-bottom-width", {} },
        .{ "border-left-width", {} },
        .{ "border-block-width", {} },
        .{ "border-block-start-width", {} },
        .{ "border-block-end-width", {} },
        .{ "border-inline-width", {} },
        .{ "border-inline-start-width", {} },
        .{ "border-inline-end-width", {} },
        .{ "border-radius", {} },
        .{ "border-top-left-radius", {} },
        .{ "border-top-right-radius", {} },
        .{ "border-bottom-left-radius", {} },
        .{ "border-bottom-right-radius", {} },
        // Text
        .{ "font-size", {} },
        .{ "letter-spacing", {} },
        .{ "word-spacing", {} },
        .{ "text-indent", {} },
        // Flexbox/Grid
        .{ "gap", {} },
        .{ "row-gap", {} },
        .{ "column-gap", {} },
        .{ "flex-basis", {} },
        // Legacy grid aliases
        .{ "grid-column-gap", {} },
        .{ "grid-row-gap", {} },
        // Outline
        .{ "outline", {} },
        .{ "outline-width", {} },
        .{ "outline-offset", {} },
        // Multi-column
        .{ "column-rule-width", {} },
        .{ "column-width", {} },
        // Scroll
        .{ "scroll-margin", {} },
        .{ "scroll-margin-top", {} },
        .{ "scroll-margin-right", {} },
        .{ "scroll-margin-bottom", {} },
        .{ "scroll-margin-left", {} },
        .{ "scroll-padding", {} },
        .{ "scroll-padding-top", {} },
        .{ "scroll-padding-right", {} },
        .{ "scroll-padding-bottom", {} },
        .{ "scroll-padding-left", {} },
        // Shapes
        .{ "shape-margin", {} },
        // Motion path
        .{ "offset-distance", {} },
        // Transforms
        .{ "translate", {} },
        // Animations
        .{ "animation-range-end", {} },
        .{ "animation-range-start", {} },
        // Other
        .{ "border-spacing", {} },
        .{ "text-shadow", {} },
        .{ "box-shadow", {} },
        .{ "baseline-shift", {} },
        .{ "vertical-align", {} },
        .{ "text-decoration-inset", {} },
        .{ "block-step-size", {} },
        // Grid lanes
        .{ "flow-tolerance", {} },
        .{ "column-rule-edge-inset", {} },
        .{ "column-rule-interior-inset", {} },
        .{ "row-rule-edge-inset", {} },
        .{ "row-rule-interior-inset", {} },
        .{ "rule-edge-inset", {} },
        .{ "rule-interior-inset", {} },
    });

    return length_properties.has(name);
}

/// Computed value of `initial` or '' for a name we don't know
fn initialValue(name: String) []const u8 {
    if (properties.get(name.str())) |property| {
        if (property.initial) |value| {
            return value;
        }
    }

    // shorthand initial value
    const shorthand_initial_values = std.StaticStringMap([]const u8).initComptime(.{
        .{ "margin", "0px" },
        .{ "padding", "0px" },
        .{ "border-width", "0px" },
        .{ "border-style", "none" },
        .{ "border-radius", "0px" },
        .{ "gap", "normal" },
    });

    return shorthand_initial_values.get(name.str()) orelse "";
}

/// The UA stylesheet's value for `element`, when it isn't the initial value.
pub fn uaDefaultValue(element: *const Element, name: String) ?[]const u8 {
    if (name.eql(comptime .wrap("display"))) {
        return getDefaultDisplay(element);
    }
    if (name.eql(comptime .wrap("color"))) {
        return getDefaultColor(element);
    }
    return null;
}

// Chrome's html.css display for each element (its display:none rules are
// the StyleManager's).
fn getDefaultDisplay(element: *const Element) []const u8 {
    switch (element._type) {
        .html => {
            return switch (element.subtype(Element.Html)._type) {
                .anchor, .br, .span, .label, .time, .font, .mod, .img, .iframe, .canvas, .embed, .object, .picture, .map, .output, .data, .area => "inline",
                .quote => if (std.mem.eql(u8, element.getTagNameLower(), "blockquote")) "block" else "inline",
                .button, .input, .select, .textarea, .meter, .progress, .marquee => "inline-block",
                .li => "list-item",
                .slot => "contents",
                .table => "table",
                .table_caption => "table-caption",
                .table_cell => "table-cell",
                .table_row => "table-row",
                .table_section => blk: {
                    const tag = element.getTagNameLower();
                    if (std.mem.eql(u8, tag, "thead")) break :blk "table-header-group";
                    if (std.mem.eql(u8, tag, "tfoot")) break :blk "table-footer-group";
                    break :blk "table-row-group";
                },
                .table_col => if (std.mem.eql(u8, element.getTagNameLower(), "colgroup")) "table-column-group" else "table-column",
                .media => if (std.mem.eql(u8, element.getTagNameLower(), "audio") and !element.hasAttributeSafe(comptime .wrap("controls"))) "none" else "inline",
                .body, .div, .dl, .p, .heading, .form, .details, .dialog, .head, .html, .hr, .link, .meta, .ol, .option, .script, .style, .template, .title, .ul, .base, .datalist, .directory, .fieldset, .frameset, .legend, .optgroup, .param, .pre, .source, .track => "block",
                // Unknown and custom elements have no rule: inline.
                .custom, .unknown => "inline",
                .generic => blk: {
                    const tag = element.getTagNameLower();
                    if (isBlockTag(tag)) break :blk "block";
                    if (std.mem.eql(u8, tag, "summary")) {
                        const parent = element.asConstNode().parentNode() orelse break :blk "block";
                        const parent_el = parent.is(Element) orelse break :blk "block";
                        break :blk if (parent_el.getTag() == .details) "list-item" else "block";
                    }
                    if (std.mem.eql(u8, tag, "ruby")) break :blk "ruby";
                    if (std.mem.eql(u8, tag, "rt")) break :blk "ruby-text";
                    break :blk "inline";
                },
            };
        },
        .svg, .mathml => return "inline",
    }
}

fn isBlockTag(tag_name: []const u8) bool {
    const block_tags: std.StaticStringMap(void) = comptime .initComptime(.{
        .{"address"}, .{"article"},  .{"aside"},      .{"blockquote"}, .{"center"},
        .{"dd"},      .{"dt"},       .{"figcaption"}, .{"figure"},     .{"footer"},
        .{"header"},  .{"hgroup"},   .{"main"},       .{"nav"},        .{"section"},
        .{"search"},  .{"menu"},     .{"frame"},      .{"plaintext"},  .{"listing"},
        .{"xmp"},     .{"noscript"}, .{"noframes"},   .{"noembed"},
    });
    return block_tags.has(tag_name);
}

fn getDefaultColor(element: *const Element) ?[]const u8 {
    switch (element._type) {
        .html => {
            return switch (element.subtype(Element.Html)._type) {
                // a:link, blue; an anchor without href isn't a link
                .anchor => if (element.hasAttributeInterned("href")) "rgb(0, 0, 238)" else null,
                else => null,
            };
        },
        .svg, .mathml => return null,
    }
}

pub const Property = struct {
    _name: String,
    _value: String,
    _important: bool = false,
    // Set by this shorthand, whose value has var(): `_value` is the
    // shorthand's text, which only the shorthand reads back.
    _pending: ?*const Shorthand = null,
    // The value exact, when `_value` serializes it rounded (a transform's
    // numbers): what the cascade, and so layout, computes with.
    _exact: ?String = null,
    _node: std.DoublyLinkedList.Node,

    fn fromNodeLink(n: *std.DoublyLinkedList.Node) *Property {
        return @alignCast(@fieldParentPtr("_node", n));
    }

    fn deinitValues(self: *Property, allocator: Allocator) void {
        self._value.deinit(allocator);
        if (self._exact) |*e| e.deinit(allocator);
    }

    /// The value the cascade takes: the exact one when there is one.
    pub fn cascadeValue(self: *const Property) []const u8 {
        return if (self._exact) |e| e.str() else self._value.str();
    }

    /// The value the property reads as: "" while pending on a shorthand.
    pub fn valueText(self: *const Property) []const u8 {
        return if (self._pending != null) "" else self._value.str();
    }

    pub fn format(self: *const Property, writer: *std.Io.Writer) !void {
        try self._name.format(writer);
        try writer.writeAll(": ");
        try writer.writeAll(self.valueText());
        try formatDeclarationEnd(self._important, writer);
    }
};

fn formatDeclarationEnd(important: bool, writer: *std.Io.Writer) !void {
    if (important) {
        try writer.writeAll(" !important");
    }
    try writer.writeByte(';');
}

fn readOnly(property_name: []const u8, frame: *Frame) error{NoModificationAllowed} {
    return frame.js.fail(error.NoModificationAllowed, "These styles are computed, and therefore the '{s}' property is read-only.", .{property_name});
}

/// The frame that computes `element`'s style, or null where Chrome computes
/// nothing: an element outside a document, or in a document without a
/// browsing context (DOMParser's, a template's, a removed iframe's).
fn computingFrame(element: *Element, frame: *Frame) ?*Frame {
    if (!element.asNode().isConnected()) {
        return null;
    }
    const owner = element.ownerFrame(frame) orelse return null;
    if (owner.window._closed) {
        return null;
    }
    return owner;
}

/// What JS sees as `length`: a computed style lists every property Chrome
/// computes, then its custom properties; nothing where it computes nothing.
pub fn lengthFor(self: *CSSStyleDeclaration, frame: *Frame) u32 {
    if (!self._is_computed) {
        return self.length();
    }
    const element = self._element orelse return 0;
    if (computingFrame(element, frame) == null) {
        return 0;
    }
    return @intCast(cssom_names.computed.len + self.computedCustoms(frame).len);
}

pub fn itemFor(self: *CSSStyleDeclaration, index: u32, frame: *Frame) ?[]const u8 {
    if (index >= self.lengthFor(frame)) {
        return null;
    }
    if (!self._is_computed) {
        return self.item(index);
    }
    if (index < cssom_names.computed.len) {
        return cssom_names.computed[index];
    }
    return self.computedCustoms(frame)[index - cssom_names.computed.len];
}

fn getAtIndex(self: *CSSStyleDeclaration, index: u32, frame: *Frame) ?[]const u8 {
    return self.itemFor(index, frame);
}

fn getIndexes(self: *CSSStyleDeclaration, frame: *Frame) !js.Array {
    const len = self.lengthFor(frame);
    var arr = frame.js.local.?.newArray(len);
    for (0..len) |i| {
        _ = try arr.set(@intCast(i), i, .{});
    }
    return arr;
}

// The custom properties of a computed style's element, sorted (Chrome lists
// them in its hash order). Kept until the page's tree or styles change.
fn computedCustoms(self: *CSSStyleDeclaration, frame: *Frame) []const []const u8 {
    const element = self._element orelse return &.{};
    const owner = element.ownerFrame(frame) orelse return &.{};
    const page = owner.page;
    const key: [3]usize = .{ page.style_version, page.dom_version, page.parse_version };
    if (self._customs_key) |cached| {
        if (std.mem.eql(usize, &cached, &key)) return self._customs;
    }
    self._customs = owner._style_manager.computedCustomNames(element, owner.page_arena) catch return &.{};
    self._customs_key = key;
    return self._customs;
}

const visible_names = blk: {
    @setEvalBranchQuota(200_000);
    var entries: [cssom_names.own.len]struct { []const u8, void } = undefined;
    var count: usize = 0;
    for (cssom_names.own) |name| {
        // listed, but not properties
        if (std.mem.startsWith(u8, name, "epub")) continue;
        entries[count] = .{ name, {} };
        count += 1;
    }
    break :blk std.StaticStringMap(void).initComptime(entries[0..count]);
};

/// The CSS property a named property of a style object is, as Chrome has
/// them: `backgroundColor`, `webkitTransform` or `WebkitTransform`, or the
/// lowercase dashed name; null for any other name.
pub fn namedProperty(arena: Allocator, name: []const u8) !?[]const u8 {
    if (visible_names.has(name)) {
        return try CSSStyleProperties.camelCaseToDashCase(arena, name);
    }
    if (name.len > 6 and std.mem.startsWith(u8, name, "Webkit") and std.ascii.isUpper(name[6])) {
        const lowered = try arena.dupe(u8, name);
        lowered[0] = 'w';
        if (visible_names.has(lowered)) return try CSSStyleProperties.camelCaseToDashCase(arena, lowered);
        return null;
    }
    if (std.mem.findScalar(u8, name, '-') == null) {
        return null;
    }
    // -webkit-transform -> webkitTransform
    var camel: std.ArrayList(u8) = .empty;
    var upper = false;
    for (name, 0..) |c, i| {
        if (std.ascii.isUpper(c)) return null;
        if (c == '-') {
            upper = i != 0;
            continue;
        }
        try camel.append(arena, if (upper) std.ascii.toUpper(c) else c);
        upper = false;
    }
    if (!visible_names.has(camel.items)) {
        return null;
    }
    return name;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(CSSStyleDeclaration);

    pub const Meta = struct {
        pub const name = "CSSStyleDeclaration";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const cssText = bridge.accessor(CSSStyleDeclaration.getCssText, CSSStyleDeclaration.setCssText, .{ .ce_reactions = true });
    pub const length = bridge.accessor(CSSStyleDeclaration.lengthFor, null, .{});
    pub const @"[int]" = bridge.indexed(CSSStyleDeclaration.getAtIndex, CSSStyleDeclaration.getIndexes, .{ .null_as_undefined = true });
    pub const @"[str]" = bridge.namedIndexed(getNamed, setNamed, null, getNames, hasNamed, .{ .ce_reactions = true });

    // Null for an element's style. A rule's declarations don't know their rule.
    pub const parentRule = bridge.accessor(_parentRule, null, .{});
    fn _parentRule(_: *const CSSStyleDeclaration) ?*CSSRule {
        return null;
    }

    fn _item(self: *CSSStyleDeclaration, index: i32, frame: *Frame) []const u8 {
        if (index < 0) {
            return "";
        }
        return self.itemFor(@intCast(index), frame) orelse "";
    }

    // A style object's named properties are Chrome's: the camelCase name
    // of each property it knows (webkitFoo, WebkitFoo too), and the dashed
    // name. Any other name is an ordinary property, an expando.
    fn getNamed(self: *CSSStyleDeclaration, name: []const u8, frame: *Frame) ![]const u8 {
        const property = (try namedProperty(frame.local_arena, name)) orelse return error.NotHandled;
        return self.getPropertyValue(property, frame);
    }

    fn setNamed(self: *CSSStyleDeclaration, name: []const u8, value: js.Value, frame: *Frame) !void {
        const property = (try namedProperty(frame.local_arena, name)) orelse return error.NotHandled;
        if (self._is_computed) {
            return frame.js.fail(error.NoModificationAllowed, "Failed to set a named property '{s}' on 'CSSStyleDeclaration': These styles are computed, and therefore the '{s}' property is read-only.", .{ name, property });
        }
        // `[LegacyNullToEmptyString] CSSOMString`: a JS null becomes "", which
        // removes the declaration, instead of the string "null".
        try self.setProperty(property, if (value.isNull()) "" else try value.toZig([]const u8), null, frame);
    }

    fn hasNamed(_: *CSSStyleDeclaration, name: []const u8, frame: *Frame) !bool {
        return (try namedProperty(frame.local_arena, name)) != null;
    }

    fn getNames(_: *CSSStyleDeclaration, frame: *Frame) !js.Array {
        var arr = frame.js.local.?.newArray(cssom_names.own.len);
        for (cssom_names.own, 0..) |name, i| {
            _ = try arr.set(@intCast(i), name, .{});
        }
        return arr;
    }

    pub const cssFloat = bridge.accessor(CSSStyleDeclaration.getFloat, CSSStyleDeclaration.setFloat, .{ .ce_reactions = true });
    pub const getPropertyPriority = bridge.function(CSSStyleDeclaration.getPropertyPriority, .{});
    pub const getPropertyValue = bridge.function(CSSStyleDeclaration.getPropertyValue, .{});
    pub const item = bridge.function(_item, .{});
    pub const removeProperty = bridge.function(CSSStyleDeclaration.removeProperty, .{ .ce_reactions = true });

    pub const setProperty = bridge.function(_setProperty, .{ .ce_reactions = true });
    fn _setProperty(self: *CSSStyleDeclaration, property_name: []const u8, value: js.Value, priority_: ?[]const u8, frame: *Frame) !void {
        // `[LegacyNullToEmptyString] CSSOMString value`: a JS null becomes "", not "null".
        return self.setProperty(property_name, if (value.isNull()) "" else try value.toZig([]const u8), priority_, frame);
    }
};

const testing = @import("../../../testing.zig");
test "WebApi: CSSStyleDeclaration computed transform" {
    try testing.htmlRunner("css/computed_transform.html", .{});
}

test "WebApi: CSSStyleDeclaration computed inheritance" {
    try testing.htmlRunner("css/computed_inheritance.html", .{});
}

test "WebApi: CSSStyleDeclaration shorthands" {
    try testing.htmlRunner("css/shorthands.html", .{});
}

test "WebApi: CSSStyleDeclaration computed cascade" {
    try testing.htmlRunner("css/computed_cascade.html", .{});
}

test "WebApi: CSSStyleDeclaration computed outside the flat tree" {
    try testing.htmlRunner("css/computed_flat_tree.html", .{});
}

test "WebApi: CSSStyleDeclaration computed shorthands" {
    try testing.htmlRunner("css/computed_shorthands.html", .{});
}

test "WebApi: CSSStyleDeclaration style object" {
    try testing.htmlRunner("css/style_object.html", .{});
}

test "writeCssNumber: six significant digits" {
    const cases = [_]struct { f64, []const u8 }{
        .{ 0, "0" },
        .{ -0.0, "0" },
        .{ 1, "1" },
        .{ 10, "10" },
        .{ -2.5, "-2.5" },
        .{ 0.7071067811865476, "0.707107" },
        .{ -0.7071067811865476, "-0.707107" },
        .{ 6.123233995736766e-17, "6.12323e-17" },
        .{ 123456.7, "123457" },
        .{ 1234567, "1.23457e+6" },
        .{ 0.0001, "0.0001" },
        .{ 0.000001, "0.000001" },
        .{ -1e-7, "-1e-7" },
    };
    for (cases) |c| {
        var buf: [64]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buf);
        try writeCssNumber(&writer, c[0]);
        try testing.expectEqual(c[1], writer.buffered());
    }
}

test "CSS property value storage is reused" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    var style = CSSStyleDeclaration{};
    defer style.clearProperties(frame);

    try testing.expect(try style.setPropertyImpl("transform", "translate3d(1px,0,0)", false, .set, frame));
    const first_ptr = style.findProperty(comptime .wrap("transform")).?._value.suffix.ptr;
    try testing.expect(try style.setPropertyImpl("transform", "translate3d(2px,0,0)", false, .set, frame));
    try testing.expect(try style.setPropertyImpl("transform", "translate3d(3px,0,0)", false, .set, frame));

    const property = style.findProperty(comptime .wrap("transform")).?;
    try testing.expectEqual(first_ptr, property._value.suffix.ptr);
    // as Chrome serializes it
    try std.testing.expectEqualStrings("translate3d(3px, 0px, 0px)", property._value.str());
}

test "normalizePropertyValue: unitless zero to 0px" {
    const cases = .{
        .{ "width", "0", "0px" },
        .{ "height", "0", "0px" },
        .{ "scroll-margin-top", "0", "0px" },
        .{ "scroll-padding-bottom", "0", "0px" },
        .{ "column-width", "0", "0px" },
        .{ "column-rule-width", "0", "0px" },
        .{ "outline", "0", "0px" },
        .{ "shape-margin", "0", "0px" },
        .{ "offset-distance", "0", "0px" },
        .{ "translate", "0", "0px" },
        .{ "grid-column-gap", "0", "0px" },
        .{ "grid-row-gap", "0", "0px" },
        // Non-length properties should NOT normalize
        .{ "opacity", "0", "0" },
        .{ "z-index", "0", "0" },
    };
    inline for (cases) |case| {
        const result = try normalizePropertyValue(testing.allocator, case[0], case[1]);
        try testing.expectEqual(case[2], result);
    }
}

test "normalizePropertyValue: first baseline to baseline" {
    const result = try normalizePropertyValue(testing.allocator, "align-items", "first baseline");
    try testing.expectEqual("baseline", result);

    const result2 = try normalizePropertyValue(testing.allocator, "align-self", "last baseline");
    try testing.expectEqual("last baseline", result2);
}

test "normalizePropertyValue: collapse duplicate two-value longhands" {
    // Shorthands (gap, overscroll-behavior) serialize in css/shorthands.zig
    const cases = .{
        .{ "scroll-snap-align", "start start", "start" },
        .{ "background-size", "auto auto", "auto" },
        .{ "mask-repeat", "repeat repeat", "repeat" },
        // Different values should NOT collapse
        .{ "background-size", "10px 20px", "10px 20px" },
    };
    inline for (cases) |case| {
        const result = try normalizePropertyValue(testing.allocator, case[0], case[1]);
        try testing.expectEqual(case[2], result);
    }
}

test "normalizePropertyValue: anchor() canonical order" {
    const cases = .{
        // Dashed ident should come before keyword
        .{ "left", "anchor(left --foo)", "anchor(--foo left)" },
        .{ "left", "anchor(inside --foo)", "anchor(--foo inside)" },
        .{ "left", "anchor(50% --foo)", "anchor(--foo 50%)" },
        // Already canonical order - keep as-is
        .{ "left", "anchor(--foo left)", "anchor(--foo left)" },
        .{ "left", "anchor(left)", "anchor(left)" },
        // With fallback
        .{ "left", "anchor(left --foo, 1px)", "anchor(--foo left, 1px)" },
        // Nested anchor in fallback
        .{ "left", "anchor(left --foo, anchor(right --bar))", "anchor(--foo left, anchor(--bar right))" },
    };
    inline for (cases) |case| {
        const result = try normalizePropertyValue(testing.arena_allocator, case[0], case[1]);
        try testing.expectEqual(case[2], result);
    }
}
