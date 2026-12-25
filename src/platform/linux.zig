const std = @import("std");
const common = @import("common.zig");
const gpu = @import("gpu.zig");
const netstatic = @import("report_netstatic");
const compat = @import("compat");
const debug = @import("debug");
/// Container-root CPU accounting shared with fixture tests.
pub const cgroup_cpu = @import("linux_cgroup_cpu.zig");
/// Snapshot options type re-exported for isolated sampler tests.
pub const SnapshotOptions = common.SnapshotOptions;

const safe_command_path = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/opt/rocm/bin";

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

var sample_mutex: compat.Mutex = .{};
var cache_mutex: compat.Mutex = .{};
var executable_cache_mutex: compat.Mutex = .{};
var network_tracker: compat.net_counter.SpeedTracker = .{};
pub const networkTrackerForTest = if (@import("builtin").is_test) &network_tracker else {};
// Keep parser fixtures in one module so shared platform files have a single owner.
pub const NetworkParsersForTest = if (@import("builtin").is_test) struct {
    pub const bsd = @import("bsd_common.zig");
    pub const darwin = @import("darwin.zig");
    pub const windows = @import("windows.zig");
} else struct {};
var previous_cpu: ?CpuSample = null;
var cgroup_cpu_tracker: cgroup_cpu.Tracker = .{};
var cached_disk: ?CachedDiskSample = null;
var cached_connections: ?CachedConnectionsSample = null;
var cached_process: ?CachedProcessSample = null;
var cached_gpu: ?CachedGpuReport = null;
var executable_cache: [8]ExecutableCacheEntry = @splat(.{});
var cached_cpu_cores = std.atomic.Value(u32).init(0);
const unknown_cpu_physical_cores = std.math.maxInt(u32);
var cached_cpu_physical_cores = std.atomic.Value(u32).init(unknown_cpu_physical_cores);

const disk_cache_ttl_ms: u64 = 30 * 1000;
const connections_cache_ttl_ms: u64 = 5 * 1000;
const process_cache_ttl_ms: u64 = 5 * 1000;
const executable_cache_ttl_ms: u64 = 5_000;
const gpu_positive_ttl_ms: u64 = 5_000;
const gpu_negative_ttl_ms: u64 = 60_000;

const ExecutableCacheEntry = struct {
    name: [255]u8 = undefined,
    name_len: usize = 0,
    directory: ?[]const u8 = null,
    timestamp_ms: i64 = 0,
};

const CachedGpuReport = struct {
    value: []const u8,
    timestamp_ms: i64,

    pub fn get(
        self: CachedGpuReport,
        allocator: std.mem.Allocator,
        now_ms: i64,
    ) !?[]const u8 {
        const ttl_ms = if (self.value.len == 0) gpu_negative_ttl_ms else gpu_positive_ttl_ms;
        if (!cacheFresh(now_ms, self.timestamp_ms, ttl_ms)) return null;
        if (self.value.len == 0) return "";
        return try allocator.dupe(u8, self.value);
    }
};

pub const CachedGpuReportForTest = CachedGpuReport;

const CacheKey = struct {
    len: usize,
    hash: u64,
};

/// Linux collectors and parsers for system snapshots and filters.
pub const cpuUsagePercent = common.cpuUsagePercent;
pub const perSecond = common.perSecond;
pub const normalizeArch = common.normalizeArch;
pub const globMatch = compat.globMatch;
pub const CpuStat = common.CpuTimes;

pub fn shouldIncludeNetworkInterface(name: []const u8, include_nics: []const u8, exclude_nics: []const u8) bool {
    return common.shouldIncludeNetworkInterface(name, include_nics, exclude_nics, .linux);
}

const CpuSample = struct {
    stat: CpuStat,
    host_proc_key: CacheKey,
};

const CachedDiskSample = struct {
    key: CacheKey,
    value: common.DiskInfo,
    timestamp_ms: i64,
};

const CachedConnectionsSample = struct {
    key: CacheKey,
    value: common.ConnectionInfo,
    timestamp_ms: i64,
};

const CachedProcessSample = struct {
    key: CacheKey,
    value: u64,
    timestamp_ms: i64,
};

pub fn basicInfo(allocator: std.mem.Allocator) !common.BasicInfo {
    var info = common.BasicInfo{
        .cpu = .{
            .name = try cpuName(allocator),
            .architecture = normalizeArch(@tagName(@import("builtin").cpu.arch)),
            .cores = try cpuCoreCount(),
            .physical_cores = try cpuPhysicalCoreCount(),
            .usage = 0.001,
        },
        .os_name = try osName(allocator),
        .kernel_version = try readFirstLine(allocator, "/proc/sys/kernel/osrelease"),
        .mem_total = (try memInfo()).total,
        .swap_total = (try swapInfo()).total,
        .disk_total = (try diskInfo()).total,
        .gpu_name = try gpuName(allocator),
        .virtualization = try virtualization(allocator),
    };
    fillLocalIp(allocator, &info) catch |err| {
        debug.log("linux local IP collection failed: {s}", .{@errorName(err)});
    };
    return info;
}

pub fn snapshot(options: common.SnapshotOptions) !common.Snapshot {
    const mem_swap = try memAndSwapInfoWithOptions(options);
    const cores = try cpuCoreCount();
    return .{
        .cpu = .{ .architecture = normalizeArch(@tagName(@import("builtin").cpu.arch)), .cores = cores, .usage = cpuUsageWithOptions(options, cores) },
        .ram = mem_swap.ram,
        .swap = mem_swap.swap,
        .load = try loadInfo(options.host_proc),
        .disk = try cachedDiskInfoWithMountpoints(options.include_mountpoints),
        .network = networkInfo(options) catch .{},
        .connections = try cachedConnectionsInfo(options.host_proc),
        .uptime = try uptime(options.host_proc),
        .process = try cachedProcessCount(options.host_proc),
        .gpu_json = if (options.enable_gpu) gpuReportJson(std.heap.page_allocator) catch "" else "",
    };
}

fn cpuCoreCount() !u32 {
    const cached = cached_cpu_cores.load(.acquire);
    if (cached != 0) return cached;
    const count: u32 = @intCast(try std.Thread.getCpuCount());
    cached_cpu_cores.store(count, .release);
    return count;
}

fn cpuPhysicalCoreCount() !u32 {
    const cached = cached_cpu_physical_cores.load(.acquire);
    if (cached != unknown_cpu_physical_cores) return cached;

    const count = cpuPhysicalCoreCountFromProcCpuInfo() catch 0;
    cached_cpu_physical_cores.store(count, .release);
    return count;
}

fn cpuPhysicalCoreCountFromProcCpuInfo() !u32 {
    const bytes = compat.readFileAlloc(std.heap.page_allocator, "/proc/cpuinfo", 256 * 1024) catch return 0;
    defer std.heap.page_allocator.free(bytes);
    return parseCpuPhysicalCoreCountFromCpuInfo(std.heap.page_allocator, bytes) catch 0;
}

const CpuCorePair = struct {
    physical_id: []const u8,
    core_id: []const u8,
};

const CpuPackageCoreCount = struct {
    physical_id: []const u8,
    cpu_cores: u32,
};

fn parseCpuPhysicalCoreCountFromCpuInfo(allocator: std.mem.Allocator, bytes: []const u8) !u32 {
    var pairs: std.ArrayList(CpuCorePair) = .empty;
    defer {
        for (pairs.items) |pair| {
            allocator.free(pair.physical_id);
            allocator.free(pair.core_id);
        }
        pairs.deinit(allocator);
    }

    var packages: std.ArrayList(CpuPackageCoreCount) = .empty;
    defer {
        for (packages.items) |pkg| allocator.free(pkg.physical_id);
        packages.deinit(allocator);
    }

    var current_physical_id: ?[]const u8 = null;
    var current_core_id: ?[]const u8 = null;
    var current_cpu_cores: ?u32 = null;
    var saw_physical_id = false;

    defer {
        if (current_physical_id) |id| allocator.free(id);
        if (current_core_id) |id| allocator.free(id);
    }

    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \t\r");
        if (line.len == 0) {
            try flushCpuInfoSection(allocator, &pairs, &packages, &current_physical_id, &current_core_id, &current_cpu_cores);
            continue;
        }

        const idx = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const key = std.mem.trim(u8, line[0..idx], " \t");
        const value = std.mem.trim(u8, line[idx + 1 ..], " \t");
        if (value.len == 0) continue;

        if (std.ascii.eqlIgnoreCase(key, "physical id")) {
            if (current_physical_id) |id| allocator.free(id);
            current_physical_id = try allocator.dupe(u8, value);
            saw_physical_id = true;
            continue;
        }

        if (std.ascii.eqlIgnoreCase(key, "core id")) {
            if (current_core_id) |id| allocator.free(id);
            current_core_id = try allocator.dupe(u8, value);
            continue;
        }

        if (std.ascii.eqlIgnoreCase(key, "cpu cores")) {
            current_cpu_cores = std.fmt.parseInt(u32, value, 10) catch null;
        }
    }

    try flushCpuInfoSection(allocator, &pairs, &packages, &current_physical_id, &current_core_id, &current_cpu_cores);

    if (pairs.items.len != 0) return @intCast(pairs.items.len);
    if (packages.items.len != 0 and (saw_physical_id or packages.items.len == 1)) {
        var total: u32 = 0;
        for (packages.items) |pkg| total = total +| pkg.cpu_cores;
        return total;
    }
    return 0;
}

fn flushCpuInfoSection(
    allocator: std.mem.Allocator,
    pairs: *std.ArrayList(CpuCorePair),
    packages: *std.ArrayList(CpuPackageCoreCount),
    current_physical_id: *?[]const u8,
    current_core_id: *?[]const u8,
    current_cpu_cores: *?u32,
) !void {
    const physical_id = current_physical_id.* orelse "";
    if (current_physical_id.* != null and current_core_id.* != null) {
        const core_id = current_core_id.*.?;
        if (!cpuCorePairExists(pairs.items, physical_id, core_id)) {
            try pairs.append(allocator, .{
                .physical_id = try allocator.dupe(u8, physical_id),
                .core_id = try allocator.dupe(u8, core_id),
            });
        }
    }

    if (current_cpu_cores.*) |cpu_cores| {
        if (cpu_cores != 0) try upsertCpuPackageCoreCount(allocator, packages, physical_id, cpu_cores);
    }

    if (current_physical_id.*) |id| allocator.free(id);
    if (current_core_id.*) |id| allocator.free(id);
    current_physical_id.* = null;
    current_core_id.* = null;
    current_cpu_cores.* = null;
}

fn cpuCorePairExists(pairs: []const CpuCorePair, physical_id: []const u8, core_id: []const u8) bool {
    for (pairs) |pair| {
        if (std.mem.eql(u8, pair.physical_id, physical_id) and std.mem.eql(u8, pair.core_id, core_id)) return true;
    }
    return false;
}

