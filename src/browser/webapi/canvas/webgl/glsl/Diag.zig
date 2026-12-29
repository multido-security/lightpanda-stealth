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

//! Compiler diagnostics, rendered as ANGLE (Chrome) writes its info log:
//! `ERROR: <string>:<line>: '<token>' : <message>`, one per line.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Diag = @This();

pub const Severity = enum { err, warning };

pub const Entry = struct {
    severity: Severity,
    // null: no location at all (e.g. "ERROR: Recursive function call ...").
    loc: ?Loc,
    token: []const u8,
    msg: []const u8,
};

pub const Loc = struct {
    file: i32 = 0,
    line: i32,
};

arena: Allocator,
entries: std.ArrayList(Entry) = .empty,
errors: u32 = 0,

pub fn init(arena: Allocator) Diag {
    return .{ .arena = arena };
}

pub fn add(self: *Diag, severity: Severity, loc: ?Loc, token: []const u8, msg: []const u8) Allocator.Error!void {
    try self.entries.append(self.arena, .{ .severity = severity, .loc = loc, .token = token, .msg = msg });
    if (severity == .err) self.errors += 1;
}

pub fn err(self: *Diag, line: u32, file: u32, token: []const u8, msg: []const u8) Allocator.Error!void {
    return self.add(.err, .{ .file = @intCast(file), .line = @intCast(line) }, token, msg);
}

pub fn errFmt(self: *Diag, line: u32, file: u32, token: []const u8, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
    const msg = try std.fmt.allocPrint(self.arena, fmt, args);
    return self.err(line, file, token, msg);
}

pub fn warn(self: *Diag, line: u32, file: u32, token: []const u8, msg: []const u8) Allocator.Error!void {
    return self.add(.warning, .{ .file = @intCast(file), .line = @intCast(line) }, token, msg);
}

/// An error with no location: "ERROR: <msg>".
pub fn bare(self: *Diag, msg: []const u8) Allocator.Error!void {
    try self.entries.append(self.arena, .{ .severity = .err, .loc = null, .token = "", .msg = msg });
    self.errors += 1;
}

pub fn hasErrors(self: *const Diag) bool {
    return self.errors > 0;
}

/// The info log, allocated with `gpa`.
pub fn render(self: *const Diag, gpa: Allocator) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (self.entries.items) |e| {
        try out.appendSlice(gpa, if (e.severity == .err) "ERROR: " else "WARNING: ");
        if (e.loc) |loc| {
            const line = try std.fmt.allocPrint(self.arena, "{d}:{d}: '{s}' : {s}\n", .{ loc.file, loc.line, e.token, e.msg });
            try out.appendSlice(gpa, line);
        } else {
            try out.appendSlice(gpa, e.msg);
            try out.append(gpa, '\n');
        }
    }
    return out.toOwnedSlice(gpa);
}
