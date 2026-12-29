// Copyright (C) 2023-2026 Lightpanda (Selecy SAS)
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
const Page = @import("../Page.zig");

const String = lp.String;
const Allocator = std.mem.Allocator;
const Execution = js.Execution;

/// https://developer.mozilla.org/en-US/docs/Web/API/ImageData/ImageData
const ImageData = @This();

_rc: lp.RC = .{},
_width: u32,
_height: u32,
_data: Data,
_color_space: ColorSpace = .srgb,

pub const ColorSpace = enum { srgb, @"display-p3" };
pub const PixelFormat = enum { @"rgba-unorm8", @"rgba-float16" };

const Unorm8 = js.ArrayBufferRef(.uint8_clamped);
const Float16 = js.ArrayBufferRef(.float16);

/// `data`: a Uint8ClampedArray, or a Float16Array of 0-1 components.
pub const Data = union(PixelFormat) {
    @"rgba-unorm8": Unorm8.Global,
    @"rgba-float16": Float16.Global,

    fn release(self: Data) void {
        switch (self) {
            inline else => |g| g.release(),
        }
    }
};

/// The settings, checked as Web IDL converts the dictionary: its members in
/// lexicographic order, each an enum.
const Settings = struct {
    color_space: ColorSpace = .srgb,
    pixel_format: PixelFormat = .@"rgba-unorm8",
};

pub const ConstructorSettings = struct {
    /// Specifies the color space of the image data.
    /// Can be set to "srgb" for the sRGB color space or "display-p3" for the display-p3 color space.
    colorSpace: String = .wrap("srgb"),
    /// Specifies the pixel format.
    /// https://developer.mozilla.org/en-US/docs/Web/API/CanvasRenderingContext2D/createImageData#pixelformat
    pixelFormat: String = .wrap("rgba-unorm8"),
};

pub fn init(width: u32, height: u32, maybe_settings: ?ConstructorSettings, exec: *Execution) !*ImageData {
    const settings = try checkSettings(maybe_settings, exec);
    try validateDimension(width, "width", exec);
    try validateDimension(height, "height", exec);
    return (try create(width, height, settings, exec)) orelse error.IndexSizeError;
}

/// An ImageData of transparent black, or null when its size overflows.
pub fn create(width: u32, height: u32, settings: Settings, exec: *Execution) !?*ImageData {
    var size, var overflown = @mulWithOverflow(width, height);
    if (overflown == 1) {
        return null;
    }
    size, overflown = @mulWithOverflow(size, 4);
    if (overflown == 1) {
        return null;
    }

    const local = exec.js.local.?;
    return try exec._factory.create(ImageData{
        ._width = width,
        ._height = height,
        ._data = switch (settings.pixel_format) {
            .@"rgba-unorm8" => .{ .@"rgba-unorm8" = try local.createTypedArray(.uint8_clamped, size).persist() },
            .@"rgba-float16" => .{ .@"rgba-float16" = try local.createTypedArray(.float16, size).persist() },
        },
        ._color_space = settings.color_space,
    });
}

/// The pixels as RGBA bytes: the data itself, or an 8-bit copy of float16
/// data in `arena`.
pub fn bytes(self: *const ImageData, local: *const js.Local, arena: Allocator) ![]u8 {
    switch (self._data) {
        .@"rgba-unorm8" => |d| return d.local(local).slice(),
        .@"rgba-float16" => |d| {
            const halves = d.local(local).slice();
            const out = try arena.alloc(u8, halves.len);
            for (halves, out) |h, *b| {
                const v: f32 = @floatCast(h);
                b.* = if (std.math.isNan(v)) 0 else @intFromFloat(@round(std.math.clamp(v, 0, 1) * 255));
            }
            return out;
        },
    }
}

