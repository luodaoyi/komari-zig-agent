//! FreeBSD system collectors with optional ZFS pool capacity.
const common = @import("common.zig");
/// Shared bounded ZFS discovery and test injection types.
pub const zfs = @import("zfs.zig");
const bsd_common = @import("bsd_common.zig");
const gpu = @import("gpu.zig");
const std = @import("std");
const netstatic = @import("report_netstatic");
const compat = @import("compat");
const debug = @import("debug");

pub const normalizeNetstatIfaceName = bsd_common.normalizeNetstatIfaceName;
pub const parseNetstatFiltered = bsd_common.parseNetstatFiltered;
pub const parseNetstatInterfaceNames = bsd_common.parseNetstatInterfaceNames;
pub const parseNetstatInterfaceNamesForTest = bsd_common.parseNetstatInterfaceNames;
pub const parseIfconfigLocalIp = bsd_common.parseIfconfigLocalIp;

var sample_mutex: compat.Mutex = .{};
var network_tracker: compat.net_counter.SpeedTracker = .{};
var previous_cpu: ?common.CpuTimes = null;
var disk_cache: ZfsDiskCache = .{};
const connection_cache_ttl_ms = 5_000;
pub const ConnectionCache = bsd_common.TimedCache(common.ConnectionInfo, connection_cache_ttl_ms);
var connection_cache: ConnectionCache = .{};
var process_cache: bsd_common.TimedCache(u64, 5_000) = .{};

/// FreeBSD collectors for system info, disks, and interfaces.
pub fn basicInfo(allocator: std.mem.Allocator) !common.BasicInfo {
    return basicInfoWithOptions(allocator, .{});
}

/// Collects basic information using mount and pool selection options.
pub fn basicInfoWithOptions(allocator: std.mem.Allocator, options: common.SnapshotOptions) !common.BasicInfo {
    const mem = bsd_common.sysctlIntNative("hw.physmem") catch 0;
    var info: common.BasicInfo = .{
        .cpu = .{
            .name = bsd_common.sysctlStringNative(allocator, "hw.model") catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => try allocator.dupe(u8, "Unknown"),
            },
            .architecture = common.normalizeArch(@tagName(@import("builtin").cpu.arch)),
            .cores = @intCast(std.Thread.getCpuCount() catch 1),
            .physical_cores = @intCast(bsd_common.sysctlIntNative("kern.smp.cores") catch 0),
            .usage = 0.001,
        },
        .os_name = try bsd_common.commandFirstLine(allocator, &.{ "uname", "-sr" }, "FreeBSD"),
        .kernel_version = try bsd_common.commandFirstLine(allocator, &.{ "uname", "-r" }, ""),
        .mem_total = mem,
        .swap_total = swapTotal(allocator) catch 0,
        .disk_total = (diskInfoWithOptions(allocator, options) catch |err| blk: {
            if (err == error.OutOfMemory) return err;
            break :blk common.DiskInfo{};
        }).total,
        .gpu_name = try gpuName(allocator),
        .virtualization = try bsd_common.commandFirstLine(allocator, &.{ "kenv", "smbios.system.product" }, ""),
    };
    fillLocalIp(allocator, &info) catch |err| {
        debug.log("freebsd local IP collection failed: {s}", .{@errorName(err)});
    };
    return info;
}

pub fn snapshot(options: common.SnapshotOptions) !common.Snapshot {
    return .{
        .cpu = .{ .architecture = common.normalizeArch(@tagName(@import("builtin").cpu.arch)), .cores = @intCast(std.Thread.getCpuCount() catch 1), .usage = cpuUsage() catch 0.001 },
        .ram = memInfo() catch .{},
        .swap = .{ .total = swapTotal(std.heap.page_allocator) catch 0 },
        .load = bsd_common.loadInfoNative() catch .{},
        .disk = diskInfoWithOptions(std.heap.page_allocator, options) catch |err| blk: {
            if (err == error.OutOfMemory) return err;
            break :blk .{};
        },
        .network = networkInfoWithOptions(std.heap.page_allocator, options) catch .{},
        .connections = connectionsInfo(std.heap.page_allocator) catch .{},
        .uptime = bsd_common.uptimeNative() catch 0,
        .process = processCount(std.heap.page_allocator) catch 0,
    };
}

