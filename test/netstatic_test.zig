const std = @import("std");
const builtin = @import("builtin");
const compat = @import("compat");
const netstatic = @import("report_netstatic");
const testing = netstatic.Testing;
const gpa = std.testing.allocator;
const io = std.testing.io;
const state_file = "net_static.json";

fn sampleValue(rt: *testing.State, value: u64, timestamp: u64) !void {
    var bytes: [128]u8 = undefined;
    const text = try std.fmt.bufPrint(&bytes, "eth0: {d} 0 0 0 0 0 0 0 {d}\n", .{ value, value });
    var counters = try testing.parseProc(rt.allocator, text);
    defer testing.freeCounters(&counters, rt.allocator);
    try testing.sample(rt, &counters, timestamp);
}

fn checkReboundPersistence(reset: bool) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var rt: testing.State = .{ .allocator = gpa, .state_dir = tmp.dir };
    defer testing.clear(&rt);
    const timestamp = try testTimestamp(2026, 6, 15);
    const start = timestamp - 100;
    try sampleValue(&rt, 1000, start);
    try sampleValue(&rt, 0, start + 1);
    if (reset) {
        for (1..31) |value| {
            try sampleValue(&rt, value, start + value * 2);
            try sampleValue(&rt, value, start + value * 2 + 1);
        }
        try sampleValue(&rt, 1001, timestamp);
    } else {
        try sampleValue(&rt, 1010, start + 2);
        try sampleValue(&rt, 1020, timestamp);
    }
    const expected: u64 = if (reset) 1001 else 10;
    const before = try testing.monthlyTotals(&rt, start, timestamp, "", "");
    try std.testing.expectEqual(netstatic.Totals{ .up = expected, .down = expected }, before);
    try testing.flush(&rt, timestamp);
    try testing.saveState(&rt, false);
    testing.clear(&rt);
    const saved = try tmp.dir.readFileAlloc(io, state_file, gpa, .limited(65536));
    defer gpa.free(saved);
    var reloaded: testing.State = .{ .allocator = gpa };
    defer testing.clear(&reloaded);
    try testing.loadJson(&reloaded, saved);
    const after = try testing.monthlyTotals(&reloaded, start, timestamp + 1, "", "");
    try std.testing.expectEqual(netstatic.Totals{ .up = expected, .down = expected }, after);
}

test "netstatic short rebound saves and reloads only ten new bytes" {
    try checkReboundPersistence(false);
}

test "netstatic thirty active reset samples save and reload 1001 bytes" {
    try checkReboundPersistence(true);
}

test "netstatic baseline map uses bounded FIFO eviction" {
    var rt: testing.State = .{ .allocator = gpa };
    defer testing.clear(&rt);
    var text: [128]u8 = undefined;
    for (0..600) |i| {
        const row = try std.fmt.bufPrint(&text, "eth{d}: 10 0 0 0 0 0 0 0 20\n", .{i});
        var counters = try testing.parseProc(gpa, row);
        defer testing.freeCounters(&counters, gpa);
        try testing.sample(&rt, &counters, 1000);
        try std.testing.expect(rt.last.count() <= compat.net_counter.default_max_tracked_nics);
    }
    try std.testing.expectEqual(@as(usize, 256), rt.last.count());
    try std.testing.expectEqualStrings("eth344", rt.last.keys()[0]);
    try std.testing.expectEqualStrings("eth599", rt.last.keys()[255]);
}

test "netstatic rebound and genuine reset bill only new bytes" {
    var rt: testing.State = .{ .allocator = gpa };
    defer testing.clear(&rt);
    try sampleValue(&rt, 1000, 0);
    try sampleValue(&rt, 0, 1);
    try sampleValue(&rt, 1010, 2);
    try sampleValue(&rt, 1020, 3);
    try std.testing.expectEqual(netstatic.Totals{ .up = 10, .down = 10 }, try testing.monthlyTotals(&rt, 0, 3, "", ""));
    testing.clear(&rt);
    try sampleValue(&rt, 1000, 0);
    try sampleValue(&rt, 0, 1);
    for (1..31) |value| {
        try sampleValue(&rt, value, value * 2);
        try sampleValue(&rt, value, value * 2 + 1);
    }
    try sampleValue(&rt, 1001, 62);
    try std.testing.expectEqual(netstatic.Totals{ .up = 1001, .down = 1001 }, try testing.monthlyTotals(&rt, 0, 62, "", ""));
}

