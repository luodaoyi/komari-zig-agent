//! Deterministic netstatic sampling, lifecycle, rollback, and persistence regressions.
const std = @import("std");
const netstatic = @import("report_netstatic");
const testing = netstatic.Testing;
const gpa = std.testing.allocator;
const io = std.testing.io;
const state_file = "net_static.json";
var clock = std.atomic.Value(u64).init(0);

fn now() u64 {
    return clock.load(.acquire);
}

fn writeCounters(dir: std.Io.Dir, path: []const u8, nic: []const u8, rx: u64, tx: u64) !void {
    var buf: [160]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "{s}: {d} 0 0 0 0 0 0 0 {d}\n", .{ nic, rx, tx });
    try dir.writeFile(io, .{ .sub_path = path, .data = text });
}

fn readState(dir: std.Io.Dir) ![]u8 {
    return dir.readFileAlloc(io, state_file, gpa, .limited(65536));
}

fn totals(rt: *testing.State, start: u64, end: u64) !netstatic.Totals {
    rt.mutex.lock();
    defer rt.mutex.unlock();
    const monthly = try testing.monthlyTotals(rt, start, end, "", "");
    try std.testing.expectEqual(testing.trafficBetween(rt, start, end, "", ""), monthly);
    return monthly;
}

const zero: netstatic.Totals = .{ .up = 0, .down = 0 };

const ReadBarrier = struct {
    reached: std.Io.Event = .unset,
    released: std.Io.Event = .unset,

    fn pause(ctx: *anyopaque) void {
        const self: *ReadBarrier = @ptrCast(@alignCast(ctx));
        self.reached.set(io);
        self.released.waitUncancelable(io);
    }
};

const Sampler = struct {
    rt: *testing.State,
    failure: ?anyerror = null,

    fn run(self: *Sampler) void {
        defer {
            const barrier: *ReadBarrier = @ptrCast(@alignCast(self.rt.sample_read_ctx.?));
            barrier.reached.set(io);
        }
        testing.sampleProc(self.rt) catch |err| {
            self.failure = err;
        };
    }
};

test "paused proc sample discards old root and NIC generation after configure" {
    try checkRootRace("eth1");
}

test "root generation rejects stale counters even when NIC filtering still allows the name" {
    try checkRootRace("eth0");
}

fn checkRootRace(next_nic: []const u8) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proc_a/net");
    try tmp.dir.createDirPath(io, "proc_b/net");
    var root_buf: [4096]u8 = undefined;
    const len = try tmp.dir.realPath(io, &root_buf);
    const a = try std.fs.path.join(gpa, &.{ root_buf[0..len], "proc_a" });
    defer gpa.free(a);
    const b = try std.fs.path.join(gpa, &.{ root_buf[0..len], "proc_b" });
    defer gpa.free(b);
    clock.store(1_769_904_000, .release);
    var rt: testing.State = .{ .allocator = gpa, .state_dir = tmp.dir, .now_override = now };
    defer testing.clear(&rt);
    try testing.configure(&rt, .{ .host_proc = a, .nics = &.{"eth0"} });
    try writeCounters(tmp.dir, "proc_a/net/dev", "eth0", 10, 20);
    try testing.sampleProc(&rt);
    try writeCounters(tmp.dir, "proc_a/net/dev", "eth0", 110, 220);
    try writeCounters(tmp.dir, "proc_b/net/dev", next_nic, 500, 600);
    var barrier: ReadBarrier = .{};
    rt.sample_read_hook = ReadBarrier.pause;
    rt.sample_read_ctx = &barrier;
    var sampler: Sampler = .{ .rt = &rt };
    const thread = try std.Thread.spawn(.{}, Sampler.run, .{&sampler});
    var joined = false;
    defer if (!joined) {
        barrier.released.set(io);
        thread.join();
    };
    barrier.reached.waitUncancelable(io);
    try testing.configure(&rt, .{ .host_proc = b, .nics = &.{next_nic} });
    barrier.released.set(io);
    thread.join();
    joined = true;
    if (sampler.failure) |err| return err;
    rt.sample_read_hook = null;
    rt.sample_read_ctx = null;
    try std.testing.expectEqual(zero, try totals(&rt, 0, now()));
    try std.testing.expect(!rt.last.contains("eth0"));
    try testing.sampleProc(&rt);
    try std.testing.expect(rt.last.contains(next_nic));
    try std.testing.expectEqual(zero, try totals(&rt, 0, now()));
    try writeCounters(tmp.dir, "proc_b/net/dev", next_nic, 515, 625);
    try testing.sampleProc(&rt);
    try std.testing.expectEqual(netstatic.Totals{ .up = 25, .down = 15 }, try totals(&rt, 0, now()));
}

