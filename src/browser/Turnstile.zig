// Copyright (C) 2023-2026  Lightpanda (Selecy SAS)
//
// Francis Bouvier <francis@lightpanda.io>
// Pierre Tachoire <pierre@lightpanda.io>
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU Affero General Public License as published by
// the Free Software Foundation, either version 3 of the License, or
// (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU Affero General Public License for more details.
//
// You should have received a copy of the GNU Affero General Public License
// along with this program.  If not, see <https://www.gnu.org/licenses/>.

// Cloudflare Turnstile (managed challenge) solving.
//
// A page served with `cf-mitigated: challenge` carries Cloudflare's
// challenge-platform script, which renders a Turnstile widget into a
// closed shadow root: an iframe on challenges.cloudflare.com whose own
// document renders a "Verify you are human" checkbox in a shadow root.
// The widget only accepts a trusted pointer click on that checkbox; doing
// so yields a token that the challenge script posts back, and the page
// navigates to the real content.
//
// The widget reads the click as Cloudflare scores it: the pointer events
// before it, the offset into the checkbox, the element under the point, the
// time since the checkbox showed. So the click is a person's: a pause after
// the checkbox appears, the pointer brought over in whole-pixel steps at a
// mouse's report rate, a press inside the box held for a moment, all through
// the same input path as CDP mouse events (hit testing into the iframe,
// hover, movement). Should the point not reach the checkbox, the click is
// dispatched on it directly instead.

const std = @import("std");
const lp = @import("lightpanda");

const Frame = @import("Frame.zig");
const Session = @import("Session.zig");
const Runner = @import("Runner.zig");
const user_input = @import("frame/user_input.zig");
const Element = @import("webapi/Element.zig");
const TreeWalker = @import("webapi/TreeWalker.zig");

const log = lp.log;

pub const SolveError = error{ Timeout, Cancelled };

/// Challenge documents to work through before giving up. Cloudflare answers
/// a session it does not trust with a fresh challenge after every solve, and
/// each round reloads the page.
const max_rounds = 3;

/// Wait for and click the Turnstile widget on a Cloudflare challenge page
/// until it hands back the real page, or `timeout_ms` elapses.
///
/// Advances the session through `runner`, so the caller must pass the same
/// runner it is driving the wait with. Returns `true` once a navigation's
/// response is not a challenge, `false` on timeout, a failed navigation, or
/// after `max_rounds` challenge documents.
pub fn solveCloudflare(runner: *Runner, frame_id: u32, timeout_ms: u32) !bool {
    return solve(runner, frame_id, timeout_ms, .human);
}

/// Keeps a page that is still on a bot challenge running for up to
/// `grace_ms` more, as a person would wait, before it counts as failed: a
/// challenge can finish and navigate late. Returns once the frame has a
/// response that is not a challenge and that page has loaded, or when the
/// time is up.
pub fn waitOutChallenge(runner: *Runner, frame_id: u32, grace_ms: u32) void {
    const timer: std.Io.Timestamp = .now(lp.io, .boot);
    while (true) {
        if (runner.session.isCancelled()) return;
        const elapsed: u32 = @intCast(timer.untilNow(lp.io, .boot).toMilliseconds());
        if (elapsed >= grace_ms) return;
        const page = runner.session.pendingOrLivePage(frame_id) orelse return;
        const frame = &page.frame;
        if (frame._last_navigate_error != null) return;
        if (frame._bot_challenge == null and frame._http_status != null) {
            log.info(.app, "bot challenge passed late", .{ .url = frame.url, .after_ms = elapsed });
            runner.waitForFrame(frame_id, grace_ms - elapsed, .{ .until = .load }) catch {};
            return;
        }
        const tick = runner.tickForFrame(frame_id, @min(100, grace_ms - elapsed), .{ .until = .done }) catch return;
        if (tick == .done) lp.io.sleep(.fromMilliseconds(20), .awake) catch {};
    }
}

