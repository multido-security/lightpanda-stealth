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

//! CSS Grid, the common part: explicit and implicit tracks (px, %, fr, auto,
//! minmax, repeat with auto-fill), line-based placement and the
//! auto-placement algorithm (sparse and dense, by row or column), track
//! sizing from the items' min- and max-content contributions, and the
//! justify/align properties.

const std = @import("std");

const Box = @import("Box.zig");
const Style = @import("Style.zig");
const Engine = @import("Engine.zig");

const Allocator = std.mem.Allocator;

const Track = union(enum) {
    px: f64,
    percent: f64,
    /// `min_auto`: a plain `Nfr`, whose minimum is its items' min-content.
    fr: struct { fr: f64, min: f64, min_auto: bool = false },
    auto,
};

fn splitTop(arena: Allocator, s: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var depth: usize = 0;
    var start: ?usize = null;
    for (s, 0..) |ch, i| {
        switch (ch) {
            '(' => depth += 1,
            ')' => depth -|= 1,
            '[' => depth += 1,
            ']' => depth -|= 1,
            else => {},
        }
        const sep = ch == ' ' and depth == 0;
        if (sep) {
            if (start) |st| try out.append(arena, s[st..i]);
            start = null;
        } else if (start == null) {
            start = i;
        }
    }
    if (start) |st| try out.append(arena, s[st..]);
    return out.items;
}

fn parseTrack(t: []const u8) Track {
    if (std.mem.endsWith(u8, t, "fr")) {
        const n = std.fmt.parseFloat(f64, t[0 .. t.len - 2]) catch return .auto;
        return .{ .fr = .{ .fr = n, .min = 0, .min_auto = true } };
    }
    if (std.mem.endsWith(u8, t, "%")) {
        const n = std.fmt.parseFloat(f64, t[0 .. t.len - 1]) catch return .auto;
        return .{ .percent = n / 100 };
    }
    if (Style.parsePx(t)) |px| return .{ .px = px };
    if (std.mem.startsWith(u8, t, "minmax(") and std.mem.endsWith(u8, t, ")")) {
        const inner = t[7 .. t.len - 1];
        const comma = std.mem.indexOfScalar(u8, inner, ',') orelse return .auto;
        const lo = parseTrack(std.mem.trim(u8, inner[0..comma], " "));
        const hi = parseTrack(std.mem.trim(u8, inner[comma + 1 ..], " "));
        const lo_px: f64 = switch (lo) {
            .px => |v| v,
            else => 0,
        };
        return switch (hi) {
            .fr => |f| .{ .fr = .{ .fr = f.fr, .min = lo_px, .min_auto = lo == .auto } },
            .px => |v| .{ .px = @max(v, lo_px) },
            .percent => hi,
            .auto => if (lo_px > 0) .{ .px = lo_px } else .auto,
        };
    }
    if (std.mem.startsWith(u8, t, "fit-content(")) return .auto;
    return .auto;
}

fn trackPx(t: Track, base: f64) ?f64 {
    return switch (t) {
        .px => |v| v,
        .percent => |f| f * base,
        else => null,
    };
}

/// The tracks of a grid-template-columns/rows value for a container of
/// `size`.
fn parseTracks(arena: Allocator, value: []const u8, size: ?f64, gap: f64) ![]Track {
    var out: std.ArrayList(Track) = .empty;
    if (std.mem.eql(u8, value, "none") or value.len == 0) return out.items;
    const parts = try splitTop(arena, value);
    for (parts) |p| {
        if (p.len > 0 and p[0] == '[') continue;
        if (std.mem.startsWith(u8, p, "repeat(") and std.mem.endsWith(u8, p, ")")) {
            const inner = p[7 .. p.len - 1];
            const comma = std.mem.indexOfScalar(u8, inner, ',') orelse continue;
            const count_str = std.mem.trim(u8, inner[0..comma], " ");
            const tracks = try splitTop(arena, std.mem.trim(u8, inner[comma + 1 ..], " "));
            var parsed: std.ArrayList(Track) = .empty;
            for (tracks) |t| {
                if (t.len > 0 and t[0] == '[') continue;
                try parsed.append(arena, parseTrack(t));
            }
            if (parsed.items.len == 0) continue;
            var count: usize = 1;
            if (std.mem.eql(u8, count_str, "auto-fill") or std.mem.eql(u8, count_str, "auto-fit")) {
                // As many as fit, sized by their minimum.
                var one: f64 = 0;
                for (parsed.items) |t| one += switch (t) {
                    .px => |v| v,
                    .percent => |f| f * (size orelse 0),
                    .fr => |f| f.min,
                    .auto => 0,
                };
                if (size) |sz| if (one > 0) {
                    const per = one + gap * @as(f64, @floatFromInt(parsed.items.len));
                    count = @max(1, @as(usize, @intFromFloat(@floor((sz + gap) / per))));
                };
            } else {
                count = std.fmt.parseInt(usize, count_str, 10) catch 1;
            }
            count = @min(count, 1000);
            for (0..count) |_| try out.appendSlice(arena, parsed.items);
        } else {
            try out.append(arena, parseTrack(p));
        }
    }
    return out.items;
}

