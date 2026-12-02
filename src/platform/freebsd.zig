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

/// FreeBSD collectors for system info, disks, and interfaces.
pub fn basicInfo(allocator: std.mem.Allocator) !common.BasicInfo {
    const mem = bsd_common.sysctlInt(std.heap.page_allocator, "hw.physmem") catch 0;
    var info = common.BasicInfo{
        .cpu = .{
            .name = try bsd_common.commandFirstLine(allocator, &.{ "sysctl", "-n", "hw.model" }, "Unknown"),
            .architecture = common.normalizeArch(@tagName(@import("builtin").cpu.arch)),
            .cores = @intCast(std.Thread.getCpuCount() catch 1),
            .physical_cores = @intCast(bsd_common.sysctlInt(std.heap.page_allocator, "kern.smp.cores") catch 0),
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
        .cpu = .{ .architecture = common.normalizeArch(@tagName(@import("builtin").cpu.arch)), .cores = @intCast(std.Thread.getCpuCount() catch 1), .usage = cpuUsage(std.heap.page_allocator) catch 0.001 },
        .ram = memInfo() catch .{},
        .swap = .{ .total = swapTotal(std.heap.page_allocator) catch 0 },
        .load = loadInfo(std.heap.page_allocator) catch .{},
        .disk = diskInfoWithMountpoints(std.heap.page_allocator, options.include_mountpoints) catch .{},
        .network = networkInfoWithOptions(std.heap.page_allocator, options) catch .{},
        .connections = connectionsInfo(std.heap.page_allocator) catch .{},
        .uptime = uptime(std.heap.page_allocator) catch 0,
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
    const total = try bsd_common.sysctlInt(std.heap.page_allocator, "hw.physmem");
    const free = (bsd_common.sysctlInt(std.heap.page_allocator, "vm.stats.vm.v_free_count") catch 0) * (bsd_common.sysctlInt(std.heap.page_allocator, "hw.pagesize") catch 4096);
    return .{ .total = total, .used = if (total >= free) total - free else 0 };
}

fn loadInfo(allocator: std.mem.Allocator) !common.LoadInfo {
    const out = try bsd_common.commandOutput(allocator, &.{ "sysctl", "-n", "vm.loadavg" });
    defer allocator.free(out);
    var fields = std.mem.tokenizeAny(u8, out, " {}\t\n");
    return .{
        .load1 = std.fmt.parseFloat(f64, fields.next() orelse "0") catch 0,
        .load5 = std.fmt.parseFloat(f64, fields.next() orelse "0") catch 0,
        .load15 = std.fmt.parseFloat(f64, fields.next() orelse "0") catch 0,
    };
}

fn diskInfo(allocator: std.mem.Allocator) !common.DiskInfo {
    return diskInfoWithMountpoints(allocator, "");
}

fn diskInfoWithMountpoints(allocator: std.mem.Allocator, include_mountpoints: []const u8) !common.DiskInfo {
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

fn networkInfo(allocator: std.mem.Allocator) !common.NetworkInfo {
    return networkInfoWithOptions(allocator, .{});
}

fn networkInfoWithOptions(allocator: std.mem.Allocator, options: common.SnapshotOptions) !common.NetworkInfo {
    const out = try bsd_common.commandOutput(allocator, &.{ "netstat", "-ibn" });
    defer allocator.free(out);
    var current = parseNetstatFiltered(out, options.include_nics, options.exclude_nics);
    const now_ms = compat.milliTimestamp();

    sample_mutex.lock();
    defer sample_mutex.unlock();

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

fn cpuUsage(allocator: std.mem.Allocator) !f64 {
    const current = try cpuTimes(allocator);
    sample_mutex.lock();
    defer sample_mutex.unlock();
    const usage = if (previous_cpu) |previous| common.cpuUsagePercent(previous, current) else 0.001;
    previous_cpu = current;
    return if (usage <= 0.001) 0.001 else usage;
}

fn cpuTimes(allocator: std.mem.Allocator) !common.CpuTimes {
    const out = try bsd_common.commandOutput(allocator, &.{ "sysctl", "-n", "kern.cp_time" });
    defer allocator.free(out);
    var fields = std.mem.tokenizeAny(u8, out, " \t\r\n");
    var vals: [5]u64 = .{0} ** 5;
    var i: usize = 0;
    while (fields.next()) |field| : (i += 1) {
        if (i >= vals.len) break;
        vals[i] = std.fmt.parseInt(u64, field, 10) catch 0;
    }
    var total: u64 = 0;
    for (vals) |v| total += v;
    return .{ .total = total, .idle = vals[4] };
}

pub fn interfaceList(allocator: std.mem.Allocator, include_nics: []const u8, exclude_nics: []const u8) ![]const []const u8 {
    const out_bytes = bsd_common.commandOutput(allocator, &.{ "netstat", "-ibn" }) catch return allocator.alloc([]const u8, 0);
    defer allocator.free(out_bytes);
    return parseNetstatInterfaceNames(allocator, out_bytes, include_nics, exclude_nics);
}

pub fn localIpFromInterfaces(allocator: std.mem.Allocator, include_nics: []const u8, exclude_nics: []const u8) !common.LocalIpInfo {
    return localIpFromIfconfig(allocator, include_nics, exclude_nics);
}

fn fillLocalIp(allocator: std.mem.Allocator, info: *common.BasicInfo) !void {
    const local = try localIpFromInterfaces(allocator, "", "");
    info.ipv4 = local.ipv4;
    info.ipv6 = local.ipv6;
}

fn localIpFromIfconfig(allocator: std.mem.Allocator, include_nics: []const u8, exclude_nics: []const u8) !common.LocalIpInfo {
    const out = bsd_common.commandOutput(allocator, &.{"ifconfig"}) catch return .{};
    defer allocator.free(out);
    const parsed = parseIfconfigLocalIp(out, include_nics, exclude_nics);
    return .{
        .ipv4 = if (parsed.ipv4.len != 0) try allocator.dupe(u8, parsed.ipv4) else "",
        .ipv6 = if (parsed.ipv6.len != 0) try allocator.dupe(u8, parsed.ipv6) else "",
    };
}

fn connectionsInfo(allocator: std.mem.Allocator) !common.ConnectionInfo {
    const tcp = countLines(allocator, &.{ "sockstat", "-4", "-6", "-P", "tcp" }) catch 0;
    const udp = countLines(allocator, &.{ "sockstat", "-4", "-6", "-P", "udp" }) catch 0;
    return .{ .tcp = tcp, .udp = udp };
}

fn uptime(allocator: std.mem.Allocator) !u64 {
    const out = try bsd_common.commandOutput(allocator, &.{ "sysctl", "-n", "kern.boottime" });
    defer allocator.free(out);
    const sec_pos = std.mem.indexOf(u8, out, "sec = ") orelse return 0;
    var fields = std.mem.tokenizeAny(u8, out[sec_pos + 6 ..], ", ");
    const boot = try std.fmt.parseInt(i64, fields.next() orelse "0", 10);
    const now = compat.unixTimestamp();
    return if (now > boot) @intCast(now - boot) else 0;
}

fn processCount(allocator: std.mem.Allocator) !u64 {
    return countLines(allocator, &.{ "ps", "-ax", "-o", "pid=" });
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
