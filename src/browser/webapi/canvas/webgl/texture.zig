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

//! Textures, renderbuffers and framebuffer objects.

const std = @import("std");
const limits = @import("limits.zig");

const gl = @import("gl.zig");
const Image = @import("Image.zig");
const State = @import("State.zig");
const objects = @import("objects.zig");
const multisample = @import("multisample.zig");

const WebGLTexture = objects.WebGLTexture;
const WebGLSampler = objects.WebGLSampler;
const WebGLFramebuffer = objects.WebGLFramebuffer;
const WebGLRenderbuffer = objects.WebGLRenderbuffer;
const Attachment = objects.Attachment;

pub const max_size = 16384;
pub const max_3d_size = 2048;

// == Textures ==

pub fn createTexture(s: *State) !*WebGLTexture {
    return s.factory.create(WebGLTexture{ ._owner = s });
}

pub fn deleteTexture(s: *State, texture: ?*WebGLTexture) void {
    const t = texture orelse return;
    if (!s.owns(t) or t._deleted) return;
    t._deleted = true;
    for (&s.units) |*u| {
        inline for (.{ "tex_2d", "cube", "tex_3d", "tex_2d_array" }) |name| {
            if (@field(u, name) == t) @field(u, name) = null;
        }
    }
    // Detached from the bound framebuffers.
    for ([_]?*WebGLFramebuffer{ s.draw_framebuffer, s.read_framebuffer }) |maybe| {
        const fb = maybe orelse continue;
        for (allAttachments(fb)) |a| {
            if (a.* == .texture and a.texture.tex == t) a.* = .none;
        }
    }
    for (&t._images) |*face| {
        for (face) |*img| img.deinit(s.gpa);
    }
}

pub fn isTexture(s: *State, texture: ?*WebGLTexture) bool {
    const t = texture orelse return false;
    return t._owner == s and !t._deleted and t._target != 0;
}

fn unitSlot(s: *State, target: u32) ?*?*WebGLTexture {
    const u = &s.units[s.active_texture];
    return switch (target) {
        gl.TEXTURE_2D => &u.tex_2d,
        gl.TEXTURE_CUBE_MAP => &u.cube,
        gl.TEXTURE_3D => if (s.isWebGL2()) &u.tex_3d else null,
        gl.TEXTURE_2D_ARRAY => if (s.isWebGL2()) &u.tex_2d_array else null,
        else => null,
    };
}

pub fn bindTexture(s: *State, target: u32, texture: ?*WebGLTexture) void {
    const slot = unitSlot(s, target) orelse return s.setError(gl.INVALID_ENUM);
    if (texture) |t| {
        if (!s.ownsAlive(t)) return;
        if (t._target != 0 and t._target != target) return s.setError(gl.INVALID_OPERATION);
        t._target = target;
    }
    slot.* = texture;
}

pub fn activeTexture(s: *State, unit: u32) void {
    if (unit < gl.TEXTURE0 or unit - gl.TEXTURE0 >= State.max_texture_units) return s.setError(gl.INVALID_ENUM);
    s.active_texture = unit - gl.TEXTURE0;
}

/// The texture bound for `target` on the active unit; a cube face target
/// resolves to the cube map (and its face index).
fn boundTexture(s: *State, target: u32) ?struct { tex: *WebGLTexture, face: u32 } {
    const base, const face = switch (target) {
        gl.TEXTURE_CUBE_MAP_POSITIVE_X...gl.TEXTURE_CUBE_MAP_NEGATIVE_Z => .{ gl.TEXTURE_CUBE_MAP, target - gl.TEXTURE_CUBE_MAP_POSITIVE_X },
        gl.TEXTURE_2D, gl.TEXTURE_3D, gl.TEXTURE_2D_ARRAY => .{ target, 0 },
        else => {
            s.setError(gl.INVALID_ENUM);
            return null;
        },
    };
    const slot = unitSlot(s, base) orelse {
        s.setError(gl.INVALID_ENUM);
        return null;
    };
    const t = slot.* orelse {
        s.setError(gl.INVALID_OPERATION);
        return null;
    };
    return .{ .tex = t, .face = face };
}

fn isWrap(v: u32) bool {
    return v == gl.REPEAT or v == gl.CLAMP_TO_EDGE or v == gl.MIRRORED_REPEAT;
}

pub const TexParam = union(enum) {
    int: i32,
    float: f32,

    fn int32(self: TexParam) i32 {
        return switch (self) {
            .int => |v| v,
            .float => |f| if (std.math.isNan(f)) 0 else @intFromFloat(std.math.clamp(f, -2147483648.0, 2147483520.0)),
        };
    }

    fn float32(self: TexParam) f32 {
        return switch (self) {
            .int => |v| @floatFromInt(v),
            .float => |f| f,
        };
    }
};

pub fn texParameter(s: *State, target: u32, pname: u32, param: TexParam) void {
    const slot = unitSlot(s, target) orelse return s.setError(gl.INVALID_ENUM);
    const t = slot.* orelse return s.setError(gl.INVALID_OPERATION);
    const iv = param.int32();
    if (setSampling(s, &t._sampling, pname, param)) return;
    if (s.isWebGL2()) switch (pname) {
        gl.TEXTURE_BASE_LEVEL => {
            if (iv < 0) return s.setError(gl.INVALID_VALUE);
            t._base_level = @intCast(iv);
            return;
        },
        gl.TEXTURE_MAX_LEVEL => {
            if (iv < 0) return s.setError(gl.INVALID_VALUE);
            t._max_level = @intCast(iv);
            return;
        },
        else => {},
    };
    s.setError(gl.INVALID_ENUM);
}

/// Sets what textures and samplers have in common. False: not such a
/// parameter.
fn setSampling(s: *State, sp: *objects.Sampling, pname: u32, param: TexParam) bool {
    const uv: u32 = @bitCast(param.int32());
    const fv = param.float32();
    var ok = true;
    switch (pname) {
        gl.TEXTURE_MAG_FILTER => {
            ok = uv == gl.NEAREST or uv == gl.LINEAR;
            if (ok) sp.mag_filter = uv;
        },
        gl.TEXTURE_MIN_FILTER => {
            ok = uv == gl.NEAREST or uv == gl.LINEAR or (uv >= gl.NEAREST_MIPMAP_NEAREST and uv <= gl.LINEAR_MIPMAP_LINEAR);
            if (ok) sp.min_filter = uv;
        },
        gl.TEXTURE_WRAP_S, gl.TEXTURE_WRAP_T => {
            ok = isWrap(uv);
            if (ok) if (pname == gl.TEXTURE_WRAP_S) {
                sp.wrap_s = uv;
            } else {
                sp.wrap_t = uv;
            };
        },
        gl.TEXTURE_MAX_ANISOTROPY_EXT => {
            if (!s.ext.texture_filter_anisotropic) return false;
            if (!(fv >= 1)) {
                s.setError(gl.INVALID_VALUE);
                return true;
            }
            sp.max_anisotropy = @min(fv, 16);
        },
        else => {
            if (!s.isWebGL2()) return false;
            switch (pname) {
                gl.TEXTURE_WRAP_R => {
                    ok = isWrap(uv);
                    if (ok) sp.wrap_r = uv;
                },
                gl.TEXTURE_MIN_LOD => sp.min_lod = fv,
                gl.TEXTURE_MAX_LOD => sp.max_lod = fv,
                gl.TEXTURE_COMPARE_MODE => {
                    ok = uv == gl.NONE or uv == gl.COMPARE_REF_TO_TEXTURE;
                    if (ok) sp.compare_mode = uv;
                },
                gl.TEXTURE_COMPARE_FUNC => {
                    ok = State.isCompareFunc(uv);
                    if (ok) sp.compare_func = uv;
                },
                else => return false,
            }
        },
    }
    if (!ok) s.setError(gl.INVALID_ENUM);
    return true;
}

pub const TexParameterValue = union(enum) { int: i64, float: f32, bool: bool };

