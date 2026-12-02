const std = @import("std");
const darwin = @import("platform_darwin");

const allocator = std.testing.allocator;

test "Darwin connection collection preserves UDP when TCP fails" {
    const info = try darwin.collectConnectionsForTest(allocator, tcpFailed, countUdp);
    try std.testing.expectEqual(@as(u64, 0), info.tcp);
    try std.testing.expectEqual(@as(u64, 7), info.udp);
}

test "Darwin connection collection preserves TCP when UDP fails" {
    const info = try darwin.collectConnectionsForTest(allocator, countTcp, udpFailed);
    try std.testing.expectEqual(@as(u64, 11), info.tcp);
    try std.testing.expectEqual(@as(u64, 0), info.udp);
}

test "Darwin connection collection preserves both successful counts" {
    const info = try darwin.collectConnectionsForTest(allocator, countTcp, countUdp);
    try std.testing.expectEqual(@as(u64, 11), info.tcp);
    try std.testing.expectEqual(@as(u64, 7), info.udp);
}

test "Darwin connection collection returns the first error when both counters fail" {
    try std.testing.expectError(
        error.SysctlFailed,
        darwin.collectConnectionsForTest(allocator, tcpFailed, udpFailed),
    );
}

test "Darwin connection collection propagates TCP allocation failure immediately" {
    try std.testing.expectError(
        error.OutOfMemory,
        darwin.collectConnectionsForTest(allocator, outOfMemory, unexpectedCounter),
    );
}

test "Darwin connection collection propagates UDP allocation failure" {
    try std.testing.expectError(
        error.OutOfMemory,
        darwin.collectConnectionsForTest(allocator, countTcp, outOfMemory),
    );
    try std.testing.expectError(
        error.OutOfMemory,
        darwin.collectConnectionsForTest(allocator, tcpFailed, outOfMemory),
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
