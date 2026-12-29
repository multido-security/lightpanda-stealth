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

//! GLSL ES types. Every value is a sequence of 32-bit words: f32/i32/u32 bits,
//! bools as 0/1, matrices column-major, structs member after member, arrays
//! element after element.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Base = enum { float, int, uint, bool, sampler };

pub const Type = enum(u8) {
    float,
    vec2,
    vec3,
    vec4,
    int,
    ivec2,
    ivec3,
    ivec4,
    uint,
    uvec2,
    uvec3,
    uvec4,
    bool,
    bvec2,
    bvec3,
    bvec4,
    mat2,
    mat3,
    mat4,
    mat2x3,
    mat2x4,
    mat3x2,
    mat3x4,
    mat4x2,
    mat4x3,
    sampler2D,
    samplerCube,
    sampler3D,
    sampler2DArray,
    sampler2DShadow,
    samplerCubeShadow,
    sampler2DArrayShadow,
    isampler2D,
    isampler3D,
    isamplerCube,
    isampler2DArray,
    usampler2D,
    usampler3D,
    usamplerCube,
    usampler2DArray,

    pub fn glEnum(self: Type) u32 {
        return switch (self) {
            .float => 0x1406,
            .vec2 => 0x8B50,
            .vec3 => 0x8B51,
            .vec4 => 0x8B52,
            .int => 0x1404,
            .ivec2 => 0x8B53,
            .ivec3 => 0x8B54,
            .ivec4 => 0x8B55,
            .uint => 0x1405,
            .uvec2 => 0x8DC6,
            .uvec3 => 0x8DC7,
            .uvec4 => 0x8DC8,
            .bool => 0x8B56,
            .bvec2 => 0x8B57,
            .bvec3 => 0x8B58,
            .bvec4 => 0x8B59,
            .mat2 => 0x8B5A,
            .mat3 => 0x8B5B,
            .mat4 => 0x8B5C,
            .mat2x3 => 0x8B65,
            .mat2x4 => 0x8B66,
            .mat3x2 => 0x8B67,
            .mat3x4 => 0x8B68,
            .mat4x2 => 0x8B69,
            .mat4x3 => 0x8B6A,
            .sampler2D => 0x8B5E,
            .sampler3D => 0x8B5F,
            .samplerCube => 0x8B60,
            .sampler2DShadow => 0x8B62,
            .sampler2DArray => 0x8DC1,
            .sampler2DArrayShadow => 0x8DC4,
            .samplerCubeShadow => 0x8DC5,
            .isampler2D => 0x8DCA,
            .isampler3D => 0x8DCB,
            .isamplerCube => 0x8DCC,
            .isampler2DArray => 0x8DCF,
            .usampler2D => 0x8DD2,
            .usampler3D => 0x8DD3,
            .usamplerCube => 0x8DD4,
            .usampler2DArray => 0x8DD7,
        };
    }

    pub fn components(self: Type) u32 {
        return self.columns() * self.rows();
    }

    pub fn base(self: Type) Base {
        return switch (@backingInt(self)) {
            0...3 => .float,
            4...7 => .int,
            8...11 => .uint,
            12...15 => .bool,
            16...24 => .float,
            else => .sampler,
        };
    }

    pub fn columns(self: Type) u32 {
        return switch (self) {
            .mat2, .mat2x3, .mat2x4 => 2,
            .mat3, .mat3x2, .mat3x4 => 3,
            .mat4, .mat4x2, .mat4x3 => 4,
            else => 1,
        };
    }

    pub fn rows(self: Type) u32 {
        return switch (self) {
            .float, .int, .uint, .bool => 1,
            .vec2, .ivec2, .uvec2, .bvec2, .mat2, .mat3x2, .mat4x2 => 2,
            .vec3, .ivec3, .uvec3, .bvec3, .mat3, .mat2x3, .mat4x3 => 3,
            .vec4, .ivec4, .uvec4, .bvec4, .mat4, .mat2x4, .mat3x4 => 4,
            else => 1,
        };
    }

    pub fn isMatrix(self: Type) bool {
        return self.columns() > 1;
    }

    pub fn isSampler(self: Type) bool {
        return self.base() == .sampler;
    }

    pub fn isScalar(self: Type) bool {
        return !self.isSampler() and self.components() == 1;
    }

    pub fn isVector(self: Type) bool {
        return !self.isMatrix() and !self.isSampler() and self.rows() > 1;
    }

    /// The scalar/vector type of `b` with `n` components.
    pub fn vec(b: Base, n: u32) Type {
        const first: u8 = switch (b) {
            .float => 0,
            .int => 4,
            .uint => 8,
            .bool => 12,
            .sampler => unreachable,
        };
        return @fromBackingInt(@intCast(first + n - 1));
    }

    pub fn mat(cols: u32, rows_: u32) Type {
        return switch (cols * 10 + rows_) {
            22 => .mat2,
            33 => .mat3,
            44 => .mat4,
            23 => .mat2x3,
            24 => .mat2x4,
            32 => .mat3x2,
            34 => .mat3x4,
            42 => .mat4x2,
            43 => .mat4x3,
            else => unreachable,
        };
    }

    /// A matrix's column type.
    pub fn column(self: Type) Type {
        return vec(.float, self.rows());
    }

    pub fn transposed(self: Type) Type {
        return mat(self.rows(), self.columns());
    }

    pub const SamplerInfo = struct { dim: SamplerDim, result: Base, shadow: bool };

    pub fn samplerInfo(self: Type) SamplerInfo {
        return switch (self) {
            .sampler2D => .{ .dim = .tex2d, .result = .float, .shadow = false },
            .samplerCube => .{ .dim = .cube, .result = .float, .shadow = false },
            .sampler3D => .{ .dim = .tex3d, .result = .float, .shadow = false },
            .sampler2DArray => .{ .dim = .tex2d_array, .result = .float, .shadow = false },
            .sampler2DShadow => .{ .dim = .tex2d, .result = .float, .shadow = true },
            .samplerCubeShadow => .{ .dim = .cube, .result = .float, .shadow = true },
            .sampler2DArrayShadow => .{ .dim = .tex2d_array, .result = .float, .shadow = true },
            .isampler2D => .{ .dim = .tex2d, .result = .int, .shadow = false },
            .isampler3D => .{ .dim = .tex3d, .result = .int, .shadow = false },
            .isamplerCube => .{ .dim = .cube, .result = .int, .shadow = false },
            .isampler2DArray => .{ .dim = .tex2d_array, .result = .int, .shadow = false },
            .usampler2D => .{ .dim = .tex2d, .result = .uint, .shadow = false },
            .usampler3D => .{ .dim = .tex3d, .result = .uint, .shadow = false },
            .usamplerCube => .{ .dim = .cube, .result = .uint, .shadow = false },
            .usampler2DArray => .{ .dim = .tex2d_array, .result = .uint, .shadow = false },
            else => unreachable,
        };
    }

    /// ANGLE's name for the type, as in "3-component vector of float".
    pub fn describe(self: Type, buf: []u8) []const u8 {
        const b = self.base();
        const bname = switch (b) {
            .float => "float",
            .int => "int",
            .uint => "uint",
            .bool => "bool",
            .sampler => return @tagName(self),
        };
        if (self.isMatrix()) {
            return std.fmt.bufPrint(buf, "{d}X{d} matrix of float", .{ self.columns(), self.rows() }) catch bname;
        }
        if (self.rows() > 1) {
            return std.fmt.bufPrint(buf, "{d}-component vector of {s}", .{ self.rows(), bname }) catch bname;
        }
        return bname;
    }
};

