//! Safe interval conversions for periodic reports.
const std = @import("std");

/// Uses the default cadence when basic information reporting has no positive interval.
pub fn basicInfoIntervalMinutes(minutes: i32) u64 {
    return if (minutes <= 0) 5 else @intCast(minutes);
}

/// Interval helpers for pacing periodic reports.
pub fn reportIntervalMs(interval: f64) u64 {
    if (std.math.isNan(interval) or std.math.isInf(interval) or interval <= 0) return 1000;
    const ms = interval * std.time.ms_per_s;
    // The first f64 millisecond value outside the u64 range is exactly 2^64.
    if (ms >= 0x1p64) return 1000;
    return @max(@as(u64, @intFromFloat(ms)), std.time.ms_per_s);
}

pub fn remainingSleepMs(start_ms: i64, interval_ms: u64, now_ms: i64) u64 {
    const elapsed_ms: u64 = @intCast(@max(now_ms - start_ms, 0));
    return if (elapsed_ms >= interval_ms) 0 else interval_ms - elapsed_ms;
}
