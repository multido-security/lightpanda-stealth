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

//! CSS shorthand properties, as Chrome treats them in the CSSOM: which
//! longhands each one sets, parsing a shorthand value into its longhands
//! (rejecting an invalid one whole), and serializing the longhands back into
//! the shortest shorthand value.
//!
//! A declaration block stores only longhands. A shorthand whose value uses
//! var() can't be split until the variables are known: every longhand then
//! "pends" on the shorthand's text, which reads back only through the
//! shorthand.
//!
//! background, font, transition and animation aren't here: they stay plain
//! declarations.

const std = @import("std");
const color = @import("../color.zig");

const Allocator = std.mem.Allocator;

pub const MAX_LONGHANDS = 17;

pub const Shorthand = struct {
    name: []const u8,
    longhands: []const []const u8,
    grammar: Grammar,
    // The order a CSS-wide keyword or a var() value sets the longhands in,
    // where Chrome's differs from the parser's.
    keyword_order: ?[]const []const u8 = null,
    // Another name for a shorthand (grid-gap for gap): it reads and sets the
    // same longhands, but cssText never serializes it.
    alias: bool = false,

    pub fn index(self: *const Shorthand) usize {
        return (@intFromPtr(self) - @intFromPtr(&all[0])) / @sizeOf(Shorthand);
    }

    pub fn has(self: *const Shorthand, longhand: []const u8) bool {
        for (self.longhands) |name| {
            if (std.mem.eql(u8, name, longhand)) return true;
        }
        return false;
    }
};

pub const Grammar = union(enum) {
    // 1 to 4 values: top, right, bottom, left
    sides: Component,
    // 1 or 2 values; one applies to both
    pair: Component,
    place: Place,
    // width style color in any order; `implicit` resets an omitted one to
    // `initial` rather than to its initial value
    border_side: struct { implicit: bool = false },
    // border-block, border-inline: both sides of an axis
    border_axis,
    border,
    border_image,
    border_radius: struct { webkit: bool = false },
    outline,
    flex,
    flex_flow,
    list_style,
    text_decoration,
    columns,
    // grid-row, grid-column (start / end) and grid-area (row-start /
    // column-start / row-end / column-end)
    grid_line,
};

pub const Component = enum {
    margin,
    inset,
    padding,
    gap,
    scroll_margin,
    scroll_padding,
    line_width,
    line_style,
    color,
    overflow,
    overscroll,
};

pub const Place = enum { items, content, self };

fn sides(comptime prefix: []const u8, comptime suffix: []const u8) []const []const u8 {
    return &.{ prefix ++ "top" ++ suffix, prefix ++ "right" ++ suffix, prefix ++ "bottom" ++ suffix, prefix ++ "left" ++ suffix };
}

fn axis(comptime prefix: []const u8, comptime suffix: []const u8) []const []const u8 {
    return &.{ prefix ++ "start" ++ suffix, prefix ++ "end" ++ suffix };
}

fn borderSide(comptime side: []const u8) []const []const u8 {
    return &.{ "border-" ++ side ++ "-width", "border-" ++ side ++ "-style", "border-" ++ side ++ "-color" };
}

const border_image_longhands = [_][]const u8{ "border-image-source", "border-image-slice", "border-image-width", "border-image-outset", "border-image-repeat" };
const border_image_initial = [_][]const u8{ "none", "100%", "1", "0", "stretch" };

const radius_longhands = [_][]const u8{ "border-top-left-radius", "border-top-right-radius", "border-bottom-right-radius", "border-bottom-left-radius" };

const border_longhands = [_][]const u8{
    "border-top-width", "border-right-width", "border-bottom-width", "border-left-width",
    "border-top-style", "border-right-style", "border-bottom-style", "border-left-style",
    "border-top-color", "border-right-color", "border-bottom-color", "border-left-color",
} ++ border_image_longhands;

const border_keyword_order = [_][]const u8{
    "border-top-color",    "border-top-style",    "border-top-width",
    "border-right-color",  "border-right-style",  "border-right-width",
    "border-bottom-color", "border-bottom-style", "border-bottom-width",
    "border-left-color",   "border-left-style",   "border-left-width",
} ++ border_image_longhands;

pub const all = [_]Shorthand{
    .{ .name = "margin", .longhands = sides("margin-", ""), .grammar = .{ .sides = .margin } },
    .{ .name = "padding", .longhands = sides("padding-", ""), .grammar = .{ .sides = .padding } },
    .{ .name = "inset", .longhands = sides("", ""), .grammar = .{ .sides = .inset } },
    .{ .name = "scroll-margin", .longhands = sides("scroll-margin-", ""), .grammar = .{ .sides = .scroll_margin } },
    .{ .name = "scroll-padding", .longhands = sides("scroll-padding-", ""), .grammar = .{ .sides = .scroll_padding } },
    .{ .name = "border-width", .longhands = sides("border-", "-width"), .grammar = .{ .sides = .line_width } },
    .{ .name = "border-style", .longhands = sides("border-", "-style"), .grammar = .{ .sides = .line_style } },
    .{ .name = "border-color", .longhands = sides("border-", "-color"), .grammar = .{ .sides = .color } },

    .{ .name = "margin-block", .longhands = axis("margin-block-", ""), .grammar = .{ .pair = .margin } },
    .{ .name = "margin-inline", .longhands = axis("margin-inline-", ""), .grammar = .{ .pair = .margin } },
    .{ .name = "padding-block", .longhands = axis("padding-block-", ""), .grammar = .{ .pair = .padding } },
    .{ .name = "padding-inline", .longhands = axis("padding-inline-", ""), .grammar = .{ .pair = .padding } },
    .{ .name = "inset-block", .longhands = axis("inset-block-", ""), .grammar = .{ .pair = .inset } },
    .{ .name = "inset-inline", .longhands = axis("inset-inline-", ""), .grammar = .{ .pair = .inset } },
    .{ .name = "scroll-margin-block", .longhands = axis("scroll-margin-block-", ""), .grammar = .{ .pair = .scroll_margin } },
    .{ .name = "scroll-margin-inline", .longhands = axis("scroll-margin-inline-", ""), .grammar = .{ .pair = .scroll_margin } },
    .{ .name = "scroll-padding-block", .longhands = axis("scroll-padding-block-", ""), .grammar = .{ .pair = .scroll_padding } },
    .{ .name = "scroll-padding-inline", .longhands = axis("scroll-padding-inline-", ""), .grammar = .{ .pair = .scroll_padding } },
    .{ .name = "border-block-width", .longhands = axis("border-block-", "-width"), .grammar = .{ .pair = .line_width } },
    .{ .name = "border-block-style", .longhands = axis("border-block-", "-style"), .grammar = .{ .pair = .line_style } },
    .{ .name = "border-block-color", .longhands = axis("border-block-", "-color"), .grammar = .{ .pair = .color } },
    .{ .name = "border-inline-width", .longhands = axis("border-inline-", "-width"), .grammar = .{ .pair = .line_width } },
    .{ .name = "border-inline-style", .longhands = axis("border-inline-", "-style"), .grammar = .{ .pair = .line_style } },
    .{ .name = "border-inline-color", .longhands = axis("border-inline-", "-color"), .grammar = .{ .pair = .color } },
    .{ .name = "gap", .longhands = &.{ "row-gap", "column-gap" }, .grammar = .{ .pair = .gap } },
    .{ .name = "grid-gap", .longhands = &.{ "row-gap", "column-gap" }, .grammar = .{ .pair = .gap }, .alias = true },
    .{ .name = "overflow", .longhands = &.{ "overflow-x", "overflow-y" }, .grammar = .{ .pair = .overflow } },
    .{ .name = "overscroll-behavior", .longhands = &.{ "overscroll-behavior-x", "overscroll-behavior-y" }, .grammar = .{ .pair = .overscroll } },

    .{ .name = "place-items", .longhands = &.{ "align-items", "justify-items" }, .grammar = .{ .place = .items } },
    .{ .name = "place-content", .longhands = &.{ "align-content", "justify-content" }, .grammar = .{ .place = .content } },
    .{ .name = "place-self", .longhands = &.{ "align-self", "justify-self" }, .grammar = .{ .place = .self } },

    .{ .name = "border-top", .longhands = borderSide("top"), .grammar = .{ .border_side = .{} } },
    .{ .name = "border-right", .longhands = borderSide("right"), .grammar = .{ .border_side = .{} } },
    .{ .name = "border-bottom", .longhands = borderSide("bottom"), .grammar = .{ .border_side = .{} } },
    .{ .name = "border-left", .longhands = borderSide("left"), .grammar = .{ .border_side = .{} } },
    .{ .name = "border-block-start", .longhands = borderSide("block-start"), .grammar = .{ .border_side = .{ .implicit = true } } },
    .{ .name = "border-block-end", .longhands = borderSide("block-end"), .grammar = .{ .border_side = .{ .implicit = true } } },
    .{ .name = "border-inline-start", .longhands = borderSide("inline-start"), .grammar = .{ .border_side = .{ .implicit = true } } },
    .{ .name = "border-inline-end", .longhands = borderSide("inline-end"), .grammar = .{ .border_side = .{ .implicit = true } } },
    .{ .name = "column-rule", .longhands = &.{ "column-rule-width", "column-rule-style", "column-rule-color" }, .grammar = .{ .border_side = .{} } },
    .{
        .name = "border-block",
        .longhands = &.{ "border-block-start-width", "border-block-end-width", "border-block-start-style", "border-block-end-style", "border-block-start-color", "border-block-end-color" },
        .grammar = .border_axis,
    },
    .{
        .name = "border-inline",
        .longhands = &.{ "border-inline-start-width", "border-inline-end-width", "border-inline-start-style", "border-inline-end-style", "border-inline-start-color", "border-inline-end-color" },
        .grammar = .border_axis,
    },
    .{
        .name = "border",
        .longhands = &border_longhands,
        .grammar = .border,
        .keyword_order = &border_keyword_order,
    },
    .{ .name = "border-image", .longhands = &border_image_longhands, .grammar = .border_image },
    .{ .name = "border-radius", .longhands = &radius_longhands, .grammar = .{ .border_radius = .{} } },
    .{ .name = "-webkit-border-radius", .longhands = &radius_longhands, .grammar = .{ .border_radius = .{ .webkit = true } }, .alias = true },
    .{ .name = "outline", .longhands = &.{ "outline-color", "outline-style", "outline-width" }, .grammar = .outline },
    .{ .name = "flex", .longhands = &.{ "flex-grow", "flex-shrink", "flex-basis" }, .grammar = .flex },
    .{ .name = "flex-flow", .longhands = &.{ "flex-direction", "flex-wrap" }, .grammar = .flex_flow },
    .{ .name = "list-style", .longhands = &.{ "list-style-position", "list-style-image", "list-style-type" }, .grammar = .list_style },
    .{ .name = "text-decoration", .longhands = &.{ "text-decoration-line", "text-decoration-thickness", "text-decoration-style", "text-decoration-color" }, .grammar = .text_decoration },
    .{ .name = "columns", .longhands = &.{ "column-width", "column-count", "column-height", "column-wrap" }, .grammar = .columns },
    .{ .name = "grid-row", .longhands = &.{ "grid-row-start", "grid-row-end" }, .grammar = .grid_line },
    .{ .name = "grid-column", .longhands = &.{ "grid-column-start", "grid-column-end" }, .grammar = .grid_line },
    .{ .name = "grid-area", .longhands = &.{ "grid-row-start", "grid-column-start", "grid-row-end", "grid-column-end" }, .grammar = .grid_line },
};

comptime {
    for (all) |shorthand| {
        std.debug.assert(shorthand.longhands.len <= MAX_LONGHANDS);
    }
}

const by_name = blk: {
    var entries: [all.len]struct { []const u8, u8 } = undefined;
    for (all, 0..) |shorthand, i| {
        entries[i] = .{ shorthand.name, i };
    }
    break :blk std.StaticStringMap(u8).initComptime(entries);
};

