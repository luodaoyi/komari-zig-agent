//! BSD command execution and parsers shared by macOS and FreeBSD collectors.

const builtin = @import("builtin");
const std = @import("std");
const common = @import("common.zig");
const compat = @import("compat");

const safe_command_path = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";

pub fn parseNetstatFiltered(out: []const u8, include_nics: []const u8, exclude_nics: []const u8) common.NetworkInfo {
    const allocator = std.heap.page_allocator;
    const samples = parseNetstatNicSamples(allocator, out, include_nics, exclude_nics) catch return .{};
    defer freeNicSamples(allocator, samples);
    var totals = common.NetworkInfo{};
    for (samples) |sample| {
        totals.totalUp +|= sample.counters.tx;
        totals.totalDown +|= sample.counters.rx;
    }
    return totals;
}

/// Returns owned names, preferring link-layer rows over address rows.
pub fn parseNetstatNicSamples(allocator: std.mem.Allocator, out: []const u8, include_nics: []const u8, exclude_nics: []const u8) ![]compat.net_counter.NicSample {
    var samples: std.ArrayList(compat.net_counter.NicSample) = .empty;
    errdefer {
        for (samples.items) |sample| allocator.free(sample.name);
        samples.deinit(allocator);
    }
    var links: std.ArrayList(bool) = .empty;
    defer links.deinit(allocator);
    var lines = std.mem.splitScalar(u8, out, '\n');
    var header = std.mem.tokenizeAny(u8, lines.next() orelse return samples.toOwnedSlice(allocator), " \t\r");
    var header_count: usize = 0;
    var rx_col: ?usize = null;
    var tx_col: ?usize = null;
    while (header.next()) |field| : (header_count += 1) {
        if (std.mem.eql(u8, field, "Ibytes")) rx_col = header_count;
        if (std.mem.eql(u8, field, "Obytes")) tx_col = header_count;
    }
    if (rx_col == null or tx_col == null) return samples.toOwnedSlice(allocator);
    while (lines.next()) |line| {
        var fields: [32][]const u8 = undefined;
        var count: usize = 0;
        var tokens = std.mem.tokenizeAny(u8, line, " \t\r");
        while (tokens.next()) |field| {
            if (count == fields.len) break;
            fields[count] = field;
            count += 1;
        }
        if (count < 3) continue;
        const name = normalizeNetstatIfaceName(fields[0]);
        if (!common.shouldIncludeNetworkInterface(name, include_nics, exclude_nics, .bsd)) continue;
        // Missing address columns do not change byte-column offsets from the right.
        const rx_offset = header_count - rx_col.?;
        const tx_offset = header_count - tx_col.?;
        if (count < rx_offset or count < tx_offset) continue;
        const counters = compat.net_counter.ByteCounters{
            .rx = std.fmt.parseInt(u64, fields[count - rx_offset], 10) catch continue,
            .tx = std.fmt.parseInt(u64, fields[count - tx_offset], 10) catch continue,
        };
        const link = std.mem.startsWith(u8, fields[2], "<Link#");
        var existing: ?usize = null;
        for (samples.items, 0..) |sample, i| {
            if (std.mem.eql(u8, sample.name, name)) {
                existing = i;
                break;
            }
        }
        if (existing) |i| {
            if (link and !links.items[i]) {
                samples.items[i].counters = counters;
                links.items[i] = true;
            }
            continue;
        }
        try samples.ensureUnusedCapacity(allocator, 1);
        try links.append(allocator, link);
        samples.appendAssumeCapacity(.{ .name = try allocator.dupe(u8, name), .counters = counters });
    }
    return samples.toOwnedSlice(allocator);
}

/// Frees samples returned by the BSD and Darwin collectors.
pub fn freeNicSamples(allocator: std.mem.Allocator, samples: []const compat.net_counter.NicSample) void {
    for (samples) |sample| allocator.free(sample.name);
    allocator.free(samples);
}

/// BSD netstat appends an asterisk to down interfaces.
pub fn normalizeNetstatIfaceName(name: []const u8) []const u8 {
    if (std.mem.endsWith(u8, name, "*")) return name[0 .. name.len - 1];
    return name;
}

