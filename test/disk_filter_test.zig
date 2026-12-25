//! Linux disk selection, quotas and pool capacity tests.
const std = @import("std");
const linux = @import("platform_linux");
const disk = linux.linux_disk;
const quota = linux.btrfs_quota;
const DiskInfo = @FieldType(disk.DiskCache, "value");
const zfs_tests = @import("zfs_test.zig");
pub const GiB: u64 = 1024 * 1024 * 1024;
pub const pool: DiskInfo = .{ .total = 2048 * GiB, .used = 900 * GiB };

/// Isolated mountinfo and sysfs fixture shared by the disk and basic-info suites.
pub const DiskFixture = struct {
    tmp: std.testing.TmpDir,
    root: []const u8,
    mountinfo_path: []const u8,
    sysfs_root: []const u8,

    pub fn init() !DiskFixture {
        var tmp: std.testing.TmpDir = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buf);
        const root = try std.testing.allocator.dupe(u8, buf[0..len]);
        errdefer std.testing.allocator.free(root);
        const mountinfo_path = try std.fs.path.join(std.testing.allocator, &.{ root, "mountinfo" });
        errdefer std.testing.allocator.free(mountinfo_path);
        const sysfs_root = try std.fs.path.join(std.testing.allocator, &.{ root, "sysfs" });
        errdefer std.testing.allocator.free(sysfs_root);
        try tmp.dir.createDirPath(std.testing.io, "sysfs");
        return .{ .tmp = tmp, .root = root, .mountinfo_path = mountinfo_path, .sysfs_root = sysfs_root };
    }

    pub fn deinit(self: *DiskFixture) void {
        self.tmp.cleanup();
        std.testing.allocator.free(self.root);
        std.testing.allocator.free(self.mountinfo_path);
        std.testing.allocator.free(self.sysfs_root);
    }

    pub fn env(self: *const DiskFixture) disk.DiskEnv {
        return .{ .mountinfo_path = self.mountinfo_path, .mounts_path = null, .btrfs_sysfs_root = self.sysfs_root, .statfs_fn = fixtureStatfs };
    }

    pub fn put(self: *DiskFixture, path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(path)) |parent| try self.tmp.dir.createDirPath(std.testing.io, parent);
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = data });
    }

    pub fn qgroup(self: *DiskFixture, fsid: []const u8, id: u64, flags: []const u8, referenced_limit: u64, referenced: u64, exclusive_limit: u64, exclusive: u64) !void {
        const names = [_][]const u8{ "limit_flags", "max_referenced", "referenced", "max_exclusive", "exclusive" };
        const values = [_]u64{ 0, referenced_limit, referenced, exclusive_limit, exclusive };
        for (names, values, 0..) |name, value, i| {
            const path = try std.fmt.allocPrint(std.testing.allocator, "sysfs/{s}/qgroups/0_{d}/{s}", .{ fsid, id, name });
            defer std.testing.allocator.free(path);
            var buf: [32]u8 = undefined;
            try self.put(path, if (i == 0) flags else try std.fmt.bufPrint(&buf, "{d}\n", .{value}));
        }
    }

    pub fn multiSubvol(self: *DiskFixture) !void {
        try self.put("mountinfo",
            \\1 0 8:1 / / rw - btrfs /dev/sda1 rw,subvolid=256
            \\2 0 8:1 / /srv/sub1-bind rw - btrfs /dev/sda1 rw,subvolid=256
            \\3 0 8:1 / /data rw - btrfs /dev/sda1 rw,subvolid=257
            \\4 0 8:2 / /backup rw - ext4 /dev/sdb1 rw
            \\5 0 8:2 / /backup/mirror rw - ext4 /dev/sdb1 rw
        );
        try self.qgroup("fs-a", 256, "1", 20 * GiB, 5 * GiB, 10 * GiB, 3 * GiB);
        try self.qgroup("fs-a", 257, "2", 20 * GiB, 5 * GiB, 10 * GiB, 3 * GiB);
    }
};

fn fixtureStatfs(_: ?*const anyopaque, _: std.mem.Allocator, mountpoint: []const u8, _: *?std.StringHashMap(DiskInfo)) anyerror!DiskInfo {
    if (std.mem.eql(u8, mountpoint, "/gone")) return error.FileNotFound;
    if (std.mem.startsWith(u8, mountpoint, "/backup")) return .{ .total = 50 * GiB, .used = 12 * GiB };
    return pool;
}

