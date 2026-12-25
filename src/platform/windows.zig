const builtin = @import("builtin");
const std = @import("std");
const windows = std.os.windows;
const common = @import("common.zig");
const gpu = @import("gpu.zig");
const gpu_idd = @import("windows_gpu_idd.zig");
const compat = @import("compat");
const net = @import("net");
const report_netstatic = @import("report_netstatic");

pub const normalizeArch = common.normalizeArch;

const collector = @This();
pub const windows_testing = if (builtin.is_test) struct {
    pub const MemoryStatus = MEMORYSTATUSEX;
    pub const InterfaceRow = MIB_IF_ROW2;
    pub const Cache = TtlCache;
    pub const memAndSwapInfo = collector.memAndSwapInfo;
    pub const memAndSwapFromStatus = collector.memAndSwapFromStatus;
    pub const interfaceName = collector.interfaceName;
    pub const virtualizationFromBios = collector.virtualizationFromBios;
    pub const cpuPhysicalCoreCount = collector.cpuPhysicalCoreCount;
    pub const gpuName = collector.gpuName;
    /// Injectable DXGI discovery and registry fallback for tests.
    pub const gpu_idd = collector.gpu_idd;
    /// Legacy name discovery used when DXGI is unavailable.
    pub const registryGpuName = collector.registryGpuName;
    pub const nvidiaSmiPath = collector.nvidiaSmiPath;
    pub const virtualization = collector.virtualization;
} else struct {};

var sample_mutex: compat.Mutex = .{};
var previous_cpu: ?common.CpuTimes = null;
var network_tracker: compat.net_counter.SpeedTracker = .{};
const unknown_cpu_physical_cores = std.math.maxInt(u32);
var cached_cpu_physical_cores = std.atomic.Value(u32).init(unknown_cpu_physical_cores);

const disk_ttl_ms = 30 * std.time.ms_per_s;
const connections_ttl_ms = 5 * std.time.ms_per_s;
const process_ttl_ms = 5 * std.time.ms_per_s;
const gpu_positive_ttl_ms = 5 * std.time.ms_per_s;
const gpu_negative_ttl_ms = 60 * std.time.ms_per_s;

fn TtlCache(comptime T: type) type {
    return struct {
        expires_at_ms: i64 = 0,
        value: ?T = null,

        pub fn get(self: *const @This(), now_ms: i64) ?T {
            return if (now_ms < self.expires_at_ms) self.value else null;
        }

        pub fn put(self: *@This(), now_ms: i64, ttl_ms: i64, value: T) void {
            self.value = value;
            self.expires_at_ms = now_ms + ttl_ms;
        }
    };
}

var disk_mutex: compat.Mutex = .{};
var disk_cache: TtlCache(common.DiskInfo) = .{};
var disk_cache_mountpoints: []const u8 = "";
var process_mutex: compat.Mutex = .{};
var process_cache: TtlCache(u64) = .{};
var gpu_mutex: compat.Mutex = .{};
var gpu_cache: TtlCache(anyerror![]const u8) = .{};

const FILETIME = extern struct {
    dwLowDateTime: windows.DWORD,
    dwHighDateTime: windows.DWORD,
};

const MEMORYSTATUSEX = extern struct {
    dwLength: windows.DWORD,
    dwMemoryLoad: windows.DWORD,
    ullTotalPhys: u64,
    ullAvailPhys: u64,
    ullTotalPageFile: u64,
    ullAvailPageFile: u64,
    ullTotalVirtual: u64,
    ullAvailVirtual: u64,
    ullAvailExtendedVirtual: u64,
};

const ULARGE_INTEGER = extern union {
    QuadPart: u64,
    Parts: extern struct {
        LowPart: windows.DWORD,
        HighPart: windows.DWORD,
    },
};

const PROCESSENTRY32W = extern struct {
    dwSize: windows.DWORD,
    cntUsage: windows.DWORD,
    th32ProcessID: windows.DWORD,
    th32DefaultHeapID: usize,
    th32ModuleID: windows.DWORD,
    cntThreads: windows.DWORD,
    th32ParentProcessID: windows.DWORD,
    pcPriClassBase: i32,
    dwFlags: windows.DWORD,
    szExeFile: [260]u16,
};

const MIB_IF_ROW2 = extern struct {
    InterfaceLuid: u64,
    InterfaceIndex: u32,
    InterfaceGuid: windows.GUID,
    Alias: [257]u16,
    Description: [257]u16,
    PhysicalAddressLength: u32,
    PhysicalAddress: [32]u8,
    PermanentPhysicalAddress: [32]u8,
    Mtu: u32,
    Type: u32,
    TunnelType: u32,
    MediaType: u32,
    PhysicalMediumType: u32,
    AccessType: u32,
    DirectionType: u32,
    InterfaceAndOperStatusFlags: u8,
    OperStatus: u32,
    AdminStatus: u32,
    MediaConnectState: u32,
    NetworkGuid: windows.GUID,
    ConnectionType: u32,
    TransmitLinkSpeed: u64,
    ReceiveLinkSpeed: u64,
    InOctets: u64,
    InUcastPkts: u64,
    InNUcastPkts: u64,
    InDiscards: u64,
    InErrors: u64,
    InUnknownProtos: u64,
    InUcastOctets: u64,
    InMulticastOctets: u64,
    InBroadcastOctets: u64,
    OutOctets: u64,
    OutUcastPkts: u64,
    OutNUcastPkts: u64,
    OutDiscards: u64,
    OutErrors: u64,
    OutUcastOctets: u64,
    OutMulticastOctets: u64,
    OutBroadcastOctets: u64,
    OutQLen: u64,
};

const MIB_IF_TABLE2 = extern struct {
    NumEntries: windows.DWORD,
    Table: [1]MIB_IF_ROW2,
};

const SOCKET_ADDRESS = extern struct {
    lpSockaddr: ?*std.c.sockaddr,
    iSockaddrLength: i32,
};

const IP_ADAPTER_UNICAST_ADDRESS_LH = extern struct {
    Alignment: u64,
    Next: ?*IP_ADAPTER_UNICAST_ADDRESS_LH,
    Address: SOCKET_ADDRESS,
    PrefixOrigin: u32,
    SuffixOrigin: u32,
    DadState: u32,
    ValidLifetime: u32,
    PreferredLifetime: u32,
    LeaseLifetime: u32,
    OnLinkPrefixLength: u8,
};