// The legacy names Chrome 155 takes as another longhand's: setting one sets
// the longhand, and only the longhand is listed.
const longhand_aliases: std.StaticStringMap([]const u8) = .initComptime(.{
    .{ "grid-row-gap", "row-gap" },
    .{ "grid-column-gap", "column-gap" },
    .{ "-webkit-align-content", "align-content" },
    .{ "-webkit-align-items", "align-items" },
    .{ "-webkit-align-self", "align-self" },
    .{ "-webkit-animation-delay", "animation-delay" },
    .{ "-webkit-animation-direction", "animation-direction" },
    .{ "-webkit-animation-duration", "animation-duration" },
    .{ "-webkit-animation-fill-mode", "animation-fill-mode" },
    .{ "-webkit-animation-iteration-count", "animation-iteration-count" },
    .{ "-webkit-animation-name", "animation-name" },
    .{ "-webkit-animation-play-state", "animation-play-state" },
    .{ "-webkit-animation-timing-function", "animation-timing-function" },
    .{ "-webkit-app-region", "app-region" },
    .{ "-webkit-appearance", "appearance" },
    .{ "-webkit-backface-visibility", "backface-visibility" },
    .{ "-webkit-background-clip", "background-clip" },
    .{ "-webkit-background-origin", "background-origin" },
    .{ "-webkit-background-size", "background-size" },
    .{ "-webkit-border-after-color", "border-block-end-color" },
    .{ "-webkit-border-after-style", "border-block-end-style" },
    .{ "-webkit-border-after-width", "border-block-end-width" },
    .{ "-webkit-border-before-color", "border-block-start-color" },
    .{ "-webkit-border-before-style", "border-block-start-style" },
    .{ "-webkit-border-before-width", "border-block-start-width" },
    .{ "-webkit-border-bottom-left-radius", "border-bottom-left-radius" },
    .{ "-webkit-border-bottom-right-radius", "border-bottom-right-radius" },
    .{ "-webkit-border-end-color", "border-inline-end-color" },
    .{ "-webkit-border-end-style", "border-inline-end-style" },
    .{ "-webkit-border-end-width", "border-inline-end-width" },
    .{ "-webkit-border-start-color", "border-inline-start-color" },
    .{ "-webkit-border-start-style", "border-inline-start-style" },
    .{ "-webkit-border-start-width", "border-inline-start-width" },
    .{ "-webkit-border-top-left-radius", "border-top-left-radius" },
    .{ "-webkit-border-top-right-radius", "border-top-right-radius" },
    .{ "-webkit-box-shadow", "box-shadow" },
    .{ "-webkit-box-sizing", "box-sizing" },
    .{ "-webkit-clip-path", "clip-path" },
    .{ "-webkit-column-break-after", "break-after" },
    .{ "-webkit-column-break-before", "break-before" },
    .{ "-webkit-column-break-inside", "break-inside" },
    .{ "-webkit-column-count", "column-count" },
    .{ "-webkit-column-gap", "column-gap" },
    .{ "-webkit-column-rule-color", "column-rule-color" },
    .{ "-webkit-column-rule-style", "column-rule-style" },
    .{ "-webkit-column-rule-width", "column-rule-width" },
    .{ "-webkit-column-span", "column-span" },
    .{ "-webkit-column-width", "column-width" },
    .{ "-webkit-filter", "filter" },
    .{ "-webkit-flex-basis", "flex-basis" },
    .{ "-webkit-flex-direction", "flex-direction" },
    .{ "-webkit-flex-grow", "flex-grow" },
    .{ "-webkit-flex-shrink", "flex-shrink" },
    .{ "-webkit-flex-wrap", "flex-wrap" },
    .{ "-webkit-font-feature-settings", "font-feature-settings" },
    .{ "-webkit-hyphenate-character", "hyphenate-character" },
    .{ "-webkit-justify-content", "justify-content" },
    .{ "-webkit-logical-height", "block-size" },
    .{ "-webkit-logical-width", "inline-size" },
    .{ "-webkit-margin-after", "margin-block-end" },
    .{ "-webkit-margin-before", "margin-block-start" },
    .{ "-webkit-margin-end", "margin-inline-end" },
    .{ "-webkit-margin-start", "margin-inline-start" },
    .{ "-webkit-mask-clip", "mask-clip" },
    .{ "-webkit-mask-composite", "mask-composite" },
    .{ "-webkit-mask-image", "mask-image" },
    .{ "-webkit-mask-origin", "mask-origin" },
    .{ "-webkit-mask-repeat", "mask-repeat" },
    .{ "-webkit-mask-size", "mask-size" },
    .{ "-webkit-max-logical-height", "max-block-size" },
    .{ "-webkit-max-logical-width", "max-inline-size" },
    .{ "-webkit-min-logical-height", "min-block-size" },
    .{ "-webkit-min-logical-width", "min-inline-size" },
    .{ "-webkit-opacity", "opacity" },
    .{ "-webkit-order", "order" },
    .{ "-webkit-padding-after", "padding-block-end" },
    .{ "-webkit-padding-before", "padding-block-start" },
    .{ "-webkit-padding-end", "padding-inline-end" },
    .{ "-webkit-padding-start", "padding-inline-start" },
    .{ "-webkit-perspective", "perspective" },
    .{ "-webkit-perspective-origin", "perspective-origin" },
    .{ "-webkit-print-color-adjust", "print-color-adjust" },
    .{ "-webkit-shape-image-threshold", "shape-image-threshold" },
    .{ "-webkit-shape-margin", "shape-margin" },
    .{ "-webkit-shape-outside", "shape-outside" },
    .{ "-webkit-text-emphasis-color", "text-emphasis-color" },
    .{ "-webkit-text-emphasis-position", "text-emphasis-position" },
    .{ "-webkit-text-emphasis-style", "text-emphasis-style" },
    .{ "-webkit-text-size-adjust", "text-size-adjust" },
    .{ "-webkit-transform", "transform" },
    .{ "-webkit-transform-origin", "transform-origin" },
    .{ "-webkit-transform-style", "transform-style" },
    .{ "-webkit-transition-delay", "transition-delay" },
    .{ "-webkit-transition-duration", "transition-duration" },
    .{ "-webkit-transition-property", "transition-property" },
    .{ "-webkit-transition-timing-function", "transition-timing-function" },
    .{ "-webkit-user-select", "user-select" },
    .{ "page-break-after", "break-after" },
    .{ "page-break-before", "break-before" },
    .{ "page-break-inside", "break-inside" },
    .{ "word-wrap", "overflow-wrap" },
});

/// The legacy break properties, whose values Chrome maps to their break-*
/// longhand's: `page-break-after: always` is `break-after: page`.
pub const LegacyBreak = struct {
    // -webkit-column-break-*, or page-break-*
    column: bool,
    // *-inside, or *-before / *-after
    inside: bool,

    /// The legacy name (lowercase) `name` is, if any.
    pub fn of(name: []const u8) ?LegacyBreak {
        const map: std.StaticStringMap(LegacyBreak) = .initComptime(.{
            .{ "page-break-after", LegacyBreak{ .column = false, .inside = false } },
            .{ "page-break-before", LegacyBreak{ .column = false, .inside = false } },
            .{ "page-break-inside", LegacyBreak{ .column = false, .inside = true } },
            .{ "-webkit-column-break-after", LegacyBreak{ .column = true, .inside = false } },
            .{ "-webkit-column-break-before", LegacyBreak{ .column = true, .inside = false } },
            .{ "-webkit-column-break-inside", LegacyBreak{ .column = true, .inside = true } },
        });
        return map.get(name);
    }

    /// The break-* value a legacy keyword sets, or null when Chrome drops
    /// the declaration. A CSS-wide keyword or var() isn't one: the caller
    /// keeps those as they are.
    pub fn toModern(self: LegacyBreak, value: []const u8) ?[]const u8 {
        const word = std.mem.trim(u8, value, &std.ascii.whitespace);
        if (std.ascii.eqlIgnoreCase(word, "auto")) return "auto";
        if (std.ascii.eqlIgnoreCase(word, "avoid")) return "avoid";
        if (self.inside) return null;
        if (std.ascii.eqlIgnoreCase(word, "always")) return if (self.column) "column" else "page";
        if (self.column) return null;
        if (std.ascii.eqlIgnoreCase(word, "left")) return "left";
        if (std.ascii.eqlIgnoreCase(word, "right")) return "right";
        return null;
    }

    /// What the legacy name reads as, given its break-* longhand's value:
    /// "" when the value has no legacy keyword. A declared column break
    /// reads as "" whatever its value; a computed one maps.
    pub fn fromModern(self: LegacyBreak, value: []const u8, is_computed: bool) []const u8 {
        if (cssWideKeyword(value)) |wide| return wide;
        if (std.mem.eql(u8, value, "auto") or std.mem.eql(u8, value, "avoid")) {
            return if (self.column and !is_computed) "" else value;
        }
        if (self.column) {
            if (!is_computed) return "";
            if (std.mem.eql(u8, value, "avoid-column")) return "avoid";
            if (!self.inside and std.mem.eql(u8, value, "column")) return "always";
            return "";
        }
        if (self.inside) {
            return if (is_computed and std.mem.eql(u8, value, "avoid-page")) "avoid" else "";
        }
        if (std.mem.eql(u8, value, "page")) return "always";
        if (std.mem.eql(u8, value, "left") or std.mem.eql(u8, value, "right")) return value;
        return "";
    }
};

/// The longhand a legacy name (lowercase) stands for: grid-row-gap is row-gap.
pub fn longhandAlias(name: []const u8) ?[]const u8 {
    return longhand_aliases.get(name);
}

/// The shorthand `name` names (lowercase), if it is one we expand.
pub fn find(name: []const u8) ?*const Shorthand {
    const i = by_name.get(name) orelse return null;
    return &all[i];
}

// longhand -> the shorthands holding it, most longhands first, aliases left
// out: the order cssText tries them in.
const containing = blk: {
    @setEvalBranchQuota(200_000);
    var names: []const []const u8 = &.{};
    for (all) |shorthand| {
        for (shorthand.longhands) |longhand| {
            var seen = false;
            for (names) |n| {
                if (std.mem.eql(u8, n, longhand)) seen = true;
            }
            if (!seen) names = names ++ &[_][]const u8{longhand};
        }
    }
    var entries: [names.len]struct { []const u8, Containing } = undefined;
    for (names, 0..) |longhand, i| {
        var list: []const u8 = &.{};
        for (all, 0..) |shorthand, si| {
            if (shorthand.alias) continue;
            for (shorthand.longhands) |l| {
                if (std.mem.eql(u8, l, longhand)) list = list ++ &[_]u8{@intCast(si)};
            }
        }
        // insertion sort, most longhands first, stable
        var sorted: [list.len]u8 = list[0..list.len].*;
        var a = 1;
        while (a < sorted.len) : (a += 1) {
            var b = a;
            while (b > 0 and all[sorted[b - 1]].longhands.len < all[sorted[b]].longhands.len) : (b -= 1) {
                const tmp = sorted[b];
                sorted[b] = sorted[b - 1];
                sorted[b - 1] = tmp;
            }
        }
        const final = sorted;
        entries[i] = .{ longhand, .{ .index = i, .shorthands = &final } };
    }
    break :blk std.StaticStringMap(Containing).initComptime(entries);
};

const Containing = struct {
    index: u16,
    shorthands: []const u8,
};

/// How many longhands the shorthands here have between them.
pub const longhand_count = containing.keys().len;

/// The shorthands `longhand` belongs to, in the order cssText tries them.
pub fn shorthandsOf(longhand: []const u8) []const u8 {
    const entry = containing.get(longhand) orelse return &.{};
    return entry.shorthands;
}

/// A number below longhand_count for a longhand of a shorthand here.
pub fn longhandIndex(name: []const u8) ?u16 {
    const entry = containing.get(name) orelse return null;
    return entry.index;
}

pub const Expanded = struct {
    // The longhands, in the order to set them
    names: []const []const u8,
    values: [MAX_LONGHANDS][]const u8 = undefined,
    // A value with var(): every longhand pends on the shorthand's text,
    // which is each of `values`.
    pending: bool = false,

    /// The value `longhand` gets, if the shorthand sets it.
    pub fn get(self: *const Expanded, longhand: []const u8) ?[]const u8 {
        for (self.names, 0..) |name, i| {
            if (std.mem.eql(u8, name, longhand)) return self.values[i];
        }
        return null;
    }
};

