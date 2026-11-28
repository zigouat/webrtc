const std = @import("std");
const webrtc = @import("webrtc");
const ice = @import("ice");

const Io = std.Io;
const html_file = @embedFile("index.html");

pub const std_options = std.Options{ .log_level = .info };

var grp: Io.Group = .init;
var conn_ctx: ConnectionContext = undefined;

const ConnectionContext = struct {
    io: std.Io,
    pc: webrtc.PeerConnection,
    socket: std.Io.net.Socket,
    done: std.Io.Event,
    send_buffer: [1500]u8,
    recv_buffer: [1500]u8,
    mutex: Io.Mutex,
    prng: std.Random.DefaultCsprng,

    fn init(conn: *ConnectionContext, io: std.Io, allocator: std.mem.Allocator, media_engine: *webrtc.MediaEngine) !void {
        var if_it = try ice.IfIterator.init(allocator, .{});
        defer if_it.deinit(allocator);

        const addr = if_it.next() orelse return error.NoNetworkInterface;
        const socket = try addr.bind(io, .{ .mode = .dgram });
        errdefer socket.close(io);

        var seed: [std.Random.DefaultCsprng.secret_seed_length]u8 = undefined;
        try io.randomSecure(&seed);
        conn.prng = std.Random.DefaultCsprng.init(seed);

        conn.pc = try .init(io, allocator, .{
            .media_engine = media_engine,
            .random = conn.prng.random(),
        });
        errdefer conn.pc.deinit();

        conn.io = io;
        conn.socket = socket;
        conn.done = .unset;
        conn.mutex = .init;
        conn.send_buffer = undefined;
        conn.recv_buffer = undefined;

        try conn.gather(Io.Timestamp.now(io, .awake).toMilliseconds());
    }

    fn deinit(self: *ConnectionContext) void {
        self.socket.close(self.io);
        self.pc.deinit();
    }

    fn gather(conn: *ConnectionContext, now: i64) !void {
        try conn.pc.addLocalCandidates(&.{conn.socket.address}, now);
        try conn.pc.addLocalCandidates(&.{}, now);
    }

    fn doSignaling(conn: *ConnectionContext, offer: webrtc.SessionDescription) !void {
        try conn.mutex.lock(conn.io);
        defer conn.mutex.unlock(conn.io);

        const now = Io.Timestamp.now(conn.io, .awake).toMilliseconds();
        try conn.pc.setRemoteDescription(offer, now);
        try conn.handle(now);

        const answer = try conn.pc.createAnswer();
        try conn.pc.setLocalDescription(answer, now);
    }

    fn onReceive(conn: *ConnectionContext) !void {
        while (true) {
            const deadline = blk: {
                try conn.mutex.lock(conn.io);
                defer conn.mutex.unlock(conn.io);
                break :blk conn.pc.pollTimeout();
            };

            const timeout: Io.Timeout = if (deadline) |d|
                .{ .deadline = .{ .raw = .fromNanoseconds((d + 1) * std.time.ns_per_ms), .clock = .awake } }
            else
                .none;

            const inc = conn.socket.receiveTimeout(conn.io, &conn.recv_buffer, timeout) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.Timeout => null,
                else => return,
            };

            try conn.mutex.lock(conn.io);
            defer conn.mutex.unlock(conn.io);

            const now = Io.Timestamp.now(conn.io, .awake).toMilliseconds();
            if (inc) |in| read: {
                var result = conn.pc.handleRead(.{
                    .data = in.data,
                    .from = &in.from,
                    .to = &conn.socket.address,
                }, now) catch break :read;

                switch (result) {
                    .app_data => |*it| while (it.next() catch break :read) |_| {},
                    else => {},
                }
            }

            if (conn.pc.pollTimeout()) |d| if (now >= d) {
                conn.pc.handleTimeout(now, Io.Timestamp.now(conn.io, .awake).toMicroseconds()) catch |err| {
                    std.log.err("Error handling timeout: {}", .{err});
                    return;
                };
            };

            conn.handle(now) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => {},
            };
        }
    }

    fn sendTime(conn: *ConnectionContext, channel_id: webrtc.DataChannel.ChannelId) !void {
        var buffer: [64]u8 = undefined;
        const dc = conn.pc.getDataChannel(channel_id);
        while (true) {
            try conn.io.sleep(.fromSeconds(3), .awake);
            const text = formatTime(conn.io, &buffer);

            try conn.mutex.lock(conn.io);
            defer conn.mutex.unlock(conn.io);
            const now = Io.Timestamp.now(conn.io, .awake).toMilliseconds();
            dc.sendText(text, now) catch |err| {
                std.log.err("Failed to send data channel message: {}", .{err});
                return;
            };
            conn.handle(now) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => {},
            };
        }
    }

    fn handle(conn: *ConnectionContext, now: i64) !void {
        while (conn.pc.pollEvent()) |event| switch (event) {
            .connection_state => |state| {
                std.log.info("Connection state has changed: {t}", .{state});
                if (state == .closed or state == .failed) conn.done.set(conn.io);
            },
            .ice_restarted => {
                std.log.info("ICE restarted, gathering new candidates", .{});
                try conn.gather(now);
            },
            .data_channel => |dc_event| switch (dc_event) {
                .open => |id| {
                    std.log.info("Data channel open: {s}", .{conn.pc.getDataChannel(id).label()});
                    try grp.concurrent(conn.io, sendTime, .{ conn, id });
                },
                else => {},
            },
            else => {},
        };

        while (try conn.pc.pollTransmit(&conn.send_buffer, now)) |message| {
            try conn.socket.send(conn.io, message.to, message.data);
        }
    }
};

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    var media_engine = webrtc.MediaEngine.init(.{});
    defer media_engine.deinit(allocator);

    try conn_ctx.init(io, allocator, &media_engine);
    defer conn_ctx.deinit();
    defer grp.cancel(io);

    try grp.concurrent(io, ConnectionContext.onReceive, .{&conn_ctx});
    try grp.concurrent(io, startHttpServer, .{ io, allocator });
    try conn_ctx.done.wait(io);
}

