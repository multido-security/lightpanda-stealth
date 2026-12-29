// Copyright (C) 2023-2025  Lightpanda (Selecy SAS)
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

const lp = @import("lightpanda");
const std = @import("std");

const js = @import("../../../js/js.zig");
const Factory = @import("../../../Factory.zig");
const URL = @import("../../../URL.zig");
const Frame = @import("../../../Frame.zig");

const Node = @import("../../Node.zig");
const Window = @import("../../Window.zig");
const Element = @import("../../Element.zig");
const Document = @import("../../Document.zig");
const DOMTokenList = @import("../../collections.zig").DOMTokenList;
const PermissionsPolicy = @import("../../PermissionsPolicy.zig");

const HtmlElement = @import("../Html.zig");

const String = lp.String;
const IFrame = @This();

pub const Proto = HtmlElement;
_proto_canary: if (lp.IS_DEBUG) *HtmlElement else void = undefined,
_executed: bool = false,
// iframe.featurePolicy, the same object each time
_permissions_policy: ?*PermissionsPolicy = null,
_window: ?*Window = null,

pub fn asElement(self: *IFrame) *Element {
    return Factory.protoOf(self).asElement();
}
pub fn asNode(self: *IFrame) *Node {
    return self.asElement().asNode();
}

fn getContentWindow(self: *const IFrame, frame: *Frame) ?Window.Access {
    const frame_window = self._window orelse return null;
    return Window.Access.init(frame.window, frame_window);
}

pub fn getContentDocument(self: *const IFrame) ?*Document {
    const window = self._window orelse return null;
    if (comptime lp.build_config.api_trace) traceEarly(self, window, "contentDocument");
    return window._document;
}

/// The API trace: a script holding an iframe's document before the iframe's
/// first load replaces it, as Chrome's initial about:blank document is.
pub fn traceEarly(self: *const IFrame, window: *const Window, comptime what: []const u8) void {
    const child = window._frame;
    const element = @constCast(self).asElement();
    const src = element.getAttributeSafe(comptime .wrap("src")) orelse "";
    const srcdoc = element.getAttributeSafe(comptime .wrap("srcdoc")) != null;
    if (src.len == 0 and !srcdoc) return;
    if (child._parse_state == .complete and child._load_state != .parsing and child._load_state != .waiting) return;
    std.debug.print("API-IFRAME-EARLY " ++ what ++ " frame={s} src={s} srcdoc={} parse={s} load={s} ready={s}\n", .{
        child.url,                    src[0..@min(src.len, 100)],  srcdoc,
        @tagName(child._parse_state), @tagName(child._load_state), @tagName(child.document._ready_state),
    });
}

/// Whether it has anything to load: an iframe without a src, or with an
/// about:blank or javascript: one, only gets the initial about:blank document.
pub fn hasContent(self: *IFrame) bool {
    if (self.hasSrcdoc()) return true;
    const src = self.asElement().getAttributeInterned("src") orelse return false;
    return src.len > 0 and !URL.isAboutBlank(src) and URL.javascriptUrlSource(src) == null;
}

// loading=lazy iframes are still but don't delay the page's "load" event
pub fn isLazyLoading(self: *IFrame) bool {
    const loading = self.asElement().getAttributeInterned("loading") orelse return false;
    return std.ascii.eqlIgnoreCase(loading, "lazy");
}

pub fn srcAttribute(self: *IFrame) []const u8 {
    return self.asElement().getAttributeInterned("src") orelse "";
}

pub fn getSrc(self: *IFrame, frame: *Frame) ![]const u8 {
    const src = self.srcAttribute();
    if (src.len == 0) return "";
    return self.asNode().resolveURLReflect(src, frame, .{});
}

/// The URL the iframe's document is on, which can differ from `src` after
/// in-frame navigation or redirects; `src` until a document exists.
pub fn currentURL(self: *IFrame, frame: *Frame) ![]const u8 {
    if (self._window) |window| return window._frame.url;
    return self.getSrc(frame);
}

fn setSrc(self: *IFrame, src: []const u8, frame: *Frame) !void {
    try self.asElement().setAttributeSafe(comptime .wrap("src"), .wrap(src), frame);
}

pub fn hasSrcdoc(self: *IFrame) bool {
    return self.asElement().getAttributeSafe(comptime .wrap("srcdoc")) != null;
}

// The policy the iframe's document would get, from its src and allow
// attribute as they are when it is asked.
fn getFeaturePolicy(self: *IFrame, frame: *Frame) !*PermissionsPolicy {
    if (self._permissions_policy) |policy| return policy;
    const policy = try PermissionsPolicy.initContainer(self, frame);
    self._permissions_policy = policy;
    return policy;
}