fn upsertCpuPackageCoreCount(
    allocator: std.mem.Allocator,
    packages: *std.ArrayList(CpuPackageCoreCount),
    physical_id: []const u8,
    cpu_cores: u32,
) !void {
    for (packages.items) |*pkg| {
        if (std.mem.eql(u8, pkg.physical_id, physical_id)) {
            if (cpu_cores > pkg.cpu_cores) pkg.cpu_cores = cpu_cores;
            return;
        }
    }

    try packages.append(allocator, .{
        .physical_id = try allocator.dupe(u8, physical_id),
        .cpu_cores = cpu_cores,
    });
}

pub fn parseOsReleaseName(allocator: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    var id_value: ?[]const u8 = null;
    var it = std.mem.splitScalar(u8, bytes, '\n');
    while (it.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \t\r");
        if (std.mem.startsWith(u8, line, "PRETTY_NAME=")) {
            const value = trimOsReleaseValue(line["PRETTY_NAME=".len..]);
            if (value.len != 0) return allocator.dupe(u8, value);
        }
        if (std.mem.startsWith(u8, line, "ID=")) {
            const value = trimOsReleaseValue(line["ID=".len..]);
            if (value.len != 0) id_value = value;
        }
    }
    if (id_value) |value| return allocator.dupe(u8, value);
    return allocator.dupe(u8, "Linux");
}

fn trimOsReleaseValue(value: []const u8) []const u8 {
    return std.mem.trim(u8, value, " \t\r\"");
}

fn osName(allocator: std.mem.Allocator) ![]const u8 {
    if (try detectAndroid(allocator)) |name| return name;
    if (try detectProxmoxVE(allocator)) |name| return name;
    if (try detectSynology(allocator)) |name| return name;
    if (try detectFnOS(allocator)) |name| return name;

    const bytes = compat.readFileAlloc(allocator, "/etc/os-release", 64 * 1024) catch return allocator.dupe(u8, "Linux");
    defer allocator.free(bytes);
    return parseOsReleaseName(allocator, bytes);
}

fn detectFnOS(allocator: std.mem.Allocator) !?[]const u8 {
    if (fileExists("/usr/trim/BUILD_VERSION")) {
        const version = try readFirstLine(allocator, "/usr/trim/BUILD_VERSION");
        defer allocator.free(version);
        const trimmed = std.mem.trim(u8, version, " \t\r\n");
        if (trimmed.len != 0) return try std.fmt.allocPrint(allocator, "fnOS {s}", .{trimmed});
    }
    if (dirExists("/usr/trim")) return try allocator.dupe(u8, "fnOS");
    return null;
}

fn detectSynology(allocator: std.mem.Allocator) !?[]const u8 {
    const files = [_][]const u8{ "/etc/synoinfo.conf", "/etc.defaults/synoinfo.conf" };
    for (&files) |path| {
        if (!fileExists(path)) continue;
        if (try parseSynologyInfo(allocator, path)) |name| return name;
    }
    if (dirExists("/usr/syno")) return try allocator.dupe(u8, "Synology DSM");
    return null;
}

fn parseSynologyInfo(allocator: std.mem.Allocator, path: []const u8) !?[]const u8 {
    const bytes = compat.readFileAlloc(allocator, path, 64 * 1024) catch return null;
    defer allocator.free(bytes);
    return parseSynologyInfoBytes(allocator, bytes);
}

pub fn parseSynologyInfoBytes(allocator: std.mem.Allocator, bytes: []const u8) !?[]const u8 {
    var unique: []const u8 = "";
    var udc: []const u8 = "";
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \t\r\n");
        if (std.mem.startsWith(u8, line, "unique=")) unique = std.mem.trim(u8, line["unique=".len..], "\"");
        if (std.mem.startsWith(u8, line, "udc_check_state=")) udc = std.mem.trim(u8, line["udc_check_state=".len..], "\"");
    }
    if (unique.len == 0 or std.mem.indexOf(u8, unique, "synology_") == null) return null;
    const last = std.mem.lastIndexOfScalar(u8, unique, '_') orelse return null;
    const model_raw = unique[last + 1 ..];
    if (model_raw.len == 0) return null;
    const model = try std.ascii.allocUpperString(allocator, model_raw);
    defer allocator.free(model);
    if (udc.len != 0) return try std.fmt.allocPrint(allocator, "Synology {s} DSM {s}", .{ model, udc });
    return try std.fmt.allocPrint(allocator, "Synology {s} DSM", .{model});
}

fn detectProxmoxVE(allocator: std.mem.Allocator) !?[]const u8 {
    const output = commandOutput(allocator, &.{"pveversion"}) catch return null;
    defer allocator.free(output);
    var version: []const u8 = "";
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \t\r\n");
        if (!std.mem.startsWith(u8, line, "pve-manager/")) continue;
        const rest = line["pve-manager/".len..];
        const end = std.mem.indexOfAny(u8, rest, "~ \t\r\n") orelse rest.len;
        version = rest[0..end];
        break;
    }
    const codename = try osReleaseField(allocator, "VERSION_CODENAME");
    defer allocator.free(codename);
    if (version.len != 0 and codename.len != 0) return try std.fmt.allocPrint(allocator, "Proxmox VE {s} ({s})", .{ version, codename });
    if (version.len != 0) return try std.fmt.allocPrint(allocator, "Proxmox VE {s}", .{version});
    return try allocator.dupe(u8, "Proxmox VE");
}

fn osReleaseField(allocator: std.mem.Allocator, key: []const u8) ![]const u8 {
    const bytes = compat.readFileAlloc(allocator, "/etc/os-release", 64 * 1024) catch return allocator.dupe(u8, "");
    defer allocator.free(bytes);
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, key) or line.len <= key.len or line[key.len] != '=') continue;
        return allocator.dupe(u8, trimOsReleaseValue(line[key.len + 1 ..]));
    }
    return allocator.dupe(u8, "");
}

fn detectAndroid(allocator: std.mem.Allocator) !?[]const u8 {
    const version = commandOutputFirstLine(allocator, &.{ "getprop", "ro.build.version.release" }) catch "";
    if (version.len != 0) {
        defer allocator.free(version);
        const model = commandOutputFirstLine(allocator, &.{ "getprop", "ro.product.model" }) catch try allocator.dupe(u8, "");
        defer allocator.free(model);
        const brand = commandOutputFirstLine(allocator, &.{ "getprop", "ro.product.brand" }) catch try allocator.dupe(u8, "");
        defer allocator.free(brand);
        if (model.len != 0) {
            if (brand.len != 0 and !std.mem.eql(u8, brand, model)) return try std.fmt.allocPrint(allocator, "Android {s} ({s} {s})", .{ version, brand, model });
            return try std.fmt.allocPrint(allocator, "Android {s} ({s})", .{ version, model });
        }
        return try std.fmt.allocPrint(allocator, "Android {s}", .{version});
    }
    if (fileExists("/system/build.prop")) return try readAndroidBuildProp(allocator);
    var count: u8 = 0;
    const dirs = [_][]const u8{ "/system/app", "/system/priv-app", "/data/app", "/sdcard" };
    for (&dirs) |path| {
        if (dirExists(path)) count += 1;
    }
    if (count >= 2) return try allocator.dupe(u8, "Android");
    return null;
}

fn readAndroidBuildProp(allocator: std.mem.Allocator) ![]const u8 {
    const bytes = compat.readFileAlloc(allocator, "/system/build.prop", 64 * 1024) catch return allocator.dupe(u8, "Android");
    defer allocator.free(bytes);
    var version: []const u8 = "";
    var model: []const u8 = "";
    var brand: []const u8 = "";
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \t\r\n");
        if (std.mem.startsWith(u8, line, "ro.build.version.release=")) version = line["ro.build.version.release=".len..];
        if (std.mem.startsWith(u8, line, "ro.product.model=")) model = line["ro.product.model=".len..];
        if (std.mem.startsWith(u8, line, "ro.product.brand=")) brand = line["ro.product.brand=".len..];
    }
    if (version.len == 0) return allocator.dupe(u8, "Android");
    if (model.len != 0) {
        if (brand.len != 0 and !std.mem.eql(u8, brand, model)) return std.fmt.allocPrint(allocator, "Android {s} ({s} {s})", .{ version, brand, model });
        return std.fmt.allocPrint(allocator, "Android {s} ({s})", .{ version, model });
    }
    return std.fmt.allocPrint(allocator, "Android {s}", .{version});
}

pub fn detectContainerFromCgroup(bytes: []const u8) []const u8 {
    if (std.mem.indexOf(u8, bytes, "/docker/") != null or
        std.mem.indexOf(u8, bytes, "/docker-") != null or
        std.mem.indexOf(u8, bytes, "/cri-containerd/") != null)
    {
        return "docker";
    }
    if (std.mem.indexOf(u8, bytes, "/libpod-") != null or
        std.mem.indexOf(u8, bytes, "/podman-") != null)
    {
        return "podman";
    }
    if (std.mem.indexOf(u8, bytes, "/kubepods") != null) return "kubernetes";
    if (std.mem.indexOf(u8, bytes, "/lxc/") != null) return "lxc";
    return "";
}

fn virtualization(allocator: std.mem.Allocator) ![]const u8 {
    if (commandOutputFirstLine(allocator, &.{"systemd-detect-virt"})) |virt| {
        if (virt.len != 0) return virt;
        allocator.free(virt);
    } else |_| {}
    if (fileExists("/.dockerenv")) return allocator.dupe(u8, "docker");
    const has_containerenv = fileExists("/run/.containerenv");

    const cgroup = compat.readFileAlloc(allocator, "/proc/self/cgroup", 256 * 1024) catch "";
    if (cgroup.len != 0) {
        defer allocator.free(cgroup);
        const detected = detectContainerFromCgroup(cgroup);
        if (detected.len != 0) return allocator.dupe(u8, detected);
    }
    if (has_containerenv) return allocator.dupe(u8, "container");
    if (fileExists("/dev/.lxc-boot-id")) return allocator.dupe(u8, "lxc");
    if (fileExists("/.komari-agent-container")) return allocator.dupe(u8, "container");

    const product = try readFirstLine(allocator, "/sys/class/dmi/id/product_name");
    defer allocator.free(product);
    const lower = try std.ascii.allocLowerString(allocator, product);
    defer allocator.free(lower);
    if (std.mem.indexOf(u8, lower, "kvm") != null) return allocator.dupe(u8, "kvm");
    if (std.mem.indexOf(u8, lower, "vmware") != null) return allocator.dupe(u8, "vmware");
    if (std.mem.indexOf(u8, lower, "virtualbox") != null) return allocator.dupe(u8, "oracle");
    if (std.mem.indexOf(u8, lower, "hyper-v") != null) return allocator.dupe(u8, "microsoft");
    if (std.mem.indexOf(u8, lower, "xen") != null) return allocator.dupe(u8, "xen");
    if (std.mem.indexOf(u8, lower, "bhyve") != null) return allocator.dupe(u8, "bhyve");
    if (std.mem.indexOf(u8, lower, "qemu") != null) return allocator.dupe(u8, "qemu");
    if (std.mem.indexOf(u8, lower, "parallels") != null) return allocator.dupe(u8, "parallels");
    if (std.mem.indexOf(u8, lower, "acrn") != null) return allocator.dupe(u8, "acrn");
    return allocator.dupe(u8, "none");
}

