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

//! Long animation frames (https://w3c.github.io/long-animation-frames/), as
//! Chrome 155 reports them in performance.getEntries(), measured against
//! headless Chrome on local pages:
//!
//! - A task is an outermost run of JS (a callback, a listener, a script) and
//!   the microtask checkpoint after it. A checkpoint that follows no task,
//!   one that settles a promise for the platform, is a task of its own.
//! - A frame starts with a task. When the task leaves nothing to render, the
//!   frame ends with it. When it changed the DOM or asked for an animation
//!   frame, the tasks that run before the rendering join the frame, and it
//!   ends after the rendering: the animation frame callbacks of the next
//!   vsync, or right after the task once that vsync has passed.
//! - A frame longer than 50ms is reported to each window whose scripts ran
//!   in it, with every script of 5ms or more.
//! - Frames are kept per renderer: per local root, the top-level frame or a
//!   frame cross-site from its parent (site isolation runs it apart).
//! - The task that commits a document and parses its first network chunk
//!   isn't timed. Our parser gets the whole response at once: a document
//!   that came in one chunk is that task, and a longer one's scripts each
//!   run as a task of their own, as Chrome's parser runs them once their
//!   chunk arrives.

const std = @import("std");
const lp = @import("lightpanda");

const js = @import("js/js.zig");
const Frame = @import("Frame.zig");
const user_input = @import("frame/user_input.zig");
const Node = @import("webapi/Node.zig");
const Element = @import("webapi/Element.zig");
const EventTarget = @import("webapi/EventTarget.zig");
const Performance = @import("webapi/Performance.zig");
const Timers = @import("webapi/Timers.zig");

const v8 = js.v8;
const log = lp.log;

const LongAnimationFrames = @This();

// A frame longer than this is reported, and each task's time past it blocks.
const long_frame_us: u64 = 50 * std.time.us_per_ms;
// A script this long is listed in its frame's `scripts`.
const long_script_us: u64 = 5 * std.time.us_per_ms;
// A checkpoint shorter than this ran nothing worth a task.
const idle_checkpoint_us: u64 = 100;
// A UI event this much older than the frame's first task isn't its.
const ui_event_window_us: u64 = 50 * std.time.us_per_ms;

/// PerformanceScriptTiming.invokerType.
pub const InvokerType = enum {
    @"classic-script",
    @"module-script",
    @"event-listener",
    @"user-callback",
    @"resolve-promise",
    @"reject-promise",
};

/// What the next outermost JS call runs: set by the code about to make it.
pub const Invoker = union(enum) {
    none,
    /// A callback, by the name Chrome gives its type, e.g.
    /// "TimerHandler:setTimeout" or "IntersectionObserverCallback".
    callback: []const u8,
    /// An animation frame callback: part of the rendering.
    animation_frame,
    /// A listener or event handler of `target` for `type` events.
    listener: struct { target: *EventTarget, type: []const u8 },
    /// A script, by its URL.
    classic_script: []const u8,
    module_script: []const u8,
};

const Script = struct {
    frame: *Frame,
    // Times on Performance.highResTimestamp's clock.
    start: u64,
    end: u64,
    invoker_type: InvokerType,
    invoker: []const u8 = "",
    source_url: []const u8 = "",
    function_name: []const u8 = "",
    char_position: i32 = 0,
};

const Task = struct {
    start: u64,
    end: u64,
    // _seq when it began: a checkpoint right after it, with no other entry
    // between, is part of it.
    seq: u64,
    // Page.style_version when it began.
    style_version: usize,
    frame: *Frame,
    // It runs animation frame callbacks: the rendering.
    render: bool,
    finished: bool = false,
    // Its script in Monitor.scripts, if it has one.
    script: ?usize = null,
};