fn getSrcdoc(self: *IFrame) []const u8 {
    return self.asElement().getAttributeSafe(comptime .wrap("srcdoc")) orelse "";
}

fn setSrcdoc(self: *IFrame, value: []const u8, frame: *Frame) !void {
    // Build.attributeChange triggers the (re)navigation.
    try self.asElement().setAttributeSafe(comptime .wrap("srcdoc"), .wrap(value), frame);
}

fn getSandbox(self: *IFrame, frame: *Frame) !?*DOMTokenList {
    const element = self.asElement();
    if (element._namespace != .html) {
        return null;
    }
    return element.getTokenList(.sandbox, frame);
}

fn setSandbox(self: *IFrame, value: String, frame: *Frame) !void {
    const list = try self.getSandbox(frame) orelse return;
    return list.setValue(value, frame);
}

fn getSVGDocument(_: *const IFrame) ?*Element {
    return null;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(IFrame);

    pub const Meta = struct {
        pub const name = "HTMLIFrameElement";
        pub var class_id: bridge.ClassId = undefined;
        pub const constructor_after = "allowPaymentRequest";
    };

    const reflect = Element.Reflect(IFrame);

    pub const src = bridge.accessor(IFrame.getSrc, IFrame.setSrc, .{ .ce_reactions = true });
    pub const srcdoc = bridge.accessor(IFrame.getSrcdoc, IFrame.setSrcdoc, .{ .ce_reactions = true });
    pub const name = reflect.string("name");
    pub const sandbox = bridge.accessor(IFrame.getSandbox, IFrame.setSandbox, .{ .null_as_undefined = true, .ce_reactions = true });
    pub const allowFullscreen = reflect.boolean("allowfullscreen");
    pub const width = reflect.string("width");
    pub const height = reflect.string("height");

    pub const contentDocument = bridge.accessor(struct {
        fn wrap(self: *const IFrame, frame: *Frame) ?*Document {
            // specific JS implementation which is origin-aware.
            const window = self._window orelse return null;
            if (window._frame.js.origin != frame.js.origin) {
                return null;
            }
            if (comptime lp.build_config.api_trace) traceEarly(self, window, "contentDocument");
            return window._document;
        }
    }.wrap, null, .{});

    pub const contentWindow = bridge.accessor(IFrame.getContentWindow, null, .{});
    pub const referrerPolicy = reflect.referrerPolicy();
    pub const csp = reflect.string("csp");
    pub const allow = reflect.string("allow");
    pub const featurePolicy = bridge.accessor(IFrame.getFeaturePolicy, null, .{});
    pub const loading = reflect.enumerated("loading", &.{ "lazy", "eager", "auto" }, .{ .missing = "auto" });
    pub const @"align" = reflect.string("align");
    pub const scrolling = reflect.string("scrolling");
    pub const frameBorder = reflect.string("frameborder");
    pub const longDesc = reflect.url("longdesc");
    pub const marginHeight = reflect.stringNullToEmpty("marginheight");
    pub const marginWidth = reflect.stringNullToEmpty("marginwidth");
    pub const getSVGDocument = bridge.function(IFrame.getSVGDocument, .{});
    pub const credentialless = reflect.boolean("credentialless");
    pub const allowPaymentRequest = reflect.boolean("allowpaymentrequest");
    pub const privateToken = reflect.string("privatetoken");
    pub const adAuctionHeaders = reflect.boolean("adauctionheaders");
};

pub const Build = struct {
    /// Setting src or srcdoc reloads the frame even if the value didn't
    /// change; src is ignored while srcdoc is present.
    pub fn attributeChange(element: *Element, name: String, _: String, frame: *Frame) !void {
        if (reprocesses(element, name)) try reload(element, frame);
    }

    /// Removing the iframe destroys its browsing context
    pub fn disconnected(element: *Element, _: *Frame) !void {
        const self = element.as(IFrame);
        self._executed = false;
        const window = self._window orelse return;
        self._window = null;
        try window._frame.discard();
    }

    /// Removing srcdoc falls back to src, removing src to about:blank.
    pub fn attributeRemove(element: *Element, name: String, frame: *Frame) !void {
        if (reprocesses(element, name)) try reload(element, frame);
    }

    fn reprocesses(element: *Element, name: String) bool {
        if (name.eql(comptime .wrap("srcdoc"))) return true;
        return name.eql(comptime .wrap("src")) and !element.as(IFrame).hasSrcdoc();
    }

    fn reload(element: *Element, frame: *Frame) !void {
        if (!element.asNode().isConnected()) return;
        const owner = element.ownerFrame(frame) orelse return;
        const self = element.as(IFrame);
        self._executed = false;
        try owner.iframeAddedCallback(self);
    }
};
