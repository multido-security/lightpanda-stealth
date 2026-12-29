// Copyright (C) 2023-2025  Lightpanda (Selecy SAS)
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

const js = @import("../../js/js.zig");
const Frame = @import("../../Frame.zig");

const Node = @import("../Node.zig");
const Element = @import("../Element.zig");
const Factory = @import("../../Factory.zig");
const AnimatedString = @import("../svg/AnimatedString.zig");
const EventTarget = @import("../EventTarget.zig");
pub const Generic = @import("svg/Generic.zig");
pub const Graphics = @import("svg/Graphics.zig");
pub const View = @import("svg/View.zig");
pub const Title = @import("svg/Title.zig");
pub const Desc = @import("svg/Desc.zig");
pub const Metadata = @import("svg/Metadata.zig");
pub const GradientElement = @import("svg/GradientElement.zig");
pub const ClipPath = @import("svg/ClipPath.zig");
pub const Marker = @import("svg/Marker.zig");
pub const Mask = @import("svg/Mask.zig");
pub const Pattern = @import("svg/Pattern.zig");
pub const Stop = @import("svg/Stop.zig");

const String = lp.String;

const Svg = @This();

pub const Proto = Element;
_type: Type,
_tag_name: String, // Svg elements are case-preserving
_proto_canary: if (lp.IS_DEBUG) *Element else void = undefined,

pub const Type = enum(u8) {
    graphics,
    view,
    title,
    desc,
    metadata,
    gradient,
    clip_path,
    marker,
    mask,
    pattern,
    stop,
    generic,
};

pub fn Subtype(comptime tag: Type) type {
    return switch (tag) {
        .graphics => Graphics,
        .view => View,
        .title => Title,
        .desc => Desc,
        .metadata => Metadata,
        .gradient => GradientElement,
        .clip_path => ClipPath,
        .marker => Marker,
        .mask => Mask,
        .pattern => Pattern,
        .stop => Stop,
        .generic => Generic,
    };
}

pub fn subtype(self: *const Svg, comptime T: type) *T {
    const offset = comptime Factory.chainOffsetOf(T, T) - Factory.chainOffsetOf(T, Svg);
    const sub: *T = @ptrFromInt(@intFromPtr(self) + offset);
    if (comptime lp.IS_DEBUG) {
        // This pointer dance only works because the factory allocates the chain
        // in a contiguous block of memory. In debug, we assert this holds via
        // the _proto_canary back pointer.
        std.debug.assert(Factory.protoOf(sub) == self);
    }
    return sub;
}

pub fn is(self: *Svg, comptime T: type) ?*T {
    switch (self._type) {
        inline else => |tag| {
            if (Subtype(tag) == T) {
                return self.subtype(T);
            }
        },
    }
    if (self._type == .graphics) {
        return self.subtype(Graphics).is(T);
    }
    if (self._type == .gradient) {
        return self.subtype(GradientElement).is(T);
    }
    return null;
}

pub fn getTag(self: *const Svg) Element.Tag {
    return switch (self._type) {
        .graphics => blk: {
            const g = self.subtype(Graphics);
            break :blk switch (g._type) {
                .svg => .svg,
                .g => .g,
                // No dedicated Element.Tag values; tag-name matching falls back
                // to _tag_name, like it does for generic SVG elements.
                .a, .use, .image, .defs, .symbol, .switch_element, .foreign_object => .unknown,
                .text_content => tc: {
                    const content = g.subtype(Graphics.TextContent);
                    break :tc switch (content._type) {
                        .positioning => switch (content.subtype(Graphics.TextContent.TextPositioning)._type) {
                            .text => .text,
                            .tspan => .unknown,
                        },
                        .text_path => .unknown,
                    };
                },
                .geometry => switch (g.subtype(Graphics.Geometry)._type) {
                    .rect => .rect,
                    .circle => .circle,
                    .ellipse => .ellipse,
                    .line => .line,
                    .path => .path,
                    .polygon => .polygon,
                    .polyline => .polyline,
                },
            };
        },
        .generic => self.subtype(Generic)._tag,
        .title => .title,
        .view, .desc, .metadata, .gradient, .clip_path, .marker, .mask, .pattern, .stop => .unknown,
    };
}

