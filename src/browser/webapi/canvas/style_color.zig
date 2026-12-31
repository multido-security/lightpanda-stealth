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

//! Canvas color values: parsing a fillStyle/strokeStyle/shadowColor string
//! into sRGB, and serializing it back the way Chrome does. Legacy sRGB
//! syntaxes (names, hex, rgb(), hsl(), hwb()) go through the CSS parser in
//! color.zig; color(), lab(), lch(), oklab() and oklch() are handled here and
//! converted to sRGB, clipped, as Chrome paints them on an sRGB canvas.

const std = @import("std");

const colorspace = @import("colorspace.zig");
const css_color = @import("../../color.zig");

pub const Color = struct {
    /// sRGB, unpremultiplied, each in [0, 1].
    r: f32,
    g: f32,
    b: f32,
    a: f32,
    /// The serialization of a non-legacy color (color(display-p3 ...)),
    /// which Chrome keeps in its own syntax.
    css_len: u8 = 0,
    css_buf: [80]u8 = undefined,
    /// The unclamped (extended) sRGB of a color outside the sRGB gamut, so
    /// a display-p3 or float16 canvas can paint it.
    wide: ?[3]f32 = null,

    pub const black: Color = .{ .r = 0, .g = 0, .b = 0, .a = 1 };
    pub const transparent: Color = .{ .r = 0, .g = 0, .b = 0, .a = 0 };

    pub fn r8(self: Color) u8 {
        return toByte(self.r);
    }
    pub fn g8(self: Color) u8 {
        return toByte(self.g);
    }
    pub fn b8(self: Color) u8 {
        return toByte(self.b);
    }
    pub fn a8(self: Color) u8 {
        return toByte(self.a);
    }

    /// Its sRGB channels, past 0..1 for one outside the gamut.
    pub fn extended(self: *const Color) [3]f32 {
        return self.wide orelse .{ self.r, self.g, self.b };
    }

    pub fn css(self: *const Color) ?[]const u8 {
        if (self.css_len == 0) return null;
        return self.css_buf[0..self.css_len];
    }

    /// fillStyle's getter: #rrggbb when opaque, rgba() otherwise, or the
    /// color's own syntax when it isn't a legacy sRGB color.
    pub fn format(self: *const Color, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.css()) |text| return writer.writeAll(text);
        const a = self.a8();
        if (a == 255) {
            return writer.print("#{x:0>2}{x:0>2}{x:0>2}", .{ self.r8(), self.g8(), self.b8() });
        }
        try writer.print("rgba({d}, {d}, {d}, ", .{ self.r8(), self.g8(), self.b8() });
        try writeNumber(writer, byteAlpha(a), 3);
        try writer.writeByte(')');
    }

    fn fromRgb255(r: f64, g: f64, b: f64, a: f64) Color {
        return .{
            .r = @floatCast(std.math.clamp(r / 255, 0, 1)),
            .g = @floatCast(std.math.clamp(g / 255, 0, 1)),
            .b = @floatCast(std.math.clamp(b / 255, 0, 1)),
            .a = @floatCast(std.math.clamp(a, 0, 1)),
        };
    }
};

pub fn toByte(v: f32) u8 {
    if (!(v > 0)) return 0;
    if (!(v < 1)) return 255;
    return @intFromFloat(@round(v * 255));
}

// An 8-bit alpha serializes as the shortest decimal that maps back to the
// same byte: 0x80 is 0.5.
fn byteAlpha(a: u8) f64 {
    const byte: f64 = @floatFromInt(a);
    const two = @round(byte / 255 * 100) / 100;
    if (@round(two * 255) == byte) return two;
    return @round(byte / 255 * 1000) / 1000;
}

fn writeNumber(writer: *std.Io.Writer, value: f64, decimals: usize) std.Io.Writer.Error!void {
    var buf: [64]u8 = undefined;
    var str: []const u8 = std.fmt.bufPrint(&buf, "{d:.[1]}", .{ value, decimals }) catch "0";
    if (std.mem.indexOfScalar(u8, str, '.') != null) {
        str = std.mem.trimEnd(u8, std.mem.trimEnd(u8, str, "0"), ".");
    }
    try writer.writeAll(if (std.mem.eql(u8, str, "-0")) "0" else str);
}

