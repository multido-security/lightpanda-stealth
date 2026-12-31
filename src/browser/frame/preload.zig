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

// Speculative fetching: <link rel=preload/modulepreload> hints and the
// pre-parse scan of the raw HTML. All of it only starts downloads early —
// consumption happens when the real element or import shows up: in
// ScriptManager / ScriptManagerBase for scripts, Frame.loadExternalStylesheet
// for stylesheets and resource_load.image for images.

const std = @import("std");
const lp = @import("lightpanda");

const HttpClient = @import("../../network/HttpClient.zig");

const URL = @import("../URL.zig");
const Frame = @import("../Frame.zig");
const ScriptManager = @import("../ScriptManager.zig");
const Parser = @import("../parser/Parser.zig");
const Element = @import("../webapi/Element.zig");
const Image = @import("../webapi/element/html/Image.zig");
const MediaQuery = @import("../css/MediaQuery.zig");
const resource_load = @import("resource_load.zig");

const log = lp.log;
const Allocator = std.mem.Allocator;

// start prefetching <link rel="preload" as="script" href=...>`. element is the
// hint <link> to fire load/error on.
pub fn scriptHint(frame: *Frame, element: *Element.Html, href: []const u8) bool {
    if (frame.isGoingAway() or frame._parse_mode == .fragment) {
        return false;
    }

    const arena = frame.getArena(.small, "preload.scriptHint") catch return false;
    defer arena.release();

    const resolved = URL.resolve(arena.allocator(), frame.base(), href, .{ .encoding = frame.charset }) catch return false;
    if (!URL.isRemoteScheme(resolved)) {
        return false;
    }
    return frame._script_manager.preloadScript(resolved, .{ .link = element }) catch false;
}

// start prefetching <link rel="modulepreload" href=...>. element is the hint
// <link> to fire load/error on, null when the hint came from the prescan.
pub fn moduleHint(frame: *Frame, element: ?*Element.Html, href: []const u8) bool {
    if (frame.isGoingAway() or frame._parse_mode == .fragment) {
        return false;
    }

    if (hasNonRemoteScheme(href)) {
        return false;
    }

    // The url becomes the imported_modules key, which must outlive the fetch
    // so it lives on the frame arena
    const resolved = URL.resolve(frame.page_arena, frame.base(), href, .{ .encoding = frame.charset }) catch return false;
    if (!URL.isRemoteScheme(resolved)) {
        return false;
    }

    return frame._script_manager.base.preloadModuleHint(element, resolved, frame.url) catch false;
}

// Scan the HTML for scripts, stylesheets and images before parsing so that we
// can start fetching them ASAP, as Chrome's preload scanner does. The downside
// is we might accidentally fetch more than we should, but the upside can be a
// pretty significant performance improvement.
// Without this, N large blocking <script src=...> tags are downloaded serially.
// This essentially does the same thing as the <link preload/preloadModule> but
// without needing anything special from the HTML.
//
// The requests go out by urgency, and the less urgent ones wait for the <body>
// (see HttpClient.Owner.tight).
pub fn prescan(frame: *Frame, html: []const u8) void {
    if (frame.isGoingAway() or frame._parse_mode == .fragment) {
        return;
    }
    const arena = frame.getArena(.small, "preload.prescan") catch return;
    defer arena.release();

    const http_client = &frame._session.browser.http_client;
    http_client.cork();
    defer http_client.uncork();

    var scan = Prescan{ .frame = frame, .base = frame.base(), .arena = arena.allocator() };
    Parser.prescan(html, frame.charset, &scan, Prescan.callback);
}

