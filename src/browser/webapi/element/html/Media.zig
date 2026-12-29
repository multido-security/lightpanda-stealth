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

const js = @import("../../../js/js.zig");
const Frame = @import("../../../Frame.zig");
const Factory = @import("../../../Factory.zig");

const Node = @import("../../Node.zig");
const Element = @import("../../Element.zig");
const DOMTokenList = @import("../../collections.zig").DOMTokenList;
const EventTarget = @import("../../EventTarget.zig");
const Event = @import("../../Event.zig");
const DOMException = @import("../../DOMException.zig");

const HtmlElement = @import("../Html.zig");
const MediaError = @import("../../media/MediaError.zig");
const TimeRanges = @import("../../media/TimeRanges.zig");
const RemotePlayback = @import("../../media/RemotePlayback.zig");
const MediaStream = @import("../../MediaStream.zig");
const TextTrack = @import("../../media/TextTrack.zig");
const TextTrackList = @import("../../media/TextTrackList.zig");

pub const Audio = @import("Audio.zig");
pub const Video = @import("Video.zig");

const Media = @This();

pub const Proto = HtmlElement;

const ReadyState = enum(u16) {
    HAVE_NOTHING = 0,
    HAVE_METADATA = 1,
    HAVE_CURRENT_DATA = 2,
    HAVE_FUTURE_DATA = 3,
    HAVE_ENOUGH_DATA = 4,
};

const NetworkState = enum(u16) {
    NETWORK_EMPTY = 0,
    NETWORK_IDLE = 1,
    NETWORK_LOADING = 2,
    NETWORK_NO_SOURCE = 3,
};

pub const Type = enum(u8) {
    generic,
    audio,
    video,
};

// `.generic` maps to Media itself: a bare <media> chain ends at Media, so the
// tag has no chain member of its own.
pub fn Subtype(comptime tag: Type) type {
    return switch (tag) {
        .generic => Media,
        .audio => Audio,
        .video => Video,
    };
}

pub fn subtype(self: *const Media, comptime T: type) *T {
    const offset = comptime Factory.chainOffsetOf(T, T) - Factory.chainOffsetOf(T, Media);
    const sub: *T = @ptrFromInt(@intFromPtr(self) + offset);
    if (comptime lp.IS_DEBUG) {
        // This pointer dance only works because the factory allocates the chain
        // in a contiguous block of memory. In debug, we assert this holds via
        // the _proto_canary back pointer.
        std.debug.assert(Factory.protoOf(sub) == self);
    }
    return sub;
}

_type: Type,
_proto_canary: if (lp.IS_DEBUG) *HtmlElement else void = undefined,
_default_playback_rate: f64 = 1.0,
_preserves_pitch: bool = true,
_src_object: ?js.Object.Global = null,
_paused: bool = true,
_current_time: f64 = 0,
_volume: f64 = 1.0,
_muted: bool = false,
_playback_rate: f64 = 1.0,
_ready_state: ReadyState = .HAVE_NOTHING,
_network_state: NetworkState = .NETWORK_EMPTY,
_error: ?*MediaError = null,
_remote: ?*RemotePlayback = null,
_text_track_list: ?*TextTrackList = null,
// added via addTextTrack. <track> children are found by a normal tree walk
_added_text_tracks: std.ArrayList(*TextTrack) = .empty,
_track_selection: enum { none, pending, done } = .none,

pub fn asElement(self: *Media) *Element {
    return Factory.protoOf(self).asElement();
}
pub fn asConstElement(self: *const Media) *const Element {
    return Factory.protoOf(@constCast(self)).asElement();
}
pub fn asNode(self: *Media) *Node {
    return self.asElement().asNode();
}

pub fn is(self: *Media, comptime T: type) ?*T {
    switch (self._type) {
        inline .audio, .video => |tag| {
            if (Subtype(tag) == T) {
                return self.subtype(T);
            }
        },
        .generic => {},
    }
    return null;
}

