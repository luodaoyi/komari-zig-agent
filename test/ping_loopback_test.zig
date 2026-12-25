//! Loopback probe behavior and ICMPv6 traffic class.
const std = @import("std");
const builtin = @import("builtin");
const ping = @import("protocol_ping");
const compat = @import("compat");
const net = @import("net");
const t = std.testing;
const io = t.io;
const alloc = t.allocator;

test "traffic class in IPv6 headers and tcpdump -x and -xx" {
    for ([_]u8{ 0, 3, 40 }, [_]u6{ 0, 0, 10 }, [_]u2{ 0, 3, 0 }) |tc, dscp, ecn| {
        const expected = ping.TrafficClass{ .dscp = dscp, .ecn = ecn };
        try t.expectEqual(expected, ping.decodeTrafficClass(tc));
        var packet = [_]u8{0} ** 60;
        packet[20] = 0x60 | (tc >> 4);
        packet[21] = (tc << 4) | 0xf;
        try t.expectEqual(expected, try ping.parseIpv6HeaderTrafficClass(packet[20..]));
        for ([_]usize{ 0, 14, 16, 20 }) |link| {
            const frame = packet[20 - link ..];
            @memset(frame[0..link], 0);
            if (link != 0) {
                const pos = if (link == 20) 0 else link - 2;
                @memcpy(frame[pos..][0..2], "\x86\xdd");
            }
            var buf: [512]u8 = undefined;
            var w = std.Io.Writer.fixed(&buf);
            try w.writeAll("IP6 ::1 > ::1");
            for (0..frame.len / 2) |i| {
                if (i % 8 == 0) try w.print("\n\t0x{x:0>4}: ", .{i * 2});
                try w.print(" {x:0>4}", .{std.mem.readInt(u16, frame[2 * i ..][0..2], .big)});
            }
            try t.expectEqual(expected, try ping.parseTcpdumpIpv6TrafficClass(w.buffered()));
        }
    }
    var invalid = [_]u8{0} ** 40;
    try t.expectError(error.InvalidIpv6Packet, ping.parseIpv6HeaderTrafficClass(&invalid));
    invalid[0] = 0x60;
    try t.expectError(error.InvalidIpv6Packet, ping.parseIpv6HeaderTrafficClass(invalid[0..39]));
    try t.expectError(error.InvalidIpv6Packet, ping.parseTcpdumpIpv6TrafficClass("0x0000: 6000"));
}

fn unavailable(err: anyerror) anyerror {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied, error.AddressFamilyNotSupported, error.ProtocolNotSupported => error.SkipZigTest,
        else => err,
    };
}

test "default ICMPv6 socket DSCP" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const tc = ping.probeDefaultIcmp6SocketTrafficClass(.auto) catch |err| return unavailable(err);
    try t.expectEqual(0, tc.dscp);
}

fn listen(v6: bool) !std.Io.net.Server {
    const addr = try net.parseIp(if (v6) "::1" else "127.0.0.1", 0);
    return addr.listen(io, .{}) catch |err| if (v6) return error.SkipZigTest else return err;
}

fn echo(addr: net.Address) !void {
    _ = ping.icmpPingAddressNs(addr, .auto, compat.monotonicMilliTimestamp() + 1500) catch |err| {
        if (@as(anyerror, err) == error.AccessDenied) return error.SkipZigTest;
        return err;
    };
}

fn sendEchoes(addr: net.Address) !void {
    for (0..10) |_| {
        try io.sleep(.fromMilliseconds(150), .awake);
        try echo(addr);
    }
}

test "Linux lo ICMPv6 echo request DSCP on wire" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var server = try listen(true);
    defer server.deinit(io);
    const addr = try net.parseIp("::1", 0);
    try echo(addr);
    var sender = try io.concurrent(sendEchoes, .{addr});
    defer sender.cancel(io) catch {};
    const result = std.process.run(alloc, io, .{
        .argv = &.{ "tcpdump", "-i", "lo", "-nn", "-vv", "-x", "-U", "-c", "1", "icmp6 and ip6[40] == 128 and dst host ::1" },
        .timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
    }) catch |err| switch (err) {
        error.FileNotFound, error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) {
        for ([_][]const u8{ "permission", "Permission", "Operation not permitted" }) |reason|
            if (std.mem.indexOf(u8, result.stderr, reason) != null) return error.SkipZigTest;
        return error.CaptureFailed;
    }
    try t.expectEqual(0, (try ping.parseTcpdumpIpv6TrafficClass(result.stdout)).dscp);
}

test "TCP and HTTP literal targets" {
    for ([_][]const u8{ "[::1]:443", "[::1]", "::1", "host", "host:443" },
        [_][]const u8{ "::1", "::1", "::1", "host", "host" },
        [_][]const u8{ "443", "80", "80", "80", "443" }) |input, host, port| {
        const parsed = try ping.parseTcpTarget(input);
        try t.expectEqualStrings(host, parsed.host);
        try t.expectEqualStrings(port, parsed.port);
    }
    for ([_][]const u8{ "[::1", "[::1]:", "[]:80" }) |input|
        try t.expectError(error.InvalidTarget, ping.parseTcpTarget(input));
    for ([_][]const u8{ "::1", "[::1]:81/ok", "127.0.0.1", "https://[::1]" },
        [_][]const u8{ "http://[::1]", "http://[::1]:81/ok", "http://127.0.0.1", "https://[::1]" }) |input, expected| {
        const url = try ping.normalizeHttpTarget(alloc, input);
        defer alloc.free(url);
        try t.expectEqualStrings(expected, url);
    }
}