test "compat captures child output without runtime init" {
    const argv: []const []const u8 = if (builtin.os.tag == .windows)
        &.{ "cmd.exe", "/d", "/c", "echo runtime-io-ok" }
    else
        &.{ "/bin/sh", "-c", "printf 'runtime-io-ok\n'" };
    const result = try compat.runOutputIgnoreStderr(gpa, argv, null, 64);
    defer gpa.free(result.stdout);

    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
    try std.testing.expectEqualStrings("runtime-io-ok", std.mem.trimEnd(u8, result.stdout, "\r\n"));
}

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
        .{ .day = 31, .now = try netstatic.utcTimestamp(2024, 1, 1), .expected = try netstatic.utcTimestamp(2023, 12, 31) },
        .{ .day = 29, .now = try netstatic.utcTimestamp(2024, 2, 28), .expected = try netstatic.utcTimestamp(2024, 1, 29) },
        .{ .day = 29, .now = try netstatic.utcTimestamp(2024, 2, 29), .expected = try netstatic.utcTimestamp(2024, 2, 29) },
        .{ .day = 29, .now = try netstatic.utcTimestamp(2024, 3, 1), .expected = try netstatic.utcTimestamp(2024, 2, 29) },
        .{ .day = 29, .now = try netstatic.utcTimestamp(2023, 2, 28), .expected = try netstatic.utcTimestamp(2023, 1, 29) },
        .{ .day = 29, .now = try netstatic.utcTimestamp(2023, 3, 1), .expected = try netstatic.utcTimestamp(2023, 3, 1) },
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

test "monthly totals leave a stopped runtime and its config untouched" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rt = testing.global;
    rt.state_dir = tmp.dir;
    defer rt.state_dir = null;
    defer testing.clear(rt);
    defer testing.join(rt);
    const config: netstatic.NetStaticConfig = .{ .nics = &.{"eth0"}, .host_proc = "/host/proc" };
    try testing.configure(rt, config);

    const empty: netstatic.Totals = .{ .up = 0, .down = 0 };
    try std.testing.expectEqual(empty, netstatic.applyMonthlyTotalsFiltered(gpa, 1, "eth0", ""));
    try std.testing.expect(rt.sampler_thread == null);
    try std.testing.expect(rt.saver_thread == null);
    try std.testing.expectEqualDeep(config, rt.config);
}

const proc_rows =
    "eth0: 10 0 0 0 0 0 0 0 20\n" ++
    "eth0: 30 0 0 0 0 0 0 0 40\n" ++
    "eth1: 50 0 0 0 0 0 0 0 60\n";
const netstat_rows =
    "Name Mtu Network Address Ipkts Ierrs Idrop Ibytes Opkts Oerrs Obytes Coll\n" ++
    "em0 1500 10.0.0.0 10.0.0.1 1 - - 7 1 - 8 -\n" ++
    "em0 1500 <Link#1> 00:01:02:03:04:05 1 0 0 70 1 0 80 0\n" ++
    "em0 1500 10.0.0.0 10.0.0.2 1 - - 9 1 - 10 -\n" ++
    "utun0 1500 <Link#2> 1 0 0 90 1 0 100 0\n";

fn checkProcDuplicates(alloc: std.mem.Allocator) !void {
    var counters = try testing.parseProc(alloc, proc_rows);
    defer testing.freeCounters(&counters, alloc);
    try std.testing.expectEqual(@as(usize, 2), counters.count());
    try std.testing.expectEqual(netstatic.Counters{ .rx = 30, .tx = 40 }, counters.get("eth0").?);
    try std.testing.expectEqual(netstatic.Counters{ .rx = 50, .tx = 60 }, counters.get("eth1").?);
}

fn checkNetstatDuplicates(alloc: std.mem.Allocator) !void {
    var counters = try testing.parseNetstat(alloc, netstat_rows);
    defer testing.freeCounters(&counters, alloc);
    try std.testing.expectEqual(@as(usize, 2), counters.count());
    try std.testing.expectEqual(netstatic.Counters{ .rx = 70, .tx = 80 }, counters.get("em0").?);
    try std.testing.expectEqual(netstatic.Counters{ .rx = 90, .tx = 100 }, counters.get("utun0").?);
}

