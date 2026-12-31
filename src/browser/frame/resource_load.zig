// Copyright (C) 2023 - 2026 Lightpanda (Selecy SAS)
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

// Sub-resources gated on `--load-resources`: images, whose files are kept for
// a canvas to draw (ImageResource), and beacons, whose response nobody reads.

const std = @import("std");
const lp = @import("lightpanda");

const URL = @import("../URL.zig");
const Frame = @import("../Frame.zig");
const Factory = @import("../Factory.zig");
const Parser = @import("../parser/Parser.zig");
const Element = @import("../webapi/Element.zig");
const HTMLDocument = @import("../webapi/HTMLDocument.zig");
const data_url = @import("../data_url.zig");
const ImageResource = @import("../ImageResource.zig");
const ScriptManager = @import("../ScriptManager.zig");
const HttpClient = @import("../../network/HttpClient.zig");
const CorsGate = @import("../../network/CorsGate.zig");

const log = lp.log;

// A data: image, or null when it doesn't load.
pub const SettlingImage = struct {
    image: *Element.Html.Image,
    generation: u32,
    resource: ?*ImageResource,
};

// An image whose file is in its URL. Blink's ImageLoader starts a load from a
// microtask, and a data: one ends within it: the next line of script still
// sees an incomplete image, but not a promise's reaction. One the page has
// shown before is there at once. The event waits for a task either way.
pub fn dataImage(frame: *Frame, img: *Element.Html.Image, src: []const u8) !void {
    const hash = std.hash.Wyhash.hash(0, src);
    if (frame.page.image_cache.get(hash)) |resource| {
        img.show(resource.acquire());
        return frame.queueImageEvent(img, .load);
    }

    const resource = blk: {
        const arena = try frame._session.getArena(.small, "resource_load.dataImage");
        defer arena.release();
        const parsed = data_url.parse(arena.allocator(), src) catch break :blk null;
        const r = (try ImageResource.init(frame._factory.storageAllocator(), frame.page, parsed.body, .{ .mime = parsed.content_type })) orelse break :blk null;
        errdefer r.release();
        try frame.page.image_cache.put(frame.page.arena, hash, r);
        break :blk r;
    };
    // The cache's reference is the first.
    img._complete = false;
    try frame._settling_images.append(frame.page_arena, .{
        .image = img,
        .generation = img._generation,
        .resource = if (resource) |r| r.acquire() else null,
    });
    if (frame._settling_images.items.len == 1) try frame.js.queueImageSettling();
    try frame.queueImageEvent(img, if (resource == null) .@"error" else .load);
}

pub fn settleImages(frame: *Frame) void {
    for (frame._settling_images.items) |s| {
        if (s.image._generation != s.generation) {
            if (s.resource) |r| r.release();
        } else if (s.resource) |r| {
            s.image.show(r);
        } else {
            s.image.showBroken();
        }
    }
    frame._settling_images.clearRetainingCapacity();
}

// Whether a response is one a canvas may not read back: fetched without CORS
// from another origin.
fn isCrossOrigin(frame: *Frame, transfer: *const HttpClient.Transfer) bool {
    if (transfer.req.request_mode == .cors) return false;
    const url = transfer.req.url;
    if (!URL.isRemoteScheme(url)) return false;
    return !frame.isSameOrigin(url);
}

