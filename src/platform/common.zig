//! Shared data models and helpers for platform collectors.

const std = @import("std");
const compat = @import("compat");

pub const net_counter = compat.net_counter;

pub const CpuInfo = struct {
    name: []const u8 = "Unknown",
    architecture: []const u8 = "unknown",
    cores: u32 = 1,
    physical_cores: u32 = 0,
    usage: f64 = 0.001,
};

pub const MemInfo = struct {
    total: u64 = 0,
    used: u64 = 0,
};

pub const LoadInfo = struct {
    load1: f64 = 0,
    load5: f64 = 0,
    load15: f64 = 0,
};

pub const DiskInfo = struct {
    total: u64 = 0,
    used: u64 = 0,
};

pub const DiskMount = struct {
    mountpoint: []const u8,
    fstype: []const u8,
};

pub const SnapshotOptions = struct {
    include_nics: []const u8 = "",
    exclude_nics: []const u8 = "",
    include_mountpoints: []const u8 = "",
    /// Optional case-sensitive ZFS pool selection, or wildcard for all pools.
    zfs_pools: []const u8 = "",
    month_rotate: i32 = 0,
    enable_gpu: bool = false,
    host_proc: []const u8 = "",
    cgroup_cpu: bool = false,
    memory_include_cache: bool = false,
    memory_report_raw_used: bool = false,
};

pub const NetworkInfo = struct {
    up: u64 = 0,
    down: u64 = 0,
    totalUp: u64 = 0,
    totalDown: u64 = 0,
};

pub const ConnectionInfo = struct {
    tcp: u64 = 0,
    udp: u64 = 0,
};

pub const BasicInfo = struct {
    cpu: CpuInfo = .{},
    os_name: []const u8 = "unknown",
    kernel_version: []const u8 = "",
    ipv4: []const u8 = "",
    ipv6: []const u8 = "",
    mem_total: u64 = 0,
    swap_total: u64 = 0,
    disk_total: u64 = 0,
    gpu_name: []const u8 = "",
    virtualization: []const u8 = "",
};

pub const LocalIpInfo = struct {
    ipv4: []const u8 = "",
    ipv6: []const u8 = "",
};

pub const Snapshot = struct {
    cpu: CpuInfo = .{},
    ram: MemInfo = .{},
    swap: MemInfo = .{},
    load: LoadInfo = .{},
    disk: DiskInfo = .{},
    network: NetworkInfo = .{},
    connections: ConnectionInfo = .{},
    uptime: u64 = 0,
    process: u64 = 0,
    gpu_json: []const u8 = "",
    message: []const u8 = "",
};

pub const NetworkSample = struct {
    total_up: u64,
    total_down: u64,
    timestamp_ms: i64,
    host_proc: ?[]const u8 = null, // Set by the Linux collector.
    include_nics: []const u8,
    exclude_nics: []const u8,
};

pub const CpuTimes = struct {
    idle: u64,
    total: u64,
};

pub fn networkSampleMatches(previous: NetworkSample, options: SnapshotOptions) bool {
    if (previous.host_proc) |path| {
        if (!std.mem.eql(u8, path, options.host_proc)) return false;
    }
    return std.mem.eql(u8, previous.include_nics, options.include_nics) and
        std.mem.eql(u8, previous.exclude_nics, options.exclude_nics);
}

pub fn perSecond(current: u64, previous: u64, elapsed_ms: u64) u64 {
    if (current <= previous or elapsed_ms == 0) return 0;
    return net_counter.ratePerSecondWidened(current - previous, elapsed_ms);
}

pub fn normalizeArch(arch: []const u8) []const u8 {
    if (std.mem.eql(u8, arch, "x86_64")) return "amd64";
    if (std.mem.eql(u8, arch, "aarch64")) return "arm64";
    if (std.mem.eql(u8, arch, "x86")) return "386";
    if (std.mem.eql(u8, arch, "i386")) return "386";
    if (std.mem.eql(u8, arch, "loongarch64")) return "loong64";
    return arch;
}

pub fn cpuUsagePercent(previous: CpuTimes, current: CpuTimes) f64 {
    if (current.total <= previous.total or current.idle < previous.idle) return 0.001;
    const total_delta = current.total - previous.total;
    const idle_delta = current.idle - previous.idle;
    if (total_delta < idle_delta) return 0.001;
    return (@as(f64, @floatFromInt(total_delta - idle_delta)) / @as(f64, @floatFromInt(total_delta))) * 100.0;
}

pub const NetworkInterfacePolicy = enum { linux, bsd, windows };

pub fn shouldIncludeNetworkInterface(name: []const u8, include_nics: []const u8, exclude_nics: []const u8, policy: NetworkInterfacePolicy) bool {
    const excluded_prefixes = [_][]const u8{ "br", "cni", "docker", "podman", "flannel", "lo", "veth", "virbr", "vmbr", "tap", "fwbr", "fwpr" };
    for (&excluded_prefixes) |prefix| {
        const excluded = if (policy == .windows)
            std.ascii.startsWithIgnoreCase(name, prefix)
        else
            std.mem.startsWith(u8, name, prefix);
        if (excluded) return false;
    }
    if (policy == .windows and std.ascii.indexOfIgnoreCase(name, "loopback") != null) return false;
    const syntax: compat.NicListSyntax = switch (policy) {
        .linux => .comma_glob,
        .bsd => .comma_exact,
        .windows => .semicolon_glob,
    };
    if (include_nics.len != 0) return compat.csvMatches(include_nics, name, syntax);
    if (exclude_nics.len != 0 and compat.csvMatches(exclude_nics, name, syntax)) return false;
    return true;
}

pub fn diskUsageFromDf(output: []const u8, block_size: u64) !DiskInfo {
    var lines = std.mem.splitScalar(u8, output, '\n');
    _ = lines.next();
    const data = lines.next() orelse return error.BadDfOutput;
    var fields = std.mem.tokenizeAny(u8, data, " \t");
    _ = fields.next() orelse return error.BadDfOutput;
    const total = try std.fmt.parseInt(u64, fields.next() orelse return error.BadDfOutput, 10);
    const used = try std.fmt.parseInt(u64, fields.next() orelse return error.BadDfOutput, 10);
    return .{ .total = total * block_size, .used = used * block_size };
}
