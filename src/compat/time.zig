const std = @import("std");

/// Time helpers backed by Zig 0.16 `std.Io`.
pub fn sleep(nanoseconds: u64) void {
    std.Io.sleep(std.Options.debug_io, .fromNanoseconds(@intCast(nanoseconds)), .awake) catch {};
}

pub fn unixTimestamp() i64 {
    return std.Io.Timestamp.now(std.Options.debug_io, .real).toSeconds();
}

pub fn milliTimestamp() i64 {
    return std.Io.Timestamp.now(std.Options.debug_io, .real).toMilliseconds();
}

pub fn nanoTimestamp() i128 {
    return std.Io.Timestamp.now(std.Options.debug_io, .real).toNanoseconds();
}

/// Monotonic milliseconds for elapsed-time measurements.
pub fn monotonicMilliTimestamp() i64 {
    return std.Io.Timestamp.now(std.Options.debug_io, .awake).toMilliseconds();
}

/// Monotonic nanoseconds for sub-millisecond probe measurements.
pub fn monotonicNanoTimestamp() i128 {
    return std.Io.Timestamp.now(std.Options.debug_io, .awake).toNanoseconds();
}

/// Monotonic seconds for elapsed-time measurements.
pub fn monotonicSeconds() i64 {
    return std.Io.Timestamp.now(std.Options.debug_io, .awake).toSeconds();
}

pub const CivilDate = struct {
    year: i32,
    month: i32,
    day: i32,
};

pub fn civilFromTimestamp(timestamp: i64) CivilDate {
    const days = @divFloor(timestamp, std.time.s_per_day);
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe: i32 = @intCast(z - era * 146097);
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    var year: i32 = @intCast(yoe + era * 400);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const day = doy - @divFloor(153 * mp + 2, 5) + 1;
    const month = mp + @as(i32, if (mp < 10) 3 else -9);
    year += if (month <= 2) 1 else 0;
    return .{ .year = year, .month = month, .day = day };
}