const IP_ADAPTER_ADDRESSES_LH = extern struct {
    Alignment: u64,
    Next: ?*IP_ADAPTER_ADDRESSES_LH,
    AdapterName: ?[*:0]u8,
    FirstUnicastAddress: ?*IP_ADAPTER_UNICAST_ADDRESS_LH,
    FirstAnycastAddress: ?*anyopaque,
    FirstMulticastAddress: ?*anyopaque,
    FirstDnsServerAddress: ?*anyopaque,
    DnsSuffix: ?[*:0]u16,
    Description: ?[*:0]u16,
    FriendlyName: ?[*:0]u16,
    PhysicalAddress: [8]u8,
    PhysicalAddressLength: u32,
    Flags: u32,
    Mtu: u32,
    IfType: u32,
    OperStatus: u32,
    Ipv6IfIndex: u32,
    ZoneIndices: [16]u32,
    FirstPrefix: ?*anyopaque,
};

const TH32CS_SNAPPROCESS: windows.DWORD = 0x00000002;
const DRIVE_FIXED: windows.DWORD = 3;
const KEY_QUERY_VALUE: u32 = 0x0001;
const KEY_ENUMERATE_SUB_KEYS: u32 = 0x0008;
const REG_SZ: windows.DWORD = 1;
const REG_EXPAND_SZ: windows.DWORD = 2;
const REG_DWORD: windows.DWORD = 4;
const AF_UNSPEC: u32 = 0;
const AF_INET: u32 = 2;
const AF_INET6: u32 = 23;
const ERROR_BUFFER_OVERFLOW: windows.DWORD = 111;
const IF_TYPE_SOFTWARE_LOOPBACK: u32 = 24;
const NET_IF_ACCESS_LOOPBACK: u32 = 1;
const IF_OPER_STATUS_UP: u32 = 1;
const IF_ROW_FILTER_INTERFACE: u8 = 0x02;
const TCP_TABLE_OWNER_PID_ALL: u32 = 5;
const UDP_TABLE_OWNER_PID: u32 = 1;
const RELATION_PROCESSOR_CORE: u32 = 0;
const COMPUTER_NAME_DNS_HOSTNAME: u32 = 1;

const current_version_key = "SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion";
const cpu_key = "HARDWARE\\DESCRIPTION\\System\\CentralProcessor\\0";
const bios_key = "HARDWARE\\DESCRIPTION\\System\\BIOS";
const display_class_key = "SYSTEM\\CurrentControlSet\\Control\\Class\\{4d36e968-e325-11ce-bfc1-08002be10318}";

extern "kernel32" fn GetSystemTimes(
    lpIdleTime: *FILETIME,
    lpKernelTime: *FILETIME,
    lpUserTime: *FILETIME,
) callconv(.winapi) windows.BOOL;

extern "kernel32" fn GlobalMemoryStatusEx(lpBuffer: *MEMORYSTATUSEX) callconv(.winapi) windows.BOOL;

extern "kernel32" fn GetLogicalProcessorInformationEx(
    relationship: u32,
    buffer: ?*anyopaque,
    length: *windows.DWORD,
) callconv(.winapi) windows.BOOL;

extern "kernel32" fn GetComputerNameExW(
    name_type: u32,
    buffer: [*]u16,
    size: *windows.DWORD,
) callconv(.winapi) windows.BOOL;

extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;

extern "kernel32" fn GetLogicalDrives() callconv(.winapi) windows.DWORD;

extern "kernel32" fn GetDriveTypeW(lpRootPathName: [*:0]const u16) callconv(.winapi) windows.DWORD;

extern "kernel32" fn GetDiskFreeSpaceExW(
    lpDirectoryName: [*:0]const u16,
    lpFreeBytesAvailableToCaller: ?*ULARGE_INTEGER,
    lpTotalNumberOfBytes: ?*ULARGE_INTEGER,
    lpTotalNumberOfFreeBytes: ?*ULARGE_INTEGER,
) callconv(.winapi) windows.BOOL;

extern "kernel32" fn GetVolumeInformationW(
    lpRootPathName: [*:0]const u16,
    lpVolumeNameBuffer: ?[*]u16,
    nVolumeNameSize: windows.DWORD,
    lpVolumeSerialNumber: ?*windows.DWORD,
    lpMaximumComponentLength: ?*windows.DWORD,
    lpFileSystemFlags: ?*windows.DWORD,
    lpFileSystemNameBuffer: ?[*]u16,
    nFileSystemNameSize: windows.DWORD,
) callconv(.winapi) windows.BOOL;

extern "kernel32" fn CreateToolhelp32Snapshot(
    dwFlags: windows.DWORD,
    th32ProcessID: windows.DWORD,
) callconv(.winapi) windows.HANDLE;

extern "kernel32" fn Process32FirstW(
    hSnapshot: windows.HANDLE,
    lppe: *PROCESSENTRY32W,
) callconv(.winapi) windows.BOOL;

extern "kernel32" fn Process32NextW(
    hSnapshot: windows.HANDLE,
    lppe: *PROCESSENTRY32W,
) callconv(.winapi) windows.BOOL;

extern "kernel32" fn CloseHandle(hObject: windows.HANDLE) callconv(.winapi) windows.BOOL;

extern "advapi32" fn RegOpenKeyExW(
    hKey: windows.HKEY,
    lpSubKey: [*:0]const u16,
    ulOptions: windows.DWORD,
    samDesired: u32,
    phkResult: *windows.HKEY,
) callconv(.winapi) i32;

extern "advapi32" fn RegQueryValueExW(
    hKey: windows.HKEY,
    lpValueName: [*:0]const u16,
    lpReserved: ?*windows.DWORD,
    lpType: ?*windows.DWORD,
    lpData: ?[*]u8,
    lpcbData: *windows.DWORD,
) callconv(.winapi) i32;

extern "advapi32" fn RegCloseKey(hKey: windows.HKEY) callconv(.winapi) i32;

extern "advapi32" fn RegEnumKeyExW(
    key: windows.HKEY,
    index: windows.DWORD,
    name: [*]u16,
    name_length: *windows.DWORD,
    reserved: ?*windows.DWORD,
    class: ?[*]u16,
    class_length: ?*windows.DWORD,
    last_write_time: ?*FILETIME,
) callconv(.winapi) i32;

extern "iphlpapi" fn GetIfTable2(table: *?*MIB_IF_TABLE2) callconv(.winapi) windows.DWORD;

extern "iphlpapi" fn FreeMibTable(memory: *anyopaque) callconv(.winapi) void;

extern "iphlpapi" fn GetExtendedTcpTable(
    table: ?*anyopaque,
    size: *windows.DWORD,
    order: windows.BOOL,
    family: u32,
    table_class: u32,
    reserved: u32,
) callconv(.winapi) windows.DWORD;

extern "iphlpapi" fn GetExtendedUdpTable(
    table: ?*anyopaque,
    size: *windows.DWORD,
    order: windows.BOOL,
    family: u32,
    table_class: u32,
    reserved: u32,
) callconv(.winapi) windows.DWORD;

