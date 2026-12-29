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

const js = @import("../js/js.zig");
const Frame = @import("../Frame.zig");
const Tokenizer = @import("../css/Tokenizer.zig");
const css_supports = @import("../css/supports.zig");
const HighlightRegistry = @import("css/Highlight.zig").HighlightRegistry;
const TypedOM = @import("css/TypedOM.zig");

const CSS = @This();
_pad: bool = false,

pub const init: CSS = .{};

// Extract the X value from a transfrom. This could come from a translate,
// translatex, translate3d or matrix function.
pub fn parseTranslateX(value: []const u8) f64 {
    var total: f64 = 0.0;
    var tokenizer: Tokenizer = .{ .input = value };
    while (tokenizer.next()) |token| {
        const name = switch (token) {
            .function => |name| name,
            else => continue,
        };
        const x_arg: usize = blk: {
            if (std.ascii.eqlIgnoreCase(name, "translatex") or std.ascii.eqlIgnoreCase(name, "translate") or std.ascii.eqlIgnoreCase(name, "translate3d")) {
                // x is the first arg in all these cases
                break :blk 0;
            }
            if (std.ascii.eqlIgnoreCase(name, "matrix")) {
                // x is the 4th arg in the matrix
                break :blk 4;
            }
            continue;
        };

        var arg: usize = 0;
        while (tokenizer.next()) |t| {
            switch (t) {
                .close_parenthesis => break,
                .comma => arg += 1,
                .number => |n| if (arg == x_arg) {
                    total += n.value;
                },
                .dimension => |d| if (arg == x_arg and std.ascii.eqlIgnoreCase(d.unit, "px")) {
                    total += d.value;
                },
                else => {},
            }
        }
    }
    return total;
}

/// Escapes a CSS identifier string
/// https://drafts.csswg.org/cssom/#the-css.escape()-method
pub fn escape(value: []const u8, frame: *Frame) ![]const u8 {
    if (value.len == 0) {
        return "";
    }

    const first = value[0];
    if (first == '-' and value.len == 1) {
        return "\\-";
    }

    // Count how many characters we need for the output
    var out_len: usize = escapeLen(true, first);
    for (value[1..], 0..) |c, i| {
        // Second char (i==0) is a digit and first is '-', needs hex escape
        if (i == 0 and first == '-' and c >= '0' and c <= '9') {
            out_len += 2 + hexDigitsNeeded(c);
        } else {
            out_len += escapeLen(false, c);
        }
    }

    if (out_len == value.len) {
        return value;
    }

    const result = try frame.local_arena.alloc(u8, out_len);
    var pos: usize = 0;

    if (needsEscape(true, first)) {
        pos = writeEscape(true, result, first);
    } else {
        result[0] = first;
        pos = 1;
    }

    for (value[1..], 0..) |c, i| {
        // Second char (i==0) is a digit and first is '-', needs hex escape
        if (i == 0 and first == '-' and c >= '0' and c <= '9') {
            result[pos] = '\\';
            const hex_str = std.mem.print(result[pos + 1 ..], "{x} ", .{c}) catch unreachable;
            pos += 1 + hex_str.len;
        } else if (!needsEscape(false, c)) {
            result[pos] = c;
            pos += 1;
        } else {
            pos += writeEscape(false, result[pos..], c);
        }
    }

    return result;
}

// With two arguments, this is asking: do we recognize the property. We don't
// currently validate the value, we don't have a grammar for most properties.
// With one, it's a condition: `(display: grid) and selector(:has(a))`.
pub fn supports(property_or_condition: []const u8, value: ?[]const u8, frame: *Frame) bool {
    if (value) |v| {
        return css_supports.declaration(frame.local_arena, property_or_condition, v);
    }
    return css_supports.condition(frame.local_arena, property_or_condition);
}

fn escapeLen(comptime is_first: bool, c: u8) usize {
    if (needsEscape(is_first, c) == false) {
        return 1;
    }
    if (c == 0) {
        return "\u{FFFD}".len;
    }
    if (isHexEscape(c) or ((comptime is_first) and c >= '0' and c <= '9')) {
        // Will be escaped as \XX (backslash + 1-6 hex digits + space)
        return 2 + hexDigitsNeeded(c);
    }
    // Escaped as \C (backslash + character)
    return 2;
}

