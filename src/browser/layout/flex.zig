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

//! CSS Flexible Box Layout: lines, resolving flexible lengths with min/max
//! freezing, stretch, justify-content, align-items and align-content.

const std = @import("std");

const Box = @import("Box.zig");
const Style = @import("Style.zig");
const Engine = @import("Engine.zig");

const Item = struct {
    box: *Box,
    base: f64 = 0,
    hyp: f64 = 0,
    min: f64 = 0,
    max: f64 = std.math.inf(f64),
    target: f64 = 0,
    frozen: bool = false,
    /// Margins, border and padding on the main axis.
    main_extra: f64 = 0,
    cross: f64 = 0,
    baseline: f64 = 0,
    main_pos: f64 = 0,
    cross_pos: f64 = 0,
};

const Line = struct { start: usize, end: usize, cross: f64 = 0, pos: f64 = 0, baseline: f64 = 0 };

fn gaps(box: *const Box, content_w: f64) [2]f64 {
    const s = box.style;
    const row = if (s.row_gap_percent) |f| f * content_w else s.row_gap;
    const col = if (s.column_gap_percent) |f| f * content_w else s.column_gap;
    return .{ row, col };
}

pub fn intrinsic(e: *Engine, box: *Box) ![2]f64 {
    const s = box.style;
    const g = gaps(box, 0);
    var r: [2]f64 = .{ 0, 0 };
    var n: usize = 0;
    var c = box.first;
    while (c) |child| : (c = child.next) {
        if (child.out_of_flow) continue;
        const cr = try e.outerIntrinsic(child, null);
        if (s.flex_direction.isRow()) {
            r[1] += cr[1];
            if (s.flex_wrap == .nowrap) r[0] += cr[0] else r[0] = @max(r[0], cr[0]);
        } else {
            r[0] = @max(r[0], cr[0]);
            r[1] = @max(r[1], cr[1]);
        }
        n += 1;
    }
    if (s.flex_direction.isRow() and n > 1) {
        const total_gap = g[1] * @as(f64, @floatFromInt(n - 1));
        r[1] += total_gap;
        if (s.flex_wrap == .nowrap) r[0] += total_gap;
    }
    return r;
}

fn alignOf(container: *const Style, item: *const Style) Style.Align {
    return if (item.align_self == .auto) container.align_items else item.align_self;
}

