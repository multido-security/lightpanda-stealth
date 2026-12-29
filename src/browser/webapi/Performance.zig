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

const js = @import("../js/js.zig");
const http = @import("../../network/http.zig");
const Factory = @import("../Factory.zig");
const Scheduler = @import("../js/Scheduler.zig");

const Event = @import("Event.zig");
const Timers = @import("Timers.zig");
const Window = @import("Window.zig");
const EventTarget = @import("EventTarget.zig");
const EventCounts = @import("EventCounts.zig");
const PerformanceObserver = @import("PerformanceObserver.zig");

const Execution = js.Execution;
const Allocator = std.mem.Allocator;

// https://w3c.github.io/resource-timing/#dfn-resource-timing-buffer-size-limit
const DEFAULT_RESOURCE_BUFFER_SIZE = 250;

const BUFFER_FULL = "resourcetimingbufferfull";

pub fn registerTypes() []const type {
    return &.{ Performance, Entry, Mark, Measure, ResourceTiming, NavigationTiming, PaintTiming, VisibilityState, LongAnimationFrameTiming, ScriptTiming, ServerTiming, PerformanceTiming, PerformanceNavigation, MemoryInfo };
}

const Performance = @This();

pub const Proto = EventTarget;

_proto: *EventTarget,
_time_origin: u64,
// Wall-clock (Unix epoch) microseconds at the same moment, exposed as timeOrigin.
_time_origin_unix: u64,
// Every entry's navigationId: the document's, chosen at random as Chrome does.
_navigation_id: u32,
_arena: Allocator,
_factory: *Factory,
// Marks and measures. Kept in startTime order (see insertOrdered), as the
// getters must return them.
_entries: std.ArrayList(*Entry) = .empty,
// resources has its own cap, so it's split from entries (it's also potentially
// polled more)
_resources: std.ArrayList(*Entry) = .empty,
// Entries that arrive while the buffer is full. Get copied into _resources
// if a handler makes room.
_secondary_resources: std.ArrayList(*Entry) = .empty,
_timing: PerformanceTiming = .{},
_navigation: PerformanceNavigation = .{},
// This document's PerformanceNavigationTiming, also in _entries. Null until
// the document's response arrives, and for about:blank, srcdoc and blob:.
_navigation_timing: ?*NavigationTiming = null,
// Whether the first paint entries are in.
_painted: bool = false,
// The long-animation-frame entries in _entries.
_long_animation_frames: u32 = 0,
// Set by the Frame before it fetches the document.
_navigation_type: NavigationTiming.Type = .navigate,
_event_counts: EventCounts = .{},
_memory: MemoryInfo = .{},
_resource_buffer_size: u32 = DEFAULT_RESOURCE_BUFFER_SIZE,
_buffer_full_pending: bool = false,

// The owner's task scheduler and its main-world Execution, both set by the
// owner once its JS context exists (Frame builds the Window, and thus this,
// before the context) - see attach. Never taken from a caller's Execution: an
// isolated-world or cross-frame caller's context can be destroyed while we
// live on.
_exec: *Execution = undefined,
_scheduler: *Scheduler = undefined,

// PerformanceObserver infrastructure. Lives here (rather than on the owning
// Frame/WorkerGlobalScope) so that both contexts get observers for free.
_observers: std.ArrayList(*PerformanceObserver) = .empty,
// The context is cross-origin isolated, so its clock is Chrome's finer one.
_cross_origin_isolated: bool = false,
_delivery_scheduled: bool = false,
_delivering: bool = false,

/// Get high-resolution timestamp in microseconds, rounded to 5μs increments
/// to match browser behavior (prevents fingerprinting)
pub fn highResTimestamp() u64 {
    return roundMicros(lp.datetime.microTimestamp(.boot));
}

// Round to nearest 5 microseconds (like Firefox default)
fn roundMicros(micros: u64) u64 {
    return @divTrunc(micros + 2, 5) * 5;
}

fn randomNavigationId() u32 {
    var bytes: [4]u8 = undefined;
    lp.io.random(&bytes);
    return std.mem.readInt(u32, &bytes, .little) % 10000 + 1;
}

pub fn init(factory: *Factory, arena: Allocator) !*Performance {
    return factory.eventTarget(Performance{
        ._proto = undefined,
        ._arena = arena,
        ._factory = factory,
        ._time_origin = highResTimestamp(),
        ._time_origin_unix = roundMicros(lp.datetime.microTimestamp(.real)),
        ._navigation_id = randomNavigationId(),
    });
}

pub fn attach(self: *Performance, ctx: *js.Context) void {
    self._exec = &ctx.execution;
    self._scheduler = &ctx.scheduler;
}

pub fn asEventTarget(self: *Performance) *EventTarget {
    return self._proto;
}

pub fn getTiming(self: *Performance) *PerformanceTiming {
    return &self._timing;
}

pub fn now(self: *const Performance) f64 {
    return self.fromMonotonic(highResTimestamp());
}

/// clampMicros at this context's resolution: Chrome's 5us for a cross-origin
/// isolated one, else 100us.
pub fn clamp(self: *const Performance, micros: u64) u64 {
    return clampMicrosAt(micros, if (self._cross_origin_isolated) 5 else 100);
}

/// `monotonic`, a time of highResTimestamp's clock, as this context's
/// DOMHighResTimeStamp.
pub fn fromMonotonic(self: *const Performance, monotonic: u64) f64 {
    return self.sinceOrigin(self._time_origin, monotonic);
}

/// Chrome's MonotonicTimeToDOMHighResTimeStamp: the time and the origin
/// are each clamped since boot, made milliseconds and subtracted as doubles,
/// so a timestamp carries the float error of numbers the size of the uptime
/// (5us apart reads 0.004999995231628418 after a week up). None before the
/// origin.
pub fn sinceOrigin(self: *const Performance, origin: u64, monotonic: u64) f64 {
    return millisBetween(self.clamp(origin), self.clamp(monotonic));
}

fn millisBetween(origin: u64, time: u64) f64 {
    const ms = @as(f64, @floatFromInt(time)) / 1000.0;
    const origin_ms = @as(f64, @floatFromInt(origin)) / 1000.0;
    return @max(0, ms - origin_ms);
}

/// Chrome's TimeClamper (time_clamper.cc) for a context that is not
/// cross-origin isolated, which a page can tell from a finer clock: a
/// DOMHighResTimeStamp is a multiple of 100us, and where within each 100us
/// it steps up is random per step, so the edges can't recover a finer clock.
pub fn clampMicros(micros: u64) u64 {
    return clampMicrosAt(micros, 100);
}

fn clampMicrosAt(micros: u64, resolution: u64) u64 {
    const lower = micros % resolution;
    const clamped = micros - lower;
    return if (lower >= thresholdFor(clamped, resolution)) clamped + resolution else clamped;
}

fn thresholdFor(clamped: u64, resolution: u64) u64 {
    var value = clamped ^ clampSecret();
    // MurmurHash3's 64-bit finalizer, as Chrome uses.
    value ^= value >> 33;
    value *%= 0xFF51AFD7ED558CCD;
    value ^= value >> 33;
    value *%= 0xC4CEB9FE1A85EC53;
    value ^= value >> 33;
    return value % resolution;
}

var clamp_secret: u64 = 0;

fn clampSecret() u64 {
    const secret = @atomicLoad(u64, &clamp_secret, .monotonic);
    if (secret != 0) return secret;
    var fresh: u64 = 0;
    while (fresh == 0) lp.io.random(std.mem.asBytes(&fresh));
    // Every thread settles on the first secret stored.
    return @cmpxchgStrong(u64, &clamp_secret, 0, fresh, .monotonic, .monotonic) orelse fresh;
}

fn getTimeOrigin(self: *const Performance) f64 {
    // Milliseconds, clamped like every other DOMHighResTimeStamp.
    return @as(f64, @floatFromInt(self.clamp(self._time_origin_unix))) / 1000.0;
}

fn getNavigation(self: *Performance) *PerformanceNavigation {
    return &self._navigation;
}

// [Default] toJSON: the attributes the realm exposes, in IDL order. A worker
// has neither timing nor navigation.
fn toJSON(self: *Performance, exec: *const Execution) !js.Object {
    const local = exec.js.local.?;
    const result = local.newObject();
    _ = try result.set("timeOrigin", self.getTimeOrigin(), .{});
    if (exec.js.global == .frame) {
        _ = try result.set("timing", self.getTiming(), .{});
        _ = try result.set("navigation", self.getNavigation(), .{});
    }
    return result;
}

// Interactions (clicks, taps, key presses) so far; nothing interacts with a
// page we load.
fn getInteractionCount(_: *const Performance) u32 {
    return 0;
}

fn getEventCounts(self: *Performance) *EventCounts {
    return &self._event_counts;
}

pub fn mark(
    self: *Performance,
    name: []const u8,
    _options: ?Mark.Options,
    exec: *const Execution,
) !*Mark {
    const opts = _options orelse Mark.Options{};
    const start_time = opts.startTime orelse self.now();
    const m = try Mark.init(name, opts.detail, start_time, exec);
    try self.insertOrdered(&self._entries, m._proto);
    try self.notifyObservers(m._proto);
    return m;
}

const MeasureOptionsOrStartMark = union(enum) {
    measure_options: Measure.Options,
    start_mark: []const u8,
};

pub fn measure(
    self: *Performance,
    name: []const u8,
    maybe_options_or_start: ?MeasureOptionsOrStartMark,
    maybe_end_mark: ?[]const u8,
    exec: *const Execution,
) !*Measure {
    if (maybe_options_or_start) |options_or_start| switch (options_or_start) {
        .measure_options => |options| {
            // Get start timestamp.
            const start_timestamp = blk: {
                if (options.start) |timestamp_or_mark| {
                    break :blk switch (timestamp_or_mark) {
                        .timestamp => |timestamp| timestamp,
                        .mark => |mark_name| try self.getMarkTime(mark_name),
                    };
                }

                break :blk 0.0;
            };

            // Get end timestamp.
            const end_timestamp = blk: {
                if (options.end) |timestamp_or_mark| {
                    break :blk switch (timestamp_or_mark) {
                        .timestamp => |timestamp| timestamp,
                        .mark => |mark_name| try self.getMarkTime(mark_name),
                    };
                }

                break :blk self.now();
            };

            const m = try Measure.init(
                name,
                options.detail,
                start_timestamp,
                end_timestamp,
                options.duration,
                exec,
            );
            try self.insertOrdered(&self._entries, m._proto);
            try self.notifyObservers(m._proto);
            return m;
        },
        .start_mark => |start_mark| {
            // Get start timestamp.
            const start_timestamp = try self.getMarkTime(start_mark);
            // Get end timestamp.
            const end_timestamp = blk: {
                if (maybe_end_mark) |mark_name| {
                    break :blk try self.getMarkTime(mark_name);
                }

                break :blk self.now();
            };

            const m = try Measure.init(
                name,
                null,
                start_timestamp,
                end_timestamp,
                null,
                exec,
            );
            try self.insertOrdered(&self._entries, m._proto);
            try self.notifyObservers(m._proto);
            return m;
        },
    };

    const m = try Measure.init(name, null, 0.0, self.now(), null, exec);
    try self.insertOrdered(&self._entries, m._proto);
    try self.notifyObservers(m._proto);
    return m;
}