fn fileExists(path: []const u8) bool {
    const stat = compat.statFile(path) catch return false;
    return stat.kind == .file;
}

fn dirExists(path: []const u8) bool {
    const stat = compat.statFile(path) catch return false;
    return stat.kind == .directory;
}

const GpuProbes = struct {
    command: *const fn (std.mem.Allocator, []const []const u8) anyerror![]const u8 = commandOutput,
    sysfs: *const fn (std.mem.Allocator) anyerror![]const u8 = gpuNameFromSysfsDrm,
};

const GpuDiscovery = struct {
    probes: GpuProbes = .{},
    failure: ?anyerror = null,

    // A later probe can find a GPU, so report the first failure only if nothing is found.
    fn recordError(self: *GpuDiscovery, err: anyerror) !void {
        switch (err) {
            error.FileNotFound, error.NoGpuDetails => {},
            error.OutOfMemory => return err,
            else => if (self.failure == null) {
                self.failure = err;
            },
        }
    }
};

fn gpuName(allocator: std.mem.Allocator) ![]const u8 {
    var discovery: GpuDiscovery = .{};
    return gpuNameWith(allocator, &discovery);
}

fn gpuNameWith(allocator: std.mem.Allocator, discovery: *GpuDiscovery) ![]const u8 {
    if (gpuNameFromLspci(allocator, discovery.probes)) |line| {
        if (!std.mem.eql(u8, line, "None")) return line;
        allocator.free(line);
    } else |err| try discovery.recordError(err);
    if (discovery.probes.sysfs(allocator)) |line| {
        if (!std.mem.eql(u8, line, "None")) return line;
        allocator.free(line);
    } else |err| try discovery.recordError(err);

    const commands = [_][]const []const u8{
        &.{ "nvidia-smi", "--query-gpu=name", "--format=csv,noheader" },
        &.{ "/opt/rocm/bin/rocm-smi", "--showproductname" },
        &.{ "rocm-smi", "--showproductname" },
    };
    for (commands) |argv| {
        const output = discovery.probes.command(allocator, argv) catch |err| {
            try discovery.recordError(err);
            continue;
        };
        defer allocator.free(output);
        const line = try gpu.allocOutputNames(allocator, .{ .output = output, .empty_name = "None" });
        if (!std.mem.eql(u8, line, "None")) return line;
        allocator.free(line);
    }
    return allocator.dupe(u8, "None");
}

fn gpuNameFromLspci(allocator: std.mem.Allocator, probes: GpuProbes) ![]const u8 {
    const out = try probes.command(allocator, &.{"lspci"});
    defer allocator.free(out);
    const priority = [_][]const u8{ "nvidia", "amd", "radeon", "intel", "arc", "snap", "qualcomm", "snapdragon" };
    var priority_names: gpu.NameList = .{};
    defer priority_names.deinit(allocator);
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |line| {
        const lower = try std.ascii.allocLowerString(allocator, line);
        defer allocator.free(lower);
        if (!isDisplayPciLine(lower)) continue;
        for (&priority) |vendor| {
            if (std.mem.indexOf(u8, lower, vendor) != null) {
                if (extractPciGpuName(allocator, line)) |name| {
                    defer allocator.free(name);
                    if (!isVirtualGpuName(name)) try priority_names.append(allocator, name);
                } else |_| {}
            }
        }
    }

    if (priority_names.items.items.len != 0) return priority_names.format(allocator, "None");

    var fallback_names: gpu.NameList = .{};
    defer fallback_names.deinit(allocator);
    lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |line| {
        const lower = try std.ascii.allocLowerString(allocator, line);
        defer allocator.free(lower);
        if (!isDisplayPciLine(lower)) continue;
        if (extractPciGpuName(allocator, line)) |name| {
            defer allocator.free(name);
            if (!isVirtualGpuName(name)) try fallback_names.append(allocator, name);
        } else |_| {}
    }
    return fallback_names.format(allocator, "None");
}

fn isDisplayPciLine(lower: []const u8) bool {
    return std.mem.indexOf(u8, lower, "vga") != null or
        std.mem.indexOf(u8, lower, "3d") != null or
        std.mem.indexOf(u8, lower, "display") != null;
}

fn extractPciGpuName(allocator: std.mem.Allocator, line: []const u8) ![]const u8 {
    const idx = std.mem.lastIndexOfScalar(u8, line, ':') orelse return error.NoGpuName;
    var name = std.mem.trim(u8, line[idx + 1 ..], " \t\r\n");
    if (std.mem.lastIndexOfScalar(u8, name, '(')) |paren| name = std.mem.trim(u8, name[0..paren], " \t\r\n");
    if (name.len == 0) return error.NoGpuName;
    return allocator.dupe(u8, name);
}

fn isVirtualGpuName(name: []const u8) bool {
    const blocked = [_][]const u8{ "1111", "cirrus logic", "virtio", "vmware", "qxl", "hyper-v" };
    for (&blocked) |needle| {
        if (std.ascii.indexOfIgnoreCase(name, needle) != null) return true;
    }
    return false;
}

fn gpuNameFromSysfsDrm(allocator: std.mem.Allocator) ![]const u8 {
    var dir = try compat.openDir("/sys/class/drm", .{ .iterate = true });
    defer dir.close(std.Options.debug_io);
    var it = dir.iterate();
    var counts: gpu.NameList = .{};
    defer counts.deinit(allocator);
    while (try it.next(std.Options.debug_io)) |entry| {
        if (!std.mem.startsWith(u8, entry.name, "card")) continue;
        if (std.mem.indexOfScalar(u8, entry.name, '-') != null) continue;
        const driver = driverNameForDrmCard(allocator, entry.name) catch continue;
        defer allocator.free(driver);
        if (isExcludedDrmDriver(driver)) continue;
        if (socModelFromCompatible(allocator, entry.name, driver)) |model| {
            defer allocator.free(model);
            try counts.append(allocator, model);
            continue;
        } else |_| {}
        if (std.mem.eql(u8, driver, "vc4") or std.mem.eql(u8, driver, "vc4-drm")) {
            try counts.append(allocator, "Broadcom VideoCore IV/VI (Raspberry Pi)");
            continue;
        }
        if (std.mem.eql(u8, driver, "v3d") or std.mem.eql(u8, driver, "v3d-drm")) {
            try counts.append(allocator, "Broadcom V3D (Raspberry Pi 4/5)");
            continue;
        }
        if (std.mem.eql(u8, driver, "msm") or std.mem.eql(u8, driver, "msm_drm")) {
            try counts.append(allocator, "Qualcomm Adreno (Unknown Model)");
            continue;
        }
        if (std.mem.eql(u8, driver, "panfrost")) {
            try counts.append(allocator, "ARM Mali (Panfrost)");
            continue;
        }
        if (std.mem.eql(u8, driver, "lima")) {
            try counts.append(allocator, "ARM Mali (Lima)");
            continue;
        }
        if (std.mem.eql(u8, driver, "sun4i-drm") or std.mem.eql(u8, driver, "sunxi-drm")) {
            try counts.append(allocator, "Allwinner Display Engine");
            continue;
        }
        if (std.mem.eql(u8, driver, "tegra")) {
            try counts.append(allocator, "NVIDIA Tegra");
            continue;
        }
        if (std.mem.eql(u8, driver, "ast")) {
            try counts.append(allocator, "ASPEED Technology, Inc. ASPEED Graphics Family");
            continue;
        }
        if (std.mem.eql(u8, driver, "i915") or std.mem.eql(u8, driver, "i915-drm")) {
            try counts.append(allocator, "Intel Integrated Graphics");
            continue;
        }
        if (std.mem.eql(u8, driver, "mgag200")) {
            try counts.append(allocator, "Matrox G200 Series");
            continue;
        }
        if (driver.len != 0) {
            const name = try std.fmt.allocPrint(allocator, "Direct Render Manager {s}", .{driver});
            defer allocator.free(name);
            try counts.append(allocator, name);
        }
    }

    if (counts.items.items.len != 0) return counts.format(allocator, "None");

    const model = compat.readFileAlloc(allocator, "/sys/firmware/devicetree/base/model", 4096) catch return allocator.dupe(u8, "None");
    defer allocator.free(model);
    if (std.mem.indexOf(u8, model, "Raspberry Pi") != null) return allocator.dupe(u8, "Broadcom VideoCore (Integrated)");
    return allocator.dupe(u8, "None");
}

fn driverNameForDrmCard(allocator: std.mem.Allocator, card: []const u8) ![]const u8 {
    const path = try std.fmt.allocPrint(allocator, "/sys/class/drm/{s}/device/driver", .{card});
    defer allocator.free(path);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const link = try compat.readLinkAbsolute(path, &buf);
    return allocator.dupe(u8, std.fs.path.basename(link));
}

fn isExcludedDrmDriver(driver: []const u8) bool {
    const excluded = [_][]const u8{ "virtio-pci", "virtio_gpu", "bochs-drm", "qxl", "vmwgfx", "cirrus", "vboxvideo", "hyperv_fb", "simpledrm", "simplefb", "cirrus-qemu" };
    for (&excluded) |name| if (std.mem.eql(u8, driver, name)) return true;
    return false;
}

fn socModelFromCompatible(allocator: std.mem.Allocator, card: []const u8, driver: []const u8) ![]const u8 {
    const path = try std.fmt.allocPrint(allocator, "/sys/class/drm/{s}/device/of_node/compatible", .{card});
    defer allocator.free(path);
    const raw = try compat.readFileAlloc(allocator, path, 64 * 1024);
    defer allocator.free(raw);
    const compatible = try std.mem.replaceOwned(u8, allocator, raw, "\x00", " ");
    defer allocator.free(compatible);
    const lower = try std.ascii.allocLowerString(allocator, compatible);
    defer allocator.free(lower);
    if (std.mem.eql(u8, driver, "msm") or std.mem.indexOf(u8, lower, "adreno") != null) {
        if (extractModelNumberAfter(allocator, lower, "adreno-")) |num| {
            defer allocator.free(num);
            return std.fmt.allocPrint(allocator, "Qualcomm Adreno {s}", .{num});
        } else |_| {}
        return allocator.dupe(u8, "Qualcomm Adreno");
    }
    if (std.mem.eql(u8, driver, "panfrost") or std.mem.eql(u8, driver, "lima") or std.mem.indexOf(u8, lower, "mali") != null) {
        if (extractModelNumberAfter(allocator, lower, "mali-")) |num| {
            defer allocator.free(num);
            const upper = try std.ascii.allocUpperString(allocator, num);
            defer allocator.free(upper);
            return std.fmt.allocPrint(allocator, "ARM Mali {s}", .{upper});
        } else |_| {}
        return allocator.dupe(u8, "ARM Mali");
    }
    if (std.mem.eql(u8, driver, "vc4") or std.mem.eql(u8, driver, "vc4-drm") or std.mem.eql(u8, driver, "v3d")) {
        if (std.mem.indexOf(u8, lower, "bcm2712") != null) return allocator.dupe(u8, "Broadcom VideoCore VII (Pi 5)");
        if (std.mem.indexOf(u8, lower, "bcm2711") != null) return allocator.dupe(u8, "Broadcom VideoCore VI (Pi 4)");
        if (std.mem.indexOf(u8, lower, "bcm2837") != null or std.mem.indexOf(u8, lower, "bcm2835") != null) return allocator.dupe(u8, "Broadcom VideoCore IV");
    }
    if (std.mem.indexOf(u8, lower, "allwinner") != null or std.mem.indexOf(u8, lower, "sun50i") != null or std.mem.indexOf(u8, lower, "sun8i") != null) return allocator.dupe(u8, "Allwinner Display Engine");
    if (std.mem.eql(u8, driver, "tegra")) {
        if (std.mem.indexOf(u8, lower, "tegra194") != null) return allocator.dupe(u8, "NVIDIA Tegra Xavier");
        if (std.mem.indexOf(u8, lower, "tegra234") != null) return allocator.dupe(u8, "NVIDIA Orin");
        if (std.mem.indexOf(u8, lower, "tegra210") != null) return allocator.dupe(u8, "NVIDIA Tegra X1");
    }
    return error.NoSocModel;
}

