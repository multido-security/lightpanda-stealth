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

const js = @import("../js/js.zig");
const Frame = @import("../Frame.zig");

const Fetch = @import("net/Fetch.zig");
const Request = @import("net/Request.zig");

// https://fetch.spec.whatwg.org/#dom-window-fetchlater
const FetchLaterResult = @This();

_activated: bool,

/// Like navigator.sendBeacon, only sent if --load-resources beacon is set, and
/// then right away: the spec lets the browser activate a deferred fetch at any
/// time, and a page doesn't outlive its session long enough to defer it.
pub fn fetchLater(input: Request.Input, init_: ?js.Value, frame: *Frame) !*FetchLaterResult {
    const exec = &frame.js.execution;
    var opts: ?Request.InitOpts = null;
    if (init_) |value| {
        if (value.isNullOrUndefined() == false) {
            opts = try value.toZig(Request.InitOpts);
            const activate_after = try value.toObject().get("activateAfter");
            if (activate_after.isUndefined() == false and try activate_after.toF64() < 0) {
                return error.RangeError;
            }
        }
    }

    const activated = frame._session.load_resources.beacon;
    if (activated) {
        const promise = try Fetch.init(input, opts, exec);
        promise.markAsHandled();
    } else {
        frame.page.status.noteSkipped(.beacon);
    }
    return frame._factory.create(FetchLaterResult{ ._activated = activated });
}

fn getActivated(self: *const FetchLaterResult) bool {
    return self._activated;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(FetchLaterResult);

    pub const Meta = struct {
        pub const name = "FetchLaterResult";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const activated = bridge.accessor(FetchLaterResult.getActivated, null, .{});
};