pub fn diskList(allocator: std.mem.Allocator) ![]common.DiskMount {
    const out = bsd_common.commandOutput(allocator, &.{ "/sbin/mount", "-p" }) catch |err| {
        if (err == error.OutOfMemory) return err;
        return allocator.alloc(common.DiskMount, 0);
    };
    defer allocator.free(out);
    var list: std.ArrayList(common.DiskMount) = .empty;
    errdefer {
        for (list.items) |disk| {
            allocator.free(disk.mountpoint);
            allocator.free(disk.fstype);
        }
        list.deinit(allocator);
    }
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        _ = fields.next() orelse continue;
        const mountpoint = fields.next() orelse continue;
        const fstype = fields.next() orelse "";
        try list.ensureUnusedCapacity(allocator, 1);
        const owned_mountpoint = try allocator.dupe(u8, mountpoint);
        errdefer allocator.free(owned_mountpoint);
        list.appendAssumeCapacity(.{
            .mountpoint = owned_mountpoint,
            .fstype = try allocator.dupe(u8, fstype),
        });
    }
    return list.toOwnedSlice(allocator);
}

/// Lists the legacy mount selection with pools disabled.
pub fn monitoringDiskList(allocator: std.mem.Allocator, include_mountpoints: []const u8) ![]const []const u8 {
    return monitoringDiskListWithOptions(allocator, .{ .include_mountpoints = include_mountpoints });
}
/// Lists the production selection including optional pool labels.
pub fn monitoringDiskListWithOptions(allocator: std.mem.Allocator, options: common.SnapshotOptions) ![]const []const u8 {
    return monitoringDiskListWithZfsEnv(allocator, options, .{});
}
/// Lists the same selection used by capacity collection with injectable readers.
pub fn monitoringDiskListWithZfsEnv(allocator: std.mem.Allocator, options: common.SnapshotOptions, env: FreebsdDiskEnv) ![]const []const u8 {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const result = try collectDisks(arena.allocator(), options, env, true);
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |label| allocator.free(label);
        out.deinit(allocator);
    }
    for (result.mounts) |mount| {
        try out.ensureUnusedCapacity(allocator, 1);
        out.appendAssumeCapacity(if (options.include_mountpoints.len != 0) try allocator.dupe(u8, mount.mountpoint) else try std.fmt.allocPrint(allocator, "{s} ({s})", .{ mount.mountpoint, mount.fstype }));
    }
    for (result.pools) |pool| {
        try out.ensureUnusedCapacity(allocator, 1);
        out.appendAssumeCapacity(try std.fmt.allocPrint(allocator, "{s} (zfs pool)", .{pool.name}));
    }
    return out.toOwnedSlice(allocator);
}

fn memInfo() !common.MemInfo {
    const total = try bsd_common.sysctlIntNative("hw.physmem");
    const free_pages = try bsd_common.sysctlIntNative("vm.stats.vm.v_free_count");
    const page_size = try bsd_common.sysctlIntNative("hw.pagesize");
    const free = free_pages * page_size;
    return .{ .total = total, .used = if (total >= free) total - free else 0 };
}

