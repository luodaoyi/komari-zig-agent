const std = @import("std");
const builtin = @import("builtin");
const compat = @import("compat");
const net = @import("net");
const ws_client = @import("protocol_ws_client");

test "websocket read timeout has a default independent of the HTTP timeout" {
    try std.testing.expectEqual(@as(u64, 45_000), ws_client.readTimeoutMsForConfig(.{
        .timeout_ms = 400,
    }));
    try std.testing.expectEqual(@as(u64, 3_000), ws_client.readTimeoutMsForConfig(.{
        .timeout_ms = 400,
        .ws_read_timeout_ms = 3_000,
    }));
}

test "websocket reads a frame after the HTTP timeout elapses" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const address = net.initIp4(.{ 127, 0, 0, 1 }, 0);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    const cfg = .{
        .timeout_ms = 400,
        .ws_read_timeout_ms = 3_000,
        .ignore_unsafe_cert = false,
        .custom_dns = "",
        .cf_access_client_id = "",
        .cf_access_client_secret = "",
    };
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "ws://127.0.0.1:{d}/", .{
        listener.socket.address.getPort(),
    });
    var server = try io.concurrent(sendDelayedFrame, .{ &listener, allocator });
    errdefer server.cancel(io) catch |err| {
        if (err != error.Canceled) std.debug.print("WebSocket test peer: {t}\n", .{err});
    };

    const client = try ws_client.connect(allocator, url, cfg);
    defer client.close(allocator);
    try std.testing.expectEqual(@as(u64, cfg.timeout_ms), client.raw.?.write_timeout_ms);
    const frame = try client.readFrame(allocator);
    defer frame.deinit(client, allocator);
    try std.testing.expectEqual(@as(u8, 1), frame.opcode);
    try std.testing.expectEqualStrings("hello", frame.payload);
    try server.await(io);
}

fn sendDelayedFrame(listener: *std.Io.net.Server, allocator: std.mem.Allocator) !void {
    const io = std.testing.io;
    const stream = try listener.accept(io);
    defer stream.close(io);
    try upgradePeer(stream, allocator);
    try io.sleep(.fromMilliseconds(700), .awake);
    var buf: [16]u8 = undefined;
    var writer = stream.writer(io, &buf);
    try writer.interface.writeAll("\x81\x05hello");
    try writer.interface.flush();
}

fn upgradePeer(stream: net.Stream, allocator: std.mem.Allocator) !void {
    const io = std.testing.io;
    var read_buf: [1024]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    const key_header = "Sec-WebSocket-Key: ";
    var accept: ?[]u8 = null;
    defer if (accept) |value| allocator.free(value);
    while (true) {
        const line = try reader.interface.takeDelimiterInclusive('\n');
        if (std.mem.eql(u8, line, "\r\n")) break;
        if (accept == null and std.mem.startsWith(u8, line, key_header)) {
            const nonce = std.mem.trimEnd(u8, line[key_header.len..], "\r\n");
            accept = try ws_client.expectedAcceptForTest(allocator, nonce);
        }
    }

    var write_buf: [256]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    try writer.interface.print(
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" ++
            "Sec-WebSocket-Accept: {s}\r\n\r\n",
        .{accept orelse return error.MissingWebSocketKey},
    );
    try writer.interface.flush();
}

test "websocket url parser handles defaults explicit ports and ipv6" {
    const plain = try ws_client.parseUrl("ws://panel.example/api/clients/report?token=tok");
    try std.testing.expectEqualStrings("panel.example", plain.host);
    try std.testing.expectEqual(@as(u16, 80), plain.port);
    try std.testing.expectEqualStrings("/api/clients/report?token=tok", plain.path);
    try std.testing.expect(!plain.tls);

    const tls = try ws_client.parseUrl("wss://panel.example:8443/ws");
    try std.testing.expectEqualStrings("panel.example", tls.host);
    try std.testing.expectEqual(@as(u16, 8443), tls.port);
    try std.testing.expect(tls.tls);

    const ipv6 = try ws_client.parseUrl("wss://[2001:db8::1]/terminal");
    try std.testing.expectEqualStrings("2001:db8::1", ipv6.host);
    try std.testing.expectEqual(@as(u16, 443), ipv6.port);
    try std.testing.expectEqualStrings("/terminal", ipv6.path);

    const raw_ipv6 = try ws_client.parseUrl("ws://2001:db8::2/path");
    try std.testing.expectEqualStrings("2001:db8::2", raw_ipv6.host);
    try std.testing.expectEqual(@as(u16, 80), raw_ipv6.port);
}

