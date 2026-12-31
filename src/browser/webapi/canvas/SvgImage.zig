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

//! An SVG image drawn the way Blink's SVGImage plays its paint record back:
//! with the canvas' own drawing operations (context2d.Core), so its edges,
//! gradients and text come out as the canvas' do. The document is read here
//! rather than by the page's parser: an image has no scripts, no events and
//! no DOM. Shapes, paths, text, gradients, clip paths, use, nested images and
//! simple style sheets are drawn; filters, masks, patterns, markers and
//! foreignObject are left out and noted as unsupported.

const std = @import("std");
const lp = @import("lightpanda");

const js = @import("../../js/js.zig");
const geom = @import("geom.zig");
const text = @import("text.zig");
const skgeom = @import("skgeom.zig");
const gradient = @import("gradient.zig");
const context2d = @import("context2d.zig");
const image_codec = @import("image_codec.zig");
const style_color = @import("style_color.zig");
const image_dimensions = @import("../../image_dimensions.zig");
const DOMMatrixReadOnly = @import("../DOMMatrixReadOnly.zig");
const Path = @import("Path.zig");
const Path2D = @import("Path2D.zig");
const CanvasGradient = @import("CanvasGradient.zig");

const Allocator = std.mem.Allocator;
const Core = context2d.Core;
const Execution = js.Execution;
const Transform = geom.Transform;
const Color = style_color.Color;

const SvgImage = @This();

const max_depth = 256;
/// How many elements `use` may bring in, all in all.
const max_drawn = 20_000;

arena: Allocator,
bytes: []const u8,
root: *Node,
rules: []const Rule,
ids: std.StringHashMapUnmanaged(*Node),
/// The image's size.
width: f64,
height: f64,

// The document ------------------------------------------------------------

const Attr = struct { name: []const u8, value: []const u8 };

const Node = struct {
    /// The local name; empty for text.
    name: []const u8 = "",
    text: []const u8 = "",
    attrs: []const Attr = &.{},
    children: std.ArrayList(*Node) = .empty,
    parent: ?*Node = null,

    fn is(self: *const Node, name: []const u8) bool {
        return std.mem.eql(u8, self.name, name);
    }

    fn attr(self: *const Node, name: []const u8) ?[]const u8 {
        for (self.attrs) |a| if (std.mem.eql(u8, a.name, name)) return a.value;
        return null;
    }

    fn href(self: *const Node) ?[]const u8 {
        return self.attr("href") orelse self.attr("xlink:href");
    }

    fn hasClass(self: *const Node, name: []const u8) bool {
        var it = std.mem.tokenizeAny(u8, self.attr("class") orelse return false, " \t\r\n");
        while (it.next()) |c| if (std.mem.eql(u8, c, name)) return true;
        return false;
    }
};

/// `bytes` read as an image `width` by `height`. Null when it has no root
/// element. Everything lives in `arena`, `bytes` included.
pub fn parse(arena: Allocator, bytes: []const u8, width: u32, height: u32) !?SvgImage {
    var self: SvgImage = .{
        .arena = arena,
        .bytes = bytes,
        .root = undefined,
        .rules = &.{},
        .ids = .empty,
        .width = @floatFromInt(width),
        .height = @floatFromInt(height),
    };
    var rules: std.ArrayList(Rule) = .empty;
    self.root = (try self.readTree(bytes, &rules)) orelse return null;
    std.mem.sort(Rule, rules.items, {}, Rule.lessThan);
    self.rules = rules.items;
    return self;
}

fn readTree(self: *SvgImage, bytes: []const u8, rules: *std.ArrayList(Rule)) !?*Node {
    const arena = self.arena;
    var root: ?*Node = null;
    var open: ?*Node = null;
    var depth: usize = 0;
    var pos: usize = 0;
    while (pos < bytes.len) {
        if (bytes[pos] != '<') {
            const end = std.mem.indexOfScalarPos(u8, bytes, pos, '<') orelse bytes.len;
            if (open) |parent| try self.addText(parent, try unescape(arena, bytes[pos..end]));
            pos = end;
            continue;
        }
        const rest = bytes[pos..];
        if (std.mem.startsWith(u8, rest, "<!--")) {
            pos = 3 + (std.mem.indexOfPos(u8, bytes, pos + 4, "-->") orelse break);
        } else if (std.mem.startsWith(u8, rest, "<![CDATA[")) {
            const end = std.mem.indexOfPos(u8, bytes, pos + 9, "]]>") orelse break;
            if (open) |parent| try self.addText(parent, bytes[pos + 9 .. end]);
            pos = end + 3;
        } else if (std.mem.startsWith(u8, rest, "<?")) {
            pos = 2 + (std.mem.indexOfPos(u8, bytes, pos, "?>") orelse break);
        } else if (std.mem.startsWith(u8, rest, "<!")) {
            pos = 1 + (std.mem.indexOfScalarPos(u8, bytes, pos, '>') orelse break);
        } else if (std.mem.startsWith(u8, rest, "</")) {
            pos = 1 + (std.mem.indexOfScalarPos(u8, bytes, pos, '>') orelse break);
            const done = open orelse break;
            if (done.is("style")) {
                for (done.children.items) |c| try parseSheet(arena, c.text, rules);
            }
            open = done.parent;
            depth -= 1;
            if (open == null) break;
        } else {
            pos += 1;
            const name = localName(until(bytes, &pos, " \t\r\n/>"));
            if (name.len == 0) break;
            const node = try arena.create(Node);
            var attrs: std.ArrayList(Attr) = .empty;
            const closed = while (true) {
                skipSpace(bytes, &pos);
                if (pos >= bytes.len) return root;
                if (bytes[pos] == '>') {
                    pos += 1;
                    break false;
                }
                if (bytes[pos] == '/') {
                    pos = 1 + (std.mem.indexOfScalarPos(u8, bytes, pos, '>') orelse return root);
                    break true;
                }
                const key = until(bytes, &pos, " \t\r\n=/>");
                skipSpace(bytes, &pos);
                if (key.len == 0 or pos + 1 >= bytes.len or bytes[pos] != '=') return root;
                pos += 1;
                skipSpace(bytes, &pos);
                if (pos >= bytes.len) return root;
                const quote = bytes[pos];
                if (quote != '"' and quote != '\'') return root;
                const end = std.mem.indexOfScalarPos(u8, bytes, pos + 1, quote) orelse return root;
                try attrs.append(arena, .{ .name = key, .value = try unescape(arena, bytes[pos + 1 .. end]) });
                pos = end + 1;
            };
            node.* = .{ .name = name, .attrs = attrs.items, .parent = open };
            if (open) |parent| try parent.children.append(arena, node) else root = node;
            if (node.attr("id")) |id| {
                const entry = try self.ids.getOrPut(arena, id);
                if (!entry.found_existing) entry.value_ptr.* = node;
            }
            if (closed) {
                if (open == null) break;
            } else {
                depth += 1;
                if (depth > max_depth) break;
                open = node;
            }
        }
    }
    return root;
}

fn addText(self: *SvgImage, parent: *Node, value: []const u8) !void {
    const node = try self.arena.create(Node);
    node.* = .{ .text = value, .parent = parent };
    try parent.children.append(self.arena, node);
}

fn localName(name: []const u8) []const u8 {
    const colon = std.mem.indexOfScalar(u8, name, ':') orelse return name;
    return name[colon + 1 ..];
}

