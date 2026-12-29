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

// https://drafts.css-houdini.org/css-typed-om/#the-stylepropertymap
//
// A view of a style declaration as typed values: an element's inline style
// (attributeStyleMap), a rule's style (styleMap) or an element's computed
// style (computedStyleMap()). Values come from the declaration's text.

const std = @import("std");
const js = @import("../../js/js.zig");
const Frame = @import("../../Frame.zig");
const properties = @import("../../css/properties.zig");

const Element = @import("../Element.zig");
const TypedOM = @import("TypedOM.zig");
const CSSStyleRule = @import("CSSStyleRule.zig");
const CSSStyleDeclaration = @import("CSSStyleDeclaration.zig");

const Execution = js.Execution;
const CSSStyleValue = TypedOM.CSSStyleValue;

pub fn registerTypes() []const type {
    return &.{ StylePropertyMapReadOnly, StylePropertyMap };
}

pub const Lookup = std.AutoHashMapUnmanaged(*CSSStyleDeclaration, *StylePropertyMapReadOnly);

pub const StylePropertyMapReadOnly = struct {
    _type: Type,
    _declaration: *CSSStyleDeclaration,

    pub const Type = union(enum) {
        computed,
        writable: *StylePropertyMap,
    };

    fn isComputed(self: *const StylePropertyMapReadOnly) bool {
        return self._type == .computed;
    }

    // The property names, in iteration order.
    fn names(self: *const StylePropertyMapReadOnly, frame: *Frame) ![]const []const u8 {
        var list: std.ArrayList([]const u8) = .empty;
        if (self.isComputed()) {
            try list.appendSlice(frame.call_arena, &computed_properties);
            // custom properties come last
            if (self._declaration._element) |element| {
                if (element._flags.has_inline_style) {
                    const inline_style = try element.getOrCreateStyle(frame);
                    try appendCustom(inline_style.asCSSStyleDeclaration(), &list, frame);
                }
            }
            return list.items;
        }
        var it = self._declaration.iterator();
        while (it.next()) |property| {
            try list.append(frame.call_arena, property._name.str());
        }
        return list.items;
    }

    fn appendCustom(declaration: *CSSStyleDeclaration, list: *std.ArrayList([]const u8), frame: *Frame) !void {
        var it = declaration.iterator();
        while (it.next()) |property| {
            const name = property._name.str();
            if (std.mem.startsWith(u8, name, "--")) {
                try list.append(frame.call_arena, name);
            }
        }
    }

    // The declaration's text for `name`; "" when it has none.
    fn text(self: *const StylePropertyMapReadOnly, name: []const u8, frame: *Frame) []const u8 {
        const value = std.mem.trim(u8, self._declaration.getPropertyValue(name, frame), &std.ascii.whitespace);
        if (value.len > 0 or !self.isComputed() or std.mem.startsWith(u8, name, "--")) {
            return value;
        }
        // what the computed style of a property we don't compute is
        if (properties.get(name)) |info| {
            return info.initial orelse "";
        }
        return "";
    }

    fn values(self: *const StylePropertyMapReadOnly, name: []const u8, frame: *Frame) ![]*CSSStyleValue {
        const exec = &frame.js.execution;
        const value = self.text(name, frame);
        if (value.len == 0) {
            return &.{};
        }
        var list: std.ArrayList(*CSSStyleValue) = .empty;
        if (isListValued(name)) {
            var it = TopLevelCommas{ .input = value };
            while (it.next()) |item| {
                try list.append(frame.call_arena, try TypedOM.reify(name, item, exec));
            }
        } else {
            try list.append(frame.call_arena, try TypedOM.reify(name, value, exec));
        }
        return list.items;
    }

    fn checkName(property: []const u8, frame: *Frame) ![]const u8 {
        if (!TypedOM.isPropertyName(property)) {
            return frame.js.fail(error.TypeError, "Invalid propertyName: {s}", .{property});
        }
        return normalize(property, frame);
    }

    fn get(self: *const StylePropertyMapReadOnly, property: []const u8, frame: *Frame) !?*CSSStyleValue {
        const name = try checkName(property, frame);
        const list = try self.values(name, frame);
        return if (list.len == 0) null else list[0];
    }

    fn getAll(self: *const StylePropertyMapReadOnly, property: []const u8, frame: *Frame) ![]*CSSStyleValue {
        const name = try checkName(property, frame);
        return self.values(name, frame);
    }

    fn has(self: *const StylePropertyMapReadOnly, property: []const u8, frame: *Frame) !bool {
        const name = try checkName(property, frame);
        return self.text(name, frame).len > 0;
    }

    fn getSize(self: *const StylePropertyMapReadOnly, frame: *Frame) !u32 {
        return @intCast((try self.names(frame)).len);
    }

    // keys(), values() and entries() iterate over a snapshot.
    fn iterate(self: *const StylePropertyMapReadOnly, comptime what: enum { keys, values, entries }, frame: *Frame) !js.Value {
        const local = frame.js.local.?;
        const all = try self.names(frame);
        const list = local.newArray(@intCast(all.len));
        for (all, 0..) |name, i| {
            const item: js.Value = switch (what) {
                .keys => try local.zigValueToJs(name, .{}),
                .values => try local.zigValueToJs(try self.values(name, frame), .{}),
                .entries => blk: {
                    const pair = local.newArray(2);
                    _ = try pair.set(0, name, .{});
                    _ = try pair.set(1, try self.values(name, frame), .{});
                    break :blk pair.toValue();
                },
            };
            _ = try list.set(@intCast(i), item, .{});
        }
        const function = try list.toObject().getFunction("values") orelse return error.TypeError;
        return function.callWithThisRethrow(js.Value, list, .{});
    }

    fn keys(self: *const StylePropertyMapReadOnly, frame: *Frame) !js.Value {
        return self.iterate(.keys, frame);
    }

    fn valuesIterator(self: *const StylePropertyMapReadOnly, frame: *Frame) !js.Value {
        return self.iterate(.values, frame);
    }

    fn entries(self: *const StylePropertyMapReadOnly, frame: *Frame) !js.Value {
        return self.iterate(.entries, frame);
    }

    fn forEach(self: *StylePropertyMapReadOnly, callback: js.Function, this_arg: ?js.Value, frame: *Frame) !void {
        for (try self.names(frame)) |name| {
            const list = try self.values(name, frame);
            if (this_arg) |this| {
                try callback.callWithThisRethrow(void, this, .{ list, name, self });
            } else {
                try callback.callRethrow(void, .{ list, name, self });
            }
        }
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(StylePropertyMapReadOnly);

        pub const Meta = struct {
            pub const name = "StylePropertyMapReadOnly";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const size = bridge.accessor(StylePropertyMapReadOnly.getSize, null, .{});
        pub const get = bridge.function(StylePropertyMapReadOnly.get, .{ .null_as_undefined = true });
        pub const getAll = bridge.function(StylePropertyMapReadOnly.getAll, .{});
        pub const has = bridge.function(StylePropertyMapReadOnly.has, .{});
        pub const entries = bridge.function(StylePropertyMapReadOnly.entries, .{});
        pub const forEach = bridge.function(StylePropertyMapReadOnly.forEach, .{});
        pub const keys = bridge.function(StylePropertyMapReadOnly.keys, .{});
        pub const values = bridge.function(StylePropertyMapReadOnly.valuesIterator, .{});
        pub const symbol_iterator = bridge.iterator(StylePropertyMapReadOnly.entries, .{});
    };
};

pub const StylePropertyMap = struct {
    pub const Proto = StylePropertyMapReadOnly;
    _proto: *StylePropertyMapReadOnly,

    // A value's text, if `property` accepts it.
    fn valueText(name: []const u8, value: js.Value, frame: *Frame) !?[]const u8 {
        const exec = &frame.js.execution;
        const text = blk: {
            if (value.isObject()) {
                if (value.toZig(*CSSStyleValue)) |style_value| {
                    break :blk try style_value.toString(exec);
                } else |_| {}
            }
            break :blk try value.toStringSlice();
        };
        if (!try TypedOM.isValidFor(name, text, exec)) {
            return null;
        }
        return text;
    }

    fn joined(name: []const u8, values: []const js.Value, frame: *Frame) ![]const u8 {
        var out: std.Io.Writer.Allocating = .init(frame.call_arena);
        for (values, 0..) |value, i| {
            const text = try valueText(name, value, frame) orelse {
                return frame.js.fail(error.TypeError, "Invalid type for property", .{});
            };
            if (i > 0) try out.writer.writeAll(", ");
            try out.writer.writeAll(text);
        }
        return out.written();
    }

    fn set(self: *StylePropertyMap, property: []const u8, values: js.Variadic(js.Value), frame: *Frame) !void {
        if (!TypedOM.isPropertyName(property)) {
            return frame.js.fail(error.TypeError, "Invalid propertyName: {s}", .{property});
        }
        const name = try normalize(property, frame);
        if (values.values.len == 0 or (values.values.len > 1 and !isListValued(name))) {
            return frame.js.fail(error.TypeError, "Invalid type for property", .{});
        }
        const value = try joined(name, values.values, frame);
        try self._proto._declaration.setProperty(name, value, null, frame);
    }

    fn append(self: *StylePropertyMap, property: []const u8, values: js.Variadic(js.Value), frame: *Frame) !void {
        if (!TypedOM.isPropertyName(property)) {
            return frame.js.fail(error.TypeError, "Invalid propertyName: {s}", .{property});
        }
        const name = try normalize(property, frame);
        if (!isListValued(name)) {
            return frame.js.fail(error.TypeError, "Property does not support multiple values", .{});
        }
        if (values.values.len == 0) {
            return;
        }
        const added = try joined(name, values.values, frame);
        const existing = self._proto.text(name, frame);
        const value = if (existing.len == 0) added else try std.mem.concat(frame.call_arena, u8, &.{ existing, ", ", added });
        try self._proto._declaration.setProperty(name, value, null, frame);
    }

    fn delete(self: *StylePropertyMap, property: []const u8, frame: *Frame) !void {
        if (!TypedOM.isPropertyName(property)) {
            return frame.js.fail(error.TypeError, "Invalid property name: {s}", .{property});
        }
        _ = try self._proto._declaration.removeProperty(try normalize(property, frame), frame);
    }

    fn clear(self: *StylePropertyMap, frame: *Frame) !void {
        try self._proto._declaration.setCssText("", frame);
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(StylePropertyMap);

        pub const Meta = struct {
            pub const name = "StylePropertyMap";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const append = bridge.function(StylePropertyMap.append, .{});
        pub const clear = bridge.function(StylePropertyMap.clear, .{});
        pub const delete = bridge.function(StylePropertyMap.delete, .{});
        pub const set = bridge.function(StylePropertyMap.set, .{});
    };
};

// Custom property names keep their case; the rest are lowercase.
fn normalize(property: []const u8, frame: *Frame) ![]const u8 {
    if (std.mem.startsWith(u8, property, "--")) {
        return property;
    }
    return std.ascii.allocLowerString(frame.call_arena, property);
}

// Properties whose value is a comma-separated list, one value per item.
fn isListValued(name: []const u8) bool {
    const prefixes = [_][]const u8{ "animation-", "transition-", "mask-", "-webkit-mask-" };
    for (prefixes) |prefix| {
        if (std.mem.startsWith(u8, name, prefix)) return true;
    }
    if (std.mem.startsWith(u8, name, "background-")) {
        return !std.mem.eql(u8, name, "background-color");
    }
    const others = [_][]const u8{ "font-family", "will-change", "box-shadow", "text-shadow", "transition", "animation" };
    for (others) |other| {
        if (std.mem.eql(u8, name, other)) return true;
    }
    return false;
}

// The items of a comma-separated list, ignoring commas inside parentheses.
const TopLevelCommas = struct {
    input: []const u8,
    pos: usize = 0,

    fn next(self: *TopLevelCommas) ?[]const u8 {
        if (self.pos > self.input.len) return null;
        var depth: usize = 0;
        var i = self.pos;
        while (i < self.input.len) : (i += 1) {
            switch (self.input[i]) {
                '(' => depth += 1,
                ')' => depth -|= 1,
                ',' => if (depth == 0) break,
                else => {},
            }
        }
        const item = std.mem.trim(u8, self.input[self.pos..i], &std.ascii.whitespace);
        self.pos = i + 1;
        return item;
    }
};

fn mapFor(declaration: *CSSStyleDeclaration, comptime writable: bool, frame: *Frame) !*StylePropertyMapReadOnly {
    const page = frame.page;
    const gop = try page.style_property_maps.getOrPut(page.arena, declaration);
    if (!gop.found_existing) {
        if (writable) {
            const map = try frame._factory.chained(.{
                StylePropertyMapReadOnly{ ._type = undefined, ._declaration = declaration },
                StylePropertyMap{ ._proto = undefined },
            });
            map._proto._type = .{ .writable = map };
            gop.value_ptr.* = map._proto;
        } else {
            gop.value_ptr.* = try frame._factory.create(StylePropertyMapReadOnly{ ._type = .computed, ._declaration = declaration });
        }
    }
    return gop.value_ptr.*;
}

// element.attributeStyleMap
pub fn attributeStyleMap(element: *Element, frame: *Frame) !*StylePropertyMap {
    const style = try element.getOrCreateStyle(frame);
    const map = try mapFor(style.asCSSStyleDeclaration(), true, frame);
    return map._type.writable;
}

// element.computedStyleMap()
pub fn computedStyleMap(element: *Element, frame: *Frame) !*StylePropertyMapReadOnly {
    const style = try frame.window.getComputedStyle(element, null, frame);
    return mapFor(style.asCSSStyleDeclaration(), false, frame);
}

// CSSStyleRule.styleMap
pub fn ruleStyleMap(rule: *CSSStyleRule, frame: *Frame) !*StylePropertyMap {
    const style = try rule.getStyle(frame);
    const map = try mapFor(style.asCSSStyleDeclaration(), true, frame);
    return map._type.writable;
}

// The properties a computed style map lists, in Chrome 155's order.
const computed_properties = [_][]const u8{
    "accent-color",                   "align-content",                         "align-items",                             "align-self",                        "alignment-baseline",
    "anchor-name",                    "anchor-scope",                          "animation-composition",                   "animation-delay",                   "animation-direction",
    "animation-duration",             "animation-fill-mode",                   "animation-iteration-count",               "animation-name",                    "animation-play-state",
    "animation-range-end",            "animation-range-start",                 "animation-timeline",                      "animation-timing-function",         "animation-trigger",
    "app-region",                     "appearance",                            "aspect-ratio",                            "backdrop-filter",                   "backface-visibility",
    "background-attachment",          "background-blend-mode",                 "background-clip",                         "background-color",                  "background-image",
    "background-origin",              "background-position",                   "background-repeat",                       "background-size",                   "baseline-shift",
    "baseline-source",                "block-size",                            "border-block-end-color",                  "border-block-end-style",            "border-block-end-width",
    "border-block-start-color",       "border-block-start-style",              "border-block-start-width",                "border-bottom-color",               "border-bottom-left-radius",
    "border-bottom-right-radius",     "border-bottom-style",                   "border-bottom-width",                     "border-collapse",                   "border-end-end-radius",
    "border-end-start-radius",        "border-image-outset",                   "border-image-repeat",                     "border-image-slice",                "border-image-source",
    "border-image-width",             "border-inline-end-color",               "border-inline-end-style",                 "border-inline-end-width",           "border-inline-start-color",
    "border-inline-start-style",      "border-inline-start-width",             "border-left-color",                       "border-left-style",                 "border-left-width",
    "border-right-color",             "border-right-style",                    "border-right-width",                      "border-shape",                      "border-start-end-radius",
    "border-start-start-radius",      "border-top-color",                      "border-top-left-radius",                  "border-top-right-radius",           "border-top-style",
    "border-top-width",               "bottom",                                "box-decoration-break",                    "box-shadow",                        "box-sizing",
    "break-after",                    "break-before",                          "break-inside",                            "buffered-rendering",                "caption-side",
    "caret-animation",                "caret-color",                           "caret-shape",                             "clear",                             "clip",
    "clip-path",                      "clip-rule",                             "color",                                   "color-interpolation",               "color-interpolation-filters",
    "color-rendering",                "color-scheme",                          "column-count",                            "column-fill",                       "column-gap",
    "column-height",                  "column-rule-break",                     "column-rule-color",                       "column-rule-inset-cap-end",         "column-rule-inset-cap-start",
    "column-rule-inset-junction-end", "column-rule-inset-junction-start",      "column-rule-style",                       "column-rule-visibility-items",      "column-rule-width",
    "column-span",                    "column-width",                          "column-wrap",                             "contain",                           "contain-intrinsic-block-size",
    "contain-intrinsic-height",       "contain-intrinsic-inline-size",         "contain-intrinsic-size",                  "contain-intrinsic-width",           "container-name",
    "container-type",                 "content",                               "content-visibility",                      "corner-bottom-left-shape",          "corner-bottom-right-shape",
    "corner-end-end-shape",           "corner-end-start-shape",                "corner-start-end-shape",                  "corner-start-start-shape",          "corner-top-left-shape",
    "corner-top-right-shape",         "counter-increment",                     "counter-reset",                           "counter-set",                       "cursor",
    "cx",                             "cy",                                    "d",                                       "direction",                         "display",
    "dominant-baseline",              "dynamic-range-limit",                   "empty-cells",                             "field-sizing",                      "fill",
    "fill-opacity",                   "fill-rule",                             "filter",                                  "flex-basis",                        "flex-direction",
    "flex-grow",                      "flex-line-count",                       "flex-shrink",                             "flex-wrap",                         "float",
    "flood-color",                    "flood-opacity",                         "font-family",                             "font-feature-settings",             "font-kerning",
    "font-language-override",         "font-optical-sizing",                   "font-palette",                            "font-size",                         "font-size-adjust",
    "font-stretch",                   "font-style",                            "font-synthesis-small-caps",               "font-synthesis-style",              "font-synthesis-weight",
    "font-variant",                   "font-variant-alternates",               "font-variant-caps",                       "font-variant-east-asian",           "font-variant-emoji",
    "font-variant-ligatures",         "font-variant-numeric",                  "font-variant-position",                   "font-variation-settings",           "font-weight",
    "forced-color-adjust",            "frame-sizing",                          "grid-auto-columns",                       "grid-auto-flow",                    "grid-auto-rows",
    "grid-column-end",                "grid-column-start",                     "grid-row-end",                            "grid-row-start",                    "grid-template-areas",
    "grid-template-columns",          "grid-template-rows",                    "height",                                  "hyphenate-character",               "hyphenate-limit-chars",
    "hyphens",                        "image-orientation",                     "image-rendering",                         "initial-letter",                    "inline-size",
    "inset-block-end",                "inset-block-start",                     "inset-inline-end",                        "inset-inline-start",                "interactivity",
    "interest-delay-end",             "interest-delay-start",                  "interpolate-size",                        "isolation",                         "justify-content",
    "justify-items",                  "justify-self",                          "left",                                    "letter-spacing",                    "lighting-color",
    "line-break",                     "line-height",                           "list-style-image",                        "list-style-position",               "list-style-type",
    "margin-block-end",               "margin-block-start",                    "margin-bottom",                           "margin-inline-end",                 "margin-inline-start",
    "margin-left",                    "margin-right",                          "margin-top",                              "margin-trim",                       "marker-end",
    "marker-mid",                     "marker-start",                          "mask-clip",                               "mask-composite",                    "mask-image",
    "mask-mode",                      "mask-origin",                           "mask-position",                           "mask-repeat",                       "mask-size",
    "mask-type",                      "math-depth",                            "math-shift",                              "math-style",                        "max-block-size",
    "max-height",                     "max-inline-size",                       "max-width",                               "min-block-size",                    "min-height",
    "min-inline-size",                "min-width",                             "mix-blend-mode",                          "object-fit",                        "object-position",
    "object-view-box",                "offset-anchor",                         "offset-distance",                         "offset-path",                       "offset-position",
    "offset-rotate",                  "opacity",                               "order",                                   "orphans",                           "outline-color",
    "outline-offset",                 "outline-style",                         "outline-width",                           "overflow-anchor",                   "overflow-block",
    "overflow-clip-margin",           "overflow-inline",                       "overflow-wrap",                           "overflow-x",                        "overflow-y",
    "overlay",                        "overscroll-behavior-block",             "overscroll-behavior-inline",              "overscroll-behavior-x",             "overscroll-behavior-y",
    "padding-block-end",              "padding-block-start",                   "padding-bottom",                          "padding-inline-end",                "padding-inline-start",
    "padding-left",                   "padding-right",                         "padding-top",                             "paint-order",                       "perspective",
    "perspective-origin",             "pointer-events",                        "position",                                "position-anchor",                   "position-area",
    "position-try-fallbacks",         "position-try-order",                    "position-visibility",                     "print-color-adjust",                "quotes",
    "r",                              "reading-flow",                          "reading-order",                           "resize",                            "right",
    "rotate",                         "row-gap",                               "row-rule-break",                          "row-rule-color",                    "row-rule-inset-cap-end",
    "row-rule-inset-cap-start",       "row-rule-inset-junction-end",           "row-rule-inset-junction-start",           "row-rule-style",                    "row-rule-visibility-items",
    "row-rule-width",                 "ruby-align",                            "ruby-overhang",                           "ruby-position",                     "rule-overlap",
    "rx",                             "ry",                                    "scale",                                   "scroll-axis-lock",                  "scroll-behavior",
    "scroll-initial-target",          "scroll-margin-block-end",               "scroll-margin-block-start",               "scroll-margin-bottom",              "scroll-margin-inline-end",
    "scroll-margin-inline-start",     "scroll-margin-left",                    "scroll-margin-right",                     "scroll-margin-top",                 "scroll-marker-group",
    "scroll-padding-block-end",       "scroll-padding-block-start",            "scroll-padding-bottom",                   "scroll-padding-inline-end",         "scroll-padding-inline-start",
    "scroll-padding-left",            "scroll-padding-right",                  "scroll-padding-top",                      "scroll-snap-align",                 "scroll-snap-stop",
    "scroll-snap-type",               "scroll-target-group",                   "scroll-timeline-axis",                    "scroll-timeline-name",              "scrollbar-color",
    "scrollbar-gutter",               "scrollbar-width",                       "shape-image-threshold",                   "shape-margin",                      "shape-outside",
    "shape-rendering",                "speak",                                 "stop-color",                              "stop-opacity",                      "stroke",
    "stroke-dasharray",               "stroke-dashoffset",                     "stroke-linecap",                          "stroke-linejoin",                   "stroke-miterlimit",
    "stroke-opacity",                 "stroke-width",                          "tab-size",                                "table-layout",                      "text-align",
    "text-align-last",                "text-anchor",                           "text-autospace",                          "text-box-edge",                     "text-box-trim",
    "text-combine-upright",           "text-decoration",                       "text-decoration-color",                   "text-decoration-line",              "text-decoration-skip-ink",
    "text-decoration-skip-spaces",    "text-decoration-style",                 "text-decoration-thickness",               "text-emphasis-color",               "text-emphasis-position",
    "text-emphasis-style",            "text-fit",                              "text-indent",                             "text-justify",                      "text-orientation",
    "text-overflow",                  "text-rendering",                        "text-shadow",                             "text-size-adjust",                  "text-spacing-trim",
    "text-transform",                 "text-underline-offset",                 "text-underline-position",                 "text-wrap-mode",                    "text-wrap-style",
    "timeline-scope",                 "timeline-trigger-activation-range-end", "timeline-trigger-activation-range-start", "timeline-trigger-active-range-end", "timeline-trigger-active-range-start",
    "timeline-trigger-name",          "timeline-trigger-source",               "top",                                     "touch-action",                      "transform",
    "transform-box",                  "transform-origin",                      "transform-style",                         "transition-behavior",               "transition-delay",
    "transition-duration",            "transition-property",                   "transition-timing-function",              "translate",                         "trigger-scope",
    "unicode-bidi",                   "user-select",                           "vector-effect",                           "vertical-align",                    "view-timeline-axis",
    "view-timeline-inset",            "view-timeline-name",                    "view-transition-class",                   "view-transition-group",             "view-transition-name",
    "view-transition-scope",          "visibility",                            "white-space-collapse",                    "widows",                            "width",
    "will-change",                    "window-drag",                           "word-break",                              "word-spacing",                      "writing-mode",
    "x",                              "y",                                     "z-index",                                 "zoom",                              "-webkit-border-horizontal-spacing",
    "-webkit-border-image",           "-webkit-border-vertical-spacing",       "-webkit-box-align",                       "-webkit-box-decoration-break",      "-webkit-box-direction",
    "-webkit-box-flex",               "-webkit-box-ordinal-group",             "-webkit-box-orient",                      "-webkit-box-pack",                  "-webkit-box-reflect",
    "-webkit-font-smoothing",         "-webkit-line-break",                    "-webkit-line-clamp",                      "-webkit-locale",                    "-webkit-mask-box-image",
    "-webkit-mask-box-image-outset",  "-webkit-mask-box-image-repeat",         "-webkit-mask-box-image-slice",            "-webkit-mask-box-image-source",     "-webkit-mask-box-image-width",
    "-webkit-mask-position-x",        "-webkit-mask-position-y",               "-webkit-rtl-ordering",                    "-webkit-ruby-position",             "-webkit-tap-highlight-color",
    "-webkit-text-combine",           "-webkit-text-decorations-in-effect",    "-webkit-text-fill-color",                 "-webkit-text-orientation",          "-webkit-text-security",
    "-webkit-text-stroke-color",      "-webkit-text-stroke-width",             "-webkit-user-drag",                       "-webkit-user-modify",               "-webkit-writing-mode",
};

const testing = @import("../../../testing.zig");
test "WebApi: StylePropertyMap" {
    try testing.htmlRunner("css/style_property_map.html", .{});
}
