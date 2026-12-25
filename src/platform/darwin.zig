const common = @import("common.zig");
const bsd_common = @import("bsd_common.zig");
const gpu = @import("gpu.zig");
const std = @import("std");
const netstatic = @import("report_netstatic");
const compat = @import("compat");
const debug = @import("debug");

pub const freeNicSamples = bsd_common.freeNicSamples;
pub const parseNetstatNicSamples = bsd_common.parseNetstatNicSamples;
pub const normalizeNetstatIfaceName = bsd_common.normalizeNetstatIfaceName;
pub const parseNetstatInterfaceNames = bsd_common.parseNetstatInterfaceNames;
pub const parseIfconfigLocalIp = bsd_common.parseIfconfigLocalIp;

var sample_mutex: compat.Mutex = .{};
var network_tracker: compat.net_counter.SpeedTracker = .{};
var previous_cpu: ?[4]u32 = null;
var disk_cache: bsd_common.DiskCache = .{};
const connection_cache_ttl_ms = 5_000;
pub const ConnectionCache = bsd_common.TimedCache(common.ConnectionInfo, connection_cache_ttl_ms);
var connection_cache: ConnectionCache = .{};
var process_cache: bsd_common.TimedCache(u64, 5_000) = .{};

const host_cpu_load_info = 3;
const host_vm_info64 = 4;

extern "c" fn host_statistics(host: std.c.mach_port_t, flavor: c_int, info: *anyopaque, count: *c_uint) c_int;
extern "c" fn host_statistics64(host: std.c.mach_port_t, flavor: c_int, info: *anyopaque, count: *c_uint) c_int;
extern "c" fn proc_listallpids(buffer: ?*anyopaque, buffer_size: c_int) c_int;

const SwapUsage = extern struct {
    total: u64,
    available: u64,
    used: u64,
    page_size: u32,
    encrypted: c_int,
};

// Layout of Apple's if_msghdr2 and its 4-byte-aligned if_data64.
const InterfaceMessage = extern struct {
    length: u16,
    version: u8,
    kind: u8,
    addrs: c_int,
    flags: c_int,
    index: u16,
    send_queue: [4]c_int,
    data: InterfaceData,
};

const InterfaceData = extern struct {
    attributes: [8]u8,
    mtu: u32,
    metric: u32,
    baudrate: u64 align(4),
    packet_stats: [5]u64 align(4),
    bytes_in: u64 align(4),
    bytes_out: u64 align(4),
    other_stats: [4]u64 align(4),
    timing: [2]u32,
    last_change: [2]i32,
};

comptime {
    std.debug.assert(@sizeOf(InterfaceMessage) == 160);
    std.debug.assert(@offsetOf(InterfaceMessage, "data") == 32);
    std.debug.assert(@offsetOf(InterfaceData, "bytes_in") == 64);
    std.debug.assert(@offsetOf(InterfaceData, "bytes_out") == 72);
}

