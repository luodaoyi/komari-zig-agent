//! Linux filesystem mount discovery, Btrfs qgroup integration, deduplication, and disk caching.
const std = @import("std");
const common = @import("common.zig");
const compat = @import("compat");
const linux = @import("linux.zig");
const btrfs_quota = @import("linux_btrfs_quota.zig");
const MountEntry = btrfs_quota.MountEntry;
/// Shared optional ZFS pool discovery.
pub const zfs = @import("zfs.zig");

/// Injectable paths and statfs reader shared by production collection and fixtures.
pub const DiskEnv = struct {
    zfs_env: zfs.ZfsEnv = zfs.productionEnv(),
    mountinfo_path: ?[]const u8 = "/proc/self/mountinfo",
    mounts_path: ?[]const u8 = "/proc/mounts",
    btrfs_sysfs_root: []const u8 = "/sys/fs/btrfs",
    statfs_fn: *const fn (ctx: ?*const anyopaque, allocator: std.mem.Allocator, mountpoint: []const u8, df_map: *?std.StringHashMap(common.DiskInfo)) anyerror!common.DiskInfo = productionStatfs,
    statfs_ctx: ?*const anyopaque = null,
};

/// A 30-second aggregate cache, keyed by the requested mountpoint selection.
pub const DiskCache = struct {
    key: ?struct { len: usize, hash: u64 } = null,
    zfs_key: struct { len: usize = 0, hash: u64 = 0 } = .{},
    value: common.DiskInfo = .{},
    timestamp_ms: i64 = 0,
    /// Returns a sample only when its selection matches and its TTL has not elapsed.
    pub fn get(self: DiskCache, include_mountpoints: []const u8, now_ms: i64) ?common.DiskInfo {
        return self.getWithOptions(.{ .include_mountpoints = include_mountpoints }, now_ms);
    }
    /// Looks up both mountpoint and pool selections without allocating.
    pub fn getWithOptions(self: DiskCache, options: common.SnapshotOptions, now_ms: i64) ?common.DiskInfo {
        const key = self.key orelse return null;
        if (key.len != options.include_mountpoints.len or key.hash != std.hash.Wyhash.hash(0, options.include_mountpoints)) return null;
        if (self.zfs_key.len != options.zfs_pools.len or self.zfs_key.hash != std.hash.Wyhash.hash(0, options.zfs_pools)) return null;
        return if (linux.cacheFresh(now_ms, self.timestamp_ms, 30_000)) self.value else null;
    }
    /// Replaces the sample after successful collection.
    pub fn set(self: *DiskCache, include_mountpoints: []const u8, value: common.DiskInfo, now_ms: i64) void {
        self.setWithOptions(.{ .include_mountpoints = include_mountpoints }, value, now_ms);
    }
    /// Stores the aggregate under both selection keys.
    pub fn setWithOptions(self: *DiskCache, options: common.SnapshotOptions, value: common.DiskInfo, now_ms: i64) void {
        self.* = .{ .key = .{ .len = options.include_mountpoints.len, .hash = std.hash.Wyhash.hash(0, options.include_mountpoints) }, .zfs_key = .{ .len = options.zfs_pools.len, .hash = std.hash.Wyhash.hash(0, options.zfs_pools) }, .value = value, .timestamp_ms = now_ms };
    }
};
var disk_cache: DiskCache = .{};
var disk_cache_mutex: compat.Mutex = .{};

