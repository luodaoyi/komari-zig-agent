//! SmokePing scheduling, sampling, cancellation and ingest tests.
const std = @import("std");
const net = @import("net");
const smokeping = @import("protocol/smokeping.zig");
const ping = @import("protocol/ping.zig");
const ping_burst = @import("protocol/ping_burst.zig");
const http_url = @import("protocol/http/url.zig");

test "alignedBucketTs snaps timestamps to step boundaries" {
    try std.testing.expectEqual(@as(i64, 1700000100), smokeping.alignedBucketTs(1700000159, 60));
    try std.testing.expectEqual(@as(i64, 1700000100), smokeping.alignedBucketTs(1700000399, 300));
}

test "Schedule extracts smokeping targets and defaults" {
    const raw =
        \\{"ok":true,"node_uuid":"n1","targets":[{"id":"sp_1","host":"2406:da18::1","probe_type":"icmp6","port":0,"step_sec":60,"pings":20,"ping_interval_ms":100,"timeout_ms":2000}]}
    ;
    var schedule = try smokeping.Schedule.parse(std.testing.allocator, raw);
    defer schedule.deinit();
    const targets = schedule.entries.values();
    try std.testing.expectEqual(@as(usize, 1), targets.len);
    try std.testing.expectEqualStrings("sp_1", targets[0].target.id);
    try std.testing.expectEqualStrings("icmp6", targets[0].target.probe_type);
    try std.testing.expectEqual(@as(u32, 20), targets[0].target.pings);
}

test "allocIngestJson serializes sub-ms rtts and loss" {
    const rtts = [_]f64{ 66.21, 66.35, 67.00 };
    const payload = try smokeping.allocIngestJson(std.testing.allocator, "sp_1", 1700000100, .{
        .pings = 20,
        .loss = 17,
        .rtts = @constCast(&rtts),
    });
    defer std.testing.allocator.free(payload);
    try std.testing.expectEqualStrings(
        "{\"target_id\":\"sp_1\",\"ts\":1700000100,\"pings\":20,\"loss\":17,\"rtts\":[66.21,66.35,67.00]}",
        payload,
    );
}

test "smokeping plugin urls match plugin routes" {
    const t_url = try http_url.smokepingTargetsUrl(std.testing.allocator, "https://nz2.011f.com/", "tok123");
    defer std.testing.allocator.free(t_url);
    try std.testing.expectEqualStrings("https://nz2.011f.com/api/plugin/smokeping/targets?token=tok123", t_url);

    const i_url = try http_url.smokepingIngestUrl(std.testing.allocator, "https://nz2.011f.com", "tok123");
    defer std.testing.allocator.free(i_url);
    try std.testing.expectEqualStrings("https://nz2.011f.com/api/plugin/smokeping/ingest?token=tok123", i_url);
}

test "normalizePingType supports icmp6" {
    try std.testing.expectEqualStrings("icmp6", ping.normalizePingTypeForTest("icmp6").?);
    try std.testing.expectEqualStrings("icmp6", ping.normalizePingTypeForTest("icmpv6").?);
}

test "measureBurstMs counts invalid tcp port as full loss" {
    const res = try ping_burst.measureBurstMs(std.testing.allocator, "tcp", "127.0.0.1:notaport", 0, 2, 0, 500, "", null);
    defer res.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 2), res.pings);
    try std.testing.expectEqual(@as(u32, 2), res.loss);
    try std.testing.expectEqual(@as(usize, 0), res.rtts.len);
}

fn serveInvalidHttpReplies(io: std.Io, listener: *std.Io.net.Server, served: *std.Io.Event) !void {
    var peers: [2]std.Io.net.Stream = undefined;
    var accepted: usize = 0;
    defer for (peers[0..accepted]) |peer| peer.close(io);
    for (&peers) |*peer| {
        peer.* = try listener.accept(io);
        accepted += 1;
        var buffer: [64]u8 = undefined;
        var output = peer.writer(io, &buffer);
        try output.interface.writeAll("NOT_HTTP_STATUS\r\n\r\n");
        try output.interface.flush();
    }
    served.set(io);
    var done: std.Io.Event = .unset;
    try done.wait(io);
}