pub fn getTexParameter(s: *State, target: u32, pname: u32) ?TexParameterValue {
    const slot = unitSlot(s, target) orelse {
        s.setError(gl.INVALID_ENUM);
        return null;
    };
    const t = slot.* orelse {
        s.setError(gl.INVALID_OPERATION);
        return null;
    };
    if (getSampling(s, &t._sampling, pname)) |v| return v;
    if (s.isWebGL2()) switch (pname) {
        gl.TEXTURE_BASE_LEVEL => return .{ .int = t._base_level },
        gl.TEXTURE_MAX_LEVEL => return .{ .int = t._max_level },
        gl.TEXTURE_IMMUTABLE_FORMAT => return .{ .bool = t._immutable },
        gl.TEXTURE_IMMUTABLE_LEVELS => return .{ .int = t._immutable_levels },
        else => {},
    };
    s.setError(gl.INVALID_ENUM);
    return null;
}

fn getSampling(s: *const State, sp: *const objects.Sampling, pname: u32) ?TexParameterValue {
    switch (pname) {
        gl.TEXTURE_MAG_FILTER => return .{ .int = sp.mag_filter },
        gl.TEXTURE_MIN_FILTER => return .{ .int = sp.min_filter },
        gl.TEXTURE_WRAP_S => return .{ .int = sp.wrap_s },
        gl.TEXTURE_WRAP_T => return .{ .int = sp.wrap_t },
        gl.TEXTURE_MAX_ANISOTROPY_EXT => return if (s.ext.texture_filter_anisotropic) .{ .float = sp.max_anisotropy } else null,
        else => {},
    }
    if (!s.isWebGL2()) return null;
    return switch (pname) {
        gl.TEXTURE_WRAP_R => .{ .int = sp.wrap_r },
        gl.TEXTURE_MIN_LOD => .{ .float = sp.min_lod },
        gl.TEXTURE_MAX_LOD => .{ .float = sp.max_lod },
        gl.TEXTURE_COMPARE_MODE => .{ .int = sp.compare_mode },
        gl.TEXTURE_COMPARE_FUNC => .{ .int = sp.compare_func },
        else => null,
    };
}

// == Samplers ==

pub fn deleteSampler(s: *State, sampler: ?*WebGLSampler) void {
    const sm = sampler orelse return;
    if (!s.owns(sm) or sm._deleted) return;
    sm._deleted = true;
    for (&s.samplers) |*unit| {
        if (unit.* == sm) unit.* = null;
    }
}

pub fn isSampler(s: *State, sampler: ?*WebGLSampler) bool {
    const sm = sampler orelse return false;
    return sm._owner == s and !sm._deleted;
}

pub fn bindSampler(s: *State, unit: u32, sampler: ?*WebGLSampler) void {
    if (sampler) |sm| if (!s.ownsAlive(sm)) return;
    if (unit >= State.max_texture_units) return s.setError(gl.INVALID_VALUE);
    s.samplers[unit] = sampler;
}

pub fn samplerParameter(s: *State, sampler: *WebGLSampler, pname: u32, param: TexParam) void {
    if (!s.ownsAlive(sampler)) return;
    if (!setSampling(s, &sampler._sampling, pname, param)) s.setError(gl.INVALID_ENUM);
}

pub fn getSamplerParameter(s: *State, sampler: *WebGLSampler, pname: u32) ?TexParameterValue {
    if (!s.ownsAlive(sampler)) return null;
    return getSampling(s, &sampler._sampling, pname) orelse {
        s.setError(gl.INVALID_ENUM);
        return null;
    };
}

/// Client pixels for an upload: null (zeros), or bytes with the view's GL
/// element type.
pub const Pixels = struct {
    bytes: ?[]const u8,
    view_type: u32,
    // Not unpack-parameter dependent (a DOM source decoded to tight RGBA8).
    tight: bool = false,
    // The bytes are premultiplied already: UNPACK_PREMULTIPLY_ALPHA_WEBGL
    // has nothing to do.
    premultiplied: bool = false,
    // A pixel unpack buffer's, which has no type.
    from_buffer: bool = false,
    // An ImageBitmap's: no unpack parameter applies.
    as_is: bool = false,

    fn unpack(self: Pixels, s: *const State) Image.Unpack {
        const p = s.pixel.unpack;
        if (self.as_is) return .{ .alignment = 1 };
        if (self.tight) return .{ .alignment = 1, .flip_y = p.flip_y, .premultiply = p.premultiply and !self.premultiplied };
        return p;
    }
};

/// The internal format of an upload, checked against format/type: WebGL 1
/// requires internalformat == format, WebGL 2 the ES 3 table of combinations.
fn uploadFormat(s: *State, internalformat: u32, format: u32, type_: u32) ?*const Image.Format {
    const valid_type = switch (type_) {
        gl.UNSIGNED_BYTE, gl.UNSIGNED_SHORT_5_6_5, gl.UNSIGNED_SHORT_4_4_4_4, gl.UNSIGNED_SHORT_5_5_5_1 => true,
        gl.FLOAT => s.isWebGL2() or s.ext.texture_float,
        gl.HALF_FLOAT_OES => !s.isWebGL2() and s.ext.texture_half_float,
        gl.UNSIGNED_SHORT, gl.UNSIGNED_INT => s.isWebGL2() or s.ext.depth_texture,
        gl.UNSIGNED_INT_24_8 => s.isWebGL2() or s.ext.depth_texture,
        gl.BYTE, gl.SHORT, gl.INT, gl.HALF_FLOAT, gl.UNSIGNED_INT_2_10_10_10_REV, gl.UNSIGNED_INT_10F_11F_11F_REV, gl.UNSIGNED_INT_5_9_9_9_REV, gl.FLOAT_32_UNSIGNED_INT_24_8_REV => s.isWebGL2(),
        else => false,
    };
    if (!valid_type) {
        s.setError(gl.INVALID_ENUM);
        return null;
    }
    const valid_format = switch (format) {
        gl.RGBA, gl.RGB, gl.LUMINANCE, gl.ALPHA, gl.LUMINANCE_ALPHA => true,
        gl.DEPTH_COMPONENT, gl.DEPTH_STENCIL => s.isWebGL2() or s.ext.depth_texture,
        gl.SRGB_EXT, gl.SRGB_ALPHA_EXT => !s.isWebGL2() and s.ext.srgb,
        gl.RED, gl.RG, gl.RED_INTEGER, gl.RG_INTEGER, gl.RGB_INTEGER, gl.RGBA_INTEGER => s.isWebGL2(),
        else => false,
    };
    if (!valid_format) {
        s.setError(gl.INVALID_ENUM);
        return null;
    }
    if (internalformat == format) {
        // Unsized: format/type decide.
        if (Image.unsized(format, type_)) |f| return f;
        s.setError(gl.INVALID_OPERATION);
        return null;
    }
    if (!s.isWebGL2()) {
        s.setError(gl.INVALID_OPERATION);
        return null;
    }
    const f = Image.find(internalformat) orelse {
        s.setError(gl.INVALID_VALUE);
        return null;
    };
    if (!sizedMatches(f, format, type_)) {
        s.setError(gl.INVALID_OPERATION);
        return null;
    }
    return f;
}