/// How the click is paced: a person's, or at once (tests).
const Pace = enum { human, instant };

fn solve(runner: *Runner, frame_id: u32, timeout_ms: u32, pace: Pace) !bool {
    const session = runner.session;
    const timer: std.Io.Timestamp = .now(lp.io, .boot);

    // The challenge document being clicked, by page id: the reload after a
    // solve that comes back challenged again is a new document, with its own
    // widget and a fresh click budget.
    var challenge_page: ?u64 = null;
    var rounds: u32 = 0;
    var clicked_at: ?u32 = null;
    var clicks: u32 = 0;
    var plan: Plan = .{};
    var prng: std.Random.DefaultPrng = .init(@truncate(@as(u96, @bitCast(std.Io.Timestamp.now(lp.io, .real).nanoseconds))));
    const random = prng.random();

    while (true) {
        if (session.isCancelled()) return error.Cancelled;
        const elapsed: u32 = @intCast(timer.untilNow(lp.io, .boot).toMilliseconds());
        if (elapsed >= timeout_ms) {
            log.debug(.app, "turnstile timeout", .{ .rounds = rounds, .clicks = clicks, .elapsed_ms = elapsed });
            return false;
        }

        const page = session.pendingOrLivePage(frame_id) orelse return false;
        const frame = &page.frame;

        if (frame._last_navigate_error) |err| {
            log.info(.app, "turnstile navigation failed", .{ .url = frame.url, .err = err });
            return false;
        }

        // The challenge script reloads the page once the token is accepted.
        // `navigate` clears `_bot_challenge` when it starts and sets it again
        // from the response headers, so only a response tells a pass from
        // another challenge.
        if (responseKnown(frame)) {
            if (frame._bot_challenge == null) {
                log.info(.app, "turnstile solved", .{ .url = frame.url, .rounds = rounds, .clicks = clicks });
                return true;
            }

            const page_id = page.log_context.id;
            if (challenge_page != page_id) {
                if (challenge_page != null) {
                    log.info(.app, "turnstile challenged again", .{
                        .url = frame.url,
                        .status = frame._http_status,
                        .rounds = rounds,
                    });
                }
                if (rounds == max_rounds) {
                    log.info(.app, "turnstile gave up", .{ .url = frame.url, .rounds = rounds });
                    return false;
                }
                challenge_page = page_id;
                rounds += 1;
                clicked_at = null;
                clicks = 0;
                plan = .{};
            }
        }

        // Only the challenge document whose response arrived gets clicks; a
        // reload still waiting on its headers has no widget of its own yet.
        const found = if (challenge_page == page.log_context.id) findCheckbox(frame) else null;
        if (found) |widget| {
            const retry_due = if (clicked_at) |at| elapsed -| at >= 6000 else true;
            if (plan.len == 0 and retry_due and clicks < 4) {
                if (comptime lp.build_config.api_trace) traceWidget(widget);
                plan = planClick(frame, widget, elapsed, pace, random);
            }
            if (plan.len > 0) {
                plan.run(frame, widget, elapsed);
                if (plan.done()) {
                    clicked_at = elapsed;
                    clicks += 1;
                    log.info(.app, "turnstile clicked", .{
                        .url = frame.url,
                        .x = plan.x,
                        .y = plan.y,
                        .direct = plan.direct,
                        .after_ms = plan.reaction_ms,
                        .round = rounds,
                        .attempt = clicks,
                    });
                    plan = .{};
                }
            }
        } else if (plan.len > 0) {
            // The widget went away mid-gesture.
            plan = .{};
        }

        const remaining = timeout_ms - elapsed;
        const until_step = plan.untilNext(elapsed);
        const tick_ms = @max(1, @min(remaining, 100, until_step));
        const tick = try runner.tickForFrame(frame_id, tick_ms, .{ .until = .done });
        if (tick == .done) {
            lp.io.sleep(.fromMilliseconds(@min(20, until_step)), .awake) catch {};
        }
    }
}