pub const SamplerDim = enum { tex2d, cube, tex3d, tex2d_array };

pub const Precision = enum(u8) {
    none,
    low,
    medium,
    high,

    pub fn name(self: Precision) []const u8 {
        return switch (self) {
            .none => "",
            .low => "lowp",
            .medium => "mediump",
            .high => "highp",
        };
    }
};

pub const StructDef = struct {
    name: []const u8,
    fields: []const Field,
    words: u32,
    // 1 + the deepest nesting among the struct fields (WebGL allows 4).
    nesting: u32 = 1,

    pub const Field = struct {
        name: []const u8,
        ty: Ty,
        offset: u32,
        prec: Precision,
    };

    pub fn field(self: *const StructDef, name: []const u8) ?*const Field {
        for (self.fields) |*f| {
            if (std.mem.eql(u8, f.name, name)) return f;
        }
        return null;
    }

    pub fn hasSampler(self: *const StructDef) bool {
        for (self.fields) |f| {
            if (f.ty.hasSampler()) return true;
        }
        return false;
    }
};

pub const Kind = enum(u8) { void, basic, structure };

pub const Ty = struct {
    kind: Kind = .basic,
    basic: Type = .float,
    st: ?*const StructDef = null,
    // Array length; 0: not an array.
    len: u32 = 0,

    pub const void_: Ty = .{ .kind = .void };

    pub fn of(t: Type) Ty {
        return .{ .basic = t };
    }

    pub fn isVoid(self: Ty) bool {
        return self.kind == .void;
    }

    pub fn isArray(self: Ty) bool {
        return self.len > 0;
    }

    pub fn isBasic(self: Ty) bool {
        return self.kind == .basic and self.len == 0;
    }

    pub fn isStruct(self: Ty) bool {
        return self.kind == .structure and self.len == 0;
    }

    pub fn is(self: Ty, t: Type) bool {
        return self.kind == .basic and self.len == 0 and self.basic == t;
    }

    /// A basic, non-array type of base `b`.
    pub fn isBase(self: Ty, b: Base) bool {
        return self.isBasic() and self.basic.base() == b;
    }

    pub fn elem(self: Ty) Ty {
        var r = self;
        r.len = 0;
        return r;
    }

    pub fn elemWords(self: Ty) u32 {
        return switch (self.kind) {
            .void => 0,
            .basic => self.basic.components(),
            .structure => self.st.?.words,
        };
    }

    pub fn words(self: Ty) u32 {
        return self.elemWords() * @max(self.len, 1);
    }

    pub fn eql(a: Ty, b: Ty) bool {
        if (a.kind != b.kind or a.len != b.len) return false;
        return switch (a.kind) {
            .void => true,
            .basic => a.basic == b.basic,
            .structure => a.st == b.st,
        };
    }

    pub fn hasSampler(self: Ty) bool {
        return switch (self.kind) {
            .void => false,
            .basic => self.basic.isSampler(),
            .structure => self.st.?.hasSampler(),
        };
    }

    pub fn hasArray(self: Ty) bool {
        if (self.len > 0) return true;
        if (self.kind != .structure) return false;
        for (self.st.?.fields) |f| {
            if (f.ty.hasArray()) return true;
        }
        return false;
    }

    /// Per word: compare as a float (true) or bitwise (false). For ==.
    pub fn floatMask(self: Ty, arena: Allocator) Allocator.Error![]const u8 {
        const out = try arena.alloc(u8, self.words());
        var i: usize = 0;
        fillMask(self, out, &i);
        return out;
    }

    fn fillMask(t: Ty, out: []u8, i: *usize) void {
        var n = @max(t.len, 1);
        while (n > 0) : (n -= 1) {
            switch (t.kind) {
                .void => {},
                .basic => {
                    const f: u8 = @intFromBool(t.basic.base() == .float);
                    for (0..t.basic.components()) |_| {
                        out[i.*] = f;
                        i.* += 1;
                    }
                },
                .structure => for (t.st.?.fields) |fld| fillMask(fld.ty, out, i),
            }
        }
    }

    /// ANGLE's TType::getCompleteString without the qualifier/precision.
    pub fn describe(self: Ty, arena: Allocator) Allocator.Error![]const u8 {
        var buf: [64]u8 = undefined;
        const inner = switch (self.kind) {
            .void => "void",
            .basic => self.basic.describe(&buf),
            .structure => try std.fmt.allocPrint(arena, "structure '{s}'", .{self.st.?.name}),
        };
        if (self.len > 0) return std.fmt.allocPrint(arena, "array[{d}] of {s}", .{ self.len, inner });
        return arena.dupe(u8, inner);
    }

    /// The GLSL spelling, as in "vec3" or "float[2]".
    pub fn glslName(self: Ty, arena: Allocator) Allocator.Error![]const u8 {
        const inner = switch (self.kind) {
            .void => "void",
            .basic => @tagName(self.basic),
            .structure => self.st.?.name,
        };
        if (self.len > 0) return std.fmt.allocPrint(arena, "{s}[{d}]", .{ inner, self.len });
        return inner;
    }
};

test "types: shapes" {
    try std.testing.expectEqual(@as(u32, 6), Type.mat2x3.components());
    try std.testing.expectEqual(@as(u32, 3), Type.mat2x3.rows());
    try std.testing.expectEqual(Type.ivec3, Type.vec(.int, 3));
    try std.testing.expectEqual(Type.mat3x2, Type.mat2x3.transposed());
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("4-component vector of float", Type.vec4.describe(&buf));
    try std.testing.expectEqualStrings("2X3 matrix of float", Type.mat2x3.describe(&buf));
}
