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

// https://w3c.github.io/webappsec-permissions-policy/#the-policy-object
//
// A top-level document is taken as served without a Permissions-Policy
// header, so it has every feature's default allowlist. An iframe's document
// has what its parent's policy and its container's allow attribute give its
// origin: a cross-origin one loses the features allowed only for "self",
// unless the attribute grants them.

const std = @import("std");

const js = @import("../js/js.zig");
const URL = @import("../URL.zig");
const Frame = @import("../Frame.zig");
const IFrame = @import("element/html/IFrame.zig");

const PermissionsPolicy = @This();

// document.featurePolicy: the document's frame. iframe.featurePolicy: the
// frame the iframe is in.
_frame: *Frame,
// iframe.featurePolicy: the iframe, whose src and allow attribute decide
// the policy its document would get.
_iframe: ?*IFrame = null,

const Default = enum {
    // allowed everywhere: "*"
    all,
    // allowed for the document's own origin
    self,
    // allowed nowhere
    none,
};

const Feature = struct {
    name: []const u8,
    default: Default,
};

// Chrome 155's features, in the order features() lists them.
const features_table = [_]Feature{
    .{ .name = "geolocation", .default = .self },
    .{ .name = "ch-ua-full-version-list", .default = .self },
    .{ .name = "cross-origin-isolated", .default = .self },
    .{ .name = "screen-wake-lock", .default = .self },
    .{ .name = "on-device-speech-recognition", .default = .self },
    .{ .name = "translator", .default = .self },
    .{ .name = "publickey-credentials-get", .default = .self },
    .{ .name = "ch-ua-arch", .default = .self },
    .{ .name = "compute-pressure", .default = .self },
    .{ .name = "ch-prefers-reduced-transparency", .default = .self },
    .{ .name = "deferred-fetch", .default = .self },
    .{ .name = "usb", .default = .self },
    .{ .name = "ch-save-data", .default = .all },
    .{ .name = "publickey-credentials-create", .default = .self },
    .{ .name = "deferred-fetch-minimal", .default = .all },
    .{ .name = "ch-downlink", .default = .self },
    .{ .name = "ch-ua-form-factors", .default = .self },
    .{ .name = "otp-credentials", .default = .self },
    .{ .name = "payment", .default = .self },
    .{ .name = "ch-ua", .default = .all },
    .{ .name = "ch-ua-model", .default = .self },
    .{ .name = "ch-ect", .default = .self },
    .{ .name = "autoplay", .default = .self },
    .{ .name = "camera", .default = .self },
    .{ .name = "language-detector", .default = .self },
    .{ .name = "private-state-token-issuance", .default = .all },
    .{ .name = "digital-credentials-get", .default = .self },
    .{ .name = "accelerometer", .default = .self },
    .{ .name = "ch-ua-platform-version", .default = .self },
    .{ .name = "idle-detection", .default = .self },
    .{ .name = "language-model", .default = .self },
    .{ .name = "speaker-selection", .default = .self },
    .{ .name = "ch-viewport-height", .default = .self },
    .{ .name = "captured-surface-control", .default = .self },
    .{ .name = "local-fonts", .default = .self },
    .{ .name = "ch-ua-platform", .default = .all },
    .{ .name = "midi", .default = .self },
    .{ .name = "ch-ua-full-version", .default = .self },
    .{ .name = "xr-spatial-tracking", .default = .self },
    .{ .name = "clipboard-read", .default = .self },
    .{ .name = "gamepad", .default = .all },
    .{ .name = "display-capture", .default = .self },
    .{ .name = "keyboard-map", .default = .self },
    .{ .name = "aria-notify", .default = .all },
    .{ .name = "local-network", .default = .self },
    .{ .name = "ch-ua-high-entropy-values", .default = .all },
    .{ .name = "ch-width", .default = .self },
    .{ .name = "ch-prefers-reduced-motion", .default = .self },
    .{ .name = "encrypted-media", .default = .self },
    .{ .name = "local-network-access", .default = .self },
    .{ .name = "gyroscope", .default = .self },
    .{ .name = "serial", .default = .self },
    .{ .name = "ch-rtt", .default = .self },
    .{ .name = "ch-ua-mobile", .default = .all },
    .{ .name = "window-management", .default = .self },
    .{ .name = "unload", .default = .none },
    .{ .name = "ch-dpr", .default = .self },
    .{ .name = "ch-prefers-color-scheme", .default = .self },
    .{ .name = "ch-ua-wow64", .default = .self },
    .{ .name = "fullscreen", .default = .self },
    .{ .name = "identity-credentials-get", .default = .self },
    .{ .name = "private-state-token-redemption", .default = .all },
    .{ .name = "hid", .default = .self },
    .{ .name = "summarizer", .default = .self },
    .{ .name = "ch-ua-bitness", .default = .self },
    .{ .name = "digital-credentials-create", .default = .self },
    .{ .name = "storage-access", .default = .all },
    .{ .name = "sync-xhr", .default = .all },
    .{ .name = "ch-device-memory", .default = .self },
    .{ .name = "ch-viewport-width", .default = .self },
    .{ .name = "picture-in-picture", .default = .all },
    .{ .name = "loopback-network", .default = .self },
    .{ .name = "magnetometer", .default = .self },
    .{ .name = "clipboard-write", .default = .self },
    .{ .name = "media-playback-while-not-visible", .default = .all },
    .{ .name = "microphone", .default = .self },
};

