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

// https://html.spec.whatwg.org/multipage/worklets.html#worklet
//
// No worklet global scope runs: a module never loads.

const js = @import("../js/js.zig");
const Frame = @import("../Frame.zig");

const DOMException = @import("DOMException.zig");

const Worklet = @This();

_type: Type,

pub const Type = enum(u8) {
    audio,
};

pub fn Subtype(comptime tag: Type) type {
    return switch (tag) {
        .audio => AudioWorklet,
    };
}

fn addModule(_: *Worklet, _: []const u8, _: ?js.Value, frame: *Frame) js.Promise {
    const resolver = frame.js.local.?.createPromiseResolver();
    resolver.reject("Worklet.addModule", DOMException.init("Unable to load a worklet's module.", "AbortError"));
    return resolver.promise();
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(Worklet);

    pub const Meta = struct {
        pub const name = "Worklet";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const addModule = bridge.function(Worklet.addModule, .{});
};

pub const AudioWorklet = struct {
    pub const Proto = Worklet;
    _proto: *Worklet,

    pub const JsApi = struct {
        pub const bridge = js.Bridge(AudioWorklet);

        pub const Meta = struct {
            pub const name = "AudioWorklet";
            pub var class_id: bridge.ClassId = undefined;
        };
    };
};
