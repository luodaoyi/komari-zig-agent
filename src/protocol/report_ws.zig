//! WebSocket report loop, protocol negotiation, and HTTP fallback.

const std = @import("std");
const config = @import("../config.zig");
const debug = @import("debug");
const http = @import("http.zig");
const common = @import("../platform/common.zig");
const provider = @import("../platform/provider.zig");
const report = @import("../report/report.zig");
const update = @import("../update.zig");
const v2 = @import("v2.zig");
const v2_state = @import("v2_state.zig");
const ws_client = @import("ws_client.zig");
const compat = @import("compat");
const timing = @import("report_timing.zig");
const thread_stacks = @import("../thread_stacks.zig");
const report_v2 = @import("report_ws_v2.zig");

pub const ws_message = @import("ws_message.zig");

pub const ServerMessageKind = ws_message.ServerMessageKind;
pub const ServerMessage = ws_message.ServerMessage;
pub const parseServerMessage = ws_message.parseServerMessage;

const report_stack_buffer_size = 8192;

pub const processV2ResponseBodyForTest = report_v2.processV2ResponseBodyForTest;
pub const postV2PullOnceForTest = report_v2.postV2PullOnce;
pub const postV2ReportPayloadForTest = report_v2.postReportPayload;
pub const snapshotV2AckEventIDsForTest = report_v2.snapshotV2AckEventIDsForTest;
pub const resetV2ResponseTrackingForTest = report_v2.resetV2ResponseTrackingForTest;

/// Exposes the production config-to-snapshot mapping for forwarding tests.
pub const snapshotOptionsForTest = snapshotOptions;

fn snapshotOptions(cfg: config.Config) common.SnapshotOptions {
    return .{
        .include_nics = cfg.include_nics,
        .exclude_nics = cfg.exclude_nics,
        .include_mountpoints = cfg.include_mountpoints,
        .zfs_pools = cfg.zfs_pools,
        .month_rotate = cfg.month_rotate,
        .enable_gpu = cfg.enable_gpu,
        .host_proc = cfg.host_proc,
        .cgroup_cpu = cfg.cgroup_cpu,
        .memory_include_cache = cfg.memory_include_cache,
        .memory_report_raw_used = cfg.memory_report_raw_used,
    };
}

pub fn runOnce(allocator: std.mem.Allocator, cfg: config.Config) ![]const u8 {
    return report.allocReportJson(allocator, try provider.snapshotWithOptions(snapshotOptions(cfg)));
}

pub fn initRequestedProtocolVersionForTest(version: i32) void {
    v2_state.initRequestedProtocolVersion(version);
}

pub fn resetConnectionProtocolVersionForTest() void {
    v2_state.resetConnectionProtocolVersion();
}

pub fn uploadProtocolVersionForTest() i32 {
    return v2_state.uploadProtocolVersion();
}

fn applyV1FallbackConnectResult(connect_ok: bool) void {
    if (connect_ok) {
        v2_state.setConnectionProtocolVersion(1);
        v2_state.resetV2ProtocolFailures(1);
    } else {
        v2_state.resetConnectionProtocolVersion();
    }
}

/// Test wrapper around sticky-v1 rules without network I/O.
pub fn applyV1FallbackConnectResultForTest(connect_ok: bool) void {
    applyV1FallbackConnectResult(connect_ok);
}

pub fn prepareReconnectCycleForTest() void {
    v2_state.resetConnectionProtocolVersion();
}

fn writeReportOnce(allocator: std.mem.Allocator, ws: *ws_client.Client, cfg: config.Config) !void {
    const snap = try provider.snapshotWithOptions(snapshotOptions(cfg));
    defer if (snap.gpu_json.len != 0) std.heap.page_allocator.free(snap.gpu_json);

    var buf: [report_stack_buffer_size]u8 = undefined;
    var overflow: std.Io.Writer.Allocating = .init(allocator);
    defer overflow.deinit();
    const payload = try formatReportMessage(&buf, &overflow, snap, v2_state.uploadProtocolVersion());
    try ws.writeText(payload);
}

/// Formats a borrowed snapshot into buf or into overflow, which must start empty.
pub const formatReportMessageForTest = formatReportMessage;

