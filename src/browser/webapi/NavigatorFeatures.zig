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

//! The navigator's device and platform objects that desktop Chrome on Linux
//! exposes, as it answers a page that has no user activation, no permission
//! granted and no device attached: no gamepad, HID, USB or serial device, no
//! XR session but inline, no WebGPU adapter, nothing on the clipboard a page
//! may read. Members are in Chrome's order.

const std = @import("std");
const js = @import("../js/js.zig");
const IteratorParent = @import("collections/iterator.zig").IteratorPrototype;

const DOMException = @import("DOMException.zig");
const DOMRect = @import("DOMRect.zig");
const EventTarget = @import("EventTarget.zig");
const GenericIterator = @import("collections/iterator.zig").Entry;
const Page = @import("../Page.zig");

const Execution = js.Execution;

pub fn registerTypes() []const type {
    return &.{
        Scheduling,
        UserActivation,
        DeprecatedStorageQuota,
        WindowControlsOverlay,
        Clipboard,
        CredentialsContainer,
        Credential,
        PublicKeyCredential,
        Keyboard,
        KeyboardLayoutMap,
        KeyboardLayoutMap.KeyIterator,
        KeyboardLayoutMap.ValueIterator,
        KeyboardLayoutMap.EntryIterator,
        NavigatorManagedData,
        VirtualKeyboard,
        WakeLock,
        WakeLockSentinel,
        GPU,
        WGSLLanguageFeatures,
        WGSLLanguageFeatures.ValueIterator,
        WGSLLanguageFeatures.EntryIterator,
        NavigatorLogin,
        Ink,
        DelegatedInkTrailPresenter,
        MediaCapabilities,
        DevicePosture,
        HID,
        USB,
        Serial,
        XRSystem,
        MediaSession,
        MediaMetadata,
        Presentation,
        StorageBucketManager,
        MediaKeySystemAccess,
    };
}

/// A promise rejected with a DOMException, as Chrome words it.
// Blink's message for a string that isn't one of an IDL enum's values.
fn enumError(exec: *const Execution, comptime prefix: []const u8, value: []const u8, comptime enum_name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(exec.call_arena, prefix ++ ": The provided value '{s}' is not a valid enum value of type " ++ enum_name ++ ".", .{value});
}

fn rejectDom(exec: *const Execution, comptime name: []const u8, comptime message: []const u8) js.Promise {
    var resolver = exec.js.local.?.createPromiseResolver();
    resolver.reject(name, DOMException.init(message, name));
    return resolver.promise();
}

/// A promise that never settles: what Chrome's are while it waits on a
/// permission prompt nobody answers.
fn pending(exec: *const Execution) js.Promise {
    return exec.js.local.?.createPromiseResolver().promise();
}

fn resolveUndefined(exec: *const Execution) !js.Promise {
    return exec.js.local.?.resolvePromise({});
}

fn resolveEmptyArray(exec: *const Execution) !js.Promise {
    const local = exec.js.local.?;
    return local.resolvePromise(local.newArray(0));
}

fn emptyRect(exec: *const Execution) !*DOMRect {
    return DOMRect.create(.{}, exec._factory);
}

// navigator.getGamepads(): Chrome's eight slots, none connected.
pub fn getGamepads(exec: *const Execution) !js.Array {
    const local = exec.js.local.?;
    const array = local.newArray(8);
    for (0..8) |i| {
        _ = try array.set(@intCast(i), null, .{});
    }
    return array;
}

pub const Scheduling = struct {
    _pad: bool = false,

    fn isInputPending(_: *const Scheduling, _: ?js.Value) bool {
        return false;
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(Scheduling);
        pub const Meta = struct {
            pub const name = "Scheduling";
            pub var class_id: bridge.ClassId = undefined;
        };
        pub const isInputPending = bridge.function(Scheduling.isInputPending, .{ .length = 0 });
    };
};

// The page has never had a user gesture.
pub const UserActivation = struct {
    _pad: bool = false,

    fn getHasBeenActive(_: *const UserActivation) bool {
        return false;
    }
    fn getIsActive(_: *const UserActivation) bool {
        return false;
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(UserActivation);
        pub const Meta = struct {
            pub const name = "UserActivation";
            pub var class_id: bridge.ClassId = undefined;
        };
        pub const hasBeenActive = bridge.accessor(UserActivation.getHasBeenActive, null, .{});
        pub const isActive = bridge.accessor(UserActivation.getIsActive, null, .{});
    };
};

// navigator.webkitTemporaryStorage / webkitPersistentStorage: the quota
// StorageManager.estimate() reports, nothing used.
pub const DeprecatedStorageQuota = struct {
    _pad: bool = false,

    pub const quota: u64 = 10 * 1024 * 1024 * 1024;

    fn queryUsageAndQuota(_: *const DeprecatedStorageQuota, callback: ?js.Function.Global, error_cb: ?js.Function.Global, exec: *const Execution) !void {
        if (error_cb) |cb| cb.release();
        const cb = callback orelse return;
        try QuotaCallback.schedule(exec, cb, 0, quota);
    }

    fn requestQuota(_: *const DeprecatedStorageQuota, requested: f64, callback: ?js.Function.Global, error_cb: ?js.Function.Global, exec: *const Execution) !void {
        if (error_cb) |cb| cb.release();
        const cb = callback orelse return;
        const granted: u64 = if (requested > 0) @intFromFloat(@min(requested, @as(f64, @floatFromInt(quota)))) else 0;
        try QuotaCallback.schedule(exec, cb, null, granted);
    }

    const QuotaCallback = struct {
        exec: *const Execution,
        callback: js.Function.Global,
        // null for requestQuota's callback, which only gets the quota
        usage: ?u64,
        quota: u64,

        fn schedule(exec: *const Execution, callback: js.Function.Global, usage: ?u64, granted: u64) !void {
            errdefer callback.release();
            const self = try exec._factory.create(QuotaCallback{
                .exec = exec,
                .callback = callback,
                .usage = usage,
                .quota = granted,
            });
            errdefer exec._factory.destroy(self);
            try exec.js.scheduler.add(self, run, 0, .{
                .name = "DeprecatedStorageQuota",
                .finalizer = cancelled,
            });
        }

        fn deinit(self: *QuotaCallback) void {
            self.callback.release();
            self.exec._factory.destroy(self);
        }

        fn cancelled(ctx: *anyopaque) void {
            const self: *QuotaCallback = @ptrCast(@alignCast(ctx));
            self.deinit();
        }

        fn run(ctx: *anyopaque) anyerror!?u32 {
            const self: *QuotaCallback = @ptrCast(@alignCast(ctx));
            defer self.deinit();

            var ls: js.Local.Scope = undefined;
            self.exec.js.localScope(&ls);
            defer ls.deinit();

            const callback = ls.toLocal(self.callback);
            if (self.usage) |usage| {
                callback.call(void, .{ usage, self.quota }) catch {};
            } else {
                callback.call(void, .{self.quota}) catch {};
            }
            ls.local.runMicrotasks();
            return null;
        }
    };

    pub const JsApi = struct {
        pub const bridge = js.Bridge(DeprecatedStorageQuota);
        pub const Meta = struct {
            pub const name = "DeprecatedStorageQuota";
            pub const no_interface_object = true;
            pub var class_id: bridge.ClassId = undefined;
        };
        pub const queryUsageAndQuota = bridge.function(DeprecatedStorageQuota.queryUsageAndQuota, .{ .length = 0 });
        pub const requestQuota = bridge.function(DeprecatedStorageQuota.requestQuota, .{ .length = 1 });
    };
};