const Prescan = struct {
    frame: *Frame,
    arena: Allocator,
    base: [:0]const u8,
    // Whether an image came by. The scripts and stylesheets after it matter
    // less to Blink.
    late: bool = false,

    const late_priority = "u=2";

    fn callback(ctx: *anyopaque, found: *const Parser.PrescanFound) callconv(.c) void {
        const self: *Prescan = @ptrCast(@alignCast(ctx));
        self.start(found) catch |err| {
            log.debug(.http, "prescan", .{ .err = err, .url = found.url.slice() });
        };
    }

    fn start(self: *Prescan, found: *const Parser.PrescanFound) !void {
        const frame = self.frame;
        const cors: ScriptManager.CorsMode = switch (found.cors) {
            .anonymous => .anonymous,
            .use_credentials => .use_credentials,
            .none, _ => .no_cors,
        };

        switch (found.kind) {
            .base => {
                self.base = try URL.resolve(self.arena, self.base, found.url.slice(), .{ .encoding = frame.charset });
            },
            .script, .deferred_script, .preload_script => {
                const resolved = self.resolve(self.arena, found.url.slice()) orelse return;
                _ = try frame._script_manager.preloadScript(resolved, .{ .prescan = .{
                    .cors = cors,
                    .h2_priority = if (found.kind == .deferred_script and found.priority != .high)
                        null
                    else if (found.kind == .script and self.late)
                        late_priority
                    else
                        ScriptManager.blocking_priority,
                } });
            },
            .module => {
                // The url becomes the imported_modules key, which must
                // outlive the fetch so it lives on the frame arena.
                const resolved = self.resolve(frame.page_arena, found.url.slice()) orelse return;
                _ = try frame._script_manager.base.preloadModuleHint(null, resolved, frame.url);
            },
            .stylesheet, .preload_stylesheet => {
                const in_use = MediaQuery.matches(found.media.slice(), frame.page.getViewport());
                if (in_use == false and found.kind == .preload_stylesheet) {
                    return;
                }
                const resolved = self.resolve(frame.page_arena, found.url.slice()) orelse return;
                _ = try Stylesheet.start(frame, resolved, cors, if (in_use == false)
                    Stylesheet.unused_priority
                else if (found.kind == .stylesheet and self.late)
                    late_priority
                else
                    null);
            },
            .image, .small_image => {
                self.late = true;
                const src = Image.pickCandidate(found.srcset.slice(), found.url.slice(), frame.page.getViewport().width);
                const resolved = self.resolve(frame.page_arena, src orelse found.url.slice()) orelse return;
                _ = try resource_load.preload(frame, resolved, .{ .image = .{
                    .small = found.kind == .small_image,
                    .fetch_priority = found.priority,
                } });
            },
            .preload_image => {
                if (MediaQuery.matches(found.media.slice(), frame.page.getViewport()) == false) {
                    return;
                }
                const resolved = self.resolve(frame.page_arena, found.url.slice()) orelse return;
                _ = try resource_load.preload(frame, resolved, .{ .link = null });
            },
            _ => {},
        }
    }

    // null when there's nothing to fetch over the network
    fn resolve(self: *const Prescan, arena: Allocator, href: []const u8) ?[:0]const u8 {
        if (hasNonRemoteScheme(href)) {
            return null;
        }
        const resolved = URL.resolve(arena, self.base, href, .{ .encoding = self.frame.charset }) catch return null;
        return if (URL.isRemoteScheme(resolved)) resolved else null;
    }
};