/// Fills float16 data from the RGBA bytes `bytes` gave (a no-op for 8-bit
/// data, which they are).
pub fn storeBytes(self: *const ImageData, local: *const js.Local, src: []const u8) void {
    switch (self._data) {
        .@"rgba-unorm8" => {},
        .@"rgba-float16" => |d| {
            const halves = d.local(local).slice();
            for (halves, src[0..halves.len]) |*h, b| {
                h.* = @floatCast(@as(f32, @floatFromInt(b)) / 255);
            }
        },
    }
}

/// ImageDataSettings, as Blink converts it: a TypeError naming the member
/// and enum that a value isn't in.
pub fn checkSettings(settings_: ?ConstructorSettings, exec: *Execution) !Settings {
    const settings = settings_ orelse return .{};
    const prefix = "Failed to read the '{s}' property from 'ImageDataSettings': The provided value '{s}' is not a valid enum value of type {s}.";
    const color_space = std.meta.stringToEnum(ColorSpace, settings.colorSpace.str()) orelse {
        return exec.js.fail(error.TypeError, prefix, .{ "colorSpace", settings.colorSpace.str(), "PredefinedColorSpace" });
    };
    const pixel_format = std.meta.stringToEnum(PixelFormat, settings.pixelFormat.str()) orelse {
        return exec.js.fail(error.TypeError, prefix, .{ "pixelFormat", settings.pixelFormat.str(), "ImageDataPixelFormat" });
    };
    return .{ .color_space = color_space, .pixel_format = pixel_format };
}

// The ImageData wraps the caller's array, not a copy: `imageData.data`
// is the same object that was passed in.
fn initWithData(
    data: js.Value,
    width: u32,
    height_: ?js.Value,
    settings: ?ConstructorSettings,
    exec: *Execution,
) !*ImageData {
    const s = try checkSettings(settings, exec);

    // The data's type must be the pixel format's.
    const is_float16 = data.isFloat16Array();
    if (is_float16 != (s.pixel_format == .@"rgba-float16")) {
        return error.InvalidStateError;
    }
    const length: usize = if (is_float16)
        (js.ArrayBufferRef(.float16){ .local = data.local, .handle = data.handle }).slice().len
    else
        (Unorm8{ .local = data.local, .handle = data.handle }).slice().len;
    if (length == 0) {
        return exec.js.fail(error.InvalidStateError, "The input data has zero elements.", .{});
    }
    if (length % 4 != 0) {
        return exec.js.fail(error.InvalidStateError, "The input data length is not a multiple of 4.", .{});
    }
    try validateDimension(width, "width", exec);

    const pixels = length / 4;
    if (pixels % width != 0) {
        return exec.js.fail(error.IndexSizeError, "The input data length is not a multiple of (4 * width).", .{});
    }
    const height = pixels / width;
    if (height_) |v| {
        if (!v.isUndefined() and try v.toU32() != height) {
            return exec.js.fail(error.IndexSizeError, "The input data length is not equal to (4 * width * height).", .{});
        }
    }
    try validateDimension(height, "height", exec);

    return exec._factory.create(ImageData{
        ._width = width,
        ._height = @intCast(height),
        ._data = if (is_float16)
            .{ .@"rgba-float16" = try (js.ArrayBufferRef(.float16){ .local = data.local, .handle = data.handle }).persist() }
        else
            .{ .@"rgba-unorm8" = try (Unorm8{ .local = data.local, .handle = data.handle }).persist() },
        ._color_space = s.color_space,
    });
}

fn validateDimension(value: usize, comptime which: []const u8, exec: *Execution) !void {
    // Though arguments are unsigned long, these are capped to max. i32 on Chrome.
    // https://github.com/chromium/chromium/blob/main/third_party/blink/renderer/core/html/canvas/image_data.cc#L61
    if (value == 0) {
        return exec.js.fail(error.IndexSizeError, "The source " ++ which ++ " is zero or not a number.", .{});
    }
    if (value > std.math.maxInt(i32)) {
        return error.IndexSizeError;
    }
}

pub fn deinit(self: *ImageData, page: *Page) void {
    self._data.release();
    page.factory.destroy(self);
}

