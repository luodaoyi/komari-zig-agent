const std = @import("std");
const ping = @import("ping.zig");
const compat = @import("compat");
const debug = @import("debug");
const http = @import("http.zig");
const http_url = @import("http/url.zig");
const ping_burst = @import("ping_burst.zig");

const worker_stack_size = @import("../thread_stacks.zig").http_worker_stack_size;

/// SmokePing-style 20-ping burst prober & reporter for komari-plugin-smokeping.
pub const Target = struct {
    id: []const u8,
    host: []const u8,
    probe_type: []const u8 = "icmp",
    port: u16 = 0,
    step_sec: i64 = 60,
    pings: u32 = 20,
    ping_interval_ms: u64 = 100,
    timeout_ms: u64 = 2000,
};

const TargetsResponse = struct {
    ok: bool = false,
    targets: []Target = &.{},
};

pub fn alignedBucketTs(now_sec: i64, step_sec_raw: i64) i64 {
    const step_sec: i64 = if (step_sec_raw <= 0) 60 else @min(3600, @max(10, step_sec_raw));
    return @divFloor(now_sec, step_sec) * step_sec;
}

const Entry = struct {
    target: Target,
    last_bucket: ?i64 = null,
};

/// One arena owns all strings and the ID index for a single successful sync.
pub const Schedule = struct {
    arena: std.heap.ArenaAllocator,
    entries: std.StringArrayHashMapUnmanaged(Entry) = .empty,
    cursor: usize = 0,

    pub fn deinit(self: *Schedule) void {
        self.arena.deinit();
    }

    pub fn parse(allocator: std.mem.Allocator, body: []const u8) !Schedule {
        var self = Schedule{ .arena = .init(allocator) };
        errdefer self.deinit();
        const mem = self.arena.allocator();
        const parsed = try std.json.parseFromSliceLeaky(TargetsResponse, mem, body, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        });
        if (!parsed.ok) return error.SmokePingNotOk;
        try self.entries.ensureTotalCapacity(mem, parsed.targets.len);
        for (parsed.targets) |t| {
            if (t.id.len == 0 or t.host.len == 0) continue;
            var target = t;
            if (target.probe_type.len == 0) target.probe_type = "icmp";
            if (ping.normalizePingType(target.probe_type) == null) {
                debug.log("smokeping invalid probe type for {s}", .{t.id});
                continue;
            }
            if (t.pings == 0) target.pings = 20;
            if (t.ping_interval_ms == 0) target.ping_interval_ms = 100;
            if (t.timeout_ms == 0) target.timeout_ms = 2000;
            self.entries.putAssumeCapacity(t.id, .{ .target = target });
        }
        return self;
    }

    /// Carry over only live IDs, preserving round-robin order under overload.
    pub fn inherit(self: *Schedule, old: *const Schedule) void {
        for (self.entries.values()) |*entry| {
            if (old.entries.get(entry.target.id)) |prev| entry.last_bucket = prev.last_bucket;
        }
        if (self.entries.count() != 0) self.cursor = old.cursor % self.entries.count();
    }

    pub fn nextDue(self: *Schedule, now: i64, slots: []const Slot) ?*Entry {
        for (0..self.entries.count()) |_| {
            const entry = &self.entries.values()[self.cursor];
            self.cursor = (self.cursor + 1) % self.entries.count();
            const bucket = alignedBucketTs(now, entry.target.step_sec);
            if (entry.last_bucket) |prev| if (bucket <= prev) continue;
            for (slots) |*slot| {
                if (slot.target) |busy| if (std.mem.eql(u8, busy.id, entry.target.id)) break;
            } else return entry;
        }
        return null;
    }
};