fn extractModelNumberAfter(allocator: std.mem.Allocator, text: []const u8, needle: []const u8) ![]const u8 {
    const start = (std.mem.indexOf(u8, text, needle) orelse return error.NoModel) + needle.len;
    var end = start;
    while (end < text.len and (std.ascii.isAlphanumeric(text[end]) or text[end] == '_' or text[end] == '-')) : (end += 1) {}
    if (end == start) return error.NoModel;
    return allocator.dupe(u8, text[start..end]);
}

fn detailedGpuJson(
    allocator: std.mem.Allocator,
    discovery: *GpuDiscovery,
) ![]const u8 {
    if (nvidiaDetailedGpuJson(allocator, discovery.probes)) |json| return json else |err| {
        try discovery.recordError(err);
    }
    if (amdDetailedGpuJson(allocator, discovery)) |json| return json else |err| {
        try discovery.recordError(err);
    }
    return error.NoGpuDetails;
}

fn gpuReportJson(allocator: std.mem.Allocator) ![]const u8 {
    return gpuReportJsonWith(allocator, &cached_gpu, .{});
}

pub const gpuReportJsonForTest = gpuReportJsonWith;

fn gpuReportJsonWith(
    allocator: std.mem.Allocator,
    cache: *?CachedGpuReport,
    probes: GpuProbes,
) ![]const u8 {
    {
        cache_mutex.lock();
        defer cache_mutex.unlock();
        if (cache.*) |sample| {
            if (try sample.get(allocator, compat.monotonicMilliTimestamp())) |value| return value;
        }
    }

    const cache_allocator = std.heap.page_allocator;
    var discovery: GpuDiscovery = .{ .probes = probes };
    const value = detailedGpuJson(cache_allocator, &discovery) catch |err| switch (err) {
        error.NoGpuDetails => modelGpuJson(cache_allocator, &discovery) catch |model_err| switch (model_err) {
            error.NoGpuModels => "",
            else => return model_err,
        },
        else => return err,
    };
    cache_mutex.lock();
    defer cache_mutex.unlock();
    const now_ms = compat.monotonicMilliTimestamp();
    if (cache.*) |sample| {
        errdefer cache_allocator.free(value);
        if (try sample.get(allocator, now_ms)) |hit| {
            cache_allocator.free(value);
            return hit;
        }
        cache_allocator.free(sample.value);
    }
    cache.* = .{ .value = value, .timestamp_ms = now_ms };
    if (value.len == 0) return "";
    return allocator.dupe(u8, value);
}

fn modelGpuJson(
    allocator: std.mem.Allocator,
    discovery: *GpuDiscovery,
) ![]const u8 {
    var models: std.ArrayList(u8) = .empty;
    defer models.deinit(allocator);
    try models.append(allocator, '[');
    var count: usize = 0;
    nvidiaGpuModels(allocator, &models, &count, discovery.probes) catch |err| {
        try discovery.recordError(err);
    };
    if (count == 0) {
        amdGpuModels(allocator, &models, &count, discovery) catch |err| {
            try discovery.recordError(err);
        };
    }
    if (count == 0) {
        const name = try gpuNameWith(allocator, discovery);
        defer allocator.free(name);
        if (!std.mem.eql(u8, name, "None")) {
            try compat.appendPrint(allocator, &models, "{f}", .{std.json.fmt(name, .{})});
            count = 1;
        }
    }
    if (count == 0) return discovery.failure orelse error.NoGpuModels;
    try models.append(allocator, ']');
    return std.fmt.allocPrint(allocator, "{{\"models\":{s}}}", .{models.items});
}

fn nvidiaGpuModels(
    allocator: std.mem.Allocator,
    models: *std.ArrayList(u8),
    count: *usize,
    probes: GpuProbes,
) !void {
    const output = try probes.command(allocator, &.{
        "nvidia-smi",
        "--query-gpu=name",
        "--format=csv,noheader",
    });
    defer allocator.free(output);
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |raw| {
        const name = std.mem.trim(u8, raw, " \t\r");
        if (name.len == 0) continue;
        if (count.* != 0) try models.append(allocator, ',');
        try compat.appendPrint(allocator, models, "{f}", .{std.json.fmt(name, .{})});
        count.* += 1;
    }
}

fn amdGpuModels(
    allocator: std.mem.Allocator,
    models: *std.ArrayList(u8),
    count: *usize,
    discovery: *GpuDiscovery,
) !void {
    const output = try amdGpuOutput(allocator, discovery);
    defer allocator.free(output);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, output, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return;
    var it = parsed.value.object.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* != .object) continue;
        const obj = entry.value_ptr.object;
        const name = jsonString(obj.get("Card series")) orelse jsonString(obj.get("Card model")) orelse entry.key_ptr.*;
        if (count.* != 0) try models.append(allocator, ',');
        try compat.appendPrint(allocator, models, "{f}", .{std.json.fmt(name, .{})});
        count.* += 1;
    }
}

fn nvidiaDetailedGpuJson(
    allocator: std.mem.Allocator,
    probes: GpuProbes,
) ![]const u8 {
    const output = try probes.command(allocator, &.{
        "nvidia-smi",
        "--query-gpu=name,memory.total,memory.used,utilization.gpu,temperature.gpu",
        "--format=csv,noheader,nounits",
    });
    defer allocator.free(output);
    return gpu.allocNvidiaDetailedJson(allocator, output);
}

fn amdGpuOutput(
    allocator: std.mem.Allocator,
    discovery: *GpuDiscovery,
) ![]const u8 {
    const argv: []const []const u8 = &.{ "/opt/rocm/bin/rocm-smi", "--showallinfo", "--json" };
    return discovery.probes.command(allocator, argv) catch |err| {
        try discovery.recordError(err);
        return discovery.probes.command(allocator, &.{ "rocm-smi", "--showallinfo", "--json" });
    };
}

fn amdDetailedGpuJson(
    allocator: std.mem.Allocator,
    discovery: *GpuDiscovery,
) ![]const u8 {
    const output = try amdGpuOutput(allocator, discovery);
    defer allocator.free(output);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, output, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.NoGpuDetails;
    var detail: std.ArrayList(u8) = .empty;
    defer detail.deinit(allocator);
    var count: u64 = 0;
    var usage_sum: f64 = 0;
    try detail.append(allocator, '[');
    var it = parsed.value.object.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* != .object) continue;
        const obj = entry.value_ptr.object;
        const name = jsonString(obj.get("Card series")) orelse jsonString(obj.get("Card model")) orelse entry.key_ptr.*;
        const util = parsePercent(jsonString(obj.get("GPU use (%)")) orelse "0");
        const mem_total = parseMiB(jsonString(obj.get("VRAM Total Memory (B)")) orelse jsonString(obj.get("VRAM Total Used Memory (B)")) orelse "0");
        const mem_used = parseMiB(jsonString(obj.get("VRAM Total Used Memory (B)")) orelse "0");
        const temp = @as(u64, @intFromFloat(parsePercent(jsonString(obj.get("Temperature (Sensor junction) (C)")) orelse "0")));
        if (count != 0) try detail.append(allocator, ',');
        try compat.appendPrint(allocator, &detail, "{{\"name\":{f},\"memory_total\":{d},\"memory_used\":{d},\"utilization\":{d},\"temperature\":{d}}}", .{ std.json.fmt(name, .{}), mem_total, mem_used, util, temp });
        usage_sum += util;
        count += 1;
    }
    try detail.append(allocator, ']');
    if (count == 0) return error.NoGpuDetails;
    return std.fmt.allocPrint(allocator, "{{\"count\":{d},\"average_usage\":{d},\"detailed_info\":{s}}}", .{ count, usage_sum / @as(f64, @floatFromInt(count)), detail.items });
}

fn jsonString(value: ?std.json.Value) ?[]const u8 {
    const v = value orelse return null;
    return if (v == .string) v.string else null;
}

fn parsePercent(value: []const u8) f64 {
    const trimmed = std.mem.trim(u8, value, " %\t\r\nC");
    return std.fmt.parseFloat(f64, trimmed) catch 0;
}

fn parseMiB(value: []const u8) u64 {
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    return std.fmt.parseInt(u64, trimmed, 10) catch 0;
}

fn commandOutputFirstLine(allocator: std.mem.Allocator, argv: []const []const u8) ![]const u8 {
    const resolved_argv = try resolveExecutableArgv(allocator, argv);
    defer freeResolvedArgv(allocator, resolved_argv, argv);
    const result = try compat.runOutputIgnoreStderr(allocator, resolved_argv, null, 64 * 1024);
    defer allocator.free(result.stdout);
    if (result.term != .exited or result.term.exited != 0) return error.CommandFailed;
    var it = std.mem.splitScalar(u8, result.stdout, '\n');
    const line = std.mem.trim(u8, it.next() orelse "", " \t\r");
    return allocator.dupe(u8, line);
}

fn fillLocalIp(allocator: std.mem.Allocator, info: *common.BasicInfo) !void {
    const local = try localIpFromInterfaces(allocator, "", "");
    info.ipv4 = local.ipv4;
    info.ipv6 = local.ipv6;
}

const RouteFamily = enum {
    ipv4,
    ipv6,
};

