const std = @import("std");
const timing = @import("protocol_report_timing");
const compat = @import("compat");
const ws_client = @import("protocol_ws_client");
const config = @import("config");
const netstatic = @import("report_netstatic");
const net_testing = netstatic.Testing;

test "wakeup returns false after a monotonic timeout" {
    const wakeup = try compat.Wakeup.init();
    defer wakeup.deinit();
    try std.testing.expect(!wakeup.waitMs(0));
    const start_ms = compat.monotonicMilliTimestamp();
    try std.testing.expect(!wakeup.waitMs(20));
    try std.testing.expect(compat.monotonicMilliTimestamp() - start_ms >= 20);
}

test "wakeup signals a waiting worker and stays signaled" {
    const wakeup = try compat.Wakeup.init();
    defer wakeup.deinit();
    const worker = try std.Thread.spawn(.{}, struct {
        fn run(event: compat.Wakeup) void {
            compat.sleep(20 * std.time.ns_per_ms);
            event.signal();
        }
    }.run, .{wakeup});
    defer worker.join();

    try std.testing.expect(wakeup.waitMs(2000));
    try std.testing.expect(wakeup.waitMs(0));
    try std.testing.expect(wakeup.waitMs(std.math.maxInt(u64)));
}

test "shutdown signal stays visible to subsequent waiters" {
    try compat.initShutdownSignal();
    try std.testing.expect(!compat.isShutdownSignaled());
    compat.notifyShutdownFromSignal();
    try std.testing.expect(compat.waitShutdownMs(0));
    try std.testing.expect(compat.isShutdownSignaled());
}

test "report interval clamps to at least one second" {
    try std.testing.expectEqual(@as(u64, 1000), timing.reportIntervalMs(0));
    try std.testing.expectEqual(@as(u64, 1000), timing.reportIntervalMs(-1));
    try std.testing.expectEqual(@as(u64, 1000), timing.reportIntervalMs(0.5));
    try std.testing.expectEqual(@as(u64, 1000), timing.reportIntervalMs(1));
    try std.testing.expectEqual(@as(u64, 2500), timing.reportIntervalMs(2.5));
}

test "invalid report intervals avoid float-to-integer overflow" {
    const limit_seconds: f64 = @as(f64, 0x1p64) / @as(f64, std.time.ms_per_s);
    const largest_valid = std.math.nextAfter(f64, limit_seconds, 0);
    try std.testing.expectEqual(@as(u64, 0xffff_ffff_ffff_f000), timing.reportIntervalMs(largest_valid));
    for ([_]f64{
        0,
        -1,
        std.math.nan(f64),
        std.math.inf(f64),
        -std.math.inf(f64),
        limit_seconds,
        0x1p64,
        std.math.floatMax(f64),
    }) |interval| {
        try std.testing.expectEqual(@as(u64, 1000), timing.reportIntervalMs(interval));
    }
}

test "monotonic helpers are nondecreasing and use the same clock" {
    const awake_before = std.Io.Timestamp.now(std.Options.debug_io, .awake).toMilliseconds();
    const before_ms = compat.monotonicMilliTimestamp();
    const before_s = compat.monotonicSeconds();
    for (0..10) |_| {
        compat.sleep(5 * std.time.ns_per_ms);
        if (compat.monotonicMilliTimestamp() > before_ms) break;
    }
    const after_s = compat.monotonicSeconds();
    const after_ms = compat.monotonicMilliTimestamp();
    const awake_after = std.Io.Timestamp.now(std.Options.debug_io, .awake).toMilliseconds();

    try std.testing.expect(before_ms >= awake_before);
    try std.testing.expect(after_ms <= awake_after);
    try std.testing.expect(after_ms > before_ms);
    try std.testing.expect(before_s >= @divTrunc(before_ms, std.time.ms_per_s));
    try std.testing.expect(after_s >= before_s);
    try std.testing.expect(@divTrunc(after_ms, std.time.ms_per_s) >= after_s);
}

