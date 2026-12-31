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

// What Chrome's GPU process reports: the implementation limits getParameter
// gives, the shaders' built-in constants and the extensions offered. They
// come from the platform's ANGLE backend and its driver, so they must agree
// with the GPUs Fingerprint.zig names for the platform.

const std = @import("std");
const builtin = @import("builtin");

pub const Limits = struct {
    max_texture_image_units: i32,
    max_vertex_texture_image_units: i32,
    max_combined_texture_image_units: i32,
    max_vertex_uniform_vectors: i32,
    max_fragment_uniform_vectors: i32,
    max_varying_vectors: i32,
    max_viewport_dims: i32,
    max_point_size: f32,
    max_line_width: f32,
    // getInternalformatParameter(RENDERBUFFER, format, SAMPLES)
    samples: []const i32,

    // WebGL 2
    max_vertex_uniform_components: i32,
    max_vertex_output_components: i32,
    max_fragment_input_components: i32,
    max_vertex_uniform_blocks: i32,
    max_fragment_uniform_blocks: i32,
    max_combined_uniform_blocks: i32,
    max_uniform_buffer_bindings: i32,
    max_combined_vertex_uniform_components: i64,
    max_combined_fragment_uniform_components: i64,
    uniform_buffer_offset_alignment: i32,
    // UNIFORM_BLOCK_DATA_SIZE is a multiple of it.
    uniform_block_size_alignment: u32,
    max_transform_feedback_interleaved_components: i32,
    max_texture_lod_bias: f32,
    max_elements_vertices: i64,
    max_elements_indices: i64,
    max_element_index: i64,
    max_server_wait_timeout: f64,

    // Extensions the generated set has but this platform's Chrome doesn't
    // offer.
    hidden_extensions: []const []const u8,
};

// Chrome on Linux: ANGLE's OpenGL ES backend over Mesa's Intel (iris)
// driver, as Chrome 155 reports it on an Intel Raptor Lake GPU.
const linux_mesa_intel: Limits = .{
    .max_texture_image_units = 32,
    .max_vertex_texture_image_units = 32,
    .max_combined_texture_image_units = 64,
    .max_vertex_uniform_vectors = 1024,
    .max_fragment_uniform_vectors = 1024,
    .max_varying_vectors = 32,
    .max_viewport_dims = 16384,
    .max_point_size = 255,
    .max_line_width = 7.375,
    .samples = &.{ 16, 8, 4, 2 },
    .max_vertex_uniform_components = 4096,
    .max_vertex_output_components = 128,
    .max_fragment_input_components = 128,
    .max_vertex_uniform_blocks = 15,
    .max_fragment_uniform_blocks = 15,
    .max_combined_uniform_blocks = 45,
    .max_uniform_buffer_bindings = 72,
    .max_combined_vertex_uniform_components = 262144,
    .max_combined_fragment_uniform_components = 262144,
    .uniform_buffer_offset_alignment = 32,
    .uniform_block_size_alignment = 16,
    .max_transform_feedback_interleaved_components = 64,
    .max_texture_lod_bias = 15,
    .max_elements_vertices = 3000,
    .max_elements_indices = 3000,
    .max_element_index = 4294967294,
    // 2^63 - 2^31 ns, as a double
    .max_server_wait_timeout = 9223372034707292160.0,
    .hidden_extensions = &.{ "EXT_shader_texture_lod", "OVR_multiview2", "WEBGL_polygon_mode", "WEBGL_provoking_vertex" },
};

// Chrome on Windows: ANGLE's Direct3D 11 backend.
const windows_d3d11: Limits = .{
    .max_texture_image_units = 16,
    .max_vertex_texture_image_units = 16,
    .max_combined_texture_image_units = 32,
    .max_vertex_uniform_vectors = 4096,
    .max_fragment_uniform_vectors = 1024,
    .max_varying_vectors = 30,
    .max_viewport_dims = 32767,
    .max_point_size = 1024,
    .max_line_width = 1,
    .samples = &.{ 8, 4, 2 },
    .max_vertex_uniform_components = 16384,
    .max_vertex_output_components = 120,
    .max_fragment_input_components = 120,
    .max_vertex_uniform_blocks = 12,
    .max_fragment_uniform_blocks = 12,
    .max_combined_uniform_blocks = 24,
    .max_uniform_buffer_bindings = 24,
    .max_combined_vertex_uniform_components = 212992,
    .max_combined_fragment_uniform_components = 200704,
    .uniform_buffer_offset_alignment = 256,
    .uniform_block_size_alignment = 1,
    .max_transform_feedback_interleaved_components = 4,
    .max_texture_lod_bias = 2,
    .max_elements_vertices = 2147483647,
    .max_elements_indices = 2147483647,
    .max_element_index = 4294967295,
    .max_server_wait_timeout = 0,
    .hidden_extensions = &.{"WEBGL_compressed_texture_astc"},
};

pub const current: Limits = switch (builtin.target.os.tag) {
    .linux => linux_mesa_intel,
    else => windows_d3d11,
};

pub fn isHidden(name: []const u8) bool {
    for (current.hidden_extensions) |hidden| {
        if (std.mem.eql(u8, hidden, name)) return true;
    }
    return false;
}

// `names` without the hidden extensions, in order.
pub fn offered(comptime names: []const []const u8) []const []const u8 {
    comptime {
        var out: []const []const u8 = &.{};
        for (names) |name| {
            if (!isHidden(name)) out = out ++ &[_][]const u8{name};
        }
        return out;
    }
}

// The formats each compressed-texture extension adds to
// COMPRESSED_TEXTURE_FORMATS, in Chrome's order.
pub fn compressedFormats(extension: []const u8) []const u32 {
    const table = .{
        .{ "WEBGL_compressed_texture_astc", &[_]u32{
            0x93B0, 0x93D0, 0x93B1, 0x93D1, 0x93B2, 0x93D2, 0x93B3, 0x93D3, 0x93B4, 0x93D4,
            0x93B5, 0x93D5, 0x93B6, 0x93D6, 0x93B7, 0x93D7, 0x93B8, 0x93D8, 0x93B9, 0x93D9,
            0x93BA, 0x93DA, 0x93BB, 0x93DB, 0x93BC, 0x93DC, 0x93BD, 0x93DD,
        } },
        .{ "WEBGL_compressed_texture_etc", &[_]u32{ 0x9270, 0x9271, 0x9274, 0x9275, 0x9276, 0x9277, 0x9272, 0x9273, 0x9278, 0x9279 } },
        .{ "WEBGL_compressed_texture_etc1", &[_]u32{0x8D64} },
        .{ "WEBGL_compressed_texture_s3tc", &[_]u32{ 0x83F0, 0x83F1, 0x83F2, 0x83F3 } },
        .{ "WEBGL_compressed_texture_s3tc_srgb", &[_]u32{ 0x8C4C, 0x8C4D, 0x8C4E, 0x8C4F } },
        .{ "EXT_texture_compression_bptc", &[_]u32{ 0x8E8C, 0x8E8D, 0x8E8E, 0x8E8F } },
        .{ "EXT_texture_compression_rgtc", &[_]u32{ 0x8DBB, 0x8DBC, 0x8DBD, 0x8DBE } },
    };
    inline for (table) |entry| {
        if (std.mem.eql(u8, entry[0], extension)) return entry[1];
    }
    return &.{};
}