/// Split a shorthand's value into its longhands' values. Null when the value
/// is invalid, which drops the declaration whole. Values are normalized the
/// way Chrome serializes a specified value when `arena` is given; without one
/// nothing allocates and the values are slices of `raw` or static strings
/// (enough for the style cascade, which parses them again).
pub fn expand(arena: ?Allocator, shorthand: *const Shorthand, raw: []const u8, opts: Options) Allocator.Error!?Expanded {
    const value = std.mem.trim(u8, raw, &std.ascii.whitespace);
    if (value.len == 0) {
        return null;
    }
    var out: Expanded = .{ .names = shorthand.longhands };
    if (usesSubstitution(value)) {
        out.names = shorthand.keyword_order orelse shorthand.longhands;
        out.pending = true;
        @memset(out.values[0..out.names.len], value);
        return out;
    }
    if (cssWideKeyword(value)) |kw| {
        out.names = shorthand.keyword_order orelse shorthand.longhands;
        @memset(out.values[0..out.names.len], kw);
        return out;
    }

    var tokens: Tokens = .{};
    if (!tokens.split(value)) {
        return null;
    }
    const n = shorthand.longhands.len;
    var p: Parse = .{ .arena = arena, .values = out.values[0..n], .quirks = opts.quirks };
    const ok = switch (shorthand.grammar) {
        .sides => |component| try p.sidesValues(tokens.slice(), component),
        .pair => |component| try p.pairValues(tokens.slice(), component),
        .place => |place| try p.placeValues(tokens.slice(), place),
        .border_side => |side| try p.borderSideValues(tokens.slice(), side.implicit),
        .border_axis => try p.borderAxisValues(tokens.slice()),
        .border => try p.borderValues(tokens.slice()),
        .border_image => try p.borderImageValues(tokens.slice()),
        .border_radius => |radius| try p.borderRadiusValues(tokens.slice(), radius.webkit),
        .outline => try p.outlineValues(tokens.slice()),
        .flex => try p.flexValues(tokens.slice()),
        .flex_flow => try p.flexFlowValues(tokens.slice()),
        .list_style => try p.listStyleValues(tokens.slice()),
        .text_decoration => try p.textDecorationValues(tokens.slice()),
        .columns => try p.columnsValues(tokens.slice()),
        .grid_line => try p.gridLineValues(tokens.slice()),
    };
    return if (ok) out else null;
}

pub const Options = struct {
    // A quirks-mode document takes a unitless number as px in the margin,
    // padding, inset and border-width properties.
    quirks: bool = false,
};

pub const Longhand = union(enum) {
    invalid,
    // A longhand whose grammar isn't checked here
    unchecked,
    value: []const u8,
};

// longhand -> the value grammar its sides or pair shorthand parses it with
const longhand_components = blk: {
    @setEvalBranchQuota(100_000);
    var entries: []const struct { []const u8, Component } = &.{};
    for (all) |shorthand| {
        const component = switch (shorthand.grammar) {
            .sides, .pair => |c| c,
            else => continue,
        };
        for (shorthand.longhands) |longhand| {
            var seen = false;
            for (entries) |e| {
                if (std.mem.eql(u8, e[0], longhand)) seen = true;
            }
            if (!seen) entries = entries ++ &[_]struct { []const u8, Component }{.{ longhand, component }};
        }
    }
    break :blk std.StaticStringMap(Component).initComptime(entries);
};

/// A longhand's value checked and normalized as Chrome parses it, for the
/// longhands of the box shorthands (margin-top, border-left-width, row-gap,
/// overflow-x...). Others are `unchecked`.
pub fn parseLonghand(arena: Allocator, name: []const u8, raw: []const u8, opts: Options) Allocator.Error!Longhand {
    const component = longhand_components.get(name) orelse return .unchecked;
    const value = std.mem.trim(u8, raw, &std.ascii.whitespace);
    if (usesSubstitution(value)) {
        return .unchecked;
    }
    if (cssWideKeyword(value)) |kw| {
        return .{ .value = kw };
    }
    var tokens: Tokens = .{};
    if (!tokens.split(value) or tokens.len != 1) {
        return .invalid;
    }
    var p: Parse = .{ .arena = arena, .values = &.{}, .quirks = opts.quirks };
    const parsed = try p.componentValue(tokens.buf[0], component) orelse return .invalid;
    return .{ .value = parsed };
}

/// Whether the value holds var() or env(), which defer parsing until the
/// variables are substituted.
pub fn usesSubstitution(value: []const u8) bool {
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, value, i, '(')) |paren| : (i = paren + 1) {
        if (paren < 3) continue;
        const name = value[paren - 3 .. paren];
        if (std.ascii.eqlIgnoreCase(name, "var") or std.ascii.eqlIgnoreCase(name, "env")) {
            if (paren == 3 or !isNameChar(value[paren - 4])) return true;
        }
    }
    return false;
}

fn isNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c >= 0x80;
}

/// The CSS-wide keyword `value` is, lowercased.
pub fn cssWideKeyword(value: []const u8) ?[]const u8 {
    inline for (.{ "initial", "inherit", "unset", "revert", "revert-layer" }) |kw| {
        if (std.ascii.eqlIgnoreCase(value, kw)) return kw;
    }
    return null;
}

const Token = struct {
    text: []const u8,
    kind: enum { word, slash, comma } = .word,
};

// A value's top-level components: words split on whitespace and comments,
// with `/` and `,` their own tokens. Parentheses and strings nest.
const Tokens = struct {
    buf: [32]Token = undefined,
    len: usize = 0,

    fn slice(self: *const Tokens) []const Token {
        return self.buf[0..self.len];
    }

    fn push(self: *Tokens, token: Token) bool {
        if (self.len == self.buf.len) return false;
        self.buf[self.len] = token;
        self.len += 1;
        return true;
    }

    fn split(self: *Tokens, value: []const u8) bool {
        var i: usize = 0;
        while (i < value.len) {
            const c = value[i];
            if (std.ascii.isWhitespace(c)) {
                i += 1;
                continue;
            }
            if (c == '/' and i + 1 < value.len and value[i + 1] == '*') {
                const end = std.mem.indexOfPos(u8, value, i + 2, "*/") orelse return false;
                i = end + 2;
                continue;
            }
            if (c == '/' or c == ',') {
                if (!self.push(.{ .text = value[i .. i + 1], .kind = if (c == '/') .slash else .comma })) return false;
                i += 1;
                continue;
            }
            const start = i;
            var depth: usize = 0;
            while (i < value.len) {
                const ch = value[i];
                if (ch == '"' or ch == '\'') {
                    i = std.mem.indexOfScalarPos(u8, value, i + 1, ch) orelse return false;
                    i += 1;
                    continue;
                }
                if (ch == '\\') {
                    i += 2;
                    continue;
                }
                if (ch == '(') {
                    depth += 1;
                } else if (ch == ')') {
                    if (depth == 0) return false;
                    depth -= 1;
                } else if (depth == 0 and (std.ascii.isWhitespace(ch) or ch == ',' or (ch == '/'))) {
                    break;
                }
                i += 1;
            }
            if (depth != 0) return false;
            if (!self.push(.{ .text = value[start..@min(i, value.len)] })) return false;
        }
        return self.len > 0;
    }
};