/// Whose system colors a color string takes: a document's (an on-screen
/// canvas, a gradient) or an OffscreenCanvas's.
pub const Scheme = enum { document, offscreen };

/// Parses a canvas color string. `current` is what `currentcolor` means.
pub fn parse(input: []const u8, current: Color) ?Color {
    return parseIn(input, current, .document);
}

/// As parse, with the system colors of `scheme`.
pub fn parseIn(input: []const u8, current: Color, scheme: Scheme) ?Color {
    const trimmed = std.mem.trim(u8, input, " \t\n\r\x0c");
    if (trimmed.len == 0) return null;
    switch (css_color.parse(trimmed)) {
        .invalid => return null,
        .unsupported => return parseModern(trimmed),
        .value => |v| switch (v) {
            .named => |n| return .fromRgb255(n.rgb.r, n.rgb.g, n.rgb.b, n.rgb.alpha),
            .rgb => |rgb| return Precision.of(trimmed).apply(.fromRgb255(rgb.r, rgb.g, rgb.b, rgb.alpha)),
            .keyword => |k| return keyword(k, current, scheme),
            .missing => {
                // A `none` component is zero in a canvas color.
                var buf: [256]u8 = undefined;
                const replaced = replaceNone(trimmed, &buf) orelse return null;
                return switch (css_color.parse(replaced)) {
                    .value => |again| switch (again) {
                        .rgb => |rgb| Precision.of(trimmed).apply(.fromRgb255(rgb.r, rgb.g, rgb.b, rgb.alpha)),
                        else => null,
                    },
                    else => null,
                };
            },
        },
    }
}

/// Which parts of an rgb(), hsl() or hwb() color Blink rounds to 8 bits. Its
/// fast parser does; anything it leaves to the full one (none, calc(), a
/// percentage alpha, mixed channels) mostly keeps its floats.
const Precision = struct {
    channels: bool = false,
    alpha: bool = false,

    fn of(input: []const u8) Precision {
        const open = std.mem.indexOfScalar(u8, input, '(') orelse return .{ .channels = true, .alpha = true };
        const name = input[0..open];
        const body = input[open + 1 ..];
        const legacy = std.mem.indexOfScalar(u8, body, ',') != null;
        var fast = std.mem.indexOfScalar(u8, body, '(') == null and std.ascii.findIgnoreCase(body, "none") == null;
        var percents: [4]bool = @splat(false);
        var count: usize = 0;
        var it = std.mem.tokenizeAny(u8, body, " \t\n\r\x0c,/)");
        while (it.next()) |token| : (count += 1) {
            if (count == 4) break;
            percents[count] = token[token.len - 1] == '%';
        }
        if (percents[3]) fast = false;
        if (std.ascii.startsWithIgnoreCase(name, "rgb")) {
            if (percents[0] != percents[1] or percents[1] != percents[2]) fast = false;
            return .{ .channels = fast, .alpha = fast or legacy };
        }
        if (std.ascii.startsWithIgnoreCase(name, "hsl")) {
            return .{ .alpha = fast and percents[1] and percents[2] };
        }
        return .{};
    }

    fn apply(self: Precision, color: Color) Color {
        var out = color;
        if (self.channels) {
            inline for (.{ "r", "g", "b" }) |k| @field(out, k) = byteValue(@field(color, k));
        }
        if (self.alpha) out.a = byteValue(color.a);
        return out;
    }

    fn byteValue(v: f32) f32 {
        return @as(f32, @floatFromInt(toByte(v))) * (1.0 / 255.0);
    }
};

fn replaceNone(input: []const u8, buf: []u8) ?[]const u8 {
    var len: usize = 0;
    var i: usize = 0;
    while (i < input.len) {
        if (i + 4 <= input.len and std.ascii.eqlIgnoreCase(input[i .. i + 4], "none") and
            (i == 0 or !std.ascii.isAlphanumeric(input[i - 1])) and
            (i + 4 == input.len or !std.ascii.isAlphanumeric(input[i + 4])))
        {
            if (len >= buf.len) return null;
            buf[len] = '0';
            len += 1;
            i += 4;
            continue;
        }
        if (len >= buf.len) return null;
        buf[len] = input[i];
        len += 1;
        i += 1;
    }
    return buf[0..len];
}