test "saving after midnight before sampling keeps January traffic outside February" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var rt: testing.State = .{ .allocator = gpa, .state_dir = tmp.dir, .now_override = now };
    defer testing.clear(&rt);
    const feb: u64 = @intCast(try netstatic.utcTimestamp(2026, 2, 1));
    var baseline = try testing.parseProc(gpa, "eth0: 100 0 0 0 0 0 0 0 200\n");
    defer testing.freeCounters(&baseline, gpa);
    var increment = try testing.parseProc(gpa, "eth0: 110 0 0 0 0 0 0 0 210\n");
    defer testing.freeCounters(&increment, gpa);
    try testing.sample(&rt, &baseline, feb - 11);
    try testing.sample(&rt, &increment, feb - 10);
    clock.store(feb + 10, .release);
    try testing.saveState(&rt, true);
    try std.testing.expectEqual(zero, try totals(&rt, feb, now()));
    try std.testing.expectEqual(netstatic.Totals{ .up = 10, .down = 10 }, try totals(&rt, feb - 100, feb - 1));
    const saved = try readState(tmp.dir);
    defer gpa.free(saved);
    var fresh: testing.State = .{ .allocator = gpa };
    defer testing.clear(&fresh);
    try testing.loadJson(&fresh, saved);
    try std.testing.expectEqual(zero, try totals(&fresh, feb, now()));
}

test "configure allocation failures preserve owned configuration history baseline and file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "net", .default_dir);
    var root: [4096]u8 = undefined;
    const len = try tmp.dir.realPath(io, &root);
    clock.store(1_769_904_000, .release);
    // Walk allocation failures through owned copies and the staged save, up to success.
    var reached_success = false;
    var staged_save_failed = false;
    for (0..64) |offset| {
        var failing = std.testing.FailingAllocator.init(gpa, .{});
        var rt: testing.State = .{ .allocator = failing.allocator(), .state_dir = tmp.dir, .now_override = now };
        defer testing.clear(&rt);
        try testing.configure(&rt, .{ .host_proc = root[0..len], .nics = &.{"eth0"}, .detect_interval = 3, .save_interval = 11 });
        try writeCounters(tmp.dir, "net/dev", "eth0", 10, 20);
        try testing.sampleProc(&rt);
        try writeCounters(tmp.dir, "net/dev", "eth0", 15, 27);
        try testing.sampleProc(&rt);
        try testing.saveState(&rt, true);
        const before = try readState(tmp.dir);
        defer gpa.free(before);
        const generation = rt.config_generation;
        const baseline = rt.last.get("eth0").?;
        const sample = rt.interfaces.get("eth0").?.items[0];
        const live_bytes = failing.allocated_bytes - failing.freed_bytes;
        failing.fail_index = failing.alloc_index + offset;
        const result = testing.configure(&rt, .{
            .host_proc = "replacement/proc",
            .nics = &.{ "eth1", "eth2" },
            .detect_interval = 9,
            .save_interval = 19,
        });
        failing.fail_index = std.math.maxInt(usize);
        if (result) |_| {
            reached_success = true;
            break;
        } else |err| {
            try std.testing.expect(err == error.OutOfMemory);
            if (offset >= 4) staged_save_failed = true;
        }
        try std.testing.expectEqual(live_bytes, failing.allocated_bytes - failing.freed_bytes);
        try std.testing.expectEqual(generation, rt.config_generation);
        try std.testing.expectEqualStrings(root[0..len], rt.config.host_proc);
        try std.testing.expectEqualStrings("eth0", rt.config.nics[0]);
        try std.testing.expectEqual(@as(usize, 1), rt.config.nics.len);
        try std.testing.expectEqual(@as(f64, 3), rt.config.detect_interval);
        try std.testing.expectEqual(@as(f64, 11), rt.config.save_interval);
        try std.testing.expectEqual(@as(f64, 31), rt.config.data_preserve_day);
        try std.testing.expectEqualDeep(baseline, rt.last.get("eth0").?);
        try std.testing.expectEqual(sample, rt.interfaces.get("eth0").?.items[0]);
        try std.testing.expectEqual(netstatic.Totals{ .up = 7, .down = 5 }, try totals(&rt, 0, now()));
        const after = try readState(tmp.dir);
        defer gpa.free(after);
        try std.testing.expectEqualStrings(before, after);
        try writeCounters(tmp.dir, "net/dev", "eth0", 18, 31);
        try testing.sampleProc(&rt);
        try std.testing.expectEqual(netstatic.Totals{ .up = 11, .down = 8 }, try totals(&rt, 0, now()));
    }
    try std.testing.expect(reached_success);
    try std.testing.expect(staged_save_failed);
}

