const builtin = @import("builtin");
const std = @import("std");
const compat = @import("compat");
const ping = @import("protocol_ping");
const net = @import("net");

test "tcp target parser defaults to port 80" {
    const parsed = try ping.parseTcpTarget("example.com");
    try std.testing.expectEqualStrings("example.com", parsed.host);
    try std.testing.expectEqualStrings("80", parsed.port);
}

test "tcp target parser accepts explicit port" {
    const parsed = try ping.parseTcpTarget("example.com:443");
    try std.testing.expectEqualStrings("example.com", parsed.host);
    try std.testing.expectEqualStrings("443", parsed.port);
}

test "http target parser adds http scheme" {
    const target = try ping.normalizeHttpTarget(std.testing.allocator, "example.com");
    defer std.testing.allocator.free(target);
    try std.testing.expectEqualStrings("http://example.com", target);
}

test "http target parser preserves existing scheme" {
    const target = try ping.normalizeHttpTarget(std.testing.allocator, "https://example.com");
    defer std.testing.allocator.free(target);
    try std.testing.expectEqualStrings("https://example.com", target);
}

test "ping type parser accepts server variants" {
    try std.testing.expectEqualStrings("tcp", ping.normalizePingTypeForTest("TCP") orelse "");
    try std.testing.expectEqualStrings("tcp", ping.normalizePingTypeForTest("tcp_ping") orelse "");
    try std.testing.expectEqualStrings("http", ping.normalizePingTypeForTest("httping") orelse "");
    try std.testing.expectEqualStrings("icmp", ping.normalizePingTypeForTest("ping") orelse "");
    try std.testing.expectEqual(@as(?[]const u8, null), ping.normalizePingTypeForTest("dns"));
}

test "icmp checksum is deterministic" {
    var packet = [_]u8{ 8, 0, 0, 0, 0x12, 0x34, 0, 1 };
    const sum = ping.icmpChecksum(&packet);
    try std.testing.expect(sum != 0);
    std.mem.writeInt(u16, packet[2..4], sum, .big);
    try std.testing.expectEqual(@as(u16, 0), ping.icmpChecksum(&packet));
}

test "icmp probe identity stays unique across concurrent-style nonces" {
    const first = ping.icmpProbeIdentityForTest(1);
    const second = ping.icmpProbeIdentityForTest(2);
    const wrapped = ping.icmpProbeIdentityForTest(0x1_0001);

    try std.testing.expect(first.seq != second.seq);
    try std.testing.expect(!std.mem.eql(u8, first.payload[0..], second.payload[0..]));
    try std.testing.expect(first.ident != wrapped.ident);
    try std.testing.expect(!std.mem.eql(u8, first.payload[0..], wrapped.payload[0..]));
}

test "icmp echo reply parser accepts linux datagram socket rewritten identifier" {
    var packet = [_]u8{0} ** 28;
    packet[0] = 0x45; // IPv4 header, 20 bytes.
    packet[20] = 0; // echo reply
    packet[21] = 0;
    packet[24] = 0x56; // Linux ping sockets may rewrite ICMP id.
    packet[25] = 0x78;
    packet[26] = 0;
    packet[27] = 1;
    const payload = &[_]u8{ 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff, 0x11, 0x22 };
    // Append expected payload after the ICMP header.
    var packet_with_payload = [_]u8{0} ** 36;
    @memcpy(packet_with_payload[0..28], &packet);
    @memcpy(packet_with_payload[28..36], payload);
    try std.testing.expect(ping.isIcmpEchoReplyForTest(&packet_with_payload, 0x1234, 1, payload, false));
    try std.testing.expect(!ping.isIcmpEchoReplyForTest(&packet_with_payload, 0x1234, 1, payload, true));
}