/// The frame of one local root being timed.
const Monitor = struct {
    root: *Frame,
    alive: bool = true,
    // The start of the frame's first task; null between frames.
    start: ?u64 = null,
    // The task that ran last, until it is folded into the frame.
    task: ?Task = null,
    // Since when the rendering has had something to update.
    render_pending: ?u64 = null,
    // The rendering's start and the end of its animation frame callbacks.
    render_start: u64 = 0,
    style_and_layout_start: u64 = 0,
    // The time past 50ms of the frame's tasks but the last one, which the
    // rendering adds to.
    blocking: u64 = 0,
    last_task: u64 = 0,
    first_ui_event: u64 = 0,
    scripts: std.ArrayList(Script) = .empty,
    // The scripts' strings, until the frame ends.
    strings: ?*lp.Arena = null,
    // When a scheduled check runs (0: none).
    check_at: u64 = 0,

    fn arena(self: *Monitor) !std.mem.Allocator {
        if (self.strings == null) {
            self.strings = try self.root.getArena(.small, "LongAnimationFrames.strings");
        }
        return self.strings.?.allocator();
    }

    fn deinit(self: *Monitor) void {
        self.alive = false;
        if (self.strings) |strings| {
            strings.release();
            self.strings = null;
        }
    }
};

// Outermost entries and checkpoints in progress: a call made while it's
// above 0 is part of the running one.
_depth: u32 = 0,
// Bumped by each outermost entry.
_seq: u64 = 0,
_next: Invoker = .none,
// A promise the platform settled from outside JS, whose reactions the
// checkpoint about to run executes.
_settled: ?Settled = null,
// The window whose microtask checkpoint runs, if it's one.
_checkpoint_frame: ?*Frame = null,
_monitors: std.ArrayList(*Monitor) = .empty,

const Settled = struct {
    frame: *Frame,
    label: []const u8,
    rejected: bool,
};

pub const Entry = struct {
    monitor: ?*Monitor = null,
    invoker: Invoker = .none,
};

pub const Checkpoint = struct {
    active: bool = false,
    start: u64 = 0,
    style_version: usize = 0,
};

/// Called before an outermost call of `invoker`: the next entry runs it.
pub fn setInvoker(self: *LongAnimationFrames, invoker: Invoker) void {
    if (self._depth == 0) {
        self._next = invoker;
    }
}

/// A platform promise of `ctx` settled. From outside JS, its reactions
/// run in the checkpoint that follows, as a task of the promise's; settled
/// by a reaction in that checkpoint, a later reaction is likelier its.
pub fn noteSettled(self: *LongAnimationFrames, ctx: *js.Context, label: []const u8, rejected: bool) void {
    const frame = windowFrame(ctx) orelse return;
    if (self._depth == 0 or (self._depth == 1 and self._checkpoint_frame == frame)) {
        self._settled = .{ .frame = frame, .label = label, .rejected = rejected };
    }
}

fn windowFrame(ctx: *const js.Context) ?*Frame {
    return switch (ctx.global) {
        .frame => |frame| frame,
        .worker => null,
    };
}

/// JS starts running in `ctx`. Pair with exit().
pub fn enter(self: *LongAnimationFrames, ctx: *js.Context) Entry {
    const invoker = self._next;
    self._next = .none;
    self._depth += 1;
    if (self._depth > 1) {
        return .{};
    }
    self._seq +%= 1;
    self._settled = null;
    if (comptime lp.build_config.api_trace) js.Caller.api_prof.taskStarted();

    const frame = windowFrame(ctx) orelse return .{};
    if (frame._loaf_untimed) {
        return .{};
    }
    const m = self.monitorFor(frame) orelse return .{};
    const now = Performance.highResTimestamp();
    self.beginTask(m, frame, now, invoker == .animation_frame);

    m.scripts.append(frame.page.arena, .{
        .frame = frame,
        .start = now,
        .end = now,
        .invoker_type = switch (invoker) {
            .classic_script => .@"classic-script",
            .module_script => .@"module-script",
            .listener => .@"event-listener",
            .callback, .animation_frame, .none => .@"user-callback",
        },
    }) catch return .{ .monitor = m };
    m.task.?.script = m.scripts.items.len - 1;
    return .{ .monitor = m, .invoker = invoker };
}

/// The JS enter() began returned. `function`: the callback it called, for
/// the script's source.
pub fn exit(self: *LongAnimationFrames, entry: Entry, function: ?*const v8.Function) void {
    self._depth -|= 1;
    const m = entry.monitor orelse return;
    if (!m.alive) return;
    const task = &(m.task orelse return);
    const now = Performance.highResTimestamp();
    task.end = now;
    task.finished = true;
    if (task.script) |i| {
        const script = &m.scripts.items[i];
        script.end = now;
        // Now, while the callback and its target are at hand: the
        // checkpoint that follows can make a short script long.
        describe(m, script, entry.invoker, function) catch |err| {
            log.debug(.frame, "long animation frame script", .{ .err = err });
        };
    }
    self.scheduleCheck(m, now);
}

