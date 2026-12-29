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

const js = @import("../../js/js.zig");

const Event = @import("../Event.zig");
const EventTarget = @import("../EventTarget.zig");

const RTCDataChannel = @import("RTCDataChannel.zig");
const RTCIceCandidate = @import("RTCIceCandidate.zig");
const RTCSessionDescription = @import("RTCSessionDescription.zig");
const RTCPeerConnectionIceEvent = @import("RTCPeerConnectionIceEvent.zig");
const RTCStatsReport = @import("RTCStatsReport.zig");
const RTCRtp = @import("RTCRtp.zig");
const stun = @import("stun.zig");
const MediaStream = @import("../MediaStream.zig");
const MediaStreamTrack = @import("../MediaStreamTrack.zig");

const RTCRtpSender = RTCRtp.RTCRtpSender;
const RTCRtpReceiver = RTCRtp.RTCRtpReceiver;
const RTCRtpTransceiver = RTCRtp.RTCRtpTransceiver;
const RTCDTMFSender = RTCRtp.RTCDTMFSender;
const RTCCertificate = RTCRtp.RTCCertificate;

const log = lp.log;
const Execution = js.Execution;
const SdpType = RTCSessionDescription.SdpType;

pub fn registerTypes() []const type {
    return &.{
        RTCPeerConnection,
        RTCSessionDescription,
        RTCIceCandidate,
        RTCDataChannel,
        RTCPeerConnectionIceEvent,
    };
}

// https://w3c.github.io/webrtc-pc/#rtcpeerconnection-interface
//
// Offers and answers are real-looking SDP. ICE gathering is Chrome 155's:
// one UDP host candidate per transport (one per media type under the
// balanced bundle policy), whose address is the document's mDNS name. With
// STUN servers, each transport's socket is real and asks them for its
// public address, which becomes its srflx candidate; then, as Chrome does
// here, gathering stays open. Without, gathering completes 200ms later.
// No relay candidates, and ICE never connects, so data channels never open.
const RTCPeerConnection = @This();

pub const Proto = EventTarget;

_proto: *EventTarget,
_exec: *Execution,
_config: Configuration,
_signaling_state: SignalingState = .stable,
_ice_gathering_state: IceGatheringState = .new,
_closed: bool = false,
_gathering_scheduled: bool = false,
_negotiation_needed_scheduled: bool = false,

_current_local: ?*RTCSessionDescription = null,
_pending_local: ?*RTCSessionDescription = null,
_current_remote: ?*RTCSessionDescription = null,
_pending_remote: ?*RTCSessionDescription = null,
_last_offer: ?[]const u8 = null,
_last_answer: ?[]const u8 = null,

// The media m-sections this side offers, in order; the data channels'
// section follows them.
_transceivers: std.ArrayList(*RTCRtpTransceiver) = .empty,
_data_channels: std.ArrayList(*RTCDataChannel) = .empty,

// Per-connection ICE/DTLS identity, stable across offers.
_session_id: u64,
_ice_ufrag: [4]u8,
_ice_pwd: [24]u8,
_fingerprint: [32 * 3 - 1]u8,
// The RTCP CNAME of every stream this side sends.
_cname: [16]u8,
_mdns_host: [36 + ".local".len]u8,
_foundation: u32,
_srflx_foundation: u32,
// What gathering found, one per transport, in m-section order.
_transports: []Transport = &.{},
// The STUN server URLs asked, as the configuration names them.
_stun_urls: []const []const u8 = &.{},

const Transport = struct {
    // The m-section it serves: its index and mid.
    section: u16,
    mid: []const u8,
    // Its UDP socket's port: a real one when STUN asks for its public
    // address, else one from Linux's ephemeral range, as Chrome's gets.
    port: u16,
};

const SignalingState = enum {
    stable,
    @"have-local-offer",
    @"have-remote-offer",
    @"have-local-pranswer",
    @"have-remote-pranswer",
    closed,
};

const IceGatheringState = enum { new, gathering, complete };

const BundlePolicy = enum {
    balanced,
    @"max-compat",
    @"max-bundle",
    pub const js_enum_from_string = true;
};

const IceTransportPolicy = enum {
    relay,
    all,
    pub const js_enum_from_string = true;
};

const RtcpMuxPolicy = enum {
    require,
    pub const js_enum_from_string = true;
};

const Urls = union(enum) {
    one: []const u8,
    many: []const []const u8,
};

const IceServer = struct {
    credential: ?[]const u8 = null,
    urls: Urls,
    username: ?[]const u8 = null,
};

const Configuration = struct {
    bundlePolicy: BundlePolicy = .balanced,
    iceCandidatePoolSize: u8 = 0,
    iceServers: []const IceServer = &.{},
    iceTransportPolicy: IceTransportPolicy = .all,
    rtcpMuxPolicy: RtcpMuxPolicy = .require,
};

const OfferOptions = struct {
    iceRestart: bool = false,
    offerToReceiveAudio: ?js.Value = null,
    offerToReceiveVideo: ?js.Value = null,
};

const SessionDescriptionInit = struct {
    sdp: []const u8 = "",
    type: ?SdpType = null,
};

fn init(config_: ?Configuration, exec: *Execution) !*RTCPeerConnection {
    const config = try copyConfiguration(config_ orelse Configuration{}, exec);

    var session_id_bytes: [8]u8 = undefined;
    lp.io.random(&session_id_bytes);
    // Chrome's session ids are positive int64s.
    const session_id = std.mem.readInt(u64, &session_id_bytes, .little) & 0x7fff_ffff_ffff_ffff;

    var foundation_bytes: [8]u8 = undefined;
    lp.io.random(&foundation_bytes);

    var self = RTCPeerConnection{
        ._proto = undefined,
        ._exec = exec,
        ._config = config,
        ._session_id = session_id,
        ._ice_ufrag = undefined,
        ._ice_pwd = undefined,
        ._fingerprint = undefined,
        ._cname = undefined,
        ._mdns_host = mdnsHost(exec),
        ._foundation = std.mem.readInt(u32, foundation_bytes[0..4], .little),
        ._srflx_foundation = std.mem.readInt(u32, foundation_bytes[4..8], .little),
    };
    randomIceChars(&self._ice_ufrag);
    randomIceChars(&self._ice_pwd);
    randomFingerprint(&self._fingerprint);
    randomIceChars(&self._cname);

    return exec._factory.eventTarget(self);
}

// The document's mDNS name for this machine's address: Chrome gives every
// connection in one renderer the same one.
fn mdnsHost(exec: *Execution) [36 + ".local".len]u8 {
    if (exec.webrtc_mdns_host) |host| return host;
    var host: [36 + ".local".len]u8 = undefined;
    @import("../../../id.zig").uuidv4(host[0..36]);
    @memcpy(host[36..], ".local");
    exec.webrtc_mdns_host = host;
    return host;
}

// A UDP port as Linux's ephemeral range gives one.
fn randomPort() u16 {
    var bytes: [2]u8 = undefined;
    lp.io.random(&bytes);
    return 32768 + std.mem.readInt(u16, &bytes, .little) % (60999 - 32768 + 1);
}

// Validates like Chrome, and copies into the page arena: the input lives in
// the call arena.
fn copyConfiguration(config: Configuration, exec: *Execution) !Configuration {
    const arena = exec.page_arena;
    const servers = try arena.alloc(IceServer, config.iceServers.len);
    for (config.iceServers, servers) |server, *out| {
        var one: [1][]const u8 = undefined;
        const urls: []const []const u8 = switch (server.urls) {
            .one => |u| blk: {
                one[0] = u;
                break :blk &one;
            },
            .many => |m| m,
        };
        if (urls.len == 0) {
            return error.SyntaxError;
        }
        for (urls) |url| {
            const is_turn = std.mem.startsWith(u8, url, "turn:") or std.mem.startsWith(u8, url, "turns:");
            const is_stun = std.mem.startsWith(u8, url, "stun:") or std.mem.startsWith(u8, url, "stuns:");
            if (!is_turn and !is_stun) {
                return error.SyntaxError;
            }
            if (is_turn and (server.username == null or server.credential == null)) {
                return error.InvalidAccessError;
            }
        }
        out.* = .{
            .credential = if (server.credential) |c| try arena.dupe(u8, c) else null,
            .username = if (server.username) |u| try arena.dupe(u8, u) else null,
            .urls = switch (server.urls) {
                .one => |u| .{ .one = try arena.dupe(u8, u) },
                .many => |m| blk: {
                    const copy = try arena.alloc([]const u8, m.len);
                    for (m, copy) |u, *c| c.* = try arena.dupe(u8, u);
                    break :blk .{ .many = copy };
                },
            },
        };
    }
    var copy = config;
    copy.iceServers = servers;
    return copy;
}

fn randomIceChars(out: []u8) void {
    const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    lp.io.random(out);
    for (out) |*c| c.* = alphabet[c.* & 63];
}

fn randomFingerprint(out: *[32 * 3 - 1]u8) void {
    const hex = "0123456789ABCDEF";
    var bytes: [32]u8 = undefined;
    lp.io.random(&bytes);
    for (bytes, 0..) |b, i| {
        out[i * 3] = hex[b >> 4];
        out[i * 3 + 1] = hex[b & 0x0f];
        if (i < 31) out[i * 3 + 2] = ':';
    }
}

pub fn asEventTarget(self: *RTCPeerConnection) *EventTarget {
    return self._proto;
}

// === SDP ===

const MediaKind = enum { audio, video, application };

const Section = struct {
    kind: MediaKind,
    mid: []const u8,
    direction: []const u8 = "recvonly",
    // a=msid:<stream> <track>, for a section that sends, with its ssrcs
    msid: ?Msid = null,
    ssrc: u32 = 0,
    rtx_ssrc: u32 = 0,

    const Msid = struct { stream: []const u8, track: []const u8 };
};

