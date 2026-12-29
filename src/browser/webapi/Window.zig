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

const std = @import("std");
const lp = @import("lightpanda");

const Notification = @import("../../Notification.zig");

const js = @import("../js/js.zig");
const URL = @import("../URL.zig");
const Frame = @import("../Frame.zig");
const Layout = @import("../layout/Layout.zig");

const Console = @import("Console.zig");
const History = @import("History.zig");
const Navigation = @import("navigation/Navigation.zig");
const Crypto = @import("Crypto.zig");
const TrustedTypes = @import("TrustedTypes.zig");
const WindowMembers = @import("WindowMembers.zig");
const DOMException = @import("DOMException.zig");
const CSS = @import("CSS.zig");
const ChromeObject = @import("ChromeObject.zig");
const SpeechSynthesis = @import("SpeechSynthesis.zig");
const BarProp = @import("BarProp.zig");
const FetchLaterResult = @import("FetchLaterResult.zig");
const ImageBitmap = @import("canvas/ImageBitmap.zig");
const HighlightRegistry = @import("css/Highlight.zig").HighlightRegistry;
const Navigator = @import("Navigator.zig");
const ModelContext = @import("ModelContext.zig");
const Screen = @import("Screen.zig");
const VisualViewport = @import("VisualViewport.zig");
const Performance = @import("Performance.zig");
const Document = @import("Document.zig");
const Location = @import("Location.zig");
const Fetch = @import("net/Fetch.zig");
const Event = @import("Event.zig");
const EventTarget = @import("EventTarget.zig");
const ErrorEvent = @import("event/ErrorEvent.zig");
const MessageEvent = @import("event/MessageEvent.zig");
const MessagePort = @import("MessagePort.zig");
const MediaQueryList = @import("css/MediaQueryList.zig");
const idb = @import("storage/idb/idb.zig");
const storage = @import("storage/storage.zig");
const CookieStore = @import("storage/CookieStore.zig");
const CacheStorage = @import("cache/CacheStorage.zig");
const Element = @import("Element.zig");
const CSSStyleProperties = @import("css/CSSStyleProperties.zig");
const CSSStyleDeclaration = @import("css/CSSStyleDeclaration.zig");
const CustomElementRegistry = @import("CustomElementRegistry.zig");
const Selection = @import("Selection.zig");
const Timers = @import("Timers.zig");
const Scheduler = @import("Scheduler.zig");
const global_event_handlers = @import("global_event_handlers.zig");

const log = lp.log;

const Execution = js.Execution;

pub fn registerTypes() []const type {
    return &.{ Window, CrossOriginWindow };
}

const Window = @This();

comptime {
    std.debug.assert(@offsetOf(Window, "_proto") == 0);
}

pub const Proto = EventTarget;

// The most aligned field, so that it's the one at offset 0. An embedded struct
// that JS sees (_scheduler, _navigator, ...) can't be there: it'd have the
// Window's own address, and the identity_map would take one for the other.
_proto: *EventTarget align(16),
_frame: *Frame,
_document: *Document,
_css: CSS = .init,
_highlights: HighlightRegistry = .{},
// The custom properties CSS.registerProperty registered.
_registered_properties: std.StringHashMapUnmanaged(void) = .empty,
_speech_synthesis: ?*SpeechSynthesis = null,
_bars: BarProp.Bars = .{},
_external: BarProp.External = .{},
_chrome: ChromeObject = .init,
_crypto: Crypto = .init,
_trusted_types: TrustedTypes.TrustedTypePolicyFactory = .{},
_members: WindowMembers.State = .{},
_console: Console = .init,
_navigator: Navigator = .init,
_model_context: ModelContext = .init,
_screen: *Screen,
_visual_viewport: *VisualViewport,
_performance: *Performance,
_cookie_store: ?*CookieStore = null,
_idb_factory: ?*idb.IDBFactory = null,
_caches: ?*CacheStorage = null,
_reporting_error: bool = false,
_current_event: ?*Event = null,
_location: *Location,
_history: History,
_timers: Timers = .{},
_scheduler: Scheduler = .{},
_custom_elements: CustomElementRegistry = .{},
_scroll_pos: struct {
    x: u32,
    y: u32,
    state: enum {
        scroll,
        end,
        done,
    },
} = .{
    .x = 0,
    .y = 0,
    .state = .done,
},
// A cross origin wrapper for this window
_cross_origin_wrapper: CrossOriginWindow,

// The Window that called window.open to create this one. Null for the root
// window, for noopener popups, and cleared if the opener is torn down while
// we're still alive. Only valid if `!_opener.?._closed`.
_opener: ?*Window = null,

// True after window.close. The Frame itself stays alive (parked in
// page.closed_frames until Page.deinit) so cached references to this Window
// don't dangle, but the popup is neutered: dropped from page.popups, its
// transfers aborted, scheduler reset, and unreachable for events / name lookup.
_closed: bool = false,
// event.sourceCapabilities for trusted events: [doesn't, does] fire touch events
_input_device_capabilities: [2]?*@import("InputDeviceCapabilities.zig") = .{ null, null },

// window.status, which no longer shows anywhere (owned by page.arena)
_status: []const u8 = "",

// Popup name (owned by page.arena)
_name: []const u8 = "",

pub fn asEventTarget(self: *Window) *EventTarget {
    return self._proto;
}

fn getEvent(self: *const Window) ?*Event {
    return self._current_event;
}

fn setEvent(self: *Window, value: js.Value) void {
    self.replaceGlobalProperty(value, "event");
}

fn getWindow(self: *Window) *Window {
    return self;
}

fn getOpener(self: *Window, frame: *Frame) ?Access {
    const opener = self._opener orelse return null;
    if (opener._closed) return null;
    return Access.init(frame.window, opener);
}

// Per the HTML spec's opener setter: null disowns the opener (the accessor
// stays in place and the getter now returns null); any other value redefines
// the property as an own data property, like [Replaceable].
fn setOpener(self: *Window, value: js.Value) void {
    if (value.isNull()) {
        self._opener = null;
        return;
    }
    self.replaceGlobalProperty(value, "opener");
}

fn getClosed(self: *const Window) bool {
    return self._closed;
}

pub fn getName(self: *const Window) []const u8 {
    return self._name;
}

pub fn setName(self: *Window, name: []const u8, frame: *Frame) !void {
    // Store in the Page's frame arena so the slice outlives any call_arena.
    self._name = try frame.page_arena.dupe(u8, name);
}

pub fn getTop(self: *Window, frame: *Frame) Access {
    var p = self._frame;
    while (p.parent) |parent| {
        p = parent;
    }
    return Access.init(frame.window, p.window);
}

fn getParent(self: *Window, frame: *Frame) Access {
    if (self._frame.parent) |p| {
        return Access.init(frame.window, p.window);
    }
    return .{ .window = self };
}

pub fn getDocument(self: *Window) *Document {
    if (comptime lp.build_config.api_trace) {
        if (self._frame.iframe) |iframe| iframe.traceEarly(self, "window.document");
    }
    return self._document;
}

pub fn getConsole(self: *Window) *Console {
    return &self._console;
}

fn setSelf(self: *Window, value: js.Value) void {
    self.replaceGlobalProperty(value, "self");
}

fn setFrames(self: *Window, value: js.Value) void {
    self.replaceGlobalProperty(value, "frames");
}

fn setParent(self: *Window, value: js.Value) void {
    self.replaceGlobalProperty(value, "parent");
}

fn setLength(self: *Window, value: js.Value) void {
    self.replaceGlobalProperty(value, "length");
}

fn setInnerWidth(self: *Window, value: js.Value) void {
    self.replaceGlobalProperty(value, "innerWidth");
}

fn setInnerHeight(self: *Window, value: js.Value) void {
    self.replaceGlobalProperty(value, "innerHeight");
}

fn setDevicePixelRatio(self: *Window, value: js.Value) void {
    self.replaceGlobalProperty(value, "devicePixelRatio");
}

fn setOuterWidth(self: *Window, value: js.Value) void {
    self.replaceGlobalProperty(value, "outerWidth");
}

fn setOuterHeight(self: *Window, value: js.Value) void {
    self.replaceGlobalProperty(value, "outerHeight");
}

fn setScreenX(self: *Window, value: js.Value) void {
    self.replaceGlobalProperty(value, "screenX");
}

fn setScreenY(self: *Window, value: js.Value) void {
    self.replaceGlobalProperty(value, "screenY");
}

fn setScreenLeft(self: *Window, value: js.Value) void {
    self.replaceGlobalProperty(value, "screenLeft");
}

fn setScreenTop(self: *Window, value: js.Value) void {
    self.replaceGlobalProperty(value, "screenTop");
}

fn setScrollX(self: *Window, value: js.Value) void {
    self.replaceGlobalProperty(value, "scrollX");
}

fn setScrollY(self: *Window, value: js.Value) void {
    self.replaceGlobalProperty(value, "scrollY");
}

