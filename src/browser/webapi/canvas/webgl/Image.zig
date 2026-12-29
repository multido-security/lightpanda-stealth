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

//! A 2D (or layered) image: a texture level, a renderbuffer or the default
//! framebuffer's color/depth buffer. Rows are bottom-up (row 0 is y = 0), as
//! in GL.
//!
//! Every format is stored in one of a few layouts (`Kind`): 8-bit normalized
//! RGBA, f32 RGBA, i32/u32 RGBA, or f32 depth + stencil. Formats with fewer or
//! narrower channels are stored expanded, with values quantized to the
//! format's precision when written, and absent channels reading as GL defines
//! them (0, 0, 0, 1; luminance replicated).

const std = @import("std");
const gl = @import("gl.zig");

const Allocator = std.mem.Allocator;

const Image = @This();

width: u32 = 0,
height: u32 = 0,
// Layers of a 3D / 2D-array texture level.
depth: u32 = 1,
format: *const Format = &Format.none,
data: []u8 = &.{},

pub const Kind = enum {
    unorm8, // 4 bytes: RGBA u8
    float, // 16 bytes: RGBA f32
    sint, // 16 bytes: RGBA i32
    uint, // 16 bytes: RGBA u32
    depth, // 8 bytes: f32 depth, u32 stencil

    pub fn texelSize(self: Kind) usize {
        return switch (self) {
            .unorm8 => 4,
            .float, .sint, .uint => 16,
            .depth => 8,
        };
    }
};

/// How a channel's value is rounded when written.
pub const Quant = enum { none, unorm1, unorm2, unorm4, unorm5, unorm6, unorm8, unorm10, unorm16, snorm8, snorm16, half, uf11, uf10 };

/// What a format needs before it can be rendered to / linearly filtered.
pub const Need = enum { always, never, color_buffer_float, color_buffer_half_float, float_linear, half_float_linear };

pub const Format = struct {
    /// The sized internal format (what getRenderbufferParameter and
    /// friends report).
    internal: u32,
    /// The GL base format: RED, RG, RGB, RGBA, ALPHA, LUMINANCE,
    /// LUMINANCE_ALPHA, DEPTH_COMPONENT, DEPTH_STENCIL or STENCIL_INDEX8.
    base: u32,
    kind: Kind,
    quant: [4]Quant = .{ .none, .none, .none, .none },
    bits: [4]u8 = .{ 0, 0, 0, 0 },
    depth_bits: u8 = 0,
    stencil_bits: u8 = 0,
    srgb: bool = false,
    renderable: Need = .always,
    filterable: Need = .always,
    /// IMPLEMENTATION_COLOR_READ_FORMAT/TYPE when bound for reading.
    read_format: u32 = gl.RGBA,
    read_type: u32 = gl.UNSIGNED_BYTE,

    pub const none: Format = .{ .internal = 0, .base = gl.RGBA, .kind = .unorm8 };

    pub fn isDepth(self: *const Format) bool {
        return self.kind == .depth;
    }

    pub fn hasColor(self: *const Format) bool {
        return self.kind != .depth;
    }

    pub fn isInteger(self: *const Format) bool {
        return self.kind == .sint or self.kind == .uint;
    }

    /// Channels that a write stores (the others keep their GL default).
    pub fn writeMask(self: *const Format) [4]bool {
        return switch (self.base) {
            gl.RED => .{ true, false, false, false },
            gl.RG => .{ true, true, false, false },
            gl.RGB => .{ true, true, true, false },
            gl.ALPHA => .{ false, false, false, true },
            gl.LUMINANCE => .{ true, true, true, false },
            gl.LUMINANCE_ALPHA => .{ true, true, true, true },
            else => .{ true, true, true, true },
        };
    }
};

const u8n = [4]Quant{ .unorm8, .unorm8, .unorm8, .unorm8 };
const b8 = [4]u8{ 8, 8, 8, 8 };