test "websocket url parser rejects invalid forms" {
    try std.testing.expectError(error.InvalidWebSocketUrl, ws_client.parseUrl("http://panel.example/ws"));
    try std.testing.expectError(error.InvalidWebSocketUrl, ws_client.parseUrl("ws://panel.example"));
    try std.testing.expectError(error.InvalidWebSocketUrl, ws_client.parseUrl("ws://[2001:db8::1/path"));
    try std.testing.expectError(error.InvalidCharacter, ws_client.parseUrl("ws://panel.example:not-a-port/path"));
}

test "websocket masked writer handles length boundaries and chunked payloads" {
    var payload: [9000]u8 = undefined;
    for (&payload, 0..) |*byte, index| byte.* = @truncate(index);

    const cases = [_]struct { len: usize, header: []const u8 }{
        .{ .len = 0, .header = "\x82\x80" },
        .{ .len = 1, .header = "\x82\x81" },
        .{ .len = 2, .header = "\x82\x82" },
        .{ .len = 3, .header = "\x82\x83" },
        .{ .len = 4, .header = "\x82\x84" },
        .{ .len = 5, .header = "\x82\x85" },
        .{ .len = 7, .header = "\x82\x87" },
        .{ .len = 8, .header = "\x82\x88" },
        .{ .len = 15, .header = "\x82\x8f" },
        .{ .len = 16, .header = "\x82\x90" },
        .{ .len = 17, .header = "\x82\x91" },
        .{ .len = 125, .header = "\x82\xfd" },
        .{ .len = 126, .header = "\x82\xfe\x00\x7e" },
        .{ .len = 512, .header = "\x82\xfe\x02\x00" },
        .{ .len = 513, .header = "\x82\xfe\x02\x01" },
        .{ .len = 4097, .header = "\x82\xfe\x10\x01" },
        .{ .len = payload.len, .header = "\x82\xfe\x23\x28" },
    };
    for (cases) |case| {
        var out = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer out.deinit();
        try ws_client.writeMaskedFrameForTest(&out.writer, 0x2, payload[0..case.len]);
        const frame = out.written();
        const payload_start = case.header.len + 4;
        try std.testing.expectEqual(payload_start + case.len, frame.len);
        try std.testing.expectEqualSlices(u8, case.header, frame[0..case.header.len]);
        const mask = frame[case.header.len..payload_start];
        for (payload[0..case.len], frame[payload_start..], 0..) |plain, masked, index| {
            try std.testing.expectEqual(plain, masked ^ mask[index % mask.len]);
        }
    }
}

test "websocket mask entropy pool refills after every 64 masks" {
    var pool: ws_client.MaskEntropyPool = .{ .bytes = @splat(0) };
    for (0..2) |_| {
        try std.testing.expectEqual(@as(usize, 256), pool.offset);
        const previous = pool.bytes;
        const first_mask = pool.take();
        const first_batch = pool.bytes;
        try std.testing.expect(!std.mem.eql(u8, &previous, &first_batch));
        try std.testing.expectEqual(@as(usize, 4), pool.offset);
        try std.testing.expectEqualSlices(u8, first_batch[0..4], &first_mask);
        for (1..64) |index| {
            const mask = pool.take();
            try std.testing.expectEqualSlices(u8, &first_batch, &pool.bytes);
            try std.testing.expectEqual(@as(usize, (index + 1) * 4), pool.offset);
            try std.testing.expectEqualSlices(u8, first_batch[index * 4 ..][0..4], &mask);
        }
    }
}