fn formatTime(io: Io, buffer: *[64]u8) []u8 {
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = @intCast(Io.Timestamp.now(io, .real).toSeconds()) };
    const year_day = epoch.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = epoch.getDaySeconds();

    return std.fmt.bufPrint(buffer, "{d}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2} UTC", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
        day_seconds.getSecondsIntoMinute(),
    }) catch unreachable;
}

fn startHttpServer(io: Io, allocator: std.mem.Allocator) !void {
    doStartHttpServer(io, allocator) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => |e| std.log.err("Error while starting http server: {}", .{e}),
    };
}

fn doStartHttpServer(io: Io, allocator: std.mem.Allocator) !void {
    const addr: Io.net.IpAddress = .{ .ip4 = .unspecified(9000) };
    var server = try addr.listen(io, .{ .mode = .stream, .reuse_address = true });
    defer server.deinit(io);

    std.log.info("Open http://localhost:9000 to access this demo", .{});

    while (server.accept(io)) |client_socket| {
        try grp.concurrent(io, handleClientConnection, .{ io, allocator, client_socket });
    } else |_| {}
}

fn handleClientConnection(io: Io, allocator: std.mem.Allocator, stream: Io.net.Stream) !void {
    doHandleClientConnection(io, allocator, stream) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => |e| std.log.err("Failed to handle request: {}", .{e}),
    };
}

fn doHandleClientConnection(io: Io, allocator: std.mem.Allocator, stream: Io.net.Stream) !void {
    defer stream.close(io);

    var in_buffer: [4096]u8 = undefined;
    var out_buffer: [4096]u8 = undefined;

    var r = stream.reader(io, &in_buffer);
    var w = stream.writer(io, &out_buffer);

    var http_server = std.http.Server.init(&r.interface, &w.interface);
    var req = try http_server.receiveHead();

    if (std.mem.eql(u8, "/", req.head.target)) {
        try req.respond(html_file, .{ .transfer_encoding = .none });
    } else if (std.mem.eql(u8, req.head.target, "/doSignaling") and req.head.method == .POST) {
        var parsed = try readRequestContent(allocator, &req);
        defer parsed.deinit();

        try conn_ctx.doSignaling(parsed.value);
        writeLocalDescription(allocator, &req) catch |err| switch (err) {
            error.WriteFailed => return w.err.?,
            else => |e| return e,
        };
    } else {
        try req.respond("", .{ .status = .not_found });
    }
}

fn readRequestContent(allocator: std.mem.Allocator, req: *std.http.Server.Request) !std.json.Parsed(webrtc.SessionDescription) {
    const offer = try allocator.alloc(u8, req.head.content_length orelse return error.MissingContentLength);
    defer allocator.free(offer);

    var reader = req.readerExpectNone(&.{});
    try reader.readSliceAll(offer);

    return try std.json.parseFromSlice(webrtc.SessionDescription, allocator, offer, .{});
}

fn writeLocalDescription(allocator: std.mem.Allocator, req: *std.http.Server.Request) !void {
    var answer = blk: {
        try conn_ctx.mutex.lock(conn_ctx.io);
        defer conn_ctx.mutex.unlock(conn_ctx.io);
        break :blk (try conn_ctx.pc.getLocalDescription()).?;
    };
    defer answer.deinit(allocator);

    var body_writer = try req.respondStreaming(&.{}, .{
        .respond_options = .{
            .transfer_encoding = .none,
            .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
        },
    });

    const formatter = std.json.fmt(answer, .{});
    try formatter.format(&body_writer.writer);
    try body_writer.flush();
}