const audio_payloads = "111 63 9 0 8 13 110 126";
const video_send_payloads = "96 97 102 103 104 107 108 109 114 115 116 117 39 40 45 46 98 99 100 101 118 119 120";
const video_receive_payloads = "96 97 98 99 100 101 35 36 37 38 102 103 104 107 108 109 114 115 116 117 39 40 41 42 43 44 45 46 47 48 118 119 120 49";

// Chrome 155's offer, verbatim.
const audio_extmaps =
    "a=extmap:1 urn:ietf:params:rtp-hdrext:ssrc-audio-level\r\n" ++
    "a=extmap:2 http://www.webrtc.org/experiments/rtp-hdrext/abs-send-time\r\n" ++
    "a=extmap:3 http://www.ietf.org/id/draft-holmer-rmcat-transport-wide-cc-extensions-01\r\n" ++
    "a=extmap:4 urn:ietf:params:rtp-hdrext:sdes:mid\r\n" ++
    "";

// After the direction and msid lines.
const audio_codecs =
    "a=rtcp-mux\r\n" ++
    "a=rtcp-rsize\r\n" ++
    "a=rtcp-xr:rcvr-rtt=all\r\n" ++
    "a=rtpmap:111 opus/48000/2\r\n" ++
    "a=rtcp-fb:111 transport-cc\r\n" ++
    "a=fmtp:111 minptime=10;useinbandfec=1\r\n" ++
    "a=rtpmap:63 red/48000/2\r\n" ++
    "a=fmtp:63 111/111\r\n" ++
    "a=rtpmap:9 G722/8000\r\n" ++
    "a=rtpmap:0 PCMU/8000\r\n" ++
    "a=rtpmap:8 PCMA/8000\r\n" ++
    "a=rtpmap:13 CN/8000\r\n" ++
    "a=rtpmap:110 telephone-event/48000\r\n" ++
    "a=rtpmap:126 telephone-event/8000\r\n" ++
    "";

//
const video_extmaps =
    "a=extmap:14 urn:ietf:params:rtp-hdrext:toffset\r\n" ++
    "a=extmap:2 http://www.webrtc.org/experiments/rtp-hdrext/abs-send-time\r\n" ++
    "a=extmap:13 urn:3gpp:video-orientation\r\n" ++
    "a=extmap:3 http://www.ietf.org/id/draft-holmer-rmcat-transport-wide-cc-extensions-01\r\n" ++
    "a=extmap:5 http://www.webrtc.org/experiments/rtp-hdrext/playout-delay\r\n" ++
    "a=extmap:6 http://www.webrtc.org/experiments/rtp-hdrext/video-content-type\r\n" ++
    "a=extmap:7 http://www.webrtc.org/experiments/rtp-hdrext/video-timing\r\n" ++
    "a=extmap:8 http://www.webrtc.org/experiments/rtp-hdrext/color-space\r\n" ++
    "a=extmap:4 urn:ietf:params:rtp-hdrext:sdes:mid\r\n" ++
    "a=extmap:10 urn:ietf:params:rtp-hdrext:sdes:rtp-stream-id\r\n" ++
    "a=extmap:11 urn:ietf:params:rtp-hdrext:sdes:repaired-rtp-stream-id\r\n" ++
    "";

// A section that sends offers what Chrome can encode...
const video_send_codecs =
    "a=rtcp-mux\r\n" ++
    "a=rtcp-rsize\r\n" ++
    "a=rtcp-xr:rcvr-rtt=all\r\n" ++
    "a=rtpmap:96 VP8/90000\r\n" ++
    "a=rtcp-fb:96 goog-remb\r\n" ++
    "a=rtcp-fb:96 transport-cc\r\n" ++
    "a=rtcp-fb:96 ccm fir\r\n" ++
    "a=rtcp-fb:96 nack\r\n" ++
    "a=rtcp-fb:96 nack pli\r\n" ++
    "a=rtpmap:97 rtx/90000\r\n" ++
    "a=fmtp:97 apt=96\r\n" ++
    "a=rtpmap:102 H264/90000\r\n" ++
    "a=rtcp-fb:102 goog-remb\r\n" ++
    "a=rtcp-fb:102 transport-cc\r\n" ++
    "a=rtcp-fb:102 ccm fir\r\n" ++
    "a=rtcp-fb:102 nack\r\n" ++
    "a=rtcp-fb:102 nack pli\r\n" ++
    "a=fmtp:102 level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42001f\r\n" ++
    "a=rtpmap:103 rtx/90000\r\n" ++
    "a=fmtp:103 apt=102\r\n" ++
    "a=rtpmap:104 H264/90000\r\n" ++
    "a=rtcp-fb:104 goog-remb\r\n" ++
    "a=rtcp-fb:104 transport-cc\r\n" ++
    "a=rtcp-fb:104 ccm fir\r\n" ++
    "a=rtcp-fb:104 nack\r\n" ++
    "a=rtcp-fb:104 nack pli\r\n" ++
    "a=fmtp:104 level-asymmetry-allowed=1;packetization-mode=0;profile-level-id=42001f\r\n" ++
    "a=rtpmap:107 rtx/90000\r\n" ++
    "a=fmtp:107 apt=104\r\n" ++
    "a=rtpmap:108 H264/90000\r\n" ++
    "a=rtcp-fb:108 goog-remb\r\n" ++
    "a=rtcp-fb:108 transport-cc\r\n" ++
    "a=rtcp-fb:108 ccm fir\r\n" ++
    "a=rtcp-fb:108 nack\r\n" ++
    "a=rtcp-fb:108 nack pli\r\n" ++
    "a=fmtp:108 level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e01f\r\n" ++
    "a=rtpmap:109 rtx/90000\r\n" ++
    "a=fmtp:109 apt=108\r\n" ++
    "a=rtpmap:114 H264/90000\r\n" ++
    "a=rtcp-fb:114 goog-remb\r\n" ++
    "a=rtcp-fb:114 transport-cc\r\n" ++
    "a=rtcp-fb:114 ccm fir\r\n" ++
    "a=rtcp-fb:114 nack\r\n" ++
    "a=rtcp-fb:114 nack pli\r\n" ++
    "a=fmtp:114 level-asymmetry-allowed=1;packetization-mode=0;profile-level-id=42e01f\r\n" ++
    "a=rtpmap:115 rtx/90000\r\n" ++
    "a=fmtp:115 apt=114\r\n" ++
    "a=rtpmap:116 H264/90000\r\n" ++
    "a=rtcp-fb:116 goog-remb\r\n" ++
    "a=rtcp-fb:116 transport-cc\r\n" ++
    "a=rtcp-fb:116 ccm fir\r\n" ++
    "a=rtcp-fb:116 nack\r\n" ++
    "a=rtcp-fb:116 nack pli\r\n" ++
    "a=fmtp:116 level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=4d001f\r\n" ++
    "a=rtpmap:117 rtx/90000\r\n" ++
    "a=fmtp:117 apt=116\r\n" ++
    "a=rtpmap:39 H264/90000\r\n" ++
    "a=rtcp-fb:39 goog-remb\r\n" ++
    "a=rtcp-fb:39 transport-cc\r\n" ++
    "a=rtcp-fb:39 ccm fir\r\n" ++
    "a=rtcp-fb:39 nack\r\n" ++
    "a=rtcp-fb:39 nack pli\r\n" ++
    "a=fmtp:39 level-asymmetry-allowed=1;packetization-mode=0;profile-level-id=4d001f\r\n" ++
    "a=rtpmap:40 rtx/90000\r\n" ++
    "a=fmtp:40 apt=39\r\n" ++
    "a=rtpmap:45 AV1/90000\r\n" ++
    "a=rtcp-fb:45 goog-remb\r\n" ++
    "a=rtcp-fb:45 transport-cc\r\n" ++
    "a=rtcp-fb:45 ccm fir\r\n" ++
    "a=rtcp-fb:45 nack\r\n" ++
    "a=rtcp-fb:45 nack pli\r\n" ++
    "a=fmtp:45 level-idx=5;profile=0;tier=0\r\n" ++
    "a=rtpmap:46 rtx/90000\r\n" ++
    "a=fmtp:46 apt=45\r\n" ++
    "a=rtpmap:98 VP9/90000\r\n" ++
    "a=rtcp-fb:98 goog-remb\r\n" ++
    "a=rtcp-fb:98 transport-cc\r\n" ++
    "a=rtcp-fb:98 ccm fir\r\n" ++
    "a=rtcp-fb:98 nack\r\n" ++
    "a=rtcp-fb:98 nack pli\r\n" ++
    "a=fmtp:98 profile-id=0\r\n" ++
    "a=rtpmap:99 rtx/90000\r\n" ++
    "a=fmtp:99 apt=98\r\n" ++
    "a=rtpmap:100 VP9/90000\r\n" ++
    "a=rtcp-fb:100 goog-remb\r\n" ++
    "a=rtcp-fb:100 transport-cc\r\n" ++
    "a=rtcp-fb:100 ccm fir\r\n" ++
    "a=rtcp-fb:100 nack\r\n" ++
    "a=rtcp-fb:100 nack pli\r\n" ++
    "a=fmtp:100 profile-id=2\r\n" ++
    "a=rtpmap:101 rtx/90000\r\n" ++
    "a=fmtp:101 apt=100\r\n" ++
    "a=rtpmap:118 red/90000\r\n" ++
    "a=rtpmap:119 rtx/90000\r\n" ++
    "a=fmtp:119 apt=118\r\n" ++
    "a=rtpmap:120 ulpfec/90000\r\n" ++
    "";

