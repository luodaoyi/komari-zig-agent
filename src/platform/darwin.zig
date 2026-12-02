const common = @import("common.zig");
const bsd_common = @import("bsd_common.zig");
const gpu = @import("gpu.zig");
const std = @import("std");
const netstatic = @import("report_netstatic");
const compat = @import("compat");
const debug = @import("debug");

pub const normalizeNetstatIfaceName = bsd_common.normalizeNetstatIfaceName;
pub const parseNetstatInterfaceNames = bsd_common.parseNetstatInterfaceNames;
pub const parseIfconfigLocalIp = bsd_common.parseIfconfigLocalIp;

var sample_mutex: compat.Mutex = .{};
var previous_network: ?common.NetworkSample = null;

/// macOS collectors for system info, disks, and interfaces.
pub fn basicInfo(allocator: std.mem.Allocator) !common.BasicInfo {
    var info = common.BasicInfo{
        .cpu = .{
            .name = try bsd_common.commandFirstLine(allocator, &.{ "sysctl", "-n", "machdep.cpu.brand_string" }, "Unknown"),
            .architecture = common.normalizeArch(@tagName(@import("builtin").cpu.arch)),
            .cores = @intCast(std.Thread.getCpuCount() catch 1),
            .physical_cores = @intCast(bsd_common.sysctlInt(allocator, "hw.physicalcpu") catch 0),
            .usage = 0.001,
        },
        .os_name = try bsd_common.commandFirstLine(allocator, &.{ "sw_vers", "-productName" }, "macOS"),
        .kernel_version = try bsd_common.commandFirstLine(allocator, &.{ "uname", "-r" }, ""),
        .mem_total = bsd_common.sysctlInt(allocator, "hw.memsize") catch 0,
        .swap_total = (swapInfo(allocator) catch common.MemInfo{}).total,
        .disk_total = (diskInfo(allocator) catch common.DiskInfo{}).total,
        .gpu_name = try gpuName(allocator),
        .virtualization = try virtualization(allocator),
    };
    fillLocalIp(allocator, &info) catch |err| {
        debug.log("darwin local IP collection failed: {s}", .{@errorName(err)});
    };
    return info;
}

pub fn snapshot(options: common.SnapshotOptions) !common.Snapshot {
    return .{
        .cpu = .{ .architecture = common.normalizeArch(@tagName(@import("builtin").cpu.arch)), .cores = @intCast(std.Thread.getCpuCount() catch 1), .usage = cpuUsage(std.heap.page_allocator) catch 0.001 },
        .ram = memInfo(std.heap.page_allocator) catch .{},
        .swap = swapInfo(std.heap.page_allocator) catch .{},
        .load = loadInfo(std.heap.page_allocator) catch .{},
        .disk = diskInfoWithMountpoints(std.heap.page_allocator, options.include_mountpoints) catch .{},
        .network = networkInfoWithOptions(std.heap.page_allocator, options) catch .{},
        .connections = connectionsInfo(std.heap.page_allocator) catch .{},
        .uptime = uptime(std.heap.page_allocator) catch 0,
        .process = processCount(std.heap.page_allocator) catch 0,
    };
}