// Asynchronous, unlike `Frame.loadExternalStylesheet`: nothing in the document
// depends on the result, so there's no reason to block the parser on it. The
// request does take a `_pending_loads` slot, so the window load event waits
// for it the way the HTML spec says it should.
pub fn image(frame: *Frame, img: *Element.Html.Image, src: []const u8) !void {
    const session = frame._session;

    // Fragment-parsed images (innerHTML, DOMParser, ...) may never be attached,
    // and may belong to another Document. Same call `loadExternalStylesheet`
    // makes. They still get the synthetic load the no-fetch path would have
    // given them, so the two modes agree.
    if (frame._parse_mode == .fragment) {
        return frame.queueImageEvent(img, .load);
    }

    const arena = try session.getArena(.small, "resource_load.image");
    defer arena.release();

    const resolved_ = URL.resolve(arena.allocator(), frame.base(), src, .{ .encoding = frame.charset }) catch |err| blk: {
        log.info(.http, "image resolve", .{ .err = err, .src = src });
        break :blk null;
    };

    // A blob: image the page has shown before is there at once.
    if (resolved_) |resolved| {
        if (std.mem.startsWith(u8, resolved, "blob:")) {
            if (frame.page.image_cache.get(std.hash.Wyhash.hash(0, resolved))) |resource| {
                img.show(resource.acquire());
                return frame.queueImageEvent(img, .load);
            }
        }
    }
    const cors = ScriptManager.corsSettings(img.asElement(), false);

    // A <link rel=preload as=image> or the prescan already has the response: Blink takes it
    // from the memory cache at once (ImageLoader::ShouldLoadImmediately), so
    // the size is known to the next line of script. The event waits for a
    // task.
    // Only a no-cors image can use it.
    const preloaded = if (cors.request_mode == .cors) null else if (resolved_) |resolved| frame._image_preloads.get(resolved) else null;
    if (preloaded) |p| {
        if (p.state != .pending) {
            const resource = p.resource orelse {
                img.showBroken();
                return frame.queueImageEvent(img, .@"error");
            };
            img.show(resource.acquire());
            return frame.queueImageEvent(img, .load);
        }
    }

    const load = try frame._factory.create(ImageLoad{
        .frame = frame,
        .image = img,
        .generation = img._generation,
    });
    errdefer frame._factory.destroy(load);

    img._complete = false;
    frame._pending_loads += 1;
    errdefer {
        frame._pending_loads -= 1;
        img._complete = true;
    }

    const resolved = resolved_ orelse {
        // An unresolvable src fails the same way a 404 does, but without a
        // request to carry the outcome. Settle on a task rather than inline:
        // we're on a DOM mutation path and must not dispatch events from
        // inside it.
        try frame.js.scheduler.add(load, ImageLoad.failed, 0, .{
            .name = "resource_load.image.failed",
            .finalizer = ImageLoad.finalizer,
        });
        return;
    };

    if (preloaded) |p| {
        // Still in flight: its response settles this image too, without a
        // second request or a second timing entry.
        try p.waiters.append(frame.page_arena, load);
        return;
    }

    const transfer = try session.browser.http_client.newRequest(.{
        .ctx = load,
        .url = resolved,
        .method = .GET,
        .origin = frame.origin,
        .request_mode = cors.request_mode,
        .credentials_mode = cors.credentials_mode,
        .resource_type = .image,
        .h2_priority = priorityOf(frame, img),
        .header_callback = ImageLoad.headerCallback,
        .data_callback = ImageLoad.dataCallback,
        .done_callback = ImageLoad.doneCallback,
        .error_callback = ImageLoad.errorCallback,
        .shutdown_callback = ImageLoad.shutdownCallback,
    }, &frame._http_owner);
    {
        // `deinit` fires no callbacks, so the errdefers above are still the
        // ones responsible for undoing our state on this path.
        errdefer transfer.deinit();
        // Part of mimicking the real request: origins that content-negotiate
        // (or that turn away clients which don't look like browsers) key off
        // exactly this header.
        try transfer.setHeader("Accept", image_accept, .{});
        try frame.headersForRequest(transfer, .{});
    }

    // From here the transfer owns `load`. `submit` either succeeds or has
    // already routed the failure through error_callback, which settles the
    // ImageLoad and gives the pending-load slot back.
    transfer.submit() catch |err| {
        log.debug(.http, "image fetch", .{ .err = err, .url = resolved });
    };
}

