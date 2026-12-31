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

//! The parts of computing a CSS value that don't need the element tree:
//! mapping logical properties to physical ones, the UA stylesheet's
//! declarations, and turning a specified value into its computed form
//! (relative lengths to px, calc() folded, keywords to numbers), as Chrome
//! reports them in getComputedStyle.

const std = @import("std");
const shorthands = @import("shorthands.zig");
const font_family = @import("font_family.zig");

const Allocator = std.mem.Allocator;

// logical longhand -> physical one, in a horizontal-tb, left-to-right flow
const logical_map: std.StaticStringMap([]const u8) = .initComptime(.{
    .{ "margin-block-start", "margin-top" },
    .{ "margin-block-end", "margin-bottom" },
    .{ "margin-inline-start", "margin-left" },
    .{ "margin-inline-end", "margin-right" },
    .{ "padding-block-start", "padding-top" },
    .{ "padding-block-end", "padding-bottom" },
    .{ "padding-inline-start", "padding-left" },
    .{ "padding-inline-end", "padding-right" },
    .{ "inset-block-start", "top" },
    .{ "inset-block-end", "bottom" },
    .{ "inset-inline-start", "left" },
    .{ "inset-inline-end", "right" },
    .{ "border-block-start-width", "border-top-width" },
    .{ "border-block-start-style", "border-top-style" },
    .{ "border-block-start-color", "border-top-color" },
    .{ "border-block-end-width", "border-bottom-width" },
    .{ "border-block-end-style", "border-bottom-style" },
    .{ "border-block-end-color", "border-bottom-color" },
    .{ "border-inline-start-width", "border-left-width" },
    .{ "border-inline-start-style", "border-left-style" },
    .{ "border-inline-start-color", "border-left-color" },
    .{ "border-inline-end-width", "border-right-width" },
    .{ "border-inline-end-style", "border-right-style" },
    .{ "border-inline-end-color", "border-right-color" },
    .{ "border-start-start-radius", "border-top-left-radius" },
    .{ "border-start-end-radius", "border-top-right-radius" },
    .{ "border-end-start-radius", "border-bottom-left-radius" },
    .{ "border-end-end-radius", "border-bottom-right-radius" },
    .{ "scroll-margin-block-start", "scroll-margin-top" },
    .{ "scroll-margin-block-end", "scroll-margin-bottom" },
    .{ "scroll-margin-inline-start", "scroll-margin-left" },
    .{ "scroll-margin-inline-end", "scroll-margin-right" },
    .{ "scroll-padding-block-start", "scroll-padding-top" },
    .{ "scroll-padding-block-end", "scroll-padding-bottom" },
    .{ "scroll-padding-inline-start", "scroll-padding-left" },
    .{ "scroll-padding-inline-end", "scroll-padding-right" },
    .{ "block-size", "height" },
    .{ "inline-size", "width" },
    .{ "min-block-size", "min-height" },
    .{ "min-inline-size", "min-width" },
    .{ "max-block-size", "max-height" },
    .{ "max-inline-size", "max-width" },
    .{ "overflow-block", "overflow-y" },
    .{ "overflow-inline", "overflow-x" },
});

/// The physical property a logical one (lowercase) sets, or `name` itself:
/// the two share one computed value.
pub fn physical(name: []const u8) []const u8 {
    return logical_map.get(name) orelse name;
}

// Properties whose initial value is currentcolor: they follow `color`.
const current_color_initial: std.StaticStringMap(void) = .initComptime(.{
    .{ "border-top-color", {} },
    .{ "border-right-color", {} },
    .{ "border-bottom-color", {} },
    .{ "border-left-color", {} },
    .{ "outline-color", {} },
    .{ "text-decoration-color", {} },
    .{ "column-rule-color", {} },
    .{ "row-rule-color", {} },
    .{ "text-emphasis-color", {} },
    .{ "caret-color", {} },
    .{ "-webkit-text-fill-color", {} },
    .{ "-webkit-text-stroke-color", {} },
});

/// The specified initial value when it isn't the one the property table
/// records for a default element.
pub fn specifiedInitial(name: []const u8) ?[]const u8 {
    if (current_color_initial.has(name)) {
        return "currentcolor";
    }
    // medium, which a style of none or hidden turns to 0
    if (initial_medium.has(name)) {
        return "medium";
    }
    return null;
}

const initial_medium: std.StaticStringMap(void) = .initComptime(.{
    .{ "border-top-width", {} },
    .{ "border-right-width", {} },
    .{ "border-bottom-width", {} },
    .{ "border-left-width", {} },
    .{ "outline-width", {} },
    .{ "column-rule-width", {} },
});

/// What the UA stylesheet needs to tell an element apart.
pub const UaElement = struct {
    tag: []const u8,
    // an <a> or <area> with an href
    is_link: bool = false,
    // an <input>'s type, lowercase
    input_type: []const u8 = "",
    // a <select> drawn as a list box (multiple, or size > 1)
    list_box: bool = false,
};

const UaDeclaration = struct { []const u8, []const u8 };

fn uaMargins(comptime block: []const u8, comptime inline_: []const u8) [4]UaDeclaration {
    return .{
        .{ "margin-top", block },
        .{ "margin-bottom", block },
        .{ "margin-left", inline_ },
        .{ "margin-right", inline_ },
    };
}

fn uaHeading(comptime size: ?[]const u8, comptime margin: []const u8) []const UaDeclaration {
    const base = uaMargins(margin, "0px") ++ &[_]UaDeclaration{.{ "font-weight", "bold" }};
    return if (size) |s| uaList(base ++ &[_]UaDeclaration{.{ "font-size", s }}) else uaList(base);
}

fn uaList(comptime decls: anytype) []const UaDeclaration {
    const array: [decls.len]UaDeclaration = decls[0..decls.len].*;
    return &array;
}

const ua_list = uaList(uaMargins("1em", "0px") ++ &[_]UaDeclaration{.{ "padding-left", "40px" }});
const ua_monospace = uaList(&[_]UaDeclaration{.{ "font-family", "monospace" }});
const ua_italic = uaList(&[_]UaDeclaration{.{ "font-style", "italic" }});
const ua_pre = uaList(uaMargins("1em", "0px") ++ ua_monospace ++ &[_]UaDeclaration{
    .{ "white-space-collapse", "preserve" },
    .{ "text-wrap-mode", "nowrap" },
});

