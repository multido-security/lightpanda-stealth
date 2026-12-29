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

// https://drafts.csswg.org/web-animations-1/#the-documenttimeline-interface
//
// document.timeline and new DocumentTimeline(): the time is the page's
// performance.now(), less the timeline's origin.

const std = @import("std");

const js = @import("../../js/js.zig");
const Frame = @import("../../Frame.zig");

pub fn registerTypes() []const type {
    return &.{ AnimationTimeline, DocumentTimeline };
}

pub const AnimationTimeline = struct {
    _type: Type,

    pub const Type = union(enum) {
        document: *DocumentTimeline,
    };

    fn getCurrentTime(self: *const AnimationTimeline, frame: *Frame) ?f64 {
        return switch (self._type) {
            .document => |timeline| timeline.currentTime(frame),
        };
    }

    // Only a progress-based (scroll) timeline has a duration.
    fn getDuration(_: *const AnimationTimeline) ?f64 {
        return null;
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(AnimationTimeline);

        pub const Meta = struct {
            pub const name = "AnimationTimeline";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const currentTime = bridge.accessor(AnimationTimeline.getCurrentTime, null, .{});
        pub const duration = bridge.accessor(AnimationTimeline.getDuration, null, .{});
    };
};

pub const DocumentTimeline = struct {
    pub const Proto = AnimationTimeline;
    _proto: *AnimationTimeline,
    // milliseconds after the page's time origin
    _origin_time: f64,

    const Options = struct {
        originTime: f64 = 0,
    };

    pub fn init(origin_time: f64, frame: *Frame) !*DocumentTimeline {
        const leaf = try frame._factory.chained(.{
            AnimationTimeline{ ._type = undefined },
            DocumentTimeline{ ._proto = undefined, ._origin_time = origin_time },
        });
        leaf._proto._type = .{ .document = leaf };
        return leaf;
    }

    fn currentTime(self: *const DocumentTimeline, frame: *Frame) ?f64 {
        return frame.window.getPerformance().now() - self._origin_time;
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(DocumentTimeline);

        pub const Meta = struct {
            pub const name = "DocumentTimeline";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const constructor = bridge.constructor(_constructor, .{});
        fn _constructor(options: ?Options, frame: *Frame) !*DocumentTimeline {
            const opts = options orelse Options{};
            return DocumentTimeline.init(opts.originTime, frame);
        }
    };
};