extern "iphlpapi" fn GetAdaptersAddresses(
    family: u32,
    flags: u32,
    reserved: ?*anyopaque,
    adapter_addresses: ?*IP_ADAPTER_ADDRESSES_LH,
    size_pointer: *windows.DWORD,
) callconv(.winapi) windows.DWORD;

pub fn basicInfo(allocator: std.mem.Allocator) !common.BasicInfo {
    const memory = memAndSwapInfo() catch MemAndSwapInfo{};
    const disk = cachedDiskInfo("") catch common.DiskInfo{};
    var info = common.BasicInfo{
        .cpu = .{
            .name = cpuName(allocator) catch "Unknown",
            .architecture = normalizeArch(@tagName(builtin.cpu.arch)),
            .cores = cpuCoreCount(),
            .physical_cores = cpuPhysicalCoreCount(allocator) catch 0,
            .usage = 0.001,
        },
        .os_name = osName(allocator) catch "Microsoft Windows",
        .kernel_version = kernelVersion(allocator) catch "",
        .mem_total = memory.ram.total,
        .swap_total = memory.swap.total,
        .disk_total = disk.total,
        .gpu_name = gpuName(allocator) catch "None",
        .virtualization = virtualization(allocator) catch "none",
    };
    fillLocalIp(allocator, &info);
    return info;
}

pub fn snapshot(options: common.SnapshotOptions) !common.Snapshot {
    const memory = memAndSwapInfo() catch MemAndSwapInfo{};
    return .{
        .cpu = .{
            .architecture = normalizeArch(@tagName(builtin.cpu.arch)),
            .cores = cpuCoreCount(),
            .usage = cpuUsage() catch 0.001,
        },
        .ram = memory.ram,
        .swap = memory.swap,
        .load = .{},
        .disk = cachedDiskInfo(options.include_mountpoints) catch .{},
        .network = networkInfo(options) catch .{},
        .connections = connectionsInfo(),
        .uptime = uptime(),
        .process = cachedProcessCount() catch 0,
        .gpu_json = if (options.enable_gpu) detailedGpuJson(std.heap.page_allocator) catch "" else "",
        .message = "",
    };
}

pub fn diskList(allocator: std.mem.Allocator) ![]common.DiskMount {
    var list: std.ArrayList(common.DiskMount) = .empty;
    const drives = GetLogicalDrives();
    var index: u8 = 0;
    while (index < 26) : (index += 1) {
        if ((drives & (@as(windows.DWORD, 1) << @as(u5, @intCast(index)))) == 0) continue;
        const root = driveRoot(index);
        if (GetDriveTypeW(&root) != DRIVE_FIXED) continue;
        try list.append(allocator, .{
            .mountpoint = try std.fmt.allocPrint(allocator, "{c}:\\", .{'A' + index}),
            .fstype = fsTypeForRoot(allocator, &root) catch try allocator.dupe(u8, "unknown"),
        });
    }
    return list.toOwnedSlice(allocator);
}

pub fn monitoringDiskList(allocator: std.mem.Allocator, include_mountpoints: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (include_mountpoints.len != 0) {
        var mounts = std.mem.splitScalar(u8, include_mountpoints, ';');
        while (mounts.next()) |raw| {
            const mountpoint = std.mem.trim(u8, raw, " \t\r\n");
            if (mountpoint.len != 0) try out.append(allocator, try allocator.dupe(u8, mountpoint));
        }
        return out.toOwnedSlice(allocator);
    }
    const disks = try diskList(allocator);
    defer freeDiskMounts(allocator, disks);
    for (disks) |disk| {
        try out.append(allocator, try std.fmt.allocPrint(allocator, "{s} ({s})", .{ disk.mountpoint, disk.fstype }));
    }
    return out.toOwnedSlice(allocator);
}

pub fn interfaceList(allocator: std.mem.Allocator, include_nics: []const u8, exclude_nics: []const u8) ![]const []const u8 {
    var table_ptr: ?*MIB_IF_TABLE2 = null;
    if (GetIfTable2(&table_ptr) != 0) return error.WinApiFailed;
    const table = table_ptr orelse return error.WinApiFailed;
    defer FreeMibTable(table);
    const rows: [*]const MIB_IF_ROW2 = @ptrCast(&table.Table[0]);

    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |name| allocator.free(name);
        out.deinit(allocator);
    }

    var utf8: [1024]u8 = undefined;
    for (0..table.NumEntries) |i| {
        const name = interfaceName(&rows[i], &utf8) orelse continue;
        if (!common.shouldIncludeNetworkInterface(name, include_nics, exclude_nics, .windows))
            continue;
        try out.ensureUnusedCapacity(allocator, 1);
        out.appendAssumeCapacity(try allocator.dupe(u8, name));
    }
    return out.toOwnedSlice(allocator);
}

pub fn localIpFromInterfaces(allocator: std.mem.Allocator, include_nics: []const u8, exclude_nics: []const u8) !common.LocalIpInfo {
    return detectLocalIpFromInterfaces(allocator, include_nics, exclude_nics);
}

pub fn canProbeIpv6(_: std.mem.Allocator, _: []const u8, _: []const u8) !bool {
    return true;
}

fn cpuCoreCount() u32 {
    return @intCast(std.Thread.getCpuCount() catch 1);
}

fn cpuPhysicalCoreCount(allocator: std.mem.Allocator) !u32 {
    const cached = cached_cpu_physical_cores.load(.acquire);
    if (cached != unknown_cpu_physical_cores) return cached;

    var size: windows.DWORD = 0;
    if (GetLogicalProcessorInformationEx(RELATION_PROCESSOR_CORE, null, &size) != .FALSE or
        windows.GetLastError() != .INSUFFICIENT_BUFFER)
    {
        return error.WinApiFailed;
    }
    const buffer = try allocator.alignedAlloc(u8, .@"8", size);
    defer allocator.free(buffer);
    if (GetLogicalProcessorInformationEx(RELATION_PROCESSOR_CORE, buffer.ptr, &size) == .FALSE) {
        return error.WinApiFailed;
    }

    var total: u32 = 0;
    var records: []const u8 = buffer[0..size];
    while (records.len != 0) {
        if (records.len < 8) return error.InvalidProcessorInformation;
        const relationship = std.mem.readInt(u32, records[0..4], .little);
        const record_size = std.mem.readInt(u32, records[4..8], .little);
        if (record_size < 8 or record_size > records.len) return error.InvalidProcessorInformation;
        if (relationship == RELATION_PROCESSOR_CORE) total += 1;
        records = records[record_size..];
    }

    cached_cpu_physical_cores.store(total, .release);
    return total;
}

fn cpuName(allocator: std.mem.Allocator) ![]const u8 {
    return readRegistryStringValue(allocator, cpu_key, "ProcessorNameString");
}