test "remaining report sleep uses elapsed work time" {
    try std.testing.expectEqual(@as(u64, 900), timing.remainingSleepMs(1000, 1000, 1100));
    try std.testing.expectEqual(@as(u64, 0), timing.remainingSleepMs(1000, 1000, 2000));
    try std.testing.expectEqual(@as(u64, 0), timing.remainingSleepMs(1000, 1000, 2500));
    try std.testing.expectEqual(@as(u64, 1000), timing.remainingSleepMs(1000, 1000, 900));
}

test "heartbeat interval leaves time for a pong before the default read timeout" {
    try std.testing.expect(ws_client.heartbeat_interval_ms < ws_client.default_read_timeout_ms);
}

test "three-second reports keep their cadence between heartbeats" {
    const report_ms = timing.reportIntervalMs(3);
    const heartbeat_ms = ws_client.heartbeat_interval_ms;
    for (0..5) |report_index| {
        const last_report_ms: i64 = @intCast(report_index * 3_000);
        try std.testing.expectEqual(@as(u64, 3_000), @min(
            timing.remainingSleepMs(last_report_ms, report_ms, last_report_ms),
            timing.remainingSleepMs(0, heartbeat_ms, last_report_ms),
        ));
    }
    try std.testing.expectEqual(@as(u64, 0), timing.remainingSleepMs(0, heartbeat_ms, 15_000));
}

test "forty-five-second reports leave time for heartbeats every fifteen seconds" {
    const report_ms = timing.reportIntervalMs(45);
    const heartbeat_ms = ws_client.heartbeat_interval_ms;
    for (0..3) |heartbeat_index| {
        const last_heartbeat_ms: i64 = @intCast(heartbeat_index * 15_000);
        try std.testing.expectEqual(@as(u64, 15_000), @min(
            timing.remainingSleepMs(0, report_ms, last_heartbeat_ms),
            timing.remainingSleepMs(last_heartbeat_ms, heartbeat_ms, last_heartbeat_ms),
        ));
    }
    try std.testing.expectEqual(@as(u64, 0), timing.remainingSleepMs(0, report_ms, 45_000));
}

test "basic info intervals use five minutes for nonpositive values" {
    for ([_]i32{ 0, -1, -30 }) |minutes| {
        try std.testing.expectEqual(@as(u64, 5), timing.basicInfoIntervalMinutes(minutes));
    }
    try std.testing.expectEqual(@as(u64, 1), timing.basicInfoIntervalMinutes(1));
    try std.testing.expectEqual(@as(u64, 15), timing.basicInfoIntervalMinutes(15));
}

test "JSON and CLI reject integers outside i32 without changing the loaded value" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{ "3000000000", "-3000000000", "100000000000000000000" }) |value| {
        var bytes: [128]u8 = undefined;
        const json = try std.fmt.bufPrint(&bytes, "{{\"info_report_interval\":{s}}}", .{value});
        var cfg = config.Config.default();
        try std.testing.expectError(error.Overflow, cfg.loadJson(allocator, json));
        try std.testing.expectEqual(@as(i32, 5), cfg.info_report_interval);
        if (!std.mem.startsWith(u8, value, "-")) {
            try std.testing.expectError(error.Overflow, config.parseArgs(allocator, &.{ "agent", "--info-report-interval", value }));
        }
        const option = try std.fmt.bufPrint(&bytes, "--info-report-interval={s}", .{value});
        try std.testing.expectError(error.Overflow, config.parseArgs(allocator, &.{ "agent", option }));
    }
    for ([_][]const u8{ "2147483648.0", "-2147483649.0", "1e300", "-1e300", "1e999", "-1e999" }) |value| {
        var bytes: [128]u8 = undefined;
        const json = try std.fmt.bufPrint(&bytes, "{{\"info_report_interval\":{s}}}", .{value});
        var cfg = config.Config.default();
        try std.testing.expectError(error.Overflow, cfg.loadJson(allocator, json));
        try std.testing.expectEqual(@as(i32, 5), cfg.info_report_interval);
    }
    var cfg = config.Config.default();
    try cfg.loadJson(allocator, "{\"max_retries\":2147483647,\"reconnect_interval\":-2147483648}");
    try std.testing.expectEqual(std.math.maxInt(i32), cfg.max_retries);
    try std.testing.expectEqual(std.math.minInt(i32), cfg.reconnect_interval);
    try cfg.loadJson(allocator, "{\"info_report_interval\":10.0}");
    try std.testing.expectEqual(@as(i32, 10), cfg.info_report_interval);
    try cfg.loadJson(allocator, "{\"info_report_interval\":-3.0}");
    try std.testing.expectEqual(@as(i32, -3), cfg.info_report_interval);
    try cfg.loadJson(allocator, "{\"info_report_interval\":10.5}");
    try std.testing.expectEqual(@as(i32, -3), cfg.info_report_interval);
}

