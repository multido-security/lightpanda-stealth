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

//! What a page waits for: query objects and fence syncs. Draws are done when
//! they are made, but as in Chrome what became of them only shows in a later
//! task (State.task), once the commands were flushed.

const lp = @import("lightpanda");

const gl = @import("gl.zig");
const State = @import("State.zig");
const objects = @import("objects.zig");

const WebGLQuery = objects.WebGLQuery;
const WebGLSync = objects.WebGLSync;

fn now() u64 {
    return lp.datetime.microTimestamp(.boot) * 1000;
}

/// The State's slot of a target: both kinds of ANY_SAMPLES_PASSED share one.
fn slot(s: *State, target: u32) ?*?*WebGLQuery {
    return switch (target) {
        gl.ANY_SAMPLES_PASSED, gl.ANY_SAMPLES_PASSED_CONSERVATIVE => &s.samples_query,
        gl.TRANSFORM_FEEDBACK_PRIMITIVES_WRITTEN => &s.feedback_query,
        gl.TIME_ELAPSED_EXT => if (s.ext.disjoint_timer_query) &s.time_query else null,
        else => null,
    };
}

pub fn deleteQuery(s: *State, query: ?*WebGLQuery) void {
    const q = query orelse return;
    if (!s.owns(q) or q._deleted) return;
    q._deleted = true;
    for ([_]*?*WebGLQuery{ &s.samples_query, &s.feedback_query, &s.time_query }) |p| {
        if (p.* == q) p.* = null;
    }
}

pub fn isQuery(s: *State, query: ?*WebGLQuery) bool {
    const q = query orelse return false;
    return q._owner == s and !q._deleted and q._target != 0;
}

pub fn beginQuery(s: *State, target: u32, q: *WebGLQuery) void {
    if (!s.ownsAlive(q)) return;
    const p = slot(s, target) orelse return s.setError(gl.INVALID_ENUM);
    if (p.* != null or (q._target != 0 and q._target != target)) return s.setError(gl.INVALID_OPERATION);
    p.* = q;
    q._target = target;
    q._active = true;
    q._available = false;
    q._result = 0;
    switch (target) {
        gl.TRANSFORM_FEEDBACK_PRIMITIVES_WRITTEN => s.primitives_written = 0,
        gl.TIME_ELAPSED_EXT => q._started = now(),
        else => s.samples_passed = false,
    }
}

pub fn endQuery(s: *State, target: u32) void {
    const p = slot(s, target) orelse return s.setError(gl.INVALID_ENUM);
    const q = p.* orelse return s.setError(gl.INVALID_OPERATION);
    if (q._target != target) return s.setError(gl.INVALID_OPERATION);
    p.* = null;
    q._active = false;
    ended(s, q, switch (target) {
        gl.TRANSFORM_FEEDBACK_PRIMITIVES_WRITTEN => s.primitives_written,
        gl.TIME_ELAPSED_EXT => now() -| q._started,
        else => @intFromBool(s.samples_passed),
    });
}

/// queryCounterEXT: the time, once the commands before it are done.
pub fn queryCounter(s: *State, q: *WebGLQuery, target: u32) void {
    if (!s.ownsAlive(q)) return;
    if (target != gl.TIMESTAMP_EXT) return s.setError(gl.INVALID_ENUM);
    if (q._target != 0 and q._target != target) return s.setError(gl.INVALID_OPERATION);
    q._target = target;
    ended(s, q, now());
}

fn ended(s: *State, q: *WebGLQuery, result: u64) void {
    q._result = result;
    q._available = false;
    q._ended_in = s.task;
    q._flushes = s.flushes;
}

pub fn getQuery(s: *State, target: u32, pname: u32) ?*WebGLQuery {
    const p = slot(s, target) orelse {
        s.setError(gl.INVALID_ENUM);
        return null;
    };
    if (pname != gl.CURRENT_QUERY) {
        s.setError(gl.INVALID_ENUM);
        return null;
    }
    const q = p.* orelse return null;
    return if (q._target == target) q else null;
}