fn windowsRow(name: []const u8, luid: u64) testing.WindowsRow {
    var row = std.mem.zeroes(testing.WindowsRow);
    for (name, 0..) |char, i| row.Alias[i] = char;
    row.InterfaceLuid = luid;
    row.OperStatus = 1;
    row.InOctets = luid * 10;
    row.OutOctets = luid * 20;
    return row;
}

fn checkWindowsDuplicates(alloc: std.mem.Allocator) !void {
    var down = windowsRow("down", 3);
    down.OperStatus = 2;
    var filter = windowsRow("filter", 4);
    filter.InterfaceAndOperStatusFlags = 1 << 1;
    var loopback = windowsRow("loop", 5);
    loopback.Type = 24;
    var loopback_access = windowsRow("access", 6);
    loopback_access.AccessType = 1;
    var counters = try testing.parseWindows(alloc, &.{
        down,
        filter,
        loopback,
        loopback_access,
        windowsRow("Loopback Alias", 7),
        windowsRow("Ethernet", 1),
        windowsRow("Same LUID", 1),
        windowsRow("Ethernet", 2),
        windowsRow("Other NIC", 8),
    });
    defer testing.freeCounters(&counters, alloc);
    try std.testing.expectEqual(@as(usize, 2), counters.count());
    try std.testing.expectEqual(netstatic.Counters{ .rx = 10, .tx = 20 }, counters.get("Ethernet").?);
    try std.testing.expectEqual(netstatic.Counters{ .rx = 80, .tx = 160 }, counters.get("Other NIC").?);
}

test "duplicate counter keys are leak-free and select the expected rows" {
    try checkProcDuplicates(gpa);
    try checkNetstatDuplicates(gpa);
    try checkWindowsDuplicates(gpa);
}

test "counter readers free all allocations at each injected allocation failure" {
    try std.testing.checkAllAllocationFailures(gpa, checkProcDuplicates, .{});
    try std.testing.checkAllAllocationFailures(gpa, checkNetstatDuplicates, .{});
    try std.testing.checkAllAllocationFailures(gpa, checkWindowsDuplicates, .{});
}

const saved_state =
    "{\"interfaces\":{\"eth0\":[]},\"config\":{\"detect_interval\":3600,\"save_interval\":3600,\"nics\":[]}}";
const keep_saved_intervals: netstatic.NetStaticConfig = .{ .detect_interval = 0, .save_interval = 0 };

test "start and stop join sleeping workers and support restarting" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = state_file, .data = saved_state });
    var rt: testing.State = .{ .allocator = gpa, .state_dir = tmp.dir };
    defer testing.stop(&rt) catch unreachable;

    for (0..2) |_| {
        try testing.start(&rt, keep_saved_intervals);
        const sampler = rt.sampler_thread.?.getHandle();
        const saver = rt.saver_thread.?.getHandle();
        try testing.start(&rt, .{});
        try std.testing.expectEqual(sampler, rt.sampler_thread.?.getHandle());
        try std.testing.expectEqual(saver, rt.saver_thread.?.getHandle());
        try testing.stop(&rt);
        try std.testing.expect(rt.sampler_thread == null);
        try std.testing.expect(rt.saver_thread == null);
    }
    const saved = try tmp.dir.readFileAlloc(io, state_file, gpa, .limited(4096));
    defer gpa.free(saved);
    try netstatic.validatePersistedState(gpa, saved);
    try std.testing.expect(std.mem.indexOf(u8, saved, "\"detect_interval\":3600") != null);
}

test "stop handles final save OOM without holding the lock or replacing prior state" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = state_file, .data = saved_state });
    var failing = std.testing.FailingAllocator.init(gpa, .{});
    var rt: testing.State = .{ .allocator = failing.allocator(), .state_dir = tmp.dir };
    defer testing.stop(&rt) catch unreachable;
    try testing.start(&rt, keep_saved_intervals);

    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, testing.stop(&rt));
    try std.testing.expect(rt.sampler_thread == null);
    try std.testing.expect(rt.saver_thread == null);
    rt.mutex.lock();
    rt.mutex.unlock();
    try testing.stop(&rt);
    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);

    const saved = try tmp.dir.readFileAlloc(io, state_file, gpa, .limited(4096));
    defer gpa.free(saved);
    try std.testing.expectEqualStrings(saved_state, saved);
}