fn skipSpace(in: []const u8, pos: *usize) void {
    while (pos.* < in.len and std.ascii.isWhitespace(in[pos.*])) pos.* += 1;
}

fn until(in: []const u8, pos: *usize, stops: []const u8) []const u8 {
    const start = pos.*;
    pos.* = std.mem.indexOfAnyPos(u8, in, start, stops) orelse in.len;
    return in[start..pos.*];
}

/// With XML's own entities and character references replaced.
fn unescape(arena: Allocator, in: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, in, '&') == null) return in;
    var out: std.ArrayList(u8) = .empty;
    var pos: usize = 0;
    while (pos < in.len) {
        const amp = std.mem.indexOfScalarPos(u8, in, pos, '&') orelse in.len;
        try out.appendSlice(arena, in[pos..amp]);
        if (amp == in.len) break;
        const end = std.mem.indexOfScalarPos(u8, in, amp, ';') orelse in.len;
        const name = in[amp + 1 .. end];
        const cp: ?u21 = if (std.mem.eql(u8, name, "amp")) '&' else if (std.mem.eql(u8, name, "lt")) '<' else if (std.mem.eql(u8, name, "gt")) '>' else if (std.mem.eql(u8, name, "quot")) '"' else if (std.mem.eql(u8, name, "apos")) '\'' else if (std.mem.startsWith(u8, name, "#x"))
            std.fmt.parseInt(u21, name[2..], 16) catch null
        else if (std.mem.startsWith(u8, name, "#"))
            std.fmt.parseInt(u21, name[1..], 10) catch null
        else
            null;
        var buf: [4]u8 = undefined;
        if (cp) |c| {
            const n = std.unicode.utf8Encode(c, &buf) catch 0;
            try out.appendSlice(arena, buf[0..n]);
        }
        pos = @min(end + 1, in.len);
    }
    return out.items;
}

// Style sheets ------------------------------------------------------------

/// One selector's declarations: compounds of a tag, classes and an id, with
/// descendant and child combinators.
const Rule = struct {
    selector: []const u8,
    declarations: []const u8,
    specificity: u32,
    order: u32,

    fn lessThan(_: void, a: Rule, b: Rule) bool {
        if (a.specificity != b.specificity) return a.specificity < b.specificity;
        return a.order < b.order;
    }

    fn matches(self: *const Rule, node: *const Node) bool {
        return matchFrom(self.selector, node);
    }

    /// Whether `selector`'s last compound is `node`, and what is before it
    /// some of its ancestors.
    fn matchFrom(selector: []const u8, node: *const Node) bool {
        const s = std.mem.trimEnd(u8, selector, " ");
        const at = if (std.mem.lastIndexOfAny(u8, s, " >")) |i| i + 1 else 0;
        if (!matchCompound(s[at..], node)) return false;
        const before = std.mem.trimEnd(u8, s[0..at], " ");
        if (before.len == 0) return true;
        if (before[before.len - 1] == '>') return matchFrom(before[0 .. before.len - 1], node.parent orelse return false);
        var up = node.parent;
        while (up) |p| : (up = p.parent) if (matchFrom(before, p)) return true;
        return false;
    }

    fn matchCompound(compound: []const u8, node: *const Node) bool {
        if (compound.len == 0) return false;
        var pos: usize = 0;
        while (pos < compound.len) {
            const kind = compound[pos];
            const start = if (kind == '.' or kind == '#') pos + 1 else pos;
            const end = std.mem.indexOfAnyPos(u8, compound, start, ".#") orelse compound.len;
            const name = compound[start..end];
            const ok = switch (kind) {
                '.' => node.hasClass(name),
                '#' => std.mem.eql(u8, node.attr("id") orelse "", name),
                else => std.mem.eql(u8, name, "*") or node.is(name),
            };
            if (!ok) return false;
            pos = end;
        }
        return true;
    }
};

fn parseSheet(arena: Allocator, css: []const u8, rules: *std.ArrayList(Rule)) !void {
    var clean: std.ArrayList(u8) = .empty;
    var parts = std.mem.splitSequence(u8, css, "/*");
    try clean.appendSlice(arena, parts.first());
    while (parts.next()) |part| {
        const end = std.mem.indexOf(u8, part, "*/") orelse continue;
        try clean.appendSlice(arena, part[end + 2 ..]);
    }
    for (clean.items) |*c| if (std.ascii.isWhitespace(c.*)) {
        c.* = ' ';
    };
    var rest: []const u8 = clean.items;
    while (std.mem.indexOfScalar(u8, rest, '{')) |start| {
        const end = std.mem.indexOfScalarPos(u8, rest, start, '}') orelse rest.len;
        const prelude = std.mem.trim(u8, rest[0..start], " ");
        const at_rule = prelude.len > 0 and prelude[0] == '@';
        if (!at_rule) {
            var selectors = std.mem.splitScalar(u8, prelude, ',');
            while (selectors.next()) |s_| {
                const s = std.mem.trim(u8, s_, " ");
                // Pseudo-classes and attribute selectors aren't modeled.
                if (s.len == 0 or std.mem.indexOfAny(u8, s, ":[+~") != null) continue;
                var specificity: u32 = 0;
                var compounds = std.mem.tokenizeAny(u8, s, " >");
                while (compounds.next()) |c| {
                    specificity += 0x10000 * @as(u32, @intCast(std.mem.count(u8, c, "#")));
                    specificity += 0x100 * @as(u32, @intCast(std.mem.count(u8, c, ".")));
                    if (std.ascii.isAlphabetic(c[0])) specificity += 1;
                }
                try rules.append(arena, .{
                    .selector = s,
                    .declarations = rest[start + 1 .. end],
                    .specificity = specificity,
                    .order = @intCast(rules.items.len),
                });
            }
        }
        rest = rest[@min(end + 1, rest.len)..];
    }
}

/// The last value `name` is declared with.
fn declared(declarations: []const u8, name: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    // A data: URL has semicolons of its own; none of the properties read
    // here takes one.
    var it = std.mem.tokenizeScalar(u8, declarations, ';');
    while (it.next()) |d| {
        const colon = std.mem.indexOfScalar(u8, d, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, d[0..colon], " \t\r\n"), name)) continue;
        var value = std.mem.trim(u8, d[colon + 1 ..], " \t\r\n");
        if (std.mem.endsWith(u8, value, "!important")) value = std.mem.trimEnd(u8, value[0 .. value.len - 10], " ");
        found = value;
    }
    return found;
}

/// Property `name` as set on `node` itself: its style attribute, then the
/// sheets, then a presentation attribute. Null for unset or `inherit`.
fn property(self: *const SvgImage, node: *const Node, name: []const u8) ?[]const u8 {
    const value = blk: {
        if (node.attr("style")) |style| if (declared(style, name)) |v| break :blk v;
        var i = self.rules.len;
        while (i > 0) {
            i -= 1;
            const rule = &self.rules[i];
            if (!rule.matches(node)) continue;
            if (declared(rule.declarations, name)) |v| break :blk v;
        }
        break :blk std.mem.trim(u8, node.attr(name) orelse return null, " \t\r\n");
    };
    return if (std.mem.eql(u8, value, "inherit")) null else value;
}

// Computed style ----------------------------------------------------------

const PaintValue = union(enum) {
    none,
    color: Color,
    /// A gradient's id, and the color when there is no such thing.
    server: struct { id: []const u8, fallback: ?Color },
};

