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
const context2d = @import("context2d.zig");

const Canvas = @import("../element/html/Canvas.zig");

/// This class doesn't implement a `constructor`.
/// It can be obtained with a call to `HTMLCanvasElement#getContext`.
/// https://developer.mozilla.org/en-US/docs/Web/API/CanvasRenderingContext2D
const CanvasRenderingContext2D = @This();
/// https://html.spec.whatwg.org/multipage/canvas.html#dom-context-2d-canvas
_canvas: *Canvas,
_core: context2d.Core,

fn getCanvas(self: *const CanvasRenderingContext2D) *Canvas {
    return self._canvas;
}

// Focus rings aren't drawn.
fn drawFocusIfNeeded(_: *CanvasRenderingContext2D, _: js.Value, _: ?js.Value) void {}

const M = context2d.Methods(CanvasRenderingContext2D);

pub const JsApi = struct {
    pub const bridge = js.Bridge(CanvasRenderingContext2D);

    pub const Meta = struct {
        pub const name = "CanvasRenderingContext2D";

        pub var class_id: bridge.ClassId = undefined;
    };

    pub const canvas = bridge.accessor(CanvasRenderingContext2D.getCanvas, null, .{});

    // CanvasTextDrawingStyles
    pub const lang = bridge.accessor(M.getLang, M.setLang, .{});

    pub const font = bridge.accessor(M.getFont, M.setFont, .{});
    pub const textAlign = bridge.accessor(M.getTextAlign, M.setTextAlign, .{});
    pub const textBaseline = bridge.accessor(M.getTextBaseline, M.setTextBaseline, .{});
    pub const direction = bridge.accessor(M.getDirection, M.setDirection, .{});
    pub const fontKerning = bridge.accessor(M.getFontKerning, M.setFontKerning, .{});
    pub const fontStretch = bridge.accessor(M.getFontStretch, M.setFontStretch, .{});
    pub const fontVariantCaps = bridge.accessor(M.getFontVariantCaps, M.setFontVariantCaps, .{});
    pub const letterSpacing = bridge.accessor(M.getLetterSpacing, M.setLetterSpacing, .{});
    pub const textRendering = bridge.accessor(M.getTextRendering, M.setTextRendering, .{});
    pub const wordSpacing = bridge.accessor(M.getWordSpacing, M.setWordSpacing, .{});
    pub const globalCompositeOperation = bridge.accessor(M.getGlobalCompositeOperation, M.setGlobalCompositeOperation, .{});
    pub const filter = bridge.accessor(M.getFilter, M.setFilter, .{});
    pub const imageSmoothingQuality = bridge.accessor(M.getImageSmoothingQuality, M.setImageSmoothingQuality, .{});

    // CanvasFillStrokeStyles
    pub const strokeStyle = bridge.accessor(M.getStrokeStyle, M.setStrokeStyle, .{});

    pub const fillStyle = bridge.accessor(M.getFillStyle, M.setFillStyle, .{});
    pub const shadowColor = bridge.accessor(M.getShadowColor, M.setShadowColor, .{});
    pub const lineCap = bridge.accessor(M.getLineCap, M.setLineCap, .{});
    pub const lineJoin = bridge.accessor(M.getLineJoin, M.setLineJoin, .{});

    // CanvasCompositing, CanvasImageSmoothing
    pub const globalAlpha = bridge.accessor(M.getGlobalAlpha, M.setGlobalAlpha, .{});

    pub const imageSmoothingEnabled = bridge.accessor(M.getImageSmoothingEnabled, M.setImageSmoothingEnabled, .{});

    // CanvasShadowStyles, CanvasFilters
    pub const shadowOffsetX = bridge.accessor(M.getShadowOffsetX, M.setShadowOffsetX, .{});

    pub const shadowOffsetY = bridge.accessor(M.getShadowOffsetY, M.setShadowOffsetY, .{});
    pub const shadowBlur = bridge.accessor(M.getShadowBlur, M.setShadowBlur, .{});

    // CanvasPathDrawingStyles
    pub const lineWidth = bridge.accessor(M.getLineWidth, M.setLineWidth, .{});

    pub const miterLimit = bridge.accessor(M.getMiterLimit, M.setMiterLimit, .{});
    pub const lineDashOffset = bridge.accessor(M.getLineDashOffset, M.setLineDashOffset, .{});
    pub const clip = bridge.function(M.clip, .{});
    pub const createConicGradient = bridge.function(M.createConicGradient, .{});
    pub const createImageData = bridge.function(M.createImageData, .{});
    pub const createLinearGradient = bridge.function(M.createLinearGradient, .{});
    pub const createPattern = bridge.function(M.createPattern, .{});
    pub const createRadialGradient = bridge.function(M.createRadialGradient, .{});

    // CanvasUserInterface
    pub const drawFocusIfNeeded = bridge.function(CanvasRenderingContext2D.drawFocusIfNeeded, .{});

    // CanvasDrawImage, CanvasImageData
    pub const drawImage = bridge.function(M.drawImage, .{});

    pub const fill = bridge.function(M.fill, .{});

    // CanvasText
    pub const fillText = bridge.function(M.fillText, .{});

    pub const getContextAttributes = bridge.function(M.getContextAttributes, .{});
    pub const getImageData = bridge.function(M.getImageData, .{});
    pub const getLineDash = bridge.function(M.getLineDash, .{});
    pub const getTransform = bridge.function(M.getTransform, .{});
    pub const isContextLost = bridge.function(M.isContextLost, .{});
    pub const isPointInPath = bridge.function(M.isPointInPath, .{});
    pub const isPointInStroke = bridge.function(M.isPointInStroke, .{});
    pub const measureText = bridge.function(M.measureText, .{});
    pub const reset = bridge.function(M.reset, .{});
    pub const roundRect = bridge.function(M.roundRect, .{});
    pub const setLineDash = bridge.function(M.setLineDash, .{});
    pub const strokeText = bridge.function(M.strokeText, .{});
    pub const arc = bridge.function(M.arc, .{});
    pub const arcTo = bridge.function(M.arcTo, .{});

    // CanvasDrawPath
    pub const beginPath = bridge.function(M.beginPath, .{});

    pub const bezierCurveTo = bridge.function(M.bezierCurveTo, .{});

    // CanvasRect
    pub const clearRect = bridge.function(M.clearRect, .{});

    // CanvasPath
    pub const closePath = bridge.function(M.closePath, .{});

    pub const ellipse = bridge.function(M.ellipse, .{});
    pub const fillRect = bridge.function(M.fillRect, .{});
    pub const lineTo = bridge.function(M.lineTo, .{});
    pub const moveTo = bridge.function(M.moveTo, .{});
    pub const putImageData = bridge.function(M.putImageData, .{});
    pub const quadraticCurveTo = bridge.function(M.quadraticCurveTo, .{});
    pub const rect = bridge.function(M.rect, .{});
    pub const resetTransform = bridge.function(M.resetTransform, .{});
    pub const restore = bridge.function(M.restore, .{});
    pub const rotate = bridge.function(M.rotate, .{});

    // CanvasState
    pub const save = bridge.function(M.save, .{});

    // CanvasTransform
    pub const scale = bridge.function(M.scale, .{});

    pub const setTransform = bridge.function(M.setTransform, .{});
    pub const stroke = bridge.function(M.stroke, .{});
    pub const strokeRect = bridge.function(M.strokeRect, .{});
    pub const transform = bridge.function(M.transform, .{});
    pub const translate = bridge.function(M.translate, .{});
};

const testing = @import("../../../testing.zig");
test {
    _ = context2d;
}

test "WebApi: CanvasRenderingContext2D" {
    try testing.htmlRunner("canvas/canvas_rendering_context_2d.html", .{});
}

test "WebApi: canvas drawing" {
    try testing.htmlRunner("canvas/drawing.html", .{});
}

test "WebApi: canvas pixels match Chrome" {
    try testing.htmlRunner("canvas/chrome_pixels.html", .{});
}

test "WebApi: canvas SVG images" {
    try testing.htmlRunner("canvas/svg_image.html", .{ .load_resources = .{ .image = true } });
}

test "WebApi: canvas text" {
    try testing.htmlRunner("canvas/text.html", .{});
}

test "WebApi: canvas properties" {
    try testing.htmlRunner("canvas/properties.html", .{});
}
