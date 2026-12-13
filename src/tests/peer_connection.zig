const std = @import("std");
const PeerConnection = @import("../peer_connection.zig");
const webrtc = @import("../webrtc.zig");
const SDPSession = @import("../sdp_session.zig");
const InternalDataChannel = @import("../internal_data_channel.zig");

const testing = std.testing;

const io = testing.io;
const allocator = testing.allocator;
const PCEnum = @typeInfo(PeerConnection.Event).@"union".tag_type.?;
const DataChannelEventTag = @typeInfo(webrtc.DataChannel.Event).@"union".tag_type.?;

const Connection = struct {
    pc: PeerConnection,
    media_engine: *webrtc.MediaEngine,
    events: std.ArrayList(PeerConnection.Event),
    messages_received: usize = 0,

    const Config = struct {
        enable_rtx: bool = false,
    };

    fn init(config: Config) !Connection {
        const media_engine = try allocator.create(webrtc.MediaEngine);
        errdefer allocator.destroy(media_engine);

        media_engine.* = try testMediaEngine(config.enable_rtx);
        try media_engine.registerDefaultCodecs(allocator);
        errdefer media_engine.deinit(allocator);

        const pc = try PeerConnection.init(io, allocator, .{
            .media_engine = media_engine,
            .random = prng.random(),
        });

        return .{ .pc = pc, .media_engine = media_engine, .events = .empty };
    }

    fn deinit(conn: *Connection) void {
        conn.pc.deinit();
        conn.media_engine.deinit(allocator);
        conn.events.deinit(allocator);
        allocator.destroy(conn.media_engine);
    }

    fn popEvent(conn: *Connection, event_type: PCEnum) ?webrtc.PeerConnection.Event {
        while (conn.pc.pollEvent()) |event| conn.events.append(testing.allocator, event) catch @panic("OOM");

        for (conn.events.items, 0..) |event, idx| if (std.meta.activeTag(event) == event_type) {
            _ = conn.events.orderedRemove(idx);
            return event;
        };

        return null;
    }

    fn popDataChannelEvent(conn: *Connection, kind: DataChannelEventTag, label: []const u8) !bool {
        while (conn.pc.pollEvent()) |event| try conn.events.append(testing.allocator, event);

        for (conn.events.items, 0..) |event, idx| switch (event) {
            .data_channel => |dc_event| {
                const channel_id = switch (dc_event) {
                    inline else => |id| id,
                };
                if (dc_event != kind or !std.mem.eql(u8, label, conn.pc.getDataChannel(channel_id).label())) continue;
                _ = conn.events.orderedRemove(idx);
                return true;
            },
            else => {},
        };

        return false;
    }

    fn findDataChannel(conn: *Connection, label: []const u8) ?webrtc.DataChannel {
        for (0..conn.pc.data_channels.items.len) |idx| {
            const dc = conn.pc.getDataChannel(@intCast(idx));
            if (std.mem.eql(u8, label, dc.label())) return dc;
        }
        return null;
    }

    fn expectEvent(conn: *Connection, comptime event_type: PCEnum, expected: @FieldType(PeerConnection.Event, @tagName(event_type))) !void {
        const event = conn.popEvent(event_type);
        try std.testing.expect(event != null);
        try std.testing.expectEqual(event_type, std.meta.activeTag(event.?));
        try std.testing.expectEqual(expected, @field(event.?, @tagName(event_type)));
    }

    fn expectNoEvent(conn: *Connection, event_type: PCEnum) !void {
        const event = conn.popEvent(event_type);
        try std.testing.expect(event == null);
    }
};

const ConnectionPair = struct {
    conn1: Connection,
    conn2: Connection,
    clock: i64 = 0,
    iteration: u32 = 0,

    const max_iterations: u32 = 1000;

    fn init(config: Connection.Config) !ConnectionPair {
        var conn1 = try Connection.init(config);
        errdefer conn1.deinit();
        var conn2 = try Connection.init(config);
        errdefer conn2.deinit();

        try conn1.pc.addLocalCandidates(&.{std.Io.net.IpAddress{ .ip4 = .loopback(6000) }}, 0);
        try conn2.pc.addLocalCandidates(&.{std.Io.net.IpAddress{ .ip4 = .loopback(6001) }}, 0);
        try conn1.pc.addLocalCandidates(&.{}, 0);
        try conn2.pc.addLocalCandidates(&.{}, 0);

        return .{ .conn1 = conn1, .conn2 = conn2 };
    }

    fn deinit(pair: *ConnectionPair) void {
        pair.conn1.deinit();
        pair.conn2.deinit();
    }

    fn connect(pair: *ConnectionPair) !void {
        try negotiate(&pair.conn1.pc, &pair.conn2.pc);
        while (pair.conn1.pc.connection_state != .connected or pair.conn2.pc.connection_state != .connected) {
            try pair.nextIteration();
        }
    }

    fn nextIteration(self: *ConnectionPair) !void {
        if (self.iteration >= max_iterations) return error.TestFailed;

        var buffer: [1500]u8 = undefined;
        while (self.conn1.pc.pollEvent()) |event| try self.conn1.events.append(testing.allocator, event);

        while (try self.conn1.pc.pollTransmit(&buffer, self.clock)) |msg| {
            switch (try self.conn2.pc.handleRead(msg, self.clock)) {
                .app_data => |tmp_it| {
                    var it = tmp_it;
                    while (try it.next()) |_| self.conn2.messages_received += 1;
                },
                else => {},
            }
        }

        while (self.conn2.pc.pollEvent()) |event| try self.conn2.events.append(testing.allocator, event);

        while (try self.conn2.pc.pollTransmit(&buffer, self.clock)) |msg| {
            switch (try self.conn1.pc.handleRead(msg, self.clock)) {
                .app_data => |tmp_it| {
                    var it = tmp_it;
                    while (try it.next()) |_| self.conn1.messages_received += 1;
                },
                else => {},
            }
        }

        if (self.clock >= self.conn1.pc.pollTimeout() orelse std.math.maxInt(i64)) {
            try self.conn1.pc.handleTimeout(self.clock, 0);
        }

        if (self.clock >= self.conn2.pc.pollTimeout() orelse std.math.maxInt(i64)) {
            try self.conn2.pc.handleTimeout(self.clock, 0);
        }

        self.clock += 100;
        self.iteration += 1;
    }
};

fn testMediaEngine(enable_rtx: bool) !webrtc.MediaEngine {
    var engine: webrtc.MediaEngine = .init(.{ .enable_rtx = enable_rtx });
    try engine.registerDefaultCodecs(testing.allocator);
    return engine;
}

var prng = std.Random.DefaultPrng.init(0xDEADBEEF);

test "PeerConnection.init" {
    var media_engine = try testMediaEngine(false);
    defer media_engine.deinit(testing.allocator);

    var pc = try PeerConnection.init(testing.io, testing.allocator, .{
        .media_engine = &media_engine,
        .random = prng.random(),
    });
    defer pc.deinit();
}