fn zfsMountUsage(_: ?*const anyopaque, _: std.mem.Allocator, path: []const u8, _: *?std.StringHashMap(DiskInfo)) anyerror!DiskInfo {
    return if (std.mem.eql(u8, path, "/boot")) .{ .total = 20, .used = 5 } else .{ .total = 70, .used = 25 };
}
fn expectZfs(a: std.mem.Allocator, options: linux.SnapshotOptions, env: disk.DiskEnv, total: u64, used: u64) !void {
    const usage = try disk.diskInfoWithZfsEnv(a, options, env);
    try std.testing.expectEqual(total, usage.total);
    try std.testing.expectEqual(used, usage.used);
}
test "Linux ZFS exact wildcard partial missing and dataset dedup matrix" {
    var f: DiskFixture = try .init();
    defer f.deinit();
    var z: zfs_tests.Fixture = try .init();
    defer z.deinit();
    try f.put("mountinfo", "1 0 0:1 / /tank rw - zfs tank rw\n2 0 0:1 / /tank/data rw - zfs tank/data rw\n3 0 8:1 / /boot rw - ext4 /dev/sda1 rw\n");
    var env: disk.DiskEnv = f.env();
    env.statfs_fn = zfsMountUsage;
    env.zfs_env = z.env(disk.zfs);
    const mixed: linux.SnapshotOptions = .{ .include_mountpoints = "/tank;/tank/data;/tank/data/child;/boot", .zfs_pools = "tank" };
    try expectZfs(std.testing.allocator, mixed, env, 120, 45);
    const labels = try disk.monitoringDiskListWithZfsEnv(std.testing.allocator, mixed, env);
    defer {
        for (labels) |label| std.testing.allocator.free(label);
        std.testing.allocator.free(labels);
    }
    try std.testing.expectEqual(@as(usize, 2), labels.len);
    try std.testing.expectEqualStrings("/boot", labels[0]);
    try std.testing.expectEqualStrings("tank (zfs pool)", labels[1]);
    try expectZfs(std.testing.allocator, .{ .zfs_pools = "*" }, env, 150, 60);
    try expectZfs(std.testing.allocator, .{ .zfs_pools = "tank,missing" }, env, 100, 40);
    try std.testing.expectEqual(@as(usize, 1), z.warnings);
    try expectZfs(std.testing.allocator, .{}, env, 90, 30);
    try std.testing.expectEqual(@as(usize, 4), z.calls);
    z.failure = error.OutOfMemory;
    try std.testing.expectError(error.OutOfMemory, disk.diskInfoWithZfsEnv(std.testing.allocator, mixed, env));
}
test "Linux ZFS failed commands stay uncached and recover on the next call" {
    var f: DiskFixture = try .init();
    defer f.deinit();
    var z: zfs_tests.Fixture = try .init();
    defer z.deinit();
    try f.put("mountinfo", "1 0 0:1 / /tank rw - zfs tank/data rw\n2 0 8:1 / /boot rw - ext4 /dev/sda1 rw\n");
    var env: disk.DiskEnv = f.env();
    env.statfs_fn = zfsMountUsage;
    const options: linux.SnapshotOptions = .{ .zfs_pools = "tank" };
    for ([_]?anyerror{ null, error.CommandTimedOut, error.StreamTooLong, error.CommandFailed }) |failure| {
        var cache: disk.DiskCache = .{};
        env.zfs_env = z.env(disk.zfs);
        z.failure = failure;
        if (failure == null) env.zfs_env.search_dirs = &.{};
        const fallback = try disk.cachedDiskInfoWithZfsEnv(&cache, options, 100, env);
        try std.testing.expectEqual(@as(u64, 90), fallback.total);
        try std.testing.expectEqual(@as(u64, 30), fallback.used);
        try std.testing.expect(cache.key == null);
        z.failure = null;
        env.zfs_env = z.env(disk.zfs);
        const recovered = try disk.cachedDiskInfoWithZfsEnv(&cache, options, 101, env);
        try std.testing.expectEqual(@as(u64, 100), recovered.total);
        try std.testing.expectEqual(@as(u64, 40), recovered.used);
        try std.testing.expect(cache.getWithOptions(.{ .zfs_pools = "rpool" }, 102) == null);
        try std.testing.expect(cache.getWithOptions(.{ .include_mountpoints = "/boot", .zfs_pools = "tank" }, 102) == null);
        try std.testing.expect(cache.getWithOptions(options, 102) != null);
        const other = try disk.cachedDiskInfoWithZfsEnv(&cache, .{ .zfs_pools = "rpool" }, 103, env);
        try std.testing.expectEqual(@as(u64, 50), other.total);
        const mixed = try disk.cachedDiskInfoWithZfsEnv(&cache, .{ .include_mountpoints = "/boot", .zfs_pools = "tank" }, 104, env);
        try std.testing.expectEqual(@as(u64, 120), mixed.total);
        try std.testing.expectEqual(@as(u64, 45), mixed.used);
    }
}
fn zfsDiskAllocations(a: std.mem.Allocator, env: disk.DiskEnv) !void {
    const options: linux.SnapshotOptions = .{ .include_mountpoints = "/tank/data;/boot", .zfs_pools = "tank" };
    try expectZfs(a, options, env, 120, 45);
    const labels = try disk.monitoringDiskListWithZfsEnv(a, options, env);
    defer {
        for (labels) |label| a.free(label);
        a.free(labels);
    }
}
test "Linux ZFS aggregate and labels propagate allocation failures" {
    var f: DiskFixture = try .init();
    defer f.deinit();
    var z: zfs_tests.Fixture = try .init();
    defer z.deinit();
    try f.put("mountinfo", "1 0 0:1 / /tank/data rw - zfs tank/data rw\n2 0 8:1 / /boot rw - ext4 /dev/sda1 rw\n");
    var env: disk.DiskEnv = f.env();
    env.statfs_fn = zfsMountUsage;
    env.zfs_env = z.env(disk.zfs);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, zfsDiskAllocations, .{env});
}