fn needsEscape(comptime is_first: bool, c: u8) bool {
    if (comptime is_first) {
        if (c >= '0' and c <= '9') {
            return true;
        }
    }

    // Characters that need escaping
    return switch (c) {
        0...0x1F, 0x7F => true,
        '!', '"', '#', '$', '%', '&', '\'', '(', ')', '*', '+', ',', '.', '/', ':', ';', '<', '=', '>', '?', '@', '[', '\\', ']', '^', '`', '{', '|', '}', '~' => true,
        ' ' => true,
        else => false,
    };
}

fn isHexEscape(c: u8) bool {
    return (c >= 0x00 and c <= 0x1F) or c == 0x7F;
}

fn hexDigitsNeeded(c: u8) usize {
    if (c < 0x10) {
        return 1;
    }
    return 2;
}

fn writeEscape(comptime is_first: bool, buf: []u8, c: u8) usize {
    if (c == 0) {
        // NULL character becomes replacement character (no backslash)
        const replacement = "\u{FFFD}";
        @memcpy(buf[0..replacement.len], replacement);
        return replacement.len;
    }

    buf[0] = '\\';
    var data = buf[1..];

    if (isHexEscape(c) or ((comptime is_first) and c >= '0' and c <= '9')) {
        const hex_str = std.mem.print(data, "{x} ", .{c}) catch unreachable;
        return 1 + hex_str.len;
    }

    data[0] = c;
    return 2;
}

// https://drafts.css-houdini.org/css-properties-values-api/#the-registerproperty-function
//
// Registrations are recorded, so a name registers once; they don't change
// how a property computes.
fn registerProperty(definition: js.Value, frame: *Frame) !void {
    if (!definition.isObject()) {
        return frame.js.fail(error.TypeError, "The provided value is not of type 'PropertyDefinition'.", .{});
    }
    const obj = definition.toObject();
    const required = "Failed to execute 'registerProperty' on 'CSS': Failed to read the '{s}' property from 'PropertyDefinition': Required member is undefined.";
    // dictionary members are read in lexicographic order
    if ((try obj.get("inherits")).isUndefined()) {
        return frame.js.fail(error.TypeError, required, .{"inherits"});
    }
    const initial_value = try obj.get("initialValue");
    const has_initial = !initial_value.isUndefined();
    if (has_initial) {
        _ = try initial_value.toStringSlice();
    }
    const name_value = try obj.get("name");
    if (name_value.isUndefined()) {
        return frame.js.fail(error.TypeError, required, .{"name"});
    }
    const name = try name_value.toStringSlice();
    const syntax_value = try obj.get("syntax");
    const syntax = if (syntax_value.isUndefined()) "*" else try syntax_value.toStringSlice();

    if (!std.mem.startsWith(u8, name, "--")) {
        return frame.js.fail(error.SyntaxError, "Custom property names must start with '--'.", .{});
    }
    const registered = &frame.window._registered_properties;
    if (registered.contains(name)) {
        return frame.js.fail(error.InvalidModification, "The name provided has already been registered.", .{});
    }
    const universal = std.mem.eql(u8, std.mem.trim(u8, syntax, &std.ascii.whitespace), "*");
    if (!universal and !validSyntax(syntax)) {
        return frame.js.fail(error.SyntaxError, "The syntax provided is not a valid custom property syntax.", .{});
    }
    if (!universal and !has_initial) {
        return frame.js.fail(error.SyntaxError, "An initial value must be provided if the syntax is not '*'", .{});
    }
    try registered.put(frame.page_arena, try frame.page_arena.dupe(u8, name), {});
}