pub fn asElement(self: *Svg) *Element {
    return Factory.protoOf(self);
}
pub fn asNode(self: *Svg) *Node {
    return self.asElement().asNode();
}
pub fn asEventTarget(self: *Svg) *EventTarget {
    return self.asNode().asEventTarget();
}

// The nearest ancestor <svg> element, null when this is the outermost svg.
fn getOwnerSvgElement(self: *Svg) ?*Graphics.Svg {
    var node = self.asNode().parentNode();
    while (node) |n| : (node = n.parentNode()) {
        const element = n.is(Element) orelse return null;
        if (element._namespace != .svg) {
            return null;
        }
        const svg = element.as(Svg);
        if (svg.is(Graphics.Svg)) |gfx_svg| {
            return gfx_svg;
        }
        if (svg._tag_name.eql(.wrap("foreignObject"))) {
            return null;
        }
    }
    return null;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(Svg);
    const forward = Element.Forward(Svg);

    pub const Meta = struct {
        pub const name = "SVGElement";
        pub const constructor_after = "focusGroupStart";
        pub var class_id: bridge.ClassId = undefined;
    };

    //  Overrides el.className to return a readonly AnimatedString
    pub const className = bridge.accessor(_className, null, .{});
    fn _className(self: *Svg, frame: *Frame) !*AnimatedString {
        return AnimatedString.getOrCreate(self.asElement(), .class, frame);
    }

    pub const ownerSVGElement = bridge.accessor(Svg.getOwnerSvgElement, null, .{});
    // closest thing we can provide
    pub const viewportElement = bridge.accessor(Svg.getOwnerSvgElement, null, .{});
    pub const onabort = EventTarget.handlerAccessor(Svg, "abort");
    pub const onbeforeinput = EventTarget.handlerAccessor(Svg, "beforeinput");
    pub const onbeforematch = EventTarget.handlerAccessor(Svg, "beforematch");
    pub const onbeforetoggle = EventTarget.handlerAccessor(Svg, "beforetoggle");
    pub const onblur = EventTarget.handlerAccessor(Svg, "blur");
    pub const oncancel = EventTarget.handlerAccessor(Svg, "cancel");
    pub const oncanplay = EventTarget.handlerAccessor(Svg, "canplay");
    pub const oncanplaythrough = EventTarget.handlerAccessor(Svg, "canplaythrough");
    pub const onchange = EventTarget.handlerAccessor(Svg, "change");
    pub const onclick = EventTarget.handlerAccessor(Svg, "click");
    pub const onclose = EventTarget.handlerAccessor(Svg, "close");
    pub const oncommand = EventTarget.handlerAccessor(Svg, "command");
    pub const oncontentvisibilityautostatechange = EventTarget.handlerAccessor(Svg, "contentvisibilityautostatechange");
    pub const oncontextlost = EventTarget.handlerAccessor(Svg, "contextlost");
    pub const oncontextmenu = EventTarget.handlerAccessor(Svg, "contextmenu");
    pub const oncontextrestored = EventTarget.handlerAccessor(Svg, "contextrestored");
    pub const oncuechange = EventTarget.handlerAccessor(Svg, "cuechange");
    pub const ondblclick = EventTarget.handlerAccessor(Svg, "dblclick");
    pub const ondrag = EventTarget.handlerAccessor(Svg, "drag");
    pub const ondragend = EventTarget.handlerAccessor(Svg, "dragend");
    pub const ondragenter = EventTarget.handlerAccessor(Svg, "dragenter");
    pub const ondragleave = EventTarget.handlerAccessor(Svg, "dragleave");
    pub const ondragover = EventTarget.handlerAccessor(Svg, "dragover");
    pub const ondragstart = EventTarget.handlerAccessor(Svg, "dragstart");
    pub const ondrop = EventTarget.handlerAccessor(Svg, "drop");
    pub const ondurationchange = EventTarget.handlerAccessor(Svg, "durationchange");
    pub const onemptied = EventTarget.handlerAccessor(Svg, "emptied");
    pub const onended = EventTarget.handlerAccessor(Svg, "ended");
    pub const onerror = EventTarget.handlerAccessor(Svg, "error");
    pub const onfocus = EventTarget.handlerAccessor(Svg, "focus");
    pub const onformdata = EventTarget.handlerAccessor(Svg, "formdata");
    pub const oninput = EventTarget.handlerAccessor(Svg, "input");
    pub const oninvalid = EventTarget.handlerAccessor(Svg, "invalid");
    pub const onkeydown = EventTarget.handlerAccessor(Svg, "keydown");
    pub const onkeypress = EventTarget.handlerAccessor(Svg, "keypress");
    pub const onkeyup = EventTarget.handlerAccessor(Svg, "keyup");
    pub const onload = EventTarget.handlerAccessor(Svg, "load");
    pub const onloadeddata = EventTarget.handlerAccessor(Svg, "loadeddata");
    pub const onloadedmetadata = EventTarget.handlerAccessor(Svg, "loadedmetadata");
    pub const onloadstart = EventTarget.handlerAccessor(Svg, "loadstart");
    pub const onmousedown = EventTarget.handlerAccessor(Svg, "mousedown");
    pub const onmouseenter = EventTarget.handlerAccessor(Svg, "mouseenter");
    pub const onmouseleave = EventTarget.handlerAccessor(Svg, "mouseleave");
    pub const onmousemove = EventTarget.handlerAccessor(Svg, "mousemove");
    pub const onmouseout = EventTarget.handlerAccessor(Svg, "mouseout");
    pub const onmouseover = EventTarget.handlerAccessor(Svg, "mouseover");
    pub const onmouseup = EventTarget.handlerAccessor(Svg, "mouseup");
    pub const onmousewheel = EventTarget.handlerAccessor(Svg, "mousewheel");
    pub const onpause = EventTarget.handlerAccessor(Svg, "pause");
    pub const onplay = EventTarget.handlerAccessor(Svg, "play");
    pub const onplaying = EventTarget.handlerAccessor(Svg, "playing");
    pub const onprogress = EventTarget.handlerAccessor(Svg, "progress");
    pub const onratechange = EventTarget.handlerAccessor(Svg, "ratechange");
    pub const onreset = EventTarget.handlerAccessor(Svg, "reset");
    pub const onresize = EventTarget.handlerAccessor(Svg, "resize");
    pub const onscroll = EventTarget.handlerAccessor(Svg, "scroll");
    pub const onscrollend = EventTarget.handlerAccessor(Svg, "scrollend");
    pub const onsecuritypolicyviolation = EventTarget.handlerAccessor(Svg, "securitypolicyviolation");
    pub const onseeked = EventTarget.handlerAccessor(Svg, "seeked");
    pub const onseeking = EventTarget.handlerAccessor(Svg, "seeking");
    pub const onselect = EventTarget.handlerAccessor(Svg, "select");
    pub const onslotchange = EventTarget.handlerAccessor(Svg, "slotchange");
    pub const onstalled = EventTarget.handlerAccessor(Svg, "stalled");
    pub const onsubmit = EventTarget.handlerAccessor(Svg, "submit");
    pub const onsuspend = EventTarget.handlerAccessor(Svg, "suspend");
    pub const ontimeupdate = EventTarget.handlerAccessor(Svg, "timeupdate");
    pub const ontoggle = EventTarget.handlerAccessor(Svg, "toggle");
    pub const onvolumechange = EventTarget.handlerAccessor(Svg, "volumechange");
    pub const onwaiting = EventTarget.handlerAccessor(Svg, "waiting");
    pub const onwebkitanimationend = EventTarget.handlerAccessor(Svg, "webkitanimationend");
    pub const onwebkitanimationiteration = EventTarget.handlerAccessor(Svg, "webkitanimationiteration");
    pub const onwebkitanimationstart = EventTarget.handlerAccessor(Svg, "webkitanimationstart");
    pub const onwebkittransitionend = EventTarget.handlerAccessor(Svg, "webkittransitionend");
    pub const onwheel = EventTarget.handlerAccessor(Svg, "wheel");
    pub const onauxclick = EventTarget.handlerAccessor(Svg, "auxclick");
    pub const ongotpointercapture = EventTarget.handlerAccessor(Svg, "gotpointercapture");
    pub const onlostpointercapture = EventTarget.handlerAccessor(Svg, "lostpointercapture");
    pub const onpointerdown = EventTarget.handlerAccessor(Svg, "pointerdown");
    pub const onpointermove = EventTarget.handlerAccessor(Svg, "pointermove");
    pub const onpointerup = EventTarget.handlerAccessor(Svg, "pointerup");
    pub const onpointercancel = EventTarget.handlerAccessor(Svg, "pointercancel");
    pub const onpointerover = EventTarget.handlerAccessor(Svg, "pointerover");
    pub const onpointerout = EventTarget.handlerAccessor(Svg, "pointerout");
    pub const onpointerenter = EventTarget.handlerAccessor(Svg, "pointerenter");
    pub const onpointerleave = EventTarget.handlerAccessor(Svg, "pointerleave");
    pub const onselectstart = EventTarget.handlerAccessor(Svg, "selectstart");
    pub const onselectionchange = EventTarget.handlerAccessor(Svg, "selectionchange");
    pub const onanimationcancel = EventTarget.handlerAccessor(Svg, "animationcancel");
    pub const onanimationend = EventTarget.handlerAccessor(Svg, "animationend");
    pub const onanimationiteration = EventTarget.handlerAccessor(Svg, "animationiteration");
    pub const onanimationstart = EventTarget.handlerAccessor(Svg, "animationstart");
    pub const ontransitionrun = EventTarget.handlerAccessor(Svg, "transitionrun");
    pub const ontransitionstart = EventTarget.handlerAccessor(Svg, "transitionstart");
    pub const ontransitionend = EventTarget.handlerAccessor(Svg, "transitionend");
    pub const ontransitioncancel = EventTarget.handlerAccessor(Svg, "transitioncancel");
    pub const onbeforexrselect = EventTarget.handlerAccessor(Svg, "beforexrselect");
    pub const oncopy = EventTarget.handlerAccessor(Svg, "copy");
    pub const oncut = EventTarget.handlerAccessor(Svg, "cut");
    pub const onpaste = EventTarget.handlerAccessor(Svg, "paste");
    pub const dataset = bridge.accessor(forward.getDataset, null, .{});
    pub const nonce = bridge.accessor(forward.getNonce, forward.setNonce, .{ .ce_reactions = true });
    pub const autofocus = bridge.accessor(forward.getAutofocus, forward.setAutofocus, .{ .ce_reactions = true });
    pub const tabIndex = bridge.accessor(forward.getTabIndex, forward.setTabIndex, .{ .ce_reactions = true });
    pub const style = bridge.accessor(forward.getOrCreateStyle, forward.setStyle, .{ .ce_reactions = true });
    pub const attributeStyleMap = bridge.accessor(forward.attributeStyleMap, null, .{});
    pub const blur = bridge.function(forward.blur, .{});
    pub const focus = bridge.function(forward.focus, .{});
    pub const onscrollsnapchange = EventTarget.handlerAccessor(Svg, "scrollsnapchange");
    pub const onscrollsnapchanging = EventTarget.handlerAccessor(Svg, "scrollsnapchanging");
    pub const focusGroup = bridge.accessor(forward.getFocusGroup, forward.setFocusGroup, .{ .ce_reactions = true });
    pub const focusGroupStart = Element.Reflect(Svg).boolean("focusgroupstart");
    pub const onpointerrawupdate = EventTarget.handlerAccessor(Svg, "pointerrawupdate");
};

const testing = @import("../../../testing.zig");
test "WebApi: Svg" {
    try testing.htmlRunner("element/svg", .{});
}