const Parse = struct {
    arena: ?Allocator,
    values: [][]const u8,
    quirks: bool = false,

    fn sidesValues(self: *Parse, tokens: []const Token, component: Component) !bool {
        if (tokens.len > 4) return false;
        var parsed: [4][]const u8 = undefined;
        for (tokens, 0..) |token, i| {
            parsed[i] = try self.componentValue(token, component) orelse return false;
        }
        const top = parsed[0];
        const right = if (tokens.len > 1) parsed[1] else top;
        const bottom = if (tokens.len > 2) parsed[2] else top;
        const left = if (tokens.len > 3) parsed[3] else right;
        self.values[0] = top;
        self.values[1] = right;
        self.values[2] = bottom;
        self.values[3] = left;
        return true;
    }

    fn pairValues(self: *Parse, tokens: []const Token, component: Component) !bool {
        if (tokens.len > 2) return false;
        const x = try self.componentValue(tokens[0], component) orelse return false;
        const y = if (tokens.len > 1) try self.componentValue(tokens[1], component) orelse return false else x;
        self.values[0] = x;
        self.values[1] = y;
        return true;
    }

    fn componentValue(self: *Parse, token: Token, kind: Component) !?[]const u8 {
        if (token.kind != .word) return null;
        const text = token.text;
        return switch (kind) {
            .margin => keyword(text, &.{"auto"}) orelse try self.anchorFunction(text, true) orelse try self.lengthPercentage(text, .{ .quirky = true }),
            .inset => keyword(text, &.{"auto"}) orelse try self.anchorFunction(text, false) orelse try self.lengthPercentage(text, .{ .quirky = true }),
            .padding => try self.lengthPercentage(text, .{ .negative = false, .quirky = true }),
            .gap => keyword(text, &.{"normal"}) orelse try self.lengthPercentage(text, .{ .negative = false }),
            .scroll_margin => try self.lengthPercentage(text, .{ .percent = false }),
            .scroll_padding => keyword(text, &.{"auto"}) orelse try self.lengthPercentage(text, .{ .negative = false }),
            .line_width => try self.lineWidth(text),
            .line_style => lineStyle(text),
            .color => try self.colorValue(text),
            .overflow => keyword(text, &.{ "visible", "hidden", "clip", "scroll", "auto", "overlay" }),
            .overscroll => keyword(text, &.{ "auto", "contain", "none" }),
        };
    }

    fn anchorFunction(self: *Parse, text: []const u8, size_only: bool) !?[]const u8 {
        _ = self;
        if (startsWithFunction(text, "anchor-size")) return text;
        if (!size_only and startsWithFunction(text, "anchor")) return text;
        return null;
    }

    const LengthOptions = struct {
        percent: bool = true,
        negative: bool = true,
        // In quirks mode a unitless number is px
        quirky: bool = false,
    };

    fn lengthPercentage(self: *Parse, text: []const u8, opts: LengthOptions) !?[]const u8 {
        if (isMathFunction(text)) {
            const arena = self.arena orelse return text;
            return try simplifyMath(arena, text) orelse text;
        }
        const dim = parseDimension(text) orelse return null;
        if (dim.value < 0 and !opts.negative) return null;
        if (dim.unit.len == 0) {
            if (dim.value == 0) {
                return "0px";
            }
            // Only a unitless zero is a length, but for quirks
            if (!(opts.quirky and self.quirks)) {
                return null;
            }
            const arena = self.arena orelse return text;
            var buf = std.Io.Writer.Allocating.init(arena);
            writeNumber(&buf.writer, dim.value) catch return error.OutOfMemory;
            buf.writer.writeAll("px") catch return error.OutOfMemory;
            return buf.written();
        }
        if (std.mem.eql(u8, dim.unit, "%")) {
            if (!opts.percent) return null;
        } else if (!isLengthUnit(dim.unit)) {
            return null;
        }
        return try self.dimension(text, dim);
    }

    fn lineWidth(self: *Parse, text: []const u8) !?[]const u8 {
        return keyword(text, &.{ "thin", "medium", "thick" }) orelse try self.lengthPercentage(text, .{ .percent = false, .negative = false, .quirky = true });
    }

    fn colorValue(self: *Parse, text: []const u8) !?[]const u8 {
        switch (color.parse(text)) {
            .invalid => return null,
            .unsupported => return text,
            .value => |parsed| {
                const arena = self.arena orelse return text;
                var buf = std.Io.Writer.Allocating.init(arena);
                parsed.writeSpecified(&buf.writer) catch return error.OutOfMemory;
                return buf.written();
            },
        }
    }

    fn number(self: *Parse, text: []const u8, nonneg: bool) !?[]const u8 {
        const dim = parseDimension(text) orelse return null;
        if (dim.unit.len != 0) return null;
        if (nonneg and dim.value < 0) return null;
        return try self.dimension(text, dim);
    }

    // `text`, the number serialized the way Chrome does and the unit lowercased
    fn dimension(self: *Parse, text: []const u8, dim: Dimension) ![]const u8 {
        const arena = self.arena orelse return text;
        var buf = std.Io.Writer.Allocating.init(arena);
        writeNumber(&buf.writer, dim.value) catch return error.OutOfMemory;
        for (dim.unit) |c| {
            buf.writer.writeByte(std.ascii.toLower(c)) catch return error.OutOfMemory;
        }
        const written = buf.written();
        if (std.mem.eql(u8, written, text)) {
            return text;
        }
        return written;
    }

    fn image(self: *Parse, text: []const u8) !?[]const u8 {
        if (startsWithFunction(text, "url")) {
            return try self.url(text);
        }
        inline for (.{ "linear-gradient", "radial-gradient", "conic-gradient", "repeating-linear-gradient", "repeating-radial-gradient", "repeating-conic-gradient", "image-set", "-webkit-image-set", "cross-fade", "image", "element", "paint", "-webkit-gradient", "-webkit-linear-gradient", "-webkit-radial-gradient" }) |name| {
            if (startsWithFunction(text, name)) return text;
        }
        return null;
    }

    // url(a.png) and url('a.png') serialize as url("a.png")
    fn url(self: *Parse, text: []const u8) ![]const u8 {
        const arena = self.arena orelse return text;
        var inner = std.mem.trim(u8, text[4 .. text.len - 1], &std.ascii.whitespace);
        if (inner.len >= 2 and (inner[0] == '"' or inner[0] == '\'') and inner[inner.len - 1] == inner[0]) {
            inner = inner[1 .. inner.len - 1];
        }
        var buf = std.Io.Writer.Allocating.init(arena);
        const w = &buf.writer;
        w.writeAll("url(\"") catch return error.OutOfMemory;
        for (inner) |c| {
            if (c == '"' or c == '\\') w.writeByte('\\') catch return error.OutOfMemory;
            w.writeByte(c) catch return error.OutOfMemory;
        }
        w.writeAll("\")") catch return error.OutOfMemory;
        return buf.written();
    }

    fn join(self: *Parse, parts: []const []const u8) ![]const u8 {
        if (parts.len == 1) return parts[0];
        const arena = self.arena orelse return parts[0];
        return std.mem.join(arena, " ", parts);
    }

    fn placeValues(self: *Parse, tokens: []const Token, place: Place) !bool {
        var i: usize = 0;
        const align_value = try self.alignment(tokens, &i, switch (place) {
            .items => .align_items,
            .content => .align_content,
            .self => .align_self,
        }) orelse return false;
        var justify_value: []const u8 = undefined;
        if (i == tokens.len) {
            justify_value = align_value;
            if (place == .content and std.mem.eql(u8, align_value, "baseline")) {
                justify_value = "start";
            } else if (place == .content and std.mem.eql(u8, align_value, "last baseline")) {
                return false;
            }
        } else {
            justify_value = try self.alignment(tokens, &i, switch (place) {
                .items => .justify_items,
                .content => .justify_content,
                .self => .justify_self,
            }) orelse return false;
            if (i != tokens.len) return false;
        }
        self.values[0] = align_value;
        self.values[1] = justify_value;
        return true;
    }

    const Alignment = enum { align_items, justify_items, align_content, justify_content, align_self, justify_self };

    fn alignment(self: *Parse, tokens: []const Token, i: *usize, which: Alignment) !?[]const u8 {
        if (i.* >= tokens.len or tokens[i.*].kind != .word) return null;
        const first = tokens[i.*].text;
        const is_justify = which == .justify_items or which == .justify_content or which == .justify_self;
        const is_content = which == .align_content or which == .justify_content;

        if (keyword(first, &.{ "first", "last" })) |position| {
            if (which == .justify_content) return null;
            if (i.* + 1 >= tokens.len or keyword(tokens[i.* + 1].text, &.{"baseline"}) == null) return null;
            i.* += 2;
            return if (std.mem.eql(u8, position, "first")) "baseline" else "last baseline";
        }
        if (keyword(first, &.{ "safe", "unsafe" })) |overflow| {
            if (i.* + 1 >= tokens.len) return null;
            const position = positionKeyword(tokens[i.* + 1].text, is_content, is_justify) orelse return null;
            i.* += 2;
            return try self.join(&.{ overflow, position });
        }
        if (which == .justify_items) {
            if (keyword(first, &.{"legacy"}) != null) {
                i.* += 1;
                if (i.* < tokens.len) {
                    if (keyword(tokens[i.*].text, &.{ "left", "right", "center" })) |side| {
                        i.* += 1;
                        return try self.join(&.{ "legacy", side });
                    }
                }
                return "legacy";
            }
            if (keyword(first, &.{ "left", "right", "center" })) |side| {
                if (i.* + 1 < tokens.len and keyword(tokens[i.* + 1].text, &.{"legacy"}) != null) {
                    i.* += 2;
                    return try self.join(&.{ "legacy", side });
                }
            }
        }
        i.* += 1;
        if (keyword(first, &.{"normal"})) |kw| return kw;
        if (keyword(first, &.{"baseline"})) |kw| {
            return if (which == .justify_content) null else kw;
        }
        if (is_content) {
            if (keyword(first, &.{ "space-between", "space-around", "space-evenly", "stretch" })) |kw| return kw;
        } else {
            if (keyword(first, &.{"stretch"})) |kw| return kw;
            if (which == .align_self or which == .justify_self) {
                if (keyword(first, &.{"auto"})) |kw| return kw;
            }
        }
        return positionKeyword(first, is_content, is_justify);
    }

    fn borderSideValues(self: *Parse, tokens: []const Token, implicit: bool) !bool {
        var width: ?[]const u8 = null;
        var style: ?[]const u8 = null;
        var col: ?[]const u8 = null;
        if (!try self.borderParts(tokens, &width, &style, &col)) return false;
        self.values[0] = width orelse if (implicit) "initial" else "medium";
        self.values[1] = style orelse if (implicit) "initial" else "none";
        self.values[2] = col orelse if (implicit) "initial" else "currentcolor";
        return true;
    }

    fn borderParts(self: *Parse, tokens: []const Token, width: *?[]const u8, style: *?[]const u8, col: *?[]const u8) !bool {
        if (tokens.len > 3) return false;
        for (tokens) |token| {
            if (token.kind != .word) return false;
            if (width.* == null) {
                if (try self.lineWidth(token.text)) |w| {
                    width.* = w;
                    continue;
                }
            }
            if (style.* == null) {
                if (lineStyle(token.text)) |s| {
                    style.* = s;
                    continue;
                }
            }
            if (col.* == null) {
                if (try self.colorValue(token.text)) |c| {
                    col.* = c;
                    continue;
                }
            }
            return false;
        }
        return true;
    }

    fn borderAxisValues(self: *Parse, tokens: []const Token) !bool {
        var width: ?[]const u8 = null;
        var style: ?[]const u8 = null;
        var col: ?[]const u8 = null;
        if (!try self.borderParts(tokens, &width, &style, &col)) return false;
        const w = width orelse "medium";
        const s = style orelse "none";
        const c = col orelse "currentcolor";
        for ([_][]const u8{ w, w, s, s, c, c }, 0..) |v, i| {
            self.values[i] = v;
        }
        return true;
    }

    fn borderValues(self: *Parse, tokens: []const Token) !bool {
        var width: ?[]const u8 = null;
        var style: ?[]const u8 = null;
        var col: ?[]const u8 = null;
        if (!try self.borderParts(tokens, &width, &style, &col)) return false;
        @memset(self.values[0..4], width orelse "medium");
        @memset(self.values[4..8], style orelse "none");
        @memset(self.values[8..12], col orelse "currentcolor");
        @memcpy(self.values[12..17], &border_image_initial);
        return true;
    }

    fn borderImageValues(self: *Parse, tokens: []const Token) !bool {
        var source: ?[]const u8 = null;
        var slice: ?[]const u8 = null;
        var width: ?[]const u8 = null;
        var outset: ?[]const u8 = null;
        var repeat: ?[]const u8 = null;
        var i: usize = 0;
        while (i < tokens.len) {
            const token = tokens[i];
            if (token.kind != .word) return false;
            if (source == null) {
                if (keyword(token.text, &.{"none"})) |kw| {
                    source = kw;
                    i += 1;
                    continue;
                }
                if (try self.image(token.text)) |img| {
                    source = img;
                    i += 1;
                    continue;
                }
            }
            if (repeat == null and keyword(token.text, &.{ "stretch", "repeat", "round", "space" }) != null) {
                var parts: [2][]const u8 = undefined;
                var count: usize = 0;
                while (i < tokens.len and count < 2) : (i += 1) {
                    parts[count] = keyword(tokens[i].text, &.{ "stretch", "repeat", "round", "space" }) orelse break;
                    count += 1;
                }
                repeat = if (count == 2 and std.mem.eql(u8, parts[0], parts[1])) parts[0] else try self.join(parts[0..count]);
                continue;
            }
            if (slice == null) {
                // 1-4 numbers or percentages, and `fill` on either side
                var parts: [5][]const u8 = undefined;
                var count: usize = 0;
                var fill = false;
                while (i < tokens.len and tokens[i].kind == .word) {
                    if (!fill and keyword(tokens[i].text, &.{"fill"}) != null) {
                        fill = true;
                        i += 1;
                        continue;
                    }
                    if (count == 4) break;
                    parts[count] = try self.numberOrPercentage(tokens[i].text) orelse break;
                    count += 1;
                    i += 1;
                }
                if (count == 0) return false;
                count = collapseSides(parts[0..count]);
                if (fill) {
                    parts[count] = "fill";
                    count += 1;
                }
                slice = try self.join(parts[0..count]);
                // then [ / width ] [ / outset ]
                if (i < tokens.len and tokens[i].kind == .slash) {
                    i += 1;
                    if (try self.borderImageList(tokens, &i, true)) |w| {
                        width = w;
                    }
                    if (i < tokens.len and tokens[i].kind == .slash) {
                        i += 1;
                        outset = try self.borderImageList(tokens, &i, false) orelse return false;
                    } else if (width == null) {
                        return false;
                    }
                }
                continue;
            }
            return false;
        }
        self.values[0] = source orelse "none";
        self.values[1] = slice orelse "100%";
        self.values[2] = width orelse "1";
        self.values[3] = outset orelse "0";
        self.values[4] = repeat orelse "stretch";
        return true;
    }

    fn borderImageList(self: *Parse, tokens: []const Token, i: *usize, is_width: bool) !?[]const u8 {
        var parts: [4][]const u8 = undefined;
        var count: usize = 0;
        while (i.* < tokens.len and count < 4 and tokens[i.*].kind == .word) {
            const text = tokens[i.*].text;
            const part = (if (is_width) keyword(text, &.{"auto"}) else null) orelse
                try self.number(text, true) orelse
                try self.lengthPercentage(text, .{ .percent = is_width, .negative = false }) orelse break;
            parts[count] = part;
            count += 1;
            i.* += 1;
        }
        if (count == 0) return null;
        return try self.join(parts[0..collapseSides(parts[0..count])]);
    }

    fn numberOrPercentage(self: *Parse, text: []const u8) !?[]const u8 {
        const dim = parseDimension(text) orelse return null;
        if (dim.value < 0) return null;
        if (dim.unit.len != 0 and !std.mem.eql(u8, dim.unit, "%")) return null;
        return try self.dimension(text, dim);
    }

    fn borderRadiusValues(self: *Parse, tokens: []const Token, webkit: bool) !bool {
        var horizontal: [4][]const u8 = undefined;
        var vertical: [4][]const u8 = undefined;
        var h_count: usize = 0;
        var v_count: usize = 0;
        var after_slash = false;
        for (tokens) |token| {
            switch (token.kind) {
                .comma => return false,
                .slash => {
                    if (after_slash or h_count == 0) return false;
                    after_slash = true;
                },
                .word => {
                    const value = try self.lengthPercentage(token.text, .{ .negative = false }) orelse return false;
                    if (after_slash) {
                        if (v_count == 4) return false;
                        vertical[v_count] = value;
                        v_count += 1;
                    } else {
                        if (h_count == 4) return false;
                        horizontal[h_count] = value;
                        h_count += 1;
                    }
                },
            }
        }
        if (after_slash and v_count == 0) return false;
        if (!after_slash) {
            if (webkit and h_count == 2) {
                // -webkit-border-radius: <horizontal> <vertical>
                vertical[0] = horizontal[1];
                v_count = 1;
                h_count = 1;
            } else {
                @memcpy(vertical[0..h_count], horizontal[0..h_count]);
                v_count = h_count;
            }
        }
        const h = expandSides(horizontal, h_count);
        const v = expandSides(vertical, v_count);
        for (0..4) |corner| {
            self.values[corner] = if (std.mem.eql(u8, h[corner], v[corner])) h[corner] else try self.join(&.{ h[corner], v[corner] });
        }
        return true;
    }

    fn outlineValues(self: *Parse, tokens: []const Token) !bool {
        if (tokens.len > 3) return false;
        var col: ?[]const u8 = null;
        var style: ?[]const u8 = null;
        var width: ?[]const u8 = null;
        for (tokens) |token| {
            if (token.kind != .word) return false;
            if (width == null) {
                if (try self.lineWidth(token.text)) |w| {
                    width = w;
                    continue;
                }
            }
            if (style == null) {
                if (keyword(token.text, &.{ "auto", "none", "dotted", "dashed", "solid", "double", "groove", "ridge", "inset", "outset" })) |s| {
                    style = s;
                    continue;
                }
            }
            if (col == null) {
                if (try self.colorValue(token.text)) |c| {
                    col = c;
                    continue;
                }
            }
            return false;
        }
        self.values[0] = col orelse "initial";
        self.values[1] = style orelse "initial";
        self.values[2] = width orelse "initial";
        return true;
    }

    fn flexValues(self: *Parse, tokens: []const Token) !bool {
        if (tokens.len == 1) {
            if (keyword(tokens[0].text, &.{"none"}) != null) {
                return self.setAll(&.{ "0", "0", "auto" });
            }
            if (keyword(tokens[0].text, &.{"auto"}) != null) {
                return self.setAll(&.{ "1", "1", "auto" });
            }
        }
        if (tokens.len > 3) return false;
        var grow: ?[]const u8 = null;
        var shrink: ?[]const u8 = null;
        var basis: ?[]const u8 = null;
        // The flex factors are adjacent: once a basis follows the grow, the
        // shrink can't come after it.
        var factors_closed = false;
        for (tokens) |token| {
            if (token.kind != .word) return false;
            // A unitless zero is a flex factor, unless both are already set.
            const is_number = blk: {
                const dim = parseDimension(token.text) orelse break :blk false;
                break :blk dim.unit.len == 0;
            };
            if (is_number and !(grow != null and shrink != null)) {
                if (factors_closed) return false;
                const value = try self.number(token.text, true) orelse return false;
                if (grow == null) {
                    grow = value;
                } else {
                    shrink = value;
                }
                continue;
            }
            if (basis != null) return false;
            basis = keyword(token.text, &.{ "auto", "content", "min-content", "max-content", "fit-content" }) orelse
                try self.lengthPercentage(token.text, .{ .negative = false }) orelse return false;
            if (grow != null) factors_closed = true;
        }
        self.values[0] = grow orelse "1";
        self.values[1] = shrink orelse "1";
        self.values[2] = basis orelse "0%";
        return true;
    }

    fn setAll(self: *Parse, values: []const []const u8) bool {
        @memcpy(self.values[0..values.len], values);
        return true;
    }

    fn flexFlowValues(self: *Parse, tokens: []const Token) !bool {
        if (tokens.len > 2) return false;
        var direction: ?[]const u8 = null;
        var wrap: ?[]const u8 = null;
        for (tokens) |token| {
            if (direction == null) {
                if (keyword(token.text, &.{ "row", "row-reverse", "column", "column-reverse" })) |d| {
                    direction = d;
                    continue;
                }
            }
            if (wrap == null) {
                if (keyword(token.text, &.{ "nowrap", "wrap", "wrap-reverse" })) |w| {
                    wrap = w;
                    continue;
                }
            }
            return false;
        }
        self.values[0] = direction orelse "row";
        self.values[1] = wrap orelse "nowrap";
        return true;
    }

    fn listStyleValues(self: *Parse, tokens: []const Token) !bool {
        if (tokens.len > 3) return false;
        var position: ?[]const u8 = null;
        var img: ?[]const u8 = null;
        var kind: ?[]const u8 = null;
        var nones: usize = 0;
        for (tokens) |token| {
            if (token.kind != .word) return false;
            const text = token.text;
            if (keyword(text, &.{"none"}) != null) {
                nones += 1;
                continue;
            }
            if (position == null) {
                if (keyword(text, &.{ "inside", "outside" })) |p| {
                    position = p;
                    continue;
                }
            }
            if (img == null) {
                if (try self.image(text)) |i| {
                    img = i;
                    continue;
                }
            }
            if (kind == null) {
                if (text[0] == '"' or text[0] == '\'' or startsWithFunction(text, "symbols")) {
                    kind = text;
                    continue;
                }
                if (isIdent(text)) {
                    kind = try self.lower(text);
                    continue;
                }
            }
            return false;
        }
        switch (nones) {
            0 => {},
            1 => {
                if (kind == null) {
                    kind = "none";
                } else if (img == null) {
                    img = "none";
                } else return false;
            },
            2 => {
                if (kind != null or img != null) return false;
                kind = "none";
                img = "none";
            },
            else => return false,
        }
        self.values[0] = position orelse "initial";
        self.values[1] = img orelse "initial";
        self.values[2] = kind orelse "initial";
        return true;
    }

    fn textDecorationValues(self: *Parse, tokens: []const Token) !bool {
        var lines: [4]bool = @splat(false);
        var line_none = false;
        var thickness: ?[]const u8 = null;
        var style: ?[]const u8 = null;
        var col: ?[]const u8 = null;
        const line_names = [_][]const u8{ "underline", "overline", "line-through", "blink" };
        tokens: for (tokens) |token| {
            if (token.kind != .word) return false;
            const text = token.text;
            for (line_names, 0..) |line, li| {
                if (std.ascii.eqlIgnoreCase(text, line)) {
                    if (lines[li] or line_none) return false;
                    lines[li] = true;
                    continue :tokens;
                }
            }
            if (keyword(text, &.{"none"}) != null) {
                if (line_none or std.mem.indexOfScalar(bool, &lines, true) != null) return false;
                line_none = true;
                continue;
            }
            if (style == null) {
                if (keyword(text, &.{ "solid", "double", "dotted", "dashed", "wavy" })) |s| {
                    style = s;
                    continue;
                }
            }
            if (thickness == null) {
                if (keyword(text, &.{ "auto", "from-font" })) |t| {
                    thickness = t;
                    continue;
                }
                if (try self.lengthPercentage(text, .{})) |t| {
                    thickness = t;
                    continue;
                }
            }
            if (col == null) {
                if (try self.colorValue(text)) |c| {
                    col = c;
                    continue;
                }
            }
            return false;
        }
        var line: []const u8 = "initial";
        if (line_none) {
            line = "none";
        } else {
            var parts: [4][]const u8 = undefined;
            var count: usize = 0;
            for (lines, line_names) |set, name| {
                if (set) {
                    parts[count] = name;
                    count += 1;
                }
            }
            if (count > 0) line = try self.join(parts[0..count]);
        }
        self.values[0] = line;
        self.values[1] = thickness orelse "initial";
        self.values[2] = style orelse "initial";
        self.values[3] = col orelse "initial";
        return true;
    }

    fn columnsValues(self: *Parse, tokens: []const Token) !bool {
        if (tokens.len > 2) return false;
        var width: ?[]const u8 = null;
        var count: ?[]const u8 = null;
        var autos: usize = 0;
        for (tokens) |token| {
            if (token.kind != .word) return false;
            if (keyword(token.text, &.{"auto"}) != null) {
                autos += 1;
                continue;
            }
            const dim = parseDimension(token.text);
            if (count == null) {
                if (dim) |d| {
                    if (d.unit.len == 0 and d.value != 0) {
                        if (d.value < 1 or @floor(d.value) != d.value) return false;
                        count = try self.dimension(token.text, d);
                        continue;
                    }
                }
            }
            if (width == null) {
                if (try self.lengthPercentage(token.text, .{ .percent = false, .negative = false })) |w| {
                    width = w;
                    continue;
                }
            }
            return false;
        }
        self.values[0] = width orelse "auto";
        self.values[1] = count orelse "auto";
        self.values[2] = "auto";
        self.values[3] = "auto";
        return true;
    }

    /// `<grid-line> [ / <grid-line> ]*`, as many as there are longhands. An
    /// omitted line repeats a lone name before it (row-end the row-start's,
    /// column-end the column-start's; in grid-area, column-start the
    /// row-start's), else is auto.
    fn gridLineValues(self: *Parse, tokens: []const Token) !bool {
        const n = self.values.len;
        var count: usize = 0;
        var start: usize = 0;
        var i: usize = 0;
        while (i <= tokens.len) : (i += 1) {
            if (i < tokens.len and tokens[i].kind == .word) continue;
            if (i < tokens.len and tokens[i].kind == .comma) return false;
            if (count == n) return false;
            self.values[count] = try self.gridLine(tokens[start..i]) orelse return false;
            count += 1;
            start = i + 1;
        }
        for (count..n) |k| {
            // The line this one repeats: start for end in grid-row/column; in
            // grid-area row-start for column-start and row-end, column-start
            // for column-end.
            const from = if (n == 4) (if (k == 3) @as(usize, 1) else 0) else 0;
            self.values[k] = if (isGridLineName(self.values[from])) self.values[from] else "auto";
        }
        return true;
    }

    /// One grid line, in Chrome's order of consumption: `auto`, or an integer,
    /// `span` and a name, each at most once. Serialized as span, integer, name.
    fn gridLine(self: *Parse, tokens: []const Token) !?[]const u8 {
        if (tokens.len == 0 or tokens.len > 3) return null;
        if (tokens.len == 1 and keyword(tokens[0].text, &.{"auto"}) != null) return "auto";
        var span = false;
        var integer: ?i64 = null;
        var name: ?[]const u8 = null;
        for (tokens) |token| {
            if (keyword(token.text, &.{"span"}) != null) {
                if (span) return null;
                span = true;
            } else if (gridInteger(token.text)) |v| {
                if (integer != null) return null;
                integer = v;
            } else if (isGridLineName(token.text)) {
                if (name != null) return null;
                name = token.text;
            } else return null;
        }
        // Chrome takes the integer and the name together, and `span` before
        // or after both: `2 span a` leaves a token over.
        if (tokens.len == 3 and span and keyword(tokens[1].text, &.{"span"}) != null) return null;
        if (integer) |v| {
            if (v == 0) return null;
            if (span and v < 0) return null;
        } else if (span and name == null) return null;
        if (tokens.len == 1) return if (integer != null and self.arena != null) try self.gridInt(integer.?) else tokens[0].text;

        const arena = self.arena orelse {
            const first = tokens[0].text;
            const last = tokens[tokens.len - 1].text;
            return first.ptr[0 .. @intFromPtr(last.ptr) + last.len - @intFromPtr(first.ptr)];
        };
        var buf: std.ArrayList(u8) = .empty;
        if (span) try buf.appendSlice(arena, "span");
        if (integer) |v| {
            if (buf.items.len > 0) try buf.append(arena, ' ');
            try buf.print(arena, "{d}", .{v});
        }
        if (name) |nm| {
            if (buf.items.len > 0) try buf.append(arena, ' ');
            try buf.appendSlice(arena, nm);
        }
        return buf.items;
    }

    fn gridInt(self: *Parse, v: i64) ![]const u8 {
        return std.fmt.allocPrint(self.arena.?, "{d}", .{v});
    }

    fn lower(self: *Parse, text: []const u8) ![]const u8 {
        for (text) |c| {
            if (std.ascii.isUpper(c)) {
                const arena = self.arena orelse return text;
                return std.ascii.allocLowerString(arena, text);
            }
        }
        return text;
    }
};