/// Lays the items out; returns the content height.
pub fn layout(e: *Engine, box: *Box, content_w: f64, own_h_: ?f64, stretch_h: ?f64) !f64 {
    const s = box.style;
    const row = s.flex_direction.isRow();
    const own_h: ?f64 = own_h_ orelse if (stretch_h) |sh| @max(0, sh - box.verticalEdges()) else null;
    const g = gaps(box, content_w);
    const gap_main = if (row) g[1] else g[0];
    const gap_cross = if (row) g[0] else g[1];
    const ox = box.border[Style.left] + box.padding[Style.left];
    const oy = box.border[Style.top] + box.padding[Style.top];

    var items: std.ArrayList(Item) = .empty;
    var c = box.first;
    while (c) |child| : (c = child.next) {
        child.origin = box;
        if (child.out_of_flow) {
            child.static_origin = box;
            child.static_x = ox;
            child.static_y = oy;
            continue;
        }
        try items.append(e.arena, .{ .box = child });
    }
    std.mem.sort(Item, items.items, {}, struct {
        fn lt(_: void, a: Item, b: Item) bool {
            return a.box.style.order < b.box.style.order;
        }
    }.lt);

    const main_size: ?f64 = if (row) content_w else own_h;

    // Base and hypothetical main sizes.
    for (items.items) |*it| {
        const b = it.box;
        Engine.edges(b, content_w);
        const bs = b.style;
        it.main_extra = if (row)
            b.horizontalEdges() + b.margin[Style.left] + b.margin[Style.right]
        else
            b.verticalEdges() + b.margin[Style.top] + b.margin[Style.bottom];

        const basis_base: ?f64 = if (row) content_w else own_h;
        var base: ?f64 = null;
        switch (bs.flex_basis) {
            .px, .percent, .calc => if (bs.flex_basis.resolve(basis_base)) |v| {
                const e_ = if (row) b.horizontalEdges() else b.verticalEdges();
                base = if (bs.border_box) @max(0, v - e_) else @max(0, v);
            },
            else => {},
        }
        if (base == null and bs.flex_basis != .max_content and bs.flex_basis != .min_content) {
            base = if (row) Engine.specifiedWidth(b, content_w) else Engine.specifiedHeight(b, own_h);
        }
        const content_main = try contentMain(e, b, row, content_w, own_h, s);
        if (base == null) base = content_main;
        it.base = base.?;

        // The automatic minimum: no smaller than its content, unless it
        // scrolls.
        const min_prop = if (row) bs.min_width else bs.min_height;
        if (min_prop == .auto) {
            const scrolls = if (row) bs.overflow_x != .visible else bs.overflow_y != .visible;
            if (!scrolls) {
                // Its content's min-content size, capped by its own size.
                var auto_min = if (row) (try e.contentSizes(b))[0] else content_main;
                const spec = if (row) Engine.specifiedWidth(b, content_w) else Engine.specifiedHeight(b, own_h);
                if (spec) |sp| auto_min = @min(auto_min, sp);
                // Never past the max size.
                const mx = if (row) Engine.clampWidth(b, std.math.inf(f64), content_w) else Engine.clampHeight(b, std.math.inf(f64), own_h);
                it.min = @min(auto_min, mx);
            }
        } else {
            it.min = if (row) Engine.clampWidth(b, 0, content_w) else Engine.clampHeight(b, 0, own_h);
        }
        const mx = if (row) Engine.clampWidth(b, std.math.inf(f64), content_w) else Engine.clampHeight(b, std.math.inf(f64), own_h);
        it.max = @max(mx, it.min);
        it.hyp = std.math.clamp(it.base, it.min, it.max);
    }

    // Lines.
    var lines: std.ArrayList(Line) = .empty;
    {
        var start: usize = 0;
        var used: f64 = 0;
        for (items.items, 0..) |it, i| {
            const outer = it.hyp + it.main_extra;
            if (s.flex_wrap != .nowrap and main_size != null and i > start and used + gap_main + outer > main_size.? + 0.01) {
                try lines.append(e.arena, .{ .start = start, .end = i });
                start = i;
                used = 0;
            }
            used += (if (i > start) gap_main else 0) + outer;
        }
        try lines.append(e.arena, .{ .start = start, .end = items.items.len });
    }

    // Flexible lengths, then each item's cross size.
    for (lines.items) |*line| {
        const li = items.items[line.start..line.end];
        resolveFlexible(li, main_size, gap_main);
        for (li) |*it| {
            try layoutItem(e, it, row, content_w, own_h, null);
            it.cross = crossOuter(it, row);
        }
    }

    // Line cross sizes.
    const cross_def: ?f64 = if (row) own_h else content_w;
    for (lines.items) |*line| {
        var max_cross: f64 = 0;
        var max_above: f64 = 0;
        var max_below: f64 = 0;
        for (items.items[line.start..line.end]) |*it| {
            if (row and alignOf(s, it.box.style) == .baseline) {
                const above = it.box.margin[Style.top] + (it.box.first_baseline orelse it.box.h);
                it.baseline = above;
                max_above = @max(max_above, above);
                max_below = @max(max_below, it.cross - above);
            }
            max_cross = @max(max_cross, it.cross);
        }
        line.baseline = max_above;
        line.cross = @max(max_cross, max_above + max_below);
    }
    if (lines.items.len == 1 and cross_def != null) lines.items[0].cross = cross_def.?;

    // align-content: free cross space between the lines.
    var cross_total: f64 = 0;
    for (lines.items, 0..) |l, i| cross_total += l.cross + if (i > 0) gap_cross else 0;
    if (cross_def) |cd| if (lines.items.len > 1) {
        const free = cd - cross_total;
        if (free > 0 and s.align_content_stretch and s.flex_wrap != .nowrap) {
            const add = free / @as(f64, @floatFromInt(lines.items.len));
            for (lines.items) |*l| l.cross += add;
            cross_total = cd;
        }
    };
    {
        var pos: f64 = 0;
        var between: f64 = gap_cross;
        if (cross_def) |cd| {
            const free = cd - cross_total;
            const n: f64 = @floatFromInt(lines.items.len);
            if (lines.items.len > 1 or !s.align_content_stretch) switch (s.align_content) {
                .start => {},
                .end => pos = free,
                .center => pos = free / 2,
                .space_between => if (lines.items.len > 1 and free > 0) {
                    between += free / (n - 1);
                },
                .space_around => if (free > 0) {
                    pos = free / n / 2;
                    between += free / n;
                },
                .space_evenly => if (free > 0) {
                    pos = free / (n + 1);
                    between += free / (n + 1);
                },
            };
        }
        if (s.flex_wrap == .wrap_reverse) std.mem.reverse(Line, lines.items);
        for (lines.items) |*l| {
            l.pos = pos;
            pos += l.cross + between;
        }
    }

    // Stretch, then place along both axes.
    for (lines.items) |line| {
        const li = items.items[line.start..line.end];
        for (li) |*it| {
            const b = it.box;
            const al = alignOf(s, b.style);
            const auto_cross = if (row) b.style.height == .auto else b.style.width == .auto;
            const cross_margin_auto = if (row)
                b.style.margin[Style.top] == .auto or b.style.margin[Style.bottom] == .auto
            else
                b.style.margin[Style.left] == .auto or b.style.margin[Style.right] == .auto;
            if (al == .stretch and auto_cross and !cross_margin_auto) {
                const margins = if (row) b.margin[Style.top] + b.margin[Style.bottom] else b.margin[Style.left] + b.margin[Style.right];
                const target = @max(0, line.cross - margins);
                const current = if (row) b.h else b.w;
                if (@abs(target - current) > 0.001) {
                    try layoutItem(e, it, row, content_w, own_h, target);
                }
            }
            it.cross = crossOuter(it, row);
        }

        // Main axis.
        var used: f64 = 0;
        var auto_margins: usize = 0;
        for (li, 0..) |it, i| {
            used += mainOuter(&it, row) + if (i > 0) gap_main else 0;
            const bs = it.box.style;
            if (row) {
                if (bs.margin[Style.left] == .auto) auto_margins += 1;
                if (bs.margin[Style.right] == .auto) auto_margins += 1;
            } else {
                if (bs.margin[Style.top] == .auto) auto_margins += 1;
                if (bs.margin[Style.bottom] == .auto) auto_margins += 1;
            }
        }
        const avail = main_size orelse used;
        var free = avail - used;
        var pos: f64 = 0;
        var between = gap_main;
        const n: f64 = @floatFromInt(li.len);
        if (auto_margins > 0 and free > 0) {
            const share = free / @as(f64, @floatFromInt(auto_margins));
            for (li) |*it| {
                const b = it.box;
                const bs = b.style;
                if (row) {
                    if (bs.margin[Style.left] == .auto) b.margin[Style.left] = share;
                    if (bs.margin[Style.right] == .auto) b.margin[Style.right] = share;
                } else {
                    if (bs.margin[Style.top] == .auto) b.margin[Style.top] = share;
                    if (bs.margin[Style.bottom] == .auto) b.margin[Style.bottom] = share;
                }
            }
            free = 0;
        } else switch (s.justify_content) {
            .start => {},
            .end => pos = free,
            .center => pos = free / 2,
            .space_between => if (li.len > 1 and free > 0) {
                between += free / (n - 1);
            },
            .space_around => if (free > 0) {
                pos = free / n / 2;
                between += free / n;
            },
            .space_evenly => if (free > 0) {
                pos = free / (n + 1);
                between += free / (n + 1);
            },
        }
        const reverse = s.flex_direction.isReverse();
        for (li) |*it| {
            const outer = mainOuter(it, row);
            it.main_pos = if (reverse) avail - pos - outer else pos;
            pos += outer + between;
        }

        // Cross axis.
        for (li) |*it| {
            const b = it.box;
            const free_cross = line.cross - it.cross;
            const cross_auto_a = if (row) b.style.margin[Style.top] == .auto else b.style.margin[Style.left] == .auto;
            const cross_auto_b = if (row) b.style.margin[Style.bottom] == .auto else b.style.margin[Style.right] == .auto;
            var off: f64 = 0;
            if (cross_auto_a or cross_auto_b) {
                if (free_cross > 0) {
                    if (cross_auto_a and cross_auto_b) off = free_cross / 2 else if (cross_auto_a) off = free_cross;
                }
            } else switch (alignOf(s, b.style)) {
                .end => off = free_cross,
                .center => off = free_cross / 2,
                .baseline => off = if (row) line.baseline - it.baseline else 0,
                else => {},
            }
            if (s.flex_wrap == .wrap_reverse and alignOf(s, b.style) != .center) {
                // Start and end swap.
                off = switch (alignOf(s, b.style)) {
                    .start, .stretch, .auto, .baseline => free_cross - off,
                    .end => 0,
                    else => off,
                };
            }
            it.cross_pos = line.pos + off;
            if (row) {
                b.x = ox + it.main_pos + b.margin[Style.left];
                b.y = oy + it.cross_pos + b.margin[Style.top];
            } else {
                b.x = ox + it.cross_pos + b.margin[Style.left];
                b.y = oy + it.main_pos + b.margin[Style.top];
            }
        }
    }

    // The container's baseline: its first item's.
    if (items.items.len > 0) {
        const first = items.items[0].box;
        if (first.first_baseline) |fb| box.first_baseline = first.y + fb;
        box.last_baseline = box.first_baseline;
    }

    if (row) {
        return own_h orelse cross_total;
    }
    if (own_h) |h| return h;
    var total: f64 = 0;
    for (lines.items) |line| {
        var used: f64 = 0;
        for (items.items[line.start..line.end], 0..) |it, i| used += mainOuter(&it, row) + if (i > 0) gap_main else 0;
        total = @max(total, used);
    }
    return total;
}