/// Every format a texture or renderbuffer can have, by sized internal format.
pub const formats = [_]Format{
    // 8-bit normalized.
    .{ .internal = gl.RGBA8, .base = gl.RGBA, .kind = .unorm8, .quant = u8n, .bits = b8 },
    .{ .internal = gl.RGB8, .base = gl.RGB, .kind = .unorm8, .quant = u8n, .bits = .{ 8, 8, 8, 0 }, .read_format = gl.RGB },
    .{ .internal = gl.RG8, .base = gl.RG, .kind = .unorm8, .quant = u8n, .bits = .{ 8, 8, 0, 0 }, .read_format = gl.RG },
    .{ .internal = gl.R8, .base = gl.RED, .kind = .unorm8, .quant = u8n, .bits = .{ 8, 0, 0, 0 }, .read_format = gl.RED },
    .{ .internal = gl.SRGB8_ALPHA8, .base = gl.RGBA, .kind = .unorm8, .quant = u8n, .bits = b8, .srgb = true },
    .{ .internal = gl.SRGB8, .base = gl.RGB, .kind = .unorm8, .quant = u8n, .bits = .{ 8, 8, 8, 0 }, .srgb = true, .renderable = .never },
    .{ .internal = gl.RGB565, .base = gl.RGB, .kind = .unorm8, .quant = .{ .unorm5, .unorm6, .unorm5, .unorm8 }, .bits = .{ 5, 6, 5, 0 }, .read_format = gl.RGB, .read_type = gl.UNSIGNED_SHORT_5_6_5 },
    .{ .internal = gl.RGBA4, .base = gl.RGBA, .kind = .unorm8, .quant = .{ .unorm4, .unorm4, .unorm4, .unorm4 }, .bits = .{ 4, 4, 4, 4 }, .read_type = gl.UNSIGNED_SHORT_4_4_4_4 },
    .{ .internal = gl.RGB5_A1, .base = gl.RGBA, .kind = .unorm8, .quant = .{ .unorm5, .unorm5, .unorm5, .unorm1 }, .bits = .{ 5, 5, 5, 1 }, .read_type = gl.UNSIGNED_SHORT_5_5_5_1 },
    // The WebGL 1 unsized formats.
    .{ .internal = gl.LUMINANCE, .base = gl.LUMINANCE, .kind = .unorm8, .quant = u8n, .bits = .{ 8, 0, 0, 0 }, .renderable = .never },
    .{ .internal = gl.ALPHA, .base = gl.ALPHA, .kind = .unorm8, .quant = u8n, .bits = .{ 0, 0, 0, 8 }, .renderable = .never },
    .{ .internal = gl.LUMINANCE_ALPHA, .base = gl.LUMINANCE_ALPHA, .kind = .unorm8, .quant = u8n, .bits = .{ 8, 0, 0, 8 }, .renderable = .never },
    // Wider normalized formats, kept as floats.
    .{ .internal = gl.RGB10_A2, .base = gl.RGBA, .kind = .float, .quant = .{ .unorm10, .unorm10, .unorm10, .unorm2 }, .bits = .{ 10, 10, 10, 2 }, .read_type = gl.UNSIGNED_INT_2_10_10_10_REV },
    .{ .internal = gl.R8_SNORM, .base = gl.RED, .kind = .float, .quant = .{ .snorm8, .none, .none, .none }, .bits = .{ 8, 0, 0, 0 }, .renderable = .never, .read_format = gl.RED, .read_type = gl.BYTE },
    .{ .internal = gl.RG8_SNORM, .base = gl.RG, .kind = .float, .quant = .{ .snorm8, .snorm8, .none, .none }, .bits = .{ 8, 8, 0, 0 }, .renderable = .never, .read_format = gl.RG, .read_type = gl.BYTE },
    .{ .internal = gl.RGB8_SNORM, .base = gl.RGB, .kind = .float, .quant = .{ .snorm8, .snorm8, .snorm8, .none }, .bits = .{ 8, 8, 8, 0 }, .renderable = .never, .read_format = gl.RGB, .read_type = gl.BYTE },
    .{ .internal = gl.RGBA8_SNORM, .base = gl.RGBA, .kind = .float, .quant = .{ .snorm8, .snorm8, .snorm8, .snorm8 }, .bits = b8, .renderable = .never, .read_type = gl.BYTE },
    .{ .internal = gl.R16_EXT, .base = gl.RED, .kind = .float, .quant = .{ .unorm16, .none, .none, .none }, .bits = .{ 16, 0, 0, 0 }, .read_format = gl.RED, .read_type = gl.UNSIGNED_SHORT },
    .{ .internal = gl.RG16_EXT, .base = gl.RG, .kind = .float, .quant = .{ .unorm16, .unorm16, .none, .none }, .bits = .{ 16, 16, 0, 0 }, .read_format = gl.RG, .read_type = gl.UNSIGNED_SHORT },
    .{ .internal = gl.RGBA16_EXT, .base = gl.RGBA, .kind = .float, .quant = .{ .unorm16, .unorm16, .unorm16, .unorm16 }, .bits = .{ 16, 16, 16, 16 }, .read_type = gl.UNSIGNED_SHORT },
    // Floats.
    .{ .internal = gl.R16F, .base = gl.RED, .kind = .float, .quant = .{ .half, .none, .none, .none }, .bits = .{ 16, 0, 0, 0 }, .renderable = .color_buffer_half_float, .filterable = .always, .read_format = gl.RED, .read_type = gl.HALF_FLOAT },
    .{ .internal = gl.RG16F, .base = gl.RG, .kind = .float, .quant = .{ .half, .half, .none, .none }, .bits = .{ 16, 16, 0, 0 }, .renderable = .color_buffer_half_float, .read_format = gl.RG, .read_type = gl.HALF_FLOAT },
    .{ .internal = gl.RGB16F, .base = gl.RGB, .kind = .float, .quant = .{ .half, .half, .half, .none }, .bits = .{ 16, 16, 16, 0 }, .renderable = .never, .read_format = gl.RGB, .read_type = gl.HALF_FLOAT },
    .{ .internal = gl.RGBA16F, .base = gl.RGBA, .kind = .float, .quant = .{ .half, .half, .half, .half }, .bits = .{ 16, 16, 16, 16 }, .renderable = .color_buffer_half_float, .read_type = gl.HALF_FLOAT },
    .{ .internal = gl.R32F, .base = gl.RED, .kind = .float, .bits = .{ 32, 0, 0, 0 }, .renderable = .color_buffer_float, .filterable = .float_linear, .read_format = gl.RED, .read_type = gl.FLOAT },
    .{ .internal = gl.RG32F, .base = gl.RG, .kind = .float, .bits = .{ 32, 32, 0, 0 }, .renderable = .color_buffer_float, .filterable = .float_linear, .read_format = gl.RG, .read_type = gl.FLOAT },
    .{ .internal = gl.RGB32F, .base = gl.RGB, .kind = .float, .bits = .{ 32, 32, 32, 0 }, .renderable = .never, .filterable = .float_linear, .read_format = gl.RGB, .read_type = gl.FLOAT },
    .{ .internal = gl.RGBA32F, .base = gl.RGBA, .kind = .float, .bits = .{ 32, 32, 32, 32 }, .renderable = .color_buffer_float, .filterable = .float_linear, .read_type = gl.FLOAT },
    .{ .internal = gl.R11F_G11F_B10F, .base = gl.RGB, .kind = .float, .quant = .{ .uf11, .uf11, .uf10, .none }, .bits = .{ 11, 11, 10, 0 }, .renderable = .color_buffer_float, .read_format = gl.RGB, .read_type = gl.UNSIGNED_INT_10F_11F_11F_REV },
    .{ .internal = gl.RGB9_E5, .base = gl.RGB, .kind = .float, .quant = .{ .half, .half, .half, .none }, .bits = .{ 9, 9, 9, 0 }, .renderable = .never, .read_format = gl.RGB, .read_type = gl.UNSIGNED_INT_5_9_9_9_REV },
    // Integers.
    .{ .internal = gl.R8I, .base = gl.RED, .kind = .sint, .bits = .{ 8, 0, 0, 0 }, .filterable = .never, .read_format = gl.RED_INTEGER, .read_type = gl.BYTE },
    .{ .internal = gl.R8UI, .base = gl.RED, .kind = .uint, .bits = .{ 8, 0, 0, 0 }, .filterable = .never, .read_format = gl.RED_INTEGER, .read_type = gl.UNSIGNED_BYTE },
    .{ .internal = gl.R16I, .base = gl.RED, .kind = .sint, .bits = .{ 16, 0, 0, 0 }, .filterable = .never, .read_format = gl.RED_INTEGER, .read_type = gl.SHORT },
    .{ .internal = gl.R16UI, .base = gl.RED, .kind = .uint, .bits = .{ 16, 0, 0, 0 }, .filterable = .never, .read_format = gl.RED_INTEGER, .read_type = gl.UNSIGNED_SHORT },
    .{ .internal = gl.R32I, .base = gl.RED, .kind = .sint, .bits = .{ 32, 0, 0, 0 }, .filterable = .never, .read_format = gl.RED_INTEGER, .read_type = gl.INT },
    .{ .internal = gl.R32UI, .base = gl.RED, .kind = .uint, .bits = .{ 32, 0, 0, 0 }, .filterable = .never, .read_format = gl.RED_INTEGER, .read_type = gl.UNSIGNED_INT },
    .{ .internal = gl.RG8I, .base = gl.RG, .kind = .sint, .bits = .{ 8, 8, 0, 0 }, .filterable = .never, .read_format = gl.RG_INTEGER, .read_type = gl.BYTE },
    .{ .internal = gl.RG8UI, .base = gl.RG, .kind = .uint, .bits = .{ 8, 8, 0, 0 }, .filterable = .never, .read_format = gl.RG_INTEGER, .read_type = gl.UNSIGNED_BYTE },
    .{ .internal = gl.RG16I, .base = gl.RG, .kind = .sint, .bits = .{ 16, 16, 0, 0 }, .filterable = .never, .read_format = gl.RG_INTEGER, .read_type = gl.SHORT },
    .{ .internal = gl.RG16UI, .base = gl.RG, .kind = .uint, .bits = .{ 16, 16, 0, 0 }, .filterable = .never, .read_format = gl.RG_INTEGER, .read_type = gl.UNSIGNED_SHORT },
    .{ .internal = gl.RG32I, .base = gl.RG, .kind = .sint, .bits = .{ 32, 32, 0, 0 }, .filterable = .never, .read_format = gl.RG_INTEGER, .read_type = gl.INT },
    .{ .internal = gl.RG32UI, .base = gl.RG, .kind = .uint, .bits = .{ 32, 32, 0, 0 }, .filterable = .never, .read_format = gl.RG_INTEGER, .read_type = gl.UNSIGNED_INT },
    .{ .internal = gl.RGB8I, .base = gl.RGB, .kind = .sint, .bits = .{ 8, 8, 8, 0 }, .renderable = .never, .filterable = .never, .read_format = gl.RGB_INTEGER, .read_type = gl.BYTE },
    .{ .internal = gl.RGB8UI, .base = gl.RGB, .kind = .uint, .bits = .{ 8, 8, 8, 0 }, .renderable = .never, .filterable = .never, .read_format = gl.RGB_INTEGER, .read_type = gl.UNSIGNED_BYTE },
    .{ .internal = gl.RGB16I, .base = gl.RGB, .kind = .sint, .bits = .{ 16, 16, 16, 0 }, .renderable = .never, .filterable = .never, .read_format = gl.RGB_INTEGER, .read_type = gl.SHORT },
    .{ .internal = gl.RGB16UI, .base = gl.RGB, .kind = .uint, .bits = .{ 16, 16, 16, 0 }, .renderable = .never, .filterable = .never, .read_format = gl.RGB_INTEGER, .read_type = gl.UNSIGNED_SHORT },
    .{ .internal = gl.RGB32I, .base = gl.RGB, .kind = .sint, .bits = .{ 32, 32, 32, 0 }, .renderable = .never, .filterable = .never, .read_format = gl.RGB_INTEGER, .read_type = gl.INT },
    .{ .internal = gl.RGB32UI, .base = gl.RGB, .kind = .uint, .bits = .{ 32, 32, 32, 0 }, .renderable = .never, .filterable = .never, .read_format = gl.RGB_INTEGER, .read_type = gl.UNSIGNED_INT },
    .{ .internal = gl.RGBA8I, .base = gl.RGBA, .kind = .sint, .bits = b8, .filterable = .never, .read_format = gl.RGBA_INTEGER, .read_type = gl.BYTE },
    .{ .internal = gl.RGBA8UI, .base = gl.RGBA, .kind = .uint, .bits = b8, .filterable = .never, .read_format = gl.RGBA_INTEGER, .read_type = gl.UNSIGNED_BYTE },
    .{ .internal = gl.RGBA16I, .base = gl.RGBA, .kind = .sint, .bits = .{ 16, 16, 16, 16 }, .filterable = .never, .read_format = gl.RGBA_INTEGER, .read_type = gl.SHORT },
    .{ .internal = gl.RGBA16UI, .base = gl.RGBA, .kind = .uint, .bits = .{ 16, 16, 16, 16 }, .filterable = .never, .read_format = gl.RGBA_INTEGER, .read_type = gl.UNSIGNED_SHORT },
    .{ .internal = gl.RGBA32I, .base = gl.RGBA, .kind = .sint, .bits = .{ 32, 32, 32, 32 }, .filterable = .never, .read_format = gl.RGBA_INTEGER, .read_type = gl.INT },
    .{ .internal = gl.RGBA32UI, .base = gl.RGBA, .kind = .uint, .bits = .{ 32, 32, 32, 32 }, .filterable = .never, .read_format = gl.RGBA_INTEGER, .read_type = gl.UNSIGNED_INT },
    .{ .internal = gl.RGB10_A2UI, .base = gl.RGBA, .kind = .uint, .bits = .{ 10, 10, 10, 2 }, .filterable = .never, .read_format = gl.RGBA_INTEGER, .read_type = gl.UNSIGNED_INT_2_10_10_10_REV },
    // Depth / stencil.
    .{ .internal = gl.DEPTH_COMPONENT16, .base = gl.DEPTH_COMPONENT, .kind = .depth, .depth_bits = 16, .filterable = .never },
    .{ .internal = gl.DEPTH_COMPONENT24, .base = gl.DEPTH_COMPONENT, .kind = .depth, .depth_bits = 24, .filterable = .never },
    .{ .internal = gl.DEPTH_COMPONENT32F, .base = gl.DEPTH_COMPONENT, .kind = .depth, .depth_bits = 32, .filterable = .never },
    .{ .internal = gl.DEPTH24_STENCIL8, .base = gl.DEPTH_STENCIL, .kind = .depth, .depth_bits = 24, .stencil_bits = 8, .filterable = .never },
    .{ .internal = gl.DEPTH32F_STENCIL8, .base = gl.DEPTH_STENCIL, .kind = .depth, .depth_bits = 32, .stencil_bits = 8, .filterable = .never },
    .{ .internal = gl.STENCIL_INDEX8, .base = gl.STENCIL_INDEX8, .kind = .depth, .stencil_bits = 8, .filterable = .never },
};