fn positionKeyword(text: []const u8, is_content: bool, is_justify: bool) ?[]const u8 {
    if (keyword(text, &.{ "center", "start", "end", "flex-start", "flex-end" })) |kw| return kw;
    if (!is_content) {
        if (keyword(text, &.{ "self-start", "self-end" })) |kw| return kw;
    }
    if (is_justify) {
        if (keyword(text, &.{ "left", "right" })) |kw| return kw;
    }
    return null;
}

fn lineStyle(text: []const u8) ?[]const u8 {
    return keyword(text, &.{ "none", "hidden", "dotted", "dashed", "solid", "double", "groove", "ridge", "inset", "outset" });
}

/// The canonical spelling of `text` among `keywords`, case-insensitively.
fn gridInteger(text: []const u8) ?i64 {
    var i: usize = 0;
    if (i < text.len and (text[i] == '+' or text[i] == '-')) i += 1;
    if (i == text.len) return null;
    for (text[i..]) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(i64, text, 10) catch null;
}

/// A <custom-ident> a grid line can name: not auto, span, default or a
/// CSS-wide keyword.
fn isGridLineName(text: []const u8) bool {
    if (text.len == 0) return false;
    if (keyword(text, &.{ "auto", "span", "default" }) != null or cssWideKeyword(text) != null) return false;
    if (std.mem.startsWith(u8, text, "--")) return true;
    var i: usize = 0;
    if (text[0] == '-') {
        i = 1;
        if (text.len == 1) return false;
    }
    const c = text[i];
    if (!(std.ascii.isAlphabetic(c) or c == '_' or c >= 0x80 or c == '\\')) return false;
    for (text[i + 1 ..]) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-' or ch >= 0x80 or ch == '\\')) return false;
    }
    return true;
}