fn osName(allocator: std.mem.Allocator) ![]const u8 {
    const product = try readRegistryStringValue(allocator, current_version_key, "ProductName");
    defer allocator.free(product);
    const build = currentBuildNumber(allocator) catch 0;
    return normalizeWindowsProductName(allocator, product, build);
}

fn kernelVersion(allocator: std.mem.Allocator) ![]const u8 {
    const build = try readRegistryStringValue(allocator, current_version_key, "CurrentBuild");
    errdefer allocator.free(build);
    const ubr = readRegistryDwordValue(allocator, current_version_key, "UBR") catch return build;
    return std.fmt.allocPrint(allocator, "{s}.{d}", .{ build, ubr });
}

fn currentBuildNumber(allocator: std.mem.Allocator) !u32 {
    const build = try readRegistryStringValue(allocator, current_version_key, "CurrentBuild");
    defer allocator.free(build);
    return std.fmt.parseInt(u32, std.mem.trim(u8, build, " \t\r\n"), 10);
}

fn normalizeWindowsProductName(allocator: std.mem.Allocator, product_name: []const u8, build_number: u32) ![]const u8 {
    if (std.mem.indexOf(u8, product_name, "Server") != null) return allocator.dupe(u8, product_name);
    if (std.mem.indexOf(u8, product_name, "Windows 11") != null) return allocator.dupe(u8, product_name);
    if (build_number < 22000) return allocator.dupe(u8, product_name);

    if (std.mem.startsWith(u8, product_name, "Windows 10 ")) {
        return std.fmt.allocPrint(allocator, "Windows 11 {s}", .{product_name["Windows 10 ".len..]});
    }
    if (std.mem.eql(u8, product_name, "Windows 10")) {
        return allocator.dupe(u8, "Windows 11");
    }
    if (std.mem.indexOf(u8, product_name, "Windows 10")) |idx| {
        return std.fmt.allocPrint(allocator, "{s}Windows 11{s}", .{ product_name[0..idx], product_name[idx + "Windows 10".len ..] });
    }
    return allocator.dupe(u8, product_name);
}

fn cpuUsage() !f64 {
    const current = try systemCpuTimes();

    sample_mutex.lock();
    defer sample_mutex.unlock();

    const usage = if (previous_cpu) |previous| common.cpuUsagePercent(previous, current) else 0.001;
    previous_cpu = current;
    return if (usage <= 0.001) 0.001 else usage;
}

fn systemCpuTimes() !common.CpuTimes {
    var idle: FILETIME = undefined;
    var kernel: FILETIME = undefined;
    var user: FILETIME = undefined;
    if (GetSystemTimes(&idle, &kernel, &user) == .FALSE) return error.WinApiFailed;
    const idle_value = fileTimeToU64(idle);
    const kernel_value = fileTimeToU64(kernel);
    const user_value = fileTimeToU64(user);
    return .{
        .idle = idle_value,
        .total = kernel_value + user_value,
    };
}

fn fileTimeToU64(value: FILETIME) u64 {
    return (@as(u64, value.dwHighDateTime) << 32) | value.dwLowDateTime;
}

const MemAndSwapInfo = struct {
    ram: common.MemInfo = .{},
    swap: common.MemInfo = .{},
};

fn memAndSwapInfo() !MemAndSwapInfo {
    return memAndSwapFromStatus(try memoryStatus());
}

fn memAndSwapFromStatus(status: MEMORYSTATUSEX) MemAndSwapInfo {
    const swap_total = status.ullTotalPageFile -| status.ullTotalPhys;
    const swap_available = status.ullAvailPageFile -| status.ullAvailPhys;
    return .{
        .ram = .{
            .total = status.ullTotalPhys,
            .used = status.ullTotalPhys -| status.ullAvailPhys,
        },
        .swap = .{
            .total = swap_total,
            .used = swap_total -| swap_available,
        },
    };
}

fn memoryStatus() !MEMORYSTATUSEX {
    var status = std.mem.zeroes(MEMORYSTATUSEX);
    status.dwLength = @sizeOf(MEMORYSTATUSEX);
    if (GlobalMemoryStatusEx(&status) == .FALSE) return error.WinApiFailed;
    return status;
}

fn cachedDiskInfo(include_mountpoints: []const u8) !common.DiskInfo {
    {
        disk_mutex.lock();
        defer disk_mutex.unlock();
        if (std.mem.eql(u8, disk_cache_mountpoints, include_mountpoints)) {
            if (disk_cache.get(compat.monotonicMilliTimestamp())) |value| return value;
        }
    }

    const allocator = std.heap.page_allocator;
    const value = try diskInfoWithMountpoints(allocator, include_mountpoints);

    disk_mutex.lock();
    defer disk_mutex.unlock();

    const now_ms = compat.monotonicMilliTimestamp();
    if (std.mem.eql(u8, disk_cache_mountpoints, include_mountpoints)) {
        if (disk_cache.get(now_ms)) |cached| return cached;
    } else {
        const mountpoints = try allocator.dupe(u8, include_mountpoints);
        allocator.free(disk_cache_mountpoints);
        disk_cache_mountpoints = mountpoints;
    }
    disk_cache.put(now_ms, disk_ttl_ms, value);
    return value;
}

fn diskInfoWithMountpoints(allocator: std.mem.Allocator, include_mountpoints: []const u8) !common.DiskInfo {
    if (include_mountpoints.len != 0) {
        var total = common.DiskInfo{};
        var mounts = std.mem.splitScalar(u8, include_mountpoints, ';');
        while (mounts.next()) |raw_mount| {
            const mountpoint = std.mem.trim(u8, raw_mount, " \t\r\n");
            if (mountpoint.len == 0) continue;
            const usage = diskUsageForPath(allocator, mountpoint) catch continue;
            total.total += usage.total;
            total.used += usage.used;
        }
        return total;
    }

    var total = common.DiskInfo{};
    const drives = GetLogicalDrives();
    var index: u8 = 0;
    while (index < 26) : (index += 1) {
        if ((drives & (@as(windows.DWORD, 1) << @as(u5, @intCast(index)))) == 0) continue;
        const root = driveRoot(index);
        if (GetDriveTypeW(&root) != DRIVE_FIXED) continue;
        const usage = diskUsageForRoot(&root) catch continue;
        total.total += usage.total;
        total.used += usage.used;
    }
    return total;
}

fn diskUsageForPath(allocator: std.mem.Allocator, path: []const u8) !common.DiskInfo {
    const path_w = try std.unicode.wtf8ToWtf16LeAllocZ(allocator, path);
    defer allocator.free(path_w);
    return diskUsageForRoot(path_w);
}