pub fn localIpFromInterfaces(allocator: std.mem.Allocator, include_nics: []const u8, exclude_nics: []const u8) !common.LocalIpInfo {
    var ipv4: []const u8 = "";
    var ipv6: []const u8 = "";

    const output = commandOutput(allocator, &.{ "ip", "-o", "addr", "show", "scope", "global" }) catch |err| blk: {
        debug.log("local IP collection via `ip -o addr show scope global` failed: {s}", .{@errorName(err)});
        break :blk null;
    };
    if (output) |bytes| {
        defer allocator.free(bytes);
        const parsed = parseIpAddrOutput(bytes, include_nics, exclude_nics);
        if (parsed.ipv4.len != 0) ipv4 = try allocator.dupe(u8, parsed.ipv4);
        if (parsed.ipv6.len != 0) ipv6 = try allocator.dupe(u8, parsed.ipv6);
        if (parsed.ipv4.len == 0 and parsed.ipv6.len == 0) {
            debug.log("local IP collection via `ip -o addr show scope global` found no usable addresses", .{});
        }
    }

    if (ipv4.len == 0) {
        ipv4 = try routeSourceAddress(allocator, &.{ "ip", "-4", "route", "get", "1.1.1.1" }, include_nics, exclude_nics, .ipv4);
        debug.log("local IPv4 route fallback result: {s}", .{ipv4});
    }
    if (ipv6.len == 0) {
        ipv6 = try routeSourceAddress(allocator, &.{ "ip", "-6", "route", "get", "2001:4860:4860::8888" }, include_nics, exclude_nics, .ipv6);
        debug.log("local IPv6 route fallback result: {s}", .{ipv6});
    }

    return .{ .ipv4 = ipv4, .ipv6 = ipv6 };
}

pub fn parseIpAddrOutput(bytes: []const u8, include_nics: []const u8, exclude_nics: []const u8) common.LocalIpInfo {
    var ipv4: []const u8 = "";
    var ipv6: []const u8 = "";
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        _ = fields.next() orelse continue;
        const name_raw = fields.next() orelse continue;
        const name = normalizeInterfaceName(std.mem.trimEnd(u8, name_raw, ":"));
        if (!shouldIncludeNetworkInterface(name, include_nics, exclude_nics)) continue;
        while (fields.next()) |field| {
            if (std.mem.eql(u8, field, "inet")) {
                if (fields.next()) |cidr| {
                    if (ipv4.len == 0) ipv4 = stripCidrSlice(cidr);
                }
            } else if (std.mem.eql(u8, field, "inet6")) {
                if (fields.next()) |cidr| {
                    const addr = stripCidrSlice(cidr);
                    if (ipv6.len == 0 and !std.mem.startsWith(u8, addr, "fe80:")) ipv6 = addr;
                }
            }
            if (ipv4.len != 0 and ipv6.len != 0) return .{ .ipv4 = ipv4, .ipv6 = ipv6 };
        }
    }
    return .{ .ipv4 = ipv4, .ipv6 = ipv6 };
}

pub fn parseIpRouteGetSource(bytes: []const u8, include_nics: []const u8, exclude_nics: []const u8, family: RouteFamily) ?[]const u8 {
    const parsed = parseIpRouteOutput(bytes);
    const interface_name = parsed.dev orelse return null;
    if (!shouldIncludeNetworkInterface(interface_name, include_nics, exclude_nics)) return null;
    const candidate = parsed.src orelse return null;
    if (family == .ipv6 and std.mem.startsWith(u8, candidate, "fe80:")) return null;
    return candidate;
}

pub fn canProbeRoute(bytes: []const u8, include_nics: []const u8, exclude_nics: []const u8, family: RouteFamily) bool {
    const parsed = parseIpRouteOutput(bytes);
    const interface_name = parsed.dev orelse return false;
    if (!shouldIncludeNetworkInterface(interface_name, include_nics, exclude_nics)) return false;
    if (family == .ipv6) {
        if (parsed.src) |candidate| {
            if (std.mem.startsWith(u8, candidate, "fe80:")) return false;
        }
    }
    return true;
}

fn stripCidr(allocator: std.mem.Allocator, cidr: []const u8) ![]const u8 {
    return allocator.dupe(u8, stripCidrSlice(cidr));
}

fn stripCidrSlice(cidr: []const u8) []const u8 {
    const slash = std.mem.indexOfScalar(u8, cidr, '/') orelse cidr.len;
    return cidr[0..slash];
}

fn normalizeInterfaceName(name: []const u8) []const u8 {
    const alias = std.mem.indexOfScalar(u8, name, '@') orelse return name;
    return name[0..alias];
}

const ParsedRoute = struct {
    dev: ?[]const u8 = null,
    src: ?[]const u8 = null,
};

fn parseIpRouteOutput(bytes: []const u8) ParsedRoute {
    var parsed = ParsedRoute{};
    var fields = std.mem.tokenizeAny(u8, bytes, " \t\r\n");
    while (fields.next()) |field| {
        if (std.mem.eql(u8, field, "dev")) {
            parsed.dev = normalizeInterfaceName(fields.next() orelse return parsed);
        } else if (std.mem.eql(u8, field, "src")) {
            parsed.src = fields.next() orelse return parsed;
        }
    }
    return parsed;
}

fn routeSourceAddress(
    allocator: std.mem.Allocator,
    argv: []const []const u8,
    include_nics: []const u8,
    exclude_nics: []const u8,
    family: RouteFamily,
) ![]const u8 {
    const output = commandOutput(allocator, argv) catch |err| {
        debug.log("route source lookup failed for {s}: {s}", .{ @tagName(family), @errorName(err) });
        return "";
    };
    defer allocator.free(output);
    const src = parseIpRouteGetSource(output, include_nics, exclude_nics, family) orelse {
        debug.log("route source lookup found no usable {s} source in output: {s}", .{ @tagName(family), std.mem.trim(u8, output, " \t\r\n") });
        return "";
    };
    return allocator.dupe(u8, src);
}

pub fn canProbeIpv6(allocator: std.mem.Allocator, include_nics: []const u8, exclude_nics: []const u8) !bool {
    const output = commandOutput(allocator, &.{ "ip", "-6", "route", "get", "2001:4860:4860::8888" }) catch |err| {
        debug.log("ipv6 probe route check failed: {s}", .{@errorName(err)});
        return false;
    };
    defer allocator.free(output);
    const probeable = canProbeRoute(output, include_nics, exclude_nics, .ipv6);
    if (!probeable) {
        debug.log("ipv6 probe route check found no usable route in output: {s}", .{std.mem.trim(u8, output, " \t\r\n")});
    }
    return probeable;
}

fn commandOutput(allocator: std.mem.Allocator, argv: []const []const u8) ![]const u8 {
    const resolved_argv = try resolveExecutableArgv(allocator, argv);
    defer freeResolvedArgv(allocator, resolved_argv, argv);
    var env = compat.emptyEnvMap(allocator);
    defer env.deinit();
    try env.put("PATH", safe_command_path);
    const result = try compat.runOutputIgnoreStderr(allocator, resolved_argv, &env, 256 * 1024);
    errdefer allocator.free(result.stdout);
    if (result.term != .exited or result.term.exited != 0) return error.CommandFailed;
    return result.stdout;
}

fn resolveExecutableArgv(allocator: std.mem.Allocator, argv: []const []const u8) ![]const []const u8 {
    if (argv.len == 0) return error.InvalidArgs;
    const resolved_exe = try resolveExecutable(allocator, argv[0]);
    errdefer if (resolved_exe.ptr != argv[0].ptr) allocator.free(resolved_exe);
    const resolved = try allocator.dupe([]const u8, argv);
    resolved[0] = resolved_exe;
    return resolved;
}

fn freeResolvedArgv(allocator: std.mem.Allocator, resolved: []const []const u8, original: []const []const u8) void {
    if (resolved.len != 0 and original.len != 0 and resolved[0].ptr != original[0].ptr) allocator.free(resolved[0]);
    allocator.free(resolved);
}

pub fn resolveExecutable(allocator: std.mem.Allocator, exe: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, exe, '/')) |_| {
        const stat = compat.statFile(exe) catch return error.FileNotFound;
        if (stat.kind != .file) return error.FileNotFound;
        return exe;
    }

    const index: usize = @intCast(std.hash.Wyhash.hash(0, exe) % executable_cache.len);
    const entry = &executable_cache[index];
    executable_cache_mutex.lock();
    const now_ms = compat.monotonicMilliTimestamp();
    if (entry.name_len != 0 and std.mem.eql(u8, entry.name[0..entry.name_len], exe) and
        cacheFresh(now_ms, entry.timestamp_ms, executable_cache_ttl_ms))
    {
        const directory = entry.directory;
        executable_cache_mutex.unlock();
        const dir = directory orelse return error.FileNotFound;
        return std.fs.path.join(allocator, &.{ dir, exe });
    }
    executable_cache_mutex.unlock();

    var directory: ?[]const u8 = null;
    var resolved: ?[]const u8 = null;
    var dirs = std.mem.splitScalar(u8, safe_command_path, ':');
    while (dirs.next()) |dir| {
        const full = try std.fs.path.join(allocator, &.{ dir, exe });
        const stat = compat.statFile(full) catch {
            allocator.free(full);
            continue;
        };
        if (stat.kind == .file) {
            directory = dir;
            resolved = full;
            break;
        }
        allocator.free(full);
    }

    executable_cache_mutex.lock();
    defer executable_cache_mutex.unlock();
    if (exe.len != 0 and exe.len <= entry.name.len) {
        @memcpy(entry.name[0..exe.len], exe);
        entry.name_len = exe.len;
        entry.directory = directory;
        entry.timestamp_ms = compat.monotonicMilliTimestamp();
    }
    return resolved orelse error.FileNotFound;
}

pub fn diskList(allocator: std.mem.Allocator) ![]common.DiskMount {
    const bytes = compat.readFileAlloc(allocator, "/proc/mounts", 1024 * 1024) catch return &.{};
    defer allocator.free(bytes);

    var mounts: std.ArrayList(common.DiskMount) = .empty;
    var it = std.mem.splitScalar(u8, bytes, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        _ = fields.next() orelse continue;
        const mountpoint = fields.next() orelse continue;
        const fstype = fields.next() orelse continue;
        try mounts.append(allocator, .{
            .mountpoint = try allocator.dupe(u8, mountpoint),
            .fstype = try allocator.dupe(u8, fstype),
        });
    }
    return mounts.toOwnedSlice(allocator);
}

pub fn monitoringDiskList(allocator: std.mem.Allocator, include_mountpoints: []const u8) ![]const []const u8 {
    if (include_mountpoints.len != 0) {
        var out: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (out.items) |item| allocator.free(item);
            out.deinit(allocator);
        }
        var mounts = std.mem.splitScalar(u8, include_mountpoints, ';');
        while (mounts.next()) |raw| {
            const mountpoint = std.mem.trim(u8, raw, " \t\r\n");
            if (mountpoint.len == 0) continue;
            try out.ensureUnusedCapacity(allocator, 1);
            out.appendAssumeCapacity(try allocator.dupe(u8, mountpoint));
        }
        return out.toOwnedSlice(allocator);
    }

    const bytes = compat.readFileAlloc(allocator, "/proc/mounts", 1024 * 1024) catch |err| {
        if (err == error.OutOfMemory) return err;
        return &.{};
    };
    defer allocator.free(bytes);
    return monitoringDiskListFromMounts(allocator, bytes);
}