fn keyword(text: []const u8, comptime keywords: []const []const u8) ?[]const u8 {
    inline for (keywords) |kw| {
        if (std.ascii.eqlIgnoreCase(text, kw)) return kw;
    }
    return null;
}

fn startsWithFunction(text: []const u8, comptime name: []const u8) bool {
    return text.len > name.len + 1 and std.ascii.startsWithIgnoreCase(text, name ++ "(") and text[text.len - 1] == ')';
}

fn isMathFunction(text: []const u8) bool {
    inline for (.{ "calc", "min", "max", "clamp", "round", "mod", "rem", "abs", "sign", "-webkit-calc" }) |name| {
        if (startsWithFunction(text, name)) return true;
    }
    return false;
}

/// A math function as Chrome serializes its specified value: the terms of
/// each unit summed, calc(1px + 2px) as calc(3px) and min(1px, 2px) as
/// calc(1px); null when it can't be simplified, and stays as written.
pub fn simplifyMath(arena: Allocator, text: []const u8) !?[]const u8 {
    var parser: MathSimplifier = .{ .text = text };
    var terms = parser.factor() orelse return null;
    parser.skipSpace();
    if (parser.pos != text.len or terms.len == 0) {
        return null;
    }
    // number, then percentage, then the units in ASCII order
    std.mem.sort(MathTerm, terms.slice(), {}, struct {
        fn lessThan(_: void, a: MathTerm, b: MathTerm) bool {
            const ra: u8 = if (a.unit_len == 0) 0 else if (a.unit[0] == '%') 1 else 2;
            const rb: u8 = if (b.unit_len == 0) 0 else if (b.unit[0] == '%') 1 else 2;
            if (ra != rb) return ra < rb;
            return std.mem.lessThan(u8, a.unitSlice(), b.unitSlice());
        }
    }.lessThan);
    var buf = std.Io.Writer.Allocating.init(arena);
    const w = &buf.writer;
    w.writeAll("calc(") catch return error.OutOfMemory;
    for (terms.slice(), 0..) |term, i| {
        var value = term.value;
        if (i > 0) {
            w.writeAll(if (value < 0) " - " else " + ") catch return error.OutOfMemory;
            value = @abs(value);
        }
        writeNumber(w, value) catch return error.OutOfMemory;
        w.writeAll(term.unitSlice()) catch return error.OutOfMemory;
    }
    w.writeByte(')') catch return error.OutOfMemory;
    return buf.written();
}

const MathTerm = struct {
    value: f64,
    unit: [8]u8 = undefined,
    unit_len: u8 = 0,

    fn unitSlice(self: *const MathTerm) []const u8 {
        return self.unit[0..self.unit_len];
    }
};

// The terms of a sum, one per unit
const MathSum = struct {
    terms: [8]MathTerm = undefined,
    len: usize = 0,

    fn slice(self: *MathSum) []MathTerm {
        return self.terms[0..self.len];
    }

    fn add(self: *MathSum, term: MathTerm, sign: f64) bool {
        for (self.terms[0..self.len]) |*t| {
            if (std.mem.eql(u8, t.unitSlice(), term.unitSlice())) {
                t.value += sign * term.value;
                return true;
            }
        }
        if (self.len == self.terms.len) return false;
        self.terms[self.len] = term;
        self.terms[self.len].value *= sign;
        self.len += 1;
        return true;
    }

    fn scale(self: *MathSum, by: f64) void {
        for (self.terms[0..self.len]) |*t| t.value *= by;
    }

    // A lone number
    fn number(self: *const MathSum) ?f64 {
        if (self.len != 1 or self.terms[0].unit_len != 0) return null;
        return self.terms[0].value;
    }
};

const MathSimplifier = struct {
    text: []const u8,
    pos: usize = 0,

    fn skipSpace(self: *MathSimplifier) void {
        while (self.pos < self.text.len and std.ascii.isWhitespace(self.text[self.pos])) self.pos += 1;
    }

    fn eat(self: *MathSimplifier, c: u8) bool {
        self.skipSpace();
        if (self.pos < self.text.len and self.text[self.pos] == c) {
            self.pos += 1;
            return true;
        }
        return false;
    }

    fn sum(self: *MathSimplifier) ?MathSum {
        var total = self.product() orelse return null;
        while (true) {
            self.skipSpace();
            if (self.pos >= self.text.len) break;
            const c = self.text[self.pos];
            if (c != '+' and c != '-') break;
            self.pos += 1;
            const rhs = self.product() orelse return null;
            for (rhs.terms[0..rhs.len]) |t| {
                if (!total.add(t, if (c == '+') 1 else -1)) return null;
            }
        }
        return total;
    }

    fn product(self: *MathSimplifier) ?MathSum {
        var total = self.factor() orelse return null;
        while (true) {
            self.skipSpace();
            if (self.pos >= self.text.len) break;
            const c = self.text[self.pos];
            if (c != '*' and c != '/') break;
            self.pos += 1;
            var rhs = self.factor() orelse return null;
            if (c == '*') {
                if (rhs.number()) |n| {
                    total.scale(n);
                } else if (total.number()) |n| {
                    rhs.scale(n);
                    total = rhs;
                } else return null;
            } else {
                const n = rhs.number() orelse return null;
                if (n == 0) return null;
                total.scale(1 / n);
            }
        }
        return total;
    }

    fn factor(self: *MathSimplifier) ?MathSum {
        self.skipSpace();
        const text = self.text;
        if (self.pos >= text.len) return null;
        if (text[self.pos] == '(') {
            self.pos += 1;
            const inner = self.sum() orelse return null;
            return if (self.eat(')')) inner else null;
        }
        inline for (.{ "calc(", "-webkit-calc(", "min(", "max(", "clamp(" }) |name| {
            if (std.ascii.startsWithIgnoreCase(text[self.pos..], name)) {
                self.pos += name.len;
                return self.function(name[0 .. name.len - 1]);
            }
        }
        // a number and its unit
        const start = self.pos;
        var end = start;
        if (end < text.len and (text[end] == '+' or text[end] == '-')) end += 1;
        while (end < text.len and (std.ascii.isDigit(text[end]) or text[end] == '.')) end += 1;
        if (end + 1 < text.len and (text[end] == 'e' or text[end] == 'E') and std.ascii.isDigit(text[end + 1])) {
            end += 1;
            while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
        }
        const unit_start = end;
        if (end < text.len and text[end] == '%') {
            end += 1;
        } else {
            while (end < text.len and std.ascii.isAlphabetic(text[end])) end += 1;
        }
        const value = std.fmt.parseFloat(f64, text[start..unit_start]) catch return null;
        const unit = text[unit_start..end];
        if (unit.len > 8 or !(unit.len == 0 or unit[0] == '%' or isLengthUnit(unit))) return null;
        self.pos = end;
        var term: MathTerm = .{ .value = value, .unit_len = @intCast(unit.len) };
        for (unit, 0..) |c, i| term.unit[i] = std.ascii.toLower(c);
        var result: MathSum = .{};
        _ = result.add(term, 1);
        return result;
    }

    fn function(self: *MathSimplifier, name: []const u8) ?MathSum {
        if (std.ascii.eqlIgnoreCase(name, "calc") or std.ascii.eqlIgnoreCase(name, "-webkit-calc")) {
            const inner = self.sum() orelse return null;
            return if (self.eat(')')) inner else null;
        }
        // min, max, clamp: arguments of one unit
        var args: [8]MathTerm = undefined;
        var count: usize = 0;
        while (true) {
            const arg = self.sum() orelse return null;
            if (arg.len != 1 or count == args.len) return null;
            if (count > 0 and !std.mem.eql(u8, arg.terms[0].unitSlice(), args[0].unitSlice())) return null;
            args[count] = arg.terms[0];
            count += 1;
            if (self.eat(')')) break;
            if (!self.eat(',')) return null;
        }
        var result = args[0];
        if (std.ascii.eqlIgnoreCase(name, "clamp")) {
            if (count != 3) return null;
            result.value = @max(args[0].value, @min(args[1].value, args[2].value));
        } else {
            const is_min = std.ascii.eqlIgnoreCase(name, "min");
            for (args[1..count]) |a| {
                result.value = if (is_min) @min(result.value, a.value) else @max(result.value, a.value);
            }
        }
        var out: MathSum = .{};
        _ = out.add(result, 1);
        return out;
    }
};

fn isIdent(text: []const u8) bool {
    if (text.len == 0) return false;
    if (std.ascii.isDigit(text[0])) return false;
    for (text) |c| {
        if (!isNameChar(c)) return false;
    }
    return true;
}

fn isLengthUnit(unit: []const u8) bool {
    const length_units = [_][]const u8{
        "px",    "em",  "rem", "ex",  "rex", "ch",    "rch",   "cap", "rcap", "ic",  "ric", "lh",
        "rlh",   "vw",  "vh",  "vi",  "vb",  "vmin",  "vmax",  "svw", "svh",  "svi", "svb", "svmin",
        "svmax", "lvw", "lvh", "lvi", "lvb", "lvmin", "lvmax", "dvw", "dvh",  "dvi", "dvb", "dvmin",
        "dvmax", "cqw", "cqh", "cqi", "cqb", "cqmin", "cqmax", "cm",  "mm",   "q",   "in",  "pt",
        "pc",
    };
    for (length_units) |u| {
        if (std.ascii.eqlIgnoreCase(unit, u)) return true;
    }
    return false;
}

pub const Dimension = struct {
    value: f64,
    // As written: empty for a bare number, `%` or the unit
    unit: []const u8,
};

/// A CSS number, percentage or dimension token.
pub fn parseDimension(text: []const u8) ?Dimension {
    var i: usize = 0;
    if (i < text.len and (text[i] == '+' or text[i] == '-')) i += 1;
    const digits_start = i;
    while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
    var has_digits = i > digits_start;
    if (i + 1 < text.len and text[i] == '.' and std.ascii.isDigit(text[i + 1])) {
        i += 1;
        while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
        has_digits = true;
    }
    if (!has_digits) return null;
    if (i < text.len and (text[i] == 'e' or text[i] == 'E')) {
        var j = i + 1;
        if (j < text.len and (text[j] == '+' or text[j] == '-')) j += 1;
        if (j < text.len and std.ascii.isDigit(text[j])) {
            while (j < text.len and std.ascii.isDigit(text[j])) j += 1;
            i = j;
        }
    }
    const value = std.fmt.parseFloat(f64, text[0..i]) catch return null;
    if (!std.math.isFinite(value)) return null;
    const unit = text[i..];
    if (unit.len > 0 and !std.mem.eql(u8, unit, "%")) {
        for (unit) |c| {
            if (!std.ascii.isAlphabetic(c)) return null;
        }
    }
    return .{ .value = value, .unit = unit };
}