// A <syntax> string: components such as <length> or idents, each with an
// optional + or #, separated by |.
fn validSyntax(syntax: []const u8) bool {
    const data_types = [_][]const u8{ "angle", "color", "custom-ident", "image", "integer", "length", "length-percentage", "number", "percentage", "resolution", "string", "time", "transform-function", "transform-list", "url" };
    var it = std.mem.splitScalar(u8, syntax, '|');
    while (it.next()) |raw| {
        var component = std.mem.trim(u8, raw, &std.ascii.whitespace);
        if (component.len == 0) {
            return false;
        }
        if (component[component.len - 1] == '+' or component[component.len - 1] == '#') {
            component = component[0 .. component.len - 1];
        }
        if (component.len > 2 and component[0] == '<' and component[component.len - 1] == '>') {
            const data_type = component[1 .. component.len - 1];
            for (data_types) |known| {
                if (std.mem.eql(u8, data_type, known)) break;
            } else return false;
            continue;
        }
        for (component) |c| {
            if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_')) return false;
        }
        if (std.ascii.isDigit(component[0]) or std.ascii.eqlIgnoreCase(component, "inherit") or std.ascii.eqlIgnoreCase(component, "initial") or std.ascii.eqlIgnoreCase(component, "unset") or std.ascii.eqlIgnoreCase(component, "default")) {
            return false;
        }
    }
    return true;
}

