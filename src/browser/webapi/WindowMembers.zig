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

// Window members a desktop Chrome has whose features this browser doesn't
// run: each answers as Chrome does for a page without a user gesture, a
// permission or an installed app.

const std = @import("std");
const js = @import("../js/js.zig");

const Frame = @import("../Frame.zig");
const MediaQuery = @import("../css/MediaQuery.zig");
const DOMException = @import("DOMException.zig");
const DOMRect = @import("DOMRect.zig");
const EventTarget = @import("EventTarget.zig");
const Screen = @import("Screen.zig");

const Execution = js.Execution;

pub fn registerTypes() []const type {
    return &.{
        StyleMedia,
        CrashReportContext,
        DocumentPictureInPicture,
        ScreenDetails,
        ScreenDetailed,
        FontData,
        Viewport,
        Fence,
        FencedFrameConfig,
        LaunchQueue,
        LaunchParams,
        DOMFileSystem,
        Entry,
        DirectoryEntry,
    };
}

// The window's instances, made on first use.
pub const State = struct {
    style_media: StyleMedia = .{},
    crash_report: CrashReportContext = .{},
    viewport: Viewport = .{},
    launch_queue: LaunchQueue = .{},
    picture_in_picture: ?*DocumentPictureInPicture = null,
    temporary_fs: ?*DOMFileSystem = null,
    persistent_fs: ?*DOMFileSystem = null,
};

fn rejectDom(exec: *const Execution, comptime name: []const u8, comptime message: []const u8) js.Promise {
    const resolver = exec.js.local.?.createPromiseResolver();
    resolver.reject(name, DOMException.init(message, name));
    return resolver.promise();
}

// The legacy window.styleMedia.
pub const StyleMedia = struct {
    _pad: bool = false,

    fn getType(_: *const StyleMedia) []const u8 {
        return "screen";
    }

    fn matchMedium(_: *const StyleMedia, query: ?[]const u8, frame: *Frame) bool {
        const q = query orelse return false;
        return MediaQuery.matches(q, frame.page.getViewport());
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(StyleMedia);

        pub const Meta = struct {
            pub const name = "StyleMedia";
            pub var class_id: bridge.ClassId = undefined;
            pub const no_interface_object = true;
        };

        pub const @"type" = bridge.accessor(StyleMedia.getType, null, .{});
        pub const matchMedium = bridge.function(StyleMedia.matchMedium, .{ .length = 0 });
    };
};