/// The inherited properties.
const Style = struct {
    color: Color = .black,
    fill: PaintValue = .{ .color = .black },
    fill_opacity: f64 = 1,
    fill_rule: context2d.FillRule = .nonzero,
    clip_rule: context2d.FillRule = .nonzero,
    stroke: PaintValue = .none,
    stroke_opacity: f64 = 1,
    stroke_width: []const u8 = "1",
    stroke_linecap: @FieldType(context2d.State, "line_cap") = .butt,
    stroke_linejoin: @FieldType(context2d.State, "line_join") = .miter,
    stroke_miterlimit: f64 = 4,
    stroke_dasharray: []const u8 = "none",
    stroke_dashoffset: []const u8 = "0",
    visible: bool = true,
    font_size: f64 = 16,
    font_family: []const u8 = "serif",
    font_weight: []const u8 = "normal",
    italic: bool = false,
    anchor: enum { start, middle, end } = .start,
    rtl: bool = false,
    letter_spacing: []const u8 = "0px",
    preserve_space: bool = false,
};

fn number(value: []const u8) ?f64 {
    const v = std.fmt.parseFloat(f64, value) catch return null;
    return if (std.math.isFinite(v)) v else null;
}

fn opacityOf(value: []const u8) ?f64 {
    const v = if (std.mem.endsWith(u8, value, "%")) (number(value[0 .. value.len - 1]) orelse return null) / 100 else number(value) orelse return null;
    return std.math.clamp(v, 0, 1);
}

fn paintValue(value: []const u8, current: Color) ?PaintValue {
    if (std.ascii.eqlIgnoreCase(value, "none")) return .none;
    if (std.ascii.startsWithIgnoreCase(value, "url(")) {
        const end = std.mem.indexOfScalar(u8, value, ')') orelse return null;
        const rest = std.mem.trim(u8, value[end + 1 ..], " ");
        return .{ .server = .{
            .id = fragment(value[0 .. end + 1]) orelse return .none,
            .fallback = if (rest.len == 0) null else style_color.parse(rest, current),
        } };
    }
    return .{ .color = style_color.parse(value, current) orelse return null };
}

/// The id a url(#id) names.
fn fragment(value: []const u8) ?[]const u8 {
    if (!std.ascii.startsWithIgnoreCase(value, "url(")) return null;
    const end = std.mem.indexOfScalar(u8, value, ')') orelse return null;
    const url = std.mem.trim(u8, value[4..end], " \"'");
    return if (url.len > 1 and url[0] == '#') url[1..] else null;
}

fn styleOf(self: *const SvgImage, node: *const Node, parent: *const Style) Style {
    var s = parent.*;
    if (self.property(node, "color")) |v| s.color = style_color.parse(v, parent.color) orelse s.color;
    if (self.property(node, "fill")) |v| s.fill = paintValue(v, s.color) orelse s.fill;
    if (self.property(node, "stroke")) |v| s.stroke = paintValue(v, s.color) orelse s.stroke;
    if (self.property(node, "fill-opacity")) |v| s.fill_opacity = opacityOf(v) orelse s.fill_opacity;
    if (self.property(node, "stroke-opacity")) |v| s.stroke_opacity = opacityOf(v) orelse s.stroke_opacity;
    if (self.property(node, "fill-rule")) |v| s.fill_rule = if (std.mem.eql(u8, v, "evenodd")) .evenodd else .nonzero;
    if (self.property(node, "clip-rule")) |v| s.clip_rule = if (std.mem.eql(u8, v, "evenodd")) .evenodd else .nonzero;
    if (self.property(node, "stroke-width")) |v| s.stroke_width = v;
    if (self.property(node, "stroke-linecap")) |v| s.stroke_linecap = std.meta.stringToEnum(@TypeOf(s.stroke_linecap), v) orelse s.stroke_linecap;
    if (self.property(node, "stroke-linejoin")) |v| s.stroke_linejoin = std.meta.stringToEnum(@TypeOf(s.stroke_linejoin), v) orelse s.stroke_linejoin;
    if (self.property(node, "stroke-miterlimit")) |v| s.stroke_miterlimit = number(v) orelse s.stroke_miterlimit;
    if (self.property(node, "stroke-dasharray")) |v| s.stroke_dasharray = v;
    if (self.property(node, "stroke-dashoffset")) |v| s.stroke_dashoffset = v;
    if (self.property(node, "visibility")) |v| s.visible = std.mem.eql(u8, v, "visible");
    if (self.property(node, "font-size")) |v| s.font_size = fontSize(v, parent.font_size) orelse s.font_size;
    if (self.property(node, "font-family")) |v| s.font_family = v;
    if (self.property(node, "font-weight")) |v| s.font_weight = v;
    if (self.property(node, "font-style")) |v| s.italic = !std.mem.eql(u8, v, "normal");
    if (self.property(node, "letter-spacing")) |v| s.letter_spacing = if (std.mem.eql(u8, v, "normal")) "0px" else v;
    if (self.property(node, "text-anchor")) |v| s.anchor = std.meta.stringToEnum(@TypeOf(s.anchor), v) orelse s.anchor;
    if (self.property(node, "direction")) |v| s.rtl = std.mem.eql(u8, v, "rtl");
    if (node.attr("xml:space")) |v| s.preserve_space = std.mem.eql(u8, v, "preserve");
    if (self.property(node, "white-space")) |v| s.preserve_space = std.mem.startsWith(u8, v, "pre");
    return s;
}

fn fontSize(value: []const u8, parent: f64) ?f64 {
    if (number(value)) |v| return v;
    // The canvas' font parser knows the units and the keywords.
    var buf: [128]u8 = undefined;
    var out: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out);
    const shorthand = std.fmt.bufPrint(&buf, "{s} serif", .{value}) catch return null;
    return (text.parseFont(shorthand, parent, .{ 1920, 1080 }, &w) orelse return null).size;
}

/// Its size where the default one is `width` by `height`.
pub fn sizeIn(self: *const SvgImage, width: u32, height: u32) image_dimensions.Dimensions {
    return image_dimensions.svgImageIn(self.bytes, @floatFromInt(width), @floatFromInt(height)) orelse .{ .width = 0, .height = 0 };
}

// Drawing -----------------------------------------------------------------

const Box = struct { x: f64, y: f64, w: f64, h: f64 };

const Axis = enum { x, y, other };