/// ES 3.0 table 3.2: the valid format/type pairs for a sized internal format.
fn sizedMatches(f: *const Image.Format, format: u32, type_: u32) bool {
    const base_format: u32 = switch (f.kind) {
        .sint, .uint => switch (f.base) {
            gl.RED => gl.RED_INTEGER,
            gl.RG => gl.RG_INTEGER,
            gl.RGB => gl.RGB_INTEGER,
            else => gl.RGBA_INTEGER,
        },
        .depth => if (f.stencil_bits > 0) gl.DEPTH_STENCIL else gl.DEPTH_COMPONENT,
        else => f.base,
    };
    if (format != base_format) return false;
    return switch (f.internal) {
        gl.RGBA8, gl.RGB8, gl.RG8, gl.R8, gl.SRGB8_ALPHA8, gl.SRGB8, gl.R8UI, gl.RG8UI, gl.RGB8UI, gl.RGBA8UI => type_ == gl.UNSIGNED_BYTE,
        gl.R8_SNORM, gl.RG8_SNORM, gl.RGB8_SNORM, gl.RGBA8_SNORM, gl.R8I, gl.RG8I, gl.RGB8I, gl.RGBA8I => type_ == gl.BYTE,
        gl.RGB565 => type_ == gl.UNSIGNED_BYTE or type_ == gl.UNSIGNED_SHORT_5_6_5,
        gl.RGBA4 => type_ == gl.UNSIGNED_BYTE or type_ == gl.UNSIGNED_SHORT_4_4_4_4,
        gl.RGB5_A1 => type_ == gl.UNSIGNED_BYTE or type_ == gl.UNSIGNED_SHORT_5_5_5_1 or type_ == gl.UNSIGNED_INT_2_10_10_10_REV,
        gl.RGB10_A2, gl.RGB10_A2UI => type_ == gl.UNSIGNED_INT_2_10_10_10_REV,
        gl.R16F, gl.RG16F, gl.RGB16F, gl.RGBA16F => type_ == gl.HALF_FLOAT or type_ == gl.FLOAT,
        gl.R32F, gl.RG32F, gl.RGB32F, gl.RGBA32F => type_ == gl.FLOAT,
        gl.R11F_G11F_B10F => type_ == gl.UNSIGNED_INT_10F_11F_11F_REV or type_ == gl.HALF_FLOAT or type_ == gl.FLOAT,
        gl.RGB9_E5 => type_ == gl.UNSIGNED_INT_5_9_9_9_REV or type_ == gl.HALF_FLOAT or type_ == gl.FLOAT,
        gl.R16UI, gl.RG16UI, gl.RGB16UI, gl.RGBA16UI => type_ == gl.UNSIGNED_SHORT,
        gl.R16I, gl.RG16I, gl.RGB16I, gl.RGBA16I => type_ == gl.SHORT,
        gl.R32UI, gl.RG32UI, gl.RGB32UI, gl.RGBA32UI => type_ == gl.UNSIGNED_INT,
        gl.R32I, gl.RG32I, gl.RGB32I, gl.RGBA32I => type_ == gl.INT,
        gl.DEPTH_COMPONENT16 => type_ == gl.UNSIGNED_SHORT or type_ == gl.UNSIGNED_INT,
        gl.DEPTH_COMPONENT24 => type_ == gl.UNSIGNED_INT,
        gl.DEPTH_COMPONENT32F => type_ == gl.FLOAT,
        gl.DEPTH24_STENCIL8 => type_ == gl.UNSIGNED_INT_24_8,
        gl.DEPTH32F_STENCIL8 => type_ == gl.FLOAT_32_UNSIGNED_INT_24_8_REV,
        gl.R16_EXT, gl.RG16_EXT, gl.RGBA16_EXT => type_ == gl.UNSIGNED_SHORT,
        else => false,
    };
}

fn checkPixels(s: *State, width: u32, height: u32, depth: u32, format: u32, type_: u32, pixels: Pixels) bool {
    const bytes = pixels.bytes orelse return true;
    if (pixels.tight) return true;
    if (!pixels.from_buffer and pixels.view_type != State.viewTypeFor(type_)) {
        // Uint8ClampedArray counts as Uint8Array.
        s.setError(gl.INVALID_OPERATION);
        return false;
    }
    const ps = Image.pixelSize(format, type_) orelse return false;
    if (Image.requiredBytes(width, height, depth, ps, s.pixel.unpack) > bytes.len) {
        s.setError(gl.INVALID_OPERATION);
        return false;
    }
    return true;
}

fn levelLimit(target: u32) u32 {
    return switch (target) {
        gl.TEXTURE_3D => 11,
        else => 14,
    };
}

/// texImage2D / texImage3D (depth > 1 or 3D targets).
pub fn texImage(s: *State, target: u32, level: i32, internalformat: u32, width: i32, height: i32, depth: i32, border: i32, format: u32, type_: u32, pixels: Pixels) !void {
    const is_3d = target == gl.TEXTURE_3D or target == gl.TEXTURE_2D_ARRAY;
    if (!is_3d and target != gl.TEXTURE_2D and !(target >= gl.TEXTURE_CUBE_MAP_POSITIVE_X and target <= gl.TEXTURE_CUBE_MAP_NEGATIVE_Z)) return s.setError(gl.INVALID_ENUM);
    const bound = boundTexture(s, target) orelse return;
    const t = bound.tex;
    if (level < 0 or level > levelLimit(target)) return s.setError(gl.INVALID_VALUE);
    if (width < 0 or height < 0 or depth < 0) return s.setError(gl.INVALID_VALUE);
    const lvl: u32 = @intCast(level);
    const max: i32 = if (target == gl.TEXTURE_3D) max_3d_size else max_size;
    const limit = max >> @intCast(lvl);
    const max_depth: i32 = if (is_3d) max_3d_size else 1;
    if (width > limit or height > limit or depth > max_depth) return s.setError(gl.INVALID_VALUE);
    if (t._target == gl.TEXTURE_CUBE_MAP and width != height) return s.setError(gl.INVALID_VALUE);
    if (border != 0) return s.setError(gl.INVALID_VALUE);
    const f = uploadFormat(s, internalformat, format, type_) orelse return;
    if (f.kind == .depth and (t._target == gl.TEXTURE_3D or (!s.isWebGL2() and (lvl != 0 or pixels.bytes != null)))) return s.setError(gl.INVALID_OPERATION);
    if (t._immutable) return s.setError(gl.INVALID_OPERATION);
    const w: u32 = @intCast(width);
    const h: u32 = @intCast(height);
    const d: u32 = @intCast(depth);
    if (!checkPixels(s, w, h, d, format, type_, pixels)) return;

    const img = &t._images[bound.face][lvl];
    img.deinit(s.gpa);
    img.* = try Image.init(s.gpa, f, w, h, d);
    if (pixels.bytes) |bytes| {
        const unpack = pixels.unpack(s);
        // DOM sources are tight RGBA8.
        if (pixels.tight) img.upload(0, 0, 0, w, h, d, gl.RGBA, gl.UNSIGNED_BYTE, bytes, unpack) else img.upload(0, 0, 0, w, h, d, format, type_, bytes, unpack);
    }
}

pub fn texSubImage(s: *State, target: u32, level: i32, xoffset: i32, yoffset: i32, zoffset: i32, width: i32, height: i32, depth: i32, format: u32, type_: u32, pixels: Pixels) void {
    const bound = boundTexture(s, target) orelse return;
    const t = bound.tex;
    if (level < 0 or level > levelLimit(target)) return s.setError(gl.INVALID_VALUE);
    if (xoffset < 0 or yoffset < 0 or zoffset < 0 or width < 0 or height < 0 or depth < 0) return s.setError(gl.INVALID_VALUE);
    const img = &t._images[bound.face][@intCast(level)];
    if (img.data.len == 0 and img.isEmpty() and (width > 0 or height > 0)) return s.setError(gl.INVALID_OPERATION);
    if (@as(i64, xoffset) + width > img.width or @as(i64, yoffset) + height > img.height or @as(i64, zoffset) + depth > img.depth) return s.setError(gl.INVALID_VALUE);
    // format/type must suit the level's format.
    const f = img.format;
    const compatible = if (Image.unsized(format, type_)) |u|
        u == f or (u.base == f.base and u.kind == f.kind) or sizedMatches(f, format, type_)
    else
        sizedMatches(f, format, type_);
    if (Image.pixelSize(format, type_) == null) return s.setError(gl.INVALID_ENUM);
    if (!compatible) return s.setError(gl.INVALID_OPERATION);
    const w: u32 = @intCast(width);
    const h: u32 = @intCast(height);
    const d: u32 = @intCast(depth);
    if (pixels.bytes == null) {
        if (!pixels.tight) return s.setError(gl.INVALID_VALUE);
        return;
    }
    if (!checkPixels(s, w, h, d, format, type_, pixels)) return;
    const unpack = pixels.unpack(s);
    const src_format: u32 = if (pixels.tight) gl.RGBA else format;
    const src_type: u32 = if (pixels.tight) gl.UNSIGNED_BYTE else type_;
    img.upload(@intCast(xoffset), @intCast(yoffset), @intCast(zoffset), w, h, d, src_format, src_type, pixels.bytes.?, unpack);
}