test "websocket reader decodes extended and masked frames and rejects truncation" {
    const allocator = std.testing.allocator;
    const client = try allocator.create(ws_client.Client);
    client.* = .{};
    defer client.close(allocator);

    const cases = [_]struct {
        bytes: []const u8,
        payload: []const u8,
        pooled: bool = true,
    }{
        .{ .bytes = "\x82\x7e\x00\x7e" ++ "a" ** 126, .payload = "a" ** 126 },
        .{
            .bytes = "\x82\x7f\x00\x00\x00\x00\x00\x00\x00\x7f" ++ "b" ** 127,
            .payload = "b" ** 127,
        },
        .{
            .bytes = "\x82\x7e\x10\x01" ++ "c" ** 4097,
            .payload = "c" ** 4097,
            .pooled = false,
        },
        .{ .bytes = "\x82\x85\x01\x02\x03\x04igohn", .payload = "hello" },
    };
    for (cases) |case| {
        const header_len = case.bytes.len - case.payload.len;
        for (0..header_len) |len| {
            try std.testing.expectError(
                error.EndOfStream,
                ws_client.readFrameFromBytesForTest(client, allocator, case.bytes[0..len]),
            );
        }
        try std.testing.expectError(
            error.EndOfStream,
            ws_client.readFrameFromBytesForTest(client, allocator, case.bytes[0 .. case.bytes.len - 1]),
        );
        const frame = try ws_client.readFrameFromBytesForTest(client, allocator, case.bytes);
        defer frame.deinit(client, allocator);
        try std.testing.expectEqual(@as(u8, 2), frame.opcode);
        try std.testing.expectEqual(case.pooled, frame.pooled);
        try std.testing.expectEqualSlices(u8, case.payload, frame.payload);
    }
}

test "websocket client retains references until the final release" {
    const allocator = std.testing.allocator;
    const client = try allocator.create(ws_client.Client);
    client.* = .{};
    defer client.release(allocator);

    {
        client.acquire();
        defer client.release(allocator);
        try std.testing.expectEqual(@as(usize, 2), client.refs.load(.monotonic));
    }
    try std.testing.expectEqual(@as(usize, 1), client.refs.load(.monotonic));
}

test "websocket shutdown interrupts POSIX sockets before the final release closes them" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var fds: [2]std.posix.fd_t = undefined;
    const result = std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &fds);
    if (result != 0) return std.posix.unexpectedErrno(std.posix.errno(result));
    const fd = fds[0];
    defer compat.closeFd(fds[1]);

    {
        const client = client: {
            errdefer compat.closeFd(fd);
            const client = try allocator.create(ws_client.Client);
            errdefer allocator.destroy(client);
            const RawConn = std.meta.Child(std.meta.Child(@FieldType(ws_client.Client, "raw")));
            const stream: net.Stream = .{ .socket = .{
                .handle = fd,
                .address = net.initIp4(.{ 127, 0, 0, 1 }, 0),
            } };
            client.* = .{
                .raw = try RawConn.fromStream(allocator, stream, "", false, false),
                .track_write = false,
            };
            break :client client;
        };
        defer client.release(allocator);

        {
            client.acquire();
            defer client.release(allocator);

            client.shutdown();
            var byte: [1]u8 = undefined;
            const received = std.c.recv(fds[1], &byte, byte.len, std.posix.MSG.DONTWAIT);
            try std.testing.expectEqual(0, received);
        }
        try std.testing.expect(std.c.fcntl(fd, std.posix.F.GETFD, @as(c_int, 0)) >= 0);
    }
    const flags = std.c.fcntl(fd, std.posix.F.GETFD, @as(c_int, 0));
    try std.testing.expectEqual(std.posix.E.BADF, std.posix.errno(flags));
}

test "websocket write stall uses the inclusive timeout across tick wrap" {
    var client: ws_client.Client = .{};
    const wrap = @as(i64, 1) << 32;
    const cases = [_]struct { started: u32, now_ms: i64, stalled: bool }{
        .{ .started = 0, .now_ms = 110, .stalled = false },
        .{ .started = 101, .now_ms = 109, .stalled = false },
        .{ .started = 101, .now_ms = 110, .stalled = true },
        .{ .started = 101, .now_ms = 111, .stalled = true },
        .{ .started = std.math.maxInt(u32) - 4, .now_ms = wrap + 3, .stalled = false },
        .{ .started = std.math.maxInt(u32) - 4, .now_ms = wrap + 5, .stalled = true },
    };
    for (cases) |case| {
        client.write_started_tick.store(case.started, .release);
        try std.testing.expectEqual(case.stalled, client.writeStalled(case.now_ms, 10));
    }
}