test "icmp6 echo reply parser accepts ipv6 payload" {
    var packet = [_]u8{0} ** 56;
    packet[0] = 0x60;
    packet[40] = 129;
    packet[41] = 0;
    packet[44] = 0x12;
    packet[45] = 0x34;
    packet[47] = 1;
    const payload = &[_]u8{ 0x10, 0x20, 0x30, 0x40, 0x50, 0x60, 0x70, 0x80 };
    @memcpy(packet[48..56], payload);
    try std.testing.expect(ping.isIcmp6EchoReplyForTest(&packet, 0x1234, 1, payload, false));
}

test "icmp echo reply parser rejects mismatched payload even when seq matches" {
    var packet = [_]u8{0} ** 36;
    packet[0] = 0x45;
    packet[20] = 0;
    packet[21] = 0;
    packet[24] = 0;
    packet[25] = 1;
    packet[26] = 0;
    packet[27] = 1;
    const payload = &[_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    @memcpy(packet[28..36], payload);
    const wrong = &[_]u8{ 8, 7, 6, 5, 4, 3, 2, 1 };
    try std.testing.expect(!ping.isIcmpEchoReplyForTest(&packet, 0x1234, 1, wrong, false));
}

test "ICMP address retries share a sample deadline" {
    const Clock = struct {
        var now_ms: i64 = 1_000;
        fn read() i64 {
            return now_ms;
        }
    };
    const Probe = struct {
        attempts: usize = 0,
        deadlines_ms: [3]i64 = .{0} ** 3,

        fn run(addr: net.Address, self: *@This(), deadline_ms: i64) !i64 {
            self.deadlines_ms[self.attempts] = deadline_ms;
            self.attempts += 1;
            switch (addr.getPort()) {
                1 => {
                    Clock.now_ms = 1_100;
                    return error.ProbeFailed;
                },
                2 => {
                    Clock.now_ms = deadline_ms;
                    return error.ProbeFailed;
                },
                else => return 1,
            }
        }
    };
    Clock.now_ms = 1_000;
    var probe: Probe = .{};
    const addrs = [_]net.Address{
        net.initIp4(.{ 127, 0, 0, 1 }, 1),
        net.initIp4(.{ 127, 0, 0, 1 }, 2),
        net.initIp4(.{ 127, 0, 0, 1 }, 3),
    };
    const deadline_ms: i64 = 1_250;
    try std.testing.expectError(
        error.Timeout,
        ping.icmpPingAddressesWithClockForTest(&addrs, deadline_ms, &probe, Probe.run, Clock.read),
    );
    try std.testing.expectEqual(@as(usize, 2), probe.attempts);
    try std.testing.expectEqualSlices(i64, &.{ deadline_ms, deadline_ms }, probe.deadlines_ms[0..2]);
}

test "shutdown interrupts ICMP polling and stops new samples" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    try compat.initShutdownSignal();
    defer compat.resetShutdownSignalForTest();

    // Use an idle pipe to exercise the same poll as an ICMP socket without raw socket access.
    const idle = try compat.Wakeup.init();
    defer idle.deinit();
    const signal = try std.Thread.spawn(.{}, signalIcmpShutdownAfterDelay, .{});
    defer signal.join();
    const start = compat.monotonicMilliTimestamp();
    try std.testing.expectError(
        error.ShutdownRequested,
        ping.waitForIcmpReplyForTest(idle.read_fd, start + 3_000),
    );
    try std.testing.expectError(
        error.ShutdownRequested,
        ping.measureWithIcmpModeForTest(std.testing.allocator, "icmp", "127.0.0.1", "", .auto),
    );
    try std.testing.expect(compat.monotonicMilliTimestamp() - start < 2_000);
}

fn signalIcmpShutdownAfterDelay() void {
    compat.sleep(20 * std.time.ns_per_ms);
    compat.notifyShutdownFromSignal();
}