/// Injectable FreeBSD mount table, usage, df output and bounded ZFS query.
pub const FreebsdDiskEnv = struct {
    mount_p_fn: *const fn (std.mem.Allocator) anyerror![]u8 = productionMounts,
    mount_usage_fn: *const fn (std.mem.Allocator, []const u8) anyerror!common.DiskInfo = bsd_common.mountedDiskUsage,
    df_fn: *const fn (std.mem.Allocator) anyerror![]u8 = productionDf,
    zfs_env: zfs.ZfsEnv = zfs.productionEnv(),
};
/// Fixed-storage 30-second cache keyed by both mountpoints and pool selection.
pub const ZfsDiskCache = struct {
    mutex: compat.Mutex = .{},
    value: ?common.DiskInfo = null,
    mount_len: usize = 0,
    mount_hash: u64 = 0,
    pool_len: usize = 0,
    pool_hash: u64 = 0,
    timestamp_ms: i64 = 0,
    /// Returns only a fresh value for both exact selection fingerprints.
    pub fn get(self: *const ZfsDiskCache, options: common.SnapshotOptions, now: i64) ?common.DiskInfo {
        if (self.mount_len != options.include_mountpoints.len or self.mount_hash != std.hash.Wyhash.hash(0, options.include_mountpoints) or self.pool_len != options.zfs_pools.len or self.pool_hash != std.hash.Wyhash.hash(0, options.zfs_pools)) return null;
        return if (bsd_common.cacheFresh(now, self.timestamp_ms, 30_000)) self.value else null;
    }
    /// Replaces a successful aggregate without heap allocation.
    pub fn set(self: *ZfsDiskCache, options: common.SnapshotOptions, value: common.DiskInfo, now: i64) void {
        self.value = value;
        self.mount_len = options.include_mountpoints.len;
        self.mount_hash = std.hash.Wyhash.hash(0, options.include_mountpoints);
        self.pool_len = options.zfs_pools.len;
        self.pool_hash = std.hash.Wyhash.hash(0, options.zfs_pools);
        self.timestamp_ms = now;
    }
};
fn productionMounts(allocator: std.mem.Allocator) ![]u8 {
    return bsd_common.commandOutput(allocator, &.{ "/sbin/mount", "-p" });
}
fn productionDf(allocator: std.mem.Allocator) ![]u8 {
    return bsd_common.commandOutput(allocator, &.{ "df", "-k", "-P" });
}
/// Collects or reuses the production mount and pool aggregate.
pub fn diskInfoWithOptions(allocator: std.mem.Allocator, options: common.SnapshotOptions) !common.DiskInfo {
    return cachedDiskInfoWithZfsEnv(&disk_cache, allocator, options, compat.monotonicMilliTimestamp(), .{});
}
/// Caches successful queries only, so a failed command can recover immediately.
pub fn cachedDiskInfoWithZfsEnv(cache: *ZfsDiskCache, allocator: std.mem.Allocator, options: common.SnapshotOptions, now: i64, env: FreebsdDiskEnv) !common.DiskInfo {
    cache.mutex.lock();
    defer cache.mutex.unlock();
    if (cache.get(options, now)) |value| return value;
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const result = try collectDisks(arena.allocator(), options, env, false);
    if (result.cacheable) cache.set(options, result.usage, now);
    return result.usage;
}
/// Collects capacity without a cache using injectable command and usage readers.
pub fn diskInfoWithZfsEnv(allocator: std.mem.Allocator, options: common.SnapshotOptions, env: FreebsdDiskEnv) !common.DiskInfo {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    return (try collectDisks(arena.allocator(), options, env, false)).usage;
}
const MountEntry = struct { mountpoint: []const u8, fstype: []const u8, device: []const u8 };
const DiskCollection = struct { usage: common.DiskInfo = .{}, mounts: []const MountEntry = &.{}, pools: []const zfs.PoolStat = &.{}, cacheable: bool = true };
fn collectDisks(allocator: std.mem.Allocator, options: common.SnapshotOptions, env: FreebsdDiskEnv, labels: bool) !DiskCollection {
    var result: DiskCollection = .{};
    var include = options.include_mountpoints;
    const query = try zfs.queryPools(allocator, options.zfs_pools, env.zfs_env);
    switch (query) {
        .disabled => {},
        .fallback => result.cacheable = false,
        .active => |active| {
            result.pools = active.pools;
            result.usage = active.usage;
            if (include.len == 0) return result;
        },
    }
    var mounts: std.ArrayList(MountEntry) = .empty;
    const bytes: []const u8 = if (!labels and query != .active) "" else env.mount_p_fn(allocator) catch |err| blk: {
        if (err == error.OutOfMemory) return err;
        break :blk "";
    };
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t\r");
        const device = fields.next() orelse continue;
        const path = fields.next() orelse continue;
        try mounts.append(allocator, .{ .device = device, .mountpoint = path, .fstype = fields.next() orelse "" });
    }
    if (query == .active) include = try zfs.independentMountpoints(allocator, include, mounts.items, result.pools);
    if (options.include_mountpoints.len == 0) {
        if (!labels) result.usage = parseDf(try env.df_fn(allocator));
        result.mounts = mounts.items;
        return result;
    }
    var selected: std.ArrayList(MountEntry) = .empty;
    var paths = std.mem.splitScalar(u8, include, ';');
    paths: while (paths.next()) |raw| {
        const path = std.mem.trim(u8, raw, " \t\r\n");
        if (path.len == 0) continue;
        for (selected.items) |mount| if (std.mem.eql(u8, mount.mountpoint, path)) continue :paths;
        const usage: common.DiskInfo = if (labels and query != .active) .{} else env.mount_usage_fn(allocator, path) catch |err| {
            if (err == error.OutOfMemory) return err;
            continue;
        };
        result.usage.total +|= usage.total;
        result.usage.used +|= usage.used;
        try selected.append(allocator, .{ .mountpoint = path, .device = "", .fstype = "" });
    }
    result.mounts = selected.items;
    return result;
}