// Not an installed app: no window controls overlay.
pub const WindowControlsOverlay = struct {
    pub const Proto = EventTarget;
    _proto: *EventTarget,

    pub fn init(exec: *const Execution) !*WindowControlsOverlay {
        return exec._factory.eventTarget(WindowControlsOverlay{ ._proto = undefined });
    }
    pub fn asEventTarget(self: *WindowControlsOverlay) *EventTarget {
        return self._proto;
    }
    fn getVisible(_: *const WindowControlsOverlay) bool {
        return false;
    }
    fn getTitlebarAreaRect(_: *const WindowControlsOverlay, exec: *const Execution) !*DOMRect {
        return emptyRect(exec);
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(WindowControlsOverlay);
        pub const Meta = struct {
            pub const name = "WindowControlsOverlay";
            pub var class_id: bridge.ClassId = undefined;
        };
        pub const visible = bridge.accessor(WindowControlsOverlay.getVisible, null, .{});
        pub const ongeometrychange = EventTarget.handlerAccessor(WindowControlsOverlay, "geometrychange");
        pub const getTitlebarAreaRect = bridge.function(WindowControlsOverlay.getTitlebarAreaRect, .{});
    };
};

// The page never has focus, so Chrome refuses writes; a read waits on its
// permission prompt.
pub const Clipboard = struct {
    pub const Proto = EventTarget;
    _proto: *EventTarget,

    pub fn init(exec: *const Execution) !*Clipboard {
        return exec._factory.eventTarget(Clipboard{ ._proto = undefined });
    }
    pub fn asEventTarget(self: *Clipboard) *EventTarget {
        return self._proto;
    }
    fn read(_: *const Clipboard, _: ?js.Value, exec: *const Execution) js.Promise {
        return pending(exec);
    }
    fn readText(_: *const Clipboard, exec: *const Execution) js.Promise {
        return pending(exec);
    }
    fn write(_: *const Clipboard, _: js.Value, exec: *const Execution) js.Promise {
        return rejectDom(exec, "NotAllowedError", "Failed to execute 'write' on 'Clipboard': Document is not focused.");
    }
    fn writeText(_: *const Clipboard, _: []const u8, exec: *const Execution) js.Promise {
        return rejectDom(exec, "NotAllowedError", "Failed to execute 'writeText' on 'Clipboard': Document is not focused.");
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(Clipboard);
        pub const Meta = struct {
            pub const name = "Clipboard";
            pub var class_id: bridge.ClassId = undefined;
        };
        pub const onclipboardchange = EventTarget.handlerAccessor(Clipboard, "clipboardchange");
        pub const read = bridge.function(Clipboard.read, .{ .length = 0 });
        pub const readText = bridge.function(Clipboard.readText, .{});
        pub const write = bridge.function(Clipboard.write, .{});
        pub const writeText = bridge.function(Clipboard.writeText, .{});
    };
};

pub const CredentialsContainer = struct {
    _pad: bool = false,

    // Which of a request's credential types are present.
    const Kind = enum { none, password, other };

    fn kind(options: ?js.Object) !Kind {
        const o = options orelse return .none;
        var found: Kind = .none;
        inline for (.{ "publicKey", "identity", "otp", "federated", "digital" }) |key| {
            const value = try o.get(key);
            if (!value.isUndefined()) found = .other;
        }
        if (found == .none) {
            const password = try o.get("password");
            if (!password.isUndefined() and password.toBool()) found = .password;
        }
        return found;
    }

    fn get(_: *const CredentialsContainer, options: ?js.Object, exec: *const Execution) !js.Promise {
        return switch (try kind(options)) {
            .none => rejectDom(exec, "NotSupportedError", "No credential type was specified in the request."),
            // No password is saved for the site.
            .password => exec.js.local.?.resolvePromise(null),
            // A passkey, OTP or identity request waits on its UI.
            .other => pending(exec),
        };
    }

    fn create(_: *const CredentialsContainer, options: ?js.Object, exec: *const Execution) !js.Promise {
        return switch (try kind(options)) {
            .none => rejectDom(exec, "NotSupportedError", "No credential type was specified in the request."),
            .password, .other => pending(exec),
        };
    }

    fn store(_: *const CredentialsContainer, _: js.Value, exec: *const Execution) !js.Promise {
        return resolveUndefined(exec);
    }

    fn preventSilentAccess(_: *const CredentialsContainer, exec: *const Execution) !js.Promise {
        return resolveUndefined(exec);
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(CredentialsContainer);
        pub const Meta = struct {
            pub const name = "CredentialsContainer";
            pub var class_id: bridge.ClassId = undefined;
        };
        pub const create = bridge.function(CredentialsContainer.create, .{ .length = 0 });
        pub const get = bridge.function(CredentialsContainer.get, .{ .length = 0 });
        pub const preventSilentAccess = bridge.function(CredentialsContainer.preventSilentAccess, .{});
        pub const store = bridge.function(CredentialsContainer.store, .{});
    };
};

// Never instantiated: no credential is ever returned.
pub const Credential = struct {
    _id: []const u8 = "",
    _type: []const u8 = "",

    fn getId(self: *const Credential) []const u8 {
        return self._id;
    }
    fn getType(self: *const Credential) []const u8 {
        return self._type;
    }
    fn isConditionalMediationAvailable(exec: *const Execution) !js.Promise {
        return exec.js.local.?.resolvePromise(true);
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(Credential);
        pub const Meta = struct {
            pub const name = "Credential";
            pub var class_id: bridge.ClassId = undefined;
        };
        pub const id = bridge.accessor(Credential.getId, null, .{});
        pub const @"type" = bridge.accessor(Credential.getType, null, .{});
        pub const isConditionalMediationAvailable = bridge.function(Credential.isConditionalMediationAvailable, .{ .static = true });
    };
};