fn items(e: *Engine, box: *Box) ![]*Box {
    var out: std.ArrayList(*Box) = .empty;
    var c = box.first;
    while (c) |child| : (c = child.next) {
        if (child.out_of_flow) continue;
        try out.append(e.arena, child);
    }
    std.mem.sort(*Box, out.items, {}, struct {
        fn lt(_: void, a: *Box, b: *Box) bool {
            return a.style.order < b.style.order;
        }
    }.lt);
    return out.items;
}

/// A grid area, by track index and span.
const Area = struct { row: usize, col: usize, rows: usize, cols: usize };

/// An item's position on one axis: its first track if definite, and its span.
const AxisPos = struct { start: ?i64, span: usize };

/// grid-*-start and grid-*-end against `explicit` explicit tracks. A track
/// index below 0 is an implicit track before the explicit grid.
fn resolveAxis(lines: [2]Style.GridLine, explicit: usize) AxisPos {
    const n: i64 = @intCast(explicit);
    const index = struct {
        fn of(v: i32, count: i64) i64 {
            return if (v > 0) v - 1 else count + 1 + v;
        }
    }.of;
    return switch (lines[0]) {
        .line => |a| switch (lines[1]) {
            .line => |b| blk: {
                var x = index(a, n);
                var y = index(b, n);
                if (y < x) std.mem.swap(i64, &x, &y);
                if (y == x) y = x + 1;
                break :blk .{ .start = x, .span = @intCast(y - x) };
            },
            .span => |k| .{ .start = index(a, n), .span = k },
            .auto => .{ .start = index(a, n), .span = 1 },
        },
        .span => |k| switch (lines[1]) {
            .line => |b| .{ .start = index(b, n) - k, .span = k },
            else => .{ .start = null, .span = k },
        },
        .auto => switch (lines[1]) {
            .line => |b| .{ .start = index(b, n) - 1, .span = 1 },
            .span => |k| .{ .start = null, .span = k },
            .auto => .{ .start = null, .span = 1 },
        },
    };
}

const Grid = struct {
    list: []*Box,
    areas: []Area,
    cols: []Track,
    rows: []Track,
};

/// Cells taken, by (major, minor) track: rows and columns in a row-flow
/// grid, the other way round in a column-flow one.
const Cells = struct {
    taken: std.AutoHashMapUnmanaged(u64, void) = .empty,

    fn key(major: usize, minor: usize) u64 {
        return (@as(u64, @intCast(major)) << 32) | @as(u64, @intCast(minor));
    }

    fn free(self: *const Cells, major: usize, minor: usize, majors: usize, minors: usize) bool {
        for (major..major + majors) |a| {
            for (minor..minor + minors) |b| {
                if (self.taken.contains(key(a, b))) return false;
            }
        }
        return true;
    }

    fn take(self: *Cells, arena: Allocator, major: usize, minor: usize, majors: usize, minors: usize) !void {
        for (major..major + majors) |a| {
            for (minor..minor + minors) |b| try self.taken.put(arena, key(a, b), {});
        }
    }
};