/// Six significant digits with trailing zeros dropped, as Chrome serializes
/// CSS numbers: 0.707107, 6.12323e-17.
pub fn writeNumber(writer: *std.Io.Writer, value: f64) !void {
    if (value == 0 or !std.math.isFinite(value)) {
        return writer.writeAll("0");
    }
    const exponent: i32 = @intFromFloat(@floor(std.math.log10(@abs(value))));
    var tmp: [64]u8 = undefined;
    if (exponent < -6 or exponent >= 6) {
        const str = try std.fmt.bufPrint(&tmp, "{e:.5}", .{value});
        const e_index = std.mem.indexOfScalar(u8, str, 'e').?;
        try writer.writeAll(trimFraction(str[0..e_index]));
        try writer.writeByte('e');
        const exp_str = str[e_index + 1 ..];
        if (exp_str[0] != '-') try writer.writeByte('+');
        return writer.writeAll(exp_str);
    }
    const decimals: usize = @intCast(5 - exponent);
    const str = try std.fmt.bufPrint(&tmp, "{d:.[1]}", .{ value, decimals });
    const trimmed = trimFraction(str);
    // a value that rounds to zero at this precision has no sign
    try writer.writeAll(if (std.mem.eql(u8, trimmed, "-0")) "0" else trimmed);
}

fn trimFraction(str: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, str, '.') == null) return str;
    return std.mem.trimEnd(u8, std.mem.trimEnd(u8, str, "0"), ".");
}

/// A length value written in Chrome's canonical form when it's a single
/// dimension or keyword: `1.50PX` is `1.5px`, `AUTO` is `auto`. Null when it
/// already is, or isn't such a value.
pub fn canonicalLength(arena: Allocator, value: []const u8) !?[]const u8 {
    if (value.len == 0 or std.mem.indexOfAny(u8, value, " \t\n\r(),/") != null) {
        return null;
    }
    if (parseDimension(value)) |dim| {
        if (dim.unit.len == 0) return null;
        if (!std.mem.eql(u8, dim.unit, "%") and !isLengthUnit(dim.unit)) return null;
        var p: Parse = .{ .arena = arena, .values = &.{} };
        const written = try p.dimension(value, dim);
        return if (written.ptr == value.ptr) null else written;
    }
    if (isIdent(value)) {
        for (value) |c| {
            if (std.ascii.isUpper(c)) return try std.ascii.allocLowerString(arena, value);
        }
    }
    return null;
}

fn expandSides(values: [4][]const u8, count: usize) [4][]const u8 {
    const top = values[0];
    const right = if (count > 1) values[1] else top;
    const bottom = if (count > 2) values[2] else top;
    const left = if (count > 3) values[3] else right;
    return .{ top, right, bottom, left };
}

// How many of top, right, bottom, left the sides shorthand needs
fn collapseSides(values: []const []const u8) usize {
    if (values.len < 2) return values.len;
    const top = values[0];
    const right = values[1];
    const bottom = if (values.len > 2) values[2] else top;
    const left = if (values.len > 3) values[3] else right;
    if (!std.mem.eql(u8, left, right)) return 4;
    if (!std.mem.eql(u8, bottom, top)) return 3;
    if (!std.mem.eql(u8, right, top)) return 2;
    return 1;
}

/// One longhand's declaration, as serializeDeclared reads it.
pub const Declared = struct {
    value: []const u8,
    important: bool = false,
    // The shorthand a var() value pends on, whose text `value` then is
    pending: ?*const Shorthand = null,
};

/// The shorthand's value from its longhands' declarations, in
/// `shorthand.longhands` order, as getPropertyValue and cssText serialize
/// it. False when it can't be serialized: a longhand is missing, they differ
/// in priority, one pends on another shorthand, or the values have no
/// shorthand form. Nothing is written then.
pub fn serializeDeclared(shorthand: *const Shorthand, declared: []const ?Declared, writer: *std.Io.Writer) !bool {
    var values: [MAX_LONGHANDS][]const u8 = undefined;
    const first = declared[0] orelse return false;
    var keyword_count: usize = 0;
    var initial_count: usize = 0;
    for (declared, 0..) |maybe, i| {
        const d = maybe orelse return false;
        if (d.important != first.important) return false;
        if (first.pending != null or d.pending != null) {
            if (d.pending != shorthand or first.pending != shorthand or !std.mem.eql(u8, d.value, first.value)) return false;
        }
        if (cssWideKeyword(d.value)) |kw| {
            keyword_count += 1;
            if (std.mem.eql(u8, kw, "initial")) initial_count += 1;
        }
        values[i] = d.value;
    }
    if (first.pending != null) {
        try writer.writeAll(first.value);
        return true;
    }
    if (keyword_count > 0) {
        if (keyword_count == declared.len) {
            for (values[1..declared.len]) |v| {
                if (!std.ascii.eqlIgnoreCase(v, values[0])) return false;
            }
            try writer.writeAll(values[0]);
            return true;
        }
        // Only the grammars that leave out an implicit initial value take
        // one among others.
        const omits_initial = switch (shorthand.grammar) {
            .outline, .list_style, .text_decoration => true,
            .border_side => |opts| opts.implicit,
            else => false,
        };
        if (!omits_initial or initial_count != keyword_count) return false;
    }
    return serialize(shorthand, values[0..declared.len], .specified, writer);
}

pub const Mode = enum { specified, computed };

/// The shorthand's value from its longhands' values: as specified
/// (getPropertyValue on a declaration) or as computed (getComputedStyle,
/// which keeps every component).
pub fn serialize(shorthand: *const Shorthand, values: []const []const u8, mode: Mode, writer: *std.Io.Writer) !bool {
    var out: Out = .{};
    const ok = switch (shorthand.grammar) {
        .sides => out.fourSides(values[0..4]),
        .pair, .place => out.twoValues(values[0], values[1]),
        .border_side => out.sideValues(values[0], values[1], values[2], mode),
        .border_axis => blk: {
            for (0..3) |i| {
                if (!std.mem.eql(u8, values[i * 2], values[i * 2 + 1])) break :blk false;
            }
            break :blk out.sideValues(values[0], values[2], values[4], mode);
        },
        .border => blk: {
            for (0..3) |group| {
                for (1..4) |side| {
                    if (!std.mem.eql(u8, values[group * 4], values[group * 4 + side])) break :blk false;
                }
            }
            if (mode == .specified) {
                for (values[12..17], border_image_initial) |v, initial| {
                    if (!std.mem.eql(u8, v, initial)) break :blk false;
                }
            }
            break :blk out.sideValues(values[0], values[4], values[8], mode);
        },
        .border_image => out.borderImage(values),
        .border_radius => out.borderRadius(values[0..4]),
        .outline => out.omitting(values, mode, &.{ null, null, null }),
        .flex => out.every(values),
        .flex_flow => blk: {
            if (mode == .computed) break :blk out.every(values);
            if (!std.mem.eql(u8, values[0], "row")) out.push(values[0]);
            if (!std.mem.eql(u8, values[1], "nowrap")) out.push(values[1]);
            if (out.len == 0) out.push("row");
            break :blk true;
        },
        .list_style => out.omitting(values, mode, &.{ null, null, null }),
        .text_decoration => blk: {
            if (mode == .computed) {
                out.push(values[0]);
                if (!std.mem.eql(u8, values[1], "auto")) out.push(values[1]);
                if (!std.mem.eql(u8, values[2], "solid")) out.push(values[2]);
                break :blk true;
            }
            _ = out.omitting(values, mode, &.{ "none", "auto", "solid", "currentcolor" });
            if (out.len == 0) out.push("none");
            break :blk true;
        },
        .grid_line => out.gridLines(values),
        .columns => blk: {
            if (!std.mem.eql(u8, values[2], "auto") or !std.mem.eql(u8, values[3], "auto")) break :blk false;
            if (!std.mem.eql(u8, values[0], "auto")) out.push(values[0]);
            if (!std.mem.eql(u8, values[1], "auto")) out.push(values[1]);
            if (out.len == 0) out.push("auto");
            break :blk true;
        },
    };
    if (!ok or out.len == 0) {
        return false;
    }
    try out.write(writer);
    return true;
}

// The pieces of a serialized shorthand, slices of the longhand values
const Out = struct {
    pieces: [24][]const u8 = undefined,
    len: usize = 0,

    fn push(self: *Out, piece: []const u8) void {
        self.pieces[self.len] = piece;
        self.len += 1;
    }

    fn write(self: *const Out, writer: *std.Io.Writer) !void {
        for (self.pieces[0..self.len], 0..) |piece, i| {
            if (i > 0) try writer.writeByte(' ');
            try writer.writeAll(piece);
        }
    }

    fn every(self: *Out, values: []const []const u8) bool {
        for (values) |v| self.push(v);
        return true;
    }

    fn fourSides(self: *Out, values: []const []const u8) bool {
        const count = collapseSides(values);
        return self.every(values[0..count]);
    }

    fn twoValues(self: *Out, x: []const u8, y: []const u8) bool {
        self.push(x);
        if (!std.mem.eql(u8, x, y)) self.push(y);
        return true;
    }

    fn sideValues(self: *Out, width: []const u8, style: []const u8, col: []const u8, mode: Mode) bool {
        if (mode == .computed) {
            return self.every(&.{ width, style, col });
        }
        for ([_][]const u8{ width, style, col }, [_][]const u8{ "medium", "none", "currentcolor" }) |v, initial| {
            if (std.mem.eql(u8, v, initial) or std.mem.eql(u8, v, "initial")) continue;
            self.push(v);
        }
        return self.len > 0;
    }

    // The values but those that are `initial` or, as specified, `defaults`
    fn omitting(self: *Out, values: []const []const u8, mode: Mode, defaults: []const ?[]const u8) bool {
        for (values, defaults) |v, default| {
            if (mode == .specified) {
                if (std.mem.eql(u8, v, "initial")) continue;
                if (default) |d| {
                    if (std.mem.eql(u8, v, d)) continue;
                }
            }
            self.push(v);
        }
        return true;
    }

    /// Chrome's shortest form: from the end, a line goes when it is what
    /// leaving it out would give (the line it repeats if that is a name,
    /// else auto).
    fn gridLines(self: *Out, values: []const []const u8) bool {
        var keep = values.len;
        while (keep > 1) : (keep -= 1) {
            const k = keep - 1;
            const from = if (values.len == 4) (if (k == 3) @as(usize, 1) else 0) else 0;
            const implied = if (isGridLineName(values[from])) values[from] else "auto";
            if (!std.mem.eql(u8, values[k], implied)) break;
        }
        for (values[0..keep], 0..) |v, i| {
            if (i > 0) self.push("/");
            self.push(v);
        }
        return true;
    }

    fn borderImage(self: *Out, values: []const []const u8) bool {
        var initial = true;
        for (values, border_image_initial) |v, i| {
            if (!std.mem.eql(u8, v, i)) initial = false;
        }
        if (initial) {
            self.push("none");
            return true;
        }
        self.push(values[0]);
        self.push(values[1]);
        self.push("/");
        self.push(values[2]);
        self.push("/");
        self.push(values[3]);
        self.push(values[4]);
        return true;
    }

    fn borderRadius(self: *Out, corners: []const []const u8) bool {
        var h: [4][]const u8 = undefined;
        var v: [4][]const u8 = undefined;
        for (corners, 0..) |corner, i| {
            if (std.mem.indexOfScalar(u8, corner, ' ')) |space| {
                h[i] = corner[0..space];
                v[i] = std.mem.trimStart(u8, corner[space + 1 ..], " ");
            } else {
                h[i] = corner;
                v[i] = corner;
            }
        }
        const h_count = collapseSides(&h);
        const v_count = collapseSides(&v);
        var same = h_count == v_count;
        for (0..4) |i| {
            if (!std.mem.eql(u8, h[i], v[i])) same = false;
        }
        _ = self.every(h[0..h_count]);
        if (!same) {
            self.push("/");
            _ = self.every(v[0..v_count]);
        }
        return true;
    }
};

const testing = std.testing;

