const std = @import("std");
const timing = @import("protocol_report_timing");
const compat = @import("compat");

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
        std.math.nan(f64),
        std.math.inf(f64),
        -std.math.inf(f64),
        limit_seconds,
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