pub const monitoringDiskListFromMountsForTest = monitoringDiskListFromMounts;

fn monitoringDiskListFromMounts(allocator: std.mem.Allocator, bytes: []const u8) ![]const []const u8 {
    var by_device = std.StringHashMap(common.DiskMount).init(allocator);
    defer by_device.deinit();
    var it = std.mem.splitScalar(u8, bytes, '\n');
    while (it.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        const device = fields.next() orelse continue;
        const mountpoint = fields.next() orelse continue;
        const fstype = fields.next() orelse continue;
        if (!isPhysicalMount(mountpoint, fstype, device)) continue;
        const key = diskDeviceKey(device, fstype);
        const entry = try by_device.getOrPut(key);
        if (!entry.found_existing or mountpoint.len < entry.value_ptr.mountpoint.len) {
            entry.value_ptr.* = .{ .mountpoint = mountpoint, .fstype = fstype };
        }
    }
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |item| allocator.free(item);
        out.deinit(allocator);
    }
    var values = by_device.valueIterator();
    while (values.next()) |mount| {
        try out.ensureUnusedCapacity(allocator, 1);
        out.appendAssumeCapacity(try std.fmt.allocPrint(allocator, "{s} ({s})", .{ mount.mountpoint, mount.fstype }));
    }
    return out.toOwnedSlice(allocator);
}

pub fn interfaceList(allocator: std.mem.Allocator, include_nics: []const u8, exclude_nics: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const bytes = compat.readFileAlloc(allocator, "/proc/net/dev", 1024 * 1024) catch return out.toOwnedSlice(allocator);
    defer allocator.free(bytes);
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        if (shouldIncludeNetworkInterface(name, include_nics, exclude_nics)) try out.append(allocator, try allocator.dupe(u8, name));
    }
    return out.toOwnedSlice(allocator);
}

pub const readFirstLineForTest = readFirstLine;

fn readFirstLine(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    const bytes = compat.readFileAlloc(allocator, path, 4096) catch |err| {
        if (err == error.OutOfMemory) return err;
        return allocator.dupe(u8, "");
    };
    defer allocator.free(bytes);
    const end = std.mem.indexOfScalar(u8, bytes, '\n') orelse bytes.len;
    return allocator.dupe(u8, bytes[0..end]);
}

fn diskInfo() !common.DiskInfo {
    return diskInfoWithMountpoints("");
}

fn cachedDiskInfoWithMountpoints(include_mountpoints: []const u8) !common.DiskInfo {
    const now_ms = compat.monotonicMilliTimestamp();
    const key = cacheKey(include_mountpoints);
    cache_mutex.lock();
    if (cached_disk) |sample| {
        if (cacheKeyMatches(sample.key, key) and cacheFresh(now_ms, sample.timestamp_ms, disk_cache_ttl_ms)) {
            const value = sample.value;
            cache_mutex.unlock();
            return value;
        }
    }
    cache_mutex.unlock();

    const value = try diskInfoWithMountpoints(include_mountpoints);
    cache_mutex.lock();
    cached_disk = .{ .key = key, .value = value, .timestamp_ms = now_ms };
    cache_mutex.unlock();
    return value;
}

fn diskInfoWithMountpoints(include_mountpoints: []const u8) !common.DiskInfo {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var df_map: ?std.StringHashMap(common.DiskInfo) = null;
    defer if (df_map) |*map| map.deinit();

    if (include_mountpoints.len != 0) {
        var total = common.DiskInfo{};
        var mounts = std.mem.splitScalar(u8, include_mountpoints, ';');
        while (mounts.next()) |raw_mount| {
            const mountpoint = std.mem.trim(u8, raw_mount, " \t\r\n");
            if (mountpoint.len == 0) continue;
            const usage = diskUsageForMount(allocator, mountpoint, &df_map) catch continue;
            total.total += usage.total;
            total.used += usage.used;
        }
        return total;
    }

    var mounts_buf: [64 * 1024]u8 = undefined;
    const stack_mounts = compat.readSmallFile("/proc/mounts", &mounts_buf) orelse return .{};
    const heap_mounts = if (stack_mounts.len == mounts_buf.len)
        compat.readFileAlloc(allocator, "/proc/mounts", 1024 * 1024) catch return .{}
    else
        "";
    const bytes = if (heap_mounts.len != 0) heap_mounts else stack_mounts;
    var by_device = std.StringHashMap(common.DiskInfo).init(allocator);

    var it = std.mem.splitScalar(u8, bytes, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        const device = fields.next() orelse continue;
        const mountpoint = fields.next() orelse continue;
        const fstype = fields.next() orelse continue;
        if (!isPhysicalMount(mountpoint, fstype, device)) continue;

        const usage = diskUsageForMount(allocator, mountpoint, &df_map) catch continue;
        const key = diskDeviceKey(device, fstype);
        const existing = by_device.get(key);
        if (existing == null or usage.total > existing.?.total) {
            try by_device.put(key, usage);
        }
    }

    var total = common.DiskInfo{};
    var values = by_device.valueIterator();
    while (values.next()) |value| {
        total.total += value.total;
        total.used += value.used;
    }
    return total;
}

pub fn diskDeviceKey(device: []const u8, fstype: []const u8) []const u8 {
    if (std.ascii.eqlIgnoreCase(fstype, "zfs")) {
        return device[0 .. std.mem.indexOfScalar(u8, device, '/') orelse device.len];
    }
    return device;
}

pub fn isPhysicalMount(mountpoint_raw: []const u8, fstype_raw: []const u8, device: []const u8) bool {
    if (std.mem.eql(u8, mountpoint_raw, "/")) return true;
    const mountpoint = mountpoint_raw;
    if (std.mem.eql(u8, mountpoint, "/usr/lib/os-release")) return false;
    if (std.mem.eql(u8, mountpoint, "/app/auto-discovery.json")) return false;
    const excluded_mounts = [_][]const u8{
        "/tmp",
        "/var/tmp",
        "/dev",
        "/run",
        "/var/lib/containers",
        "/var/lib/docker",
        "/proc",
        "/sys",
        "/sys/fs/cgroup",
        "/etc/resolv.conf",
        "/etc/host",
        "/nix/store",
    };
    for (&excluded_mounts) |prefix| {
        if (std.mem.eql(u8, mountpoint, prefix) or std.mem.startsWith(u8, mountpoint, prefix)) return false;
    }

    const fstype = fstype_raw;
    if (std.ascii.eqlIgnoreCase(fstype, "fuseblk")) return true;
    if (std.ascii.eqlIgnoreCase(fstype, "autofs") and !std.mem.startsWith(u8, device, "/dev/")) return false;
    const excluded_fs = [_][]const u8{
        "tmpfs",
        "devtmpfs",
        "udev",
        "nfs",
        "cifs",
        "smb",
        "vboxsf",
        "9p",
        "fuse",
        "overlay",
        "proc",
        "devpts",
        "sysfs",
        "cgroup",
        "mqueue",
        "hugetlbfs",
        "debugfs",
        "binfmt_misc",
        "securityfs",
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
    const output = try commandOutput(allocator, &.{ "df", "-P", "-B1" });
    defer allocator.free(output);
    return parseDfOutput(allocator, output);
}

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
    const arch = @import("builtin").cpu.arch;
    const use_statfs64 = switch (arch) {
        .x86, .arm, .armeb, .thumb, .thumbeb => true,
        else => false,
    };
    if (!use_statfs64 and @sizeOf(usize) != 8) return error.NativeDiskUnsupported;

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_z = try std.fmt.bufPrintZ(&path_buf, "{s}", .{mountpoint});

    var stat = LinuxStatfs{};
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

pub fn parseDfOutput(allocator: std.mem.Allocator, output: []const u8) !std.StringHashMap(common.DiskInfo) {
    var map = std.StringHashMap(common.DiskInfo).init(allocator);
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
    const output = try commandOutput(allocator, &.{ "df", "-P", "-B1", mountpoint });
    defer allocator.free(output);
    return common.diskUsageFromDf(output, 1);
}

/// Failed reads never enter the tracker or replace its previous baseline.
pub fn networkInfo(options: common.SnapshotOptions) !common.NetworkInfo {
    const allocator = std.heap.page_allocator;
    var buf: [64 * 1024]u8 = undefined;
    const bytes = readSmallProcFile(options.host_proc, "net/dev", &buf) orelse return error.ProcNetDevUnavailable;
    const samples = try parseProcNetDevSamples(allocator, bytes, options.include_nics, options.exclude_nics);
    defer allocator.free(samples);
    sample_mutex.lock();
    defer sample_mutex.unlock();
    const rates = try network_tracker.update(allocator, samples, compat.monotonicMilliTimestamp(), compat.milliTimestamp(), options.host_proc);
    var current = common.NetworkInfo{ .up = rates.up, .down = rates.down, .totalUp = rates.total_up, .totalDown = rates.total_down };
    if (options.month_rotate != 0) {
        const totals = netstatic.applyMonthlyTotalsFiltered(allocator, options.month_rotate, options.include_nics, options.exclude_nics);
        current.totalUp = totals.up;
        current.totalDown = totals.down;
    }
    return current;
}

fn cpuUsageWithOptions(options: common.SnapshotOptions, visible_cores: u32) f64 {
    return sampleCpuUsage(options, "/sys/fs/cgroup", "/proc/self/mountinfo", visible_cores, compat.monotonicNanoTimestamp());
}

fn sampleCpuUsage(options: common.SnapshotOptions, cgroup_root: []const u8, mountinfo_path: ?[]const u8, visible_cores: u32, now_ns: i128) f64 {
    const current = readCpuStat(options.host_proc) catch null;
    sample_mutex.lock();
    defer sample_mutex.unlock();
    var proc_usage: f64 = 0.001;
    if (current) |stat| {
        const key = cacheKey(options.host_proc);
        if (previous_cpu) |p| {
            if (cacheKeyMatches(p.host_proc_key, key)) proc_usage = @max(0.001, cpuUsagePercent(p.stat, stat));
        }
        previous_cpu = .{ .stat = stat, .host_proc_key = key };
    } else previous_cpu = null;
    if (!options.cgroup_cpu) {
        cgroup_cpu_tracker.reset();
        return proc_usage;
    }
    const sample = cgroup_cpu.readContainerSample(cgroup_root, mountinfo_path, visible_cores) orelse {
        cgroup_cpu_tracker.reset();
        return proc_usage;
    };
    const pct = cgroup_cpu_tracker.update(sample, now_ns) orelse return proc_usage;
    return if (pct <= 0.001) 0.001 else pct;
}

/// Exercises the production sampler with isolated proc and cgroup fixtures.
pub const sampleCpuUsageForTest = sampleCpuUsage;
/// Resets both CPU baselines under the production sampling lock.
pub fn resetCpuSamplersForTest() void {
    sample_mutex.lock();
    defer sample_mutex.unlock();
    previous_cpu = null;
    cgroup_cpu_tracker.reset();
}

pub const readCpuStatForTest = readCpuStat;

fn readCpuStat(host_proc: []const u8) !?CpuStat {
    var path_buf: [256]u8 = undefined;
    const path = smallProcPath(host_proc, "stat", &path_buf) catch return null;
    defer if (path.ptr != path_buf[0..].ptr) std.heap.page_allocator.free(path);

    const io = std.Options.debug_io;
    const file = compat.openFile(path, .{}) catch return null;
    defer file.close(io);
    var buf: [256]u8 = undefined;
    var reader = file.readerStreaming(io, &buf);
    const line = (reader.interface.takeDelimiter('\n') catch return null) orelse return null;
    return parseCpuStat(line);
}

pub fn parseCpuStat(bytes: []const u8) ?CpuStat {
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    const line = lines.next() orelse return null;
    var fields = std.mem.tokenizeAny(u8, line, " \t");
    const label = fields.next() orelse return null;
    if (!std.mem.eql(u8, label, "cpu")) return null;

    // Linux already includes guest and guest_nice in user and nice.
    var values: [8]u64 = .{0} ** 8;
    var count: usize = 0;
    while (fields.next()) |field| {
        if (count >= values.len) break;
        values[count] = std.fmt.parseInt(u64, field, 10) catch 0;
        count += 1;
    }
    if (count < 4) return null;
    var total: u64 = 0;
    for (values[0..count]) |value| total += value;
    return .{ .idle = values[3] + if (count > 4) values[4] else 0, .total = total };
}

fn connectionsInfo(host_proc: []const u8) !common.ConnectionInfo {
    return .{
        .tcp = countProcNetFile(host_proc, "net/tcp") + countProcNetFile(host_proc, "net/tcp6"),
        .udp = countProcNetFile(host_proc, "net/udp") + countProcNetFile(host_proc, "net/udp6"),
    };
}

fn cachedConnectionsInfo(host_proc: []const u8) !common.ConnectionInfo {
    const now_ms = compat.monotonicMilliTimestamp();
    const key = cacheKey(host_proc);
    cache_mutex.lock();
    if (cached_connections) |sample| {
        if (cacheKeyMatches(sample.key, key) and cacheFresh(now_ms, sample.timestamp_ms, connections_cache_ttl_ms)) {
            const value = sample.value;
            cache_mutex.unlock();
            return value;
        }
    }
    cache_mutex.unlock();

    const value = try connectionsInfo(host_proc);
    cache_mutex.lock();
    cached_connections = .{ .key = key, .value = value, .timestamp_ms = now_ms };
    cache_mutex.unlock();
    return value;
}

fn countProcNetFile(host_proc: []const u8, suffix: []const u8) u64 {
    var path_buf: [256]u8 = undefined;
    const path = smallProcPath(host_proc, suffix, &path_buf) catch return 0;
    defer if (path.ptr != path_buf[0..].ptr) std.heap.page_allocator.free(path);
    return countProcNetConnectionsFile(path);
}

pub fn countProcNetConnections(bytes: []const u8) u64 {
    var count: u64 = 0;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    _ = lines.next();
    while (lines.next()) |line| {
        if (std.mem.trim(u8, line, " \t\r").len != 0) count += 1;
    }
    return count;
}

fn countProcNetConnectionsFile(path: []const u8) u64 {
    const file = compat.openFile(path, .{}) catch return 0;
    defer file.close(std.Options.debug_io);
    var buf: [8192]u8 = undefined;
    var file_buf: [4096]u8 = undefined;
    var reader = file.reader(std.Options.debug_io, &file_buf);
    var count: u64 = 0;
    var in_header = true;
    var line_has_content = false;
    while (true) {
        const n = reader.interface.readSliceShort(&buf) catch return count;
        if (n == 0) break;
        for (buf[0..n]) |b| {
            if (in_header) {
                if (b == '\n') in_header = false;
                continue;
            }
            if (b == '\n') {
                if (line_has_content) count += 1;
                line_has_content = false;
            } else if (b != ' ' and b != '\t' and b != '\r') {
                line_has_content = true;
            }
        }
    }
    if (!in_header and line_has_content) count += 1;
    return count;
}

pub fn cacheFresh(now_ms: i64, timestamp_ms: i64, ttl_ms: u64) bool {
    if (now_ms < timestamp_ms) return false;
    return @as(u64, @intCast(now_ms - timestamp_ms)) < ttl_ms;
}

fn cacheKey(value: []const u8) CacheKey {
    return .{ .len = value.len, .hash = std.hash.Wyhash.hash(0, value) };
}

fn cacheKeyMatches(a: CacheKey, b: CacheKey) bool {
    return a.len == b.len and a.hash == b.hash;
}

/// Names borrow bytes; the caller owns only the returned sample slice.
pub fn parseProcNetDevSamples(allocator: std.mem.Allocator, bytes: []const u8, include_nics: []const u8, exclude_nics: []const u8) ![]compat.net_counter.NicSample {
    var samples: std.ArrayList(compat.net_counter.NicSample) = .empty;
    errdefer samples.deinit(allocator);
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        if (!shouldIncludeNetworkInterface(name, include_nics, exclude_nics)) continue;
        var fields = std.mem.tokenizeAny(u8, line[colon + 1 ..], " \t\r");
        const rx = std.fmt.parseInt(u64, fields.next() orelse continue, 10) catch continue;
        var index: usize = 1;
        while (index < 8) : (index += 1) {
            _ = fields.next() orelse break;
        }
        if (index != 8) continue;
        const tx = std.fmt.parseInt(u64, fields.next() orelse continue, 10) catch continue;
        try samples.append(allocator, .{ .name = name, .counters = .{ .rx = rx, .tx = tx } });
    }
    return samples.toOwnedSlice(allocator);
}