fn mainOuter(it: *const Item, row: bool) f64 {
    const b = it.box;
    return if (row) b.w + b.margin[Style.left] + b.margin[Style.right] else b.h + b.margin[Style.top] + b.margin[Style.bottom];
}

fn crossOuter(it: *const Item, row: bool) f64 {
    const b = it.box;
    return if (row) b.h + b.margin[Style.top] + b.margin[Style.bottom] else b.w + b.margin[Style.left] + b.margin[Style.right];
}

/// The item's content size on the main axis: max-content width for a row,
/// its height at its cross size for a column.
fn contentMain(e: *Engine, b: *Box, row: bool, content_w: f64, own_h: ?f64, container: *const Style) !f64 {
    if (row) {
        return (try e.intrinsic(b))[1];
    }
    const width = crossWidth(e, b, content_w, container, null);
    _ = try e.layoutBlockBox(b, content_w, own_h, null, .{ .width = width, .shrink = width == null });
    return @max(0, b.h - b.verticalEdges());
}

/// A column item's border-box width: stretched across the line, or null
/// to size to its content.
fn crossWidth(e: *Engine, b: *Box, content_w: f64, container: *const Style, line_cross: ?f64) ?f64 {
    _ = e;
    if (Engine.specifiedWidth(b, content_w) != null) return null;
    const al = alignOf(container, b.style);
    if (al != .stretch) return null;
    if (b.style.margin[Style.left] == .auto or b.style.margin[Style.right] == .auto) return null;
    const avail = line_cross orelse content_w;
    return @max(0, avail - b.margin[Style.left] - b.margin[Style.right]);
}