// https://wicg.github.io/crash-reporting/ (window.crashReport). Nothing
// crashes into a report, so only the bookkeeping is kept.
pub const CrashReportContext = struct {
    _initialized: bool = false,
    _capacity: f64 = 0,
    _used: f64 = 0,

    fn initialize(self: *CrashReportContext, length: f64, exec: *const Execution) !js.Promise {
        if (self._initialized) {
            return rejectDom(exec, "InvalidStateError", "Failed to execute 'initialize' on 'CrashReportContext': The initialize() method has already been called.");
        }
        self._initialized = true;
        self._capacity = length;
        return exec.js.local.?.resolvePromise({});
    }

    fn set(self: *CrashReportContext, key: []const u8, value: []const u8, exec: *const Execution) !void {
        if (!self._initialized) {
            return;
        }
        const size: f64 = @floatFromInt(key.len + value.len);
        if (self._used + size > self._capacity) {
            return exec.js.fail(error.NotAllowedError, "The crash report data is too large to be stored in the requested buffer.", .{});
        }
        self._used += size;
    }

    fn delete(_: *CrashReportContext, _: []const u8) void {}

    pub const JsApi = struct {
        pub const bridge = js.Bridge(CrashReportContext);

        pub const Meta = struct {
            pub const name = "CrashReportContext";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const delete = bridge.function(CrashReportContext.delete, .{});
        pub const initialize = bridge.function(CrashReportContext.initialize, .{});
        pub const set = bridge.function(CrashReportContext.set, .{});
    };
};

pub const DocumentPictureInPicture = struct {
    pub const Proto = EventTarget;
    _proto: *EventTarget,

    pub fn init(exec: *const Execution) !*DocumentPictureInPicture {
        return exec._factory.eventTarget(DocumentPictureInPicture{ ._proto = undefined });
    }

    pub fn asEventTarget(self: *DocumentPictureInPicture) *EventTarget {
        return self._proto;
    }

    // No picture-in-picture window is ever open.
    fn getWindow(_: *const DocumentPictureInPicture) ?*DocumentPictureInPicture {
        return null;
    }

    fn requestWindow(_: *const DocumentPictureInPicture, _: ?js.Value, exec: *const Execution) js.Promise {
        return rejectDom(exec, "NotAllowedError", "Failed to execute 'requestWindow' on 'DocumentPictureInPicture': Document PiP requires user activation");
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(DocumentPictureInPicture);

        pub const Meta = struct {
            pub const name = "DocumentPictureInPicture";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const window = bridge.accessor(DocumentPictureInPicture.getWindow, null, .{});
        pub const onenter = EventTarget.handlerAccessor(DocumentPictureInPicture, "enter");
        pub const requestWindow = bridge.function(DocumentPictureInPicture.requestWindow, .{ .length = 0 });
    };
};

// window.getScreenDetails() needs a user gesture, so these interfaces never
// have an instance.
pub const ScreenDetails = struct {
    pub const Proto = EventTarget;
    _proto: *EventTarget,

    pub fn asEventTarget(self: *ScreenDetails) *EventTarget {
        return self._proto;
    }

    fn none(_: *const ScreenDetails) ?*ScreenDetails {
        return null;
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(ScreenDetails);

        pub const Meta = struct {
            pub const name = "ScreenDetails";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const screens = bridge.accessor(ScreenDetails.none, null, .{});
        pub const currentScreen = bridge.accessor(ScreenDetails.none, null, .{});
        pub const onscreenschange = EventTarget.handlerAccessor(ScreenDetails, "screenschange");
        pub const oncurrentscreenchange = EventTarget.handlerAccessor(ScreenDetails, "currentscreenchange");
    };
};

pub const ScreenDetailed = struct {
    pub const Proto = Screen;
    _proto: *Screen,

    fn zero(_: *const ScreenDetailed) i32 {
        return 0;
    }

    fn no(_: *const ScreenDetailed) bool {
        return false;
    }

    fn label(_: *const ScreenDetailed) []const u8 {
        return "";
    }

    fn ratio(_: *const ScreenDetailed) f64 {
        return 1;
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(ScreenDetailed);

        pub const Meta = struct {
            pub const name = "ScreenDetailed";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const left = bridge.accessor(ScreenDetailed.zero, null, .{});
        pub const top = bridge.accessor(ScreenDetailed.zero, null, .{});
        pub const isPrimary = bridge.accessor(ScreenDetailed.no, null, .{});
        pub const isInternal = bridge.accessor(ScreenDetailed.no, null, .{});
        pub const devicePixelRatio = bridge.accessor(ScreenDetailed.ratio, null, .{});
        pub const label = bridge.accessor(ScreenDetailed.label, null, .{});
    };
};

// window.queryLocalFonts() needs a user gesture: no font is ever listed.
pub const FontData = struct {
    _pad: bool = false,

    fn empty(_: *const FontData) []const u8 {
        return "";
    }

    fn blob(_: *const FontData, exec: *const Execution) js.Promise {
        return rejectDom(exec, "NotAllowedError", "Failed to execute 'blob' on 'FontData': Permission not granted.");
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(FontData);

        pub const Meta = struct {
            pub const name = "FontData";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const postscriptName = bridge.accessor(FontData.empty, null, .{});
        pub const fullName = bridge.accessor(FontData.empty, null, .{});
        pub const family = bridge.accessor(FontData.empty, null, .{});
        pub const style = bridge.accessor(FontData.empty, null, .{});
        pub const blob = bridge.function(FontData.blob, .{});
    };
};

// window.viewport: one segment, the whole layout viewport.
pub const Viewport = struct {
    _pad: bool = false,

    fn getSegments(_: *const Viewport, frame: *Frame) ![]*DOMRect {
        const size = frame.page.getViewport();
        const rect = try DOMRect.create(.{
            .x = 0,
            .y = 0,
            .width = @floatFromInt(size.width),
            .height = @floatFromInt(size.height),
        }, frame._factory);
        const segments = try frame.call_arena.alloc(*DOMRect, 1);
        segments[0] = rect;
        return segments;
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(Viewport);

        pub const Meta = struct {
            pub const name = "Viewport";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const segments = bridge.accessor(Viewport.getSegments, null, .{});
    };
};

// window.fence is null outside a fenced frame.
pub const Fence = struct {
    _pad: bool = false,

    fn getNestedConfigs(_: *const Fence, exec: *const Execution) !js.Array {
        return exec.js.local.?.newArray(0);
    }

    fn reportEvent(_: *const Fence, _: ?js.Value) void {}

    fn setReportEventDataForAutomaticBeacons(_: *const Fence, _: ?js.Value) void {}

    pub const JsApi = struct {
        pub const bridge = js.Bridge(Fence);

        pub const Meta = struct {
            pub const name = "Fence";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const getNestedConfigs = bridge.function(Fence.getNestedConfigs, .{});
        pub const reportEvent = bridge.function(Fence.reportEvent, .{ .length = 1 });
        pub const setReportEventDataForAutomaticBeacons = bridge.function(Fence.setReportEventDataForAutomaticBeacons, .{ .length = 1 });
    };
};

pub const FencedFrameConfig = struct {
    _pad: bool = false,

    pub const JsApi = struct {
        pub const bridge = js.Bridge(FencedFrameConfig);

        pub const Meta = struct {
            pub const name = "FencedFrameConfig";
            pub var class_id: bridge.ClassId = undefined;
        };
    };
};

// window.launchQueue: a page that wasn't launched as an installed app
// never gets launch parameters.
pub const LaunchQueue = struct {
    _pad: bool = false,

    fn setConsumer(_: *const LaunchQueue, _: js.Function) void {}

    pub const JsApi = struct {
        pub const bridge = js.Bridge(LaunchQueue);

        pub const Meta = struct {
            pub const name = "LaunchQueue";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const setConsumer = bridge.function(LaunchQueue.setConsumer, .{});
    };
};

pub const LaunchParams = struct {
    _pad: bool = false,

    fn getTargetURL(_: *const LaunchParams) ?[]const u8 {
        return null;
    }

    fn getFiles(_: *const LaunchParams, exec: *const Execution) js.Array {
        return exec.js.local.?.newArray(0);
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(LaunchParams);

        pub const Meta = struct {
            pub const name = "LaunchParams";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const targetURL = bridge.accessor(LaunchParams.getTargetURL, null, .{});
        pub const files = bridge.accessor(LaunchParams.getFiles, null, .{});
    };
};

// The non-standard webkitRequestFileSystem's sandboxed file system, with no
// files in it. Chrome hands one out to any page outside incognito.
pub const DOMFileSystem = struct {
    _name: []const u8,
    _root: *DirectoryEntry,

    fn getName(self: *const DOMFileSystem) []const u8 {
        return self._name;
    }

    fn getRoot(self: *const DOMFileSystem) *DirectoryEntry {
        return self._root;
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(DOMFileSystem);

        pub const Meta = struct {
            pub const name = "DOMFileSystem";
            pub var class_id: bridge.ClassId = undefined;
            pub const no_interface_object = true;
        };

        pub const name = bridge.accessor(DOMFileSystem.getName, null, .{});
        pub const root = bridge.accessor(DOMFileSystem.getRoot, null, .{});
    };
};

pub const Entry = struct {
    _type: Type,
    _filesystem: *DOMFileSystem = undefined,
    _url: []const u8 = "",

    pub const Type = enum(u8) {
        directory,
    };

    pub fn Subtype(comptime tag: Type) type {
        return switch (tag) {
            .directory => DirectoryEntry,
        };
    }

    fn isFile(_: *const Entry) bool {
        return false;
    }

    fn isDirectory(_: *const Entry) bool {
        return true;
    }

    fn getName(_: *const Entry) []const u8 {
        return "";
    }

    fn getFullPath(_: *const Entry) []const u8 {
        return "/";
    }

    fn getFilesystem(self: *const Entry) *DOMFileSystem {
        return self._filesystem;
    }

    fn toURL(self: *const Entry) []const u8 {
        return self._url;
    }

    fn ignore(_: *const Entry, _: ?js.Value) void {}

    fn ignore0(_: *const Entry) void {}

    pub const JsApi = struct {
        pub const bridge = js.Bridge(Entry);

        pub const Meta = struct {
            pub const name = "Entry";
            pub var class_id: bridge.ClassId = undefined;
            pub const no_interface_object = true;
        };

        pub const isFile = bridge.accessor(Entry.isFile, null, .{});
        pub const isDirectory = bridge.accessor(Entry.isDirectory, null, .{});
        pub const name = bridge.accessor(Entry.getName, null, .{});
        pub const fullPath = bridge.accessor(Entry.getFullPath, null, .{});
        pub const filesystem = bridge.accessor(Entry.getFilesystem, null, .{});
        pub const copyTo = bridge.function(Entry.ignore, .{ .length = 1 });
        pub const getMetadata = bridge.function(Entry.ignore, .{ .length = 1 });
        pub const getParent = bridge.function(Entry.ignore0, .{});
        pub const moveTo = bridge.function(Entry.ignore, .{ .length = 1 });
        pub const remove = bridge.function(Entry.ignore, .{ .length = 1 });
        pub const toURL = bridge.function(Entry.toURL, .{});
    };
};

pub const DirectoryEntry = struct {
    pub const Proto = Entry;
    _proto: *Entry,

    fn ignore(_: *const DirectoryEntry, _: ?js.Value) void {}

    fn ignore0(_: *const DirectoryEntry) void {}

    pub const JsApi = struct {
        pub const bridge = js.Bridge(DirectoryEntry);

        pub const Meta = struct {
            pub const name = "DirectoryEntry";
            pub var class_id: bridge.ClassId = undefined;
            pub const no_interface_object = true;
        };

        pub const createReader = bridge.function(DirectoryEntry.ignore0, .{});
        pub const getDirectory = bridge.function(DirectoryEntry.ignore, .{ .length = 1 });
        pub const getFile = bridge.function(DirectoryEntry.ignore, .{ .length = 1 });
        pub const removeRecursively = bridge.function(DirectoryEntry.ignore, .{ .length = 1 });
    };
};

pub const FileSystemType = enum { temporary, persistent };

// Chrome names a sandboxed file system after its origin's storage
// identifier: scheme_host_port, port 0 when it's the scheme's default.
pub fn fileSystem(state: *State, kind: FileSystemType, frame: *Frame) !*DOMFileSystem {
    const slot = switch (kind) {
        .temporary => &state.temporary_fs,
        .persistent => &state.persistent_fs,
    };
    if (slot.*) |fs| {
        return fs;
    }
    const origin = frame.origin orelse "null";
    const arena = frame.page.arena;
    const suffix = switch (kind) {
        .temporary => "Temporary",
        .persistent => "Persistent",
    };
    const root = try frame._factory.chained(.{
        Entry{ ._type = .directory, ._url = try std.fmt.allocPrint(arena, "filesystem:{s}/{s}/", .{ origin, @tagName(kind) }) },
        DirectoryEntry{ ._proto = undefined },
    });
    const fs = try frame._factory.create(DOMFileSystem{
        ._name = try std.fmt.allocPrint(arena, "{s}:{s}", .{ try storageIdentifier(arena, origin), suffix }),
        ._root = root,
    });
    root._proto._filesystem = fs;
    slot.* = fs;
    return fs;
}

fn storageIdentifier(arena: std.mem.Allocator, origin: []const u8) ![]const u8 {
    const sep = std.mem.indexOf(u8, origin, "://") orelse return "null";
    const scheme = origin[0..sep];
    const authority = origin[sep + 3 ..];
    // the last ':' after any IPv6 literal's closing bracket
    const host_end = if (std.mem.lastIndexOfScalar(u8, authority, ']')) |i| i + 1 else 0;
    if (std.mem.lastIndexOfScalar(u8, authority[host_end..], ':')) |i| {
        const colon = host_end + i;
        return std.fmt.allocPrint(arena, "{s}_{s}_{s}", .{ scheme, authority[0..colon], authority[colon + 1 ..] });
    }
    return std.fmt.allocPrint(arena, "{s}_{s}_0", .{ scheme, authority });
}

// Delivers a file system callback's argument on a later task, as Chrome does.
pub const FileSystemCallback = struct {
    exec: *const Execution,
    callback: js.Function.Global,
    result: union(enum) {
        filesystem: *DOMFileSystem,
        @"error": DOMException,
    },

    pub fn schedule(exec: *const Execution, callback: js.Function.Global, result: @FieldType(FileSystemCallback, "result")) !void {
        errdefer callback.release();
        const self = try exec._factory.create(FileSystemCallback{
            .exec = exec,
            .callback = callback,
            .result = result,
        });
        errdefer exec._factory.destroy(self);
        try exec.js.scheduler.add(self, run, 0, .{
            .name = "webkitRequestFileSystem",
            .finalizer = cancelled,
        });
    }

    fn deinit(self: *FileSystemCallback) void {
        self.callback.release();
        self.exec._factory.destroy(self);
    }

    fn cancelled(ctx: *anyopaque) void {
        const self: *FileSystemCallback = @ptrCast(@alignCast(ctx));
        self.deinit();
    }

    fn run(ctx: *anyopaque) anyerror!?u32 {
        const self: *FileSystemCallback = @ptrCast(@alignCast(ctx));
        defer self.deinit();

        var ls: js.Local.Scope = undefined;
        self.exec.js.localScope(&ls);
        defer ls.deinit();

        const callback = ls.toLocal(self.callback);
        switch (self.result) {
            .filesystem => |fs| callback.call(void, .{fs}) catch {},
            .@"error" => |err| callback.call(void, .{err}) catch {},
        }
        ls.local.runMicrotasks();
        return null;
    }
};

// A callback interface argument: a function, or an object (whose
// handleEvent we don't call).
pub fn callbackArgument(value: ?js.Value, comptime position: u8, exec: *const Execution) !?js.Function.Global {
    const v = value orelse return null;
    if (v.isNullOrUndefined()) {
        return null;
    }
    if (!v.isObject()) {
        return exec.js.fail(error.TypeError, "parameter " ++ std.fmt.comptimePrint("{d}", .{position}) ++ " is not of type 'Object'.", .{});
    }
    if (!v.isFunction()) {
        return null;
    }
    return try (try v.toZig(js.Function)).persist();
}

const testing = @import("../../testing.zig");
test "WebApi: WindowMembers" {
    try testing.htmlRunner("window/members.html", .{});
}