test "measureBurstMs treats invalid HTTP status line (-1 sentinel) as loss" {
    const io = std.testing.io;
    const addr = net.initIp4(.{ 127, 0, 0, 1 }, 0);
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);

    var served: std.Io.Event = .unset;
    var server = try io.concurrent(serveInvalidHttpReplies, .{ io, &listener, &served });
    defer server.cancel(io) catch {};

    const port = listener.socket.address.getPort();
    const res = try ping_burst.measureBurstMs(std.testing.allocator, "http", "127.0.0.1", port, 2, 0, 1000, "", null);
    defer res.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 2), res.pings);
    try std.testing.expectEqual(@as(u32, 2), res.loss);
    try std.testing.expectEqual(@as(usize, 0), res.rtts.len);

    try served.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(3), .clock = .awake } });
}

test "measure and filterAddrsForProbeKind enforce ipv6-only for icmp6" {
    const v4 = try net.parseIp("127.0.0.1", 0);
    const v6 = try net.parseIp("::1", 0);
    var both = [_]net.Address{ v4, v6 };
    var only_v4 = [_]net.Address{v4};
    const ordinary = ping.filterAddrsForProbeKind(&both, .icmp);
    try std.testing.expectEqual(@as(usize, 2), ordinary.len);
    try std.testing.expect(net.isIpv6(ordinary[1]));
    const filtered = ping.filterAddrsForProbeKind(&both, .icmp6);
    try std.testing.expectEqual(@as(usize, 1), filtered.len);
    try std.testing.expect(net.isIpv6(filtered[0]));
    try std.testing.expectEqual(@as(usize, 0), ping.filterAddrsForProbeKind(&only_v4, .icmp6).len);
    try std.testing.expectEqual(@as(i64, -1), ping.measure(std.testing.allocator, "icmp6", "127.0.0.1", ""));
}

const two_targets =
    \\{"ok":true,"targets":[{"id":"slow","host":"a"},{"id":"fast","host":"b"}]}
;

test "a busy target stays exclusive across buckets and refresh drops revoked targets" {
    var schedule = try smokeping.Schedule.parse(std.testing.allocator, two_targets);
    defer schedule.deinit();
    var slots = [_]smokeping.Slot{ .{}, .{} };
    const slow = schedule.nextDue(60, &slots).?;
    slots[0].target = slow.target;
    slow.last_bucket = 60;
    const fast = schedule.nextDue(60, &slots).?;
    try std.testing.expectEqualStrings("fast", fast.target.id);
    fast.last_bucket = 60;
    try std.testing.expect(schedule.nextDue(119, &slots) == null);
    try std.testing.expectEqualStrings("fast", schedule.nextDue(120, &slots).?.target.id);
    var updated = try smokeping.Schedule.parse(std.testing.allocator,
        \\{"ok":true,"targets":[{"id":"fast","host":"b"}]}
    );
    defer updated.deinit();
    updated.inherit(&schedule);
    slots[0].reconcile(&updated);
    try std.testing.expect(slots[0].cancelled.load(.acquire));
    try std.testing.expect(updated.entries.get("slow") == null);
    try std.testing.expect(updated.nextDue(119, &slots) == null);
    try std.testing.expectEqualStrings("fast", updated.nextDue(120, &slots).?.target.id);
}

fn parseWithFailures(allocator: std.mem.Allocator) !void {
    var schedule = try smokeping.Schedule.parse(allocator, two_targets);
    defer schedule.deinit();
}

test "target snapshot releases partial allocations" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, parseWithFailures, .{});
}