/// Collects or reuses the production disk aggregate.
pub fn cachedDiskInfo(include_mountpoints: []const u8) !common.DiskInfo {
    return cachedDiskInfoWithOptions(.{ .include_mountpoints = include_mountpoints });
}
/// Collects or reuses a production aggregate keyed by mounts and ZFS pools.
pub fn cachedDiskInfoWithOptions(options: common.SnapshotOptions) !common.DiskInfo {
    disk_cache_mutex.lock();
    defer disk_cache_mutex.unlock();
    return cachedDiskInfoWithZfsEnv(&disk_cache, options, compat.monotonicMilliTimestamp(), .{});
}
/// Compatibility name for the mountpoint-aware production cache.
pub const cachedDiskInfoWithMountpoints = cachedDiskInfo;
/// Exercises the same cache path with an isolated environment and clock.
pub fn cachedDiskInfoWithEnv(cache: *DiskCache, include_mountpoints: []const u8, now_ms: i64, env: DiskEnv) !common.DiskInfo {
    return cachedDiskInfoWithZfsEnv(cache, .{ .include_mountpoints = include_mountpoints }, now_ms, env);
}
/// Exercises dual-key caching, leaving failed ZFS queries uncached for recovery.
pub fn cachedDiskInfoWithZfsEnv(cache: *DiskCache, options: common.SnapshotOptions, now_ms: i64, env: DiskEnv) !common.DiskInfo {
    if (cache.getWithOptions(options, now_ms)) |value| return value;
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const result = try collect(arena.allocator(), options, env);
    if (result.cacheable) cache.setWithOptions(options, result.usage, now_ms);
    return result.usage;
}
/// Aggregates the default production selection.
pub fn diskInfo() !common.DiskInfo {
    return diskInfoWithMountpoints("");
}
/// Aggregates a production selection without using the cache.
pub fn diskInfoWithMountpoints(include_mountpoints: []const u8) !common.DiskInfo {
    return diskInfoWithEnv(std.heap.page_allocator, include_mountpoints, .{});
}