pub fn diskList(allocator: std.mem.Allocator) ![]common.DiskMount {
    const out = bsd_common.commandOutput(allocator, &.{ "df", "-k", "-P" }) catch |err| {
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
    _ = lines.next();
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        const fs = fields.next() orelse continue;
        if (!std.mem.startsWith(u8, fs, "/dev/")) continue;
        _ = fields.next();
        _ = fields.next();
        _ = fields.next();
        _ = fields.next();
        const mountpoint = fields.next() orelse continue;
        try list.ensureUnusedCapacity(allocator, 1);
        const owned_mountpoint = try allocator.dupe(u8, mountpoint);
        errdefer allocator.free(owned_mountpoint);
        list.appendAssumeCapacity(.{
            .mountpoint = owned_mountpoint,
            .fstype = try allocator.dupe(u8, "apfs"),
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

fn memInfo(allocator: std.mem.Allocator) !common.MemInfo {
    const total = try bsd_common.sysctlInt(allocator, "hw.memsize");
    const out = try bsd_common.commandOutput(allocator, &.{"vm_stat"});
    defer allocator.free(out);
    var page_size: u64 = 4096;
    var free_pages: u64 = 0;
    var inactive_pages: u64 = 0;
    var speculative_pages: u64 = 0;
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "page size of ")) |idx| {
            const start = idx + "page size of ".len;
            var end = start;
            while (end < line.len and std.ascii.isDigit(line[end])) : (end += 1) {}
            page_size = std.fmt.parseInt(u64, line[start..end], 10) catch page_size;
        } else if (std.mem.startsWith(u8, line, "Pages free:")) {
            free_pages = parseVmStatNumber(line);
        } else if (std.mem.startsWith(u8, line, "Pages inactive:")) {
            inactive_pages = parseVmStatNumber(line);
        } else if (std.mem.startsWith(u8, line, "Pages speculative:")) {
            speculative_pages = parseVmStatNumber(line);
        }
    }
    const available = (free_pages + inactive_pages + speculative_pages) * page_size;
    return .{ .total = total, .used = if (total >= available) total - available else 0 };
}

fn parseVmStatNumber(line: []const u8) u64 {
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return 0;
    const raw = std.mem.trim(u8, line[colon + 1 ..], " .\t\r\n");
    return std.fmt.parseInt(u64, raw, 10) catch 0;
}

fn swapInfo(allocator: std.mem.Allocator) !common.MemInfo {
    const out = try bsd_common.commandOutput(allocator, &.{ "sysctl", "-n", "vm.swapusage" });
    defer allocator.free(out);
    return .{ .total = parseSizeAfter(out, "total = "), .used = parseSizeAfter(out, "used = ") };
}

fn parseSizeAfter(text: []const u8, needle: []const u8) u64 {
    const idx = std.mem.indexOf(u8, text, needle) orelse return 0;
    const start = idx + needle.len;
    var end = start;
    while (end < text.len and (std.ascii.isDigit(text[end]) or text[end] == '.')) : (end += 1) {}
    const value = std.fmt.parseFloat(f64, text[start..end]) catch 0;
    const rest = text[end..@min(text.len, end + 2)];
    const mult: f64 = if (std.mem.startsWith(u8, rest, "G")) 1024 * 1024 * 1024 else if (std.mem.startsWith(u8, rest, "M")) 1024 * 1024 else 1;
    return @intFromFloat(value * mult);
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
    var total = common.DiskInfo{};
    var lines = std.mem.splitScalar(u8, out, '\n');
    _ = lines.next();
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        const fs = fields.next() orelse continue;
        if (!std.mem.startsWith(u8, fs, "/dev/")) continue;
        total.total += (std.fmt.parseInt(u64, fields.next() orelse "0", 10) catch 0) * 1024;
        total.used += (std.fmt.parseInt(u64, fields.next() orelse "0", 10) catch 0) * 1024;
    }
    return total;
}

fn networkInfo(allocator: std.mem.Allocator) !common.NetworkInfo {
    return networkInfoWithOptions(allocator, .{});
}

fn networkInfoWithOptions(allocator: std.mem.Allocator, options: common.SnapshotOptions) !common.NetworkInfo {
    const out = try bsd_common.commandOutput(allocator, &.{ "netstat", "-ibn" });
    defer allocator.free(out);
    var current = bsd_common.parseNetstatFiltered(out, options.include_nics, options.exclude_nics);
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
    return .{
        .tcp = countNetstatLines(allocator, &.{ "netstat", "-an", "-p", "tcp" }) catch 0,
        .udp = countNetstatLines(allocator, &.{ "netstat", "-an", "-p", "udp" }) catch 0,
    };
}

fn countNetstatLines(allocator: std.mem.Allocator, argv: []const []const u8) !u64 {
    const out = try bsd_common.commandOutput(allocator, argv);
    defer allocator.free(out);
    var count: u64 = 0;
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, trimmed, "tcp") or std.mem.startsWith(u8, trimmed, "udp")) count += 1;
    }
    return count;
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
    const out = try bsd_common.commandOutput(allocator, &.{ "ps", "-A" });
    defer allocator.free(out);
    var count: u64 = 0;
    var lines = std.mem.splitScalar(u8, out, '\n');
    _ = lines.next();
    while (lines.next()) |line| {
        if (std.mem.trim(u8, line, " \t\r").len != 0) count += 1;
    }
    return count;
}

fn cpuUsage(allocator: std.mem.Allocator) !f64 {
    const out = try bsd_common.commandOutput(allocator, &.{ "top", "-l", "1", "-n", "0" });
    defer allocator.free(out);
    var last_cpu: []const u8 = "";
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "CPU usage:") != null) last_cpu = line;
    }
    const idle_idx = std.mem.indexOf(u8, last_cpu, " idle") orelse return 0.001;
    var start = idle_idx;
    while (start > 0 and (std.ascii.isDigit(last_cpu[start - 1]) or last_cpu[start - 1] == '.')) : (start -= 1) {}
    const idle = std.fmt.parseFloat(f64, last_cpu[start..idle_idx]) catch return 0.001;
    return @max(0.001, 100.0 - idle);
}

fn gpuName(allocator: std.mem.Allocator) ![]const u8 {
    const out = bsd_common.commandOutput(allocator, &.{ "system_profiler", "SPDisplaysDataType" }) catch return allocator.dupe(u8, "Unknown");
    defer allocator.free(out);
    return gpu.allocDarwinNames(allocator, out);
}

fn virtualization(allocator: std.mem.Allocator) ![]const u8 {
    const out = bsd_common.commandFirstLine(allocator, &.{ "sysctl", "-n", "kern.hv_vmm_present" }, "0") catch "0";
    if (std.mem.eql(u8, out, "1")) return allocator.dupe(u8, "virtualized");
    return allocator.dupe(u8, "none");
}