fn parseDf(out: []const u8) common.DiskInfo {
    var total: common.DiskInfo = .{};
    var lines = std.mem.splitScalar(u8, out, '\n');
    _ = lines.next();
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        const fs = fields.next() orelse continue;
        if (!std.mem.startsWith(u8, fs, "/dev/")) continue;
        const blocks = std.fmt.parseInt(u64, fields.next() orelse "0", 10) catch 0;
        const used = std.fmt.parseInt(u64, fields.next() orelse "0", 10) catch 0;
        total.total += blocks * 1024;
        total.used += used * 1024;
    }
    return total;
}

pub const parseNetstatNicSamples = bsd_common.parseNetstatNicSamples;
pub const freeNicSamples = bsd_common.freeNicSamples;

fn networkInfoWithOptions(allocator: std.mem.Allocator, options: common.SnapshotOptions) !common.NetworkInfo {
    const out = try bsd_common.commandOutput(allocator, &.{ "netstat", "-ibn" });
    defer allocator.free(out);
    const samples = try bsd_common.parseNetstatNicSamples(allocator, out, options.include_nics, options.exclude_nics);
    defer bsd_common.freeNicSamples(allocator, samples);
    sample_mutex.lock();
    defer sample_mutex.unlock();
    const rates = try network_tracker.update(std.heap.page_allocator, samples, compat.monotonicMilliTimestamp(), compat.milliTimestamp(), options.host_proc);
    var current = common.NetworkInfo{ .up = rates.up, .down = rates.down, .totalUp = rates.total_up, .totalDown = rates.total_down };

    if (options.month_rotate != 0) {
        const totals = netstatic.applyMonthlyTotalsFiltered(std.heap.page_allocator, options.month_rotate, options.include_nics, options.exclude_nics);
        current.totalUp = totals.up;
        current.totalDown = totals.down;
    }
    return current;
}

fn cpuUsage() !f64 {
    sample_mutex.lock();
    defer sample_mutex.unlock();
    const current = try cpuTimes();
    const usage = if (previous_cpu) |previous| common.cpuUsagePercent(previous, current) else 0.001;
    previous_cpu = current;
    return if (usage <= 0.001) 0.001 else usage;
}