// Form controls, as Chrome's html.css and its Linux theme size them.
// `font: -webkit-small-control` computes to 13.3333px Arial there.
const ua_control_font = [_]UaDeclaration{
    .{ "font-size", "13.333333px" },
    .{ "font-family", "Arial" },
};
fn uaBorder(comptime width: []const u8, comptime style: []const u8) [8]UaDeclaration {
    return .{
        .{ "border-top-width", width },    .{ "border-right-width", width },
        .{ "border-bottom-width", width }, .{ "border-left-width", width },
        .{ "border-top-style", style },    .{ "border-right-style", style },
        .{ "border-bottom-style", style }, .{ "border-left-style", style },
    };
}
fn uaPadding(comptime block: []const u8, comptime inline_: []const u8) [4]UaDeclaration {
    return .{
        .{ "padding-top", block },
        .{ "padding-bottom", block },
        .{ "padding-left", inline_ },
        .{ "padding-right", inline_ },
    };
}
const ua_clip = [_]UaDeclaration{ .{ "overflow-x", "clip" }, .{ "overflow-y", "clip" } };
const ua_text_input = uaList(ua_control_font ++ uaPadding("1px", "2px") ++ uaBorder("2px", "inset") ++ ua_clip);
const ua_button = uaList(ua_control_font ++ uaPadding("1px", "6px") ++ uaBorder("2px", "outset") ++ [_]UaDeclaration{
    .{ "box-sizing", "border-box" },
    .{ "text-align", "center" },
});
const ua_checkbox = uaList(ua_control_font ++ [_]UaDeclaration{
    .{ "margin-top", "3px" },        .{ "margin-right", "3px" },
    .{ "margin-bottom", "3px" },     .{ "margin-left", "4px" },
    .{ "box-sizing", "border-box" },
});
const ua_radio = uaList(ua_control_font ++ [_]UaDeclaration{
    .{ "margin-top", "3px" },        .{ "margin-right", "3px" },
    .{ "margin-bottom", "0px" },     .{ "margin-left", "5px" },
    .{ "box-sizing", "border-box" },
});
const ua_range = uaList(ua_control_font ++ uaMargins("2px", "2px"));
const ua_color = uaList(ua_control_font ++ uaPadding("1px", "2px") ++ uaBorder("1px", "solid") ++ [_]UaDeclaration{
    .{ "box-sizing", "border-box" },
    .{ "width", "50px" },
    .{ "height", "27px" },
});
const ua_file = uaList(&ua_control_font);
const ua_select = uaList(ua_control_font ++ uaBorder("1px", "solid") ++ ua_clip ++ [_]UaDeclaration{
    .{ "box-sizing", "border-box" },
    .{ "white-space-collapse", "preserve" },
    .{ "text-wrap-mode", "nowrap" },
});
const ua_list_box = uaList(ua_control_font ++ uaBorder("1px", "solid") ++ [_]UaDeclaration{
    .{ "box-sizing", "border-box" },
    .{ "overflow-x", "hidden" },
    .{ "overflow-y", "scroll" },
    .{ "vertical-align", "text-bottom" },
});
const ua_option = uaList(&[_]UaDeclaration{
    .{ "padding-left", "2px" },   .{ "padding-right", "2px" },
    .{ "padding-bottom", "1px" }, .{ "text-wrap-mode", "nowrap" },
});
const ua_textarea = uaList(uaPadding("2px", "2px") ++ uaBorder("1px", "solid") ++ [_]UaDeclaration{
    .{ "font-size", "13.333333px" },
    .{ "font-family", "monospace" },
    .{ "overflow-x", "auto" },
    .{ "overflow-y", "auto" },
    .{ "white-space-collapse", "preserve-breaks" },
});
const ua_progress = uaList(&[_]UaDeclaration{
    .{ "box-sizing", "border-box" },
    .{ "vertical-align", "-0.2em" },
    .{ "width", "10em" },
    .{ "height", "1em" },
});
const ua_meter = uaList(&[_]UaDeclaration{
    .{ "box-sizing", "border-box" },
    .{ "vertical-align", "-0.2em" },
    .{ "width", "5em" },
    .{ "height", "1em" },
});
const ua_replaced = uaList(&ua_clip);

fn uaInput(input_type: []const u8) []const UaDeclaration {
    const by_type: std.StaticStringMap([]const UaDeclaration) = comptime .initComptime(.{
        .{ "checkbox", ua_checkbox },
        .{ "radio", ua_radio },
        .{ "button", ua_button },
        .{ "submit", ua_button },
        .{ "reset", ua_button },
        .{ "range", ua_range },
        .{ "color", ua_color },
        .{ "file", ua_file },
        .{ "image", ua_file },
    });
    return by_type.get(input_type) orelse ua_text_input;
}

// Chrome's html.css, the declarations getComputedStyle commonly sees. display
// and the link color are the StyleManager's.
const ua_sheet: std.StaticStringMap([]const UaDeclaration) = .initComptime(.{
    .{ "body", uaList(uaMargins("8px", "8px")) },
    .{ "p", uaList(uaMargins("1em", "0px")) },
    .{ "dl", uaList(uaMargins("1em", "0px")) },
    .{ "blockquote", uaList(uaMargins("1em", "40px")) },
    .{ "figure", uaList(uaMargins("1em", "40px")) },
    .{ "dd", uaList(&[_]UaDeclaration{.{ "margin-left", "40px" }}) },
    .{ "h1", uaList(uaHeading("2em", "0.67em")) },
    .{ "h2", uaList(uaHeading("1.5em", "0.83em")) },
    .{ "h3", uaList(uaHeading("1.17em", "1em")) },
    .{ "h4", uaList(uaHeading(null, "1.33em")) },
    .{ "h5", uaList(uaHeading("0.83em", "1.67em")) },
    .{ "h6", uaList(uaHeading("0.67em", "2.33em")) },
    .{ "ul", uaList(ua_list ++ &[_]UaDeclaration{.{ "list-style-type", "disc" }}) },
    .{ "menu", uaList(ua_list ++ &[_]UaDeclaration{.{ "list-style-type", "disc" }}) },
    .{ "dir", uaList(ua_list ++ &[_]UaDeclaration{.{ "list-style-type", "disc" }}) },
    .{ "ol", uaList(ua_list ++ &[_]UaDeclaration{.{ "list-style-type", "decimal" }}) },
    .{ "pre", uaList(ua_pre) },
    .{ "listing", uaList(ua_pre) },
    .{ "xmp", uaList(ua_pre) },
    .{ "plaintext", uaList(ua_pre) },
    .{ "code", uaList(ua_monospace) },
    .{ "kbd", uaList(ua_monospace) },
    .{ "samp", uaList(ua_monospace) },
    .{ "tt", uaList(ua_monospace) },
    .{ "b", uaList(&[_]UaDeclaration{.{ "font-weight", "bolder" }}) },
    .{ "strong", uaList(&[_]UaDeclaration{.{ "font-weight", "bolder" }}) },
    .{ "i", uaList(ua_italic) },
    .{ "em", uaList(ua_italic) },
    .{ "cite", uaList(ua_italic) },
    .{ "var", uaList(ua_italic) },
    .{ "dfn", uaList(ua_italic) },
    .{ "address", uaList(ua_italic) },
    .{ "small", uaList(&[_]UaDeclaration{.{ "font-size", "smaller" }}) },
    .{ "big", uaList(&[_]UaDeclaration{.{ "font-size", "larger" }}) },
    .{ "sub", uaList(&[_]UaDeclaration{ .{ "vertical-align", "sub" }, .{ "font-size", "smaller" } }) },
    .{ "sup", uaList(&[_]UaDeclaration{ .{ "vertical-align", "super" }, .{ "font-size", "smaller" } }) },
    .{ "u", uaList(&[_]UaDeclaration{.{ "text-decoration-line", "underline" }}) },
    .{ "ins", uaList(&[_]UaDeclaration{.{ "text-decoration-line", "underline" }}) },
    .{ "s", uaList(&[_]UaDeclaration{.{ "text-decoration-line", "line-through" }}) },
    .{ "strike", uaList(&[_]UaDeclaration{.{ "text-decoration-line", "line-through" }}) },
    .{ "del", uaList(&[_]UaDeclaration{.{ "text-decoration-line", "line-through" }}) },
    .{ "center", uaList(&[_]UaDeclaration{.{ "text-align", "-webkit-center" }}) },
    .{ "caption", uaList(&[_]UaDeclaration{.{ "text-align", "-webkit-center" }}) },
    .{ "th", uaList(&[_]UaDeclaration{
        .{ "font-weight", "bold" },      .{ "text-align", "-internal-center" },
        .{ "padding-top", "1px" },       .{ "padding-right", "1px" },
        .{ "padding-bottom", "1px" },    .{ "padding-left", "1px" },
        .{ "vertical-align", "middle" },
    }) },
    .{ "td", uaList(&[_]UaDeclaration{
        .{ "padding-top", "1px" },       .{ "padding-right", "1px" },
        .{ "padding-bottom", "1px" },    .{ "padding-left", "1px" },
        .{ "vertical-align", "middle" },
    }) },
    .{ "table", uaList(&[_]UaDeclaration{ .{ "border-spacing", "2px" }, .{ "box-sizing", "border-box" }, .{ "text-indent", "initial" } }) },
    .{ "hr", uaList(uaMargins("0.5em", "auto") ++ &[_]UaDeclaration{
        .{ "border-top-style", "inset" },    .{ "border-right-style", "inset" },
        .{ "border-bottom-style", "inset" }, .{ "border-left-style", "inset" },
        .{ "border-top-width", "1px" },      .{ "border-right-width", "1px" },
        .{ "border-bottom-width", "1px" },   .{ "border-left-width", "1px" },
        .{ "color", "gray" },                .{ "overflow-x", "hidden" },
        .{ "overflow-y", "hidden" },
    }) },
    .{ "mark", uaList(&[_]UaDeclaration{ .{ "background-color", "yellow" }, .{ "color", "black" } }) },
    .{ "fieldset", uaList(&[_]UaDeclaration{
        .{ "margin-left", "2px" },                        .{ "margin-right", "2px" },
        .{ "padding-top", "0.35em" },                     .{ "padding-right", "0.75em" },
        .{ "padding-bottom", "0.625em" },                 .{ "padding-left", "0.75em" },
        .{ "border-top-width", "2px" },                   .{ "border-right-width", "2px" },
        .{ "border-bottom-width", "2px" },                .{ "border-left-width", "2px" },
        .{ "border-top-style", "groove" },                .{ "border-right-style", "groove" },
        .{ "border-bottom-style", "groove" },             .{ "border-left-style", "groove" },
        .{ "border-top-color", "rgb(192, 192, 192)" },    .{ "border-right-color", "rgb(192, 192, 192)" },
        .{ "border-bottom-color", "rgb(192, 192, 192)" }, .{ "border-left-color", "rgb(192, 192, 192)" },
    }) },
    .{ "legend", uaList(&[_]UaDeclaration{ .{ "padding-left", "2px" }, .{ "padding-right", "2px" } }) },
    .{ "iframe", uaList(uaBorder("2px", "inset") ++ ua_clip) },
    .{ "button", ua_button },
    .{ "option", ua_option },
    .{ "textarea", ua_textarea },
    .{ "progress", ua_progress },
    .{ "meter", ua_meter },
    .{ "img", ua_replaced },
    .{ "video", ua_replaced },
    .{ "canvas", ua_replaced },
    .{ "embed", ua_replaced },
    .{ "object", ua_replaced },
    .{ "svg", uaList(&[_]UaDeclaration{ .{ "overflow-x", "hidden" }, .{ "overflow-y", "hidden" } }) },
    .{ "thead", uaList(&[_]UaDeclaration{.{ "vertical-align", "middle" }}) },
    .{ "tbody", uaList(&[_]UaDeclaration{.{ "vertical-align", "middle" }}) },
    .{ "tfoot", uaList(&[_]UaDeclaration{.{ "vertical-align", "middle" }}) },
    .{ "tr", uaList(&[_]UaDeclaration{.{ "vertical-align", "middle" }}) },
});