pub fn as(self: *Media, comptime T: type) *T {
    return self.is(T).?;
}

fn canPlayType(_: *const Media, mime_type: []const u8, frame: *Frame) ![]const u8 {
    const pos = std.mem.findScalar(u8, mime_type, ';') orelse mime_type.len;
    const base_type = std.mem.trim(u8, mime_type[0..pos], &std.ascii.whitespace);

    const lower = try std.ascii.allocLowerString(frame.local_arena, base_type);

    if (isProbablySupported(lower)) {
        return "probably";
    }
    if (isMaybeSupported(lower)) {
        return "maybe";
    }
    return "";
}

fn isProbablySupported(mime_type: []const u8) bool {
    if (std.mem.eql(u8, mime_type, "video/mp4")) return true;
    if (std.mem.eql(u8, mime_type, "video/webm")) return true;
    if (std.mem.eql(u8, mime_type, "audio/mp4")) return true;
    if (std.mem.eql(u8, mime_type, "audio/webm")) return true;
    if (std.mem.eql(u8, mime_type, "audio/mpeg")) return true;
    if (std.mem.eql(u8, mime_type, "audio/mp3")) return true;
    if (std.mem.eql(u8, mime_type, "audio/ogg")) return true;
    if (std.mem.eql(u8, mime_type, "video/ogg")) return true;
    if (std.mem.eql(u8, mime_type, "audio/wav")) return true;
    if (std.mem.eql(u8, mime_type, "audio/wave")) return true;
    if (std.mem.eql(u8, mime_type, "audio/x-wav")) return true;
    return false;
}

fn isMaybeSupported(mime_type: []const u8) bool {
    if (std.mem.eql(u8, mime_type, "audio/aac")) return true;
    if (std.mem.eql(u8, mime_type, "audio/x-m4a")) return true;
    if (std.mem.eql(u8, mime_type, "video/x-m4v")) return true;
    if (std.mem.eql(u8, mime_type, "audio/flac")) return true;
    return false;
}

pub fn play(self: *Media, frame: *Frame) !js.Promise {
    const was_paused = self._paused;
    self._paused = false;
    self._ready_state = .HAVE_ENOUGH_DATA;
    self._network_state = .NETWORK_IDLE;
    if (was_paused) {
        try self.dispatchEvent("play", frame);
        try self.dispatchEvent("playing", frame);
    }
    return frame.js.local.?.resolvePromise(js.Undefined{});
}

pub fn pause(self: *Media, frame: *Frame) !void {
    if (!self._paused) {
        self._paused = true;
        try self.dispatchEvent("pause", frame);
    }
}

pub fn load(self: *Media, frame: *Frame) !void {
    self._paused = true;
    self._current_time = 0;
    self._ready_state = .HAVE_NOTHING;
    self._network_state = .NETWORK_LOADING;
    self._error = null;
    try self.dispatchEvent("emptied", frame);
}

fn dispatchEvent(self: *Media, name: []const u8, frame: *Frame) !void {
    const event = try Event.init(name, .{ .bubbles = false, .cancelable = false }, frame.page);
    try frame._event_manager.dispatch(self.asElement().asEventTarget(), event);
}

fn getPaused(self: *const Media) bool {
    return self._paused;
}

fn getCurrentTime(self: *const Media) f64 {
    return self._current_time;
}

pub fn getDuration(_: *const Media) f64 {
    return std.math.nan(f64);
}

fn getReadyState(self: *const Media) u16 {
    return @backingInt(self._ready_state);
}

fn getNetworkState(self: *const Media) u16 {
    return @backingInt(self._network_state);
}

fn getEnded(_: *const Media) bool {
    return false;
}

fn getSeeking(_: *const Media) bool {
    return false;
}

fn getError(self: *const Media) ?*MediaError {
    return self._error;
}

// A new, empty TimeRanges on each read, as in Chrome: nothing is ever
// buffered, played or seekable.
fn getTimeRanges(_: *const Media, frame: *Frame) !*TimeRanges {
    return frame._factory.create(TimeRanges{});
}

