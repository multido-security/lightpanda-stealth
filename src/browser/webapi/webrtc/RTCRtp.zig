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

// https://w3c.github.io/webrtc-pc/#rtp-media-api
//
// No media flows, so a peer connection has no senders, receivers or
// transceivers and these interfaces have no instances. What they report
// statically, the codecs and header extensions, is a desktop Chrome's.

const std = @import("std");
const js = @import("../../js/js.zig");

const EventTarget = @import("../EventTarget.zig");
const MediaStreamTrack = @import("../MediaStreamTrack.zig");

const Execution = js.Execution;
const Kind = MediaStreamTrack.Kind;

pub fn registerTypes() []const type {
    return &.{
        RTCRtpReceiver,
        RTCRtpSender,
        RTCRtpTransceiver,
        RTCDtlsTransport,
        RTCIceTransport,
        RTCSctpTransport,
        RTCDTMFSender,
        RTCCertificate,
    };
}

const Codec = struct {
    mime_type: []const u8,
    clock_rate: u32,
    channels: ?u8 = null,
    sdp_fmtp_line: ?[]const u8 = null,
};

const audio_codecs = [_]Codec{
    .{ .mime_type = "audio/opus", .clock_rate = 48000, .channels = 2, .sdp_fmtp_line = "minptime=10;useinbandfec=1" },
    .{ .mime_type = "audio/red", .clock_rate = 48000, .channels = 2 },
    .{ .mime_type = "audio/G722", .clock_rate = 8000, .channels = 1 },
    .{ .mime_type = "audio/PCMU", .clock_rate = 8000, .channels = 1 },
    .{ .mime_type = "audio/PCMA", .clock_rate = 8000, .channels = 1 },
    .{ .mime_type = "audio/CN", .clock_rate = 8000, .channels = 1 },
    .{ .mime_type = "audio/telephone-event", .clock_rate = 48000, .channels = 1 },
    .{ .mime_type = "audio/telephone-event", .clock_rate = 8000, .channels = 1 },
};

fn h264(comptime mode: []const u8, comptime profile: []const u8) Codec {
    return .{ .mime_type = "video/H264", .clock_rate = 90000, .sdp_fmtp_line = "level-asymmetry-allowed=1;packetization-mode=" ++ mode ++ ";profile-level-id=" ++ profile };
}

fn video(comptime mime_type: []const u8, comptime sdp_fmtp_line: ?[]const u8) Codec {
    return .{ .mime_type = mime_type, .clock_rate = 90000, .sdp_fmtp_line = sdp_fmtp_line };
}

// What Chrome can encode...
const video_send_codecs = [_]Codec{
    video("video/VP8", null),
    video("video/rtx", null),
    h264("1", "42001f"),
    h264("0", "42001f"),
    h264("1", "42e01f"),
    h264("0", "42e01f"),
    h264("1", "4d001f"),
    h264("0", "4d001f"),
    video("video/AV1", "level-idx=5;profile=0;tier=0"),
    video("video/VP9", "profile-id=0"),
    video("video/VP9", "profile-id=2"),
    video("video/red", null),
    video("video/ulpfec", null),
};

// ...and what it can decode.
const video_receive_codecs = [_]Codec{
    video("video/VP8", null),
    video("video/rtx", null),
    video("video/VP9", "profile-id=0"),
    video("video/VP9", "profile-id=2"),
    video("video/VP9", "profile-id=1"),
    video("video/VP9", "profile-id=3"),
    h264("1", "42001f"),
    h264("0", "42001f"),
    h264("1", "42e01f"),
    h264("0", "42e01f"),
    h264("1", "4d001f"),
    h264("0", "4d001f"),
    h264("1", "f4001f"),
    h264("0", "f4001f"),
    video("video/AV1", "level-idx=5;profile=0;tier=0"),
    video("video/AV1", "level-idx=5;profile=1;tier=0"),
    video("video/red", null),
    video("video/ulpfec", null),
    video("video/flexfec-03", "repair-window=10000000"),
};