pub fn find(internal: u32) ?*const Format {
    for (&formats) |*f| {
        if (f.internal == internal) return f;
    }
    return null;
}

/// The format of an unsized (format, type) texture upload: WebGL 1's
/// texImage2D(RGBA, RGBA, UNSIGNED_BYTE) and friends.
pub fn unsized(format: u32, type_: u32) ?*const Format {
    const internal: u32 = switch (format) {
        gl.RGBA => switch (type_) {
            gl.UNSIGNED_BYTE => gl.RGBA8,
            gl.UNSIGNED_SHORT_4_4_4_4 => gl.RGBA4,
            gl.UNSIGNED_SHORT_5_5_5_1 => gl.RGB5_A1,
            gl.FLOAT => gl.RGBA32F,
            gl.HALF_FLOAT, gl.HALF_FLOAT_OES => gl.RGBA16F,
            else => return null,
        },
        gl.RGB => switch (type_) {
            gl.UNSIGNED_BYTE => gl.RGB8,
            gl.UNSIGNED_SHORT_5_6_5 => gl.RGB565,
            gl.FLOAT => gl.RGB32F,
            gl.HALF_FLOAT, gl.HALF_FLOAT_OES => gl.RGB16F,
            else => return null,
        },
        gl.LUMINANCE, gl.ALPHA, gl.LUMINANCE_ALPHA => switch (type_) {
            gl.UNSIGNED_BYTE => format,
            // Float luminance/alpha: stored as floats, sampled the same way.
            gl.FLOAT, gl.HALF_FLOAT, gl.HALF_FLOAT_OES => return switch (format) {
                gl.LUMINANCE => &float_luminance[0],
                gl.ALPHA => &float_luminance[1],
                else => &float_luminance[2],
            },
            else => return null,
        },
        gl.SRGB_EXT => if (type_ == gl.UNSIGNED_BYTE) gl.SRGB8 else return null,
        gl.SRGB_ALPHA_EXT => if (type_ == gl.UNSIGNED_BYTE) gl.SRGB8_ALPHA8 else return null,
        gl.DEPTH_COMPONENT => switch (type_) {
            gl.UNSIGNED_SHORT => gl.DEPTH_COMPONENT16,
            gl.UNSIGNED_INT => gl.DEPTH_COMPONENT24,
            else => return null,
        },
        gl.DEPTH_STENCIL => if (type_ == gl.UNSIGNED_INT_24_8) gl.DEPTH24_STENCIL8 else return null,
        else => return null,
    };
    return find(internal);
}

