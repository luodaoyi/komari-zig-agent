//! Concurrent traffic accounting, billing windows, and worker lifecycle.
const readers = @import("netstatic_counters.zig");
const persistence = @import("netstatic_persistence.zig");
pub const detectIntervalMs = persistence.detectIntervalMs;
pub const saveIntervalMs = persistence.saveIntervalMs;
pub const preserveTtlSeconds = persistence.preserveTtlSeconds;
pub const Counters = readers.Counters;
const shouldInclude = readers.shouldInclude;
pub const listProcNics = readers.listProcNics;
pub const validatePersistedState = persistence.validatePersistedState;
pub const parseStore = persistence.parseStore;
pub const allocStoreJson = persistence.allocStoreJson;
const std = @import("std");
const builtin = @import("builtin");
const compat = @import("compat");
const state_file = "net_static.json";
const worker_stack_size: usize = if (builtin.mode == .Debug) 1024 * 1024 else 512 * 1024;
pub const TrafficData = struct { timestamp: u64, tx: u64, rx: u64 };
pub const NetStaticConfig = struct {
    data_preserve_day: f64 = 31,
    detect_interval: f64 = 2,
    save_interval: f64 = 600,
    nics: []const []const u8 = &.{},
    host_proc: []const u8 = "",
};
pub const Store = struct { reset: i64 = 0, up: u64 = 0, down: u64 = 0 };
pub const Totals = struct { up: u64, down: u64 };
pub const SampleList = std.ArrayList(TrafficData);
pub const SampleMap = std.StringArrayHashMapUnmanaged(SampleList);
const TrackMap = std.StringArrayHashMapUnmanaged(compat.net_counter.PairTrackState);
const io = std.Options.debug_io;
pub const Runtime = struct {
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
    now_override: if (builtin.is_test) ?*const fn () u64 else void = if (builtin.is_test) null else {},
    sample_read_hook: if (builtin.is_test) ?*const fn (*anyopaque) void else void = if (builtin.is_test) null else {},
    sample_read_ctx: if (builtin.is_test) ?*anyopaque else void = if (builtin.is_test) null else {},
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
    if (builtin.is_test) loaded.now_override = rt.now_override;
    defer clearRuntime(&loaded);
    const dir = rt.state_dir orelse std.Io.Dir.cwd();
    const bytes = dir.readFileAlloc(io, state_file, rt.allocator, .limited(64 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (bytes) |data| {
        defer rt.allocator.free(data);
        try persistence.parseNetStaticJsonInto(&loaded, data);
    }
    try applyConfig(&loaded, initial_cfg);
    purgeExpiredLocked(&loaded, rtNowUnix(rt));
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
    try persistence.saveToFile(&runtime, false);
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
    if (running) try persistence.saveToFile(rt, true);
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
    readers.deinitSampleMap(&rt.interfaces, rt.allocator);
    readers.deinitSampleMap(&rt.cache, rt.allocator);
    readers.deinitTrackMap(&rt.last, rt.allocator);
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
    var owned = new_cfg;
    owned.nics = try copyNics(rt.allocator, new_cfg.nics);
    defer freeNics(rt.allocator, owned.nics);
    owned.host_proc = try rt.allocator.dupe(u8, new_cfg.host_proc);
    defer rt.allocator.free(owned.host_proc);
    rt.save_mutex.lock();
    defer rt.save_mutex.unlock();
    rt.mutex.lock();
    defer rt.mutex.unlock();
    var staged: Runtime = .{ .allocator = rt.allocator, .state_dir = rt.state_dir, .interfaces = rt.interfaces, .config = rt.config };
    updateConfigNumbers(&staged.config, owned);
    staged.config.nics = owned.nics;
    // Finish all fallible work before publishing configuration or pruning baselines.
    try persistence.saveToFile(&staged, false);
    commitConfigLocked(rt, owned);
    owned.nics = &.{};
    owned.host_proc = "";
}
fn applyConfig(rt: *Runtime, new_cfg: NetStaticConfig) !void {
    const nics = try copyNics(rt.allocator, new_cfg.nics);
    errdefer freeNics(rt.allocator, nics);
    const host_proc = try rt.allocator.dupe(u8, new_cfg.host_proc);
    rt.mutex.lock();
    defer rt.mutex.unlock();
    var owned = new_cfg;
    owned.nics = nics;
    owned.host_proc = host_proc;
    commitConfigLocked(rt, owned);
}
fn updateConfigNumbers(cfg: *NetStaticConfig, incoming: NetStaticConfig) void {
    persistence.sanitizeConfig(cfg);
    if (persistence.isValidPreserveDays(incoming.data_preserve_day)) cfg.data_preserve_day = incoming.data_preserve_day;
    if (persistence.isValidIntervalSeconds(incoming.detect_interval)) cfg.detect_interval = incoming.detect_interval;
    if (persistence.isValidIntervalSeconds(incoming.save_interval)) cfg.save_interval = incoming.save_interval;
}
fn commitConfigLocked(rt: *Runtime, owned: NetStaticConfig) void {
    updateConfigNumbers(&rt.config, owned);
    if (!std.mem.eql(u8, rt.config.host_proc, owned.host_proc)) {
        readers.deinitTrackMap(&rt.last, rt.allocator);
        rt.last = .empty;
    }
    freeNics(rt.allocator, rt.config.nics);
    rt.allocator.free(rt.config.host_proc);
    rt.config.nics = owned.nics;
    rt.config.host_proc = owned.host_proc;
    rt.config_generation += 1;
    pruneUnmonitoredLocked(rt);
    purgeExpiredLocked(rt, rtNowUnix(rt));
}
pub fn applyMonthlyTotalsFiltered(allocator: std.mem.Allocator, reset_day: i32, include_nics: []const u8, exclude_nics: []const u8) Totals {
    _ = allocator;
    if (reset_day < 1 or reset_day > 31) return .{ .up = 0, .down = 0 };
    runtime.mutex.lock();
    defer runtime.mutex.unlock();
    const end = rtNowUnix(&runtime);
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
fn waitForStopMs(rt: *Runtime, interval_ms: i64) bool {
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
        const interval_ms = detectIntervalMs(rt.config.detect_interval);
        rt.mutex.unlock();
        if (waitForStopMs(rt, interval_ms)) return;
        sampleOnce(rt) catch |err| std.log.warn("netstatic sample failed: {s}", .{@errorName(err)});
    }
}
fn saveLoop(rt: *Runtime) void {
    while (true) {
        rt.mutex.lock();
        const interval_ms = saveIntervalMs(rt.config.save_interval);
        rt.mutex.unlock();
        if (waitForStopMs(rt, interval_ms)) return;
        persistence.saveToFile(rt, true) catch |err| std.log.warn("netstatic save failed: {s}", .{@errorName(err)});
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
        .windows => try readers.readWindowsCounters(rt.allocator),
        .freebsd, .macos => try readers.readNetstatCounters(rt.allocator),
        else => try readers.readProcNetDev(rt.allocator, config.host_proc),
    };
    defer readers.deinitCounterMap(&counters, rt.allocator);
    afterCounterRead(rt);
    rt.mutex.lock();
    defer rt.mutex.unlock();
    if (rt.stop_event.isSet() or config.generation != rt.config_generation) return;
    try sampleCounterMapLocked(rt, &counters, rtNowUnix(rt));
}
fn sampleProcOnce(rt: *Runtime) !void {
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const config = blk: {
        rt.mutex.lock();
        defer rt.mutex.unlock();
        break :blk .{
            .generation = rt.config_generation,
            .path = try readers.procNetDevPath(rt.config.host_proc, &path_buffer),
        };
    };
    var buffer: [16 * 1024]u8 = undefined;
    const bytes = try readers.readProcNetDevBytes(rt.allocator, config.path, &buffer);
    defer if (bytes.ptr != buffer[0..].ptr) rt.allocator.free(bytes);
    afterCounterRead(rt);
    rt.mutex.lock();
    defer rt.mutex.unlock();
    if (rt.stop_event.isSet() or config.generation != rt.config_generation) return;
    const ts = rtNowUnix(rt);
    try flushPreviousMonthLocked(rt, ts);
    advanceMonthlyLocked(rt, ts);
    var counters: readers.ProcCounters = .{ .lines = std.mem.splitScalar(u8, bytes, '\n') };
    while (counters.next()) |entry| {
        try sampleCounterLocked(rt, ts, entry.name, entry.counters);
    }
}
fn sampleCounterMapLocked(rt: *Runtime, counters: *readers.CounterMap, ts: u64) !void {
    try flushPreviousMonthLocked(rt, ts);
    advanceMonthlyLocked(rt, ts);
    var it = counters.iterator();
    while (it.next()) |entry| {
        try sampleCounterLocked(rt, ts, entry.key_ptr.*, entry.value_ptr.*);
    }
}
pub fn flushPreviousMonthLocked(rt: *Runtime, ts: u64) !void {
    const current = civilFromTimestamp(@intCast(ts));
    var latest: ?u64 = null;
    for (rt.cache.values()) |list| {
        for (list.items) |sample| latest = @max(latest orelse 0, sample.timestamp);
    }
    if (latest) |previous| {
        const date = civilFromTimestamp(@intCast(previous));
        if (previous < ts and (date.year != current.year or date.month != current.month))
            try flushCacheLocked(rt, previous);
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
        const entry = try readers.getOwnedEntry(&rt.last, rt.allocator, name);
        entry.value_ptr.* = .{ .tx = .initBaseline(current.tx), .rx = .initBaseline(current.rx) };
    }
}
fn appendSample(map: *SampleMap, allocator: std.mem.Allocator, name: []const u8, sample: TrafficData) !void {
    if (map.getPtr(name)) |list| {
        try list.append(allocator, sample);
        return;
    }
    var list = SampleList.empty;
    errdefer list.deinit(allocator);
    try list.append(allocator, sample);
    const entry = try readers.getOwnedEntry(map, allocator, name);
    entry.value_ptr.* = list;
}
pub fn flushCacheLocked(rt: *Runtime, ts: u64) !void {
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
pub fn purgeExpiredLocked(rt: *Runtime, ts: u64) void {
    const ttl = preserveTtlSeconds(rt.config.data_preserve_day);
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
fn isNicAllowed(config: NetStaticConfig, name: []const u8) bool {
    if (config.nics.len == 0) return true;
    for (config.nics) |nic| if (std.mem.eql(u8, nic, name)) return true;
    return false;
}
pub fn rtNowUnix(rt: *Runtime) u64 {
    if (builtin.is_test) {
        if (rt.now_override) |now| return now();
    }
    return @intCast(compat.unixTimestamp());
}
fn afterCounterRead(rt: *Runtime) void {
    if (builtin.is_test) {
        if (rt.sample_read_hook) |hook| hook(rt.sample_read_ctx.?);
    }
}
fn saveFilePath() []const u8 {
    return "./net_static.json";
}
pub const Testing = if (builtin.is_test) struct {
    pub const detectIntervalMs = persistence.detectIntervalMs;
    pub const saveIntervalMs = persistence.saveIntervalMs;
    pub const preserveTtlSeconds = persistence.preserveTtlSeconds;
    pub const waitForStopMs = @import("netstatic.zig").waitForStopMs;
    pub const State = Runtime;
    pub const global = &runtime;
    pub const WindowsRow = readers.MIB_IF_ROW2;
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
    pub const readProc = readers.readProcNetDev;
    pub const parseProc = readers.parseProcNetDev;
    pub const parseNetstat = readers.parseNetstatCounters;
    pub const parseWindows = readers.parseWindowsCounters;
    pub const freeCounters = readers.deinitCounterMap;
    pub const loadJson = persistence.parseNetStaticJsonInto;
    pub const saveState = persistence.saveToFile;
} else struct {};
pub const CivilDate = compat.CivilDate;
pub const civilFromTimestamp = compat.civilFromTimestamp;
pub const lastResetDate = persistence.lastResetDate;
pub const utcTimestamp = persistence.utcTimestamp;
pub const copyNics = persistence.copyNics;
const freeNics = persistence.freeNics;
