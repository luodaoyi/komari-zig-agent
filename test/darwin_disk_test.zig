//! APFS catalog, injected disk collection, allocation failure, and live macOS tests.
const std = @import("std");
const builtin = @import("builtin");
const darwin = @import("platform_darwin");
const disk = darwin.darwin_disk;
const a = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const strings = std.testing.expectEqualStrings;
const xml_a = "<dict><key>APFSContainerUUID</key><string>A</string><key>ContainerReference</key><string>disk3</string><key>CapacityCeiling</key><integer>100</integer><key>CapacityFree</key><integer>40</integer><key>Volumes</key><array><dict><key>DeviceIdentifier</key><string>disk3s1</string><key>Snapshots</key><array><dict><key>SnapshotDisk</key><string>disk3s1s1</string></dict><dict><key>DeviceIdentifier</key><string>disk3s1s2</string></dict></array></dict><dict><key>DeviceIdentifier</key><string>disk3s2</string></dict></array></dict>";
const xml_b = "<dict><key>APFSContainerUUID</key><string>B</string><key>APFSContainerReference</key><string>disk4</string><key>CapacityCeiling</key><integer>50</integer><key>CapacityFree</key><integer>20</integer><key>Volumes</key><array><dict><key>DeviceIdentifier</key><string>disk4s1</string></dict></array></dict>";
const plist = "<?xml version=\"1.0\"?><!-- fixture --><!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\"><plist version=\"1.0\"><dict><key>Containers</key><array>" ++ xml_a ++ xml_b ++ "</array></dict></plist>";
const encoded_plist = "<!DOCTYPE plist [<!ELEMENT plist ANY>]><plist version = '1.0'><dict><key>Containers</key><array><dict><key>APFSContainerUUID</key><string>A&amp;&#66;&#x43;&lt;&gt;&quot;&apos;</string><key>ContainerReference</key><string>disk7</string><key>CapacityCeiling</key><integer>10</integer><key>CapacityFree</key><integer>3</integer><key>Volumes</key><array/></dict></array></dict></plist>";
const mounts = [_]disk.MountStat{
    .{ .mountpoint = "/", .device = "com.apple.os.update@/dev/disk3s1s1", .fstype = "apfs", .total_bytes = 100, .free_bytes = 90 },
    .{ .mountpoint = "/System/Volumes/Data", .device = "/dev/disk3s2", .fstype = "apfs", .total_bytes = 100, .free_bytes = 40 },
    .{ .mountpoint = "/Volumes/B", .device = "/dev/disk4s1", .fstype = "apfs", .total_bytes = 50, .free_bytes = 20 },
    .{ .mountpoint = "/Volumes/Macintosh Data", .device = "/dev/disk5s1", .fstype = "hfs", .total_bytes = 10, .free_bytes = 6 },
};
const Fixture = struct {
    entries: []const disk.MountStat = &mounts,
    xml: []const u8 = plist,
    plist_error: ?anyerror = null,
    stat_error: ?anyerror = null,
    list_error: ?anyerror = null,
    missing: []const u8 = "",
    enrich: bool = false,
    reverse: bool = false,
    logs: usize = 0,
    queries: usize = 0,
    stats: usize = 0,
    fn env(self: *Fixture) disk.DiskEnv {
        return .{ .ctx = self, .list_mounts_fn = list, .stat_mount_fn = stat, .apfs_plist_fn = apfs, .log_fn = log };
    }
    fn get(ctx: ?*const anyopaque) *Fixture {
        return @ptrCast(@alignCast(@constCast(ctx.?)));
    }
    fn list(ctx: ?*const anyopaque, allocator: std.mem.Allocator) anyerror![]const disk.MountStat {
        const self = get(ctx);
        if (self.list_error) |err| return err;
        if (!self.reverse) return self.entries;
        const out = try allocator.dupe(disk.MountStat, self.entries);
        std.mem.reverse(disk.MountStat, out);
        return out;
    }
    fn stat(ctx: ?*const anyopaque, _: std.mem.Allocator, path: []const u8) anyerror!disk.MountStat {
        const self = get(ctx);
        self.stats += 1;
        if (self.stat_error) |err| return err;
        if (std.mem.eql(u8, self.missing, path)) return error.Unmounted;
        for (self.entries) |entry| {
            if (std.mem.eql(u8, path, entry.mountpoint)) {
                var m: disk.MountStat = entry;
                if (self.enrich) {
                    m.device = "";
                    m.fstype = "";
                }
                return m;
            }
        }
        return error.NotFound;
    }
    fn apfs(ctx: ?*const anyopaque, _: std.mem.Allocator) anyerror![]const u8 {
        const self = get(ctx);
        self.queries += 1;
        if (self.plist_error) |err| return err;
        return self.xml;
    }
    fn log(ctx: ?*const anyopaque, _: []const u8) void {
        get(ctx).logs += 1;
    }
};