pub fn texStorage(s: *State, target: u32, levels: i32, internalformat: u32, width: i32, height: i32, depth: i32) !void {
    const slot = unitSlot(s, target) orelse return s.setError(gl.INVALID_ENUM);
    const t = slot.* orelse return s.setError(gl.INVALID_OPERATION);
    if (levels < 1 or width < 1 or height < 1 or depth < 1) return s.setError(gl.INVALID_VALUE);
    if (t._immutable) return s.setError(gl.INVALID_OPERATION);
    const f = Image.find(internalformat) orelse return s.setError(gl.INVALID_ENUM);
    if (f.internal == gl.LUMINANCE or f.internal == gl.ALPHA or f.internal == gl.LUMINANCE_ALPHA) return s.setError(gl.INVALID_ENUM);
    const max_levels = std.math.log2_int(u32, @intCast(@max(width, height, if (target == gl.TEXTURE_3D) depth else 1))) + 1;
    if (levels > max_levels) return s.setError(gl.INVALID_OPERATION);
    if (target == gl.TEXTURE_CUBE_MAP and width != height) return s.setError(gl.INVALID_VALUE);
    const faces: u32 = if (target == gl.TEXTURE_CUBE_MAP) 6 else 1;
    for (0..faces) |face| {
        var w: u32 = @intCast(width);
        var h: u32 = @intCast(height);
        var d: u32 = @intCast(depth);
        for (0..@intCast(levels)) |lvl| {
            const img = &t._images[face][lvl];
            img.deinit(s.gpa);
            img.* = try Image.init(s.gpa, f, w, h, d);
            w = @max(1, w / 2);
            h = @max(1, h / 2);
            if (target == gl.TEXTURE_3D) d = @max(1, d / 2);
        }
    }
    t._immutable = true;
    t._immutable_levels = @intCast(levels);
}

fn isPowerOfTwo(v: u32) bool {
    return v != 0 and (v & (v - 1)) == 0;
}

pub fn generateMipmap(s: *State, target: u32) !void {
    const slot = unitSlot(s, target) orelse return s.setError(gl.INVALID_ENUM);
    const t = slot.* orelse return s.setError(gl.INVALID_OPERATION);
    const faces: u32 = if (target == gl.TEXTURE_CUBE_MAP) 6 else 1;
    const base_level = @min(t._base_level, objects.max_levels - 1);
    const base = &t._images[0][base_level];
    if (base.isEmpty()) return s.setError(gl.INVALID_OPERATION);
    if (!s.isWebGL2() and (!isPowerOfTwo(base.width) or !isPowerOfTwo(base.height))) return s.setError(gl.INVALID_OPERATION);
    if (base.format.isInteger() or base.format.kind == .depth or !isFilterable(s, base.format)) return s.setError(gl.INVALID_OPERATION);
    for (0..faces) |face| {
        var lvl: u32 = base_level;
        while (lvl + 1 < objects.max_levels) : (lvl += 1) {
            const src = &t._images[face][lvl];
            if (src.width == 1 and src.height == 1 and src.depth == 1) break;
            const w = @max(1, src.width / 2);
            const h = @max(1, src.height / 2);
            const d = if (target == gl.TEXTURE_3D) @max(1, src.depth / 2) else src.depth;
            const dst = &t._images[face][lvl + 1];
            if (t._immutable and dst.isEmpty()) break;
            if (!t._immutable) {
                dst.deinit(s.gpa);
                dst.* = try Image.init(s.gpa, src.format, w, h, d);
            }
            downsample(src, dst);
        }
    }
}

fn downsample(src: *const Image, dst: *Image) void {
    for (0..dst.depth) |z| {
        for (0..dst.height) |y| {
            for (0..dst.width) |x| {
                const sz = if (dst.depth == src.depth) z else z * 2;
                const di = dst.index(@intCast(x), @intCast(y), @intCast(z));
                if (src.format.kind == .unorm8 and !src.format.srgb and src.format.bits[0] == 8) {
                    // Chrome truncates the average of 8-bit texels.
                    var sum: [4]u32 = @splat(0);
                    var count: u32 = 0;
                    for (0..2) |dy| for (0..2) |dx| {
                        const sx = @min(x * 2 + dx, src.width - 1);
                        const sy = @min(y * 2 + dy, src.height - 1);
                        const si = src.index(@intCast(sx), @intCast(sy), @intCast(sz));
                        for (0..4) |ch| sum[ch] += src.data[si * 4 + ch];
                        count += 1;
                    };
                    for (0..4) |ch| dst.data[di * 4 + ch] = @intCast(sum[ch] / count);
                    continue;
                }
                var acc: [4]f32 = .{ 0, 0, 0, 0 };
                var n: f32 = 0;
                for (0..2) |dy| for (0..2) |dx| {
                    const sx = @min(x * 2 + dx, src.width - 1);
                    const sy = @min(y * 2 + dy, src.height - 1);
                    const c = src.loadColorRaw(src.index(@intCast(sx), @intCast(sy), @intCast(sz)));
                    for (0..4) |ch| acc[ch] += c[ch];
                    n += 1;
                };
                for (&acc) |*a| a.* /= n;
                dst.storeColorRaw(di, acc);
            }
        }
    }
}

pub fn isFilterable(s: *const State, f: *const Image.Format) bool {
    return switch (f.filterable) {
        .always => true,
        .never => false,
        .float_linear => s.ext.texture_float_linear,
        .half_float_linear => s.isWebGL2() or s.ext.texture_half_float_linear,
        .color_buffer_float, .color_buffer_half_float => true,
    };
}

pub fn isRenderable(s: *const State, f: *const Image.Format) bool {
    return switch (f.renderable) {
        .always => true,
        .never => false,
        .color_buffer_float => s.ext.color_buffer_float or (!s.isWebGL2() and s.ext.texture_float),
        .color_buffer_half_float => s.ext.color_buffer_float or s.ext.color_buffer_half_float or (!s.isWebGL2() and s.ext.texture_half_float),
        .float_linear, .half_float_linear => true,
    };
}

/// copyTexImage2D / copyTexSubImage2D: from the read framebuffer.
pub fn copyTexImage(s: *State, target: u32, level: i32, internalformat: ?u32, dx: i32, dy: i32, dz: i32, x: i32, y: i32, width: i32, height: i32) !void {
    const bound = boundTexture(s, target) orelse return;
    const t = bound.tex;
    if (level < 0 or level > levelLimit(target) or width < 0 or height < 0) return s.setError(gl.INVALID_VALUE);
    const src_target = s.readTarget() orelse return;
    if (src_target.samples > 1) return s.setError(gl.INVALID_OPERATION);
    const read = src_target.colors[0] orelse return s.setError(gl.INVALID_OPERATION);
    const img = &t._images[bound.face][@intCast(level)];
    if (internalformat) |ifmt| {
        if (t._immutable) return s.setError(gl.INVALID_OPERATION);
        const f = Image.find(switch (ifmt) {
            gl.RGBA => gl.RGBA8,
            gl.RGB => gl.RGB8,
            gl.LUMINANCE, gl.ALPHA, gl.LUMINANCE_ALPHA => ifmt,
            else => ifmt,
        }) orelse return s.setError(gl.INVALID_ENUM);
        if (f.kind == .depth) return s.setError(gl.INVALID_OPERATION);
        img.deinit(s.gpa);
        img.* = try Image.init(s.gpa, f, @intCast(width), @intCast(height), 1);
    } else {
        if (dx < 0 or dy < 0 or dz < 0 or dz >= @max(img.depth, 1) or @as(i64, dx) + width > img.width or @as(i64, dy) + height > img.height) return s.setError(gl.INVALID_VALUE);
    }
    var row: i32 = 0;
    while (row < height) : (row += 1) {
        var col: i32 = 0;
        while (col < width) : (col += 1) {
            const sx = x + col;
            const sy = y + row;
            const di = img.index(@intCast(dx + col), @intCast(dy + row), @intCast(dz));
            if (sx < 0 or sy < 0 or sx >= src_target.width or sy >= src_target.height) continue;
            const c = read.image.loadColorRaw(read.offset() + @as(usize, @intCast(sy)) * read.image.width + @as(usize, @intCast(sx)));
            img.storeColorRaw(di, c);
        }
    }
}