/// Before a microtask checkpoint of `ctx`. Pair with endCheckpoint().
pub fn beginCheckpoint(self: *LongAnimationFrames, ctx: *js.Context) Checkpoint {
    if (self._depth > 0) return .{};
    self._depth = 1;
    // The frame, not the context: forgetFrame clears it if the checkpoint
    // removes it.
    self._checkpoint_frame = windowFrame(ctx);
    return .{
        .active = true,
        .start = Performance.highResTimestamp(),
        .style_version = ctx.page.style_version,
    };
}

pub fn endCheckpoint(self: *LongAnimationFrames, cp: Checkpoint) void {
    if (!cp.active) return;
    self._depth = 0;
    const frame = self._checkpoint_frame orelse return;
    self._checkpoint_frame = null;
    // Each context has a checkpoint: only the promise's own takes it.
    var settled: ?Settled = null;
    if (self._settled) |s| {
        if (s.frame == frame) {
            settled = s;
            self._settled = null;
        }
    }
    if (frame._loaf_untimed) return;
    const m = self.monitorFor(frame) orelse return;
    const end = Performance.highResTimestamp();

    if (m.task) |*task| {
        if (task.finished and task.seq == self._seq and task.frame == frame) {
            // The checkpoint ending the task that just ran.
            task.end = end;
            if (task.script) |i| m.scripts.items[i].end = end;
            if (comptime lp.build_config.api_trace) {
                if (end -| task.start >= long_frame_us) js.Caller.api_prof.taskEnded(end -| task.start, frame.url);
            }
            return;
        }
    }
    if (end - cp.start < idle_checkpoint_us) return;
    if (comptime lp.build_config.api_trace) {
        if (end - cp.start >= long_frame_us) js.Caller.api_prof.taskEnded(end - cp.start, frame.url);
    }

    self._seq +%= 1;
    self.beginTask(m, frame, cp.start, false);
    const task = &m.task.?;
    task.style_version = cp.style_version;
    task.end = end;
    task.finished = true;
    if (settled) |s| {
        if (end - cp.start >= long_script_us) {
            if (promiseInvoker(m, s)) |invoker| {
                m.scripts.append(frame.page.arena, .{
                    .frame = frame,
                    .start = cp.start,
                    .end = end,
                    .invoker_type = if (s.rejected) .@"reject-promise" else .@"resolve-promise",
                    .invoker = invoker,
                }) catch {};
                task.script = m.scripts.items.len - 1;
            }
        }
    }
    self.scheduleCheck(m, end);
}

/// A trusted UI event reached `frame` at `time_stamp` (highResTimestamp's
/// clock): the frame that handles it reports it.
pub fn noteUIEvent(self: *LongAnimationFrames, frame: *Frame, time_stamp: u64) void {
    const m = self.monitorFor(frame) orelse return;
    if (m.first_ui_event == 0) {
        m.first_ui_event = time_stamp;
    }
}

/// `frame`'s document goes away: nothing may point to it.
pub fn forgetFrame(self: *LongAnimationFrames, frame: *Frame) void {
    if (self._checkpoint_frame == frame) {
        self._checkpoint_frame = null;
    }
    if (self._settled) |s| {
        if (s.frame == frame) self._settled = null;
    }
    var i: usize = 0;
    while (i < self._monitors.items.len) {
        const m = self._monitors.items[i];
        if (m.root == frame) {
            m.deinit();
            _ = self._monitors.swapRemove(i);
            continue;
        }
        i += 1;
        var j: usize = 0;
        var kept: usize = 0;
        while (j < m.scripts.items.len) : (j += 1) {
            if (m.scripts.items[j].frame == frame) continue;
            m.scripts.items[kept] = m.scripts.items[j];
            kept += 1;
        }
        const removed = kept != m.scripts.items.len;
        m.scripts.shrinkRetainingCapacity(kept);
        if (m.task) |*task| {
            if (task.frame == frame) {
                m.task = null;
            } else if (removed) {
                // Its script moved: it's no longer described.
                task.script = null;
            }
        }
    }
}

/// The page goes away.
pub fn deinit(self: *LongAnimationFrames) void {
    for (self._monitors.items) |m| {
        m.deinit();
    }
    self._monitors = .empty;
}