const float_luminance = [_]Format{
    .{ .internal = gl.LUMINANCE, .base = gl.LUMINANCE, .kind = .float, .bits = .{ 32, 0, 0, 0 }, .renderable = .never, .filterable = .float_linear },
    .{ .internal = gl.ALPHA, .base = gl.ALPHA, .kind = .float, .bits = .{ 0, 0, 0, 32 }, .renderable = .never, .filterable = .float_linear },
    .{ .internal = gl.LUMINANCE_ALPHA, .base = gl.LUMINANCE_ALPHA, .kind = .float, .bits = .{ 32, 0, 0, 32 }, .renderable = .never, .filterable = .float_linear },
};

pub fn init(gpa: Allocator, format: *const Format, width: u32, height: u32, depth: u32) !Image {
    const size = @as(usize, width) * height * depth * format.kind.texelSize();
    const data = try gpa.alloc(u8, size);
    var image: Image = .{ .width = width, .height = height, .depth = depth, .format = format, .data = data };
    image.fillDefault();
    return image;
}

pub fn deinit(self: *Image, gpa: Allocator) void {
    gpa.free(self.data);
    self.* = .{};
}

pub fn isEmpty(self: *const Image) bool {
    return self.width == 0 or self.height == 0;
}

/// Zero, with absent channels at their default (alpha 1).
pub fn fillDefault(self: *Image) void {
    switch (self.format.kind) {
        .depth => {
            var i: usize = 0;
            while (i < self.data.len) : (i += 8) {
                std.mem.writeInt(u32, self.data[i..][0..4], @bitCast(@as(f32, 0)), .little);
                std.mem.writeInt(u32, self.data[i + 4 ..][0..4], 0, .little);
            }
        },
        else => {
            @memset(self.data, 0);
            const mask = self.format.writeMask();
            if (!mask[3]) {
                const n = self.texelCount();
                for (0..n) |i| self.storeRaw(i, 3, one(self.format.kind));
            }
        },
    }
}

fn one(kind: Kind) u32 {
    return switch (kind) {
        .unorm8 => 255,
        .float => @bitCast(@as(f32, 1)),
        .sint, .uint => 1,
        .depth => 0,
    };
}

pub fn texelCount(self: *const Image) usize {
    return @as(usize, self.width) * self.height * self.depth;
}

pub fn index(self: *const Image, x: u32, y: u32, z: u32) usize {
    return (@as(usize, z) * self.height + y) * self.width + x;
}

// Raw component access, by texel index. For unorm8 the value is 0..255; for
// the others the 32-bit pattern.
pub fn loadRaw(self: *const Image, i: usize, c: usize) u32 {
    return switch (self.format.kind) {
        .unorm8 => self.data[i * 4 + c],
        .float, .sint, .uint => std.mem.readInt(u32, self.data[i * 16 + c * 4 ..][0..4], .little),
        .depth => std.mem.readInt(u32, self.data[i * 8 + c * 4 ..][0..4], .little),
    };
}

pub fn storeRaw(self: *Image, i: usize, c: usize, v: u32) void {
    switch (self.format.kind) {
        .unorm8 => self.data[i * 4 + c] = @intCast(v & 0xFF),
        .float, .sint, .uint => std.mem.writeInt(u32, self.data[i * 16 + c * 4 ..][0..4], v, .little),
        .depth => std.mem.writeInt(u32, self.data[i * 8 + c * 4 ..][0..4], v, .little),
    }
}

/// A texel as the shader sees it (normalized formats as floats, sRGB
/// decoded, luminance replicated): 4 bit patterns (f32 bits, or i32/u32 for
/// integer formats).
pub fn fetch(self: *const Image, i: usize) [4]u32 {
    const f = self.format;
    switch (f.kind) {
        .unorm8 => {
            var out: [4]u32 = undefined;
            for (0..4) |c| {
                const v: f32 = @as(f32, @floatFromInt(self.data[i * 4 + c])) / 255.0;
                out[c] = @bitCast(if (f.srgb and c < 3) srgbToLinear(v) else v);
            }
            return luminance(f, out);
        },
        .float, .sint, .uint => {
            var out: [4]u32 = undefined;
            for (0..4) |c| out[c] = self.loadRaw(i, c);
            return luminance(f, out);
        },
        .depth => {
            const d = self.loadRaw(i, 0);
            return .{ d, @bitCast(@as(f32, 0)), @bitCast(@as(f32, 0)), @bitCast(@as(f32, 1)) };
        },
    }
}

fn luminance(f: *const Format, v: [4]u32) [4]u32 {
    return switch (f.base) {
        gl.LUMINANCE, gl.LUMINANCE_ALPHA => .{ v[0], v[0], v[0], v[3] },
        else => v,
    };
}

/// The color stored at `i`, as floats (normalized/float formats), for
/// blending and reads. sRGB is decoded.
pub fn loadColor(self: *const Image, i: usize) [4]f32 {
    const bits = self.fetch(i);
    var out: [4]f32 = undefined;
    for (0..4) |c| out[c] = @bitCast(bits[c]);
    return out;
}