// == Renderbuffers ==

pub fn createRenderbuffer(s: *State) !*WebGLRenderbuffer {
    return s.factory.create(WebGLRenderbuffer{ ._owner = s });
}

pub fn deleteRenderbuffer(s: *State, renderbuffer: ?*WebGLRenderbuffer) void {
    const r = renderbuffer orelse return;
    if (!s.owns(r) or r._deleted) return;
    r._deleted = true;
    if (s.renderbuffer == r) s.renderbuffer = null;
    for ([_]?*WebGLFramebuffer{ s.draw_framebuffer, s.read_framebuffer }) |maybe| {
        const fb = maybe orelse continue;
        for (allAttachments(fb)) |a| {
            if (a.* == .renderbuffer and a.renderbuffer == r) a.* = .none;
        }
    }
    r._image.deinit(s.gpa);
}

pub fn isRenderbuffer(s: *State, renderbuffer: ?*WebGLRenderbuffer) bool {
    const r = renderbuffer orelse return false;
    return r._owner == s and !r._deleted and r._bound;
}

pub fn bindRenderbuffer(s: *State, target: u32, renderbuffer: ?*WebGLRenderbuffer) void {
    if (target != gl.RENDERBUFFER) return s.setError(gl.INVALID_ENUM);
    if (renderbuffer) |r| {
        if (!s.ownsAlive(r)) return;
        r._bound = true;
    }
    s.renderbuffer = renderbuffer;
}

/// The formats renderbufferStorage accepts, as Chrome does.
fn renderbufferFormat(s: *State, internalformat: u32) ?*const Image.Format {
    if (!s.isWebGL2()) {
        const internal: u32 = switch (internalformat) {
            gl.RGBA4, gl.RGB565, gl.RGB5_A1, gl.DEPTH_COMPONENT16, gl.STENCIL_INDEX8 => internalformat,
            gl.DEPTH_STENCIL => gl.DEPTH24_STENCIL8,
            gl.SRGB8_ALPHA8 => if (s.ext.srgb) internalformat else return null,
            gl.RGBA32F => if (s.ext.color_buffer_float) internalformat else return null,
            gl.RGBA16F, gl.RGB16F => if (s.ext.color_buffer_half_float) internalformat else return null,
            else => return null,
        };
        return Image.find(internal);
    }
    const f = Image.find(internalformat) orelse return null;
    switch (f.internal) {
        gl.LUMINANCE, gl.ALPHA, gl.LUMINANCE_ALPHA, gl.SRGB8 => return null,
        // Chrome allows RGB8 renderbuffers.
        gl.RGB8 => return f,
        else => {},
    }
    if (f.renderable == .never) return null;
    if (!isRenderable(s, f)) return null;
    return f;
}

pub fn renderbufferStorage(s: *State, target: u32, samples: i32, internalformat: u32, width: i32, height: i32) !void {
    if (target != gl.RENDERBUFFER) return s.setError(gl.INVALID_ENUM);
    const r = s.renderbuffer orelse return s.setError(gl.INVALID_OPERATION);
    const f = renderbufferFormat(s, internalformat) orelse return s.setError(gl.INVALID_ENUM);
    if (width < 0 or height < 0 or samples < 0) return s.setError(gl.INVALID_VALUE);
    if (width > max_size or height > max_size) return s.setError(gl.INVALID_VALUE);
    if (samples > 0 and f.isInteger()) return s.setError(gl.INVALID_OPERATION);
    const granted = multisample.granted(@intCast(samples)) orelse return s.setError(gl.INVALID_OPERATION);
    r._image.deinit(s.gpa);
    r._image = try Image.init(s.gpa, f, @intCast(width), @intCast(height), @max(granted, 1));
    if (f.kind == .depth) s.fillDepthStencil(&r._image, 0, 0);
    r._internal_format = if (!s.isWebGL2() and internalformat == gl.DEPTH_STENCIL) gl.DEPTH_STENCIL else f.internal;
    r._samples = granted;
}

pub fn getRenderbufferParameter(s: *State, target: u32, pname: u32) ?i64 {
    if (target != gl.RENDERBUFFER) {
        s.setError(gl.INVALID_ENUM);
        return null;
    }
    const r = s.renderbuffer orelse {
        s.setError(gl.INVALID_OPERATION);
        return null;
    };
    const f = r._image.format;
    return switch (pname) {
        gl.RENDERBUFFER_WIDTH => r._image.width,
        gl.RENDERBUFFER_HEIGHT => r._image.height,
        gl.RENDERBUFFER_INTERNAL_FORMAT => r._internal_format,
        gl.RENDERBUFFER_RED_SIZE => f.bits[0],
        gl.RENDERBUFFER_GREEN_SIZE => f.bits[1],
        gl.RENDERBUFFER_BLUE_SIZE => f.bits[2],
        gl.RENDERBUFFER_ALPHA_SIZE => f.bits[3],
        gl.RENDERBUFFER_DEPTH_SIZE => f.depth_bits,
        gl.RENDERBUFFER_STENCIL_SIZE => f.stencil_bits,
        gl.RENDERBUFFER_SAMPLES => if (s.isWebGL2()) r._samples else {
            s.setError(gl.INVALID_ENUM);
            return null;
        },
        else => {
            s.setError(gl.INVALID_ENUM);
            return null;
        },
    };
}

/// getInternalformatParameter(RENDERBUFFER, format, SAMPLES): null for a
/// format that isn't renderable (INVALID_ENUM), none for integer formats.
pub fn internalformatSamples(s: *State, target: u32, internalformat: u32, pname: u32) ?[]const i32 {
    if (target != gl.RENDERBUFFER) {
        s.setError(gl.INVALID_ENUM);
        return null;
    }
    if (pname != gl.SAMPLES) {
        s.setError(gl.INVALID_ENUM);
        return null;
    }
    const f = renderbufferFormat(s, internalformat) orelse {
        s.setError(gl.INVALID_ENUM);
        return null;
    };
    if (f.isInteger()) return &.{};
    return limits.current.samples;
}

// == Framebuffers ==

pub fn createFramebuffer(s: *State) !*WebGLFramebuffer {
    return s.factory.create(WebGLFramebuffer{ ._owner = s });
}

pub fn deleteFramebuffer(s: *State, framebuffer: ?*WebGLFramebuffer) void {
    const fb = framebuffer orelse return;
    if (!s.owns(fb) or fb._deleted) return;
    fb._deleted = true;
    if (s.draw_framebuffer == fb) s.draw_framebuffer = null;
    if (s.read_framebuffer == fb) s.read_framebuffer = null;
}

pub fn isFramebuffer(s: *State, framebuffer: ?*WebGLFramebuffer) bool {
    const fb = framebuffer orelse return false;
    return fb._owner == s and !fb._deleted and fb._bound;
}