test "PeerConnection: connect two peers" {
    var pair = try ConnectionPair.init(.{});
    defer pair.deinit();

    _ = try pair.conn1.pc.addTrack(.initWithId("video", .video), null);

    try pair.connect();
    try std.testing.expectEqual(.connected, pair.conn1.pc.connection_state);
    try std.testing.expectEqual(.connected, pair.conn2.pc.connection_state);
}

test "PeerConnection.addTransceiverFromKind: no leak on allocation failure" {
    try std.testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(alloc: std.mem.Allocator) !void {
            var media_engine = try testMediaEngine(false);
            defer media_engine.deinit(testing.allocator);

            var pc = try PeerConnection.init(io, alloc, .{
                .media_engine = &media_engine,
                .random = prng.random(),
            });
            defer pc.deinit();
            _ = try pc.addTransceiverFromKind(.video, .{ .direction = .sendrecv, .stream_id = "stream" });
        }
    }.run, .{});
}

test "PeerConnection.setLocalDescription: set offer" {
    var conn = try Connection.init(.{});
    var pc = &conn.pc;
    defer conn.deinit();

    const offer = try pc.createOffer(.{});
    try pc.setLocalDescription(offer, 0);

    try conn.expectEvent(.signaling_state, .have_local_offer);
}

test "PeerConnection.setLocalDescription: set offer multiple times" {
    var conn = try Connection.init(.{});
    var pc = &conn.pc;
    defer conn.deinit();

    var offer = try pc.createOffer(.{});
    try pc.setLocalDescription(offer, 0);

    _ = try pc.addTrack(.initWithId("video-track", .video), null);
    _ = try pc.addTrack(.initWithId("audio-track", .audio), null);

    offer = try pc.createOffer(.{});
    try pc.setLocalDescription(offer, 0);
}

test "PeerConnection.setLocalDescription: invalid state" {
    var conn = try Connection.init(.{});
    var pc = &conn.pc;
    defer conn.deinit();

    try testing.expectError(error.NotImplemented, pc.setLocalDescription(.{ .type = .pranswer, .sdp = "" }, 0));
    try testing.expectError(error.NotImplemented, pc.setLocalDescription(.{ .type = .rollback, .sdp = "" }, 0));
    try testing.expectError(error.InvalidState, pc.setLocalDescription(.{ .type = .answer, .sdp = "" }, 0));

    const sdp = (try pc.createOffer(.{})).sdp;
    try pc.setLocalDescription(.{ .type = .offer, .sdp = sdp }, 0);
    try testing.expectError(error.InvalidState, pc.setLocalDescription(.{ .type = .answer, .sdp = sdp }, 0));

    try pc.setRemoteDescription(.{ .type = .answer, .sdp = sdp }, 0);
    try pc.setRemoteDescription(.{ .type = .offer, .sdp = sdp }, 0);
    try testing.expectError(error.InvalidState, pc.setLocalDescription(.{ .type = .offer, .sdp = sdp }, 0));
}

test "PeerConnection.setRemoteDescription: set offer" {
    var conn = try Connection.init(.{});
    var pc = &conn.pc;
    defer conn.deinit();

    const offer =
        \\v=0
        \\o=- 1000 1779396395 IN IP4 0.0.0.0
        \\s=-
        \\t=0 0
        \\a=group:BUNDLE 0
        \\a=ice-options:ice2
        \\a=fingerprint:sha-256 A4:14:A3:5D:02:35:5B:E0:C6:E0:EF:7D:D9:63:3F:30:D4:FD:43:76:50:A8:25:4A:96:25:F1:8A:0A:DC:F4:26
        \\m=video 9 UDP/TLS/RTP/SAVPF 96
        \\c=IN IP4 0.0.0.0
        \\a=rtpmap:96 VP8/90000
        \\a=fmtp:96 max-fs=12288;max-fr=60
        \\a=setup:actpass
        \\a=sendrecv
        \\a=mid:0
        \\a=rtcp-mux
        \\a=ice-ufrag:elsfVzJM
        \\a=ice-pwd:/KLNLMQnQm5TWswZ9MAnalyn
        \\
    ;

    try pc.setRemoteDescription(.{ .type = .offer, .sdp = offer }, 0);
    try conn.expectEvent(.signaling_state, .have_remote_offer);

    for (0..5) |_| try pc.setRemoteDescription(.{ .type = .offer, .sdp = offer }, 0);
    try conn.expectNoEvent(.signaling_state);
}

test "PeerConnection.setRemoteDescription: set offer - do not reject bundle only m-lines" {
    var conn = try Connection.init(.{});
    var pc = &conn.pc;
    defer conn.deinit();

    const offer =
        \\v=0
        \\o=- 1000 1779396395 IN IP4 0.0.0.0
        \\s=-
        \\t=0 0
        \\a=group:BUNDLE 0 1
        \\a=ice-options:ice2
        \\a=fingerprint:sha-256 A4:14:A3:5D:02:35:5B:E0:C6:E0:EF:7D:D9:63:3F:30:D4:FD:43:76:50:A8:25:4A:96:25:F1:8A:0A:DC:F4:26
        \\m=video 9 UDP/TLS/RTP/SAVPF 96
        \\c=IN IP4 0.0.0.0
        \\a=rtpmap:96 VP8/90000
        \\a=fmtp:96 max-fs=12288;max-fr=60
        \\a=setup:actpass
        \\a=sendrecv
        \\a=mid:0
        \\a=rtcp-mux
        \\a=ice-ufrag:elsfVzJM
        \\a=ice-pwd:/KLNLMQnQm5TWswZ9MAnalyn
        \\m=video 0 UDP/TLS/RTP/SAVPF 96
        \\c=IN IP4 0.0.0.0
        \\a=bundle-only
        \\a=rtpmap:96 VP8/90000
        \\a=fmtp:96 max-fs=12288;max-fr=60
        \\a=setup:actpass
        \\a=sendrecv
        \\a=mid:1
        \\a=rtcp-mux
        \\
    ;

    try pc.setRemoteDescription(.{ .type = .offer, .sdp = offer }, 0);

    try conn.expectEvent(.signaling_state, .have_remote_offer);

    try std.testing.expectEqual(2, pc.transceivers.items.len);
    for (pc.transceivers.items) |tr| {
        try std.testing.expectEqual(.video, tr.kind);
        try std.testing.expect(!tr.isStopped());
    }
}