/// Places the items and builds the track lists: the explicit tracks, and
/// implicit ones (grid-auto-columns/rows) before and after them.
fn build(e: *Engine, box: *Box, content_w: ?f64, own_h: ?f64, col_gap: f64, row_gap: f64) !Grid {
    const s = box.style;
    const arena = e.arena;
    const list = try items(e, box);
    const explicit_cols = try parseTracks(arena, s.grid_columns, content_w, col_gap);
    const explicit_rows = try parseTracks(arena, s.grid_rows, own_h, row_gap);
    const by_column = s.grid_auto_flow_column;
    const dense = s.grid_auto_flow_dense;
    // Minor: the axis the cursor moves along.
    const explicit_minor = if (by_column) explicit_rows.len else explicit_cols.len;
    const explicit_major = if (by_column) explicit_cols.len else explicit_rows.len;

    const minor_pos = try arena.alloc(AxisPos, list.len);
    const major_pos = try arena.alloc(AxisPos, list.len);
    var minor_low: i64 = 0;
    var major_low: i64 = 0;
    for (list, 0..) |item, i| {
        const cols = resolveAxis(item.style.grid_column, explicit_cols.len);
        const rows = resolveAxis(item.style.grid_row, explicit_rows.len);
        minor_pos[i] = if (by_column) rows else cols;
        major_pos[i] = if (by_column) cols else rows;
        if (minor_pos[i].start) |v| minor_low = @min(minor_low, v);
        if (major_pos[i].start) |v| major_low = @min(major_low, v);
    }
    // Implicit tracks before the explicit grid shift every index.
    const minor_off: usize = @intCast(-minor_low);
    const major_off: usize = @intCast(-major_low);

    const major_at = try arena.alloc(usize, list.len);
    const minor_at = try arena.alloc(usize, list.len);
    const placed = try arena.alloc(bool, list.len);
    @memset(placed, false);
    var cells: Cells = .{};

    // 1. Items with both positions definite.
    for (list, 0..) |_, i| {
        const a = major_pos[i].start orelse continue;
        const b = minor_pos[i].start orelse continue;
        major_at[i] = @intCast(a + @as(i64, @intCast(major_off)));
        minor_at[i] = @intCast(b + @as(i64, @intCast(minor_off)));
        try cells.take(arena, major_at[i], minor_at[i], major_pos[i].span, minor_pos[i].span);
        placed[i] = true;
    }
    // 2. Items locked to a major track: the first free minor position, past
    // what this step put in that track before unless dense.
    var lane_cursor: std.AutoHashMapUnmanaged(usize, usize) = .empty;
    for (list, 0..) |_, i| {
        if (placed[i]) continue;
        const a = major_pos[i].start orelse continue;
        const major: usize = @intCast(a + @as(i64, @intCast(major_off)));
        var minor: usize = if (dense) 0 else lane_cursor.get(major) orelse 0;
        while (!cells.free(major, minor, major_pos[i].span, minor_pos[i].span)) minor += 1;
        major_at[i] = major;
        minor_at[i] = minor;
        try cells.take(arena, major, minor, major_pos[i].span, minor_pos[i].span);
        try lane_cursor.put(arena, major, minor + minor_pos[i].span);
        placed[i] = true;
    }
    // 3. The minor track count.
    var minors = explicit_minor + minor_off;
    for (list, 0..) |_, i| {
        if (placed[i]) {
            minors = @max(minors, minor_at[i] + minor_pos[i].span);
        } else if (minor_pos[i].start) |b| {
            minors = @max(minors, @as(usize, @intCast(b + @as(i64, @intCast(minor_off)))) + minor_pos[i].span);
        } else {
            minors = @max(minors, minor_pos[i].span);
        }
    }
    // 4. The rest, with the auto-placement cursor.
    var cur_major: usize = 0;
    var cur_minor: usize = 0;
    for (list, 0..) |_, i| {
        if (placed[i]) continue;
        const majors_span = major_pos[i].span;
        const minors_span = minor_pos[i].span;
        if (minor_pos[i].start) |b| {
            const minor: usize = @intCast(b + @as(i64, @intCast(minor_off)));
            if (dense) {
                cur_major = 0;
            } else if (minor < cur_minor) {
                cur_major += 1;
            }
            cur_minor = minor;
            while (!cells.free(cur_major, minor, majors_span, minors_span)) cur_major += 1;
            major_at[i] = cur_major;
            minor_at[i] = minor;
        } else {
            if (dense) {
                cur_major = 0;
                cur_minor = 0;
            }
            while (true) : ({
                cur_major += 1;
                cur_minor = 0;
            }) {
                while (cur_minor + minors_span <= minors) : (cur_minor += 1) {
                    if (cells.free(cur_major, cur_minor, majors_span, minors_span)) break;
                } else continue;
                break;
            }
            major_at[i] = cur_major;
            minor_at[i] = cur_minor;
        }
        try cells.take(arena, major_at[i], minor_at[i], majors_span, minors_span);
    }

    var majors = explicit_major + major_off;
    const areas = try arena.alloc(Area, list.len);
    for (list, 0..) |_, i| {
        majors = @max(majors, major_at[i] + major_pos[i].span);
        areas[i] = if (by_column)
            .{ .row = minor_at[i], .col = major_at[i], .rows = minor_pos[i].span, .cols = major_pos[i].span }
        else
            .{ .row = major_at[i], .col = minor_at[i], .rows = major_pos[i].span, .cols = minor_pos[i].span };
    }
    const n_cols = if (by_column) majors else minors;
    const n_rows = if (by_column) minors else majors;
    const col_off = if (by_column) major_off else minor_off;
    const row_off = if (by_column) minor_off else major_off;
    return .{
        .list = list,
        .areas = areas,
        .cols = try trackList(arena, explicit_cols, try parseTracks(arena, s.grid_auto_columns, content_w, col_gap), col_off, n_cols),
        .rows = try trackList(arena, explicit_rows, try parseTracks(arena, s.grid_auto_rows, own_h, row_gap), row_off, n_rows),
    };
}

