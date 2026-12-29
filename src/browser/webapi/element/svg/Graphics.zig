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
const Node = @import("../../Node.zig");
const Element = @import("../../Element.zig");
const Factory = @import("../../../Factory.zig");
const DOMRect = @import("../../DOMRect.zig");
const DOMMatrix = @import("../../DOMMatrix.zig");
const DOMMatrixReadOnly = @import("../../DOMMatrixReadOnly.zig");
const SvgElement = @import("../Svg.zig");
const AnimatedTransformList = @import("../../svg/AnimatedTransformList.zig");
const PathData = @import("../../svg/PathData.zig");
const FloatRect = PathData.FloatRect;
const StringList = @import("../../svg/StringList.zig");

pub const Svg = @import("Svg.zig");
pub const G = @import("G.zig");
pub const A = @import("A.zig");
pub const Use = @import("Use.zig");
pub const Image = @import("Image.zig");
pub const Defs = @import("Defs.zig");
pub const Symbol = @import("Symbol.zig");
pub const Switch = @import("Switch.zig");
pub const ForeignObject = @import("ForeignObject.zig");
pub const TextContent = @import("TextContent.zig");
pub const Geometry = @import("Geometry.zig");

const Graphics = @This();

pub const Proto = SvgElement;
_type: Type,
_proto_canary: if (lp.IS_DEBUG) *SvgElement else void = undefined,

pub const Type = enum(u8) {
    svg,
    g,
    a,
    use,
    image,
    defs,
    symbol,
    switch_element,
    foreign_object,
    text_content,
    geometry,
};

pub fn Subtype(comptime tag: Type) type {
    return switch (tag) {
        .svg => Svg,
        .g => G,
        .a => A,
        .use => Use,
        .image => Image,
        .defs => Defs,
        .symbol => Symbol,
        .switch_element => Switch,
        .foreign_object => ForeignObject,
        .text_content => TextContent,
        .geometry => Geometry,
    };
}

pub fn subtype(self: *const Graphics, comptime T: type) *T {
    const offset = comptime Factory.chainOffsetOf(T, T) - Factory.chainOffsetOf(T, Graphics);
    const sub: *T = @ptrFromInt(@intFromPtr(self) + offset);
    if (comptime lp.IS_DEBUG) {
        // This pointer dance only works because the factory allocates the chain
        // in a contiguous block of memory. In debug, we assert this holds via
        // the _proto_canary back pointer.
        std.debug.assert(Factory.protoOf(sub) == self);
    }
    return sub;
}

pub fn is(self: *Graphics, comptime T: type) ?*T {
    switch (self._type) {
        inline else => |tag| {
            if (Subtype(tag) == T) {
                return self.subtype(T);
            }
        },
    }
    if (self._type == .geometry) {
        return self.subtype(Geometry).is(T);
    }
    if (self._type == .text_content) {
        return self.subtype(TextContent).is(T);
    }
    return null;
}