// The Priority of an <img>'s request that the prescan didn't make. Only the
// parser's count towards the boosted ones.
fn priorityOf(frame: *Frame, img: *Element.Html.Image) ?[]const u8 {
    const element = img.asElement();
    const fetch_priority: Parser.PrescanPriority = blk: {
        const value = element.getAttributeSafe(.wrap("fetchpriority")) orelse break :blk .auto;
        break :blk if (std.ascii.eqlIgnoreCase(value, "high"))
            .high
        else if (std.ascii.eqlIgnoreCase(value, "low"))
            .low
        else
            .auto;
    };
    const parsed = frame._load_state == .parsing and frame.js.call_depth == 0;
    const lazy = std.ascii.eqlIgnoreCase(element.getAttributeInterned("loading") orelse "", "lazy");
    return imagePriority(frame, .{
        .small = !parsed or lazy or isSmallImage(element),
        .fetch_priority = fetch_priority,
    });
}

// Keep in sync with scan_img in prescan.rs.
fn isSmallImage(element: *const Element) bool {
    var area: u64 = 1;
    inline for (.{ "width", "height" }) |name| {
        const value = element.getAttributeSafe(comptime .wrap(name)) orelse return false;
        area *|= std.fmt.parseInt(u64, std.mem.trim(u8, value, " \t\n\r\x0C"), 10) catch return false;
    }
    return area <= 10_000;
}

// Blink takes the first few images that aren't known to be small for what the
// user came to see.
fn imagePriority(frame: *Frame, opts: ImagePreload.Hint.Image) ?[]const u8 {
    switch (opts.fetch_priority) {
        .high => return "u=1, i",
        .low => return null,
        .auto, _ => {},
    }
    if (opts.small or frame._boosted_images == 5) {
        return null;
    }
    frame._boosted_images += 1;
    return "u=2, i";
}

// What Chrome 155 sends for an image.
const image_accept = "image/jxl,image/avif,image/webp,image/apng,image/svg+xml,image/*,*/*;q=0.8";

// The tab's icon. Once a top-level document's load event has run, Chrome's
// FaviconDriver has the renderer download it (ImageDownloaderImpl), through
// the document's own fetcher: the server sees an image request, with the
// document's cookies and `priority: u=1, i`, and the page's timeline gets a
// resource entry with initiatorType "other", a 404's too. A frame inside the
// page has none. Nothing waits for it and nothing reads the body.
//
// The candidates are Blink's Document::IconURLs: the <head>'s <link> children
// whose rel has the "icon" token, the last first, or /favicon.ico when there
// are none (a declared icon that fails gets no fallback). Chrome's
// FaviconHandler downloads them one after another, until one has every size
// it wants (16 and 32 px on Linux): a single-size icon never does, so it
// fetches them all. Not modelled: the `sizes` attribute, which it sorts
// candidates by, and the early stop for an icon with both sizes.
pub fn favicon(frame: *Frame) !void {
    if (frame.parent != null or frame.isGoingAway()) {
        return;
    }
    if (frame._session.load_resources.image == false or !URL.isRemoteScheme(frame.url)) {
        return;
    }

    // In the page arena: the chain outlives this call, and its transfers'
    // shutdown ends it when the document goes.
    const arena = frame.page_arena;
    var urls: std.ArrayList([:0]const u8) = .empty;
    if (HTMLDocument.getHead(frame.document)) |head| {
        var it = head.asNode().childrenIterator();
        while (it.next()) |node| {
            const link = node.is(Element.Html.Link) orelse continue;
            const element = link.asElement();
            const rel = element.getAttributeSafe(comptime .wrap("rel")) orelse continue;
            if (!hasIconToken(rel)) {
                continue;
            }
            const href = element.getAttributeSafe(comptime .wrap("href")) orelse continue;
            if (href.len == 0) {
                continue;
            }
            const url = URL.resolve(arena, frame.base(), href, .{ .encoding = frame.charset }) catch continue;
            try urls.append(arena, url);
        }
    }
    std.mem.reverse([:0]const u8, urls.items);
    if (urls.items.len == 0) {
        try urls.append(arena, try URL.resolve(arena, frame.base(), "/favicon.ico", .{}));
    }

    const load = try arena.create(FaviconLoad);
    load.* = .{ .frame = frame, .urls = urls.items };
    load.fetchNext();
}

fn hasIconToken(rel: []const u8) bool {
    var tokens = std.mem.tokenizeAny(u8, rel, " \t\n\r\x0C");
    while (tokens.next()) |token| {
        if (std.ascii.eqlIgnoreCase(token, "icon")) {
            return true;
        }
    }
    return false;
}