fn readMounts(allocator: std.mem.Allocator, env: DiskEnv) ![]MountEntry {
    if (env.mountinfo_path) |path| {
        const bytes = compat.readFileAlloc(allocator, path, 1024 * 1024) catch |err| {
            if (err == error.OutOfMemory) return err;
            return readLegacyMounts(allocator, env.mounts_path);
        };
        defer allocator.free(bytes);
        return btrfs_quota.parseMountinfo(allocator, bytes);
    }
    return readLegacyMounts(allocator, env.mounts_path);
}
fn readLegacyMounts(allocator: std.mem.Allocator, path: ?[]const u8) ![]MountEntry {
    const bytes = compat.readFileAlloc(allocator, path orelse return allocator.alloc(MountEntry, 0), 1024 * 1024) catch |err| {
        if (err == error.OutOfMemory) return err;
        return allocator.alloc(MountEntry, 0);
    };
    defer allocator.free(bytes);
    return parseMounts(allocator, bytes);
}
fn parseMounts(allocator: std.mem.Allocator, bytes: []const u8) ![]MountEntry {
    var mountinfo: std.ArrayList(u8) = .empty;
    defer mountinfo.deinit(allocator);
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t\r");
        const device = fields.next() orelse continue;
        const mountpoint = fields.next() orelse continue;
        const fstype = fields.next() orelse continue;
        const opts = fields.next() orelse continue;
        compat.appendPrint(allocator, &mountinfo, "0 0 0:0 / {s} rw - {s} {s} {s}\n", .{ mountpoint, fstype, device, opts }) catch return error.OutOfMemory;
    }
    return btrfs_quota.parseMountinfo(allocator, mountinfo.items);
}
const Selection = struct {
    mount: MountEntry,
    key: []const u8,
    usage: common.DiskInfo,
    btrfs_device: ?[]const u8 = null,
    btrfs_major_minor: ?[]const u8 = null,
    btrfs_fsid: ?[]const u8 = null,
    is_qgroup: bool = false,
};
fn preferred(a: Selection, b: Selection) bool {
    return a.usage.total > b.usage.total or (a.usage.total == b.usage.total and
        (a.mount.mountpoint.len < b.mount.mountpoint.len or (a.mount.mountpoint.len == b.mount.mountpoint.len and std.mem.order(u8, a.mount.mountpoint, b.mount.mountpoint) == .lt)));
}
fn selectMounts(allocator: std.mem.Allocator, mounts: []const MountEntry, include: []const u8, env: DiskEnv) ![]Selection {
    var out: std.ArrayList(Selection) = .empty;
    var df_map: ?std.StringHashMap(common.DiskInfo) = null;
    defer if (df_map) |*map| map.deinit();
    var explicit = std.mem.splitScalar(u8, include, ';');
    var index: usize = 0;
    while (true) {
        var mount: MountEntry = undefined;
        if (include.len == 0) {
            if (index == mounts.len) break;
            mount = mounts[index];
            index += 1;
            if (!isPhysicalMount(mount.mountpoint, mount.fstype, mount.device)) continue;
        } else {
            const raw = explicit.next() orelse break;
            const path = btrfs_quota.normalizeMountpoint(std.mem.trim(u8, raw, " \t\r\n")) orelse continue;
            mount = .{ .major_minor = "", .mountpoint = path, .device = "", .fstype = "" };
            for (mounts) |candidate| {
                if (std.mem.eql(u8, path, candidate.mountpoint)) {
                    mount = candidate;
                    break;
                }
            }
            var repeated = false;
            for (out.items) |item| {
                if (std.mem.eql(u8, path, item.mount.mountpoint)) {
                    repeated = true;
                    break;
                }
            }
            if (repeated) continue;
        }
        const usage = env.statfs_fn(env.statfs_ctx, allocator, mount.mountpoint, &df_map) catch |err| {
            if (err == error.OutOfMemory) return err;
            continue;
        };
        const is_btrfs = std.ascii.eqlIgnoreCase(mount.fstype, "btrfs");
        var item: Selection = .{
            .mount = mount,
            .usage = usage,
            .key = if (include.len == 0) diskDeviceKey(mount.device, mount.fstype) else mount.mountpoint,
            .btrfs_device = if (is_btrfs and mount.device.len != 0) diskDeviceKey(mount.device, mount.fstype) else null,
            .btrfs_major_minor = if (is_btrfs and mount.major_minor.len != 0 and !std.mem.eql(u8, mount.major_minor, "0:0")) mount.major_minor else null,
        };
        // Propagate allocator OOM from resolve() while keeping missing/invalid quotas optional.
        if (try btrfs_quota.resolve(std.heap.page_allocator, env.btrfs_sysfs_root, mount, usage)) |quota| {
            defer std.heap.page_allocator.free(quota.fsid);
            item.usage = quota.usage;
            item.btrfs_fsid = try allocator.dupe(u8, quota.fsid);
            item.key = try std.fmt.allocPrint(allocator, "btrfs-qgroup:{s}:{d}", .{ quota.fsid, quota.subvolid });
            item.is_qgroup = true;
        } else if (is_btrfs) {
            if (try btrfs_quota.identifyFsid(allocator, env.btrfs_sysfs_root, mount)) |fsid| {
                item.btrfs_fsid = fsid;
                if (include.len == 0) item.key = try std.fmt.allocPrint(allocator, "btrfs-pool:{s}", .{fsid});
            }
        }
        for (out.items) |*existing| {
            if (!std.mem.eql(u8, item.key, existing.key)) continue;
            if (preferred(item, existing.*)) existing.* = item;
            break;
        } else try out.append(allocator, item);
    }
    // Never sum a full-pool statfs fallback alongside per-subvolume qgroup entries
    // from the same Btrfs device; keep the full-pool fallback when any sibling lacks quota.
    var kept: usize = 0;
    for (out.items) |item| {
        var shadowed = false;
        if (item.is_qgroup) {
            for (out.items) |other| {
                if (other.is_qgroup or !std.ascii.eqlIgnoreCase(other.mount.fstype, "btrfs")) continue;
                const same_pool = if (item.btrfs_fsid != null and other.btrfs_fsid != null)
                    std.mem.eql(u8, item.btrfs_fsid.?, other.btrfs_fsid.?)
                else blk: {
                    const same_dev = item.btrfs_device != null and other.btrfs_device != null and std.mem.eql(u8, item.btrfs_device.?, other.btrfs_device.?);
                    const same_mm = item.btrfs_major_minor != null and other.btrfs_major_minor != null and std.mem.eql(u8, item.btrfs_major_minor.?, other.btrfs_major_minor.?);
                    break :blk same_dev or same_mm;
                };
                if (same_pool) {
                    shadowed = true;
                    break;
                }
            }
        }
        if (!shadowed) {
            out.items[kept] = item;
            kept += 1;
        }
    }
    out.items.len = kept;
    return out.toOwnedSlice(allocator);
}