// The policy of `document_frame`'s document, made in `frame`.
pub fn init(document_frame: *Frame, frame: *Frame) !*PermissionsPolicy {
    return frame._factory.create(PermissionsPolicy{ ._frame = document_frame });
}

// The policy `iframe`, in `frame`, would give its document.
pub fn initContainer(iframe: *IFrame, frame: *Frame) !*PermissionsPolicy {
    return frame._factory.create(PermissionsPolicy{ ._frame = frame, ._iframe = iframe });
}

fn find(name: []const u8) ?Feature {
    for (features_table) |feature| {
        if (std.mem.eql(u8, feature.name, name)) return feature;
    }
    return null;
}

/// Whether the frame's document is cross-origin to the top-level one (or
/// opaque): Chrome denies notifications to such a document whatever its
/// policy says.
pub fn crossOriginToTop(frame: *const Frame) bool {
    var top = frame;
    while (top.parent) |parent| top = parent;
    if (top == frame) return false;
    return !sameOrigins(frame.origin, top.origin);
}

/// The frame of a window's execution; a worker has none.
pub fn executionFrame(exec: *const js.Execution) ?*Frame {
    return switch (exec.js.global) {
        .frame => |frame| frame,
        .worker => null,
    };
}

/// Whether the policy of `frame`'s document allows `name` for its own
/// origin.
pub fn frameAllows(frame: *Frame, name: []const u8) bool {
    const feature = find(name) orelse return false;
    return frameAllowsFeature(frame, feature);
}

fn frameAllowsFeature(frame: *Frame, feature: Feature) bool {
    const parent = frame.parent orelse return feature.default != .none;
    return containerAllows(parent, frame.iframe, frame.origin, feature);
}

// Whether a document of `origin` (null: opaque) in an iframe of `parent`
// gets the feature: its parent must have it, and then the iframe's allow
// attribute decides, or else the feature's default.
fn containerAllows(parent: *Frame, iframe: ?*IFrame, origin: ?[]const u8, feature: Feature) bool {
    if (feature.default == .none) return false;
    if (!frameAllowsFeature(parent, feature)) return false;
    if (iframe) |el| {
        if (declaredAllowlist(el, feature.name)) |list| {
            return allowlistMatches(list, el, parent, origin);
        }
    }
    return switch (feature.default) {
        .all => true,
        .self => sameOrigins(origin, parent.origin),
        .none => false,
    };
}

fn sameOrigins(a: ?[]const u8, b: ?[]const u8) bool {
    const x = a orelse return false;
    const y = b orelse return false;
    return std.ascii.eqlIgnoreCase(x, y);
}

const Allowlist = struct {
    // the tokens after the feature name; none means 'src'
    tokens: []const u8,
};

// The allowlist the iframe's allow attribute gives the feature, if it names
// it. The legacy allowfullscreen and allowpaymentrequest attributes grant
// theirs to every origin.
fn declaredAllowlist(iframe: *IFrame, name: []const u8) ?Allowlist {
    const element = iframe.asElement();
    if (element.getAttributeSafe(comptime .wrap("allow"))) |allow| {
        var directives = std.mem.splitAny(u8, allow, ";,");
        while (directives.next()) |directive| {
            const trimmed = std.mem.trim(u8, directive, " \t\n\r\x0C");
            const name_end = std.mem.indexOfAny(u8, trimmed, " \t\n\r\x0C") orelse trimmed.len;
            if (std.mem.eql(u8, trimmed[0..name_end], name)) {
                return .{ .tokens = trimmed[name_end..] };
            }
        }
    }
    if (std.mem.eql(u8, name, "fullscreen") and element.hasAttributeSafe(.wrap("allowfullscreen"))) {
        return .{ .tokens = "*" };
    }
    if (std.mem.eql(u8, name, "payment") and element.hasAttributeSafe(.wrap("allowpaymentrequest"))) {
        return .{ .tokens = "*" };
    }
    return null;
}