// The candidates still to fetch, one at a time. It holds no load slot and
// fires no event.
const FaviconLoad = struct {
    frame: *Frame,
    urls: []const [:0]const u8,
    next: usize = 0,

    fn fetchNext(self: *FaviconLoad) void {
        while (self.next < self.urls.len) {
            if (self.frame.isGoingAway()) {
                return;
            }
            const url = self.urls[self.next];
            self.next += 1;
            // submit() routes its own failures through errorCallback, which
            // moves on; an error here means nothing was sent.
            self.fetch(url) catch |err| {
                log.debug(.http, "favicon", .{ .err = err, .url = url });
                continue;
            };
            return;
        }
    }

    fn fetch(self: *FaviconLoad, url: [:0]const u8) !void {
        if (!URL.isRemoteScheme(url)) {
            return error.NotRemote;
        }
        const frame = self.frame;
        const transfer = try frame._session.browser.http_client.newRequest(.{
            .ctx = self,
            .url = url,
            .method = .GET,
            .origin = frame.origin,
            .request_mode = .no_cors,
            .credentials_mode = .include,
            .resource_type = .image,
            .initiator_type = "other",
            .h2_priority = "u=1, i",
            .partial = 0,
            .done_callback = doneCallback,
            .error_callback = errorCallback,
            .shutdown_callback = shutdownCallback,
        }, &frame._http_owner);
        {
            errdefer transfer.deinit();
            try transfer.setHeader("Accept", image_accept, .{});
            try frame.headersForRequest(transfer, .{});
        }
        transfer.submit() catch {};
    }

    fn doneCallback(ctx: *anyopaque) !void {
        const self: *FaviconLoad = @ptrCast(@alignCast(ctx));
        self.fetchNext();
    }

    fn errorCallback(ctx: *anyopaque, err: anyerror) void {
        const self: *FaviconLoad = @ptrCast(@alignCast(ctx));
        log.debug(.http, "favicon", .{ .err = err });
        self.fetchNext();
    }

    // The document is going: no more candidates.
    fn shutdownCallback(_: *anyopaque) void {}
};

// A `<link rel=preload as=image>` fetch. Blink keeps the response in its
// memory cache for an <img> of the same URL, so the one request is all the
// network sees, and its timing entry's initiatorType is "link". The link's
// load or error event follows the response, and it delays the document's load
// event, as a link element does. False when there's nothing to fetch, and the
// caller gives the link its synthetic load instead.
pub fn imagePreload(frame: *Frame, link: *Element.Html.Link, href: []const u8) !bool {
    if (frame.isGoingAway() or frame._parse_mode == .fragment) {
        return false;
    }
    if (frame._session.load_resources.image == false) {
        return false;
    }
    // Blink reuses a preload only for a request that matches it, and an
    // <img> without crossorigin makes a no-cors one.
    if (link.asElement().getAttributeSafe(comptime .wrap("crossorigin")) != null) {
        return false;
    }

    // In the page arena: the map's key outlives this call, and the frame
    // resets the map when it navigates.
    const url = URL.resolve(frame.page_arena, frame.base(), href, .{ .encoding = frame.charset }) catch return false;
    if (!URL.isRemoteScheme(url)) {
        return false;
    }
    return preload(frame, url, .{ .link = link });
}