fn keyword(name: []const u8, current: Color, scheme: Scheme) ?Color {
    if (std.mem.eql(u8, name, "currentcolor")) {
        var c = current;
        c.css_len = 0;
        return c;
    }
    // CSS-wide keywords aren't colors here.
    for ([_][]const u8{ "inherit", "initial", "unset", "revert", "revert-layer" }) |k| {
        if (std.mem.eql(u8, name, k)) return null;
    }
    // A 2D context resolves system colors as the document's CSS does, but
    // takes no accent color and no -webkit- link color; an OffscreenCanvas
    // has its own few, as Chrome 155 gives them.
    const rejected = [_][]const u8{ "accentcolor", "accentcolortext", "-webkit-link", "-webkit-activelink" };
    for (rejected) |r| {
        if (std.mem.eql(u8, name, r)) return null;
    }
    if (scheme == .offscreen) {
        if (std.mem.eql(u8, name, "highlight")) return .fromRgb255(180, 30, 0, 0.8);
        const gray_borders = [_][]const u8{ "buttonborder", "activeborder", "inactiveborder", "threeddarkshadow", "threedhighlight", "threedlightshadow", "threedshadow", "windowframe" };
        for (gray_borders) |g| {
            if (std.mem.eql(u8, name, g)) return .fromRgb255(118, 118, 118, 1);
        }
    }
    const rgb = css_color.systemColor(name) orelse return null;
    return .fromRgb255(rgb.r, rgb.g, rgb.b, rgb.alpha);
}

const Space = enum {
    srgb,
    @"srgb-linear",
    @"display-p3",
    @"a98-rgb",
    @"prophoto-rgb",
    rec2020,
    xyz,
    @"xyz-d50",
    @"xyz-d65",
};

const Function = enum { color, lab, lch, oklab, oklch };

const Component = union(enum) {
    number: f64,
    percent: f64,
    angle: f64,
    none,
};