test "stop releases both threads and the mutex when atomic replacement fails" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var rt: testing.State = .{ .allocator = gpa, .state_dir = tmp.dir };
    defer testing.stop(&rt) catch unreachable;
    try testing.configure(&rt, .{ .detect_interval = 3600, .save_interval = 3600 });
    try testing.start(&rt, keep_saved_intervals);
    try tmp.dir.rename(state_file, tmp.dir, "prior.json", io);
    try tmp.dir.createDir(io, state_file, .default_dir);

    if (testing.stop(&rt)) |_| return error.ExpectedSaveFailure else |_| {}
    try std.testing.expect(rt.sampler_thread == null);
    try std.testing.expect(rt.saver_thread == null);
    rt.mutex.lock();
    rt.mutex.unlock();
    const saved = try tmp.dir.readFileAlloc(io, "prior.json", gpa, .limited(4096));
    defer gpa.free(saved);
    try netstatic.validatePersistedState(gpa, saved);
}

test "reconfigure copies NICs and proc root and releases the old allocation" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var failing = std.testing.FailingAllocator.init(gpa, .{});
    var rt: testing.State = .{ .allocator = failing.allocator(), .state_dir = tmp.dir };
    defer testing.stop(&rt) catch unreachable;
    var name = "eth0".*;
    var root = "/host/proc".*;
    var nics = [_][]const u8{&name};
    try testing.configure(&rt, .{ .nics = &nics, .host_proc = &root });
    name[0] = 'x';
    nics[0] = "other";
    root[1] = 'x';
    try std.testing.expectEqualStrings("eth0", rt.config.nics[0]);
    try std.testing.expectEqualStrings("/host/proc", rt.config.host_proc);
    const bytes_before = failing.allocated_bytes - failing.freed_bytes;
    failing.fail_index = failing.alloc_index + 2;
    try std.testing.expectError(error.OutOfMemory, testing.configure(&rt, .{ .nics = &.{ "eth1", "eth2" } }));
    try std.testing.expectEqual(bytes_before, failing.allocated_bytes - failing.freed_bytes);
    try std.testing.expectEqualStrings("eth0", rt.config.nics[0]);
    failing.fail_index = std.math.maxInt(usize);
    try testing.configure(&rt, .{ .nics = &.{ "eth1", "eth2" } });
    try std.testing.expectEqualStrings("eth2", rt.config.nics[1]);
    try std.testing.expectEqualStrings("", rt.config.host_proc);
    try testing.stop(&rt);
    try std.testing.expectEqual(@as(usize, 0), rt.config.nics.len);
    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
}