fn monitorFor(self: *LongAnimationFrames, frame: *Frame) ?*Monitor {
    const root = user_input.localRoot(frame);
    for (self._monitors.items) |m| {
        if (m.root == root) return m;
    }
    const arena = frame.page.arena;
    const m = arena.create(Monitor) catch return null;
    m.* = .{ .root = root };
    self._monitors.append(arena, m) catch return null;
    return m;
}

fn beginTask(self: *LongAnimationFrames, m: *Monitor, frame: *Frame, now: u64, render: bool) void {
    if (m.task) |task| {
        m.task = null;
        // An animation frame callback next: its frame rendered after the
        // task, though the callback's no longer counted as waiting.
        self.finishTask(m, task, render);
    }
    if (m.start != null and !render) {
        // The rendering the frame waited for ran before this task.
        if (m.render_start != 0) {
            closeFrame(m, m.style_and_layout_start);
        } else if (m.render_pending) |since| {
            const vsync = Timers.nextVsyncAfter(since);
            if (now >= vsync) {
                m.render_start = vsync;
                m.style_and_layout_start = vsync;
                closeFrame(m, vsync);
            }
        }
    }
    if (m.start == null) {
        m.start = now;
        if (m.first_ui_event != 0 and now -| m.first_ui_event > ui_event_window_us) {
            m.first_ui_event = 0;
        }
    }
    if (render and m.render_start == 0) {
        m.render_start = now;
    }
    m.task = .{
        .start = now,
        .end = now,
        .seq = self._seq,
        .style_version = frame.page.style_version,
        .frame = frame,
        .render = render,
    };
}

fn finishTask(_: *LongAnimationFrames, m: *Monitor, task: Task, rendering_next: bool) void {
    if (task.render) {
        m.style_and_layout_start = task.end;
        return;
    }
    m.blocking += m.last_task -| long_frame_us;
    m.last_task = task.end -| task.start;

    if (m.render_start != 0) {
        return;
    }
    const frames_pending = rendering_next or task.frame.window._timers.hasAnimationFrames();
    if (m.render_pending == null) {
        // When in the task the DOM changed isn't known: from its start, a
        // vsync passed during a long one, and the rendering follows it.
        if (frames_pending or task.frame.page.style_version != task.style_version) {
            m.render_pending = task.start;
        }
    }
    const since = m.render_pending orelse {
        closeFrame(m, task.end);
        return;
    };
    if (!frames_pending and task.end >= Timers.nextVsyncAfter(since)) {
        // The vsync passed during the task: the rendering runs right after.
        m.render_start = task.end;
        m.style_and_layout_start = task.end;
        closeFrame(m, task.end);
    }
}

fn closeFrame(m: *Monitor, end: u64) void {
    defer {
        m.start = null;
        m.render_pending = null;
        m.render_start = 0;
        m.style_and_layout_start = 0;
        m.blocking = 0;
        m.last_task = 0;
        m.first_ui_event = 0;
        m.scripts.clearRetainingCapacity();
        if (m.strings) |strings| strings.resetRetain();
    }
    const start = m.start orelse return;
    if (end -| start <= long_frame_us) {
        return;
    }
    const rendering = if (m.render_start != 0) end -| m.render_start else 0;
    const blocking = m.blocking + ((m.last_task + rendering) -| long_frame_us);
    report(m, start, end, blocking) catch |err| {
        log.debug(.frame, "long animation frame", .{ .err = err });
    };
}