const Painter = struct {
    image: *const SvgImage,
    /// Where it draws; its state is the painter's to change.
    core: *Core,
    exec: *const Execution,
    /// What percentages are of.
    viewport: [2]f64,
    drawn: usize = 0,

    fn length(self: *const Painter, value: []const u8, axis: Axis, style: *const Style) f64 {
        const v = std.mem.trim(u8, value, " \t\r\n");
        if (std.mem.endsWith(u8, v, "%")) {
            const share = (number(v[0 .. v.len - 1]) orelse return 0) / 100;
            const w, const h = self.viewport;
            return share * switch (axis) {
                .x => w,
                .y => h,
                .other => @sqrt((w * w + h * h) / 2),
            };
        }
        if (number(v)) |n| return n;
        var end = v.len;
        while (end > 0 and std.ascii.isAlphabetic(v[end - 1])) end -= 1;
        const n = number(v[0..end]) orelse return 0;
        const unit = v[end..];
        const units = [_]struct { []const u8, f64 }{
            .{ "px", 1 },                   .{ "pt", 4.0 / 3.0 },           .{ "pc", 16 },              .{ "in", 96 },
            .{ "cm", 96.0 / 2.54 },         .{ "mm", 96.0 / 25.4 },         .{ "em", style.font_size }, .{ "rem", 16 },
            .{ "ex", style.font_size / 2 }, .{ "ch", style.font_size / 2 },
        };
        for (units) |u| if (std.ascii.eqlIgnoreCase(unit, u[0])) return n * u[1];
        return 0;
    }

    fn attrLength(self: *const Painter, node: *const Node, name: []const u8, axis: Axis, style: *const Style) f64 {
        const value = self.image.property(node, name) orelse return 0;
        return self.length(value, axis, style);
    }

    fn transform(self: *Painter, m: Transform) !void {
        try self.core.transformBy(m.a, m.b, m.c, m.d, m.e, m.f);
    }

    fn unsupported(self: *Painter) void {
        self.exec.page.status.noteUnsupported(.canvas2d);
    }

    fn drawNode(self: *Painter, node: *const Node, parent: *const Style, depth: usize) anyerror!void {
        if (depth > max_depth or self.drawn >= max_drawn) return;
        self.drawn += 1;
        const container = isAny(node.name, &.{ "g", "a", "svg", "use", "switch" });
        if (!container and !isAny(node.name, &.{ "rect", "circle", "ellipse", "line", "polyline", "polygon", "path", "text", "image", "foreignObject" })) return;
        const image = self.image;
        if (image.property(node, "display")) |v| if (std.mem.eql(u8, v, "none")) return;
        if (node.is("foreignObject")) return self.unsupported();
        const style = image.styleOf(node, parent);

        try self.core.save();
        const viewport = self.viewport;
        defer {
            self.core.restore() catch {};
            self.viewport = viewport;
        }
        const own = parseTransform(image.property(node, "transform") orelse "") orelse Transform{};
        if (own.invert() == null) return;
        try self.transform(own);

        for ([_][]const u8{ "filter", "mask", "marker-start", "marker-mid", "marker-end" }) |name| {
            if (image.property(node, name)) |v| if (!std.mem.eql(u8, v, "none")) self.unsupported();
        }
        if (image.property(node, "clip-path")) |v| {
            if (fragment(v)) |id| if (image.ids.get(id)) |c| if (c.is("clipPath")) try self.clipTo(c, node, &style);
        }

        const opacity = if (image.property(node, "opacity")) |v| opacityOf(v) orelse 1 else 1;
        if (opacity == 0) return;
        if (opacity < 1 and (container or !self.isOneDraw(node, &style))) {
            var group = try self.core.beginGroup(image.arena);
            const outer = self.core;
            self.core = &group;
            defer self.core = outer;
            try self.drawContents(node, &style, 1, depth);
            return outer.endGroup(&group, opacity);
        }
        try self.drawContents(node, &style, opacity, depth);
    }

    /// Whether a layer around `node` would hold a single draw, which then
    /// takes the layer's opacity itself.
    fn isOneDraw(self: *const Painter, node: *const Node, style: *const Style) bool {
        _ = self;
        if (node.is("image")) return true;
        if (node.is("text")) return false;
        return style.fill == .none or style.stroke == .none;
    }

    fn drawContents(self: *Painter, node: *const Node, style: *const Style, opacity: f64, depth: usize) !void {
        if (node.is("svg")) {
            const x = self.attrLength(node, "x", .x, style);
            const y = self.attrLength(node, "y", .y, style);
            const w = if (self.image.property(node, "width")) |v| self.lengthOrAuto(v, .x, style) else self.viewport[0];
            const h = if (self.image.property(node, "height")) |v| self.lengthOrAuto(v, .y, style) else self.viewport[1];
            return self.drawViewport(node, style, .{ .x = x, .y = y, .w = w, .h = h }, depth);
        }
        if (node.is("use")) return self.drawUse(node, style, depth);
        if (node.is("switch")) {
            for (node.children.items) |c| if (c.name.len > 0) return self.drawNode(c, style, depth + 1);
            return;
        }
        if (isAny(node.name, &.{ "g", "a" })) return self.drawChildren(node, style, depth);
        if (!style.visible) return;
        if (node.is("text")) return self.drawText(node, style, opacity);
        if (node.is("image")) return self.drawRaster(node, style, opacity);
        try self.drawShape(node, style, opacity);
    }

    fn lengthOrAuto(self: *const Painter, value: []const u8, axis: Axis, style: *const Style) f64 {
        if (std.mem.eql(u8, value, "auto")) return self.viewport[if (axis == .x) 0 else 1];
        return self.length(value, axis, style);
    }

    fn drawChildren(self: *Painter, node: *const Node, style: *const Style, depth: usize) !void {
        for (node.children.items) |c| {
            if (c.name.len > 0) try self.drawNode(c, style, depth + 1);
        }
    }

    /// An svg or symbol element's contents, in the box its viewBox maps to.
    fn drawViewport(self: *Painter, node: *const Node, style: *const Style, box: Box, depth: usize) !void {
        if (!(box.w > 0 and box.h > 0)) return;
        const view = viewBoxOf(node);
        if (view) |v| if (!(v.w > 0 and v.h > 0)) return;
        const overflow = self.image.property(node, "overflow") orelse "hidden";
        if (node.parent == null or (!std.mem.eql(u8, overflow, "visible") and !std.mem.eql(u8, overflow, "auto"))) {
            var path: Path2D = .{};
            try builderOf(&path, self.image.arena).rect(box.x, box.y, box.w, box.h);
            try self.core.clip(self.image.arena, &path, .nonzero);
        }
        if (box.x != 0 or box.y != 0) try self.transform(.translate(box.x, box.y));
        if (view) |v| {
            try self.transform(fitted(v, box.w, box.h, node.attr("preserveAspectRatio") orelse ""));
            self.viewport = .{ v.w, v.h };
        } else self.viewport = .{ box.w, box.h };
        try self.drawChildren(node, style, depth);
    }

    fn drawUse(self: *Painter, node: *const Node, style: *const Style, depth: usize) !void {
        const href = node.href() orelse return;
        if (href.len < 2 or href[0] != '#') return;
        const target = self.image.ids.get(href[1..]) orelse return;
        // One of its own ancestors: endless.
        var up: ?*const Node = node;
        while (up) |n| : (up = n.parent) if (n == target) return;
        const x = self.attrLength(node, "x", .x, style);
        const y = self.attrLength(node, "y", .y, style);
        if (x != 0 or y != 0) try self.transform(.translate(x, y));
        if (!target.is("symbol") and !target.is("svg")) return self.drawNode(target, style, depth + 1);
        if (target.is("svg") and node.attr("width") == null and node.attr("height") == null) return self.drawNode(target, style, depth + 1);
        const inner = self.image.styleOf(target, style);
        const w = if (node.attr("width")) |v| self.lengthOrAuto(v, .x, style) else self.viewport[0];
        const h = if (node.attr("height")) |v| self.lengthOrAuto(v, .y, style) else self.viewport[1];
        try self.drawViewport(target, &inner, .{ .x = 0, .y = 0, .w = w, .h = h }, depth + 1);
    }

    // Shapes

    const Shape = union(enum) {
        rect: Box,
        /// A circle or an ellipse, by its box.
        oval: Box,
        path,

        fn box(self: Shape) ?Box {
            return switch (self) {
                .rect, .oval => |b| b,
                .path => null,
            };
        }
    };

    /// `node`'s outline into `out`, or null when it has none.
    fn outline(self: *Painter, node: *const Node, style: *const Style, out: *Path2D) !?Shape {
        const arena = self.image.arena;
        const b = builderOf(out, arena);
        if (node.is("rect")) {
            const box: Box = .{
                .x = self.attrLength(node, "x", .x, style),
                .y = self.attrLength(node, "y", .y, style),
                .w = self.attrLength(node, "width", .x, style),
                .h = self.attrLength(node, "height", .y, style),
            };
            if (!(box.w > 0 and box.h > 0)) return null;
            const rx_ = self.radius(node, "rx", .x, style);
            const ry_ = self.radius(node, "ry", .y, style);
            const rx = @min(rx_ orelse ry_ orelse 0, box.w / 2);
            const ry = @min(ry_ orelse rx_ orelse 0, box.h / 2);
            if (rx > 0 and ry > 0) {
                const r: skgeom.Rect = .{ .left = f32From(box.x), .top = f32From(box.y), .right = f32From(box.x) + f32From(box.w), .bottom = f32From(box.y) + f32From(box.h) };
                try out._path.sk.builder.addRRect(arena, r, @splat(.{ .x = f32From(rx), .y = f32From(ry) }), .cw, 0);
                out._path.sk.convex = true;
                try out._path.roundRect(arena, .{}, box.x, box.y, box.w, box.h, @splat(.{ .x = rx, .y = ry }));
                return .path;
            }
            try b.rect(box.x, box.y, box.w, box.h);
            return .{ .rect = box };
        }
        const circle = node.is("circle");
        if (circle or node.is("ellipse")) {
            const cx = self.attrLength(node, "cx", .x, style);
            const cy = self.attrLength(node, "cy", .y, style);
            const rx = if (circle) self.attrLength(node, "r", .other, style) else self.radius(node, "rx", .x, style) orelse self.radius(node, "ry", .y, style) orelse 0;
            const ry = if (circle) rx else self.radius(node, "ry", .y, style) orelse rx;
            if (!(rx > 0 and ry > 0)) return null;
            const box: Box = .{ .x = cx - rx, .y = cy - ry, .w = rx * 2, .h = ry * 2 };
            const oval: skgeom.Rect = .{ .left = f32From(box.x), .top = f32From(box.y), .right = f32From(box.x) + f32From(box.w), .bottom = f32From(box.y) + f32From(box.h) };
            try out._path.sk.builder.addOval(arena, oval, .cw, 1);
            out._path.sk.convex = true;
            try out._path.ellipseArc(arena, .{}, cx, cy, rx, ry, 0, 0, 2 * std.math.pi);
            return .{ .oval = box };
        }
        if (node.is("line")) {
            try b.moveTo(self.attrLength(node, "x1", .x, style), self.attrLength(node, "y1", .y, style));
            try b.lineTo(self.attrLength(node, "x2", .x, style), self.attrLength(node, "y2", .y, style));
            return .path;
        }
        if (node.is("path")) {
            var d = self.image.property(node, "d") orelse return null;
            if (std.mem.startsWith(u8, d, "path(")) d = std.mem.trim(u8, d[5..], " \"')");
            try out._path.parseSvg(arena, d);
            return if (out._path.isEmpty()) null else .path;
        }
        const nums = try numbers(arena, node.attr("points") orelse return null);
        if (nums.len < 2) return null;
        try b.moveTo(nums[0], nums[1]);
        var i: usize = 2;
        while (i + 1 < nums.len) : (i += 2) try b.lineTo(nums[i], nums[i + 1]);
        if (node.is("polygon")) try b.closePath();
        return .path;
    }

    fn radius(self: *const Painter, node: *const Node, name: []const u8, axis: Axis, style: *const Style) ?f64 {
        const v = self.image.property(node, name) orelse return null;
        if (std.mem.eql(u8, v, "auto")) return null;
        const r = self.length(v, axis, style);
        return if (r >= 0) r else null;
    }

    fn drawShape(self: *Painter, node: *const Node, style: *const Style, opacity: f64) !void {
        const arena = self.image.arena;
        const core = self.core;
        var path: Path2D = .{};
        const shape = (try self.outline(node, style, &path)) orelse return;
        const box = shape.box() orelse try pathBox(arena, &path._path);
        if (!node.is("line")) if (try self.paintStyle(style.fill, style, box)) |fill| {
            core.state.fill_style = fill;
            core.state.global_alpha = alphaOf(fill, style.fill_opacity * opacity);
            switch (shape) {
                .rect => |r| try core.fillRect(arena, r.x, r.y, r.w, r.h, self.exec),
                else => try core.fill(arena, &path, style.fill_rule, self.exec),
            }
        };
        if (try self.paintStyle(style.stroke, style, box)) |stroke| {
            if (!try self.setStroke(style)) return;
            core.state.stroke_style = stroke;
            core.state.global_alpha = alphaOf(stroke, style.stroke_opacity * opacity);
            switch (shape) {
                .rect => |r| try core.strokeRect(arena, r.x, r.y, r.w, r.h, self.exec),
                else => try core.stroke(arena, &path, self.exec),
            }
        }
    }

    /// The line style. False for a stroke of no width.
    fn setStroke(self: *Painter, style: *const Style) !bool {
        const state = &self.core.state;
        const width = self.length(style.stroke_width, .other, style);
        if (!(width > 0)) return false;
        state.line_width = width;
        state.line_cap = style.stroke_linecap;
        state.line_join = style.stroke_linejoin;
        state.miter_limit = style.stroke_miterlimit;
        state.dash_offset = self.length(style.stroke_dashoffset, .other, style);
        var dashes: std.ArrayList(f64) = .empty;
        if (!std.mem.eql(u8, style.stroke_dasharray, "none")) {
            var it = std.mem.tokenizeAny(u8, style.stroke_dasharray, " ,\t\r\n");
            while (it.next()) |v| try dashes.append(self.image.arena, self.length(v, .other, style));
        }
        state.dash_len = 0;
        state.dash_overflow = null;
        try self.core.setLineDash(dashes.items, self.exec);
        return true;
    }

    // Paint servers

    /// `value` as a canvas style, null for nothing. `box` is the shape's.
    fn paintStyle(self: *Painter, value: PaintValue, s: *const Style, box: Box) !?context2d.Style {
        switch (value) {
            .none => return null,
            .color => |c| return .{ .color = c },
            .server => |server| {
                const node = self.image.ids.get(server.id);
                if (node) |n| {
                    if (n.is("linearGradient") or n.is("radialGradient")) return self.gradientStyle(n, s, box);
                    if (n.is("pattern")) {
                        self.unsupported();
                        return null;
                    }
                }
                return .{ .color = server.fallback orelse return null };
            },
        }
    }

    const Chain = struct {
        nodes: [16]*const Node = undefined,
        len: usize = 0,

        /// A gradient and those it takes what it lacks from.
        fn of(image: *const SvgImage, first: *const Node) Chain {
            var self: Chain = .{};
            var node = first;
            while (self.len < self.nodes.len) {
                for (self.nodes[0..self.len]) |n| if (n == node) return self;
                self.nodes[self.len] = node;
                self.len += 1;
                const href = node.href() orelse break;
                if (href.len < 2 or href[0] != '#') break;
                node = image.ids.get(href[1..]) orelse break;
                if (!node.is("linearGradient") and !node.is("radialGradient")) break;
            }
            return self;
        }

        fn attr(self: *const Chain, name: []const u8) ?[]const u8 {
            for (self.nodes[0..self.len]) |n| if (n.attr(name)) |v| return v;
            return null;
        }
    };

    fn gradientStyle(self: *Painter, node: *const Node, s: *const Style, box: Box) !?context2d.Style {
        const arena = self.image.arena;
        const chain = Chain.of(self.image, node);
        const by_box = !std.mem.eql(u8, chain.attr("gradientUnits") orelse "objectBoundingBox", "userSpaceOnUse");
        if (by_box and !(box.w > 0 and box.h > 0)) return null;

        var stops: std.ArrayList(gradient.Stop) = .empty;
        for (chain.nodes[0..chain.len]) |n| {
            var last: f32 = 0;
            for (n.children.items) |c| {
                if (!c.is("stop")) continue;
                const color = if (self.image.property(c, "stop-color")) |v| style_color.parse(v, s.color) orelse Color.black else Color.black;
                const alpha = if (self.image.property(c, "stop-opacity")) |v| opacityOf(v) orelse 1 else 1;
                const offset = if (c.attr("offset")) |v| opacityOf(std.mem.trim(u8, v, " ")) orelse 0 else 0;
                last = @max(last, f32From(offset));
                try stops.append(arena, .{ .offset = last, .color = color.extended() ++ [1]f32{color.a * f32From(alpha)}, .legacy = color.css() == null });
            }
            if (stops.items.len > 0) break;
        }
        if (stops.items.len == 0) return null;
        const end = stops.items[stops.items.len - 1].color;
        const solid: context2d.Style = .{ .color = .{ .r = end[0], .g = end[1], .b = end[2], .a = end[3] } };
        if (stops.items.len == 1) return solid;

        const at = struct {
            fn at(p: *const Painter, c: *const Chain, name: []const u8, default: []const u8, axis: Axis, units: bool, st: *const Style) f64 {
                const v = c.attr(name) orelse default;
                if (!units) return p.length(v, axis, st);
                return if (std.mem.endsWith(u8, v, "%")) (number(v[0 .. v.len - 1]) orelse 0) / 100 else number(v) orelse 0;
            }
        }.at;
        const kind: gradient.Kind = if (node.is("linearGradient")) .{ .linear = .{
            .x0 = at(self, &chain, "x1", "0%", .x, by_box, s),
            .y0 = at(self, &chain, "y1", "0%", .y, by_box, s),
            .x1 = at(self, &chain, "x2", "100%", .x, by_box, s),
            .y1 = at(self, &chain, "y2", "0%", .y, by_box, s),
        } } else blk: {
            const cx = at(self, &chain, "cx", "50%", .x, by_box, s);
            const cy = at(self, &chain, "cy", "50%", .y, by_box, s);
            break :blk .{ .radial = .{
                .x0 = if (chain.attr("fx") != null) at(self, &chain, "fx", "", .x, by_box, s) else cx,
                .y0 = if (chain.attr("fy") != null) at(self, &chain, "fy", "", .y, by_box, s) else cy,
                .r0 = at(self, &chain, "fr", "0%", .other, by_box, s),
                .x1 = cx,
                .y1 = cy,
                .r1 = at(self, &chain, "r", "50%", .other, by_box, s),
            } };
        };
        switch (kind) {
            .linear => |l| if (l.x0 == l.x1 and l.y0 == l.y1) return solid,
            .radial => |r| if (!(r.r1 > 0)) return solid,
            .conic => unreachable,
        }

        var local: Transform = .{};
        if (by_box) local = .{ .a = box.w, .b = 0, .c = 0, .d = box.h, .e = box.x, .f = box.y };
        if (chain.attr("gradientTransform")) |v| local = local.multiply(parseTransform(v) orelse Transform{});
        const g = try arena.create(CanvasGradient);
        g.* = .{ ._kind = kind, ._stops = stops, ._local = .{
            .sx = f32From(local.a),
            .ky = f32From(local.b),
            .kx = f32From(local.c),
            .sy = f32From(local.d),
            .tx = f32From(local.e),
            .ty = f32From(local.f),
        } };
        if (chain.attr("spreadMethod")) |v| g._spread = std.meta.stringToEnum(gradient.Spread, v) orelse .pad;
        return .{ .gradient = g };
    }

    /// Clips to a clipPath's shapes, all of them together.
    fn clipTo(self: *Painter, clip_: *const Node, node: *const Node, s: *const Style) !void {
        const arena = self.image.arena;
        const inherited = self.image.styleOf(clip_, &.{});
        var units = parseTransform(clip_.attr("transform") orelse "") orelse Transform{};
        if (std.mem.eql(u8, clip_.attr("clipPathUnits") orelse "", "objectBoundingBox")) {
            var own: Path2D = .{};
            const shape = (try self.outline(node, s, &own)) orelse return self.unsupported();
            const box = shape.box() orelse try pathBox(arena, &own._path);
            units = (Transform{ .a = box.w, .b = 0, .c = 0, .d = box.h, .e = box.x, .f = box.y }).multiply(units);
        }
        var all: Path2D = .{};
        var rule: context2d.FillRule = .nonzero;
        for (clip_.children.items) |c| {
            if (c.name.len == 0) continue;
            const cs = self.image.styleOf(c, &inherited);
            if (!cs.visible) continue;
            var one: Path2D = .{};
            const shape = if (c.is("text") or c.is("use")) null else try self.outline(c, &cs, &one);
            if (shape == null) {
                if (c.is("text") or c.is("use")) self.unsupported();
                continue;
            }
            rule = cs.clip_rule;
            const t = units.multiply(parseTransform(self.image.property(c, "transform") orelse "") orelse Transform{});
            try all._path.append(arena, &one._path, t);
        }
        try self.core.clip(arena, &all, rule);
    }

    // Text and images

    /// A stretch of characters with one style and at most one position of
    /// its own.
    const Piece = struct {
        text: []const u8,
        style: Style,
        x: ?f64 = null,
        y: ?f64 = null,
        dx: f64 = 0,
        dy: f64 = 0,
        width: f64 = 0,
    };

    fn drawText(self: *Painter, node: *const Node, s: *const Style, opacity: f64) !void {
        const arena = self.image.arena;
        var pieces: std.ArrayList(Piece) = .empty;
        var spaced = true;
        try self.collect(node, s, &pieces, &spaced);
        if (pieces.items.len > 0) {
            // What is left of the space before the end tag.
            const last = &pieces.items[pieces.items.len - 1];
            if (!last.style.preserve_space) last.text = std.mem.trimEnd(u8, last.text, " ");
        }
        for (pieces.items) |*p| {
            try self.setFont(&p.style);
            p.width = (try self.core.layoutText(arena, p.text)).width;
        }
        var x: f64 = 0;
        var y: f64 = 0;
        for (pieces.items, 0..) |*p, i| {
            if (i == 0 or p.x != null or p.y != null) {
                x = p.x orelse x;
                y = p.y orelse y;
                // An anchored chunk runs to the next position.
                var total: f64 = p.width;
                for (pieces.items[i + 1 ..]) |*q| {
                    if (q.x != null or q.y != null) break;
                    total += q.dx + q.width;
                }
                x -= switch (p.style.anchor) {
                    .start => if (p.style.rtl) total else 0,
                    .middle => total / 2,
                    .end => if (p.style.rtl) 0 else total,
                };
            }
            x += p.dx;
            y += p.dy;
            if (p.style.visible) try self.drawPiece(p, x, y, opacity);
            x += p.width;
        }
    }

    fn drawPiece(self: *Painter, p: *const Piece, x: f64, y: f64, opacity: f64) !void {
        const arena = self.image.arena;
        const core = self.core;
        try self.setFont(&p.style);
        const box: Box = .{ .x = x, .y = y - p.style.font_size, .w = p.width, .h = p.style.font_size };
        if (try self.paintStyle(p.style.fill, &p.style, box)) |fill| {
            core.state.fill_style = fill;
            core.state.global_alpha = alphaOf(fill, p.style.fill_opacity * opacity);
            try core.drawText(arena, p.text, x, y, null, .fill, self.exec);
        }
        if (try self.paintStyle(p.style.stroke, &p.style, box)) |stroke| {
            if (!try self.setStroke(&p.style)) return;
            core.state.stroke_style = stroke;
            core.state.global_alpha = alphaOf(stroke, p.style.stroke_opacity * opacity);
            try core.drawText(arena, p.text, x, y, null, .stroke, self.exec);
        }
    }

    fn setFont(self: *Painter, s: *const Style) !void {
        const state = &self.core.state;
        const font = try std.fmt.allocPrint(self.image.arena, "{s}{s} {d}px {s}", .{ if (s.italic) "italic " else "", s.font_weight, s.font_size, s.font_family });
        try self.core.setFont(font, self.exec);
        state.direction = if (s.rtl) .rtl else .ltr;
        state.text_align = .left;
        var out: [64]u8 = undefined;
        var w: std.Io.Writer = .fixed(&out);
        const spacing = if (number(s.letter_spacing) != null) try std.fmt.allocPrint(self.image.arena, "{s}px", .{s.letter_spacing}) else s.letter_spacing;
        state.letter_gap = text.parseSpacing(spacing, &w) orelse .{};
    }

    /// The text of `node` and its tspans, cut where a character has a
    /// position of its own.
    fn collect(self: *Painter, node: *const Node, s: *const Style, out: *std.ArrayList(Piece), spaced: *bool) !void {
        const arena = self.image.arena;
        const xs = try self.lengths(node, "x", .x, s);
        const ys = try self.lengths(node, "y", .y, s);
        const dxs = try self.lengths(node, "dx", .x, s);
        const dys = try self.lengths(node, "dy", .y, s);
        const placed = @max(@max(xs.len, ys.len), @max(dxs.len, dys.len));
        var count: usize = 0;
        for (node.children.items) |c| {
            if (c.name.len > 0) {
                if (!c.is("tspan") and !c.is("a")) {
                    if (c.is("textPath")) self.unsupported();
                    continue;
                }
                const cs = self.image.styleOf(c, s);
                const from = out.items.len;
                if (self.image.property(c, "display")) |v| if (std.mem.eql(u8, v, "none")) continue;
                try self.collect(c, &cs, out, spaced);
                // An element's position waits for its first character,
                // wherever that is.
                if (count == 0 and placed > 0 and out.items.len > from) {
                    const first = &out.items[from];
                    if (first.x == null and xs.len > 0) first.x = xs[0];
                    if (first.y == null and ys.len > 0) first.y = ys[0];
                    if (dxs.len > 0) first.dx += dxs[0];
                    if (dys.len > 0) first.dy += dys[0];
                    count = 1;
                }
                continue;
            }
            var clean: std.ArrayList(u8) = .empty;
            for (c.text) |ch| {
                const space = std.ascii.isWhitespace(ch);
                if (space and !s.preserve_space) {
                    if (spaced.*) continue;
                }
                try clean.append(arena, if (space) ' ' else ch);
                spaced.* = space;
            }
            var rest: []const u8 = clean.items;
            while (rest.len > 0) {
                // The characters after the last position go together.
                const n = if (count + 1 < placed) std.unicode.utf8ByteSequenceLength(rest[0]) catch 1 else rest.len;
                try out.append(arena, .{
                    .text = rest[0..@min(n, rest.len)],
                    .style = s.*,
                    .x = if (count < xs.len) xs[count] else null,
                    .y = if (count < ys.len) ys[count] else null,
                    .dx = if (count < dxs.len) dxs[count] else 0,
                    .dy = if (count < dys.len) dys[count] else 0,
                });
                rest = rest[@min(n, rest.len)..];
                count += 1;
            }
        }
    }

    fn lengths(self: *const Painter, node: *const Node, name: []const u8, axis: Axis, s: *const Style) ![]const f64 {
        var out: std.ArrayList(f64) = .empty;
        var it = std.mem.tokenizeAny(u8, node.attr(name) orelse return &.{}, " ,\t\r\n");
        while (it.next()) |v| try out.append(self.image.arena, self.length(v, axis, s));
        return out.items;
    }

    /// An image element: only a data: URL loads inside an image.
    fn drawRaster(self: *Painter, node: *const Node, s: *const Style, opacity: f64) !void {
        const arena = self.image.arena;
        const href = node.href() orelse return;
        const bytes = (try dataUrl(arena, href)) orelse return;
        const decoded = (try image_codec.decode(arena, bytes, true)) orelse return self.unsupported();
        const iw: f64 = @floatFromInt(decoded.width);
        const ih: f64 = @floatFromInt(decoded.height);
        const w_ = self.image.property(node, "width");
        const h_ = self.image.property(node, "height");
        var w = if (w_) |v| self.length(v, .x, s) else iw;
        var h = if (h_) |v| self.length(v, .y, s) else ih;
        if (w_ == null and h_ != null) w = h * iw / ih;
        if (h_ == null and w_ != null) h = w * ih / iw;
        if (!(w > 0 and h > 0)) return;
        const x = self.attrLength(node, "x", .x, s);
        const y = self.attrLength(node, "y", .y, s);
        const t = fitted(.{ .x = 0, .y = 0, .w = iw, .h = ih }, w, h, node.attr("preserveAspectRatio") orelse "");
        // Of an image larger than its box, the part inside.
        const sx = @max(0, -t.e / t.a);
        const sy = @max(0, -t.f / t.d);
        const sw = @min(iw - 2 * sx, iw);
        const sh = @min(ih - 2 * sy, ih);
        self.core.state.global_alpha = f32From(opacity);
        try self.core.drawImage(arena, .{
            .bitmap = .{ .width = decoded.width, .height = decoded.height, .pixels = decoded.pixels },
            .tainted = false,
            .decoded = true,
        }, sx, sy, sw, sh, x + @max(0, t.e), y + @max(0, t.f), sw * t.a, sh * t.d, self.exec);
    }
};

