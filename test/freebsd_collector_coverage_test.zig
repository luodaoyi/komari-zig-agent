//! Deterministic FreeBSD and shared BSD collector coverage tests.
const std = @import("std");
const freebsd = @import("platform_freebsd");
const compat = @import("compat");
const zfs = @import("zfs");

const a = std.testing.allocator;
const DiskInfo = @typeInfo(@FieldType(freebsd.ZfsDiskCache, "value")).optional.child;

const BsdDisk = struct {
    var calls: usize = 0;

    fn df(gpa: std.mem.Allocator) ![]u8 {
        return gpa.dupe(u8, "Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/ada0p2 100 30 70 30% /\n/dev/da0p1 50 20 30 40% /data\ndevfs 999 999 0 100% /dev\ntmpfs 888 888 0 100% /tmp\n/dev/bad nonsense invalid 0 0% /bad\n");
    }

    fn mount(_: std.mem.Allocator, path: []const u8) !DiskInfo {
        calls += 1;
        try std.testing.expectEqualStrings("/data", path);
        return .{ .total = 50, .used = 20 };
    }
};

test "FreeBSD df filters pseudo devices and malformed counts and deduplicates explicit mounts" {
    const zfs_env: zfs.ZfsEnv = .{ .search_dirs = &.{} };
    const env: freebsd.FreebsdDiskEnv = .{ .df_fn = BsdDisk.df, .mount_usage_fn = BsdDisk.mount, .zfs_env = zfs_env };
    const usage = try freebsd.diskInfoWithZfsEnv(a, .{}, env);
    try std.testing.expectEqual(@as(u64, 150 * 1024), usage.total);
    try std.testing.expectEqual(@as(u64, 50 * 1024), usage.used);
    BsdDisk.calls = 0;
    const selected = try freebsd.diskInfoWithZfsEnv(a, .{ .include_mountpoints = " /data ; /data;;" }, env);
    try std.testing.expectEqual(@as(u64, 50), selected.total);
    try std.testing.expectEqual(@as(u64, 20), selected.used);
    try std.testing.expectEqual(@as(usize, 1), BsdDisk.calls);
}

test "FreeBSD connection collector returns fresh cached TCP and UDP without probing" {
    const Counter = struct {
        fn fail(_: std.mem.Allocator, _: []const u8) !u64 {
            return error.UnexpectedProbe;
        }
    };
    var cache: freebsd.ConnectionCache = .{};
    cache.entry = .{ .value = .{ .tcp = 17, .udp = 23 }, .collected_ms = compat.monotonicMilliTimestamp() };
    const result = try freebsd.collectConnectionsWith(&cache, a, Counter.fail);
    try std.testing.expectEqual(@as(u64, 17), result.tcp);
    try std.testing.expectEqual(@as(u64, 23), result.udp);
}

const netstat = "Name Mtu Network Address\nem0 1500 link a\nem0* 1500 inet b\nem1 1500 link c\nlo0 16384 link d\n";

fn checkInterfaces(gpa: std.mem.Allocator) !void {
    const names = try freebsd.parseNetstatInterfaceNamesForTest(gpa, netstat, "", "");
    defer {
        for (names) |name| gpa.free(name);
        gpa.free(names);
    }
    try std.testing.expectEqual(@as(usize, 2), names.len);
    try std.testing.expectEqualStrings("em0", names[0]);
    try std.testing.expectEqualStrings("em1", names[1]);
}

test "FreeBSD netstat interface names deduplicate stars filter and clean up every allocation failure" {
    try checkInterfaces(a);
    try std.testing.checkAllAllocationFailures(a, checkInterfaces, .{});
    const names = try freebsd.parseNetstatInterfaceNamesForTest(a, netstat, "em0", "");
    defer {
        for (names) |name| a.free(name);
        a.free(names);
    }
    try std.testing.expectEqual(@as(usize, 1), names.len);
    try std.testing.expectEqualStrings("em0", names[0]);
    const excluded = try freebsd.parseNetstatInterfaceNamesForTest(a, netstat, "", "em0");
    defer {
        for (excluded) |name| a.free(name);
        a.free(excluded);
    }
    try std.testing.expectEqual(@as(usize, 1), excluded.len);
    try std.testing.expectEqualStrings("em1", excluded[0]);
}