fn report(m: *Monitor, start: u64, end: u64, blocking: u64) !void {
    var receivers: [16]*Frame = undefined;
    var count: usize = 0;
    for (m.scripts.items) |script| {
        if (std.mem.findScalar(*Frame, receivers[0..count], script.frame) != null) continue;
        if (count == receivers.len) break;
        receivers[count] = script.frame;
        count += 1;
    }
    if (count == 0) {
        receivers[0] = m.root;
        count = 1;
    }

    for (receivers[0..count]) |receiver| {
        const performance = receiver.window._performance;
        if (comptime lp.build_config.api_trace) {
            // -Dapi_trace: each long frame, its window's times.
            std.debug.print("API-LOAF @{d} start={d:.1} dur={d:.1} render={d:.1} scripts={d} {s}\n", .{
                log.elapsedMs(),
                performance.fromMonotonic(start),
                @as(f64, @floatFromInt(end - start)) / 1000,
                if (m.render_start != 0) performance.fromMonotonic(m.render_start) else 0,
                m.scripts.items.len,
                receiver.url,
            });
            for (m.scripts.items) |script| {
                if (script.end -| script.start < long_script_us) continue;
                std.debug.print("API-LOAF   {s} {s} {d:.1}ms {s}:{d}\n", .{ @tagName(script.invoker_type), script.invoker, @as(f64, @floatFromInt(script.end - script.start)) / 1000, script.source_url, script.char_position });
            }
        }
        var scripts: std.ArrayList(Performance.ScriptInfo) = .empty;
        const arena = performance._arena;
        for (m.scripts.items) |script| {
            if (script.end -| script.start < long_script_us) continue;
            try scripts.append(arena, .{
                .start = script.start,
                .end = script.end,
                .invoker_type = @tagName(script.invoker_type),
                .invoker = try arena.dupe(u8, script.invoker),
                .source_url = try arena.dupe(u8, script.source_url),
                .function_name = try arena.dupe(u8, script.function_name),
                .char_position = script.char_position,
                .window_attribution = attribution(receiver, script.frame),
                // Only its own window: another's may go before the entry.
                .window = if (script.frame == receiver) receiver.window else null,
            });
        }
        try performance.addLongAnimationFrame(.{
            .start = start,
            .end = end,
            .render_start = m.render_start,
            .style_and_layout_start = m.style_and_layout_start,
            .first_ui_event = m.first_ui_event,
            .blocking = blocking,
            .scripts = scripts.items,
        });
    }
}

fn scheduleCheck(_: *LongAnimationFrames, m: *Monitor, now: u64) void {
    // A pending rendering is checked at its vsync, anything else next.
    const at = if (m.render_pending) |since| @max(now, Timers.nextVsyncAfter(since)) else now;
    if (m.check_at != 0 and m.check_at <= at) return;
    // The scheduler counts whole ms: a ms more keeps it from running early.
    const delay_ms: u32 = if (at > now) @intCast(@min((at - now + 999) / 1000 + 1, std.math.maxInt(u32))) else 0;
    m.root.js.scheduler.add(m, runCheck, delay_ms, .{
        .name = "LongAnimationFrames.check",
        .blocks_done = false,
        .finalizer = cancelCheck,
    }) catch return;
    m.check_at = at;
}

fn cancelCheck(ptr: *anyopaque) void {
    const m: *Monitor = @ptrCast(@alignCast(ptr));
    m.check_at = 0;
}

// Folds the last task in, and ends the frame once its rendering is over.
fn runCheck(ptr: *anyopaque) !?u32 {
    const m: *Monitor = @ptrCast(@alignCast(ptr));
    m.check_at = 0;
    if (!m.alive) return null;
    const self = &m.root.page.loaf;
    if (self._depth > 0) return null;
    const now = Performance.highResTimestamp();
    if (m.task) |task| {
        if (!task.finished) return null;
        m.task = null;
        self.finishTask(m, task, false);
    }
    if (m.start == null) return null;
    if (m.render_start != 0) {
        closeFrame(m, @max(m.style_and_layout_start, m.render_start));
        return null;
    }
    if (m.render_pending) |since| {
        const vsync = Timers.nextVsyncAfter(since);
        if (now >= vsync and !m.root.window._timers.hasAnimationFrames()) {
            // A rendering without animation frame callbacks, at its vsync.
            m.render_start = vsync;
            m.style_and_layout_start = vsync;
            closeFrame(m, vsync);
            return null;
        }
        self.scheduleCheck(m, now);
    }
    return null;
}

// Chrome's PerformanceScriptTiming invoker, sourceURL, sourceFunctionName
// and sourceCharPosition.
fn describe(m: *Monitor, script: *Script, invoker: Invoker, function: ?*const v8.Function) !void {
    const arena = try m.arena();
    switch (invoker) {
        .none => {},
        .callback => |name| script.invoker = name,
        .animation_frame => script.invoker = "FrameRequestCallback",
        .classic_script, .module_script => |url| {
            script.invoker = try arena.dupe(u8, url);
            script.source_url = script.invoker;
        },
        .listener => |l| script.invoker = try std.fmt.allocPrint(arena, "{s}.on{s}", .{ try targetName(arena, l.target), l.type }),
    }
    const f = function orelse return;
    const ctx = script.frame.js;
    if (v8.v8__Function__GetName(f)) |name| {
        script.function_name = try valueString(ctx, name, arena);
    }
    const getOrigin = cppApi(*const fn (*const v8.Function) callconv(.c) v8.ScriptOrigin, "_ZNK2v88Function15GetScriptOriginEv") orelse return;
    const getStart = cppApi(*const fn (*const v8.Function) callconv(.c) c_int, "_ZNK2v88Function22GetScriptStartPositionEv") orelse return;
    const origin = getOrigin(f);
    if (origin.resource_name_) |resource| {
        script.source_url = try valueString(ctx, resource, arena);
    }
    script.char_position = @max(0, getStart(f));
}