test "websocket small incoming frames reuse client read pool" {
    const client = try std.testing.allocator.create(ws_client.Client);
    client.* = .{};
    defer client.close(std.testing.allocator);

    const first = try ws_client.readFrameFromBytesForTest(client, std.testing.allocator, &.{ 0x81, 0x05, 'h', 'e', 'l', 'l', 'o' });
    try std.testing.expect(first.pooled);
    try std.testing.expectEqualStrings("hello", first.payload);
    const first_ptr = first.payload.ptr;
    first.deinit(client, std.testing.allocator);

    const second = try ws_client.readFrameFromBytesForTest(client, std.testing.allocator, &.{ 0x81, 0x03, 'b', 'y', 'e' });
    defer second.deinit(client, std.testing.allocator);
    try std.testing.expect(second.pooled);
    try std.testing.expectEqual(first_ptr, second.payload.ptr);
    try std.testing.expectEqualStrings("bye", second.payload);
}

test "websocket accept digest is derived from nonce" {
    const accept = try ws_client.expectedAcceptForTest(std.testing.allocator, "dGhlIHNhbXBsZSBub25jZQ==");
    defer std.testing.allocator.free(accept);
    try std.testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", accept);
}

test "websocket writer masks payload with non-fixed frame mask" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();

    try ws_client.writeMaskedFrameForTest(&out.writer, 0x1, "hello");
    const frame = out.written();
    try std.testing.expectEqual(@as(u8, 0x81), frame[0]);
    try std.testing.expectEqual(@as(u8, 0x80 | 5), frame[1]);
    try std.testing.expect(frame[4] != 1 or frame[5] != 2 or frame[6] != 3 or frame[7] != 4);
}

test "websocket reader rejects oversized frames" {
    const client = try std.testing.allocator.create(ws_client.Client);
    client.* = .{};
    defer client.close(std.testing.allocator);

    var header: [10]u8 = .{ 0x81, 127, 0, 0, 0, 0, 0, 0, 0, 0 };
    std.mem.writeInt(u64, header[2..10], ws_client.max_frame_payload_bytes + 1, .big);
    try std.testing.expectError(
        error.WebSocketPayloadTooLarge,
        ws_client.readFrameFromBytesForTest(client, std.testing.allocator, &header),
    );
}

test "WebSocket handshake handles CRLF and rejects truncated or oversized lines" {
    const allocator = std.testing.allocator;
    const nonce = "dGhlIHNhbXBsZSBub25jZQ==";
    const headers = "HTTP/1.1 101 Switching Protocols\r\n" ++
        "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n";
    try ws_client.readHandshakeForTest(allocator, headers ++ "\r\n", nonce);
    try std.testing.expectError(error.EndOfStream, ws_client.readHandshakeForTest(allocator, headers, nonce));
    try std.testing.expectError(error.LineTooLong, ws_client.readHandshakeForTest(
        allocator,
        headers ++ "X-Test: " ++ ("a" ** 1024) ++ "\r\n\r\n",
        nonce,
    ));
}