const audio_extensions = [_][]const u8{
    "urn:ietf:params:rtp-hdrext:ssrc-audio-level",
    "http://www.webrtc.org/experiments/rtp-hdrext/abs-send-time",
    "http://www.ietf.org/id/draft-holmer-rmcat-transport-wide-cc-extensions-01",
    "urn:ietf:params:rtp-hdrext:sdes:mid",
};

const video_extensions = [_][]const u8{
    "urn:ietf:params:rtp-hdrext:toffset",
    "http://www.webrtc.org/experiments/rtp-hdrext/abs-send-time",
    "urn:3gpp:video-orientation",
    "http://www.ietf.org/id/draft-holmer-rmcat-transport-wide-cc-extensions-01",
    "http://www.webrtc.org/experiments/rtp-hdrext/playout-delay",
    "http://www.webrtc.org/experiments/rtp-hdrext/video-content-type",
    "http://www.webrtc.org/experiments/rtp-hdrext/video-timing",
    "http://www.webrtc.org/experiments/rtp-hdrext/color-space",
    "urn:ietf:params:rtp-hdrext:sdes:mid",
    "urn:ietf:params:rtp-hdrext:sdes:rtp-stream-id",
    "urn:ietf:params:rtp-hdrext:sdes:repaired-rtp-stream-id",
};

// RTCRtpCapabilities for "audio" or "video"; null for any other kind.
fn capabilities(kind: []const u8, comptime sending: bool, exec: *const Execution) !?js.Object {
    const is_audio = std.mem.eql(u8, kind, "audio");
    if (!is_audio and !std.mem.eql(u8, kind, "video")) {
        return null;
    }
    const codecs: []const Codec = if (is_audio) &audio_codecs else if (sending) &video_send_codecs else &video_receive_codecs;
    const extensions: []const []const u8 = if (is_audio) &audio_extensions else &video_extensions;

    const local = exec.js.local.?;
    const codec_list = local.newArray(@intCast(codecs.len));
    for (codecs, 0..) |codec, i| {
        // dictionary members in lexicographic order
        const entry = local.newObject();
        if (codec.channels) |channels| {
            _ = try entry.set("channels", channels, .{});
        }
        _ = try entry.set("clockRate", codec.clock_rate, .{});
        _ = try entry.set("mimeType", codec.mime_type, .{});
        if (codec.sdp_fmtp_line) |line| {
            _ = try entry.set("sdpFmtpLine", line, .{});
        }
        _ = try codec_list.set(@intCast(i), entry, .{});
    }
    const extension_list = local.newArray(@intCast(extensions.len));
    for (extensions, 0..) |uri, i| {
        const entry = local.newObject();
        _ = try entry.set("direction", "sendrecv", .{});
        _ = try entry.set("uri", uri, .{});
        _ = try extension_list.set(@intCast(i), entry, .{});
    }
    const result = local.newObject();
    _ = try result.set("codecs", codec_list, .{});
    _ = try result.set("headerExtensions", extension_list, .{});
    return result;
}