pub fn bindFramebuffer(s: *State, target: u32, framebuffer: ?*WebGLFramebuffer) void {
    const draw, const read = switch (target) {
        gl.FRAMEBUFFER => .{ true, true },
        gl.DRAW_FRAMEBUFFER => if (s.isWebGL2()) .{ true, false } else return s.setError(gl.INVALID_ENUM),
        gl.READ_FRAMEBUFFER => if (s.isWebGL2()) .{ false, true } else return s.setError(gl.INVALID_ENUM),
        else => return s.setError(gl.INVALID_ENUM),
    };
    if (framebuffer) |fb| {
        if (!s.ownsAlive(fb)) return;
        fb._bound = true;
    }
    if (draw) s.draw_framebuffer = framebuffer;
    if (read) s.read_framebuffer = framebuffer;
}

fn targetFramebuffer(s: *State, target: u32) ?*WebGLFramebuffer {
    const fb = switch (target) {
        gl.FRAMEBUFFER, gl.DRAW_FRAMEBUFFER => if (target == gl.FRAMEBUFFER or s.isWebGL2()) s.draw_framebuffer else {
            s.setError(gl.INVALID_ENUM);
            return null;
        },
        gl.READ_FRAMEBUFFER => if (s.isWebGL2()) s.read_framebuffer else {
            s.setError(gl.INVALID_ENUM);
            return null;
        },
        else => {
            s.setError(gl.INVALID_ENUM);
            return null;
        },
    };
    return fb orelse {
        s.setError(gl.INVALID_OPERATION);
        return null;
    };
}

/// Where an attachment enum points: one or (DEPTH_STENCIL_ATTACHMENT in
/// WebGL 2) two attachment slots.
fn slots(s: *State, fb: *WebGLFramebuffer, attachment: u32, buf: *[2]*Attachment) ?[]*Attachment {
    const max_color: u32 = if (s.isWebGL2() or s.ext.draw_buffers) objects.max_color_attachments else 1;
    if (attachment >= gl.COLOR_ATTACHMENT0 and attachment < gl.COLOR_ATTACHMENT0 + max_color) {
        buf[0] = &fb._color[attachment - gl.COLOR_ATTACHMENT0];
        return buf[0..1];
    }
    switch (attachment) {
        gl.DEPTH_ATTACHMENT => buf[0] = &fb._depth,
        gl.STENCIL_ATTACHMENT => buf[0] = &fb._stencil,
        gl.DEPTH_STENCIL_ATTACHMENT => {
            if (!s.isWebGL2()) {
                buf[0] = &fb._depth_stencil;
                return buf[0..1];
            }
            buf[0] = &fb._depth;
            buf[1] = &fb._stencil;
            return buf[0..2];
        },
        else => return null,
    }
    return buf[0..1];
}

pub fn framebufferRenderbuffer(s: *State, target: u32, attachment: u32, rb_target: u32, renderbuffer: ?*WebGLRenderbuffer) void {
    const fb = targetFramebuffer(s, target) orelse return;
    if (rb_target != gl.RENDERBUFFER) return s.setError(gl.INVALID_ENUM);
    var buf: [2]*Attachment = undefined;
    const points = slots(s, fb, attachment, &buf) orelse return s.setError(gl.INVALID_ENUM);
    if (renderbuffer) |r| {
        if (!s.ownsAlive(r)) return;
    }
    for (points) |p| p.* = if (renderbuffer) |r| .{ .renderbuffer = r } else .none;
}

pub fn framebufferTexture(s: *State, target: u32, attachment: u32, tex_target: u32, texture: ?*WebGLTexture, level: i32, layer: i32) void {
    const fb = targetFramebuffer(s, target) orelse return;
    var buf: [2]*Attachment = undefined;
    const points = slots(s, fb, attachment, &buf) orelse return s.setError(gl.INVALID_ENUM);
    const t = texture orelse {
        for (points) |p| p.* = .none;
        return;
    };
    if (!s.ownsAlive(t)) return;
    const face: u32 = switch (tex_target) {
        gl.TEXTURE_2D => if (t._target == gl.TEXTURE_2D) 0 else return s.setError(gl.INVALID_OPERATION),
        gl.TEXTURE_CUBE_MAP_POSITIVE_X...gl.TEXTURE_CUBE_MAP_NEGATIVE_Z => if (t._target == gl.TEXTURE_CUBE_MAP) tex_target - gl.TEXTURE_CUBE_MAP_POSITIVE_X else return s.setError(gl.INVALID_OPERATION),
        // framebufferTextureLayer
        0 => if (t._target == gl.TEXTURE_3D or t._target == gl.TEXTURE_2D_ARRAY) 0 else return s.setError(gl.INVALID_OPERATION),
        else => return s.setError(gl.INVALID_ENUM),
    };
    if (level < 0 or level > levelLimit(t._target) or (!s.isWebGL2() and level != 0)) return s.setError(gl.INVALID_VALUE);
    if (layer < 0) return s.setError(gl.INVALID_VALUE);
    for (points) |p| p.* = .{ .texture = .{ .tex = t, .level = @intCast(level), .face = face, .layer = @intCast(layer) } };
}

fn attachmentImage(a: Attachment) ?State.Target.Layer {
    return switch (a) {
        .none => null,
        .renderbuffer => |r| if (r._deleted) null else .{ .image = &r._image, .samples = @max(r._samples, 1) },
        .texture => |t| if (t.tex._deleted) null else .{ .image = &t.tex._images[t.face][t.level], .layer = t.layer },
    };
}

pub fn allAttachments(fb: *WebGLFramebuffer) [objects.max_color_attachments + 3]*Attachment {
    var out: [objects.max_color_attachments + 3]*Attachment = undefined;
    for (0..objects.max_color_attachments) |i| out[i] = &fb._color[i];
    out[objects.max_color_attachments] = &fb._depth;
    out[objects.max_color_attachments + 1] = &fb._stencil;
    out[objects.max_color_attachments + 2] = &fb._depth_stencil;
    return out;
}

pub fn framebufferStatus(s: *State, fb: *WebGLFramebuffer) u32 {
    var any = false;
    var width: ?u32 = null;
    var height: u32 = 0;
    var dims_mismatch = false;
    var samples: ?u32 = null;
    for (allAttachments(fb), 0..) |a, i| {
        if (a.* == .none) continue;
        const layer = attachmentImage(a.*) orelse return gl.FRAMEBUFFER_INCOMPLETE_ATTACHMENT;
        const img = layer.image;
        if (img.isEmpty()) return gl.FRAMEBUFFER_INCOMPLETE_ATTACHMENT;
        if (layer.layer >= img.depth) return gl.FRAMEBUFFER_INCOMPLETE_ATTACHMENT;
        const f = img.format;
        if (i < objects.max_color_attachments) {
            if (!f.hasColor() or !isRenderable(s, f) or f.renderable == .never) {
                // Chrome renders to RGB8 renderbuffers and WebGL 1 RGB textures.
                if (!(f.hasColor() and (f.internal == gl.RGB8 or f.internal == gl.RGB565))) return gl.FRAMEBUFFER_INCOMPLETE_ATTACHMENT;
            }
        } else if (i == objects.max_color_attachments) {
            if (f.kind != .depth or f.depth_bits == 0) return gl.FRAMEBUFFER_INCOMPLETE_ATTACHMENT;
        } else if (i == objects.max_color_attachments + 1) {
            if (f.kind != .depth or f.stencil_bits == 0) return gl.FRAMEBUFFER_INCOMPLETE_ATTACHMENT;
        } else {
            if (f.kind != .depth or f.stencil_bits == 0 or f.depth_bits == 0) return gl.FRAMEBUFFER_INCOMPLETE_ATTACHMENT;
        }
        if (samples) |n| {
            if (n != layer.samples) return gl.FRAMEBUFFER_INCOMPLETE_MULTISAMPLE;
        } else samples = layer.samples;
        if (width) |w| {
            if (w != img.width or height != img.height) dims_mismatch = true;
        } else {
            width = img.width;
            height = img.height;
        }
        any = true;
    }
    if (!any) return gl.FRAMEBUFFER_INCOMPLETE_MISSING_ATTACHMENT;
    if (dims_mismatch and !s.isWebGL2()) return gl.FRAMEBUFFER_INCOMPLETE_DIMENSIONS;
    // WebGL 1: depth, stencil and depth_stencil are mutually exclusive.
    if (!s.isWebGL2()) {
        const n = @as(u8, @intFromBool(fb._depth != .none)) + @intFromBool(fb._stencil != .none) + @intFromBool(fb._depth_stencil != .none);
        if (n > 1) return gl.FRAMEBUFFER_UNSUPPORTED;
    } else if (fb._depth != .none and fb._stencil != .none) {
        // Separate depth and stencil images are unsupported.
        const d = attachmentImage(fb._depth).?.image;
        const st = attachmentImage(fb._stencil).?.image;
        if (d != st) return gl.FRAMEBUFFER_UNSUPPORTED;
    }
    return gl.FRAMEBUFFER_COMPLETE;
}