pub fn expectUsage(env: disk.DiskEnv, include: []const u8, total: u64, used: u64) !void {
    const actual = try disk.diskInfoWithEnv(std.testing.allocator, include, env);
    try std.testing.expectEqual(total, actual.total);
    try std.testing.expectEqual(used, actual.used);
}

pub fn freeNames(allocator: std.mem.Allocator, names: []const []const u8) void {
    for (names) |name| allocator.free(name);
    allocator.free(names);
}

const one_btrfs = "1 0 8:1 / / rw - btrfs /dev/sda1 rw,subvolid=256\n";

test "physical disk filter keeps root and excludes pseudo filesystems" {
    try std.testing.expect(linux.isPhysicalMount("/", "overlay", "/dev/root"));
    try std.testing.expect(!linux.isPhysicalMount("/proc", "proc", "proc"));
    try std.testing.expect(!linux.isPhysicalMount("/sys/fs/cgroup", "cgroup2", "cgroup2"));
    try std.testing.expect(!linux.isPhysicalMount("/var/lib/docker/overlay2/x", "ext4", "/dev/sda1"));
    try std.testing.expect(!linux.isPhysicalMount("/usr/lib/os-release", "ext4", "/dev/sda1"));
    try std.testing.expect(linux.isPhysicalMount("/usr/lib/os-release-backup", "ext4", "/dev/sdb1"));
    try std.testing.expect(linux.isPhysicalMount("/usr/lib/os-release2", "ext4", "/dev/sdc1"));
    try std.testing.expect(!linux.isPhysicalMount("/app/auto-discovery.json", "ext4", "/dev/sda1"));
    try std.testing.expect(linux.isPhysicalMount("/app/auto-discovery.json.backup", "ext4", "/dev/sdb1"));
    try std.testing.expect(!linux.isPhysicalMount("/mnt/share", "nfs", "server:/share"));
    try std.testing.expect(!linux.isPhysicalMount("/snap/core", "squashfs", "/dev/loop0"));
    try std.testing.expect(linux.isPhysicalMount("/data", "ext4", "/dev/sdb1"));
    try std.testing.expect(linux.isPhysicalMount("/mnt/windows", "fuseblk", "/dev/sdc1"));
}

test "zfs device key deduplicates datasets by pool" {
    try std.testing.expectEqualStrings("tank", linux.diskDeviceKey("tank/data", "zfs"));
    try std.testing.expectEqualStrings("/dev/sda1", linux.diskDeviceKey("/dev/sda1", "ext4"));
}

test "df output parser indexes mountpoint usage" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const map = try linux.parseDfOutput(arena.allocator(),
        \\Filesystem     1B-blocks    Used Available Use% Mounted on
        \\/dev/sda1      1000         400  600       40% /
        \\/dev/sdb1      9000         1000 8000      12% /data
    );

    try std.testing.expectEqual(@as(u64, 1000), map.get("/").?.total);
    try std.testing.expectEqual(@as(u64, 400), map.get("/").?.used);
    try std.testing.expectEqual(@as(u64, 9000), map.get("/data").?.total);
    try std.testing.expectEqual(@as(u64, 1000), map.get("/data").?.used);
}