fn parseModern(input: []const u8) ?Color {
    const open = std.mem.indexOfScalar(u8, input, '(') orelse return null;
    if (input[input.len - 1] != ')') return null;
    var name_buf: [16]u8 = undefined;
    if (open > name_buf.len) return null;
    const name = std.ascii.lowerString(&name_buf, input[0..open]);
    const function = std.meta.stringToEnum(Function, name) orelse return null;
    var body = std.mem.trim(u8, input[open + 1 .. input.len - 1], " \t\n\r\x0c");

    var space: Space = .srgb;
    if (function == .color) {
        const end = std.mem.indexOfAny(u8, body, " \t\n\r\x0c") orelse return null;
        var space_buf: [16]u8 = undefined;
        if (end > space_buf.len) return null;
        space = std.meta.stringToEnum(Space, std.ascii.lowerString(&space_buf, body[0..end])) orelse return null;
        body = body[end..];
    }

    var values: [4]Component = undefined;
    var count: usize = 0;
    var alpha: ?Component = null;
    var after_slash = false;
    var it = std.mem.tokenizeAny(u8, body, " \t\n\r\x0c");
    while (it.next()) |raw| {
        var token = raw;
        // "0.5/0.3" without spaces.
        while (token.len > 0) {
            if (token[0] == '/') {
                if (after_slash or count != 3) return null;
                after_slash = true;
                token = token[1..];
                continue;
            }
            const slash = std.mem.indexOfScalar(u8, token, '/') orelse token.len;
            const c = component(token[0..slash]) orelse return null;
            if (after_slash) {
                if (alpha != null) return null;
                alpha = c;
            } else {
                if (count == 3) return null;
                values[count] = c;
                count += 1;
            }
            token = token[slash..];
        }
    }
    if (count != 3) return null;
    if (after_slash and alpha == null) return null;

    const a: f64 = if (alpha) |c| switch (c) {
        .number => |n| std.math.clamp(n, 0, 1),
        .percent => |p| std.math.clamp(p / 100, 0, 1),
        .none => 0,
        .angle => return null,
    } else 1;

    var ch: [3]f64 = undefined;
    var rgb: [3]f64 = undefined;
    switch (function) {
        .color => {
            for (values[0..3], &ch) |c, *out| out.* = switch (c) {
                .number => |n| n,
                .percent => |p| p / 100,
                .none => 0,
                .angle => return null,
            };
            rgb = toSrgb(space, ch);
        },
        .lab, .oklab => {
            const l_scale: f64 = if (function == .lab) 100 else 1;
            const ab_scale: f64 = if (function == .lab) 125 else 0.4;
            ch[0] = switch (values[0]) {
                .number => |n| n,
                .percent => |p| p / 100 * l_scale,
                .none => 0,
                .angle => return null,
            };
            for (values[1..3], ch[1..3]) |c, *out| out.* = switch (c) {
                .number => |n| n,
                .percent => |p| p / 100 * ab_scale,
                .none => 0,
                .angle => return null,
            };
            ch[0] = std.math.clamp(ch[0], 0, l_scale);
            rgb = if (function == .lab) labToSrgb(ch) else oklabToSrgb(ch);
        },
        .lch, .oklch => {
            const l_scale: f64 = if (function == .lch) 100 else 1;
            const c_scale: f64 = if (function == .lch) 150 else 0.4;
            ch[0] = switch (values[0]) {
                .number => |n| n,
                .percent => |p| p / 100 * l_scale,
                .none => 0,
                .angle => return null,
            };
            ch[1] = switch (values[1]) {
                .number => |n| n,
                .percent => |p| p / 100 * c_scale,
                .none => 0,
                .angle => return null,
            };
            ch[2] = switch (values[2]) {
                .number, .angle => |h| h,
                .none => 0,
                .percent => return null,
            };
            ch[0] = std.math.clamp(ch[0], 0, l_scale);
            ch[1] = @max(0, ch[1]);
            const hue = ch[2] * std.math.pi / 180;
            const lab_values: [3]f64 = .{ ch[0], ch[1] * @cos(hue), ch[1] * @sin(hue) };
            rgb = if (function == .lch) labToSrgb(lab_values) else oklabToSrgb(lab_values);
        },
    }

    var color: Color = .{
        .r = @floatCast(std.math.clamp(rgb[0], 0, 1)),
        .g = @floatCast(std.math.clamp(rgb[1], 0, 1)),
        .b = @floatCast(std.math.clamp(rgb[2], 0, 1)),
        .a = @floatCast(a),
        .wide = .{ @floatCast(rgb[0]), @floatCast(rgb[1]), @floatCast(rgb[2]) },
    };
    var w = std.Io.Writer.fixed(&color.css_buf);
    serialize(&w, function, space, ch, a) catch return color;
    color.css_len = @intCast(w.end);
    return color;
}

fn serialize(w: *std.Io.Writer, function: Function, space: Space, ch: [3]f64, a: f64) !void {
    if (function == .color) {
        try w.print("color({s}", .{@tagName(space)});
    } else {
        try w.print("{s}(", .{@tagName(function)});
    }
    for (ch, 0..) |v, i| {
        if (i > 0 or function == .color) try w.writeByte(' ');
        try writeNumber(w, v, 6);
    }
    if (a != 1) {
        try w.writeAll(" / ");
        try writeNumber(w, a, 6);
    }
    try w.writeByte(')');
}

fn component(token: []const u8) ?Component {
    if (token.len == 0) return null;
    if (std.ascii.eqlIgnoreCase(token, "none")) return .none;
    if (token[token.len - 1] == '%') {
        const v = std.fmt.parseFloat(f64, token[0 .. token.len - 1]) catch return null;
        return .{ .percent = v };
    }
    const units = [_]struct { suffix: []const u8, deg: f64 }{
        .{ .suffix = "deg", .deg = 1 },
        .{ .suffix = "grad", .deg = 0.9 },
        .{ .suffix = "rad", .deg = 180.0 / std.math.pi },
        .{ .suffix = "turn", .deg = 360 },
    };
    for (units) |u| {
        if (token.len > u.suffix.len and std.ascii.endsWithIgnoreCase(token, u.suffix)) {
            const v = std.fmt.parseFloat(f64, token[0 .. token.len - u.suffix.len]) catch return null;
            return .{ .angle = v * u.deg };
        }
    }
    const v = std.fmt.parseFloat(f64, token) catch return null;
    if (!std.math.isFinite(v)) return null;
    return .{ .number = v };
}