// ...and one that only receives what it can decode.
const video_receive_codecs =
    "a=rtcp-mux\r\n" ++
    "a=rtcp-rsize\r\n" ++
    "a=rtcp-xr:rcvr-rtt=all\r\n" ++
    "a=rtpmap:96 VP8/90000\r\n" ++
    "a=rtcp-fb:96 goog-remb\r\n" ++
    "a=rtcp-fb:96 transport-cc\r\n" ++
    "a=rtcp-fb:96 ccm fir\r\n" ++
    "a=rtcp-fb:96 nack\r\n" ++
    "a=rtcp-fb:96 nack pli\r\n" ++
    "a=rtpmap:97 rtx/90000\r\n" ++
    "a=fmtp:97 apt=96\r\n" ++
    "a=rtpmap:98 VP9/90000\r\n" ++
    "a=rtcp-fb:98 goog-remb\r\n" ++
    "a=rtcp-fb:98 transport-cc\r\n" ++
    "a=rtcp-fb:98 ccm fir\r\n" ++
    "a=rtcp-fb:98 nack\r\n" ++
    "a=rtcp-fb:98 nack pli\r\n" ++
    "a=fmtp:98 profile-id=0\r\n" ++
    "a=rtpmap:99 rtx/90000\r\n" ++
    "a=fmtp:99 apt=98\r\n" ++
    "a=rtpmap:100 VP9/90000\r\n" ++
    "a=rtcp-fb:100 goog-remb\r\n" ++
    "a=rtcp-fb:100 transport-cc\r\n" ++
    "a=rtcp-fb:100 ccm fir\r\n" ++
    "a=rtcp-fb:100 nack\r\n" ++
    "a=rtcp-fb:100 nack pli\r\n" ++
    "a=fmtp:100 profile-id=2\r\n" ++
    "a=rtpmap:101 rtx/90000\r\n" ++
    "a=fmtp:101 apt=100\r\n" ++
    "a=rtpmap:35 VP9/90000\r\n" ++
    "a=rtcp-fb:35 goog-remb\r\n" ++
    "a=rtcp-fb:35 transport-cc\r\n" ++
    "a=rtcp-fb:35 ccm fir\r\n" ++
    "a=rtcp-fb:35 nack\r\n" ++
    "a=rtcp-fb:35 nack pli\r\n" ++
    "a=fmtp:35 profile-id=1\r\n" ++
    "a=rtpmap:36 rtx/90000\r\n" ++
    "a=fmtp:36 apt=35\r\n" ++
    "a=rtpmap:37 VP9/90000\r\n" ++
    "a=rtcp-fb:37 goog-remb\r\n" ++
    "a=rtcp-fb:37 transport-cc\r\n" ++
    "a=rtcp-fb:37 ccm fir\r\n" ++
    "a=rtcp-fb:37 nack\r\n" ++
    "a=rtcp-fb:37 nack pli\r\n" ++
    "a=fmtp:37 profile-id=3\r\n" ++
    "a=rtpmap:38 rtx/90000\r\n" ++
    "a=fmtp:38 apt=37\r\n" ++
    "a=rtpmap:102 H264/90000\r\n" ++
    "a=rtcp-fb:102 goog-remb\r\n" ++
    "a=rtcp-fb:102 transport-cc\r\n" ++
    "a=rtcp-fb:102 ccm fir\r\n" ++
    "a=rtcp-fb:102 nack\r\n" ++
    "a=rtcp-fb:102 nack pli\r\n" ++
    "a=fmtp:102 level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42001f\r\n" ++
    "a=rtpmap:103 rtx/90000\r\n" ++
    "a=fmtp:103 apt=102\r\n" ++
    "a=rtpmap:104 H264/90000\r\n" ++
    "a=rtcp-fb:104 goog-remb\r\n" ++
    "a=rtcp-fb:104 transport-cc\r\n" ++
    "a=rtcp-fb:104 ccm fir\r\n" ++
    "a=rtcp-fb:104 nack\r\n" ++
    "a=rtcp-fb:104 nack pli\r\n" ++
    "a=fmtp:104 level-asymmetry-allowed=1;packetization-mode=0;profile-level-id=42001f\r\n" ++
    "a=rtpmap:107 rtx/90000\r\n" ++
    "a=fmtp:107 apt=104\r\n" ++
    "a=rtpmap:108 H264/90000\r\n" ++
    "a=rtcp-fb:108 goog-remb\r\n" ++
    "a=rtcp-fb:108 transport-cc\r\n" ++
    "a=rtcp-fb:108 ccm fir\r\n" ++
    "a=rtcp-fb:108 nack\r\n" ++
    "a=rtcp-fb:108 nack pli\r\n" ++
    "a=fmtp:108 level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e01f\r\n" ++
    "a=rtpmap:109 rtx/90000\r\n" ++
    "a=fmtp:109 apt=108\r\n" ++
    "a=rtpmap:114 H264/90000\r\n" ++
    "a=rtcp-fb:114 goog-remb\r\n" ++
    "a=rtcp-fb:114 transport-cc\r\n" ++
    "a=rtcp-fb:114 ccm fir\r\n" ++
    "a=rtcp-fb:114 nack\r\n" ++
    "a=rtcp-fb:114 nack pli\r\n" ++
    "a=fmtp:114 level-asymmetry-allowed=1;packetization-mode=0;profile-level-id=42e01f\r\n" ++
    "a=rtpmap:115 rtx/90000\r\n" ++
    "a=fmtp:115 apt=114\r\n" ++
    "a=rtpmap:116 H264/90000\r\n" ++
    "a=rtcp-fb:116 goog-remb\r\n" ++
    "a=rtcp-fb:116 transport-cc\r\n" ++
    "a=rtcp-fb:116 ccm fir\r\n" ++
    "a=rtcp-fb:116 nack\r\n" ++
    "a=rtcp-fb:116 nack pli\r\n" ++
    "a=fmtp:116 level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=4d001f\r\n" ++
    "a=rtpmap:117 rtx/90000\r\n" ++
    "a=fmtp:117 apt=116\r\n" ++
    "a=rtpmap:39 H264/90000\r\n" ++
    "a=rtcp-fb:39 goog-remb\r\n" ++
    "a=rtcp-fb:39 transport-cc\r\n" ++
    "a=rtcp-fb:39 ccm fir\r\n" ++
    "a=rtcp-fb:39 nack\r\n" ++
    "a=rtcp-fb:39 nack pli\r\n" ++
    "a=fmtp:39 level-asymmetry-allowed=1;packetization-mode=0;profile-level-id=4d001f\r\n" ++
    "a=rtpmap:40 rtx/90000\r\n" ++
    "a=fmtp:40 apt=39\r\n" ++
    "a=rtpmap:41 H264/90000\r\n" ++
    "a=rtcp-fb:41 goog-remb\r\n" ++
    "a=rtcp-fb:41 transport-cc\r\n" ++
    "a=rtcp-fb:41 ccm fir\r\n" ++
    "a=rtcp-fb:41 nack\r\n" ++
    "a=rtcp-fb:41 nack pli\r\n" ++
    "a=fmtp:41 level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=f4001f\r\n" ++
    "a=rtpmap:42 rtx/90000\r\n" ++
    "a=fmtp:42 apt=41\r\n" ++
    "a=rtpmap:43 H264/90000\r\n" ++
    "a=rtcp-fb:43 goog-remb\r\n" ++
    "a=rtcp-fb:43 transport-cc\r\n" ++
    "a=rtcp-fb:43 ccm fir\r\n" ++
    "a=rtcp-fb:43 nack\r\n" ++
    "a=rtcp-fb:43 nack pli\r\n" ++
    "a=fmtp:43 level-asymmetry-allowed=1;packetization-mode=0;profile-level-id=f4001f\r\n" ++
    "a=rtpmap:44 rtx/90000\r\n" ++
    "a=fmtp:44 apt=43\r\n" ++
    "a=rtpmap:45 AV1/90000\r\n" ++
    "a=rtcp-fb:45 goog-remb\r\n" ++
    "a=rtcp-fb:45 transport-cc\r\n" ++
    "a=rtcp-fb:45 ccm fir\r\n" ++
    "a=rtcp-fb:45 nack\r\n" ++
    "a=rtcp-fb:45 nack pli\r\n" ++
    "a=fmtp:45 level-idx=5;profile=0;tier=0\r\n" ++
    "a=rtpmap:46 rtx/90000\r\n" ++
    "a=fmtp:46 apt=45\r\n" ++
    "a=rtpmap:47 AV1/90000\r\n" ++
    "a=rtcp-fb:47 goog-remb\r\n" ++
    "a=rtcp-fb:47 transport-cc\r\n" ++
    "a=rtcp-fb:47 ccm fir\r\n" ++
    "a=rtcp-fb:47 nack\r\n" ++
    "a=rtcp-fb:47 nack pli\r\n" ++
    "a=fmtp:47 level-idx=5;profile=1;tier=0\r\n" ++
    "a=rtpmap:48 rtx/90000\r\n" ++
    "a=fmtp:48 apt=47\r\n" ++
    "a=rtpmap:118 red/90000\r\n" ++
    "a=rtpmap:119 rtx/90000\r\n" ++
    "a=fmtp:119 apt=118\r\n" ++
    "a=rtpmap:120 ulpfec/90000\r\n" ++
    "a=rtpmap:49 flexfec-03/90000\r\n" ++
    "a=rtcp-fb:49 goog-remb\r\n" ++
    "a=rtcp-fb:49 transport-cc\r\n" ++
    "a=fmtp:49 repair-window=10000000\r\n" ++
    "";