test "refresh rejects invalid snapshots and skips unknown probes without losing valid defaults" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.SmokePingNotOk, smokeping.Schedule.parse(alloc,
        \\{"ok":false}
    ));
    var schedule = try smokeping.Schedule.parse(alloc,
        \\{"ok":true,"targets":[{"id":"bad","host":"a","probe_type":"tcpx"},{"id":"ok","host":"b"}]}
    );
    defer schedule.deinit();
    try std.testing.expectEqual(1, schedule.entries.count());
    const target = schedule.entries.get("ok").?.target;
    try std.testing.expectEqualStrings("icmp", target.probe_type);
    try std.testing.expectEqual(20, target.pings);
    try std.testing.expectEqual(100, target.ping_interval_ms);
    try std.testing.expectEqual(2000, target.timeout_ms);
}

test "exhausted TCP and HTTP address budgets never restart a connection timeout" {
    const addresses = [_]net.Address{ net.initIp4(.{ 127, 0, 0, 1 }, 1), net.initIp4(.{ 127, 0, 0, 1 }, 2) };
    try std.testing.expectError(error.Timeout, ping.tcpPingNs(&addresses, 0));
    const alloc = std.testing.allocator;
    const parsed = try ping.parseHttpPingTarget(alloc, "http://127.0.0.1");
    defer parsed.deinit(alloc);
    try std.testing.expectError(error.Timeout, ping.httpPingNs(alloc, &addresses, parsed, 0));
}

test "ingest requires affirmative acknowledgement of this exact ID" {
    const alloc = std.testing.allocator;
    try smokeping.validateIngest(alloc,
        \\{"ok":true,"client_uuid":"node","accepted":["other","a"]}
    , "a");
    for ([_][]const u8{
        \\{"ok":true,"accepted":[]}
        ,
        \\{"ok":true,"accepted":["aa"]}
        ,
        \\{"ok":false,"accepted":["a"]}
        ,
    }) |body| try std.testing.expectError(error.SmokePingRejected, smokeping.validateIngest(alloc, body, "a"));
}

test "sampling interval includes response time and saturates after timeout" {
    try std.testing.expectEqual(34, ping_burst.sampleDelayMs(100, 66));
    try std.testing.expectEqual(0, ping_burst.sampleDelayMs(100, 2000));
    try std.testing.expectEqual(100, ping_burst.sampleDelayMs(100, 0));
}

test "HTTP override determines the IPv6 Host header including default port elision" {
    const alloc = std.testing.allocator;
    const target = try ping.parseHttpPingTargetWithPort(alloc, "http://[::1]:81/path", 8080);
    defer target.deinit(alloc);
    try std.testing.expectEqual(8080, target.port);
    try std.testing.expectEqualStrings("[::1]:8080", target.host_header);
    const tls = try ping.parseHttpPingTargetWithPort(alloc, "https://example.com:8443/", 443);
    defer tls.deinit(alloc);
    try std.testing.expectEqualStrings("example.com", tls.host_header);
}

test "unknown and cancelled probes never fall back to a successful sample" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.InvalidProbeType, ping_burst.measureBurstMs(alloc, "tcpx", "127.0.0.1", 0, 1, 0, 500, "", null));
    const cancelled = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.ShutdownRequested, ping_burst.measureBurstMs(alloc, "tcp", "127.0.0.1", 0, 1, 0, 500, "", &cancelled));
}

const compat = @import("compat");
const test_io = std.testing.io;
const test_alloc = std.testing.allocator;

fn serveBurst(listener: *std.Io.net.Server) !void {
    for (0..6) |i| {
        const peer = try listener.accept(test_io);
        defer peer.close(test_io);
        if (i < 4) continue;
        var buf: [1024]u8 = undefined;
        var input = peer.reader(test_io, &buf);
        while ((try input.interface.takeDelimiterInclusive('\n')).len > 2) {}
        var output = peer.writer(test_io, &buf);
        try output.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
        try output.interface.flush();
    }
}