const Mat3 = [3][3]f64;

fn mul(m: Mat3, v: [3]f64) [3]f64 {
    return .{
        m[0][0] * v[0] + m[0][1] * v[1] + m[0][2] * v[2],
        m[1][0] * v[0] + m[1][1] * v[1] + m[1][2] * v[2],
        m[2][0] * v[0] + m[2][1] * v[1] + m[2][2] * v[2],
    };
}

const xyz65_to_srgb: Mat3 = .{
    .{ 3.2409699419045226, -1.537383177570094, -0.4986107602930034 },
    .{ -0.9692436362808796, 1.8759675015077202, 0.04155505740717559 },
    .{ 0.05563007969699366, -0.20397695888897652, 1.0569715142428786 },
};
const d50_to_d65: Mat3 = .{
    .{ 0.955473421488075, -0.02309845494876471, 0.06325924320057072 },
    .{ -0.0283697093338637, 1.0099953980813041, 0.021041441191917323 },
    .{ 0.012314014864481998, -0.020507649298898964, 1.330365926242124 },
};
const p3_to_xyz65: Mat3 = .{
    .{ 0.4865709486482162, 0.26566769316909306, 0.1982172852343625 },
    .{ 0.2289745640697488, 0.6917385218365064, 0.079286914093745 },
    .{ 0.0, 0.04511338185890264, 1.043944368900976 },
};
const a98_to_xyz65: Mat3 = .{
    .{ 0.5766690429101305, 0.1855582379065463, 0.1882286462349947 },
    .{ 0.29734497525053605, 0.6273635662554661, 0.07529145849399788 },
    .{ 0.02703136138641234, 0.07068885253582723, 0.9913375368376388 },
};
const rec2020_to_xyz65: Mat3 = .{
    .{ 0.6369580483012914, 0.14461690358620832, 0.1688809751641721 },
    .{ 0.2627002120112671, 0.6779980715188708, 0.05930171646986196 },
    .{ 0.0, 0.028072693049087428, 1.060985057710791 },
};
const prophoto_to_xyz50: Mat3 = .{
    .{ 0.7977604896723027, 0.13518583717574031, 0.0313493495815248 },
    .{ 0.2880711282292934, 0.7118432178101014, 0.00008565396060525902 },
    .{ 0.0, 0.0, 0.8251046025104601 },
};

fn srgbDecode(c: f64) f64 {
    return colorspace.decode(@floatCast(c));
}

fn srgbEncode(c: f64) f64 {
    return colorspace.encode(@floatCast(c));
}

fn linearToSrgb(lin: [3]f64) [3]f64 {
    return .{ srgbEncode(lin[0]), srgbEncode(lin[1]), srgbEncode(lin[2]) };
}

fn toSrgb(space: Space, ch: [3]f64) [3]f64 {
    return switch (space) {
        .srgb => ch,
        .@"srgb-linear" => linearToSrgb(ch),
        .@"display-p3" => linearToSrgb(mul(xyz65_to_srgb, mul(p3_to_xyz65, .{ srgbDecode(ch[0]), srgbDecode(ch[1]), srgbDecode(ch[2]) }))),
        .@"a98-rgb" => blk: {
            var lin: [3]f64 = undefined;
            for (ch, &lin) |c, *l| l.* = std.math.copysign(std.math.pow(f64, @abs(c), 563.0 / 256.0), c);
            break :blk linearToSrgb(mul(xyz65_to_srgb, mul(a98_to_xyz65, lin)));
        },
        .rec2020 => blk: {
            const alpha = 1.09929682680944;
            const beta = 0.018053968510807;
            var lin: [3]f64 = undefined;
            for (ch, &lin) |c, *l| {
                const v = @abs(c);
                l.* = std.math.copysign(if (v < beta * 4.5) v / 4.5 else std.math.pow(f64, (v + alpha - 1) / alpha, 1.0 / 0.45), c);
            }
            break :blk linearToSrgb(mul(xyz65_to_srgb, mul(rec2020_to_xyz65, lin)));
        },
        .@"prophoto-rgb" => blk: {
            var lin: [3]f64 = undefined;
            for (ch, &lin) |c, *l| {
                const v = @abs(c);
                l.* = std.math.copysign(if (v <= 16.0 / 512.0) v / 16 else std.math.pow(f64, v, 1.8), c);
            }
            break :blk linearToSrgb(mul(xyz65_to_srgb, mul(d50_to_d65, mul(prophoto_to_xyz50, lin))));
        },
        .xyz, .@"xyz-d65" => linearToSrgb(mul(xyz65_to_srgb, ch)),
        .@"xyz-d50" => linearToSrgb(mul(xyz65_to_srgb, mul(d50_to_d65, ch))),
    };
}

