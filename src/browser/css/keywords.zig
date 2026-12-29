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

//! The longhands whose values are keywords alone, with the keywords Chrome 155
//! accepts for each (found with CSS.supports over every keyword of every
//! property). A value that isn't one of them is a parse error: CSS.supports is
//! false, el.style ignores it and a stylesheet drops the declaration.

const std = @import("std");

/// Whether `value` parses for the keyword property `name`, or null when
/// `name` isn't one: other grammars aren't checked. CSS-wide keywords and
/// var() are the caller's to accept first.
pub fn check(name: []const u8, value: []const u8) ?bool {
    const trimmed = std.mem.trim(u8, value, &std.ascii.whitespace);
    if (std.mem.eql(u8, name, "display")) {
        return display(trimmed);
    }
    if (std.mem.eql(u8, name, "text-transform")) {
        return textTransform(trimmed);
    }
    if (std.mem.eql(u8, name, "cursor")) {
        // An image cursor has url() or image-set() and its fallback keyword.
        if (std.mem.findScalar(u8, trimmed, '(') != null) return null;
    }
    const allowed = keywords.get(name) orelse return null;
    var lower: [32]u8 = undefined;
    if (trimmed.len > lower.len) return false;
    const kw = std.ascii.lowerString(&lower, trimmed);
    for (allowed) |a| {
        if (std.mem.eql(u8, a, kw)) return true;
    }
    return false;
}

// none | math-auto | [ capitalize | uppercase | lowercase ] || full-width
// || full-size-kana
fn textTransform(value: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, value, &std.ascii.whitespace);
    var count: usize = 0;
    var case = false;
    var width = false;
    var kana = false;
    while (it.next()) |token| : (count += 1) {
        if (std.ascii.eqlIgnoreCase(token, "none") or std.ascii.eqlIgnoreCase(token, "math-auto")) {
            if (count > 0 or it.peek() != null) return false;
            continue;
        }
        if (std.ascii.eqlIgnoreCase(token, "capitalize") or std.ascii.eqlIgnoreCase(token, "uppercase") or std.ascii.eqlIgnoreCase(token, "lowercase")) {
            if (case) return false;
            case = true;
        } else if (std.ascii.eqlIgnoreCase(token, "full-width")) {
            if (width) return false;
            width = true;
        } else if (std.ascii.eqlIgnoreCase(token, "full-size-kana")) {
            if (kana) return false;
            kana = true;
        } else return false;
    }
    return count > 0;
}

// Chrome 155 takes no `always` or `all`, and has no regions.
const break_between = [_][]const u8{ "auto", "avoid", "avoid-page", "page", "left", "right", "recto", "verso", "avoid-column", "column" };

const keywords = std.StaticStringMap([]const []const u8).initComptime(.{
    .{ "position", &.{ "static", "relative", "absolute", "fixed", "sticky" } },
    .{ "float", &.{ "none", "left", "right", "inline-start", "inline-end" } },
    .{ "clear", &.{ "none", "left", "right", "both", "inline-start", "inline-end" } },
    .{ "visibility", &.{ "visible", "hidden", "collapse" } },
    .{ "box-sizing", &.{ "content-box", "border-box" } },
    .{ "table-layout", &.{ "auto", "fixed" } },
    .{ "direction", &.{ "ltr", "rtl" } },
    .{ "unicode-bidi", &.{ "normal", "embed", "isolate", "bidi-override", "isolate-override", "plaintext", "-webkit-isolate", "-webkit-isolate-override", "-webkit-plaintext" } },
    .{ "empty-cells", &.{ "show", "hide" } },
    .{ "caption-side", &.{ "top", "bottom" } },
    .{ "list-style-position", &.{ "inside", "outside" } },
    .{ "resize", &.{ "none", "both", "horizontal", "vertical", "block", "inline", "auto" } },
    .{ "mix-blend-mode", &.{ "normal", "multiply", "screen", "overlay", "darken", "lighten", "color-dodge", "color-burn", "hard-light", "soft-light", "difference", "exclusion", "hue", "saturation", "color", "luminosity", "plus-lighter" } },
    .{ "isolation", &.{ "auto", "isolate" } },
    .{ "backface-visibility", &.{ "visible", "hidden" } },
    .{ "object-fit", &.{ "fill", "contain", "cover", "none", "scale-down" } },
    .{ "pointer-events", &.{ "auto", "none", "visiblepainted", "visiblefill", "visiblestroke", "visible", "painted", "fill", "stroke", "all", "bounding-box" } },
    .{ "user-select", &.{ "auto", "text", "none", "all" } },
    .{ "-webkit-user-select", &.{ "auto", "text", "none", "all" } },
    .{ "text-align", &.{ "start", "end", "left", "right", "center", "justify", "-webkit-left", "-webkit-right", "-webkit-center", "-webkit-match-parent" } },
    .{ "text-align-last", &.{ "auto", "start", "end", "left", "right", "center", "justify" } },
    .{ "overflow-wrap", &.{ "normal", "break-word", "anywhere" } },
    .{ "break-after", &break_between },
    .{ "break-before", &break_between },
    .{ "break-inside", &.{ "auto", "avoid", "avoid-page", "avoid-column" } },
    .{ "word-wrap", &.{ "normal", "break-word", "anywhere" } },
    .{ "border-collapse", &.{ "separate", "collapse" } },
    .{ "text-wrap-mode", &.{ "wrap", "nowrap" } },
    .{ "font-kerning", &.{ "auto", "normal", "none" } },
    .{ "hyphens", &.{ "none", "manual", "auto" } },
    .{ "cursor", &.{ "auto", "default", "none", "context-menu", "help", "pointer", "progress", "wait", "cell", "crosshair", "text", "vertical-text", "alias", "copy", "move", "no-drop", "not-allowed", "grab", "grabbing", "e-resize", "n-resize", "ne-resize", "nw-resize", "s-resize", "se-resize", "sw-resize", "w-resize", "ew-resize", "ns-resize", "nesw-resize", "nwse-resize", "col-resize", "row-resize", "all-scroll", "zoom-in", "zoom-out", "-webkit-grab", "-webkit-grabbing", "-webkit-zoom-in", "-webkit-zoom-out" } },
});