/// Aggregates exactly the mounts selected for monitoring, including active qgroup deduplication.
pub fn diskInfoWithEnv(allocator: std.mem.Allocator, include_mountpoints: []const u8, env: DiskEnv) !common.DiskInfo {
    return diskInfoWithZfsEnv(allocator, .{ .include_mountpoints = include_mountpoints }, env);
}
/// Aggregates pools and independent mounts with injectable discovery.
pub fn diskInfoWithZfsEnv(allocator: std.mem.Allocator, options: common.SnapshotOptions, env: DiskEnv) !common.DiskInfo {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    return (try collect(arena.allocator(), options, env)).usage;
}
const Collection = struct { usage: common.DiskInfo = .{}, selected: []const Selection = &.{}, pools: []const zfs.PoolStat = &.{}, cacheable: bool = true };
fn collect(allocator: std.mem.Allocator, options: common.SnapshotOptions, env: DiskEnv) !Collection {
    var result: Collection = .{};
    const query = try zfs.queryPools(allocator, options.zfs_pools, env.zfs_env);
    var include = options.include_mountpoints;
    const mounts: []const MountEntry = if (query == .active and include.len == 0) &.{} else try readMounts(allocator, env);
    switch (query) {
        .disabled => {},
        .fallback => result.cacheable = false,
        .active => |active| {
            result.pools = active.pools;
            result.usage = active.usage;
            if (include.len == 0) return result;
            include = try zfs.independentMountpoints(allocator, include, mounts, active.pools);
            if (include.len == 0) return result;
        },
    }
    result.selected = try selectMounts(allocator, mounts, include, env);
    for (result.selected) |item| {
        result.usage.total +|= item.usage.total;
        result.usage.used +|= item.usage.used;
    }
    return result;
}
/// Lists decoded visible mountpoints and filesystem types from /proc/mounts.
pub fn diskList(allocator: std.mem.Allocator) ![]common.DiskMount {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const mounts = try readLegacyMounts(arena.allocator(), "/proc/mounts");
    var out: std.ArrayList(common.DiskMount) = .empty;
    errdefer {
        for (out.items) |m| {
            allocator.free(m.mountpoint);
            allocator.free(m.fstype);
        }
        out.deinit(allocator);
    }
    for (mounts) |mount| {
        try out.ensureUnusedCapacity(allocator, 1);
        const path = try allocator.dupe(u8, mount.mountpoint);
        errdefer allocator.free(path);
        out.appendAssumeCapacity(.{ .mountpoint = path, .fstype = try allocator.dupe(u8, mount.fstype) });
    }
    return out.toOwnedSlice(allocator);
}
/// Lists the production disk selection in deterministic mount-table order.
pub fn monitoringDiskList(allocator: std.mem.Allocator, include_mountpoints: []const u8) ![]const []const u8 {
    return monitoringDiskListWithEnv(allocator, include_mountpoints, .{});
}
/// Lists the same selection used by diskInfoWithEnv, with injectable discovery.
pub fn monitoringDiskListWithEnv(allocator: std.mem.Allocator, include_mountpoints: []const u8, env: DiskEnv) ![]const []const u8 {
    return monitoringDiskListWithZfsEnv(allocator, .{ .include_mountpoints = include_mountpoints }, env);
}
/// Lists production pool and mount selections using snapshot options.
pub fn monitoringDiskListWithOptions(allocator: std.mem.Allocator, options: common.SnapshotOptions) ![]const []const u8 {
    return monitoringDiskListWithZfsEnv(allocator, options, .{});
}
/// Lists exactly the same pool and mount selection used for aggregate capacity.
pub fn monitoringDiskListWithZfsEnv(allocator: std.mem.Allocator, options: common.SnapshotOptions, env: DiskEnv) ![]const []const u8 {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const result = try collect(arena.allocator(), options, env);
    const mounts = try formatSelection(allocator, result.selected, options.include_mountpoints.len != 0);
    defer allocator.free(mounts);
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (mounts) |mount| allocator.free(mount);
        for (out.items[@min(mounts.len, out.items.len)..]) |pool| allocator.free(pool);
        out.deinit(allocator);
    }
    try out.ensureTotalCapacity(allocator, mounts.len + result.pools.len);
    out.appendSliceAssumeCapacity(mounts);
    for (result.pools) |pool| out.appendAssumeCapacity(try std.fmt.allocPrint(allocator, "{s} (zfs pool)", .{pool.name}));
    return out.toOwnedSlice(allocator);
}
fn formatSelection(allocator: std.mem.Allocator, selected: []const Selection, explicit: bool) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |item| allocator.free(item);
        out.deinit(allocator);
    }
    for (selected) |item| {
        try out.ensureUnusedCapacity(allocator, 1);
        out.appendAssumeCapacity(if (explicit) try allocator.dupe(u8, item.mount.mountpoint) else try std.fmt.allocPrint(allocator, "{s} ({s})", .{ item.mount.mountpoint, item.mount.fstype }));
    }
    return out.toOwnedSlice(allocator);
}
/// Parses legacy mount fixtures without touching statfs or sysfs.
pub const monitoringDiskListFromMountsForTest = monitoringDiskListFromMounts;
fn monitoringDiskListFromMounts(allocator: std.mem.Allocator, bytes: []const u8) ![]const []const u8 {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const env: DiskEnv = .{ .btrfs_sysfs_root = "", .statfs_fn = zeroStatfs };
    return formatSelection(allocator, try selectMounts(scratch, try parseMounts(scratch, bytes), "", env), false);
}
fn zeroStatfs(_: ?*const anyopaque, _: std.mem.Allocator, _: []const u8, _: *?std.StringHashMap(common.DiskInfo)) anyerror!common.DiskInfo {
    return .{};
}
fn productionStatfs(_: ?*const anyopaque, allocator: std.mem.Allocator, mountpoint: []const u8, df_map: *?std.StringHashMap(common.DiskInfo)) anyerror!common.DiskInfo {
    return diskUsageForMount(allocator, mountpoint, df_map);
}