fn writeSdp(self: *const RTCPeerConnection, sections: []const Section, setup: []const u8, exec: *const Execution) ![]const u8 {
    var buf = std.Io.Writer.Allocating.init(exec.call_arena);
    const w = &buf.writer;

    try w.print("v=0\r\no=- {d} 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n", .{self._session_id});
    if (sections.len > 0) {
        try w.writeAll("a=group:BUNDLE");
        for (sections) |s| try w.print(" {s}", .{s.mid});
        try w.writeAll("\r\n");
    }
    try w.writeAll("a=extmap-allow-mixed\r\na=msid-semantic: WMS\r\n");

    for (sections) |s| {
        const sends = s.msid != null;
        switch (s.kind) {
            .audio => try w.print("m=audio 9 UDP/TLS/RTP/SAVPF {s}\r\nc=IN IP4 0.0.0.0\r\na=rtcp:9 IN IP4 0.0.0.0\r\n", .{audio_payloads}),
            .video => try w.print("m=video 9 UDP/TLS/RTP/SAVPF {s}\r\nc=IN IP4 0.0.0.0\r\na=rtcp:9 IN IP4 0.0.0.0\r\n", .{
                if (sends) video_send_payloads else video_receive_payloads,
            }),
            .application => try w.writeAll("m=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\nc=IN IP4 0.0.0.0\r\n"),
        }
        try w.print("a=ice-ufrag:{s}\r\na=ice-pwd:{s}\r\na=ice-options:trickle\r\na=fingerprint:sha-256 {s}\r\na=setup:{s}\r\na=mid:{s}\r\n", .{
            &self._ice_ufrag,
            &self._ice_pwd,
            &self._fingerprint,
            setup,
            s.mid,
        });
        if (s.kind == .application) {
            try w.writeAll("a=sctp-port:5000\r\na=max-message-size:262144\r\n");
            continue;
        }
        try w.writeAll(if (s.kind == .audio) audio_extmaps else video_extmaps);
        try w.print("a={s}\r\n", .{s.direction});
        if (s.msid) |msid| {
            try w.print("a=msid:{s} {s}\r\n", .{ msid.stream, msid.track });
        }
        try w.writeAll(switch (s.kind) {
            .audio => audio_codecs,
            else => if (sends) video_send_codecs else video_receive_codecs,
        });
        if (s.msid) |msid| {
            // video sends with an rtx stream
            if (s.kind == .video) {
                try w.print("a=ssrc-group:FID {d} {d}\r\n", .{ s.ssrc, s.rtx_ssrc });
            }
            try w.print("a=ssrc:{d} cname:{s}\r\na=ssrc:{d} msid:{s} {s}\r\n", .{ s.ssrc, &self._cname, s.ssrc, msid.stream, msid.track });
            if (s.kind == .video) {
                try w.print("a=ssrc:{d} cname:{s}\r\na=ssrc:{d} msid:{s} {s}\r\n", .{ s.rtx_ssrc, &self._cname, s.rtx_ssrc, msid.stream, msid.track });
            }
        }
    }
    return buf.written();
}

// One section per live transceiver, in the order they were added, then the
// data channels' section.
fn offerSections(self: *const RTCPeerConnection, exec: *const Execution) ![]const Section {
    var sections: std.ArrayList(Section) = .empty;
    for (self._transceivers.items) |t| {
        if (t._stopped) continue;
        const sends = t._direction == .sendrecv or t._direction == .sendonly;
        try sections.append(exec.call_arena, .{
            .kind = switch (t._kind) {
                .audio => .audio,
                .video => .video,
            },
            .mid = t._mid orelse try std.fmt.allocPrint(exec.call_arena, "{d}", .{sections.items.len}),
            .direction = @tagName(t._direction),
            .msid = if (sends) .{ .stream = t._stream_id, .track = &t._sender._track_id } else null,
            .ssrc = t._sender._ssrc,
            .rtx_ssrc = t._sender._rtx_ssrc,
        });
    }
    if (self._data_channels.items.len > 0) {
        try sections.append(exec.call_arena, .{
            .kind = .application,
            .mid = try std.fmt.allocPrint(exec.call_arena, "{d}", .{sections.items.len}),
        });
    }
    return sections.items;
}

// An offer set as the local description gives each transceiver it names
// its mid.
fn assignMids(self: *RTCPeerConnection, exec: *const Execution) !void {
    var index: usize = 0;
    for (self._transceivers.items) |t| {
        if (t._stopped) continue;
        if (t._mid == null) {
            t._mid = try std.fmt.allocPrint(exec.page_arena, "{d}", .{index});
        }
        index += 1;
    }
}

// One answer section per m-line of the remote offer, with its mid.
fn answerSections(remote_sdp: []const u8, exec: *const Execution) ![]const Section {
    var sections: std.ArrayList(Section) = .empty;
    var lines = std.mem.tokenizeAny(u8, remote_sdp, "\r\n");
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "m=")) {
            const kind: MediaKind = if (std.mem.startsWith(u8, line, "m=audio"))
                .audio
            else if (std.mem.startsWith(u8, line, "m=video"))
                .video
            else
                .application;
            try sections.append(exec.call_arena, .{
                .kind = kind,
                .mid = try std.fmt.allocPrint(exec.call_arena, "{d}", .{sections.items.len}),
                .direction = "inactive",
            });
            continue;
        }
        if (sections.items.len == 0) continue;
        const current = &sections.items[sections.items.len - 1];
        if (std.mem.startsWith(u8, line, "a=mid:")) {
            current.mid = line["a=mid:".len..];
        } else if (std.mem.eql(u8, line, "a=sendrecv") or std.mem.eql(u8, line, "a=sendonly")) {
            // we have nothing to send back
            current.direction = "recvonly";
        }
    }
    return sections.items;
}

fn hasMediaSection(sdp: []const u8) bool {
    return std.mem.startsWith(u8, sdp, "m=") or std.mem.indexOf(u8, sdp, "\nm=") != null;
}

fn isSdp(sdp: []const u8) bool {
    return std.mem.startsWith(u8, sdp, "v=");
}

// === Offer / answer ===

fn createOffer(self: *RTCPeerConnection, options_: ?OfferOptions, exec: *Execution) !js.Promise {
    if (self._closed) {
        return error.InvalidStateError;
    }
    if (options_) |options| {
        if (options.offerToReceiveAudio) |v| {
            if (v.toBool()) try self.offerToReceive(.audio, exec);
        }
        if (options.offerToReceiveVideo) |v| {
            if (v.toBool()) try self.offerToReceive(.video, exec);
        }
    }
    const sdp = try self.writeSdp(try self.offerSections(exec), "actpass", exec);
    self._last_offer = try exec.page_arena.dupe(u8, sdp);
    return self.resolveLater(.{ .describe = .{ .sdp = self._last_offer.?, .type = .offer } });
}

// The legacy offerToReceive* options: make the kind's transceivers receive,
// adding a recvonly one if there is none.
fn offerToReceive(self: *RTCPeerConnection, kind: MediaStreamTrack.Kind, exec: *Execution) !void {
    var found = false;
    for (self._transceivers.items) |t| {
        if (t._stopped or t._kind != kind) continue;
        found = true;
        t._direction = switch (t._direction) {
            .sendonly => .sendrecv,
            .inactive => .recvonly,
            else => |d| d,
        };
    }
    if (!found) {
        try self._transceivers.append(exec.page_arena, try RTCRtpTransceiver.create(kind, .recvonly, null, exec));
    }
}

fn createAnswer(self: *RTCPeerConnection, _: ?js.Value, exec: *Execution) !js.Promise {
    if (self._closed) {
        return error.InvalidStateError;
    }
    const remote = self.getRemoteDescription() orelse return error.InvalidStateError;
    switch (self._signaling_state) {
        .@"have-remote-offer", .@"have-local-pranswer" => {},
        else => return error.InvalidStateError,
    }
    const sdp = try self.writeSdp(try answerSections(remote._sdp, exec), "active", exec);
    self._last_answer = try exec.page_arena.dupe(u8, sdp);
    return self.resolveLater(.{ .describe = .{ .sdp = self._last_answer.?, .type = .answer } });
}

fn setLocalDescription(self: *RTCPeerConnection, init_: ?SessionDescriptionInit, exec: *Execution) !js.Promise {
    if (self._closed) {
        return error.InvalidStateError;
    }
    const desc_init = init_ orelse SessionDescriptionInit{};

    // An absent type means "whatever fits the signaling state" (the
    // parameterless setLocalDescription()).
    const typ: SdpType = desc_init.type orelse switch (self._signaling_state) {
        .stable, .@"have-local-offer", .@"have-remote-pranswer" => .offer,
        else => .answer,
    };

    var sdp = desc_init.sdp;
    if (typ != .rollback and sdp.len == 0) {
        sdp = switch (typ) {
            .offer => self._last_offer orelse blk: {
                const offer = try self.writeSdp(try self.offerSections(exec), "actpass", exec);
                self._last_offer = try exec.page_arena.dupe(u8, offer);
                break :blk offer;
            },
            .answer, .pranswer => self._last_answer orelse blk: {
                const remote = self.getRemoteDescription() orelse return error.InvalidStateError;
                const answer = try self.writeSdp(try answerSections(remote._sdp, exec), "active", exec);
                self._last_answer = try exec.page_arena.dupe(u8, answer);
                break :blk answer;
            },
            .rollback => unreachable,
        };
    }
    if (typ != .rollback and !isSdp(sdp)) {
        return error.OperationError;
    }

    const state = self._signaling_state;
    const next: SignalingState = switch (typ) {
        .offer => switch (state) {
            .stable, .@"have-local-offer" => .@"have-local-offer",
            else => return error.InvalidStateError,
        },
        .pranswer => switch (state) {
            .@"have-remote-offer", .@"have-local-pranswer" => .@"have-local-pranswer",
            else => return error.InvalidStateError,
        },
        .answer => switch (state) {
            .@"have-remote-offer", .@"have-local-pranswer" => .stable,
            else => return error.InvalidStateError,
        },
        .rollback => switch (state) {
            .@"have-local-offer" => .stable,
            else => return error.InvalidStateError,
        },
    };

    // Like Chrome, the description and the signaling state change a task
    // later: the call returns with both as they were.
    return self.resolveLater(.{ .apply_local = .{
        .type = typ,
        .sdp = try exec.page_arena.dupe(u8, sdp),
        .next = next,
    } });
}