test "best latency selector keeps the lowest successful sample and ignores failures" {
    try std.testing.expectEqual(@as(i64, 42), ping.bestLatencyFromSamplesForTest(&.{ -1, 130, 42, 1001 }));
    try std.testing.expectEqual(@as(i64, 1001), ping.bestLatencyFromSamplesForTest(&.{ 1500, 1001, 2000 }));
    try std.testing.expectEqual(@as(i64, -1), ping.bestLatencyFromSamplesForTest(&.{ -1, -1, -1 }));
}

test "tcp latency selector rejects retransmission-like retry drops" {
    try std.testing.expectEqual(@as(i64, -1), ping.selectLatencyFromSamplesForTest("tcp", &.{ 1205, 115, 118 }));
    try std.testing.expectEqual(@as(i64, 450), ping.selectLatencyFromSamplesForTest("tcp", &.{ 1205, 450, -1 }));
    try std.testing.expectEqual(@as(i64, 115), ping.selectLatencyFromSamplesForTest("http", &.{ 1205, 115, 118 }));
}

test "Windows IPv4 ICMP reply parser returns kernel RTT and rejects failures" {
    // The Windows IPv4 reply layout starts with address, status, then RTT.
    const endian = builtin.target.cpu.arch.endian();
    var reply = [_]u8{0} ** 40;
    try std.testing.expectEqual(@as(i64, 0), try ping.parseWindowsIcmp4ReplyForTest(1, &reply));
    std.mem.writeInt(u32, reply[8..12], 37, endian);
    try std.testing.expectEqual(@as(i64, 37), try ping.parseWindowsIcmp4ReplyForTest(2, &reply));
    try std.testing.expectError(error.IcmpEchoFailed, ping.parseWindowsIcmp4ReplyForTest(0, &reply));
    try std.testing.expectError(error.IcmpEchoFailed, ping.parseWindowsIcmp4ReplyForTest(1, &.{}));
    std.mem.writeInt(u32, reply[4..8], 11003, endian); // IP_DEST_HOST_UNREACHABLE
    try std.testing.expectError(error.IcmpEchoFailed, ping.parseWindowsIcmp4ReplyForTest(1, &reply));
}

test "Windows IPv6 ICMP reply parser returns kernel RTT and rejects failures" {
    // The Windows IPv6 reply layout pads the address to 28 bytes before status.
    const endian = builtin.target.cpu.arch.endian();
    var reply = [_]u8{0} ** 36;
    try std.testing.expectEqual(@as(i64, 0), try ping.parseWindowsIcmp6ReplyForTest(1, &reply));
    std.mem.writeInt(u32, reply[32..36], 59, endian);
    try std.testing.expectEqual(@as(i64, 59), try ping.parseWindowsIcmp6ReplyForTest(2, &reply));
    try std.testing.expectError(error.IcmpEchoFailed, ping.parseWindowsIcmp6ReplyForTest(0, &reply));
    try std.testing.expectError(error.IcmpEchoFailed, ping.parseWindowsIcmp6ReplyForTest(1, &.{}));
    std.mem.writeInt(u32, reply[28..32], 11003, endian); // IP_DEST_HOST_UNREACHABLE
    try std.testing.expectError(error.IcmpEchoFailed, ping.parseWindowsIcmp6ReplyForTest(1, &reply));
}

test "Windows IPv6 ICMP reply buffer includes room for an error and IO_STATUS_BLOCK" {
    const expected: usize = 36 + 13 + 8 + 2 * @sizeOf(usize);
    try std.testing.expectEqual(expected, ping.windowsIcmp6ReplyBufferSizeForTest(13));
}

test "Windows native ICMP probes IPv4 loopback" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const latency = ping.measure(std.testing.allocator, "icmp", "127.0.0.1", "");
    try std.testing.expect(latency >= 0);
}

test "Windows native ICMP probes IPv6 loopback" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    try std.testing.expect(ping.measure(std.testing.allocator, "icmp", "::1", "") >= 0);
}

test "ping rejects malformed TCP and HTTP targets" {
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(@as(i64, -1), ping.measure(allocator, "tcp", "localhost:65536", ""));
    try std.testing.expectEqual(@as(i64, -1), ping.measure(allocator, "http", "gopher://localhost", ""));
}