fn cpuTimes() !common.CpuTimes {
    // kern.cp_time is a C long array even on 32-bit FreeBSD.
    var ticks: [5]c_ulong = undefined;
    var size: usize = @sizeOf(@TypeOf(ticks));
    if (std.c.sysctlbyname("kern.cp_time", &ticks, &size, null, 0) != 0) return error.SysctlFailed;
    if (size != @sizeOf(@TypeOf(ticks))) return error.UnexpectedSysctlSize;
    var total: u64 = 0;
    for (ticks) |value| total += value;
    return .{ .total = total, .idle = ticks[4] };
}

pub fn interfaceList(allocator: std.mem.Allocator, include_nics: []const u8, exclude_nics: []const u8) ![]const []const u8 {
    return bsd_common.interfaceListNative(allocator, include_nics, exclude_nics) catch |err| switch (err) {
        error.GetIfAddrsFailed => blk: {
            debug.log("FreeBSD getifaddrs failed. Listing interfaces with ifconfig.", .{});
            break :blk interfaceListFromIfconfig(allocator, include_nics, exclude_nics);
        },
        else => err,
    };
}

fn interfaceListFromIfconfig(
    allocator: std.mem.Allocator,
    include_nics: []const u8,
    exclude_nics: []const u8,
) ![]const []const u8 {
    const bytes = try bsd_common.commandOutput(allocator, &.{ "ifconfig", "-l" });
    defer allocator.free(bytes);

    var names: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    var fields = std.mem.tokenizeAny(u8, bytes, " \t\r\n");
    while (fields.next()) |name| {
        if (!common.shouldIncludeNetworkInterface(name, include_nics, exclude_nics, .bsd)) continue;
        try names.ensureUnusedCapacity(allocator, 1);
        names.appendAssumeCapacity(try allocator.dupe(u8, name));
    }
    return names.toOwnedSlice(allocator);
}

pub fn localIpFromInterfaces(allocator: std.mem.Allocator, include_nics: []const u8, exclude_nics: []const u8) !common.LocalIpInfo {
    return bsd_common.localIpNative(allocator, include_nics, exclude_nics) catch |err| switch (err) {
        error.GetIfAddrsFailed => blk: {
            debug.log("FreeBSD getifaddrs failed. Reading IP addresses with ifconfig.", .{});
            break :blk localIpFromIfconfig(allocator, include_nics, exclude_nics);
        },
        else => err,
    };
}

fn fillLocalIp(allocator: std.mem.Allocator, info: *common.BasicInfo) !void {
    const local = try localIpFromInterfaces(allocator, "", "");
    info.ipv4 = local.ipv4;
    info.ipv6 = local.ipv6;
}

fn localIpFromIfconfig(allocator: std.mem.Allocator, include_nics: []const u8, exclude_nics: []const u8) !common.LocalIpInfo {
    const out = try bsd_common.commandOutput(allocator, &.{"ifconfig"});
    defer allocator.free(out);
    const parsed = parseIfconfigLocalIp(out, include_nics, exclude_nics);
    const ipv4 = if (parsed.ipv4.len != 0) try allocator.dupe(u8, parsed.ipv4) else "";
    errdefer allocator.free(ipv4);
    return .{
        .ipv4 = ipv4,
        .ipv6 = if (parsed.ipv6.len != 0) try allocator.dupe(u8, parsed.ipv6) else "",
    };
}

fn connectionsInfo(allocator: std.mem.Allocator) !common.ConnectionInfo {
    return collectConnectionsWith(&connection_cache, allocator, countSocketRows);
}