// WebAuthn on a Linux desktop: no platform authenticator, but passkeys from a
// phone (hybrid) and conditional mediation work.
pub const PublicKeyCredential = struct {
    pub const Proto = Credential;
    _proto: *Credential,

    fn getRawId(_: *const PublicKeyCredential) ?js.Value {
        return null;
    }
    fn getResponse(_: *const PublicKeyCredential) ?js.Value {
        return null;
    }
    fn getAuthenticatorAttachment(_: *const PublicKeyCredential) ?[]const u8 {
        return null;
    }
    fn getClientExtensionResults(_: *const PublicKeyCredential, exec: *const Execution) js.Object {
        return exec.js.local.?.newObject();
    }
    fn toJSON(_: *const PublicKeyCredential, exec: *const Execution) js.Object {
        return exec.js.local.?.newObject();
    }

    fn isUserVerifyingPlatformAuthenticatorAvailable(exec: *const Execution) !js.Promise {
        return exec.js.local.?.resolvePromise(false);
    }
    fn isConditionalMediationAvailable(exec: *const Execution) !js.Promise {
        return exec.js.local.?.resolvePromise(true);
    }

    // Chrome 155's, in its (sorted) order.
    const client_capabilities = [_]struct { []const u8, bool }{
        .{ "conditionalCreate", true },
        .{ "conditionalGet", true },
        .{ "extension:appid", true },
        .{ "extension:appidExclude", true },
        .{ "extension:cmtgKey", false },
        .{ "extension:credBlob", true },
        .{ "extension:credProps", true },
        .{ "extension:credentialProtectionPolicy", true },
        .{ "extension:crossDeviceFallbackUrl", false },
        .{ "extension:enforceCredentialProtectionPolicy", true },
        .{ "extension:getCredBlob", true },
        .{ "extension:hmacCreateSecret", true },
        .{ "extension:largeBlob", true },
        .{ "extension:minPinLength", true },
        .{ "extension:payment", false },
        .{ "extension:prf", true },
        .{ "hybridTransport", true },
        .{ "immediateGet", true },
        .{ "passkeyPlatformAuthenticator", true },
        .{ "relatedOrigins", true },
        .{ "signalAllAcceptedCredentials", true },
        .{ "signalCurrentUserDetails", true },
        .{ "signalUnknownCredential", true },
        .{ "userVerifyingPlatformAuthenticator", false },
    };

    fn getClientCapabilities(exec: *const Execution) !js.Promise {
        const local = exec.js.local.?;
        const result = local.newObject();
        for (client_capabilities) |c| {
            _ = try result.set(c[0], c[1], .{});
        }
        return local.resolvePromise(result);
    }

    fn parseOptionsFromJSON(_: js.Value) !void {
        return error.NotSupported;
    }

    fn signal(_: js.Value, exec: *const Execution) !js.Promise {
        return resolveUndefined(exec);
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(PublicKeyCredential);
        pub const Meta = struct {
            pub const name = "PublicKeyCredential";
            pub var class_id: bridge.ClassId = undefined;
        };
        pub const rawId = bridge.accessor(PublicKeyCredential.getRawId, null, .{});
        pub const response = bridge.accessor(PublicKeyCredential.getResponse, null, .{});
        pub const authenticatorAttachment = bridge.accessor(PublicKeyCredential.getAuthenticatorAttachment, null, .{});
        pub const getClientExtensionResults = bridge.function(PublicKeyCredential.getClientExtensionResults, .{});
        pub const toJSON = bridge.function(PublicKeyCredential.toJSON, .{});

        pub const getClientCapabilities = bridge.function(PublicKeyCredential.getClientCapabilities, .{ .static = true });
        pub const isConditionalMediationAvailable = bridge.function(PublicKeyCredential.isConditionalMediationAvailable, .{ .static = true });
        pub const isUserVerifyingPlatformAuthenticatorAvailable = bridge.function(PublicKeyCredential.isUserVerifyingPlatformAuthenticatorAvailable, .{ .static = true });
        pub const parseCreationOptionsFromJSON = bridge.function(PublicKeyCredential.parseOptionsFromJSON, .{ .static = true });
        pub const parseRequestOptionsFromJSON = bridge.function(PublicKeyCredential.parseOptionsFromJSON, .{ .static = true });
        pub const signalAllAcceptedCredentials = bridge.function(PublicKeyCredential.signal, .{ .static = true });
        pub const signalCurrentUserDetails = bridge.function(PublicKeyCredential.signal, .{ .static = true });
        pub const signalUnknownCredential = bridge.function(PublicKeyCredential.signal, .{ .static = true });
    };
};

pub const Keyboard = struct {
    _pad: bool = false,

    fn getLayoutMap(_: *const Keyboard, exec: *const Execution) !js.Promise {
        const map = try exec._factory.create(KeyboardLayoutMap{});
        return exec.js.local.?.resolvePromise(map);
    }
    // Only in fullscreen.
    fn lock(_: *const Keyboard, _: ?js.Value, exec: *const Execution) js.Promise {
        return rejectDom(exec, "InvalidStateError", "Failed to execute 'lock' on 'Keyboard': Keyboard lock is only supported in fullscreen mode.");
    }
    fn unlock(_: *const Keyboard) void {}

    pub const JsApi = struct {
        pub const bridge = js.Bridge(Keyboard);
        pub const Meta = struct {
            pub const name = "Keyboard";
            pub var class_id: bridge.ClassId = undefined;
        };
        pub const getLayoutMap = bridge.function(Keyboard.getLayoutMap, .{});
        pub const lock = bridge.function(Keyboard.lock, .{ .length = 0 });
        pub const unlock = bridge.function(Keyboard.unlock, .{});
    };
};

