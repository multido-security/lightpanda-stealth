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

const js = @import("../../js/js.zig");

const VideoPlaybackQuality = @This();

// No frame is ever decoded, so every count stays 0.
_creation_time: f64,

fn getCreationTime(self: *const VideoPlaybackQuality) f64 {
    return self._creation_time;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(VideoPlaybackQuality);

    pub const Meta = struct {
        pub const name = "VideoPlaybackQuality";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const creationTime = bridge.accessor(VideoPlaybackQuality.getCreationTime, null, .{});
    pub const totalVideoFrames = bridge.fixed(0, .{});
    pub const droppedVideoFrames = bridge.fixed(0, .{});
    pub const corruptedVideoFrames = bridge.fixed(0, .{});
};
