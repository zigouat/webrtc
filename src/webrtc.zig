pub const DataChannel = @import("data_channel.zig");
pub const MediaEngine = @import("configuration/media_engine.zig");
pub const PeerConnection = @import("peer_connection.zig");
pub const PeerConnectionHandler = @import("pc/handler.zig");
pub const RtpTransceiver = @import("rtp_transceiver.zig");
pub const RtpSender = @import("rtp_sender.zig");
pub const RtpReceiver = @import("rtp_receiver.zig");
pub const SDPSession = @import("sdp_session.zig");

const std = @import("std");
const sdp = @import("sdp");
const utils = @import("utils.zig");

const Io = std.Io;
const FmtpParams = sdp.Attribute.Fmtp.Params;
const testing = std.testing;

pub const ntp_unix_epoch_diff = 2_208_988_800;

pub const MimeType = MediaEngine.MimeType;

pub const mid_extension_uri = "urn:ietf:params:rtp-hdrext:sdes:mid";

pub const default_video_extensions = [_]RtpHeaderExtensionParameter{
    .{ .id = 1, .uri = mid_extension_uri },
};

pub const default_audio_extensions = [_]RtpHeaderExtensionParameter{
    .{ .id = 1, .uri = mid_extension_uri },
};

pub const RtpHeaderExtensionParameter = struct {
    uri: []const u8,
    id: u16,

    pub fn format(self: @This(), writer: *Io.Writer) Io.Writer.Error!void {
        const attr = sdp.Attribute.ParsedAttribute{ .extmap = .{ .id = self.id, .uri = self.uri } };
        try attr.write(writer);
    }
};

pub const RtcpParameter = struct {
    cname: []const u8,
    reduced_size: bool,
};

pub const RtpCodec = struct {
    mime_type: []const u8,
    clock_rate: u32,
    channels: ?u8 = null,
    fmtp_params: ?FmtpParams = null,
    rtcp_feedbacks: RtcpFeedbacks = RtcpFeedbacks.empty,

    pub fn eql(a: *const RtpCodec, b: *const RtpCodec) bool {
        if (!std.ascii.eqlIgnoreCase(a.mime_type, b.mime_type) or
            a.clock_rate != b.clock_rate or
            a.channels != b.channels) return false;
        if (std.ascii.eqlIgnoreCase(a.mime_type, MimeType.VP8) or
            std.ascii.eqlIgnoreCase(a.mime_type, MimeType.Opus)) return true;

        if (a.fmtp_params != null and b.fmtp_params == null or a.fmtp_params == null and b.fmtp_params != null) return false;
        if (a.fmtp_params) |*a_fmtp| if (b.fmtp_params) |*b_fmtp| {
            if (a_fmtp.* == .h264 and b_fmtp.* == .h264) {
                const a_h264 = &a_fmtp.h264;
                const b_h264 = &b_fmtp.h264;
                return a_h264.packetization_mode == b_h264.packetization_mode and
                    a_h264.profile_level_id >> 8 == b_h264.profile_level_id >> 8;
            }
            return a_fmtp.eql(b_fmtp);
        };
        return true;
    }

    test "eql" {
        {
            const a: RtpCodec = .{ .mime_type = MimeType.H264, .clock_rate = 9000 };
            const b: RtpCodec = .{ .mime_type = MimeType.H264, .clock_rate = 9000 };
            try testing.expect(a.eql(&b));
        }
        {
            const a: RtpCodec = .{ .mime_type = MimeType.H264, .clock_rate = 90_000, .fmtp_params = .{ .h264 = .{ .profile_level_id = 0x42e01f, .packetization_mode = 1 } } };
            const b: RtpCodec = .{ .mime_type = MimeType.H264, .clock_rate = 90_000, .fmtp_params = .{ .h264 = .{ .profile_level_id = 0x42e034, .packetization_mode = 1, .level_asymmetry_allowed = true } } };
            try testing.expect(a.eql(&b));
        }
        {
            const a: RtpCodec = .{ .mime_type = MimeType.H264, .clock_rate = 90_000, .fmtp_params = .{ .h264 = .{ .profile_level_id = 0x42e01f, .packetization_mode = 1 } } };
            const b: RtpCodec = .{ .mime_type = MimeType.H264, .clock_rate = 90_000, .fmtp_params = .{ .h264 = .{ .profile_level_id = 0x42001f, .packetization_mode = 1 } } };
            try testing.expect(!a.eql(&b));
        }
        {
            const a: RtpCodec = .{ .mime_type = MimeType.H264, .clock_rate = 90_000, .fmtp_params = .{ .h264 = .{ .profile_level_id = 0x42e01f, .packetization_mode = 1 } } };
            const b: RtpCodec = .{ .mime_type = MimeType.H264, .clock_rate = 90_000, .fmtp_params = .{ .h264 = .{ .profile_level_id = 0x42e01f, .packetization_mode = 0 } } };
            try testing.expect(!a.eql(&b));
        }
    }
};