const ua_link = [_]UaDeclaration{
    .{ "color", "rgb(0, 0, 238)" },
    .{ "text-decoration-line", "underline" },
    .{ "cursor", "pointer" },
};

/// The UA stylesheet's declaration of the physical property `name` for the
/// element, if it has one.
pub fn uaValue(el: UaElement, name: []const u8) ?[]const u8 {
    if (el.is_link) {
        for (ua_link) |d| {
            if (std.mem.eql(u8, d[0], name)) return d[1];
        }
    }
    const declarations = if (std.mem.eql(u8, el.tag, "input"))
        uaInput(el.input_type)
    else if (std.mem.eql(u8, el.tag, "select"))
        (if (el.list_box) ua_list_box else ua_select)
    else
        ua_sheet.get(el.tag) orelse return null;
    for (declarations) |d| {
        if (std.mem.eql(u8, d[0], name)) return d[1];
    }
    return null;
}

/// What relative lengths resolve against, in px.
pub const Lengths = struct {
    font_size: f64 = 16,
    root_font_size: f64 = 16,
    viewport_width: f64 = 1920,
    viewport_height: f64 = 1080,
    /// What 100% is, where percentages resolve to lengths.
    percent_base: ?f64 = null,
    /// The font-relative units, where the fonts' metrics are known.
    font_units: []const struct { []const u8, f64 } = &.{},

    pub fn factor(self: Lengths, unit: []const u8) ?f64 {
        for (self.font_units) |entry| {
            if (std.ascii.eqlIgnoreCase(unit, entry[0])) return entry[1];
        }
        const table = [_]struct { []const u8, f64 }{
            .{ "px", 1 },  .{ "cm", 96.0 / 2.54 }, .{ "mm", 96.0 / 25.4 }, .{ "q", 96.0 / 101.6 },
            .{ "in", 96 }, .{ "pt", 96.0 / 72.0 }, .{ "pc", 16 },
        };
        for (table) |entry| {
            if (std.ascii.eqlIgnoreCase(unit, entry[0])) return entry[1];
        }
        if (std.ascii.eqlIgnoreCase(unit, "em")) return self.font_size;
        if (std.ascii.eqlIgnoreCase(unit, "rem")) return self.root_font_size;
        // The synthetic font's x-height and advance are half an em.
        if (std.ascii.eqlIgnoreCase(unit, "ex") or std.ascii.eqlIgnoreCase(unit, "ch")) return self.font_size / 2;
        if (std.ascii.eqlIgnoreCase(unit, "rex") or std.ascii.eqlIgnoreCase(unit, "rch")) return self.root_font_size / 2;
        if (std.ascii.eqlIgnoreCase(unit, "lh")) return self.font_size * 1.2;
        if (std.ascii.eqlIgnoreCase(unit, "rlh")) return self.root_font_size * 1.2;
        const w = self.viewport_width / 100;
        const h = self.viewport_height / 100;
        inline for (.{ "vw", "svw", "lvw", "dvw", "vi", "svi", "lvi", "dvi", "cqw", "cqi" }) |u| {
            if (std.ascii.eqlIgnoreCase(unit, u)) return w;
        }
        inline for (.{ "vh", "svh", "lvh", "dvh", "vb", "svb", "lvb", "dvb", "cqh", "cqb" }) |u| {
            if (std.ascii.eqlIgnoreCase(unit, u)) return h;
        }
        inline for (.{ "vmin", "svmin", "lvmin", "dvmin", "cqmin" }) |u| {
            if (std.ascii.eqlIgnoreCase(unit, u)) return @min(w, h);
        }
        inline for (.{ "vmax", "svmax", "lvmax", "dvmax", "cqmax" }) |u| {
            if (std.ascii.eqlIgnoreCase(unit, u)) return @max(w, h);
        }
        return null;
    }
};

/// `value` with every length in px and every number written the way Chrome
/// serializes it, and calc() and the other math functions folded when their
/// terms all resolve. Strings, url() and #colors are left alone.
pub fn absolutize(arena: Allocator, value: []const u8, lengths: Lengths) ![]const u8 {
    return absolutizeAs(arena, value, lengths, .serialized);
}