pub fn checkFramebufferStatus(s: *State, target: u32) u32 {
    const fb = switch (target) {
        gl.FRAMEBUFFER => s.draw_framebuffer,
        gl.DRAW_FRAMEBUFFER => if (s.isWebGL2()) s.draw_framebuffer else {
            s.setError(gl.INVALID_ENUM);
            return 0;
        },
        gl.READ_FRAMEBUFFER => if (s.isWebGL2()) s.read_framebuffer else {
            s.setError(gl.INVALID_ENUM);
            return 0;
        },
        else => {
            s.setError(gl.INVALID_ENUM);
            return 0;
        },
    };
    const f = fb orelse return gl.FRAMEBUFFER_COMPLETE;
    return framebufferStatus(s, f);
}

pub const Use = enum { draw, read };

/// A complete framebuffer object's images: color attachments by draw buffer
/// (for drawing) or the read buffer's (for reading, in slot 0).
pub fn framebufferTarget(s: *State, fb: *WebGLFramebuffer, use: Use) State.Target {
    _ = s;
    var t: State.Target = .{ .width = std.math.maxInt(u32), .height = std.math.maxInt(u32) };
    for (allAttachments(fb)) |a| {
        const layer = attachmentImage(a.*) orelse continue;
        t.width = @min(t.width, layer.image.width);
        t.height = @min(t.height, layer.image.height);
        t.samples = layer.samples;
    }
    switch (use) {
        .draw => for (fb._draw_buffers, 0..) |db, i| {
            if (db == gl.NONE) continue;
            t.colors[i] = attachmentImage(fb._color[db - gl.COLOR_ATTACHMENT0]);
        },
        .read => if (fb._read_buffer != gl.NONE) {
            t.colors[0] = attachmentImage(fb._color[fb._read_buffer - gl.COLOR_ATTACHMENT0]);
        },
    }
    const ds = if (fb._depth_stencil != .none) fb._depth_stencil else .none;
    t.depth = attachmentImage(if (fb._depth != .none) fb._depth else ds);
    t.stencil = attachmentImage(if (fb._stencil != .none) fb._stencil else ds);
    return t;
}

pub const AttachmentParameter = union(enum) {
    int: i64,
    texture: *WebGLTexture,
    renderbuffer: *WebGLRenderbuffer,
};

pub fn getFramebufferAttachmentParameter(s: *State, target: u32, attachment: u32, pname: u32) ?AttachmentParameter {
    const fb = switch (target) {
        gl.FRAMEBUFFER, gl.DRAW_FRAMEBUFFER => s.draw_framebuffer,
        gl.READ_FRAMEBUFFER => s.read_framebuffer,
        else => {
            s.setError(gl.INVALID_ENUM);
            return null;
        },
    } orelse {
        s.setError(gl.INVALID_OPERATION);
        return null;
    };
    var buf: [2]*Attachment = undefined;
    const points = slots(s, fb, attachment, &buf) orelse {
        s.setError(gl.INVALID_ENUM);
        return null;
    };
    const a = points[0].*;
    switch (pname) {
        gl.FRAMEBUFFER_ATTACHMENT_OBJECT_TYPE => return .{ .int = switch (a) {
            .none => gl.NONE,
            .texture => gl.TEXTURE,
            .renderbuffer => gl.RENDERBUFFER,
        } },
        gl.FRAMEBUFFER_ATTACHMENT_OBJECT_NAME => return switch (a) {
            .none => null,
            .texture => |t| .{ .texture = t.tex },
            .renderbuffer => |r| .{ .renderbuffer = r },
        },
        else => {},
    }
    if (a == .none) {
        s.setError(gl.INVALID_ENUM);
        return null;
    }
    const layer = attachmentImage(a) orelse return null;
    const f = layer.image.format;
    return switch (pname) {
        gl.FRAMEBUFFER_ATTACHMENT_TEXTURE_LEVEL => if (a == .texture) .{ .int = a.texture.level } else null,
        gl.FRAMEBUFFER_ATTACHMENT_TEXTURE_CUBE_MAP_FACE => if (a == .texture) .{ .int = if (a.texture.tex._target == gl.TEXTURE_CUBE_MAP) gl.TEXTURE_CUBE_MAP_POSITIVE_X + a.texture.face else 0 } else null,
        gl.FRAMEBUFFER_ATTACHMENT_TEXTURE_LAYER => if (a == .texture) .{ .int = a.texture.layer } else null,
        gl.FRAMEBUFFER_ATTACHMENT_RED_SIZE => .{ .int = f.bits[0] },
        gl.FRAMEBUFFER_ATTACHMENT_GREEN_SIZE => .{ .int = f.bits[1] },
        gl.FRAMEBUFFER_ATTACHMENT_BLUE_SIZE => .{ .int = f.bits[2] },
        gl.FRAMEBUFFER_ATTACHMENT_ALPHA_SIZE => .{ .int = f.bits[3] },
        gl.FRAMEBUFFER_ATTACHMENT_DEPTH_SIZE => .{ .int = f.depth_bits },
        gl.FRAMEBUFFER_ATTACHMENT_STENCIL_SIZE => .{ .int = f.stencil_bits },
        gl.FRAMEBUFFER_ATTACHMENT_COMPONENT_TYPE => .{ .int = switch (f.kind) {
            .unorm8 => gl.UNSIGNED_NORMALIZED,
            .float => if (f.quant[0] == .unorm10 or f.quant[0] == .unorm16) gl.UNSIGNED_NORMALIZED else gl.FLOAT,
            .sint => gl.INT,
            .uint => gl.UNSIGNED_INT,
            .depth => if (f.depth_bits == 32) gl.FLOAT else gl.UNSIGNED_NORMALIZED,
        } },
        gl.FRAMEBUFFER_ATTACHMENT_COLOR_ENCODING => .{ .int = if (f.srgb) gl.SRGB_COLORSPACE else gl.LINEAR_COLORSPACE },
        else => {
            s.setError(gl.INVALID_ENUM);
            return null;
        },
    };
}

pub fn drawBuffers(s: *State, buffers: []const u32) void {
    const max: usize = if (s.isWebGL2() or s.ext.draw_buffers) objects.max_color_attachments else 1;
    if (buffers.len > max) return s.setError(gl.INVALID_VALUE);
    const fb = s.draw_framebuffer orelse {
        if (buffers.len != 1 or (buffers[0] != gl.BACK and buffers[0] != gl.NONE)) return s.setError(gl.INVALID_OPERATION);
        s.default_draw_buffer = buffers[0];
        return;
    };
    for (buffers, 0..) |b, i| {
        if (b != gl.NONE and b != gl.COLOR_ATTACHMENT0 + i) return s.setError(if (b == gl.BACK or (b >= gl.COLOR_ATTACHMENT0 and b < gl.COLOR_ATTACHMENT0 + max)) gl.INVALID_OPERATION else gl.INVALID_ENUM);
    }
    for (0..objects.max_color_attachments) |i| fb._draw_buffers[i] = if (i < buffers.len) buffers[i] else gl.NONE;
}