fn expectBurst(kind: []const u8, target: []const u8, port: u16) !void {
    const result = try ping_burst.measureBurstMs(test_alloc, kind, target, port, 2, 0, 1500, "", null);
    defer result.deinit(test_alloc);
    try std.testing.expectEqual(0, result.loss);
    try std.testing.expectEqual(2, result.rtts.len);
    for (result.rtts) |ms| try std.testing.expect(ms >= 0 and ms <= 1500);
}

fn loopbackBurst(v6: bool) !void {
    const addr = try net.parseIp(if (v6) "::1" else "127.0.0.1", 0);
    var listener = addr.listen(test_io, .{}) catch |err| {
        if (v6) return error.SkipZigTest;
        return err;
    };
    defer listener.deinit(test_io);
    var worker = try test_io.concurrent(serveBurst, .{&listener});
    defer worker.cancel(test_io) catch {};
    const port = listener.socket.address.getPort();
    const host: []const u8 = if (v6) "[::1]" else "127.0.0.1";
    var buf: [128]u8 = undefined;
    try expectBurst("tcp", try std.fmt.bufPrint(&buf, "{s}:{d}", .{ host, port }), 0);
    try expectBurst("tcp", try std.fmt.bufPrint(&buf, "{s}:1", .{host}), port);
    try expectBurst("http", try std.fmt.bufPrint(&buf, "http://{s}:{d}/ok", .{ host, port }), 0);
    try worker.await(test_io);
}

test "IPv4 TCP and HTTP bursts" {
    try loopbackBurst(false);
}

test "IPv6 TCP and HTTP bursts" {
    try loopbackBurst(true);
}

test "icmp6 IPv4-only target reports full loss without RTTs" {
    const result = try ping_burst.measureBurstMs(test_alloc, "icmp6", "127.0.0.1", 0, 3, 0, 500, "", null);
    defer result.deinit(test_alloc);
    try std.testing.expectEqual(3, result.loss);
    const body = try smokeping.allocIngestJson(test_alloc, "local", 60, result);
    defer test_alloc.free(body);
    try std.testing.expectEqualStrings(
        \\{"target_id":"local","ts":60,"pings":3,"loss":3,"rtts":[]}
    , body);
}

const Cancellation = struct {
    cancelled: std.atomic.Value(bool) = .init(false),
    samples: usize = 0,

    fn observe(self: *Cancellation, listener: *std.Io.net.Server) !void {
        while (true) {
            const peer = try listener.accept(test_io);
            peer.close(test_io);
            self.samples += 1;
            if (self.samples == 1) {
                // Let the first connect finish and enter the five-second interval.
                try test_io.sleep(.fromMilliseconds(100), .awake);
                self.cancelled.store(true, .release);
                compat.notifyShutdownFromSignal();
            }
        }
    }
};

test "shutdown wakes a cancelled burst without another sample" {
    try compat.initShutdownSignal();
    defer compat.resetShutdownSignalForTest();
    const addr = try net.parseIp("127.0.0.1", 0);
    var listener = try addr.listen(test_io, .{});
    defer listener.deinit(test_io);
    var state: Cancellation = .{};
    var worker = try test_io.concurrent(Cancellation.observe, .{ &state, &listener });
    defer worker.cancel(test_io) catch {};
    const start = compat.monotonicMilliTimestamp();
    try std.testing.expectError(error.ShutdownRequested, ping_burst.measureBurstMs(
        test_alloc, "tcp", "127.0.0.1", listener.socket.address.getPort(), 2, 5000, 1000, "", &state.cancelled,
    ));
    try std.testing.expect(compat.monotonicMilliTimestamp() - start < 2500);
    worker.cancel(test_io) catch |err| if (err != error.Canceled) return err;
    try std.testing.expect(state.cancelled.load(.acquire));
    try std.testing.expectEqual(1, state.samples);
}