test "netstatic hot reload preserves zero sentinels and clamps positive subsecond intervals" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var rt: net_testing.State = .{ .allocator = std.testing.allocator, .state_dir = tmp.dir };
    defer net_testing.clear(&rt);
    try net_testing.configure(&rt, .{ .data_preserve_day = 0, .detect_interval = 0, .save_interval = 0 });
    try std.testing.expectEqual(@as(f64, 31), rt.config.data_preserve_day);
    try std.testing.expectEqual(@as(f64, 2), rt.config.detect_interval);
    try std.testing.expectEqual(@as(f64, 600), rt.config.save_interval);
    try net_testing.configure(&rt, .{ .detect_interval = 0.001, .save_interval = 0.001 });
    try std.testing.expectEqual(@as(f64, 0.001), rt.config.detect_interval);
    try std.testing.expectEqual(@as(f64, 0.001), rt.config.save_interval);
    try std.testing.expectEqual(@as(i64, 100), netstatic.detectIntervalMs(rt.config.detect_interval));
    try std.testing.expectEqual(@as(i64, 1000), netstatic.saveIntervalMs(rt.config.save_interval));
    try std.testing.expectEqual(@as(u64, std.time.s_per_day), netstatic.preserveTtlSeconds(0.001));
}

test "invalid netstatic intervals preserve valid config and persistence always contains finite defaults" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var rt: net_testing.State = .{ .allocator = allocator, .state_dir = tmp.dir };
    defer net_testing.clear(&rt);
    for ([_]f64{ 0, -5, std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64), 1e20, 1e300 }) |value| {
        try std.testing.expectEqual(@as(i64, 2000), netstatic.detectIntervalMs(value));
        try std.testing.expectEqual(@as(i64, 600_000), netstatic.saveIntervalMs(value));
        try std.testing.expectEqual(@as(u64, 31 * std.time.s_per_day), netstatic.preserveTtlSeconds(value));
        try net_testing.configure(&rt, .{ .data_preserve_day = 7, .detect_interval = 3, .save_interval = 9 });
        try net_testing.configure(&rt, .{ .data_preserve_day = value, .detect_interval = value, .save_interval = value });
        try std.testing.expectEqual(@as(f64, 7), rt.config.data_preserve_day);
        try std.testing.expectEqual(@as(f64, 3), rt.config.detect_interval);
        try std.testing.expectEqual(@as(f64, 9), rt.config.save_interval);
        rt.config.data_preserve_day = value;
        rt.config.detect_interval = value;
        rt.config.save_interval = value;
        try net_testing.saveState(&rt, false);
        const bytes = try tmp.dir.readFileAlloc(std.testing.io, "net_static.json", allocator, .limited(65536));
        defer allocator.free(bytes);
        try netstatic.validatePersistedState(allocator, bytes);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{});
        defer parsed.deinit();
        const saved = parsed.value.object.get("config").?.object;
        try std.testing.expectEqual(@as(f64, 31), jsonNumber(saved.get("data_preserve_day").?));
        try std.testing.expectEqual(@as(f64, 2), jsonNumber(saved.get("detect_interval").?));
        try std.testing.expectEqual(@as(f64, 600), jsonNumber(saved.get("save_interval").?));
    }
}

fn jsonNumber(value: std.json.Value) f64 {
    return switch (value) {
        .integer => |v| @floatFromInt(v),
        .float => |v| v,
        else => std.math.nan(f64),
    };
}