/// The numbers of a computed value: to six significant digits, as Chrome
/// serializes them, or exact, as it computes with them (a transform, which
/// getComputedStyle serializes on its own).
pub const Numbers = enum { serialized, exact };

pub fn absolutizeAs(arena: Allocator, value: []const u8, lengths: Lengths, numbers: Numbers) ![]const u8 {
    var buf = std.Io.Writer.Allocating.init(arena);
    absolutizeInto(&buf.writer, value, lengths, numbers) catch return error.OutOfMemory;
    const written = buf.written();
    return if (std.mem.eql(u8, written, value)) value else written;
}

fn writeComputedNumber(w: *std.Io.Writer, number: f64, numbers: Numbers) !void {
    switch (numbers) {
        .serialized => try shorthands.writeNumber(w, number),
        .exact => try w.print("{d}", .{number}),
    }
}

fn absolutizeInto(w: *std.Io.Writer, value: []const u8, lengths: Lengths, numbers: Numbers) !void {
    var i: usize = 0;
    while (i < value.len) {
        const c = value[i];
        if (c == '"' or c == '\'') {
            const end = std.mem.indexOfScalarPos(u8, value, i + 1, c) orelse value.len - 1;
            try w.writeAll(value[i .. end + 1]);
            i = end + 1;
            continue;
        }
        const at_boundary = i == 0 or !isNameChar(value[i - 1]);
        if (at_boundary and c == '#') {
            const end = scanName(value, i + 1);
            try w.writeAll(value[i..end]);
            i = end;
            continue;
        }
        if (at_boundary and std.ascii.isAlphabetic(c) or c == '-' and at_boundary and i + 1 < value.len and std.ascii.isAlphabetic(value[i + 1])) {
            const end = scanName(value, i);
            const name = value[i..end];
            if (end < value.len and value[end] == '(') {
                const close = matchingParen(value, end) orelse value.len - 1;
                if (std.ascii.eqlIgnoreCase(name, "url") or std.ascii.eqlIgnoreCase(name, "var") or std.ascii.eqlIgnoreCase(name, "env")) {
                    try w.writeAll(value[i .. close + 1]);
                    i = close + 1;
                    continue;
                }
                if (isMathFunction(name)) {
                    if (evalMath(value[i .. close + 1], lengths)) |result| {
                        try writeQuantity(w, result);
                        i = close + 1;
                        continue;
                    }
                }
                try w.writeAll(value[i .. end + 1]);
                try absolutizeInto(w, value[end + 1 .. close], lengths, numbers);
                if (close < value.len) try w.writeByte(')');
                i = close + 1;
                continue;
            }
            try w.writeAll(name);
            i = end;
            continue;
        }
        if (at_boundary and startsNumber(value, i)) {
            const end = scanNumber(value, i);
            const unit_end = scanUnit(value, end);
            const number = std.fmt.parseFloat(f64, value[i..end]) catch {
                try w.writeAll(value[i..unit_end]);
                i = unit_end;
                continue;
            };
            const unit = value[end..unit_end];
            if (unit.len == 0 or std.mem.eql(u8, unit, "%")) {
                try writeComputedNumber(w, number, numbers);
                try w.writeAll(unit);
            } else if (lengths.factor(unit)) |factor| {
                try writeComputedNumber(w, number * factor, numbers);
                try w.writeAll("px");
            } else if (std.ascii.eqlIgnoreCase(unit, "ms")) {
                try writeComputedNumber(w, number / 1000, numbers);
                try w.writeByte('s');
            } else {
                try writeComputedNumber(w, number, numbers);
                for (unit) |u| try w.writeByte(std.ascii.toLower(u));
            }
            i = unit_end;
            continue;
        }
        try w.writeByte(c);
        i += 1;
    }
}

fn isNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c >= 0x80;
}

fn scanName(value: []const u8, start: usize) usize {
    var i = start;
    while (i < value.len and (isNameChar(value[i]) or value[i] == '\\')) : (i += 1) {}
    return i;
}

fn startsNumber(value: []const u8, i: usize) bool {
    var j = i;
    if (value[j] == '+' or value[j] == '-') {
        j += 1;
        if (j >= value.len) return false;
    }
    if (std.ascii.isDigit(value[j])) return true;
    return value[j] == '.' and j + 1 < value.len and std.ascii.isDigit(value[j + 1]);
}

fn scanNumber(value: []const u8, start: usize) usize {
    var i = start;
    if (value[i] == '+' or value[i] == '-') i += 1;
    while (i < value.len and std.ascii.isDigit(value[i])) : (i += 1) {}
    if (i + 1 < value.len and value[i] == '.' and std.ascii.isDigit(value[i + 1])) {
        i += 1;
        while (i < value.len and std.ascii.isDigit(value[i])) : (i += 1) {}
    }
    if (i < value.len and (value[i] == 'e' or value[i] == 'E')) {
        var j = i + 1;
        if (j < value.len and (value[j] == '+' or value[j] == '-')) j += 1;
        if (j < value.len and std.ascii.isDigit(value[j])) {
            while (j < value.len and std.ascii.isDigit(value[j])) : (j += 1) {}
            i = j;
        }
    }
    return i;
}

fn scanUnit(value: []const u8, start: usize) usize {
    if (start < value.len and value[start] == '%') return start + 1;
    var i = start;
    while (i < value.len and std.ascii.isAlphabetic(value[i])) : (i += 1) {}
    return i;
}

fn matchingParen(value: []const u8, open: usize) ?usize {
    var depth: usize = 0;
    var i = open;
    while (i < value.len) : (i += 1) {
        switch (value[i]) {
            '(' => depth += 1,
            ')' => {
                depth -= 1;
                if (depth == 0) return i;
            },
            '"', '\'' => i = std.mem.indexOfScalarPos(u8, value, i + 1, value[i]) orelse return null,
            else => {},
        }
    }
    return null;
}

fn isMathFunction(name: []const u8) bool {
    inline for (.{ "calc", "-webkit-calc", "min", "max", "clamp", "abs", "round" }) |f| {
        if (std.ascii.eqlIgnoreCase(name, f)) return true;
    }
    return false;
}

/// A number with an optional px length: what folding calc() leaves.
const Quantity = struct {
    value: f64,
    px: bool,
};

fn writeQuantity(w: *std.Io.Writer, q: Quantity) !void {
    try shorthands.writeNumber(w, q.value);
    if (q.px) try w.writeAll("px");
}

/// The math function `text` (calc(...), min(...)...) folded to one number or
/// px length; null when a term doesn't resolve (a percentage, an unknown
/// unit) or the expression is malformed.
pub fn evalMath(text: []const u8, lengths: Lengths) ?Quantity {
    var p: MathParser = .{ .input = text, .lengths = lengths };
    const q = p.function() orelse return null;
    p.skipSpace();
    if (p.pos != text.len) return null;
    if (!std.math.isFinite(q.value)) return null;
    return q;
}