fn clearMarks(self: *Performance, mark_name: ?[]const u8) void {
    var i: usize = 0;
    while (i < self._entries.items.len) {
        const entry = self._entries.items[i];
        if (entry._type == .mark and (mark_name == null or std.mem.eql(u8, entry._name, mark_name.?))) {
            _ = self._entries.orderedRemove(i);
        } else {
            i += 1;
        }
    }
}

fn clearMeasures(self: *Performance, measure_name: ?[]const u8) void {
    var i: usize = 0;
    while (i < self._entries.items.len) {
        const entry = self._entries.items[i];
        if (entry._type == .measure and (measure_name == null or std.mem.eql(u8, entry._name, measure_name.?))) {
            _ = self._entries.orderedRemove(i);
        } else {
            i += 1;
        }
    }
}

fn setResourceTimingBufferSize(self: *Performance, max_size: u32) void {
    self._resource_buffer_size = max_size;
}

fn clearResourceTimings(self: *Performance) void {
    self._resources.clearRetainingCapacity();
}

// All times are microseconds
pub const ResourceInfo = struct {
    name: []const u8,
    initiator: []const u8, // static string
    protocol: []const u8, // static string
    start: u64,
    redirect_start: u64, // 0 when the fetch wasn't redirected.
    redirect_end: u64,
    fetch_start: u64,
    dns_start: u64,
    dns_end: u64,
    connect_start: u64,
    connect_end: u64,
    secure_start: u64, // 0 unless the final hop was https.
    request_start: u64,
    response_start: u64,
    response_end: u64,
    transfer_size: u64,
    encoded_body_size: u64,
    decoded_body_size: u64,
    status: u16,
    content_type: []const u8, // unsafe to reference past the function call
    content_encoding: []const u8, // unsafe to reference past the function call
    // The response's headers, for its Server-Timing ones. Unsafe to reference
    // past the function call.
    headers: []const http.Header = &.{},
    from_cache: bool,
    redirect_count: u16 = 0,
    // Every response in the chain was same-origin or carried a matching
    // Timing-Allow-Origin.
    timing_allow: bool,
};

pub fn addResource(self: *Performance, info: ResourceInfo) !void {
    var buffer: ?*std.ArrayList(*Entry) = &self._resources;
    if (self._buffer_full_pending or self.canAddResource() == false) {
        try self.scheduleBufferFull();
        buffer = if (self._buffer_full_pending) &self._secondary_resources else null;
        if (buffer == null and self.hasObserverFor(.resource) == false) {
            // There's no listener, so nothing can copy from our secondary, so
            // we just drop it
            return;
        }
    }

    const entry, const resource = try self.resourceTimingValues(info);
    if (comptime lp.build_config.api_trace) {
        // -Dapi_trace: each resource entry as its window gets it.
        std.debug.print("API-RES @{d} start={d:.1} end={d:.1} {s} {s}\n", .{ lp.log.elapsedMs(), entry._start_time, resource._response_end, resource._initiator_type, info.name });
    }
    const rt = try self._factory.chained(.{ entry, resource });
    rt._proto._type = .{ .resource = rt };
    // Observers see every entry; only the buffer has a cap.
    try self.notifyObservers(rt._proto);
    if (buffer) |b| {
        try self.insertOrdered(b, rt._proto);
    }
}

// The document's own fetch. Its startTime is the time origin, and it only
// gets a duration once the load event ends (see markNavigation).
pub fn addNavigation(self: *Performance, info: ResourceInfo) !void {
    if (self._navigation_timing != null) {
        return;
    }
    var entry, var resource = try self.resourceTimingValues(info);
    entry._start_time = 0;
    entry._duration = 0;
    resource._initiator_type = "navigation";
    // The final hop's start, even when the redirects are hidden.
    resource._fetch_start = self.relative(info.fetch_start);
    const nt = try self._factory.chained(.{
        entry,
        resource,
        NavigationTiming{
            ._proto = undefined,
            ._type = self._navigation_type,
            ._redirect_count = info.redirect_count,
            ._dom_loading = self.now(),
        },
    });
    const rt = nt._proto;
    rt._type = .{ .navigation = nt };
    rt._proto._type = .{ .navigation = rt };
    self._navigation_timing = nt;
    // First, as Chrome lists it: ahead of the visibility-state entry that
    // shares its startTime of 0.
    try self._entries.insert(self._arena, 0, rt._proto);
    try self.notifyObservers(rt._proto);
}

/// A window's visibility at its time origin: Chrome 155 records it as each
/// document's performance timeline starts, about:blank's too, and a worker
/// has none. A page in view starts "visible", and ours never leaves it.
pub fn addVisibilityState(self: *Performance) !void {
    const v = try self._factory.chained(.{
        Entry{ ._name = "visible", ._type = undefined },
        VisibilityState{ ._proto = undefined },
    });
    v._proto._type = .{ .@"visibility-state" = v };
    try self.insertOrdered(&self._entries, v._proto);
}

/// first-paint and first-contentful-paint, as Chrome reports its first frame
/// of a document with content: painted at `paint_time`, presented at
/// `presentation_time`. Chrome's compositor presents a frame while the main
/// thread runs a long task: the entries arrive after it, at their time.
pub fn addPaints(self: *Performance, paint_time: f64, presentation_time: f64) !void {
    if (self._painted) return;
    self._painted = true;
    const presented = @round(@min(presentation_time, self.now()));
    inline for (.{ "first-paint", "first-contentful-paint" }) |name| {
        const p = try self._factory.chained(.{
            Entry{ ._start_time = presented, ._name = name, ._type = undefined },
            PaintTiming{ ._proto = undefined, ._paint_time = @min(paint_time, presented) },
        });
        p._proto._type = .{ .paint = p };
        try self.insertOrdered(&self._entries, p._proto);
        try self.notifyObservers(p._proto);
    }
}

// https://w3c.github.io/long-animation-frames/#sec-loaf-timing
const LONG_ANIMATION_FRAME_BUFFER_SIZE = 200;

/// A script of a long animation frame; see LongAnimationFrames.zig. Times
/// are highResTimestamp's.
pub const ScriptInfo = struct {
    start: u64,
    end: u64,
    invoker_type: []const u8,
    invoker: []const u8,
    source_url: []const u8,
    function_name: []const u8,
    char_position: i32,
    window_attribution: []const u8,
    window: ?*Window,
};

pub const LongAnimationFrameInfo = struct {
    start: u64,
    end: u64,
    // 0 when nothing was rendered.
    render_start: u64,
    style_and_layout_start: u64,
    first_ui_event: u64,
    blocking: u64,
    scripts: []const ScriptInfo,
};

/// A frame of over 50ms that ran this window's scripts. A rendered one goes
/// in at its presentation, the next vsync, as Chrome's waits for it.
pub fn addLongAnimationFrame(self: *Performance, info: LongAnimationFrameInfo) !void {
    const start = self.fromMonotonic(info.start);
    const rendered = info.render_start != 0;
    const paint_time = if (rendered) self.fromMonotonic(info.end) else 0;
    const presented = if (rendered) Timers.nextVsyncAfter(info.end) else 0;

    const scripts = try self._arena.alloc(*ScriptTiming, info.scripts.len);
    for (info.scripts, scripts) |script, *out| {
        const script_start = self.fromMonotonic(script.start);
        const st = try self._factory.chained(.{
            Entry{
                ._start_time = script_start,
                ._duration = self.fromMonotonic(script.end) - script_start,
                ._name = "script",
                ._type = undefined,
            },
            ScriptTiming{
                ._proto = undefined,
                ._invoker_type = script.invoker_type,
                ._invoker = script.invoker,
                ._execution_start = script_start,
                ._source_url = script.source_url,
                ._function_name = script.function_name,
                ._char_position = script.char_position,
                ._window_attribution = script.window_attribution,
                ._window = script.window,
            },
        });
        st._proto._type = .{ .script = st };
        out.* = st;
    }

    const loaf = try self._factory.chained(.{
        Entry{
            ._start_time = start,
            ._duration = @max(0, (if (rendered) paint_time else self.fromMonotonic(info.end)) - start),
            ._name = "long-animation-frame",
            ._type = undefined,
        },
        LongAnimationFrameTiming{
            ._proto = undefined,
            ._performance = self,
            ._render_start = if (rendered) self.fromMonotonic(info.render_start) else 0,
            ._style_and_layout_start = if (rendered) self.fromMonotonic(info.style_and_layout_start) else 0,
            ._first_ui_event_timestamp = if (info.first_ui_event != 0) self.fromMonotonic(info.first_ui_event) else 0,
            ._blocking_duration = millisBetween(0, self.clamp(info.blocking)),
            ._paint_time = paint_time,
            // Chrome's presentation times are whole milliseconds.
            ._presentation_time = if (rendered) @ceil(self.fromMonotonic(presented)) else 0,
            ._scripts = scripts,
        },
    });
    loaf._proto._type = .{ .@"long-animation-frame" = loaf };

    const now_us = highResTimestamp();
    if (presented > now_us) {
        const delay: u32 = @intCast(@min((presented - now_us + 999) / 1000, std.math.maxInt(u32)));
        return self._scheduler.add(loaf, struct {
            fn run(ptr: *anyopaque) anyerror!?u32 {
                const entry: *LongAnimationFrameTiming = @ptrCast(@alignCast(ptr));
                try entry._performance.timeLongAnimationFrame(entry);
                return null;
            }
        }.run, delay, .{ .name = "Performance.longAnimationFrame", .blocks_done = false });
    }
    try self.timeLongAnimationFrame(loaf);
}

fn timeLongAnimationFrame(self: *Performance, loaf: *LongAnimationFrameTiming) !void {
    if (self._long_animation_frames < LONG_ANIMATION_FRAME_BUFFER_SIZE) {
        self._long_animation_frames += 1;
        try self.insertOrdered(&self._entries, loaf._proto);
    }
    try self.notifyObservers(loaf._proto);
}

pub const NavigationPhase = enum {
    dom_interactive,
    dom_content_loaded_event_start,
    dom_content_loaded_event_end,
    dom_complete,
    load_event_start,
    load_event_end,
};

// Stamps a document lifecycle step on the navigation entry. Only the first
// time counts: document.open() can run these steps again.
pub fn markNavigation(self: *Performance, comptime phase: NavigationPhase) void {
    const nt = self._navigation_timing orelse return;
    const field = &@field(nt, "_" ++ @tagName(phase));
    if (field.* != 0) {
        return;
    }
    field.* = self.now();
    if (phase == .load_event_end) {
        nt._proto._proto._duration = field.*;
    }
}