fn layoutItem(e: *Engine, it: *Item, row: bool, content_w: f64, own_h: ?f64, cross: ?f64) !void {
    const b = it.box;
    const container = b.parent.?.style;
    if (row) {
        _ = try e.layoutBlockBox(b, content_w, own_h, null, .{
            .width = it.target + b.horizontalEdges(),
            .height = cross,
        });
    } else {
        const width = cross orelse crossWidth(e, b, content_w, container, null);
        _ = try e.layoutBlockBox(b, content_w, own_h, null, .{
            .width = width,
            .height = it.target + b.verticalEdges(),
            .shrink = width == null and Engine.specifiedWidth(b, content_w) == null,
        });
    }
}

/// CSS Flexbox 9.7: grow or shrink the items of a line to fill it.
fn resolveFlexible(items: []Item, main_size: ?f64, gap: f64) void {
    var hyp_total: f64 = 0;
    for (items, 0..) |it, i| hyp_total += it.hyp + it.main_extra + if (i > 0) gap else 0;
    const size = main_size orelse {
        for (items) |*it| it.target = it.hyp;
        return;
    };
    const growing = hyp_total < size;
    for (items) |*it| {
        it.target = it.hyp;
        const factor = if (growing) it.box.style.flex_grow else it.box.style.flex_shrink;
        it.frozen = factor == 0 or (growing and it.base > it.hyp) or (!growing and it.base < it.hyp);
    }
    var outer_gaps: f64 = 0;
    for (items, 0..) |it, i| outer_gaps += it.main_extra + if (i > 0) gap else 0;

    var initial_free: ?f64 = null;
    var rounds: u32 = 0;
    while (rounds < 32) : (rounds += 1) {
        var used = outer_gaps;
        var factors: f64 = 0;
        var any = false;
        for (items) |it| {
            if (it.frozen) {
                used += it.target;
            } else {
                used += it.base;
                factors += if (growing) it.box.style.flex_grow else it.box.style.flex_shrink * it.base;
                any = true;
            }
        }
        if (!any) break;
        var free = size - used;
        if (initial_free == null) initial_free = free;
        if (growing) {
            var grow_sum: f64 = 0;
            for (items) |it| if (!it.frozen) {
                grow_sum += it.box.style.flex_grow;
            };
            if (grow_sum < 1) {
                const capped = initial_free.? * grow_sum;
                if (@abs(capped) < @abs(free)) free = capped;
            }
        }
        for (items) |*it| {
            if (it.frozen) continue;
            if (factors == 0) {
                it.target = it.base;
            } else if (growing) {
                it.target = it.base + free * it.box.style.flex_grow / factors;
            } else {
                it.target = it.base + free * (it.box.style.flex_shrink * it.base) / factors;
            }
        }
        var violation: f64 = 0;
        for (items) |*it| {
            if (it.frozen) continue;
            const clamped = std.math.clamp(it.target, it.min, it.max);
            violation += clamped - it.target;
        }
        for (items) |*it| {
            if (it.frozen) continue;
            const clamped = std.math.clamp(it.target, it.min, it.max);
            if (violation == 0) {
                it.frozen = true;
            } else if (violation > 0 and clamped > it.target) {
                it.frozen = true;
            } else if (violation < 0 and clamped < it.target) {
                it.frozen = true;
            }
            it.target = clamped;
        }
        if (violation == 0) break;
    }
    for (items) |*it| it.target = @max(0, it.target);
}