/// QUERY_COUNTER_BITS_EXT.
pub fn counterBits(s: *State, target: u32) ?i64 {
    switch (target) {
        gl.TIME_ELAPSED_EXT, gl.TIMESTAMP_EXT => return 64,
        else => {
            s.setError(gl.INVALID_ENUM);
            return null;
        },
    }
}

/// Whether the result shows by now.
fn isAvailable(s: *State, q: *WebGLQuery) bool {
    if (q._available) return true;
    if (s.task == q._ended_in) return false;
    if (s.flushes == q._flushes) {
        // Asking is what flushes: the answer is for a later task.
        s.flushes +%= 1;
        q._ended_in = s.task;
        return false;
    }
    q._available = true;
    return true;
}

pub const QueryValue = union(enum) { int: i64, bool: bool };

pub fn getQueryParameter(s: *State, q: *WebGLQuery, pname: u32) ?QueryValue {
    if (!s.ownsAlive(q)) return null;
    if (q._target == 0 or q._active) {
        s.setError(gl.INVALID_OPERATION);
        return null;
    }
    switch (pname) {
        gl.QUERY_RESULT_AVAILABLE => return .{ .bool = isAvailable(s, q) },
        gl.QUERY_RESULT => return .{ .int = if (isAvailable(s, q)) @intCast(q._result) else 0 },
        else => {
            s.setError(gl.INVALID_ENUM);
            return null;
        },
    }
}

// == Syncs ==

pub fn fenceSync(s: *State, condition: u32, flags: u32) !?*WebGLSync {
    if (condition != gl.SYNC_GPU_COMMANDS_COMPLETE) {
        s.setError(gl.INVALID_ENUM);
        return null;
    }
    if (flags != 0) {
        s.setError(gl.INVALID_VALUE);
        return null;
    }
    return try s.factory.create(WebGLSync{ ._owner = s, ._made_in = s.task });
}

pub fn isSync(s: *State, sync: ?*WebGLSync) bool {
    const f = sync orelse return false;
    return f._owner == s and !f._deleted;
}

pub fn deleteSync(s: *State, sync: ?*WebGLSync) void {
    const f = sync orelse return;
    if (!s.owns(f)) return;
    f._deleted = true;
}

pub fn getSyncParameter(s: *State, f: *WebGLSync, pname: u32) ?i64 {
    if (!s.ownsAlive(f)) return null;
    switch (pname) {
        gl.OBJECT_TYPE => return gl.SYNC_FENCE,
        gl.SYNC_CONDITION => return gl.SYNC_GPU_COMMANDS_COMPLETE,
        gl.SYNC_FLAGS => return 0,
        gl.SYNC_STATUS => {
            if (s.task != f._made_in) f._signaled = true;
            return if (f._signaled) gl.SIGNALED else gl.UNSIGNALED;
        },
        else => {
            s.setError(gl.INVALID_ENUM);
            return null;
        },
    }
}

pub fn clientWaitSync(s: *State, f: *WebGLSync, flags: u32, timeout: f64) u32 {
    if (!s.ownsAlive(f)) return gl.WAIT_FAILED;
    if (flags & ~@as(u32, gl.SYNC_FLUSH_COMMANDS_BIT) != 0) {
        s.setError(gl.INVALID_VALUE);
        return gl.WAIT_FAILED;
    }
    // MAX_CLIENT_WAIT_TIMEOUT_WEBGL is 0.
    if (timeout != 0) {
        s.setError(gl.INVALID_OPERATION);
        return gl.WAIT_FAILED;
    }
    if (f._signaled) return gl.ALREADY_SIGNALED;
    if (s.task == f._made_in) return gl.TIMEOUT_EXPIRED;
    f._signaled = true;
    return gl.CONDITION_SATISFIED;
}

pub fn waitSync(s: *State, f: *WebGLSync, flags: u32, timeout: f64) void {
    if (!s.ownsAlive(f)) return;
    if (flags != 0 or timeout != gl.TIMEOUT_IGNORED) s.setError(gl.INVALID_VALUE);
}