test "PeerConnection.setRemoteDescription: set offer - data channel media does not create a transceiver" {
    var conn = try Connection.init(.{});
    var pc = &conn.pc;
    defer conn.deinit();

    const offer =
        \\v=0
        \\o=- 1000 1779396395 IN IP4 0.0.0.0
        \\s=-
        \\t=0 0
        \\a=group:BUNDLE 0 1
        \\a=ice-options:ice2
        \\a=fingerprint:sha-256 A4:14:A3:5D:02:35:5B:E0:C6:E0:EF:7D:D9:63:3F:30:D4:FD:43:76:50:A8:25:4A:96:25:F1:8A:0A:DC:F4:26
        \\m=video 9 UDP/TLS/RTP/SAVPF 96
        \\c=IN IP4 0.0.0.0
        \\a=rtpmap:96 VP8/90000
        \\a=fmtp:96 max-fs=12288;max-fr=60
        \\a=setup:actpass
        \\a=sendrecv
        \\a=mid:0
        \\a=rtcp-mux
        \\a=ice-ufrag:elsfVzJM
        \\a=ice-pwd:/KLNLMQnQm5TWswZ9MAnalyn
        \\m=application 9 UDP/DTLS/SCTP webrtc-datachannel
        \\c=IN IP4 0.0.0.0
        \\a=setup:actpass
        \\a=mid:1
        \\a=sctp-port:5000
        \\
    ;

    try pc.setRemoteDescription(.{ .type = .offer, .sdp = offer }, 0);

    try conn.expectEvent(.signaling_state, .have_remote_offer);

    try std.testing.expectEqual(1, pc.transceivers.items.len);
    try std.testing.expectEqual(.video, pc.transceivers.items[0].kind);
}

test "PeerConnection.setRemoteDescription: set offer - transceivers created from offer" {
    var conn = try Connection.init(.{});
    var pc = &conn.pc;
    defer conn.deinit();

    const offer =
        \\v=0
        \\o=- 1000 1779396395 IN IP4 0.0.0.0
        \\s=-
        \\t=0 0
        \\a=group:BUNDLE 0 1
        \\a=ice-options:ice2
        \\a=fingerprint:sha-256 A4:14:A3:5D:02:35:5B:E0:C6:E0:EF:7D:D9:63:3F:30:D4:FD:43:76:50:A8:25:4A:96:25:F1:8A:0A:DC:F4:26
        \\m=video 9 UDP/TLS/RTP/SAVPF 96
        \\c=IN IP4 0.0.0.0
        \\a=rtpmap:96 VP8/90000
        \\a=setup:actpass
        \\a=sendrecv
        \\a=mid:0
        \\a=rtcp-mux
        \\a=ice-ufrag:elsfVzJM
        \\a=ice-pwd:/KLNLMQnQm5TWswZ9MAnalyn
        \\m=audio 9 UDP/TLS/RTP/SAVPF 111
        \\c=IN IP4 0.0.0.0
        \\a=rtpmap:111 opus/48000/2
        \\a=setup:actpass
        \\a=sendrecv
        \\a=mid:1
        \\a=rtcp-mux
        \\
    ;

    try pc.setRemoteDescription(.{ .type = .offer, .sdp = offer }, 0);

    try std.testing.expectEqual(2, pc.transceivers.items.len);

    var receiver_ids: [2]PeerConnection.RtpTransceiverID = undefined;
    for (&receiver_ids) |*id| id.* = conn.popEvent(.track).?.track.receiver.id;
    try std.testing.expectEqualSlices(PeerConnection.RtpTransceiverID, &.{ 0, 1 }, &receiver_ids);
}

test "PeerConnection.setRemoteDescription: invalid state" {
    var conn = try Connection.init(.{});
    var pc = &conn.pc;
    defer conn.deinit();

    try testing.expectError(error.NotImplemented, pc.setRemoteDescription(.{ .type = .pranswer, .sdp = "" }, 0));
    try testing.expectError(error.NotImplemented, pc.setRemoteDescription(.{ .type = .rollback, .sdp = "" }, 0));
    try testing.expectError(error.InvalidState, pc.setRemoteDescription(.{ .type = .answer, .sdp = "" }, 0));

    var sdp = (try pc.createOffer(.{})).sdp;
    try pc.setRemoteDescription(.{ .type = .offer, .sdp = sdp }, 0);
    try testing.expectError(error.InvalidState, pc.setRemoteDescription(.{ .type = .answer, .sdp = sdp }, 0));

    const answer = try pc.createAnswer();
    try pc.setLocalDescription(answer, 0);

    sdp = (try pc.createOffer(.{})).sdp;
    try pc.setLocalDescription(.{ .type = .offer, .sdp = sdp }, 0);
    try testing.expectError(error.InvalidState, pc.setRemoteDescription(.{ .type = .offer, .sdp = sdp }, 0));
}

test "PeerConnection.addTrack" {
    var conn = try Connection.init(.{});
    var pc = &conn.pc;
    defer conn.deinit();

    const track: webrtc.MediaStreamTrack = .init(.video, prng.random());

    _ = try pc.addTrack(track, null);
    try std.testing.expectEqual(1, pc.transceivers.items.len);

    const transceiver = try pc.addTransceiverFromKind(.video, .{ .direction = .recvonly });
    const tr = &pc.transceivers.items[transceiver.id];
    try std.testing.expect(tr.sender.track == null);

    const sender = try pc.addTrack(.initWithId("track2", .video), null);
    try std.testing.expectEqual(transceiver.id, sender.id);
    try std.testing.expectEqual(2, pc.transceivers.items.len);
    try std.testing.expect(tr.sender.track != null);
    try std.testing.expectEqualStrings("track2", tr.sender.track.?.getId());
}

test "PeerConnection.removeTrack" {
    var conn = try Connection.init(.{});
    var pc = &conn.pc;
    defer conn.deinit();

    const sender = try pc.addTrack(.initWithId("track1", .video), null);
    try pc.removeTrack(sender.id);

    const tr = &pc.transceivers.items[sender.id];
    try testing.expect(tr.sender.track == null);
    try testing.expectEqual(.recvonly, tr.direction);
}

test "PeerConnection.addTransceiver" {
    {
        var conn = try Connection.init(.{});
        var pc = &conn.pc;
        defer conn.deinit();

        const track: webrtc.MediaStreamTrack = .initWithId("track1", .video);

        const transceiver = try pc.addTransceiverFromTrack(track, .{
            .direction = .sendrecv,
            .stream_id = "stream-1",
        });
        const tr = &pc.transceivers.items[transceiver.id];
        try std.testing.expectEqual(1, pc.transceivers.items.len);
        try std.testing.expectEqual(.sendrecv, tr.direction);
        try std.testing.expectEqualStrings(&track.id, &tr.sender.track.?.id);
        try std.testing.expect(tr.sender.ssrc != 0);

        const sender_track = tr.sender.track.?;
        try std.testing.expectEqualStrings("stream-1", sender_track.stream_id.?);

        const transceiver2 = try pc.addTransceiverFromKind(.audio, .{ .direction = .recvonly });
        const tr2 = &pc.transceivers.items[transceiver2.id];
        try std.testing.expectEqual(2, pc.transceivers.items.len);
        try std.testing.expectEqual(.recvonly, tr2.direction);
        try std.testing.expect(tr2.sender.track == null);
        try std.testing.expect(tr2.sender.ssrc != 0);

        try std.testing.expect(tr.sender.ssrc != tr2.sender.ssrc);
    }

    {
        var media_engine = try testMediaEngine(false);
        defer media_engine.deinit(testing.allocator);

        var failing_alloc = std.testing.FailingAllocator.init(testing.allocator, .{});
        var pc = try PeerConnection.init(testing.io, failing_alloc.allocator(), .{
            .media_engine = &media_engine,
            .random = prng.random(),
        });
        defer pc.deinit();
        failing_alloc.fail_index = failing_alloc.alloc_index;

        try std.testing.expectError(error.OutOfMemory, pc.addTransceiverFromKind(.audio, .{ .direction = .recvonly }));
    }
}

