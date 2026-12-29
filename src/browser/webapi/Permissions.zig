// Copyright (C) 2023-2025 Lightpanda (Selecy SAS)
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

const std = @import("std");
const lp = @import("lightpanda");

const js = @import("../js/js.zig");
const Page = @import("../Page.zig");

const EventTarget = @import("EventTarget.zig");
const PermissionsPolicy = @import("PermissionsPolicy.zig");

const Execution = js.Execution;

pub fn registerTypes() []const type {
    return &.{ Permissions, PermissionStatus };
}

pub const State = enum {
    granted,
    prompt,
    denied,
};

const Permissions = @This();

// Padding to avoid zero-size struct pointer collisions
_pad: bool = false,

/// How Chrome answers a PermissionName: the name its PermissionStatus
/// reports (its internal permission type) and the state of a fresh profile,
/// or the TypeError of a feature that is off.
const Entry = struct {
    status_name: []const u8,
    state: State = .prompt,
    disabled: ?[]const u8 = null,
    /// The CDP PermissionType Browser.grantPermissions takes for it, when
    /// it isn't the name itself.
    cdp_type: ?[]const u8 = null,
    /// The policy-controlled feature it needs: denied where the document's
    /// Permissions Policy doesn't allow it.
    feature: ?[]const u8 = null,
    /// Its state in a document cross-origin to the top-level one.
    cross_origin: ?State = null,
    /// Its state in any iframe's document.
    in_iframe: ?State = null,
};

// Chrome 155 on desktop Linux, in a top-level secure context.
const entries: std.StaticStringMap(Entry) = .initComptime(.{
    .{ "geolocation", Entry{ .status_name = "geolocation", .feature = "geolocation" } },
    .{ "notifications", Entry{ .status_name = "notifications", .cross_origin = .denied } },
    .{ "push", Entry{ .status_name = "notifications", .cdp_type = "notifications", .cross_origin = .denied } },
    .{ "midi", Entry{ .status_name = "midi", .feature = "midi" } },
    .{ "camera", Entry{ .status_name = "video_capture", .cdp_type = "videoCapture", .feature = "camera" } },
    .{ "microphone", Entry{ .status_name = "audio_capture", .cdp_type = "audioCapture", .feature = "microphone" } },
    .{ "speaker-selection", Entry{ .status_name = "speaker_selection", .disabled = "The Speaker Selection API is not enabled.", .cdp_type = "speakerSelection" } },
    .{ "background-fetch", Entry{ .status_name = "background_fetch", .state = .granted, .cdp_type = "backgroundFetch", .cross_origin = .prompt } },
    .{ "background-sync", Entry{ .status_name = "background_sync", .state = .granted, .cdp_type = "backgroundSync" } },
    .{ "persistent-storage", Entry{ .status_name = "durable_storage", .cdp_type = "durableStorage" } },
    .{ "ambient-light-sensor", Entry{ .status_name = "sensors", .disabled = "GenericSensorExtraClasses flag is not enabled.", .cdp_type = "sensors" } },
    .{ "accelerometer", Entry{ .status_name = "sensors", .state = .granted, .cdp_type = "sensors" } },
    .{ "gyroscope", Entry{ .status_name = "sensors", .state = .granted, .cdp_type = "sensors" } },
    .{ "magnetometer", Entry{ .status_name = "sensors", .state = .granted, .cdp_type = "sensors" } },
    .{ "screen-wake-lock", Entry{ .status_name = "screen_wake_lock", .state = .granted, .cdp_type = "wakeLockScreen", .feature = "screen-wake-lock" } },
    .{ "nfc", Entry{ .status_name = "nfc", .disabled = "Web NFC is not enabled.", .cdp_type = "nfc" } },
    .{ "display-capture", Entry{ .status_name = "display_capture", .cdp_type = "displayCapture", .feature = "display-capture" } },
    .{ "clipboard-read", Entry{ .status_name = "clipboard_read", .cdp_type = "clipboardReadWrite", .feature = "clipboard-read" } },
    .{ "clipboard-write", Entry{ .status_name = "clipboard_write", .state = .granted, .cdp_type = "clipboardSanitizedWrite", .feature = "clipboard-write" } },
    .{ "payment-handler", Entry{ .status_name = "payment_handler", .state = .granted, .cdp_type = "paymentHandler" } },
    .{ "idle-detection", Entry{ .status_name = "idle_detection", .cdp_type = "idleDetection", .feature = "idle-detection" } },
    .{ "periodic-background-sync", Entry{ .status_name = "periodic_background_sync", .state = .denied, .cdp_type = "periodicBackgroundSync" } },
    .{ "system-wake-lock", Entry{ .status_name = "system_wake_lock", .disabled = "System Wake Lock is not enabled.", .cdp_type = "wakeLockSystem" } },
    .{ "storage-access", Entry{ .status_name = "storage-access", .state = .granted, .cdp_type = "storageAccess", .in_iframe = .prompt } },
    .{ "window-management", Entry{ .status_name = "window-management", .cdp_type = "windowManagement", .feature = "window-management" } },
    .{ "local-fonts", Entry{ .status_name = "local_fonts", .cdp_type = "localFonts", .feature = "local-fonts" } },
    .{ "top-level-storage-access", Entry{ .status_name = "top-level-storage-access", .cdp_type = "topLevelStorageAccess" } },
    .{ "captured-surface-control", Entry{ .status_name = "captured-surface-control", .cdp_type = "capturedSurfaceControl", .feature = "captured-surface-control" } },
    .{ "keyboard-lock", Entry{ .status_name = "keyboard-lock", .state = .granted, .cdp_type = "keyboardLock" } },
    .{ "pointer-lock", Entry{ .status_name = "pointer-lock", .state = .granted, .cdp_type = "pointerLock" } },
    .{ "fullscreen", Entry{ .status_name = "fullscreen", .state = .denied, .cdp_type = "fullscreen" } },
    .{ "web-app-installation", Entry{ .status_name = "web-app-installation", .disabled = "The Web App Install API is not enabled.", .cdp_type = "webAppInstallation" } },
    .{ "local-network-access", Entry{ .status_name = "local-network-access", .cdp_type = "localNetworkAccess", .feature = "local-network-access" } },
    .{ "local-network", Entry{ .status_name = "local-network", .cdp_type = "localNetwork", .feature = "local-network" } },
    .{ "loopback-network", Entry{ .status_name = "loopback-network", .cdp_type = "loopbackNetwork", .feature = "loopback-network" } },
});