pub const RtpCodecParameters = struct {
    payload_type: u8,
    rtp_codec: RtpCodec,

    pub fn format(codec_params: *RtpCodecParameters, writer: *Io.Writer) !void {
        const rtp_codec = codec_params.rtp_codec;

        try sdp.Attribute.ParsedAttribute.write(.{
            .rtpmap = .{
                .clock_rate = rtp_codec.clock_rate,
                .encoding = std.mem.cut(u8, rtp_codec.mime_type, "/").?.@"1",
                .payload_type = codec_params.payload_type,
                .channels = rtp_codec.channels,
            },
        }, writer);

        if (rtp_codec.fmtp_params) |params| {
            try writer.print("a=fmtp:{} {f}\r\n", .{ codec_params.payload_type, params });
        }

        try rtp_codec.rtcp_feedbacks.writeAsSdpAttribute(codec_params.payload_type, writer);
    }

    pub fn isRtx(a: *const RtpCodecParameters) bool {
        const codec = std.mem.cutScalar(u8, a.rtp_codec.mime_type, '/').?.@"1";
        return std.ascii.eqlIgnoreCase(codec, "rtx");
    }

    pub fn findRtx(codecs: []const RtpCodecParameters, payload_type: u8) ?RtpCodecParameters {
        for (codecs) |codec| if (codec.isRtx() and codec.rtp_codec.fmtp_params.?.rtx.apt == payload_type) return codec;
        return null;
    }

    pub fn eql(a: *const RtpCodecParameters, b: *const RtpCodecParameters) bool {
        return a.rtp_codec.eql(&b.rtp_codec);
    }

    pub fn isUnknown(a: *const RtpCodecParameters) bool {
        return std.ascii.eqlIgnoreCase(a.rtp_codec.mime_type, MimeType.video_unknown) or
            std.ascii.eqlIgnoreCase(a.rtp_codec.mime_type, MimeType.audio_unknown);
    }
};

pub const RtpParameters = struct {
    header_extensions: []RtpHeaderExtensionParameter,
    rtcp: RtcpParameter,
    codecs: []RtpCodecParameters,
};

pub const RtpCapabilities = struct {
    codecs: []const RtpCodecParameters,
    header_extensions: []RtpHeaderExtensionParameter,
};

/// TrackKind represents the kind of media track, either audio or video.
pub const TrackKind = enum { audio, video };

/// SessionDescriptionType represents the type of session description.
pub const SessionDescriptionType = enum {
    /// The session description is an offer.
    offer,
    /// The session description is an provisional answer.
    pranswer,
    /// The session description is a final answer.
    answer,
    /// The session description is a rollback of the previous description.
    rollback,
};

pub const SessionDescription = struct {
    type: SessionDescriptionType,
    sdp: []const u8,

    pub fn deinit(sess_desc: *const SessionDescription, allocator: std.mem.Allocator) void {
        allocator.free(sess_desc.sdp);
    }
};

pub const MediaStream = struct {
    id: []const u8,

    pub fn init(allocator: std.mem.Allocator, id: []const u8) !MediaStream {
        const id_copy = try allocator.dupe(u8, id);
        return MediaStream{ .id = id_copy };
    }

    pub fn deinit(stream: *MediaStream, allocator: std.mem.Allocator) void {
        allocator.free(stream.id);
    }
};