fn usage(f: *Fixture, include: []const u8, total: u64, used: u64) !void {
    const result = try disk.diskInfoWithEnv(a, include, f.env());
    try equal(total, result.total);
    try equal(used, result.used);
}

test "Step 1 catalog container and snapshot identity precedes numeric fallback" {
    var catalog = try disk.parseApfsPlist(a, plist);
    defer catalog.deinit();
    try equal(@as(usize, 2), catalog.containers.len);
    for ([_][]const u8{ "/dev/disk3s1", "/dev/disk3s2", "/dev/disk3s1s1", "named@/dev/disk3s1s2", "/dev/disk3s99" }) |device| {
        const container = catalog.findForDevice(disk.parseApfsMountDevice(device).?).?;
        try strings("A", container.id);
        try equal(@as(u64, 100), container.usage().total);
        try equal(@as(u64, 60), container.usage().used);
    }
    try expect(catalog.findForDevice(disk.parseApfsMountDevice("/dev/disk99s1").?) == null);
    // Deliberately stale container reference: exact volume/snapshot match wins.
    var exact: disk.ApfsDeviceRef = disk.parseApfsMountDevice("/dev/disk4s1").?;
    exact.snapshot_bsd = "disk3s1s1";
    try strings("A", catalog.findForDevice(exact).?.id);
    exact.snapshot_bsd = null;
    exact.volume_bsd = "disk3s2";
    try strings("A", catalog.findForDevice(exact).?.id);
    const malformed = [_]disk.MountStat{
        .{ .mountpoint = "/bad1", .device = "/dev/disk3", .fstype = "apfs", .total_bytes = 7, .free_bytes = 2 },
        .{ .mountpoint = "/bad2", .device = "/dev/disk3", .fstype = "apfs", .total_bytes = 9, .free_bytes = 3 },
    };
    var f: Fixture = .{ .entries = &malformed };
    var selected = try disk.selectMounts(a, "", f.env());
    defer selected.deinit();
    try equal(@as(usize, 2), selected.items.len);
    try strings("raw:/bad1\x00/dev/disk3", selected.items[0].key);
    try usage(&f, "", 16, 11);
}

test "Step 2 selection matrix aggregates shared space once in either order" {
    var f: Fixture = .{ .entries = mounts[0..2] };
    try usage(&f, "", 100, 60);
    try equal(@as(usize, 1), f.queries);
    try usage(&f, "/", 100, 60);
    try usage(&f, "/System/Volumes/Data", 100, 60);
    try usage(&f, "/;/System/Volumes/Data", 100, 60);
    try usage(&f, "/System/Volumes/Data;/", 100, 60);
    f.reverse = true;
    try usage(&f, "", 100, 60);
    var selected = try disk.selectMounts(a, "", f.env());
    defer selected.deinit();
    try strings("/", selected.items[0].display_mountpoint);
    try expect(selected.items[0].from_container_catalog);
    try strings("apfs-container:A", selected.items[0].key);
    f.entries = mounts[0..3];
    try usage(&f, "", 150, 90);
    try usage(&f, "/Volumes/B", 50, 30);
    const independent = [_]disk.MountStat{ mounts[0], mounts[1], mounts[3] };
    f.entries = &independent;
    try usage(&f, "", 110, 64);
    try usage(&f, " /// ; /System/Volumes/Data/ ; / ; ;", 100, 60);
    f.enrich = true;
    try usage(&f, "/;/System/Volumes/Data", 100, 60);
}