/// Writes a float color (shader output, after blending) to texel `i`,
/// quantized to the format, only the channels in `mask`.
pub fn storeColor(self: *Image, i: usize, color: [4]f32, mask: [4]bool) void {
    const f = self.format;
    const fmask = f.writeMask();
    for (0..4) |c| {
        if (!mask[c] or !fmask[c]) continue;
        var v = color[c];
        if (f.srgb and c < 3) v = linearToSrgb(std.math.clamp(v, 0, 1));
        switch (f.kind) {
            .unorm8 => self.data[i * 4 + c] = toUnorm8(quantize(f.quant[c], v)),
            .float => self.storeRaw(i, c, @bitCast(quantize(f.quant[c], v))),
            else => {},
        }
    }
}

/// The stored color as floats, without sRGB decoding or luminance
/// replication: for copies between images.
pub fn loadColorRaw(self: *const Image, i: usize) [4]f32 {
    var out: [4]f32 = undefined;
    for (0..4) |c| {
        const raw = self.loadRaw(i, c);
        out[c] = switch (self.format.kind) {
            .unorm8 => @as(f32, @floatFromInt(raw)) / 255.0,
            .float => @bitCast(raw),
            .sint => @floatFromInt(@as(i32, @bitCast(raw))),
            .uint => @floatFromInt(raw),
            .depth => if (c == 0) @bitCast(raw) else 0,
        };
    }
    return out;
}

/// Stores a color read with loadColorRaw (quantized, no sRGB encoding).
pub fn storeColorRaw(self: *Image, i: usize, color: [4]f32) void {
    const f = self.format;
    const mask = f.writeMask();
    for (0..4) |c| {
        if (!mask[c]) continue;
        switch (f.kind) {
            .unorm8 => self.data[i * 4 + c] = toUnorm8(quantize(f.quant[c], color[c])),
            .float => self.storeRaw(i, c, @bitCast(quantize(f.quant[c], color[c]))),
            .sint => self.storeRaw(i, c, @bitCast(@as(i32, @intFromFloat(std.math.clamp(color[c], -2147483648.0, 2147483520.0))))),
            .uint => self.storeRaw(i, c, @intFromFloat(std.math.clamp(color[c], 0, 4294967040.0))),
            .depth => if (c == 0) self.storeDepth(i, color[0]),
        }
    }
}

/// Writes integer shader output to an integer-format texel.
pub fn storeInt(self: *Image, i: usize, bits: [4]u32, mask: [4]bool) void {
    const f = self.format;
    const fmask = f.writeMask();
    for (0..4) |c| {
        if (!mask[c] or !fmask[c]) continue;
        self.storeRaw(i, c, wrapInt(f, c, bits[c]));
    }
}

fn wrapInt(f: *const Format, c: usize, v: u32) u32 {
    const b = f.bits[c];
    if (b == 0 or b >= 32) return v;
    if (f.kind == .uint) {
        const max: u32 = (@as(u32, 1) << @intCast(b)) - 1;
        return @min(v, max);
    }
    const iv: i32 = @bitCast(v);
    const lim: i32 = @as(i32, 1) << @intCast(b - 1);
    return @bitCast(std.math.clamp(iv, -lim, lim - 1));
}

/// Float to unorm8 as Chrome on Intel GPUs writes colors: the clamped
/// value is cut to `unorm_frac_bits` fixed-point bits (toward zero), then
/// scaled to 0..255 rounding to nearest. 0.1 -> 25, 0.3 -> 76, 0.5 -> 128,
/// 0.9 -> 229 (plain rounding of v * 255 gives 26 and 230 for 0.1 and 0.9).
pub fn toUnorm8(v: f32) u8 {
    if (!(v > 0)) return 0; // also NaN
    if (v >= 1) return 255;
    const scale: u64 = 1 << unorm_frac_bits;
    const q: u64 = @intFromFloat(@floor(v * @as(f32, @floatFromInt(scale))));
    return @intCast((q * 255 + scale / 2) >> unorm_frac_bits);
}

pub const unorm_frac_bits = 16;

/// Round to nearest, ties to even.
pub fn roundEven(v: f32) f32 {
    const f = @floor(v);
    const d = v - f;
    if (d > 0.5) return f + 1;
    if (d < 0.5) return f;
    return if (@mod(f, 2) == 0) f else f + 1;
}

pub fn quantize(q: Quant, v: f32) f32 {
    return switch (q) {
        .none => v,
        .unorm1 => unorm(v, 1),
        .unorm2 => unorm(v, 3),
        .unorm4 => unorm(v, 15),
        .unorm5 => unorm(v, 31),
        .unorm6 => unorm(v, 63),
        .unorm8 => if (!(v > 0)) 0 else if (v >= 1) 1 else @as(f32, @floatFromInt(toUnorm8(v))) / 255.0,
        .unorm10 => unorm(v, 1023),
        .unorm16 => unorm(v, 65535),
        .snorm8 => snorm(v, 127),
        .snorm16 => snorm(v, 32767),
        .half => @floatCast(@as(f16, @floatCast(v))),
        .uf11 => smallFloat(v, 6),
        .uf10 => smallFloat(v, 5),
    };
}

fn unorm(v: f32, comptime max: f32) f32 {
    if (!(v > 0)) return 0;
    if (v >= 1) return 1;
    return roundEven(v * max) / max;
}

fn snorm(v: f32, comptime max: f32) f32 {
    if (std.math.isNan(v)) return 0;
    const c = std.math.clamp(v, -1, 1);
    return @max(-1, roundEven(c * max) / max);
}

// Unsigned 11/10-bit floats (5-bit exponent, 6/5-bit mantissa).
fn smallFloat(v: f32, comptime mantissa_bits: u5) f32 {
    if (!(v > 0)) return 0;
    const h: f16 = @floatCast(v);
    const bits: u16 = @bitCast(h);
    const drop: u4 = 10 - mantissa_bits;
    const half_ulp: u16 = @as(u16, 1) << (drop - 1);
    const rounded: u16 = ((bits + half_ulp) >> drop) << drop;
    return @floatCast(@as(f16, @bitCast(rounded)));
}

pub fn srgbToLinear(v: f32) f32 {
    if (v <= 0.04045) return v / 12.92;
    return std.math.pow(f32, (v + 0.055) / 1.055, 2.4);
}

pub fn linearToSrgb(v: f32) f32 {
    if (v <= 0.0031308) return v * 12.92;
    return 1.055 * std.math.pow(f32, v, 1.0 / 2.4) - 0.055;
}

pub fn loadDepth(self: *const Image, i: usize) f32 {
    return @bitCast(self.loadRaw(i, 0));
}

pub fn storeDepth(self: *Image, i: usize, z: f32) void {
    const d: f32 = switch (self.format.depth_bits) {
        16 => unorm(z, 65535),
        24 => unorm(z, 16777215),
        else => std.math.clamp(z, 0, 1),
    };
    self.storeRaw(i, 0, @bitCast(d));
}