const LinuxFsId = extern struct {
    val: [2]i32 = .{ 0, 0 },
};
const LinuxStatfs = extern struct {
    f_type: c_ulong = 0,
    f_bsize: c_ulong = 0,
    // ARM statfs64 excludes the trailing padding of the natural EABI layout.
    f_blocks: u64 align(@alignOf(c_ulong)) = 0,
    f_bfree: u64 align(@alignOf(c_ulong)) = 0,
    f_bavail: u64 align(@alignOf(c_ulong)) = 0,
    f_files: u64 align(@alignOf(c_ulong)) = 0,
    f_ffree: u64 align(@alignOf(c_ulong)) = 0,
    f_fsid: LinuxFsId = .{},
    f_namelen: c_ulong = 0,
    f_frsize: c_ulong = 0,
    f_flags: c_ulong = 0,
    f_spare: [4]c_ulong = .{0} ** 4,
};
/// Returns the device identity, collapsing ZFS datasets to their pool.
pub fn diskDeviceKey(device: []const u8, fstype: []const u8) []const u8 {
    if (std.ascii.eqlIgnoreCase(fstype, "zfs")) {
        return device[0 .. std.mem.indexOfScalar(u8, device, '/') orelse device.len];
    }
    return device;
}
/// Applies the established Linux physical-mount exclusions.
pub fn isPhysicalMount(mountpoint_raw: []const u8, fstype_raw: []const u8, device: []const u8) bool {
    if (std.mem.eql(u8, mountpoint_raw, "/")) return true;
    const mountpoint = mountpoint_raw;
    if (std.mem.eql(u8, mountpoint, "/usr/lib/os-release")) return false;
    if (std.mem.eql(u8, mountpoint, "/app/auto-discovery.json")) return false;
    const excluded_mounts = [_][]const u8{
        "/tmp", "/var/tmp", "/dev", "/run", "/var/lib/containers", "/var/lib/docker", "/proc", "/sys", "/sys/fs/cgroup", "/etc/resolv.conf", "/etc/host", "/nix/store",
    };
    for (&excluded_mounts) |prefix| {
        if (std.mem.eql(u8, mountpoint, prefix) or std.mem.startsWith(u8, mountpoint, prefix)) return false;
    }
    const fstype = fstype_raw;
    if (std.ascii.eqlIgnoreCase(fstype, "fuseblk")) return true;
    if (std.ascii.eqlIgnoreCase(fstype, "autofs") and !std.mem.startsWith(u8, device, "/dev/")) return false;
    const excluded_fs = [_][]const u8{
        "tmpfs", "devtmpfs", "udev", "nfs", "cifs", "smb", "vboxsf", "9p", "fuse", "overlay", "proc", "devpts", "sysfs", "cgroup", "mqueue", "hugetlbfs", "debugfs", "binfmt_misc", "securityfs",
    };
    for (&excluded_fs) |excluded| {
        if (std.ascii.eqlIgnoreCase(fstype, excluded) or startsWithIgnoreCase(fstype, excluded)) return false;
    }
    if (std.mem.startsWith(u8, device, "/dev/loop")) return false;
    return true;
}
fn startsWithIgnoreCase(value: []const u8, prefix: []const u8) bool {
    return value.len >= prefix.len and std.ascii.eqlIgnoreCase(value[0..prefix.len], prefix);
}
fn diskUsageMapFromDf(allocator: std.mem.Allocator) !std.StringHashMap(common.DiskInfo) {
    const output = try linux.commandOutput(allocator, &.{ "df", "-P", "-B1" });
    defer allocator.free(output);
    return parseDfOutput(allocator, output);
}
pub const diskUsageForMountForTest = diskUsageForMount;
pub const diskBytesForTest = diskBytes;