test "RtpTransceiver.stop" {
    var conn = try Connection.init(.{});
    var pc = &conn.pc;
    defer conn.deinit();

    const tr = try pc.addTransceiverFromKind(.audio, .{ .direction = .recvonly });
    try std.testing.expect(!tr.isStopped());

    try tr.stop();
    try std.testing.expect(tr.isStopped());
}

test "PeerConnection.createOffer: empty offer" {
    var conn = try Connection.init(.{});
    var pc = &conn.pc;
    defer conn.deinit();

    const offer = try pc.createOffer(.{});
    try testing.expectEqual(.offer, offer.type);

    const sdp_session = try SDPSession.parse(testing.allocator, offer.sdp);
    try testing.expectEqual(0, sdp_session.getMedias().len);
}

test "PeerConnection.createOffer: m-lines created for each transceiver" {
    var conn = try Connection.init(.{});
    var pc = &conn.pc;
    defer conn.deinit();

    const local_addr = std.Io.net.IpAddress{ .ip4 = .loopback(6000) };
    try pc.addLocalCandidates(&.{local_addr}, 0);

    _ = try pc.addTrack(.initWithId("video", .video), null);
    _ = try pc.addTrack(.initWithId("audio", .audio), null);
    _ = try pc.addTrack(.initWithId("video", .video), null);

    const offer = try pc.createOffer(.{});
    try testing.expectEqual(.offer, offer.type);

    var sdp_session = try SDPSession.parse(testing.allocator, offer.sdp);
    defer sdp_session.deinit(testing.allocator);

    try testing.expectEqual(3, sdp_session.getMedias().len);
    const transceivers = pc.transceivers.items;
    const medias = sdp_session.getMedias();
    for (transceivers, medias, 0..) |tr, media, idx| {
        try testing.expectEqual(media.getKind(), tr.kind);
        try testing.expectEqual(idx, tr.sdp_mline_index.?);
        try testing.expect(media.mid != 0);
    }

    const candidates = sdp_session.getMedias()[0].candidates;
    try testing.expectEqual(1, candidates.len);
    try testing.expectEqual(.udp, candidates[0].transport);
    try testing.expect(candidates[0].address.eql(&local_addr));
    try testing.expectEqual(pc.dtls_transport.ice_agent.gathering_state == .complete, medias[0].end_of_candidates);
    for (medias[1..]) |media| try testing.expectEqual(0, media.candidates.len);
}

test "PeerConnection.createOffer: candidates skip rejected m-lines" {
    var conn = try Connection.init(.{});
    var pc = &conn.pc;
    defer conn.deinit();

    const local_addr = std.Io.net.IpAddress{ .ip4 = .loopback(6000) };
    try pc.addLocalCandidates(&.{local_addr}, 0);

    _ = try pc.addTrack(.initWithId("video", .video), null);
    _ = try pc.addTrack(.initWithId("audio", .audio), null);

    try pc.setLocalDescription(try pc.createOffer(.{}), 0);
    try pc.getRtpTransceiver(0).stop();

    const offer = try pc.createOffer(.{});
    var sdp_session = try SDPSession.parse(testing.allocator, offer.sdp);
    defer sdp_session.deinit(testing.allocator);

    const medias = sdp_session.getMedias();
    try testing.expectEqual(2, medias.len);
    try testing.expectEqual(0, medias[0].port);
    try testing.expectEqual(0, medias[0].candidates.len);
    try testing.expectEqual(1, medias[1].candidates.len);
    try testing.expect(medias[1].candidates[0].address.eql(&local_addr));
}

test "PeerConnection.createOffer: enable_rtx synthesizes rtx codecs for video only" {
    var conn = try Connection.init(.{ .enable_rtx = true });
    var pc = &conn.pc;
    defer conn.deinit();

    _ = try pc.addTrack(.initWithId("video", .video), null);
    _ = try pc.addTrack(.initWithId("audio", .audio), null);

    const offer = try pc.createOffer(.{});
    var sdp_session = try SDPSession.parse(testing.allocator, offer.sdp);
    defer sdp_session.deinit(testing.allocator);

    const medias = sdp_session.getMedias();
    for (medias) |media| {
        var saw_rtx = false;
        for (media.rtp_codec_parameters) |codec| {
            if (codec.isRtx()) {
                saw_rtx = true;
            } else if (media.kind == .video) {
                try testing.expect(codec.rtp_codec.rtcp_feedbacks.nack);
            }
        }
        try testing.expectEqual(media.kind == .video, saw_rtx);
    }
}

test "PeerConnection.createOffer: enable_rtx defaults to false, never emits rtx codecs" {
    var conn = try Connection.init(.{});
    var pc = &conn.pc;
    defer conn.deinit();

    _ = try pc.addTrack(.initWithId("video", .video), null);

    const offer = try pc.createOffer(.{});
    var sdp_session = try SDPSession.parse(testing.allocator, offer.sdp);
    defer sdp_session.deinit(testing.allocator);

    for (sdp_session.getMedias()) |media| {
        for (media.rtp_codec_parameters) |codec| try testing.expect(!codec.isRtx());
    }
}

test "PeerConnection.createOffer: stopped non-associted transceiver is ignored" {
    var conn = try Connection.init(.{});
    var pc = &conn.pc;
    defer conn.deinit();

    const tr = try pc.addTransceiverFromKind(.audio, .{ .direction = .recvonly });
    try tr.stop();

    _ = try pc.addTrack(.initWithId("video", .video), null);

    const offer = try pc.createOffer(.{});
    try testing.expectEqual(.offer, offer.type);

    var sdp_session = try SDPSession.parse(testing.allocator, offer.sdp);
    defer sdp_session.deinit(testing.allocator);

    try testing.expectEqual(1, sdp_session.getMedias().len);
}

test "PeerConnection.createOffer: multiple offers" {
    var conn = try Connection.init(.{});
    var pc = &conn.pc;
    defer conn.deinit();

    _ = try pc.addTrack(.initWithId("video", .video), null);
    _ = try pc.addTrack(.initWithId("audio", .audio), null);

    var offer = try pc.createOffer(.{});
    try pc.setLocalDescription(offer, 0);
    try pc.getRtpTransceiver(1).stop();

    offer = try pc.createOffer(.{});
    var sdp_session = try SDPSession.parse(testing.allocator, offer.sdp);
    try testing.expectEqual(2, sdp_session.getMedias().len);
    try testing.expect(sdp_session.getMedias()[1].port == 0);
    const old_mid = sdp_session.getMedias()[1].mid;

    try pc.setLocalDescription(offer, 0);
    _ = try pc.addTrack(.initWithId("video2", .video), null);

    offer = try pc.createOffer(.{});
    sdp_session.deinit(testing.allocator);
    sdp_session = try SDPSession.parse(testing.allocator, offer.sdp);
    defer sdp_session.deinit(testing.allocator);

    // Test media recycling
    try testing.expectEqual(2, sdp_session.getMedias().len);
    try testing.expect(sdp_session.getMedias()[1].port != 0);
    try testing.expect(old_mid != sdp_session.getMedias()[1].mid);
}