pub fn allocIngestJson(
    allocator: std.mem.Allocator,
    target_id: []const u8,
    ts: i64,
    burst: ping_burst.BurstResult,
) ![]u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    const w = &out.writer;
    try w.print(
        "{{\"target_id\":{f},\"ts\":{d},\"pings\":{d},\"loss\":{d},\"rtts\":[",
        .{ std.json.fmt(target_id, .{}), ts, burst.pings, burst.loss },
    );
    for (burst.rtts, 0..) |rtt, i| {
        if (i != 0) try w.writeByte(',');
        try w.print("{d:.2}", .{rtt});
    }
    try w.writeAll("]}");
    return out.toOwnedSlice();
}

pub fn startBackground(allocator: std.mem.Allocator, cfg: anytype) void {
    if (cfg.disable_smokeping or cfg.endpoint.len == 0 or cfg.token.len == 0) return;
    const thread = std.Thread.spawn(
        .{ .stack_size = worker_stack_size },
        runLoop,
        .{ allocator, cfg },
    ) catch return;
    thread.detach();
}

pub fn runCliDiagnostic(allocator: std.mem.Allocator, args: []const []const u8) !bool {
    if (args.len < 4 or !std.mem.eql(u8, args[1], "smokeping-test")) return false;
    const proto = args[2];
    const host = args[3];
    const pings_count: u32 = if (args.len >= 5) std.fmt.parseInt(u32, args[4], 10) catch 20 else 20;
    const custom_dns = if (args.len >= 6) args[5] else "";
    const burst = try ping_burst.measureBurstMs(allocator, proto, host, 0, pings_count, 100, 2000, custom_dns, null);
    defer burst.deinit(allocator);
    const json = try allocIngestJson(allocator, "cli-test", alignedBucketTs(compat.unixTimestamp(), 60), burst);
    defer allocator.free(json);
    var stdout_buf: [4096]u8 = undefined;
    var stdout = compat.fileWriter(std.Io.File.stdout(), &stdout_buf);
    defer stdout.flush() catch {};
    try stdout.print("{s}\n", .{json});
    return true;
}

/// Workers borrow no memory from the replaceable schedule. Only the coordinator
/// modifies the slot or frees its strings, after joining the worker.
pub const Slot = struct {
    strings: std.heap.ArenaAllocator = undefined,
    target: ?Target = null,
    thread: ?std.Thread = null,
    cancelled: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),

    fn start(self: *Slot, allocator: std.mem.Allocator, cfg: anytype, entry: *Entry, now: i64) !void {
        self.strings = .init(allocator);
        errdefer self.strings.deinit();
        const mem = self.strings.allocator();
        var target = entry.target;
        target.id = try mem.dupe(u8, target.id);
        target.host = try mem.dupe(u8, target.host);
        target.probe_type = try mem.dupe(u8, target.probe_type);
        const bucket = alignedBucketTs(now, target.step_sec);
        self.thread = try std.Thread.spawn(.{ .stack_size = worker_stack_size }, probe, .{ self, allocator, cfg, target, bucket });
        self.target = target;
        entry.last_bucket = bucket;
    }

    fn join(self: *Slot) void {
        const thread = self.thread orelse return;
        thread.join();
        self.strings.deinit();
        self.* = .{};
    }

    pub fn reconcile(self: *Slot, schedule: *const Schedule) void {
        const target = self.target orelse return;
        if (schedule.entries.get(target.id)) |entry| {
            const fresh = entry.target;
            if (std.mem.eql(u8, target.host, fresh.host) and target.port == fresh.port and
                std.mem.eql(u8, target.probe_type, fresh.probe_type)) return;
        }
        self.cancelled.store(true, .release);
    }

    fn probe(self: *Slot, allocator: std.mem.Allocator, cfg: anytype, t: Target, bucket: i64) void {
        defer self.done.store(true, .release);
        const burst = ping_burst.measureBurstMs(
            allocator,
            t.probe_type,
            t.host,
            t.port,
            t.pings,
            t.ping_interval_ms,
            t.timeout_ms,
            cfg.custom_dns,
            &self.cancelled,
        ) catch |err| {
            if (err != error.ShutdownRequested) debug.log("smokeping probe failed for {s}: {s}", .{ t.id, @errorName(err) });
            return;
        };
        defer burst.deinit(allocator);
        if (self.cancelled.load(.acquire) or compat.isShutdownRequested()) return;
        postBurstResult(allocator, cfg, t.id, bucket, burst) catch |err| {
            debug.log("smokeping ingest failed for {s}: {s}", .{ t.id, @errorName(err) });
        };
    }
};