// A US keyboard, in the order Chrome's map iterates.
pub const KeyboardLayoutMap = struct {
    _pad: bool = false,

    const layout = [_]struct { []const u8, []const u8 }{
        .{ "KeyK", "k" },          .{ "KeyG", "g" },   .{ "Digit2", "2" },       .{ "Digit0", "0" },
        .{ "KeyV", "v" },          .{ "KeyA", "a" },   .{ "Backquote", "`" },    .{ "KeyL", "l" },
        .{ "IntlBackslash", "<" }, .{ "Quote", "'" },  .{ "KeyW", "w" },         .{ "Digit8", "8" },
        .{ "KeyM", "m" },          .{ "KeyH", "h" },   .{ "Period", "." },       .{ "Digit7", "7" },
        .{ "Digit1", "1" },        .{ "KeyP", "p" },   .{ "KeyD", "d" },         .{ "KeyF", "f" },
        .{ "KeyO", "o" },          .{ "KeyQ", "q" },   .{ "KeyC", "c" },         .{ "KeyN", "n" },
        .{ "BracketLeft", "[" },   .{ "KeyZ", "z" },   .{ "KeyY", "y" },         .{ "Digit3", "3" },
        .{ "Digit6", "6" },        .{ "Digit5", "5" }, .{ "KeyX", "x" },         .{ "Slash", "/" },
        .{ "Backslash", "\\" },    .{ "Comma", "," },  .{ "Minus", "-" },        .{ "Digit4", "4" },
        .{ "KeyB", "b" },          .{ "KeyT", "t" },   .{ "Digit9", "9" },       .{ "KeyS", "s" },
        .{ "KeyI", "i" },          .{ "KeyU", "u" },   .{ "Equal", "=" },        .{ "KeyJ", "j" },
        .{ "Semicolon", ";" },     .{ "KeyR", "r" },   .{ "BracketRight", "]" }, .{ "KeyE", "e" },
    };

    fn find(code: []const u8) ?[]const u8 {
        for (layout) |entry| {
            if (std.mem.eql(u8, entry[0], code)) return entry[1];
        }
        return null;
    }

    fn getSize(_: *const KeyboardLayoutMap) u32 {
        return layout.len;
    }
    fn get(_: *const KeyboardLayoutMap, code: []const u8) ?[]const u8 {
        return find(code);
    }
    fn has(_: *const KeyboardLayoutMap, code: []const u8) bool {
        return find(code) != null;
    }
    fn keys(self: *KeyboardLayoutMap, exec: *const Execution) !*KeyboardLayoutMap.KeyIterator {
        return .init(.{ .map = self }, exec);
    }
    fn values(self: *KeyboardLayoutMap, exec: *const Execution) !*KeyboardLayoutMap.ValueIterator {
        return .init(.{ .map = self }, exec);
    }
    fn entries(self: *KeyboardLayoutMap, exec: *const Execution) !*KeyboardLayoutMap.EntryIterator {
        return .init(.{ .map = self }, exec);
    }
    fn forEach(self: *KeyboardLayoutMap, cb_: js.Function, js_this_: ?js.Object) !void {
        const cb = if (js_this_) |js_this| try cb_.withThis(js_this) else cb_;
        for (layout) |entry| {
            var caught: js.TryCatch.Caught = .{};
            cb.tryCall(void, .{ entry[1], entry[0], self }, &caught) catch {};
        }
    }

    pub const Iterator = struct {
        pub const iterator_tag = "KeyboardLayoutMap Iterator";
        pub const iterator_parent: IteratorParent = .map;

        index: usize = 0,
        map: *KeyboardLayoutMap,

        pub const Entry = struct { []const u8, []const u8 };

        pub fn next(self: *Iterator, _: *const Execution) ?Entry {
            if (self.index >= layout.len) return null;
            defer self.index += 1;
            return .{ layout[self.index][0], layout[self.index][1] };
        }
    };

    pub const KeyIterator = GenericIterator(Iterator, "0");
    pub const ValueIterator = GenericIterator(Iterator, "1");
    pub const EntryIterator = GenericIterator(Iterator, null);

    pub const JsApi = struct {
        pub const bridge = js.Bridge(KeyboardLayoutMap);
        pub const Meta = struct {
            pub const name = "KeyboardLayoutMap";
            pub var class_id: bridge.ClassId = undefined;
        };
        pub const size = bridge.accessor(KeyboardLayoutMap.getSize, null, .{});
        pub const entries = bridge.function(KeyboardLayoutMap.entries, .{});
        pub const forEach = bridge.function(KeyboardLayoutMap.forEach, .{});
        pub const get = bridge.function(KeyboardLayoutMap.get, .{ .null_as_undefined = true });
        pub const has = bridge.function(KeyboardLayoutMap.has, .{});
        pub const keys = bridge.function(KeyboardLayoutMap.keys, .{});
        pub const values = bridge.function(KeyboardLayoutMap.values, .{});
        pub const symbol_iterator = bridge.iterator(KeyboardLayoutMap.entries, .{});
    };
};

// Not a managed (kiosk or enterprise-installed) app.
pub const NavigatorManagedData = struct {
    pub const Proto = EventTarget;
    _proto: *EventTarget,

    pub fn init(exec: *const Execution) !*NavigatorManagedData {
        return exec._factory.eventTarget(NavigatorManagedData{ ._proto = undefined });
    }
    pub fn asEventTarget(self: *NavigatorManagedData) *EventTarget {
        return self._proto;
    }
    fn getManagedConfiguration(_: *const NavigatorManagedData, _: js.Value, exec: *const Execution) js.Promise {
        return rejectDom(exec, "NotAllowedError", "Managed configuration is empty. This API is available only for managed apps.");
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(NavigatorManagedData);
        pub const Meta = struct {
            pub const name = "NavigatorManagedData";
            pub var class_id: bridge.ClassId = undefined;
        };
        pub const onmanagedconfigurationchange = EventTarget.handlerAccessor(NavigatorManagedData, "managedconfigurationchange");
        pub const getManagedConfiguration = bridge.function(NavigatorManagedData.getManagedConfiguration, .{});
    };
};

// A desktop: no on-screen keyboard.
pub const VirtualKeyboard = struct {
    pub const Proto = EventTarget;
    _proto: *EventTarget,
    _overlays_content: bool = false,

    pub fn init(exec: *const Execution) !*VirtualKeyboard {
        return exec._factory.eventTarget(VirtualKeyboard{ ._proto = undefined });
    }
    pub fn asEventTarget(self: *VirtualKeyboard) *EventTarget {
        return self._proto;
    }
    fn getBoundingRect(_: *const VirtualKeyboard, exec: *const Execution) !*DOMRect {
        return emptyRect(exec);
    }
    fn getOverlaysContent(self: *const VirtualKeyboard) bool {
        return self._overlays_content;
    }
    fn setOverlaysContent(self: *VirtualKeyboard, value: bool) void {
        self._overlays_content = value;
    }
    fn hide(_: *const VirtualKeyboard) void {}
    fn show(_: *const VirtualKeyboard) void {}

    pub const JsApi = struct {
        pub const bridge = js.Bridge(VirtualKeyboard);
        pub const Meta = struct {
            pub const name = "VirtualKeyboard";
            pub var class_id: bridge.ClassId = undefined;
        };
        pub const boundingRect = bridge.accessor(VirtualKeyboard.getBoundingRect, null, .{});
        pub const overlaysContent = bridge.accessor(VirtualKeyboard.getOverlaysContent, VirtualKeyboard.setOverlaysContent, .{});
        pub const ongeometrychange = EventTarget.handlerAccessor(VirtualKeyboard, "geometrychange");
        pub const hide = bridge.function(VirtualKeyboard.hide, .{});
        pub const show = bridge.function(VirtualKeyboard.show, .{});
    };
};

// A visible document gets its screen wake lock.
pub const WakeLock = struct {
    _pad: bool = false,

    fn request(_: *const WakeLock, kind: ?[]const u8, exec: *const Execution) !js.Promise {
        const t = kind orelse "screen";
        if (!std.mem.eql(u8, t, "screen")) {
            return exec.js.local.?.rejectPromise(.{ .type_error = try enumError(exec, "Failed to execute 'request' on 'WakeLock'", t, "WakeLockType") });
        }
        const sentinel = try exec._factory.eventTarget(WakeLockSentinel{ ._proto = undefined });
        return exec.js.local.?.resolvePromise(sentinel);
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(WakeLock);
        pub const Meta = struct {
            pub const name = "WakeLock";
            pub var class_id: bridge.ClassId = undefined;
        };
        pub const request = bridge.function(WakeLock.request, .{ .length = 0 });
    };
};