test "mountinfo decodes octal paths, preserves prefix neighbors, and collapses exact overmounts" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const mounts = try quota.parseMountinfo(arena.allocator(),
        \\1 0 8:1 / /data/ rw - btrfs /dev/sda1 rw,subvolid=256
        \\2 0 8:2 / /data2 rw - ext4 /dev/sdb1 rw
        \\3 0 8:3 / /data/child rw - ext4 /dev/sdc1 rw
        \\4 0 8:4 / /mnt/my\040disk\0402 rw - ext4 /dev/my\040disk rw
        \\5 0 8:5 / /tab\011path rw - ext4 /dev/tab\011disk rw
        \\6 0 8:6 / /back\134slash rw - ext4 /dev/back\134disk rw
        \\7 0 8:7 / /data rw - ext4 /dev/sdg1 rw
        \\8 0 8:8 / /sub rw - btrfs /dev/sdh1 rw,subvolid=256
        \\9 0 8:8 / /sub/ rw - BTRFS /dev/sdh1 rw,subvolid=257
        \\no separator
        \\10 0 8:1 / - btrfs /dev/sda1 rw
        \\11 0 8:1 / /short rw - btrfs /dev/sda1
        \\12 0 8:1 / /bad\04 rw - btrfs /dev/sda1 rw
        \\13 0 8:1 / /bad-device rw - btrfs /dev/bad\400 rw
    );
    const expected = [_][]const u8{ "/data", "/data2", "/data/child", "/mnt/my disk 2", "/tab\tpath", "/back\\slash", "/sub" };
    try std.testing.expectEqual(expected.len, mounts.len);
    for (mounts, expected) |mount, path| try std.testing.expectEqualStrings(path, mount.mountpoint);
    try std.testing.expectEqualStrings("ext4", mounts[0].fstype);
    try std.testing.expectEqual(null, mounts[0].btrfs_subvolid);
    try std.testing.expectEqual(@as(?u64, 257), mounts[6].btrfs_subvolid);
    try std.testing.expectEqualStrings("/dev/my disk", mounts[3].device);
    try std.testing.expectEqualStrings("/dev/tab\tdisk", mounts[4].device);
    try std.testing.expectEqualStrings("/dev/back\\disk", mounts[5].device);
    const decoded = quota.unescapeMountOctal(arena.allocator(), "a\\012b\\377") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualSlices(u8, &.{ 'a', '\n', 'b', 255 }, decoded);
    for ([_][]const u8{ "\\", "\\04", "\\400", "\\08a", "\\xyz" }) |raw| try std.testing.expectEqual(null, quota.unescapeMountOctal(arena.allocator(), raw));
    try std.testing.expectEqual(null, quota.normalizeMountpoint(""));
    try std.testing.expectEqualStrings("/", quota.normalizeMountpoint("///").?);
}

test "legacy mount monitoring decodes spaces tabs and backslashes with deterministic shortest paths" {
    const names = try linux.monitoringDiskListFromMountsForTest(std.testing.allocator,
        \\/dev/sda1 /data/child ext4 rw 0 0
        \\/dev/sda1 /data ext4 rw 0 0
        \\/dev/sdb1 /data2 ext4 rw 0 0
        \\/dev/my\040disk /mnt/my\040disk\0402 ext4 rw 0 0
        \\/dev/tab /tab\011path ext4 rw 0 0
        \\/dev/back /back\134slash ext4 rw 0 0
    );
    defer freeNames(std.testing.allocator, names);
    const expected = [_][]const u8{ "/data (ext4)", "/data2 (ext4)", "/mnt/my disk 2 (ext4)", "/tab\tpath (ext4)", "/back\\slash (ext4)" };
    try std.testing.expectEqual(expected.len, names.len);
    for (names, expected) |name, wanted| try std.testing.expectEqualStrings(wanted, name);
}

test "subvolid accepts only positive ASCII decimal while sysfs supports strict hexadecimal" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "", "0", "-1", "0x100", "abc", "+256", "2_56", "18446744073709551616" }) |invalid| {
        const text = try std.fmt.allocPrint(arena.allocator(), "1 0 8:1 / / rw - btrfs /dev/sda1 rw,subvolid={s}", .{invalid});
        const mounts = try quota.parseMountinfo(arena.allocator(), text);
        try std.testing.expectEqual(@as(usize, 1), mounts.len);
        try std.testing.expectEqual(null, mounts[0].btrfs_subvolid);
    }
    for ([_][]const u8{ "", "0x", "-1", "+1", "1_0", "0xgg", "18446744073709551616", "0x10000000000000000" }) |invalid| try std.testing.expectEqual(null, quota.parseSysfsUint64(invalid));
    try std.testing.expectEqual(@as(?u64, 256), quota.parseSysfsUint64(" \t0X100\n"));
    try std.testing.expectEqual(@as(?u64, 10), quota.parseSysfsUint64(" 0010\n"));
}