fn diskUsageForRoot(root: [:0]const u16) !common.DiskInfo {
    var total_bytes = ULARGE_INTEGER{ .QuadPart = 0 };
    var free_bytes = ULARGE_INTEGER{ .QuadPart = 0 };
    if (GetDiskFreeSpaceExW(root.ptr, null, &total_bytes, &free_bytes) == .FALSE) return error.WinApiFailed;
    return .{
        .total = total_bytes.QuadPart,
        .used = if (total_bytes.QuadPart >= free_bytes.QuadPart) total_bytes.QuadPart - free_bytes.QuadPart else 0,
    };
}

fn fsTypeForRoot(allocator: std.mem.Allocator, root: [:0]const u16) ![]const u8 {
    var fs_name: [64]u16 = std.mem.zeroes([64]u16);
    if (GetVolumeInformationW(root.ptr, null, 0, null, null, null, &fs_name, fs_name.len) == .FALSE) return error.WinApiFailed;
    const end = std.mem.indexOfScalar(u16, &fs_name, 0) orelse fs_name.len;
    return std.unicode.utf16LeToUtf8Alloc(allocator, fs_name[0..end]);
}

fn networkInfo(options: common.SnapshotOptions) !common.NetworkInfo {
    var table_ptr: ?*MIB_IF_TABLE2 = null;
    if (GetIfTable2(&table_ptr) != 0) return error.WinApiFailed;
    const table = table_ptr orelse return error.WinApiFailed;
    defer FreeMibTable(table);
    const rows: [*]const MIB_IF_ROW2 = @ptrCast(&table.Table[0]);

    const allocator = std.heap.page_allocator;
    const samples = try parseWindowsNicSamples(allocator, rows[0..table.NumEntries], options.include_nics, options.exclude_nics);
    defer freeNicSamples(allocator, samples);
    sample_mutex.lock();
    defer sample_mutex.unlock();
    const rates = try network_tracker.update(allocator, samples, compat.monotonicMilliTimestamp(), compat.milliTimestamp(), options.host_proc);
    var current = common.NetworkInfo{ .up = rates.up, .down = rates.down, .totalUp = rates.total_up, .totalDown = rates.total_down };
    if (options.month_rotate != 0) {
        const totals = report_netstatic.applyMonthlyTotalsFiltered(std.heap.page_allocator, options.month_rotate, options.include_nics, options.exclude_nics);
        current.totalUp = totals.up;
        current.totalDown = totals.down;
    }
    return current;
}

pub const NetworkRow = MIB_IF_ROW2;

/// Matches netstatic's first eligible row per LUID and per interface name.
pub fn parseWindowsNicSamples(allocator: std.mem.Allocator, rows: []const MIB_IF_ROW2, include_nics: []const u8, exclude_nics: []const u8) ![]compat.net_counter.NicSample {
    var samples: std.ArrayList(compat.net_counter.NicSample) = .empty;
    errdefer {
        for (samples.items) |sample| allocator.free(sample.name);
        samples.deinit(allocator);
    }
    var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer seen.deinit(allocator);
    var utf8: [1024]u8 = undefined;
    for (rows) |*row| {
        if (seen.contains(row.InterfaceLuid)) continue;
        const name = interfaceName(row, &utf8) orelse continue;
        try seen.put(allocator, row.InterfaceLuid, {});
        if (!common.shouldIncludeNetworkInterface(name, include_nics, exclude_nics, .windows)) continue;
        var duplicate = false;
        for (samples.items) |sample| {
            if (std.mem.eql(u8, name, sample.name)) {
                duplicate = true;
                break;
            }
        }
        if (duplicate) continue;
        try samples.ensureUnusedCapacity(allocator, 1);
        samples.appendAssumeCapacity(.{ .name = try allocator.dupe(u8, name), .counters = .{ .rx = row.InOctets, .tx = row.OutOctets } });
    }
    return samples.toOwnedSlice(allocator);
}

pub fn freeNicSamples(allocator: std.mem.Allocator, samples: []const compat.net_counter.NicSample) void {
    for (samples) |sample| allocator.free(sample.name);
    allocator.free(samples);
}

fn interfaceName(row: *const MIB_IF_ROW2, utf8: *[1024]u8) ?[]const u8 {
    if (!interfacePassesPreFilter(row)) return null;
    const alias_end = compat.utf16BufLen(&row.Alias);
    const utf16 = if (alias_end != 0)
        row.Alias[0..alias_end]
    else
        row.Description[0..compat.utf16BufLen(&row.Description)];
    if (utf16.len == 0) return null;
    comptime std.debug.assert(@typeInfo(@FieldType(MIB_IF_ROW2, "Alias")).array.len * 3 <= 1024);
    comptime std.debug.assert(@typeInfo(@FieldType(MIB_IF_ROW2, "Description")).array.len * 3 <= 1024);
    const len = std.unicode.utf16LeToUtf8(utf8, utf16) catch return null;
    const name = utf8[0..len];
    if (containsIgnoreCase(name, "loopback")) return null;
    return name;
}

fn interfacePassesPreFilter(row: *const MIB_IF_ROW2) bool {
    if (row.OperStatus != IF_OPER_STATUS_UP) return false;
    if ((row.InterfaceAndOperStatusFlags & IF_ROW_FILTER_INTERFACE) != 0) return false;
    if (row.Type == IF_TYPE_SOFTWARE_LOOPBACK) return false;
    return row.AccessType != NET_IF_ACCESS_LOOPBACK;
}

var connection_mutex: compat.Mutex = .{};
var connection_cache: TtlCache(common.ConnectionInfo) = .{};
var tcp4_table: net.WindowsConnectionTable = .{};
var tcp6_table: net.WindowsConnectionTable = .{};
var udp4_table: net.WindowsConnectionTable = .{};
var udp6_table: net.WindowsConnectionTable = .{};

fn connectionsInfo() common.ConnectionInfo {
    connection_mutex.lock();
    defer connection_mutex.unlock();
    if (connection_cache.get(compat.monotonicMilliTimestamp())) |value| return value;

    const allocator = std.heap.page_allocator;
    const value: common.ConnectionInfo = .{
        .tcp = tcp4_table.count(allocator, TableReader{
            .tcp = true,
            .family = AF_INET,
            .row_size = @sizeOf(MIB_TCPROW_OWNER_PID),
        }) + tcp6_table.count(allocator, TableReader{
            .tcp = true,
            .family = AF_INET6,
            .row_size = @sizeOf(MIB_TCP6ROW_OWNER_PID),
        }),
        .udp = udp4_table.count(allocator, TableReader{
            .tcp = false,
            .family = AF_INET,
            .row_size = @sizeOf(MIB_UDPROW_OWNER_PID),
        }) + udp6_table.count(allocator, TableReader{
            .tcp = false,
            .family = AF_INET6,
            .row_size = @sizeOf(MIB_UDP6ROW_OWNER_PID),
        }),
    };
    connection_cache.put(compat.monotonicMilliTimestamp(), connections_ttl_ms, value);
    return value;
}