pub const MediaStreamTrack = struct {
    id: [64]u8,
    kind: TrackKind,
    stream_id: ?[]const u8,
    muted: bool,

    /// Init a new track with generated id.
    ///
    /// Th io instance is needed to generate an id
    pub fn init(kind: TrackKind, r: std.Random) MediaStreamTrack {
        var track: MediaStreamTrack = .{
            .id = @splat(0),
            .kind = kind,
            .stream_id = null,
            .muted = false,
        };

        utils.randString(r, track.id[0..32]);
        return track;
    }

    pub fn initWithId(id: []const u8, kind: TrackKind) MediaStreamTrack {
        std.debug.assert(id.len <= 64);
        var track: MediaStreamTrack = .{
            .id = @splat(0),
            .kind = kind,
            .stream_id = null,
            .muted = false,
        };

        @memcpy(track.id[0..id.len], id);
        return track;
    }

    pub fn getId(track: *const MediaStreamTrack) []const u8 {
        return std.mem.sliceTo(&track.id, 0);
    }

    test "init" {
        var prng = std.Random.DefaultPrng.init(1);
        const track = init(.video, prng.random());
        try testing.expect(!std.mem.eql(u8, &.{}, track.getId()));
    }

    test "getId" {
        const track = initWithId("test-track", .audio);
        try testing.expectEqualStrings("test-track", track.getId());
    }
};