/// `z` as the depth buffer would store it (for depth tests).
pub fn quantizeDepth(self: *const Image, z: f32) f32 {
    return switch (self.format.depth_bits) {
        16 => unorm(z, 65535),
        24 => unorm(z, 16777215),
        else => std.math.clamp(z, 0, 1),
    };
}

pub fn loadStencil(self: *const Image, i: usize) u8 {
    return @truncate(self.loadRaw(i, 1));
}

pub fn storeStencil(self: *Image, i: usize, s: u8) void {
    self.storeRaw(i, 1, s);
}

// == Uploads (texImage2D & co) ==

/// Bytes per pixel of client data in `format`/`type`, null if invalid.
pub fn pixelSize(format: u32, type_: u32) ?u32 {
    const comps: u32 = switch (format) {
        gl.RED, gl.RED_INTEGER, gl.ALPHA, gl.LUMINANCE, gl.DEPTH_COMPONENT => 1,
        gl.RG, gl.RG_INTEGER, gl.LUMINANCE_ALPHA => 2,
        gl.RGB, gl.RGB_INTEGER, gl.SRGB_EXT => 3,
        gl.RGBA, gl.RGBA_INTEGER, gl.SRGB_ALPHA_EXT => 4,
        gl.DEPTH_STENCIL => 1,
        else => return null,
    };
    return switch (type_) {
        gl.UNSIGNED_BYTE, gl.BYTE => comps,
        gl.UNSIGNED_SHORT, gl.SHORT, gl.HALF_FLOAT, gl.HALF_FLOAT_OES => comps * 2,
        gl.UNSIGNED_INT, gl.INT, gl.FLOAT => comps * 4,
        gl.UNSIGNED_SHORT_5_6_5, gl.UNSIGNED_SHORT_4_4_4_4, gl.UNSIGNED_SHORT_5_5_5_1 => 2,
        gl.UNSIGNED_INT_2_10_10_10_REV, gl.UNSIGNED_INT_10F_11F_11F_REV, gl.UNSIGNED_INT_5_9_9_9_REV, gl.UNSIGNED_INT_24_8 => 4,
        gl.FLOAT_32_UNSIGNED_INT_24_8_REV => 8,
        else => null,
    };
}

pub const Unpack = struct {
    alignment: u32 = 4,
    row_length: u32 = 0,
    skip_rows: u32 = 0,
    skip_pixels: u32 = 0,
    image_height: u32 = 0,
    skip_images: u32 = 0,
    flip_y: bool = false,
    premultiply: bool = false,
};

/// Bytes client data of width x height x depth must have, per the unpack
/// parameters.
pub fn requiredBytes(width: u32, height: u32, depth: u32, pixel_size: u32, p: Unpack) u64 {
    if (width == 0 or height == 0 or depth == 0) return 0;
    const row_pixels: u64 = if (p.row_length > 0) p.row_length else width;
    const stride = std.mem.alignForward(u64, row_pixels * pixel_size, p.alignment);
    const image_rows: u64 = if (p.image_height > 0) p.image_height else height;
    const skip: u64 = @as(u64, p.skip_images) * image_rows * stride + @as(u64, p.skip_rows) * stride + @as(u64, p.skip_pixels) * pixel_size;
    return skip + (@as(u64, depth) - 1) * image_rows * stride + (@as(u64, height) - 1) * stride + @as(u64, width) * pixel_size;
}

/// Copies client pixels into the region (x, y, z, w, h, d) of this image,
/// converting from `format`/`type`. `src` was validated with requiredBytes.
pub fn upload(self: *Image, x0: u32, y0: u32, z0: u32, w: u32, h: u32, d: u32, format: u32, type_: u32, src: []const u8, p: Unpack) void {
    const ps = pixelSize(format, type_) orelse return;
    const row_pixels: usize = if (p.row_length > 0) p.row_length else w;
    const stride = std.mem.alignForward(usize, row_pixels * ps, p.alignment);
    const image_rows: usize = if (p.image_height > 0) p.image_height else h;
    const base = @as(usize, p.skip_images) * image_rows * stride + @as(usize, p.skip_rows) * stride + @as(usize, p.skip_pixels) * ps;
    for (0..d) |z| {
        for (0..h) |row| {
            const src_row = if (p.flip_y) h - 1 - row else row;
            const off = base + z * image_rows * stride + src_row * stride;
            for (0..w) |col| {
                const px = src[off + col * ps ..][0..ps];
                const i = self.index(x0 + @as(u32, @intCast(col)), y0 + @as(u32, @intCast(row)), z0 + @as(u32, @intCast(z)));
                self.storeClientPixel(i, format, type_, px, p.premultiply);
            }
        }
    }
}

