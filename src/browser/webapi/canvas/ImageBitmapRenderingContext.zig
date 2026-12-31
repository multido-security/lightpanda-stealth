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

const js = @import("../../js/js.zig");
const Surface = @import("Surface.zig");
const ImageBitmap = @import("ImageBitmap.zig");
const image_codec = @import("image_codec.zig");
const Owner = @import("webgl_impl.zig").Owner;

const Execution = js.Execution;

/// https://developer.mozilla.org/en-US/docs/Web/API/ImageBitmapRenderingContext
/// getContext("bitmaprenderer"): shows the bitmaps it is given.
const ImageBitmapRenderingContext = @This();

_canvas: Owner,
/// What the canvas shows, taken over from an ImageBitmap (its pixels are the
/// storage allocator's). Null: transparent, at the canvas' own size.
_bitmap: ?image_codec.Bitmap = null,
_tainted: bool = false,

pub fn bitmap(self: *const ImageBitmapRenderingContext) image_codec.Bitmap {
    return self._bitmap orelse .{ .width = self._canvas.getWidth(), .height = self._canvas.getHeight(), .pixels = &.{} };
}

fn getCanvas(self: *const ImageBitmapRenderingContext) Owner {
    return self._canvas;
}

pub fn release(self: *ImageBitmapRenderingContext, exec: *const Execution) void {
    const b = self._bitmap orelse return;
    if (b.pixels.len > 0) exec._factory.storageAllocator().free(b.pixels);
    self._bitmap = null;
    self._tainted = false;
}

fn transferFromImageBitmap(self: *ImageBitmapRenderingContext, source: ?*ImageBitmap, exec: *Execution) !void {
    const from = source orelse return self.release(exec);
    if (from._closed) {
        return exec.js.fail(error.InvalidStateError, "Failed to execute 'transferFromImageBitmap' on 'ImageBitmapRenderingContext': The input ImageBitmap has been detached", .{});
    }
    self.release(exec);
    self._bitmap = from.contents();
    self._tainted = from._tainted;
    from._pixels = &.{};
    from._closed = true;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(ImageBitmapRenderingContext);

    pub const Meta = struct {
        pub const name = "ImageBitmapRenderingContext";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const canvas = bridge.accessor(ImageBitmapRenderingContext.getCanvas, null, .{});
    pub const transferFromImageBitmap = bridge.function(ImageBitmapRenderingContext.transferFromImageBitmap, .{});
};