fn resourceTimingValues(self: *const Performance, info: ResourceInfo) !struct { Entry, ResourceTiming } {
    const allow = info.timing_allow;
    const redirected = allow and info.redirect_start != 0; // redirects only show with a TAO

    const start_time = self.relative(info.start);
    const response_end = self.relative(info.response_end);

    return .{
        Entry{
            ._start_time = start_time,
            ._duration = @max(response_end - start_time, 0),
            ._name = try self._arena.dupe(u8, info.name),
            ._type = undefined,
        },
        ResourceTiming{
            ._proto = undefined,
            ._initiator_type = info.initiator,
            ._next_hop_protocol = if (allow) info.protocol else "",
            ._delivery_type = if (allow and info.from_cache) "cache" else "",
            ._redirect_start = if (redirected) start_time else 0,
            ._redirect_end = if (redirected) self.relative(info.redirect_end) else 0,
            ._fetch_start = if (redirected) self.relative(info.fetch_start) else start_time,
            ._domain_lookup_start = self.gated(allow, info.dns_start),
            ._domain_lookup_end = self.gated(allow, info.dns_end),
            ._connect_start = self.gated(allow, info.connect_start),
            ._connect_end = self.gated(allow, info.connect_end),
            ._secure_connection_start = self.gated(allow, info.secure_start),
            ._request_start = self.gated(allow, info.request_start),
            ._response_start = self.gated(allow, info.response_start),
            ._response_end = response_end,
            ._transfer_size = if (allow) info.transfer_size else 0,
            ._encoded_body_size = if (allow) info.encoded_body_size else 0,
            ._decoded_body_size = if (allow) info.decoded_body_size else 0,
            ._response_status = if (allow) info.status else 0,
            ._content_type = if (allow) minimizeMimeType(info.content_type) else "",
            ._content_encoding = if (allow) contentEncoding(info.content_encoding) else "",
            ._server_timing = if (allow) try self.serverTimings(info.headers) else &.{},
        },
    };
}

// Every metric of the response's Server-Timing headers, in order.
fn serverTimings(self: *const Performance, headers: []const http.Header) ![]const *ServerTiming {
    var list: std.ArrayList(*ServerTiming) = .empty;
    for (headers) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "server-timing")) continue;
        var metrics: ServerTiming.Parser = .{ .input = header.value };
        while (try metrics.next(self._arena)) |metric| {
            try list.append(self._arena, try self._factory.create(metric));
        }
    }
    return list.items;
}

fn canAddResource(self: *const Performance) bool {
    return self._resources.items.len < self._resource_buffer_size;
}

fn gated(self: *const Performance, allow: bool, micros: u64) f64 {
    return if (allow) self.relative(micros) else 0;
}

// https://mimesniff.spec.whatwg.org/#minimize-a-supported-mime-type
fn minimizeMimeType(header: []const u8) []const u8 {
    var buf: [255]u8 = undefined;
    const raw = std.mem.trim(u8, header[0 .. std.mem.findScalar(u8, header, ';') orelse header.len], " \t");
    if (raw.len > buf.len) {
        return "";
    }
    const essence = std.ascii.lowerString(&buf, raw);
    if (javascript_mime_types.has(essence)) {
        return "text/javascript";
    }
    if (std.mem.eql(u8, essence, "application/json") or std.mem.eql(u8, essence, "text/json") or std.mem.endsWith(u8, essence, "+json")) {
        return "application/json";
    }
    if (std.mem.eql(u8, essence, "image/svg+xml")) {
        return "image/svg+xml";
    }
    if (std.mem.eql(u8, essence, "application/xml") or std.mem.eql(u8, essence, "text/xml") or std.mem.endsWith(u8, essence, "+xml")) {
        return "application/xml";
    }
    if (supported_mime_types.getIndex(essence)) |i| {
        return supported_mime_types.keys()[i];
    }
    return "";
}

// https://mimesniff.spec.whatwg.org/#javascript-mime-type
const javascript_mime_types = std.StaticStringMap(void).initComptime(.{
    .{ "application/ecmascript", {} },
    .{ "application/javascript", {} },
    .{ "application/x-ecmascript", {} },
    .{ "application/x-javascript", {} },
    .{ "text/ecmascript", {} },
    .{ "text/javascript", {} },
    .{ "text/javascript1.0", {} },
    .{ "text/javascript1.1", {} },
    .{ "text/javascript1.2", {} },
    .{ "text/javascript1.3", {} },
    .{ "text/javascript1.4", {} },
    .{ "text/javascript1.5", {} },
    .{ "text/jscript", {} },
    .{ "text/livescript", {} },
    .{ "text/x-ecmascript", {} },
    .{ "text/x-javascript", {} },
});

// What a browser renders or decodes, beyond the JS/JSON/XML families
// handled above.
const supported_mime_types = std.StaticStringMap(void).initComptime(.{
    .{ "text/html", {} },
    .{ "text/plain", {} },
    .{ "text/css", {} },
    .{ "text/csv", {} },
    .{ "text/vtt", {} },
    .{ "application/pdf", {} },
    .{ "application/octet-stream", {} },
    .{ "image/png", {} },
    .{ "image/apng", {} },
    .{ "image/jpeg", {} },
    .{ "image/jpg", {} },
    .{ "image/pjpeg", {} },
    .{ "image/gif", {} },
    .{ "image/webp", {} },
    .{ "image/avif", {} },
    .{ "image/bmp", {} },
    .{ "image/x-icon", {} },
    .{ "image/vnd.microsoft.icon", {} },
    .{ "font/woff", {} },
    .{ "font/woff2", {} },
    .{ "font/ttf", {} },
    .{ "font/otf", {} },
    .{ "audio/mpeg", {} },
    .{ "audio/mp4", {} },
    .{ "audio/ogg", {} },
    .{ "audio/wav", {} },
    .{ "audio/webm", {} },
    .{ "video/mp4", {} },
    .{ "video/webm", {} },
    .{ "video/ogg", {} },
});

// https://w3c.github.io/resource-timing/#dom-performanceresourcetiming-contentencoding
// A single registered coding is named; anything else is "@unknown", more
// than one is "multiple", none is "".
fn contentEncoding(header: []const u8) []const u8 {
    if (header.len == 0) {
        return "";
    }
    if (std.mem.findScalar(u8, header, ',') != null) {
        return "multiple";
    }
    var buf: [8]u8 = undefined;
    const value = std.mem.trim(u8, header, " \t");
    if (value.len > buf.len) {
        return "@unknown";
    }
    return content_encodings.get(std.ascii.lowerString(&buf, value)) orelse "@unknown";
}

const content_encodings = std.StaticStringMap([]const u8).initComptime(.{
    .{ "br", "br" },
    .{ "dcb", "dcb" },
    .{ "dcz", "dcz" },
    .{ "deflate", "deflate" },
    .{ "gzip", "gzip" },
    .{ "zstd", "zstd" },
});

pub fn getEntries(self: *const Performance, exec: *const Execution) ![]const *Entry {
    return mergeOrdered(exec.local_arena, self._entries.items, self._resources.items);
}

pub fn getEntriesByType(self: *const Performance, entry_type: []const u8, exec: *const Execution) ![]const *Entry {
    const kind = Entry.Type.Enum.parse(entry_type) orelse return &.{};
    if (kind == .resource) {
        return self._resources.items;
    }
    return filterEntriesByType(exec.local_arena, self._entries.items, kind);
}

pub fn getEntriesByName(self: *const Performance, name: []const u8, entry_type: ?[]const u8, exec: *const Execution) ![]const *Entry {
    const arena = exec.local_arena;
    if (entry_type) |t| {
        const kind = Entry.Type.Enum.parse(t) orelse return &.{};
        const list = if (kind == .resource) self._resources.items else self._entries.items;
        return filterEntriesByName(arena, list, name, kind);
    }
    return mergeOrdered(
        arena,
        try filterEntriesByName(arena, self._entries.items, name, null),
        try filterEntriesByName(arena, self._resources.items, name, null),
    );
}

// Also used by PerformanceObserver
pub fn filterEntriesByType(arena: Allocator, list: []const *Entry, kind: Entry.Type.Enum) ![]const *Entry {
    var result: std.ArrayList(*Entry) = .empty;
    for (list) |entry| {
        if (entry._type == kind) {
            try result.append(arena, entry);
        }
    }
    return result.items;
}

// Also used by PerformanceObserver
pub fn filterEntriesByName(arena: Allocator, list: []const *Entry, name: []const u8, kind: ?Entry.Type.Enum) ![]const *Entry {
    var result: std.ArrayList(*Entry) = .empty;
    for (list) |entry| {
        if (!std.mem.eql(u8, entry._name, name)) {
            continue;
        }
        if (kind == null or entry._type == kind.?) {
            try result.append(arena, entry);
        }
    }
    return result.items;
}

fn getMarkTime(self: *const Performance, mark_name: []const u8) !f64 {
    for (self._entries.items) |entry| {
        if (entry._type == .mark and std.mem.eql(u8, entry._name, mark_name)) {
            return entry._start_time;
        }
    }

    // PerformanceTiming attribute names are valid start/end marks per the
    // W3C User Timing Level 2 spec. All are relative to navigationStart (= 0).
    // https://www.w3.org/TR/user-timing/#dom-performance-measure
    //
    // `navigationStart` is an equivalent to 0.
    // Others are dependant to request arrival, end of request etc, but we
    // return a dummy 0 value for now.
    const navigation_timing_marks = std.StaticStringMap(void).initComptime(.{
        .{ "navigationStart", {} },
        .{ "unloadEventStart", {} },
        .{ "unloadEventEnd", {} },
        .{ "redirectStart", {} },
        .{ "redirectEnd", {} },
        .{ "fetchStart", {} },
        .{ "domainLookupStart", {} },
        .{ "domainLookupEnd", {} },
        .{ "connectStart", {} },
        .{ "connectEnd", {} },
        .{ "secureConnectionStart", {} },
        .{ "requestStart", {} },
        .{ "responseStart", {} },
        .{ "responseEnd", {} },
        .{ "domLoading", {} },
        .{ "domInteractive", {} },
        .{ "domContentLoadedEventStart", {} },
        .{ "domContentLoadedEventEnd", {} },
        .{ "domComplete", {} },
        .{ "loadEventStart", {} },
        .{ "loadEventEnd", {} },
    });
    if (navigation_timing_marks.has(mark_name)) {
        return 0;
    }

    return self._exec.js.fail(error.SyntaxError, "The mark '{s}' does not exist.", .{mark_name});
}

pub fn registerObserver(self: *Performance, observer: *PerformanceObserver) !void {
    for (self._observers.items) |o| {
        if (o == observer) {
            return;
        }
    }
    return self._observers.append(self._arena, observer);
}

pub fn unregisterObserver(self: *Performance, observer: *PerformanceObserver) void {
    if (self._delivering) {
        return;
    }
    for (self._observers.items, 0..) |o, i| {
        if (o == observer) {
            _ = self._observers.swapRemove(i);
            return;
        }
    }
}

/// Append the entry to every interested observer's queue and schedule async
/// delivery. Does NOT fire the callbacks synchronously — that happens later
/// via the scheduled task.
fn notifyObservers(self: *Performance, entry: *Entry) !void {
    if (self._observers.items.len == 0) {
        return;
    }
    for (self._observers.items) |observer| {
        if (observer.interested(entry)) {
            observer._entries.append(observer._arena, entry) catch |err| {
                lp.log.debug(.frame, "Performance.notifyObservers", .{ .err = err });
            };
        }
    }

    try self.scheduleDelivery();
}