const MathParser = struct {
    input: []const u8,
    pos: usize = 0,
    lengths: Lengths,
    depth: u8 = 0,

    fn skipSpace(self: *MathParser) void {
        while (self.pos < self.input.len and std.ascii.isWhitespace(self.input[self.pos])) : (self.pos += 1) {}
    }

    fn function(self: *MathParser) ?Quantity {
        self.depth += 1;
        defer self.depth -= 1;
        if (self.depth > 16) return null;
        self.skipSpace();
        const start = self.pos;
        const end = scanName(self.input, start);
        if (end >= self.input.len or self.input[end] != '(') return null;
        const name = self.input[start..end];
        self.pos = end + 1;
        var args: [8]Quantity = undefined;
        var count: usize = 0;
        while (true) {
            if (count == args.len) return null;
            args[count] = self.sum() orelse return null;
            count += 1;
            self.skipSpace();
            if (self.pos >= self.input.len) return null;
            if (self.input[self.pos] == ',') {
                self.pos += 1;
                continue;
            }
            if (self.input[self.pos] == ')') {
                self.pos += 1;
                break;
            }
            return null;
        }
        const list = args[0..count];
        for (list[1..]) |a| {
            if (a.px != list[0].px) return null;
        }
        if (std.ascii.eqlIgnoreCase(name, "calc") or std.ascii.eqlIgnoreCase(name, "-webkit-calc")) {
            return if (count == 1) list[0] else null;
        }
        if (std.ascii.eqlIgnoreCase(name, "min") or std.ascii.eqlIgnoreCase(name, "max")) {
            var result = list[0];
            for (list[1..]) |a| {
                result.value = if (name[1] == 'i' or name[1] == 'I') @min(result.value, a.value) else @max(result.value, a.value);
            }
            return result;
        }
        if (std.ascii.eqlIgnoreCase(name, "clamp")) {
            if (count != 3) return null;
            return .{ .value = @max(list[0].value, @min(list[1].value, list[2].value)), .px = list[0].px };
        }
        if (std.ascii.eqlIgnoreCase(name, "abs")) {
            return if (count == 1) .{ .value = @abs(list[0].value), .px = list[0].px } else null;
        }
        if (std.ascii.eqlIgnoreCase(name, "round")) {
            // To the nearest, halves up; the other strategies are left alone.
            const step: f64 = if (count == 2) @abs(list[1].value) else if (count == 1 and !list[0].px) 1 else return null;
            if (step == 0) return null;
            return .{ .value = @floor(list[0].value / step + 0.5) * step, .px = list[0].px };
        }
        return null;
    }

    fn sum(self: *MathParser) ?Quantity {
        var left = self.product() orelse return null;
        while (true) {
            self.skipSpace();
            if (self.pos >= self.input.len) return left;
            const op = self.input[self.pos];
            if (op != '+' and op != '-') return left;
            // Without whitespace on both sides it is a number's sign.
            if (!std.ascii.isWhitespace(self.input[self.pos - 1])) return null;
            self.pos += 1;
            if (self.pos >= self.input.len or !std.ascii.isWhitespace(self.input[self.pos])) return null;
            const right = self.product() orelse return null;
            if (left.px != right.px) {
                // a unitless zero added to a length
                if (left.value == 0 and !left.px) {
                    left.px = true;
                } else if (!(right.value == 0 and !right.px)) {
                    return null;
                }
            }
            left.value = if (op == '+') left.value + right.value else left.value - right.value;
        }
    }

    fn product(self: *MathParser) ?Quantity {
        var left = self.factor() orelse return null;
        while (true) {
            self.skipSpace();
            if (self.pos >= self.input.len) return left;
            const op = self.input[self.pos];
            if (op != '*' and op != '/') return left;
            self.pos += 1;
            const right = self.factor() orelse return null;
            if (op == '*') {
                if (left.px and right.px) return null;
                left = .{ .value = left.value * right.value, .px = left.px or right.px };
            } else {
                if (right.px or right.value == 0) return null;
                left.value /= right.value;
            }
        }
    }

    fn factor(self: *MathParser) ?Quantity {
        self.skipSpace();
        if (self.pos >= self.input.len) return null;
        const c = self.input[self.pos];
        if (c == '(') {
            self.pos += 1;
            const inner = self.sum() orelse return null;
            self.skipSpace();
            if (self.pos >= self.input.len or self.input[self.pos] != ')') return null;
            self.pos += 1;
            return inner;
        }
        if (startsNumber(self.input, self.pos)) {
            const end = scanNumber(self.input, self.pos);
            const unit_end = scanUnit(self.input, end);
            const number = std.fmt.parseFloat(f64, self.input[self.pos..end]) catch return null;
            const unit = self.input[end..unit_end];
            self.pos = unit_end;
            if (unit.len == 0) return .{ .value = number, .px = false };
            if (unit[0] == '%') {
                const base = self.lengths.percent_base orelse return null;
                return .{ .value = number * base / 100, .px = true };
            }
            const f = self.lengths.factor(unit) orelse return null;
            return .{ .value = number * f, .px = true };
        }
        if (std.ascii.isAlphabetic(c) or c == '-') {
            return self.function();
        }
        return null;
    }
};

/// A border or outline width keyword in px.
pub fn lineWidthKeyword(value: []const u8) ?[]const u8 {
    if (std.ascii.eqlIgnoreCase(value, "thin")) return "1px";
    if (std.ascii.eqlIgnoreCase(value, "medium")) return "3px";
    if (std.ascii.eqlIgnoreCase(value, "thick")) return "5px";
    return null;
}

/// font-weight as a number: the keywords, and bolder/lighter against the
/// parent's weight.
pub fn fontWeight(value: []const u8, parent: f64) ?f64 {
    if (std.ascii.eqlIgnoreCase(value, "normal")) return 400;
    if (std.ascii.eqlIgnoreCase(value, "bold")) return 700;
    if (std.ascii.eqlIgnoreCase(value, "bolder")) {
        if (parent < 350) return 400;
        if (parent < 550) return 700;
        return @max(parent, 900);
    }
    if (std.ascii.eqlIgnoreCase(value, "lighter")) {
        if (parent < 100) return parent;
        if (parent < 550) return 100;
        if (parent < 750) return 400;
        return 700;
    }
    const number = std.fmt.parseFloat(f64, value) catch return null;
    if (number < 1 or number > 1000) return null;
    return number;
}

/// Whether the property's value is case-sensitive, so a lone identifier keeps
/// its case.
pub fn keepsCase(name: []const u8) bool {
    const names: std.StaticStringMap(void) = .initComptime(.{
        .{ "font-family", {} },
        .{ "animation-name", {} },
        .{ "content", {} },
        .{ "quotes", {} },
        .{ "counter-reset", {} },
        .{ "counter-increment", {} },
        .{ "counter-set", {} },
        .{ "grid-area", {} },
        .{ "grid-row-start", {} },
        .{ "grid-row-end", {} },
        .{ "grid-column-start", {} },
        .{ "grid-column-end", {} },
        .{ "grid-template-areas", {} },
        .{ "view-transition-name", {} },
        .{ "anchor-name", {} },
        .{ "position-anchor", {} },
        .{ "container-name", {} },
        .{ "font-feature-settings", {} },
        .{ "font-variation-settings", {} },
        .{ "list-style-type", {} },
        .{ "transition-property", {} },
        .{ "will-change", {} },
        .{ "page", {} },
    });
    return names.has(name);
}

/// Whether `value` is one identifier, which a computed value lowercases.
pub fn isIdent(value: []const u8) bool {
    if (value.len == 0 or std.ascii.isDigit(value[0])) return false;
    for (value) |c| {
        if (!isNameChar(c)) return false;
    }
    return !(value[0] == '-' and value.len > 1 and std.ascii.isDigit(value[1]));
}

/// font-family with each quoted family in double quotes, as Chrome
/// serializes it.
pub fn fontFamily(arena: Allocator, value: []const u8) ![]const u8 {
    return (font_family.serialize(arena, value) catch return error.OutOfMemory) orelse value;
}