pub const WakeLockSentinel = struct {
    pub const Proto = EventTarget;
    _proto: *EventTarget,
    _released: bool = false,

    pub fn asEventTarget(self: *WakeLockSentinel) *EventTarget {
        return self._proto;
    }
    fn getReleased(self: *const WakeLockSentinel) bool {
        return self._released;
    }
    fn getType(_: *const WakeLockSentinel) []const u8 {
        return "screen";
    }
    fn release(self: *WakeLockSentinel, exec: *const Execution) !js.Promise {
        self._released = true;
        return resolveUndefined(exec);
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(WakeLockSentinel);
        pub const Meta = struct {
            pub const name = "WakeLockSentinel";
            pub var class_id: bridge.ClassId = undefined;
        };
        pub const onrelease = EventTarget.handlerAccessor(WakeLockSentinel, "release");
        pub const released = bridge.accessor(WakeLockSentinel.getReleased, null, .{});
        pub const @"type" = bridge.accessor(WakeLockSentinel.getType, null, .{});
        pub const release = bridge.function(WakeLockSentinel.release, .{});
    };
};

// WebGPU without an adapter: what Chrome on Linux reports where its GPU
// isn't allowed for WebGPU.
pub const GPU = struct {
    _features: ?*WGSLLanguageFeatures = null,

    fn getWgslLanguageFeatures(self: *GPU, exec: *const Execution) !*WGSLLanguageFeatures {
        if (self._features) |f| return f;
        const f = try exec._factory.create(WGSLLanguageFeatures{});
        self._features = f;
        return f;
    }
    fn getPreferredCanvasFormat(_: *const GPU) []const u8 {
        return "rgba8unorm";
    }
    fn requestAdapter(_: *const GPU, _: ?js.Value, exec: *const Execution) !js.Promise {
        return exec.js.local.?.resolvePromise(null);
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(GPU);
        pub const Meta = struct {
            pub const name = "GPU";
            pub var class_id: bridge.ClassId = undefined;
        };
        pub const wgslLanguageFeatures = bridge.accessor(GPU.getWgslLanguageFeatures, null, .{});
        pub const getPreferredCanvasFormat = bridge.function(GPU.getPreferredCanvasFormat, .{});
        pub const requestAdapter = bridge.function(GPU.requestAdapter, .{ .length = 0 });
    };
};

pub const WGSLLanguageFeatures = struct {
    _pad: bool = false,

    const features = [_][]const u8{
        "buffer_view",
        "immediate_address_space",
        "linear_indexing",
        "packed_4x8_integer_dot_product",
        "pointer_composite_access",
        "readonly_and_readwrite_storage_textures",
        "subgroup_id",
        "subgroup_uniformity",
        "swizzle_assignment",
        "texture_and_sampler_let",
        "texture_formats_tier1",
        "uniform_buffer_standard_layout",
        "unrestricted_pointer_parameters",
    };

    fn getSize(_: *const WGSLLanguageFeatures) u32 {
        return features.len;
    }
    fn has(_: *const WGSLLanguageFeatures, name: []const u8) bool {
        for (features) |f| {
            if (std.mem.eql(u8, f, name)) return true;
        }
        return false;
    }
    fn values(self: *WGSLLanguageFeatures, exec: *const Execution) !*WGSLLanguageFeatures.ValueIterator {
        return .init(.{ .set = self }, exec);
    }
    fn entries(self: *WGSLLanguageFeatures, exec: *const Execution) !*WGSLLanguageFeatures.EntryIterator {
        return .init(.{ .set = self }, exec);
    }
    fn forEach(self: *WGSLLanguageFeatures, cb_: js.Function, js_this_: ?js.Object) !void {
        const cb = if (js_this_) |js_this| try cb_.withThis(js_this) else cb_;
        for (features) |f| {
            var caught: js.TryCatch.Caught = .{};
            cb.tryCall(void, .{ f, f, self }, &caught) catch {};
        }
    }

    pub const Iterator = struct {
        pub const iterator_tag = "WGSLLanguageFeatures Iterator";
        pub const iterator_parent: IteratorParent = .set;

        index: usize = 0,
        set: *WGSLLanguageFeatures,

        pub const Entry = struct { []const u8, []const u8 };

        pub fn next(self: *Iterator, _: *const Execution) ?Entry {
            if (self.index >= features.len) return null;
            defer self.index += 1;
            return .{ features[self.index], features[self.index] };
        }
    };

    pub const ValueIterator = GenericIterator(Iterator, "0");
    pub const EntryIterator = GenericIterator(Iterator, null);

    pub const JsApi = struct {
        pub const bridge = js.Bridge(WGSLLanguageFeatures);
        pub const Meta = struct {
            pub const name = "WGSLLanguageFeatures";
            pub var class_id: bridge.ClassId = undefined;
        };
        pub const size = bridge.accessor(WGSLLanguageFeatures.getSize, null, .{});
        pub const entries = bridge.function(WGSLLanguageFeatures.entries, .{});
        pub const forEach = bridge.function(WGSLLanguageFeatures.forEach, .{});
        pub const has = bridge.function(WGSLLanguageFeatures.has, .{});
        pub const keys = bridge.function(WGSLLanguageFeatures.values, .{});
        pub const values = bridge.function(WGSLLanguageFeatures.values, .{});
        pub const symbol_iterator = bridge.iterator(WGSLLanguageFeatures.values, .{});
    };
};

// FedCM's login status.
pub const NavigatorLogin = struct {
    _pad: bool = false,

    fn setStatus(_: *const NavigatorLogin, _: []const u8, exec: *const Execution) !js.Promise {
        return resolveUndefined(exec);
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(NavigatorLogin);
        pub const Meta = struct {
            pub const name = "NavigatorLogin";
            pub var class_id: bridge.ClassId = undefined;
        };
        pub const setStatus = bridge.function(NavigatorLogin.setStatus, .{});
    };
};

pub const Ink = struct {
    _pad: bool = false,

    fn requestPresenter(_: *const Ink, _: ?js.Value, exec: *const Execution) !js.Promise {
        const presenter = try exec._factory.create(DelegatedInkTrailPresenter{});
        return exec.js.local.?.resolvePromise(presenter);
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(Ink);
        pub const Meta = struct {
            pub const name = "Ink";
            pub var class_id: bridge.ClassId = undefined;
        };
        pub const requestPresenter = bridge.function(Ink.requestPresenter, .{ .length = 0 });
    };
};

