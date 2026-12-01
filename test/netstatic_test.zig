const std = @import("std");
const compat = @import("compat");
const netstatic = @import("report_netstatic");

test "last reset date returns current timestamp for invalid reset day" {
    const now = try netstatic.utcTimestamp(2026, 5, 2);
    try std.testing.expectEqual(now, netstatic.lastResetDate(0, now));
    try std.testing.expectEqual(now, netstatic.lastResetDate(32, now));
}

test "last reset date uses this month when current day passed reset day" {
    const now = try netstatic.utcTimestamp(2026, 5, 20);
    const expected = try netstatic.utcTimestamp(2026, 5, 8);
    try std.testing.expectEqual(expected, netstatic.lastResetDate(8, now));
}

test "last reset date uses previous month when current day before reset day" {
    const now = try netstatic.utcTimestamp(2026, 5, 2);
    const expected = try netstatic.utcTimestamp(2026, 4, 8);
    try std.testing.expectEqual(expected, netstatic.lastResetDate(8, now));
}

test "last reset date rolls impossible day to next month first day" {
    const now = try netstatic.utcTimestamp(2026, 3, 30);
    const expected = try netstatic.utcTimestamp(2026, 3, 1);
    try std.testing.expectEqual(expected, netstatic.lastResetDate(31, now));
}

test "store json round trips baseline counters" {
    const json = try netstatic.allocStoreJson(std.testing.allocator, .{ .reset = 123, .up = 456, .down = 789 });
    defer std.testing.allocator.free(json);
    const parsed = try netstatic.parseStore(json);
    try std.testing.expectEqual(@as(i64, 123), parsed.reset);
    try std.testing.expectEqual(@as(u64, 456), parsed.up);
    try std.testing.expectEqual(@as(u64, 789), parsed.down);
}

test "invalid persisted traffic data is rejected" {
    const invalid = [_][]const u8{
        "{\"interfaces\":",
        "",
        "[]",
        "{\"interfaces\":{},\"config\":{}}}}",
    };
    for (invalid) |json| {
        try std.testing.expectError(
            error.InvalidNetStaticState,
            netstatic.validatePersistedState(std.testing.allocator, json),
        );
    }
}

test "legacy persisted traffic with one extra closing brace remains readable" {
    const legacy = "{\"interfaces\":{},\"config\":{\"data_preserve_day\":31}}}";
    try netstatic.validatePersistedState(std.testing.allocator, legacy);
}

test "valid persisted traffic remains readable" {
    const valid = "{\"interfaces\":{},\"config\":{\"data_preserve_day\":31}}";
    try netstatic.validatePersistedState(std.testing.allocator, valid);
}

test "UTC timestamps round trip across leap days and year boundaries" {
    const cases = [_]struct { date: netstatic.CivilDate, timestamp: i64 }{
        .{ .date = .{ .year = 2024, .month = 2, .day = 29 }, .timestamp = 1_709_164_800 },
        .{ .date = .{ .year = 2000, .month = 2, .day = 29 }, .timestamp = 951_782_400 },
        .{ .date = .{ .year = 2100, .month = 3, .day = 1 }, .timestamp = 4_107_542_400 },
        .{ .date = .{ .year = 2023, .month = 12, .day = 31 }, .timestamp = 1_703_980_800 },
        .{ .date = .{ .year = 2024, .month = 1, .day = 1 }, .timestamp = 1_704_067_200 },
    };
    for (cases) |case| {
        const date = case.date;
        const timestamp = try netstatic.utcTimestamp(date.year, date.month, date.day);
        try std.testing.expectEqual(case.timestamp, timestamp);
        try std.testing.expectEqual(date, netstatic.civilFromTimestamp(timestamp));
    }
}