test "Step 3 mode switches refresh the zero-heap cache and exact TTL boundary" {
    var f: Fixture = .{ .entries = mounts[0..3] };
    var cache: disk.DiskCache = .{};
    const first = try disk.cachedDiskInfoWithEnv(&cache, a, "", 100, f.env());
    try equal(@as(u64, 150), first.total);
    _ = try disk.cachedDiskInfoWithEnv(&cache, a, "", 30_099, f.env());
    try equal(@as(usize, 1), f.queries);
    const explicit = try disk.cachedDiskInfoWithEnv(&cache, a, "/Volumes/B", 30_099, f.env());
    try equal(@as(u64, 50), explicit.total);
    _ = try disk.cachedDiskInfoWithEnv(&cache, a, "", 30_099, f.env());
    try equal(@as(usize, 3), f.queries);
    _ = try disk.cachedDiskInfoWithEnv(&cache, a, "", 60_099, f.env());
    try equal(@as(usize, 4), f.queries);
    _ = try disk.cachedDiskInfoWithEnv(&cache, a, "", 1, f.env());
    try equal(@as(usize, 5), f.queries);
    var long: [300]u8 = @splat(' ');
    long[0] = '/';
    _ = try disk.cachedDiskInfoWithEnv(&cache, a, &long, 2, f.env());
    long[299] = ';';
    _ = try disk.cachedDiskInfoWithEnv(&cache, a, &long, 3, f.env());
    try equal(@as(usize, 7), f.queries);
    try equal(@as(usize, 300), cache.key_len);
}

test "diskutil failure and invalid plist log and deduplicate using statfs" {
    var f: Fixture = .{ .entries = mounts[0..2], .plist_error = error.CommandFailed };
    try usage(&f, "", 100, 60);
    try equal(@as(usize, 1), f.logs);
    f.plist_error = null;
    f.xml = "<dict><key>Containers</key><array>";
    try usage(&f, "", 100, 60);
    try equal(@as(usize, 2), f.logs);
    f.reverse = true;
    try usage(&f, "", 100, 60);
    var selected = try disk.selectMounts(a, "", f.env());
    defer selected.deinit();
    try expect(!selected.items[0].from_container_catalog);
    try strings("apfs-dev:/dev/disk3", selected.items[0].key);
    // Bigger total wins even when its used bytes are smaller.
    const varying = [_]disk.MountStat{
        .{ .mountpoint = "/bb", .device = "/dev/disk3s1", .fstype = "apfs", .total_bytes = 100, .free_bytes = 0 },
        .{ .mountpoint = "/aa", .device = "/dev/disk3s2", .fstype = "apfs", .total_bytes = 120, .free_bytes = 110 },
    };
    f.entries = &varying;
    try usage(&f, "", 120, 10);
    f.reverse = false;
    try usage(&f, "", 120, 10);
    var tied = try disk.selectMounts(a, "", f.env());
    defer tied.deinit();
    try strings("/aa", tied.items[0].display_mountpoint);
}

test "physical filtering precedes stat and unmounts do not abort collection" {
    const filtered = [_]disk.MountStat{
        mounts[0],                                                                                                                       mounts[2],
        .{ .mountpoint = "/net", .device = "/dev/disk8s1", .fstype = "nfs", .total_bytes = 999, .free_bytes = 0 },                       .{ .mountpoint = "/dev/fd", .device = "/dev/disk9s1", .fstype = "hfs", .total_bytes = 999, .free_bytes = 0 },
        .{ .mountpoint = "/remote", .device = "/dev/disk9s1", .fstype = "hfs", .total_bytes = 999, .free_bytes = 0, .is_local = false },
    };
    var f: Fixture = .{ .entries = &filtered, .missing = "/Volumes/B" };
    try usage(&f, "", 100, 60);
    try equal(@as(usize, 2), f.stats);
    try equal(@as(usize, 1), f.logs);
    try usage(&f, "/missing;/;/missing/", 100, 60);
    try equal(@as(usize, 4), f.stats);
    f.missing = "";
    f.list_error = error.ListFailed;
    try usage(&f, "/", 100, 60);
    const empty = try disk.diskListWithEnv(a, f.env());
    defer a.free(empty);
    try equal(@as(usize, 0), empty.len);
    try std.testing.expectError(error.ListFailed, disk.diskInfoWithEnv(a, "", f.env()));
}