// Fetches an image ahead of the <img> that shows it, for a <link rel=preload>
// or the prescan. `url` is in the page arena. False when there's nothing to
// fetch for the hint.
pub fn preload(frame: *Frame, url: [:0]const u8, hint: ImagePreload.Hint) !bool {
    if (frame._session.load_resources.image == false) {
        return false;
    }
    const link: ?*Element.Html.Link = switch (hint) {
        .link => |link| link,
        .image => null,
    };
    const generation = if (link) |l| l._generation else 0;

    const entry = try frame._image_preloads.getOrPut(frame.page_arena, url);
    if (entry.found_existing) {
        // Already preloaded: Blink sends nothing again. When it was the
        // prescan's doing, this is the link that it's for.
        const existing = entry.value_ptr.*;
        if (link == null or existing.link != null) {
            return false;
        }
        existing.link = link;
        existing.generation = generation;
        if (existing.state != .pending) {
            try frame.queueElementEvent(Factory.protoOf(link.?), existing.eventKind());
        }
        return true;
    }
    errdefer _ = frame._image_preloads.remove(url);

    const self = try frame.page_arena.create(ImagePreload);
    self.* = .{
        .frame = frame,
        .link = link,
        .generation = generation,
    };
    entry.value_ptr.* = self;

    frame._pending_loads += 1;
    errdefer frame._pending_loads -= 1;

    const transfer = try frame._session.browser.http_client.newRequest(.{
        .ctx = self,
        .url = url,
        .method = .GET,
        .origin = frame.origin,
        .request_mode = .no_cors,
        .credentials_mode = .include,
        .resource_type = .image,
        .initiator_type = if (hint == .link) "link" else null,
        .h2_priority = switch (hint) {
            .link => null,
            .image => |opts| imagePriority(frame, opts),
        },
        .header_callback = ImagePreload.headerCallback,
        .data_callback = ImagePreload.dataCallback,
        .done_callback = ImagePreload.doneCallback,
        .error_callback = ImagePreload.errorCallback,
        .shutdown_callback = ImagePreload.shutdownCallback,
    }, &frame._http_owner);
    {
        errdefer transfer.deinit();
        try transfer.setHeader("Accept", image_accept, .{});
        try frame.headersForRequest(transfer, .{});
    }

    // From here the transfer owns the preload, and settles it on failure.
    transfer.submit() catch |err| {
        log.debug(.http, "image preload", .{ .err = err, .url = url });
    };
    return true;
}

pub const ImagePreload = struct {
    frame: *Frame,
    // Whose load event follows the response, once it's known.
    link: ?*Element.Html.Link,
    // The link's generation when the fetch began; a later href owns its
    // events.
    generation: u32,
    status: u16 = 0,
    // The preload's own reference: images take theirs from it.
    resource: ?*ImageResource = null,
    state: enum { pending, loaded, failed } = .pending,
    // Images of this URL that asked while it was in flight.
    waiters: std.ArrayList(*ImageLoad) = .empty,

    pub const Hint = union(enum) {
        // A <link rel=preload as=image>, null when the prescan found it.
        link: ?*Element.Html.Link,
        // An <img> the prescan found.
        image: Image,

        const Image = struct {
            small: bool,
            fetch_priority: Parser.PrescanPriority,
        };
    };

    fn eventKind(self: *const ImagePreload) Frame.QueuedEvent.Kind {
        return if (self.state == .loaded) .load else .@"error";
    }

    fn headerCallback(transfer: *HttpClient.Transfer) !HttpClient.Transfer.HeaderResult {
        const self: *ImagePreload = @ptrCast(@alignCast(transfer.req.ctx));
        self.status = transfer.responseStatus() orelse 0;
        return .proceed;
    }

    fn dataCallback(transfer: *HttpClient.Transfer, body: []const u8) !void {
        const self: *ImagePreload = @ptrCast(@alignCast(transfer.req.ctx));
        self.resource = try receive(self.frame, transfer, body);
    }

    fn doneCallback(ctx: *anyopaque) !void {
        const self: *ImagePreload = @ptrCast(@alignCast(ctx));
        const ok = self.status >= 200 and self.status < 300 and self.resource != null;
        self.finish(if (ok) .loaded else .failed);
    }

    fn errorCallback(ctx: *anyopaque, err: anyerror) void {
        const self: *ImagePreload = @ptrCast(@alignCast(ctx));
        log.info(.http, "image preload", .{ .err = err, .status = self.status });
        self.finish(.failed);
    }

    fn shutdownCallback(ctx: *anyopaque) void {
        const self: *ImagePreload = @ptrCast(@alignCast(ctx));
        self.state = .failed;
        const waiters = self.waiters.items;
        self.waiters = .empty;
        for (waiters) |load| {
            ImageLoad.shutdownCallback(load);
        }
        // As ImageLoad's: no load event on a frame being dismantled.
        self.frame._pending_loads -|= 1;
    }

    fn finish(self: *ImagePreload, state: @TypeOf(self.state)) void {
        const frame = self.frame;
        self.state = state;
        const kind = self.eventKind();

        // The link's slot is still held, so none of these can complete the
        // document.
        const waiters = self.waiters.items;
        self.waiters = .empty;
        for (waiters) |load| {
            load.status = self.status;
            load.resource = if (self.resource) |r| r.acquire() else null;
            load.settle(if (state == .loaded) .load else .@"error");
        }

        if (frame.isGoingAway()) {
            frame._pending_loads -|= 1;
            return;
        }
        if (self.link) |link| {
            if (link._generation == self.generation) {
                frame.queueElementEvent(Factory.protoOf(link), kind) catch |err| {
                    log.warn(.frame, "preload queue event", .{ .err = err, .kind = kind });
                };
            }
        }
        frame.pendingLoadCompleted();
    }
};