fn hasObserverFor(self: *const Performance, kind: Entry.Type.Enum) bool {
    for (self._observers.items) |observer| {
        if (observer.interestedIn(kind)) {
            return true;
        }
    }
    return false;
}

// The event is queued rather than fired inline: addResource runs from the
// HTTP layer, with no JS on the stack.
fn scheduleBufferFull(self: *Performance) !void {
    if (self._buffer_full_pending) {
        return;
    }
    if (self._exec.hasDirectListeners(self.asEventTarget(), BUFFER_FULL) == false) {
        return;
    }
    self._buffer_full_pending = true;

    return self._scheduler.add(
        self,
        struct {
            fn run(_self: *anyopaque) anyerror!?u32 {
                const perf: *Performance = @ptrCast(@alignCast(_self));
                // only reset _after_ the handler runs, so that entries that get
                // added go to the secondary buffer
                defer perf._buffer_full_pending = false;
                try perf.fireBufferFull();
                return null;
            }
        }.run,
        0,
        .{ .name = "Performance.bufferFull" },
    );
}

// https://w3c.github.io/resource-timing/#dfn-fire-a-buffer-full-event
fn fireBufferFull(self: *Performance) !void {
    const secondary = &self._secondary_resources;
    while (secondary.items.len > 0) {
        const excess_before = secondary.items.len;
        if (self.canAddResource() == false) {
            const exec = self._exec;
            const event = try Event.initTrusted(.wrap(BUFFER_FULL), .{}, exec.page);
            try exec.dispatch(self.asEventTarget(), event, .{
                .context = "Performance.bufferfull",
            });
        }
        {
            // copy the secondary buffers
            var copied: usize = 0;
            while (copied < secondary.items.len and self.canAddResource()) : (copied += 1) {
                try self.insertOrdered(&self._resources, secondary.items[copied]);
            }
            secondary.replaceRangeAssumeCapacity(0, copied, &.{});
        }

        if (secondary.items.len >= excess_before) {
            // The handler didn't make room for any of them, give up
            secondary.clearRetainingCapacity();
            return;
        }
    }
}

pub fn scheduleDelivery(self: *Performance) !void {
    if (self._delivery_scheduled) {
        return;
    }
    self._delivery_scheduled = true;

    return self._scheduler.add(
        self,
        struct {
            fn run(_self: *anyopaque) anyerror!?u32 {
                const perf: *Performance = @ptrCast(@alignCast(_self));
                perf._delivery_scheduled = false;
                perf._delivering = true;

                defer {
                    perf._delivering = false;
                    var observers = &perf._observers;
                    var i: usize = 0;
                    while (i < observers.items.len) {
                        if (observers.items[i]._interests == 0) {
                            // it was disconencted while we ran, dangerous to
                            // remove while running, remove it now.
                            _ = observers.swapRemove(i);
                        } else {
                            i += 1;
                        }
                    }
                }

                var i: usize = 0;
                while (i < perf._observers.items.len) : (i += 1) {
                    const observer = perf._observers.items[i];
                    if (observer.hasRecords()) {
                        observer.dispatch() catch |err| {
                            if (err == error.ExecutionTerminated) {
                                return err;
                            }
                        };
                    }
                }
                return null;
            }
        }.run,
        0,
        .{ .name = "Performance.deliverObservers" },
    );
}

// Entries nearly always arrive in startTime order, so the slot is at (or near)
// the end.
fn insertOrdered(self: *Performance, list: *std.ArrayList(*Entry), entry: *Entry) !void {
    var i = list.items.len;
    while (i > 0 and list.items[i - 1]._start_time > entry._start_time) : (i -= 1) {}
    try list.insert(self._arena, i, entry);
}

// Merge two startTime-ordered lists into one.
fn mergeOrdered(arena: Allocator, a: []const *Entry, b: []const *Entry) ![]const *Entry {
    if (a.len == 0) {
        return b;
    }
    if (b.len == 0) {
        return a;
    }

    var i: usize = 0;
    var j: usize = 0;
    var k: usize = 0;
    const out = try arena.alloc(*Entry, a.len + b.len);
    while (i < a.len and j < b.len) : (k += 1) {
        if (b[j]._start_time < a[i]._start_time) {
            out[k] = b[j];
            j += 1;
        } else {
            out[k] = a[i];
            i += 1;
        }
    }
    @memcpy(out[k .. k + a.len - i], a[i..]);
    k += a.len - i;
    @memcpy(out[k..], b[j..]);
    return out;
}

// Milliseconds since the time origin, clamped like now()
fn relative(self: *const Performance, micros: u64) f64 {
    if (micros == 0) {
        return 0;
    }
    return self.fromMonotonic(micros);
}

fn getMemory(self: *Performance) *MemoryInfo {
    return &self._memory;
}

/// performance.memory, a Chrome-only API. Without cross-origin isolation
/// Chrome only exposes coarse values, never below 10MB.
pub const MemoryInfo = struct {
    _pad: bool = false,

    const min_size = 10_000_000;

    // Chrome's limit on a 64-bit desktop. The isolate's own limit depends on
    // our configuration, so it isn't reported.
    const heap_size_limit = 4_395_630_592;

    // Three significant digits.
    fn quantize(bytes: usize) f64 {
        if (bytes <= min_size) return min_size;
        var step: usize = 1;
        while (bytes / step >= 1000) step *= 10;
        return @floatFromInt(bytes / step * step);
    }

    fn getTotal(_: *const MemoryInfo, exec: *const Execution) f64 {
        return quantize(exec.session.browser.env.isolate.getHeapStatistics().total_heap_size);
    }

    fn getUsed(_: *const MemoryInfo, exec: *const Execution) f64 {
        return quantize(exec.session.browser.env.isolate.getHeapStatistics().used_heap_size);
    }

    fn getLimit(_: *const MemoryInfo) f64 {
        return heap_size_limit;
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(MemoryInfo);

        pub const Meta = struct {
            pub const name = "MemoryInfo";
            pub var class_id: bridge.ClassId = undefined;
            pub const no_interface_object = true;
        };

        pub const totalJSHeapSize = bridge.accessor(MemoryInfo.getTotal, null, .{});
        pub const usedJSHeapSize = bridge.accessor(MemoryInfo.getUsed, null, .{});
        pub const jsHeapSizeLimit = bridge.accessor(MemoryInfo.getLimit, null, .{});
    };
};

pub const JsApi = struct {
    pub const bridge = js.Bridge(Performance);

    pub const Meta = struct {
        pub const name = "Performance";
        pub var class_id: bridge.ClassId = undefined;
        // Chrome's runtime-enabled members follow the constructor.
        pub const constructor_after = "now";
    };

    // In Chrome's order.
    pub const timeOrigin = bridge.accessor(Performance.getTimeOrigin, null, .{});
    pub const onresourcetimingbufferfull = EventTarget.handlerAccessor(Performance, "resourcetimingbufferfull");
    pub const clearMarks = bridge.function(Performance.clearMarks, .{});
    pub const clearMeasures = bridge.function(Performance.clearMeasures, .{});
    pub const clearResourceTimings = bridge.function(Performance.clearResourceTimings, .{});
    pub const getEntries = bridge.function(Performance.getEntries, .{});
    pub const getEntriesByName = bridge.function(Performance.getEntriesByName, .{});
    pub const getEntriesByType = bridge.function(Performance.getEntriesByType, .{});
    pub const mark = bridge.function(Performance.mark, .{});
    pub const measure = bridge.function(Performance.measure, .{});
    pub const setResourceTimingBufferSize = bridge.function(Performance.setResourceTimingBufferSize, .{});
    pub const toJSON = bridge.function(Performance.toJSON, .{});
    pub const now = bridge.function(Performance.now, .{});
    pub const timing = bridge.accessor(Performance.getTiming, null, .{ .exposed = .window });
    pub const navigation = bridge.accessor(Performance.getNavigation, null, .{ .exposed = .window });
    pub const memory = bridge.accessor(Performance.getMemory, null, .{ .exposed = .window });
    pub const eventCounts = bridge.accessor(Performance.getEventCounts, null, .{ .exposed = .window });
    pub const interactionCount = bridge.accessor(Performance.getInteractionCount, null, .{ .exposed = .window });
};

fn freezeArray(array: js.Array, exec: *const Execution) !void {
    const local = exec.js.local.?;
    const object_ctor = (try exec.js.globalObject(local).get("Object")).toObject();
    const function = try object_ctor.getFunction("freeze") orelse return;
    _ = try function.callWithThisRethrow(js.Value, object_ctor, .{array.toValue()});
}