test "last reset date handles January and February boundaries" {
    const cases = [_]struct { day: i32, now: i64, expected: i64 }{
        .{ .day = 31, .now = try netstatic.utcTimestamp(2024, 1, 1),
           .expected = try netstatic.utcTimestamp(2023, 12, 31) },
        .{ .day = 29, .now = try netstatic.utcTimestamp(2024, 2, 28),
           .expected = try netstatic.utcTimestamp(2024, 1, 29) },
        .{ .day = 29, .now = try netstatic.utcTimestamp(2024, 2, 29),
           .expected = try netstatic.utcTimestamp(2024, 2, 29) },
        .{ .day = 29, .now = try netstatic.utcTimestamp(2024, 3, 1),
           .expected = try netstatic.utcTimestamp(2024, 2, 29) },
        .{ .day = 29, .now = try netstatic.utcTimestamp(2023, 2, 28),
           .expected = try netstatic.utcTimestamp(2023, 1, 29) },
        .{ .day = 29, .now = try netstatic.utcTimestamp(2023, 3, 1),
           .expected = try netstatic.utcTimestamp(2023, 3, 1) },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.expected, netstatic.lastResetDate(case.day, case.now));
    }
    for ([_]i32{ 2023, 2024 }) |year| {
        const march_first = try netstatic.utcTimestamp(year, 3, 1);
        for ([_]i32{ 30, 31 }) |day| {
            const january_reset = try netstatic.utcTimestamp(year, 1, day);
            try std.testing.expectEqual(january_reset, netstatic.lastResetDate(day, march_first - 1));
            try std.testing.expectEqual(march_first, netstatic.lastResetDate(day, march_first));
        }
    }
}

test "store parser rejects malformed JSON and defaults missing fields" {
    try std.testing.expectError(error.UnexpectedEndOfInput, netstatic.parseStore("{"));
    const cases = [_]struct { json: []const u8, expected: netstatic.Store }{
        .{ .json = "{}", .expected = .{} },
        .{ .json = "{\"up\":9223372036854775807}", .expected = .{ .up = std.math.maxInt(i64) } },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.expected, try netstatic.parseStore(case.json));
    }
}

test "store JSON encodes full-width unsigned counters" {
    const allocator = std.testing.allocator;
    const store: netstatic.Store = .{ .reset = 123, .up = std.math.maxInt(u64), .down = 1 << 63 };
    const json = try netstatic.allocStoreJson(allocator, store);
    defer allocator.free(json);
    const parsed = try std.json.parseFromSlice(netstatic.Store, allocator, json, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(store, parsed.value);
}

test "empty traffic history and disabled monthly resets return zero totals" {
    const allocator = std.testing.allocator;
    const empty: netstatic.Totals = .{ .up = 0, .down = 0 };
    try std.testing.expectEqual(empty, try netstatic.totalTrafficBetween(allocator, 0, 0, "", ""));
    try std.testing.expectEqual(empty, try netstatic.totalTrafficBetween(allocator, 10, 20, "eth0", "lo"));
    for ([_]i32{ 0, 32 }) |day| {
        try std.testing.expectEqual(empty, netstatic.applyMonthlyTotalsFiltered(allocator, day, "", ""));
    }
}

test "compat civil time floors timestamps before the Unix epoch" {
    try std.testing.expectEqual(
        compat.CivilDate{ .year = 1969, .month = 12, .day = 31 },
        compat.civilFromTimestamp(-1),
    );
    try std.testing.expectEqual(
        compat.CivilDate{ .year = 1970, .month = 1, .day = 1 },
        compat.civilFromTimestamp(0),
    );
}

test "compat trims only at the first UTF-16 NUL" {
    try std.testing.expectEqual(@as(usize, 0), compat.utf16BufLen(&.{0}));
    try std.testing.expectEqual(@as(usize, 2), compat.utf16BufLen(&.{ 0xd83d, 0xde00, 0, 'x' }));
    try std.testing.expectEqual(@as(usize, 2), compat.utf16BufLen(&.{ 'a', 'b' }));
}
