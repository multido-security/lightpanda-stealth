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

// https://webmachinelearning.github.io/writing-assistance-apis/,
// https://webmachinelearning.github.io/translation-api/ and
// https://webmachinelearning.github.io/prompt-api/
//
// A desktop Chrome that hasn't downloaded the on-device models: they are
// "downloadable", and downloading one takes a user gesture. Only language
// detection's model ships with the browser.

const std = @import("std");
const js = @import("../js/js.zig");

const DOMException = @import("DOMException.zig");
const EventTarget = @import("EventTarget.zig");
const PermissionsPolicy = @import("PermissionsPolicy.zig");

const Execution = js.Execution;

pub fn registerTypes() []const type {
    return &.{ Summarizer, Translator, LanguageDetector, LanguageModel };
}

const needs_gesture = "Requires a user gesture when availability is \"downloading\" or \"downloadable\".";

fn rejectNeedsGesture(exec: *const Execution) js.Promise {
    const resolver = exec.js.local.?.createPromiseResolver();
    resolver.reject("BuiltinAI.create", DOMException.init(needs_gesture, "NotAllowedError"));
    return resolver.promise();
}

fn resolveString(exec: *const Execution, value: []const u8) !js.Promise {
    return exec.js.local.?.resolvePromise(value);
}

// Each API is a policy-controlled feature allowed for "self": an iframe
// cross-origin to its parent has none of them unless its allow attribute
// grants it, and then availability() is "unavailable".
fn policyAllows(exec: *const Execution, comptime feature: []const u8) bool {
    const frame = PermissionsPolicy.executionFrame(exec) orelse return true;
    return PermissionsPolicy.frameAllows(frame, feature);
}

fn resolveAvailability(exec: *const Execution, comptime feature: []const u8, value: []const u8) !js.Promise {
    return resolveString(exec, if (policyAllows(exec, feature)) value else "unavailable");
}

// An options dictionary: undefined and null are empty, anything else that
// isn't an object is the wrong type.
fn optionsObject(value: ?js.Value, comptime operation: []const u8, comptime dictionary: []const u8, exec: *const Execution) !?js.Object {
    const v = value orelse return null;
    if (v.isNullOrUndefined()) {
        return null;
    }
    if (!v.isObject()) {
        return exec.js.fail(error.TypeError, operation ++ "The provided value is not of type '" ++ dictionary ++ "'.", .{});
    }
    return v.toObject();
}

// Checks an optional enum member of an options dictionary.
fn checkEnum(options: ?js.Object, comptime member: []const u8, comptime values: []const []const u8, comptime operation: []const u8, comptime dictionary: []const u8, comptime enum_name: []const u8, exec: *const Execution) !void {
    const obj = options orelse return;
    const value = try obj.get(member);
    if (value.isUndefined()) {
        return;
    }
    const text = try value.toStringSlice();
    inline for (values) |allowed| {
        if (std.mem.eql(u8, text, allowed)) return;
    }
    return exec.js.fail(error.TypeError, operation ++ "Failed to read the '" ++ member ++ "' property from '" ++ dictionary ++ "': The provided value '{s}' is not a valid enum value of type " ++ enum_name ++ ".", .{text});
}

// A required DOMString member.
fn requireMember(obj: js.Object, comptime member: []const u8, comptime operation: []const u8, comptime dictionary: []const u8, exec: *const Execution) ![]const u8 {
    const value = try obj.get(member);
    if (value.isUndefined()) {
        return exec.js.fail(error.TypeError, operation ++ "Failed to read the '" ++ member ++ "' property from '" ++ dictionary ++ "': Required member is undefined.", .{});
    }
    return value.toStringSlice();
}