// Written out: a reason that starts with "Failed to" gets no operation prefix.
const descriptor_prefix = "Failed to execute 'query' on 'Permissions': Failed to read the 'name' property from 'PermissionDescriptor': ";

// Report the state set via CDP Browser.grantPermissions / setPermission, or
// the one a fresh Chrome profile has when unset.
pub fn query(_: *const Permissions, descriptor: js.Value, exec: *const Execution) !js.Promise {
    // A dictionary: undefined and null are an empty one.
    const obj: ?js.Object = if (descriptor.isUndefined() or descriptor.isNull())
        null
    else if (descriptor.isObject())
        descriptor.toObject()
    else
        return exec.js.fail(error.TypeError, "parameter 1 is not of type 'object'.", .{});

    const name_value = if (obj) |o| try o.get("name") else null;
    if (name_value == null or name_value.?.isUndefined()) {
        return exec.js.fail(error.TypeError, descriptor_prefix ++ "Required member is undefined.", .{});
    }
    const name = try name_value.?.toStringSlice();
    const entry = entries.get(name) orelse {
        return exec.js.fail(error.TypeError, descriptor_prefix ++ "The provided value '{s}' is not a valid enum value of type PermissionName.", .{name});
    };
    if (entry.disabled) |message| {
        return exec.js.fail(error.TypeError, "{s}", .{message});
    }
    if (std.mem.eql(u8, name, "push") and !try memberIsTrue(obj.?, "userVisibleOnly")) {
        return exec.js.fail(error.NotSupported, "Push Permission without userVisibleOnly:true isn't supported yet.", .{});
    }
    if (std.mem.eql(u8, name, "fullscreen") and !try memberIsTrue(obj.?, "allowWithoutGesture")) {
        return exec.js.fail(error.TypeError, "Fullscreen Permission only supports allowWithoutGesture:true.", .{});
    }
    if (std.mem.eql(u8, name, "top-level-storage-access")) {
        const origin = try obj.?.get("requestedOrigin");
        const text = if (origin.isUndefined()) "" else try origin.toStringSlice();
        if (!isHttpOrigin(text)) {
            return exec.js.fail(error.TypeError, "The requested origin is invalid.", .{});
        }
    }

    const arena = try exec.getArena(.tiny, "PermissionStatus");
    errdefer arena.release();

    const permissions = &exec.session.browser.permissions;
    const state = frameState(entry, exec) orelse
        permissions.get(name) orelse
        (if (entry.cdp_type) |t| permissions.get(t) else null) orelse
        (if (std.mem.eql(u8, name, "clipboard-write")) permissions.get("clipboardReadWrite") else null) orelse
        entry.state;
    const status = try exec._factory.eventTargetWithAllocator(arena.allocator(), PermissionStatus{
        ._arena = arena,
        ._proto = undefined,
        ._state = state,
        ._name = entry.status_name,
    });
    return exec.js.local.?.resolvePromise(status);
}