fn setPageXOffset(self: *Window, value: js.Value) void {
    self.replaceGlobalProperty(value, "pageXOffset");
}

fn setPageYOffset(self: *Window, value: js.Value) void {
    self.replaceGlobalProperty(value, "pageYOffset");
}

fn getNavigator(self: *Window) *Navigator {
    return &self._navigator;
}

fn getScheduler(self: *Window) *Scheduler {
    return &self._scheduler;
}

pub fn getModelContext(self: *Window) *ModelContext {
    return &self._model_context;
}

fn getScreen(self: *Window) *Screen {
    return self._screen;
}

fn setScreen(self: *Window, value: js.Value) void {
    self.replaceGlobalProperty(value, "screen");
}

fn getVisualViewport(self: *const Window) *VisualViewport {
    return self._visual_viewport;
}

fn setVisualViewport(self: *Window, value: js.Value) void {
    self.replaceGlobalProperty(value, "visualViewport");
}

fn getCrypto(self: *Window) *Crypto {
    return &self._crypto;
}

fn getTrustedTypes(self: *Window) *TrustedTypes.TrustedTypePolicyFactory {
    return &self._trusted_types;
}

fn getStyleMedia(self: *Window) *WindowMembers.StyleMedia {
    return &self._members.style_media;
}

fn getCrashReport(self: *Window) *WindowMembers.CrashReportContext {
    return &self._members.crash_report;
}

fn getDocumentPictureInPicture(self: *Window, exec: *js.Execution) !*WindowMembers.DocumentPictureInPicture {
    if (self._members.picture_in_picture) |pip| {
        return pip;
    }
    const pip = try WindowMembers.DocumentPictureInPicture.init(exec);
    self._members.picture_in_picture = pip;
    return pip;
}

fn getViewport(self: *Window) *WindowMembers.Viewport {
    return &self._members.viewport;
}

fn setViewport(self: *Window, value: js.Value) void {
    self.replaceGlobalProperty(value, "viewport");
}

fn getFence(_: *const Window) ?*WindowMembers.Fence {
    return null;
}

fn getLaunchQueue(self: *Window) *WindowMembers.LaunchQueue {
    return &self._members.launch_queue;
}

// Both need a user gesture to ask for the permission.
fn getScreenDetails(_: *const Window, exec: *js.Execution) js.Promise {
    const resolver = exec.js.local.?.createPromiseResolver();
    resolver.reject("Window.getScreenDetails", DOMException.init("Transient activation is required to request permission.", "NotAllowedError"));
    return resolver.promise();
}

fn queryLocalFonts(_: *const Window, options: ?js.Value, exec: *js.Execution) !js.Promise {
    if (options) |value| {
        if (!value.isNullOrUndefined() and !value.isObject()) {
            return exec.js.fail(error.TypeError, "The provided value is not of type 'QueryOptions'.", .{});
        }
    }
    const resolver = exec.js.local.?.createPromiseResolver();
    resolver.reject("Window.queryLocalFonts", DOMException.init("User activation is required.", "SecurityError"));
    return resolver.promise();
}

fn requestResize(_: *const Window, exec: *js.Execution) !void {
    return exec.js.fail(error.NotAllowedError, "Requesting resize is allowed only from HTML documents with `responsive-embedded-sizing` meta tags.", .{});
}

// window.TEMPORARY or window.PERSISTENT; the size isn't checked.
fn webkitRequestFileSystem(self: *Window, kind: u16, _: f64, success: js.Value, failure: ?js.Value, exec: *js.Execution) !void {
    const on_success = try WindowMembers.callbackArgument(success, 3, exec);
    const on_error = try WindowMembers.callbackArgument(failure, 4, exec);
    if (kind > 1) {
        if (on_success) |cb| cb.release();
        const cb = on_error orelse return;
        return WindowMembers.FileSystemCallback.schedule(exec, cb, .{ .@"error" = DOMException.init("The object can not be modified in this way.", "InvalidModificationError") });
    }
    if (on_error) |cb| cb.release();
    const cb = on_success orelse return;
    const fs = try WindowMembers.fileSystem(&self._members, if (kind == 0) .temporary else .persistent, self._frame);
    return WindowMembers.FileSystemCallback.schedule(exec, cb, .{ .filesystem = fs });
}

fn webkitResolveLocalFileSystemURL(_: *const Window, _: []const u8, success: js.Value, failure: ?js.Value, exec: *js.Execution) !void {
    if (try WindowMembers.callbackArgument(success, 2, exec)) |cb| cb.release();
    const cb = try WindowMembers.callbackArgument(failure, 3, exec) orelse return;
    return WindowMembers.FileSystemCallback.schedule(exec, cb, .{ .@"error" = DOMException.init("It was determined that certain files are unsafe for access within a Web application, or that too many calls are being made on file resources.", "SecurityError") });
}

fn getCSS(self: *Window) *CSS {
    return &self._css;
}

fn getSpeechSynthesis(self: *Window, exec: *js.Execution) !*SpeechSynthesis {
    if (self._speech_synthesis) |s| {
        return s;
    }
    const s = try SpeechSynthesis.init(exec);
    self._speech_synthesis = s;
    return s;
}

fn getChrome(self: *Window) *ChromeObject {
    return &self._chrome;
}

pub fn getPerformance(self: *Window) *Performance {
    return self._performance;
}

fn setPerformance(self: *Window, value: js.Value) void {
    self.replaceGlobalProperty(value, "performance");
}

fn bucketForOrigin(self: *Window) *storage.Bucket {
    return self._frame._session.storage_shed.getOrPut(
        self._frame._session.browser.app.allocator,
        self._frame.js.origin.key,
    ) catch @panic("OOM");
}

fn getLocalStorage(self: *Window) *storage.Lookup {
    return &self.bucketForOrigin().local;
}

fn getSessionStorage(self: *Window) *storage.Lookup {
    return &self.bucketForOrigin().session;
}

fn getCookieStore(self: *Window, exec: *Execution) !*CookieStore {
    if (self._cookie_store) |cs| {
        return cs;
    }

    const cs = try exec._factory.eventTarget(CookieStore{ ._proto = undefined });
    try cs.attach(exec);
    self._cookie_store = cs;
    return cs;
}

fn getIndexedDB(self: *Window, exec: *Execution) !*idb.IDBFactory {
    if (self._idb_factory) |f| {
        return f;
    }
    const f = try exec._factory.create(idb.IDBFactory{});
    self._idb_factory = f;
    return f;
}

fn getCaches(self: *Window, exec: *Execution) !*CacheStorage {
    if (self._caches) |c| {
        return c;
    }
    const c = try exec._factory.create(CacheStorage{});
    self._caches = c;
    return c;
}

pub fn getOrigin(self: *const Window) []const u8 {
    return self._frame.origin orelse "null";
}

pub fn setOrigin(self: *Window, value: js.Value) void {
    self.replaceGlobalProperty(value, "origin");
}

fn getSelection(self: *const Window) *Selection {
    return &self._document._selection;
}

fn getIsSecureContext(self: *const Window) bool {
    return self._frame.isSecureContext();
}

fn getFrameElement(self: *const Window) ?*Element.Html.IFrame {
    return self._frame.iframe;
}

pub fn getLocation(self: *const Window) *Location {
    return self._location;
}

// [PutForwards=href]: window.location = url is location.href = url.
fn setLocation(self: *Window, url: [:0]const u8, frame: *Frame) !void {
    return self._location.assign(url, frame);
}

pub fn getHistory(self: *Window) *History {
    return &self._history;
}

fn getNavigation(_: *Window, frame: *Frame) *Navigation {
    return frame._session.navigationFor(frame);
}

fn setNavigation(self: *Window, value: js.Value) void {
    self.replaceGlobalProperty(value, "navigation");
}

pub fn getCustomElements(self: *Window) *CustomElementRegistry {
    return &self._custom_elements;
}

// The event handlers of body and frameset elements that are aliases for the
// Window's: the "window-reflecting body element event handler set" plus
// WindowEventHandlers (HTML spec, "determining the target of an event handler").
pub fn isWindowReflectingHandler(name: []const u8) bool {
    inline for (.{ "onblur", "onerror", "onfocus", "onload", "onresize", "onscroll" }) |n| {
        if (std.mem.eql(u8, name, n)) {
            return true;
        }
    }
    return global_event_handlers.isWindowEventHandler(name);
}

// Accessor for a window-reflecting event handler (i.e. body or frameset)..
pub fn reflectingHandlerAccessor(comptime T: type, comptime typ: []const u8) js.bridge.Accessor {
    const H = struct {
        fn get(self: *T, frame: *Frame) ?js.Function.Global {
            const owner = self.asElement().ownerFrame(frame) orelse return null;
            return owner._event_manager.getHandler(owner.window.asEventTarget(), typ);
        }

        fn set(self: *T, value: ?EventTarget.HandlerValue, frame: *Frame) !void {
            const owner = self.asElement().ownerFrame(frame) orelse return;
            return owner._event_manager.setHandler(owner.window.asEventTarget(), typ, EventTarget.HandlerValue.function(value));
        }
    };
    return js.Bridge(T).accessor(H.get, H.set, .{});
}