/// A longhand a shorthand of `cascade_shorthands` sets, and its value.
pub const CascadedLonghand = struct {
    name: []const u8,
    value: []const u8,
};

/// The shorthands the CSSOM keeps whole, as declared, but whose longhands
/// the cascade needs: getComputedStyle(el).backgroundColor after
/// `background: red`, the font-size of `font: 12px Arial`.
pub const cascade_shorthands: std.StaticStringMap([]const []const u8) = .initComptime(.{
    .{ "background", &[_][]const u8{ "background-color", "background-image", "background-repeat" } },
    .{ "font", &[_][]const u8{ "font-style", "font-variant-caps", "font-weight", "font-stretch", "font-size", "line-height", "font-family" } },
    .{ "transition", &[_][]const u8{ "transition-property", "transition-duration", "transition-timing-function", "transition-delay", "transition-behavior" } },
    .{ "animation", &[_][]const u8{ "animation-duration", "animation-timing-function", "animation-delay", "animation-iteration-count", "animation-direction", "animation-fill-mode", "animation-play-state", "animation-name" } },
});

/// The longhands a `cascade_shorthands` declaration sets, each omitted one
/// to its initial value; null when the value doesn't parse, or holds a var()
/// that only computing it can resolve.
pub fn cascadeLonghands(arena: Allocator, name: []const u8, raw: []const u8) !?[]const CascadedLonghand {
    const longhands = cascade_shorthands.get(name) orelse return null;
    const value = std.mem.trim(u8, raw, &std.ascii.whitespace);
    if (value.len == 0 or shorthands.usesSubstitution(value)) {
        return null;
    }
    const out = try arena.alloc(CascadedLonghand, longhands.len);
    if (shorthands.cssWideKeyword(value)) |kw| {
        for (longhands, 0..) |longhand, i| {
            out[i] = .{ .name = longhand, .value = kw };
        }
        return out;
    }
    var values: [8][]const u8 = undefined;
    const ok = switch (name[0]) {
        'b' => try backgroundParts(arena, value, &values),
        'f' => fontParts(value, &values),
        't' => try listParts(arena, value, &transition_parts, &values),
        else => try listParts(arena, value, &animation_parts, &values),
    };
    if (!ok) {
        return null;
    }
    for (longhands, 0..) |longhand, i| {
        out[i] = .{ .name = longhand, .value = values[i] };
    }
    return out;
}

// The color of the last layer, which alone may have one, and each layer's
// image and repeat
fn backgroundParts(arena: Allocator, value: []const u8, out: *[8][]const u8) !bool {
    var images: std.ArrayList(u8) = .empty;
    var repeats: std.ArrayList(u8) = .empty;
    out[0] = "transparent";
    var it = ValueTokens{ .text = value };
    var image: []const u8 = "none";
    var repeat: std.ArrayList(u8) = .empty;
    var done = false;
    while (!done) {
        const token = it.next() orelse "";
        done = token.len == 0;
        if (done or std.mem.eql(u8, token, ",")) {
            if (images.items.len > 0) {
                try images.appendSlice(arena, ", ");
                try repeats.appendSlice(arena, ", ");
            }
            try images.appendSlice(arena, image);
            try repeats.appendSlice(arena, if (repeat.items.len > 0) repeat.items else "repeat");
            image = "none";
            repeat = .empty;
            // the color is the last layer's
            if (!done) out[0] = "transparent";
            continue;
        }
        if (isImageToken(token)) {
            image = token;
        } else if (isRepeatToken(token)) {
            if (repeat.items.len > 0) try repeat.append(arena, ' ');
            try repeat.appendSlice(arena, token);
        } else if (isColorToken(token)) {
            out[0] = token;
        }
    }
    out[1] = images.items;
    out[2] = repeats.items;
    return true;
}

fn isImageToken(token: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(token, "none")) return true;
    inline for (.{ "url(", "linear-gradient(", "radial-gradient(", "conic-gradient(", "repeating-linear-gradient(", "repeating-radial-gradient(", "repeating-conic-gradient(", "image-set(", "-webkit-image-set(", "cross-fade(", "image(", "-webkit-gradient(", "-webkit-linear-gradient(", "-webkit-radial-gradient(" }) |f| {
        if (std.ascii.startsWithIgnoreCase(token, f)) return true;
    }
    return false;
}

fn isRepeatToken(token: []const u8) bool {
    inline for (.{ "repeat", "repeat-x", "repeat-y", "no-repeat", "space", "round" }) |kw| {
        if (std.ascii.eqlIgnoreCase(token, kw)) return true;
    }
    return false;
}

fn isColorToken(token: []const u8) bool {
    if (token.len == 0) return false;
    if (token[0] == '#') return true;
    inline for (.{ "rgb(", "rgba(", "hsl(", "hsla(", "hwb(", "lab(", "lch(", "oklab(", "oklch(", "color(", "color-mix(", "light-dark(" }) |f| {
        if (std.ascii.startsWithIgnoreCase(token, f)) return true;
    }
    if (std.ascii.eqlIgnoreCase(token, "currentcolor") or std.ascii.eqlIgnoreCase(token, "transparent")) {
        return true;
    }
    if (!isIdent(token)) {
        return false;
    }
    // Any other identifier of a layer is a color name
    var buf: [16]u8 = undefined;
    if (token.len > buf.len) return true;
    return !background_keywords.has(std.ascii.lowerString(&buf, token));
}

const background_keywords: std.StaticStringMap(void) = .initComptime(.{
    .{ "none", {} },        .{ "repeat", {} },  .{ "repeat-x", {} },   .{ "repeat-y", {} },
    .{ "no-repeat", {} },   .{ "space", {} },   .{ "round", {} },      .{ "scroll", {} },
    .{ "fixed", {} },       .{ "local", {} },   .{ "center", {} },     .{ "left", {} },
    .{ "right", {} },       .{ "top", {} },     .{ "bottom", {} },     .{ "auto", {} },
    .{ "cover", {} },       .{ "contain", {} }, .{ "border-box", {} }, .{ "padding-box", {} },
    .{ "content-box", {} }, .{ "text", {} },
});

// Whitespace-separated, with parens, quotes and commas kept apart
const ValueTokens = struct {
    text: []const u8,
    pos: usize = 0,

    fn next(self: *ValueTokens) ?[]const u8 {
        const text = self.text;
        while (self.pos < text.len and std.ascii.isWhitespace(text[self.pos])) {
            self.pos += 1;
        }
        if (self.pos >= text.len) {
            return null;
        }
        const start = self.pos;
        if (text[start] == ',' or text[start] == '/') {
            self.pos += 1;
            return text[start..self.pos];
        }
        var depth: usize = 0;
        while (self.pos < text.len) : (self.pos += 1) {
            const c = text[self.pos];
            switch (c) {
                '(' => depth += 1,
                ')' => depth -|= 1,
                '"', '\'' => {
                    const end = std.mem.indexOfScalarPos(u8, text, self.pos + 1, c) orelse text.len - 1;
                    self.pos = end;
                },
                else => if (depth == 0 and (std.ascii.isWhitespace(c) or c == ',' or c == '/')) break,
            }
        }
        return text[start..self.pos];
    }
};

const font_size_keywords: std.StaticStringMap(void) = .initComptime(.{
    .{ "xx-small", {} }, .{ "x-small", {} }, .{ "small", {} },    .{ "medium", {} },
    .{ "large", {} },    .{ "x-large", {} }, .{ "xx-large", {} }, .{ "xxx-large", {} },
    .{ "larger", {} },   .{ "smaller", {} },
});