// A stylesheet fetched without waiting for it: one the prescan found, for
// Frame.loadExternalStylesheet to take, or one whose media doesn't match, which
// holds up nothing. Lives in the page arena, response and all.
pub const Stylesheet = struct {
    frame: *Frame,
    url: [:0]const u8,
    // The link to give it to once it's in, with a load slot held, if nobody
    // takes it.
    link: ?*Element.Html.Link = null,
    generation: u32 = 0,
    transfer_id: u32 = 0,
    state: enum { loading, settled } = .loading,
    // 0 when the request failed.
    status: u16 = 0,
    content_type: ?[]const u8 = null,
    body: std.ArrayList(u8) = .empty,

    pub const accept = "text/css,*/*;q=0.1";

    // The Priority of a stylesheet whose media doesn't match.
    const unused_priority = "u=4";

    // `url` is in the page arena. Null when stylesheets aren't loaded.
    fn start(frame: *Frame, url: [:0]const u8, cors: ScriptManager.CorsMode, h2_priority: ?[]const u8) !?*Stylesheet {
        if (frame._session.load_resources.stylesheet == false) {
            return null;
        }
        const entry = try frame._stylesheet_preloads.getOrPut(frame.page_arena, url);
        if (entry.found_existing) {
            return entry.value_ptr.*;
        }
        errdefer _ = frame._stylesheet_preloads.remove(url);

        const self = try frame.page_arena.create(Stylesheet);
        self.* = .{ .frame = frame, .url = url };
        entry.value_ptr.* = self;

        const settings = ScriptManager.corsModeSettings(cors);
        const transfer = try frame.newRequest(.{
            .ctx = self,
            .url = url,
            .method = .GET,
            .origin = frame.origin,
            .request_mode = settings.request_mode,
            .credentials_mode = settings.credentials_mode,
            .resource_type = .stylesheet,
            .h2_priority = h2_priority,
            .header_callback = headerCallback,
            .data_callback = dataCallback,
            .done_callback = doneCallback,
            .error_callback = errorCallback,
            .shutdown_callback = shutdownCallback,
        });
        {
            errdefer transfer.deinit();
            try transfer.setHeader("Accept", accept, .{});
            try frame.headersForRequest(transfer, .{});
        }
        self.transfer_id = transfer.id;

        // From here on the transfer settles it.
        transfer.submit() catch {};
        return self;
    }

    // Loads a link's stylesheet that isn't in use as its media doesn't match.
    // The parser doesn't wait for it, the load event does.
    pub fn loadUnused(frame: *Frame, link: *Element.Html.Link, url: [:0]const u8) !void {
        const cors = ScriptManager.corsMode(link.asElement(), false);
        const self = (try start(frame, try frame.page_arena.dupeSentinel(u8, url, 0), cors, unused_priority)).?;
        _ = frame._stylesheet_preloads.remove(url);
        self.link = link;
        self.generation = link._generation;
        frame._pending_loads += 1;
        if (self.state == .settled) {
            self.finish();
        }
    }

    pub fn response(self: *const Stylesheet) Frame.StylesheetResponse {
        return .{
            .url = self.url,
            .status = self.status,
            .content_type = self.content_type,
            .body = self.body.items,
        };
    }

    fn settle(self: *Stylesheet) void {
        self.state = .settled;
        if (self.link != null) {
            self.finish();
        }
    }

    fn finish(self: *Stylesheet) void {
        const frame = self.frame;
        const link = self.link.?;
        self.link = null;
        if (frame.isGoingAway()) {
            frame._pending_loads -|= 1;
            return;
        }
        // Unless the link went on to another stylesheet.
        if (link._generation == self.generation) {
            frame.applyStylesheet(link, self.response(), self.generation) catch |err| {
                log.warn(.http, "external stylesheet", .{ .err = err, .url = self.url });
            };
        }
        frame.pendingLoadCompleted();
    }

    // Waits for the stylesheet, if the prescan found it. Single use: a second
    // link to it makes a request of its own.
    pub fn take(frame: *Frame, url: [:0]const u8) ?*const Stylesheet {
        const self = (frame._stylesheet_preloads.fetchRemove(url) orelse return null).value;
        if (self.state == .settled) {
            return self;
        }

        // As a sync request does: nothing else is delivered on the parser's
        // stack.
        const http_client = &frame._session.browser.http_client;
        http_client.blockOn(frame._frame_id, self.transfer_id) catch return null;
        defer http_client.releaseBlocking(frame._frame_id);
        while (self.state == .loading) {
            _ = http_client.tickSync(200) catch return null;
        }
        return self;
    }

    fn headerCallback(transfer: *HttpClient.Transfer) !HttpClient.Transfer.HeaderResult {
        const self: *Stylesheet = @ptrCast(@alignCast(transfer.req.ctx));
        self.status = transfer.responseStatus() orelse 0;
        if (transfer.contentType()) |content_type| {
            self.content_type = try self.frame.page_arena.dupe(u8, content_type);
        }
        return .proceed;
    }

    fn dataCallback(transfer: *HttpClient.Transfer, data: []const u8) !void {
        const self: *Stylesheet = @ptrCast(@alignCast(transfer.req.ctx));
        try self.body.appendSlice(self.frame.page_arena, data);
    }

    fn doneCallback(ctx: *anyopaque) !void {
        const self: *Stylesheet = @ptrCast(@alignCast(ctx));
        self.settle();
    }

    fn errorCallback(ctx: *anyopaque, err: anyerror) void {
        const self: *Stylesheet = @ptrCast(@alignCast(ctx));
        log.debug(.http, "stylesheet preload", .{ .err = err });
        self.status = 0;
        self.settle();
    }

    fn shutdownCallback(ctx: *anyopaque) void {
        const self: *Stylesheet = @ptrCast(@alignCast(ctx));
        self.status = 0;
        self.state = .settled;
        if (self.link != null) {
            // As ImageLoad's: no load event on a frame being dismantled.
            self.link = null;
            self.frame._pending_loads -|= 1;
        }
    }
};