test "http ping target validation rejects header injection and non-http schemes" {
    try std.testing.expectError(error.InvalidUrl, ping.validateHttpPingTargetForTest(std.testing.allocator, "http://127.0.0.1:80/a HTTP/1.1\r\nX-Test: 1"));
    try std.testing.expectError(error.InvalidUrl, ping.validateHttpPingTargetForTest(std.testing.allocator, "127.0.0.1\r\nHost: evil"));
    try std.testing.expectError(error.InvalidUrl, ping.validateHttpPingTargetForTest(std.testing.allocator, "file:///etc/passwd"));
    try std.testing.expectError(error.InvalidUrl, ping.validateHttpPingTargetForTest(std.testing.allocator, "gopher://127.0.0.1:6379/_INFO"));
    try ping.validateHttpPingTargetForTest(std.testing.allocator, "https://example.com:8443/health?ok=1");
    try ping.validateHttpPingTargetForTest(std.testing.allocator, "example.com/status");
}

test "HTTP ping target accepts an encoded query without a path" {
    try ping.validateHttpPingTargetForTest(std.testing.allocator, "https://[2001:db8::1]?key=a%2Fb");
}

test "TCP socket accepts receive and send timeout options" {
    if (builtin.os.tag != .windows and builtin.os.tag != .linux) return error.SkipZigTest;
    try net.socketTimeoutSmoke(100);
}

test "shutdown wakeup interrupts socket reads and prevents new connections" {
    try std.testing.expect(!compat.isShutdownRequested());
    try std.testing.expectEqual(null, compat.shutdownReadFd());
    try compat.initShutdownSignal();
    defer compat.resetShutdownSignalForTest();
    net.setShutdownWakeup(compat.shutdownReadFd(), compat.isShutdownRequested);
    defer net.setShutdownWakeup(null, null);

    const addr = net.initIp4(.{ 127, 0, 0, 1 }, 0);
    if (builtin.os.tag == .windows) {
        try std.testing.expectEqual(null, compat.shutdownReadFd());
        compat.notifyShutdownFromSignal();
        try std.testing.expectError(error.ShutdownRequested, net.connectWithTimeout(addr, 30_000));
        return;
    }

    const io = std.testing.io;
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);
    const client = try net.connectWithTimeout(listener.socket.address, 30_000);
    defer net.close(client);
    const peer = try listener.accept(io);
    defer peer.close(io);
    const fd = client.socket.handle;
    const flags = std.c.fcntl(fd, std.posix.F.GETFL);
    if (flags < 0) return std.posix.unexpectedErrno(std.posix.errno(flags));
    const socket_flags: std.posix.O = @bitCast(flags);
    try std.testing.expect(socket_flags.NONBLOCK);
    try std.testing.expectError(error.Timeout, net.waitSocketReadyOrShutdown(fd, std.posix.POLL.IN, 0));

    var timeout_ms: u64 = 1;
    var buffer: [1]u8 = undefined;
    var input = net.readerWithTimeout(client, &buffer, &timeout_ms);
    try std.testing.expectError(error.ReadFailed, input.interface.takeByte());
    try std.testing.expectEqual(error.Timeout, input.err.?);

    timeout_ms = 30_000;
    var output = net.writer(peer, &.{});
    try output.interface.writeAll("ab");
    try std.testing.expectEqual(@as(u8, 'a'), try input.interface.takeByte());

    const start = compat.monotonicMilliTimestamp();
    compat.notifyShutdownFromSignal();
    try std.testing.expect(compat.isShutdownRequested());
    try std.testing.expectError(error.ShutdownRequested, net.waitSocketReadyOrShutdown(fd, std.posix.POLL.IN, timeout_ms));
    try std.testing.expectError(error.ReadFailed, input.interface.takeByte());
    try std.testing.expectEqual(error.Canceled, input.err.?);
    try std.testing.expectError(error.ShutdownRequested, net.connectWithTimeout(listener.socket.address, timeout_ms));
    try std.testing.expect(compat.monotonicMilliTimestamp() - start < 2_000);
}