// A navigator.sendBeacon request: a POST whose response nobody reads. Its body
// counts against the sending document's keepalive quota, `in_flight`, until it
// settles.
// https://w3c.github.io/beacon/#sec-processing-model
//
// A keepalive request outlives the document that made it: a beacon sent by an
// iframe that's then removed still goes out. So the request is owned by the
// page's main frame, not `frame`, which supplies its origin, referrer and site
// for cookies, and `in_flight` must outlive `frame` too (it's in the page
// arena). The owner still attributes it to the main frame in CDP events.
pub fn beacon(frame: *Frame, in_flight: *usize, url: [:0]const u8, body: []const u8, content_type: ?[]const u8) !void {
    const root = &frame.page.frame;

    // A body with a Content-Type that isn't CORS-safelisted makes it a CORS
    // request; anything else (no body, a Blob without a type, ...) is no-cors.
    const cors = if (content_type) |ct| !CorsGate.isSafelistedHeader("content-type", ct) else false;

    const load = try root._factory.create(BeaconLoad{
        .root = root,
        .size = body.len,
        .in_flight = in_flight,
    });
    errdefer root._factory.destroy(load);

    const transfer = try frame._session.browser.http_client.newRequest(.{
        .ctx = load,
        .url = url,
        .method = .POST,
        .body = body,
        .origin = frame.origin,
        .cookie_origin = frame._http_owner.siteForCookies(),
        .request_mode = if (cors) .cors else .no_cors,
        .credentials_mode = .include,
        .resource_type = .beacon,
        .done_callback = BeaconLoad.doneCallback,
        .error_callback = BeaconLoad.errorCallback,
        .shutdown_callback = BeaconLoad.shutdownCallback,
    }, &root._http_owner);
    {
        errdefer transfer.deinit();
        if (content_type) |ct| {
            try transfer.setHeader("Content-Type", ct, .{ .source = .author });
        }
        try frame.headersForRequest(transfer, .{});
    }

    in_flight.* += body.len;
    // From here the transfer owns `load`, which gives the quota back.
    transfer.submit() catch |err| {
        log.debug(.http, "beacon", .{ .err = err, .url = url });
    };
}

// One in-flight beacon. Exactly one of done/error/shutdown runs.
const BeaconLoad = struct {
    root: *Frame,
    size: usize,
    in_flight: *usize,

    fn doneCallback(ctx: *anyopaque) !void {
        settle(ctx);
    }

    fn errorCallback(ctx: *anyopaque, err: anyerror) void {
        log.info(.http, "beacon", .{ .err = err });
        settle(ctx);
    }

    fn shutdownCallback(ctx: *anyopaque) void {
        settle(ctx);
    }

    fn settle(ctx: *anyopaque) void {
        const self: *BeaconLoad = @ptrCast(@alignCast(ctx));
        self.in_flight.* -|= self.size;
        self.root._factory.destroy(self);
    }
};