const font_stretch_keywords: std.StaticStringMap([]const u8) = .initComptime(.{
    .{ "ultra-condensed", "50%" },
    .{ "extra-condensed", "62.5%" },
    .{ "condensed", "75%" },
    .{ "semi-condensed", "87.5%" },
    .{ "semi-expanded", "112.5%" },
    .{ "expanded", "125%" },
    .{ "extra-expanded", "150%" },
    .{ "ultra-expanded", "200%" },
});

fn stretchKeyword(percent: []const u8) ?[]const u8 {
    for (font_stretch_keywords.keys(), font_stretch_keywords.values()) |k, v| {
        if (std.mem.eql(u8, v, percent)) return k;
    }
    return null;
}

/// A font-stretch keyword as the percentage it computes to.
pub fn fontStretch(value: []const u8) ?[]const u8 {
    if (std.ascii.eqlIgnoreCase(value, "normal")) return "100%";
    var buf: [16]u8 = undefined;
    if (value.len > buf.len) return null;
    return font_stretch_keywords.get(std.ascii.lowerString(&buf, value));
}

// [style || variant || weight || stretch]? size [/ line-height]? family
fn fontParts(value: []const u8, out: *[8][]const u8) bool {
    // style, variant-caps, weight, stretch, size, line-height, family
    var parts: [7]?[]const u8 = @splat(null);
    var it = ValueTokens{ .text = value };
    var prefix: usize = 0;
    const size = while (it.next()) |token| {
        if (std.ascii.eqlIgnoreCase(token, "normal")) {
            prefix += 1;
        } else if (std.ascii.eqlIgnoreCase(token, "italic") or std.ascii.eqlIgnoreCase(token, "oblique")) {
            if (parts[0] != null) return false;
            parts[0] = token;
        } else if (std.ascii.eqlIgnoreCase(token, "small-caps")) {
            if (parts[1] != null) return false;
            parts[1] = token;
        } else if (fontWeight(token, 400) != null and !std.ascii.eqlIgnoreCase(token, "normal")) {
            if (parts[2] != null) return false;
            parts[2] = token;
        } else if (fontStretch(token) != null) {
            if (parts[3] != null) return false;
            parts[3] = token;
        } else {
            break token;
        }
        if (prefix > 4) return false;
    } else return false;

    const is_size = font_size_keywords.has(size) or std.mem.endsWith(u8, size, ")") or blk: {
        const dim = shorthands.parseDimension(size) orelse break :blk false;
        break :blk dim.value >= 0 and (dim.unit.len > 0 or dim.value == 0);
    };
    if (!is_size) {
        return false;
    }
    parts[4] = size;
    var rest = value[it.pos..];
    var after = ValueTokens{ .text = rest };
    if (after.next()) |token| {
        if (std.mem.eql(u8, token, "/")) {
            parts[5] = after.next() orelse return false;
            rest = rest[after.pos..];
        }
    }
    const family = std.mem.trim(u8, rest, &std.ascii.whitespace);
    if (family.len == 0) {
        return false;
    }
    parts[6] = family;
    const defaults = [_][]const u8{ "normal", "normal", "normal", "normal", "medium", "normal", "" };
    for (parts, 0..) |part, i| {
        out[i] = part orelse defaults[i];
    }
    return true;
}

const ListPart = struct {
    initial: []const u8,
    kind: enum { time, easing, keyword, count, name },
    keywords: []const []const u8 = &.{},
    // An animation's duration also takes auto, which computes to 0s.
    auto: bool = false,
};

const easing_keywords = [_][]const u8{ "ease", "linear", "ease-in", "ease-out", "ease-in-out", "step-start", "step-end" };

const transition_parts = [_]ListPart{
    .{ .initial = "all", .kind = .name },
    .{ .initial = "0s", .kind = .time },
    .{ .initial = "ease", .kind = .easing },
    .{ .initial = "0s", .kind = .time },
    .{ .initial = "normal", .kind = .keyword, .keywords = &.{ "normal", "allow-discrete" } },
};

const animation_parts = [_]ListPart{
    .{ .initial = "0s", .kind = .time, .auto = true },
    .{ .initial = "ease", .kind = .easing },
    .{ .initial = "0s", .kind = .time },
    .{ .initial = "1", .kind = .count },
    .{ .initial = "normal", .kind = .keyword, .keywords = &.{ "normal", "reverse", "alternate", "alternate-reverse" } },
    .{ .initial = "none", .kind = .keyword, .keywords = &.{ "none", "forwards", "backwards", "both" } },
    .{ .initial = "running", .kind = .keyword, .keywords = &.{ "running", "paused" } },
    .{ .initial = "none", .kind = .name },
};

// transition and animation: comma-separated items, each longhand the list of
// its part of every item. A token goes to the first part, in order, that
// takes it and isn't set yet.
fn listParts(arena: Allocator, value: []const u8, comptime parts: []const ListPart, out: *[8][]const u8) !bool {
    var lists: [parts.len]std.ArrayList(u8) = @splat(.empty);
    var it = ValueTokens{ .text = value };
    var done = false;
    while (!done) {
        var item: [parts.len]?[]const u8 = @splat(null);
        var empty = true;
        while (true) {
            const token = it.next() orelse {
                done = true;
                break;
            };
            if (std.mem.eql(u8, token, ",")) break;
            empty = false;
            const slot = inline for (parts, 0..) |part, i| {
                if (item[i] == null and partTakes(part, token)) break i;
            } else return false;
            item[slot] = if (parts[slot].auto and std.ascii.eqlIgnoreCase(token, "auto")) parts[slot].initial else token;
        }
        if (empty) {
            return false;
        }
        inline for (parts, 0..) |part, i| {
            if (lists[i].items.len > 0) try lists[i].appendSlice(arena, ", ");
            try lists[i].appendSlice(arena, item[i] orelse part.initial);
        }
    }
    inline for (0..parts.len) |i| {
        out[i] = lists[i].items;
    }
    return true;
}

fn partTakes(part: ListPart, token: []const u8) bool {
    switch (part.kind) {
        .time => {
            if (part.auto and std.ascii.eqlIgnoreCase(token, "auto")) return true;
            const dim = shorthands.parseDimension(token) orelse return false;
            return std.ascii.eqlIgnoreCase(dim.unit, "s") or std.ascii.eqlIgnoreCase(dim.unit, "ms");
        },
        .easing => {
            inline for (easing_keywords) |kw| {
                if (std.ascii.eqlIgnoreCase(token, kw)) return true;
            }
            return std.ascii.startsWithIgnoreCase(token, "cubic-bezier(") or std.ascii.startsWithIgnoreCase(token, "steps(") or std.ascii.startsWithIgnoreCase(token, "linear(");
        },
        .keyword => {
            for (part.keywords) |kw| {
                if (std.ascii.eqlIgnoreCase(token, kw)) return true;
            }
            return false;
        },
        .count => {
            if (std.ascii.eqlIgnoreCase(token, "infinite")) return true;
            const number = std.fmt.parseFloat(f64, token) catch return false;
            return number >= 0;
        },
        .name => return isIdent(token) or token[0] == '"' or token[0] == '\'',
    }
}

