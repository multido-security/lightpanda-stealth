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

//! Automatic table layout: column widths from the cells' min- and
//! max-content widths, rows as tall as their tallest cell, border-spacing,
//! colspan, captions and vertical-align in cells.

const std = @import("std");

const Box = @import("Box.zig");
const Style = @import("Style.zig");
const Engine = @import("Engine.zig");

const Cell = struct { box: *Box, row: usize, col: usize, span: usize };

const Grid = struct {
    rows: std.ArrayList(*Box) = .empty,
    cells: std.ArrayList(Cell) = .empty,
    captions: std.ArrayList(*Box) = .empty,
    cols: usize = 0,
    min: []f64 = &.{},
    max: []f64 = &.{},
};

fn colspan(box: *Box) usize {
    const el = box.el orelse return 1;
    const v = el.getAttributeSafe(comptime .wrap("colspan")) orelse return 1;
    const n = std.fmt.parseInt(usize, std.mem.trim(u8, v, &std.ascii.whitespace), 10) catch return 1;
    return std.math.clamp(n, 1, 1000);
}

fn addRow(e: *Engine, g: *Grid, row: *Box) !void {
    const r = g.rows.items.len;
    try g.rows.append(e.arena, row);
    var col: usize = 0;
    var c = row.first;
    while (c) |cell| : (c = cell.next) {
        if (cell.out_of_flow) continue;
        const span = colspan(cell);
        try g.cells.append(e.arena, .{ .box = cell, .row = r, .col = col, .span = span });
        col += span;
    }
    g.cols = @max(g.cols, col);
}

fn collect(e: *Engine, box: *Box) !Grid {
    var g: Grid = .{};
    // Header groups first, footers last.
    for ([_]u2{ 0, 1, 2 }) |pass| {
        var c = box.first;
        while (c) |child| : (c = child.next) {
            if (child.out_of_flow) continue;
            const which: u2 = switch (child.style.display) {
                .table_header_group => 0,
                .table_footer_group => 2,
                else => 1,
            };
            if (which != pass) continue;
            switch (child.kind) {
                .row_group => {
                    var r = child.first;
                    while (r) |row| : (r = row.next) {
                        if (row.kind == .row) try addRow(e, &g, row);
                    }
                },
                .row => try addRow(e, &g, child),
                .caption => if (pass == 1) try g.captions.append(e.arena, child),
                else => {},
            }
        }
    }
    g.min = try e.arena.alloc(f64, g.cols);
    g.max = try e.arena.alloc(f64, g.cols);
    @memset(g.min, 0);
    @memset(g.max, 0);
    // Single columns first, then spans spread what's missing.
    for ([_]bool{ false, true }) |spans| {
        for (g.cells.items) |cell| {
            if ((cell.span > 1) != spans) continue;
            const r = try e.outerIntrinsic(cell.box, null);
            if (cell.span == 1) {
                g.min[cell.col] = @max(g.min[cell.col], r[0]);
                g.max[cell.col] = @max(g.max[cell.col], r[1]);
                continue;
            }
            const end = @min(cell.col + cell.span, g.cols);
            var have_min: f64 = 0;
            var have_max: f64 = 0;
            for (cell.col..end) |k| {
                have_min += g.min[k];
                have_max += g.max[k];
            }
            const n: f64 = @floatFromInt(end - cell.col);
            if (r[0] > have_min) for (cell.col..end) |k| {
                g.min[k] += (r[0] - have_min) / n;
            };
            if (r[1] > have_max) for (cell.col..end) |k| {
                g.max[k] += (r[1] - have_max) / n;
            };
        }
    }
    for (g.min, g.max) |mn, *mx| mx.* = @max(mx.*, mn);
    return g;
}

fn spacing(box: *const Box, cols: usize) f64 {
    return box.style.border_spacing[0] * @as(f64, @floatFromInt(cols + 1));
}

pub fn intrinsic(e: *Engine, box: *Box) ![2]f64 {
    const g = try collect(e, box);
    var r: [2]f64 = .{ 0, 0 };
    for (g.min, g.max) |mn, mx| {
        r[0] += mn;
        r[1] += mx;
    }
    const sp = if (g.cols > 0) spacing(box, g.cols) else 0;
    r[0] += sp;
    r[1] += sp;
    for (g.captions.items) |cap| {
        const cr = try e.outerIntrinsic(cap, null);
        r[0] = @max(r[0], cr[0]);
    }
    return r;
}