/// `count` tracks: `offset` implicit ones, the explicit ones, then implicit
/// ones again, the implicit ones cycling through `auto_tracks`.
fn trackList(arena: Allocator, explicit: []const Track, auto_tracks: []const Track, offset: usize, count: usize) ![]Track {
    const out = try arena.alloc(Track, @max(count, offset + explicit.len));
    for (out, 0..) |*t, i| {
        if (i >= offset and i - offset < explicit.len) {
            t.* = explicit[i - offset];
        } else if (auto_tracks.len == 0) {
            t.* = .auto;
        } else if (i < offset) {
            // Before the explicit grid the pattern runs backwards.
            const back = offset - 1 - i;
            t.* = auto_tracks[auto_tracks.len - 1 - back % auto_tracks.len];
        } else {
            t.* = auto_tracks[(i - offset - explicit.len) % auto_tracks.len];
        }
    }
    return out;
}

const Mode = enum { min_content, max_content, layout };

/// Track sizes on one axis from the items' contributions (`lo`, `hi`: the
/// min- and max-content ones), for `avail` when definite: fixed tracks
/// first, intrinsic ones from their single-track items then the spanning
/// ones, free space up to their max-content, then fr tracks, then auto ones
/// stretched.
fn sizeTracks(
    arena: Allocator,
    tracks: []const Track,
    spans: []const [2]usize,
    lo: []const f64,
    hi: []const f64,
    avail: ?f64,
    gap: f64,
    mode: Mode,
    stretch: bool,
) ![]f64 {
    const n = tracks.len;
    const base = try arena.alloc(f64, n);
    const limit = try arena.alloc(f64, n);
    for (tracks, 0..) |t, k| {
        const px: ?f64 = switch (t) {
            .px => |v| v,
            .percent => |f| if (avail) |a| f * a else null,
            else => null,
        };
        base[k] = px orelse switch (t) {
            .fr => |f| f.min,
            else => 0,
        };
        limit[k] = px orelse 0;
    }
    const intrinsicTrack = struct {
        fn is(t: Track, a: ?f64) bool {
            return switch (t) {
                .auto => true,
                .percent => a == null,
                .fr => |f| f.min_auto,
                .px => false,
            };
        }
    }.is;
    // Single-track items.
    for (spans, 0..) |sp, i| {
        if (sp[1] != 1) continue;
        const k = sp[0];
        if (!intrinsicTrack(tracks[k], avail)) continue;
        base[k] = @max(base[k], lo[i]);
        if (tracks[k] != .fr) limit[k] = @max(limit[k], hi[i]);
    }
    for (0..n) |k| limit[k] = @max(limit[k], base[k]);
    // Spanning items not crossing an fr track: what they need beyond the
    // tracks they span goes equally to the intrinsic ones among them.
    for (spans, 0..) |sp, i| {
        if (sp[1] < 2) continue;
        const first = sp[0];
        const end = sp[0] + sp[1];
        var grows: usize = 0;
        var crosses_fr = false;
        var have_lo: f64 = gap * @as(f64, @floatFromInt(sp[1] - 1));
        var have_hi = have_lo;
        for (first..end) |k| {
            if (tracks[k] == .fr) crosses_fr = true;
            if (intrinsicTrack(tracks[k], avail)) grows += 1;
            have_lo += base[k];
            have_hi += limit[k];
        }
        if (crosses_fr or grows == 0) continue;
        const add_lo = @max(0, lo[i] - have_lo) / @as(f64, @floatFromInt(grows));
        const add_hi = @max(0, hi[i] - have_hi) / @as(f64, @floatFromInt(grows));
        for (first..end) |k| if (intrinsicTrack(tracks[k], avail)) {
            base[k] += add_lo;
            limit[k] = @max(limit[k] + add_hi, base[k]);
        };
    }

    const sizes = try arena.alloc(f64, n);
    const gaps = gap * @as(f64, @floatFromInt(n -| 1));
    var fr_total: f64 = 0;
    for (tracks) |t| if (t == .fr) {
        fr_total += t.fr.fr;
    };
    switch (mode) {
        .min_content => @memcpy(sizes, base),
        .max_content => @memcpy(sizes, limit),
        .layout => {
            @memcpy(sizes, base);
            if (avail) |a| {
                // Up to max-content, equally, while there is room.
                var free = a - gaps;
                for (sizes) |v| free -= v;
                while (free > 0.0001) {
                    var growing: usize = 0;
                    for (tracks, 0..) |t, k| if (t != .fr and sizes[k] < limit[k]) {
                        growing += 1;
                    };
                    if (growing == 0) break;
                    const share = free / @as(f64, @floatFromInt(growing));
                    for (tracks, 0..) |t, k| if (t != .fr and sizes[k] < limit[k]) {
                        const add = @min(share, limit[k] - sizes[k]);
                        sizes[k] += add;
                        free -= add;
                    };
                }
            } else {
                for (tracks, 0..) |t, k| if (t != .fr) {
                    sizes[k] = limit[k];
                };
            }
        },
    }
    if (fr_total > 0) {
        // The fr size: from the free space when definite, else from the fr
        // tracks' own items; a track whose minimum is more drops out.
        var fr_size: f64 = 0;
        if (mode == .layout and avail != null) {
            const flexible = try arena.alloc(bool, n);
            for (tracks, 0..) |t, k| flexible[k] = t == .fr;
            while (true) {
                var left = avail.? - gaps;
                var frs: f64 = 0;
                for (tracks, 0..) |t, k| {
                    if (flexible[k]) frs += t.fr.fr else left -= sizes[k];
                }
                fr_size = if (frs > 0) @max(0, left) / @max(frs, 1) else 0;
                var changed = false;
                for (tracks, 0..) |t, k| if (flexible[k] and base[k] > fr_size * t.fr.fr) {
                    flexible[k] = false;
                    sizes[k] = base[k];
                    changed = true;
                };
                if (!changed) break;
            }
            for (tracks, 0..) |t, k| if (flexible[k]) {
                sizes[k] = fr_size * t.fr.fr;
            };
        } else if (mode != .min_content) {
            for (spans, 0..) |sp, i| {
                if (sp[1] != 1 or tracks[sp[0]] != .fr) continue;
                fr_size = @max(fr_size, hi[i] / @max(tracks[sp[0]].fr.fr, 1));
            }
            for (tracks, 0..) |t, k| if (t == .fr) {
                fr_size = @max(fr_size, base[k] / @max(t.fr.fr, 1));
            };
            for (tracks, 0..) |t, k| if (t == .fr) {
                sizes[k] = @max(base[k], fr_size * t.fr.fr);
            };
        }
    } else if (mode == .layout and stretch) {
        if (avail) |a| {
            var free = a - gaps;
            for (sizes) |v| free -= v;
            var autos: usize = 0;
            for (tracks) |t| if (t == .auto) {
                autos += 1;
            };
            if (free > 0 and autos > 0) {
                const add = free / @as(f64, @floatFromInt(autos));
                for (tracks, 0..) |t, k| if (t == .auto) {
                    sizes[k] += add;
                };
            }
        }
    }
    return sizes;
}