/// One mouse message of the click, due `at` ms into the solve, at (`x`,
/// `y`) in the top-level viewport.
const Step = struct {
    at: u32,
    kind: enum { move, press, release },
    x: f64,
    y: f64,
};

const Plan = struct {
    steps: [40]Step = undefined,
    len: usize = 0,
    next: usize = 0,
    /// Where it presses, in the top-level viewport.
    x: f64 = 0,
    y: f64 = 0,
    reaction_ms: u32 = 0,
    /// The point doesn't reach the checkbox: click it directly.
    direct: bool = false,

    fn add(self: *Plan, step: Step) void {
        if (self.len == self.steps.len) return;
        self.steps[self.len] = step;
        self.len += 1;
    }

    fn done(self: *const Plan) bool {
        return self.len > 0 and self.next == self.len;
    }

    fn untilNext(self: *const Plan, elapsed: u32) u32 {
        if (self.next >= self.len) return 100;
        return self.steps[self.next].at -| elapsed;
    }

    /// Sends the messages now due.
    fn run(self: *Plan, top: *Frame, widget: Widget, elapsed: u32) void {
        while (self.next < self.len and self.steps[self.next].at <= elapsed) : (self.next += 1) {
            const step = self.steps[self.next];
            if (self.direct) {
                if (step.kind != .release) continue;
                user_input.triggerClickAt(widget.frame, widget.el, step.x, step.y, .{}) catch |err| {
                    log.warn(.app, "turnstile click failed", .{ .err = err });
                };
                continue;
            }
            const result = switch (step.kind) {
                .move => user_input.triggerMouseMove(top, step.x, step.y, .{}),
                .press => user_input.triggerMousePress(top, step.x, step.y, user_input.mouse_button.main, 1, .{}),
                .release => user_input.triggerMouseRelease(top, step.x, step.y, user_input.mouse_button.main, 1, .{}),
            };
            result catch |err| log.warn(.app, "turnstile mouse failed", .{ .err = err, .kind = @tagName(step.kind) });
        }
    }
};