fn applyLocalDescription(self: *RTCPeerConnection, typ: SdpType, sdp: []const u8, next: SignalingState) !void {
    if (self._closed) return;
    const exec = self._exec;
    switch (typ) {
        .offer, .pranswer => self._pending_local = try RTCSessionDescription.create(typ, sdp, exec),
        .answer => {
            self._current_local = try RTCSessionDescription.create(typ, sdp, exec);
            self._current_remote = self._pending_remote;
            self._pending_local = null;
            self._pending_remote = null;
        },
        .rollback => self._pending_local = null,
    }

    if (typ == .offer) {
        try self.assignMids(exec);
    }
    self.setSignalingState(next);
    if (typ != .rollback and hasMediaSection(sdp)) {
        try self.scheduleGathering();
    }
}

fn setRemoteDescription(self: *RTCPeerConnection, desc_init: SessionDescriptionInit, exec: *Execution) !js.Promise {
    if (self._closed) {
        return error.InvalidStateError;
    }
    const typ = desc_init.type orelse return exec.js.typeError("Failed to execute 'setRemoteDescription' on 'RTCPeerConnection': The provided value is not of type 'RTCSessionDescriptionInit'.");
    if (typ != .rollback and !isSdp(desc_init.sdp)) {
        return error.OperationError;
    }

    const state = self._signaling_state;
    const next: SignalingState = switch (typ) {
        .offer => switch (state) {
            .stable, .@"have-remote-offer" => .@"have-remote-offer",
            else => return error.InvalidStateError,
        },
        .pranswer => switch (state) {
            .@"have-local-offer", .@"have-remote-pranswer" => .@"have-remote-pranswer",
            else => return error.InvalidStateError,
        },
        .answer => switch (state) {
            .@"have-local-offer", .@"have-remote-pranswer" => .stable,
            else => return error.InvalidStateError,
        },
        .rollback => switch (state) {
            .@"have-remote-offer" => .stable,
            else => return error.InvalidStateError,
        },
    };

    switch (typ) {
        .offer, .pranswer => {
            self._pending_remote = try RTCSessionDescription.create(typ, desc_init.sdp, exec);
            if (typ == .offer) self._last_answer = null;
        },
        .answer => {
            self._current_remote = try RTCSessionDescription.create(typ, desc_init.sdp, exec);
            self._current_local = self._pending_local;
            self._pending_local = null;
            self._pending_remote = null;
        },
        .rollback => self._pending_remote = null,
    }

    self.setSignalingState(next);
    return exec.js.local.?.resolvePromise(js.Undefined{});
}

fn addIceCandidate(self: *RTCPeerConnection, _: ?js.Value, exec: *Execution) !js.Promise {
    if (self._closed) {
        return error.InvalidStateError;
    }
    if (self.getRemoteDescription() == null) {
        return error.InvalidStateError;
    }
    // Remote candidates are accepted and ignored: we never run connectivity
    // checks.
    return exec.js.local.?.resolvePromise(js.Undefined{});
}

fn setSignalingState(self: *RTCPeerConnection, state: SignalingState) void {
    if (self._signaling_state == state) {
        return;
    }
    self._signaling_state = state;
    self.fire("signalingstatechange");
}

// === Media ===

const TransceiverInit = struct {
    direction: RTCRtpTransceiver.Direction = .sendrecv,
    sendEncodings: ?js.Value = null,
    streams: []const *MediaStream = &.{},
};

fn closedError(exec: *Execution) error{InvalidStateError} {
    return exec.js.fail(error.InvalidStateError, "The RTCPeerConnection's signalingState is 'closed'.", .{});
}

fn addTransceiver(self: *RTCPeerConnection, track_or_kind: js.Value, init_: ?TransceiverInit, exec: *Execution) !*RTCRtpTransceiver {
    if (self._closed) {
        return closedError(exec);
    }
    const options = init_ orelse TransceiverInit{};
    var track: ?*MediaStreamTrack = null;
    if (track_or_kind.isObject()) {
        track = track_or_kind.toZig(*MediaStreamTrack) catch null;
    }
    const kind = if (track) |t| t._kind else std.meta.stringToEnum(MediaStreamTrack.Kind, try track_or_kind.toDomString()) orelse {
        return exec.js.fail(error.TypeError, "The argument provided as parameter 1 is not a valid MediaStreamTrack kind ('audio' or 'video').", .{});
    };
    const transceiver = try RTCRtpTransceiver.create(kind, options.direction, track, exec);
    if (options.streams.len > 0) {
        transceiver._stream_id = try exec.page_arena.dupe(u8, &options.streams[0]._id);
    }
    try self._transceivers.append(exec.page_arena, transceiver);
    try self.scheduleNegotiationNeeded();
    return transceiver;
}

// Reuses a transceiver of the track's kind whose sender never had a track,
// else adds a sendrecv one.
fn addTrack(self: *RTCPeerConnection, track: *MediaStreamTrack, streams: js.Variadic(js.Value), exec: *Execution) !*RTCRtpSender {
    if (self._closed) {
        return closedError(exec);
    }
    var stream_id: []const u8 = "-";
    for (streams.values, 0..) |value, i| {
        const stream = value.toZig(*MediaStream) catch {
            return exec.js.fail(error.TypeError, "parameter {d} is not of type 'MediaStream'.", .{i + 2});
        };
        if (i == 0) stream_id = try exec.page_arena.dupe(u8, &stream._id);
    }
    for (self._transceivers.items) |t| {
        if (t._sender._track == track) {
            return exec.js.fail(error.InvalidAccessError, "A sender already exists for the track.", .{});
        }
    }
    for (self._transceivers.items) |t| {
        if (t._stopped or t._kind != track._kind or t._sender._used) continue;
        t._sender._track = track;
        t._sender._track_id = track._id;
        t._sender._used = true;
        t._stream_id = stream_id;
        t._direction = switch (t._direction) {
            .recvonly => .sendrecv,
            .inactive => .sendonly,
            else => |d| d,
        };
        try self.scheduleNegotiationNeeded();
        return t._sender;
    }
    const transceiver = try RTCRtpTransceiver.create(track._kind, .sendrecv, track, exec);
    transceiver._stream_id = stream_id;
    try self._transceivers.append(exec.page_arena, transceiver);
    try self.scheduleNegotiationNeeded();
    return transceiver._sender;
}

fn removeTrack(self: *RTCPeerConnection, sender: *RTCRtpSender, exec: *Execution) !void {
    if (self._closed) {
        return closedError(exec);
    }
    for (self._transceivers.items) |t| {
        if (t._sender != sender) continue;
        if (sender._track == null) return;
        sender._track = null;
        t._direction = switch (t._direction) {
            .sendrecv => .recvonly,
            .sendonly => .inactive,
            else => |d| d,
        };
        try self.scheduleNegotiationNeeded();
        return;
    }
    return exec.js.fail(error.InvalidAccessError, "The sender was not created by this peer connection.", .{});
}

fn createDTMFSender(self: *RTCPeerConnection, track: *MediaStreamTrack, exec: *Execution) !*RTCDTMFSender {
    if (track._kind != .audio) {
        return exec.js.fail(error.SyntaxError, "track.kind is not 'audio'.", .{});
    }
    for (self._transceivers.items) |t| {
        if (t._sender._track == track) return (try t._sender.getDtmf(exec)).?;
    }
    return exec.js.fail(error.SyntaxError, "No RTCRtpSender is available for the track provided.", .{});
}

// Chrome keeps the legacy stream methods, but a stream added is not kept.
fn addStream(_: *RTCPeerConnection, _: *MediaStream) void {}

fn removeStream(_: *RTCPeerConnection, _: *MediaStream) void {}

fn getStreams(_: *const RTCPeerConnection) []const *MediaStream {
    return &.{};
}

fn getTransceivers(self: *const RTCPeerConnection) []const *RTCRtpTransceiver {
    return self._transceivers.items;
}

fn getSenders(self: *const RTCPeerConnection, exec: *const Execution) ![]const *RTCRtpSender {
    const out = try exec.call_arena.alloc(*RTCRtpSender, self._transceivers.items.len);
    for (self._transceivers.items, out) |t, *sender| sender.* = t._sender;
    return out;
}

fn getReceivers(self: *const RTCPeerConnection, exec: *const Execution) ![]const *RTCRtpReceiver {
    const out = try exec.call_arena.alloc(*RTCRtpReceiver, self._transceivers.items.len);
    for (self._transceivers.items, out) |t, *receiver| receiver.* = t._receiver;
    return out;
}

// === Stats ===

