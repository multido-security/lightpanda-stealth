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

// https://wicg.github.io/input-device-capabilities/
//
// event.sourceCapabilities: whether the device behind a UI event also fires
// touch events. Trusted mouse, pointer and keyboard events share one object
// per window for each answer.

const js = @import("../js/js.zig");
const Frame = @import("../Frame.zig");
const Window = @import("Window.zig");

const InputDeviceCapabilities = @This();

_fires_touch_events: bool = false,

const Init = struct {
    firesTouchEvents: bool = false,
};

fn init(options: ?Init, frame: *Frame) !*InputDeviceCapabilities {
    const opts = options orelse Init{};
    return frame._factory.create(InputDeviceCapabilities{ ._fires_touch_events = opts.firesTouchEvents });
}

// The window's shared object for trusted events.
pub fn forWindow(window: *Window, fires_touch_events: bool, frame: *Frame) !*InputDeviceCapabilities {
    const slot = &window._input_device_capabilities[@intFromBool(fires_touch_events)];
    if (slot.*) |caps| return caps;
    const caps = try frame._factory.create(InputDeviceCapabilities{ ._fires_touch_events = fires_touch_events });
    slot.* = caps;
    return caps;
}

fn getFiresTouchEvents(self: *const InputDeviceCapabilities) bool {
    return self._fires_touch_events;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(InputDeviceCapabilities);

    pub const Meta = struct {
        pub const name = "InputDeviceCapabilities";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const constructor = bridge.constructor(InputDeviceCapabilities.init, .{});
    pub const firesTouchEvents = bridge.accessor(InputDeviceCapabilities.getFiresTouchEvents, null, .{});
};