test "startup preserves both interfaces' history and samples only the configured NIC" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "net", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "net/dev", .data = proc_rows });
    const timestamp: u64 = @intCast(compat.unixTimestamp());
    const eth0 = netstatic.TrafficData{ .timestamp = timestamp, .tx = 11, .rx = 12 };
    const eth1 = netstatic.TrafficData{ .timestamp = timestamp, .tx = 21, .rx = 22 };
    const history = try std.json.Stringify.valueAlloc(gpa, .{
        .interfaces = .{ .eth0 = .{eth0}, .eth1 = .{eth1} },
    }, .{});
    defer gpa.free(history);
    try tmp.dir.writeFile(io, .{ .sub_path = state_file, .data = history });
    var root: [4096]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root);
    var nic = "eth0".*;
    const rt = testing.global;
    rt.state_dir = tmp.dir;
    defer rt.state_dir = null;
    defer testing.clear(rt);
    defer testing.join(rt);
    const detect_interval: f64 = if (builtin.os.tag == .linux) 0.1 else 3600;
    try netstatic.startOrContinueWithConfig(.{
        .host_proc = root[0..root_len],
        .nics = &.{&nic},
        .data_preserve_day = 7,
        .detect_interval = detect_interval,
        .save_interval = 7200,
    });
    root[0] = 0;
    nic[0] = 'x';

    try std.testing.expectEqual(@as(f64, 7), rt.config.data_preserve_day);
    try std.testing.expectEqual(detect_interval, rt.config.detect_interval);
    try std.testing.expectEqual(@as(f64, 7200), rt.config.save_interval);
    try std.testing.expectEqualStrings("eth0", rt.config.nics[0]);
    if (builtin.os.tag == .linux) {
        for (0..500) |_| {
            rt.mutex.lock();
            const sampled = rt.last.count() != 0;
            rt.mutex.unlock();
            if (sampled) break;
            try std.Io.sleep(io, .fromMilliseconds(10), .awake);
        }
    } else {
        try testing.sampleProc(rt);
    }
    testing.join(rt);
    try std.testing.expectEqual(@as(usize, 1), rt.last.count());
    try std.testing.expectEqual(@as(u64, 30), rt.last.get("eth0").?.rx.previous);
    try std.testing.expectEqual(@as(u64, 40), rt.last.get("eth0").?.tx.previous);

    try netstatic.save();
    const saved = try tmp.dir.readFileAlloc(io, state_file, gpa, .limited(4096));
    defer gpa.free(saved);
    var reloaded: testing.State = .{ .allocator = gpa };
    defer testing.clear(&reloaded);
    try testing.loadJson(&reloaded, saved);
    const eth0_samples = reloaded.interfaces.get("eth0") orelse return error.MissingEth0History;
    const eth1_samples = reloaded.interfaces.get("eth1") orelse return error.MissingEth1History;
    try std.testing.expectEqualSlices(netstatic.TrafficData, &.{eth0}, eth0_samples.items);
    try std.testing.expectEqualSlices(netstatic.TrafficData, &.{eth1}, eth1_samples.items);
}

test "startup config copy OOM leaves no workers and can be retried" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg: netstatic.NetStaticConfig = .{
        .nics = &.{ "eth0", "eth1" },
        .host_proc = "/host/proc",
        .detect_interval = 3600,
        .save_interval = 3600,
    };
    for (0..4) |fail_index| {
        var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_index });
        var rt: testing.State = .{ .allocator = failing.allocator(), .state_dir = tmp.dir };
        defer testing.clear(&rt);
        defer testing.join(&rt);

        try std.testing.expectError(error.OutOfMemory, testing.start(&rt, cfg));
        try std.testing.expect(rt.sampler_thread == null);
        try std.testing.expect(rt.saver_thread == null);
        try std.testing.expectEqual(@as(usize, 0), rt.config.nics.len);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);

        failing.fail_index = std.math.maxInt(usize);
        try testing.start(&rt, cfg);
        testing.join(&rt);
        testing.clear(&rt);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "atomic save replaces prior state and round trips JSON larger than the write buffer" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = state_file, .data = saved_state });
    const sample = ",{\"timestamp\":1,\"tx\":20,\"rx\":10}".*;
    const history = "{\"interfaces\":{\"eth\\\"0\":[{\"timestamp\":1,\"tx\":20,\"rx\":10}" ++
        (sample ** 600) ++ "],\"eth1\":[{\"timestamp\":1,\"tx\":7,\"rx\":3}]}}";
    var rt: testing.State = .{ .allocator = gpa, .state_dir = tmp.dir };
    defer testing.clear(&rt);
    try testing.loadJson(&rt, history);
    try testing.configure(&rt, .{
        .nics = &.{ "eth\"0", "eth1" },
        .data_preserve_day = 1_000_000,
        .detect_interval = 3,
        .save_interval = 11,
    });

    const saved = try tmp.dir.readFileAlloc(io, state_file, gpa, .limited(64 * 1024));
    defer gpa.free(saved);
    try std.testing.expect(saved.len > 16 * 1024);
    var reloaded: testing.State = .{ .allocator = gpa };
    defer testing.clear(&reloaded);
    try testing.loadJson(&reloaded, saved);
    try std.testing.expectEqual(@as(usize, 601), reloaded.interfaces.get("eth\"0").?.items.len);
    try std.testing.expectEqual(@as(f64, 3), reloaded.config.detect_interval);
    try std.testing.expectEqual(@as(f64, 11), reloaded.config.save_interval);
    try std.testing.expectEqual(
        netstatic.Totals{ .up = 12_027, .down = 6_013 },
        testing.trafficBetween(&reloaded, 0, 0, "", ""),
    );
}

