const std = @import("std");
const builtin = @import("builtin");
const compat = @import("compat");
const windows = std.os.windows;

const worker_stack_size: usize = if (builtin.mode == .Debug) 1024 * 1024 else 512 * 1024;
const safe_command_path = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";

/// Monthly traffic accounting and persistence for network statistics.
pub const TrafficData = struct { timestamp: u64, tx: u64, rx: u64 };
pub const Counters = struct { tx: u64 = 0, rx: u64 = 0 };

pub const NetStaticConfig = struct {
    data_preserve_day: f64 = 31,
    detect_interval: f64 = 2,
    save_interval: f64 = 600,
    nics: []const []const u8 = &.{},
    host_proc: []const u8 = "",
};

pub const Store = struct {
    reset: i64 = 0,
    up: u64 = 0,
    down: u64 = 0,
};

pub const Totals = struct {
    up: u64,
    down: u64,
};

const SampleList = std.ArrayList(TrafficData);
const SampleMap = std.StringArrayHashMapUnmanaged(SampleList);
const TrackMap = std.StringArrayHashMapUnmanaged(compat.net_counter.PairTrackState);
const CounterMap = std.StringArrayHashMapUnmanaged(Counters);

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

const IF_OPER_STATUS_UP: u32 = 1;
const IF_ROW_FILTER_INTERFACE: u8 = 1 << 1;
const IF_TYPE_SOFTWARE_LOOPBACK: u32 = 24;
const NET_IF_ACCESS_LOOPBACK: u32 = 1;

extern "iphlpapi" fn GetIfTable2(table: *?*MIB_IF_TABLE2) callconv(.winapi) windows.DWORD;

extern "iphlpapi" fn FreeMibTable(memory: *anyopaque) callconv(.winapi) void;

const io = std.Options.debug_io;
const state_file = "net_static.json";

const Runtime = struct {
    allocator: std.mem.Allocator,
    state_dir: ?std.Io.Dir = null,
    lifecycle_mutex: compat.Mutex = .{},
    save_mutex: compat.Mutex = .{},
    mutex: compat.Mutex = .{},
    stop_event: std.Io.Event = .unset,
    sampler_thread: ?std.Thread = null,
    saver_thread: ?std.Thread = null,
    interfaces: SampleMap = .empty,
    cache: SampleMap = .empty,
    last: TrackMap = .empty,
    config: NetStaticConfig = .{},
    config_generation: u64 = 0,
    monthly: MonthlyCache = .{},
};

var runtime: Runtime = .{ .allocator = std.heap.page_allocator };

pub fn startOrContinue() !void {
    try startOrContinueWithConfig(.{});
}

/// Starts monitoring with an owned copy of the configuration.
pub fn startOrContinueWithConfig(initial_cfg: NetStaticConfig) !void {
    try startRuntime(&runtime, initial_cfg);
}