fn runLoop(allocator: std.mem.Allocator, cfg: anytype) void {
    var schedule = Schedule{ .arena = .init(allocator) };
    defer schedule.deinit();
    var slots = [_]Slot{ .{}, .{} };
    defer for (&slots) |*slot| slot.join();
    var next_sync: i64 = 0;
    while (!compat.isShutdownRequested()) {
        for (&slots) |*slot| {
            if (slot.done.load(.acquire)) slot.join();
        }
        if (compat.monotonicSeconds() >= next_sync) {
            if (fetchTargets(allocator, cfg)) |fresh| {
                var updated = fresh;
                updated.inherit(&schedule);
                schedule.deinit();
                schedule = updated;
                next_sync = compat.monotonicSeconds() + 60;
            } else |err| {
                if (compat.isShutdownRequested()) return;
                debug.log("smokeping sync failed ({s}); pausing probes for 300s", .{@errorName(err)});
                schedule.deinit();
                schedule = .{ .arena = .init(allocator) };
                next_sync = compat.monotonicSeconds() + 300;
            }
            for (&slots) |*slot| slot.reconcile(&schedule);
        }

        const now = compat.unixTimestamp();
        for (&slots) |*slot| {
            if (slot.thread != null) continue;
            const entry = schedule.nextDue(now, &slots) orelse break;
            slot.start(allocator, cfg, entry, now) catch |err| {
                debug.log("smokeping worker start failed: {s}", .{@errorName(err)});
                break;
            };
        }
        // Poll for capacity only when both slots are occupied. An empty
        // schedule sleeps until the next sync, with shutdown as a wakeup.
        var busy: usize = 0;
        for (&slots) |*slot| busy += @intFromBool(slot.thread != null);
        const delay: u64 = if (busy == slots.len) 100 else if (schedule.entries.count() == 0 and busy == 0)
            @intCast(@max(0, next_sync - compat.monotonicSeconds()) * 1000)
        else
            1000;
        if (compat.waitShutdownMs(delay)) return;
    }
}

fn fetchTargets(allocator: std.mem.Allocator, cfg: anytype) !Schedule {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const url = try http_url.smokepingTargetsUrl(scratch, cfg.endpoint, cfg.token);
    const body = try http.getReadCfg(scratch, url, cfg);
    return Schedule.parse(allocator, body);
}

/// HTTP 200 also covers disabled, removed or unassigned targets.
pub fn validateIngest(allocator: std.mem.Allocator, body: []const u8, id: []const u8) !void {
    const Reply = struct { ok: bool, accepted: []const []const u8 };
    const parsed = try std.json.parseFromSlice(Reply, allocator, body, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    if (parsed.value.ok) {
        for (parsed.value.accepted) |accepted| if (std.mem.eql(u8, accepted, id)) return;
    }
    return error.SmokePingRejected;
}

fn postBurstResult(
    allocator: std.mem.Allocator,
    cfg: anytype,
    target_id: []const u8,
    ts: i64,
    burst: ping_burst.BurstResult,
) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const url = try http_url.smokepingIngestUrl(scratch, cfg.endpoint, cfg.token);
    const payload = try allocIngestJson(scratch, target_id, ts, burst);
    const resp = try http.postJsonRead(scratch, url, payload, cfg);
    try validateIngest(scratch, resp, target_id);
    debug.log("smokeping ingested {s} ts={d} loss={d}/{d} resp_bytes={d}", .{
        target_id,
        ts,
        burst.loss,
        burst.pings,
        resp.len,
    });
}