pub fn fetch(_: *const Window, input: Fetch.Input, options: ?Fetch.InitOpts, exec: *const js.Execution) !js.Promise {
    return Fetch.init(input, options, exec);
}

const BarName = std.meta.FieldEnum(BarProp.Bars);

fn barGetter(comptime name: BarName) fn (*Window) *BarProp.BarProp {
    return struct {
        fn get(self: *Window) *BarProp.BarProp {
            return &@field(self._bars, @tagName(name));
        }
    }.get;
}

fn getExternal(self: *Window) *BarProp.External {
    return &self._external;
}

fn replacer(comptime name: []const u8) fn (*Window, js.Value) void {
    return struct {
        fn set(self: *Window, value: js.Value) void {
            self.replaceGlobalProperty(value, name);
        }
    }.set;
}

// A non-standard Chrome attribute, always true.
fn getOffscreenBuffering(_: *const Window) bool {
    return true;
}

fn getStatus(self: *const Window) []const u8 {
    return self._status;
}

fn setStatus(self: *Window, value: []const u8, frame: *Frame) !void {
    self._status = try frame.page_arena.dupe(u8, value);
}

fn getCrossOriginIsolated(self: *const Window) bool {
    return self._frame.isCrossOriginIsolated();
}

fn getOriginAgentCluster(_: *const Window) bool {
    return true;
}

fn getCredentialless(_: *const Window) bool {
    return false;
}

// Chrome ignores these on a window that a script didn't open.
fn moveOrResize(_: *const Window, _: i32, _: i32) void {}

fn print(_: *const Window) void {}

// Chrome's find-in-page. Nothing is ever selected, so nothing is "found".
fn find(_: *const Window, _: ?[]const u8) bool {
    return false;
}

// Obsolete, does nothing: https://dom.spec.whatwg.org/#dom-window-captureevents
fn legacyEvents(_: *const Window) void {}

// These need a user gesture, and then a user to pick something.
fn showPicker(_: *const Window) !js.Promise {
    return error.SecurityError;
}

// [SecureContext]: removed at runtime on insecure frames
// (Env.hideSecureContextInterfaces).
fn fetchLater(_: *const Window, input: Fetch.Input, init_: ?js.Value, frame: *Frame) !*FetchLaterResult {
    return FetchLaterResult.fetchLater(input, init_, frame);
}

fn createImageBitmap(
    _: *const Window,
    source: ImageBitmap.Source,
    sx_or_options: ?js.Value,
    sy: ?js.Value,
    sw: ?js.Value,
    sh: ?js.Value,
    options: ?js.Value,
    exec: *js.Execution,
) !js.Promise {
    return ImageBitmap.createImageBitmap(source, sx_or_options, sy, sw, sh, options, exec);
}

pub fn setTimeout(self: *Window, handler: Timers.LegacyHandler, delay_ms: ?i32, params: js.Variadic(js.Value.Global), exec: *js.Execution) !u32 {
    const cb = try handler.resolve(exec);
    return self._timers.schedule(exec, cb, Timers.delayFromJs(delay_ms), .{
        .repeat = false,
        .params = params.values,
        .name = "window.setTimeout",
    });
}

pub fn setInterval(self: *Window, handler: Timers.LegacyHandler, delay_ms: ?i32, params: js.Variadic(js.Value.Global), exec: *js.Execution) !u32 {
    const cb = try handler.resolve(exec);
    return self._timers.schedule(exec, cb, Timers.delayFromJs(delay_ms), .{
        .repeat = true,
        .params = params.values,
        .name = "window.setInterval",
    });
}

pub fn requestAnimationFrame(self: *Window, cb: js.Function.Global, exec: *js.Execution) !u32 {
    return self._timers.scheduleAnimationFrame(exec, cb, "window.requestAnimationFrame");
}

fn queueMicrotask(_: *Window, cb: js.Function, frame: *Frame) void {
    frame.js.queueMicrotaskFunc(cb);
}

// `optional long id = 0`: a long wraps modulo 2^32, so 2^32 + 1 is timer 1.
fn clearTimeout(self: *Window, id: ?i32) void {
    self._timers.clear(@bitCast(id orelse 0));
}

fn clearInterval(self: *Window, id: ?i32) void {
    self._timers.clear(@bitCast(id orelse 0));
}

pub fn cancelAnimationFrame(self: *Window, id: u32) void {
    self._timers.clear(id);
}

const RequestIdleCallbackOpts = struct {
    timeout: ?u32 = null,
};
pub fn requestIdleCallback(self: *Window, cb: js.Function.Global, opts_: ?RequestIdleCallbackOpts, exec: *js.Execution) !u32 {
    const opts = opts_ orelse RequestIdleCallbackOpts{};
    return self._timers.schedule(exec, cb, opts.timeout orelse 50, .{
        .mode = .idle,
        .repeat = false,
        .params = &.{},
        .blocks_done = false,
        .name = "window.requestIdleCallback",
    });
}

fn cancelIdleCallback(self: *Window, id: u32) void {
    self._timers.clear(id);
}

pub fn reportError(self: *Window, err: js.Value, frame: *Frame) !void {
    // Per spec's "in error reporting mode": an exception thrown while an
    // error is being reported (e.g. by an "error" listener) is not reported
    // again, which would otherwise recurse without bound.
    if (self._reporting_error) {
        return;
    }

    // Reporting calls back into Zig (e.g. a DOMException's message accessor).
    // At call_depth 0 that call resets the call_arena, which the code reporting
    // the error may still be using (e.g. a dispatch's snapshot of its targets).
    const call_depth = frame.js.call_depth;
    frame.js.call_depth = call_depth + 1;
    defer frame.js.call_depth = call_depth;

    frame.page.recordJsError(error.JsException);
    frame.page.status.noteException(err.toStringSlice() catch "");

    const location = err.errorLocation(frame.call_arena) catch js.Value.ErrorLocation{};

    const target = self.asEventTarget();
    if (!frame._event_manager.hasDirectListeners(target, "error")) {
        log.warn(.page_error, "uncaught exception", .{
            .message = err.toStringSlice() catch "Unknown error",
            .url = location.url,
            .line = location.line,
            .column = location.column,
        });
        notifyExceptionThrown(err, location, .exception, frame);
        return;
    }

    self._reporting_error = true;
    defer self._reporting_error = false;

    const error_event = try ErrorEvent.initTrusted(comptime .wrap("error"), .{
        .@"error" = try err.persist(),
        .message = err.toStringSlice() catch "Unknown error",
        .filename = location.url,
        .lineno = location.line,
        .colno = location.column,
        .bubbles = false,
        .cancelable = true,
    }, frame.page);

    const event = error_event.asEvent();
    event.acquireRef();
    defer event.releaseRef(frame.page);

    // window.onerror is called with the event's fields (see Listener.run).
    try frame._event_manager.dispatchDirect(target, event, .{
        .context = "window.reportError",
        .run_microtasks = false,
    });

    if (!event._prevent_default) {
        log.warn(.page_error, "uncaught exception", .{
            .message = error_event._message,
            .url = error_event._filename,
            .line = error_event._line_number,
            .column = error_event._column_number,
        });
        notifyExceptionThrown(err, location, .exception, frame);
    }
}

// An error event (or unhandledrejection event) left uncancelled leaves the
// exception "uncaught": CDP clients learn about it through
// Runtime.exceptionThrown.
pub fn notifyExceptionThrown(err: js.Value, location: js.Value.ErrorLocation, kind: @FieldType(Notification.ExceptionThrown, "kind"), frame: *Frame) void {
    frame._session.notification.dispatch(.exception_thrown, &.{
        .timestamp = lp.datetime.timestamp(.boot),
        .value = err,
        .location = location,
        .kind = kind,
    });
}

pub fn matchMedia(_: *const Window, query: []const u8, frame: *Frame) !*MediaQueryList {
    return MediaQueryList.init(query, frame);
}

pub fn getComputedStyle(_: *const Window, element: *Element, pseudo_element: ?[]const u8, frame: *Frame) !*CSSStyleProperties {
    // :before/:after get their own cache entry and no warning: our answer
    // (the element's own computed style) is a reasonable default for the
    // common probes
    const pseudo = Element.PseudoElement.parse(pseudo_element orelse "");
    const page = frame.page;
    const gop = try page.element_computed_styles.getOrPut(page.arena, .{ .element = element, .pseudo = pseudo });
    if (!gop.found_existing) {
        if (pseudo == .other) {
            log.debug(.not_implemented, "window.GetComputedStyle", .{ .pseudo_element = pseudo_element.? });
        }
        gop.value_ptr.* = try CSSStyleProperties.init(element, true, frame);
    }
    return gop.value_ptr.*;
}