const Observation = struct {
    v6: bool = false,
    host: [128]u8 = undefined,
    len: usize = 0,
    done: std.Io.Event = .unset,

    fn serve(self: *Observation, server: *std.Io.net.Server, http: bool) !void {
        defer self.done.set(io);
        const peer = try server.accept(io);
        defer peer.close(io);
        self.v6 = net.isIpv6(peer.socket.address);
        if (!http) return;
        var buf: [2048]u8 = undefined;
        var reader = peer.reader(io, &buf);
        while (true) {
            const line = try reader.interface.takeDelimiterInclusive('\n');
            if (line.len <= 2) break;
            if (std.mem.startsWith(u8, line, "Host: ")) {
                const host = std.mem.trimEnd(u8, line[6..], "\r\n");
                if (host.len > self.host.len) return error.HostTooLong;
                self.len = host.len;
                @memcpy(self.host[0..self.len], host);
            }
        }
        var writer = peer.writer(io, &buf);
        try writer.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
        try writer.interface.flush();
    }
};

fn loopback(v6: bool, http: bool) !void {
    var server = try listen(v6);
    const addr = server.socket.address;
    var buf: [128]u8 = undefined;
    const authority = try std.fmt.bufPrint(&buf, "{s}:{d}", .{ if (v6) "[::1]" else "127.0.0.1", addr.getPort() });
    const parsed = try ping.parseHttpPingTarget(alloc, authority);
    defer parsed.deinit(alloc);
    const budget = 2000;
    {
        defer server.deinit(io);
        var seen: Observation = .{};
        var worker = try io.concurrent(Observation.serve, .{ &seen, &server, http });
        defer worker.cancel(io) catch {};
        const ns = if (http) try ping.httpPingNs(alloc, &.{addr}, parsed, budget) else try ping.tcpPingNs(&.{addr}, budget);
        try t.expect(ns >= 0 and ns < budget * std.time.ns_per_ms);
        try seen.done.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(3), .clock = .awake } });
        try worker.await(io);
        try t.expectEqual(v6, seen.v6);
        if (http) try t.expectEqualStrings(authority, seen.host[0..seen.len]);
    }
    const start = compat.monotonicMilliTimestamp();
    const result = if (http) ping.httpPingNs(alloc, &.{addr}, parsed, budget) else ping.tcpPingNs(&.{addr}, budget);
    if (result) |_| return error.ClosedPortSucceeded else |err| try t.expect(err != error.ShutdownRequested);
    try t.expect(compat.monotonicMilliTimestamp() - start < budget + 250);
}

test "IPv4 TCP and HTTP loopback" {
    try loopback(false, false);
    try loopback(false, true);
}
test "IPv6 TCP and HTTP loopback" {
    try loopback(true, false);
    try loopback(true, true);
}
test "native ICMP loopback" {
    try echo(try net.parseIp("127.0.0.1", 0));
    for ([_][]const u8{ "127.0.0.1", "127.0.0.1:80" }) |target|
        try t.expect(ping.measure(alloc, "icmp", target, "") >= 0);
}
test "native ICMPv6 loopback" {
    var server = try listen(true);
    defer server.deinit(io);
    try echo(try net.parseIp("::1", 0));
    for ([_][]const u8{ "::1", "[::1]", "[::1]:80" }) |target|
        try t.expect(ping.measure(alloc, "icmp6", target, "") >= 0);
}

const Sends = struct {
    v4: usize = 0,
    v6: usize = 0,

    fn count(addr: net.Address, self: *Sends, _: i64) !i64 {
        if (net.isIpv6(addr)) self.v6 += 1 else self.v4 += 1;
        return 1;
    }
};

test "icmp6 filters IPv4 before sending and serializes loss" {
    const v4 = try net.parseIp("127.0.0.1", 0);
    const v6 = try net.parseIp("::1", 0);
    var mixed = [_]net.Address{ v4, v6 };
    for ([_][]net.Address{ mixed[0..1], &mixed, mixed[1..] }, 0..) |input, i| {
        var sends: Sends = .{};
        const filtered = ping.filterAddrsForProbeKind(input, .icmp6);
        const value = try ping.icmpPingAddressesForTest(filtered, compat.monotonicMilliTimestamp() + 1000, &sends, Sends.count);
        try t.expectEqual(@as(i64, if (i == 0) -1 else 1), value);
        try t.expectEqual(0, sends.v4);
        try t.expectEqual(@as(usize, @intFromBool(i != 0)), sends.v6);
    }
    const value = ping.measure(alloc, "icmp6", "127.0.0.1", "");
    try t.expectEqual(-1, value);
    const json = try ping.allocPingResultJson(alloc, 1, "icmp6", value, "now");
    defer alloc.free(json);
    const parsed = try std.json.parseFromSlice(struct { value: i64 }, alloc, json, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try t.expectEqual(-1, parsed.value.value);
}
