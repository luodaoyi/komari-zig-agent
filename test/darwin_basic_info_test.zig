const std = @import("std");
const darwin = @import("platform_darwin");

const allocator = std.testing.allocator;

test "Darwin connection collection preserves UDP when TCP fails without caching" {
    var cache: darwin.ConnectionCache = .{};
    const info = try darwin.collectConnectionsForTest(&cache, allocator, tcpFailed, countUdp);
    try std.testing.expectEqual(@as(u64, 0), info.tcp);
    try std.testing.expectEqual(@as(u64, 7), info.udp);
    try std.testing.expect(cache.entry == null);
}

test "Darwin connection collection preserves TCP when UDP fails without caching" {
    var cache: darwin.ConnectionCache = .{};
    const info = try darwin.collectConnectionsForTest(&cache, allocator, countTcp, udpFailed);
    try std.testing.expectEqual(@as(u64, 11), info.tcp);
    try std.testing.expectEqual(@as(u64, 0), info.udp);
    try std.testing.expect(cache.entry == null);
}

test "Darwin connection collection preserves both successful counts" {
    var cache: darwin.ConnectionCache = .{};
    const info = try darwin.collectConnectionsForTest(&cache, allocator, countTcp, countUdp);
    try std.testing.expectEqual(@as(u64, 11), info.tcp);
    try std.testing.expectEqual(@as(u64, 7), info.udp);
    try std.testing.expectEqual(info, cache.entry.?.value);
}

test "Darwin connection collection returns the first error when both counters fail" {
    var cache: darwin.ConnectionCache = .{};
    try std.testing.expectError(
        error.SysctlFailed,
        darwin.collectConnectionsForTest(&cache, allocator, tcpFailed, udpFailed),
    );
}

test "Darwin connection collection propagates TCP allocation failure immediately" {
    var cache: darwin.ConnectionCache = .{};
    try std.testing.expectError(
        error.OutOfMemory,
        darwin.collectConnectionsForTest(&cache, allocator, outOfMemory, unexpectedCounter),
    );
}

test "Darwin connection collection propagates UDP allocation failure" {
    var cache: darwin.ConnectionCache = .{};
    try std.testing.expectError(
        error.OutOfMemory,
        darwin.collectConnectionsForTest(&cache, allocator, countTcp, outOfMemory),
    );
    try std.testing.expectError(
        error.OutOfMemory,
        darwin.collectConnectionsForTest(&cache, allocator, tcpFailed, outOfMemory),
    );
}

fn countTcp(_: std.mem.Allocator) anyerror!u64 {
    return 11;
}

fn countUdp(_: std.mem.Allocator) anyerror!u64 {
    return 7;
}

fn tcpFailed(_: std.mem.Allocator) anyerror!u64 {
    return error.SysctlFailed;
}

fn udpFailed(_: std.mem.Allocator) anyerror!u64 {
    return error.InvalidPcbList;
}

fn outOfMemory(_: std.mem.Allocator) anyerror!u64 {
    return error.OutOfMemory;
}

fn unexpectedCounter(_: std.mem.Allocator) anyerror!u64 {
    unreachable;
}