// window.open(url?, target?, features?) — v1 scope:
//   * Always creates a new popup Frame on the Page (sibling to the root).
//   * Honors `noopener` / `noreferrer` tokens in `features` (opener=null,
//     return value=null). Geometry (width, height, ...) ignored.
//   * `target` values `_self` / `_parent` / `_top` navigate the current frame.
//     Any other value is treated as a popup name; reusing a live name
//     navigates the existing popup instead of spawning a new one.
//   * `url` empty or missing opens about:blank.
pub fn open(self: *Window, url_: ?[]const u8, target_: ?[]const u8, features_: ?[]const u8, frame: *Frame) !?Access {
    const raw_url = url_ orelse "";
    const target = target_ orelse "";
    const features = features_ orelse "";

    const no_opener = hasFeatureToken(features, "noopener") or hasFeatureToken(features, "noreferrer");

    if (raw_url.len > 0) {
        // Per spec, we should validate the url
        _ = URL.resolve(frame.call_arena, frame.base(), raw_url, .{}) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return error.SyntaxError,
        };
    }

    // _self / _parent / _top navigate the current browsing context.
    if (std.ascii.eqlIgnoreCase(target, "_self") or
        std.ascii.eqlIgnoreCase(target, "_parent") or
        std.ascii.eqlIgnoreCase(target, "_top"))
    {
        const nav_target = switch (frame.resolveTargetFrame(target)) {
            .frame => |f| f,
            .blank => unreachable,
        };
        const nav_url = if (raw_url.len == 0) "about:blank" else raw_url;
        try frame.scheduleNavigation(nav_url, .{
            .reason = .script,
            .kind = .{ .push = null },
        }, .{ .script = nav_target });

        if (no_opener) {
            return null;
        }

        return Access.init(frame.window, nav_target.window);
    }

    const page = frame.page;

    // Name-based reuse: if a popup with this name already exists, reuse it.
    // `_blank` is reserved and never reuses.
    const is_named = target.len > 0 and !std.ascii.eqlIgnoreCase(target, "_blank");
    if (is_named) {
        if (page.findPopupByName(target)) |existing| {
            if (raw_url.len > 0) {
                try frame.scheduleNavigation(raw_url, .{
                    .reason = .script,
                    .kind = .{ .push = null },
                }, .{ .script = existing });
            }
            if (no_opener) {
                return null;
            }
            return Access.init(frame.window, existing.window);
        }
    }

    // Spawn a new popup Frame as a sibling of the root.
    const popup = try frame.openPopup(.{
        .url = raw_url,
        .name = target,
        .opener = if (no_opener) null else self,
    });

    if (no_opener) {
        return null;
    }
    return Access.init(frame.window, popup.window);
}

pub fn close(self: *Window) void {
    if (self._closed) {
        return;
    }

    // Per spec, close() is only honored on script-opened windows. That
    // maps exactly to membership in page.popups.
    const frame = self._frame;
    if (std.mem.findScalar(*Frame, frame.page.popups.items, frame) == null) {
        return;
    }

    // Do not teardown the frame. The Window can still be referenced in JS
    // (window.open(...) returns the window). It would be nice to be able to
    // free this now (just like it would be nice to be more pro-active about
    // freeing workers), but, for now, we don't have the infrastructure to do
    // this safely so doing it on page tear down is our only option.
    frame.discard() catch @panic("OOM");
}

pub fn focus(_: *Window) void {}
pub fn blur(_: *Window) void {}

pub fn stop(self: *Window) void {
    self._frame.stopLoading();
}

// postMessage(message, targetOrigin, transfer) or postMessage(message, options).
pub fn postMessage(self: *Window, message: js.Value, target_origin_or_options: ?js.Value, transfer: ?js.Value, _: *Frame) !void {
    // For now, we ignore targetOrigin checking and just dispatch the message
    // In a full implementation, we would validate the origin
    var transfer_arg = transfer;
    if (target_origin_or_options) |arg| {
        if (arg.isObject()) {
            transfer_arg = arg;
        }
    }
    const ports = try MessagePort.transferList(transfer_arg);

    const target_frame = self._frame;
    const source_window = target_frame.js.getIncumbent().window;

    const arena = try target_frame.getArena(.medium, "Window.postMessage");
    errdefer arena.release();

    // Clone the message into the target window's realm now: the receiver gets
    // a fresh copy minted in its own realm, and the transferred ports move
    // there. Mirrors Worker.postMessage.
    const cloned = try MessagePort.cloneMessage(message, ports, &target_frame.js.execution);
    errdefer cloned.release();

    // The source window's origin, not its URL's: a sandboxed document's
    // origin is opaque ("null") whatever its URL, and an about:blank
    // document's is its creator's.
    const origin = source_window._frame.origin orelse "null";
    const callback = try arena.create(PostMessageCallback);
    callback.* = .{
        .arena = arena,
        .message = cloned,
        .frame = target_frame,
        .source = source_window,
        .origin = try arena.dupe(u8, origin),
    };

    try target_frame.js.scheduler.add(callback, PostMessageCallback.run, 0, .{
        .name = "postMessage",
        .finalizer = PostMessageCallback.cancelled,
    });
}

const base64 = @import("encoding/base64.zig");
fn btoa(_: *const Window, input: js.Value, frame: *Frame) ![]const u8 {
    return base64.btoa(frame.js, frame.local_arena, input);
}

fn atob(_: *const Window, input: js.Value, frame: *Frame) !js.String.OneByte {
    return base64.atob(frame.js, frame.local_arena, input);
}

pub fn structuredClone(_: *const Window, value: js.Value) !js.Value {
    // the serializer already threw (e.g. a DataCloneError); keep it
    return value.structuredClone() catch error.TryCatchRethrow;
}

fn getFrame(self: *Window, idx: usize) !?*Window {
    const frame = self._frame;
    const frames = frame.child_frames.items;
    if (idx >= frames.len) {
        return null;
    }

    if (frame.child_frames_sorted == false) {
        std.mem.sort(*Frame, frames, {}, Frame.childFrameLessThan);
        frame.child_frames_sorted = true;
    }
    const child = frames[idx];
    return if (child.isDocumentTreeFrame()) child.window else null;
}

fn getFramesLength(self: *const Window) u32 {
    var count: u32 = 0;
    for (self._frame.child_frames.items) |child| {
        if (child.isDocumentTreeFrame()) count += 1;
    }
    return count;
}

pub fn getScrollX(self: *const Window) u32 {
    return self._scroll_pos.x;
}

pub fn getScrollY(self: *const Window) u32 {
    return self._scroll_pos.y;
}

fn getInnerWidth(self: *const Window, _: *Frame) u32 {
    return @intFromFloat(@round(@max(0, Layout.frameViewport(self._frame)[0])));
}

// The viewport's height (an iframe's content box), scrollbar included.
pub fn getInnerHeight(self: *const Window, _: *Frame) u32 {
    return @intFromFloat(@round(@max(0, Layout.frameViewport(self._frame)[1])));
}

fn getDevicePixelRatio(_: *const Window, frame: *Frame) f32 {
    return frame.page.getViewport().scale;
}

// A regular Chrome window: as wide as the viewport, taller by the tab strip
// and toolbar. outer == inner is a headless signal. The window sits at the
// screen's origin.
fn getOuterWidth(_: *const Window, frame: *Frame) u32 {
    return frame.page.getViewport().outerWidth();
}

fn getOuterHeight(_: *const Window, frame: *Frame) u32 {
    return frame.page.getViewport().outerHeight();
}

fn getScreenPosition(_: *const Window) i32 {
    return 0;
}

// Chrome's scroll methods return a promise, settled once the scroll is done;
// ours are instant.
fn scrollToPromise(self: *Window, opts: ?Element.ScrollToOpts, y: ?i32, frame: *Frame) !js.Promise {
    try self.scrollTo(opts orelse .{ .opts = .{} }, y, frame);
    return frame.js.local.?.resolvePromise({});
}

fn scrollByPromise(self: *Window, opts: ?Element.ScrollToOpts, y: ?i32, frame: *Frame) !js.Promise {
    try self.scrollBy(opts orelse .{ .opts = .{} }, y, frame);
    return frame.js.local.?.resolvePromise({});
}

