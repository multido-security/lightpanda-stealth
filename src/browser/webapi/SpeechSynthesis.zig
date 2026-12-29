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

const std = @import("std");
const lp = @import("lightpanda");
const js = @import("../js/js.zig");

const Event = @import("Event.zig");
const EventTarget = @import("EventTarget.zig");

const log = lp.log;

const Execution = js.Execution;

pub fn registerTypes() []const type {
    return &.{ SpeechSynthesis, SpeechSynthesisUtterance, SpeechSynthesisVoice };
}

// https://webaudio.github.io/web-speech-api/#tts-section
//
// Google Chrome's voices on a desktop without local ones (Linux without
// speech-dispatcher): the network voices its bundled Google TTS extension
// provides. As in Chrome they load asynchronously: getVoices() is empty until
// the voiceschanged event a moment after speechSynthesis is first used.
// Nothing is ever spoken.
const SpeechSynthesis = @This();

pub const Proto = EventTarget;

_proto: *EventTarget,
_paused: bool = false,
_voices: []const *SpeechSynthesisVoice = &.{},

// Google Chrome 155's, in its order; the first is the default.
const google_voices = [_]struct { []const u8, []const u8 }{
    .{ "Google Deutsch", "de-DE" },
    .{ "Google US English", "en-US" },
    .{ "Google UK English Female", "en-GB" },
    .{ "Google UK English Male", "en-GB" },
    .{ "Google espa\u{f1}ol", "es-ES" },
    .{ "Google espa\u{f1}ol de Estados Unidos", "es-US" },
    .{ "Google fran\u{e7}ais", "fr-FR" },
    .{ "Google \u{939}\u{93f}\u{928}\u{94d}\u{926}\u{940}", "hi-IN" },
    .{ "Google Bahasa Indonesia", "id-ID" },
    .{ "Google italiano", "it-IT" },
    .{ "Google \u{65e5}\u{672c}\u{8a9e}", "ja-JP" },
    .{ "Google \u{d55c}\u{ad6d}\u{c758}", "ko-KR" },
    .{ "Google Nederlands", "nl-NL" },
    .{ "Google polski", "pl-PL" },
    .{ "Google portugu\u{ea}s do Brasil", "pt-BR" },
    .{ "Google \u{440}\u{443}\u{441}\u{441}\u{43a}\u{438}\u{439}", "ru-RU" },
    // Chrome joins these two with a no-break space.
    .{ "Google\u{a0}\u{666e}\u{901a}\u{8bdd}\u{ff08}\u{4e2d}\u{56fd}\u{5927}\u{9646}\u{ff09}", "zh-CN" },
    .{ "Google\u{a0}\u{7ca4}\u{8a9e}\u{ff08}\u{9999}\u{6e2f}\u{ff09}", "zh-HK" },
    .{ "Google \u{570b}\u{8a9e}\u{ff08}\u{81fa}\u{7063}\u{ff09}", "zh-TW" },
};

// How long Chrome takes to load its voice list.
const voices_load_ms = 30;

pub fn init(exec: *Execution) !*SpeechSynthesis {
    const self = try exec._factory.eventTarget(SpeechSynthesis{ ._proto = undefined });

    const callback = try exec.page_arena.create(VoicesLoaded);
    callback.* = .{ .exec = exec, .synthesis = self };
    try exec._scheduler.add(callback, VoicesLoaded.run, voices_load_ms, .{
        .name = "SpeechSynthesis.voiceschanged",
    });
    return self;
}