test "PeerConnection.createOffer: ice restart" {
    var conn = try Connection.init(.{});
    var pc = &conn.pc;
    defer conn.deinit();

    var peer = try Connection.init(.{});
    defer peer.deinit();

    _ = try pc.addTrack(.initWithId("video", .video), null);
    _ = try pc.addTrack(.initWithId("audio", .audio), null);
    _ = try pc.createDataChannel("dc", .{});

    var old_ufrag_buf: [32]u8 = undefined;
    var old_pwd_buf: [32]u8 = undefined;
    const creds = pc.dtls_transport.ice_agent.getLocalCredentials();
    const old_ufrag = old_ufrag_buf[0..creds.username.len];
    const old_pwd = old_pwd_buf[0..creds.password.len];
    @memcpy(old_ufrag, creds.username);
    @memcpy(old_pwd, creds.password);

    // Ice restart ignored on first offer
    {
        const offer = try pc.createOffer(.{ .ice_restart = true });
        var sdp_session = try SDPSession.parse(testing.allocator, offer.sdp);
        defer sdp_session.deinit(testing.allocator);

        try testing.expectEqual(3, sdp_session.getMedias().len);
        for (sdp_session.getMedias()) |*media| {
            try testing.expectEqualStrings(old_ufrag, media.ice_ufrag);
            try testing.expectEqualStrings(old_pwd, media.ice_pwd);
        }

        try negotiate(pc, &peer.pc);
    }

    // Ice restart applied on second offer
    {
        const offer = try pc.createOffer(.{ .ice_restart = true });
        var sdp_session = try SDPSession.parse(testing.allocator, offer.sdp);
        defer sdp_session.deinit(testing.allocator);

        try testing.expectEqual(3, sdp_session.getMedias().len);
        for (sdp_session.getMedias()) |*media| {
            try testing.expect(!std.mem.eql(u8, old_ufrag, media.ice_ufrag));
            try testing.expect(!std.mem.eql(u8, old_pwd, media.ice_pwd));
        }

        try pc.setLocalDescription(offer, 0);

        const credentials = pc.dtls_transport.ice_agent.getLocalCredentials();
        for (pc.pending_local_description.?.session.getMedias()) |*media| {
            try testing.expectEqual(credentials.username.ptr, media.ice_ufrag.ptr);
            try testing.expectEqual(credentials.password.ptr, media.ice_pwd.ptr);
            try testing.expectEqualStrings(sdp_session.getMedias()[0].ice_ufrag, media.ice_ufrag);
            try testing.expectEqualStrings(sdp_session.getMedias()[0].ice_pwd, media.ice_pwd);
        }
    }

    // New ice restart refreshes credentials
    {
        const current = pc.dtls_transport.ice_agent.getLocalCredentials();
        const prev_ufrag = old_ufrag_buf[0..current.username.len];
        const prev_pwd = old_pwd_buf[0..current.password.len];
        @memcpy(prev_ufrag, current.username);
        @memcpy(prev_pwd, current.password);

        const offer = try pc.createOffer(.{ .ice_restart = true });
        var sdp_session = try SDPSession.parse(testing.allocator, offer.sdp);
        defer sdp_session.deinit(testing.allocator);

        try testing.expectEqual(3, sdp_session.getMedias().len);
        for (sdp_session.getMedias()) |*media| {
            try testing.expect(!std.mem.eql(u8, prev_ufrag, media.ice_ufrag));
            try testing.expect(!std.mem.eql(u8, prev_pwd, media.ice_pwd));
        }
    }
}

test "PeerConnection.createAnswer: answer to offer" {
    var conn = try Connection.init(.{});
    var pc = &conn.pc;
    defer conn.deinit();

    var conn2 = try Connection.init(.{});
    var pc2 = &conn2.pc;
    defer conn2.deinit();

    _ = try pc.addTrack(.initWithId("video", .video), null);
    _ = try pc.addTrack(.initWithId("audio", .audio), null);

    const offer = try pc.createOffer(.{});
    try pc.setLocalDescription(offer, 0);
    try pc2.setRemoteDescription(offer, 0);

    const local_addr = std.Io.net.IpAddress{ .ip4 = .loopback(6000) };
    try pc2.addLocalCandidates(&.{local_addr}, 0);

    const answer = try pc2.createAnswer();
    try testing.expectEqual(.answer, answer.type);

    var sdp_session = try SDPSession.parse(testing.allocator, answer.sdp);
    defer sdp_session.deinit(testing.allocator);

    const medias = sdp_session.getMedias();
    try testing.expectEqual(2, medias.len);
    try testing.expect(medias[0].port != 0);
    try testing.expect(medias[1].port != 0);

    try testing.expectEqual(1, medias[0].candidates.len);
    try testing.expect(medias[0].candidates[0].address.eql(&local_addr));
    try testing.expectEqual(pc2.dtls_transport.ice_agent.gathering_state == .complete, medias[0].end_of_candidates);
    try testing.expectEqual(0, medias[1].candidates.len);
}

test "PeerConnection.createAnswer: candidates skip rejected m-lines" {
    var conn = try Connection.init(.{});
    var pc = &conn.pc;
    defer conn.deinit();

    var conn2 = try Connection.init(.{});
    var pc2 = &conn2.pc;
    defer conn2.deinit();

    _ = try pc.addTrack(.initWithId("video", .video), null);
    _ = try pc.addTrack(.initWithId("audio", .audio), null);

    const offer = try pc.createOffer(.{});
    try pc.setLocalDescription(offer, 0);
    try pc2.setRemoteDescription(offer, 0);

    const local_addr = std.Io.net.IpAddress{ .ip4 = .loopback(6000) };
    try pc2.addLocalCandidates(&.{local_addr}, 0);
    try pc2.getRtpTransceiver(0).stop();

    const answer = try pc2.createAnswer();
    var sdp_session = try SDPSession.parse(testing.allocator, answer.sdp);
    defer sdp_session.deinit(testing.allocator);

    const medias = sdp_session.getMedias();
    try testing.expectEqual(2, medias.len);
    try testing.expectEqual(0, medias[0].port);
    try testing.expectEqual(0, medias[0].candidates.len);
    try testing.expectEqual(1, medias[1].candidates.len);
    try testing.expect(medias[1].candidates[0].address.eql(&local_addr));
}