test "quota matrix adopts complete referenced or exclusive pairs and prefers referenced" {
    var f: DiskFixture = try .init();
    defer f.deinit();
    try f.put("mountinfo", one_btrfs);
    const Row = struct { flags: []const u8, total: u64, used: u64 };
    const rows = [_]Row{
        .{ .flags = "1", .total = 20 * GiB, .used = 5 * GiB },
        .{ .flags = "0x1", .total = 20 * GiB, .used = 5 * GiB },
        .{ .flags = "2", .total = 10 * GiB, .used = 3 * GiB },
        .{ .flags = "0x2", .total = 10 * GiB, .used = 3 * GiB },
        .{ .flags = "0x3", .total = 20 * GiB, .used = 5 * GiB },
        .{ .flags = "3", .total = 20 * GiB, .used = 5 * GiB },
    };
    for (rows) |row| {
        try f.qgroup("fs-a", 256, row.flags, 20 * GiB, 5 * GiB, 10 * GiB, 3 * GiB);
        try expectUsage(f.env(), "", row.total, row.used);
    }
    const usage = try disk.diskInfoWithEnv(std.testing.allocator, "", f.env());
    try std.testing.expectEqual(@as(f64, 25), 100.0 * @as(f64, @floatFromInt(usage.used)) / @as(f64, @floatFromInt(usage.total)));
    // When usage exceeds the lowered qgroup limit, clamp used to total.
    try f.qgroup("fs-a", 256, "1", 10 * GiB, 12 * GiB, 0, 0);
    try expectUsage(f.env(), "", 10 * GiB, 10 * GiB);
}

test "mixed qgroup and statfs subvolumes on the same Btrfs device do not double-count" {
    var f: DiskFixture = try .init();
    defer f.deinit();
    try f.put("mountinfo",
        \\1 0 8:1 / / rw - btrfs /dev/sda1 rw,subvolid=256
        \\2 1 8:1 /data /data rw - btrfs /dev/sda1 rw,subvolid=257
        \\
    );
    try f.qgroup("fs-a", 256, "0", 0, 5 * GiB, 0, 0);
    try f.qgroup("fs-a", 257, "2", 0, 0, 10 * GiB, 3 * GiB);
    try expectUsage(f.env(), "", pool.total, pool.used);
    try expectUsage(f.env(), "/;/data", pool.total, pool.used);
    // Different device aliases sharing the same mountinfo major:minor still represent one pool.
    try f.put("mountinfo",
        \\1 0 8:1 / / rw - btrfs /dev/sda1 rw,subvolid=257
        \\2 1 8:1 /data /data rw - btrfs /dev/disk/by-uuid/X rw,subvolid=256
        \\
    );
    try expectUsage(f.env(), "", pool.total, pool.used);
    try expectUsage(f.env(), "/;/data", pool.total, pool.used);
    // In legacy /proc/mounts fallback (no major:minor), distinct Btrfs devices with distinct pools keep both entries.
    try f.put("mounts",
        \\/dev/sda1 / btrfs rw,subvolid=257 0 0
        \\/dev/sdb1 /backup btrfs rw 0 0
        \\
    );
    try f.put("sysfs/fs-a/devices/sda1", "");
    try f.put("sysfs/fs-b/devices/sdb1", "");
    const mounts_path = try std.fs.path.join(std.testing.allocator, &.{ f.root, "mounts" });
    defer std.testing.allocator.free(mounts_path);
    const legacy_env: disk.DiskEnv = .{ .mountinfo_path = null, .mounts_path = mounts_path, .btrfs_sysfs_root = f.sysfs_root, .statfs_fn = fixtureStatfs };
    try expectUsage(legacy_env, "", 60 * GiB, 15 * GiB);
    // Multi-device Btrfs pool (different device and major:minor) shares one fsid and shadows qgroup.
    try f.tmp.dir.deleteFile(std.testing.io, "sysfs/fs-b/devices/sdb1");
    try f.tmp.dir.deleteTree(std.testing.io, "sysfs/fs-b");
    try f.put("mountinfo",
        \\1 0 8:1 / / rw - btrfs /dev/sda1 rw,subvolid=257
        \\2 1 8:2 /data /data rw - btrfs /dev/sdb1 rw,subvolid=256
        \\
    );
    try f.put("sysfs/fs-a/devices/sdb1", "");
    try expectUsage(f.env(), "", pool.total, pool.used);
    try expectUsage(f.env(), "/;/data", pool.total, pool.used);
}