// The same object for the element's life.
fn getRemote(self: *Media, frame: *Frame) !*RemotePlayback {
    if (self._remote) |remote| return remote;
    const remote = try frame._factory.eventTarget(RemotePlayback{ ._proto = undefined, ._media = self });
    self._remote = remote;
    return remote;
}

// A new stream on each call; no track can be captured from it.
fn captureStream(_: *Media, frame: *Frame) !*MediaStream {
    return MediaStream.create(&frame.js.execution);
}

fn getVolume(self: *const Media) f64 {
    return self._volume;
}

fn setVolume(self: *Media, value: f64) void {
    self._volume = @max(0.0, @min(1.0, value));
}

fn getMuted(self: *const Media) bool {
    return self._muted;
}

fn setMuted(self: *Media, value: bool) void {
    self._muted = value;
}

fn getPlaybackRate(self: *const Media) f64 {
    return self._playback_rate;
}

fn setPlaybackRate(self: *Media, value: f64) void {
    self._playback_rate = value;
}

fn setCurrentTime(self: *Media, value: f64) void {
    self._current_time = value;
}

fn getTextTracks(self: *Media, frame: *Frame) !*TextTrackList {
    if (self._text_track_list == null) {
        self._text_track_list = try TextTrackList.init(self, frame);
    }
    return self._text_track_list.?;
}

fn addTextTrack(self: *Media, kind_: []const u8, label_: ?[]const u8, language_: ?[]const u8, frame: *Frame) !*TextTrack {
    const kind = std.meta.stringToEnum(TextTrack.Kind, kind_) orelse return error.TypeError;
    const track = try TextTrack.initForScript(kind, label_ orelse "", language_ orelse "", frame);
    try self._added_text_tracks.append(frame.page_arena, track);
    return track;
}

pub fn queueAutomaticTrackSelection(self: *Media, frame: *Frame) !void {
    if (self._track_selection != .none) {
        return;
    }
    const task = try frame._factory.create(TrackSelectionTask{ .media = self, .frame = frame });
    errdefer frame._factory.destroy(task);
    try frame.js.scheduler.add(task, TrackSelectionTask.run, 0, .{
        .name = "Media.automaticTrackSelection",
        .finalizer = TrackSelectionTask.finalizer,
    });
    self._track_selection = .pending;
}

const TrackSelectionTask = struct {
    media: *Media,
    frame: *Frame,

    fn run(ctx: *anyopaque) !?u32 {
        const self: *TrackSelectionTask = @ptrCast(@alignCast(ctx));
        const media = self.media;
        const frame = self.frame;
        frame._factory.destroy(self);
        try media.performAutomaticTrackSelection(frame);
        return null;
    }

    fn finalizer(ctx: *anyopaque) void {
        const self: *TrackSelectionTask = @ptrCast(@alignCast(ctx));
        self.frame._factory.destroy(self);
    }
};

fn performAutomaticTrackSelection(self: *Media, frame: *Frame) !void {
    self._track_selection = .done;

    var shown_subtitles = false;
    var shown_chapters = false;
    var it = self.asNode().childrenIterator();
    while (it.next()) |child| {
        const track_element = child.is(Element.Html.Track) orelse continue;
        if (track_element.asElement().hasAttributeSafe(comptime .wrap("default")) == false) {
            continue;
        }
        const track = try track_element.getTrack(frame);
        if (track.getMode() != .disabled) {
            continue;
        }
        switch (track.getKind()) {
            .subtitles, .captions => {
                if (shown_subtitles) continue;
                shown_subtitles = true;
                try track.setMode(.showing, frame);
            },
            .chapters => {
                if (shown_chapters) continue;
                shown_chapters = true;
                try track.setMode(.showing, frame);
            },
            .metadata => try track.setMode(.hidden, frame),
            .descriptions => {},
        }
    }
}

