const builtin = @import("builtin");
const std = @import("std");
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

test "windows icmp ping can probe loopback" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const latency = ping.measure(std.testing.allocator, "icmp", "127.0.0.1", "");
    try std.testing.expect(latency >= 0);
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