fn columnSpans(arena: Allocator, g: Grid) ![][2]usize {
    const out = try arena.alloc([2]usize, g.areas.len);
    for (g.areas, 0..) |a, i| out[i] = .{ a.col, a.cols };
    return out;
}

fn columnContributions(e: *Engine, g: Grid, cb_w: ?f64) !struct { []f64, []f64 } {
    const lo = try e.arena.alloc(f64, g.list.len);
    const hi = try e.arena.alloc(f64, g.list.len);
    for (g.list, 0..) |item, i| {
        const r = try e.outerIntrinsic(item, cb_w);
        lo[i] = r[0];
        hi[i] = r[1];
    }
    return .{ lo, hi };
}

pub fn intrinsic(e: *Engine, box: *Box) ![2]f64 {
    const gap = box.style.column_gap;
    const g = try build(e, box, null, null, gap, box.style.row_gap);
    const spans = try columnSpans(e.arena, g);
    const lo, const hi = try columnContributions(e, g, null);
    const gaps = gap * @as(f64, @floatFromInt(g.cols.len -| 1));
    var r: [2]f64 = .{ gaps, gaps };
    for (try sizeTracks(e.arena, g.cols, spans, lo, hi, null, gap, .min_content, false)) |v| r[0] += v;
    for (try sizeTracks(e.arena, g.cols, spans, lo, hi, null, gap, .max_content, false)) |v| r[1] += v;
    return r;
}