pub const DelegatedInkTrailPresenter = struct {
    _pad: bool = false,

    fn getPresentationArea(_: *const DelegatedInkTrailPresenter) ?js.Value {
        return null;
    }
    fn updateInkTrailStartPoint(_: *const DelegatedInkTrailPresenter, _: js.Value, _: js.Value) void {}

    pub const JsApi = struct {
        pub const bridge = js.Bridge(DelegatedInkTrailPresenter);
        pub const Meta = struct {
            pub const name = "DelegatedInkTrailPresenter";
            pub var class_id: bridge.ClassId = undefined;
        };
        pub const presentationArea = bridge.accessor(DelegatedInkTrailPresenter.getPresentationArea, null, .{});
        pub const updateInkTrailStartPoint = bridge.function(DelegatedInkTrailPresenter.updateInkTrailStartPoint, .{});
    };
};

// What Chrome's software decoders on Linux report: no hardware decode (so
// video is never power efficient), no HEVC, and the short "vp9" codec string
// unsupported (only vp09.*).
pub const MediaCapabilities = struct {
    _pad: bool = false,

    const Support = struct { supported: bool, smooth: bool, power_efficient: bool };

    const unsupported: Support = .{ .supported = false, .smooth = false, .power_efficient = false };

    fn codecOf(content_type: []const u8) []const u8 {
        const i = std.mem.find(u8, content_type, "codecs=") orelse return "";
        var codec = std.mem.trim(u8, content_type[i + 7 ..], " \t\"'");
        if (std.mem.findAny(u8, codec, ",\"' ;")) |end| codec = codec[0..end];
        return codec;
    }

    fn startsWithAny(value: []const u8, comptime prefixes: []const []const u8) bool {
        inline for (prefixes) |p| {
            if (std.ascii.startsWithIgnoreCase(value, p)) return true;
        }
        return false;
    }

    fn videoSupport(content_type: []const u8, webrtc: bool) Support {
        if (webrtc) {
            const t = if (std.mem.findScalar(u8, content_type, '/')) |i| content_type[i + 1 ..] else content_type;
            if (startsWithAny(t, &.{ "VP8", "VP9", "H264", "AV1" })) {
                return .{ .supported = true, .smooth = true, .power_efficient = false };
            }
            return unsupported;
        }
        const codec = codecOf(content_type);
        if (startsWithAny(codec, &.{ "avc1.", "avc3.", "vp09.", "av01." }) or std.ascii.eqlIgnoreCase(codec, "vp8")) {
            return .{ .supported = true, .smooth = true, .power_efficient = false };
        }
        return unsupported;
    }

    fn audioSupport(content_type: []const u8, webrtc: bool) Support {
        if (webrtc) {
            const t = if (std.mem.findScalar(u8, content_type, '/')) |i| content_type[i + 1 ..] else content_type;
            if (startsWithAny(t, &.{ "opus", "PCMU", "PCMA", "G722", "red" })) {
                return .{ .supported = true, .smooth = true, .power_efficient = true };
            }
            return unsupported;
        }
        const codec = codecOf(content_type);
        const mime = content_type[0 .. std.mem.findScalar(u8, content_type, ';') orelse content_type.len];
        const ok = startsWithAny(codec, &.{ "mp4a.40.", "opus", "vorbis", "flac", "mp3" }) or
            (codec.len == 0 and startsWithAny(mime, &.{ "audio/mpeg", "audio/mp3", "audio/flac", "audio/wav", "audio/ogg" }));
        if (ok) {
            return .{ .supported = true, .smooth = true, .power_efficient = true };
        }
        return unsupported;
    }

    fn info(config: js.Object, comptime decoding: bool) !Support {
        const kind_value = try config.get("type");
        if (kind_value.isUndefined()) return error.TypeError;
        const kind = try kind_value.toStringSlice();
        const webrtc = std.mem.eql(u8, kind, "webrtc");
        if (decoding) {
            if (!webrtc and !std.mem.eql(u8, kind, "file") and !std.mem.eql(u8, kind, "media-source")) return error.TypeError;
        } else if (!webrtc) {
            return error.TypeError;
        }

        var support: Support = .{ .supported = true, .smooth = true, .power_efficient = true };
        var any = false;
        const video = try config.get("video");
        if (video.isObject()) {
            any = true;
            const ct = try (try video.toObject().get("contentType")).toStringSlice();
            const v = videoSupport(ct, webrtc);
            support = v;
        }
        const audio = try config.get("audio");
        if (audio.isObject()) {
            any = true;
            const ct = try (try audio.toObject().get("contentType")).toStringSlice();
            const a = audioSupport(ct, webrtc);
            support.supported = support.supported and a.supported;
            support.smooth = support.smooth and a.smooth;
            support.power_efficient = support.power_efficient and a.power_efficient;
        }
        if (!any) return error.TypeError;
        if (!support.supported) return unsupported;
        return support;
    }

    fn resolveInfo(exec: *const Execution, support: Support, comptime decoding: bool) !js.Promise {
        const local = exec.js.local.?;
        const object = local.newObject();
        _ = try object.set("powerEfficient", support.power_efficient, .{});
        _ = try object.set("smooth", support.smooth, .{});
        _ = try object.set("supported", support.supported, .{});
        if (decoding) {
            _ = try object.set("keySystemAccess", null, .{});
        }
        return local.resolvePromise(object);
    }

    fn decodingInfo(_: *const MediaCapabilities, config: js.Object, exec: *const Execution) !js.Promise {
        const support = info(config, true) catch {
            return exec.js.local.?.rejectPromise(.{ .type_error = "Failed to execute 'decodingInfo' on 'MediaCapabilities': The provided value is not of type 'MediaDecodingConfiguration'." });
        };
        return resolveInfo(exec, support, true);
    }

    fn encodingInfo(_: *const MediaCapabilities, config: js.Object, exec: *const Execution) !js.Promise {
        const support = info(config, false) catch {
            const kind = config.get("type") catch null;
            const text = if (kind) |k| k.toStringSlice() catch "" else "";
            return exec.js.local.?.rejectPromise(.{ .type_error = try enumError(exec, "Failed to execute 'encodingInfo' on 'MediaCapabilities'", text, "MediaEncodingType") });
        };
        return resolveInfo(exec, support, false);
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(MediaCapabilities);
        pub const Meta = struct {
            pub const name = "MediaCapabilities";
            pub var class_id: bridge.ClassId = undefined;
        };
        pub const decodingInfo = bridge.function(MediaCapabilities.decodingInfo, .{});
        pub const encodingInfo = bridge.function(MediaCapabilities.encodingInfo, .{});
    };
};

pub const DevicePosture = struct {
    pub const Proto = EventTarget;
    _proto: *EventTarget,

    pub fn init(exec: *const Execution) !*DevicePosture {
        return exec._factory.eventTarget(DevicePosture{ ._proto = undefined });
    }
    pub fn asEventTarget(self: *DevicePosture) *EventTarget {
        return self._proto;
    }
    fn getType(_: *const DevicePosture) []const u8 {
        return "continuous";
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(DevicePosture);
        pub const Meta = struct {
            pub const name = "DevicePosture";
            pub var class_id: bridge.ClassId = undefined;
        };
        pub const @"type" = bridge.accessor(DevicePosture.getType, null, .{});
        pub const onchange = EventTarget.handlerAccessor(DevicePosture, "change");
    };
};