fn getHighlights(_: *const CSS, frame: *Frame) *HighlightRegistry {
    return &frame.window._highlights;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(CSS);

    pub const Meta = struct {
        pub const name = "Css";
        pub const class_string = "CSS";

        // Per the CSSOM spec, CSS is a namespace object — members are own
        // properties so Object.entries(CSS) returns them.
        pub const namespace = true;

        pub var class_id: bridge.ClassId = undefined;
        pub const empty_with_no_proto = true;
    };

    pub const highlights = bridge.accessor(CSS.getHighlights, null, .{});
    pub const Hz = bridge.function(TypedOM.unitFactory("hz"), .{ .static = true });
    pub const Q = bridge.function(TypedOM.unitFactory("q"), .{ .static = true });
    pub const cap = bridge.function(TypedOM.unitFactory("cap"), .{ .static = true });
    pub const ch = bridge.function(TypedOM.unitFactory("ch"), .{ .static = true });
    pub const cm = bridge.function(TypedOM.unitFactory("cm"), .{ .static = true });
    pub const cqb = bridge.function(TypedOM.unitFactory("cqb"), .{ .static = true });
    pub const cqh = bridge.function(TypedOM.unitFactory("cqh"), .{ .static = true });
    pub const cqi = bridge.function(TypedOM.unitFactory("cqi"), .{ .static = true });
    pub const cqmax = bridge.function(TypedOM.unitFactory("cqmax"), .{ .static = true });
    pub const cqmin = bridge.function(TypedOM.unitFactory("cqmin"), .{ .static = true });
    pub const cqw = bridge.function(TypedOM.unitFactory("cqw"), .{ .static = true });
    pub const deg = bridge.function(TypedOM.unitFactory("deg"), .{ .static = true });
    pub const dpcm = bridge.function(TypedOM.unitFactory("dpcm"), .{ .static = true });
    pub const dpi = bridge.function(TypedOM.unitFactory("dpi"), .{ .static = true });
    pub const dppx = bridge.function(TypedOM.unitFactory("dppx"), .{ .static = true });
    pub const dvb = bridge.function(TypedOM.unitFactory("dvb"), .{ .static = true });
    pub const dvh = bridge.function(TypedOM.unitFactory("dvh"), .{ .static = true });
    pub const dvi = bridge.function(TypedOM.unitFactory("dvi"), .{ .static = true });
    pub const dvmax = bridge.function(TypedOM.unitFactory("dvmax"), .{ .static = true });
    pub const dvmin = bridge.function(TypedOM.unitFactory("dvmin"), .{ .static = true });
    pub const dvw = bridge.function(TypedOM.unitFactory("dvw"), .{ .static = true });
    pub const em = bridge.function(TypedOM.unitFactory("em"), .{ .static = true });
    pub const escape = bridge.function(CSS.escape, .{ .static = true });
    pub const ex = bridge.function(TypedOM.unitFactory("ex"), .{ .static = true });
    pub const fr = bridge.function(TypedOM.unitFactory("fr"), .{ .static = true });
    pub const grad = bridge.function(TypedOM.unitFactory("grad"), .{ .static = true });
    pub const ic = bridge.function(TypedOM.unitFactory("ic"), .{ .static = true });
    pub const in = bridge.function(TypedOM.unitFactory("in"), .{ .static = true });
    pub const kHz = bridge.function(TypedOM.unitFactory("khz"), .{ .static = true });
    pub const lh = bridge.function(TypedOM.unitFactory("lh"), .{ .static = true });
    pub const lvb = bridge.function(TypedOM.unitFactory("lvb"), .{ .static = true });
    pub const lvh = bridge.function(TypedOM.unitFactory("lvh"), .{ .static = true });
    pub const lvi = bridge.function(TypedOM.unitFactory("lvi"), .{ .static = true });
    pub const lvmax = bridge.function(TypedOM.unitFactory("lvmax"), .{ .static = true });
    pub const lvmin = bridge.function(TypedOM.unitFactory("lvmin"), .{ .static = true });
    pub const lvw = bridge.function(TypedOM.unitFactory("lvw"), .{ .static = true });
    pub const mm = bridge.function(TypedOM.unitFactory("mm"), .{ .static = true });
    pub const ms = bridge.function(TypedOM.unitFactory("ms"), .{ .static = true });
    pub const number = bridge.function(TypedOM.unitFactory("number"), .{ .static = true });
    pub const pc = bridge.function(TypedOM.unitFactory("pc"), .{ .static = true });
    pub const percent = bridge.function(TypedOM.unitFactory("percent"), .{ .static = true });
    pub const pt = bridge.function(TypedOM.unitFactory("pt"), .{ .static = true });
    pub const px = bridge.function(TypedOM.unitFactory("px"), .{ .static = true });
    pub const rad = bridge.function(TypedOM.unitFactory("rad"), .{ .static = true });
    pub const rcap = bridge.function(TypedOM.unitFactory("rcap"), .{ .static = true });
    pub const rch = bridge.function(TypedOM.unitFactory("rch"), .{ .static = true });
    pub const registerProperty = bridge.function(CSS.registerProperty, .{ .static = true });
    pub const rem = bridge.function(TypedOM.unitFactory("rem"), .{ .static = true });
    pub const rex = bridge.function(TypedOM.unitFactory("rex"), .{ .static = true });
    pub const ric = bridge.function(TypedOM.unitFactory("ric"), .{ .static = true });
    pub const rlh = bridge.function(TypedOM.unitFactory("rlh"), .{ .static = true });
    pub const s = bridge.function(TypedOM.unitFactory("s"), .{ .static = true });
    pub const supports = bridge.function(CSS.supports, .{ .static = true });
    pub const svb = bridge.function(TypedOM.unitFactory("svb"), .{ .static = true });
    pub const svh = bridge.function(TypedOM.unitFactory("svh"), .{ .static = true });
    pub const svi = bridge.function(TypedOM.unitFactory("svi"), .{ .static = true });
    pub const svmax = bridge.function(TypedOM.unitFactory("svmax"), .{ .static = true });
    pub const svmin = bridge.function(TypedOM.unitFactory("svmin"), .{ .static = true });
    pub const svw = bridge.function(TypedOM.unitFactory("svw"), .{ .static = true });
    pub const turn = bridge.function(TypedOM.unitFactory("turn"), .{ .static = true });
    pub const vb = bridge.function(TypedOM.unitFactory("vb"), .{ .static = true });
    pub const vh = bridge.function(TypedOM.unitFactory("vh"), .{ .static = true });
    pub const vi = bridge.function(TypedOM.unitFactory("vi"), .{ .static = true });
    pub const vmax = bridge.function(TypedOM.unitFactory("vmax"), .{ .static = true });
    pub const vmin = bridge.function(TypedOM.unitFactory("vmin"), .{ .static = true });
    pub const vw = bridge.function(TypedOM.unitFactory("vw"), .{ .static = true });
    pub const x = bridge.function(TypedOM.unitFactory("x"), .{ .static = true });
};

const testing = @import("../../testing.zig");
test "WebApi: CSS" {
    try testing.htmlRunner("css.html", .{});
}