/// A computed font, transition or animation from its longhands' resolved
/// values, in `cascade_shorthands` order, as Chrome writes it: the values
/// that aren't initial.
pub fn serializeCascadeShorthand(arena: Allocator, name: []const u8, values: []const []const u8) ![]const u8 {
    var buf = std.Io.Writer.Allocating.init(arena);
    const w = &buf.writer;
    if (std.mem.eql(u8, name, "font")) {
        // style, variant-caps, weight, stretch, size, line-height, family
        const omit = [_][]const u8{ "normal", "normal", "400", "100%" };
        for (values[0..4], omit, 0..) |v, o, i| {
            if (std.mem.eql(u8, v, o)) continue;
            // A stretch with a keyword is written as it
            const text = if (i == 3) stretchKeyword(v) orelse return "" else v;
            w.print("{s} ", .{text}) catch return error.OutOfMemory;
        }
        w.writeAll(values[4]) catch return error.OutOfMemory;
        if (!std.mem.eql(u8, values[5], "normal")) {
            w.print(" / {s}", .{values[5]}) catch return error.OutOfMemory;
        }
        w.print(" {s}", .{values[6]}) catch return error.OutOfMemory;
        return buf.written();
    }
    const is_transition = std.mem.eql(u8, name, "transition");
    const parts: []const ListPart = if (is_transition) &transition_parts else &animation_parts;
    // the lists, item by item
    var lists: [8]std.mem.SplitIterator(u8, .sequence) = undefined;
    for (values, 0..) |v, i| {
        lists[i] = std.mem.splitSequence(u8, v, ", ");
    }
    const count = std.mem.count(u8, values[0], ", ") + 1;
    for (values[1..]) |v| {
        if (std.mem.count(u8, v, ", ") + 1 != count) return "";
    }
    for (0..count) |n| {
        if (n > 0) w.writeAll(", ") catch return error.OutOfMemory;
        var item: [8][]const u8 = undefined;
        for (0..values.len) |i| {
            item[i] = lists[i].next() orelse "";
        }
        var wrote = false;
        // the first time is the duration: written when a delay follows
        const duration: usize = if (is_transition) 1 else 0;
        const delay: usize = if (is_transition) 3 else 2;
        for (0..values.len) |i| {
            const default = std.mem.eql(u8, item[i], parts[i].initial);
            const needed = i == duration and !std.mem.eql(u8, item[delay], parts[delay].initial);
            if (default and !needed) continue;
            if (wrote) w.writeByte(' ') catch return error.OutOfMemory;
            w.writeAll(item[i]) catch return error.OutOfMemory;
            wrote = true;
        }
        if (!wrote) {
            w.writeAll(if (is_transition) "all" else "none") catch return error.OutOfMemory;
        }
    }
    return buf.written();
}

const testing = std.testing;

test "computed: absolutize lengths" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lengths: Lengths = .{ .font_size = 20, .root_font_size = 10 };
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "1em", "20px" },
        .{ "2rem", "20px" },
        .{ "1.50px", "1.5px" },
        .{ "10%", "10%" },
        .{ "auto", "auto" },
        .{ "calc(1em + 2px)", "22px" },
        .{ "calc(10% + 2px)", "calc(10% + 2px)" },
        .{ "min(1px, 2em)", "1px" },
        .{ "1in", "96px" },
        .{ "0 0 2px #1e1e1e", "0 0 2px #1e1e1e" },
        .{ "translate3d(1em, 0, 0)", "translate3d(20px, 0, 0)" },
        .{ "url(a1em.png) 1em", "url(a1em.png) 20px" },
        .{ "500ms", "0.5s" },
        .{ "\"1em\"", "\"1em\"" },
        .{ "h1", "h1" },
        .{ "-1em", "-20px" },
    };
    for (cases) |case| {
        try testing.expectEqualStrings(case[1], try absolutize(a, case[0], lengths));
    }
}

test "computed: font weights" {
    try testing.expectEqual(700, fontWeight("bold", 400));
    try testing.expectEqual(700, fontWeight("bolder", 400));
    try testing.expectEqual(900, fontWeight("bolder", 700));
    try testing.expectEqual(100, fontWeight("lighter", 400));
    try testing.expectEqual(null, fontWeight("heavy", 400));
}

test "computed: cascade shorthands" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { []const u8, []const u8, ?[]const []const u8 }{
        .{ "background", "red", &.{ "red", "none", "repeat" } },
        .{ "background", "url(a.png) no-repeat, #fff", &.{ "#fff", "url(a.png), none", "no-repeat, repeat" } },
        .{ "background", "url(a.png)", &.{ "transparent", "url(a.png)", "repeat" } },
        .{ "background", "rgb(0, 0, 255) url(a.png) repeat-x", &.{ "rgb(0, 0, 255)", "url(a.png)", "repeat-x" } },
        .{ "font", "12px Arial", &.{ "normal", "normal", "normal", "normal", "12px", "normal", "Arial" } },
        .{ "font", "italic bold 1.2em/1.5 \"Helvetica Neue\", sans-serif", &.{ "italic", "normal", "bold", "normal", "1.2em", "1.5", "\"Helvetica Neue\", sans-serif" } },
        .{ "font", "bold Arial", null },
        .{ "transition", "opacity 1s", &.{ "opacity", "1s", "ease", "0s", "normal" } },
        .{ "transition", "opacity .15s linear, transform 1s 2s", &.{ "opacity, transform", ".15s, 1s", "linear, ease", "0s, 2s", "normal, normal" } },
        .{ "animation", "spin 2s linear infinite", &.{ "2s", "linear", "0s", "infinite", "normal", "none", "running", "spin" } },
        .{ "animation", "1s 2s 3s", null },
    };
    for (cases) |case| {
        const got = try cascadeLonghands(a, case[0], case[1]);
        const expected = case[2] orelse {
            try testing.expectEqual(null, got);
            continue;
        };
        try testing.expectEqual(expected.len, got.?.len);
        for (expected, got.?) |e, g| {
            try testing.expectEqualStrings(e, g.value);
        }
    }

    try testing.expectEqualStrings("opacity 1s", try serializeCascadeShorthand(a, "transition", &.{ "opacity", "1s", "ease", "0s", "normal" }));
    try testing.expectEqualStrings("all", try serializeCascadeShorthand(a, "transition", &.{ "all", "0s", "ease", "0s", "normal" }));
    try testing.expectEqualStrings("2s linear infinite spin", try serializeCascadeShorthand(a, "animation", &.{ "2s", "linear", "0s", "infinite", "normal", "none", "running", "spin" }));
    try testing.expectEqualStrings("none", try serializeCascadeShorthand(a, "animation", &.{ "0s", "ease", "0s", "1", "normal", "none", "running", "none" }));
    try testing.expectEqualStrings("10px \"Times New Roman\"", try serializeCascadeShorthand(a, "font", &.{ "normal", "normal", "400", "100%", "10px", "normal", "\"Times New Roman\"" }));
    try testing.expectEqualStrings("300 condensed 14px / 20px monospace", try serializeCascadeShorthand(a, "font", &.{ "normal", "normal", "300", "75%", "14px", "20px", "monospace" }));
}

test "computed: UA declarations" {
    try testing.expectEqualStrings("8px", uaValue(.{ .tag = "body" }, "margin-left").?);
    try testing.expectEqualStrings("2em", uaValue(.{ .tag = "h1" }, "font-size").?);
    try testing.expectEqual(null, uaValue(.{ .tag = "h4" }, "font-size"));
    try testing.expectEqualStrings("pointer", uaValue(.{ .tag = "a", .is_link = true }, "cursor").?);
    try testing.expectEqual(null, uaValue(.{ .tag = "div" }, "margin-top"));
}