/// The click on `widget`'s checkbox, starting `elapsed` ms into the solve.
fn planClick(top: *Frame, widget: Widget, elapsed: u32, pace: Pace, random: std.Random) Plan {
    var plan: Plan = .{};
    const box = widget.el.boundingClientRectValues(widget.frame);
    // The visible box is the label's first 24px; the input covers the label.
    const side = @min(box.width, box.height, 24);
    const inset = side / 4;
    const local_x = box.x + inset + random.float(f64) * (side - 2 * inset);
    const local_y = box.y + inset + random.float(f64) * (side - 2 * inset);
    const target = user_input.pointInFrame(widget.frame, top, local_x, local_y);
    const x = @round(target.x);
    const y = @round(target.y);
    plan.x = x;
    plan.y = y;

    // Whether that point reaches the checkbox, as the press would hit-test.
    const back = user_input.pointInFrame(top, widget.frame, x, y);
    const hit = widget.frame.document.hitTest(back.x, back.y, widget.frame) catch null;
    plan.direct = side < 4 or hit != widget.el;

    if (pace == .instant) {
        plan.add(.{ .at = elapsed, .kind = .move, .x = x, .y = y });
        plan.add(.{ .at = elapsed, .kind = .press, .x = x, .y = y });
        plan.add(.{ .at = elapsed, .kind = .release, .x = if (plan.direct) back.x else x, .y = if (plan.direct) back.y else y });
        return plan;
    }

    // A person notices the box, then brings the pointer over from somewhere
    // below it, slowing down on the way in.
    plan.reaction_ms = 900 + random.uintLessThan(u32, 900);
    const viewport = top.page.getViewport();
    const vw: f64 = @floatFromInt(viewport.width);
    const vh: f64 = @floatFromInt(viewport.height);
    const angle = std.math.pi * (0.15 + random.float(f64) * 0.7);
    const dist = 180 + random.float(f64) * 220;
    const sx = std.math.clamp(@round(x - @cos(angle) * dist), 0, vw - 1);
    const sy = std.math.clamp(@round(y + @sin(angle) * dist), 0, vh - 1);
    const bend = (random.float(f64) - 0.5) * 0.3 * dist;
    const moves: u32 = 18 + random.uintLessThan(u32, 10);
    var at = elapsed + plan.reaction_ms;
    var last_x = sx;
    var last_y = sy;
    plan.add(.{ .at = at, .kind = .move, .x = sx, .y = sy });
    for (1..moves + 1) |i| {
        const t = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(moves));
        const e = 1 - std.math.pow(f64, 1 - t, 3);
        const nx = -(y - sy) / @max(dist, 1);
        const ny = (x - sx) / @max(dist, 1);
        const curve = @sin(std.math.pi * t) * bend;
        const px = @round(sx + (x - sx) * e + nx * curve);
        const py = @round(sy + (y - sy) * e + ny * curve);
        at += 14 + random.uintLessThan(u32, 6);
        if (px == last_x and py == last_y) continue;
        last_x = px;
        last_y = py;
        plan.add(.{ .at = at, .kind = .move, .x = if (i == moves) x else px, .y = if (i == moves) y else py });
    }
    if (last_x != x or last_y != y) plan.add(.{ .at = at, .kind = .move, .x = x, .y = y });
    at += 90 + random.uintLessThan(u32, 140);
    plan.add(.{ .at = at, .kind = .press, .x = x, .y = y });
    at += 70 + random.uintLessThan(u32, 70);
    plan.add(.{ .at = at, .kind = .release, .x = if (plan.direct) back.x else x, .y = if (plan.direct) back.y else y });
    return plan;
}

/// Whether the frame's navigation has its response: the headers of a network
/// load, or the whole document of a synthetic one (about:blank, blob:), which
/// never gets an HTTP status.
fn responseKnown(frame: *const Frame) bool {
    if (frame._http_status != null) return true;
    return switch (frame._load_state) {
        .load, .complete => true,
        .waiting, .parsing => false,
    };
}

const Widget = struct {
    /// The Turnstile iframe's frame.
    frame: *Frame,
    /// The "Verify you are human" checkbox in the widget document.
    el: *Element,
    iframeRect: @import("webapi/DOMRect.zig").Data,
};

/// Locate the Turnstile widget iframe under `root` and its checkbox.
fn findCheckbox(root: *Frame) ?Widget {
    for (root.child_frames.items) |child| {
        if (std.mem.find(u8, child.url, "challenges.cloudflare.com") == null) continue;
        if (std.mem.find(u8, child.url, "turnstile") == null) continue;

        const iframe_el = if (child.iframe) |iframe| iframe.asElement() else continue;
        const rect = iframe_el.boundingClientRectValues(root);

        var tw = TreeWalker.FlatExcludeSelf.Elements.init(child.document.asNode(), .{ .frame = child });
        while (tw.next()) |el| {
            const input = el.is(Element.Html.Input) orelse continue;
            if (input._input_type == .checkbox) {
                return .{ .frame = child, .el = el, .iframeRect = rect };
            }
        }
    }
    return null;
}