pub fn scrollTo(self: *Window, opts: Element.ScrollToOpts, y: ?i32, frame: *Frame) !void {
    const o = opts.offsets(y);
    const size = self._frame.document.scrollSize();
    const max_x = scrollLimit(size.width, self.getInnerWidth(self._frame));
    const max_y = scrollLimit(size.height, self.getInnerHeight(self._frame));
    const new_x: u32 = if (o.left) |left| @min(@as(u32, @intCast(@max(0, left))), max_x) else self._scroll_pos.x;
    const new_y: u32 = if (o.top) |top| @min(@as(u32, @intCast(@max(0, top))), max_y) else self._scroll_pos.y;

    if (new_x == self._scroll_pos.x and new_y == self._scroll_pos.y) {
        return;
    }

    self._scroll_pos.x = new_x;
    self._scroll_pos.y = new_y;
    self._scroll_pos.state = .scroll;

    // We dispatch scroll event asynchronously after 10ms. So we can throttle
    // them.
    try frame.js.scheduler.add(
        frame,
        struct {
            fn dispatch(_frame: *anyopaque) anyerror!?u32 {
                const f: *Frame = @ptrCast(@alignCast(_frame));
                const pos = &f.window._scroll_pos;
                // If the state isn't scroll, we can ignore safely to throttle
                // the events.
                if (pos.state != .scroll) {
                    return null;
                }

                const event = try Event.initTrusted(comptime .wrap("scroll"), .{ .bubbles = true }, f.page);
                try f._event_manager.dispatch(f.document.asEventTarget(), event);
                pos.state = .end;

                return null;
            }
        }.dispatch,
        10,
        .{ .blocks_done = false },
    );
    // We dispatch scrollend event asynchronously after 20ms.
    try frame.js.scheduler.add(
        frame,
        struct {
            fn dispatch(_frame: *anyopaque) anyerror!?u32 {
                const f: *Frame = @ptrCast(@alignCast(_frame));
                const pos = &f.window._scroll_pos;
                // Dispatch only if the state is .end.
                // If a scroll is pending, retry in 10ms.
                // If the state is .end, the event has been dispatched, so
                // ignore safely.
                switch (pos.state) {
                    .scroll => return 10,
                    .end => {},
                    .done => return null,
                }
                const event = try Event.initTrusted(comptime .wrap("scrollend"), .{ .bubbles = true }, f.page);
                try f._event_manager.dispatch(f.document.asEventTarget(), event);
                pos.state = .done;

                return null;
            }
        }.dispatch,
        20,
        .{ .blocks_done = false },
    );
}

fn scrollLimit(size: f64, visible: u32) u32 {
    const limit = size - @as(f64, @floatFromInt(visible));
    return @intFromFloat(std.math.clamp(limit, 0, std.math.maxInt(u32)));
}

pub fn scrollBy(self: *Window, opts: Element.ScrollToOpts, y: ?i32, frame: *Frame) !void {
    const o = opts.offsets(y);
    // The viewport has no honest extent, so a stored offset can sit above
    // maxInt(i32): widen before saturating back down.
    const absx: i32 = @intCast(@min(@as(i64, self._scroll_pos.x) + (o.left orelse 0), std.math.maxInt(i32)));
    const absy: i32 = @intCast(@min(@as(i64, self._scroll_pos.y) + (o.top orelse 0), std.math.maxInt(i32)));
    return self.scrollTo(.{ .x = absx }, absy, frame);
}

// only exposed when the binary is built with the -Dwpt_extensions flag
fn getWebDriver(_: *const Window) @import("WebDriver.zig") {
    return .{};
}

// "unhandledrejection" for a promise still rejected without a handler at the
// end of a microtask checkpoint, "rejectionhandled" for one that got a handler
// after that. Env.reportRejectedPromises reports an "unhandledrejection" the
// page doesn't cancel. Returns whether the event was cancelled.
pub fn unhandledPromiseRejection(self: *Window, no_handler: bool, promise: js.Promise, reason: ?js.Value, frame: *Frame) !bool {
    const event_name = if (no_handler) "unhandledrejection" else "rejectionhandled";

    const target = self.asEventTarget();
    if (!frame._event_manager.hasDirectListeners(target, event_name)) {
        return false;
    }

    const event = (try @import("event/PromiseRejectionEvent.zig").initTrusted(event_name, .{
        .reason = if (reason) |r| try r.persist() else null,
        .promise = try promise.persist(),
        .cancelable = no_handler,
    }, frame.page)).asEvent();
    // Keep the event alive past dispatch so we can read _prevent_default.
    event.acquireRef();
    defer event.releaseRef(frame.page);

    try frame._event_manager.dispatchDirect(target, event, .{ .context = "window.unhandledrejection" });
    return event._prevent_default;
}

// Some properties are readonly but [Replaceable]. They get assigned as own
// data properties on the underlying v8::object that represents the global (the
// Window)
fn replaceGlobalProperty(self: *Window, value: js.Value, comptime name: []const u8) void {
    const global = self._frame.js.globalObject(value.local);
    _ = global.defineOwnProperty(name, value, 0);
}

pub const Access = union(enum) {
    window: *Window,
    cross_origin: *CrossOriginWindow,

    pub fn init(callee: *Window, accessing: *Window) Access {
        if (callee == accessing) {
            // common enough that it's worth the check
            return .{ .window = accessing };
        }

        if (callee._frame.js.origin == accessing._frame.js.origin) {
            // two different windows, but same origin, return the full window
            return .{ .window = accessing };
        }

        return .{ .cross_origin = &accessing._cross_origin_wrapper };
    }
};

const PostMessageCallback = struct {
    frame: *Frame,
    source: *Window,
    arena: *lp.Arena,
    origin: []const u8,
    message: MessagePort.Message,

    fn deinit(self: *PostMessageCallback) void {
        self.arena.release();
    }

    // Called by the scheduler if the task is dropped before it runs. `run` and
    // `cancelled` are mutually exclusive, so the temp is released exactly once.
    fn cancelled(ctx: *anyopaque) void {
        const self: *PostMessageCallback = @ptrCast(@alignCast(ctx));
        self.message.release();
        self.deinit();
    }

    fn run(ctx: *anyopaque) !?u32 {
        const self: *PostMessageCallback = @ptrCast(@alignCast(ctx));
        defer self.deinit();
        defer self.message.releasePorts();

        const frame = self.frame;
        const window = frame.window;

        const event_target = window.asEventTarget();

        const data = self.message.data orelse {
            if (frame._event_manager.hasDirectListeners(event_target, "messageerror")) {
                const event = (try MessageEvent.initTrusted(comptime .wrap("messageerror"), .{
                    .origin = self.origin,
                    .source = .{ .window = self.source },
                    .ports = self.message.ports,
                    .bubbles = false,
                    .cancelable = false,
                }, frame.page)).asEvent();
                try frame._event_manager.dispatchDirect(event_target, event, .{ .context = "window.postMessage" });
            }
            return null;
        };

        // The MessageEvent takes ownership of the cloned temp and releases it on
        // teardown; if there are no listeners, release it here so it doesn't leak.
        if (!frame._event_manager.hasDirectListeners(event_target, "message")) {
            data.release();
            return null;
        }

        const event = (try MessageEvent.initTrusted(comptime .wrap("message"), .{
            .data = .{ .value = data },
            .origin = self.origin,
            .source = .{ .window = self.source },
            .ports = self.message.ports,
            .bubbles = false,
            .cancelable = false,
        }, frame.page)).asEvent();
        try frame._event_manager.dispatchDirect(event_target, event, .{ .context = "window.postMessage" });

        return null;
    }
};