/// An auto-width table: its max-content width, if there's room for it.
pub fn autoWidth(e: *Engine, box: *Box, avail: f64) !f64 {
    const r = try intrinsic(e, box);
    return @max(r[0], @min(r[1], avail));
}

pub fn layout(e: *Engine, box: *Box, content_w: f64, own_h: ?f64) !f64 {
    const g = try collect(e, box);
    const ox = box.border[Style.left] + box.padding[Style.left];
    const oy = box.border[Style.top] + box.padding[Style.top];
    const hs = box.style.border_spacing[0];
    const vs = box.style.border_spacing[1];

    // Column widths for the table's width.
    const widths = try e.arena.alloc(f64, g.cols);
    var sum_min: f64 = 0;
    var sum_max: f64 = 0;
    for (g.min, g.max) |mn, mx| {
        sum_min += mn;
        sum_max += mx;
    }
    const avail = content_w - if (g.cols > 0) spacing(box, g.cols) else 0;
    for (widths, 0..) |*w, k| {
        if (avail >= sum_max) {
            const extra = avail - sum_max;
            w.* = g.max[k] + if (sum_max > 0) extra * g.max[k] / sum_max else extra / @as(f64, @floatFromInt(g.cols));
        } else if (avail > sum_min and sum_max > sum_min) {
            w.* = g.min[k] + (g.max[k] - g.min[k]) * (avail - sum_min) / (sum_max - sum_min);
        } else {
            w.* = g.min[k];
        }
    }
    const xs = try e.arena.alloc(f64, g.cols + 1);
    xs[0] = hs;
    for (widths, 0..) |w, k| xs[k + 1] = xs[k] + w + hs;

    var y: f64 = 0;
    for (g.captions.items) |cap| {
        cap.origin = box;
        _ = try e.layoutBlockBox(cap, content_w, null, null, .{});
        cap.x = ox + cap.margin[Style.left];
        cap.y = oy + y + cap.margin[Style.top];
        y += cap.margin[Style.top] + cap.h + cap.margin[Style.bottom];
    }
    const rows_top = y;
    y += if (g.rows.items.len > 0) vs else 0;

    // Rows: lay the cells out at their widths, then stretch them.
    var ci: usize = 0;
    for (g.rows.items, 0..) |row, r| {
        Engine.edges(row, content_w);
        var row_h: f64 = Engine.specifiedHeight(row, null) orelse 0;
        const first_cell = ci;
        while (ci < g.cells.items.len and g.cells.items[ci].row == r) : (ci += 1) {
            const cell = g.cells.items[ci];
            const end = @min(cell.col + cell.span, g.cols);
            const w = xs[end] - xs[cell.col] - hs;
            _ = try e.layoutBlockBox(cell.box, w, null, null, .{ .width = w });
            row_h = @max(row_h, cell.box.h);
        }
        for (g.cells.items[first_cell..ci]) |cell| {
            const b = cell.box;
            const inner = b.h;
            b.h = row_h;
            b.origin = row;
            b.x = xs[cell.col] - hs;
            b.y = 0;
            b.content_dy = switch (b.style.vertical_align) {
                .top, .baseline => 0,
                .bottom => row_h - inner,
                else => @floor((row_h - inner) / 2),
            };
        }
        row.x = hs;
        row.w = xs[g.cols] - 2 * hs;
        row.h = row_h;
        row.y = y;
        y += row_h + vs;
    }
    if (g.rows.items.len == 0) y = rows_top;

    // Rows sit in their groups; positions so far are in the table's
    // content box.
    var c = box.first;
    while (c) |child| : (c = child.next) {
        switch (child.kind) {
            .row => {
                child.origin = box;
                child.x += ox;
                child.y += oy;
            },
            .row_group => {
                child.origin = box;
                var top: ?f64 = null;
                var bottom: f64 = 0;
                var rr = child.first;
                while (rr) |row| : (rr = row.next) {
                    if (row.kind != .row) continue;
                    if (top == null) top = row.y;
                    bottom = row.y + row.h;
                }
                const t = top orelse y;
                child.x = ox + hs;
                child.y = oy + t;
                child.w = xs[g.cols] - 2 * hs;
                child.h = bottom - t;
                rr = child.first;
                while (rr) |row| : (rr = row.next) {
                    if (row.kind != .row) continue;
                    row.origin = child;
                    row.x = 0;
                    row.y -= t;
                }
            },
            else => {},
        }
    }

    var height = y;
    if (own_h) |h| height = @max(height, h);
    return height;
}