pub const RtcpFeedbacks = packed struct(u8) {
    nack: bool = false,
    nack_pli: bool = false,
    transport_cc: bool = false,
    ccm_fir: bool = false,
    goog_remb: bool = false,
    _pad: u3 = 0,

    pub const empty: RtcpFeedbacks = @bitCast(@as(u8, 0));

    pub fn fromSdpRtcpFb(fb: *RtcpFeedbacks, attr: sdp.Attribute.RtcpFb) void {
        if (std.ascii.eqlIgnoreCase(attr.value, "nack")) {
            if (attr.param.len == 0) {
                fb.nack = true;
            } else if (std.ascii.eqlIgnoreCase(attr.param, "pli")) {
                fb.nack_pli = true;
            }
        } else if (std.ascii.eqlIgnoreCase(attr.value, "transport-cc")) {
            fb.transport_cc = true;
        } else if (std.ascii.eqlIgnoreCase(attr.value, "ccm")) {
            if (std.ascii.eqlIgnoreCase(attr.param, "fir")) {
                fb.ccm_fir = true;
            }
        } else if (std.ascii.eqlIgnoreCase(attr.value, "goog-remb")) {
            fb.goog_remb = true;
        }
    }

    pub fn writeAsSdpAttribute(fb: *const RtcpFeedbacks, payload_type: u8, writer: *Io.Writer) !void {
        if (fb.nack) {
            try writer.print("a=rtcp-fb:{} nack\r\n", .{payload_type});
        }
        if (fb.nack_pli) {
            try writer.print("a=rtcp-fb:{} nack pli\r\n", .{payload_type});
        }
        if (fb.transport_cc) {
            try writer.print("a=rtcp-fb:{} transport-cc\r\n", .{payload_type});
        }
        if (fb.ccm_fir) {
            try writer.print("a=rtcp-fb:{} ccm fir\r\n", .{payload_type});
        }
        if (fb.goog_remb) {
            try writer.print("a=rtcp-fb:{} goog-remb\r\n", .{payload_type});
        }
    }

    pub fn intersect(a: RtcpFeedbacks, b: RtcpFeedbacks) RtcpFeedbacks {
        return @bitCast(@as(u8, @bitCast(a)) & @as(u8, @bitCast(b)));
    }

    test "fromSdpRtcpFb: nack" {
        var fb: RtcpFeedbacks = .empty;
        fb.fromSdpRtcpFb(.{ .payload_type = @fromBackingInt(@intCast(96)), .value = "nack", .param = "" });
        try testing.expect(fb.nack);
        try testing.expect(!fb.nack_pli);
    }

    test "fromSdpRtcpFb: nack pli is case insensitive" {
        var fb: RtcpFeedbacks = .empty;
        fb.fromSdpRtcpFb(.{ .payload_type = @fromBackingInt(@intCast(96)), .value = "NACK", .param = "PLI" });
        try testing.expect(!fb.nack);
        try testing.expect(fb.nack_pli);
    }

    test "fromSdpRtcpFb: transport-cc" {
        var fb: RtcpFeedbacks = .empty;
        fb.fromSdpRtcpFb(.{ .payload_type = @fromBackingInt(@intCast(96)), .value = "transport-cc", .param = "" });
        try testing.expect(fb.transport_cc);
    }

    test "fromSdpRtcpFb: ccm fir" {
        var fb: RtcpFeedbacks = .empty;
        fb.fromSdpRtcpFb(.{ .payload_type = @fromBackingInt(@intCast(96)), .value = "ccm", .param = "fir" });
        try testing.expect(fb.ccm_fir);
    }

    test "fromSdpRtcpFb: ccm without fir param is ignored" {
        var fb: RtcpFeedbacks = .empty;
        fb.fromSdpRtcpFb(.{ .payload_type = @fromBackingInt(@intCast(96)), .value = "ccm", .param = "" });
        try testing.expectEqual(RtcpFeedbacks.empty, fb);
    }

    test "fromSdpRtcpFb: goog-remb" {
        var fb: RtcpFeedbacks = .empty;
        fb.fromSdpRtcpFb(.{ .payload_type = @fromBackingInt(@intCast(96)), .value = "goog-remb", .param = "" });
        try testing.expect(fb.goog_remb);
    }

    test "fromSdpRtcpFb: unknown value is ignored" {
        var fb: RtcpFeedbacks = .empty;
        fb.fromSdpRtcpFb(.{ .payload_type = @fromBackingInt(@intCast(96)), .value = "unknown-fb", .param = "" });
        try testing.expectEqual(RtcpFeedbacks.empty, fb);
    }

    test "writeAsSdpAttribute: all flags" {
        const fb: RtcpFeedbacks = .{
            .nack = true,
            .nack_pli = true,
            .transport_cc = true,
            .ccm_fir = true,
            .goog_remb = true,
            ._pad = 0,
        };

        var buffer: [256]u8 = undefined;
        var w = std.Io.Writer.fixed(&buffer);
        try fb.writeAsSdpAttribute(96, &w);

        try testing.expectEqualStrings(
            "a=rtcp-fb:96 nack\r\n" ++
                "a=rtcp-fb:96 nack pli\r\n" ++
                "a=rtcp-fb:96 transport-cc\r\n" ++
                "a=rtcp-fb:96 ccm fir\r\n" ++
                "a=rtcp-fb:96 goog-remb\r\n",
            w.buffered(),
        );
    }

    test "writeAsSdpAttribute: no flags writes nothing" {
        var buffer: [16]u8 = undefined;
        var w = std.Io.Writer.fixed(&buffer);
        try RtcpFeedbacks.empty.writeAsSdpAttribute(96, &w);
        try testing.expectEqualStrings("", w.buffered());
    }
};

pub const TransportMessage = struct {
    data: []const u8,
    from: *const Io.net.IpAddress,
    to: *const Io.net.IpAddress,
};

pub fn getHeaderExtensionCapabilities(kind: TrackKind) []const RtpHeaderExtensionParameter {
    return switch (kind) {
        .audio => &default_audio_extensions,
        .video => &default_video_extensions,
    };
}

test {
    testing.refAllDecls(@This());
    _ = @import("peer_connection.zig");
    _ = @import("sdp_session.zig");
    _ = @import("rtp_transceiver.zig");
    _ = @import("rtp_sender.zig");
    _ = @import("rtp_receiver.zig");
    _ = @import("mid.zig");
    _ = @import("utils.zig");
    _ = @import("dtls/dtls.zig");
    _ = @import("dtls_transport.zig");
    _ = @import("sctp_transport.zig");
}