test "proc sampling borrows unmonitored names and allocates only for new monitored entries" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "net", .default_dir);
    var root: [4096]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root);
    var failing = std.testing.FailingAllocator.init(gpa, .{});
    var rt: testing.State = .{ .allocator = failing.allocator(), .state_dir = tmp.dir };
    defer testing.clear(&rt);
    defer testing.join(&rt);
    try testing.start(&rt, .{
        .host_proc = root[0..root_len],
        .nics = &.{"eth1"},
        .detect_interval = 3600,
        .save_interval = 3600,
    });

    const ignored = "veth0: 15 0 0 0 0 0 0 0 20\nveth1: 30 0 0 0 0 0 0 0 40\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "net/dev", .data = ignored });
    failing.fail_index = failing.alloc_index;
    try testing.sampleProc(&rt);
    try std.testing.expectEqual(@as(usize, 0), rt.last.count());

    const baseline = ignored ++ "eth1: 50 0 0 0 0 0 0 0 60\n";
    const large = ("header\n".* ** 2500) ++ baseline.*;
    try tmp.dir.writeFile(io, .{ .sub_path = "net/dev", .data = &large });
    failing.fail_index = std.math.maxInt(usize);
    try testing.sampleProc(&rt);
    try std.testing.expectEqual(@as(usize, 1), rt.last.count());

    const next = ignored ++ "eth1: 70 0 0 0 0 0 0 0 90\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "net/dev", .data = next });
    try testing.sampleProc(&rt);
    failing.fail_index = failing.alloc_index;
    try testing.sampleProc(&rt);
    try std.testing.expectEqual(@as(u64, 70), rt.last.get("eth1").?.rx.previous);
    try std.testing.expectEqual(@as(u64, 90), rt.last.get("eth1").?.tx.previous);
    try std.testing.expectEqual(@as(usize, 1), rt.cache.count());
    try std.testing.expectEqual(
        netstatic.Totals{ .up = 30, .down = 20 },
        testing.trafficBetween(&rt, 0, 0, "", ""),
    );
}

fn testTimestamp(year: i32, month: i32, day: i32) !u64 {
    return @intCast(try netstatic.utcTimestamp(year, month, day));
}

fn checkMonthlyAt(rt: *testing.State, reset_day: i32, now: u64, include: []const u8, exclude: []const u8) !netstatic.Totals {
    const start: u64 = @intCast(netstatic.lastResetDate(reset_day, @intCast(now)));
    const cached = try testing.monthlyTotals(rt, start, now, include, exclude);
    try std.testing.expectEqual(testing.trafficBetween(rt, start, now, include, exclude), cached);
    return cached;
}

test "monthly totals match history across resets, leap days and clock corrections" {
    var rt: testing.State = .{ .allocator = gpa };
    defer testing.clear(&rt);
    const dec31 = try testTimestamp(2023, 12, 31);
    const jan1 = try testTimestamp(2024, 1, 1);
    const feb28 = try testTimestamp(2024, 2, 28);
    const feb29 = try testTimestamp(2024, 2, 29);
    const mar1 = try testTimestamp(2024, 3, 1);
    const history = try std.fmt.allocPrint(
        gpa,
        "{{\"interfaces\":{{\"eth0\":[{{\"timestamp\":{d},\"tx\":7,\"rx\":3}},{{\"timestamp\":{d},\"tx\":8,\"rx\":4}},{{\"timestamp\":{d},\"tx\":10,\"rx\":5}},{{\"timestamp\":{d},\"tx\":20,\"rx\":9}},{{\"timestamp\":{d},\"tx\":30,\"rx\":13}}],\"eth1\":[{{\"timestamp\":{d},\"tx\":40,\"rx\":15}}],\"lo\":[{{\"timestamp\":{d},\"tx\":50,\"rx\":17}}]}}}}",
        .{ dec31, jan1, feb28, feb29, mar1, feb29, feb29 },
    );
    defer gpa.free(history);
    try testing.loadJson(&rt, history);
    try std.testing.expectEqual(@as(u64, 7), (try checkMonthlyAt(&rt, 1, dec31, "", "")).up);
    try std.testing.expectEqual(@as(u64, 8), (try checkMonthlyAt(&rt, 1, jan1, "", "")).up);
    try std.testing.expectEqual(@as(u64, 10), (try checkMonthlyAt(&rt, 29, feb28, "", "")).up);
    try std.testing.expectEqual(@as(u64, 60), (try checkMonthlyAt(&rt, 29, feb29, "", "")).up);
    try std.testing.expectEqual(@as(u64, 90), (try checkMonthlyAt(&rt, 29, mar1, "", "")).up);
    try std.testing.expectEqual(@as(u64, 60), (try checkMonthlyAt(&rt, 29, feb29, "", "")).up);
    try std.testing.expectEqual(@as(u64, 20), (try checkMonthlyAt(&rt, 29, feb29, "eth0", "eth0")).up);
    try std.testing.expectEqual(@as(u64, 40), (try checkMonthlyAt(&rt, 29, feb29, "", "eth0")).up);
    try std.testing.expectEqual(@as(u64, 30), (try checkMonthlyAt(&rt, 31, mar1, "", "")).up);
}