pub const RTCRtpReceiver = struct {
    // The remote track, which never receives media.
    _track: *MediaStreamTrack,

    fn getTrack(self: *const RTCRtpReceiver) *MediaStreamTrack {
        return self._track;
    }

    fn getCapabilities(kind: []const u8, exec: *const Execution) !?js.Object {
        return capabilities(kind, false, exec);
    }

    fn none(_: *const RTCRtpReceiver) ?*RTCRtpReceiver {
        return null;
    }

    fn getNumber(_: *const RTCRtpReceiver) ?f64 {
        return null;
    }

    fn setNumber(_: *RTCRtpReceiver, _: ?f64) void {}

    fn setTransform(_: *RTCRtpReceiver, _: ?js.Value) void {}

    fn list(_: *const RTCRtpReceiver, exec: *const Execution) js.Array {
        return exec.js.local.?.newArray(0);
    }

    fn getStats(_: *const RTCRtpReceiver, exec: *const Execution) !js.Promise {
        return exec.js.local.?.resolvePromise({});
    }

    fn getParameters(_: *const RTCRtpReceiver, exec: *const Execution) !js.Object {
        return exec.js.local.?.newObject();
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(RTCRtpReceiver);

        pub const Meta = struct {
            pub const name = "RTCRtpReceiver";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const getCapabilities = bridge.function(RTCRtpReceiver.getCapabilities, .{ .static = true });
        pub const track = bridge.accessor(RTCRtpReceiver.getTrack, null, .{});
        pub const transport = bridge.accessor(RTCRtpReceiver.none, null, .{});
        pub const rtcpTransport = bridge.accessor(RTCRtpReceiver.none, null, .{});
        pub const playoutDelayHint = bridge.accessor(RTCRtpReceiver.getNumber, RTCRtpReceiver.setNumber, .{});
        pub const createEncodedStreams = bridge.function(RTCRtpReceiver.getParameters, .{});
        pub const getContributingSources = bridge.function(RTCRtpReceiver.list, .{});
        pub const getParameters = bridge.function(RTCRtpReceiver.getParameters, .{});
        pub const getStats = bridge.function(RTCRtpReceiver.getStats, .{});
        pub const getSynchronizationSources = bridge.function(RTCRtpReceiver.list, .{});
        pub const jitterBufferTarget = bridge.accessor(RTCRtpReceiver.getNumber, RTCRtpReceiver.setNumber, .{});
        pub const transform = bridge.accessor(RTCRtpReceiver.none, RTCRtpReceiver.setTransform, .{});
    };
};

pub const RTCRtpSender = struct {
    _kind: Kind,
    _track: ?*MediaStreamTrack = null,
    // The track id the offer's a=msid names: the track's own, or a random
    // one for a sender created without a track.
    _track_id: [36]u8,
    // Whether a track was ever attached; such a sender isn't reused by
    // addTrack.
    _used: bool = false,
    _dtmf: ?*RTCDTMFSender = null,
    // The SSRCs the offer gives its stream and, for video, its rtx stream.
    _ssrc: u32,
    _rtx_ssrc: u32,

    pub fn create(kind: Kind, track: ?*MediaStreamTrack, exec: *Execution) !*RTCRtpSender {
        var ssrcs: [2]u32 = undefined;
        @import("lightpanda").io.random(std.mem.sliceAsBytes(&ssrcs));
        var sender = RTCRtpSender{
            ._kind = kind,
            ._track = track,
            ._track_id = undefined,
            ._used = track != null,
            ._ssrc = ssrcs[0] | 1,
            ._rtx_ssrc = ssrcs[1] | 1,
        };
        if (track) |t| {
            sender._track_id = t._id;
        } else {
            @import("../../../id.zig").uuidv4(&sender._track_id);
        }
        return exec._factory.create(sender);
    }

    fn getTrack(self: *const RTCRtpSender) ?*MediaStreamTrack {
        return self._track;
    }

    // Audio senders have a DTMF sender, video ones none.
    pub fn getDtmf(self: *RTCRtpSender, exec: *Execution) !?*RTCDTMFSender {
        if (self._kind != .audio) return null;
        if (self._dtmf == null) {
            self._dtmf = try exec._factory.eventTarget(RTCDTMFSender{ ._proto = undefined });
        }
        return self._dtmf;
    }

    fn getCapabilities(kind: []const u8, exec: *const Execution) !?js.Object {
        return capabilities(kind, true, exec);
    }

    fn none(_: *const RTCRtpSender) ?*RTCRtpSender {
        return null;
    }

    fn setTransform(_: *RTCRtpSender, _: ?js.Value) void {}

    fn object(_: *const RTCRtpSender, exec: *const Execution) !js.Object {
        return exec.js.local.?.newObject();
    }

    fn resolved(_: *const RTCRtpSender, _: ?js.Value, exec: *const Execution) !js.Promise {
        return exec.js.local.?.resolvePromise({});
    }

    fn resolved0(_: *const RTCRtpSender, exec: *const Execution) !js.Promise {
        return exec.js.local.?.resolvePromise({});
    }

    fn setStreams(_: *const RTCRtpSender, _: js.Variadic(js.Value)) void {}

    pub const JsApi = struct {
        pub const bridge = js.Bridge(RTCRtpSender);

        pub const Meta = struct {
            pub const name = "RTCRtpSender";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const getCapabilities = bridge.function(RTCRtpSender.getCapabilities, .{ .static = true });
        pub const track = bridge.accessor(RTCRtpSender.getTrack, null, .{});
        pub const transport = bridge.accessor(RTCRtpSender.none, null, .{});
        pub const rtcpTransport = bridge.accessor(RTCRtpSender.none, null, .{});
        pub const dtmf = bridge.accessor(RTCRtpSender.getDtmf, null, .{});
        pub const createEncodedStreams = bridge.function(RTCRtpSender.object, .{});
        pub const getParameters = bridge.function(RTCRtpSender.object, .{});
        pub const getStats = bridge.function(RTCRtpSender.resolved0, .{});
        pub const replaceTrack = bridge.function(RTCRtpSender.resolved, .{ .length = 1 });
        pub const setParameters = bridge.function(RTCRtpSender.resolved, .{ .length = 1 });
        pub const setStreams = bridge.function(RTCRtpSender.setStreams, .{});
        pub const transform = bridge.accessor(RTCRtpSender.none, RTCRtpSender.setTransform, .{});
    };
};

pub const RTCRtpTransceiver = struct {
    _kind: Kind,
    _direction: Direction,
    _stopped: bool = false,
    // Assigned when an offer naming it is set as the local description.
    _mid: ?[]const u8 = null,
    // The a=msid stream id: the first of init.streams, or "-".
    _stream_id: []const u8 = "-",
    _sender: *RTCRtpSender,
    _receiver: *RTCRtpReceiver,

    pub const Direction = enum {
        sendrecv,
        sendonly,
        recvonly,
        inactive,
        pub const js_enum_from_string = true;
    };

    pub fn create(kind: Kind, direction: Direction, track: ?*MediaStreamTrack, exec: *Execution) !*RTCRtpTransceiver {
        const receiver = try exec._factory.create(RTCRtpReceiver{ ._track = try MediaStreamTrack.createRemote(kind, exec) });
        return exec._factory.create(RTCRtpTransceiver{
            ._kind = kind,
            ._direction = direction,
            ._sender = try RTCRtpSender.create(kind, track, exec),
            ._receiver = receiver,
        });
    }

    fn none(_: *const RTCRtpTransceiver) ?*RTCRtpTransceiver {
        return null;
    }

    fn getMid(self: *const RTCRtpTransceiver) ?[]const u8 {
        return self._mid;
    }

    fn getSender(self: *const RTCRtpTransceiver) *RTCRtpSender {
        return self._sender;
    }

    fn getReceiver(self: *const RTCRtpTransceiver) *RTCRtpReceiver {
        return self._receiver;
    }

    fn getStopped(self: *const RTCRtpTransceiver) bool {
        return self._stopped;
    }

    fn getDirection(self: *const RTCRtpTransceiver) []const u8 {
        return if (self._stopped) "stopped" else @tagName(self._direction);
    }

    // An unknown direction is ignored, as for any enum attribute.
    fn setDirection(self: *RTCRtpTransceiver, value: []const u8) void {
        self._direction = std.meta.stringToEnum(Direction, value) orelse return;
    }

    fn stop(self: *RTCRtpTransceiver) void {
        self._stopped = true;
    }

    fn list(_: *const RTCRtpTransceiver, exec: *const Execution) js.Array {
        return exec.js.local.?.newArray(0);
    }

    fn ignore(_: *const RTCRtpTransceiver, _: ?js.Value) void {}

    pub const JsApi = struct {
        pub const bridge = js.Bridge(RTCRtpTransceiver);

        pub const Meta = struct {
            pub const name = "RTCRtpTransceiver";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const mid = bridge.accessor(RTCRtpTransceiver.getMid, null, .{});
        pub const sender = bridge.accessor(RTCRtpTransceiver.getSender, null, .{});
        pub const receiver = bridge.accessor(RTCRtpTransceiver.getReceiver, null, .{});
        pub const stopped = bridge.accessor(RTCRtpTransceiver.getStopped, null, .{});
        pub const direction = bridge.accessor(RTCRtpTransceiver.getDirection, RTCRtpTransceiver.setDirection, .{});
        pub const currentDirection = bridge.accessor(RTCRtpTransceiver.none, null, .{});
        pub const getHeaderExtensionsToNegotiate = bridge.function(RTCRtpTransceiver.list, .{});
        pub const getNegotiatedHeaderExtensions = bridge.function(RTCRtpTransceiver.list, .{});
        pub const setCodecPreferences = bridge.function(RTCRtpTransceiver.ignore, .{ .length = 1 });
        pub const setHeaderExtensionsToNegotiate = bridge.function(RTCRtpTransceiver.ignore, .{ .length = 1 });
        pub const stop = bridge.function(RTCRtpTransceiver.stop, .{});
    };
};

// The transports beneath a connection that never connects.
pub const RTCDtlsTransport = struct {
    pub const Proto = EventTarget;
    _proto: *EventTarget,

    pub fn asEventTarget(self: *RTCDtlsTransport) *EventTarget {
        return self._proto;
    }

    fn none(_: *const RTCDtlsTransport) ?*RTCDtlsTransport {
        return null;
    }

    fn getState(_: *const RTCDtlsTransport) []const u8 {
        return "new";
    }

    fn list(_: *const RTCDtlsTransport, exec: *const Execution) js.Array {
        return exec.js.local.?.newArray(0);
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(RTCDtlsTransport);

        pub const Meta = struct {
            pub const name = "RTCDtlsTransport";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const iceTransport = bridge.accessor(RTCDtlsTransport.none, null, .{});
        pub const state = bridge.accessor(RTCDtlsTransport.getState, null, .{});
        pub const onstatechange = EventTarget.handlerAccessor(RTCDtlsTransport, "statechange");
        pub const onerror = EventTarget.handlerAccessor(RTCDtlsTransport, "error");
        pub const getRemoteCertificates = bridge.function(RTCDtlsTransport.list, .{});
    };
};

pub const RTCIceTransport = struct {
    pub const Proto = EventTarget;
    _proto: *EventTarget,

    pub fn asEventTarget(self: *RTCIceTransport) *EventTarget {
        return self._proto;
    }

    fn getRole(_: *const RTCIceTransport) []const u8 {
        return "unknown";
    }

    fn getState(_: *const RTCIceTransport) []const u8 {
        return "new";
    }

    fn none(_: *const RTCIceTransport) ?*RTCIceTransport {
        return null;
    }

    fn list(_: *const RTCIceTransport, exec: *const Execution) js.Array {
        return exec.js.local.?.newArray(0);
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(RTCIceTransport);

        pub const Meta = struct {
            pub const name = "RTCIceTransport";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const role = bridge.accessor(RTCIceTransport.getRole, null, .{});
        pub const state = bridge.accessor(RTCIceTransport.getState, null, .{});
        pub const gatheringState = bridge.accessor(RTCIceTransport.getState, null, .{});
        pub const onstatechange = EventTarget.handlerAccessor(RTCIceTransport, "statechange");
        pub const ongatheringstatechange = EventTarget.handlerAccessor(RTCIceTransport, "gatheringstatechange");
        pub const onselectedcandidatepairchange = EventTarget.handlerAccessor(RTCIceTransport, "selectedcandidatepairchange");
        pub const getLocalCandidates = bridge.function(RTCIceTransport.list, .{});
        pub const getLocalParameters = bridge.function(RTCIceTransport.none, .{});
        pub const getRemoteCandidates = bridge.function(RTCIceTransport.list, .{});
        pub const getRemoteParameters = bridge.function(RTCIceTransport.none, .{});
        pub const getSelectedCandidatePair = bridge.function(RTCIceTransport.none, .{});
    };
};

pub const RTCSctpTransport = struct {
    pub const Proto = EventTarget;
    _proto: *EventTarget,

    pub fn asEventTarget(self: *RTCSctpTransport) *EventTarget {
        return self._proto;
    }

    fn none(_: *const RTCSctpTransport) ?*RTCSctpTransport {
        return null;
    }

    fn getState(_: *const RTCSctpTransport) []const u8 {
        return "connecting";
    }

    fn getMaxMessageSize(_: *const RTCSctpTransport) f64 {
        return 262144;
    }

    fn getMaxChannels(_: *const RTCSctpTransport) ?u16 {
        return null;
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(RTCSctpTransport);

        pub const Meta = struct {
            pub const name = "RTCSctpTransport";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const transport = bridge.accessor(RTCSctpTransport.none, null, .{});
        pub const state = bridge.accessor(RTCSctpTransport.getState, null, .{});
        pub const maxMessageSize = bridge.accessor(RTCSctpTransport.getMaxMessageSize, null, .{});
        pub const maxChannels = bridge.accessor(RTCSctpTransport.getMaxChannels, null, .{});
        pub const onstatechange = EventTarget.handlerAccessor(RTCSctpTransport, "statechange");
    };
};

pub const RTCDTMFSender = struct {
    pub const Proto = EventTarget;
    _proto: *EventTarget,

    pub fn asEventTarget(self: *RTCDTMFSender) *EventTarget {
        return self._proto;
    }

    fn getCanInsertDTMF(_: *const RTCDTMFSender) bool {
        return false;
    }

    fn getToneBuffer(_: *const RTCDTMFSender) []const u8 {
        return "";
    }

    fn insertDTMF(_: *RTCDTMFSender, _: []const u8, _: ?u32, _: ?u32) void {}

    pub const JsApi = struct {
        pub const bridge = js.Bridge(RTCDTMFSender);

        pub const Meta = struct {
            pub const name = "RTCDTMFSender";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const ontonechange = EventTarget.handlerAccessor(RTCDTMFSender, "tonechange");
        pub const canInsertDTMF = bridge.accessor(RTCDTMFSender.getCanInsertDTMF, null, .{});
        pub const toneBuffer = bridge.accessor(RTCDTMFSender.getToneBuffer, null, .{});
        pub const insertDTMF = bridge.function(RTCDTMFSender.insertDTMF, .{});
    };
};

pub const RTCCertificate = struct {
    _expires: f64,
    // sha-256 of a certificate that is never made: 32 random bytes, as
    // lowercase colon-separated hex.
    _fingerprint: [32 * 3 - 1]u8,

    pub fn create(expires: f64, exec: *Execution) !*RTCCertificate {
        var cert = RTCCertificate{ ._expires = expires, ._fingerprint = undefined };
        const hex = "0123456789abcdef";
        var bytes: [32]u8 = undefined;
        @import("lightpanda").io.random(&bytes);
        for (bytes, 0..) |b, i| {
            cert._fingerprint[i * 3] = hex[b >> 4];
            cert._fingerprint[i * 3 + 1] = hex[b & 0x0f];
            if (i < 31) cert._fingerprint[i * 3 + 2] = ':';
        }
        return exec._factory.create(cert);
    }

    fn getExpires(self: *const RTCCertificate) f64 {
        return self._expires;
    }

    fn getFingerprints(self: *const RTCCertificate, exec: *const Execution) !js.Array {
        const local = exec.js.local.?;
        const fingerprint = local.newObject();
        _ = try fingerprint.set("algorithm", "sha-256", .{});
        _ = try fingerprint.set("value", &self._fingerprint, .{});
        const list = local.newArray(1);
        _ = try list.set(0, fingerprint, .{});
        return list;
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(RTCCertificate);

        pub const Meta = struct {
            pub const name = "RTCCertificate";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const expires = bridge.accessor(RTCCertificate.getExpires, null, .{});
        pub const getFingerprints = bridge.function(RTCCertificate.getFingerprints, .{});
    };
};

const testing = @import("../../../testing.zig");
test "WebApi: RTCRtp" {
    try testing.htmlRunner("webrtc/rtc_rtp.html", .{});
}