test "missing preferred fields fall back as a whole pair without splicing exclusive or statfs used" {
    var f: DiskFixture = try .init();
    defer f.deinit();
    try f.put("mountinfo", one_btrfs);
    const Row = struct { flags: []const u8, missing: []const u8 };
    for ([_]Row{
        .{ .flags = "0x3", .missing = "referenced" },
        .{ .flags = "0x3", .missing = "max_referenced" },
        .{ .flags = "0x2", .missing = "exclusive" },
        .{ .flags = "0x2", .missing = "max_exclusive" },
    }) |row| {
        try f.qgroup("fs-a", 256, row.flags, 20 * GiB, 5 * GiB, 10 * GiB, 3 * GiB);
        const path = try std.fmt.allocPrint(std.testing.allocator, "sysfs/fs-a/qgroups/0_256/{s}", .{row.missing});
        defer std.testing.allocator.free(path);
        try f.tmp.dir.deleteFile(std.testing.io, path);
        try expectUsage(f.env(), "", pool.total, pool.used);
    }
}

test "zero nonrestrictive malformed oversized and directory quota data falls back" {
    var f: DiskFixture = try .init();
    defer f.deinit();
    try f.put("mountinfo", one_btrfs);
    for ([_]u64{ 0, pool.total, pool.total + GiB }) |limit| {
        try f.qgroup("fs-a", 256, "3", limit, 5 * GiB, 10 * GiB, 3 * GiB);
        try expectUsage(f.env(), "", pool.total, pool.used);
    }
    for ([_][]const u8{ "0", "", "18446744073709551616", "1" ** 129, "0x" }) |flags| {
        try f.qgroup("fs-a", 256, flags, 20 * GiB, 5 * GiB, 10 * GiB, 3 * GiB);
        try expectUsage(f.env(), "", pool.total, pool.used);
    }
    for ([_][]const u8{ "max_referenced", "referenced" }) |name| {
        for ([_][]const u8{ "", "18446744073709551616", "1" ** 129, "-1", "0xgg" }) |value| {
            try f.qgroup("fs-a", 256, "3", 20 * GiB, 5 * GiB, 10 * GiB, 3 * GiB);
            const path = try std.fmt.allocPrint(std.testing.allocator, "sysfs/fs-a/qgroups/0_256/{s}", .{name});
            defer std.testing.allocator.free(path);
            try f.put(path, value);
            try expectUsage(f.env(), "", pool.total, pool.used);
        }
    }
    try f.qgroup("fs-a", 256, "1", 20 * GiB, 5 * GiB, 10 * GiB, 3 * GiB);
    try f.tmp.dir.deleteFile(std.testing.io, "sysfs/fs-a/qgroups/0_256/limit_flags");
    try f.tmp.dir.createDirPath(std.testing.io, "sysfs/fs-a/qgroups/0_256/limit_flags");
    try expectUsage(f.env(), "", pool.total, pool.used);
}

test "two qgroup filesystems require unique device evidence and never use first match" {
    var f: DiskFixture = try .init();
    defer f.deinit();
    try f.put("mountinfo", one_btrfs);
    try f.qgroup("fs-a", 256, "1", 20 * GiB, 5 * GiB, 0, 0);
    try f.qgroup("fs-b", 256, "1", 40 * GiB, 8 * GiB, 0, 0);
    try expectUsage(f.env(), "", pool.total, pool.used);
    try f.tmp.dir.createDirPath(std.testing.io, "sysfs/fs-a/devices");
    try f.tmp.dir.createDirPath(std.testing.io, "sysfs/fs-b/devices");
    // Both links target an existing fixture directory; no host devices are accessed.
    f.tmp.dir.symLink(std.testing.io, "../qgroups", "sysfs/fs-a/devices/sda1", .{ .is_directory = true }) catch |err| {
        if (@import("builtin").os.tag == .windows and (err == error.AccessDenied or err == error.PermissionDenied)) return error.SkipZigTest;
        return err;
    };
    try f.tmp.dir.symLink(std.testing.io, "../qgroups", "sysfs/fs-b/devices/sdb1", .{ .is_directory = true });
    try expectUsage(f.env(), "", 20 * GiB, 5 * GiB);
    try f.put("mountinfo", "1 0 8:2 / / rw - btrfs /dev/sdb1 rw,subvolid=256\n");
    try expectUsage(f.env(), "", 40 * GiB, 8 * GiB);
    try f.tmp.dir.symLink(std.testing.io, "../qgroups", "sysfs/fs-a/devices/sdb1", .{ .is_directory = true });
    try expectUsage(f.env(), "", pool.total, pool.used);
}