pub const Summarizer = struct {
    _pad: bool = false,

    const summarizer_types = &[_][]const u8{ "tldr", "teaser", "key-points", "headline" };
    const formats = &[_][]const u8{ "plain-text", "markdown" };
    const lengths = &[_][]const u8{ "short", "medium", "long" };

    fn checkOptions(value: ?js.Value, comptime operation: []const u8, exec: *const Execution) !void {
        const prefix = "Failed to execute '" ++ operation ++ "' on 'Summarizer': ";
        const options = try optionsObject(value, prefix, "SummarizerCreateCoreOptions", exec);
        try checkEnum(options, "format", formats, prefix, "SummarizerCreateCoreOptions", "SummarizerFormat", exec);
        try checkEnum(options, "length", lengths, prefix, "SummarizerCreateCoreOptions", "SummarizerLength", exec);
        try checkEnum(options, "type", summarizer_types, prefix, "SummarizerCreateCoreOptions", "SummarizerType", exec);
    }

    fn availability(options: ?js.Value, exec: *const Execution) !js.Promise {
        try checkOptions(options, "availability", exec);
        return resolveAvailability(exec, "summarizer", "downloadable");
    }

    fn create(options: ?js.Value, exec: *const Execution) !js.Promise {
        try checkOptions(options, "create", exec);
        return rejectNeedsGesture(exec);
    }

    fn none(_: *const Summarizer) ?*Summarizer {
        return null;
    }

    fn getQuota(_: *const Summarizer) f64 {
        return 0;
    }

    fn ignore0(_: *const Summarizer) void {}

    fn rejected(_: *const Summarizer, _: ?js.Value, exec: *const Execution) js.Promise {
        return rejectNeedsGesture(exec);
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(Summarizer);

        pub const Meta = struct {
            pub const name = "Summarizer";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const availability = bridge.function(Summarizer.availability, .{ .static = true, .length = 0 });
        pub const create = bridge.function(Summarizer.create, .{ .static = true, .length = 0 });
        pub const sharedContext = bridge.accessor(Summarizer.none, null, .{});
        pub const @"type" = bridge.accessor(Summarizer.none, null, .{});
        pub const format = bridge.accessor(Summarizer.none, null, .{});
        pub const length = bridge.accessor(Summarizer.none, null, .{});
        pub const expectedInputLanguages = bridge.accessor(Summarizer.none, null, .{});
        pub const expectedContextLanguages = bridge.accessor(Summarizer.none, null, .{});
        pub const outputLanguage = bridge.accessor(Summarizer.none, null, .{});
        pub const inputQuota = bridge.accessor(Summarizer.getQuota, null, .{});
        pub const destroy = bridge.function(Summarizer.ignore0, .{});
        pub const measureInputUsage = bridge.function(Summarizer.rejected, .{ .length = 1 });
        pub const summarize = bridge.function(Summarizer.rejected, .{ .length = 1 });
        pub const summarizeStreaming = bridge.function(Summarizer.rejected, .{ .length = 1 });
    };
};

pub const Translator = struct {
    _pad: bool = false,

    // The pairs Chrome's on-device translation covers: English to and from
    // these.
    const languages = std.StaticStringMap(void).initComptime(.{
        .{"ar"}, .{"bg"}, .{"bn"}, .{"cs"},      .{"da"}, .{"de"}, .{"el"}, .{"es"}, .{"fi"},
        .{"fr"}, .{"hi"}, .{"hr"}, .{"hu"},      .{"id"}, .{"it"}, .{"iw"}, .{"he"}, .{"ja"},
        .{"kn"}, .{"ko"}, .{"lt"}, .{"mr"},      .{"nl"}, .{"no"}, .{"pl"}, .{"pt"}, .{"ro"},
        .{"ru"}, .{"sk"}, .{"sl"}, .{"sv"},      .{"ta"}, .{"te"}, .{"th"}, .{"tr"}, .{"uk"},
        .{"vi"}, .{"zh"}, .{"en"}, .{"zh-Hant"},
    });

    fn primary(tag: []const u8) []const u8 {
        if (std.mem.eql(u8, tag, "zh-Hant")) return tag;
        return tag[0 .. std.mem.findAny(u8, tag, "-_") orelse tag.len];
    }

    fn pairAvailability(options: js.Value, comptime operation: []const u8, exec: *const Execution) ![]const u8 {
        const prefix = "Failed to execute '" ++ operation ++ "' on 'Translator': ";
        const obj = try optionsObject(options, prefix, "TranslatorCreateCoreOptions", exec) orelse {
            return exec.js.fail(error.TypeError, prefix ++ "Failed to read the 'sourceLanguage' property from 'TranslatorCreateCoreOptions': Required member is undefined.", .{});
        };
        const source = primary(try requireMember(obj, "sourceLanguage", prefix, "TranslatorCreateCoreOptions", exec));
        const target = primary(try requireMember(obj, "targetLanguage", prefix, "TranslatorCreateCoreOptions", exec));
        const english = std.mem.eql(u8, source, "en") or std.mem.eql(u8, target, "en");
        if (std.mem.eql(u8, source, target) or !english or !languages.has(source) or !languages.has(target)) {
            return "unavailable";
        }
        return "downloadable";
    }

    fn availability(options: js.Value, exec: *const Execution) !js.Promise {
        return resolveAvailability(exec, "translator", try pairAvailability(options, "availability", exec));
    }

    fn create(options: js.Value, exec: *const Execution) !js.Promise {
        const state = try pairAvailability(options, "create", exec);
        if (std.mem.eql(u8, state, "unavailable")) {
            const resolver = exec.js.local.?.createPromiseResolver();
            resolver.reject("Translator.create", DOMException.init("Unable to create translator for the given source and target language.", "NotSupportedError"));
            return resolver.promise();
        }
        return rejectNeedsGesture(exec);
    }

    fn getQuota(_: *const Translator) f64 {
        return 0;
    }

    fn empty(_: *const Translator) []const u8 {
        return "";
    }

    fn ignore0(_: *const Translator) void {}

    fn rejected(_: *const Translator, _: ?js.Value, exec: *const Execution) js.Promise {
        return rejectNeedsGesture(exec);
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(Translator);

        pub const Meta = struct {
            pub const name = "Translator";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const availability = bridge.function(Translator.availability, .{ .static = true });
        pub const create = bridge.function(Translator.create, .{ .static = true });
        pub const inputQuota = bridge.accessor(Translator.getQuota, null, .{});
        pub const sourceLanguage = bridge.accessor(Translator.empty, null, .{});
        pub const targetLanguage = bridge.accessor(Translator.empty, null, .{});
        pub const destroy = bridge.function(Translator.ignore0, .{});
        pub const measureInputUsage = bridge.function(Translator.rejected, .{ .length = 1 });
        pub const translate = bridge.function(Translator.rejected, .{ .length = 1 });
        pub const translateStreaming = bridge.function(Translator.rejected, .{ .length = 1 });
    };
};

// Available without a download. It recognizes no language: everything is
// "und", as Chrome answers for text too short to tell.
pub const LanguageDetector = struct {
    _destroyed: bool = false,

    fn availability(_: ?js.Value, exec: *const Execution) !js.Promise {
        return resolveAvailability(exec, "language-detector", "available");
    }

    fn create(_: ?js.Value, exec: *const Execution) !js.Promise {
        const detector = try exec._factory.create(LanguageDetector{});
        return exec.js.local.?.resolvePromise(detector);
    }

    fn getExpectedInputLanguages(_: *const LanguageDetector) ?[]const []const u8 {
        return null;
    }

    fn getQuota(_: *const LanguageDetector) f64 {
        return std.math.inf(f64);
    }

    fn destroy(self: *LanguageDetector) void {
        self._destroyed = true;
    }

    fn destroyedError(exec: *const Execution) js.Promise {
        const resolver = exec.js.local.?.createPromiseResolver();
        resolver.reject("LanguageDetector", DOMException.init("The model execution session has been destroyed.", "InvalidStateError"));
        return resolver.promise();
    }

    fn detect(self: *const LanguageDetector, _: []const u8, _: ?js.Value, exec: *const Execution) !js.Promise {
        if (self._destroyed) {
            return destroyedError(exec);
        }
        const local = exec.js.local.?;
        const result = local.newObject();
        _ = try result.set("detectedLanguage", "und", .{});
        _ = try result.set("confidence", @as(f64, 1), .{});
        const list = local.newArray(1);
        _ = try list.set(0, result, .{});
        return local.resolvePromise(list);
    }

    fn measureInputUsage(self: *const LanguageDetector, _: []const u8, _: ?js.Value, exec: *const Execution) !js.Promise {
        if (self._destroyed) {
            return destroyedError(exec);
        }
        return exec.js.local.?.resolvePromise(@as(f64, 0));
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(LanguageDetector);

        pub const Meta = struct {
            pub const name = "LanguageDetector";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const availability = bridge.function(LanguageDetector.availability, .{ .static = true, .length = 0 });
        pub const create = bridge.function(LanguageDetector.create, .{ .static = true, .length = 0 });
        pub const expectedInputLanguages = bridge.accessor(LanguageDetector.getExpectedInputLanguages, null, .{});
        pub const inputQuota = bridge.accessor(LanguageDetector.getQuota, null, .{});
        pub const destroy = bridge.function(LanguageDetector.destroy, .{});
        pub const detect = bridge.function(LanguageDetector.detect, .{});
        pub const measureInputUsage = bridge.function(LanguageDetector.measureInputUsage, .{});
    };
};

pub const LanguageModel = struct {
    pub const Proto = EventTarget;
    _proto: *EventTarget,

    pub fn asEventTarget(self: *LanguageModel) *EventTarget {
        return self._proto;
    }

    fn availability(_: ?js.Value, exec: *const Execution) !js.Promise {
        return resolveAvailability(exec, "language-model", "downloadable");
    }

    fn create(_: ?js.Value, exec: *const Execution) js.Promise {
        return rejectNeedsGesture(exec);
    }

    fn getNumber(_: *const LanguageModel) f64 {
        return 0;
    }

    fn ignore0(_: *const LanguageModel) void {}

    fn rejected(_: *const LanguageModel, _: ?js.Value, exec: *const Execution) js.Promise {
        return rejectNeedsGesture(exec);
    }

    fn rejected0(_: *const LanguageModel, exec: *const Execution) js.Promise {
        return rejectNeedsGesture(exec);
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(LanguageModel);

        pub const Meta = struct {
            pub const name = "LanguageModel";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const availability = bridge.function(LanguageModel.availability, .{ .static = true, .length = 0 });
        pub const create = bridge.function(LanguageModel.create, .{ .static = true, .length = 0 });
        pub const contextUsage = bridge.accessor(LanguageModel.getNumber, null, .{});
        pub const contextWindow = bridge.accessor(LanguageModel.getNumber, null, .{});
        pub const oncontextoverflow = EventTarget.handlerAccessor(LanguageModel, "contextoverflow");
        pub const append = bridge.function(LanguageModel.rejected, .{ .length = 1 });
        pub const clone = bridge.function(LanguageModel.rejected0, .{});
        pub const destroy = bridge.function(LanguageModel.ignore0, .{});
        pub const measureContextUsage = bridge.function(LanguageModel.rejected, .{ .length = 1 });
        pub const prompt = bridge.function(LanguageModel.rejected, .{ .length = 1 });
        pub const promptStreaming = bridge.function(LanguageModel.rejected, .{ .length = 1 });
    };
};

const testing = @import("../../testing.zig");
test "WebApi: BuiltinAI" {
    try testing.htmlRunner("builtin_ai.html", .{});
}