// Checks whether a window.open features string contains a token, matched
// case-insensitively on whole-token boundaries (comma or whitespace separated).
// The features syntax is legacy and loose; the only tokens we interpret are
// noopener and noreferrer.
fn hasFeatureToken(features: []const u8, token: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, features, " \t\r\n,");
    while (it.next()) |raw| {
        // Trim a trailing =value if present — we only need the key.
        const key = if (std.mem.findScalarPos(u8, raw, 0, '=')) |eq| raw[0..eq] else raw;
        if (std.ascii.eqlIgnoreCase(key, token)) return true;
    }
    return false;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(Window);

    pub const Meta = struct {
        pub const name = "Window";
        pub var class_id: bridge.ClassId = undefined;
    };

    // Window.prototype keeps only the constants: the members below are own
    // properties of the global (see Snapshot.attachClass).
    pub const TEMPORARY = bridge.property(0, .{ .template = true, .readonly = true });
    pub const PERSISTENT = bridge.property(1, .{ .template = true, .readonly = true });

    // In Chrome's order: Object.keys(window) is a fingerprint.
    pub const window = bridge.accessor(Window.getWindow, null, .{ .deletable = false });
    pub const self = bridge.accessor(Window.getWindow, Window.setSelf, .{});
    pub const document = bridge.accessor(Window.getDocument, null, .{ .cache = .{ .internal = 1 }, .deletable = false });
    pub const name = bridge.accessor(Window.getName, Window.setName, .{});
    pub const location = bridge.accessor(Window.getLocation, Window.setLocation, .{ .deletable = false });
    pub const customElements = bridge.accessor(Window.getCustomElements, null, .{});
    pub const history = bridge.accessor(Window.getHistory, null, .{});
    pub const navigation = bridge.accessor(Window.getNavigation, Window.setNavigation, .{});
    // [Replaceable]
    pub const locationbar = bridge.accessor(Window.barGetter(.locationbar), Window.replacer("locationbar"), .{});
    pub const menubar = bridge.accessor(Window.barGetter(.menubar), Window.replacer("menubar"), .{});
    pub const personalbar = bridge.accessor(Window.barGetter(.personalbar), Window.replacer("personalbar"), .{});
    pub const scrollbars = bridge.accessor(Window.barGetter(.scrollbars), Window.replacer("scrollbars"), .{});
    pub const statusbar = bridge.accessor(Window.barGetter(.statusbar), Window.replacer("statusbar"), .{});
    pub const toolbar = bridge.accessor(Window.barGetter(.toolbar), Window.replacer("toolbar"), .{});
    pub const status = bridge.accessor(Window.getStatus, Window.setStatus, .{});
    pub const closed = bridge.accessor(Window.getClosed, null, .{});
    pub const frames = bridge.accessor(Window.getWindow, Window.setFrames, .{});
    pub const length = bridge.accessor(Window.getFramesLength, Window.setLength, .{});
    pub const top = bridge.accessor(Window.getTop, null, .{ .deletable = false });
    pub const opener = bridge.accessor(Window.getOpener, Window.setOpener, .{});
    pub const parent = bridge.accessor(Window.getParent, Window.setParent, .{});
    pub const frameElement = bridge.accessor(Window.getFrameElement, null, .{});
    pub const navigator = bridge.accessor(Window.getNavigator, null, .{});
    pub const origin = bridge.accessor(Window.getOrigin, Window.setOrigin, .{});
    pub const external = bridge.accessor(Window.getExternal, Window.replacer("external"), .{});
    pub const screen = bridge.accessor(Window.getScreen, Window.setScreen, .{});
    // [Replaceable] (CSSOM-View): the getter reads the page's runtime viewport
    // (overridable via Emulation.setDeviceMetricsOverride); the setter overwrites
    // the attribute rather than throwing.
    pub const innerWidth = bridge.accessor(Window.getInnerWidth, Window.setInnerWidth, .{});
    pub const innerHeight = bridge.accessor(Window.getInnerHeight, Window.setInnerHeight, .{});
    pub const scrollX = bridge.accessor(Window.getScrollX, Window.setScrollX, .{});
    pub const pageXOffset = bridge.accessor(Window.getScrollX, Window.setPageXOffset, .{});
    pub const scrollY = bridge.accessor(Window.getScrollY, Window.setScrollY, .{});
    pub const pageYOffset = bridge.accessor(Window.getScrollY, Window.setPageYOffset, .{});
    pub const visualViewport = bridge.accessor(Window.getVisualViewport, Window.setVisualViewport, .{});
    pub const screenX = bridge.accessor(Window.getScreenPosition, Window.setScreenX, .{});
    pub const screenY = bridge.accessor(Window.getScreenPosition, Window.setScreenY, .{});
    pub const outerWidth = bridge.accessor(Window.getOuterWidth, Window.setOuterWidth, .{});
    pub const outerHeight = bridge.accessor(Window.getOuterHeight, Window.setOuterHeight, .{});
    pub const devicePixelRatio = bridge.accessor(Window.getDevicePixelRatio, Window.setDevicePixelRatio, .{});
    pub const onpagereveal = EventTarget.handlerAccessor(Window, "pagereveal");
    pub const event = bridge.accessor(Window.getEvent, Window.setEvent, .{ .null_as_undefined = true });
    pub const clientInformation = bridge.accessor(Window.getNavigator, Window.replacer("clientInformation"), .{});
    pub const screenLeft = bridge.accessor(Window.getScreenPosition, Window.setScreenLeft, .{});
    pub const screenTop = bridge.accessor(Window.getScreenPosition, Window.setScreenTop, .{});
    pub const styleMedia = bridge.accessor(Window.getStyleMedia, null, .{});
    pub const onsearch = EventTarget.handlerAccessor(Window, "search");
    pub const onappinstalled = EventTarget.handlerAccessor(Window, "appinstalled");
    pub const onbeforeinstallprompt = EventTarget.handlerAccessor(Window, "beforeinstallprompt");
    pub const onabort = EventTarget.handlerAccessor(Window, "abort");
    pub const onbeforeinput = EventTarget.handlerAccessor(Window, "beforeinput");
    pub const onbeforematch = EventTarget.handlerAccessor(Window, "beforematch");
    pub const onbeforetoggle = EventTarget.handlerAccessor(Window, "beforetoggle");
    pub const onblur = EventTarget.handlerAccessor(Window, "blur");
    pub const oncancel = EventTarget.handlerAccessor(Window, "cancel");
    pub const oncanplay = EventTarget.handlerAccessor(Window, "canplay");
    pub const oncanplaythrough = EventTarget.handlerAccessor(Window, "canplaythrough");
    pub const onchange = EventTarget.handlerAccessor(Window, "change");
    pub const onclick = EventTarget.handlerAccessor(Window, "click");
    pub const onclose = EventTarget.handlerAccessor(Window, "close");
    pub const oncommand = EventTarget.handlerAccessor(Window, "command");
    pub const oncontentvisibilityautostatechange = EventTarget.handlerAccessor(Window, "contentvisibilityautostatechange");
    pub const oncontextlost = EventTarget.handlerAccessor(Window, "contextlost");
    pub const oncontextmenu = EventTarget.handlerAccessor(Window, "contextmenu");
    pub const oncontextrestored = EventTarget.handlerAccessor(Window, "contextrestored");
    pub const oncuechange = EventTarget.handlerAccessor(Window, "cuechange");
    pub const ondblclick = EventTarget.handlerAccessor(Window, "dblclick");
    pub const ondrag = EventTarget.handlerAccessor(Window, "drag");
    pub const ondragend = EventTarget.handlerAccessor(Window, "dragend");
    pub const ondragenter = EventTarget.handlerAccessor(Window, "dragenter");
    pub const ondragleave = EventTarget.handlerAccessor(Window, "dragleave");
    pub const ondragover = EventTarget.handlerAccessor(Window, "dragover");
    pub const ondragstart = EventTarget.handlerAccessor(Window, "dragstart");
    pub const ondrop = EventTarget.handlerAccessor(Window, "drop");
    pub const ondurationchange = EventTarget.handlerAccessor(Window, "durationchange");
    pub const onemptied = EventTarget.handlerAccessor(Window, "emptied");
    pub const onended = EventTarget.handlerAccessor(Window, "ended");
    pub const onerror = EventTarget.handlerAccessor(Window, "error");
    pub const onfocus = EventTarget.handlerAccessor(Window, "focus");
    pub const onformdata = EventTarget.handlerAccessor(Window, "formdata");
    pub const oninput = EventTarget.handlerAccessor(Window, "input");
    pub const oninvalid = EventTarget.handlerAccessor(Window, "invalid");
    pub const onkeydown = EventTarget.handlerAccessor(Window, "keydown");
    pub const onkeypress = EventTarget.handlerAccessor(Window, "keypress");
    pub const onkeyup = EventTarget.handlerAccessor(Window, "keyup");
    pub const onload = EventTarget.handlerAccessor(Window, "load");
    pub const onloadeddata = EventTarget.handlerAccessor(Window, "loadeddata");
    pub const onloadedmetadata = EventTarget.handlerAccessor(Window, "loadedmetadata");
    pub const onloadstart = EventTarget.handlerAccessor(Window, "loadstart");
    pub const onmousedown = EventTarget.handlerAccessor(Window, "mousedown");
    pub const onmouseenter = EventTarget.handlerAccessor(Window, "mouseenter");
    pub const onmouseleave = EventTarget.handlerAccessor(Window, "mouseleave");
    pub const onmousemove = EventTarget.handlerAccessor(Window, "mousemove");
    pub const onmouseout = EventTarget.handlerAccessor(Window, "mouseout");
    pub const onmouseover = EventTarget.handlerAccessor(Window, "mouseover");
    pub const onmouseup = EventTarget.handlerAccessor(Window, "mouseup");
    pub const onmousewheel = EventTarget.handlerAccessor(Window, "mousewheel");
    pub const onpause = EventTarget.handlerAccessor(Window, "pause");
    pub const onplay = EventTarget.handlerAccessor(Window, "play");
    pub const onplaying = EventTarget.handlerAccessor(Window, "playing");
    pub const onprogress = EventTarget.handlerAccessor(Window, "progress");
    pub const onratechange = EventTarget.handlerAccessor(Window, "ratechange");
    pub const onreset = EventTarget.handlerAccessor(Window, "reset");
    pub const onresize = EventTarget.handlerAccessor(Window, "resize");
    pub const onscroll = EventTarget.handlerAccessor(Window, "scroll");
    pub const onscrollend = EventTarget.handlerAccessor(Window, "scrollend");
    pub const onsecuritypolicyviolation = EventTarget.handlerAccessor(Window, "securitypolicyviolation");
    pub const onseeked = EventTarget.handlerAccessor(Window, "seeked");
    pub const onseeking = EventTarget.handlerAccessor(Window, "seeking");
    pub const onselect = EventTarget.handlerAccessor(Window, "select");
    pub const onslotchange = EventTarget.handlerAccessor(Window, "slotchange");
    pub const onstalled = EventTarget.handlerAccessor(Window, "stalled");
    pub const onsubmit = EventTarget.handlerAccessor(Window, "submit");
    pub const onsuspend = EventTarget.handlerAccessor(Window, "suspend");
    pub const ontimeupdate = EventTarget.handlerAccessor(Window, "timeupdate");
    pub const ontoggle = EventTarget.handlerAccessor(Window, "toggle");
    pub const onvolumechange = EventTarget.handlerAccessor(Window, "volumechange");
    pub const onwaiting = EventTarget.handlerAccessor(Window, "waiting");
    pub const onwebkitanimationend = EventTarget.handlerAccessor(Window, "webkitanimationend");
    pub const onwebkitanimationiteration = EventTarget.handlerAccessor(Window, "webkitanimationiteration");
    pub const onwebkitanimationstart = EventTarget.handlerAccessor(Window, "webkitanimationstart");
    pub const onwebkittransitionend = EventTarget.handlerAccessor(Window, "webkittransitionend");
    pub const onwheel = EventTarget.handlerAccessor(Window, "wheel");
    pub const onauxclick = EventTarget.handlerAccessor(Window, "auxclick");
    pub const ongotpointercapture = EventTarget.handlerAccessor(Window, "gotpointercapture");
    pub const onlostpointercapture = EventTarget.handlerAccessor(Window, "lostpointercapture");
    pub const onpointerdown = EventTarget.handlerAccessor(Window, "pointerdown");
    pub const onpointermove = EventTarget.handlerAccessor(Window, "pointermove");
    pub const onpointerup = EventTarget.handlerAccessor(Window, "pointerup");
    pub const onpointercancel = EventTarget.handlerAccessor(Window, "pointercancel");
    pub const onpointerover = EventTarget.handlerAccessor(Window, "pointerover");
    pub const onpointerout = EventTarget.handlerAccessor(Window, "pointerout");
    pub const onpointerenter = EventTarget.handlerAccessor(Window, "pointerenter");
    pub const onpointerleave = EventTarget.handlerAccessor(Window, "pointerleave");
    pub const onselectstart = EventTarget.handlerAccessor(Window, "selectstart");
    pub const onselectionchange = EventTarget.handlerAccessor(Window, "selectionchange");
    pub const onanimationcancel = EventTarget.handlerAccessor(Window, "animationcancel");
    pub const onanimationend = EventTarget.handlerAccessor(Window, "animationend");
    pub const onanimationiteration = EventTarget.handlerAccessor(Window, "animationiteration");
    pub const onanimationstart = EventTarget.handlerAccessor(Window, "animationstart");
    pub const ontransitionrun = EventTarget.handlerAccessor(Window, "transitionrun");
    pub const ontransitionstart = EventTarget.handlerAccessor(Window, "transitionstart");
    pub const ontransitionend = EventTarget.handlerAccessor(Window, "transitionend");
    pub const ontransitioncancel = EventTarget.handlerAccessor(Window, "transitioncancel");
    pub const onbeforexrselect = EventTarget.handlerAccessor(Window, "beforexrselect");
    pub const onafterprint = EventTarget.handlerAccessor(Window, "afterprint");
    pub const onbeforeprint = EventTarget.handlerAccessor(Window, "beforeprint");
    pub const onbeforeunload = EventTarget.handlerAccessor(Window, "beforeunload");
    pub const onhashchange = EventTarget.handlerAccessor(Window, "hashchange");
    pub const onlanguagechange = EventTarget.handlerAccessor(Window, "languagechange");
    pub const onmessage = EventTarget.handlerAccessor(Window, "message");
    pub const onmessageerror = EventTarget.handlerAccessor(Window, "messageerror");
    pub const onoffline = EventTarget.handlerAccessor(Window, "offline");
    pub const ononline = EventTarget.handlerAccessor(Window, "online");
    pub const onpagehide = EventTarget.handlerAccessor(Window, "pagehide");
    pub const onpageshow = EventTarget.handlerAccessor(Window, "pageshow");
    pub const onpopstate = EventTarget.handlerAccessor(Window, "popstate");
    pub const onrejectionhandled = EventTarget.handlerAccessor(Window, "rejectionhandled");
    pub const onstorage = EventTarget.handlerAccessor(Window, "storage");
    pub const onunhandledrejection = EventTarget.handlerAccessor(Window, "unhandledrejection");
    pub const onunload = EventTarget.handlerAccessor(Window, "unload");
    pub const isSecureContext = bridge.accessor(Window.getIsSecureContext, null, .{});
    pub const crossOriginIsolated = bridge.accessor(Window.getCrossOriginIsolated, null, .{});
    pub const scheduler = bridge.accessor(Window.getScheduler, Window.replacer("scheduler"), .{});
    pub const performance = bridge.accessor(Window.getPerformance, Window.setPerformance, .{});
    // See TrustedTypes.exposed.
    pub const trustedTypes = bridge.accessor(Window.getTrustedTypes, null, .{ .when = TrustedTypes.exposed });
    pub const crypto = bridge.accessor(Window.getCrypto, null, .{});
    pub const indexedDB = bridge.accessor(Window.getIndexedDB, null, .{});
    pub const localStorage = bridge.accessor(Window.getLocalStorage, null, .{});
    pub const sessionStorage = bridge.accessor(Window.getSessionStorage, null, .{});
    pub const alert = bridge.function(struct {
        fn alert(_: *const Window, message: ?[]const u8, frame: *Frame) void {
            var response: Notification.DialogResponse = .{};
            frame._session.notification.dispatch(.javascript_dialog_opening, &.{
                .url = frame.url,
                .message = message orelse "",
                .dialog_type = "alert",
                .response = &response,
            });
            // Return value is void; we still pop a pre-armed response so the
            // CDP client's pre-arm doesn't leak across to the next dialog.
        }
    }.alert, .{});
    pub const atob = bridge.function(Window.atob, .{});
    pub const blur = bridge.function(Window.blur, .{});
    pub const btoa = bridge.function(Window.btoa, .{});
    pub const cancelAnimationFrame = bridge.function(Window.cancelAnimationFrame, .{});
    pub const cancelIdleCallback = bridge.function(Window.cancelIdleCallback, .{});
    pub const captureEvents = bridge.function(Window.legacyEvents, .{});
    pub const clearInterval = bridge.function(Window.clearInterval, .{});
    pub const clearTimeout = bridge.function(Window.clearTimeout, .{});
    pub const close = bridge.function(Window.close, .{});
    pub const confirm = bridge.function(struct {
        fn confirm(_: *const Window, message: ?[]const u8, frame: *Frame) bool {
            var response: Notification.DialogResponse = .{};
            frame._session.notification.dispatch(.javascript_dialog_opening, &.{
                .url = frame.url,
                .message = message orelse "",
                .dialog_type = "confirm",
                .response = &response,
            });
            return response.accept;
        }
    }.confirm, .{});
    pub const createImageBitmap = bridge.function(Window.createImageBitmap, .{ .overloaded = true });
    pub const fetch = bridge.function(Window.fetch, .{});
    pub const find = bridge.function(Window.find, .{});
    pub const focus = bridge.function(Window.focus, .{});
    pub const getComputedStyle = bridge.function(_getComputedStyle, .{});
    fn _getComputedStyle(win: *const Window, element: *Element, pseudo_element: ?[]const u8, frame: *Frame) !*CSSStyleDeclaration {
        return (try win.getComputedStyle(element, pseudo_element, frame)).asCSSStyleDeclaration();
    }
    pub const getSelection = bridge.function(Window.getSelection, .{});
    pub const matchMedia = bridge.function(Window.matchMedia, .{});
    pub const moveBy = bridge.function(Window.moveOrResize, .{});
    pub const moveTo = bridge.function(Window.moveOrResize, .{});
    pub const open = bridge.function(Window.open, .{});
    pub const postMessage = bridge.function(Window.postMessage, .{});
    pub const print = bridge.function(Window.print, .{});
    pub const prompt = bridge.function(struct {
        fn prompt(_: *const Window, message: ?[]const u8, default_text: ?[]const u8, frame: *Frame) ?[]const u8 {
            var response: Notification.DialogResponse = .{};
            frame._session.notification.dispatch(.javascript_dialog_opening, &.{
                .url = frame.url,
                .message = message orelse "",
                .dialog_type = "prompt",
                .response = &response,
            });
            if (!response.accept) return null;
            // Pre-armed promptText wins when present. Otherwise fall back to
            // the dialog's defaultText (second arg to window.prompt) — Chrome's
            // accept-without-typing behavior. If both are absent, return ""
            // per CDP spec
            // (https://chromedevtools.github.io/devtools-protocol/tot/Page/#method-handleJavaScriptDialog).
            return response.prompt_text orelse default_text orelse "";
        }
    }.prompt, .{});
    pub const queueMicrotask = bridge.function(Window.queueMicrotask, .{});
    pub const releaseEvents = bridge.function(Window.legacyEvents, .{});
    pub const reportError = bridge.function(Window.reportError, .{});
    pub const requestAnimationFrame = bridge.function(Window.requestAnimationFrame, .{});
    pub const requestIdleCallback = bridge.function(Window.requestIdleCallback, .{});
    pub const resizeBy = bridge.function(Window.moveOrResize, .{});
    pub const resizeTo = bridge.function(Window.moveOrResize, .{});
    pub const scroll = bridge.function(Window.scrollToPromise, .{ .length = 0 });
    pub const scrollBy = bridge.function(Window.scrollByPromise, .{ .length = 0 });
    pub const scrollTo = bridge.function(Window.scrollToPromise, .{ .length = 0 });
    pub const setInterval = bridge.function(Window.setInterval, .{});
    pub const setTimeout = bridge.function(Window.setTimeout, .{});
    pub const stop = bridge.function(Window.stop, .{});
    pub const structuredClone = bridge.function(Window.structuredClone, .{});
    pub const webkitCancelAnimationFrame = bridge.function(Window.cancelAnimationFrame, .{});
    pub const webkitRequestAnimationFrame = bridge.function(Window.requestAnimationFrame, .{});
    // Holds its place in the key order: Context.installConsole replaces it
    // with the data property Chrome has.
    pub const chrome = bridge.accessor(Window.getChrome, null, .{});
    pub const crashReport = bridge.accessor(Window.getCrashReport, null, .{});
    pub const cookieStore = bridge.accessor(Window.getCookieStore, null, .{});
    pub const ondevicemotion = EventTarget.handlerAccessor(Window, "devicemotion");
    pub const ondeviceorientation = EventTarget.handlerAccessor(Window, "deviceorientation");
    pub const ondeviceorientationabsolute = EventTarget.handlerAccessor(Window, "deviceorientationabsolute");
    pub const onpointerrawupdate = EventTarget.handlerAccessor(Window, "pointerrawupdate");
    pub const caches = bridge.accessor(Window.getCaches, null, .{});
    pub const documentPictureInPicture = bridge.accessor(Window.getDocumentPictureInPicture, null, .{});
    pub const fetchLater = bridge.function(Window.fetchLater, .{});
    pub const getScreenDetails = bridge.function(Window.getScreenDetails, .{});
    pub const queryLocalFonts = bridge.function(Window.queryLocalFonts, .{ .length = 0 });
    pub const showDirectoryPicker = bridge.function(Window.showPicker, .{});
    pub const showOpenFilePicker = bridge.function(Window.showPicker, .{});
    pub const showSaveFilePicker = bridge.function(Window.showPicker, .{});
    pub const originAgentCluster = bridge.accessor(Window.getOriginAgentCluster, null, .{});
    pub const viewport = bridge.accessor(Window.getViewport, Window.setViewport, .{});
    pub const onpageswap = EventTarget.handlerAccessor(Window, "pageswap");
    pub const credentialless = bridge.accessor(Window.getCredentialless, null, .{});
    pub const fence = bridge.accessor(Window.getFence, null, .{});
    pub const launchQueue = bridge.accessor(Window.getLaunchQueue, null, .{});
    pub const speechSynthesis = bridge.accessor(Window.getSpeechSynthesis, null, .{});
    pub const onscrollsnapchange = EventTarget.handlerAccessor(Window, "scrollsnapchange");
    pub const onscrollsnapchanging = EventTarget.handlerAccessor(Window, "scrollsnapchanging");
    pub const ongamepadconnected = EventTarget.handlerAccessor(Window, "gamepadconnected");
    pub const ongamepaddisconnected = EventTarget.handlerAccessor(Window, "gamepaddisconnected");
    pub const requestResize = bridge.function(Window.requestResize, .{});
    pub const webkitRequestFileSystem = bridge.function(Window.webkitRequestFileSystem, .{});
    pub const webkitResolveLocalFileSystemURL = bridge.function(Window.webkitResolveLocalFileSystemURL, .{});
    // Non-enumerable in Chrome: in no key list.
    pub const offscreenBuffering = bridge.accessor(Window.getOffscreenBuffering, Window.replacer("offscreenBuffering"), .{ .enumerable = false });

    pub const index = bridge.indexed(Window.getFrame, null, .{ .null_as_undefined = true });
    pub const webdriver = bridge.accessor(Window.getWebDriver, null, .{ .wpt_only = true });
};