// What the document's place decides, before any grant: a feature its
// Permissions Policy doesn't allow is denied, and a document cross-origin
// to the top-level one has its own states for some.
fn frameState(entry: Entry, exec: *const Execution) ?State {
    const frame = PermissionsPolicy.executionFrame(exec) orelse return null;
    if (entry.feature) |feature| {
        if (!PermissionsPolicy.frameAllows(frame, feature)) return .denied;
    }
    if (entry.cross_origin) |state| {
        if (PermissionsPolicy.crossOriginToTop(frame)) return state;
    }
    if (entry.in_iframe) |state| {
        if (frame.parent != null) return state;
    }
    return null;
}

fn memberIsTrue(obj: js.Object, comptime member: []const u8) !bool {
    const value = try obj.get(member);
    return value.toBool();
}

fn isHttpOrigin(text: []const u8) bool {
    const rest = if (std.mem.startsWith(u8, text, "https://"))
        text["https://".len..]
    else if (std.mem.startsWith(u8, text, "http://"))
        text["http://".len..]
    else
        return false;
    return rest.len > 0 and rest[0] != '/';
}

pub const PermissionStatus = struct {
    _rc: lp.RC = .{},
    _arena: *lp.Arena,
    _proto: *EventTarget,
    _name: []const u8,
    _state: State,

    pub const Proto = EventTarget;

    pub fn deinit(self: *PermissionStatus, page: *Page) void {
        page.removeTarget(self._proto);
        self._arena.release();
    }

    pub fn releaseRef(self: *PermissionStatus, page: *Page) void {
        self._rc.release(self, page);
    }

    pub fn acquireRef(self: *PermissionStatus) void {
        self._rc.acquire();
    }

    pub fn asEventTarget(self: *PermissionStatus) *EventTarget {
        return self._proto;
    }

    fn getName(self: *const PermissionStatus) []const u8 {
        return self._name;
    }

    fn getState(self: *const PermissionStatus) []const u8 {
        return @tagName(self._state);
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(PermissionStatus);
        pub const Meta = struct {
            pub const name = "PermissionStatus";
            pub var class_id: bridge.ClassId = undefined;
        };
        pub const name = bridge.accessor(getName, null, .{});
        pub const state = bridge.accessor(getState, null, .{});
        pub const onchange = EventTarget.handlerAccessor(PermissionStatus, "change");
    };
};

pub const JsApi = struct {
    pub const bridge = js.Bridge(Permissions);

    pub const Meta = struct {
        pub const name = "Permissions";
        pub var class_id: bridge.ClassId = undefined;
        pub const empty_with_no_proto = true;
    };

    pub const query = bridge.function(Permissions.query, .{});
};