const StartBarrier = struct {
    arrived: std.atomic.Value(u32) = .init(0),
    ready: std.Io.Event = .unset,
    go: std.Io.Event = .unset,

    fn enter(self: *StartBarrier) void {
        if (self.arrived.fetchAdd(1, .acq_rel) == 2) self.ready.set(io);
        self.go.waitUncancelable(io);
    }
};

const Worker = struct {
    rt: *testing.State,
    barrier: *StartBarrier,
    action: enum { query, save, stop },
    failure: ?anyerror = null,
    stop_ns: i96 = 0,

    fn run(self: *Worker) void {
        self.barrier.enter();
        self.perform() catch |err| {
            self.failure = err;
        };
    }

    fn perform(self: *Worker) !void {
        switch (self.action) {
            .query => {
                const start: u64 = @intCast(netstatic.lastResetDate(1, @intCast(now())));
                for (0..32) |_| {
                    try std.testing.expectEqual(netstatic.Totals{ .up = 20, .down = 20 }, try totals(self.rt, start, now()));
                }
            },
            .save => try testing.saveState(self.rt, true),
            .stop => {
                const begin = std.Io.Clock.awake.now(io);
                try testing.stop(self.rt);
                self.stop_ns = std.Io.Clock.awake.now(io).nanoseconds - begin.nanoseconds;
            },
        }
    }
};

test "month rollover concurrent queries save and stop persist only February deltas on restart" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "net", .default_dir);
    var root: [4096]u8 = undefined;
    const len = try tmp.dir.realPath(io, &root);
    const cfg: netstatic.NetStaticConfig = .{
        .host_proc = root[0..len],
        .nics = &.{"eth0"},
        .detect_interval = 3600,
        .save_interval = 3600,
    };
    const feb: u64 = @intCast(try netstatic.utcTimestamp(2026, 2, 1));
    clock.store(feb - 11, .release);
    var rt: testing.State = .{ .allocator = gpa, .state_dir = tmp.dir, .now_override = now };
    defer testing.stop(&rt) catch unreachable;
    try testing.start(&rt, cfg);
    try writeCounters(tmp.dir, "net/dev", "eth0", 100, 200);
    try testing.sampleProc(&rt);
    clock.store(feb - 10, .release);
    try writeCounters(tmp.dir, "net/dev", "eth0", 110, 210);
    try testing.sampleProc(&rt);
    try std.testing.expectEqual(netstatic.Totals{ .up = 10, .down = 10 }, try totals(&rt, feb - 100, now()));
    clock.store(feb + 10, .release);
    try writeCounters(tmp.dir, "net/dev", "eth0", 130, 230);
    try testing.sampleProc(&rt);
    try std.testing.expectEqual(netstatic.Totals{ .up = 20, .down = 20 }, try totals(&rt, feb, now()));

    // Hold lifecycle ownership until readers and save finish. stop enters concurrently
    // but cannot clear their history; query hooks always take the data mutex.
    rt.lifecycle_mutex.lock();
    var lifecycle_locked = true;
    defer if (lifecycle_locked) rt.lifecycle_mutex.unlock();
    var barrier: StartBarrier = .{};
    var workers = [_]Worker{
        .{ .rt = &rt, .barrier = &barrier, .action = .query },
        .{ .rt = &rt, .barrier = &barrier, .action = .save },
        .{ .rt = &rt, .barrier = &barrier, .action = .stop },
    };
    var threads: [3]std.Thread = undefined;
    var spawned: usize = 0;
    var joined: usize = 0;
    defer {
        barrier.go.set(io);
        if (lifecycle_locked) {
            rt.lifecycle_mutex.unlock();
            lifecycle_locked = false;
        }
        for (threads[joined..spawned]) |thread| thread.join();
    }
    for (&workers, &threads) |*worker, *thread| {
        thread.* = try std.Thread.spawn(.{}, Worker.run, .{worker});
        spawned += 1;
    }
    barrier.ready.waitUncancelable(io);
    barrier.go.set(io);
    threads[0].join();
    joined = 1;
    threads[1].join();
    joined = 2;
    rt.lifecycle_mutex.unlock();
    lifecycle_locked = false;
    threads[2].join();
    joined = 3;
    for (workers) |worker| if (worker.failure) |err| return err;
    try std.testing.expect(workers[2].stop_ns < std.time.ns_per_s);
    try std.testing.expect(rt.sampler_thread == null and rt.saver_thread == null);
    const saved = try readState(tmp.dir);
    defer gpa.free(saved);
    try netstatic.validatePersistedState(gpa, saved);
    var fresh: testing.State = .{ .allocator = gpa, .state_dir = tmp.dir, .now_override = now };
    defer testing.stop(&fresh) catch unreachable;
    try testing.start(&fresh, cfg);
    try std.testing.expectEqual(netstatic.Totals{ .up = 20, .down = 20 }, try totals(&fresh, feb, now()));
    try testing.sampleProc(&fresh);
    try std.testing.expectEqual(netstatic.Totals{ .up = 20, .down = 20 }, try totals(&fresh, feb, now()));
    clock.store(feb + 11, .release);
    try writeCounters(tmp.dir, "net/dev", "eth0", 135, 235);
    try testing.sampleProc(&fresh);
    try std.testing.expectEqual(netstatic.Totals{ .up = 25, .down = 25 }, try totals(&fresh, feb, now()));
    try testing.stop(&fresh);
    try std.testing.expect(fresh.sampler_thread == null and fresh.saver_thread == null);
}