pub fn parseNetstatInterfaceNames(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    include_nics: []const u8,
    exclude_nics: []const u8,
) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |item| allocator.free(item);
        out.deinit(allocator);
    }
    var seen = std.StringHashMap(void).init(allocator);
    defer seen.deinit();
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    _ = lines.next();
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        const name = normalizeNetstatIfaceName(fields.next() orelse continue);
        if (!common.shouldIncludeNetworkInterface(name, include_nics, exclude_nics, .bsd)) continue;
        const entry = try seen.getOrPut(name);
        if (entry.found_existing) continue;
        const owned_name = try allocator.dupe(u8, name);
        errdefer allocator.free(owned_name);
        try out.append(allocator, owned_name);
    }
    return out.toOwnedSlice(allocator);
}

/// The returned addresses borrow the ifconfig output.
pub fn parseIfconfigLocalIp(bytes: []const u8, include_nics: []const u8, exclude_nics: []const u8) common.LocalIpInfo {
    var ipv4: []const u8 = "";
    var ipv6: []const u8 = "";
    var allowed = false;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trimEnd(u8, line_raw, " \t\r");
        if (line.len == 0) continue;
        if (line[0] != ' ' and line[0] != '\t') {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const current = line[0..colon];
            allowed = common.shouldIncludeNetworkInterface(current, include_nics, exclude_nics, .bsd);
            continue;
        }
        if (!allowed) continue;
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        const kind = fields.next() orelse continue;
        if (std.mem.eql(u8, kind, "inet")) {
            const addr = fields.next() orelse continue;
            if (ipv4.len == 0) ipv4 = addr;
        } else if (std.mem.eql(u8, kind, "inet6")) {
            const addr = fields.next() orelse continue;
            if (ipv6.len == 0 and !std.mem.startsWith(u8, addr, "fe80:")) ipv6 = addr;
        }
        if (ipv4.len != 0 and ipv6.len != 0) break;
    }
    return .{ .ipv4 = ipv4, .ipv6 = ipv6 };
}

pub fn sysctlInt(allocator: std.mem.Allocator, name: []const u8) !u64 {
    // FreeBSD uses the 64-byte sysctl path with the inherited environment.
    const out = if (builtin.os.tag == .freebsd) blk: {
        const result = try compat.runOutputIgnoreStderr(allocator, &.{ "sysctl", "-n", name }, null, 64);
        break :blk result.stdout;
    } else try commandOutput(allocator, &.{ "sysctl", "-n", name });
    defer allocator.free(out);
    return std.fmt.parseInt(u64, std.mem.trim(u8, out, " \t\r\n"), 10);
}

pub fn commandFirstLine(allocator: std.mem.Allocator, argv: []const []const u8, fallback: []const u8) ![]const u8 {
    const out = commandOutput(allocator, argv) catch return allocator.dupe(u8, fallback);
    defer allocator.free(out);
    var it = std.mem.splitScalar(u8, out, '\n');
    return allocator.dupe(u8, std.mem.trim(u8, it.next() orelse fallback, " \t\r"));
}

pub fn commandOutput(allocator: std.mem.Allocator, argv: []const []const u8) ![]u8 {
    var env = compat.emptyEnvMap(allocator);
    defer env.deinit();
    try env.put("PATH", safe_command_path);
    const max_bytes = if (builtin.os.tag == .freebsd) 256 * 1024 else 512 * 1024;
    const result = try compat.runOutputIgnoreStderr(allocator, argv, &env, max_bytes);
    errdefer allocator.free(result.stdout);
    if (result.term != .exited or result.term.exited != 0) return error.CommandFailed;
    return result.stdout;
}

pub fn mountedDiskUsage(allocator: std.mem.Allocator, mountpoint: []const u8) !common.DiskInfo {
    const out = try commandOutput(allocator, &.{ "df", "-k", "-P", mountpoint });
    defer allocator.free(out);
    return common.diskUsageFromDf(out, 1024);
}

extern "c" fn getloadavg(values: *[3]f64, count: c_int) c_int;