pub fn parseProcNetDev(bytes: []const u8, include_nics: []const u8, exclude_nics: []const u8) common.NetworkInfo {
    var total_up: u64 = 0;
    var total_down: u64 = 0;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        if (!shouldIncludeNetworkInterface(name, include_nics, exclude_nics)) continue;
        var fields = std.mem.tokenizeAny(u8, line[colon + 1 ..], " \t");
        const rx = std.fmt.parseInt(u64, fields.next() orelse "0", 10) catch 0;
        var idx: usize = 1;
        var tx: u64 = 0;
        while (fields.next()) |field| : (idx += 1) {
            if (idx == 8) {
                tx = std.fmt.parseInt(u64, field, 10) catch 0;
                break;
            }
        }
        total_down += rx;
        total_up += tx;
    }
    return .{ .totalUp = total_up, .totalDown = total_down };
}

fn cpuName(allocator: std.mem.Allocator) ![]const u8 {
    const bytes = compat.readFileAlloc(allocator, "/proc/cpuinfo", 256 * 1024) catch return allocator.dupe(u8, "Unknown");
    defer allocator.free(bytes);
    if (parseCpuNameFromCpuInfo(bytes)) |name| return allocator.dupe(u8, name);
    return allocator.dupe(u8, "Unknown");
}

pub fn parseCpuNameFromCpuInfo(bytes: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, bytes, '\n');
    var strong_fallback: ?[]const u8 = null;
    var weak_fallback: ?[]const u8 = null;
    var arm_implementer: ?u16 = null;
    var arm_part: ?u16 = null;
    while (it.next()) |line| {
        const idx = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const key = std.mem.trim(u8, line[0..idx], " \t");
        const value = std.mem.trim(u8, line[idx + 1 ..], " \t\r");
        if (value.len == 0) continue;

        if (cpuNamePriority(key)) |priority| {
            switch (priority) {
                0 => return value,
                1 => {
                    if (strong_fallback == null) strong_fallback = value;
                },
                2 => {
                    if (weak_fallback == null and !isNumericCpuValue(value)) weak_fallback = value;
                },
                else => {},
            }
            continue;
        }

        if (arm_implementer == null and std.ascii.eqlIgnoreCase(key, "CPU implementer")) {
            arm_implementer = parseCpuInfoHex(value);
            continue;
        }
        if (arm_part == null and std.ascii.eqlIgnoreCase(key, "CPU part")) {
            arm_part = parseCpuInfoHex(value);
            continue;
        }
    }
    if (strong_fallback) |name| return name;
    if (arm_implementer) |implementer| {
        if (arm_part) |part| {
            if (armCpuNameFromIds(implementer, part)) |name| return name;
        }
    }
    return weak_fallback;
}

fn cpuNamePriority(key: []const u8) ?u8 {
    if (std.ascii.eqlIgnoreCase(key, "model name") or std.ascii.eqlIgnoreCase(key, "cpu model")) return 0;
    if (std.ascii.eqlIgnoreCase(key, "model") or std.ascii.eqlIgnoreCase(key, "hardware")) return 1;
    if (std.mem.eql(u8, key, "Processor")) return 2;
    return null;
}

fn parseCpuInfoHex(value: []const u8) ?u16 {
    const trimmed = std.mem.trim(u8, value, " \t\r");
    const digits = if (trimmed.len >= 2 and trimmed[0] == '0' and (trimmed[1] == 'x' or trimmed[1] == 'X')) trimmed[2..] else trimmed;
    if (digits.len == 0) return null;
    return std.fmt.parseInt(u16, digits, 16) catch null;
}

fn armCpuNameFromIds(implementer: u16, part: u16) ?[]const u8 {
    return switch (implementer) {
        0x41 => switch (part) {
            0xc07 => "ARM Cortex-A7",
            0xc08 => "ARM Cortex-A8",
            0xc09 => "ARM Cortex-A9",
            0xc0f => "ARM Cortex-A15",
            0xd03 => "ARM Cortex-A53",
            0xd04 => "ARM Cortex-A35",
            0xd05 => "ARM Cortex-A55",
            0xd06 => "ARM Cortex-A65",
            0xd07 => "ARM Cortex-A57",
            0xd08 => "ARM Cortex-A72",
            0xd09 => "ARM Cortex-A73",
            0xd0a => "ARM Cortex-A75",
            0xd0b => "ARM Cortex-A76",
            else => null,
        },
        else => null,
    };
}

fn isNumericCpuValue(value: []const u8) bool {
    for (value) |ch| {
        if (!std.ascii.isDigit(ch)) return false;
    }
    return value.len != 0;
}

fn memInfo() !common.MemInfo {
    return memInfoFromPath("/proc/meminfo", .{});
}

pub const MemMode = struct {
    include_cache: bool = false,
    report_raw_used: bool = false,
};

fn memInfoWithOptions(options: common.SnapshotOptions) !common.MemInfo {
    const path = try procPath(std.heap.page_allocator, options.host_proc, "meminfo");
    defer std.heap.page_allocator.free(path);
    return memInfoFromPath(path, .{ .include_cache = options.memory_include_cache, .report_raw_used = options.memory_report_raw_used });
}

const MemSwapInfo = struct {
    ram: common.MemInfo,
    swap: common.MemInfo,
};

pub const ProcMemInfo = struct {
    mem_total: u64 = 0,
    mem_free: u64 = 0,
    mem_available: u64 = 0,
    buffers: u64 = 0,
    cached: u64 = 0,
    swap_total: u64 = 0,
    swap_free: u64 = 0,
    swap_cached: u64 = 0,
    shmem: u64 = 0,
    sreclaimable: u64 = 0,
    zswap: u64 = 0,
    zswapped: u64 = 0,
};