/// macOS collectors for system info, disks, and interfaces.
pub fn basicInfo(allocator: std.mem.Allocator) !common.BasicInfo {
    var info = common.BasicInfo{
        .cpu = .{
            .name = bsd_common.sysctlStringNative(allocator, "machdep.cpu.brand_string") catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => try allocator.dupe(u8, "Unknown"),
            },
            .architecture = common.normalizeArch(@tagName(@import("builtin").cpu.arch)),
            .cores = @intCast(std.Thread.getCpuCount() catch 1),
            .physical_cores = @intCast(bsd_common.sysctlIntNative("hw.physicalcpu") catch 0),
            .usage = 0.001,
        },
        .os_name = try bsd_common.commandFirstLine(allocator, &.{ "sw_vers", "-productName" }, "macOS"),
        .kernel_version = try bsd_common.commandFirstLine(allocator, &.{ "uname", "-r" }, ""),
        .mem_total = bsd_common.sysctlIntNative("hw.memsize") catch 0,
        .swap_total = (swapInfo() catch common.MemInfo{}).total,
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
        .cpu = .{ .architecture = common.normalizeArch(@tagName(@import("builtin").cpu.arch)), .cores = @intCast(std.Thread.getCpuCount() catch 1), .usage = cpuUsage() catch 0.001 },
        .ram = memInfo() catch .{},
        .swap = swapInfo() catch .{},
        .load = bsd_common.loadInfoNative() catch .{},
        .disk = diskInfoWithMountpoints(std.heap.page_allocator, options.include_mountpoints) catch .{},
        .network = networkInfoWithOptions(std.heap.page_allocator, options) catch .{},
        .connections = connectionsInfo(std.heap.page_allocator) catch .{},
        .uptime = bsd_common.uptimeNative() catch 0,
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

/// Collects physical memory and its current use from Mach.
pub fn memInfo() !common.MemInfo {
    const total = try bsd_common.sysctlIntNative("hw.memsize");
    const page_size = try bsd_common.sysctlIntNative("hw.pagesize");

    // Mach reports the returned size in 32-bit words. Only the first three are read.
    var stats: [40]u32 align(8) = undefined;
    var count: c_uint = stats.len;
    const host = std.c.mach_host_self();
    defer releaseHostPort(host);
    if (host_statistics64(host, host_vm_info64, &stats, &count) != 0 or count < 3) {
        return error.HostVmStatisticsFailed;
    }
    const free_pages = stats[0]; // Includes speculative pages.
    const inactive_pages = stats[2];
    const available = (@as(u64, free_pages) + inactive_pages) * page_size;
    return .{ .total = total, .used = total -| available };
}

fn swapInfo() !common.MemInfo {
    var usage: SwapUsage = undefined;
    var size: usize = @sizeOf(SwapUsage);
    if (std.c.sysctlbyname("vm.swapusage", &usage, &size, null, 0) != 0) return error.SysctlFailed;
    if (size != @sizeOf(SwapUsage)) return error.UnexpectedSysctlSize;
    return .{ .total = usage.total, .used = usage.used };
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

fn networkInfoWithOptions(allocator: std.mem.Allocator, options: common.SnapshotOptions) !common.NetworkInfo {
    const samples = networkSamplesNative(allocator, options) catch |err| switch (err) {
        error.SysctlFailed, error.InvalidRouteMessage => blk: {
            debug.log("Darwin routing sysctl failed: {s}. Using netstat.", .{@errorName(err)});
            const out = try bsd_common.commandOutput(allocator, &.{ "netstat", "-ibn" });
            defer allocator.free(out);
            break :blk try bsd_common.parseNetstatNicSamples(allocator, out, options.include_nics, options.exclude_nics);
        },
        else => return err,
    };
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

/// Collects 64-bit interface byte counters using the Darwin routing sysctl.
pub fn networkTotalsNative(allocator: std.mem.Allocator, options: common.SnapshotOptions) !common.NetworkInfo {
    const samples = try networkSamplesNative(allocator, options);
    defer bsd_common.freeNicSamples(allocator, samples);
    var totals = common.NetworkInfo{};
    for (samples) |sample| {
        totals.totalUp +|= sample.counters.tx;
        totals.totalDown +|= sample.counters.rx;
    }
    return totals;
}

fn networkSamplesNative(allocator: std.mem.Allocator, options: common.SnapshotOptions) ![]compat.net_counter.NicSample {
    const ctl_net = 4;
    const pf_route = std.c.AF.ROUTE;
    const net_rt_iflist2 = 6;
    const mib = [_]c_int{ ctl_net, pf_route, 0, 0, net_rt_iflist2, 0 };
    var size: usize = 0;
    if (std.c.sysctl(&mib, mib.len, null, &size, null, 0) != 0) return error.SysctlFailed;
    const bytes = try allocator.alloc(u8, size);
    defer allocator.free(bytes);
    if (std.c.sysctl(&mib, mib.len, bytes.ptr, &size, null, 0) != 0) return error.SysctlFailed;
    return parseInterfaceMessageSamples(allocator, bytes[0..size], options);
}

/// Parses RTM_IFINFO2 records and returns samples with owned interface names.
pub fn parseInterfaceMessageSamples(allocator: std.mem.Allocator, bytes: []const u8, options: common.SnapshotOptions) ![]compat.net_counter.NicSample {
    const endian = @import("builtin").cpu.arch.endian();
    const rtm_version = 5;
    const rtm_ifinfo2 = 0x12;
    const rta_ifp = 0x10;
    const af_link = 18; // Darwin sockaddr_dl family, independent of the test host.
    const link_header_size = 8;

    var remaining = bytes;
    var samples: std.ArrayList(compat.net_counter.NicSample) = .empty;
    errdefer {
        for (samples.items) |sample| allocator.free(sample.name);
        samples.deinit(allocator);
    }
    while (remaining.len != 0) {
        if (remaining.len < 4) return error.InvalidRouteMessage;
        const length = std.mem.readInt(u16, remaining[0..2], endian);
        if (length < 4 or length > remaining.len) return error.InvalidRouteMessage;
        const message = remaining[0..length];
        remaining = remaining[length..];
        if (message[2] != rtm_version) return error.InvalidRouteMessage;
        if (message[3] != rtm_ifinfo2) continue;
        if (message.len < @sizeOf(InterfaceMessage) + link_header_size) {
            return error.InvalidRouteMessage;
        }
        const status = std.mem.bytesToValue(InterfaceMessage, message[0..@sizeOf(InterfaceMessage)]);
        const link = message[@sizeOf(InterfaceMessage)..];
        // NET_RT_IFLIST2 attaches the interface's sockaddr_dl at RTAX_IFP.
        if (status.addrs != rta_ifp or link[1] != af_link) return error.InvalidRouteMessage;
        const name_length: usize = link[5];
        if (name_length == 0 or link_header_size + name_length > @min(link.len, link[0])) {
            return error.InvalidRouteMessage;
        }
        const name = link[link_header_size..][0..name_length];
        if (!common.shouldIncludeNetworkInterface(name, options.include_nics, options.exclude_nics, .bsd)) continue;
        try samples.ensureUnusedCapacity(allocator, 1);
        samples.appendAssumeCapacity(.{ .name = try allocator.dupe(u8, name), .counters = .{ .rx = status.data.bytes_in, .tx = status.data.bytes_out } });
    }
    return samples.toOwnedSlice(allocator);
}

pub fn interfaceList(allocator: std.mem.Allocator, include_nics: []const u8, exclude_nics: []const u8) ![]const []const u8 {
    return bsd_common.interfaceListNative(allocator, include_nics, exclude_nics);
}

pub fn localIpFromInterfaces(allocator: std.mem.Allocator, include_nics: []const u8, exclude_nics: []const u8) !common.LocalIpInfo {
    return bsd_common.localIpNative(allocator, include_nics, exclude_nics);
}

fn fillLocalIp(allocator: std.mem.Allocator, info: *common.BasicInfo) !void {
    const local = try localIpFromInterfaces(allocator, "", "");
    info.ipv4 = local.ipv4;
    info.ipv6 = local.ipv6;
}

fn connectionsInfo(allocator: std.mem.Allocator) !common.ConnectionInfo {
    return collectConnectionsWith(&connection_cache, allocator, countTcpPcbs, countUdpPcbs);
}

/// Runs the connection collector with injected counters instead of sysctl queries.
pub const collectConnectionsForTest = collectConnectionsWith;

fn collectConnectionsWith(
    cache: *ConnectionCache,
    allocator: std.mem.Allocator,
    tcp_counter: *const fn (std.mem.Allocator) anyerror!u64,
    udp_counter: *const fn (std.mem.Allocator) anyerror!u64,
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
    const tcp: ?u64 = tcp_counter(allocator) catch |err| blk: {
        if (err == error.OutOfMemory) return err;
        tcp_error = err;
        break :blk null;
    };
    const udp: ?u64 = udp_counter(allocator) catch |err| blk: {
        if (err == error.OutOfMemory) return err;
        if (tcp_error) |first_error| return first_error;
        break :blk null;
    };
    const value: common.ConnectionInfo = .{ .tcp = tcp orelse 0, .udp = udp orelse 0 };
    if (tcp != null and udp != null) {
        cache.entry = .{ .value = value, .collected_ms = compat.monotonicMilliTimestamp() };
    }
    return value;
}

fn countTcpPcbs(allocator: std.mem.Allocator) anyerror!u64 {
    return countPcbs(allocator, "net.inet.tcp.pcblist");
}

fn countUdpPcbs(allocator: std.mem.Allocator) anyerror!u64 {
    return countPcbs(allocator, "net.inet.udp.pcblist");
}

fn countPcbs(allocator: std.mem.Allocator, name: [:0]const u8) !u64 {
    var size: usize = 0;
    if (std.c.sysctlbyname(name.ptr, null, &size, null, 0) != 0) return error.SysctlFailed;
    const bytes = try allocator.alloc(u8, size);
    defer allocator.free(bytes);
    if (std.c.sysctlbyname(name.ptr, bytes.ptr, &size, null, 0) != 0) return error.SysctlFailed;

    // The PCB records are prefixed and, for a nonempty snapshot, followed by xinpgen.
    const endian = @import("builtin").cpu.arch.endian();
    if (size < 8) return error.InvalidPcbList;
    const header_size = std.mem.readInt(u32, bytes[0..4], endian);
    if (header_size < 8 or header_size > size) return error.InvalidPcbList;

    var remaining = bytes[header_size..size];
    var count: u64 = 0;
    if (remaining.len == 0) return count;
    while (remaining.len >= header_size) : (count += 1) {
        const length = std.mem.readInt(u32, remaining[0..4], endian);
        if (length == header_size and length == remaining.len) return count;
        if (length <= header_size or length > remaining.len) break;
        remaining = remaining[length..];
    }
    return error.InvalidPcbList;
}

fn processCount(allocator: std.mem.Allocator) !u64 {
    return process_cache.get(allocator, collectProcessCount);
}

fn collectProcessCount(allocator: std.mem.Allocator) !u64 {
    // The null-buffer query includes headroom. Count the PIDs actually returned.
    const capacity = proc_listallpids(null, 0);
    if (capacity <= 0) return error.ProcListFailed;
    const pids = try allocator.alloc(c_int, @intCast(capacity));
    defer allocator.free(pids);
    const buffer_size = std.math.cast(c_int, std.mem.sliceAsBytes(pids).len) orelse
        return error.ProcListTooLarge;
    const count = proc_listallpids(pids.ptr, buffer_size);
    if (count <= 0 or count >= capacity) return error.ProcListFailed;
    return @intCast(count);
}

/// Samples Mach CPU ticks and reports the busy percentage since the previous sample.
pub fn cpuUsage() !f64 {
    sample_mutex.lock();
    defer sample_mutex.unlock();

    var ticks: [4]u32 = undefined;
    var count: c_uint = ticks.len;
    const host = std.c.mach_host_self();
    defer releaseHostPort(host);
    if (host_statistics(host, host_cpu_load_info, &ticks, &count) != 0 or count != ticks.len) {
        return error.HostCpuStatisticsFailed;
    }

    const previous = previous_cpu orelse ticks;
    previous_cpu = ticks;
    var total: u64 = 0;
    for (ticks, previous) |current, before| total += current -% before;
    const idle = ticks[2] -% previous[2];
    return @max(0.001, common.cpuUsagePercent(.{ .total = 0, .idle = 0 }, .{
        .total = total,
        .idle = idle,
    }));
}

fn releaseHostPort(host: std.c.mach_port_t) void {
    const status = std.c.mach_port_deallocate(std.c.mach_task_self(), host);
    if (status != 0) debug.log("mach_port_deallocate failed: {d}", .{status});
}

fn gpuName(allocator: std.mem.Allocator) ![]const u8 {
    const out = bsd_common.commandOutput(allocator, &.{ "system_profiler", "SPDisplaysDataType" }) catch return allocator.dupe(u8, "Unknown");
    defer allocator.free(out);
    return gpu.allocDarwinNames(allocator, out);
}

fn virtualization(allocator: std.mem.Allocator) ![]const u8 {
    const present = bsd_common.sysctlIntNative("kern.hv_vmm_present") catch 0;
    return allocator.dupe(u8, if (present == 1) "virtualized" else "none");
}