const IfAddr = extern struct {
    next: ?*IfAddr,
    name: [*:0]const u8,
    flags: c_uint,
    addr: ?*const std.c.sockaddr,
    netmask: ?*const std.c.sockaddr,
    dstaddr: ?*const std.c.sockaddr,
    data: ?*anyopaque,
};

extern "c" fn getifaddrs(head: *?*IfAddr) c_int;
extern "c" fn freeifaddrs(head: *IfAddr) void;
extern "c" fn inet_ntop(family: c_int, addr: *const anyopaque, dest: [*]u8, size: std.c.socklen_t) ?[*:0]const u8;

/// Reads either a 32-bit or a 64-bit unsigned kernel value in native byte order.
pub fn sysctlIntNative(name: [:0]const u8) !u64 {
    var bytes: [8]u8 = undefined;
    var size: usize = bytes.len;
    if (std.c.sysctlbyname(name.ptr, &bytes, &size, null, 0) != 0) return error.SysctlFailed;
    const endian = builtin.cpu.arch.endian();
    return switch (size) {
        4 => std.mem.readInt(u32, bytes[0..4], endian),
        8 => std.mem.readInt(u64, &bytes, endian),
        else => error.UnexpectedSysctlSize,
    };
}

/// Reads a NUL-terminated sysctl string and returns caller-owned text.
pub fn sysctlStringNative(allocator: std.mem.Allocator, name: [:0]const u8) ![]u8 {
    var size: usize = 0;
    if (std.c.sysctlbyname(name.ptr, null, &size, null, 0) != 0) return error.SysctlFailed;
    const bytes = try allocator.alloc(u8, size);
    errdefer allocator.free(bytes);
    if (std.c.sysctlbyname(name.ptr, bytes.ptr, &size, null, 0) != 0) return error.SysctlFailed;
    if (size == 0 or bytes[size - 1] != 0) return error.InvalidSysctlString;
    return allocator.realloc(bytes, size - 1);
}

/// Reads the one-, five-, and fifteen-minute load averages from libc.
pub fn loadInfoNative() !common.LoadInfo {
    var values: [3]f64 = undefined;
    if (getloadavg(&values, values.len) != values.len) return error.GetLoadAvgFailed;
    return .{ .load1 = values[0], .load5 = values[1], .load15 = values[2] };
}

/// Returns the number of seconds since the kernel's boot time.
pub fn uptimeNative() !u64 {
    var boot: std.c.timeval = undefined;
    var size: usize = @sizeOf(std.c.timeval);
    if (std.c.sysctlbyname("kern.boottime", &boot, &size, null, 0) != 0) return error.SysctlFailed;
    if (size != @sizeOf(std.c.timeval)) return error.UnexpectedSysctlSize;
    return @intCast(@max(@as(i128, compat.unixTimestamp()) - boot.sec, 0));
}

/// Checks a TTL in monotonic milliseconds. An entry expires at the exact boundary.
pub fn cacheFresh(now_ms: i64, collected_ms: i64, ttl_ms: u64) bool {
    const elapsed_ms = @as(i128, now_ms) - collected_ms;
    return elapsed_ms >= 0 and elapsed_ms < ttl_ms;
}

/// Caches a successful collector result for a fixed monotonic TTL.
pub fn TimedCache(comptime T: type, comptime ttl_ms: u64) type {
    return struct {
        mutex: compat.Mutex = .{},
        entry: ?struct { value: T, collected_ms: i64 } = null,

        pub fn get(
            self: *@This(),
            allocator: std.mem.Allocator,
            comptime collect: fn (std.mem.Allocator) anyerror!T,
        ) !T {
            self.mutex.lock();
            defer self.mutex.unlock();

            if (self.entry) |entry| {
                if (cacheFresh(compat.monotonicMilliTimestamp(), entry.collected_ms, ttl_ms)) {
                    return entry.value;
                }
            }
            const value = try collect(allocator);
            self.entry = .{ .value = value, .collected_ms = compat.monotonicMilliTimestamp() };
            return value;
        }
    };
}