// Non-http(s) scheme (e.g. data:, blob:) never resolve to a remote URL. We
// detect this upfront to prevent uncessary URL.resolves that would dupe the
// (potentially very lage) data.
fn hasNonRemoteScheme(href: []const u8) bool {
    if (URL.isRemoteScheme(href)) {
        return false;
    }
    if (href.len == 0 or !std.ascii.isAlphabetic(href[0])) {
        return false;
    }
    for (href[1..]) |c| {
        switch (c) {
            ':' => return true,
            'a'...'z', 'A'...'Z', '0'...'9', '+', '-', '.' => {},
            else => return false,
        }
    }
    return false;
}

const testing = @import("../../testing.zig");

test "preload: prescan" {
    const page = try testing.pageTest("mcp_nav.html", .{});
    defer page.close();
    const frame = page.frame().?;

    // The fetches this starts stay in flight (nothing ticks the client before
    // page.close aborts them), so the maps hold exactly what the scan found.
    // All srcs sit under /serve-count/ because the test server panics on
    // unknown paths elsewhere; unknown names there get a plain 404.
    prescan(frame,
        \\<html><head>
        \\<script src="/serve-count/unit_a.js"></script>
        \\<script src="/serve-count/unit_a.js"></script>
        \\<script type="module" src="/serve-count/unit_m.js"></script>
        \\<script src="/serve-count/unit_skipped.js" nomodule></script>
        \\<script type="application/json" src="/serve-count/unit_data.js"></script>
        \\<script src="data:text/javascript,window.unit_data_url = 1;"></script>
        \\<script type="module" src="data:text/javascript,window.unit_data_module = 1;"></script>
        \\<script>var trap = "</scr" + "ipt><script src=/serve-count/unit_inline.js>";</script>
        \\<!-- <script src="/serve-count/unit_commented.js"></script> -->
        \\<template><script src="/serve-count/unit_templated.js"></script></template>
        \\<noscript><script src="/serve-count/unit_noscripted.js"></script></noscript>
        \\<style>p:before { content: "<script src=/serve-count/unit_styled.js></script>" }</style>
        \\<base href="/serve-count/sub/">
        \\<base href="/serve-count/ignored/">
        \\<script src="based.js"></script>
        \\</head><body></body></html>
    );

    const sm = &frame._script_manager;
    try testing.expectEqual(2, sm.preloaded_scripts.count());
    try testing.expectEqual(true, sm.preloaded_scripts.contains("http://127.0.0.1:9582/serve-count/unit_a.js"));
    try testing.expectEqual(true, sm.preloaded_scripts.contains("http://127.0.0.1:9582/serve-count/sub/based.js"));

    try testing.expectEqual(1, sm.base.imported_modules.count());
    const module = sm.base.imported_modules.get("http://127.0.0.1:9582/serve-count/unit_m.js") orelse return error.MissingModule;
    try testing.expectEqual(true, module.hint);
}