test "shorthands: math simplified as Chrome does" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "calc(1px + 2px)", "calc(3px)" },
        .{ "calc( 1px + 2px )", "calc(3px)" },
        .{ "min(1px, 2px)", "calc(1px)" },
        .{ "calc(10px + 5%)", "calc(5% + 10px)" },
        .{ "calc(1em + 2px)", "calc(1em + 2px)" },
        .{ "calc(100% - 2 * 10px)", "calc(100% - 20px)" },
        .{ "calc((1px + 1px) / 2)", "calc(1px)" },
        .{ "clamp(1px, 5px, 3px)", "calc(3px)" },
        .{ "min(1px, 1em)", null },
        .{ "calc(1px * 2px)", null },
        .{ "calc(1deg + 1px)", null },
    };
    for (cases) |case| {
        const got = try simplifyMath(a, case[0]);
        if (case[1]) |expected| {
            try std.testing.expectEqualStrings(expected, got.?);
        } else {
            try std.testing.expectEqual(null, got);
        }
    }
}

fn expectExpansion(name: []const u8, value: []const u8, expected: ?[]const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const shorthand = find(name).?;
    const expanded = try expand(arena.allocator(), shorthand, value, .{});
    if (expected) |want| {
        const got = expanded orelse {
            std.debug.print("{s}: {s} rejected\n", .{ name, value });
            return error.TestUnexpectedResult;
        };
        for (want, 0..) |w, i| {
            testing.expectEqualStrings(w, got.values[i]) catch |err| {
                std.debug.print("{s}: {s} -> {s}\n", .{ name, value, got.names[i] });
                return err;
            };
        }
    } else if (expanded != null) {
        std.debug.print("{s}: {s} accepted\n", .{ name, value });
        return error.TestUnexpectedResult;
    }
}

test "shorthands: expand as Chrome does" {
    try expectExpansion("margin", "1px 2px", &.{ "1px", "2px", "1px", "2px" });
    try expectExpansion("margin", "1px 2px 3px", &.{ "1px", "2px", "3px", "2px" });
    try expectExpansion("margin", "0", &.{ "0px", "0px", "0px", "0px" });
    try expectExpansion("margin", "1.50PX +3px 1e1px -0px", &.{ "1.5px", "3px", "10px", "0px" });
    try expectExpansion("margin", "1px/**/2px", &.{ "1px", "2px", "1px", "2px" });
    try expectExpansion("margin", "red", null);
    try expectExpansion("margin", "1px 2px 3px 4px 5px", null);
    try expectExpansion("margin", "inherit 1px", null);
    try expectExpansion("padding", "-1px", null);
    try expectExpansion("padding", "auto", null);
    try expectExpansion("border-width", "thin medium", &.{ "thin", "medium", "thin", "medium" });
    try expectExpansion("border-color", "#fff rgb(1,2,3) transparent currentcolor", &.{ "rgb(255, 255, 255)", "rgb(1, 2, 3)", "transparent", "currentcolor" });
    try expectExpansion("border-top", "red solid 2px", &.{ "2px", "solid", "red" });
    try expectExpansion("border-top", "solid solid", null);
    try expectExpansion("border-block-start", "solid", &.{ "initial", "solid", "initial" });
    try expectExpansion("border-radius", "1px 2px / 3px 4px 5px", &.{ "1px 3px", "2px 4px", "1px 5px", "2px 4px" });
    try expectExpansion("border-radius", "1px / 2px / 3px", null);
    try expectExpansion("-webkit-border-radius", "5px 10px", &.{ "5px 10px", "5px 10px", "5px 10px", "5px 10px" });
    try expectExpansion("outline", "1px solid red", &.{ "red", "solid", "1px" });
    try expectExpansion("outline", "invert", null);
    try expectExpansion("flex", "1", &.{ "1", "1", "0%" });
    try expectExpansion("flex", "none", &.{ "0", "0", "auto" });
    try expectExpansion("flex", "0 0 0", &.{ "0", "0", "0px" });
    try expectExpansion("flex", "10px", &.{ "1", "1", "10px" });
    try expectExpansion("flex", "auto 1", &.{ "1", "1", "auto" });
    try expectExpansion("flex", "1 2 3", null);
    try expectExpansion("flex", "-1", null);
    try expectExpansion("flex-flow", "wrap column", &.{ "column", "wrap" });
    try expectExpansion("place-items", "first baseline", &.{ "baseline", "baseline" });
    try expectExpansion("place-items", "center legacy right", &.{ "center", "legacy right" });
    try expectExpansion("place-items", "auto", null);
    try expectExpansion("place-content", "baseline", &.{ "baseline", "start" });
    try expectExpansion("place-content", "last baseline", null);
    try expectExpansion("place-self", "left", null);
    try expectExpansion("list-style", "disc outside none", &.{ "outside", "none", "disc" });
    try expectExpansion("list-style", "none", &.{ "initial", "initial", "none" });
    try expectExpansion("list-style", "url('c.png') none", &.{ "initial", "url(\"c.png\")", "none" });
    try expectExpansion("text-decoration", "line-through wavy blue 3px", &.{ "line-through", "3px", "wavy", "blue" });
    try expectExpansion("text-decoration", "line-through underline", &.{ "underline line-through", "initial", "initial", "initial" });
    try expectExpansion("columns", "2 100px", &.{ "100px", "2", "auto", "auto" });
    try expectExpansion("columns", "1px 0", null);
    try expectExpansion("border-image", "url(a.png) 30 30 / 2px / 1 round", &.{ "url(\"a.png\")", "30", "2px", "1", "round" });
    try expectExpansion("border-image", "linear-gradient(red, blue) 10% fill / 1 / 0 repeat space", &.{ "linear-gradient(red, blue)", "10% fill", "1", "0", "repeat space" });
    try expectExpansion("margin", "var(--x) 1px", &.{ "var(--x) 1px", "var(--x) 1px", "var(--x) 1px", "var(--x) 1px" });
}

fn expectSerialized(name: []const u8, values: []const []const u8, expected: ?[]const u8) !void {
    var buf: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    var declared: [MAX_LONGHANDS]?Declared = undefined;
    for (values, 0..) |v, i| declared[i] = .{ .value = v };
    const ok = try serializeDeclared(find(name).?, declared[0..values.len], &writer);
    if (expected) |want| {
        try testing.expect(ok);
        try testing.expectEqualStrings(want, writer.buffered());
    } else {
        try testing.expect(!ok);
    }
}

test "shorthands: grid lines as Chrome 155 parses and serializes them" {
    try expectExpansion("grid-column", "2", &.{ "2", "auto" });
    try expectExpansion("grid-column", "+2 / auto", &.{ "2", "auto" });
    try expectExpansion("grid-column", "a", &.{ "a", "a" });
    try expectExpansion("grid-column", "Foo", &.{ "Foo", "Foo" });
    try expectExpansion("grid-column", "2 span", &.{ "span 2", "auto" });
    try expectExpansion("grid-column", "SPAN a 2", &.{ "span 2 a", "auto" });
    try expectExpansion("grid-column", "a 2", &.{ "2 a", "auto" });
    try expectExpansion("grid-column", "-1 / -2", &.{ "-1", "-2" });
    try expectExpansion("grid-row", "1 / span 2", &.{ "1", "span 2" });
    try expectExpansion("grid-column", "2 span a", null);
    try expectExpansion("grid-column", "0", null);
    try expectExpansion("grid-column", "span -1", null);
    try expectExpansion("grid-column", "span", null);
    try expectExpansion("grid-column", "1 / 2 / 3", null);
    try expectExpansion("grid-area", "1/1", &.{ "1", "1", "auto", "auto" });
    try expectExpansion("grid-area", "a", &.{ "a", "a", "a", "a" });
    try expectExpansion("grid-area", "a / b / c", &.{ "a", "b", "c", "b" });
    try expectExpansion("grid-area", "2", &.{ "2", "auto", "auto", "auto" });

    try expectSerialized("grid-column", &.{ "2", "auto" }, "2");
    try expectSerialized("grid-column", &.{ "auto", "3" }, "auto / 3");
    try expectSerialized("grid-column", &.{ "a", "a" }, "a");
    try expectSerialized("grid-column", &.{ "a", "b" }, "a / b");
    try expectSerialized("grid-area", &.{ "1", "1", "auto", "auto" }, "1 / 1");
    try expectSerialized("grid-area", &.{ "a", "b", "a", "b" }, "a / b");
    try expectSerialized("grid-area", &.{ "a", "auto", "a", "auto" }, "a / auto");
    try expectSerialized("grid-area", &.{ "1", "auto", "3", "auto" }, "1 / auto / 3");
    try expectSerialized("grid-area", &.{ "1", "2", "3", "4" }, "1 / 2 / 3 / 4");
    try expectSerialized("grid-area", &.{ "auto", "auto", "auto", "auto" }, "auto");
}

test "shorthands: serialize as Chrome does" {
    try expectSerialized("margin", &.{ "1px", "2px", "3px", "2px" }, "1px 2px 3px");
    try expectSerialized("margin", &.{ "1px", "1px", "1px", "1px" }, "1px");
    try expectSerialized("margin", &.{ "inherit", "1px", "1px", "1px" }, null);
    try expectSerialized("margin", &.{ "inherit", "inherit", "inherit", "inherit" }, "inherit");
    try expectSerialized("border-top", &.{ "medium", "none", "currentcolor" }, null);
    try expectSerialized("border-top", &.{ "2px", "solid", "red" }, "2px solid red");
    try expectSerialized("outline", &.{ "initial", "solid", "1px" }, "solid 1px");
    try expectSerialized("flex-flow", &.{ "row", "nowrap" }, "row");
    try expectSerialized("flex-flow", &.{ "row", "wrap" }, "wrap");
    try expectSerialized("list-style", &.{ "inside", "initial", "square" }, "inside square");
    try expectSerialized("text-decoration", &.{ "initial", "auto", "initial", "initial" }, "none");
    try expectSerialized("text-decoration", &.{ "line-through", "3px", "wavy", "blue" }, "line-through 3px wavy blue");
    try expectSerialized("border-radius", &.{ "1px 3px", "2px 4px", "1px 5px", "2px 4px" }, "1px 2px / 3px 4px 5px");
    try expectSerialized("border-radius", &.{ "10px", "10px", "10px", "10px" }, "10px");
    try expectSerialized("columns", &.{ "100px", "2", "auto", "auto" }, "100px 2");
    try expectSerialized("border-image", &.{ "none", "30", "1", "0", "stretch" }, "none 30 / 1 / 0 stretch");
    try expectSerialized("border-image", &.{ "none", "100%", "1", "0", "stretch" }, "none");
}

test "shorthands: longhands parse with their shorthand's grammar" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("1.5px", (try parseLonghand(a, "margin-top", "1.50PX", .{})).value);
    try testing.expectEqualStrings("auto", (try parseLonghand(a, "margin-top", "AUTO", .{})).value);
    try testing.expectEqual(.invalid, try parseLonghand(a, "margin-top", "red", .{}));
    try testing.expectEqual(.invalid, try parseLonghand(a, "margin-top", "10", .{}));
    try testing.expectEqualStrings("10px", (try parseLonghand(a, "margin-top", "10", .{ .quirks = true })).value);
    try testing.expectEqual(.invalid, try parseLonghand(a, "row-gap", "10", .{ .quirks = true }));
    try testing.expectEqual(.invalid, try parseLonghand(a, "padding-left", "-1px", .{}));
    try testing.expectEqual(.unchecked, try parseLonghand(a, "margin-top", "var(--x)", .{}));
    try testing.expectEqual(.unchecked, try parseLonghand(a, "flex-grow", "2", .{}));
    try testing.expectEqualStrings("inherit", (try parseLonghand(a, "top", "Inherit", .{})).value);
}

test "shorthands: cssText candidates, most longhands first" {
    const candidates = shorthandsOf("border-top-width");
    try testing.expectEqual(3, candidates.len);
    try testing.expectEqualStrings("border", all[candidates[0]].name);
    try testing.expectEqualStrings("border-width", all[candidates[1]].name);
    try testing.expectEqualStrings("border-top", all[candidates[2]].name);
    // aliases never serialize
    try testing.expectEqual(1, shorthandsOf("row-gap").len);
}