test "Windows TCP connect wait times out without network traffic" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const start = std.Io.Timestamp.now(io, .awake);
    try std.testing.expectError(error.Timeout, net.waitForConnectTimeoutForTest(20));
    const elapsed = start.durationTo(.now(io, .awake)).toMilliseconds();
    try std.testing.expect(elapsed >= 10);
    try std.testing.expect(elapsed < 1000);
}

test "Windows TCP read times out while its loopback peer holds the connection open" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const addr = net.initIp4(.{ 127, 0, 0, 1 }, 0);
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);

    const client = try net.connectWithTimeout(listener.socket.address, 100);
    defer net.close(client);
    const peer = try listener.accept(io);
    var hold = io.concurrent(holdPeer, .{ io, peer }) catch |err| {
        peer.close(io);
        return err;
    };
    defer hold.cancel(io) catch |err| switch (err) {
        error.Canceled => {},
    };

    var buffer: [64]u8 = undefined;
    var input = net.reader(client, &buffer);
    try std.testing.expectError(error.ReadFailed, input.interface.takeByte());
    try std.testing.expectEqual(error.Timeout, input.err.?);
}

fn holdPeer(io: std.Io, peer: std.Io.net.Stream) std.Io.Cancelable!void {
    defer peer.close(io);
    try io.sleep(.fromSeconds(3), .awake);
}

test "HTTP ping returns after the status line while loopback responses stay open" {
    try expectHttpPingResponse(&.{"HTTP/1.1 200 OK\r\n\r\n"});
}

test "HTTP ping accepts a long reason phrase" {
    const reason = "A" ** 96;
    try expectHttpPingResponse(&.{"HTTP/1.1 200 " ++ reason ++ "\r\n"});
}

test "HTTP ping accepts a status line fragmented across TCP writes" {
    try expectHttpPingResponse(&.{ "HT", "TP/1.", "1 2", "00 OK\r", "\n" });
}

fn expectHttpPingResponse(chunks: []const []const u8) !void {
    const io = std.testing.io;
    const addr = net.initIp4(.{ 127, 0, 0, 1 }, 0);
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);

    var served: std.Io.Event = .unset;
    var server = try io.concurrent(replyAndHold, .{ io, &listener, &served, chunks });
    defer server.cancel(io) catch |err| {
        if (err != error.Canceled) std.debug.print("HTTP test peer: {t}\n", .{err});
    };
    var buffer: [64]u8 = undefined;
    const target = try std.fmt.bufPrint(&buffer, "http://127.0.0.1:{d}", .{
        listener.socket.address.getPort(),
    });
    try std.testing.expect(ping.measure(std.testing.allocator, "http", target, "") >= 0);
    try served.waitTimeout(io, .{ .duration = .{
        .raw = .fromSeconds(3),
        .clock = .awake,
    } });
}

fn replyAndHold(
    io: std.Io,
    listener: *std.Io.net.Server,
    served: *std.Io.Event,
    chunks: []const []const u8,
) !void {
    var peers: [3]std.Io.net.Stream = undefined;
    var accepted: usize = 0;
    defer for (peers[0..accepted]) |peer| peer.close(io);
    for (&peers) |*peer| {
        peer.* = try listener.accept(io);
        accepted += 1;
        var buffer: [64]u8 = undefined;
        var output = peer.writer(io, &buffer);
        for (chunks, 0..) |chunk, index| {
            if (index != 0) try io.sleep(.fromMilliseconds(10), .awake);
            try output.interface.writeAll(chunk);
            try output.interface.flush();
        }
    }
    served.set(io);
    var done: std.Io.Event = .unset;
    try done.wait(io);
}