/// Draws the image with `core`, whose transform takes the image's own
/// pixels to the canvas. `core`'s drawing state is left changed.
pub fn paint(self: *const SvgImage, core: *Core, exec: *const Execution) !void {
    var painter: Painter = .{ .image = self, .core = core, .exec = exec, .viewport = .{ self.width, self.height } };
    const image = self;
    const node = self.root;
    if (image.property(node, "display")) |v| if (std.mem.eql(u8, v, "none")) return;
    const style = self.styleOf(node, &.{});
    core.state.smoothing_quality = .medium;
    try painter.drawViewport(node, &style, .{ .x = 0, .y = 0, .w = self.width, .h = self.height }, 0);
}

/// A shader's paint is black with its alpha in 8 bits.
fn alphaOf(style: context2d.Style, alpha: f64) f64 {
    if (style == .color) return f32From(alpha);
    return @as(f32, @floatFromInt(style_color.toByte(f32From(alpha)))) * (1.0 / 255.0);
}

fn builderOf(path: *Path2D, arena: Allocator) context2d.PathBuilder {
    return .{ .path = &path._path, .allocator = arena, .transform = .{} };
}

fn isAny(name: []const u8, names: []const []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, name, n)) return true;
    return false;
}

fn f32From(v: f64) f32 {
    return @floatCast(std.math.clamp(v, -std.math.floatMax(f32), std.math.floatMax(f32)));
}