const MIB_TCPROW_OWNER_PID = extern struct {
    dwState: u32,
    dwLocalAddr: u32,
    dwLocalPort: u32,
    dwRemoteAddr: u32,
    dwRemotePort: u32,
    dwOwningPid: u32,
};

const MIB_TCP6ROW_OWNER_PID = extern struct {
    ucLocalAddr: [16]u8,
    dwLocalScopeId: u32,
    dwLocalPort: u32,
    ucRemoteAddr: [16]u8,
    dwRemoteScopeId: u32,
    dwRemotePort: u32,
    dwState: u32,
    dwOwningPid: u32,
};

const MIB_UDPROW_OWNER_PID = extern struct {
    dwLocalAddr: u32,
    dwLocalPort: u32,
    dwOwningPid: u32,
};

const MIB_UDP6ROW_OWNER_PID = extern struct {
    ucLocalAddr: [16]u8,
    dwLocalScopeId: u32,
    dwLocalPort: u32,
    dwOwningPid: u32,
};

comptime {
    std.debug.assert(@sizeOf(MIB_TCPROW_OWNER_PID) == 24);
    std.debug.assert(@sizeOf(MIB_TCP6ROW_OWNER_PID) == 56);
    std.debug.assert(@sizeOf(MIB_UDPROW_OWNER_PID) == 12);
    std.debug.assert(@sizeOf(MIB_UDP6ROW_OWNER_PID) == 28);
}

const TableReader = struct {
    tcp: bool,
    family: u32,
    row_size: usize,

    pub fn read(self: TableReader, buffer: []u8, size: *u32) u32 {
        const ptr: ?*anyopaque = if (buffer.len == 0) null else buffer.ptr;
        return if (self.tcp)
            GetExtendedTcpTable(ptr, size, .FALSE, self.family, TCP_TABLE_OWNER_PID_ALL, 0)
        else
            GetExtendedUdpTable(ptr, size, .FALSE, self.family, UDP_TABLE_OWNER_PID, 0);
    }
};

fn cachedProcessCount() !u64 {
    process_mutex.lock();
    defer process_mutex.unlock();
    if (process_cache.get(compat.monotonicMilliTimestamp())) |value| return value;

    const value = try processCount();
    process_cache.put(compat.monotonicMilliTimestamp(), process_ttl_ms, value);
    return value;
}

fn processCount() !u64 {
    const snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    if (snap == windows.INVALID_HANDLE_VALUE) return error.WinApiFailed;
    defer _ = CloseHandle(snap);

    var entry = std.mem.zeroes(PROCESSENTRY32W);
    entry.dwSize = @sizeOf(PROCESSENTRY32W);
    if (Process32FirstW(snap, &entry) == .FALSE) {
        if (windows.GetLastError() == .NO_MORE_FILES) return 0;
        return error.WinApiFailed;
    }

    var count: u64 = 1;
    while (Process32NextW(snap, &entry) != .FALSE) count += 1;
    if (windows.GetLastError() != .NO_MORE_FILES) return error.WinApiFailed;
    return count;
}

fn uptime() u64 {
    return GetTickCount64() / std.time.ms_per_s;
}

fn gpuName(allocator: std.mem.Allocator) ![]const u8 {
    return gpu_idd.gpuName(allocator, registryGpuName);
}

fn registryGpuName(allocator: std.mem.Allocator) ![]const u8 {
    const path = std.unicode.utf8ToUtf16LeStringLiteral(display_class_key);
    var class_key: windows.HKEY = undefined;
    if (RegOpenKeyExW(windows.HKEY_LOCAL_MACHINE, path, 0, KEY_ENUMERATE_SUB_KEYS, &class_key) != 0) {
        return error.RegistryOpenFailed;
    }
    defer _ = RegCloseKey(class_key);

    var names: gpu.NameList = .{};
    defer names.deinit(allocator);
    var index: windows.DWORD = 0;
    while (true) : (index += 1) {
        // Registry key names are at most 255 UTF-16 code units.
        var subkey: [256]u16 = undefined;
        var length: windows.DWORD = subkey.len;
        switch (RegEnumKeyExW(class_key, index, &subkey, &length, null, null, null, null)) {
            0 => {},
            @intFromEnum(windows.Win32Error.NO_MORE_ITEMS) => break,
            else => return error.RegistryReadFailed,
        }
        const subkey_z = subkey[0..length :0];
        var adapter: windows.HKEY = undefined;
        switch (RegOpenKeyExW(class_key, subkey_z.ptr, 0, KEY_QUERY_VALUE, &adapter)) {
            0 => {},
            @intFromEnum(windows.Win32Error.FILE_NOT_FOUND),
            @intFromEnum(windows.Win32Error.ACCESS_DENIED),
            => continue,
            else => return error.RegistryOpenFailed,
        }
        defer _ = RegCloseKey(adapter);

        const value_name = std.unicode.utf8ToUtf16LeStringLiteral("DriverDesc");
        const name = readRegistryString(allocator, adapter, value_name) catch |err| switch (err) {
            error.RegistryValueNotFound => continue,
            else => return err,
        };
        defer allocator.free(name);
        try names.append(allocator, name);
    }
    return names.format(allocator, "None");
}

fn detailedGpuJson(allocator: std.mem.Allocator) ![]const u8 {
    gpu_mutex.lock();
    defer gpu_mutex.unlock();

    if (gpu_cache.get(compat.monotonicMilliTimestamp())) |cached| {
        // The reporting caller owns its JSON even if another snapshot refreshes the cache.
        return allocator.dupe(u8, try cached);
    }

    const cache_allocator = std.heap.page_allocator;
    const result = queryDetailedGpuJson(cache_allocator);
    const ttl_ms: i64 = if (result) |_| gpu_positive_ttl_ms else |err| switch (err) {
        error.OutOfMemory => return err,
        else => gpu_negative_ttl_ms,
    };
    if (gpu_cache.value) |previous| {
        if (previous) |json| cache_allocator.free(json) else |_| {}
    }
    gpu_cache.put(compat.monotonicMilliTimestamp(), ttl_ms, result);
    return allocator.dupe(u8, try result);
}

const NvidiaSmiLocation = enum { SystemRoot, ProgramFiles };

fn nvidiaSmiPath(
    allocator: std.mem.Allocator,
    location: NvidiaSmiLocation,
    directory: []const u8,
) !?[]const u8 {
    if (directory.len < 3 or !std.ascii.isAlphabetic(directory[0]) or directory[1] != ':')
        return null;
    if (directory[2] != '\\' and directory[2] != '/') return null;
    const subpath = switch (location) {
        .SystemRoot => "System32\\nvidia-smi.exe",
        .ProgramFiles => "NVIDIA Corporation\\NVSMI\\nvidia-smi.exe",
    };
    return try std.fs.path.join(allocator, &.{ directory, subpath });
}