fn formatReportMessage(
    buf: *[report_stack_buffer_size]u8,
    overflow: *std.Io.Writer.Allocating,
    snap: common.Snapshot,
    protocol_version: i32,
) error{OutOfMemory}![]const u8 {
    const wrapped = protocol_version >= 2;
    if (snap.gpu_json.len + 1024 < report_stack_buffer_size) stack: {
        var writer: std.Io.Writer = .fixed(buf);
        writeReportMessage(&writer, snap, wrapped) catch break :stack;
        return writer.buffered();
    }
    writeReportMessage(&overflow.writer, snap, wrapped) catch return error.OutOfMemory;
    return overflow.written();
}

fn writeReportMessage(
    writer: *std.Io.Writer,
    snap: common.Snapshot,
    wrapped: bool,
) std.Io.Writer.Error!void {
    if (wrapped) try writer.writeAll(v2.report_notification_prefix);
    try report.writeReportJson(writer, snap);
    if (wrapped) try writer.writeAll(v2.report_notification_suffix);
}

pub const reportIntervalMs = timing.reportIntervalMs;
pub const remainingSleepMs = timing.remainingSleepMs;
// Leave time for the Pong before the default WebSocket read timeout.
pub const heartbeat_interval_ms: u64 = ws_client.heartbeat_interval_ms;

pub fn reconnectSleepSeconds(value: i32) u64 {
    return if (value <= 0) 5 else @intCast(value);
}

pub fn loop(allocator: std.mem.Allocator, cfg: config.Config, stop_requested: ?*const std.atomic.Value(bool)) !void {
    var stdout_buf: [4096]u8 = undefined;
    var stdout = compat.fileWriter(std.Io.File.stdout(), &stdout_buf);
    defer stdout.flush() catch {};
    var update_confirmed = false;
    while (!isStopRequested(stop_requested)) {
        var ws = connectReportWsWithRetries(allocator, cfg, stop_requested) catch |err| blk: {
            if (err == error.ShutdownRequested or isStopRequested(stop_requested)) return;
            if (v2_state.requestedProtocolVersion() >= 2 and v2_state.uploadProtocolVersion() >= 2) {
                const fallback_ws = runPostFallback(allocator, cfg, stop_requested) catch |fallback_err| {
                    if (fallback_err == error.ShutdownRequested or isStopRequested(stop_requested)) return;
                    try stdout.print("WebSocket POST fallback failed: {s}\n", .{@errorName(fallback_err)});
                    return fallback_err;
                };
                if (fallback_ws == null) {
                    return error.ShutdownRequested;
                }
                break :blk fallback_ws.?;
            }
            try stdout.print("WebSocket connect failed: {s}\n", .{@errorName(err)});
            return err;
        };
        defer ws.close(allocator);
        startReader(allocator, ws, cfg);
        const report_interval_ms = reportIntervalMs(cfg.interval);
        var last_heartbeat_ms = compat.monotonicMilliTimestamp();
        var last_report_ms: ?i64 = null;

        while (!isStopRequested(stop_requested)) {
            const now_ms = compat.monotonicMilliTimestamp();
            if (remainingSleepMs(last_heartbeat_ms, heartbeat_interval_ms, now_ms) == 0) {
                ws.writePing() catch |err| {
                    if (isStopRequested(stop_requested)) return;
                    try stdout.print("Failed to send heartbeat: {s}\n", .{@errorName(err)});
                    v2_state.resetConnectionProtocolVersion();
                    break;
                };
                last_heartbeat_ms = now_ms;
            }
            const report_start_ms = compat.monotonicMilliTimestamp();
            if (last_report_ms == null or remainingSleepMs(last_report_ms.?, report_interval_ms, report_start_ms) == 0) {
                last_report_ms = report_start_ms;
                writeReportOnce(allocator, ws, cfg) catch |err| {
                    if (isStopRequested(stop_requested)) return;
                    try stdout.print("WebSocket write failed: {s}\n", .{@errorName(err)});
                    v2_state.resetConnectionProtocolVersion();
                    break;
                };
                if (!update_confirmed) {
                    // Pending update state is only confirmed after the replacement
                    // binary survives long enough to send a regular report.
                    update_confirmed = update.confirmPendingUpdate(allocator) catch false;
                }
            }
            const after_work_ms = compat.monotonicMilliTimestamp();
            const sleep_ms = @min(
                remainingSleepMs(last_report_ms.?, report_interval_ms, after_work_ms),
                remainingSleepMs(last_heartbeat_ms, heartbeat_interval_ms, after_work_ms),
            );
            if (sleepOrStopMs(sleep_ms, stop_requested)) return;
        }
    }
}

