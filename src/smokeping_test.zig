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

test "parseTargetsJson extracts smokeping targets and defaults" {
    const raw =
        \\{"ok":true,"node_uuid":"n1","targets":[{"id":"sp_1","host":"2406:da18::1","probe_type":"icmp6","port":0,"step_sec":60,"pings":20,"ping_interval_ms":100,"timeout_ms":2000}]}
    ;
    const targets = try smokeping.parseTargetsJson(std.testing.allocator, raw);
    defer smokeping.freeTargets(std.testing.allocator, targets);
    try std.testing.expectEqual(@as(usize, 1), targets.len);
    try std.testing.expectEqualStrings("sp_1", targets[0].id);
    try std.testing.expectEqualStrings("icmp6", targets[0].probe_type);
    try std.testing.expectEqual(@as(u32, 20), targets[0].pings);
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
    const res = try ping_burst.measureBurstMs(std.testing.allocator, "tcp", "127.0.0.1:notaport", 0, 2, 0, 500, "");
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
    const res = try ping_burst.measureBurstMs(std.testing.allocator, "http", "127.0.0.1", port, 2, 0, 1000, "");
    defer res.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 2), res.pings);
    try std.testing.expectEqual(@as(u32, 2), res.loss);
    try std.testing.expectEqual(@as(usize, 0), res.rtts.len);

    try served.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(3), .clock = .awake } });
}