pub const Entry = struct {
    _duration: f64 = 0.0,
    _type: Type,
    _name: []const u8,
    _start_time: f64 = 0.0,

    pub const Type = union(Enum) {
        element,
        event,
        first_input,
        @"largest-contentful-paint",
        @"layout-shift",
        @"long-animation-frame": *LongAnimationFrameTiming,
        longtask,
        measure: *Measure,
        navigation: *ResourceTiming,
        paint: *PaintTiming,
        resource: *ResourceTiming,
        taskattribution,
        @"visibility-state": *VisibilityState,
        mark: *Mark,
        script: *ScriptTiming,

        pub const Enum = enum(u8) {
            element = 1, // Changing this affect PerformanceObserver's behavior.
            event = 2,
            first_input = 3,
            @"largest-contentful-paint" = 4,
            @"layout-shift" = 5,
            @"long-animation-frame" = 6,
            longtask = 7,
            measure = 8,
            navigation = 9,
            paint = 10,
            resource = 11,
            taskattribution = 12,
            @"visibility-state" = 13,
            mark = 14,
            // A long animation frame's script: listed by the frame alone.
            script = 15,
            // If we ever have types more than 16, we have to update entry
            // table of PerformanceObserver too.

            // The JS entryType string, e.g. "resource"; null for a type we
            // don't know (the getters then return nothing).
            pub fn parse(entry_type: []const u8) ?Enum {
                return std.meta.stringToEnum(Enum, entry_type);
            }
        };
    };

    fn getDuration(self: *const Entry) f64 {
        return self._duration;
    }

    fn getEntryType(self: *const Entry) []const u8 {
        return switch (self._type) {
            else => |t| @tagName(t),
        };
    }

    pub fn getName(self: *const Entry) []const u8 {
        return self._name;
    }

    fn getStartTime(self: *const Entry) f64 {
        return self._start_time;
    }

    fn getNavigationId(_: *const Entry, exec: *const Execution) u32 {
        return exec.performance()._navigation_id;
    }

    // [Default] toJSON: every attribute, the base interface's first.
    pub fn toJSON(self: *Entry, exec: *const Execution) !js.Object {
        const result = exec.js.local.?.newObject();
        try self.jsonInto(result, exec);
        switch (self._type) {
            .resource => |r| try r.jsonInto(result, exec),
            .navigation => |r| {
                try r.jsonInto(result, exec);
                try r._type.navigation.jsonInto(result);
            },
            .paint => |p| try p.jsonInto(result),
            .@"long-animation-frame" => |l| try l.jsonInto(result, exec),
            .script => |st| try st.jsonInto(result),
            else => {},
        }
        return result;
    }

    fn jsonInto(self: *const Entry, result: js.Object, exec: *const Execution) !void {
        _ = try result.set("name", self._name, .{});
        _ = try result.set("entryType", self.getEntryType(), .{});
        _ = try result.set("startTime", self._start_time, .{});
        _ = try result.set("duration", self._duration, .{});
        _ = try result.set("navigationId", self.getNavigationId(exec), .{});
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(Entry);

        pub const Meta = struct {
            pub const name = "PerformanceEntry";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const name = bridge.accessor(Entry.getName, null, .{});
        pub const entryType = bridge.accessor(Entry.getEntryType, null, .{});
        pub const startTime = bridge.accessor(Entry.getStartTime, null, .{});
        pub const duration = bridge.accessor(Entry.getDuration, null, .{});
        pub const navigationId = bridge.accessor(Entry.getNavigationId, null, .{});
        pub const toJSON = bridge.function(Entry.toJSON, .{});
    };
};

const PaintTiming = struct {
    pub const Proto = Entry;

    _proto: *Entry,
    _paint_time: f64,

    fn getPaintTime(self: *const PaintTiming) f64 {
        return self._paint_time;
    }

    // When the frame reached the screen: the entry's startTime.
    fn getPresentationTime(self: *const PaintTiming) f64 {
        return self._proto._start_time;
    }

    fn jsonInto(self: *const PaintTiming, result: js.Object) !void {
        _ = try result.set("paintTime", self._paint_time, .{});
        _ = try result.set("presentationTime", self._proto._start_time, .{});
    }

    fn toJSON(self: *PaintTiming, exec: *const Execution) !js.Object {
        return self._proto.toJSON(exec);
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(PaintTiming);

        pub const Meta = struct {
            pub const name = "PerformancePaintTiming";
            pub var class_id: bridge.ClassId = undefined;
            pub const constructor_after = "toJSON";
        };

        pub const toJSON = bridge.function(PaintTiming.toJSON, .{});
        pub const paintTime = bridge.accessor(PaintTiming.getPaintTime, null, .{});
        pub const presentationTime = bridge.accessor(PaintTiming.getPresentationTime, null, .{});
    };
};

/// A frame of over 50ms: its tasks, its rendering and its long scripts.
const LongAnimationFrameTiming = struct {
    pub const Proto = Entry;

    _proto: *Entry,
    _performance: *Performance,
    _render_start: f64,
    _style_and_layout_start: f64,
    _first_ui_event_timestamp: f64,
    _blocking_duration: f64,
    _paint_time: f64,
    _presentation_time: f64,
    _scripts: []const *ScriptTiming,
    // The frozen array `scripts` returns, the same each time.
    _frozen_scripts: ?js.Object.Global = null,

    fn getRenderStart(self: *const LongAnimationFrameTiming) f64 {
        return self._render_start;
    }

    fn getStyleAndLayoutStart(self: *const LongAnimationFrameTiming) f64 {
        return self._style_and_layout_start;
    }

    fn getFirstUIEventTimestamp(self: *const LongAnimationFrameTiming) f64 {
        return self._first_ui_event_timestamp;
    }

    fn getBlockingDuration(self: *const LongAnimationFrameTiming) f64 {
        return self._blocking_duration;
    }

    fn getPaintTime(self: *const LongAnimationFrameTiming) f64 {
        return self._paint_time;
    }

    fn getPresentationTime(self: *const LongAnimationFrameTiming) f64 {
        return self._presentation_time;
    }

    fn getScripts(self: *LongAnimationFrameTiming, exec: *const Execution) !js.Value {
        const local = exec.js.local.?;
        if (self._frozen_scripts) |frozen| {
            return frozen.local(local).toValue();
        }
        const array = local.newArray(@intCast(self._scripts.len));
        for (self._scripts, 0..) |script, i| {
            _ = try array.set(@intCast(i), script, .{});
        }
        try freezeArray(array, exec);
        // Kept in the owner's context alone: another's can go first.
        if (exec.js == self._performance._exec.js) {
            self._frozen_scripts = try array.toObject().persist();
        }
        return array.toValue();
    }

    // Chrome's toJSON has the paint times of a frame that rendered, after
    // the entry's own members.
    fn jsonInto(self: *LongAnimationFrameTiming, result: js.Object, exec: *const Execution) !void {
        if (self._paint_time != 0) {
            _ = try result.set("paintTime", self._paint_time, .{});
            _ = try result.set("presentationTime", self._presentation_time, .{});
        }
        _ = try result.set("renderStart", self._render_start, .{});
        _ = try result.set("styleAndLayoutStart", self._style_and_layout_start, .{});
        _ = try result.set("firstUIEventTimestamp", self._first_ui_event_timestamp, .{});
        _ = try result.set("blockingDuration", self._blocking_duration, .{});
        _ = try result.set("scripts", try self.getScripts(exec), .{});
    }

    fn toJSON(self: *LongAnimationFrameTiming, exec: *const Execution) !js.Object {
        return self._proto.toJSON(exec);
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(LongAnimationFrameTiming);

        pub const Meta = struct {
            pub const name = "PerformanceLongAnimationFrameTiming";
            pub var class_id: bridge.ClassId = undefined;
            pub const constructor_after = "toJSON";
        };

        pub const renderStart = bridge.accessor(LongAnimationFrameTiming.getRenderStart, null, .{});
        pub const styleAndLayoutStart = bridge.accessor(LongAnimationFrameTiming.getStyleAndLayoutStart, null, .{});
        pub const firstUIEventTimestamp = bridge.accessor(LongAnimationFrameTiming.getFirstUIEventTimestamp, null, .{});
        pub const blockingDuration = bridge.accessor(LongAnimationFrameTiming.getBlockingDuration, null, .{});
        pub const scripts = bridge.accessor(LongAnimationFrameTiming.getScripts, null, .{});
        pub const toJSON = bridge.function(LongAnimationFrameTiming.toJSON, .{});
        pub const paintTime = bridge.accessor(LongAnimationFrameTiming.getPaintTime, null, .{});
        pub const presentationTime = bridge.accessor(LongAnimationFrameTiming.getPresentationTime, null, .{});
    };
};

/// A script of 5ms or more that a long animation frame ran.
const ScriptTiming = struct {
    pub const Proto = Entry;

    _proto: *Entry,
    _invoker_type: []const u8,
    _invoker: []const u8,
    _execution_start: f64,
    _source_url: []const u8,
    _function_name: []const u8,
    _char_position: i32,
    _window_attribution: []const u8,
    _window: ?*Window,

    fn getInvokerType(self: *const ScriptTiming) []const u8 {
        return self._invoker_type;
    }

    fn getInvoker(self: *const ScriptTiming) []const u8 {
        return self._invoker;
    }

    fn getExecutionStart(self: *const ScriptTiming) f64 {
        return self._execution_start;
    }

    // Neither is measured: no forced layout, no pause (alert, sync XHR).
    fn getForcedStyleAndLayoutDuration(_: *const ScriptTiming) f64 {
        return 0;
    }

    fn getPauseDuration(_: *const ScriptTiming) f64 {
        return 0;
    }

    fn getSourceURL(self: *const ScriptTiming) []const u8 {
        return self._source_url;
    }

    fn getSourceFunctionName(self: *const ScriptTiming) []const u8 {
        return self._function_name;
    }

    fn getSourceCharPosition(self: *const ScriptTiming) i32 {
        return self._char_position;
    }

    fn getWindowAttribution(self: *const ScriptTiming) []const u8 {
        return self._window_attribution;
    }

    fn getWindow(self: *const ScriptTiming, exec: *const Execution) ?Window.Access {
        const window = self._window orelse return null;
        return switch (exec.js.global) {
            .frame => |frame| Window.Access.init(frame.window, window),
            .worker => null,
        };
    }

    fn jsonInto(self: *const ScriptTiming, result: js.Object) !void {
        _ = try result.set("invoker", self._invoker, .{});
        _ = try result.set("invokerType", self._invoker_type, .{});
        _ = try result.set("windowAttribution", self._window_attribution, .{});
        _ = try result.set("executionStart", self._execution_start, .{});
        _ = try result.set("forcedStyleAndLayoutDuration", @as(f64, 0), .{});
        _ = try result.set("pauseDuration", @as(f64, 0), .{});
        _ = try result.set("sourceURL", self._source_url, .{});
        _ = try result.set("sourceFunctionName", self._function_name, .{});
        _ = try result.set("sourceCharPosition", self._char_position, .{});
    }

    fn toJSON(self: *ScriptTiming, exec: *const Execution) !js.Object {
        return self._proto.toJSON(exec);
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(ScriptTiming);

        pub const Meta = struct {
            pub const name = "PerformanceScriptTiming";
            pub var class_id: bridge.ClassId = undefined;
            pub const constructor_after = "toJSON";
        };

        pub const invokerType = bridge.accessor(ScriptTiming.getInvokerType, null, .{});
        pub const invoker = bridge.accessor(ScriptTiming.getInvoker, null, .{});
        pub const executionStart = bridge.accessor(ScriptTiming.getExecutionStart, null, .{});
        pub const forcedStyleAndLayoutDuration = bridge.accessor(ScriptTiming.getForcedStyleAndLayoutDuration, null, .{});
        pub const pauseDuration = bridge.accessor(ScriptTiming.getPauseDuration, null, .{});
        pub const sourceURL = bridge.accessor(ScriptTiming.getSourceURL, null, .{});
        pub const sourceFunctionName = bridge.accessor(ScriptTiming.getSourceFunctionName, null, .{});
        pub const sourceCharPosition = bridge.accessor(ScriptTiming.getSourceCharPosition, null, .{});
        pub const toJSON = bridge.function(ScriptTiming.toJSON, .{});
        pub const windowAttribution = bridge.accessor(ScriptTiming.getWindowAttribution, null, .{});
        pub const window = bridge.accessor(ScriptTiming.getWindow, null, .{});
    };
};

/// A change in the page's visibility, or its state at the time origin.
const VisibilityState = struct {
    pub const Proto = Entry;

    _proto: *Entry,

    pub const JsApi = struct {
        pub const bridge = js.Bridge(VisibilityState);

        pub const Meta = struct {
            pub const name = "VisibilityStateEntry";
            pub var class_id: bridge.ClassId = undefined;
        };
    };
};

/// A metric of a Server-Timing response header: the document's own
/// navigation entry reports them, and a resource's whose Timing-Allow-Origin
/// passed.
const ServerTiming = struct {
    _name: []const u8,
    _duration: f64 = 0,
    _description: []const u8 = "",

    fn getName(self: *const ServerTiming) []const u8 {
        return self._name;
    }

    fn getDuration(self: *const ServerTiming) f64 {
        return self._duration;
    }

    fn getDescription(self: *const ServerTiming) []const u8 {
        return self._description;
    }

    fn toJSON(self: *const ServerTiming, exec: *const Execution) !js.Object {
        const result = exec.js.local.?.newObject();
        _ = try result.set("name", self._name, .{});
        _ = try result.set("duration", self._duration, .{});
        _ = try result.set("description", self._description, .{});
        return result;
    }

    /// Server Timing's header grammar: `name;dur=1.5;desc="text", name2`.
    /// The first dur and desc of a metric count, a dur that isn't a number
    /// is 0, and a metric whose name isn't a token is skipped.
    const Parser = struct {
        input: []const u8,
        pos: usize = 0,

        fn next(self: *Parser, arena: Allocator) !?ServerTiming {
            while (self.pos < self.input.len) {
                self.skipSpace();
                const name = self.token();
                var metric: ServerTiming = .{ ._name = name };
                var have_duration = false;
                var have_description = false;
                self.skipSpace();
                while (self.peek() == ';') {
                    self.pos += 1;
                    self.skipSpace();
                    const param = self.token();
                    self.skipSpace();
                    var value: []const u8 = "";
                    if (self.peek() == '=') {
                        self.pos += 1;
                        self.skipSpace();
                        value = if (self.peek() == '"') try self.quoted(arena) else self.token();
                        self.skipSpace();
                    }
                    if (!have_duration and std.ascii.eqlIgnoreCase(param, "dur")) {
                        have_duration = true;
                        metric._duration = std.fmt.parseFloat(f64, value) catch 0;
                    } else if (!have_description and std.ascii.eqlIgnoreCase(param, "desc")) {
                        have_description = true;
                        metric._description = try arena.dupe(u8, value);
                    }
                }
                // Whatever is left of a malformed metric, up to the next one.
                while (self.pos < self.input.len and self.input[self.pos] != ',') : (self.pos += 1) {}
                if (self.pos < self.input.len) self.pos += 1;
                if (name.len > 0) {
                    metric._name = try arena.dupe(u8, name);
                    return metric;
                }
            }
            return null;
        }

        fn peek(self: *const Parser) u8 {
            return if (self.pos < self.input.len) self.input[self.pos] else 0;
        }

        fn skipSpace(self: *Parser) void {
            while (self.peek() == ' ' or self.peek() == '\t') self.pos += 1;
        }

        fn token(self: *Parser) []const u8 {
            const start = self.pos;
            while (self.pos < self.input.len and isTokenChar(self.input[self.pos])) self.pos += 1;
            return self.input[start..self.pos];
        }

        // A quoted-string, unescaped. An unterminated one runs to the end.
        fn quoted(self: *Parser, arena: Allocator) ![]const u8 {
            self.pos += 1; // the opening quote
            var out: std.ArrayList(u8) = .empty;
            while (self.pos < self.input.len) : (self.pos += 1) {
                const c = self.input[self.pos];
                if (c == '"') {
                    self.pos += 1;
                    break;
                }
                if (c == '\\' and self.pos + 1 < self.input.len) self.pos += 1;
                try out.append(arena, self.input[self.pos]);
            }
            return out.items;
        }

        fn isTokenChar(c: u8) bool {
            return std.ascii.isAlphanumeric(c) or std.mem.findScalar(u8, "!#$%&'*+-.^_`|~", c) != null;
        }
    };

    pub const JsApi = struct {
        pub const bridge = js.Bridge(ServerTiming);

        pub const Meta = struct {
            pub const name = "PerformanceServerTiming";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const name = bridge.accessor(ServerTiming.getName, null, .{});
        pub const duration = bridge.accessor(ServerTiming.getDuration, null, .{});
        pub const description = bridge.accessor(ServerTiming.getDescription, null, .{});
        pub const toJSON = bridge.function(ServerTiming.toJSON, .{});
    };
};

const Mark = struct {
    pub const Proto = Entry;

    _proto: *Entry,
    _detail: ?js.Value.Global,

    const Options = struct {
        detail: ?js.Value = null,
        startTime: ?f64 = null,
    };

    pub fn init(name: []const u8, maybe_detail: ?js.Value, start_time: f64, exec: *const Execution) !*Mark {
        // A window's marks can't take the name of a legacy timing step.
        if (exec.js.global == .frame and std.meta.stringToEnum(PerformanceTiming.Step, name) != null) {
            return exec.js.fail(error.SyntaxError, "'{s}' is part of the PerformanceTiming interface, and cannot be used as a mark name.", .{name});
        }
        if (start_time < 0.0) {
            return exec.js.fail(error.TypeError, "'{s}' cannot have a negative start time.", .{name});
        }

        // The entry keeps a copy of the detail, not the object given.
        const detail = if (maybe_detail) |d| try (try d.structuredClone()).persist() else null;
        const m = try exec._factory.chained(.{
            Entry{
                ._start_time = start_time,
                ._name = try exec.dupeString(name),
                ._type = undefined,
            },
            Mark{
                ._proto = undefined,
                ._detail = detail,
            },
        });
        m._proto._type = .{ .mark = m };
        return m;
    }

    fn getDetail(self: *const Mark) ?js.Value.Global {
        return self._detail;
    }

    fn construct(name: []const u8, options: ?Options, exec: *const Execution) !*Mark {
        const opts = options orelse Options{};
        return Mark.init(name, opts.detail, opts.startTime orelse exec.performance().now(), exec);
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(Mark);

        pub const Meta = struct {
            pub const name = "PerformanceMark";
            pub var class_id: bridge.ClassId = undefined;
        };
        pub const constructor = bridge.constructor(Mark.construct, .{});
        pub const detail = bridge.accessor(Mark.getDetail, null, .{});
    };
};

const Measure = struct {
    pub const Proto = Entry;

    _proto: *Entry,
    _detail: ?js.Value.Global,

    const Options = struct {
        detail: ?js.Value = null,
        duration: ?f64 = null,
        end: ?TimestampOrMark,
        start: ?TimestampOrMark,

        const TimestampOrMark = union(enum) {
            timestamp: f64,
            mark: []const u8,
        };
    };

    pub fn init(
        name: []const u8,
        maybe_detail: ?js.Value,
        start_timestamp: f64,
        end_timestamp: f64,
        maybe_duration: ?f64,
        exec: *const Execution,
    ) !*Measure {
        const duration = maybe_duration orelse (end_timestamp - start_timestamp);
        if (duration < 0.0) {
            return error.TypeError;
        }

        const detail = if (maybe_detail) |d| try d.persist() else null;
        const m = try exec._factory.chained(.{
            Entry{
                ._start_time = start_timestamp,
                ._duration = duration,
                ._name = try exec.dupeString(name),
                ._type = undefined,
            },
            Measure{
                ._proto = undefined,
                ._detail = detail,
            },
        });
        m._proto._type = .{ .measure = m };
        return m;
    }

    fn getDetail(self: *const Measure) ?js.Value.Global {
        return self._detail;
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(Measure);

        pub const Meta = struct {
            pub const name = "PerformanceMeasure";
            pub var class_id: bridge.ClassId = undefined;
        };
        pub const detail = bridge.accessor(Measure.getDetail, null, .{});
    };
};

/// PerformanceResourceTiming — one per fetch the HTTP client completed for
/// this document (or worker).
const ResourceTiming = struct {
    pub const Proto = Entry;

    _proto: *Entry,
    _type: Type = .generic,
    _initiator_type: []const u8,
    _next_hop_protocol: []const u8,
    _delivery_type: []const u8,
    _redirect_start: f64,
    _redirect_end: f64,
    _fetch_start: f64,
    _domain_lookup_start: f64,
    _domain_lookup_end: f64,
    _connect_start: f64,
    _connect_end: f64,
    _secure_connection_start: f64,
    _request_start: f64,
    _response_start: f64,
    _response_end: f64,
    _transfer_size: u64,
    _encoded_body_size: u64,
    _decoded_body_size: u64,
    _response_status: u16,
    _content_type: []const u8,
    _content_encoding: []const u8,
    _server_timing: []const *ServerTiming = &.{},

    const Type = union(enum) {
        generic,
        navigation: *NavigationTiming,
    };

    fn getInitiatorType(self: *const ResourceTiming) []const u8 {
        return self._initiator_type;
    }

    fn getNextHopProtocol(self: *const ResourceTiming) []const u8 {
        return self._next_hop_protocol;
    }

    fn getDeliveryType(self: *const ResourceTiming) []const u8 {
        return self._delivery_type;
    }

    fn getWorkerStart(_: *const ResourceTiming) f64 {
        // @ServiceWorker
        return 0;
    }

    fn getRedirectStart(self: *const ResourceTiming) f64 {
        return self._redirect_start;
    }

    fn getRedirectEnd(self: *const ResourceTiming) f64 {
        return self._redirect_end;
    }

    fn getFetchStart(self: *const ResourceTiming) f64 {
        return self._fetch_start;
    }

    fn getDomainLookupStart(self: *const ResourceTiming) f64 {
        return self._domain_lookup_start;
    }

    fn getDomainLookupEnd(self: *const ResourceTiming) f64 {
        return self._domain_lookup_end;
    }

    fn getConnectStart(self: *const ResourceTiming) f64 {
        return self._connect_start;
    }

    fn getConnectEnd(self: *const ResourceTiming) f64 {
        return self._connect_end;
    }

    fn getSecureConnectionStart(self: *const ResourceTiming) f64 {
        return self._secure_connection_start;
    }

    fn getRequestStart(self: *const ResourceTiming) f64 {
        return self._request_start;
    }

    fn getResponseStart(self: *const ResourceTiming) f64 {
        return self._response_start;
    }

    fn getResponseEnd(self: *const ResourceTiming) f64 {
        return self._response_end;
    }

    fn getFirstInterimResponseStart(_: *const ResourceTiming) f64 {
        // 1xx are consumed by libcurl
        return 0;
    }

    fn getFinalResponseHeadersStart(self: *const ResourceTiming) f64 {
        return self._response_start;
    }

    fn getTransferSize(self: *const ResourceTiming) u64 {
        return self._transfer_size;
    }

    fn getEncodedBodySize(self: *const ResourceTiming) u64 {
        return self._encoded_body_size;
    }

    fn getDecodedBodySize(self: *const ResourceTiming) u64 {
        return self._decoded_body_size;
    }

    fn getResponseStatus(self: *const ResourceTiming) u16 {
        return self._response_status;
    }

    fn getContentType(self: *const ResourceTiming) []const u8 {
        return self._content_type;
    }

    fn getContentEncoding(self: *const ResourceTiming) []const u8 {
        return self._content_encoding;
    }

    fn getServerTiming(self: *const ResourceTiming, exec: *const Execution) !js.Array {
        const array = exec.js.local.?.newArray(@intCast(self._server_timing.len));
        for (self._server_timing, 0..) |metric, i| {
            _ = try array.set(@intCast(i), metric, .{});
        }
        try freezeArray(array, exec);
        return array;
    }

    fn getRenderBlockingStatus(_: *const ResourceTiming) []const u8 {
        return "non-blocking";
    }

    // No service worker router runs.
    fn getWorkerRouterTime(_: *const ResourceTiming) f64 {
        return 0;
    }

    fn getWorkerSourceType(_: *const ResourceTiming) []const u8 {
        return "";
    }

    fn toJSON(self: *ResourceTiming, exec: *const Execution) !js.Object {
        return self._proto.toJSON(exec);
    }

    fn jsonInto(self: *const ResourceTiming, result: js.Object, exec: *const Execution) !void {
        _ = try result.set("initiatorType", self._initiator_type, .{});
        _ = try result.set("deliveryType", self._delivery_type, .{});
        _ = try result.set("nextHopProtocol", self._next_hop_protocol, .{});
        _ = try result.set("renderBlockingStatus", self.getRenderBlockingStatus(), .{});
        _ = try result.set("contentType", self._content_type, .{});
        _ = try result.set("contentEncoding", self._content_encoding, .{});
        _ = try result.set("workerStart", self.getWorkerStart(), .{});
        _ = try result.set("workerRouterEvaluationStart", self.getWorkerRouterTime(), .{});
        _ = try result.set("workerCacheLookupStart", self.getWorkerRouterTime(), .{});
        _ = try result.set("workerMatchedSourceType", self.getWorkerSourceType(), .{});
        _ = try result.set("workerFinalSourceType", self.getWorkerSourceType(), .{});
        _ = try result.set("redirectStart", self.getRedirectStart(), .{});
        _ = try result.set("redirectEnd", self.getRedirectEnd(), .{});
        _ = try result.set("fetchStart", self.getFetchStart(), .{});
        _ = try result.set("domainLookupStart", self.getDomainLookupStart(), .{});
        _ = try result.set("domainLookupEnd", self.getDomainLookupEnd(), .{});
        _ = try result.set("connectStart", self.getConnectStart(), .{});
        _ = try result.set("secureConnectionStart", self.getSecureConnectionStart(), .{});
        _ = try result.set("connectEnd", self.getConnectEnd(), .{});
        _ = try result.set("requestStart", self.getRequestStart(), .{});
        _ = try result.set("responseStart", self.getResponseStart(), .{});
        _ = try result.set("firstInterimResponseStart", self.getFirstInterimResponseStart(), .{});
        _ = try result.set("finalResponseHeadersStart", self.getFinalResponseHeadersStart(), .{});
        _ = try result.set("responseEnd", self.getResponseEnd(), .{});
        _ = try result.set("transferSize", self.getTransferSize(), .{});
        _ = try result.set("encodedBodySize", self.getEncodedBodySize(), .{});
        _ = try result.set("decodedBodySize", self.getDecodedBodySize(), .{});
        _ = try result.set("responseStatus", self.getResponseStatus(), .{});
        _ = try result.set("serverTiming", try self.getServerTiming(exec), .{});
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(ResourceTiming);

        pub const Meta = struct {
            pub const name = "PerformanceResourceTiming";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const initiatorType = bridge.accessor(ResourceTiming.getInitiatorType, null, .{});
        pub const nextHopProtocol = bridge.accessor(ResourceTiming.getNextHopProtocol, null, .{});
        pub const deliveryType = bridge.accessor(ResourceTiming.getDeliveryType, null, .{});
        pub const workerStart = bridge.accessor(ResourceTiming.getWorkerStart, null, .{});
        pub const redirectStart = bridge.accessor(ResourceTiming.getRedirectStart, null, .{});
        pub const redirectEnd = bridge.accessor(ResourceTiming.getRedirectEnd, null, .{});
        pub const fetchStart = bridge.accessor(ResourceTiming.getFetchStart, null, .{});
        pub const domainLookupStart = bridge.accessor(ResourceTiming.getDomainLookupStart, null, .{});
        pub const domainLookupEnd = bridge.accessor(ResourceTiming.getDomainLookupEnd, null, .{});
        pub const connectStart = bridge.accessor(ResourceTiming.getConnectStart, null, .{});
        pub const connectEnd = bridge.accessor(ResourceTiming.getConnectEnd, null, .{});
        pub const secureConnectionStart = bridge.accessor(ResourceTiming.getSecureConnectionStart, null, .{});
        pub const requestStart = bridge.accessor(ResourceTiming.getRequestStart, null, .{});
        pub const responseStart = bridge.accessor(ResourceTiming.getResponseStart, null, .{});
        pub const responseEnd = bridge.accessor(ResourceTiming.getResponseEnd, null, .{});
        pub const transferSize = bridge.accessor(ResourceTiming.getTransferSize, null, .{});
        pub const encodedBodySize = bridge.accessor(ResourceTiming.getEncodedBodySize, null, .{});
        pub const decodedBodySize = bridge.accessor(ResourceTiming.getDecodedBodySize, null, .{});
        pub const serverTiming = bridge.accessor(ResourceTiming.getServerTiming, null, .{});
        pub const renderBlockingStatus = bridge.accessor(ResourceTiming.getRenderBlockingStatus, null, .{});
        pub const responseStatus = bridge.accessor(ResourceTiming.getResponseStatus, null, .{});
        pub const contentType = bridge.accessor(ResourceTiming.getContentType, null, .{});
        pub const contentEncoding = bridge.accessor(ResourceTiming.getContentEncoding, null, .{});
        pub const finalResponseHeadersStart = bridge.accessor(ResourceTiming.getFinalResponseHeadersStart, null, .{});
        pub const firstInterimResponseStart = bridge.accessor(ResourceTiming.getFirstInterimResponseStart, null, .{});
        pub const toJSON = bridge.function(ResourceTiming.toJSON, .{});
        pub const workerRouterEvaluationStart = bridge.accessor(ResourceTiming.getWorkerRouterTime, null, .{});
        pub const workerCacheLookupStart = bridge.accessor(ResourceTiming.getWorkerRouterTime, null, .{});
        pub const workerMatchedSourceType = bridge.accessor(ResourceTiming.getWorkerSourceType, null, .{});
        pub const workerFinalSourceType = bridge.accessor(ResourceTiming.getWorkerSourceType, null, .{});
    };
};

/// PerformanceNavigationTiming — the document's own fetch and load steps.
/// https://w3c.github.io/navigation-timing/#sec-PerformanceNavigationTiming
const NavigationTiming = struct {
    pub const Proto = ResourceTiming;

    _proto: *ResourceTiming,
    _type: Type,
    _redirect_count: u16,
    // Milliseconds since the time origin; 0 until the step happens.
    _dom_loading: f64 = 0,
    _dom_interactive: f64 = 0,
    _dom_content_loaded_event_start: f64 = 0,
    _dom_content_loaded_event_end: f64 = 0,
    _dom_complete: f64 = 0,
    _load_event_start: f64 = 0,
    _load_event_end: f64 = 0,

    pub const Type = enum {
        navigate,
        reload,
        back_forward,
    };

    fn getUnloadEventStart(_: *const NavigationTiming) f64 {
        // The previous document's unload isn't timed.
        return 0;
    }

    fn getUnloadEventEnd(_: *const NavigationTiming) f64 {
        return 0;
    }

    fn getDomInteractive(self: *const NavigationTiming) f64 {
        return self._dom_interactive;
    }

    fn getDomContentLoadedEventStart(self: *const NavigationTiming) f64 {
        return self._dom_content_loaded_event_start;
    }

    fn getDomContentLoadedEventEnd(self: *const NavigationTiming) f64 {
        return self._dom_content_loaded_event_end;
    }

    fn getDomComplete(self: *const NavigationTiming) f64 {
        return self._dom_complete;
    }

    fn getLoadEventStart(self: *const NavigationTiming) f64 {
        return self._load_event_start;
    }

    fn getLoadEventEnd(self: *const NavigationTiming) f64 {
        return self._load_event_end;
    }

    fn getType(self: *const NavigationTiming) []const u8 {
        return @tagName(self._type);
    }

    fn getRedirectCount(self: *const NavigationTiming) u16 {
        return self._redirect_count;
    }

    // Not a prerendered page, nor one restarted for Critical-CH; no
    // back/forward cache restore was blocked, and no confidence is reported.
    fn getActivationStart(_: *const NavigationTiming) f64 {
        return 0;
    }

    fn getCriticalCHRestart(_: *const NavigationTiming) f64 {
        return 0;
    }

    fn getNotRestoredReasons(_: *const NavigationTiming) ?u8 {
        return null;
    }

    fn getConfidence(_: *const NavigationTiming) ?u8 {
        return null;
    }

    fn toJSON(self: *NavigationTiming, exec: *const Execution) !js.Object {
        return self._proto._proto.toJSON(exec);
    }

    fn jsonInto(self: *const NavigationTiming, result: js.Object) !void {
        _ = try result.set("unloadEventStart", self.getUnloadEventStart(), .{});
        _ = try result.set("unloadEventEnd", self.getUnloadEventEnd(), .{});
        _ = try result.set("domInteractive", self._dom_interactive, .{});
        _ = try result.set("domContentLoadedEventStart", self._dom_content_loaded_event_start, .{});
        _ = try result.set("domContentLoadedEventEnd", self._dom_content_loaded_event_end, .{});
        _ = try result.set("domComplete", self._dom_complete, .{});
        _ = try result.set("loadEventStart", self._load_event_start, .{});
        _ = try result.set("loadEventEnd", self._load_event_end, .{});
        _ = try result.set("type", self.getType(), .{});
        _ = try result.set("redirectCount", self._redirect_count, .{});
        _ = try result.set("activationStart", self.getActivationStart(), .{});
        _ = try result.set("criticalCHRestart", self.getCriticalCHRestart(), .{});
        _ = try result.set("notRestoredReasons", self.getNotRestoredReasons(), .{});
        _ = try result.set("confidence", self.getConfidence(), .{});
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(NavigationTiming);

        pub const Meta = struct {
            pub const name = "PerformanceNavigationTiming";
            pub var class_id: bridge.ClassId = undefined;
            pub const constructor_after = "toJSON";
        };

        pub const unloadEventStart = bridge.accessor(NavigationTiming.getUnloadEventStart, null, .{});
        pub const unloadEventEnd = bridge.accessor(NavigationTiming.getUnloadEventEnd, null, .{});
        pub const domInteractive = bridge.accessor(NavigationTiming.getDomInteractive, null, .{});
        pub const domContentLoadedEventStart = bridge.accessor(NavigationTiming.getDomContentLoadedEventStart, null, .{});
        pub const domContentLoadedEventEnd = bridge.accessor(NavigationTiming.getDomContentLoadedEventEnd, null, .{});
        pub const domComplete = bridge.accessor(NavigationTiming.getDomComplete, null, .{});
        pub const loadEventStart = bridge.accessor(NavigationTiming.getLoadEventStart, null, .{});
        pub const loadEventEnd = bridge.accessor(NavigationTiming.getLoadEventEnd, null, .{});
        pub const @"type" = bridge.accessor(NavigationTiming.getType, null, .{});
        pub const redirectCount = bridge.accessor(NavigationTiming.getRedirectCount, null, .{});
        pub const confidence = bridge.accessor(NavigationTiming.getConfidence, null, .{});
        pub const criticalCHRestart = bridge.accessor(NavigationTiming.getCriticalCHRestart, null, .{});
        pub const activationStart = bridge.accessor(NavigationTiming.getActivationStart, null, .{});
        pub const toJSON = bridge.function(NavigationTiming.toJSON, .{});
        pub const notRestoredReasons = bridge.accessor(NavigationTiming.getNotRestoredReasons, null, .{});
    };
};

/// Navigation Timing Level 1 (legacy, but widely used): the navigation entry's
/// steps as whole milliseconds since the Unix epoch, 0 for what didn't happen.
/// https://www.w3.org/TR/navigation-timing/#sec-navigation-timing-interface
pub const PerformanceTiming = struct {
    // Always Performance._timing. Not a zero-size struct, which would cause
    // identity_map pointer collisions.
    _pad: bool = false,

    pub const Step = enum {
        navigationStart,
        unloadEventStart,
        unloadEventEnd,
        redirectStart,
        redirectEnd,
        fetchStart,
        domainLookupStart,
        domainLookupEnd,
        connectStart,
        connectEnd,
        secureConnectionStart,
        requestStart,
        responseStart,
        responseEnd,
        domLoading,
        domInteractive,
        domContentLoadedEventStart,
        domContentLoadedEventEnd,
        domComplete,
        loadEventStart,
        loadEventEnd,
    };

    fn get(self: *const PerformanceTiming, step: Step) f64 {
        const performance: *const Performance = @alignCast(@fieldParentPtr("_timing", self));
        const origin = performance.getTimeOrigin();
        if (step == .navigationStart) {
            return @floor(origin);
        }

        const nt = performance._navigation_timing orelse return 0;
        const offset = switch (step) {
            .navigationStart => unreachable,
            // The previous document's unload isn't timed.
            .unloadEventStart, .unloadEventEnd => 0,
            .redirectStart => nt._proto._redirect_start,
            .redirectEnd => nt._proto._redirect_end,
            .fetchStart => nt._proto._fetch_start,
            .domainLookupStart => nt._proto._domain_lookup_start,
            .domainLookupEnd => nt._proto._domain_lookup_end,
            .connectStart => nt._proto._connect_start,
            .connectEnd => nt._proto._connect_end,
            .secureConnectionStart => nt._proto._secure_connection_start,
            .requestStart => nt._proto._request_start,
            .responseStart => nt._proto._response_start,
            .responseEnd => nt._proto._response_end,
            .domLoading => nt._dom_loading,
            .domInteractive => nt._dom_interactive,
            .domContentLoadedEventStart => nt._dom_content_loaded_event_start,
            .domContentLoadedEventEnd => nt._dom_content_loaded_event_end,
            .domComplete => nt._dom_complete,
            .loadEventStart => nt._load_event_start,
            .loadEventEnd => nt._load_event_end,
        };
        return if (offset == 0) 0 else @floor(origin + offset);
    }

    fn getter(comptime step: Step) fn (*const PerformanceTiming) f64 {
        return struct {
            fn get(self: *const PerformanceTiming) f64 {
                return self.get(step);
            }
        }.get;
    }

    const Json = struct {
        navigationStart: f64,
        unloadEventStart: f64,
        unloadEventEnd: f64,
        redirectStart: f64,
        redirectEnd: f64,
        fetchStart: f64,
        domainLookupStart: f64,
        domainLookupEnd: f64,
        connectStart: f64,
        connectEnd: f64,
        secureConnectionStart: f64,
        requestStart: f64,
        responseStart: f64,
        responseEnd: f64,
        domLoading: f64,
        domInteractive: f64,
        domContentLoadedEventStart: f64,
        domContentLoadedEventEnd: f64,
        domComplete: f64,
        loadEventStart: f64,
        loadEventEnd: f64,
    };

    fn toJSON(self: *const PerformanceTiming) Json {
        var json: Json = undefined;
        inline for (comptime std.enums.values(Step)) |step| {
            @field(json, @tagName(step)) = self.get(step);
        }
        return json;
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(PerformanceTiming);

        pub const Meta = struct {
            pub const name = "PerformanceTiming";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const navigationStart = bridge.accessor(PerformanceTiming.getter(.navigationStart), null, .{});
        pub const unloadEventStart = bridge.accessor(PerformanceTiming.getter(.unloadEventStart), null, .{});
        pub const unloadEventEnd = bridge.accessor(PerformanceTiming.getter(.unloadEventEnd), null, .{});
        pub const redirectStart = bridge.accessor(PerformanceTiming.getter(.redirectStart), null, .{});
        pub const redirectEnd = bridge.accessor(PerformanceTiming.getter(.redirectEnd), null, .{});
        pub const fetchStart = bridge.accessor(PerformanceTiming.getter(.fetchStart), null, .{});
        pub const domainLookupStart = bridge.accessor(PerformanceTiming.getter(.domainLookupStart), null, .{});
        pub const domainLookupEnd = bridge.accessor(PerformanceTiming.getter(.domainLookupEnd), null, .{});
        pub const connectStart = bridge.accessor(PerformanceTiming.getter(.connectStart), null, .{});
        pub const connectEnd = bridge.accessor(PerformanceTiming.getter(.connectEnd), null, .{});
        pub const secureConnectionStart = bridge.accessor(PerformanceTiming.getter(.secureConnectionStart), null, .{});
        pub const requestStart = bridge.accessor(PerformanceTiming.getter(.requestStart), null, .{});
        pub const responseStart = bridge.accessor(PerformanceTiming.getter(.responseStart), null, .{});
        pub const responseEnd = bridge.accessor(PerformanceTiming.getter(.responseEnd), null, .{});
        pub const domLoading = bridge.accessor(PerformanceTiming.getter(.domLoading), null, .{});
        pub const domInteractive = bridge.accessor(PerformanceTiming.getter(.domInteractive), null, .{});
        pub const domContentLoadedEventStart = bridge.accessor(PerformanceTiming.getter(.domContentLoadedEventStart), null, .{});
        pub const domContentLoadedEventEnd = bridge.accessor(PerformanceTiming.getter(.domContentLoadedEventEnd), null, .{});
        pub const domComplete = bridge.accessor(PerformanceTiming.getter(.domComplete), null, .{});
        pub const loadEventStart = bridge.accessor(PerformanceTiming.getter(.loadEventStart), null, .{});
        pub const loadEventEnd = bridge.accessor(PerformanceTiming.getter(.loadEventEnd), null, .{});
        pub const toJSON = bridge.function(PerformanceTiming.toJSON, .{});
    };
};

// PerformanceNavigation implements the Navigation Timing Level 1 API.
// https://www.w3.org/TR/navigation-timing/#sec-navigation-navigation-timing-interface
pub const PerformanceNavigation = struct {
    // Always Performance._navigation. Not a zero-size struct, which would cause
    // identity_map pointer collisions.
    _pad: bool = false,

    fn getType(self: *const PerformanceNavigation) u16 {
        const performance: *const Performance = @alignCast(@fieldParentPtr("_navigation", self));
        return switch (performance._navigation_type) {
            .navigate => 0,
            .reload => 1,
            .back_forward => 2,
        };
    }

    fn getRedirectCount(self: *const PerformanceNavigation) u16 {
        const performance: *const Performance = @alignCast(@fieldParentPtr("_navigation", self));
        const nt = performance._navigation_timing orelse return 0;
        return nt._redirect_count;
    }

    fn toJSON(self: *const PerformanceNavigation) struct { type: u16, redirectCount: u16 } {
        return .{ .type = self.getType(), .redirectCount = self.getRedirectCount() };
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(PerformanceNavigation);

        pub const Meta = struct {
            pub const name = "PerformanceNavigation";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const @"type" = bridge.accessor(PerformanceNavigation.getType, null, .{});
        pub const redirectCount = bridge.accessor(PerformanceNavigation.getRedirectCount, null, .{});
        pub const TYPE_NAVIGATE = bridge.property(0, .{ .template = true });
        pub const TYPE_RELOAD = bridge.property(1, .{ .template = true });
        pub const TYPE_BACK_FORWARD = bridge.property(2, .{ .template = true });
        pub const TYPE_RESERVED = bridge.property(255, .{ .template = true });
        pub const toJSON = bridge.function(PerformanceNavigation.toJSON, .{});
    };
};

const testing = @import("../../testing.zig");
test "WebApi: Performance" {
    try testing.htmlRunner("performance.html", .{});
    try testing.htmlRunner("performance_paint.html", .{});
    try testing.htmlRunner("performance_long_animation_frame.html", .{});
    try testing.htmlRunner("performance_server_timing.html", .{});
    try testing.htmlRunner("performance_favicon.html", .{ .load_resources = .{ .image = true, .iframe = true } });
    try testing.htmlRunner("performance_favicon_link.html", .{ .load_resources = .{ .image = true } });
}

test "WebApi: Performance.resource_timing" {
    try testing.htmlRunner("performance_resource_timing.html", .{});
    try testing.htmlRunner("performance_resource_timing_buffer.html", .{});
    try testing.htmlRunner("performance_resource_timing_buffer_full.html", .{});
}

test "WebApi: Performance.navigation_timing" {
    try testing.htmlRunner("performance_navigation_timing.html", .{});
}

test "Performance: minimizeMimeType" {
    // The WPT table: /mimesniff/mime-types/resources/mime-types-minimized.json
    const cases = [_][2][]const u8{
        .{ "application/ecmascript", "text/javascript" },
        .{ "text/javascript1.5", "text/javascript" },
        .{ "text/jscript", "text/javascript" },
        .{ "text/json", "application/json" },
        .{ "application/ld+json", "application/json" },
        .{ "image/svg+xml", "image/svg+xml" },
        .{ " Text/HTML; charset=utf-8", "text/html" },
        .{ "APPLICATION/X-JAVASCRIPT;x=1", "text/javascript" },
        .{ "text/xml", "application/xml" },
        .{ "application/xhtml+xml", "application/xml" },
        .{ "image/png", "image/png" },
        .{ "text/html", "text/html" },
        .{ "font/woff2", "font/woff2" },
        .{ "image/jpe", "" },
        .{ "application/png", "" },
        .{ "random/png", "" },
        .{ "", "" },
    };
    for (cases) |case| {
        try testing.expectEqual(case[1], minimizeMimeType(case[0]));
    }
}

test "Performance: contentEncoding" {
    try testing.expectEqual("", contentEncoding(""));
    try testing.expectEqual("gzip", contentEncoding("gzip"));
    try testing.expectEqual("br", contentEncoding(" BR "));
    try testing.expectEqual("zstd", contentEncoding("zstd"));
    try testing.expectEqual("@unknown", contentEncoding("identity"));
    try testing.expectEqual("@unknown", contentEncoding("unrecognizedname"));
    try testing.expectEqual("multiple", contentEncoding("gzip, deflate,Apple"));
}

test "Performance: timestamps subtract clamped times since boot" {
    // 5us apart, a day and a half and a week after boot: what Chrome 155
    // reads (a challenge got 0.004999995231628418 from it).
    try std.testing.expectEqual(0.004999995231628418, millisBetween(130_600_310_000, 130_600_310_005));
    try std.testing.expectEqual(0.004999995231628418, millisBetween(604_800_000_000, 604_800_000_005));
    try std.testing.expectEqual(6.174999997019768, millisBetween(130_600_310_000, 130_600_316_175));
    // Never before the origin.
    try std.testing.expectEqual(0, millisBetween(130_600_310_000, 130_600_300_000));
}