fn pathBox(arena: Allocator, path: *const Path) !Box {
    var polys: Path.Polygons = .{};
    try path.flatten(arena, .{}, 0.001, &polys);
    const b = polys.bounds() orelse return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    return .{ .x = b.x0, .y = b.y0, .w = b.x1 - b.x0, .h = b.y1 - b.y0 };
}

fn numbers(arena: Allocator, value: []const u8) ![]const f64 {
    var out: std.ArrayList(f64) = .empty;
    var pos: usize = 0;
    while (pos < value.len) {
        const c = value[pos];
        if (std.ascii.isWhitespace(c) or c == ',') {
            pos += 1;
            continue;
        }
        // Numbers may touch: "1-2", "1.5.5".
        const start = pos;
        if (c == '+' or c == '-') pos += 1;
        var dot = false;
        while (pos < value.len) : (pos += 1) {
            const ch = value[pos];
            if (std.ascii.isDigit(ch)) continue;
            if (ch == '.' and !dot) {
                dot = true;
                continue;
            }
            if ((ch == 'e' or ch == 'E') and pos + 1 < value.len) {
                if (value[pos + 1] == '-' or value[pos + 1] == '+') pos += 1;
                dot = true;
                continue;
            }
            break;
        }
        try out.append(arena, number(value[start..pos]) orelse break);
    }
    return out.items;
}