fn startRuntime(rt: *Runtime, initial_cfg: NetStaticConfig) !void {
    rt.lifecycle_mutex.lock();
    defer rt.lifecycle_mutex.unlock();
    if (rt.sampler_thread != null) return;

    var loaded: Runtime = .{ .allocator = rt.allocator, .config = .{
        .data_preserve_day = rt.config.data_preserve_day,
        .detect_interval = rt.config.detect_interval,
        .save_interval = rt.config.save_interval,
    } };
    defer clearRuntime(&loaded);
    const dir = rt.state_dir orelse std.Io.Dir.cwd();
    const bytes = dir.readFileAlloc(io, state_file, rt.allocator, .limited(64 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (bytes) |data| {
        defer rt.allocator.free(data);
        try parseNetStaticJsonInto(&loaded, data);
    }
    try applyConfig(&loaded, initial_cfg);
    purgeExpiredLocked(&loaded, nowUnix());

    rt.stop_event.reset();
    // Unlock before rollback so a newly spawned worker can observe the stop event.
    errdefer joinWorkers(rt);
    {
        rt.mutex.lock();
        defer rt.mutex.unlock();
        std.mem.swap(SampleMap, &rt.interfaces, &loaded.interfaces);
        std.mem.swap(NetStaticConfig, &rt.config, &loaded.config);
        errdefer {
            std.mem.swap(NetStaticConfig, &rt.config, &loaded.config);
            std.mem.swap(SampleMap, &rt.interfaces, &loaded.interfaces);
        }
        rt.sampler_thread = try std.Thread.spawn(.{ .stack_size = worker_stack_size }, sampleLoop, .{rt});
        rt.saver_thread = try std.Thread.spawn(.{ .stack_size = worker_stack_size }, saveLoop, .{rt});
        rt.monthly.valid = false;
    }
}

/// Persists the current netstatic state without flushing pending samples.
pub fn save() !void {
    runtime.lifecycle_mutex.lock();
    defer runtime.lifecycle_mutex.unlock();
    try saveToFile(&runtime, false);
}

pub fn stop() !void {
    try stopRuntime(&runtime);
}

fn stopRuntime(rt: *Runtime) !void {
    rt.lifecycle_mutex.lock();
    defer rt.lifecycle_mutex.unlock();
    const running = rt.sampler_thread != null;
    joinWorkers(rt);
    defer clearRuntime(rt);
    if (running) try saveToFile(rt, true);
}

fn joinWorkers(rt: *Runtime) void {
    rt.stop_event.set(io);
    if (rt.sampler_thread) |thread| thread.join();
    if (rt.saver_thread) |thread| thread.join();
    rt.sampler_thread = null;
    rt.saver_thread = null;
}

fn clearRuntime(rt: *Runtime) void {
    rt.mutex.lock();
    defer rt.mutex.unlock();
    deinitSampleMap(&rt.interfaces, rt.allocator);
    deinitSampleMap(&rt.cache, rt.allocator);
    deinitTrackMap(&rt.last, rt.allocator);
    rt.last = .empty;
    freeNics(rt.allocator, rt.config.nics);
    rt.allocator.free(rt.config.host_proc);
    rt.config = .{};
    rt.allocator.free(rt.monthly.include_nics);
    rt.allocator.free(rt.monthly.exclude_nics);
    rt.monthly = .{};
}

pub fn setNewConfig(new_cfg: NetStaticConfig) !void {
    try configureRuntime(&runtime, new_cfg);
}

fn configureRuntime(rt: *Runtime, new_cfg: NetStaticConfig) !void {
    rt.lifecycle_mutex.lock();
    defer rt.lifecycle_mutex.unlock();
    try applyConfig(rt, new_cfg);
    try saveToFile(rt, false);
}

fn applyConfig(rt: *Runtime, new_cfg: NetStaticConfig) !void {
    const nics = try copyNics(rt.allocator, new_cfg.nics);
    errdefer freeNics(rt.allocator, nics);
    const host_proc = try rt.allocator.dupe(u8, new_cfg.host_proc);

    rt.mutex.lock();
    defer rt.mutex.unlock();
    if (new_cfg.data_preserve_day != 0) rt.config.data_preserve_day = new_cfg.data_preserve_day;
    if (new_cfg.detect_interval != 0) rt.config.detect_interval = new_cfg.detect_interval;
    if (new_cfg.save_interval != 0) rt.config.save_interval = new_cfg.save_interval;
    if (!std.mem.eql(u8, rt.config.host_proc, host_proc)) {
        deinitTrackMap(&rt.last, rt.allocator);
        rt.last = .empty;
    }
    freeNics(rt.allocator, rt.config.nics);
    rt.allocator.free(rt.config.host_proc);
    rt.config.nics = nics;
    rt.config.host_proc = host_proc;
    rt.config_generation += 1;
    pruneUnmonitoredLocked(rt);
    purgeExpiredLocked(rt, nowUnix());
}

fn copyNics(allocator: std.mem.Allocator, nics: []const []const u8) ![]const []const u8 {
    const owned = try allocator.alloc([]const u8, nics.len);
    errdefer allocator.free(owned);
    var count: usize = 0;
    errdefer for (owned[0..count]) |nic| allocator.free(nic);
    for (nics, owned) |nic, *copy| {
        copy.* = try allocator.dupe(u8, nic);
        count += 1;
    }
    return owned;
}

fn freeNics(allocator: std.mem.Allocator, nics: []const []const u8) void {
    for (nics) |nic| allocator.free(nic);
    allocator.free(nics);
}

pub fn applyMonthlyTotalsFiltered(allocator: std.mem.Allocator, reset_day: i32, include_nics: []const u8, exclude_nics: []const u8) Totals {
    _ = allocator;
    if (reset_day < 1 or reset_day > 31) return .{ .up = 0, .down = 0 };
    runtime.mutex.lock();
    defer runtime.mutex.unlock();
    const end = nowUnix();
    const start: u64 = @intCast(lastResetDate(reset_day, @intCast(end)));
    return monthlyTotalsLocked(&runtime, start, end, include_nics, exclude_nics) catch |err| {
        std.log.warn("netstatic monthly cache failed: {s}", .{@errorName(err)});
        return trafficBetweenLocked(&runtime, start, end, include_nics, exclude_nics);
    };
}

pub fn totalTrafficBetween(allocator: std.mem.Allocator, start: u64, end: u64, include_nics: []const u8, exclude_nics: []const u8) !Totals {
    _ = allocator;
    runtime.mutex.lock();
    defer runtime.mutex.unlock();
    return trafficBetweenLocked(&runtime, start, end, include_nics, exclude_nics);
}

fn trafficBetweenLocked(rt: *Runtime, start: u64, end: u64, include_nics: []const u8, exclude_nics: []const u8) Totals {
    var totals = Totals{ .up = 0, .down = 0 };
    _ = sumMapBetween(&totals, rt.interfaces, start, end, include_nics, exclude_nics);
    _ = sumMapBetween(&totals, rt.cache, start, end, include_nics, exclude_nics);
    return totals;
}

fn waitForStop(rt: *Runtime, seconds: f64) bool {
    const interval_ms: i64 = @intFromFloat(seconds * 1000);
    const timeout: std.Io.Timeout = .{ .duration = .{
        .raw = .fromMilliseconds(interval_ms),
        .clock = .awake,
    } };
    const deadline = timeout.toDeadline(io);
    while (!rt.stop_event.isSet()) {
        rt.stop_event.waitTimeout(io, deadline) catch |err| switch (err) {
            error.Canceled => return true,
            error.Timeout => {
                if (deadline.deadline.untilNow(io).raw.nanoseconds >= 0) {
                    return rt.stop_event.isSet();
                }
            },
        };
    }
    return true;
}

fn sampleLoop(rt: *Runtime) void {
    while (true) {
        rt.mutex.lock();
        const seconds = @max(rt.config.detect_interval, 0.1);
        rt.mutex.unlock();
        if (waitForStop(rt, seconds)) return;
        sampleOnce(rt) catch |err| std.log.warn("netstatic sample failed: {s}", .{@errorName(err)});
    }
}

fn saveLoop(rt: *Runtime) void {
    while (true) {
        rt.mutex.lock();
        const seconds = @max(rt.config.save_interval, 1);
        rt.mutex.unlock();
        if (waitForStop(rt, seconds)) return;
        saveToFile(rt, true) catch |err| std.log.warn("netstatic save failed: {s}", .{@errorName(err)});
    }
}

fn sampleOnce(rt: *Runtime) !void {
    if (builtin.os.tag == .linux) return sampleProcOnce(rt);

    const config = blk: {
        rt.mutex.lock();
        defer rt.mutex.unlock();
        break :blk .{
            .generation = rt.config_generation,
            .host_proc = try rt.allocator.dupe(u8, rt.config.host_proc),
        };
    };
    defer rt.allocator.free(config.host_proc);
    var counters = switch (builtin.os.tag) {
        .windows => try readWindowsCounters(rt.allocator),
        .freebsd, .macos => try readNetstatCounters(rt.allocator),
        else => try readProcNetDev(rt.allocator, config.host_proc),
    };
    defer deinitCounterMap(&counters, rt.allocator);

    rt.mutex.lock();
    defer rt.mutex.unlock();
    if (rt.stop_event.isSet() or config.generation != rt.config_generation) return;
    try sampleCounterMapLocked(rt, &counters, nowUnix());
}

fn sampleProcOnce(rt: *Runtime) !void {
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const config = blk: {
        rt.mutex.lock();
        defer rt.mutex.unlock();
        break :blk .{
            .generation = rt.config_generation,
            .path = try procNetDevPath(rt.config.host_proc, &path_buffer),
        };
    };
    var buffer: [16 * 1024]u8 = undefined;
    const bytes = try readProcNetDevBytes(rt.allocator, config.path, &buffer);
    defer if (bytes.ptr != buffer[0..].ptr) rt.allocator.free(bytes);

    rt.mutex.lock();
    defer rt.mutex.unlock();
    if (rt.stop_event.isSet() or config.generation != rt.config_generation) return;
    const ts = nowUnix();
    advanceMonthlyLocked(rt, ts);
    var counters: ProcCounters = .{ .lines = std.mem.splitScalar(u8, bytes, '\n') };
    while (counters.next()) |entry| {
        try sampleCounterLocked(rt, ts, entry.name, entry.counters);
    }
}

fn sampleCounterMapLocked(rt: *Runtime, counters: *CounterMap, ts: u64) !void {
    advanceMonthlyLocked(rt, ts);
    var it = counters.iterator();
    while (it.next()) |entry| {
        try sampleCounterLocked(rt, ts, entry.key_ptr.*, entry.value_ptr.*);
    }
}

fn sampleCounterLocked(rt: *Runtime, ts: u64, name: []const u8, current: Counters) !void {
    if (!isNicAllowed(rt.config, name)) return;
    if (rt.last.getIndex(name)) |idx| {
        var track = rt.last.values()[idx];
        const dtx = track.tx.advance(current.tx);
        const drx = track.rx.advance(current.rx);
        if (dtx != 0 or drx != 0) {
            const sample: TrafficData = .{ .timestamp = ts, .tx = dtx, .rx = drx };
            try appendSample(&rt.cache, rt.allocator, name, sample);
            adjustMonthlyLocked(rt, name, sample, .add);
        }
        rt.last.values()[idx] = track;
    } else {
        if (rt.last.count() >= compat.net_counter.default_max_tracked_nics) {
            rt.allocator.free(rt.last.keys()[0]);
            rt.last.orderedRemoveAt(0);
        }
        const entry = try getOwnedEntry(&rt.last, rt.allocator, name);
        entry.value_ptr.* = .{ .tx = .initBaseline(current.tx), .rx = .initBaseline(current.rx) };
    }
}

fn getOwnedEntry(map: anytype, allocator: std.mem.Allocator, name: []const u8) !@TypeOf(map.*).GetOrPutResult {
    const entry = try map.getOrPut(allocator, name);
    if (!entry.found_existing) {
        errdefer _ = map.orderedRemoveAt(map.count() - 1);
        entry.key_ptr.* = try allocator.dupe(u8, name);
    }
    return entry;
}

fn readProcNetDev(allocator: std.mem.Allocator, host_proc: []const u8) !CounterMap {
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try procNetDevPath(host_proc, &path_buffer);
    var buffer: [16 * 1024]u8 = undefined;
    const bytes = try readProcNetDevBytes(allocator, path, &buffer);
    defer if (bytes.ptr != buffer[0..].ptr) allocator.free(bytes);
    return parseProcNetDev(allocator, bytes);
}

fn procNetDevPath(host_proc: []const u8, buffer: []u8) ![]const u8 {
    const root = if (host_proc.len == 0) "/proc" else host_proc;
    return std.fmt.bufPrint(buffer, "{f}", .{std.fs.path.fmtJoin(&.{ root, "net", "dev" })}) catch
        return error.NameTooLong;
}

fn readProcNetDevBytes(allocator: std.mem.Allocator, path: []const u8, buffer: []u8) ![]u8 {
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

const ProcCounters = struct {
    lines: std.mem.SplitIterator(u8, .scalar),

    fn next(self: *ProcCounters) ?struct { name: []const u8, counters: Counters } {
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

fn parseProcNetDev(allocator: std.mem.Allocator, bytes: []const u8) !CounterMap {
    var result: CounterMap = .empty;
    errdefer deinitCounterMap(&result, allocator);
    var counters: ProcCounters = .{ .lines = std.mem.splitScalar(u8, bytes, '\n') };
    while (counters.next()) |row| {
        const entry = try getOwnedEntry(&result, allocator, row.name);
        entry.value_ptr.* = row.counters;
    }
    return result;
}

fn readNetstatCounters(allocator: std.mem.Allocator) !CounterMap {
    const out = try commandOutput(allocator, &.{ "netstat", "-ibn" });
    defer allocator.free(out);
    return parseNetstatCounters(allocator, out);
}

fn parseNetstatCounters(allocator: std.mem.Allocator, bytes: []const u8) !CounterMap {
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

fn readWindowsCounters(allocator: std.mem.Allocator) !CounterMap {
    var table_ptr: ?*MIB_IF_TABLE2 = null;
    if (GetIfTable2(&table_ptr) != 0) return error.GetIfTableFailed;
    const table = table_ptr orelse return error.GetIfTableFailed;
    defer FreeMibTable(@ptrCast(table));

    const rows: [*]const MIB_IF_ROW2 = @ptrCast(&table.Table[0]);
    return parseWindowsCounters(allocator, rows[0..table.NumEntries]);
}

fn parseWindowsCounters(allocator: std.mem.Allocator, rows: []const MIB_IF_ROW2) !CounterMap {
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

fn windowsInterfaceName(allocator: std.mem.Allocator, row: MIB_IF_ROW2) ![]const u8 {
    const alias_end = compat.utf16BufLen(&row.Alias);
    if (alias_end != 0) return std.unicode.utf16LeToUtf8Alloc(allocator, row.Alias[0..alias_end]);
    const desc_end = compat.utf16BufLen(&row.Description);
    if (desc_end != 0) return std.unicode.utf16LeToUtf8Alloc(allocator, row.Description[0..desc_end]);
    return allocator.dupe(u8, "");
}

fn commandOutput(allocator: std.mem.Allocator, argv: []const []const u8) ![]u8 {
    var env = compat.emptyEnvMap(allocator);
    defer env.deinit();
    try env.put("PATH", safe_command_path);
    const result = try compat.runOutputIgnoreStderr(allocator, argv, &env, 1024 * 1024);
    errdefer allocator.free(result.stdout);
    if (result.term != .exited or result.term.exited != 0) return error.CommandFailed;
    return result.stdout;
}

fn appendSample(map: *SampleMap, allocator: std.mem.Allocator, name: []const u8, sample: TrafficData) !void {
    if (map.getPtr(name)) |list| {
        try list.append(allocator, sample);
        return;
    }
    var list = SampleList.empty;
    errdefer list.deinit(allocator);
    try list.append(allocator, sample);
    const entry = try getOwnedEntry(map, allocator, name);
    entry.value_ptr.* = list;
}

fn flushCacheLocked(rt: *Runtime, ts: u64) !void {
    advanceMonthlyLocked(rt, ts);
    var it = rt.cache.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        const list = entry.value_ptr;
        var combined: TrafficData = .{ .timestamp = ts, .tx = 0, .rx = 0 };
        for (list.items) |sample| {
            combined.tx += sample.tx;
            combined.rx += sample.rx;
        }
        if (combined.tx != 0 or combined.rx != 0) {
            try appendSample(&rt.interfaces, rt.allocator, name, combined);
        }
        for (list.items) |sample| adjustMonthlyLocked(rt, name, sample, .remove);
        if (combined.tx != 0 or combined.rx != 0) adjustMonthlyLocked(rt, name, combined, .add);
        list.clearRetainingCapacity();
    }
}

fn purgeExpiredLocked(rt: *Runtime, ts: u64) void {
    const ttl: u64 = @intFromFloat(@max(rt.config.data_preserve_day, 1) * std.time.s_per_day);
    const cutoff = ts -| ttl;
    purgeMap(rt, rt.interfaces, cutoff);
    purgeMap(rt, rt.cache, cutoff);
}

fn pruneUnmonitoredLocked(rt: *Runtime) void {
    if (rt.config.nics.len == 0) return;
    pruneTrackMap(&rt.last, rt.allocator, rt.config);
    pruneSampleMapLocked(rt, &rt.cache);
}

fn pruneTrackMap(map: *TrackMap, allocator: std.mem.Allocator, cfg: NetStaticConfig) void {
    var i: usize = 0;
    while (i < map.count()) {
        const name = map.keys()[i];
        if (isNicAllowed(cfg, name)) {
            i += 1;
            continue;
        }
        allocator.free(name);
        _ = map.orderedRemoveAt(i);
    }
}

fn pruneSampleMapLocked(rt: *Runtime, map: *SampleMap) void {
    var i: usize = 0;
    while (i < map.count()) {
        const name = map.keys()[i];
        if (isNicAllowed(rt.config, name)) {
            i += 1;
            continue;
        }
        const list = &map.values()[i];
        for (list.items) |sample| adjustMonthlyLocked(rt, name, sample, .remove);
        list.deinit(rt.allocator);
        rt.allocator.free(name);
        map.orderedRemoveAt(i);
    }
}

fn purgeMap(rt: *Runtime, map: SampleMap, cutoff: u64) void {
    var it = map.iterator();
    while (it.next()) |entry| {
        var kept: usize = 0;
        for (entry.value_ptr.items) |sample| {
            if (sample.timestamp >= cutoff) {
                entry.value_ptr.items[kept] = sample;
                kept += 1;
            } else {
                adjustMonthlyLocked(rt, entry.key_ptr.*, sample, .remove);
            }
        }
        entry.value_ptr.shrinkRetainingCapacity(kept);
    }
}

// Cache one active reset window and filter pair. Range queries still read the sample history.
const MonthlyCache = struct {
    include_nics: []const u8 = "",
    exclude_nics: []const u8 = "",
    valid: bool = false,
    start: u64 = 0,
    end: u64 = 0,
    next_sample: ?u64 = null,
    totals: Totals = .{ .up = 0, .down = 0 },
};

fn monthlyTotalsLocked(rt: *Runtime, start: u64, end: u64, include_nics: []const u8, exclude_nics: []const u8) !Totals {
    const monthly = &rt.monthly;
    if (!std.mem.eql(u8, monthly.include_nics, include_nics) or
        !std.mem.eql(u8, monthly.exclude_nics, exclude_nics))
    {
        const include = try rt.allocator.dupe(u8, include_nics);
        errdefer rt.allocator.free(include);
        const exclude = try rt.allocator.dupe(u8, exclude_nics);
        rt.allocator.free(monthly.include_nics);
        rt.allocator.free(monthly.exclude_nics);
        monthly.include_nics = include;
        monthly.exclude_nics = exclude;
        monthly.valid = false;
    }

    advanceMonthlyLocked(rt, end);
    if (!monthly.valid or monthly.start != start) {
        monthly.start = start;
        monthly.end = end;
        monthly.totals = .{ .up = 0, .down = 0 };
        monthly.next_sample = null;
        for ([_]SampleMap{ rt.interfaces, rt.cache }) |map| {
            monthly.next_sample = earlierSample(
                monthly.next_sample,
                sumMapBetween(&monthly.totals, map, start, end, include_nics, exclude_nics),
            );
        }
        monthly.valid = true;
    }
    return monthly.totals;
}

fn advanceMonthlyLocked(rt: *Runtime, end: u64) void {
    const monthly = &rt.monthly;
    if (!monthly.valid) return;
    // Persisted history can contain samples from before a wall-clock correction.
    if (end < monthly.end or (monthly.next_sample != null and end >= monthly.next_sample.?)) {
        monthly.valid = false;
        return;
    }
    monthly.end = end;
}

fn adjustMonthlyLocked(rt: *Runtime, name: []const u8, sample: TrafficData, op: enum { add, remove }) void {
    const monthly = &rt.monthly;
    if (!monthly.valid or sample.timestamp < monthly.start or sample.timestamp > monthly.end) return;
    if (!shouldInclude(name, monthly.include_nics, monthly.exclude_nics)) return;
    switch (op) {
        .add => {
            monthly.totals.up += sample.tx;
            monthly.totals.down += sample.rx;
        },
        .remove => {
            monthly.totals.up -= sample.tx;
            monthly.totals.down -= sample.rx;
        },
    }
}

fn earlierSample(current: ?u64, candidate: ?u64) ?u64 {
    const ts = candidate orelse return current;
    return @min(current orelse ts, ts);
}

fn sumMapBetween(out: *Totals, map: SampleMap, start: u64, end: u64, include_nics: []const u8, exclude_nics: []const u8) ?u64 {
    var next_sample: ?u64 = null;
    var it = map.iterator();
    while (it.next()) |entry| {
        if (!shouldInclude(entry.key_ptr.*, include_nics, exclude_nics)) continue;
        for (entry.value_ptr.items) |sample| {
            if (sample.timestamp < start) continue;
            if (end != 0 and sample.timestamp > end) {
                next_sample = earlierSample(next_sample, sample.timestamp);
                continue;
            }
            out.up += sample.tx;
            out.down += sample.rx;
        }
    }
    return next_sample;
}

fn parseNetStaticJsonInto(rt: *Runtime, bytes: []const u8) !void {
    var parsed = try parsePersistedJson(rt.allocator, bytes);
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidNetStaticState;
    if (parsed.value.object.get("config")) |cfg_value| {
        if (cfg_value == .object) {
            rt.config.data_preserve_day = jsonFloat(cfg_value.object.get("data_preserve_day")) orelse rt.config.data_preserve_day;
            rt.config.detect_interval = jsonFloat(cfg_value.object.get("detect_interval")) orelse rt.config.detect_interval;
            rt.config.save_interval = jsonFloat(cfg_value.object.get("save_interval")) orelse rt.config.save_interval;
        }
    }
    const interfaces = parsed.value.object.get("interfaces") orelse return;
    if (interfaces != .object) return;
    var it = interfaces.object.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* != .array) continue;
        var list = SampleList.empty;
        errdefer list.deinit(rt.allocator);
        for (entry.value_ptr.array.items) |item| {
            if (item != .object) continue;
            try list.append(rt.allocator, .{
                .timestamp = @intCast(jsonInt(item.object.get("timestamp")) orelse 0),
                .tx = @intCast(jsonInt(item.object.get("tx")) orelse 0),
                .rx = @intCast(jsonInt(item.object.get("rx")) orelse 0),
            });
        }
        const stored = try getOwnedEntry(&rt.interfaces, rt.allocator, entry.key_ptr.*);
        stored.value_ptr.* = list;
    }
}

fn parsePersistedJson(allocator: std.mem.Allocator, bytes: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch {
        if (!std.mem.endsWith(u8, bytes, "}}}")) return error.InvalidNetStaticState;
        return std.json.parseFromSlice(std.json.Value, allocator, bytes[0 .. bytes.len - 1], .{}) catch error.InvalidNetStaticState;
    };
}

pub fn validatePersistedState(allocator: std.mem.Allocator, bytes: []const u8) !void {
    var parsed = try parsePersistedJson(allocator, bytes);
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidNetStaticState;
    const interfaces = parsed.value.object.get("interfaces") orelse return error.InvalidNetStaticState;
    if (interfaces != .object) return error.InvalidNetStaticState;
}

fn saveToFile(rt: *Runtime, flush: bool) !void {
    rt.save_mutex.lock();
    defer rt.save_mutex.unlock();

    var arena = std.heap.ArenaAllocator.init(rt.allocator);
    defer arena.deinit();
    const snapshot = try snapshotForSave(rt, arena.allocator(), flush);

    const dir = rt.state_dir orelse std.Io.Dir.cwd();
    var file = try dir.createFileAtomic(io, state_file, .{ .replace = true });
    defer file.deinit(io);
    var write_buf: [16 * 1024]u8 = undefined;
    var writer = compat.fileWriter(file.file, &write_buf);
    try writer.writeAll("{\"interfaces\":{");
    var first_iface = true;
    var it = snapshot.interfaces.iterator();
    while (it.next()) |entry| {
        if (!first_iface) try writer.writeAll(",");
        first_iface = false;
        try writer.print("{f}:[", .{std.json.fmt(entry.key_ptr.*, .{})});
        for (entry.value_ptr.items, 0..) |sample, i| {
            if (i != 0) try writer.writeAll(",");
            try writer.print("{{\"timestamp\":{d},\"tx\":{d},\"rx\":{d}}}", .{ sample.timestamp, sample.tx, sample.rx });
        }
        try writer.writeAll("]");
    }
    const cfg = snapshot.config;
    try writer.print("}},\"config\":{{\"data_preserve_day\":{d},\"detect_interval\":{d},\"save_interval\":{d},\"nics\":[", .{ cfg.data_preserve_day, cfg.detect_interval, cfg.save_interval });
    for (cfg.nics, 0..) |nic, i| {
        if (i != 0) try writer.writeAll(",");
        try writer.print("{f}", .{std.json.fmt(nic, .{})});
    }
    try writer.writeAll("]}}");
    try writer.flush();
    try file.replace(io);
}

fn snapshotForSave(rt: *Runtime, allocator: std.mem.Allocator, flush: bool) !struct {
    interfaces: SampleMap,
    config: NetStaticConfig,
} {
    rt.mutex.lock();
    defer rt.mutex.unlock();
    if (flush) {
        const ts = nowUnix();
        try flushCacheLocked(rt, ts);
        purgeExpiredLocked(rt, ts);
    }
    var interfaces: SampleMap = .empty;
    try interfaces.ensureTotalCapacity(allocator, rt.interfaces.count());
    var it = rt.interfaces.iterator();
    while (it.next()) |entry| {
        const name = try allocator.dupe(u8, entry.key_ptr.*);
        var list = SampleList.empty;
        try list.appendSlice(allocator, entry.value_ptr.items);
        interfaces.putAssumeCapacityNoClobber(name, list);
    }
    var config = rt.config;
    config.nics = try copyNics(allocator, config.nics);
    return .{ .interfaces = interfaces, .config = config };
}

pub fn parseStore(bytes: []const u8) !Store {
    const parsed = try std.json.parseFromSlice(std.json.Value, std.heap.page_allocator, bytes, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    return .{
        .reset = jsonInt(obj.get("reset")) orelse 0,
        .up = @intCast(jsonInt(obj.get("up")) orelse 0),
        .down = @intCast(jsonInt(obj.get("down")) orelse 0),
    };
}

pub fn allocStoreJson(allocator: std.mem.Allocator, store: Store) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{{\"reset\":{d},\"up\":{d},\"down\":{d}}}", .{ store.reset, store.up, store.down });
}

fn jsonInt(value: ?std.json.Value) ?i64 {
    const v = value orelse return null;
    return switch (v) {
        .integer => |n| n,
        .float => |n| @intFromFloat(n),
        else => null,
    };
}

fn jsonFloat(value: ?std.json.Value) ?f64 {
    const v = value orelse return null;
    return switch (v) {
        .float => |n| n,
        .integer => |n| @floatFromInt(n),
        else => null,
    };
}

fn isNicAllowed(config: NetStaticConfig, name: []const u8) bool {
    if (config.nics.len == 0) return true;
    for (config.nics) |nic| if (std.mem.eql(u8, nic, name)) return true;
    return false;
}

fn shouldInclude(name: []const u8, include_nics: []const u8, exclude_nics: []const u8) bool {
    const excluded_prefixes = [_][]const u8{ "br", "cni", "docker", "podman", "flannel", "lo", "veth", "virbr", "vmbr", "tap", "fwbr", "fwpr" };
    for (&excluded_prefixes) |prefix| {
        if (std.ascii.startsWithIgnoreCase(name, prefix)) return false;
    }
    if (std.ascii.indexOfIgnoreCase(name, "loopback") != null) return false;
    if (include_nics.len != 0) return compat.csvMatches(include_nics, name, .comma_glob);
    if (exclude_nics.len != 0 and compat.csvMatches(exclude_nics, name, .comma_glob)) return false;
    return true;
}

fn deinitSampleMap(map: *SampleMap, allocator: std.mem.Allocator) void {
    var it = map.iterator();
    while (it.next()) |entry| {
        allocator.free(entry.key_ptr.*);
        entry.value_ptr.deinit(allocator);
    }
    map.deinit(allocator);
    map.* = .empty;
}

fn deinitTrackMap(map: *TrackMap, allocator: std.mem.Allocator) void {
    for (map.keys()) |name| allocator.free(name);
    map.deinit(allocator);
    map.* = .empty;
}

fn deinitCounterMap(map: *CounterMap, allocator: std.mem.Allocator) void {
    var it = map.iterator();
    while (it.next()) |entry| allocator.free(entry.key_ptr.*);
    map.deinit(allocator);
}

fn nowUnix() u64 {
    return @intCast(compat.unixTimestamp());
}

fn saveFilePath() []const u8 {
    return "./net_static.json";
}

pub fn lastResetDate(reset_day: i32, now: i64) i64 {
    if (reset_day < 1 or reset_day > 31) return now;
    const current = civilFromTimestamp(now);
    const this_reset_date = actualResetDate(current.year, current.month, reset_day);
    const this_reset = utcTimestamp(this_reset_date.year, this_reset_date.month, this_reset_date.day) catch return now;
    if (now >= this_reset) return this_reset;

    var prev_year = current.year;
    var prev_month = current.month - 1;
    if (prev_month < 1) {
        prev_month = 12;
        prev_year -= 1;
    }
    const prev_reset_date = actualResetDate(prev_year, prev_month, reset_day);
    return utcTimestamp(prev_reset_date.year, prev_reset_date.month, prev_reset_date.day) catch now;
}

pub const Testing = if (builtin.is_test) struct {
    pub const State = Runtime;
    pub const global = &runtime;
    pub const WindowsRow = MIB_IF_ROW2;
    pub const start = startRuntime;
    pub const stop = stopRuntime;
    pub const join = joinWorkers;
    pub const configure = configureRuntime;
    pub const clear = clearRuntime;
    pub const sample = sampleCounterMapLocked;
    pub const sampleProc = sampleProcOnce;
    pub const flush = flushCacheLocked;
    pub const purge = purgeExpiredLocked;
    pub const monthlyTotals = monthlyTotalsLocked;
    pub const trafficBetween = trafficBetweenLocked;
    pub const readProc = readProcNetDev;
    pub const parseProc = parseProcNetDev;
    pub const parseNetstat = parseNetstatCounters;
    pub const parseWindows = parseWindowsCounters;
    pub const freeCounters = deinitCounterMap;
    pub const loadJson = parseNetStaticJsonInto;
    pub const saveState = saveToFile;
} else struct {};

pub const CivilDate = compat.CivilDate;
pub const civilFromTimestamp = compat.civilFromTimestamp;

pub fn utcTimestamp(year: i32, month: i32, day: i32) !i64 {
    const days = daysFromCivil(year, month, day);
    return days * std.time.s_per_day;
}

fn actualResetDate(year: i32, month: i32, reset_day: i32) CivilDate {
    const last = daysInMonth(year, month);
    if (reset_day <= last) return .{ .year = year, .month = month, .day = reset_day };
    var next_year = year;
    var next_month = month + 1;
    if (next_month > 12) {
        next_month = 1;
        next_year += 1;
    }
    return .{ .year = next_year, .month = next_month, .day = 1 };
}

fn daysInMonth(year: i32, month: i32) i32 {
    return switch (month) {
        1, 3, 5, 7, 8, 10, 12 => 31,
        4, 6, 9, 11 => 30,
        2 => if (isLeapYear(year)) 29 else 28,
        else => 30,
    };
}

fn isLeapYear(year: i32) bool {
    return @mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0);
}

fn daysFromCivil(year_raw: i32, month_raw: i32, day_raw: i32) i64 {
    var year = year_raw;
    const month = month_raw;
    const day = day_raw;
    year -= if (month <= 2) 1 else 0;
    const era = @divFloor(year, 400);
    const yoe = year - era * 400;
    const mp = month + @as(i32, if (month > 2) -3 else 9);
    const doy = @divFloor(153 * mp + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return @as(i64, era) * 146097 + doe - 719468;
}
