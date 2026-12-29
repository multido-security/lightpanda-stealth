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

const lp = @import("lightpanda");

const js = @import("../../js/js.zig");
const Factory = @import("../../Factory.zig");

const Node = @import("../Node.zig");
const Element = @import("../Element.zig");
const EventTarget = @import("../EventTarget.zig");

const String = lp.String;

// https://w3c.github.io/mathml-core/#dom-mathmlelement
// The one interface every element in the MathML namespace has.
const MathML = @This();

pub const Proto = Element;
_proto_canary: if (lp.IS_DEBUG) *Element else void = undefined,
_tag_name: String, // case-preserving

pub fn asElement(self: *MathML) *Element {
    return Factory.protoOf(self);
}
pub fn asNode(self: *MathML) *Node {
    return self.asElement().asNode();
}
pub fn asEventTarget(self: *MathML) *EventTarget {
    return self.asNode().asEventTarget();
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(MathML);
    const forward = Element.Forward(MathML);

    pub const Meta = struct {
        pub const name = "MathMLElement";
        pub const constructor_after = "focusGroupStart";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const onabort = EventTarget.handlerAccessor(MathML, "abort");
    pub const onbeforeinput = EventTarget.handlerAccessor(MathML, "beforeinput");
    pub const onbeforematch = EventTarget.handlerAccessor(MathML, "beforematch");
    pub const onbeforetoggle = EventTarget.handlerAccessor(MathML, "beforetoggle");
    pub const onblur = EventTarget.handlerAccessor(MathML, "blur");
    pub const oncancel = EventTarget.handlerAccessor(MathML, "cancel");
    pub const oncanplay = EventTarget.handlerAccessor(MathML, "canplay");
    pub const oncanplaythrough = EventTarget.handlerAccessor(MathML, "canplaythrough");
    pub const onchange = EventTarget.handlerAccessor(MathML, "change");
    pub const onclick = EventTarget.handlerAccessor(MathML, "click");
    pub const onclose = EventTarget.handlerAccessor(MathML, "close");
    pub const oncommand = EventTarget.handlerAccessor(MathML, "command");
    pub const oncontentvisibilityautostatechange = EventTarget.handlerAccessor(MathML, "contentvisibilityautostatechange");
    pub const oncontextlost = EventTarget.handlerAccessor(MathML, "contextlost");
    pub const oncontextmenu = EventTarget.handlerAccessor(MathML, "contextmenu");
    pub const oncontextrestored = EventTarget.handlerAccessor(MathML, "contextrestored");
    pub const oncuechange = EventTarget.handlerAccessor(MathML, "cuechange");
    pub const ondblclick = EventTarget.handlerAccessor(MathML, "dblclick");
    pub const ondrag = EventTarget.handlerAccessor(MathML, "drag");
    pub const ondragend = EventTarget.handlerAccessor(MathML, "dragend");
    pub const ondragenter = EventTarget.handlerAccessor(MathML, "dragenter");
    pub const ondragleave = EventTarget.handlerAccessor(MathML, "dragleave");
    pub const ondragover = EventTarget.handlerAccessor(MathML, "dragover");
    pub const ondragstart = EventTarget.handlerAccessor(MathML, "dragstart");
    pub const ondrop = EventTarget.handlerAccessor(MathML, "drop");
    pub const ondurationchange = EventTarget.handlerAccessor(MathML, "durationchange");
    pub const onemptied = EventTarget.handlerAccessor(MathML, "emptied");
    pub const onended = EventTarget.handlerAccessor(MathML, "ended");
    pub const onerror = EventTarget.handlerAccessor(MathML, "error");
    pub const onfocus = EventTarget.handlerAccessor(MathML, "focus");
    pub const onformdata = EventTarget.handlerAccessor(MathML, "formdata");
    pub const oninput = EventTarget.handlerAccessor(MathML, "input");
    pub const oninvalid = EventTarget.handlerAccessor(MathML, "invalid");
    pub const onkeydown = EventTarget.handlerAccessor(MathML, "keydown");
    pub const onkeypress = EventTarget.handlerAccessor(MathML, "keypress");
    pub const onkeyup = EventTarget.handlerAccessor(MathML, "keyup");
    pub const onload = EventTarget.handlerAccessor(MathML, "load");
    pub const onloadeddata = EventTarget.handlerAccessor(MathML, "loadeddata");
    pub const onloadedmetadata = EventTarget.handlerAccessor(MathML, "loadedmetadata");
    pub const onloadstart = EventTarget.handlerAccessor(MathML, "loadstart");
    pub const onmousedown = EventTarget.handlerAccessor(MathML, "mousedown");
    pub const onmouseenter = EventTarget.handlerAccessor(MathML, "mouseenter");
    pub const onmouseleave = EventTarget.handlerAccessor(MathML, "mouseleave");
    pub const onmousemove = EventTarget.handlerAccessor(MathML, "mousemove");
    pub const onmouseout = EventTarget.handlerAccessor(MathML, "mouseout");
    pub const onmouseover = EventTarget.handlerAccessor(MathML, "mouseover");
    pub const onmouseup = EventTarget.handlerAccessor(MathML, "mouseup");
    pub const onmousewheel = EventTarget.handlerAccessor(MathML, "mousewheel");
    pub const onpause = EventTarget.handlerAccessor(MathML, "pause");
    pub const onplay = EventTarget.handlerAccessor(MathML, "play");
    pub const onplaying = EventTarget.handlerAccessor(MathML, "playing");
    pub const onprogress = EventTarget.handlerAccessor(MathML, "progress");
    pub const onratechange = EventTarget.handlerAccessor(MathML, "ratechange");
    pub const onreset = EventTarget.handlerAccessor(MathML, "reset");
    pub const onresize = EventTarget.handlerAccessor(MathML, "resize");
    pub const onscroll = EventTarget.handlerAccessor(MathML, "scroll");
    pub const onscrollend = EventTarget.handlerAccessor(MathML, "scrollend");
    pub const onsecuritypolicyviolation = EventTarget.handlerAccessor(MathML, "securitypolicyviolation");
    pub const onseeked = EventTarget.handlerAccessor(MathML, "seeked");
    pub const onseeking = EventTarget.handlerAccessor(MathML, "seeking");
    pub const onselect = EventTarget.handlerAccessor(MathML, "select");
    pub const onslotchange = EventTarget.handlerAccessor(MathML, "slotchange");
    pub const onstalled = EventTarget.handlerAccessor(MathML, "stalled");
    pub const onsubmit = EventTarget.handlerAccessor(MathML, "submit");
    pub const onsuspend = EventTarget.handlerAccessor(MathML, "suspend");
    pub const ontimeupdate = EventTarget.handlerAccessor(MathML, "timeupdate");
    pub const ontoggle = EventTarget.handlerAccessor(MathML, "toggle");
    pub const onvolumechange = EventTarget.handlerAccessor(MathML, "volumechange");
    pub const onwaiting = EventTarget.handlerAccessor(MathML, "waiting");
    pub const onwebkitanimationend = EventTarget.handlerAccessor(MathML, "webkitanimationend");
    pub const onwebkitanimationiteration = EventTarget.handlerAccessor(MathML, "webkitanimationiteration");
    pub const onwebkitanimationstart = EventTarget.handlerAccessor(MathML, "webkitanimationstart");
    pub const onwebkittransitionend = EventTarget.handlerAccessor(MathML, "webkittransitionend");
    pub const onwheel = EventTarget.handlerAccessor(MathML, "wheel");
    pub const onauxclick = EventTarget.handlerAccessor(MathML, "auxclick");
    pub const ongotpointercapture = EventTarget.handlerAccessor(MathML, "gotpointercapture");
    pub const onlostpointercapture = EventTarget.handlerAccessor(MathML, "lostpointercapture");
    pub const onpointerdown = EventTarget.handlerAccessor(MathML, "pointerdown");
    pub const onpointermove = EventTarget.handlerAccessor(MathML, "pointermove");
    pub const onpointerup = EventTarget.handlerAccessor(MathML, "pointerup");
    pub const onpointercancel = EventTarget.handlerAccessor(MathML, "pointercancel");
    pub const onpointerover = EventTarget.handlerAccessor(MathML, "pointerover");
    pub const onpointerout = EventTarget.handlerAccessor(MathML, "pointerout");
    pub const onpointerenter = EventTarget.handlerAccessor(MathML, "pointerenter");
    pub const onpointerleave = EventTarget.handlerAccessor(MathML, "pointerleave");
    pub const onselectstart = EventTarget.handlerAccessor(MathML, "selectstart");
    pub const onselectionchange = EventTarget.handlerAccessor(MathML, "selectionchange");
    pub const onanimationcancel = EventTarget.handlerAccessor(MathML, "animationcancel");
    pub const onanimationend = EventTarget.handlerAccessor(MathML, "animationend");
    pub const onanimationiteration = EventTarget.handlerAccessor(MathML, "animationiteration");
    pub const onanimationstart = EventTarget.handlerAccessor(MathML, "animationstart");
    pub const ontransitionrun = EventTarget.handlerAccessor(MathML, "transitionrun");
    pub const ontransitionstart = EventTarget.handlerAccessor(MathML, "transitionstart");
    pub const ontransitionend = EventTarget.handlerAccessor(MathML, "transitionend");
    pub const ontransitioncancel = EventTarget.handlerAccessor(MathML, "transitioncancel");
    pub const onbeforexrselect = EventTarget.handlerAccessor(MathML, "beforexrselect");
    pub const oncopy = EventTarget.handlerAccessor(MathML, "copy");
    pub const oncut = EventTarget.handlerAccessor(MathML, "cut");
    pub const onpaste = EventTarget.handlerAccessor(MathML, "paste");
    pub const dataset = bridge.accessor(forward.getDataset, null, .{});
    pub const nonce = bridge.accessor(forward.getNonce, forward.setNonce, .{ .ce_reactions = true });
    pub const autofocus = bridge.accessor(forward.getAutofocus, forward.setAutofocus, .{ .ce_reactions = true });
    pub const tabIndex = bridge.accessor(forward.getTabIndex, forward.setTabIndex, .{ .ce_reactions = true });
    pub const style = bridge.accessor(forward.getOrCreateStyle, forward.setStyle, .{ .ce_reactions = true });
    pub const attributeStyleMap = bridge.accessor(forward.attributeStyleMap, null, .{});
    pub const blur = bridge.function(forward.blur, .{});
    pub const focus = bridge.function(forward.focus, .{});
    pub const onscrollsnapchange = EventTarget.handlerAccessor(MathML, "scrollsnapchange");
    pub const onscrollsnapchanging = EventTarget.handlerAccessor(MathML, "scrollsnapchanging");
    pub const focusGroup = bridge.accessor(forward.getFocusGroup, forward.setFocusGroup, .{ .ce_reactions = true });
    pub const focusGroupStart = Element.Reflect(MathML).boolean("focusgroupstart");
    pub const onpointerrawupdate = EventTarget.handlerAccessor(MathML, "pointerrawupdate");
};

const testing = @import("../../../testing.zig");
test "WebApi: MathML" {
    try testing.htmlRunner("element/mathml.html", .{});
}