fn diskUsageForMount(allocator: std.mem.Allocator, mountpoint: []const u8, df_map: *?std.StringHashMap(common.DiskInfo)) !common.DiskInfo {
    if (diskUsageNative(mountpoint)) |usage| return usage else |_| {}
    if (df_map.* == null) {
        df_map.* = diskUsageMapFromDf(allocator) catch std.StringHashMap(common.DiskInfo).init(allocator);
    }
    if (df_map.*) |*map| {
        if (map.get(mountpoint)) |usage| return usage;
    }
    return mountedDiskUsage(allocator, mountpoint);
}
fn diskUsageNative(mountpoint: []const u8) !common.DiskInfo {
    if (@import("builtin").os.tag != .linux) return error.NativeDiskUnsupported;
    const arch = @import("builtin").cpu.arch;
    const use_statfs64 = switch (arch) {
        .x86, .arm, .armeb, .thumb, .thumbeb => true,
        else => false,
    };
    if (!use_statfs64 and @sizeOf(usize) != 8) return error.NativeDiskUnsupported;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_z = try std.fmt.bufPrintZ(&path_buf, "{s}", .{mountpoint});
    var stat: LinuxStatfs = .{};
    const rc = if (use_statfs64) rc: {
        comptime {
            std.debug.assert(@sizeOf(LinuxStatfs) == 84);
            std.debug.assert(@offsetOf(LinuxStatfs, "f_frsize") == 60);
        }
        break :rc std.os.linux.syscall3(
            .statfs64,
            @intFromPtr(path_z.ptr),
            @sizeOf(LinuxStatfs),
            @intFromPtr(&stat),
        );
    } else std.os.linux.syscall2(.statfs, @intFromPtr(path_z.ptr), @intFromPtr(&stat));
    // 必须用 compat.rawErrno：statfs 是裸系统调用（返回 usize），而 std.posix.errno
    // 的 `rc == -1` 判断对 usize 恒为 false，失败会被误判为 SUCCESS，进而把未初始化
    // 的 stat 当成真实磁盘数据上报。详见 compat/posix.zig 的 rawErrno 注释。
    if (compat.rawErrno(rc) != .SUCCESS) return error.StatfsFailed;
    const block_size: u64 = if (stat.f_frsize != 0) @intCast(stat.f_frsize) else @intCast(stat.f_bsize);
    if (block_size == 0) return error.BadStatfsOutput;
    const total = diskBytes(stat.f_blocks, block_size);
    const free = diskBytes(stat.f_bfree, block_size);
    return .{
        .total = total,
        .used = if (total >= free) total - free else 0,
    };
}
fn diskBytes(blocks: u64, block_size: u64) u64 {
    return std.math.mul(u64, blocks, block_size) catch std.math.maxInt(u64);
}
/// Parses byte-based df output into allocator-owned mountpoint usage.
pub fn parseDfOutput(allocator: std.mem.Allocator, output: []const u8) !std.StringHashMap(common.DiskInfo) {
    var map: std.StringHashMap(common.DiskInfo) = .init(allocator);
    var lines = std.mem.splitScalar(u8, output, '\n');
    _ = lines.next();
    while (lines.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \t\r");
        if (line.len == 0) continue;
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        _ = fields.next() orelse continue;
        const total_text = fields.next() orelse continue;
        const used_text = fields.next() orelse continue;
        _ = fields.next() orelse continue;
        _ = fields.next() orelse continue;
        const mountpoint = std.mem.trim(u8, fields.rest(), " \t");
        if (mountpoint.len == 0) continue;
        const total = std.fmt.parseInt(u64, total_text, 10) catch continue;
        const used = std.fmt.parseInt(u64, used_text, 10) catch continue;
        try map.put(try allocator.dupe(u8, mountpoint), .{ .total = total, .used = used });
    }
    return map;
}
fn mountedDiskUsage(allocator: std.mem.Allocator, mountpoint: []const u8) !common.DiskInfo {
    const output = try linux.commandOutput(allocator, &.{ "df", "-P", "-B1", mountpoint });
    defer allocator.free(output);
    return common.diskUsageFromDf(output, 1);
}
