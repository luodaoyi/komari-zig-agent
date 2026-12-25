//! Zero-allocation Darwin helpers and injected connection-cache coverage.
const std = @import("std");
const darwin = @import("platform_darwin");
const disk = darwin.darwin_disk;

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
    const cached = try darwin.collectConnectionsForTest(&cache, allocator, unexpectedCounter, unexpectedCounter);
    try std.testing.expectEqual(info, cached);
    cache.entry.?.collected_ms -= 5_001;
    const refreshed = try darwin.collectConnectionsForTest(&cache, allocator, countUdp, countTcp);
    try std.testing.expectEqual(@as(u64, 7), refreshed.tcp);
    try std.testing.expectEqual(@as(u64, 11), refreshed.udp);
}

test "APFS canonical volume and snapshot devices use borrowed slices" {
    const plain = disk.parseApfsMountDevice("/dev/disk3s1").?;
    try std.testing.expectEqualStrings("disk3", plain.container_bsd);
    try std.testing.expectEqualStrings("/dev/disk3", plain.container_dev);
    try std.testing.expectEqualStrings("disk3s1", plain.volume_bsd);
    try std.testing.expect(plain.snapshot_bsd == null);
    const snapshot = disk.parseApfsMountDevice("/dev/disk12s34s56").?;
    try std.testing.expectEqualStrings("disk12s34s56", snapshot.snapshot_bsd.?);
    const named = disk.parseApfsMountDevice("com.apple.os.update-ABC@/dev/disk3s1s1").?;
    try std.testing.expectEqualStrings("disk3s1", named.volume_bsd);
    try std.testing.expectEqualStrings("disk3s1s1", named.snapshot_bsd.?);
    try std.testing.expect(disk.parseApfsMountDevice("named@/dev/disk3s2") != null);
    for ([_][]const u8{ "", "@/dev/disk3s1", "name@", "/dev/disk3", "/dev/disk3s", "/dev/disk3s1s", "/dev/disk3s1s1s1", "/dev/disk3s1foo", "disk3s1", "/dev/sda1", "/dev/disk", "/dev/disks1", "/dev/disk3x1", "/dev/disk3ss1", "/dev/disk3s1sfoo", "name@@/dev/disk3s1" }) |invalid| {
        try std.testing.expect(disk.parseApfsMountDevice(invalid) == null);
    }
}

test "fallback identities keep malformed APFS separate" {
    try std.testing.expectEqual(.apfs_container, disk.classifyFallbackKey("ApFs", "/dev/disk3s1", "/"));
    try std.testing.expectEqual(.unmerged, disk.classifyFallbackKey("apfs", "/dev/disk3", "/"));
    try std.testing.expectEqual(.partition, disk.classifyFallbackKey("hfs", "/dev/disk3s1", "/"));
    for ([_][]const u8{ "", "/dev/", "disk3s1", "/dev/disk 3", "/dev/disk\t3", "/dev/disk\n3", "/dev/disk\r3", "/dev/disk\x0b3", "/dev/disk\x0c3" }) |device| {
        try std.testing.expectEqual(.unmerged, disk.classifyFallbackKey("hfs", device, "/"));
    }
}

test "mount normalization preserves internal spaces" {
    const Case = struct { raw: []const u8, expected: []const u8 };
    for ([_]Case{ .{ .raw = "", .expected = "" }, .{ .raw = " \t\r\n\x0b\x0c", .expected = "" }, .{ .raw = "///", .expected = "/" }, .{ .raw = "/", .expected = "/" }, .{ .raw = "  /Volumes/Macintosh Data/// \n", .expected = "/Volumes/Macintosh Data" }, .{ .raw = "/data", .expected = "/data" } }) |c| {
        try std.testing.expectEqualStrings(c.expected, disk.normalizeMountpoint(c.raw));
    }
}

test "physical filtering exercises every virtual filesystem and device form" {
    for ([_][]const u8{ "", "/dev", "/dev/fd" }) |path| try std.testing.expect(!disk.isPhysicalMount(path, "apfs", "/dev/disk3s1", true));
    try std.testing.expect(!disk.isPhysicalMount("/", "apfs", "/dev/disk3s1", false));
    for ([_][]const u8{ "devfs", "autofs", "fdesc", "procfs", "tmpfs", "nfs", "smbfs", "afpfs", "cifs", "webdav", "ftp", "nullfs", "fuse", "fusefs", "osxfuse", "macfuse", "NFS" }) |fs| {
        try std.testing.expect(!disk.isPhysicalMount("/", fs, "/dev/disk3s1", true));
    }
    try std.testing.expect(disk.isPhysicalMount("/", "unknown", "root", true));
    try std.testing.expect(disk.isPhysicalMount("/data", "hfs", "/dev/disk2s1", true));
    try std.testing.expect(disk.isPhysicalMount("/data", "APFS", "snap@/dev/disk3s1", true));
    try std.testing.expect(!disk.isPhysicalMount("/data", "apfs", "snap@/dev/disk3", true));
    try std.testing.expect(!disk.isPhysicalMount("/data", "hfs", "snap@/dev/disk3s1", true));
    try std.testing.expect(!disk.isPhysicalMount("/data", "hfs", "/dev/", true));
    try std.testing.expect(!disk.isPhysicalMount("/data", "hfs", "/dev/disk 2", true));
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