fn labToSrgb(lab: [3]f64) [3]f64 {
    const kappa = 24389.0 / 27.0;
    const epsilon = 216.0 / 24389.0;
    const f1 = (lab[0] + 16) / 116;
    const f0 = lab[1] / 500 + f1;
    const f2 = f1 - lab[2] / 200;
    const x = if (f0 * f0 * f0 > epsilon) f0 * f0 * f0 else (116 * f0 - 16) / kappa;
    const y = if (lab[0] > kappa * epsilon) f1 * f1 * f1 else lab[0] / kappa;
    const z = if (f2 * f2 * f2 > epsilon) f2 * f2 * f2 else (116 * f2 - 16) / kappa;
    const d50: [3]f64 = .{ x * 0.3457 / 0.3585, y, z * (1.0 - 0.3457 - 0.3585) / 0.3585 };
    return linearToSrgb(mul(xyz65_to_srgb, mul(d50_to_d65, d50)));
}

fn oklabToSrgb(lab: [3]f64) [3]f64 {
    const l_ = lab[0] + 0.3963377774 * lab[1] + 0.2158037573 * lab[2];
    const m_ = lab[0] - 0.1055613458 * lab[1] - 0.0638541728 * lab[2];
    const s_ = lab[0] - 0.0894841775 * lab[1] - 1.2914855480 * lab[2];
    const l = l_ * l_ * l_;
    const m = m_ * m_ * m_;
    const s = s_ * s_ * s_;
    return linearToSrgb(.{
        4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
        -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
        -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s,
    });
}

const testing = std.testing;

fn expectFormat(expected: []const u8, input: []const u8) !void {
    const c = parse(input, .black) orelse return error.ParseFailed;
    var buf: [128]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try c.format(&w);
    try testing.expectEqualStrings(expected, w.buffered());
}

test "canvas.style_color: serialization" {
    try expectFormat("rgba(255, 0, 0, 0.5)", "rgba(255,0,0,0.5)");
    try expectFormat("rgba(1, 2, 3, 0.5)", "rgb(1 2 3 / 50%)");
    try expectFormat("#00ff00", "hsl(120 100% 50%)");
    try expectFormat("rgba(0, 0, 0, 0)", "transparent");
    try expectFormat("rgba(18, 52, 86, 0.47)", "#12345678");
    try expectFormat("#ff0000", "hwb(0 0% 0%)");
    try expectFormat("#000000", "currentcolor");
    try expectFormat("lab(50 20 30)", "lab(50 20 30)");
    try expectFormat("oklch(0.7 0.1 30)", "oklch(0.7 0.1 30)");
    try expectFormat("color(srgb 1 0 0)", "color(srgb 1 0 0)");
    try expectFormat("color(srgb 1 0 0 / 0.3)", "color(srgb 1 0 0 / 0.3)");
    try expectFormat("#ff0000", "RED");
    try expectFormat("#ff0000", " red ");
    try expectFormat("rgba(255, 0, 0, 0.12)", "rgba(255,0,0,0.123456)");
    try expectFormat("color(display-p3 1 0.25 0.5)", "color(display-p3 1 0.25 0.5)");
    try testing.expectEqual(null, parse("bogus", .black));
    try testing.expectEqual(null, parse("inherit", .black));
}

test "canvas.style_color: display-p3" {
    const c = parse("color(display-p3 1 0.25 0.5)", .black).?;
    try testing.expectEqual(255, c.r8());
    try testing.expectEqual(27, c.g8());
    try testing.expectEqual(127, c.b8());
}