/// WebHID, WebUSB and Web Serial: nothing paired, and a chooser only opens
/// for a user gesture.
fn DeviceApi(comptime iface: []const u8, comptime list: [:0]const u8, comptime request: [:0]const u8) type {
    return struct {
        const Self = @This();

        pub const Proto = EventTarget;
        _proto: *EventTarget,

        pub fn init(exec: *const Execution) !*Self {
            return exec._factory.eventTarget(Self{ ._proto = undefined });
        }
        pub fn asEventTarget(self: *Self) *EventTarget {
            return self._proto;
        }
        fn getDevices(_: *const Self, exec: *const Execution) !js.Promise {
            return resolveEmptyArray(exec);
        }
        fn requestDevice(_: *const Self, _: ?js.Value, exec: *const Execution) js.Promise {
            return rejectDom(exec, "SecurityError", "Failed to execute '" ++ request ++ "' on '" ++ iface ++ "': Must be handling a user gesture to show a permission request.");
        }

        pub const JsApi = struct {
            pub const bridge = js.Bridge(Self);
            pub const Meta = struct {
                pub const name = iface;
                pub var class_id: bridge.ClassId = undefined;
                // In Chrome the request method follows the constructor.
                pub const constructor_after = "list_devices";
            };
            pub const onconnect = EventTarget.handlerAccessor(Self, "connect");
            pub const ondisconnect = EventTarget.handlerAccessor(Self, "disconnect");
            pub const list_devices = bridge.function(Self.getDevices, .{ .js_name = list });
            pub const request_device = bridge.function(Self.requestDevice, .{
                .js_name = request,
                .length = if (std.mem.eql(u8, request, "requestPort")) 0 else 1,
            });
        };
    };
}

pub const HID = DeviceApi("HID", "getDevices", "requestDevice");
pub const USB = DeviceApi("USB", "getDevices", "requestDevice");
pub const Serial = DeviceApi("Serial", "getPorts", "requestPort");

// WebXR without a headset: only inline sessions.
pub const XRSystem = struct {
    pub const Proto = EventTarget;
    _proto: *EventTarget,

    pub fn init(exec: *const Execution) !*XRSystem {
        return exec._factory.eventTarget(XRSystem{ ._proto = undefined });
    }
    pub fn asEventTarget(self: *XRSystem) *EventTarget {
        return self._proto;
    }
    fn isSessionSupported(_: *const XRSystem, mode: []const u8, exec: *const Execution) !js.Promise {
        const local = exec.js.local.?;
        if (std.mem.eql(u8, mode, "inline")) return local.resolvePromise(true);
        if (std.mem.eql(u8, mode, "immersive-vr") or std.mem.eql(u8, mode, "immersive-ar")) return local.resolvePromise(false);
        return local.rejectPromise(.{ .type_error = try enumError(exec, "Failed to execute 'isSessionSupported' on 'XRSystem'", mode, "XRSessionMode") });
    }
    fn requestSession(_: *const XRSystem, _: []const u8, _: ?js.Value, exec: *const Execution) js.Promise {
        return rejectDom(exec, "NotSupportedError", "The specified session configuration is not supported.");
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(XRSystem);
        pub const Meta = struct {
            pub const name = "XRSystem";
            pub var class_id: bridge.ClassId = undefined;
        };
        pub const ondevicechange = EventTarget.handlerAccessor(XRSystem, "devicechange");
        pub const isSessionSupported = bridge.function(XRSystem.isSessionSupported, .{});
        pub const requestSession = bridge.function(XRSystem.requestSession, .{ .length = 1 });
    };
};

pub const MediaSession = struct {
    _metadata: ?*MediaMetadata = null,
    _playback_state: []const u8 = "none",

    const actions = std.StaticStringMap(void).initComptime(.{
        .{ "play", {} },             .{ "pause", {} },         .{ "seekbackward", {} },
        .{ "seekforward", {} },      .{ "previoustrack", {} }, .{ "nexttrack", {} },
        .{ "skipad", {} },           .{ "stop", {} },          .{ "seekto", {} },
        .{ "togglemicrophone", {} }, .{ "togglecamera", {} },  .{ "hangup", {} },
        .{ "previousslide", {} },    .{ "nextslide", {} },     .{ "enterpictureinpicture", {} },
        .{ "voiceactivity", {} },
    });

    fn getMetadata(self: *const MediaSession) ?*MediaMetadata {
        return self._metadata;
    }
    fn setMetadata(self: *MediaSession, value: ?*MediaMetadata) void {
        self._metadata = value;
    }
    fn getPlaybackState(self: *const MediaSession) []const u8 {
        return self._playback_state;
    }
    fn setPlaybackState(self: *MediaSession, value: []const u8) void {
        inline for (.{ "none", "paused", "playing" }) |state| {
            if (std.mem.eql(u8, value, state)) {
                self._playback_state = state;
            }
        }
    }
    fn setActionHandler(_: *const MediaSession, action: []const u8, _: ?js.Function, exec: *const Execution) !void {
        if (!actions.has(action)) {
            return exec.js.local.?.typeError(try enumError(exec, "Failed to execute 'setActionHandler' on 'MediaSession'", action, "MediaSessionAction"));
        }
    }
    fn setCameraActive(_: *const MediaSession, _: bool, exec: *const Execution) !js.Promise {
        return resolveUndefined(exec);
    }
    fn setMicrophoneActive(_: *const MediaSession, _: bool, exec: *const Execution) !js.Promise {
        return resolveUndefined(exec);
    }
    fn setPositionState(_: *const MediaSession, _: ?js.Value) void {}

    pub const JsApi = struct {
        pub const bridge = js.Bridge(MediaSession);
        pub const Meta = struct {
            pub const name = "MediaSession";
            pub var class_id: bridge.ClassId = undefined;
        };
        pub const metadata = bridge.accessor(MediaSession.getMetadata, MediaSession.setMetadata, .{});
        pub const playbackState = bridge.accessor(MediaSession.getPlaybackState, MediaSession.setPlaybackState, .{});
        pub const setActionHandler = bridge.function(MediaSession.setActionHandler, .{ .length = 2 });
        pub const setCameraActive = bridge.function(MediaSession.setCameraActive, .{});
        pub const setMicrophoneActive = bridge.function(MediaSession.setMicrophoneActive, .{});
        pub const setPositionState = bridge.function(MediaSession.setPositionState, .{ .length = 0 });
    };
};