const VoicesLoaded = struct {
    exec: *const Execution,
    synthesis: *SpeechSynthesis,

    fn run(ctx: *anyopaque) !?u32 {
        const self: *VoicesLoaded = @ptrCast(@alignCast(ctx));
        self.load() catch |err| {
            log.debug(.app, "speech voices", .{ .err = err });
        };
        return null;
    }

    fn load(self: *VoicesLoaded) !void {
        const exec = self.exec;
        const voices = try exec.page_arena.alloc(*SpeechSynthesisVoice, google_voices.len);
        for (google_voices, voices, 0..) |v, *voice, i| {
            voice.* = try exec._factory.create(SpeechSynthesisVoice{
                ._name = v[0],
                ._lang = v[1],
                ._default = i == 0,
            });
        }
        self.synthesis._voices = voices;

        const target = self.synthesis.asEventTarget();
        if (exec.hasDirectListeners(target, "voiceschanged")) {
            const event = try Event.initTrusted(.wrap("voiceschanged"), .{}, exec.page);
            try exec.dispatch(target, event, .{ .context = "speech voices" });
        }
    }
};

pub fn asEventTarget(self: *SpeechSynthesis) *EventTarget {
    return self._proto;
}

fn getPending(_: *const SpeechSynthesis) bool {
    return false;
}

fn getSpeaking(_: *const SpeechSynthesis) bool {
    return false;
}

fn getPaused(self: *const SpeechSynthesis) bool {
    return self._paused;
}

fn getVoices(self: *const SpeechSynthesis) []const *SpeechSynthesisVoice {
    return self._voices;
}

fn speak(_: *const SpeechSynthesis, _: *SpeechSynthesisUtterance) void {}

fn cancel(_: *const SpeechSynthesis) void {}

fn pause(self: *SpeechSynthesis) void {
    self._paused = true;
}

