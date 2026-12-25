//! Platform counter readers and interface filtering.
const std = @import("std");
const compat = @import("compat");
const windows = std.os.windows;
const io = std.Options.debug_io;
pub const Counters = struct { tx: u64 = 0, rx: u64 = 0 };
pub const CounterMap = std.StringArrayHashMapUnmanaged(Counters);
pub const MIB_IF_ROW2 = extern struct {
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
pub const MIB_IF_TABLE2 = extern struct {
    NumEntries: windows.DWORD,
    Table: [1]MIB_IF_ROW2,
};
pub const IF_OPER_STATUS_UP: u32 = 1;
pub const IF_ROW_FILTER_INTERFACE: u8 = 1 << 1;
pub const IF_TYPE_SOFTWARE_LOOPBACK: u32 = 24;
pub const NET_IF_ACCESS_LOOPBACK: u32 = 1;
pub extern "iphlpapi" fn GetIfTable2(table: *?*MIB_IF_TABLE2) callconv(.winapi) windows.DWORD;
pub extern "iphlpapi" fn FreeMibTable(memory: *anyopaque) callconv(.winapi) void;
pub const safe_command_path = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";
/// Monthly traffic accounting and persistence for network statistics.
pub fn getOwnedEntry(map: anytype, allocator: std.mem.Allocator, name: []const u8) !@TypeOf(map.*).GetOrPutResult {
    const entry = try map.getOrPut(allocator, name);
    if (!entry.found_existing) {
        errdefer _ = map.orderedRemoveAt(map.count() - 1);
        entry.key_ptr.* = try allocator.dupe(u8, name);
    }
    return entry;
}
pub fn deinitCounterMap(map: *CounterMap, allocator: std.mem.Allocator) void {
    var it = map.iterator();
    while (it.next()) |entry| allocator.free(entry.key_ptr.*);
    map.deinit(allocator);
}
pub fn shouldInclude(name: []const u8, include_nics: []const u8, exclude_nics: []const u8) bool {
    const excluded_prefixes = [_][]const u8{ "br", "cni", "docker", "podman", "flannel", "lo", "veth", "virbr", "vmbr", "tap", "fwbr", "fwpr" };
    for (&excluded_prefixes) |prefix| {
        if (std.ascii.startsWithIgnoreCase(name, prefix)) return false;
    }
    if (std.ascii.indexOfIgnoreCase(name, "loopback") != null) return false;
    if (include_nics.len != 0) return compat.csvMatches(include_nics, name, .comma_glob);
    if (exclude_nics.len != 0 and compat.csvMatches(exclude_nics, name, .comma_glob)) return false;
    return true;
}
pub fn readProcNetDev(allocator: std.mem.Allocator, host_proc: []const u8) !CounterMap {
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try procNetDevPath(host_proc, &path_buffer);
    var buffer: [16 * 1024]u8 = undefined;
    const bytes = try readProcNetDevBytes(allocator, path, &buffer);
    defer if (bytes.ptr != buffer[0..].ptr) allocator.free(bytes);
    return parseProcNetDev(allocator, bytes);
}
pub fn procNetDevPath(host_proc: []const u8, buffer: []u8) ![]const u8 {
    const root = if (host_proc.len == 0) "/proc" else host_proc;
    return std.fmt.bufPrint(buffer, "{f}", .{std.fs.path.fmtJoin(&.{ root, "net", "dev" })}) catch
        return error.NameTooLong;
}
pub fn readProcNetDevBytes(allocator: std.mem.Allocator, path: []const u8, buffer: []u8) ![]u8 {
    const len = blk: {
        const file = try compat.openFile(path, .{});
        defer file.close(io);
        break :blk try compat.readAll(file, buffer);
    };
    if (len < buffer.len) return buffer[0..len];
    return compat.readFileAlloc(allocator, path, 1024 * 1024);
}
/// Returns owned interface names from the configured Linux proc root.
pub fn listProcNics(allocator: std.mem.Allocator, host_proc: []const u8, include_nics: []const u8, exclude_nics: []const u8) ![]const []const u8 {
    var counters = try readProcNetDev(allocator, host_proc);
    defer counters.deinit(allocator);
    errdefer for (counters.keys()) |name| allocator.free(name);
    var nics: std.ArrayList([]const u8) = .empty;
    defer nics.deinit(allocator);
    for (counters.keys()) |name| {
        if (shouldInclude(name, include_nics, exclude_nics)) try nics.append(allocator, name);
    }
    const owned = try nics.toOwnedSlice(allocator);
    for (counters.keys()) |name| {
        if (!shouldInclude(name, include_nics, exclude_nics)) allocator.free(name);
    }
    return owned;
}
pub const ProcCounters = struct {
    lines: std.mem.SplitIterator(u8, .scalar),
    pub fn next(self: *ProcCounters) ?struct { name: []const u8, counters: Counters } {
        while (self.lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const name = std.mem.trim(u8, line[0..colon], " \t");
            var fields = std.mem.tokenizeAny(u8, line[colon + 1 ..], " \t\r");
            const rx = std.fmt.parseInt(u64, fields.next() orelse continue, 10) catch continue;
            for (0..7) |_| _ = fields.next();
            const tx = std.fmt.parseInt(u64, fields.next() orelse continue, 10) catch continue;
            return .{ .name = name, .counters = .{ .tx = tx, .rx = rx } };
        }
        return null;
    }
};
pub fn parseProcNetDev(allocator: std.mem.Allocator, bytes: []const u8) !CounterMap {
    var result: CounterMap = .empty;
    errdefer deinitCounterMap(&result, allocator);
    var counters: ProcCounters = .{ .lines = std.mem.splitScalar(u8, bytes, '\n') };
    while (counters.next()) |row| {
        const entry = try getOwnedEntry(&result, allocator, row.name);
        entry.value_ptr.* = row.counters;
    }
    return result;
}
pub fn readNetstatCounters(allocator: std.mem.Allocator) !CounterMap {
    const out = try commandOutput(allocator, &.{ "netstat", "-ibn" });
    defer allocator.free(out);
    return parseNetstatCounters(allocator, out);
}
pub fn parseNetstatCounters(allocator: std.mem.Allocator, bytes: []const u8) !CounterMap {
    var result: CounterMap = .empty;
    errdefer deinitCounterMap(&result, allocator);
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var header = std.mem.tokenizeAny(u8, lines.next() orelse return result, " \t\r");
    var columns: usize = 0;
    var rx_column: ?usize = null;
    var tx_column: ?usize = null;
    while (header.next()) |field| : (columns += 1) {
        if (std.mem.eql(u8, field, "Ibytes")) rx_column = columns;
        if (std.mem.eql(u8, field, "Obytes")) tx_column = columns;
    }
    const rx_from_end = columns - (rx_column orelse return error.InvalidNetstatHeader);
    const tx_from_end = columns - (tx_column orelse return error.InvalidNetstatHeader);
    // A link row contains full interface counters. Prefer it regardless of row order.
    const data = lines.rest();
    for ([_]bool{ true, false }) |want_link| {
        lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line| {
            var fields = std.mem.tokenizeAny(u8, line, " \t\r");
            const name = std.mem.trimEnd(u8, fields.next() orelse continue, "*");
            if (std.mem.eql(u8, name, "lo0")) continue;
            _ = fields.next() orelse continue; // MTU
            const network = fields.next() orelse continue;
            if (std.mem.startsWith(u8, network, "<Link#") != want_link) continue;
            // Count from the right because the Address column can be blank.
            var stats = std.mem.tokenizeAny(u8, fields.rest(), " \t\r");
            var count: usize = 0;
            while (stats.next()) |_| count += 1;
            if (count < @max(rx_from_end, tx_from_end)) continue;
            stats.reset();
            var counters: Counters = .{};
            var index: usize = 0;
            while (stats.next()) |field| : (index += 1) {
                if (count - index == rx_from_end) counters.rx = std.fmt.parseInt(u64, field, 10) catch 0;
                if (count - index == tx_from_end) counters.tx = std.fmt.parseInt(u64, field, 10) catch 0;
            }
            const entry = try getOwnedEntry(&result, allocator, name);
            if (!entry.found_existing) entry.value_ptr.* = counters;
        }
    }
    return result;
}
pub fn readWindowsCounters(allocator: std.mem.Allocator) !CounterMap {
    var table_ptr: ?*MIB_IF_TABLE2 = null;
    if (GetIfTable2(&table_ptr) != 0) return error.GetIfTableFailed;
    const table = table_ptr orelse return error.GetIfTableFailed;
    defer FreeMibTable(@ptrCast(table));
    const rows: [*]const MIB_IF_ROW2 = @ptrCast(&table.Table[0]);
    return parseWindowsCounters(allocator, rows[0..table.NumEntries]);
}
pub fn parseWindowsCounters(allocator: std.mem.Allocator, rows: []const MIB_IF_ROW2) !CounterMap {
    var result: CounterMap = .empty;
    errdefer deinitCounterMap(&result, allocator);
    var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer seen.deinit(allocator);
    for (rows) |row| {
        if (row.OperStatus != IF_OPER_STATUS_UP) continue;
        if (row.InterfaceAndOperStatusFlags & IF_ROW_FILTER_INTERFACE != 0) continue;
        if (row.Type == IF_TYPE_SOFTWARE_LOOPBACK or row.AccessType == NET_IF_ACCESS_LOOPBACK) continue;
        if (seen.contains(row.InterfaceLuid)) continue;
        const name = windowsInterfaceName(allocator, row) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.DanglingSurrogateHalf, error.ExpectedSecondSurrogateHalf, error.UnexpectedSecondSurrogateHalf => continue,
        };
        defer allocator.free(name);
        if (name.len == 0 or std.ascii.indexOfIgnoreCase(name, "loopback") != null) continue;
        try seen.put(allocator, row.InterfaceLuid, {});
        const entry = try getOwnedEntry(&result, allocator, name);
        if (!entry.found_existing) entry.value_ptr.* = .{ .tx = row.OutOctets, .rx = row.InOctets };
    }
    return result;
}
pub fn windowsInterfaceName(allocator: std.mem.Allocator, row: MIB_IF_ROW2) ![]const u8 {
    const alias_end = compat.utf16BufLen(&row.Alias);
    if (alias_end != 0) return std.unicode.utf16LeToUtf8Alloc(allocator, row.Alias[0..alias_end]);
    const desc_end = compat.utf16BufLen(&row.Description);
    if (desc_end != 0) return std.unicode.utf16LeToUtf8Alloc(allocator, row.Description[0..desc_end]);
    return allocator.dupe(u8, "");
}
pub fn commandOutput(allocator: std.mem.Allocator, argv: []const []const u8) ![]u8 {
    var env = compat.emptyEnvMap(allocator);
    defer env.deinit();
    try env.put("PATH", safe_command_path);
    const result = try compat.runOutputIgnoreStderr(allocator, argv, &env, 1024 * 1024);
    errdefer allocator.free(result.stdout);
    if (result.term != .exited or result.term.exited != 0) return error.CommandFailed;
    return result.stdout;
}
pub fn deinitSampleMap(map: anytype, allocator: std.mem.Allocator) void {
    var it = map.iterator();
    while (it.next()) |entry| {
        allocator.free(entry.key_ptr.*);
        entry.value_ptr.deinit(allocator);
    }
    map.deinit(allocator);
    map.* = .empty;
}
pub fn deinitTrackMap(map: anytype, allocator: std.mem.Allocator) void {
    for (map.keys()) |name| allocator.free(name);
    map.deinit(allocator);
    map.* = .empty;
}