fn serveWsStatus(listener: *std.Io.net.Server, allocator: std.mem.Allocator, status_line: []const u8, send_frame: bool, delay_ms: i64) !void {
    const io = std.testing.io;
    const stream = try listener.accept(io);
    defer stream.close(io);
    var read_buf: [1024]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    const key_header = "Sec-WebSocket-Key: ";
    var accept: ?[]u8 = null;
    defer if (accept) |value| allocator.free(value);
    while (true) {
        const line = try reader.interface.takeDelimiterInclusive('\n');
        if (std.mem.eql(u8, line, "\r\n")) break;
        if (accept == null and std.mem.startsWith(u8, line, key_header)) {
            const nonce = std.mem.trimEnd(u8, line[key_header.len..], "\r\n");
            accept = try ws_client.expectedAcceptForTest(allocator, nonce);
        }
    }
    var write_buf: [256]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    if (delay_ms > 0) try io.sleep(.fromMilliseconds(delay_ms), .awake);
    if (send_frame) {
        try writer.interface.print(
            "{s}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n\x81\x02ok",
            .{ status_line, accept orelse return error.MissingWebSocketKey },
        );
    } else {
        try writer.interface.print("{s}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{status_line});
    }
    try writer.interface.flush();
}

test "websocket failover skips 502 upgrade and completes on second address" {
    try expectWsFailover(3_000, 0);
}

test "websocket failover refreshes the TCP deadline after a slow 502 upgrade" {
    try expectWsFailover(50, 80);
}

fn expectWsFailover(timeout_ms: u64, delay_ms: i64) !void {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var bad = try net.initIp4(.{ 127, 0, 0, 1 }, 0).listen(io, .{});
    defer bad.deinit(io);
    var good = try net.initIp4(.{ 127, 0, 0, 1 }, 0).listen(io, .{});
    defer good.deinit(io);
    var bad_task = try io.concurrent(serveWsStatus, .{ &bad, allocator, "HTTP/1.1 502 Bad Gateway", false, delay_ms });
    defer bad_task.await(io) catch {};
    var good_task = try io.concurrent(serveWsStatus, .{ &good, allocator, "HTTP/1.1 101 Switching Protocols", true, 0 });
    defer good_task.cancel(io) catch {};

    const addrs = [_]net.Address{
        try net.parseIp("127.0.0.1", bad.socket.address.getPort()),
        try net.parseIp("127.0.0.1", good.socket.address.getPort()),
    };
    const cfg = .{
        .timeout_ms = timeout_ms,
        .ws_read_timeout_ms = 3_000,
        .ignore_unsafe_cert = false,
        .custom_dns = "",
        .cf_access_client_id = "id",
        .cf_access_client_secret = "secret",
        .prefer_ip_version = "",
    };
    const client = try ws_client.connectOverAddressesForTest(allocator, "ws://127.0.0.1/api/clients/v2/rpc", cfg, null, &addrs);
    defer client.close(allocator);
    const frame = try client.readFrame(allocator);
    defer frame.deinit(client, allocator);
    try std.testing.expectEqualStrings("ok", frame.payload);
}

test "terminal websocket stops immediately on 404 without dialing second address" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var first = try net.initIp4(.{ 127, 0, 0, 1 }, 0).listen(io, .{});
    defer first.deinit(io);
    var closed = try net.initIp4(.{ 127, 0, 0, 1 }, 0).listen(io, .{});
    const closed_port = closed.socket.address.getPort();
    closed.deinit(io);
    var first_task = try io.concurrent(serveWsStatus, .{ &first, allocator, "HTTP/1.1 404 Not Found", false, 0 });
    defer first_task.await(io) catch {};

    const addrs = [_]net.Address{
        try net.parseIp("127.0.0.1", first.socket.address.getPort()),
        try net.parseIp("127.0.0.1", closed_port),
    };
    const cfg = .{
        .timeout_ms = 3_000,
        .ignore_unsafe_cert = false,
        .custom_dns = "",
        .cf_access_client_id = "",
        .cf_access_client_secret = "",
        .prefer_ip_version = "",
    };
    const deadline_ms = compat.monotonicMilliTimestamp() + 3_000;
    try std.testing.expectError(
        error.TerminalUpgradeRejected,
        ws_client.connectOverAddressesForTest(allocator, "ws://127.0.0.1/api/clients/terminal?id=abc", cfg, deadline_ms, &addrs),
    );
}

fn stalledPeer(server: *std.Io.net.Server, done: *std.Io.Event) !void {
    const io = std.testing.io;
    const stream = try server.accept(io);
    defer stream.close(io);
    try upgradePeer(stream, std.testing.allocator);
    try done.wait(io);
}

