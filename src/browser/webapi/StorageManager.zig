// Copyright (C) 2023-2026 Lightpanda (Selecy SAS)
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

const js = @import("../js/js.zig");
const Execution = js.Execution;

const StorageManager = @This();

_pad: bool = false,

/// What desktop Chrome reports for a site with nothing stored: its usage plus
/// a static 10 GiB (Chrome rounds the quota down to a few fixed values so it
/// doesn't reveal the disk size, or incognito).
const reported_quota: u64 = 10 * 1024 * 1024 * 1024;

/// Resolves to a plain object, as a Web IDL dictionary converts: its members
/// as own data properties, in lexicographic order.
fn estimate(_: *const StorageManager, exec: *const Execution) !js.Promise {
    const local = exec.js.local.?;
    const result = local.newObject();
    _ = try result.set("quota", reported_quota, .{});
    _ = try result.set("usage", @as(u64, 0), .{});
    _ = try result.set("usageDetails", local.newObject(), .{});
    return local.resolvePromise(result);
}

/// Nothing is ever persisted: Chrome grants persistence only to sites with
/// enough engagement (or installed), and a fresh profile has none.
fn persisted(_: *const StorageManager, exec: *const Execution) !js.Promise {
    return exec.js.local.?.resolvePromise(false);
}

fn persist(_: *const StorageManager, exec: *const Execution) !js.Promise {
    return exec.js.local.?.resolvePromise(false);
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(StorageManager);

    pub const Meta = struct {
        pub const name = "StorageManager";
        pub var class_id: bridge.ClassId = undefined;
        pub const empty_with_no_proto = true;
        pub const constructor_after = "persisted";
    };

    pub const estimate = bridge.function(StorageManager.estimate, .{});
    pub const persisted = bridge.function(StorageManager.persisted, .{});
    pub const persist = bridge.function(StorageManager.persist, .{ .exposed = .window });
};