/// Keeps the most recent disk total and owns the mountpoint filter used as its key.
pub const DiskCache = struct {
    mutex: compat.Mutex = .{},
    entry: ?struct {
        mountpoints: []const u8,
        value: common.DiskInfo,
        collected_ms: i64,
    } = null,

    pub fn get(
        self: *DiskCache,
        allocator: std.mem.Allocator,
        mountpoints: []const u8,
        comptime collect: fn (std.mem.Allocator, []const u8) anyerror!common.DiskInfo,
    ) !common.DiskInfo {
        self.mutex.lock();
        if (self.entry) |entry| {
            if (std.mem.eql(u8, entry.mountpoints, mountpoints) and
                cacheFresh(compat.monotonicMilliTimestamp(), entry.collected_ms, 30_000))
            {
                self.mutex.unlock();
                return entry.value;
            }
        }
        self.mutex.unlock();

        const value = try collect(allocator, mountpoints);
        const storage = std.heap.page_allocator;
        const key = try storage.dupe(u8, mountpoints);

        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.entry) |entry| storage.free(entry.mountpoints);
        self.entry = .{
            .mountpoints = key,
            .value = value,
            .collected_ms = compat.monotonicMilliTimestamp(),
        };
        return value;
    }
};

/// Returns the first eligible IPv4 and non-link-local IPv6 address as owned strings.
pub fn localIpNative(
    allocator: std.mem.Allocator,
    include_nics: []const u8,
    exclude_nics: []const u8,
) !common.LocalIpInfo {
    var head: ?*IfAddr = null;
    if (getifaddrs(&head) != 0) return error.GetIfAddrsFailed;
    defer if (head) |first| freeifaddrs(first);

    var result = common.LocalIpInfo{};
    errdefer allocator.free(result.ipv4);
    errdefer allocator.free(result.ipv6);

    var next = head;
    while (next) |entry| : (next = entry.next) {
        const addr = entry.addr orelse continue;
        if (!common.shouldIncludeNetworkInterface(std.mem.span(entry.name), include_nics, exclude_nics, .bsd)) continue;

        var text: [46]u8 = undefined;
        switch (addr.family) {
            std.c.AF.INET => {
                if (result.ipv4.len != 0) continue;
                const ipv4: *const std.c.sockaddr.in = @ptrCast(@alignCast(addr));
                const formatted = inet_ntop(std.c.AF.INET, &ipv4.addr, &text, text.len) orelse
                    return error.AddressConversionFailed;
                result.ipv4 = try allocator.dupe(u8, std.mem.span(formatted));
            },
            std.c.AF.INET6 => {
                if (result.ipv6.len != 0) continue;
                const ipv6: *const std.c.sockaddr.in6 = @ptrCast(@alignCast(addr));
                if (ipv6.addr[0] == 0xfe and ipv6.addr[1] & 0xc0 == 0x80) continue;
                const formatted = inet_ntop(std.c.AF.INET6, &ipv6.addr, &text, text.len) orelse
                    return error.AddressConversionFailed;
                result.ipv6 = try allocator.dupe(u8, std.mem.span(formatted));
            },
            else => {},
        }
        if (result.ipv4.len != 0 and result.ipv6.len != 0) break;
    }
    return result;
}

/// Lists interfaces using the single link-layer entry for each interface.
pub fn interfaceListNative(
    allocator: std.mem.Allocator,
    include_nics: []const u8,
    exclude_nics: []const u8,
) ![]const []const u8 {
    var head: ?*IfAddr = null;
    if (getifaddrs(&head) != 0) return error.GetIfAddrsFailed;
    defer if (head) |first| freeifaddrs(first);

    var names: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    var next = head;
    while (next) |entry| : (next = entry.next) {
        const addr = entry.addr orelse continue;
        if (addr.family != std.c.AF.LINK) continue;
        const name = std.mem.span(entry.name);
        if (!common.shouldIncludeNetworkInterface(name, include_nics, exclude_nics, .bsd)) continue;
        try names.ensureUnusedCapacity(allocator, 1);
        names.appendAssumeCapacity(try allocator.dupe(u8, name));
    }
    return names.toOwnedSlice(allocator);
}