/// -Dapi_trace: the widget document as it stands when clicked, shadow trees
/// included, and every element's client rect, to rebuild it outside Cloudflare.
fn traceWidget(widget: Widget) void {
    const child = widget.frame;
    var buf: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer buf.deinit();
    dump.deep(child.document.asNode(), .{ .shadow = .complete }, &buf.writer, child) catch {};
    std.debug.print("API-DOM {s} <<<\n{s}\n>>>\n", .{ child.url, buf.written() });

    const r = widget.iframeRect;
    std.debug.print("API-RECT iframe {d} {d} {d} {d}\n", .{ r.x, r.y, r.width, r.height });
    var tw = TreeWalker.FlatExcludeSelf.Elements.init(child.document.asNode(), .{ .frame = child });
    while (tw.next()) |el| {
        const b = el.boundingClientRectValues(child);
        std.debug.print("API-RECT {s}#{s}.{s} {d} {d} {d} {d}{s}\n", .{
            el.getTagNameLower(),
            el.getId() orelse "",
            el.getClassName() orelse "",
            b.x,
            b.y,
            b.width,
            b.height,
            if (el == widget.el) " <- checkbox" else "",
        });
    }
}

const dump = @import("dump.zig");

const testing = @import("../testing.zig");

const solve_timeout_ms = 5000;

fn expectSolve(url: [:0]const u8, expected: bool) !void {
    return expectSolvePaced(url, expected, .instant);
}

fn expectSolvePaced(url: [:0]const u8, expected: bool, pace: Pace) !void {
    const page = try testing.test_session.createPage();
    defer page.close();
    try page.navigate(url, .{});

    var runner = page.session.runner(.{});
    try runner.waitForFrame(page.frame_id, 2000, .{ .until = .load });
    try testing.expectEqual(true, page.frame().?._bot_challenge == .cloudflare);

    const timer: std.Io.Timestamp = .now(lp.io, .boot);
    try testing.expectEqual(expected, try solve(&runner, page.frame_id, solve_timeout_ms, pace));
    // Settled by the challenge's outcome, not by running out the clock.
    try testing.expectEqual(true, timer.untilNow(lp.io, .boot).toMilliseconds() < solve_timeout_ms);

    if (expected) {
        try runner.waitForFrame(page.frame_id, 2000, .{ .until = .load });
        const frame = page.frame().?;
        try testing.expectEqual(true, frame._bot_challenge == null);
        try testing.expectEqual(true, std.mem.endsWith(u8, frame.url, "/turnstile/passed.html"));
    }
}

test "Turnstile: solved once the next page is not a challenge" {
    try expectSolve("http://127.0.0.1:9582/challenge/cloudflare?then=pass", true);
}

test "Turnstile: a person's click crosses the page on its way to the widget" {
    try expectSolvePaced("http://127.0.0.1:9582/challenge/cloudflare?then=pass-moved", true, .human);
}

test "Turnstile: a reload back into the challenge is not solved" {
    // Each reload clears `_bot_challenge` when it starts, before its 403
    // lands; the solver waits for that response, then gives up after
    // max_rounds challenge documents.
    try expectSolve("http://127.0.0.1:9582/challenge/cloudflare", false);
}

test "Turnstile: a page still challenged gets the grace period, then fails" {
    const page = try testing.test_session.createPage();
    defer page.close();
    try page.navigate("http://127.0.0.1:9582/challenge/cloudflare", .{});

    var runner = page.session.runner(.{});
    try runner.waitForFrame(page.frame_id, 2000, .{ .until = .load });
    const timer: std.Io.Timestamp = .now(lp.io, .boot);
    waitOutChallenge(&runner, page.frame_id, 300);
    try testing.expectEqual(true, timer.untilNow(lp.io, .boot).toMilliseconds() >= 300);
    try testing.expectEqual(true, page.frame().?._bot_challenge == .cloudflare);
}

test "Turnstile: the grace period ends as soon as the page is not a challenge" {
    const page = try testing.test_session.createPage();
    defer page.close();
    try page.navigate("http://127.0.0.1:9582/src/browser/tests/turnstile/passed.html", .{});

    var runner = page.session.runner(.{});
    const timer: std.Io.Timestamp = .now(lp.io, .boot);
    waitOutChallenge(&runner, page.frame_id, 5000);
    try testing.expectEqual(true, timer.untilNow(lp.io, .boot).toMilliseconds() < 5000);
    try testing.expectEqual(true, page.frame().?._bot_challenge == null);
}
