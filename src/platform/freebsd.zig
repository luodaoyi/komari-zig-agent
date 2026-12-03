const common = @import("common.zig");
const bsd_common = @import("bsd_common.zig");
const gpu = @import("gpu.zig");
const std = @import("std");
const netstatic = @import("report_netstatic");
const compat = @import("compat");
const debug = @import("debug");

pub const normalizeNetstatIfaceName = bsd_common.normalizeNetstatIfaceName;
pub const parseNetstatFiltered = bsd_common.parseNetstatFiltered;
pub const parseNetstatInterfaceNames = bsd_common.parseNetstatInterfaceNames;
pub const parseIfconfigLocalIp = bsd_common.parseIfconfigLocalIp;

var sample_mutex: compat.Mutex = .{};
var previous_network: ?common.NetworkSample = null;
var previous_cpu: ?common.CpuTimes = null;
var disk_cache: bsd_common.DiskCache = .{};
const connection_cache_ttl_ms = 5_000;
pub const ConnectionCache = bsd_common.TimedCache(common.ConnectionInfo, connection_cache_ttl_ms);
var connection_cache: ConnectionCache = .{};
var process_cache: bsd_common.TimedCache(u64, 5_000) = .{};

/// FreeBSD collectors for system info, disks, and interfaces.
pub fn basicInfo(allocator: std.mem.Allocator) !common.BasicInfo {
    const mem = bsd_common.sysctlIntNative("hw.physmem") catch 0;
    var info = common.BasicInfo{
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
        .disk_total = (diskInfo(allocator) catch common.DiskInfo{}).total,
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
        .disk = diskInfoWithMountpoints(std.heap.page_allocator, options.include_mountpoints) catch .{},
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

pub fn monitoringDiskList(allocator: std.mem.Allocator, include_mountpoints: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |item| allocator.free(item);
        out.deinit(allocator);
    }
    if (include_mountpoints.len != 0) {
        var mounts = std.mem.splitScalar(u8, include_mountpoints, ';');
        while (mounts.next()) |raw| {
            const mountpoint = std.mem.trim(u8, raw, " \t\r\n");
            if (mountpoint.len == 0) continue;
            try out.ensureUnusedCapacity(allocator, 1);
            out.appendAssumeCapacity(try allocator.dupe(u8, mountpoint));
        }
        return out.toOwnedSlice(allocator);
    }
    const disks = try diskList(allocator);
    defer {
        for (disks) |disk| {
            allocator.free(disk.mountpoint);
            allocator.free(disk.fstype);
        }
        allocator.free(disks);
    }
    for (disks) |disk| {
        try out.ensureUnusedCapacity(allocator, 1);
        out.appendAssumeCapacity(try std.fmt.allocPrint(allocator, "{s} ({s})", .{ disk.mountpoint, disk.fstype }));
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

fn diskInfo(allocator: std.mem.Allocator) !common.DiskInfo {
    return diskInfoWithMountpoints(allocator, "");
}

fn diskInfoWithMountpoints(allocator: std.mem.Allocator, include_mountpoints: []const u8) !common.DiskInfo {
    return disk_cache.get(allocator, include_mountpoints, collectDiskInfo);
}

fn collectDiskInfo(allocator: std.mem.Allocator, include_mountpoints: []const u8) !common.DiskInfo {
    if (include_mountpoints.len != 0) {
        var total = common.DiskInfo{};
        var mounts = std.mem.splitScalar(u8, include_mountpoints, ';');
        while (mounts.next()) |raw_mount| {
            const mountpoint = std.mem.trim(u8, raw_mount, " \t\r\n");
            if (mountpoint.len == 0) continue;
            const usage = bsd_common.mountedDiskUsage(allocator, mountpoint) catch continue;
            total.total += usage.total;
            total.used += usage.used;
        }
        return total;
    }
    const out = try bsd_common.commandOutput(allocator, &.{ "df", "-k", "-P" });
    defer allocator.free(out);
    return parseDf(out);
}

fn parseDf(out: []const u8) common.DiskInfo {
    var total = common.DiskInfo{};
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

fn networkInfoWithOptions(allocator: std.mem.Allocator, options: common.SnapshotOptions) !common.NetworkInfo {
    const out = try bsd_common.commandOutput(allocator, &.{ "netstat", "-ibn" });
    defer allocator.free(out);
    var current = parseNetstatFiltered(out, options.include_nics, options.exclude_nics);
    sample_mutex.lock();
    defer sample_mutex.unlock();
    const now_ms = compat.monotonicMilliTimestamp();

    if (previous_network) |previous| {
        if (common.networkSampleMatches(previous, options)) {
            const elapsed_ms: u64 = @intCast(@max(now_ms - previous.timestamp_ms, 0));
            current.up = common.perSecond(current.totalUp, previous.total_up, elapsed_ms);
            current.down = common.perSecond(current.totalDown, previous.total_down, elapsed_ms);
        }
    }
    previous_network = .{
        .total_up = current.totalUp,
        .total_down = current.totalDown,
        .timestamp_ms = now_ms,
        .include_nics = options.include_nics,
        .exclude_nics = options.exclude_nics,
    };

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