pub const MediaMetadata = struct {
    _title: []const u8 = "",
    _artist: []const u8 = "",
    _album: []const u8 = "",

    const Init = struct {
        album: []const u8 = "",
        artist: []const u8 = "",
        title: []const u8 = "",
    };

    fn init(opts_: ?Init, exec: *const Execution) !*MediaMetadata {
        const opts = opts_ orelse Init{};
        return exec._factory.create(MediaMetadata{
            ._title = try exec.page_arena.dupe(u8, opts.title),
            ._artist = try exec.page_arena.dupe(u8, opts.artist),
            ._album = try exec.page_arena.dupe(u8, opts.album),
        });
    }

    fn getTitle(self: *const MediaMetadata) []const u8 {
        return self._title;
    }
    fn setTitle(self: *MediaMetadata, value: []const u8, exec: *const Execution) !void {
        self._title = try exec.page_arena.dupe(u8, value);
    }
    fn getArtist(self: *const MediaMetadata) []const u8 {
        return self._artist;
    }
    fn setArtist(self: *MediaMetadata, value: []const u8, exec: *const Execution) !void {
        self._artist = try exec.page_arena.dupe(u8, value);
    }
    fn getAlbum(self: *const MediaMetadata) []const u8 {
        return self._album;
    }
    fn setAlbum(self: *MediaMetadata, value: []const u8, exec: *const Execution) !void {
        self._album = try exec.page_arena.dupe(u8, value);
    }
    fn getArtwork(_: *const MediaMetadata, exec: *const Execution) js.Array {
        return exec.js.local.?.newArray(0);
    }
    // No artwork is ever shown, so nothing set here is kept.
    fn setArtwork(_: *MediaMetadata, _: js.Value) void {}
    fn getChapterInfo(_: *const MediaMetadata, exec: *const Execution) js.Array {
        return exec.js.local.?.newArray(0);
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(MediaMetadata);
        pub const Meta = struct {
            pub const name = "MediaMetadata";
            pub var class_id: bridge.ClassId = undefined;
        };
        pub const constructor = bridge.constructor(MediaMetadata.init, .{});
        pub const title = bridge.accessor(MediaMetadata.getTitle, MediaMetadata.setTitle, .{});
        pub const artist = bridge.accessor(MediaMetadata.getArtist, MediaMetadata.setArtist, .{});
        pub const album = bridge.accessor(MediaMetadata.getAlbum, MediaMetadata.setAlbum, .{});
        pub const artwork = bridge.accessor(MediaMetadata.getArtwork, MediaMetadata.setArtwork, .{});
        pub const chapterInfo = bridge.accessor(MediaMetadata.getChapterInfo, null, .{});
    };
};

// Not a presentation receiver, and no default request set.
pub const Presentation = struct {
    _pad: bool = false,

    fn getDefaultRequest(_: *const Presentation) ?js.Value {
        return null;
    }
    fn setDefaultRequest(_: *Presentation, _: ?js.Value) void {}
    fn getReceiver(_: *const Presentation) ?js.Value {
        return null;
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(Presentation);
        pub const Meta = struct {
            pub const name = "Presentation";
            pub var class_id: bridge.ClassId = undefined;
        };
        pub const defaultRequest = bridge.accessor(Presentation.getDefaultRequest, Presentation.setDefaultRequest, .{});
        pub const receiver = bridge.accessor(Presentation.getReceiver, null, .{});
    };
};

// No bucket has been opened.
pub const StorageBucketManager = struct {
    _pad: bool = false,

    fn open(_: *const StorageBucketManager, _: []const u8, _: ?js.Value, exec: *const Execution) js.Promise {
        return rejectDom(exec, "UnknownError", "Unknown error occured while creating a bucket.");
    }
    fn keys(_: *const StorageBucketManager, exec: *const Execution) !js.Promise {
        return resolveEmptyArray(exec);
    }
    fn delete(_: *const StorageBucketManager, _: []const u8, exec: *const Execution) !js.Promise {
        return resolveUndefined(exec);
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(StorageBucketManager);
        pub const Meta = struct {
            pub const name = "StorageBucketManager";
            pub var class_id: bridge.ClassId = undefined;
        };
        pub const delete = bridge.function(StorageBucketManager.delete, .{});
        pub const keys = bridge.function(StorageBucketManager.keys, .{});
        pub const open = bridge.function(StorageBucketManager.open, .{ .length = 1 });
    };
};

// EME: Chrome's Clear Key and Widevine CDMs, each granting the first
// configuration asked for.
pub const MediaKeySystemAccess = struct {
    _key_system: []const u8,
    _configuration: ?js.Value.Global = null,

    fn getKeySystem(self: *const MediaKeySystemAccess) []const u8 {
        return self._key_system;
    }
    fn getConfiguration(self: *const MediaKeySystemAccess, exec: *const Execution) !js.Value {
        const local = exec.js.local.?;
        if (self._configuration) |c| return c.local(local);
        return local.newObject().toValue();
    }
    fn createMediaKeys(_: *const MediaKeySystemAccess, exec: *const Execution) js.Promise {
        return rejectDom(exec, "NotSupportedError", "Failed to create MediaKeys.");
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(MediaKeySystemAccess);
        pub const Meta = struct {
            pub const name = "MediaKeySystemAccess";
            pub var class_id: bridge.ClassId = undefined;
        };
        pub const keySystem = bridge.accessor(MediaKeySystemAccess.getKeySystem, null, .{});
        pub const createMediaKeys = bridge.function(MediaKeySystemAccess.createMediaKeys, .{});
        pub const getConfiguration = bridge.function(MediaKeySystemAccess.getConfiguration, .{});
    };
};

pub fn requestMediaKeySystemAccess(key_system: []const u8, configs_value: js.Value, exec: *const Execution) !js.Promise {
    const local = exec.js.local.?;
    if (!configs_value.isArray()) {
        return local.rejectPromise(.{ .type_error = "Failed to execute 'requestMediaKeySystemAccess' on 'Navigator': The provided value cannot be converted to a sequence." });
    }
    const configs = configs_value.toArray();
    if (key_system.len == 0) {
        return local.rejectPromise(.{ .type_error = "Failed to execute 'requestMediaKeySystemAccess' on 'Navigator': The keySystem parameter is empty." });
    }
    if (configs.len() == 0) {
        return local.rejectPromise(.{ .type_error = "Failed to execute 'requestMediaKeySystemAccess' on 'Navigator': The supportedConfigurations parameter is empty." });
    }
    const known = std.mem.eql(u8, key_system, "org.w3.clearkey") or std.mem.eql(u8, key_system, "com.widevine.alpha");
    if (!known) {
        return rejectDom(exec, "NotSupportedError", "Unsupported keySystem or supportedConfigurations.");
    }
    const first = try configs.get(0);
    const access = try exec._factory.create(MediaKeySystemAccess{
        ._key_system = try exec.page_arena.dupe(u8, key_system),
        ._configuration = try first.persist(),
    });
    return local.resolvePromise(access);
}