// The class-like name of an event target: DOMWindow, an interface name, or
// an element's tag with its id or src, e.g. IMG[src="/a.png"].
fn targetName(arena: std.mem.Allocator, target: *EventTarget) ![]const u8 {
    switch (target._type) {
        .window => return "DOMWindow",
        .node => {
            const node = target.subtype(Node);
            const element = node.is(Element) orelse return switch (node._type) {
                .document => "Document",
                else => "Node",
            };
            const tag = element.getTagNameSpec(arena);
            if (element.getId()) |id| {
                if (id.len > 0) return std.fmt.allocPrint(arena, "{s}#{s}", .{ tag, id });
            }
            if (element.getAttributeSafe(comptime .wrap("src"))) |src| {
                return std.fmt.allocPrint(arena, "{s}[src=\"{s}\"]", .{ tag, src });
            }
            return tag;
        },
        .xhr => return "XMLHttpRequest",
        else => {
            // "[object Name]" -> "Name"
            const s = target.toString();
            if (std.mem.startsWith(u8, s, "[object ") and std.mem.endsWith(u8, s, "]")) {
                return s["[object ".len .. s.len - 1];
            }
            return "EventTarget";
        },
    }
}

// Chrome names a settled promise's reactions by the call that made it:
// "Window.fetch.then", "Response.text.then".
fn promiseInvoker(m: *Monitor, settled: Settled) ?[]const u8 {
    const names = std.StaticStringMap([]const u8).initComptime(.{
        .{ "fetch done", "Window.fetch" },
        .{ "text", "Response.text" },
        .{ "json", "Response.json" },
        .{ "arrayBuffer", "Response.arrayBuffer" },
        .{ "blob", "Response.blob" },
        .{ "bytes", "Response.bytes" },
        .{ "formData", "Response.formData" },
    });
    const name = names.get(settled.label) orelse blk: {
        // Other labels are Interface.method already.
        if (std.mem.findScalar(u8, settled.label, '.') == null) return null;
        break :blk settled.label;
    };
    const suffix = if (settled.rejected) ".catch" else ".then";
    const arena = m.arena() catch return null;
    return std.mem.concat(arena, u8, &.{ name, suffix }) catch null;
}

fn valueString(ctx: *js.Context, value: *const v8.Value, arena: std.mem.Allocator) ![]const u8 {
    if (!v8.v8__Value__IsString(value)) return "";
    const str: *const v8.String = @ptrCast(value);
    const isolate = ctx.isolate.handle;
    const len: usize = @intCast(v8.v8__String__Utf8Length(str, isolate));
    if (len == 0) return "";
    const buf = try arena.alloc(u8, len);
    const n = v8.v8__String__WriteUtf8(str, isolate, buf.ptr, len, v8.WRITE_REPLACE_INVALID_UTF8, null);
    return buf[0..n];
}

// See Snapshot.cppApi: the C++ V8 API the C binding doesn't wrap. The
// prebuilt shared V8 exports these (build_tools/v8_exports.map).
fn cppApi(comptime T: type, comptime name: [:0]const u8) ?T {
    if (comptime !lp.build_config.shared_v8) {
        return @extern(T, .{ .name = name });
    }
    const sym = std.c.dlsym(null, name) orelse return null;
    return @ptrCast(@alignCast(sym));
}

fn attribution(receiver: *const Frame, frame: *const Frame) []const u8 {
    if (receiver == frame) return "self";
    var p = frame.parent;
    while (p) |f| : (p = f.parent) {
        if (f == receiver) return "descendant";
    }
    p = receiver.parent;
    while (p) |f| : (p = f.parent) {
        if (f == frame) return "ancestor";
    }
    return "same-page";
}