pub const memAndSwapInfoWithOptionsForTest = memAndSwapInfoWithOptions;

fn memAndSwapInfoWithOptions(options: common.SnapshotOptions) !MemSwapInfo {
    var buf: [16 * 1024]u8 = undefined;
    const bytes = readSmallProcFile(options.host_proc, "meminfo", &buf) orelse return .{ .ram = .{}, .swap = .{} };
    const info = parseProcMemInfo(bytes);
    return .{
        .ram = memInfoFromParsed(info, .{
            .include_cache = options.memory_include_cache,
            .report_raw_used = options.memory_report_raw_used,
        }),
        .swap = swapInfoFromParsed(info),
    };
}

pub fn parseProcMemInfo(bytes: []const u8) ProcMemInfo {
    var info = ProcMemInfo{};
    var it = std.mem.splitScalar(u8, bytes, '\n');
    while (it.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t:");
        const key = fields.next() orelse continue;
        const val = fields.next() orelse continue;
        const n = (std.fmt.parseInt(u64, val, 10) catch 0) * 1024;
        if (std.mem.eql(u8, key, "MemTotal")) info.mem_total = n;
        if (std.mem.eql(u8, key, "MemFree")) info.mem_free = n;
        if (std.mem.eql(u8, key, "MemAvailable")) info.mem_available = n;
        if (std.mem.eql(u8, key, "Buffers")) info.buffers = n;
        if (std.mem.eql(u8, key, "Cached")) info.cached = n;
        if (std.mem.eql(u8, key, "SwapTotal")) info.swap_total = n;
        if (std.mem.eql(u8, key, "SwapFree")) info.swap_free = n;
        if (std.mem.eql(u8, key, "SwapCached")) info.swap_cached = n;
        if (std.mem.eql(u8, key, "Shmem")) info.shmem = n;
        if (std.mem.eql(u8, key, "SReclaimable")) info.sreclaimable = n;
        if (std.mem.eql(u8, key, "Zswap")) info.zswap = n;
        if (std.mem.eql(u8, key, "Zswapped")) info.zswapped = n;
    }
    return info;
}

pub fn parseMemInfo(bytes: []const u8, mode: MemMode) common.MemInfo {
    return memInfoFromParsed(parseProcMemInfo(bytes), mode);
}

fn memInfoFromParsed(info: ProcMemInfo, mode: MemMode) common.MemInfo {
    const htop_deductions = info.mem_free + info.cached + info.sreclaimable + info.buffers;
    const htop_used = (if (info.mem_total >= htop_deductions) info.mem_total - htop_deductions else if (info.mem_total >= info.mem_free) info.mem_total - info.mem_free else 0) + info.shmem;
    const used = if (mode.include_cache)
        if (info.mem_total >= info.mem_free) info.mem_total - info.mem_free else 0
    else
        htop_used;
    _ = mode.report_raw_used;
    return .{ .total = info.mem_total, .used = used };
}

fn memInfoFromPath(path: []const u8, mode: MemMode) !common.MemInfo {
    var buf: [16 * 1024]u8 = undefined;
    const bytes = compat.readSmallFile(path, &buf) orelse return .{};
    return parseMemInfo(bytes, mode);
}

fn swapInfo() !common.MemInfo {
    return swapInfoWithRoot("");
}

fn swapInfoWithRoot(host_proc: []const u8) !common.MemInfo {
    var buf: [16 * 1024]u8 = undefined;
    const bytes = readSmallProcFile(host_proc, "meminfo", &buf) orelse return .{};
    return parseSwapInfo(bytes);
}

pub fn parseSwapInfo(bytes: []const u8) common.MemInfo {
    return swapInfoFromParsed(parseProcMemInfo(bytes));
}

fn swapInfoFromParsed(info: ProcMemInfo) common.MemInfo {
    const deductions = info.swap_free + info.swap_cached;
    return .{ .total = info.swap_total, .used = if (info.swap_total >= deductions) info.swap_total - deductions else if (info.swap_total >= info.swap_free) info.swap_total - info.swap_free else 0 };
}

pub fn printMemoryCheck(
    allocator: std.mem.Allocator,
    writer: anytype,
    include_cache: bool,
    report_raw_used: bool,
) !void {
    var buf: [16 * 1024]u8 = undefined;
    const bytes = compat.readSmallFile("/proc/meminfo", &buf) orelse "";

    try writer.writeAll("--- Memory Check ---\n");
    if (bytes.len != 0) {
        const proc = parseProcMemInfo(bytes);
        try writer.writeAll("--- /proc/meminfo ---\n");
        try printMeminfoField(writer, "MemTotal", proc.mem_total);
        try printMeminfoField(writer, "MemFree", proc.mem_free);
        try printMeminfoField(writer, "MemAvailable", proc.mem_available);
        try printMeminfoField(writer, "Buffers", proc.buffers);
        try printMeminfoField(writer, "Cached", proc.cached);
        try printMeminfoField(writer, "SwapTotal", proc.swap_total);
        try printMeminfoField(writer, "SwapFree", proc.swap_free);
        try printMeminfoField(writer, "SwapCached", proc.swap_cached);
        try printMeminfoField(writer, "Shmem", proc.shmem);
        try printMeminfoField(writer, "SReclaimable", proc.sreclaimable);
        try printMeminfoField(writer, "Zswap", proc.zswap);
        try printMeminfoField(writer, "Zswapped", proc.zswapped);
        try writer.writeAll("---------------------\n");

        try printRamInfo(writer, "htoplike", parseMemInfo(bytes, .{}));
        try printRamInfo(writer, "gopsutil", memGopsutilLike(proc));
    } else {
        try printRamInfo(writer, "htoplike", .{});
        try printRamInfo(writer, "gopsutil", .{});
    }
    try printRamInfo(writer, "callFree", callFree(allocator) catch .{});
    try writer.writeAll("--- Current Configured ---\n");
    const current = if (bytes.len != 0) parseMemInfo(bytes, .{ .include_cache = include_cache, .report_raw_used = report_raw_used }) else common.MemInfo{};
    try printRamInfo(writer, if (include_cache) "includeCache" else "htoplike", current);
}

fn printMeminfoField(writer: anytype, label: []const u8, bytes: u64) !void {
    try writer.print("{s}: {d} MiB\n", .{ label, bytes / (1024 * 1024) });
}

fn printRamInfo(writer: anytype, mode: []const u8, info: common.MemInfo) !void {
    try writer.print("[{s}] Total: {d} bytes ({d} MiB), Used: {d} bytes ({d} MiB)\n", .{
        mode,
        info.total,
        info.total / (1024 * 1024),
        info.used,
        info.used / (1024 * 1024),
    });
}

fn memGopsutilLike(info: ProcMemInfo) common.MemInfo {
    const available = if (info.mem_available != 0) info.mem_available else info.mem_free;
    return .{
        .total = info.mem_total,
        .used = if (info.mem_total >= available) info.mem_total - available else 0,
    };
}

fn callFree(allocator: std.mem.Allocator) !common.MemInfo {
    const output = try commandOutput(allocator, &.{ "free", "-b" });
    defer allocator.free(output);
    var it = std.mem.splitScalar(u8, output, '\n');
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, line, "Mem:")) continue;
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        _ = fields.next();
        const total = std.fmt.parseInt(u64, fields.next() orelse "0", 10) catch 0;
        const used = std.fmt.parseInt(u64, fields.next() orelse "0", 10) catch 0;
        return .{ .total = total, .used = used };
    }
    return .{};
}

fn loadInfo(host_proc: []const u8) !common.LoadInfo {
    var buf: [256]u8 = undefined;
    const bytes = readSmallProcFile(host_proc, "loadavg", &buf) orelse return .{};
    var fields = std.mem.tokenizeAny(u8, bytes, " \t\n");
    return .{
        .load1 = std.fmt.parseFloat(f64, fields.next() orelse "0") catch 0,
        .load5 = std.fmt.parseFloat(f64, fields.next() orelse "0") catch 0,
        .load15 = std.fmt.parseFloat(f64, fields.next() orelse "0") catch 0,
    };
}

fn uptime(host_proc: []const u8) !u64 {
    var buf: [128]u8 = undefined;
    const bytes = readSmallProcFile(host_proc, "uptime", &buf) orelse return 0;
    var fields = std.mem.tokenizeAny(u8, bytes, " \t\n");
    const first = fields.next() orelse return 0;
    return @intFromFloat(std.fmt.parseFloat(f64, first) catch 0);
}

fn processCount(host_proc: []const u8) !u64 {
    const path = if (host_proc.len == 0) "/proc" else host_proc;
    var dir = compat.openDir(path, .{ .iterate = true }) catch return 0;
    defer dir.close(std.Options.debug_io);
    var count: u64 = 0;
    var it = dir.iterate();
    while (try it.next(std.Options.debug_io)) |entry| {
        if (entry.kind != .directory) continue;
        _ = std.fmt.parseInt(u64, entry.name, 10) catch continue;
        count += 1;
    }
    return count;
}

fn cachedProcessCount(host_proc: []const u8) !u64 {
    const now_ms = compat.monotonicMilliTimestamp();
    const key = cacheKey(host_proc);
    cache_mutex.lock();
    if (cached_process) |sample| {
        if (cacheKeyMatches(sample.key, key) and cacheFresh(now_ms, sample.timestamp_ms, process_cache_ttl_ms)) {
            const value = sample.value;
            cache_mutex.unlock();
            return value;
        }
    }
    cache_mutex.unlock();

    const value = try processCount(host_proc);
    cache_mutex.lock();
    cached_process = .{ .key = key, .value = value, .timestamp_ms = now_ms };
    cache_mutex.unlock();
    return value;
}

pub fn procPath(allocator: std.mem.Allocator, root: []const u8, suffix: []const u8) ![]const u8 {
    if (root.len == 0) return std.fmt.allocPrint(allocator, "/proc/{s}", .{suffix});
    return std.fs.path.join(allocator, &.{ root, suffix });
}

fn smallProcPath(host_proc: []const u8, suffix: []const u8, buf: *[256]u8) ![]const u8 {
    const root_len = if (host_proc.len == 0) "/proc".len else host_proc.len;
    if (root_len + 1 + suffix.len < buf.len) {
        var stack = std.heap.FixedBufferAllocator.init(buf);
        return procPath(stack.allocator(), host_proc, suffix);
    }
    return procPath(std.heap.page_allocator, host_proc, suffix);
}

fn readSmallProcFile(host_proc: []const u8, suffix: []const u8, buf: []u8) ?[]const u8 {
    var path_buf: [256]u8 = undefined;
    const path = smallProcPath(host_proc, suffix, &path_buf) catch return null;
    defer if (path.ptr != path_buf[0..].ptr) std.heap.page_allocator.free(path);
    return compat.readSmallFile(path, buf);
}
