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

//! Transform feedback: what the vertex shader writes, kept in buffers.

const std = @import("std");

const gl = @import("gl.zig");
const glsl = @import("glsl.zig");
const State = @import("State.zig");
const objects = @import("objects.zig");

const WebGLBuffer = objects.WebGLBuffer;
const WebGLProgram = objects.WebGLProgram;
const WebGLTransformFeedback = objects.WebGLTransformFeedback;

pub fn delete(s: *State, feedback: ?*WebGLTransformFeedback) void {
    const f = feedback orelse return;
    if (!s.owns(f) or f._deleted) return;
    if (f._active) return s.setError(gl.INVALID_OPERATION);
    f._deleted = true;
    if (s.feedback_object == f) s.feedback_object = null;
}

pub fn is(s: *State, feedback: ?*WebGLTransformFeedback) bool {
    const f = feedback orelse return false;
    return f._owner == s and !f._deleted and f._bound;
}

pub fn bind(s: *State, target: u32, feedback: ?*WebGLTransformFeedback) void {
    if (feedback) |f| {
        if (!s.ownsAlive(f)) return;
    }
    if (target != gl.TRANSFORM_FEEDBACK) return s.setError(gl.INVALID_ENUM);
    const current = s.feedback();
    if (current._active and !current._paused) return s.setError(gl.INVALID_OPERATION);
    if (feedback) |f| f._bound = true;
    s.feedback_object = feedback;
}

/// The buffers the program's captured outputs go to.
fn bufferCount(p: *const WebGLProgram) usize {
    const linked = p._linked orelse return 0;
    if (linked.captured.len == 0) return 0;
    return if (p._captured_separate) linked.captured.len else 1;
}

pub fn begin(s: *State, mode: u32) void {
    if (mode != gl.POINTS and mode != gl.LINES and mode != gl.TRIANGLES) return s.setError(gl.INVALID_ENUM);
    const f = s.feedback();
    if (f._active) return s.setError(gl.INVALID_OPERATION);
    const p = s.program orelse return s.setError(gl.INVALID_OPERATION);
    const n = bufferCount(p);
    if (n == 0) return s.setError(gl.INVALID_OPERATION);
    for (f._buffers[0..n]) |b| if (b.buffer == null) return s.setError(gl.INVALID_OPERATION);
    f._active = true;
    f._paused = false;
    f._mode = mode;
    f._program = p;
    f._written = 0;
}

pub fn end(s: *State) void {
    const f = s.feedback();
    if (!f._active) return s.setError(gl.INVALID_OPERATION);
    f._active = false;
    f._paused = false;
    f._program = null;
}

pub fn pause(s: *State) void {
    const f = s.feedback();
    if (!f._active or f._paused) return s.setError(gl.INVALID_OPERATION);
    f._paused = true;
}

pub fn unpause(s: *State) void {
    const f = s.feedback();
    if (!f._active or !f._paused or f._program != s.program) return s.setError(gl.INVALID_OPERATION);
    f._paused = false;
}

/// Whether `p` must stay as it is: linkProgram can't replace it.
pub fn uses(s: *State, p: *const WebGLProgram) bool {
    const f = s.feedback();
    return f._active and f._program == p;
}

fn primitive(mode: u32) usize {
    return switch (mode) {
        gl.POINTS => 1,
        gl.LINES => 2,
        else => 3,
    };
}

/// Checks a draw made while capturing: null for an error, otherwise whether
/// there is something to capture.
pub fn validate(s: *State, mode: u32, elements: bool, count: usize, instances: usize) ?bool {
    const f = s.feedback();
    if (!f._active or f._paused) return false;
    if (elements or mode != f._mode) {
        s.setError(gl.INVALID_OPERATION);
        return null;
    }
    const whole = count - count % primitive(mode);
    const total = f._written + whole * instances;
    var strides: Strides = .init(f._program.?);
    for (f._buffers[0..strides.n], strides.bytes[0..strides.n]) |b, stride| {
        if (total * stride > b.bytes().len) {
            s.setError(gl.INVALID_OPERATION);
            return null;
        }
    }
    return true;
}

const Strides = struct {
    n: usize,
    bytes: [objects.max_transform_feedback_buffers]usize = @splat(0),

    fn init(p: *const WebGLProgram) Strides {
        var out: Strides = .{ .n = bufferCount(p) };
        for (p._linked.?.captured, 0..) |c, i| {
            out.bytes[if (p._captured_separate) i else 0] += c.type.components() * 4;
        }
        return out;
    }
};

/// Keeps an instance's vertices (raster.Vert), those of whole primitives.
pub fn capture(s: *State, verts: anytype) void {
    const f = s.feedback();
    const p = f._program.?;
    const strides: Strides = .init(p);
    const n = verts.len - verts.len % primitive(f._mode);
    for (verts[0..n]) |*v| {
        var at: [objects.max_transform_feedback_buffers]usize = undefined;
        for (&at, strides.bytes) |*a, stride| a.* = f._written * stride;
        for (p._linked.?.captured, 0..) |c, i| {
            const k = if (p._captured_separate) i else 0;
            const words: []const u32 = switch (c.from) {
                .position => @ptrCast(&v.pos),
                .point_size => @ptrCast((&v.point_size)[0..1]),
                .varying => |slot| v.vary[slot..][0..c.type.components()],
            };
            const bytes = std.mem.sliceAsBytes(words);
            @memcpy(f._buffers[k].bytes()[at[k]..][0..bytes.len], bytes);
            at[k] += bytes.len;
        }
        f._written += 1;
    }
    s.primitives_written += n / primitive(f._mode);
}