test "real filesystem types and spaces survive disk and monitoring lists" {
    var f: Fixture = .{};
    const list = try disk.diskListWithEnv(a, f.env());
    defer {
        for (list) |m| {
            a.free(m.mountpoint);
            a.free(m.fstype);
        }
        a.free(list);
    }
    try equal(@as(usize, 3), list.len);
    try strings("/", list[0].mountpoint);
    try strings("apfs", list[0].fstype);
    try strings("/Volumes/B", list[1].mountpoint);
    try strings("/Volumes/Macintosh Data", list[2].mountpoint);
    try strings("hfs", list[2].fstype);
    const labels = try disk.monitoringDiskListWithEnv(a, "", f.env());
    defer {
        for (labels) |s| a.free(s);
        a.free(labels);
    }
    try strings("/Volumes/Macintosh Data (hfs)", labels[2]);
    const explicit = try disk.monitoringDiskListWithEnv(a, " /Volumes/Macintosh Data/// ; /Volumes/Macintosh Data ;", f.env());
    defer {
        for (explicit) |s| a.free(s);
        a.free(explicit);
    }
    try equal(@as(usize, 1), explicit.len);
    try strings("/Volumes/Macintosh Data", explicit[0]);
    const multi = try disk.monitoringDiskListWithEnv(a, " /System/Volumes/Data/// ; / ; /System/Volumes/Data ;", f.env());
    defer {
        for (multi) |s| a.free(s);
        a.free(multi);
    }
    try equal(@as(usize, 2), multi.len);
    try strings("/System/Volumes/Data", multi[0]);
    try strings("/", multi[1]);
}

test "parser handles self-closing tags skips incomplete containers and saturates" {
    const special = "<plist><dict><key>empty</key><array/><key>dict</key><dict/><key>string</key><string/><key>true</key><true/><key>false</key><false/><key>data</key><data/><key>Containers</key><array>" ++
        "<dict/><dict><key>ContainerReference</key><string>diskX</string></dict>" ++
        "<dict><key>ContainerReference</key><string>disk</string></dict>" ++
        "<dict><key>ContainerReference</key><string>disk7</string><key>CapacityCeiling</key><integer>0</integer><key>CapacityFree</key><integer>1</integer></dict>" ++
        "<dict><key>ContainerReference</key><string>disk7</string><key>CapacityCeiling</key><integer>10</integer></dict>" ++
        "<dict><key>ContainerReference</key><string>disk7</string><key>CapacityFree</key><integer>1</integer></dict>" ++
        "<dict><key>APFSContainerUUID</key><string/><key>ContainerReference</key><string>disk8</string><key>CapacityCeiling</key><integer>10</integer><key>CapacityFree</key><integer>20</integer><key>Volumes</key><array/></dict></array></dict></plist>";
    var catalog = try disk.parseApfsPlist(a, special);
    defer catalog.deinit();
    try equal(@as(usize, 1), catalog.containers.len);
    try strings("disk8", catalog.containers[0].id);
    try equal(@as(u64, 0), catalog.containers[0].usage().used);
    const saturated = [_]disk.MountStat{.{ .mountpoint = "/", .device = "/dev/disk8s1", .fstype = "apfs", .total_bytes = 10, .free_bytes = 20 }};
    var f: Fixture = .{ .entries = &saturated, .xml = special };
    try usage(&f, "", 10, 0);
    f.plist_error = error.CommandFailed;
    try usage(&f, "", 10, 0);
    const deep = "<array>" ** 34 ++ "</array>" ** 34;
    try std.testing.expectError(error.InvalidPlist, disk.parseApfsPlist(a, deep));
    for ([_][]const u8{ "", "<dict>", "<dict></array>", "<dict><key>x</key></dict>", "<dict><string>x</string><true/></dict>", "<plist><dict/><dict/></plist>", "<dict/>junk", "<!-- no end", "<!DOCTYPE unclosed", "<wat/>", "<dict><key>Containers</key><string>x</string></dict>" }) |bad| {
        try std.testing.expectError(error.InvalidPlist, disk.parseApfsPlist(a, bad));
    }
}