/// Counts TCP and UDP independently, preserving the count when only one succeeds.
pub fn collectConnectionsWith(
    cache: *ConnectionCache,
    allocator: std.mem.Allocator,
    count_fn: *const fn (std.mem.Allocator, []const u8) anyerror!u64,
) !common.ConnectionInfo {
    cache.mutex.lock();
    defer cache.mutex.unlock();

    if (cache.entry) |entry| {
        const now_ms = compat.monotonicMilliTimestamp();
        if (bsd_common.cacheFresh(now_ms, entry.collected_ms, connection_cache_ttl_ms)) {
            return entry.value;
        }
    }

    var tcp_error: ?anyerror = null;
    const tcp: ?u64 = count_fn(allocator, "tcp") catch |err| blk: {
        debug.log("FreeBSD TCP connection count failed: {s}", .{@errorName(err)});
        tcp_error = err;
        break :blk null;
    };
    const udp: ?u64 = count_fn(allocator, "udp") catch |err| blk: {
        debug.log("FreeBSD UDP connection count failed: {s}", .{@errorName(err)});
        if (tcp_error) |first_error| return first_error;
        break :blk null;
    };
    const value: common.ConnectionInfo = .{ .tcp = tcp orelse 0, .udp = udp orelse 0 };
    if (tcp != null and udp != null) {
        cache.entry = .{ .value = value, .collected_ms = compat.monotonicMilliTimestamp() };
    }
    return value;
}

fn countSocketRows(allocator: std.mem.Allocator, protocol: []const u8) !u64 {
    // sockstat uses -P for the protocol and -q to omit the header.
    return countLines(allocator, &.{ "sockstat", "-q", "-4", "-6", "-P", protocol });
}

fn processCount(allocator: std.mem.Allocator) !u64 {
    return process_cache.get(allocator, collectProcessCount);
}

fn collectProcessCount(allocator: std.mem.Allocator) !u64 {
    return processCountNative(allocator) catch |err| switch (err) {
        error.SysctlFailed, error.InvalidProcessRecord => blk: {
            debug.log("FreeBSD process sysctl failed: {s}. Using ps.", .{@errorName(err)});
            break :blk countLines(allocator, &.{ "ps", "-ax", "-o", "pid=" });
        },
        else => err,
    };
}

/// Counts native KERN_PROC_PROC records using each record's ABI-reported size.
pub fn processCountNative(allocator: std.mem.Allocator) !u64 {
    const ctl_kern = 1;
    const kern_proc = 14;
    const kern_proc_proc = 8;
    const mib = [_]c_int{ ctl_kern, kern_proc, kern_proc_proc };
    var size: usize = 0;
    if (std.c.sysctl(&mib, mib.len, null, &size, null, 0) != 0) return error.SysctlFailed;
    const bytes = try allocator.alloc(u8, size);
    defer allocator.free(bytes);
    if (std.c.sysctl(&mib, mib.len, bytes.ptr, &size, null, 0) != 0) return error.SysctlFailed;

    var remaining = bytes[0..size];
    var count: u64 = 0;
    while (remaining.len != 0) : (count += 1) {
        if (remaining.len < @sizeOf(c_int)) return error.InvalidProcessRecord;
        const record_size = std.mem.readInt(u32, remaining[0..4], @import("builtin").cpu.arch.endian());
        if (record_size < @sizeOf(c_int) or record_size > remaining.len) {
            return error.InvalidProcessRecord;
        }
        remaining = remaining[record_size..];
    }
    return count;
}

fn swapTotal(allocator: std.mem.Allocator) !u64 {
    const out = try bsd_common.commandOutput(allocator, &.{ "swapinfo", "-k" });
    defer allocator.free(out);
    var total: u64 = 0;
    var lines = std.mem.splitScalar(u8, out, '\n');
    _ = lines.next();
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        _ = fields.next() orelse continue;
        total += (std.fmt.parseInt(u64, fields.next() orelse "0", 10) catch 0) * 1024;
    }
    return total;
}

fn gpuName(allocator: std.mem.Allocator) ![]const u8 {
    const out = bsd_common.commandOutput(allocator, &.{ "pciconf", "-lv" }) catch return allocator.dupe(u8, "Unknown");
    defer allocator.free(out);
    return gpu.allocFreeBsdNames(allocator, out);
}

fn countLines(allocator: std.mem.Allocator, argv: []const []const u8) !u64 {
    const out = try bsd_common.commandOutput(allocator, argv);
    defer allocator.free(out);
    var count: u64 = 0;
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |line| {
        if (std.mem.trim(u8, line, " \t\r").len != 0) count += 1;
    }
    return count;
}