// The body of an image response, null when it isn't an image.
fn receive(frame: *Frame, transfer: *HttpClient.Transfer, body: []const u8) !?*ImageResource {
    return ImageResource.init(frame._factory.storageAllocator(), frame.page, body, .{
        .mime = transfer.contentType() orelse "",
        .cross_origin = isCrossOrigin(frame, transfer),
    });
}

// One in-flight image fetch. Exactly one of done/error/shutdown runs, and each
// releases the `_pending_loads` slot taken above.
const ImageLoad = struct {
    frame: *Frame,
    image: *Element.Html.Image,
    generation: u32,
    status: u16 = 0,
    resource: ?*ImageResource = null,

    fn headerCallback(transfer: *HttpClient.Transfer) !HttpClient.Transfer.HeaderResult {
        const self: *ImageLoad = @ptrCast(@alignCast(transfer.req.ctx));
        self.status = transfer.responseStatus() orelse 0;
        return .proceed;
    }

    fn dataCallback(transfer: *HttpClient.Transfer, body: []const u8) !void {
        const self: *ImageLoad = @ptrCast(@alignCast(transfer.req.ctx));
        const frame = self.frame;
        const resource = (try receive(frame, transfer, body)) orelse return;
        self.resource = resource;
        const url = transfer.req.url;
        if (std.mem.startsWith(u8, url, "blob:")) {
            const entry = try frame.page.image_cache.getOrPut(frame.page.arena, std.hash.Wyhash.hash(0, url));
            if (!entry.found_existing) entry.value_ptr.* = resource.acquire();
        }
    }

    fn doneCallback(ctx: *anyopaque) !void {
        const self: *ImageLoad = @ptrCast(@alignCast(ctx));
        const ok = self.status >= 200 and self.status < 300 and self.resource != null;
        self.settle(if (ok) .load else .@"error");
    }

    fn errorCallback(ctx: *anyopaque, err: anyerror) void {
        const self: *ImageLoad = @ptrCast(@alignCast(ctx));
        log.info(.http, "image fetch", .{ .err = err, .status = self.status });
        self.settle(.@"error");
    }

    fn shutdownCallback(ctx: *anyopaque) void {
        const self: *ImageLoad = @ptrCast(@alignCast(ctx));
        const frame = self.frame;
        self.image._complete = true;
        if (self.resource) |r| r.release();
        frame._factory.destroy(self);

        // Teardown or a superseding navigation. Release the slot directly:
        // `pendingLoadCompleted` could reach `documentIsComplete`, and running
        // the load event on a frame that's being dismantled is exactly what
        // we're being told to stop doing.
        frame._pending_loads -|= 1;
    }

    // Scheduler task for a failure we knew about before making a request.
    fn failed(ctx: *anyopaque) !?u32 {
        const self: *ImageLoad = @ptrCast(@alignCast(ctx));
        self.settle(.@"error");
        return null;
    }

    // Runs instead of `failed` when the task is dropped (page teardown).
    fn finalizer(ctx: *anyopaque) void {
        shutdownCallback(ctx);
    }

    fn settle(self: *ImageLoad, kind: Frame.QueuedEvent.Kind) void {
        const frame = self.frame;
        const img = self.image;

        // A later src assignment owns the element's events now; this response
        // is only still here to give its pending-load slot back.
        const current = self.generation == img._generation;
        if (current and kind == .load) {
            img.show(self.resource);
        } else {
            if (self.resource) |r| r.release();
            if (current) img.showBroken();
        }

        // Released before anything below, because everything below can run JS
        // and none of it reads `self` again.
        frame._factory.destroy(self);

        if (frame.isGoingAway()) {
            frame._pending_loads -|= 1;
            return;
        }

        if (current) {
            // Queued, not dispatched: `submit` can fail synchronously, which
            // puts us inside html5ever parsing, and an event handler is free
            // to navigate. Queueing also puts these events ahead of window
            // load, which is where the spec wants them.
            frame.queueImageEvent(img, kind) catch |err| {
                log.warn(.frame, "image queue event", .{ .err = err, .kind = kind });
            };
        }

        frame.pendingLoadCompleted();
    }
};