test "PeerConnection.createAnswer: reject media in offer" {
    var conn = try Connection.init(.{});
    var pc = &conn.pc;
    defer conn.deinit();

    var conn2 = try Connection.init(.{});
    var pc2 = &conn2.pc;
    defer conn2.deinit();

    _ = try pc.addTrack(.initWithId("video", .video), null);
    _ = try pc.addTrack(.initWithId("audio", .audio), null);

    const offer = try pc.createOffer(.{});
    try pc.setLocalDescription(offer, 0);
    try pc2.setRemoteDescription(offer, 0);

    try pc2.getRtpTransceiver(1).stop();

    const answer = try pc2.createAnswer();
    try testing.expectEqual(.answer, answer.type);

    var sdp_session = try SDPSession.parse(testing.allocator, answer.sdp);
    defer sdp_session.deinit(testing.allocator);

    try testing.expectEqual(2, sdp_session.getMedias().len);
    try testing.expect(sdp_session.getMedias()[0].port != 0);
    try testing.expect(sdp_session.getMedias()[1].port == 0);
}

test "PeerConnection.negotiation between peers" {
    var conn1 = try Connection.init(.{});
    var pc1 = &conn1.pc;
    defer conn1.deinit();

    var conn2 = try Connection.init(.{});
    const pc2 = &conn2.pc;
    defer conn2.deinit();

    const sender1_id = (try pc1.addTrack(.initWithId("track-1", .video), "stream-1")).id;
    const sender2_id = (try pc1.addTrack(.init(.video, prng.random()), "stream-2")).id;

    const sender1 = &pc1.transceivers.items[sender1_id].sender;
    const sender2 = &pc1.transceivers.items[sender2_id].sender;

    try negotiate(pc1, pc2);

    const transceivers = pc2.transceivers.items;
    try testing.expectEqual(2, transceivers.len);
    var track = transceivers[0].receiver.track;
    try testing.expectEqualStrings(sender1.track.?.getId(), track.getId());
    try testing.expectEqualStrings("stream-1", track.stream_id.?);

    track = transceivers[1].receiver.track;
    try testing.expectEqualStrings(sender2.track.?.getId(), track.getId());
    try testing.expectEqualStrings("stream-2", track.stream_id.?);

    try testing.expect(pc1.demuxer.mid_id != null);
    try testing.expect(pc2.demuxer.mid_id != null);
    try testing.expect(sender1.header_extensions.mid != 0);
    for (transceivers) |tr| try testing.expect(tr.sender.header_extensions.mid != 0);
}

test "PeerConnection.negotiation between peers: add/remove tracks" {
    var conn1 = try Connection.init(.{});
    defer conn1.deinit();

    var conn2 = try Connection.init(.{});
    defer conn2.deinit();

    const pc1 = &conn1.pc;
    const pc2 = &conn2.pc;

    const track1: webrtc.MediaStreamTrack = .init(.video, prng.random());

    _ = try pc1.addTrack(track1, null);
    _ = try pc1.addTrack(.init(.video, prng.random()), null);

    try negotiate(pc1, pc2);

    const pc1_transceivers = pc1.transceivers.items;
    const pc2_transceivers = pc2.transceivers.items;

    try testing.expectEqual(2, pc1_transceivers.len);
    try testing.expectEqual(2, pc2_transceivers.len);

    for (pc1_transceivers) |tr| {
        try testing.expectEqual(.video, tr.kind);
        try testing.expectEqual(.sendrecv, tr.direction);
        try testing.expectEqual(.sendonly, tr.current_direction);
    }

    for (pc2_transceivers) |tr| {
        try testing.expectEqual(.video, tr.kind);
        try testing.expectEqual(.recvonly, tr.direction);
        try testing.expectEqual(.recvonly, tr.current_direction);
    }

    // pc2 track events
    var event = conn2.popEvent(.track);
    try testing.expect(event != null);

    event = conn2.popEvent(.track);
    try testing.expect(event != null);

    event = conn2.popEvent(.track);
    try testing.expect(event == null);

    for (0..10) |_| {
        const screen1 = try pc1.addTrack(.initWithId("screenshare", .video), null);
        const screen2 = try pc2.addTrack(.initWithId("screenshare", .video), null);
        try negotiate(pc1, pc2);

        try testing.expectEqual(3, pc1.transceivers.items.len);
        try testing.expectEqual(3, pc2.transceivers.items.len);

        event = conn1.popEvent(.track);
        try testing.expect(event != null);
        try testing.expectEqualStrings(&track1.id, &event.?.track.track.id);

        try pc1.removeTrack(screen1.id);
        try pc2.removeTrack(screen2.id);
        try negotiate(pc1, pc2);
    }

    event = conn1.popEvent(.track);
    try testing.expect(event == null);

    event = conn2.popEvent(.track);
    try testing.expect(event != null);

    event = conn2.popEvent(.track);
    try testing.expect(event == null);
}

test "PeerConnection.createDataChannel" {
    var pair = try ConnectionPair.init(.{});
    defer pair.deinit();

    const dc1 = try pair.conn1.pc.createDataChannel("chat1", .{ .priority = .high });
    const dc2 = try pair.conn2.pc.createDataChannel("chat2", .{
        .max_packet_lifetime = 1000,
        .priority = .above_normal,
    });

    const dc3 = try pair.conn1.pc.createDataChannel("chat3", .{ .id = 42 });
    const dc4 = try pair.conn2.pc.createDataChannel("chat4", .{ .id = 42 });

    try pair.connect();

    const Expected = struct { conn: *Connection, kind: DataChannelEventTag, label: []const u8 };
    const expected = [_]Expected{
        .{ .conn = &pair.conn1, .kind = .open, .label = dc1.label() },
        .{ .conn = &pair.conn1, .kind = .new, .label = dc2.label() },
        .{ .conn = &pair.conn1, .kind = .open, .label = dc2.label() },
        .{ .conn = &pair.conn1, .kind = .open, .label = dc3.label() },
        .{ .conn = &pair.conn2, .kind = .open, .label = dc2.label() },
        .{ .conn = &pair.conn2, .kind = .new, .label = dc1.label() },
        .{ .conn = &pair.conn2, .kind = .open, .label = dc1.label() },
        .{ .conn = &pair.conn2, .kind = .open, .label = dc4.label() },
    };

    for (expected) |e| {
        while (!try e.conn.popDataChannelEvent(e.kind, e.label)) try pair.nextIteration();
    }

    for ([_]*Connection{ &pair.conn1, &pair.conn2 }) |conn| {
        try testing.expectEqual(3, conn.pc.data_channels.items.len);
        for (0..3) |idx| try testing.expectEqual(.open, conn.pc.getDataChannel(@intCast(idx)).readyState());
    }
    try testing.expectEqual(42, dc3.streamId());
    try testing.expectEqual(42, dc4.streamId());

    const conn1_dc2 = pair.conn1.findDataChannel(dc2.label()) orelse return error.TestFailed;
    const conn2_dc1 = pair.conn2.findDataChannel(dc1.label()) orelse return error.TestFailed;
    try testing.expectEqual(.high, dc1.priority());
    try testing.expectEqual(.high, conn2_dc1.priority());
    try testing.expectEqual(.above_normal, dc2.priority());
    try testing.expectEqual(.above_normal, conn1_dc2.priority());

    try testing.expectError(error.NoAvailableStreamId, pair.conn1.pc.createDataChannel("chat5", .{ .id = 42 }));

    const dc5 = try pair.conn1.pc.createDataChannel("chat5", .{});
    while (!try pair.conn2.popDataChannelEvent(.new, dc5.label())) try pair.nextIteration();
}