// What Chrome reports before any media flows: the peer connection, each
// data channel, and audio playout once there is an audio receiver. Members
// in Chrome's order.
fn getStats(self: *RTCPeerConnection, selector: ?js.Value, exec: *Execution) !js.Promise {
    const local = exec.js.local.?;
    var stats: std.ArrayList(RTCStatsReport.Stat) = .empty;

    if (selector) |value| {
        if (!value.isNullOrUndefined()) {
            const track = value.toZig(*MediaStreamTrack) catch {
                return exec.js.fail(error.TypeError, "parameter 1 is not of type 'MediaStreamTrack'.", .{});
            };
            for (self._transceivers.items) |t| {
                if (t._sender._track == track or t._receiver._track == track) {
                    return local.resolvePromise(try RTCStatsReport.create(stats.items, exec));
                }
            }
            return exec.js.fail(error.InvalidAccessError, "There is no sender or receiver for the track.", .{});
        }
    }

    const timestamp = @as(f64, @floatFromInt(lp.datetime.microTimestamp(.real))) / 1000;
    const zero: u32 = 0;
    for (self._transceivers.items) |t| {
        if (t._kind != .audio) continue;
        const stat = local.newObject();
        _ = try stat.set("id", "AP", .{});
        _ = try stat.set("timestamp", timestamp, .{});
        _ = try stat.set("type", "media-playout", .{});
        _ = try stat.set("kind", "audio", .{});
        _ = try stat.set("synthesizedSamplesDuration", zero, .{});
        _ = try stat.set("synthesizedSamplesEvents", zero, .{});
        _ = try stat.set("totalPlayoutDelay", zero, .{});
        _ = try stat.set("totalSamplesCount", zero, .{});
        _ = try stat.set("totalSamplesDuration", zero, .{});
        try stats.append(exec.call_arena, .{ .id = "AP", .value = stat });
        break;
    }
    for (self._data_channels.items, 0..) |channel, i| {
        const id = try std.fmt.allocPrint(exec.call_arena, "D{d}", .{i + 1});
        const stat = local.newObject();
        _ = try stat.set("id", id, .{});
        _ = try stat.set("timestamp", timestamp, .{});
        _ = try stat.set("type", "data-channel", .{});
        _ = try stat.set("bytesReceived", zero, .{});
        _ = try stat.set("bytesSent", zero, .{});
        if (channel._id) |channel_id| {
            _ = try stat.set("dataChannelIdentifier", channel_id, .{});
        }
        _ = try stat.set("label", channel._label, .{});
        _ = try stat.set("messagesReceived", zero, .{});
        _ = try stat.set("messagesSent", zero, .{});
        _ = try stat.set("protocol", channel._protocol, .{});
        _ = try stat.set("state", @tagName(channel._ready_state), .{});
        try stats.append(exec.call_arena, .{ .id = id, .value = stat });
    }
    const pc = local.newObject();
    _ = try pc.set("id", "P", .{});
    _ = try pc.set("timestamp", timestamp, .{});
    _ = try pc.set("type", "peer-connection", .{});
    _ = try pc.set("dataChannelsClosed", zero, .{});
    _ = try pc.set("dataChannelsOpened", zero, .{});
    try stats.append(exec.call_arena, .{ .id = "P", .value = pc });

    return local.resolvePromise(try RTCStatsReport.create(stats.items, exec));
}

// === Certificates ===

const thirty_days_ms: f64 = 30 * 24 * 60 * 60 * 1000;

// ECDSA P-256 and RSASSA-PKCS1-v1_5, as Chrome accepts. The certificate is
// never made, only its expiry and a fingerprint.
fn generateCertificate(keygen: js.Value, exec: *Execution) !js.Promise {
    var params: ?js.Object = null;
    const name = blk: {
        if (keygen.isObject()) {
            const obj = keygen.toObject();
            params = obj;
            const value = try obj.get("name");
            if (value.isString() == null) {
                return exec.js.fail(error.TypeError, "Algorithm: name: Missing or not a string", .{});
            }
            break :blk try value.toStringSlice();
        }
        break :blk try keygen.toDomString();
    };

    if (std.ascii.eqlIgnoreCase(name, "ECDSA")) {
        const curve = if (params) |p| try p.get("namedCurve") else null;
        if (curve == null or curve.?.isString() == null) {
            return exec.js.fail(error.TypeError, "EcKeyGenParams: namedCurve: Missing or not a string", .{});
        }
        if (!std.mem.eql(u8, try curve.?.toStringSlice(), "P-256")) {
            return exec.js.fail(error.NotSupportedError, "The 1st argument provided is an AlgorithmIdentifier with a supported algorithm name, but the parameters are not supported.", .{});
        }
    } else if (!std.ascii.eqlIgnoreCase(name, "RSASSA-PKCS1-v1_5")) {
        return exec.js.fail(error.NotSupportedError, "Algorithm: Unrecognized name", .{});
    }

    var expires = thirty_days_ms;
    if (params) |p| {
        const value = try p.get("expires");
        if (value.isNumber()) expires = try value.toF64();
    }
    const now: f64 = @floatFromInt(lp.datetime.milliTimestamp(.real));
    return exec.js.local.?.resolvePromise(try RTCCertificate.create(now + expires, exec));
}

// === Data channels ===

fn createDataChannel(self: *RTCPeerConnection, label: []const u8, opts_: ?RTCDataChannel.Init, exec: *Execution) !*RTCDataChannel {
    if (self._closed) {
        return error.InvalidStateError;
    }
    const channel = try RTCDataChannel.create(label, opts_ orelse RTCDataChannel.Init{}, exec);
    const first = self._data_channels.items.len == 0;
    try self._data_channels.append(exec.page_arena, channel);
    if (first) {
        try self.scheduleNegotiationNeeded();
    }
    return channel;
}

fn scheduleNegotiationNeeded(self: *RTCPeerConnection) !void {
    if (self._negotiation_needed_scheduled) {
        return;
    }
    self._negotiation_needed_scheduled = true;
    try self.schedule(.negotiation_needed);
}

// === ICE gathering ===

fn scheduleGathering(self: *RTCPeerConnection) !void {
    if (self._gathering_scheduled) {
        return;
    }
    self._gathering_scheduled = true;
    try self.schedule(.gather);
}

fn gather(self: *RTCPeerConnection) !void {
    if (self._closed) {
        return;
    }
    const exec = self._exec;

    self._ice_gathering_state = .gathering;
    self.fire("icegatheringstatechange");
    if (self._closed) return;

    // With a relay-only policy (and no TURN reachable) nothing is gathered.
    const local = self.getLocalDescription() orelse return self.completeGathering();
    if (self._config.iceTransportPolicy != .all) return self.completeGathering();

    self._transports = try self.transportsFor(local);

    // Each transport's socket, when STUN servers can tell it its public
    // address. Not past a proxy, which UDP would go around.
    var servers: [stun.max_servers]stun.Server = undefined;
    const urls = try exec.page_arena.alloc([]const u8, stun.max_servers);
    var server_count: usize = 0;
    if (exec.session.browser.app.config.httpProxy() == null) {
        for (self._config.iceServers) |server| {
            var one: [1][]const u8 = undefined;
            const list: []const []const u8 = switch (server.urls) {
                .one => |u| blk: {
                    one[0] = u;
                    break :blk &one;
                },
                .many => |m| m,
            };
            for (list) |url| {
                if (server_count == stun.max_servers) break;
                servers[server_count] = stun.parseUrl(url) orelse continue;
                urls[server_count] = url;
                server_count += 1;
            }
        }
    }
    self._stun_urls = urls[0..server_count];

    var gatherer: ?*stun.Gatherer = null;
    if (server_count > 0 and self._transports.len <= stun.max_sockets) {
        var sockets: [stun.max_sockets]std.c.fd_t = undefined;
        var opened: usize = 0;
        for (self._transports) |*t| {
            const socket = stun.openSocket() orelse break;
            sockets[opened] = socket.fd;
            t.port = socket.port;
            opened += 1;
        }
        if (opened == self._transports.len) {
            gatherer = stun.Gatherer.start(lp.io, sockets[0..opened], servers[0..server_count]) catch |err| blk: {
                log.warn(.js, "RTCPeerConnection stun", .{ .err = err });
                break :blk null;
            };
        } else {
            for (sockets[0..opened]) |fd| stun.closeSocket(fd);
        }
    }
    if (gatherer == null) {
        for (self._transports) |*t| t.port = randomPort();
    }

    for (self._transports) |t| {
        if (self._closed) break;
        const prefix = try std.fmt.allocPrint(
            exec.page_arena,
            "candidate:{d} 1 udp 2113937151 {s} {d} typ host generation 0",
            .{ self._foundation, &self._mdns_host, t.port },
        );
        try self.addCandidate(t, prefix, "", null);
    }

    if (gatherer) |g| {
        // Stays open, like Chrome's with a STUN server.
        try StunPoll.start(self, g);
        return;
    }
    if (self._closed) return;
    try self.scheduleAfter(.complete_gathering, 200);
}

fn completeGathering(self: *RTCPeerConnection) void {
    if (self._closed) return;
    self._ice_gathering_state = .complete;
    self.fire("icegatheringstatechange");
    if (self._closed) return;
    self.fireIceCandidate(null);
}

// A candidate for transport `t`: added to its m-section of localDescription,
// then fired. `prefix` is the candidate up to its generation. The event's
// candidate names its ufrag; the SDP line doesn't, the m-section's
// a=ice-ufrag does.
fn addCandidate(self: *RTCPeerConnection, t: Transport, prefix: []const u8, url: []const u8, default_address: ?stun.Address) !void {
    const exec = self._exec;
    const line = try std.fmt.allocPrint(exec.page_arena, "{s} ufrag {s} network-cost 999", .{ prefix, &self._ice_ufrag });
    const candidate = try RTCIceCandidate.create(.{
        .candidate = line,
        .sdpMid = t.mid,
        .sdpMLineIndex = t.section,
        .usernameFragment = &self._ice_ufrag,
    }, exec);
    candidate._url = url;
    try self.addCandidateToLocalDescription(t.section, try std.fmt.allocPrint(exec.page_arena, "{s} network-cost 999", .{prefix}), default_address);
    self.fireIceCandidate(candidate);
}

// The transports the local description needs, as Chrome gathers for an
// offer: under the balanced policy one per media type, at its first
// m-section; one per m-section under max-compat; one in all under
// max-bundle. An answer has negotiated its bundle: one.
fn transportsFor(self: *const RTCPeerConnection, local: *const RTCSessionDescription) ![]Transport {
    const exec = self._exec;
    var out: std.ArrayList(Transport) = .empty;
    var seen: [3]bool = @splat(false);
    var index: u16 = 0;
    var lines = std.mem.splitSequence(u8, local._sdp, "\r\n");
    var current: ?MediaKind = null;
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "m=")) {
            current = if (std.mem.startsWith(u8, line, "m=audio"))
                .audio
            else if (std.mem.startsWith(u8, line, "m=video"))
                .video
            else
                .application;
            index += 1;
            continue;
        }
        const kind = current orelse continue;
        if (!std.mem.startsWith(u8, line, "a=mid:")) continue;
        current = null;
        const own = switch (self._config.bundlePolicy) {
            .@"max-bundle" => out.items.len == 0,
            .@"max-compat" => true,
            .balanced => !seen[@backingInt(kind)],
        };
        const bundled = (local._type orelse .offer) != .offer and out.items.len > 0;
        if (!own or bundled) continue;
        seen[@backingInt(kind)] = true;
        try out.append(exec.page_arena, .{
            .section = index - 1,
            .mid = try exec.page_arena.dupe(u8, line["a=mid:".len..]),
            .port = 0,
        });
    }
    return out.items;
}