/// Fill the TCP queue through a separate unbuffered writer so a failed flush
/// cannot leave partial bytes in the WebSocket encoder.
fn fillSendQueue(ws: *ws_client.Client) !void {
    const raw = ws.raw.?;
    const saved_timeout_ms = raw.write_timeout_ms;
    try ws.setWriteTimeout(20);
    errdefer ws.setWriteTimeout(saved_timeout_ms) catch {};

    var output = net.writerWithTimeout(raw.stream, &.{}, &raw.write_timeout_ms);
    const block = [_]u8{0} ** 65536;
    const sizes = [_]usize{ 65536, 4096, 256, 16, 1 };
    var total_bytes: usize = 0;
    const max_bytes: usize = 64 * 1024 * 1024;

    for (0..8) |_| {
        for (sizes) |size| {
            while (total_bytes < max_bytes) {
                output.interface.writeAll(block[0..size]) catch |err| {
                    try std.testing.expectEqual(error.WriteFailed, err);
                    break;
                };
                total_bytes += size;
            }
        }
        if (total_bytes >= max_bytes) return error.SendBufferDidNotFill;
        try ws.setWriteTimeout(saved_timeout_ms);
        output.interface.writeAll(block[0..1]) catch |err| {
            try std.testing.expectEqual(error.WriteFailed, err);
            return;
        };
        total_bytes += 1;
        try ws.setWriteTimeout(20);
    }
    return error.SendBufferDidNotFill;
}

const BlockedWrite = struct {
    client: *ws_client.Client,
    failed: bool = false,
    original: std.Io,
    sending: std.Io.Event = .unset,

    // Signal only when the encoded frame reaches the real socket writer.
    fn send(ctx: ?*anyopaque, fd: std.Io.net.Socket.Handle, header: []const u8, data: []const []const u8, splat: usize) net.Stream.Writer.Error!usize {
        const self: *BlockedWrite = @ptrCast(@alignCast(ctx.?));
        self.sending.set(std.testing.io);
        return self.original.vtable.netWrite(self.original.userdata, fd, header, data, splat);
    }

    fn run(self: *BlockedWrite) void {
        defer self.client.release(std.testing.allocator);
        self.client.writeBinary(&([_]u8{1} ** 65536)) catch {
            self.failed = true;
        };
    }
};

test "non-reading upgraded peer bounds binary, ping and text writes and close interrupts a writer" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(10_000, ws_client.writeTimeoutMsForConfig(.{}));
    const cfg = .{
        .timeout_ms = 5000,
        .ws_read_timeout_ms = 5000,
        .ws_write_timeout_ms = 80,
        .ignore_unsafe_cert = false,
        .custom_dns = "",
        .cf_access_client_id = "",
        .cf_access_client_secret = "",
    };
    const Mode = enum { binary, ping, text, interrupt };
    for ([_]Mode{ .binary, .ping, .text, .interrupt }) |mode| {
        var listener = try net.initIp4(.{ 127, 0, 0, 1 }, 0).listen(io, .{});
        defer listener.deinit(io);
        var done: std.Io.Event = .unset;
        var peer = try io.concurrent(stalledPeer, .{ &listener, &done });
        defer peer.cancel(io) catch {};
        var buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&buf, "ws://127.0.0.1:{d}/", .{listener.socket.address.getPort()});
        const client = try ws_client.connect(allocator, url, cfg);
        var owned = true;
        defer if (owned) client.close(allocator);
        try std.testing.expectEqual(80, client.raw.?.write_timeout_ms);
        try std.testing.expectEqual(5000, client.raw.?.read_timeout_ms);
        try fillSendQueue(client);
        const start = compat.monotonicMilliTimestamp();
        if (mode == .interrupt) {
            // A five-second timeout cannot account for a sub-two-second join.
            try client.setWriteTimeout(5000);
            const output = &client.raw.?.stream_writer;
            var worker = BlockedWrite{ .client = client, .original = output.io };
            var vtable = output.io.vtable.*;
            vtable.netWrite = BlockedWrite.send;
            output.io = .{ .userdata = &worker, .vtable = &vtable };
            client.acquire();
            const thread = std.Thread.spawn(.{}, BlockedWrite.run, .{&worker}) catch |err| {
                client.release(allocator);
                return err;
            };
            worker.sending.waitUncancelable(io);
            client.close(allocator);
            owned = false;
            thread.join();
            try std.testing.expect(worker.failed);
        } else {
            const result = switch (mode) {
                .binary => client.writeBinary("data"),
                .ping => client.writePing(),
                .text => client.writeText("text"),
                .interrupt => unreachable,
            };
            try std.testing.expectError(error.WriteFailed, result);
        }
        try std.testing.expect(compat.monotonicMilliTimestamp() - start < 2000);
        done.set(io);
        try peer.await(io);
    }
}
