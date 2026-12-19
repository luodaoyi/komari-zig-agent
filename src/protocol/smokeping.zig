const std = @import("std");
const builtin = @import("builtin");
const compat = @import("compat");
const debug = @import("debug");
const http = @import("http.zig");
const http_url = @import("http/url.zig");
const ping_burst = @import("ping_burst.zig");

const worker_stack_size: usize = if (builtin.mode == .Debug) 4 * 1024 * 1024 else 1024 * 1024;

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

pub fn parseTargetsJson(allocator: std.mem.Allocator, body: []const u8) ![]Target {
    var parsed = try std.json.parseFromSlice(TargetsResponse, allocator, body, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();
    if (!parsed.value.ok) return error.SmokePingNotOk;

    var out = std.ArrayList(Target).empty;
    errdefer {
        for (out.items) |t| {
            allocator.free(t.id);
            allocator.free(t.host);
            allocator.free(t.probe_type);
        }
        out.deinit(allocator);
    }
    for (parsed.value.targets) |t| {
        if (t.id.len == 0 or t.host.len == 0) continue;
        try out.append(allocator, .{
            .id = try allocator.dupe(u8, t.id),
            .host = try allocator.dupe(u8, t.host),
            .probe_type = try allocator.dupe(u8, if (t.probe_type.len == 0) "icmp" else t.probe_type),
            .port = t.port,
            .step_sec = if (t.step_sec <= 0) 60 else t.step_sec,
            .pings = if (t.pings == 0) 20 else @min(60, t.pings),
            .ping_interval_ms = if (t.ping_interval_ms == 0) 100 else @min(5000, t.ping_interval_ms),
            .timeout_ms = if (t.timeout_ms == 0) 2000 else @min(15000, t.timeout_ms),
        });
    }
    return out.toOwnedSlice(allocator);
}

pub fn freeTargets(allocator: std.mem.Allocator, targets: []Target) void {
    for (targets) |t| {
        allocator.free(t.id);
        allocator.free(t.host);
        allocator.free(t.probe_type);
    }
    allocator.free(targets);
}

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
    const burst = try ping_burst.measureBurstMs(allocator, proto, host, 0, pings_count, 100, 2000, custom_dns);
    defer burst.deinit(allocator);
    const json = try allocIngestJson(allocator, "cli-test", alignedBucketTs(compat.unixTimestamp(), 60), burst);
    defer allocator.free(json);
    var stdout_buf: [4096]u8 = undefined;
    var stdout = compat.fileWriter(std.Io.File.stdout(), &stdout_buf);
    defer stdout.flush() catch {};
    try stdout.print("{s}\n", .{json});
    return true;
}

fn runLoop(allocator: std.mem.Allocator, cfg: anytype) void {
    var targets: []Target = &.{};
    defer freeTargets(allocator, targets);

    var last_buckets = std.StringHashMap(i64).init(allocator);
    defer {
        var it = last_buckets.keyIterator();
        while (it.next()) |k| allocator.free(k.*);
        last_buckets.deinit();
    }

    var next_sync_sec: i64 = 0;

    while (!compat.isShutdownRequested()) {
        const now_sec = compat.unixTimestamp();

        if (now_sec >= next_sync_sec) {
            if (fetchTargets(allocator, cfg)) |fresh| {
                freeTargets(allocator, targets);
                targets = fresh;
                pruneLastBuckets(allocator, &last_buckets, targets);
                next_sync_sec = now_sec + 60;
                debug.log("smokeping synced {d} target(s)", .{targets.len});
            } else |err| {
                if (compat.isShutdownRequested()) return;
                debug.log("smokeping target sync failed ({s}); backing off 300s", .{@errorName(err)});
                next_sync_sec = now_sec + 300;
            }
        }

        for (targets) |t| {
            if (compat.isShutdownRequested()) return;
            const cur_now = compat.unixTimestamp();
            const bucket_ts = alignedBucketTs(cur_now, t.step_sec);
            const prev_ts = last_buckets.get(t.id);
            if (prev_ts != null and bucket_ts <= prev_ts.?) continue;

            // Mark bucket before probing so a transient ingest error does not tight-loop.
            recordLastBucket(allocator, &last_buckets, t.id, bucket_ts) catch {};

            const burst = ping_burst.measureBurstMs(
                allocator,
                t.probe_type,
                t.host,
                t.port,
                t.pings,
                t.ping_interval_ms,
                t.timeout_ms,
                cfg.custom_dns,
            ) catch |err| switch (err) {
                error.ShutdownRequested => return,
                else => continue,
            };
            defer burst.deinit(allocator);

            postBurstResult(allocator, cfg, t.id, bucket_ts, burst) catch |err| {
                if (compat.isShutdownRequested()) return;
                debug.log("smokeping ingest failed for {s}: {s}", .{ t.id, @errorName(err) });
            };
        }

        if (compat.waitShutdownMs(1000)) return;
    }
}

pub fn pruneLastBuckets(
    allocator: std.mem.Allocator,
    map: *std.StringHashMap(i64),
    active_targets: []const Target,
) void {
    var stale = std.ArrayList([]const u8).empty;
    defer stale.deinit(allocator);
    var it = map.keyIterator();
    while (it.next()) |k| {
        var found = false;
        for (active_targets) |t| {
            if (std.mem.eql(u8, t.id, k.*)) {
                found = true;
                break;
            }
        }
        if (!found) stale.append(allocator, k.*) catch {};
    }
    for (stale.items) |k| {
        if (map.fetchRemove(k)) |removed| {
            allocator.free(removed.key);
        }
    }
}

fn recordLastBucket(
    allocator: std.mem.Allocator,
    map: *std.StringHashMap(i64),
    id: []const u8,
    ts: i64,
) !void {
    if (map.getPtr(id)) |ptr| {
        ptr.* = ts;
        return;
    }
    const key = try allocator.dupe(u8, id);
    errdefer allocator.free(key);
    try map.put(key, ts);
}

fn fetchTargets(allocator: std.mem.Allocator, cfg: anytype) ![]Target {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const url = try http_url.smokepingTargetsUrl(scratch, cfg.endpoint, cfg.token);
    const body = try http.getReadCfg(scratch, url, cfg);
    return parseTargetsJson(allocator, body);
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
    debug.log("smokeping ingested {s} ts={d} loss={d}/{d} resp_bytes={d}", .{
        target_id,
        ts,
        burst.loss,
        burst.pings,
        resp.len,
    });
}