test "monthly totals track running deltas, flush timestamps and TTL removal" {
    var rt: testing.State = .{ .allocator = gpa, .config = .{ .data_preserve_day = 1 } };
    defer testing.clear(&rt);
    const feb29 = try testTimestamp(2024, 2, 29);
    const mar1 = try testTimestamp(2024, 3, 1);
    var baseline = try testing.parseProc(gpa, "eth0: 10 0 0 0 0 0 0 0 20\n");
    defer testing.freeCounters(&baseline, gpa);
    var next = try testing.parseProc(gpa, "eth0: 60 0 0 0 0 0 0 0 90\n");
    defer testing.freeCounters(&next, gpa);
    try testing.sample(&rt, &baseline, feb29);
    _ = try checkMonthlyAt(&rt, 1, feb29, "eth*", "");
    try testing.sample(&rt, &next, mar1 - 1);
    try std.testing.expectEqual(netstatic.Totals{ .up = 70, .down = 50 }, (try checkMonthlyAt(&rt, 1, mar1 - 1, "eth*", "")));
    try std.testing.expectEqual(@as(u64, 0), (try checkMonthlyAt(&rt, 1, mar1, "eth*", "")).up);
    try testing.flush(&rt, mar1);
    try std.testing.expectEqual(@as(u64, 70), (try checkMonthlyAt(&rt, 1, mar1, "eth*", "")).up);
    const later = mar1 + std.time.s_per_day + 1;
    testing.purge(&rt, later);
    try std.testing.expectEqual(@as(u64, 0), (try checkMonthlyAt(&rt, 1, later, "eth*", "")).up);
}

test "custom host_proc reads net/dev under the configured root including heap-sized files" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "net", .default_dir);
    var path_buffer: [4096]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buffer);
    const host_proc = path_buffer[0..root_len];
    var rt: testing.State = .{ .allocator = gpa, .state_dir = tmp.dir };
    defer testing.stop(&rt) catch unreachable;
    try testing.configure(&rt, .{ .host_proc = host_proc });

    const large = ("header\n".* ** 2500) ++ proc_rows.*;
    for ([_][]const u8{ proc_rows, &large }) |contents| {
        try tmp.dir.writeFile(io, .{ .sub_path = "net/dev", .data = contents });
        const nics = try netstatic.listProcNics(gpa, rt.config.host_proc, "eth1", "");
        defer {
            for (nics) |nic| gpa.free(nic);
            gpa.free(nics);
        }
        try std.testing.expectEqual(@as(usize, 1), nics.len);
        try std.testing.expectEqualStrings("eth1", nics[0]);

        var counters = try testing.readProc(gpa, rt.config.host_proc);
        defer testing.freeCounters(&counters, gpa);
        try std.testing.expectEqual(@as(usize, 2), counters.count());
        try std.testing.expectEqual(netstatic.Counters{ .rx = 50, .tx = 60 }, counters.get("eth1").?);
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