test "parser owns decoded identities and enforces the exact depth boundary" {
    const source = try a.dupe(u8, encoded_plist);
    defer a.free(source);
    var catalog = try disk.parseApfsPlist(a, source);
    defer catalog.deinit();
    @memset(source, 'x');
    try strings("A&BC<>\"'", catalog.containers[0].id);
    const at_limit = "<dict><key>unused</key>" ++ "<array>" ** 31 ++ "</array>" ** 31 ++ "</dict>";
    var bounded = try disk.parseApfsPlist(a, at_limit);
    defer bounded.deinit();
    try equal(@as(usize, 0), bounded.containers.len);
    const beyond = "<dict><key>unused</key>" ++ "<array>" ** 32 ++ "</array>" ** 32 ++ "</dict>";
    try std.testing.expectError(error.InvalidPlist, disk.parseApfsPlist(a, beyond));
    for ([_][]const u8{ "<dict><key>x</key><string>&unknown;</string></dict>", "<dict><key>x</key><string>&amp</string></dict>", "<dict><key>x</key><string>&#0;</string></dict>", "<dict><key>x</key><string>&#xD800;</string></dict>", "<dict><key>x</key><string>\x01</string></dict>", "<dict><key>x</key><string>\xff</string></dict>", "< dict/>", "<dict/ >", "<dict x='y'/>", "<plist version='broken'><dict/></plist>", "<dict></ dict>", "<!-- a--b --><dict/>", "<!-->", "<!--->" }) |bad| {
        try std.testing.expectError(error.InvalidPlist, disk.parseApfsPlist(a, bad));
    }
}

fn allocationScenario(allocator: std.mem.Allocator, kind: u8, include: []const u8) !void {
    var f: Fixture = .{};
    switch (kind) {
        0, 4 => {
            var catalog = try disk.parseApfsPlist(allocator, if (kind == 0) plist else encoded_plist);
            defer catalog.deinit();
            try equal(@as(usize, if (kind == 0) 2 else 1), catalog.containers.len);
        },
        1 => {
            const info = try disk.diskInfoWithEnv(allocator, include, f.env());
            try expect(info.total > 0);
        },
        2 => {
            const list = try disk.monitoringDiskListWithEnv(allocator, include, f.env());
            defer {
                for (list) |s| allocator.free(s);
                allocator.free(list);
            }
        },
        3 => {
            const list = try disk.diskListWithEnv(allocator, f.env());
            defer {
                for (list) |m| {
                    allocator.free(m.mountpoint);
                    allocator.free(m.fstype);
                }
                allocator.free(list);
            }
        },
        else => unreachable,
    }
}

test "all allocation failures release parser selection and owned list storage" {
    for (0..5) |kind| try std.testing.checkAllAllocationFailures(a, allocationScenario, .{ @as(u8, @intCast(kind)), "" });
    for (1..3) |kind| try std.testing.checkAllAllocationFailures(a, allocationScenario, .{ @as(u8, @intCast(kind)), "/;/System/Volumes/Data;/Volumes/Macintosh Data" });
}

test "callback OOM propagates without poisoning the disk cache" {
    var f: Fixture = .{};
    var cache: disk.DiskCache = .{};
    f.plist_error = error.OutOfMemory;
    try std.testing.expectError(error.OutOfMemory, disk.cachedDiskInfoWithEnv(&cache, a, "", 0, f.env()));
    try expect(!cache.populated);
    f.plist_error = null;
    const original = try disk.cachedDiskInfoWithEnv(&cache, a, "", 0, f.env());
    f.stat_error = error.OutOfMemory;
    try std.testing.expectError(error.OutOfMemory, disk.cachedDiskInfoWithEnv(&cache, a, "/", 1, f.env()));
    try std.testing.expectError(error.OutOfMemory, disk.cachedDiskInfoWithEnv(&cache, a, "", 30_000, f.env()));
    try equal(original, cache.value);
    try equal(@as(usize, 0), cache.key_len);
    try equal(@as(i64, 0), cache.collected_ms);
    try std.testing.expectError(error.OutOfMemory, disk.diskInfoWithEnv(a, "/", f.env()));
    try std.testing.expectError(error.OutOfMemory, disk.monitoringDiskListWithEnv(a, "/", f.env()));
    try std.testing.expectError(error.OutOfMemory, disk.diskListWithEnv(a, f.env()));
    f.stat_error = null;
    f.plist_error = error.OutOfMemory;
    try std.testing.expectError(error.OutOfMemory, disk.diskInfoWithEnv(a, "", f.env()));
    try std.testing.expectError(error.OutOfMemory, disk.monitoringDiskListWithEnv(a, "", f.env()));
    try std.testing.expectError(error.OutOfMemory, disk.diskListWithEnv(a, f.env()));
    f.plist_error = null;
    f.list_error = error.OutOfMemory;
    try std.testing.expectError(error.OutOfMemory, disk.diskInfoWithEnv(a, "/", f.env()));
    try std.testing.expectError(error.OutOfMemory, disk.diskListWithEnv(a, f.env()));
    f.list_error = null;
    _ = try disk.cachedDiskInfoWithEnv(&cache, a, "/", 2, f.env());
    try equal(@as(u64, 100), cache.value.total);
}