fn storeClientPixel(self: *Image, i: usize, format: u32, type_: u32, px: []const u8, premultiply: bool) void {
    const f = self.format;
    if (f.kind == .depth) {
        switch (type_) {
            gl.UNSIGNED_SHORT => self.storeDepth(i, @as(f32, @floatFromInt(std.mem.readInt(u16, px[0..2], .little))) / 65535.0),
            gl.UNSIGNED_INT => self.storeDepth(i, @floatCast(@as(f64, @floatFromInt(std.mem.readInt(u32, px[0..4], .little))) / 4294967295.0)),
            gl.FLOAT => self.storeDepth(i, @bitCast(std.mem.readInt(u32, px[0..4], .little))),
            gl.UNSIGNED_INT_24_8 => {
                const v = std.mem.readInt(u32, px[0..4], .little);
                self.storeDepth(i, @as(f32, @floatFromInt(v >> 8)) / 16777215.0);
                self.storeStencil(i, @truncate(v));
            },
            gl.FLOAT_32_UNSIGNED_INT_24_8_REV => {
                self.storeDepth(i, @bitCast(std.mem.readInt(u32, px[0..4], .little)));
                self.storeStencil(i, px[4]);
            },
            else => {},
        }
        return;
    }
    if (f.isInteger()) {
        var v: [4]u32 = .{ 0, 0, 0, 1 };
        const n = componentCount(format);
        for (0..n) |c| {
            v[c] = switch (type_) {
                gl.UNSIGNED_BYTE => px[c],
                gl.BYTE => @bitCast(@as(i32, @as(i8, @bitCast(px[c])))),
                gl.UNSIGNED_SHORT => std.mem.readInt(u16, px[c * 2 ..][0..2], .little),
                gl.SHORT => @bitCast(@as(i32, std.mem.readInt(i16, px[c * 2 ..][0..2], .little))),
                gl.UNSIGNED_INT, gl.INT => std.mem.readInt(u32, px[c * 4 ..][0..4], .little),
                gl.UNSIGNED_INT_2_10_10_10_REV => blk: {
                    const p = std.mem.readInt(u32, px[0..4], .little);
                    break :blk switch (c) {
                        0 => p & 0x3FF,
                        1 => (p >> 10) & 0x3FF,
                        2 => (p >> 20) & 0x3FF,
                        else => p >> 30,
                    };
                },
                else => 0,
            };
        }
        if (type_ == gl.UNSIGNED_INT_2_10_10_10_REV) v[3] = std.mem.readInt(u32, px[0..4], .little) >> 30;
        for (0..4) |c| self.storeRaw(i, c, v[c]);
        return;
    }

    var color = clientColor(format, type_, px);
    if (premultiply) {
        color[0] *= color[3];
        color[1] *= color[3];
        color[2] *= color[3];
    }
    // Client luminance goes in red (replicated when fetched).
    switch (format) {
        gl.LUMINANCE => color = .{ color[0], 0, 0, 1 },
        gl.LUMINANCE_ALPHA => color = .{ color[0], 0, 0, color[1] },
        gl.ALPHA => color = .{ 0, 0, 0, color[0] },
        else => {},
    }
    if (f.kind == .unorm8) {
        // 8-bit sources keep their exact byte (no float round trip), sRGB too.
        if (type_ == gl.UNSIGNED_BYTE and !premultiply and f.quant[0] == .unorm8) {
            const mask = f.writeMask();
            const n = componentCount(format);
            switch (format) {
                gl.LUMINANCE => self.data[i * 4] = px[0],
                gl.LUMINANCE_ALPHA => {
                    self.data[i * 4] = px[0];
                    self.data[i * 4 + 3] = px[1];
                },
                gl.ALPHA => self.data[i * 4 + 3] = px[0],
                else => for (0..n) |c| {
                    if (mask[c]) self.data[i * 4 + c] = px[c];
                },
            }
            return;
        }
        const mask = f.writeMask();
        for (0..4) |c| {
            if (mask[c]) self.data[i * 4 + c] = toUnorm8(quantize(f.quant[c], color[c]));
        }
        return;
    }
    const mask = f.writeMask();
    for (0..4) |c| {
        if (mask[c]) self.storeRaw(i, c, @bitCast(quantize(f.quant[c], color[c])));
    }
}

pub fn componentCount(format: u32) usize {
    return switch (format) {
        gl.RED, gl.RED_INTEGER, gl.ALPHA, gl.LUMINANCE, gl.DEPTH_COMPONENT => 1,
        gl.RG, gl.RG_INTEGER, gl.LUMINANCE_ALPHA => 2,
        gl.RGB, gl.RGB_INTEGER, gl.SRGB_EXT => 3,
        else => 4,
    };
}

/// Client pixel → float RGBA (absent channels 0, alpha 1).
fn clientColor(format: u32, type_: u32, px: []const u8) [4]f32 {
    var out: [4]f32 = .{ 0, 0, 0, 1 };
    switch (type_) {
        gl.UNSIGNED_SHORT_5_6_5 => {
            const v = std.mem.readInt(u16, px[0..2], .little);
            return .{ @as(f32, @floatFromInt(v >> 11)) / 31.0, @as(f32, @floatFromInt((v >> 5) & 63)) / 63.0, @as(f32, @floatFromInt(v & 31)) / 31.0, 1 };
        },
        gl.UNSIGNED_SHORT_4_4_4_4 => {
            const v = std.mem.readInt(u16, px[0..2], .little);
            return .{ @as(f32, @floatFromInt(v >> 12)) / 15.0, @as(f32, @floatFromInt((v >> 8) & 15)) / 15.0, @as(f32, @floatFromInt((v >> 4) & 15)) / 15.0, @as(f32, @floatFromInt(v & 15)) / 15.0 };
        },
        gl.UNSIGNED_SHORT_5_5_5_1 => {
            const v = std.mem.readInt(u16, px[0..2], .little);
            return .{ @as(f32, @floatFromInt(v >> 11)) / 31.0, @as(f32, @floatFromInt((v >> 6) & 31)) / 31.0, @as(f32, @floatFromInt((v >> 1) & 31)) / 31.0, @floatFromInt(v & 1) };
        },
        gl.UNSIGNED_INT_2_10_10_10_REV => {
            const v = std.mem.readInt(u32, px[0..4], .little);
            return .{ @as(f32, @floatFromInt(v & 1023)) / 1023.0, @as(f32, @floatFromInt((v >> 10) & 1023)) / 1023.0, @as(f32, @floatFromInt((v >> 20) & 1023)) / 1023.0, @as(f32, @floatFromInt(v >> 30)) / 3.0 };
        },
        gl.UNSIGNED_INT_10F_11F_11F_REV => {
            const v = std.mem.readInt(u32, px[0..4], .little);
            return .{ ufloat(v & 0x7FF, 6), ufloat((v >> 11) & 0x7FF, 6), ufloat(v >> 22, 5), 1 };
        },
        gl.UNSIGNED_INT_5_9_9_9_REV => {
            const v = std.mem.readInt(u32, px[0..4], .little);
            const e: i32 = @intCast(v >> 27);
            const scale = std.math.pow(f32, 2, @floatFromInt(e - 15 - 9));
            return .{ @as(f32, @floatFromInt(v & 511)) * scale, @as(f32, @floatFromInt((v >> 9) & 511)) * scale, @as(f32, @floatFromInt((v >> 18) & 511)) * scale, 1 };
        },
        else => {},
    }
    const n = componentCount(format);
    for (0..n) |c| {
        out[c] = switch (type_) {
            gl.UNSIGNED_BYTE => @as(f32, @floatFromInt(px[c])) / 255.0,
            gl.BYTE => @max(-1, @as(f32, @floatFromInt(@as(i8, @bitCast(px[c])))) / 127.0),
            gl.UNSIGNED_SHORT => @as(f32, @floatFromInt(std.mem.readInt(u16, px[c * 2 ..][0..2], .little))) / 65535.0,
            gl.SHORT => @max(-1, @as(f32, @floatFromInt(std.mem.readInt(i16, px[c * 2 ..][0..2], .little))) / 32767.0),
            gl.HALF_FLOAT, gl.HALF_FLOAT_OES => @floatCast(@as(f16, @bitCast(std.mem.readInt(u16, px[c * 2 ..][0..2], .little)))),
            gl.FLOAT => @bitCast(std.mem.readInt(u32, px[c * 4 ..][0..4], .little)),
            else => 0,
        };
    }
    return out;
}

fn ufloat(v: u32, comptime mantissa_bits: u5) f32 {
    // Same exponent layout as f16, without the sign.
    const h: u16 = @intCast(v << (10 - mantissa_bits));
    return @floatCast(@as(f16, @bitCast(h)));
}

// == Reads (readPixels) ==