fn viewBoxOf(node: *const Node) ?Box {
    var nums: [4]f64 = undefined;
    var it = std.mem.tokenizeAny(u8, node.attr("viewBox") orelse return null, " ,\t\r\n");
    for (&nums) |*n| n.* = number(it.next() orelse return null) orelse return null;
    if (it.next() != null) return null;
    return .{ .x = nums[0], .y = nums[1], .w = nums[2], .h = nums[3] };
}

/// What takes `view` to a box `w` by `h` at the origin, by a
/// preserveAspectRatio.
fn fitted(view: Box, w: f64, h: f64, ratio: []const u8) Transform {
    var it = std.mem.tokenizeAny(u8, ratio, " \t\r\n");
    const alignment = it.next() orelse "xMidYMid";
    var sx = w / view.w;
    var sy = h / view.h;
    if (std.mem.eql(u8, alignment, "none")) return .{ .a = sx, .b = 0, .c = 0, .d = sy, .e = -view.x * sx, .f = -view.y * sy };
    const slice = std.mem.eql(u8, it.next() orelse "meet", "slice");
    const s = if (slice) @max(sx, sy) else @min(sx, sy);
    sx = s;
    sy = s;
    const share = struct {
        fn share(value: []const u8, comptime axis: u8) f64 {
            const at = std.mem.indexOfScalar(u8, value, axis) orelse return 0.5;
            const rest = value[at + 1 ..];
            return if (std.mem.startsWith(u8, rest, "Min")) 0 else if (std.mem.startsWith(u8, rest, "Max")) 1 else 0.5;
        }
    }.share;
    return .{
        .a = s,
        .b = 0,
        .c = 0,
        .d = s,
        .e = (w - view.w * s) * share(alignment, 'x') - view.x * s,
        .f = (h - view.h * s) * share(alignment, 'Y') - view.y * s,
    };
}