pub fn getSrc(self: *const Media, frame: *Frame) ![]const u8 {
    const element = self.asConstElement();
    const src = element.getAttributeInterned("src") orelse return "";
    if (src.len == 0) {
        return "";
    }
    return element.asConstNode().resolveURLReflect(src, frame, .{});
}

fn setSrc(self: *Media, value: []const u8, frame: *Frame) !void {
    try self.asElement().setAttributeSafe(comptime .wrap("src"), .wrap(value), frame);
}

pub fn asEventTarget(self: *Media) *EventTarget {
    return self.asElement().asEventTarget();
}

fn getDefaultPlaybackRate(self: *const Media) f64 {
    return self._default_playback_rate;
}

fn setDefaultPlaybackRate(self: *Media, value: f64) void {
    self._default_playback_rate = value;
}

fn getPreservesPitch(self: *const Media) bool {
    return self._preserves_pitch;
}

fn setPreservesPitch(self: *Media, value: bool) void {
    self._preserves_pitch = value;
}

fn getControlsList(self: *Media, frame: *Frame) !*DOMTokenList {
    return self.asElement().getTokenList(.controlslist, frame);
}

fn setControlsList(self: *Media, value: lp.String, frame: *Frame) !void {
    try (try self.getControlsList(frame)).setValue(value, frame);
}

// A MediaStream, MediaSource or Blob given to play; nothing plays it here.
fn getSrcObject(self: *const Media) ?js.Object.Global {
    return self._src_object;
}

fn setSrcObject(self: *Media, value: ?js.Object.Global) void {
    self._src_object = value;
}

// The default output device.
fn getSinkId(_: *const Media) []const u8 {
    return "";
}

// Only the default device ("") may be chosen without a permission.
fn setSinkId(_: *Media, sink_id: []const u8, frame: *Frame) !js.Promise {
    const local = frame.js.local.?;
    if (sink_id.len == 0) return local.resolvePromise({});
    const resolver = local.createPromiseResolver();
    resolver.reject("HTMLMediaElement.setSinkId", DOMException.init("No permission to use requested device", "SecurityError"));
    return resolver.promise();
}

// No Encrypted Media Extensions keys are ever attached.
fn getMediaKeys(_: *const Media) ?*Element {
    return null;
}