/// Writes texel `i` to `out` as client format/type; false if the
/// combination can't be packed.
pub fn packPixel(self: *const Image, i: usize, format: u32, type_: u32, out: []u8) void {
    const f = self.format;
    if (f.isInteger()) {
        var raw: [4]u32 = undefined;
        for (0..4) |c| raw[c] = self.loadRaw(i, c);
        if (type_ == gl.UNSIGNED_INT_2_10_10_10_REV) {
            const v = (raw[0] & 1023) | ((raw[1] & 1023) << 10) | ((raw[2] & 1023) << 20) | ((raw[3] & 3) << 30);
            std.mem.writeInt(u32, out[0..4], v, .little);
            return;
        }
        const n = componentCount(format);
        for (0..n) |c| {
            switch (type_) {
                gl.UNSIGNED_BYTE, gl.BYTE => out[c] = @truncate(raw[c]),
                gl.UNSIGNED_SHORT, gl.SHORT => std.mem.writeInt(u16, out[c * 2 ..][0..2], @truncate(raw[c]), .little),
                else => std.mem.writeInt(u32, out[c * 4 ..][0..4], raw[c], .little),
            }
        }
        return;
    }
    // Stored (not fetched) values: reads of luminance/sRGB return raw.
    var color: [4]f32 = undefined;
    if (f.kind == .unorm8) {
        if (type_ == gl.UNSIGNED_BYTE) {
            const n = componentCount(format);
            for (0..n) |c| out[c] = self.data[i * 4 + c];
            return;
        }
        for (0..4) |c| color[c] = @as(f32, @floatFromInt(self.data[i * 4 + c])) / 255.0;
    } else {
        for (0..4) |c| color[c] = @bitCast(self.loadRaw(i, c));
    }
    switch (type_) {
        gl.UNSIGNED_BYTE => {
            const n = componentCount(format);
            for (0..n) |c| out[c] = toUnorm8(color[c]);
        },
        gl.BYTE => {
            const n = componentCount(format);
            for (0..n) |c| out[c] = @bitCast(@as(i8, @intFromFloat(roundEven(std.math.clamp(color[c], -1, 1) * 127))));
        },
        gl.UNSIGNED_SHORT => {
            const n = componentCount(format);
            for (0..n) |c| std.mem.writeInt(u16, out[c * 2 ..][0..2], @intFromFloat(roundEven(std.math.clamp(color[c], 0, 1) * 65535)), .little);
        },
        gl.FLOAT => {
            const n = componentCount(format);
            for (0..n) |c| std.mem.writeInt(u32, out[c * 4 ..][0..4], @bitCast(color[c]), .little);
        },
        gl.HALF_FLOAT, gl.HALF_FLOAT_OES => {
            const n = componentCount(format);
            for (0..n) |c| std.mem.writeInt(u16, out[c * 2 ..][0..2], @bitCast(@as(f16, @floatCast(color[c]))), .little);
        },
        gl.UNSIGNED_SHORT_5_6_5 => std.mem.writeInt(u16, out[0..2], (un(color[0], 31) << 11) | (un(color[1], 63) << 5) | un(color[2], 31), .little),
        gl.UNSIGNED_SHORT_4_4_4_4 => std.mem.writeInt(u16, out[0..2], (un(color[0], 15) << 12) | (un(color[1], 15) << 8) | (un(color[2], 15) << 4) | un(color[3], 15), .little),
        gl.UNSIGNED_SHORT_5_5_5_1 => std.mem.writeInt(u16, out[0..2], (un(color[0], 31) << 11) | (un(color[1], 31) << 6) | (un(color[2], 31) << 1) | un(color[3], 1), .little),
        gl.UNSIGNED_INT_2_10_10_10_REV => {
            const v: u32 = @as(u32, un(color[0], 1023)) | (@as(u32, un(color[1], 1023)) << 10) | (@as(u32, un(color[2], 1023)) << 20) | (@as(u32, un(color[3], 3)) << 30);
            std.mem.writeInt(u32, out[0..4], v, .little);
        },
        gl.UNSIGNED_INT_10F_11F_11F_REV => {
            const v: u32 = toUfloat(color[0], 6) | (toUfloat(color[1], 6) << 11) | (toUfloat(color[2], 5) << 22);
            std.mem.writeInt(u32, out[0..4], v, .little);
        },
        else => {},
    }
}

fn un(v: f32, comptime max: u16) u16 {
    if (!(v > 0)) return 0;
    if (v >= 1) return max;
    return @intFromFloat(roundEven(v * @as(f32, @floatFromInt(max))));
}

fn toUfloat(v: f32, comptime mantissa_bits: u5) u32 {
    const q = smallFloat(v, mantissa_bits);
    const bits: u16 = @bitCast(@as(f16, @floatCast(q)));
    return (bits & 0x7FFF) >> (10 - mantissa_bits);
}

const testing = std.testing;

test "Image: unorm8 round trip and quantization" {
    var img = try Image.init(testing.allocator, find(gl.RGBA4).?, 2, 1, 1);
    defer img.deinit(testing.allocator);
    img.storeColor(0, .{ 0.5, 0.1, 1, 0.3 }, .{ true, true, true, true });
    // 4-bit: round(0.5*15) = 8 → 8*17 = 136
    try testing.expectEqual(@as(u8, 136), img.data[0]);
    try testing.expectEqual(@as(u8, 17 * 2), img.data[1]);
    try testing.expectEqual(@as(u8, 255), img.data[2]);
}

test "Image: absent channels default" {
    var img = try Image.init(testing.allocator, find(gl.R8).?, 1, 1, 1);
    defer img.deinit(testing.allocator);
    img.storeColor(0, .{ 0.2, 0.9, 0.9, 0.0 }, .{ true, true, true, true });
    try testing.expectEqualSlices(u8, &.{ 51, 0, 0, 255 }, img.data[0..4]);
}

test "Image: toUnorm8 matches Chrome on Intel" {
    try testing.expectEqual(@as(u8, 128), toUnorm8(0.5));
    try testing.expectEqual(@as(u8, 76), toUnorm8(0.3));
    try testing.expectEqual(@as(u8, 178), toUnorm8(0.7));
    try testing.expectEqual(@as(u8, 25), toUnorm8(0.1));
    try testing.expectEqual(@as(u8, 229), toUnorm8(0.9));
    try testing.expectEqual(@as(u8, 13), toUnorm8(0.05));
    try testing.expectEqual(@as(u8, 252), toUnorm8(0.987654));
    try testing.expectEqual(@as(u8, 215), toUnorm8(@sin(@as(f32, 1.0))));
    try testing.expectEqual(@as(u8, 138), toUnorm8(@cos(@as(f32, 1.0))));
    try testing.expectEqual(@as(u8, 0), toUnorm8(std.math.nan(f32)));
}