test "PeerConnection.createDataChannel: negotiated after sctp connected" {
    var pair = try ConnectionPair.init(.{});
    defer pair.deinit();

    const dc = try pair.conn1.pc.createDataChannel("dc", .{});
    try pair.connect();
    while (!try pair.conn2.popDataChannelEvent(.open, dc.label())) try pair.nextIteration();

    const dc1 = try pair.conn1.pc.createDataChannel("negotiated1", .{ .id = 10 });
    const dc2 = try pair.conn2.pc.createDataChannel("negotiated2", .{ .id = 10 });

    try testing.expect(try pair.conn1.popDataChannelEvent(.open, dc1.label()));
    try testing.expect(try pair.conn2.popDataChannelEvent(.open, dc2.label()));
    try testing.expectEqual(.open, dc1.readyState());
    try testing.expectEqual(.open, dc2.readyState());

    try dc1.sendText("ping", pair.clock);
    try dc2.sendText("pong", pair.clock);
    while (pair.conn1.messages_received == 0 or pair.conn2.messages_received == 0) try pair.nextIteration();

    try testing.expect(!try pair.conn1.popDataChannelEvent(.open, dc1.label()));
    try testing.expect(!try pair.conn2.popDataChannelEvent(.open, dc2.label()));
}

test "PeerConnection.createDataChannel: negotiated stream id out of range" {
    var pair = try ConnectionPair.init(.{});
    defer pair.deinit();

    const dc = try pair.conn1.pc.createDataChannel("dc", .{});
    try pair.connect();
    while (!try pair.conn1.popDataChannelEvent(.open, dc.label())) try pair.nextIteration();

    const outbound_streams = pair.conn1.pc.sctp_transport.assoc.outbound_streams;
    try testing.expectError(error.NoAvailableStreamId, pair.conn1.pc.createDataChannel("dc", .{ .id = outbound_streams }));
    try testing.expectError(error.NoAvailableStreamId, pair.conn1.pc.createDataChannel("dc", .{ .id = 65535 }));
    try testing.expectEqual(1, pair.conn1.pc.data_channels.items.len);
}

test "PeerConnection.createDataChannel: duplicate negotiated stream id before sctp connected" {
    var pair = try ConnectionPair.init(.{});
    defer pair.deinit();

    const dc1 = try pair.conn1.pc.createDataChannel("dc1", .{ .id = 42 });
    const dc2 = try pair.conn1.pc.createDataChannel("dc2", .{ .id = 42 });
    try pair.connect();

    while (!try pair.conn1.popDataChannelEvent(.open, dc1.label())) try pair.nextIteration();
    try testing.expect(try pair.conn1.popDataChannelEvent(.close, dc2.label()));
    try testing.expectEqual(.open, dc1.readyState());
    try testing.expectEqual(.closed, dc2.readyState());
    try testing.expect(!try pair.conn1.popDataChannelEvent(.open, dc2.label()));
}

test "PeerConnection.createDataChannel: negotiated stream ids are assigned before automatic ones" {
    var pair = try ConnectionPair.init(.{});
    defer pair.deinit();

    const auto = try pair.conn1.pc.createDataChannel("auto", .{});
    const even = try pair.conn1.pc.createDataChannel("even", .{ .id = 0 });
    const odd = try pair.conn1.pc.createDataChannel("odd", .{ .id = 1 });
    try pair.connect();

    while (!try pair.conn1.popDataChannelEvent(.open, auto.label())) try pair.nextIteration();
    try testing.expect(try pair.conn1.popDataChannelEvent(.open, even.label()));
    try testing.expect(try pair.conn1.popDataChannelEvent(.open, odd.label()));
    while (!try pair.conn2.popDataChannelEvent(.new, auto.label())) try pair.nextIteration();

    try testing.expectEqual(0, even.streamId());
    try testing.expectEqual(1, odd.streamId());
    try testing.expect(auto.streamId().? > 1);
    for ([_]webrtc.DataChannel{ auto, even, odd }) |dc| try testing.expectEqual(.open, dc.readyState());
}

test "PeerConnection.createDataChannel: parameters are sent to the remote peer" {
    var pair = try ConnectionPair.init(.{});
    defer pair.deinit();

    const rexmit = try pair.conn1.pc.createDataChannel("rexmit", .{ .ordered = false, .max_retransmits = 3, .protocol = "proto" });
    const timed = try pair.conn1.pc.createDataChannel("timed", .{ .max_packet_lifetime = 1000 });
    try pair.connect();

    while (!try pair.conn2.popDataChannelEvent(.new, rexmit.label())) try pair.nextIteration();
    while (!try pair.conn2.popDataChannelEvent(.new, timed.label())) try pair.nextIteration();

    const remote_rexmit = pair.conn2.findDataChannel(rexmit.label()).?;
    try testing.expectEqual(false, remote_rexmit.ordered());
    try testing.expectEqual(3, remote_rexmit.maxRetransmits());
    try testing.expectEqual(null, remote_rexmit.maxPacketLifetime());
    try testing.expectEqualStrings("proto", remote_rexmit.protocol());
    try testing.expectEqual(rexmit.streamId(), remote_rexmit.streamId());

    const remote_timed = pair.conn2.findDataChannel(timed.label()).?;
    try testing.expectEqual(true, remote_timed.ordered());
    try testing.expectEqual(null, remote_timed.maxRetransmits());
    try testing.expectEqual(1000, remote_timed.maxPacketLifetime());
    try testing.expectEqualStrings("", remote_timed.protocol());
    try testing.expectEqual(timed.streamId(), remote_timed.streamId());
}

test "PeerConnection.createDataChannel: invalid parameters" {
    var conn = try Connection.init(.{});
    defer conn.deinit();

    const long_label: [257]u8 = @splat('a');
    try testing.expectError(error.LabelTooLong, conn.pc.createDataChannel(&long_label, .{}));
    try testing.expectError(error.ProtocolTooLong, conn.pc.createDataChannel("dc", .{ .protocol = &long_label }));
    try testing.expectError(
        error.InvalidParameters,
        conn.pc.createDataChannel("dc", .{ .max_retransmits = 1, .max_packet_lifetime = 1 }),
    );
    try testing.expectEqual(0, conn.pc.data_channels.items.len);
}