test "error candidates and a matched filesystem without the qgroup block global fallback" {
    var f: DiskFixture = try .init();
    defer f.deinit();
    try f.put("mountinfo", one_btrfs);
    try f.qgroup("fs-a", 256, "1", 20 * GiB, 5 * GiB, 0, 0);
    try f.put("sysfs/fs-b/qgroups/0_256/limit_flags", "invalid");
    try expectUsage(f.env(), "", pool.total, pool.used);
    try f.tmp.dir.deleteFile(std.testing.io, "sysfs/fs-b/qgroups/0_256/limit_flags");
    try f.put("sysfs/fs-b/devices/sda1", "");
    try expectUsage(f.env(), "", pool.total, pool.used);
    // Multiple sysfs filesystems require positive device evidence even when only one has 0_256.
    try f.tmp.dir.deleteFile(std.testing.io, "sysfs/fs-b/devices/sda1");
    try f.tmp.dir.createDirPath(std.testing.io, "sysfs/fs-b/qgroups");
    try expectUsage(f.env(), "", pool.total, pool.used);
    // Two matching filesystems where one lacks the qgroup block must fail closed.
    try f.put("sysfs/fs-a/devices/sda1", "");
    try f.put("sysfs/fs-b/devices/sda1", "");
    try expectUsage(f.env(), "", pool.total, pool.used);
}

test "real aggregation uses topmost overmounts and skips malformed or disappeared mounts" {
    var f: DiskFixture = try .init();
    defer f.deinit();
    try f.qgroup("fs-a", 256, "1", 20 * GiB, 5 * GiB, 0, 0);
    try f.qgroup("fs-a", 257, "1", 40 * GiB, 8 * GiB, 0, 0);
    try f.put("mountinfo", one_btrfs ++
        "2 0 8:1 / / rw - ext4 /dev/sda1 rw\n" ++
        "3 0 8:2 / /gone rw - ext4 /dev/sdb1 rw\n" ++
        "corrupt\n4 0 8:1 / /bad\\400 rw - ext4 /dev/sdx rw\n");
    try expectUsage(f.env(), "", pool.total, pool.used);
    try f.put("mountinfo", one_btrfs ++ "2 0 8:1 / / rw - btrfs /dev/sda1 rw,subvolid=257\n");
    try expectUsage(f.env(), "", 40 * GiB, 8 * GiB);
}

test "Issue 24 Docker duplicate bind mounts aggregate one physical disk" {
    var f: DiskFixture = try .init();
    defer f.deinit();
    try f.put("mountinfo",
        \\1 0 0:1 / / rw - overlay overlay rw
        \\2 0 8:1 / /usr/lib/os-release rw - ext4 /dev/sda1 rw
        \\3 0 8:1 / /app/auto-discovery.json rw - ext4 /dev/sda1 rw
        \\4 0 8:1 / /etc/resolv.conf rw - ext4 /dev/sda1 rw
        \\5 0 0:2 / /proc rw - proc proc rw
        \\6 0 0:3 / /sys rw - sysfs sysfs rw
    );
    try expectUsage(f.env(), "", pool.total, pool.used);
    const names = try disk.monitoringDiskListWithEnv(std.testing.allocator, "", f.env());
    defer freeNames(std.testing.allocator, names);
    try std.testing.expectEqual(@as(usize, 1), names.len);
    try std.testing.expectEqualStrings("/ (overlay)", names[0]);
}

test "unreadable qgroup files fall back without privileged operations" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    if (std.os.linux.getuid() == 0) return error.SkipZigTest;
    var f: DiskFixture = try .init();
    defer f.deinit();
    try f.put("mountinfo", one_btrfs);
    try f.qgroup("fs-a", 256, "3", 20 * GiB, 5 * GiB, 10 * GiB, 3 * GiB);
    for ([_][]const u8{ "limit_flags", "max_referenced", "referenced" }) |name| {
        const path = try std.fmt.allocPrint(std.testing.allocator, "sysfs/fs-a/qgroups/0_256/{s}", .{name});
        defer std.testing.allocator.free(path);
        const file = try f.tmp.dir.openFile(std.testing.io, path, .{});
        defer file.close(std.testing.io);
        const original = (try file.stat(std.testing.io)).permissions;
        defer file.setPermissions(std.testing.io, original) catch {};
        try file.setPermissions(std.testing.io, .fromMode(0));
        try expectUsage(f.env(), "", pool.total, pool.used);
        try file.setPermissions(std.testing.io, original);
    }
}

test "default selection prefers larger total then shorter and lexicographically smaller paths" {
    var f: DiskFixture = try .init();
    defer f.deinit();
    try f.put("mountinfo",
        \\1 0 8:1 / /s rw - ext4 /dev/sda1 rw
        \\2 0 8:1 / /much-longer rw - ext4 /dev/sda1 rw
        \\3 0 8:2 / /long-path rw - ext4 /dev/sdb1 rw
        \\4 0 8:2 / /b rw - ext4 /dev/sdb1 rw
        \\5 0 8:3 / /zz rw - ext4 /dev/sdc1 rw
        \\6 0 8:3 / /aa rw - ext4 /dev/sdc1 rw
    );
    const Probe = struct {
        fn statfs(_: ?*const anyopaque, _: std.mem.Allocator, path: []const u8, _: *?std.StringHashMap(DiskInfo)) anyerror!DiskInfo {
            return .{ .total = if (std.mem.eql(u8, path, "/s")) 10 * GiB else 20 * GiB, .used = 5 * GiB };
        }
    };
    var env: disk.DiskEnv = f.env();
    env.statfs_fn = Probe.statfs;
    try expectUsage(env, "", 60 * GiB, 15 * GiB);
    const names = try disk.monitoringDiskListWithEnv(std.testing.allocator, "", env);
    defer freeNames(std.testing.allocator, names);
    const expected = [_][]const u8{ "/much-longer (ext4)", "/b (ext4)", "/aa (ext4)" };
    try std.testing.expectEqual(expected.len, names.len);
    for (names, expected) |actual, wanted| try std.testing.expectEqualStrings(wanted, actual);
}