test "corrupt persisted counters reject startup without orphan threads or file replacement" {
    const invalid = [_][]const u8{
        "{\"interfaces\":{\"eth0\":[{\"timestamp\":1,\"tx\":-1,\"rx\":2}]}}",
        "{\"interfaces\":{\"eth0\":[{\"timestamp\":1,\"tx\":1e30,\"rx\":2}]}}",
        "{\"interfaces\":{\"eth0\":[{\"timestamp\":-1,\"tx\":1,\"rx\":2}]}}",
        "{\"interfaces\":{\"eth0\":[{\"timestamp\":1,\"tx\":1,\"rx\":0.5}]}}",
        "{\"interfaces\":{\"eth0\":[{\"timestamp\":1,\"tx\":\"bad\",\"rx\":2}]}}",
        "{\"interfaces\":{},\"config\":{\"detect_interval\":NaN}}",
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for (invalid) |bytes| {
        try std.testing.expectError(error.InvalidNetStaticState, netstatic.validatePersistedState(gpa, bytes));
        var parsed: testing.State = .{ .allocator = gpa };
        defer testing.clear(&parsed);
        try std.testing.expectError(error.InvalidNetStaticState, testing.loadJson(&parsed, bytes));
        try tmp.dir.writeFile(io, .{ .sub_path = state_file, .data = bytes });
        var rt: testing.State = .{ .allocator = gpa, .state_dir = tmp.dir };
        defer testing.stop(&rt) catch unreachable;
        try std.testing.expectError(error.InvalidNetStaticState, testing.start(&rt, .{}));
        try std.testing.expect(rt.sampler_thread == null and rt.saver_thread == null);
        try std.testing.expectEqual(@as(usize, 0), rt.interfaces.count());
        try testing.stop(&rt);
        const after = try readState(tmp.dir);
        defer gpa.free(after);
        try std.testing.expectEqualStrings(bytes, after);
    }
    try std.testing.expectError(error.InvalidNetStaticState, netstatic.parseStore("{\"up\":-1}"));
}

test "negative and overflow config JSON retains valid runtime defaults and persists finite values" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "-5", "1e20", "1e300" }) |value| {
        const bytes = try std.fmt.allocPrint(
            gpa,
            "{{\"interfaces\":{{}},\"config\":{{\"data_preserve_day\":{s},\"detect_interval\":{s},\"save_interval\":{s}}}}}",
            .{ value, value, value },
        );
        defer gpa.free(bytes);
        var rt: testing.State = .{ .allocator = gpa, .state_dir = tmp.dir };
        defer testing.clear(&rt);
        try testing.loadJson(&rt, bytes);
        try std.testing.expectEqual(@as(f64, 31), rt.config.data_preserve_day);
        try std.testing.expectEqual(@as(f64, 2), rt.config.detect_interval);
        try std.testing.expectEqual(@as(f64, 600), rt.config.save_interval);
        try testing.saveState(&rt, false);
        const saved = try readState(tmp.dir);
        defer gpa.free(saved);
        const json = try std.json.parseFromSlice(std.json.Value, gpa, saved, .{});
        defer json.deinit();
        try netstatic.validatePersistedState(gpa, saved);
    }
}