fn srflxCandidate(self: *RTCPeerConnection, t: Transport, address: stun.Address, url: []const u8) !void {
    const prefix = try std.fmt.allocPrint(
        self._exec.page_arena,
        "candidate:{d} 1 udp 1677729535 {d}.{d}.{d}.{d} {d} typ srflx raddr 0.0.0.0 rport 0 generation 0",
        .{ self._srflx_foundation, address.ip[0], address.ip[1], address.ip[2], address.ip[3], address.port },
    );
    try self.addCandidate(t, prefix, url, address);
}

// Hands the page each transport's public address as its STUN exchange
// learns it.
const StunPoll = struct {
    pc: *RTCPeerConnection,
    gatherer: *stun.Gatherer,
    fired: [stun.max_sockets]bool = @splat(false),

    const poll_ms = 10;

    fn start(pc: *RTCPeerConnection, gatherer: *stun.Gatherer) !void {
        const exec = pc._exec;
        const self = exec._factory.create(StunPoll{ .pc = pc, .gatherer = gatherer }) catch |err| {
            gatherer.release();
            return err;
        };
        exec.js.scheduler.add(self, run, poll_ms, .{
            .name = "RTCPeerConnection stun",
            .finalizer = cancelled,
        }) catch |err| {
            cancelled(self);
            return err;
        };
    }

    fn cancelled(ctx: *anyopaque) void {
        const self: *StunPoll = @ptrCast(@alignCast(ctx));
        self.gatherer.release();
        self.pc._exec._factory.destroy(self);
    }

    fn run(ctx: *anyopaque) !?u32 {
        const self: *StunPoll = @ptrCast(@alignCast(ctx));
        const pc = self.pc;
        // Every result is in before `done` is.
        const done = self.gatherer.isDone();
        for (pc._transports, 0..) |t, i| {
            if (pc._closed) break;
            if (self.fired[i]) continue;
            const result = &self.gatherer.results[i];
            if (!result.ready.load(.acquire)) continue;
            self.fired[i] = true;
            pc.srflxCandidate(t, result.address, pc._stun_urls[result.server]) catch |err| {
                log.warn(.js, "RTCPeerConnection srflx", .{ .err = err });
            };
        }
        if (done or pc._closed) {
            cancelled(self);
            return null;
        }
        return poll_ms;
    }
};

// Gathered candidates show up in localDescription, in their m-section, as
// Chrome writes them: after its last candidate, else after its a=rtcp line,
// else after its c= line. A srflx candidate's address becomes the section's
// default (its m= port and c= address).
fn addCandidateToLocalDescription(self: *RTCPeerConnection, section: u16, line: []const u8, default_address: ?stun.Address) !void {
    const slot: *?*RTCSessionDescription = if (self._pending_local != null) &self._pending_local else &self._current_local;
    const desc = slot.* orelse return;
    const exec = self._exec;
    const sdp = desc._sdp;

    // The section: its m= line to the next one.
    var start: usize = 0;
    var k: u16 = 0;
    while (true) {
        const m = std.mem.indexOfPos(u8, sdp, start, "\r\nm=") orelse return;
        start = m + 2;
        if (k == section) break;
        k += 1;
    }
    const end = if (std.mem.indexOfPos(u8, sdp, start, "\r\nm=")) |e| e + 2 else sdp.len;
    const body = sdp[start..end];

    const at = start + blk: {
        if (std.mem.lastIndexOf(u8, body, "\r\na=candidate:")) |last| {
            break :blk (std.mem.indexOfPos(u8, body, last + 2, "\r\n") orelse return) + 2;
        }
        const c = std.mem.indexOf(u8, body, "\r\nc=") orelse return;
        var after = (std.mem.indexOfPos(u8, body, c + 2, "\r\n") orelse return) + 2;
        if (std.mem.startsWith(u8, body[after..], "a=rtcp:")) {
            after = (std.mem.indexOfPos(u8, body, after, "\r\n") orelse return) + 2;
        }
        break :blk after;
    };
    var updated = try std.mem.concat(exec.page_arena, u8, &.{ sdp[0..at], "a=", line, "\r\n", sdp[at..] });

    if (default_address) |address| {
        // m=<media> <port> <proto> ...
        const m_end = std.mem.indexOfPos(u8, updated, start, "\r\n") orelse return;
        const port_start = (std.mem.indexOfScalarPos(u8, updated, start, ' ') orelse return) + 1;
        const port_end = std.mem.indexOfScalarPos(u8, updated, port_start, ' ') orelse m_end;
        const port = try std.fmt.allocPrint(exec.call_arena, "{d}", .{address.port});
        updated = try std.mem.concat(exec.page_arena, u8, &.{ updated[0..port_start], port, updated[port_end..] });
        const c_line = std.mem.indexOfPos(u8, updated, start, "\r\nc=IN IP4 ") orelse return;
        const ip_start = c_line + "\r\nc=IN IP4 ".len;
        const ip_end = std.mem.indexOfPos(u8, updated, ip_start, "\r\n") orelse return;
        const ip = try std.fmt.allocPrint(exec.call_arena, "{d}.{d}.{d}.{d}", .{ address.ip[0], address.ip[1], address.ip[2], address.ip[3] });
        updated = try std.mem.concat(exec.page_arena, u8, &.{ updated[0..ip_start], ip, updated[ip_end..] });
    }
    slot.* = try RTCSessionDescription.create(desc._type orelse .offer, updated, exec);
}

fn fireIceCandidate(self: *RTCPeerConnection, candidate: ?*RTCIceCandidate) void {
    const exec = self._exec;
    const target = self.asEventTarget();
    if (!exec.hasDirectListeners(target, "icecandidate")) {
        return;
    }
    const event = RTCPeerConnectionIceEvent.initTrusted(candidate, exec.page) catch |err| {
        log.warn(.js, "RTCPeerConnection icecandidate", .{ .err = err });
        return;
    };
    exec.dispatch(target, event.asEvent(), .{ .context = "RTCPeerConnection icecandidate" }) catch |err| {
        log.debug(.js, "RTCPeerConnection icecandidate", .{ .err = err });
    };
}

fn fire(self: *RTCPeerConnection, comptime typ: []const u8) void {
    const exec = self._exec;
    const target = self.asEventTarget();
    if (!exec.hasDirectListeners(target, typ)) {
        return;
    }
    const event = Event.initTrusted(.wrap(typ), .{}, exec.page) catch |err| {
        log.warn(.js, "RTCPeerConnection event", .{ .err = err, .type = typ });
        return;
    };
    exec.dispatch(target, event, .{ .context = "RTCPeerConnection event" }) catch |err| {
        log.debug(.js, "RTCPeerConnection event", .{ .err = err, .type = typ });
    };
}

const TaskKind = enum { gather, negotiation_needed, complete_gathering };

const Task = struct {
    pc: *RTCPeerConnection,
    kind: TaskKind,

    fn cancelled(ctx: *anyopaque) void {
        const self: *Task = @ptrCast(@alignCast(ctx));
        self.pc._exec._factory.destroy(self);
    }

    fn run(ctx: *anyopaque) !?u32 {
        const self: *Task = @ptrCast(@alignCast(ctx));
        const pc = self.pc;
        const kind = self.kind;
        pc._exec._factory.destroy(self);

        switch (kind) {
            .gather => pc.gather() catch |err| {
                log.warn(.js, "RTCPeerConnection gather", .{ .err = err });
            },
            .negotiation_needed => {
                pc._negotiation_needed_scheduled = false;
                if (!pc._closed and pc._signaling_state == .stable) {
                    pc.fire("negotiationneeded");
                }
            },
            .complete_gathering => pc.completeGathering(),
        }
        return null;
    }
};

fn schedule(self: *RTCPeerConnection, kind: TaskKind) !void {
    return self.scheduleAfter(kind, 0);
}

fn scheduleAfter(self: *RTCPeerConnection, kind: TaskKind, ms: u32) !void {
    const exec = self._exec;
    const task = try exec._factory.create(Task{ .pc = self, .kind = kind });
    errdefer exec._factory.destroy(task);
    try exec.js.scheduler.add(task, Task.run, ms, .{
        .name = "RTCPeerConnection",
        .finalizer = Task.cancelled,
    });
}

// What a promise-returning call does a task later, as Chrome's signaling
// thread answers, before its promise resolves.
const Deferred = union(enum) {
    // createOffer/createAnswer: an RTCSessionDescriptionInit dictionary,
    // not an RTCSessionDescription.
    describe: struct { sdp: []const u8, type: SdpType },
    apply_local: struct { type: SdpType, sdp: []const u8, next: SignalingState },
};