fn isStopRequested(stop_requested: ?*const std.atomic.Value(bool)) bool {
    const ptr = stop_requested orelse return false;
    return ptr.load(.acquire);
}

fn sleepOrStop(seconds: u64, stop_requested: ?*const std.atomic.Value(bool)) bool {
    return sleepOrStopMs(seconds *| std.time.ms_per_s, stop_requested);
}

fn sleepOrStopMs(milliseconds: u64, stop_requested: ?*const std.atomic.Value(bool)) bool {
    return isStopRequested(stop_requested) or compat.waitShutdownMs(milliseconds) or
        isStopRequested(stop_requested);
}

fn connectReportWs(allocator: std.mem.Allocator, cfg: config.Config) !*ws_client.Client {
    const protocol_version = v2_state.uploadProtocolVersion();
    const url = try http.reportWsUrlForProtocol(allocator, cfg.endpoint, cfg.token, protocol_version);
    defer allocator.free(url);
    const ws = ws_client.connect(allocator, url, cfg) catch |err| {
        if (err == error.ShutdownRequested or compat.isShutdownRequested()) return error.ShutdownRequested;
        const attempt = v2_state.noteV2AttemptResult(protocol_version, err);
        if (attempt.fallback) {
            const fallback_url = try http.reportWsUrlForProtocol(allocator, cfg.endpoint, cfg.token, 1);
            defer allocator.free(fallback_url);
            const fallback_ws = ws_client.connect(allocator, fallback_url, cfg) catch |fallback_err| {
                // Failed v1 fallback must not stick; next reconnect cycle prefers requested v2 again.
                applyV1FallbackConnectResult(false);
                return fallback_err;
            };
            applyV1FallbackConnectResult(true);
            return fallback_ws;
        }
        return err;
    };
    v2_state.setConnectionProtocolVersion(protocol_version);
    v2_state.resetV2ProtocolFailures(protocol_version);
    return ws;
}

fn runPostFallback(allocator: std.mem.Allocator, cfg: config.Config, stop_requested: ?*const std.atomic.Value(bool)) !?*ws_client.Client {
    const report_interval_ms = reportIntervalMs(cfg.interval);
    const pull_interval_ms = std.time.ms_per_s;
    const reconnect_interval_ms = @as(u64, @intCast(reconnectSleepSeconds(cfg.reconnect_interval))) * std.time.ms_per_s;
    const start_ms = compat.monotonicMilliTimestamp();
    var last_report_ms = start_ms;
    var last_pull_ms = start_ms - @as(i64, @intCast(pull_interval_ms));
    var last_reconnect_ms = start_ms - @as(i64, @intCast(reconnect_interval_ms));

    while (!isStopRequested(stop_requested)) {
        const now_ms = compat.monotonicMilliTimestamp();
        if (@as(u64, @intCast(@max(now_ms - last_report_ms, 0))) >= report_interval_ms) {
            last_report_ms = now_ms;
            postV2ReportOnce(allocator, cfg) catch |err| {
                if (err == error.ShutdownRequested or compat.isShutdownRequested()) return error.ShutdownRequested;
                if (v2_state.noteV2AttemptResult(2, err).fallback) {
                    v2_state.setConnectionProtocolVersion(1);
                    return err;
                }
            };
        }
        if (@as(u64, @intCast(@max(now_ms - last_pull_ms, 0))) >= pull_interval_ms) {
            last_pull_ms = now_ms;
            report_v2.postV2PullOnce(allocator, cfg) catch |err| {
                if (err == error.ShutdownRequested or compat.isShutdownRequested()) return error.ShutdownRequested;
                if (v2_state.noteV2AttemptResult(2, err).fallback) {
                    v2_state.setConnectionProtocolVersion(1);
                    return err;
                }
            };
        }
        if (@as(u64, @intCast(@max(now_ms - last_reconnect_ms, 0))) >= reconnect_interval_ms) {
            last_reconnect_ms = now_ms;
            const ws = connectReportWs(allocator, cfg) catch |err| {
                if (err == error.ShutdownRequested) return err;
                continue;
            };
            return ws;
        }
        const after_work_ms = compat.monotonicMilliTimestamp();
        const sleep_ms = @min(
            remainingSleepMs(last_report_ms, report_interval_ms, after_work_ms),
            remainingSleepMs(last_pull_ms, pull_interval_ms, after_work_ms),
            remainingSleepMs(last_reconnect_ms, reconnect_interval_ms, after_work_ms),
        );
        if (sleepOrStopMs(sleep_ms, stop_requested)) return null;
    }
    return null;
}