fn allowlistMatches(list: Allowlist, iframe: *IFrame, parent: *Frame, origin: ?[]const u8) bool {
    var tokens = std.mem.tokenizeAny(u8, list.tokens, " \t\n\r\x0C");
    var any = false;
    while (tokens.next()) |token| {
        any = true;
        if (std.mem.eql(u8, token, "*")) return true;
        if (std.mem.eql(u8, token, "'none'")) continue;
        if (std.mem.eql(u8, token, "'self'")) {
            if (sameOrigins(origin, parent.origin)) return true;
            continue;
        }
        if (std.mem.eql(u8, token, "'src'")) {
            if (sameOrigins(origin, srcOrigin(iframe, parent))) return true;
            continue;
        }
        if (sameOrigins(origin, std.mem.trimEnd(u8, token, "/"))) return true;
    }
    // A bare feature name means 'src'.
    return !any and sameOrigins(origin, srcOrigin(iframe, parent));
}

// The origin of the iframe's src; an iframe without one is about:blank, of
// its parent's origin.
fn srcOrigin(iframe: *IFrame, parent: *Frame) ?[]const u8 {
    const src = iframe.getSrc(parent) catch return null;
    if (src.len == 0 or std.mem.startsWith(u8, src, "about:")) return parent.origin;
    const url = parent.call_arena.dupeSentinel(u8, src, 0) catch return null;
    return URL.getOrigin(parent.call_arena, url) catch null;
}

// The origin the policy is for: the document's, or the one the iframe's src
// names.
fn policyOrigin(self: *const PermissionsPolicy) ?[]const u8 {
    if (self._iframe) |iframe| return srcOrigin(iframe, self._frame);
    return self._frame.origin;
}

fn allows(self: *const PermissionsPolicy, feature: Feature) bool {
    if (self._iframe) |iframe| return containerAllows(self._frame, iframe, srcOrigin(iframe, self._frame), feature);
    return frameAllowsFeature(self._frame, feature);
}

fn allowsFeature(self: *const PermissionsPolicy, name: []const u8, origin: ?[]const u8) bool {
    const feature = find(name) orelse return false;
    if (!self.allows(feature)) return false;
    const other = origin orelse return true;
    if (feature.default == .all) return true;
    return sameOrigins(urlOrigin(other), self.policyOrigin());
}

// `url`'s scheme://host[:port], as allowsFeature's origin argument gives it.
fn urlOrigin(url: []const u8) ?[]const u8 {
    const scheme_end = std.mem.indexOf(u8, url, "://") orelse return null;
    const host_start = scheme_end + 3;
    const path_start = std.mem.indexOfAnyPos(u8, url, host_start, "/?#") orelse url.len;
    return url[0..path_start];
}

fn features(_: *const PermissionsPolicy, frame: *Frame) ![]const []const u8 {
    const names = try frame.call_arena.alloc([]const u8, features_table.len);
    for (features_table, names) |feature, *slot| slot.* = feature.name;
    return names;
}

fn allowedFeatures(self: *const PermissionsPolicy, frame: *Frame) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    for (features_table) |feature| {
        if (!self.allows(feature)) continue;
        try names.append(frame.call_arena, feature.name);
    }
    return names.items;
}

fn getAllowlistForFeature(self: *const PermissionsPolicy, name: []const u8, frame: *Frame) ![]const []const u8 {
    const feature = find(name) orelse return &.{};
    if (!self.allows(feature)) return &.{};
    if (feature.default == .all) return &.{"*"};
    const origin = self.policyOrigin() orelse return &.{};
    const list = try frame.call_arena.alloc([]const u8, 1);
    list[0] = origin;
    return list;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(PermissionsPolicy);

    pub const Meta = struct {
        pub const name = "PermissionsPolicy";
        // the older name, for the same interface object
        pub const global_alias = "FeaturePolicy";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const allowedFeatures = bridge.function(PermissionsPolicy.allowedFeatures, .{});
    pub const allowsFeature = bridge.function(PermissionsPolicy.allowsFeature, .{});
    pub const features = bridge.function(PermissionsPolicy.features, .{});
    pub const getAllowlistForFeature = bridge.function(PermissionsPolicy.getAllowlistForFeature, .{});
};