test "PeerConnection.DataChannel.close" {
    var pair = try ConnectionPair.init(.{});
    defer pair.deinit();

    {
        const dc = try pair.conn1.pc.createDataChannel("dc", .{});
        try pair.connect();

        while (!try pair.conn2.popDataChannelEvent(.new, dc.label())) try pair.nextIteration();
        while (!try pair.conn2.popDataChannelEvent(.open, dc.label())) try pair.nextIteration();
        try dc.close();

        while (!try pair.conn1.popDataChannelEvent(.close, dc.label())) try pair.nextIteration();
        while (!try pair.conn2.popDataChannelEvent(.close, dc.label())) try pair.nextIteration();
    }

    // Reuse the same stream id after closing a data channel
    {
        const dc = try pair.conn1.pc.createDataChannel("dc", .{ .id = 100 });
        const dc2 = try pair.conn2.pc.createDataChannel("dc2", .{ .id = 100 });

        while (!try pair.conn1.popDataChannelEvent(.open, dc.label())) try pair.nextIteration();
        while (!try pair.conn2.popDataChannelEvent(.open, dc2.label())) try pair.nextIteration();
        try dc.close();

        while (!try pair.conn1.popDataChannelEvent(.close, dc.label())) try pair.nextIteration();
        while (!try pair.conn2.popDataChannelEvent(.close, dc2.label())) try pair.nextIteration();

        const dc3 = try pair.conn1.pc.createDataChannel("dc3", .{ .id = 100 });
        const dc4 = try pair.conn2.pc.createDataChannel("dc4", .{ .id = 100 });
        while (!try pair.conn1.popDataChannelEvent(.open, dc3.label())) try pair.nextIteration();
        while (!try pair.conn2.popDataChannelEvent(.open, dc4.label())) try pair.nextIteration();
    }
}

test "PeerConnection.DataChannel.close: before sctp connected" {
    var conn = try Connection.init(.{});
    defer conn.deinit();

    const dc = try conn.pc.createDataChannel("dc", .{});
    try dc.close();
    try conn.expectEvent(.data_channel, .{ .close = dc.id });
    try testing.expectError(error.DataChannelNotOpen, dc.sendText("hello", 0));

    try dc.close();
    try conn.expectNoEvent(.data_channel);
}

test "PeerConnection.close: closes data channels" {
    var conn = try Connection.init(.{});
    defer conn.deinit();

    const dc = try conn.pc.createDataChannel("dc", .{});
    conn.pc.close();

    try testing.expectEqual(.closed, dc.readyState());
    try testing.expectError(error.ConnectionClosed, dc.sendText("hello", 0));

    var buffer: [1500]u8 = undefined;
    try testing.expectEqual(null, try conn.pc.pollTransmit(&buffer, 0));
}

test "PeerConnection: dtls closing closes the connection when the transport events are handled" {
    var conn = try Connection.init(.{});
    defer conn.deinit();

    const dc = try conn.pc.createDataChannel("dc", .{});
    conn.pc.dtls_transport.close();
    try conn.pc.handleTimeout(0, 0);

    try testing.expectEqual(.closed, conn.pc.connection_state);
    try testing.expectEqual(.closed, conn.pc.signaling_state);
    try testing.expectEqual(.closed, dc.readyState());
    try conn.expectEvent(.connection_state, .closed);

    var buffer: [1500]u8 = undefined;
    try testing.expectEqual(null, try conn.pc.pollTransmit(&buffer, 0));
}

test "PeerConnection.setRemoteDescription: answerer is controlled before its answer is applied" {
    var conn1 = try Connection.init(.{});
    defer conn1.deinit();
    var conn2 = try Connection.init(.{});
    defer conn2.deinit();

    _ = try conn1.pc.addTrack(.init(.video, prng.random()), "stream");

    const offer = try conn1.pc.createOffer(.{});
    try conn1.pc.setLocalDescription(offer, 0);
    try conn2.pc.setRemoteDescription(offer, 0);
    // Connectivity checks start here, they must not be sent as controlling.
    try testing.expectEqual(.controlled, conn2.pc.dtls_transport.ice_agent.role);

    const answer = try conn2.pc.createAnswer();
    try conn2.pc.setLocalDescription(answer, 0);
    try conn1.pc.setRemoteDescription(answer, 0);

    try testing.expectEqual(.controlled, conn2.pc.dtls_transport.ice_agent.role);
    try testing.expectEqual(.controlling, conn1.pc.dtls_transport.ice_agent.role);
}

test "PeerConnection.setRemoteDescription: answerer of a data channel only offer is controlled" {
    var conn1 = try Connection.init(.{});
    defer conn1.deinit();
    var conn2 = try Connection.init(.{});
    defer conn2.deinit();

    _ = try conn1.pc.createDataChannel("chat", .{});
    try negotiate(&conn1.pc, &conn2.pc);

    try testing.expectEqual(.controlled, conn2.pc.dtls_transport.ice_agent.role);
    try testing.expectEqual(.controlling, conn1.pc.dtls_transport.ice_agent.role);
}

test "PeerConnection.setRemoteDescription: answerer of an ice-lite offer is controlling" {
    var conn1 = try Connection.init(.{});
    defer conn1.deinit();
    var conn2 = try Connection.init(.{});
    defer conn2.deinit();

    _ = try conn1.pc.addTrack(.init(.video, prng.random()), "stream");
    const offer = try conn1.pc.createOffer(.{});

    const lite_sdp = try std.mem.replaceOwned(u8, allocator, offer.sdp, "t=0 0\n", "t=0 0\na=ice-lite\n");
    defer allocator.free(lite_sdp);
    try testing.expect(std.mem.indexOf(u8, lite_sdp, "a=ice-lite\n") != null);

    try conn2.pc.setRemoteDescription(.{ .type = .offer, .sdp = lite_sdp }, 0);
    try testing.expectEqual(.controlling, conn2.pc.dtls_transport.ice_agent.role);

    const answer = try conn2.pc.createAnswer();
    try conn2.pc.setLocalDescription(answer, 0);
    try testing.expectEqual(.controlling, conn2.pc.dtls_transport.ice_agent.role);
}

test "PeerConnection.pollTransmit: no media before the dtls handshake" {
    var conn1 = try Connection.init(.{});
    defer conn1.deinit();
    var conn2 = try Connection.init(.{});
    defer conn2.deinit();

    _ = try conn1.pc.addTrack(.init(.video, prng.random()), "stream");
    try negotiate(&conn1.pc, &conn2.pc);

    try testing.expect(conn2.pc.nack_generator != null);
    var buffer: [1500]u8 = undefined;
    for ([_]*PeerConnection{ &conn1.pc, &conn2.pc }) |pc| {
        for (0..3) |i| {
            const now: i64 = @intCast(i * 2_000);
            try pc.handleTimeout(now, now * 1_000);
            try testing.expectEqual(null, try pc.pollTransmit(&buffer, now));
        }
    }
}

fn negotiate(pc1: *PeerConnection, pc2: *PeerConnection) !void {
    const offer = try pc1.createOffer(.{});
    try pc1.setLocalDescription(offer, 0);
    try pc2.setRemoteDescription(offer, 0);

    const answer = try pc2.createAnswer();
    try pc2.setLocalDescription(answer, 0);
    try pc1.setRemoteDescription(answer, 0);
}
