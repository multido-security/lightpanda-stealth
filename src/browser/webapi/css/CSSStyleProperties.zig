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

const Element = @import("../Element.zig");
const Frame = @import("../../Frame.zig");
const CSSStyleDeclaration = @import("CSSStyleDeclaration.zig");

const Allocator = std.mem.Allocator;

const CSSStyleProperties = @This();

// An element's, a rule's or a computed style's declarations. JS sees only
// the CSSStyleDeclaration, as in Chrome, which has no CSSStyleProperties.
pub const Proto = CSSStyleDeclaration;

_proto: *CSSStyleDeclaration,

pub fn init(element: ?*Element, is_computed: bool, frame: *Frame) !*CSSStyleProperties {
    const self = try frame._factory.chained(.{
        CSSStyleDeclaration{
            ._element = element,
            ._is_computed = is_computed,
        },
        CSSStyleProperties{ ._proto = undefined },
    });
    try self._proto.parseInlineStyle(frame);
    return self;
}

pub fn asCSSStyleDeclaration(self: *CSSStyleProperties) *CSSStyleDeclaration {
    return self._proto;
}

// style[i]: the name of the i-th declared longhand, as item(i)
/// A camelCase CSSOM attribute name's property: backgroundColor ->
/// background-color, webkitTransform -> -webkit-transform.
pub fn camelCaseToDashCase(allocator: Allocator, name: []const u8) ![]const u8 {
    if (name.len == 0) {
        return name;
    }

    // Special case: cssFloat -> float
    if (std.ascii.eqlIgnoreCase(name, "cssfloat")) {
        return "float";
    }

    // If already contains dashes, just return lowercased
    if (std.mem.findScalar(u8, name, '-')) |_| {
        return std.ascii.allocLowerString(allocator, name);
    }

    // The CSSOM's webkit-cased attribute: WebkitTransform -> -webkit-transform
    if (name.len > 6 and std.mem.startsWith(u8, name, "Webkit") and std.ascii.isUpper(name[6])) {
        const lowered = try allocator.dupe(u8, name);
        lowered[0] = 'w';
        return camelCaseToDashCase(allocator, lowered);
    }

    // Check if this looks like proper camelCase (starts with lowercase)
    // If not (e.g. "COLOR", "BackgroundColor"), just lowercase it
    if (name.len == 0 or !std.ascii.isLower(name[0])) {
        return std.ascii.allocLowerString(allocator, name);
    }

    // Check for vendor prefixes: webkitTransform -> -webkit-transform
    // Must have uppercase letter after the prefix
    const has_vendor_prefix = blk: {
        if (name.len > 6 and std.mem.startsWith(u8, name, "webkit") and std.ascii.isUpper(name[6])) break :blk true;
        if (name.len > 3 and std.mem.startsWith(u8, name, "moz") and std.ascii.isUpper(name[3])) break :blk true;
        if (name.len > 2 and std.mem.startsWith(u8, name, "ms") and std.ascii.isUpper(name[2])) break :blk true;
        if (name.len > 1 and std.mem.startsWith(u8, name, "o") and std.ascii.isUpper(name[1])) break :blk true;
        break :blk false;
    };

    // Every character, plus a dash before each uppercase one and the vendor
    // prefix's leading dash.
    var len = name.len + @intFromBool(has_vendor_prefix);
    for (name) |c| {
        len += @intFromBool(std.ascii.isUpper(c));
    }
    const buf = try allocator.alloc(u8, len);
    var write_pos: usize = 0;

    if (has_vendor_prefix) {
        buf[write_pos] = '-';
        write_pos += 1;
    }

    for (name, 0..) |c, i| {
        if (std.ascii.isUpper(c)) {
            const skip_dash = has_vendor_prefix and i < 10 and write_pos == 1;

            if (i > 0 and !skip_dash) {
                buf[write_pos] = '-';
                write_pos += 1;
            }
            buf[write_pos] = std.ascii.toLower(c);
            write_pos += 1;
        } else {
            buf[write_pos] = c;
            write_pos += 1;
        }
    }

    return buf[0..write_pos];
}

// At-rule descriptors (@font-face, @counter-style, @property, ...). Chrome has
// attributes for them on every declaration, but on a style they stay ''.