test "missing or disabled mountinfo falls back to decoded proc mounts with qgroup integration" {
    var f: DiskFixture = try .init();
    defer f.deinit();
    try f.put("mountinfo", "/dev/sda1 /mnt/my\\040disk\\0402/ btrfs rw,subvolid=256 0 0\n");
    try f.qgroup("fs-a", 256, "1", 20 * GiB, 5 * GiB, 0, 0);
    const missing_path = try std.fs.path.join(std.testing.allocator, &.{ f.root, "missing-mountinfo" });
    defer std.testing.allocator.free(missing_path);
    for ([_]?[]const u8{ null, missing_path }) |mountinfo| {
        const env: disk.DiskEnv = .{
            .mountinfo_path = mountinfo,
            .mounts_path = f.mountinfo_path,
            .btrfs_sysfs_root = f.sysfs_root,
            .statfs_fn = fixtureStatfs,
        };
        try expectUsage(env, "", 20 * GiB, 5 * GiB);
        const names = try disk.monitoringDiskListWithEnv(std.testing.allocator, "", env);
        defer freeNames(std.testing.allocator, names);
        try std.testing.expectEqual(@as(usize, 1), names.len);
        try std.testing.expectEqualStrings("/mnt/my disk 2 (btrfs)", names[0]);
    }
}

test "bdi symlink and directory evidence disambiguate identical subvolume IDs" {
    // Colons in Linux major:minor names cannot be represented as Windows file names.
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var f: DiskFixture = try .init();
    defer f.deinit();
    try f.put("mountinfo", one_btrfs);
    try f.qgroup("fs-a", 256, "1", 20 * GiB, 5 * GiB, 0, 0);
    try f.qgroup("fs-b", 256, "1", 40 * GiB, 8 * GiB, 0, 0);
    try f.tmp.dir.createDirPath(std.testing.io, "bdi/8:1");
    try f.tmp.dir.symLink(std.testing.io, "../../bdi/8:1", "sysfs/fs-a/bdi", .{ .is_directory = true });
    try expectUsage(f.env(), "", 20 * GiB, 5 * GiB);
    try f.tmp.dir.deleteFile(std.testing.io, "sysfs/fs-a/bdi");
    try f.tmp.dir.createDirPath(std.testing.io, "sysfs/fs-b/bdi/8:1");
    try expectUsage(f.env(), "", 40 * GiB, 8 * GiB);
    try f.tmp.dir.createDirPath(std.testing.io, "sysfs/fs-a/bdi/8:1");
    try expectUsage(f.env(), "", pool.total, pool.used);
}

test "resolver returns an owned fsid and accepts hexadecimal pairs within the 128-byte bound" {
    var f: DiskFixture = try .init();
    defer f.deinit();
    try f.qgroup("fs-a", 256, "0X1", 20 * GiB, 5 * GiB, 0, 0);
    try f.put("sysfs/fs-a/qgroups/0_256/max_referenced", "0x500000000");
    try f.put("sysfs/fs-a/qgroups/0_256/referenced", "0X140000000");
    // A complete 128-byte file is allowed; 129 bytes was rejected in the matrix.
    try f.put("sysfs/fs-a/qgroups/0_256/limit_flags", "1" ++ " " ** 127);
    const mount: quota.MountEntry = .{
        .major_minor = "8:1",
        .mountpoint = "/",
        .fstype = "BTRFS",
        .device = "/dev/sda1",
        .btrfs_subvolid = 256,
    };
    const resolved = (try quota.resolve(std.testing.allocator, f.sysfs_root, mount, pool)) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(resolved.fsid);
    try std.testing.expectEqualStrings("fs-a", resolved.fsid);
    try std.testing.expectEqual(@as(u64, 256), resolved.subvolid);
    try std.testing.expectEqual(20 * GiB, resolved.usage.total);
    try std.testing.expectEqual(5 * GiB, resolved.usage.used);
}
