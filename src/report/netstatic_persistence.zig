//! Validated netstatic configuration and atomic JSON persistence.
const std = @import("std");
const compat = @import("compat");
const root = @import("netstatic.zig");
const Runtime = root.Runtime;
const NetStaticConfig = root.NetStaticConfig;
const Store = root.Store;
const SampleMap = root.SampleMap;
const SampleList = root.SampleList;
const getOwnedEntry = @import("netstatic_counters.zig").getOwnedEntry;
const io = std.Options.debug_io;
const state_file = "net_static.json";
pub const default_preserve_days: f64 = 31;
pub const default_detect_seconds: f64 = 2;
pub const default_save_seconds: f64 = 600;
pub const min_detect_ms: i64 = 100;
pub const min_save_ms: i64 = 1000;
pub const max_interval_seconds = @as(f64, @floatFromInt(@divTrunc(std.math.maxInt(i64), 4 * std.time.ns_per_s)));
pub const max_preserve_days = @as(f64, 0x1p63) / @as(f64, std.time.s_per_day);
pub fn isValidIntervalSeconds(seconds: f64) bool {
    return std.math.isFinite(seconds) and seconds > 0 and seconds <= max_interval_seconds;
}
pub fn isValidPreserveDays(days: f64) bool {
    return std.math.isFinite(days) and days > 0 and days < max_preserve_days;
}
pub fn sanitizeConfig(cfg: *NetStaticConfig) void {
    if (!isValidPreserveDays(cfg.data_preserve_day)) cfg.data_preserve_day = default_preserve_days;
    if (!isValidIntervalSeconds(cfg.detect_interval)) cfg.detect_interval = default_detect_seconds;
    if (!isValidIntervalSeconds(cfg.save_interval)) cfg.save_interval = default_save_seconds;
}
pub fn detectIntervalMs(seconds: f64) i64 {
    return if (!isValidIntervalSeconds(seconds)) 2000 else @max(@as(i64, @intFromFloat(seconds * 1000.0)), min_detect_ms);
}
pub fn saveIntervalMs(seconds: f64) i64 {
    return if (!isValidIntervalSeconds(seconds)) 600_000 else @max(@as(i64, @intFromFloat(seconds * 1000.0)), min_save_ms);
}
pub fn preserveTtlSeconds(days: f64) u64 {
    return if (!isValidPreserveDays(days)) 31 * std.time.s_per_day else @intFromFloat(@max(days, 1.0) * std.time.s_per_day);
}
pub fn parseNetStaticJsonInto(rt: *Runtime, bytes: []const u8) !void {
    var parsed = try parsePersistedJson(rt.allocator, bytes);
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidNetStaticState;
    if (parsed.value.object.get("config")) |cfg_value| {
        if (cfg_value == .object) {
            const cfg = cfg_value.object;
            if (jsonFloat(cfg.get("data_preserve_day"))) |v| {
                if (isValidPreserveDays(v)) rt.config.data_preserve_day = v;
            }
            if (jsonFloat(cfg.get("detect_interval"))) |v| {
                if (isValidIntervalSeconds(v)) rt.config.detect_interval = v;
            }
            if (jsonFloat(cfg.get("save_interval"))) |v| {
                if (isValidIntervalSeconds(v)) rt.config.save_interval = v;
            }
        }
    }
    const interfaces = parsed.value.object.get("interfaces") orelse return;
    try validateInterfaces(interfaces);
    var it = interfaces.object.iterator();
    while (it.next()) |entry| {
        var list = SampleList.empty;
        errdefer list.deinit(rt.allocator);
        for (entry.value_ptr.array.items) |item| {
            try list.append(rt.allocator, .{
                .timestamp = try jsonU64Field(item.object.get("timestamp")),
                .tx = try jsonU64Field(item.object.get("tx")),
                .rx = try jsonU64Field(item.object.get("rx")),
            });
        }
        const stored = try getOwnedEntry(&rt.interfaces, rt.allocator, entry.key_ptr.*);
        if (stored.found_existing) stored.value_ptr.deinit(rt.allocator);
        stored.value_ptr.* = list;
    }
}
pub fn parsePersistedJson(allocator: std.mem.Allocator, bytes: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch |err| {
        if (err == error.OutOfMemory) return err;
        if (!std.mem.endsWith(u8, bytes, "}}}")) return error.InvalidNetStaticState;
        return std.json.parseFromSlice(std.json.Value, allocator, bytes[0 .. bytes.len - 1], .{}) catch |legacy_err| {
            return if (legacy_err == error.OutOfMemory) legacy_err else error.InvalidNetStaticState;
        };
    };
}
pub fn validatePersistedState(allocator: std.mem.Allocator, bytes: []const u8) !void {
    var parsed = try parsePersistedJson(allocator, bytes);
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidNetStaticState;
    const interfaces = parsed.value.object.get("interfaces") orelse return error.InvalidNetStaticState;
    try validateInterfaces(interfaces);
}
fn validateInterfaces(interfaces: std.json.Value) !void {
    if (interfaces != .object) return error.InvalidNetStaticState;
    var it = interfaces.object.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* != .array) return error.InvalidNetStaticState;
        for (entry.value_ptr.array.items) |item| {
            if (item != .object) return error.InvalidNetStaticState;
            _ = try jsonU64Field(item.object.get("timestamp"));
            _ = try jsonU64Field(item.object.get("tx"));
            _ = try jsonU64Field(item.object.get("rx"));
        }
    }
}
pub fn saveToFile(rt: *Runtime, flush: bool) !void {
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
pub fn snapshotForSave(rt: *Runtime, allocator: std.mem.Allocator, flush: bool) !struct {
    interfaces: SampleMap,
    config: NetStaticConfig,
} {
    rt.mutex.lock();
    defer rt.mutex.unlock();
    sanitizeConfig(&rt.config);
    if (flush) {
        const ts = root.rtNowUnix(rt);
        try root.flushPreviousMonthLocked(rt, ts);
        try root.flushCacheLocked(rt, ts);
        root.purgeExpiredLocked(rt, ts);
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
    if (parsed.value != .object) return error.InvalidNetStaticState;
    const obj = parsed.value.object;
    return .{
        .reset = try jsonI64Field(obj.get("reset")),
        .up = try jsonU64Field(obj.get("up")),
        .down = try jsonU64Field(obj.get("down")),
    };
}
pub fn allocStoreJson(allocator: std.mem.Allocator, store: Store) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{{\"reset\":{d},\"up\":{d},\"down\":{d}}}", .{ store.reset, store.up, store.down });
}
pub fn jsonU64Field(value: ?std.json.Value) !u64 {
    const v = value orelse return 0;
    return switch (v) {
        .integer => |n| std.math.cast(u64, n) orelse error.InvalidNetStaticState,
        .float => |n| if (!std.math.isFinite(n) or n < 0 or n >= 0x1p64 or @trunc(n) != n)
            error.InvalidNetStaticState
        else
            @intFromFloat(n),
        else => error.InvalidNetStaticState,
    };
}
pub fn jsonI64Field(value: ?std.json.Value) !i64 {
    const v = value orelse return 0;
    return switch (v) {
        .integer => |n| n,
        .float => |n| if (!std.math.isFinite(n) or n < -0x1p63 or n >= 0x1p63 or @trunc(n) != n)
            error.InvalidNetStaticState
        else
            @intFromFloat(n),
        else => error.InvalidNetStaticState,
    };
}
pub fn jsonFloat(value: ?std.json.Value) ?f64 {
    const v = value orelse return null;
    return switch (v) {
        .float => |n| n,
        .integer => |n| @floatFromInt(n),
        else => null,
    };
}
const CivilDate = root.CivilDate;
const civilFromTimestamp = root.civilFromTimestamp;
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
pub fn utcTimestamp(year: i32, month: i32, day: i32) !i64 {
    const days = daysFromCivil(year, month, day);
    return days * std.time.s_per_day;
}
pub fn actualResetDate(year: i32, month: i32, reset_day: i32) CivilDate {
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
pub fn daysInMonth(year: i32, month: i32) i32 {
    return switch (month) {
        1, 3, 5, 7, 8, 10, 12 => 31,
        4, 6, 9, 11 => 30,
        2 => if (isLeapYear(year)) 29 else 28,
        else => 30,
    };
}
pub fn isLeapYear(year: i32) bool {
    return @mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0);
}
pub fn daysFromCivil(year_raw: i32, month_raw: i32, day_raw: i32) i64 {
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
pub fn copyNics(allocator: std.mem.Allocator, nics: []const []const u8) ![]const []const u8 {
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
pub fn freeNics(allocator: std.mem.Allocator, nics: []const []const u8) void {
    for (nics) |nic| allocator.free(nic);
    allocator.free(nics);
}