test "partition fallback merges aliases while raw identities remain separate" {
    const entries = [_]disk.MountStat{
        .{ .mountpoint = "/zz", .device = "/dev/disk5s1", .fstype = "hfs", .total_bytes = 10, .free_bytes = 6 },
        .{ .mountpoint = "/aa", .device = "/dev/disk5s1", .fstype = "hfs", .total_bytes = 10, .free_bytes = 4 },
        .{ .mountpoint = "/raw1", .device = "unknown", .fstype = "other", .total_bytes = 3, .free_bytes = 1 },
        .{ .mountpoint = "/raw2", .device = "unknown", .fstype = "other", .total_bytes = 5, .free_bytes = 2 },
    };
    var f: Fixture = .{ .entries = &entries };
    try usage(&f, "", 10, 6);
    try usage(&f, "/zz;/aa;/raw1;/raw2", 18, 11);
    f.reverse = true;
    try usage(&f, "", 10, 6);
    var selected = try disk.selectMounts(a, "", f.env());
    defer selected.deinit();
    try strings("part:/dev/disk5s1", selected.items[0].key);
    try strings("/aa", selected.items[0].display_mountpoint);
}

// Independent native baseline: sum diskutil containers referenced by selected mounts.
fn nativeBaseline(allocator: std.mem.Allocator, include: []const u8) !struct { total: u64, used: u64 } {
    const env = disk.productionEnv();
    const xml = try env.apfs_plist_fn(null, allocator);
    var catalog = try disk.parseApfsPlist(allocator, xml);
    defer catalog.deinit();
    try expect(catalog.containers.len > 0);
    const listed = try env.list_mounts_fn(null, allocator);
    var keys: std.ArrayList([]const u8) = .empty;
    var total: u64 = 0;
    var used: u64 = 0;
    for (listed) |m| {
        if (include.len != 0) {
            if (!std.mem.eql(u8, include, m.mountpoint)) continue;
        } else if (!disk.isPhysicalMount(m.mountpoint, m.fstype, m.device, m.is_local)) continue;
        const parsed = if (std.ascii.eqlIgnoreCase(m.fstype, "apfs")) disk.parseApfsMountDevice(m.device) else null;
        const container = if (parsed) |p| catalog.findForDevice(p) else null;
        const key = if (container) |c| c.id else if (parsed) |p| p.container_dev else m.device;
        var seen = false;
        for (keys.items) |k| {
            if (std.mem.eql(u8, k, key)) seen = true;
        }
        if (seen) continue;
        try keys.append(allocator, key);
        total += if (container) |c| c.ceiling else m.total_bytes;
        used += if (container) |c| c.ceiling -| c.free else m.total_bytes -| m.free_bytes;
    }
    return .{ .total = total, .used = used };
}

test "live macOS basicInfo and snapshot match pre and post diskutil across mode switches" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const allocator = arena.allocator();
    for ([_][]const u8{ "", "/", "" }) |include| {
        const pre = try nativeBaseline(allocator, include);
        const basic = try darwin.basicInfoWithOptions(allocator, .{ .include_mountpoints = include });
        const snapshot = try darwin.snapshot(.{ .include_mountpoints = include });
        const post = try nativeBaseline(allocator, include);
        try expect(basic.disk_total == pre.total or basic.disk_total == post.total);
        try equal(basic.disk_total, snapshot.disk.total);
        // Disk usage can change while native commands execute.
        try expect(snapshot.disk.used >= @min(pre.used, post.used) -| (64 * 1024 * 1024));
        try expect(snapshot.disk.used <= @max(pre.used, post.used) +| (64 * 1024 * 1024));
    }
}