fn resolveNvidiaSmi(allocator: std.mem.Allocator) ![]const u8 {
    for ([_]NvidiaSmiLocation{ .SystemRoot, .ProgramFiles }) |location| {
        const directory = compat.getEnvVarOwned(allocator, @tagName(location)) catch |err|
            switch (err) {
                error.EnvironmentVariableMissing => continue,
                else => return err,
            };
        defer allocator.free(directory);

        const path = (try nvidiaSmiPath(allocator, location, directory)) orelse continue;
        const stat = compat.statFile(path) catch |err| {
            allocator.free(path);
            switch (err) {
                error.FileNotFound, error.NotDir, error.IsDir => continue,
                else => return err,
            }
        };
        if (stat.kind == .file) return path;
        allocator.free(path);
    }
    return error.CommandFailed;
}

fn queryDetailedGpuJson(allocator: std.mem.Allocator) ![]const u8 {
    const executable = try resolveNvidiaSmi(allocator);
    defer allocator.free(executable);
    const result = try compat.runOutputWindows(
        allocator,
        &.{
            executable,
            "--query-gpu=name,memory.total,memory.used,utilization.gpu,temperature.gpu",
            "--format=csv,noheader,nounits",
        },
        256 * 1024,
    );
    defer allocator.free(result.stdout);
    if (result.term != .exited or result.term.exited != 0) return error.CommandFailed;
    return gpu.allocNvidiaDetailedJson(allocator, result.stdout);
}

fn virtualization(allocator: std.mem.Allocator) ![]const u8 {
    const manufacturer = readRegistryStringValue(allocator, bios_key, "SystemManufacturer") catch |err| switch (err) {
        error.RegistryValueNotFound => "",
        else => return err,
    };
    defer allocator.free(manufacturer);
    const model = readRegistryStringValue(allocator, bios_key, "SystemProductName") catch |err| switch (err) {
        error.RegistryValueNotFound => "",
        else => return err,
    };
    defer allocator.free(model);
    return allocator.dupe(u8, virtualizationFromBios(manufacturer, model));
}

fn virtualizationFromBios(manufacturer: []const u8, model: []const u8) []const u8 {
    if (containsIgnoreCase(manufacturer, "vmware") or containsIgnoreCase(model, "vmware")) return "vmware";
    if (containsIgnoreCase(manufacturer, "microsoft") and
        (containsIgnoreCase(model, "virtual") or containsIgnoreCase(model, "hyper-v"))) return "microsoft";
    if (containsIgnoreCase(manufacturer, "oracle") or containsIgnoreCase(manufacturer, "innotek") or
        containsIgnoreCase(model, "virtualbox")) return "oracle";
    if (containsIgnoreCase(manufacturer, "qemu") or containsIgnoreCase(model, "qemu")) return "qemu";
    if (containsIgnoreCase(manufacturer, "kvm") or containsIgnoreCase(model, "kvm")) return "kvm";
    if (containsIgnoreCase(manufacturer, "xen") or containsIgnoreCase(model, "xen") or
        containsIgnoreCase(model, "domu")) return "xen";
    if (containsIgnoreCase(manufacturer, "parallels") or containsIgnoreCase(model, "parallels")) return "parallels";
    if (containsIgnoreCase(model, "virtual")) return "virtualized";
    return "none";
}

fn readRegistryStringValue(allocator: std.mem.Allocator, subkey: []const u8, value_name: []const u8) ![]const u8 {
    const subkey_w = try std.unicode.wtf8ToWtf16LeAllocZ(allocator, subkey);
    defer allocator.free(subkey_w);
    const value_name_w = try std.unicode.wtf8ToWtf16LeAllocZ(allocator, value_name);
    defer allocator.free(value_name_w);

    var key: windows.HKEY = undefined;
    if (RegOpenKeyExW(windows.HKEY_LOCAL_MACHINE, subkey_w.ptr, 0, KEY_QUERY_VALUE, &key) != 0) {
        return error.RegistryOpenFailed;
    }
    defer _ = RegCloseKey(key);
    return readRegistryString(allocator, key, value_name_w.ptr);
}

fn readRegistryString(
    allocator: std.mem.Allocator,
    key: windows.HKEY,
    value_name_w: [*:0]const u16,
) ![]const u8 {
    var value_type: windows.DWORD = 0;
    var size: windows.DWORD = 0;
    switch (RegQueryValueExW(key, value_name_w, null, &value_type, null, &size)) {
        0 => {},
        @intFromEnum(windows.Win32Error.FILE_NOT_FOUND) => return error.RegistryValueNotFound,
        else => return error.RegistryReadFailed,
    }
    if (value_type != REG_SZ and value_type != REG_EXPAND_SZ) return error.RegistryBadType;

    const word_count: usize = @intCast((size + 1) / 2);
    const words = try allocator.alloc(u16, word_count);
    defer allocator.free(words);

    var read_size = size;
    if (RegQueryValueExW(key, value_name_w, null, &value_type, @ptrCast(words.ptr), &read_size) != 0) {
        return error.RegistryReadFailed;
    }
    if (value_type != REG_SZ and value_type != REG_EXPAND_SZ) return error.RegistryBadType;

    var utf16_len: usize = @intCast(read_size / 2);
    if (utf16_len != 0 and words[utf16_len - 1] == 0) utf16_len -= 1;
    return std.unicode.utf16LeToUtf8Alloc(allocator, words[0..utf16_len]);
}

fn readRegistryDwordValue(allocator: std.mem.Allocator, subkey: []const u8, value_name: []const u8) !u32 {
    const subkey_w = try std.unicode.wtf8ToWtf16LeAllocZ(allocator, subkey);
    defer allocator.free(subkey_w);
    const value_name_w = try std.unicode.wtf8ToWtf16LeAllocZ(allocator, value_name);
    defer allocator.free(value_name_w);

    var key: windows.HKEY = undefined;
    if (RegOpenKeyExW(windows.HKEY_LOCAL_MACHINE, subkey_w.ptr, 0, KEY_QUERY_VALUE, &key) != 0) {
        return error.RegistryOpenFailed;
    }
    defer _ = RegCloseKey(key);

    var value_type: windows.DWORD = 0;
    var value: u32 = 0;
    var size: windows.DWORD = @sizeOf(u32);
    if (RegQueryValueExW(key, value_name_w.ptr, null, &value_type, @ptrCast(&value), &size) != 0) return error.RegistryReadFailed;
    if (value_type != REG_DWORD or size != @sizeOf(u32)) return error.RegistryBadType;
    return value;
}