// <display-outside> || <display-inside>, list-item with flow or flow-root,
// or one of the keywords that stand alone.
fn display(value: []const u8) bool {
    var outside = false;
    var inside: ?[]const u8 = null;
    var list_item = false;
    var count: usize = 0;
    var it = std.mem.tokenizeAny(u8, value, &std.ascii.whitespace);
    while (it.next()) |raw| {
        var buf: [24]u8 = undefined;
        if (raw.len > buf.len) return false;
        const kw = std.ascii.lowerString(&buf, raw);
        count += 1;
        if (eqlAny(kw, &.{ "block", "inline" })) {
            if (outside) return false;
            outside = true;
        } else if (eqlAny(kw, &.{ "flow", "flow-root", "table", "flex", "grid", "ruby", "math" })) {
            if (inside != null) return false;
            inside = if (std.mem.eql(u8, kw, "flow")) "flow" else if (std.mem.eql(u8, kw, "flow-root")) "flow-root" else "other";
        } else if (std.mem.eql(u8, kw, "list-item")) {
            if (list_item) return false;
            list_item = true;
        } else {
            // the keywords that stand alone
            return count == 1 and it.peek() == null and eqlAny(kw, &.{
                "none",            "contents",           "inline-block",
                "inline-flex",     "inline-grid",        "inline-table",
                "table-row-group", "table-header-group", "table-footer-group",
                "table-row",       "table-cell",         "table-column-group",
                "table-column",    "table-caption",      "ruby-text",
                "-webkit-box",     "-webkit-inline-box",
            });
        }
    }
    if (count == 0) return false;
    if (list_item) {
        const i = inside orelse return true;
        return !std.mem.eql(u8, i, "other");
    }
    return true;
}

fn eqlAny(value: []const u8, comptime options: []const []const u8) bool {
    inline for (options) |o| {
        if (std.mem.eql(u8, value, o)) return true;
    }
    return false;
}

test "keywords: display" {
    const t = std.testing;
    for ([_][]const u8{ "block", "BLOCK", " block ", "block flex", "inline flow-root", "block flow list-item", "list-item block", "inline grid", "flow", "flow-root", "ruby", "ruby-text", "math", "-webkit-box", "contents", "table-caption", "inline list-item", "block math", "list-item" }) |v| {
        try t.expectEqual(true, check("display", v).?);
    }
    for ([_][]const u8{ "invalid", "", "block inline", "flex flex", "run-in", "inline-list-item", "compact", "grid-lanes", "masonry", "table list-item", "none block", "block none" }) |v| {
        try t.expectEqual(false, check("display", v).?);
    }
}

test "keywords: keyword properties" {
    const t = std.testing;
    try t.expectEqual(true, check("position", "Sticky").?);
    try t.expectEqual(false, check("position", "-webkit-sticky").?);
    try t.expectEqual(false, check("float", "10px").?);
    try t.expectEqual(true, check("cursor", "pointer").?);
    try t.expectEqual(null, check("cursor", "url(a.png), auto"));
    try t.expectEqual(null, check("width", "invalid"));
    try t.expectEqual(true, check("text-transform", "uppercase full-width").?);
    try t.expectEqual(true, check("text-transform", "full-size-kana capitalize full-width").?);
    try t.expectEqual(false, check("text-transform", "uppercase lowercase").?);
    try t.expectEqual(false, check("text-transform", "none uppercase").?);
    try t.expectEqual(false, check("text-transform", "shout").?);
    try t.expectEqual(true, check("text-transform", "math-auto").?);
}
