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

const js = @import("../../js/js.zig");
const geom = @import("geom.zig");
const context2d = @import("context2d.zig");
const DOMMatrixReadOnly = @import("../DOMMatrixReadOnly.zig");

const Path = @import("Path.zig");

const Execution = js.Execution;

/// https://html.spec.whatwg.org/multipage/canvas.html#path2d-objects
const Path2D = @This();

const Source = union(enum) {
    path: *Path2D, // must be first, anything can be coerced to a string
    svg: []const u8,
};

_path: Path = .{},

fn init(source: ?Source, exec: *const Execution) !*Path2D {
    const self = try exec._factory.create(Path2D{});
    const allocator = exec._factory.storageAllocator();
    if (source) |s| switch (s) {
        .path => |other| try self._path.copyFrom(allocator, &other._path),
        .svg => |data| try self._path.parseSvg(allocator, data),
    };
    return self;
}

pub fn path(self: *const Path2D) *const Path {
    return &self._path;
}

fn addPath(self: *Path2D, other: *Path2D, transform: ?DOMMatrixReadOnly.DOMMatrixInit, exec: *const Execution) !void {
    const parsed = try DOMMatrixReadOnly.fixupDict(transform orelse .{});
    const m = parsed.m;
    const t: geom.Transform = .{ .a = m[0], .b = m[1], .c = m[4], .d = m[5], .e = m[12], .f = m[13] };
    if (!t.isFinite()) return;
    if (other == self) {
        var copy: Path = .{};
        const allocator = exec.local_arena;
        try copy.copyFrom(allocator, &other._path);
        return self._path.append(exec._factory.storageAllocator(), &copy, t);
    }
    try self._path.append(exec._factory.storageAllocator(), &other._path, t);
}

fn builder(self: *Path2D, exec: *const Execution) context2d.PathBuilder {
    return .{ .path = &self._path, .allocator = exec._factory.storageAllocator(), .transform = .{} };
}

fn closePath(self: *Path2D, exec: *const Execution) !void {
    return self.builder(exec).closePath();
}
fn moveTo(self: *Path2D, x: f64, y: f64, exec: *const Execution) !void {
    return self.builder(exec).moveTo(x, y);
}
fn lineTo(self: *Path2D, x: f64, y: f64, exec: *const Execution) !void {
    return self.builder(exec).lineTo(x, y);
}
fn quadraticCurveTo(self: *Path2D, cpx: f64, cpy: f64, x: f64, y: f64, exec: *const Execution) !void {
    return self.builder(exec).quadraticCurveTo(cpx, cpy, x, y);
}
fn bezierCurveTo(self: *Path2D, cp1x: f64, cp1y: f64, cp2x: f64, cp2y: f64, x: f64, y: f64, exec: *const Execution) !void {
    return self.builder(exec).bezierCurveTo(cp1x, cp1y, cp2x, cp2y, x, y);
}
fn arc(self: *Path2D, x: f64, y: f64, radius: f64, start: f64, end: f64, ccw: ?bool, exec: *const Execution) !void {
    return self.builder(exec).arc(x, y, radius, start, end, ccw orelse false);
}
fn arcTo(self: *Path2D, x1: f64, y1: f64, x2: f64, y2: f64, radius: f64, exec: *const Execution) !void {
    return self.builder(exec).arcTo(x1, y1, x2, y2, radius);
}
fn ellipse(self: *Path2D, x: f64, y: f64, rx: f64, ry: f64, rotation: f64, start: f64, end: f64, ccw: ?bool, exec: *const Execution) !void {
    return self.builder(exec).ellipse(x, y, rx, ry, rotation, start, end, ccw orelse false);
}
fn rect(self: *Path2D, x: f64, y: f64, w: f64, h: f64, exec: *const Execution) !void {
    return self.builder(exec).rect(x, y, w, h);
}
fn roundRect(self: *Path2D, x: f64, y: f64, w: f64, h: f64, radii: ?js.Value, exec: *const Execution) !void {
    return self.builder(exec).roundRect(x, y, w, h, radii);
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(Path2D);

    pub const Meta = struct {
        pub const name = "Path2D";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const constructor = bridge.constructor(Path2D.init, .{});

    pub const addPath = bridge.function(Path2D.addPath, .{});
    pub const roundRect = bridge.function(Path2D.roundRect, .{});
    pub const arc = bridge.function(Path2D.arc, .{});
    pub const arcTo = bridge.function(Path2D.arcTo, .{});
    pub const bezierCurveTo = bridge.function(Path2D.bezierCurveTo, .{});
    pub const closePath = bridge.function(Path2D.closePath, .{});
    pub const ellipse = bridge.function(Path2D.ellipse, .{});
    pub const lineTo = bridge.function(Path2D.lineTo, .{});
    pub const moveTo = bridge.function(Path2D.moveTo, .{});
    pub const quadraticCurveTo = bridge.function(Path2D.quadraticCurveTo, .{});
    pub const rect = bridge.function(Path2D.rect, .{});
};

const testing = @import("../../../testing.zig");
test "WebApi: Path2D" {
    try testing.htmlRunner("canvas/path2d.html", .{});
}