fn setMediaKeys(_: *Media, _: ?js.Value, frame: *Frame) !js.Promise {
    return frame.js.local.?.resolvePromise({});
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(Media);

    pub const Meta = struct {
        pub const name = "HTMLMediaElement";
        pub var class_id: bridge.ClassId = undefined;
        pub const constructor_after = "setSinkId";
    };

    const reflect = Element.Reflect(Media);

    pub const @"error" = bridge.accessor(Media.getError, null, .{});
    pub const src = bridge.accessor(Media.getSrc, Media.setSrc, .{ .ce_reactions = true });
    pub const currentSrc = bridge.accessor(Media.getSrc, null, .{});
    pub const crossOrigin = reflect.enumerated("crossorigin", &.{ "anonymous", "use-credentials" }, .{ .missing = null, .nullable = true, .invalid = "anonymous" });
    pub const networkState = bridge.accessor(Media.getNetworkState, null, .{});
    pub const preload = reflect.enumerated("preload", &.{ "none", "metadata", "auto" }, .{ .missing = "auto" });
    pub const readyState = bridge.accessor(Media.getReadyState, null, .{});
    pub const seeking = bridge.accessor(Media.getSeeking, null, .{});
    pub const currentTime = bridge.accessor(Media.getCurrentTime, Media.setCurrentTime, .{});
    pub const duration = bridge.accessor(Media.getDuration, null, .{});
    pub const paused = bridge.accessor(Media.getPaused, null, .{});
    pub const defaultPlaybackRate = bridge.accessor(Media.getDefaultPlaybackRate, Media.setDefaultPlaybackRate, .{});
    pub const playbackRate = bridge.accessor(Media.getPlaybackRate, Media.setPlaybackRate, .{});
    pub const ended = bridge.accessor(Media.getEnded, null, .{});
    pub const autoplay = reflect.boolean("autoplay");
    pub const loop = reflect.boolean("loop");
    pub const preservesPitch = bridge.accessor(Media.getPreservesPitch, Media.setPreservesPitch, .{});
    pub const controls = reflect.boolean("controls");
    pub const controlsList = bridge.accessor(Media.getControlsList, Media.setControlsList, .{ .ce_reactions = true });
    pub const volume = bridge.accessor(Media.getVolume, Media.setVolume, .{});
    pub const muted = bridge.accessor(Media.getMuted, Media.setMuted, .{});
    pub const defaultMuted = reflect.boolean("muted");
    pub const textTracks = bridge.accessor(Media.getTextTracks, null, .{});
    pub const webkitAudioDecodedByteCount = bridge.fixed(0, .{});
    pub const webkitVideoDecodedByteCount = bridge.fixed(0, .{});
    pub const onencrypted = EventTarget.handlerAccessor(Media, "encrypted");
    pub const onwaitingforkey = EventTarget.handlerAccessor(Media, "waitingforkey");
    pub const srcObject = bridge.accessor(Media.getSrcObject, Media.setSrcObject, .{});
    pub const NETWORK_EMPTY = bridge.property(@backingInt(NetworkState.NETWORK_EMPTY), .{ .template = true });
    pub const NETWORK_IDLE = bridge.property(@backingInt(NetworkState.NETWORK_IDLE), .{ .template = true });
    pub const NETWORK_LOADING = bridge.property(@backingInt(NetworkState.NETWORK_LOADING), .{ .template = true });
    pub const NETWORK_NO_SOURCE = bridge.property(@backingInt(NetworkState.NETWORK_NO_SOURCE), .{ .template = true });
    pub const HAVE_NOTHING = bridge.property(@backingInt(ReadyState.HAVE_NOTHING), .{ .template = true });
    pub const HAVE_METADATA = bridge.property(@backingInt(ReadyState.HAVE_METADATA), .{ .template = true });
    pub const HAVE_CURRENT_DATA = bridge.property(@backingInt(ReadyState.HAVE_CURRENT_DATA), .{ .template = true });
    pub const HAVE_FUTURE_DATA = bridge.property(@backingInt(ReadyState.HAVE_FUTURE_DATA), .{ .template = true });
    pub const HAVE_ENOUGH_DATA = bridge.property(@backingInt(ReadyState.HAVE_ENOUGH_DATA), .{ .template = true });
    pub const addTextTrack = bridge.function(Media.addTextTrack, .{});
    pub const canPlayType = bridge.function(Media.canPlayType, .{});
    pub const load = bridge.function(Media.load, .{});
    pub const pause = bridge.function(Media.pause, .{});
    pub const play = bridge.function(Media.play, .{});
    pub const loading = reflect.enumerated("loading", &.{ "lazy", "eager" }, .{ .missing = "eager" });
    pub const sinkId = bridge.accessor(Media.getSinkId, null, .{});
    pub const disableRemotePlayback = reflect.boolean("disableremoteplayback");
    pub const setSinkId = bridge.function(Media.setSinkId, .{});
    pub const mediaKeys = bridge.accessor(Media.getMediaKeys, null, .{});
    pub const setMediaKeys = bridge.function(Media.setMediaKeys, .{ .length = 1 });
    pub const buffered = bridge.accessor(Media.getTimeRanges, null, .{});
    pub const played = bridge.accessor(Media.getTimeRanges, null, .{});
    pub const seekable = bridge.accessor(Media.getTimeRanges, null, .{});
    pub const remote = bridge.accessor(Media.getRemote, null, .{});
    pub const captureStream = bridge.function(Media.captureStream, .{});
};

const testing = @import("../../../../testing.zig");
test "WebApi: Media" {
    try testing.htmlRunner("element/html/media.html", .{});
}