pub fn readBuffer(s: *State, src: u32) void {
    const fb = s.read_framebuffer orelse {
        if (src != gl.BACK and src != gl.NONE) return s.setError(gl.INVALID_OPERATION);
        s.default_read_buffer = src;
        return;
    };
    if (src != gl.NONE and (src < gl.COLOR_ATTACHMENT0 or src >= gl.COLOR_ATTACHMENT0 + objects.max_color_attachments)) return s.setError(if (src == gl.BACK) gl.INVALID_OPERATION else gl.INVALID_ENUM);
    fb._read_buffer = src;
}

/// The formats a color blit can go between: both normalized or float, or
/// integers of one signedness.
fn blitClass(f: *const Image.Format) u2 {
    return switch (f.kind) {
        .sint => 1,
        .uint => 2,
        else => 0,
    };
}

pub fn blitFramebuffer(s: *State, sx0: i32, sy0: i32, sx1: i32, sy1: i32, dx0: i32, dy0: i32, dx1: i32, dy1: i32, mask_: u32, filter: u32) void {
    var mask = mask_;
    if (mask & ~@as(u32, gl.COLOR_BUFFER_BIT | gl.DEPTH_BUFFER_BIT | gl.STENCIL_BUFFER_BIT) != 0) return s.setError(gl.INVALID_VALUE);
    if (filter != gl.NEAREST and filter != gl.LINEAR) return s.setError(gl.INVALID_ENUM);
    if (filter == gl.LINEAR and mask & (gl.DEPTH_BUFFER_BIT | gl.STENCIL_BUFFER_BIT) != 0) return s.setError(gl.INVALID_OPERATION);
    const src = s.readTarget() orelse return;
    const dst = s.drawTarget() orelse return;
    // Samples can be averaged, not written.
    if (dst.samples > 1 or (s.draw_framebuffer == null and s.defaultSamples() > 1)) return s.setError(gl.INVALID_OPERATION);
    if (src.samples > 1 and (sx0 != dx0 or sy0 != dy0 or sx1 != dx1 or sy1 != dy1)) return s.setError(gl.INVALID_OPERATION);
    if (src.colors[0] == null) mask &= ~@as(u32, gl.COLOR_BUFFER_BIT);
    if (src.depth == null or dst.depth == null) mask &= ~@as(u32, gl.DEPTH_BUFFER_BIT);
    if (src.stencil == null or dst.stencil == null) mask &= ~@as(u32, gl.STENCIL_BUFFER_BIT);
    if (mask & gl.COLOR_BUFFER_BIT != 0) {
        const from = src.colors[0].?;
        for (dst.colors) |maybe| {
            const to = maybe orelse continue;
            if (blitClass(to.image.format) != blitClass(from.image.format)) return s.setError(gl.INVALID_OPERATION);
            if (to.image == from.image and to.layer == from.layer) return s.setError(gl.INVALID_OPERATION);
        }
        if (filter == gl.LINEAR and from.image.format.isInteger()) return s.setError(gl.INVALID_OPERATION);
    }
    inline for (.{ .{ gl.DEPTH_BUFFER_BIT, "depth" }, .{ gl.STENCIL_BUFFER_BIT, "stencil" } }) |e| {
        if (mask & e[0] != 0) {
            const from = @field(src, e[1]).?.image;
            const to = @field(dst, e[1]).?.image;
            if (from == to or from.format != to.format) return s.setError(gl.INVALID_OPERATION);
        }
    }
    const dw = dx1 - dx0;
    const dh = dy1 - dy0;
    if (dw == 0 or dh == 0 or sx1 == sx0 or sy1 == sy0) return;
    const rect = s.clearRect(dst);
    const linear = filter == gl.LINEAR and src.samples == 1 and (@abs(dw) != @abs(sx1 - sx0) or @abs(dh) != @abs(sy1 - sy0));
    const top = @min(@max(dy0, dy1), @as(i32, @intCast(rect.y1)));
    const right = @min(@max(dx0, dx1), @as(i32, @intCast(rect.x1)));
    var y: i32 = @max(@min(dy0, dy1), @as(i32, @intCast(rect.y0)));
    while (y < top) : (y += 1) {
        var x: i32 = @max(@min(dx0, dx1), @as(i32, @intCast(rect.x0)));
        while (x < right) : (x += 1) {
            const fx = (@as(f32, @floatFromInt(x - dx0)) + 0.5) / @as(f32, @floatFromInt(dw));
            const fy = (@as(f32, @floatFromInt(y - dy0)) + 0.5) / @as(f32, @floatFromInt(dh));
            const px = @as(f32, @floatFromInt(sx0)) + fx * @as(f32, @floatFromInt(sx1 - sx0));
            const py = @as(f32, @floatFromInt(sy0)) + fy * @as(f32, @floatFromInt(sy1 - sy0));
            const sx: i32 = @intFromFloat(@floor(px));
            const sy: i32 = @intFromFloat(@floor(py));
            if (sx < 0 or sy < 0 or sx >= src.width or sy >= src.height) continue;
            if (mask & gl.COLOR_BUFFER_BIT != 0) {
                const sl = src.colors[0].?;
                const i = texel(sl, sx, sy);
                for (dst.colors) |maybe| {
                    const dl = maybe orelse continue;
                    const o = texel(dl, x, y);
                    if (src.samples > 1) {
                        multisample.resolve(sl.image, i, dl.image, o);
                    } else if (sl.image.format.isInteger()) {
                        dl.image.storeInt(o, sl.image.fetch(i), @splat(true));
                    } else if (linear) {
                        dl.image.storeColor(o, bilinear(sl, px, py), @splat(true));
                    } else if (sl.image.format.srgb == dl.image.format.srgb) {
                        dl.image.storeColorRaw(o, sl.image.loadColorRaw(i));
                    } else dl.image.storeColor(o, sl.image.loadColor(i), @splat(true));
                }
            }
            if (mask & gl.DEPTH_BUFFER_BIT != 0) {
                dst.depth.?.image.storeDepth(texel(dst.depth.?, x, y), src.depth.?.image.loadDepth(texel(src.depth.?, sx, sy)));
            }
            if (mask & gl.STENCIL_BUFFER_BIT != 0) {
                dst.stencil.?.image.storeStencil(texel(dst.stencil.?, x, y), src.stencil.?.image.loadStencil(texel(src.stencil.?, sx, sy)));
            }
        }
    }
}

fn texel(l: State.Target.Layer, x: i32, y: i32) usize {
    return l.offset() + @as(usize, @intCast(y)) * l.image.width + @as(usize, @intCast(x));
}

/// The color at a point, between pixels' centers.
fn bilinear(l: State.Target.Layer, x: f32, y: f32) [4]f32 {
    const u = x - 0.5;
    const v = y - 0.5;
    const a = u - @floor(u);
    const b = v - @floor(v);
    const max_x: i32 = @intCast(l.image.width - 1);
    const max_y: i32 = @intCast(l.image.height - 1);
    const ix: i32 = @intFromFloat(@floor(u));
    const iy: i32 = @intFromFloat(@floor(v));
    const xs = [2]i32{ std.math.clamp(ix, 0, max_x), std.math.clamp(ix + 1, 0, max_x) };
    const ys = [2]i32{ std.math.clamp(iy, 0, max_y), std.math.clamp(iy + 1, 0, max_y) };
    var out: [4]f32 = undefined;
    const c00 = l.image.loadColor(texel(l, xs[0], ys[0]));
    const c10 = l.image.loadColor(texel(l, xs[1], ys[0]));
    const c01 = l.image.loadColor(texel(l, xs[0], ys[1]));
    const c11 = l.image.loadColor(texel(l, xs[1], ys[1]));
    for (&out, c00, c10, c01, c11) |*o, p, q, r, t| {
        o.* = (p * (1 - a) + q * a) * (1 - b) + (r * (1 - a) + t * a) * b;
    }
    return out;
}