pub fn releaseRef(self: *ImageData, page: *Page) void {
    self._rc.release(self, page);
}

pub fn acquireRef(self: *ImageData) void {
    self._rc.acquire();
}

pub fn structuredSerialize(self: *const ImageData, writer: *js.StructuredWriter) !void {
    writer.writeUint32(self._width);
    writer.writeUint32(self._height);
    writer.writeUint32(@backingInt(self._color_space));
    writer.writeUint32(@backingInt(std.meta.activeTag(self._data)));
    switch (self._data) {
        inline else => |d| writer.writeBytes(std.mem.sliceAsBytes(d.local(writer.local).slice())),
    }
}

pub fn structuredDeserialize(reader: *js.StructuredReader, page: *Page) !*ImageData {
    const width = try reader.readUint32();
    const height = try reader.readUint32();
    const color_space = std.enums.fromInt(ColorSpace, try reader.readUint32()) orelse return error.DataClone;
    const format = std.enums.fromInt(PixelFormat, try reader.readUint32()) orelse return error.DataClone;
    const raw = try reader.readBytes();

    const data: Data = switch (format) {
        .@"rgba-unorm8" => blk: {
            const array = reader.local.createTypedArray(.uint8_clamped, raw.len);
            @memcpy(array.slice(), raw);
            break :blk .{ .@"rgba-unorm8" = try array.persist() };
        },
        .@"rgba-float16" => blk: {
            const array = reader.local.createTypedArray(.float16, raw.len / 2);
            @memcpy(std.mem.sliceAsBytes(array.slice()), raw[0 .. array.slice().len * 2]);
            break :blk .{ .@"rgba-float16" = try array.persist() };
        },
    };
    return page.factory.create(ImageData{
        ._width = width,
        ._height = height,
        ._data = data,
        ._color_space = color_space,
    });
}

pub fn getWidth(self: *const ImageData) u32 {
    return self._width;
}

pub fn getHeight(self: *const ImageData) u32 {
    return self._height;
}

fn getColorSpace(self: *const ImageData) []const u8 {
    return @tagName(self._color_space);
}

pub fn getData(self: *const ImageData) Data {
    return self._data;
}

fn getPixelFormat(self: *const ImageData) []const u8 {
    return @tagName(std.meta.activeTag(self._data));
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(ImageData);

    pub const Meta = struct {
        pub const name = "ImageData";
        pub var class_id: bridge.ClassId = undefined;
    };

    /// This has many constructors:
    ///
    /// ```js
    /// new ImageData(width, height)
    /// new ImageData(width, height, settings)
    ///
    /// new ImageData(dataArray, width)
    /// new ImageData(dataArray, width, height)
    /// new ImageData(dataArray, width, height, settings)
    /// ```
    pub const constructor = bridge.constructor(struct {
        fn wrap(first: js.Value, second: u32, third: ?js.Value, fourth: ?ConstructorSettings, exec: *Execution) !*ImageData {
            // Other typed arrays aren't ImageDataArrays, so they take the
            // (sw, sh) overload.
            if (first.isUint8ClampedArray() or first.isFloat16Array()) {
                return initWithData(first, second, third, fourth, exec);
            }

            const settings: ?ConstructorSettings = if (third) |v| blk: {
                if (v.isNullOrUndefined()) break :blk null;
                break :blk try v.toZig(ConstructorSettings);
            } else null;
            return init(try first.toU32(), second, settings, exec);
        }
    }.wrap, .{});

    pub const width = bridge.accessor(ImageData.getWidth, null, .{});
    pub const height = bridge.accessor(ImageData.getHeight, null, .{});
    pub const colorSpace = bridge.accessor(ImageData.getColorSpace, null, .{});
    pub const data = bridge.accessor(ImageData.getData, null, .{});
    pub const pixelFormat = bridge.accessor(ImageData.getPixelFormat, null, .{});
};

const testing = @import("../../testing.zig");
test "WebApi: ImageData" {
    try testing.htmlRunner("image_data.html", .{});
}