/// An SVG transform list, or null when it isn't one.
fn parseTransform(value: []const u8) ?Transform {
    var out: Transform = .{};
    var it: DOMMatrixReadOnly.TransformFunctionIterator = .{ .input = value, .allow_comma = true };
    while (it.next() catch return null) |f| {
        const m = (DOMMatrixReadOnly.parseTransformFunction(f, .svg) catch return null).matrix;
        out = out.multiply(.{ .a = m[0], .b = m[1], .c = m[4], .d = m[5], .e = m[12], .f = m[13] });
    }
    return out;
}

fn dataUrl(arena: Allocator, url_: []const u8) !?[]const u8 {
    const url = std.mem.trim(u8, url_, " \t\r\n");
    if (!std.ascii.startsWithIgnoreCase(url, "data:")) return null;
    const comma = std.mem.indexOfScalar(u8, url, ',') orelse return null;
    const data = std.Uri.percentDecodeInPlace(try arena.dupe(u8, url[comma + 1 ..]));
    if (!std.ascii.endsWithIgnoreCase(url[0..comma], ";base64")) return data;
    var packed_: std.ArrayList(u8) = .empty;
    for (data) |c| if (!std.ascii.isWhitespace(c) and c != '=') try packed_.append(arena, c);
    const decoder = std.base64.standard_no_pad.Decoder;
    const out = try arena.alloc(u8, decoder.calcSizeForSlice(packed_.items) catch return null);
    decoder.decode(out, packed_.items) catch return null;
    return out;
}

const testing = std.testing;

test "canvas.SvgImage: a document" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const image = (try parse(arena.allocator(),
        \\<?xml version="1.0"?><!-- <a> -->
        \\<svg xmlns="http://www.w3.org/2000/svg"><style>g > .a, #b { fill: red } rect { fill: blue; stroke: lime }</style>
        \\<g><rect class="x a" width="5"/></g><rect id="b" style="stroke:#123"/><text>a &lt;&#x62;</text></svg>
    , 30, 20)).?;
    const root = image.root;
    try testing.expect(root.is("svg"));
    var kids: [4]*Node = undefined;
    var n: usize = 0;
    for (root.children.items) |c| if (c.name.len > 0) {
        kids[n] = c;
        n += 1;
    };
    try testing.expectEqual(4, n);
    const rect = kids[1].children.items[0];
    try testing.expectEqualStrings("red", image.property(rect, "fill").?);
    try testing.expectEqualStrings("lime", image.property(rect, "stroke").?);
    try testing.expectEqualStrings("5", image.property(rect, "width").?);
    try testing.expectEqualStrings("red", image.property(kids[2], "fill").?);
    try testing.expectEqualStrings("#123", image.property(kids[2], "stroke").?);
    try testing.expectEqualStrings("a <b", kids[3].children.items[0].text);
}

test "canvas.SvgImage: numbers, boxes and URLs" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualSlices(f64, &.{ 1, -2, 1.5, 0.5, 100 }, try numbers(a, "1-2 1.5.5,1e2"));
    try testing.expectEqual(Transform{ .a = 2, .b = 0, .c = 0, .d = 2, .e = 10, .f = 0 }, fitted(.{ .x = 0, .y = 0, .w = 10, .h = 10 }, 40, 20, ""));
    try testing.expectEqual(Transform{ .a = 4, .b = 0, .c = 0, .d = 4, .e = 0, .f = -20 }, fitted(.{ .x = 0, .y = 0, .w = 10, .h = 10 }, 40, 20, "xMidYMax slice"));
    try testing.expectEqualStrings("hi", (try dataUrl(a, "data:;base64,aG%6B=")).?[0..2]);
    try testing.expectEqual(null, try dataUrl(a, "https://a/b.png"));
}