fn fillLocalIp(allocator: std.mem.Allocator, info: *common.BasicInfo) void {
    const local = detectLocalIpFromInterfaces(allocator, "", "") catch detectHostLocalIp(allocator) catch return;
    info.ipv4 = local.ipv4;
    info.ipv6 = local.ipv6;
}

fn detectLocalIpFromInterfaces(allocator: std.mem.Allocator, include_nics: []const u8, exclude_nics: []const u8) !common.LocalIpInfo {
    const work_allocator = std.heap.page_allocator;
    var ipv4: []const u8 = "";
    errdefer allocator.free(ipv4);
    var ipv6: []const u8 = "";
    errdefer allocator.free(ipv6);

    var size: windows.DWORD = 16 * 1024;
    var buf = try work_allocator.alignedAlloc(u8, comptime std.mem.Alignment.fromByteUnits(@alignOf(IP_ADAPTER_ADDRESSES_LH)), size);
    defer work_allocator.free(buf);

    while (true) {
        const rc = GetAdaptersAddresses(AF_UNSPEC, 0, null, @ptrCast(buf.ptr), &size);
        if (rc == 0) break;
        if (rc != ERROR_BUFFER_OVERFLOW) return error.WinApiFailed;
        const next_buf = try work_allocator.alignedAlloc(u8, comptime std.mem.Alignment.fromByteUnits(@alignOf(IP_ADAPTER_ADDRESSES_LH)), size);
        work_allocator.free(buf);
        buf = next_buf;
    }

    var adapter: ?*IP_ADAPTER_ADDRESSES_LH = @ptrCast(buf.ptr);
    while (adapter) |current| : (adapter = current.Next) {
        const nic_name = adapterFriendlyName(allocator, current) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        defer allocator.free(nic_name);
        if (!common.shouldIncludeNetworkInterface(nic_name, include_nics, exclude_nics, .windows)) continue;

        var unicast = current.FirstUnicastAddress;
        while (unicast) |entry| : (unicast = entry.Next) {
            const sockaddr = entry.Address.lpSockaddr orelse continue;
            const ip = formatSocketIp(allocator, sockaddr) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };

            if (ipv4.len == 0 and isUsableIpv4(ip)) {
                ipv4 = ip;
                continue;
            }
            if (ipv6.len == 0 and isUsableIpv6(ip)) {
                ipv6 = ip;
                continue;
            }
            allocator.free(ip);
        }
    }

    if (ipv4.len == 0 and ipv6.len == 0) return error.NoLocalIpFound;
    return .{ .ipv4 = ipv4, .ipv6 = ipv6 };
}

fn adapterFriendlyName(allocator: std.mem.Allocator, adapter: *const IP_ADAPTER_ADDRESSES_LH) ![]const u8 {
    const friendly = adapter.FriendlyName orelse return allocator.dupe(u8, "");
    return std.unicode.utf16LeToUtf8Alloc(allocator, std.mem.span(friendly));
}

fn formatSocketIp(allocator: std.mem.Allocator, sockaddr: *const std.c.sockaddr) ![]const u8 {
    return switch (sockaddr.family) {
        AF_INET => blk: {
            const sa4: *const std.c.sockaddr.in = @ptrCast(@alignCast(sockaddr));
            const bytes: *const [4]u8 = @ptrCast(&sa4.addr);
            break :blk formatIp(allocator, .{ .ip4 = .{ .bytes = bytes.*, .port = 0 } });
        },
        AF_INET6 => blk: {
            const sa6: *const std.c.sockaddr.in6 = @ptrCast(@alignCast(sockaddr));
            const ip: std.Io.net.IpAddress = .{ .ip6 = .{ .bytes = sa6.addr, .port = 0 } };
            break :blk formatIp(allocator, ip);
        },
        else => error.UnsupportedAddressFamily,
    };
}

fn detectHostLocalIp(allocator: std.mem.Allocator) !common.LocalIpInfo {
    var hostname_w: [256]u16 = undefined;
    var hostname_len: windows.DWORD = hostname_w.len;
    if (GetComputerNameExW(COMPUTER_NAME_DNS_HOSTNAME, &hostname_w, &hostname_len) == .FALSE) {
        return error.WinApiFailed;
    }
    var hostname: [hostname_w.len * 3]u8 = undefined;
    const length = try std.unicode.utf16LeToUtf8(&hostname, hostname_w[0..hostname_len]);
    const addresses = try net.resolveAll(allocator, hostname[0..length], 0);
    defer allocator.free(addresses);

    var result: common.LocalIpInfo = .{};
    errdefer allocator.free(result.ipv4);
    errdefer allocator.free(result.ipv6);
    for (addresses) |address| {
        if (address == .ip4 and result.ipv4.len != 0) continue;
        if (address == .ip6 and result.ipv6.len != 0) continue;
        const ip = try formatIp(allocator, address);
        if (address == .ip4 and isUsableIpv4(ip)) {
            result.ipv4 = ip;
        } else if (address == .ip6 and isUsableIpv6(ip)) {
            result.ipv6 = ip;
        } else {
            allocator.free(ip);
        }
        if (result.ipv4.len != 0 and result.ipv6.len != 0) break;
    }
    return result;
}

fn formatIp(allocator: std.mem.Allocator, address: net.Address) ![]const u8 {
    if (address == .ip4) {
        const bytes = address.ip4.bytes;
        return std.fmt.allocPrint(allocator, "{d}.{d}.{d}.{d}", .{
            bytes[0], bytes[1], bytes[2], bytes[3],
        });
    }
    var buffer: [96]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try address.ip6.format(&writer);
    const formatted = writer.buffered();
    return allocator.dupe(u8, formatted[1 .. formatted.len - "]:0".len]);
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    return std.ascii.indexOfIgnoreCase(haystack, needle) != null;
}

fn isUsableIpv4(value: []const u8) bool {
    if (std.mem.indexOfScalar(u8, value, '.') == null) return false;
    if (std.mem.startsWith(u8, value, "127.")) return false;
    if (std.mem.startsWith(u8, value, "169.254.")) return false;
    return true;
}

fn isUsableIpv6(value: []const u8) bool {
    if (std.mem.indexOfScalar(u8, value, ':') == null) return false;
    if (std.ascii.eqlIgnoreCase(value, "::1")) return false;
    if (std.ascii.startsWithIgnoreCase(value, "fe80:")) return false;
    return true;
}

fn driveRoot(index: u8) [4:0]u16 {
    return .{ @as(u16, 'A') + index, ':', '\\', 0 };
}

fn freeDiskMounts(allocator: std.mem.Allocator, disks: []common.DiskMount) void {
    for (disks) |disk| {
        allocator.free(disk.mountpoint);
        allocator.free(disk.fstype);
    }
    allocator.free(disks);
}