pub fn asElement(self: *Graphics) *Element {
    return Factory.protoOf(self).asElement();
}
pub fn asNode(self: *Graphics) *Node {
    return self.asElement().asNode();
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(Graphics);

    pub const Meta = struct {
        pub const name = "SVGGraphicsElement";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const transform = bridge.accessor(Graphics.getTransform, null, .{});
    pub const requiredExtensions = bridge.accessor(Graphics.getRequiredExtensions, null, .{});
    pub const systemLanguage = bridge.accessor(Graphics.getSystemLanguage, null, .{});
    pub const getBBox = bridge.function(Graphics.getBBox, .{});
    pub const getCTM = bridge.function(Graphics.getCTM, .{});
    pub const getScreenCTM = bridge.function(Graphics.getScreenCTM, .{});
};

// SVGBoundingBoxOptions is not modelled: Chrome declares no parameter at all
// and Firefox's flags degenerate to the fill geometry, so both engines answer
// every call with the fill box. Its numbers are floats, gfx::RectF's.
fn getBBox(self: *Graphics, frame: *Frame) !*DOMRect {
    const box: ?FloatRect = switch (self._type) {
        .g, .a, .svg => try containerBox(self, frame),
        .defs, .symbol, .switch_element, .use, .image => null,
        else => try self.ownBox(frame),
    };
    const b = box orelse return DOMRect.create(.{}, frame._factory);
    return DOMRect.create(.{ .x = b.x, .y = b.y, .width = b.width, .height = b.height }, frame._factory);
}

/// A shape's, text's or foreignObject's box in its user space; null when it
/// has none (an empty path, text that isn't laid out).
fn ownBox(self: *Graphics, frame: *Frame) !?FloatRect {
    return switch (self._type) {
        .geometry => blk: {
            var path = try self.subtype(Geometry).buildPath(frame);
            defer path.deinit(frame.local_arena);
            break :blk FloatRect.fromBounds(path.bounds(.{}));
        },
        .foreign_object => FloatRect.fromBounds(try self.subtype(ForeignObject).getBounds(frame)),
        .text_content => self.subtype(TextContent).objectBoundingBox(frame),
        else => null,
    };
}

/// A container's box, as Blink unites it: each child's box mapped by the
/// child's transform, a nested container's after its own children's.
fn containerBox(container: *Graphics, frame: *Frame) !?FloatRect {
    const Level = struct {
        next: ?*Node,
        // The container's transform, which maps its box into its parent's.
        transform: PathData.Matrix,
        box: ?FloatRect = null,
    };
    var levels: std.ArrayList(Level) = .empty;
    try levels.append(frame.local_arena, .{
        .next = container.asNode().firstChild(),
        .transform = .{},
    });

    while (true) {
        const top = levels.items.len - 1;
        const node = levels.items[top].next orelse {
            const done = levels.pop().?;
            if (levels.items.len == 0) return done.box;
            if (done.box) |b| uniteChildBox(&levels.items[levels.items.len - 1].box, b.mapped(done.transform));
            continue;
        };
        levels.items[top].next = node.nextSibling();

        const element = node.is(Element) orelse continue;
        if (element._namespace != .svg) continue;
        const graphics = element.as(SvgElement).is(Graphics) orelse continue;
        const transform = transformMatrix(element, frame);
        switch (graphics._type) {
            .g, .a => try levels.append(frame.local_arena, .{
                .next = graphics.asNode().firstChild(),
                .transform = transform,
            }),
            // <defs> and <symbol> never render. Nested viewports, <switch>,
            // <use> and <image> have geometry we cannot resolve yet, so they
            // contribute nothing rather than making the whole box unavailable.
            .defs, .symbol, .svg, .switch_element, .use, .image => {},
            // The text box covers its <tspan>s, so they aren't visited.
            .geometry, .foreign_object, .text_content => if (try graphics.ownBox(frame)) |b| {
                uniteChildBox(&levels.items[top].box, b.mapped(transform));
            },
        }
    }
}

// SVGContentContainer: the first child's box, then every other united with
// it, an empty one included.
fn uniteChildBox(box: *?FloatRect, child: FloatRect) void {
    if (box.*) |*b| b.uniteEvenIfEmpty(child) else box.* = child;
}

/// Composes `transform` attributes from the element up to, excluding, its
/// nearest <svg>. Null when the element isn't in a document.
fn getCTM(self: *Graphics, frame: *Frame) !?*DOMMatrix {
    return currentTransformMatrix(self, .viewport, frame);
}

/// Like getCTM through every enclosing <svg>, offset by where the outermost
/// one sits on the page. Nested viewport x/y are not applied.
fn getScreenCTM(self: *Graphics, frame: *Frame) !?*DOMMatrix {
    return currentTransformMatrix(self, .screen, frame);
}

const Space = enum { viewport, screen };

fn currentTransformMatrix(self: *Graphics, space: Space, frame: *Frame) !?*DOMMatrix {
    if (!self.asNode().isConnected()) {
        return null;
    }

    const chain = self.ancestorTransform(space, frame);
    var matrix = chain.matrix;
    if (space == .screen) {
        if (chain.outermost) |svg| {
            const rect = svg.boundingClientRectValues(frame);
            matrix = (PathData.Matrix{ .e = rect.x, .f = rect.y }).multiply(matrix);
        }
    }

    return try DOMMatrix.create(.{
        matrix.a, matrix.b, 0, 0,
        matrix.c, matrix.d, 0, 0,
        0,        0,        1, 0,
        matrix.e, matrix.f, 0, 1,
    }, true, frame.page);
}

/// The element's transform composed with its SVG ancestors', up to (for
/// .viewport, excluding) the nearest <svg> or through every enclosing one.
fn ancestorTransform(self: *Graphics, space: Space, frame: *Frame) struct { matrix: PathData.Matrix, outermost: ?*Element } {
    var matrix = transformMatrix(self.asElement(), frame);
    var outermost: ?*Element = if (self._type == .svg) self.asElement() else null;
    var node = self.asNode().parentNode();
    while (node) |n| : (node = n.parentNode()) {
        const element = n.is(Element) orelse break;
        if (element._namespace != .svg) break;
        const graphics = element.as(SvgElement).is(Graphics) orelse continue;
        if (graphics._type == .svg) {
            if (space == .viewport) break;
            outermost = element;
        }
        matrix = transformMatrix(element, frame).multiply(matrix);
    }
    return .{ .matrix = matrix, .outermost = outermost };
}

/// Blink's screen font scaling factor for SVG text: the scale of the
/// element's transform to the screen (device pixels), as a float. Blink lays
/// SVG text out in a font that much bigger and divides its metrics back, so
/// a transform changes the rounding of what getComputedTextLength() and
/// getBBox() report. A viewBox's scale is not modelled.
pub fn screenFontScale(self: *Graphics, frame: *Frame) f32 {
    const m = self.ancestorTransform(.screen, frame).matrix;
    const x_scale = std.math.hypot(m.a, m.b);
    const y_scale = std.math.hypot(m.c, m.d);
    const dpr: f64 = frame.page.getViewport().scale;
    const scale: f32 = @floatCast(@sqrt((x_scale * x_scale + y_scale * y_scale) / 2) * dpr);
    // Blink lays the text out unscaled when the factor is 0.
    if (!(scale > 0) or !std.math.isFinite(scale)) return 1;
    return scale;
}

/// The element's own transform: its CSS transform when its style gives one
/// (author style beats the transform attribute, which presents it), else
/// the attribute. transform-origin is taken as 0 0, SVG's default (its
/// transform-box is view-box).
fn transformMatrix(element: *Element, frame: *Frame) PathData.Matrix {
    if (element.ownerFrame(frame)) |owner| {
        if (cssTransformMatrix(owner._style_manager.computedValue(element, "transform"))) |m| return m;
    }
    const raw = element.getAttributeSafe(comptime .wrap("transform")) orelse return .{};
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "none")) {
        return .{};
    }

    var matrix = DOMMatrixReadOnly.identity();
    var iterator = DOMMatrixReadOnly.TransformFunctionIterator{ .input = trimmed, .allow_comma = true };
    while (iterator.next() catch return .{}) |function| {
        const parsed = DOMMatrixReadOnly.parseTransformFunction(function, .svg) catch return .{};
        matrix = DOMMatrixReadOnly.multiplyMatrix(matrix, parsed.matrix);
    }
    return .{
        .a = matrix[0],
        .b = matrix[1],
        .c = matrix[4],
        .d = matrix[5],
        .e = matrix[12],
        .f = matrix[13],
    };
}

fn cssTransformMatrix(value: []const u8) ?PathData.Matrix {
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "none")) return null;
    var m = DOMMatrixReadOnly.identity();
    var is_2d = true;
    DOMMatrixReadOnly.parseTransformList(trimmed, &m, &is_2d) catch return null;
    return .{ .a = m[0], .b = m[1], .c = m[4], .d = m[5], .e = m[12], .f = m[13] };
}

fn getTransform(self: *Graphics, frame: *Frame) !*AnimatedTransformList {
    return AnimatedTransformList.getOrCreate(self.asElement(), .transform, frame);
}

fn getRequiredExtensions(self: *Graphics, frame: *Frame) !*StringList {
    return StringList.getOrCreate(self.asElement(), .required_extensions, frame);
}

fn getSystemLanguage(self: *Graphics, frame: *Frame) !*StringList {
    return StringList.getOrCreate(self.asElement(), .system_language, frame);
}