fn connectReportWsWithRetries(allocator: std.mem.Allocator, cfg: config.Config, stop_requested: ?*const std.atomic.Value(bool)) !*ws_client.Client {
    // Prefer requested protocol on each reconnect cycle (clears sticky v1 after a dropped session).
    v2_state.resetConnectionProtocolVersion();
    var retry: i32 = 0;
    while (retry <= cfg.max_retries) : (retry += 1) {
        if (isStopRequested(stop_requested)) return error.ShutdownRequested;
        debug.log("report websocket connect attempt {d} to {s}", .{ retry + 1, cfg.endpoint });
        const ws = connectReportWs(allocator, cfg) catch |err| {
            if (err == error.ShutdownRequested or isStopRequested(stop_requested)) return error.ShutdownRequested;
            debug.log("report websocket connect attempt {d} failed: {s}", .{ retry + 1, @errorName(err) });
            if (retry >= cfg.max_retries) return err;
            if (sleepOrStop(reconnectSleepSeconds(cfg.reconnect_interval), stop_requested)) return error.ShutdownRequested;
            continue;
        };
        v2_state.resetV2ProtocolFailures(v2_state.uploadProtocolVersion());
        debug.log("report websocket connected on attempt {d}", .{retry + 1});
        return ws;
    }
    return error.WebSocketHandshakeFailed;
}

fn startReader(allocator: std.mem.Allocator, conn: *ws_client.Client, cfg: config.Config) void {
    conn.acquire();
    const thread = std.Thread.spawn(.{ .stack_size = thread_stacks.tls_worker_stack_size }, readerLoop, .{ allocator, conn, cfg }) catch {
        conn.release(allocator);
        return;
    };
    thread.detach();
}

fn readerLoop(allocator: std.mem.Allocator, conn: *ws_client.Client, cfg: config.Config) void {
    defer conn.release(allocator);
    var stdout_buf: [4096]u8 = undefined;
    var stdout = compat.fileWriter(std.Io.File.stdout(), &stdout_buf);
    defer stdout.flush() catch {};
    var msg_arena = std.heap.ArenaAllocator.init(allocator);
    defer msg_arena.deinit();
    while (true) {
        _ = msg_arena.reset(.{ .retain_with_limit = 8 * 1024 });
        const frame = conn.readTextFrame(allocator) catch |err| {
            conn.shutdown();
            if (compat.isShutdownRequested()) return;
            stdout.print("WebSocket read failed: {s}\n", .{@errorName(err)}) catch {};
            return;
        };
        defer frame.deinit(conn, allocator);
        const msg = ws_message.parseServerMessageLeaky(msg_arena.allocator(), frame.payload) catch |err| {
            stdout.print("Bad ws message: {s}\n", .{@errorName(err)}) catch {};
            continue;
        };
        report_v2.handleServerMessage(allocator, conn, cfg, msg) catch |err| {
            stdout.print("WS task failed: {s}\n", .{@errorName(err)}) catch {};
        };
    }
}

fn postV2ReportOnce(allocator: std.mem.Allocator, cfg: config.Config) !void {
    const payload = try runOnce(allocator, cfg);
    defer allocator.free(payload);
    try report_v2.postReportPayload(allocator, cfg, payload);
}