fn @"resume"(self: *SpeechSynthesis) void {
    self._paused = false;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(SpeechSynthesis);

    pub const Meta = struct {
        pub const name = "SpeechSynthesis";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const pending = bridge.accessor(SpeechSynthesis.getPending, null, .{});
    pub const speaking = bridge.accessor(SpeechSynthesis.getSpeaking, null, .{});
    pub const paused = bridge.accessor(SpeechSynthesis.getPaused, null, .{});
    pub const onvoiceschanged = EventTarget.handlerAccessor(SpeechSynthesis, "voiceschanged");
    pub const cancel = bridge.function(SpeechSynthesis.cancel, .{});
    pub const getVoices = bridge.function(SpeechSynthesis.getVoices, .{});
    pub const pause = bridge.function(SpeechSynthesis.pause, .{});
    pub const @"resume" = bridge.function(SpeechSynthesis.@"resume", .{});
    pub const speak = bridge.function(SpeechSynthesis.speak, .{});
};

pub const SpeechSynthesisVoice = struct {
    _name: []const u8,
    _lang: []const u8,
    _default: bool = false,

    fn getName(self: *const SpeechSynthesisVoice) []const u8 {
        return self._name;
    }

    fn getLang(self: *const SpeechSynthesisVoice) []const u8 {
        return self._lang;
    }

    // Network voices.
    fn getLocalService(_: *const SpeechSynthesisVoice) bool {
        return false;
    }

    fn getDefault(self: *const SpeechSynthesisVoice) bool {
        return self._default;
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(SpeechSynthesisVoice);

        pub const Meta = struct {
            pub const name = "SpeechSynthesisVoice";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const voiceURI = bridge.accessor(SpeechSynthesisVoice.getName, null, .{});
        pub const name = bridge.accessor(SpeechSynthesisVoice.getName, null, .{});
        pub const lang = bridge.accessor(SpeechSynthesisVoice.getLang, null, .{});
        pub const localService = bridge.accessor(SpeechSynthesisVoice.getLocalService, null, .{});
        pub const default = bridge.accessor(SpeechSynthesisVoice.getDefault, null, .{});
    };
};

pub const SpeechSynthesisUtterance = struct {
    pub const Proto = EventTarget;

    _proto: *EventTarget,
    _text: []const u8,
    _lang: []const u8 = "",
    _voice: ?*SpeechSynthesisVoice = null,
    _volume: f64 = 1,
    _rate: f64 = 1,
    _pitch: f64 = 1,

    pub fn init(text: ?[]const u8, exec: *Execution) !*SpeechSynthesisUtterance {
        return exec._factory.eventTarget(SpeechSynthesisUtterance{
            ._proto = undefined,
            ._text = try exec.page_arena.dupe(u8, text orelse ""),
        });
    }

    pub fn asEventTarget(self: *SpeechSynthesisUtterance) *EventTarget {
        return self._proto;
    }

    fn getText(self: *const SpeechSynthesisUtterance) []const u8 {
        return self._text;
    }

    fn setText(self: *SpeechSynthesisUtterance, value: []const u8, exec: *Execution) !void {
        self._text = try exec.page_arena.dupe(u8, value);
    }

    fn getLang(self: *const SpeechSynthesisUtterance) []const u8 {
        return self._lang;
    }

    fn setLang(self: *SpeechSynthesisUtterance, value: []const u8, exec: *Execution) !void {
        self._lang = try exec.page_arena.dupe(u8, value);
    }

    fn getVoice(self: *const SpeechSynthesisUtterance) ?*SpeechSynthesisVoice {
        return self._voice;
    }

    fn setVoice(self: *SpeechSynthesisUtterance, value: ?*SpeechSynthesisVoice) void {
        self._voice = value;
    }

    fn getVolume(self: *const SpeechSynthesisUtterance) f64 {
        return self._volume;
    }

    fn setVolume(self: *SpeechSynthesisUtterance, value: f64) void {
        self._volume = clamp(value, 0, 1);
    }

    fn getRate(self: *const SpeechSynthesisUtterance) f64 {
        return self._rate;
    }

    fn setRate(self: *SpeechSynthesisUtterance, value: f64) void {
        self._rate = clamp(value, 0.1, 10);
    }

    fn getPitch(self: *const SpeechSynthesisUtterance) f64 {
        return self._pitch;
    }

    fn setPitch(self: *SpeechSynthesisUtterance, value: f64) void {
        self._pitch = clamp(value, 0, 2);
    }

    fn clamp(value: f64, min: f64, max: f64) f64 {
        return @max(min, @min(max, value));
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(SpeechSynthesisUtterance);

        pub const Meta = struct {
            pub const name = "SpeechSynthesisUtterance";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const constructor = bridge.constructor(SpeechSynthesisUtterance.init, .{});
        pub const text = bridge.accessor(SpeechSynthesisUtterance.getText, SpeechSynthesisUtterance.setText, .{});
        pub const lang = bridge.accessor(SpeechSynthesisUtterance.getLang, SpeechSynthesisUtterance.setLang, .{});
        pub const voice = bridge.accessor(SpeechSynthesisUtterance.getVoice, SpeechSynthesisUtterance.setVoice, .{});
        pub const volume = bridge.accessor(SpeechSynthesisUtterance.getVolume, SpeechSynthesisUtterance.setVolume, .{});
        pub const rate = bridge.accessor(SpeechSynthesisUtterance.getRate, SpeechSynthesisUtterance.setRate, .{});
        pub const pitch = bridge.accessor(SpeechSynthesisUtterance.getPitch, SpeechSynthesisUtterance.setPitch, .{});
        pub const onstart = EventTarget.handlerAccessor(SpeechSynthesisUtterance, "start");
        pub const onend = EventTarget.handlerAccessor(SpeechSynthesisUtterance, "end");
        pub const onerror = EventTarget.handlerAccessor(SpeechSynthesisUtterance, "error");
        pub const onpause = EventTarget.handlerAccessor(SpeechSynthesisUtterance, "pause");
        pub const onresume = EventTarget.handlerAccessor(SpeechSynthesisUtterance, "resume");
        pub const onmark = EventTarget.handlerAccessor(SpeechSynthesisUtterance, "mark");
        pub const onboundary = EventTarget.handlerAccessor(SpeechSynthesisUtterance, "boundary");
    };
};