const CrossOriginWindow = struct {
    window: *Window,

    pub fn postMessage(self: *CrossOriginWindow, message: js.Value, target_origin_or_options: ?js.Value, transfer: ?js.Value, frame: *Frame) !void {
        return self.window.postMessage(message, target_origin_or_options, transfer, frame);
    }

    pub fn getTop(self: *CrossOriginWindow, frame: *Frame) Access {
        return self.window.getTop(frame);
    }

    fn getParent(self: *CrossOriginWindow, frame: *Frame) Access {
        return self.window.getParent(frame);
    }

    // Every property outside the cross-origin allowlist throws a SecurityError
    // DOMException, as in Chrome ("Blocked a frame with origin ... from
    // accessing a cross-origin frame"). Only reached when no real property
    // matches (the interceptor is non-masking).
    fn getNamed(self: *const CrossOriginWindow, name: []const u8) ![]const u8 {
        if (self.isAllowedNamed(name)) return error.NotHandled;
        return error.SecurityError;
    }

    fn setNamed(self: *const CrossOriginWindow, name: []const u8, _: js.Value) !void {
        if (self.isAllowedNamed(name)) return error.NotHandled;
        return error.SecurityError;
    }

    fn isAllowedNamed(self: *const CrossOriginWindow, name: []const u8) bool {
        // CrossOriginPropertyFallback: "then" reads as undefined, so awaiting
        // or resolving a promise with a cross-origin window doesn't throw.
        if (std.mem.eql(u8, name, "then")) return true;
        // Location isn't implemented cross-origin yet; keep reading it as
        // undefined rather than throwing on a legitimate access.
        if (std.mem.eql(u8, name, "location")) return true;
        // A child browsing context's name is readable cross-origin.
        for (self.window._frame.child_frames.items) |child| {
            if (std.mem.eql(u8, child.window._name, name)) return true;
        }
        return false;
    }

    fn getFramesLength(self: *const CrossOriginWindow) u32 {
        return self.window.getFramesLength();
    }

    fn getWindow(self: *CrossOriginWindow, frame: *Frame) Access {
        return Access.init(frame.window, self.window);
    }

    fn getOpener(self: *CrossOriginWindow, frame: *Frame) ?Access {
        return self.window.getOpener(frame);
    }

    fn getClosed(self: *const CrossOriginWindow) bool {
        return self.window.getClosed();
    }

    pub fn close(self: *CrossOriginWindow) void {
        self.window.close();
    }

    pub fn focus(self: *CrossOriginWindow) void {
        self.window.focus();
    }

    pub fn blur(self: *CrossOriginWindow) void {
        self.window.blur();
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(CrossOriginWindow);

        pub const Meta = struct {
            pub const name = "CrossOriginWindow";
            pub var class_id: bridge.ClassId = undefined;
            // Chrome's cross-origin window proxies have no interface object.
            pub const no_interface_object = true;
        };

        pub const postMessage = bridge.function(CrossOriginWindow.postMessage, .{});
        pub const close = bridge.function(CrossOriginWindow.close, .{});
        pub const focus = bridge.function(CrossOriginWindow.focus, .{});
        pub const blur = bridge.function(CrossOriginWindow.blur, .{});
        pub const window = bridge.accessor(CrossOriginWindow.getWindow, null, .{});
        pub const self = bridge.accessor(CrossOriginWindow.getWindow, null, .{});
        pub const frames = bridge.accessor(CrossOriginWindow.getWindow, null, .{});
        pub const top = bridge.accessor(CrossOriginWindow.getTop, null, .{});
        pub const parent = bridge.accessor(CrossOriginWindow.getParent, null, .{});
        pub const opener = bridge.accessor(CrossOriginWindow.getOpener, null, .{});
        pub const closed = bridge.accessor(CrossOriginWindow.getClosed, null, .{});
        pub const length = bridge.accessor(CrossOriginWindow.getFramesLength, null, .{});
        pub const @"[str]" = bridge.namedIndexed(CrossOriginWindow.getNamed, CrossOriginWindow.setNamed, null, null, null, .{});
    };
};

const testing = @import("../../testing.zig");
test "WebApi: Window" {
    try testing.htmlRunner("window", .{});
}

test "WebApi: Window cross-origin isolation" {
    try testing.htmlRunner("cross_origin_isolation.html", .{});
}

test "WebApi: Window scroll" {
    try testing.htmlRunner("window_scroll.html", .{});
}

test "WebApi: Window.onerror" {
    try testing.htmlRunner("event/report_error.html", .{});
}