/// Where each track starts, with content-distribution (justify-content or
/// align-content) over `free` space.
fn trackStarts(arena: Allocator, sizes: []const f64, gap: f64, free: f64, how: Style.Justify) ![]f64 {
    const n = sizes.len;
    const out = try arena.alloc(f64, n + 1);
    var lead: f64 = 0;
    var between: f64 = 0;
    if (free > 0 and n > 0) switch (how) {
        .start => {},
        .end => lead = free,
        .center => lead = free / 2,
        .space_between => between = if (n > 1) free / @as(f64, @floatFromInt(n - 1)) else 0,
        .space_around => {
            between = free / @as(f64, @floatFromInt(n));
            lead = between / 2;
        },
        .space_evenly => {
            between = free / @as(f64, @floatFromInt(n + 1));
            lead = between;
        },
    };
    out[0] = lead;
    for (sizes, 0..) |v, k| out[k + 1] = out[k] + v + gap + between;
    return out;
}

/// An area's size on one axis: its tracks and the gutters between them,
/// distributed space included.
fn spanSize(sizes: []const f64, starts: []const f64, first: usize, count: usize) f64 {
    if (count == 0) return 0;
    return starts[first + count - 1] + sizes[first + count - 1] - starts[first];
}

pub fn layout(e: *Engine, box: *Box, content_w: f64, own_h: ?f64) !f64 {
    const s = box.style;
    const col_gap = if (s.column_gap_percent) |f| f * content_w else s.column_gap;
    const row_gap = if (s.row_gap_percent) |f| f * (own_h orelse 0) else s.row_gap;
    const ox = box.border[Style.left] + box.padding[Style.left];
    const oy = box.border[Style.top] + box.padding[Style.top];

    var c = box.first;
    while (c) |child| : (c = child.next) {
        child.origin = box;
        if (child.out_of_flow) {
            child.static_origin = box;
            child.static_x = ox;
            child.static_y = oy;
        }
    }

    const g = try build(e, box, content_w, own_h, col_gap, row_gap);
    const arena = e.arena;

    // Columns.
    const col_spans = try columnSpans(arena, g);
    const lo, const hi = try columnContributions(e, g, content_w);
    const widths = try sizeTracks(arena, g.cols, col_spans, lo, hi, content_w, col_gap, .layout, s.justify_content_stretch);
    var col_free = content_w - col_gap * @as(f64, @floatFromInt(g.cols.len -| 1));
    for (widths) |v| col_free -= v;
    const xs = try trackStarts(arena, widths, col_gap, col_free, s.justify_content);

    // Each item laid out at its area's width, for its height.
    const area_w = try arena.alloc(f64, g.list.len);
    const stretch_w = try arena.alloc(bool, g.list.len);
    const heights = try arena.alloc(f64, g.list.len);
    for (g.list, g.areas, 0..) |item, a, i| {
        area_w[i] = spanSize(widths, xs, a.col, a.cols);
        const js = if (item.style.justify_self == .auto) s.justify_items else item.style.justify_self;
        stretch_w[i] = js == .stretch and item.style.width == .auto and item.style.margin[Style.left] != .auto and item.style.margin[Style.right] != .auto;
        Engine.edges(item, area_w[i]);
        const bw = if (stretch_w[i]) @max(0, area_w[i] - item.margin[Style.left] - item.margin[Style.right]) else null;
        _ = try e.layoutBlockBox(item, area_w[i], null, null, .{ .width = bw, .shrink = bw == null and Engine.specifiedWidth(item, area_w[i]) == null });
        heights[i] = item.h + item.margin[Style.top] + item.margin[Style.bottom];
    }

    // Rows, from those heights.
    const row_spans = try arena.alloc([2]usize, g.list.len);
    for (g.areas, 0..) |a, i| row_spans[i] = .{ a.row, a.rows };
    const row_sizes = try sizeTracks(arena, g.rows, row_spans, heights, heights, own_h, row_gap, .layout, s.align_content_stretch);
    var row_free = (own_h orelse 0) - row_gap * @as(f64, @floatFromInt(g.rows.len -| 1));
    for (row_sizes) |v| row_free -= v;
    const ys = try trackStarts(arena, row_sizes, row_gap, if (own_h != null) row_free else 0, s.align_content);

    for (g.list, g.areas, 0..) |item, a, i| {
        const aw = area_w[i];
        const ah = spanSize(row_sizes, ys, a.row, a.rows);
        const al = if (item.style.align_self == .auto) s.align_items else item.style.align_self;
        const outer_h = item.h + item.margin[Style.top] + item.margin[Style.bottom];
        var dy: f64 = 0;
        if (al == .stretch and item.style.height == .auto and item.style.margin[Style.top] != .auto and item.style.margin[Style.bottom] != .auto) {
            if (@abs(outer_h - ah) > 0.001) {
                const bw = item.w;
                _ = try e.layoutBlockBox(item, aw, ah, null, .{ .width = bw, .height = @max(0, ah - item.margin[Style.top] - item.margin[Style.bottom]) });
            }
        } else if (item.style.margin[Style.top] == .auto and item.style.margin[Style.bottom] == .auto) {
            dy = (ah - outer_h) / 2;
        } else switch (al) {
            .center => dy = (ah - outer_h) / 2,
            .end => dy = ah - outer_h,
            else => {},
        }
        const outer_w = item.w + item.margin[Style.left] + item.margin[Style.right];
        var dx: f64 = 0;
        if (!stretch_w[i]) {
            const js = if (item.style.justify_self == .auto) s.justify_items else item.style.justify_self;
            if (item.style.margin[Style.left] == .auto and item.style.margin[Style.right] == .auto) {
                dx = (aw - outer_w) / 2;
            } else if (item.style.margin[Style.left] == .auto) {
                dx = aw - outer_w;
            } else switch (js) {
                .center => dx = (aw - outer_w) / 2,
                .end => dx = aw - outer_w,
                else => {},
            }
        }
        item.x = ox + xs[a.col] + dx + item.margin[Style.left];
        item.y = oy + ys[a.row] + dy + item.margin[Style.top];
    }

    var h: f64 = 0;
    if (row_sizes.len > 0) h = ys[row_sizes.len - 1] + row_sizes[row_sizes.len - 1];
    return own_h orelse @max(0, h);
}