const DeferredTask = struct {
    pc: *RTCPeerConnection,
    resolver: js.PromiseResolver.Global,
    work: Deferred,

    fn cancelled(ctx: *anyopaque) void {
        const self: *DeferredTask = @ptrCast(@alignCast(ctx));
        self.resolver.release();
        self.pc._exec._factory.destroy(self);
    }

    fn run(ctx: *anyopaque) !?u32 {
        const self: *DeferredTask = @ptrCast(@alignCast(ctx));
        const pc = self.pc;
        const exec = pc._exec;
        defer cancelled(self);

        var ls: js.Local.Scope = undefined;
        exec.js.localScope(&ls);
        defer ls.deinit();
        const resolver = self.resolver.local(&ls.local);

        switch (self.work) {
            .describe => |d| resolver.resolve("RTCPeerConnection description", .{ .sdp = d.sdp, .type = @tagName(d.type) }),
            .apply_local => |a| {
                pc.applyLocalDescription(a.type, a.sdp, a.next) catch |err| {
                    resolver.rejectError("RTCPeerConnection.setLocalDescription", .{ .generic_error = @errorName(err) });
                    return null;
                };
                resolver.resolve("RTCPeerConnection.setLocalDescription", js.Undefined{});
            },
        }
        return null;
    }
};

fn resolveLater(self: *RTCPeerConnection, work: Deferred) !js.Promise {
    const exec = self._exec;
    const resolver = exec.js.local.?.createPromiseResolver();
    const task = try exec._factory.create(DeferredTask{ .pc = self, .resolver = try resolver.persist(), .work = work });
    exec.js.scheduler.add(task, DeferredTask.run, 0, .{
        .name = "RTCPeerConnection",
        .finalizer = DeferredTask.cancelled,
    }) catch |err| {
        DeferredTask.cancelled(task);
        return err;
    };
    return resolver.promise();
}

// === close / state ===

fn close(self: *RTCPeerConnection) void {
    if (self._closed) {
        return;
    }
    self._closed = true;
    // No events: close() is silent, per spec.
    self._signaling_state = .closed;
    for (self._data_channels.items) |channel| {
        channel.closeSilently();
    }
}

fn getLocalDescription(self: *const RTCPeerConnection) ?*RTCSessionDescription {
    return self._pending_local orelse self._current_local;
}
fn getCurrentLocalDescription(self: *const RTCPeerConnection) ?*RTCSessionDescription {
    return self._current_local;
}
fn getPendingLocalDescription(self: *const RTCPeerConnection) ?*RTCSessionDescription {
    return self._pending_local;
}
fn getRemoteDescription(self: *const RTCPeerConnection) ?*RTCSessionDescription {
    return self._pending_remote orelse self._current_remote;
}
fn getCurrentRemoteDescription(self: *const RTCPeerConnection) ?*RTCSessionDescription {
    return self._current_remote;
}
fn getPendingRemoteDescription(self: *const RTCPeerConnection) ?*RTCSessionDescription {
    return self._pending_remote;
}
fn getSignalingState(self: *const RTCPeerConnection) []const u8 {
    return @tagName(self._signaling_state);
}
fn getIceGatheringState(self: *const RTCPeerConnection) []const u8 {
    return @tagName(self._ice_gathering_state);
}
fn getIceConnectionState(self: *const RTCPeerConnection) []const u8 {
    return if (self._closed) "closed" else "new";
}
fn getConnectionState(self: *const RTCPeerConnection) []const u8 {
    return if (self._closed) "closed" else "new";
}
fn getCanTrickleIceCandidates(self: *const RTCPeerConnection) ?bool {
    const remote = self.getRemoteDescription() orelse return null;
    return std.mem.indexOf(u8, remote._sdp, "a=ice-options:trickle") != null;
}
fn getSctp(_: *const RTCPeerConnection) ?js.Object {
    return null;
}

const IceServerOut = struct {
    urls: []const []const u8,
    username: []const u8,
    credential: []const u8,
};

fn getConfiguration(self: *const RTCPeerConnection, exec: *const Execution) !struct {
    iceServers: []const IceServerOut,
    iceTransportPolicy: []const u8,
    bundlePolicy: []const u8,
    rtcpMuxPolicy: []const u8,
    iceCandidatePoolSize: u8,
} {
    const config = self._config;
    const servers = try exec.call_arena.alloc(IceServerOut, config.iceServers.len);
    for (config.iceServers, servers) |server, *out| {
        out.* = .{
            .urls = switch (server.urls) {
                .one => |u| try exec.call_arena.dupe([]const u8, &.{u}),
                .many => |m| m,
            },
            .username = server.username orelse "",
            .credential = server.credential orelse "",
        };
    }
    return .{
        .iceServers = servers,
        .iceTransportPolicy = @tagName(config.iceTransportPolicy),
        .bundlePolicy = @tagName(config.bundlePolicy),
        .rtcpMuxPolicy = @tagName(config.rtcpMuxPolicy),
        .iceCandidatePoolSize = config.iceCandidatePoolSize,
    };
}

fn setConfiguration(self: *RTCPeerConnection, config: Configuration, exec: *Execution) !void {
    if (self._closed) {
        return error.InvalidStateError;
    }
    self._config = try copyConfiguration(config, exec);
}

fn restartIce(_: *RTCPeerConnection) void {}

pub const JsApi = struct {
    pub const bridge = js.Bridge(RTCPeerConnection);

    pub const Meta = struct {
        pub const name = "RTCPeerConnection";
        pub const global_alias = "webkitRTCPeerConnection";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const constructor = bridge.constructor(RTCPeerConnection.init, .{});
    pub const generateCertificate = bridge.function(RTCPeerConnection.generateCertificate, .{ .static = true });

    pub const localDescription = bridge.accessor(RTCPeerConnection.getLocalDescription, null, .{});
    pub const currentLocalDescription = bridge.accessor(RTCPeerConnection.getCurrentLocalDescription, null, .{});
    pub const pendingLocalDescription = bridge.accessor(RTCPeerConnection.getPendingLocalDescription, null, .{});
    pub const remoteDescription = bridge.accessor(RTCPeerConnection.getRemoteDescription, null, .{});
    pub const currentRemoteDescription = bridge.accessor(RTCPeerConnection.getCurrentRemoteDescription, null, .{});
    pub const pendingRemoteDescription = bridge.accessor(RTCPeerConnection.getPendingRemoteDescription, null, .{});
    pub const signalingState = bridge.accessor(RTCPeerConnection.getSignalingState, null, .{});
    pub const iceGatheringState = bridge.accessor(RTCPeerConnection.getIceGatheringState, null, .{});
    pub const iceConnectionState = bridge.accessor(RTCPeerConnection.getIceConnectionState, null, .{});
    pub const connectionState = bridge.accessor(RTCPeerConnection.getConnectionState, null, .{});
    pub const canTrickleIceCandidates = bridge.accessor(RTCPeerConnection.getCanTrickleIceCandidates, null, .{});
    pub const onnegotiationneeded = EventTarget.handlerAccessor(RTCPeerConnection, "negotiationneeded");
    pub const onicecandidate = EventTarget.handlerAccessor(RTCPeerConnection, "icecandidate");
    pub const onsignalingstatechange = EventTarget.handlerAccessor(RTCPeerConnection, "signalingstatechange");
    pub const oniceconnectionstatechange = EventTarget.handlerAccessor(RTCPeerConnection, "iceconnectionstatechange");
    pub const onconnectionstatechange = EventTarget.handlerAccessor(RTCPeerConnection, "connectionstatechange");
    pub const onicegatheringstatechange = EventTarget.handlerAccessor(RTCPeerConnection, "icegatheringstatechange");
    pub const onicecandidateerror = EventTarget.handlerAccessor(RTCPeerConnection, "icecandidateerror");
    pub const ontrack = EventTarget.handlerAccessor(RTCPeerConnection, "track");
    pub const sctp = bridge.accessor(RTCPeerConnection.getSctp, null, .{});
    pub const ondatachannel = EventTarget.handlerAccessor(RTCPeerConnection, "datachannel");
    pub const onaddstream = EventTarget.handlerAccessor(RTCPeerConnection, "addstream");
    pub const onremovestream = EventTarget.handlerAccessor(RTCPeerConnection, "removestream");
    pub const addIceCandidate = bridge.function(RTCPeerConnection.addIceCandidate, .{});
    pub const addStream = bridge.function(RTCPeerConnection.addStream, .{});
    pub const addTrack = bridge.function(RTCPeerConnection.addTrack, .{});
    pub const addTransceiver = bridge.function(RTCPeerConnection.addTransceiver, .{});
    pub const close = bridge.function(RTCPeerConnection.close, .{});
    pub const createAnswer = bridge.function(RTCPeerConnection.createAnswer, .{});
    pub const createDTMFSender = bridge.function(RTCPeerConnection.createDTMFSender, .{});
    pub const createDataChannel = bridge.function(RTCPeerConnection.createDataChannel, .{});
    pub const createOffer = bridge.function(RTCPeerConnection.createOffer, .{});
    pub const getConfiguration = bridge.function(RTCPeerConnection.getConfiguration, .{});
    pub const getLocalStreams = bridge.function(RTCPeerConnection.getStreams, .{});
    pub const getReceivers = bridge.function(RTCPeerConnection.getReceivers, .{});
    pub const getRemoteStreams = bridge.function(RTCPeerConnection.getStreams, .{});
    pub const getSenders = bridge.function(RTCPeerConnection.getSenders, .{});
    pub const getStats = bridge.function(RTCPeerConnection.getStats, .{});
    pub const getTransceivers = bridge.function(RTCPeerConnection.getTransceivers, .{});
    pub const removeStream = bridge.function(RTCPeerConnection.removeStream, .{});
    pub const removeTrack = bridge.function(RTCPeerConnection.removeTrack, .{});
    pub const restartIce = bridge.function(RTCPeerConnection.restartIce, .{ .noop = true });
    pub const setConfiguration = bridge.function(RTCPeerConnection.setConfiguration, .{ .length = 0 });
    pub const setLocalDescription = bridge.function(RTCPeerConnection.setLocalDescription, .{});
    pub const setRemoteDescription = bridge.function(RTCPeerConnection.setRemoteDescription, .{});
};

const testing = @import("../../../testing.zig");
test "WebApi: RTCPeerConnection" {
    try testing.htmlRunner("webrtc/rtc_peer_connection.html", .{});
}
