//! Web terminal session setup and PTY/process I/O.

const std = @import("std");
const http = @import("../protocol/http.zig");
const ws_client = @import("../protocol/ws_client.zig");
const builtin = @import("builtin");
const compat = @import("compat");
const thread_stacks = @import("../thread_stacks.zig");
const platform = @import("shell.zig");
const ShellSession = platform.ShellSession;
const sessions = @import("session_state.zig");
const SessionState = sessions.SessionState;
pub const posix_motd_shell = platform.posix_motd_shell;
pub const posix_motd_command = platform.posix_motd_command;
pub const finishZigPtyForTest = platform.finishZigPtyForTest;
pub const shellPathFallbackAllocForTest = platform.shellPathFallbackAllocForTest;
const protocol = @import("protocol.zig");

pub const Input = protocol.Input;
pub const parseInput = protocol.parseInput;
pub const isCloseInput = protocol.isCloseInput;

pub fn startDisabledMessage() []const u8 {
    return "\n\nWeb SSH is disabled. Enable it by running without the --disable-web-ssh flag.";
}

const retention_ms: i64 = 5 * 60 * 1000;
const ping_ms: i64 = 30_000;
const read_wait_ms: i64 = 75_000;
const retry_ms: i64 = 2_000;
const failed_dial_retry_ms: i64 = 15_000;
const poll_ms: u64 = 100;
const connect_ms: i64 = 10_000;
const input_wait_ms: i64 = 5_000;

pub fn requestActiveForTest(id: []const u8) bool {
    return requests.isActive(id);
}

var requests: sessions.RequestRegistry = .{};

fn clockTick(now: i64) u32 {
    // Sessions use differences of seconds/minutes, not the absolute uptime.
    return @truncate(@as(u64, @bitCast(now)));
}

fn nowMs() i64 {
    return std.Io.Timestamp.now(std.Options.debug_io, .awake).toMilliseconds();
}

pub fn startSession(allocator: std.mem.Allocator, cfg: anytype, request_id: []const u8) !void {
    if (!http.isSafeTerminalRequestId(request_id)) return error.InvalidTerminalRequestId;
    if (!try requests.claim(std.heap.page_allocator, request_id)) return;
    defer requests.release(std.heap.page_allocator, request_id);
    const url = try http.terminalWsUrl(allocator, cfg.endpoint, cfg.token, request_id);
    defer allocator.free(url);

    if (cfg.disable_web_ssh) {
        const ws = if (builtin.os.tag == .linux)
            try ws_client.connectTerminal(allocator, url, cfg, nowMs() + connect_ms)
        else
            try ws_client.connect(allocator, url, cfg);
        defer ws.close(allocator);
        if (builtin.is_test and @hasField(@TypeOf(cfg), "probe")) try cfg.probe.beforeWrite(ws);
        try ws.writeText(startDisabledMessage());
        if (builtin.is_test and @hasField(@TypeOf(cfg), "probe")) try cfg.probe.beforeWrite(ws);
        try ws.writeText(protocol.terminate_message);
        return;
    }
    if (builtin.os.tag != .linux) return startLegacySession(allocator, cfg, url);

    const initial_deadline = nowMs() + retention_ms;
    var state: SessionState = .{};
    var shell: ?ShellSession = null;
    var output_worker: ?std.Thread = null;
    defer {
        _ = state.closeExplicit(allocator);
        if (output_worker) |worker| worker.join();
        if (shell) |*session| session.closeForced();
    }

    while (!state.finished.load(.acquire)) {
        const deadline = if (shell == null) initial_deadline else state.retentionLease().deadline;
        if (deadline != 0 and nowMs() >= deadline) return;
        const attempt_deadline = @min(deadline, nowMs() + connect_ms);
        const ws = ws_client.connectTerminal(allocator, url, cfg, attempt_deadline) catch |err| {
            if (err == error.TerminalUpgradeRejected) return;
            sleepUntilRetry(&state, failed_dial_retry_ms, deadline);
            continue;
        };
        defer ws.close(allocator);
        if (state.finished.load(.acquire) or (deadline != 0 and nowMs() >= deadline)) {
            return;
        }
        if (shell == null) {
            shell = ShellSession.start(allocator) catch |err| {
                const message = try std.fmt.allocPrint(allocator, "Error: {s}\r\n", .{@errorName(err)});
                defer allocator.free(message);
                ws.writeText(message) catch {};
                ws.writeText(protocol.terminate_message) catch {};
                return err;
            };
            try platform.setInputNonblocking(shell.?.input.handle);
        }
        if (!state.attach(ws)) return;
        defer state.detachIf(ws);
        if (output_worker == null) {
            output_worker = try std.Thread.spawn(.{ .stack_size = thread_stacks.terminal_worker_stack_size }, pumpOutput, .{ allocator, shell.?.output, &state });
        }
        if (!try serveConnection(allocator, ws, &state, &shell.?)) return;
        // Loss of transport must not extend a browser-detach lease already in force.
        state.beginRetentionAt(nowMs(), retention_ms);
        state.detachIf(ws);
        ws.shutdown();
        sleepUntilRetry(&state, retry_ms, state.retentionLease().deadline);
    }
}

fn sleepUntilRetry(state: *const SessionState, delay: i64, deadline: i64) void {
    const until = @min(nowMs() + delay, deadline);
    while (!state.finished.load(.acquire) and nowMs() < until) {
        compat.sleep(poll_ms * std.time.ns_per_ms);
    }
}

const Keepalive = struct {
    allocator: std.mem.Allocator,
    write_wait_ms: i64,
    state: *SessionState,
    ws: *ws_client.Client,
    last_read: std.atomic.Value(u32),
    wakeup: compat.Wakeup,

    fn run(self: *Keepalive) void {
        while (true) {
            const now = nowMs();
            const lease = self.state.retentionLease();
            if (lease.deadline > 0 and lease.deadline <= now and self.state.expireGeneration(self.allocator, lease.gen, now)) return;
            const retention_deadline = lease.deadline;
            const write_wait_ms = self.write_wait_ms;
            // The watchdog must never wait for the writer lock or perform I/O.
            const read_elapsed_ms: i32 = @bitCast(clockTick(now) -%
                self.last_read.load(.acquire));
            const write_started = self.ws.write_started_tick.load(.acquire);
            const write_elapsed_ms: i32 = @bitCast((clockTick(now) | 1) -% write_started);
            const write_remaining_ms = if (write_started != 0 and write_wait_ms > 0)
                write_wait_ms - write_elapsed_ms
            else if (write_wait_ms > 0)
                write_wait_ms
            else
                500;
            var remaining_ms = @min(read_wait_ms - read_elapsed_ms, write_remaining_ms, 500);
            if (remaining_ms <= 0) {
                self.ws.shutdown();
                return;
            }
            if (retention_deadline > now) remaining_ms = @min(remaining_ms, retention_deadline - now);
            if (self.wakeup.waitMs(@intCast(remaining_ms))) return;
        }
    }
};

// Only the owner reads from a socket. A writer failing on the old, ref-counted
// socket can wake that reader but cannot close or replace the new socket.
fn serveConnection(allocator: std.mem.Allocator, ws: *ws_client.Client, state: *SessionState, shell: *ShellSession) !bool {
    var keepalive: Keepalive = .{
        .allocator = allocator,
        .write_wait_ms = @intCast(@min(ws.raw.?.write_timeout_ms, std.math.maxInt(i32))),
        .state = state,
        .ws = ws,
        .last_read = .init(clockTick(nowMs())),
        .wakeup = try compat.Wakeup.init(),
    };
    defer keepalive.wakeup.deinit();
    const worker = try std.Thread.spawn(.{ .stack_size = thread_stacks.terminal_worker_stack_size }, Keepalive.run, .{&keepalive});
    defer {
        keepalive.wakeup.signal();
        ws.shutdown();
        worker.join();
    }

    while (!state.finished.load(.acquire)) {
        const frame = ws.readFrame(allocator) catch return !state.finished.load(.acquire);
        defer frame.deinit(ws, allocator);
        keepalive.last_read.store(clockTick(nowMs()), .release);
        switch (frame.opcode) {
            // Old dashboards end a session with a normal WebSocket close.
            // New dashboards send JSON terminate; abnormal transport loss can recover.
            0x8 => return !protocol.isNormalWsClose(frame.payload),
            0x9 => ws.writeFrame(0xA, frame.payload) catch return true,
            0xA => {},
            0x2 => {
                if (!state.markActiveAt(nowMs())) break;
                writeInputBounded(shell.input.handle, frame.payload, ws) catch |err| {
                    if (err == error.TerminalTransportClosed) return true;
                    break;
                };
            },
            0x1 => {
                const input = parseInput(allocator, frame.payload);
                defer input.deinit(allocator);
                switch (input) {
                    .terminate => return false,
                    .abort => state.beginRetentionAt(nowMs(), retention_ms),
                    .ready => if (!state.markActiveAt(nowMs())) break,
                    .heartbeat => |id| {
                        if (!state.markActiveAt(nowMs())) break;
                        var buffer: [256]u8 = undefined;
                        const payload = try formatHeartbeatReply(allocator, &buffer, id);
                        defer if (payload.ptr != buffer[0..].ptr) allocator.free(payload);
                        ws.writeText(payload) catch return true;
                    },
                    .input, .raw => |bytes| {
                        if (!state.markActiveAt(nowMs())) break;
                        if (isCloseInput(input)) {
                            ws.writeText(protocol.terminate_message) catch {};
                            return false;
                        }
                        writeInputBounded(shell.input.handle, bytes, ws) catch |err| {
                            if (err == error.TerminalTransportClosed) return true;
                            break;
                        };
                    },
                    .resize => |size| {
                        if (!state.markActiveAt(nowMs())) break;
                        shell.resize(size.cols, size.rows) catch {};
                    },
                    .ignored => {},
                }
            },
            else => {},
        }
    }
    if (!state.finished.load(.acquire)) ws.writeText(protocol.terminate_message) catch {};
    return false;
}

/// Returns a slice of buffer when the encoded reply fits, otherwise an owned allocation.
pub fn formatHeartbeatReply(
    allocator: std.mem.Allocator,
    buffer: *[256]u8,
    id: []const u8,
) error{OutOfMemory}![]u8 {
    const reply = .{ .type = "heartbeat", .id = id };
    return std.fmt.bufPrint(buffer, "{f}", .{std.json.fmt(reply, .{})}) catch
        std.json.Stringify.valueAlloc(allocator, reply, .{});
}

fn startLegacySession(allocator: std.mem.Allocator, cfg: anytype, url: []const u8) !void {
    const ws = try ws_client.connect(allocator, url, cfg);
    defer ws.close(allocator);

    var session = ShellSession.start(allocator) catch |err| {
        const message = try std.fmt.allocPrint(allocator, "Error: {s}\r\n", .{@errorName(err)});
        defer allocator.free(message);
        try ws.writeText(message);
        return;
    };
    var output_state: LegacyOutputState = .{};
    var out_thread: ?std.Thread = null;
    defer {
        output_state.stop.store(true, .release);
        ws.shutdown();
        if (out_thread) |thread| {
            if (builtin.os.tag == .windows) {
                // A cancel can miss the read if the worker has passed its stop check.
                while (!output_state.done.load(.acquire)) {
                    platform.cancelLegacyOutputRead(thread);
                    compat.sleep(1 * std.time.ns_per_ms);
                }
            }
            thread.join();
        }
        session.closeInput();
        session.closeProcess();
        session.output.close(std.Options.debug_io);
    }

    out_thread = try std.Thread.spawn(
        .{ .stack_size = thread_stacks.terminal_worker_stack_size },
        legacyPipeShellOutput,
        .{ session.output, ws, &output_state },
    );

    while (true) {
        const frame = try ws.readFrame(allocator);
        defer frame.deinit(ws, allocator);
        if (frame.opcode == 0x8) return;
        if (frame.opcode != 0x1 and frame.opcode != 0x2) continue;
        const input = parseInput(allocator, frame.payload);
        defer input.deinit(allocator);
        if (isCloseInput(input)) return;
        switch (input) {
            .input => |bytes| try session.writeInput(bytes),
            .raw => |bytes| try session.writeInput(bytes),
            else => {},
            .resize => |size| session.resize(size.cols, size.rows) catch {},
        }
    }
}

/// Poll first so cleanup can join the output worker before closing its PTY fd.
fn pumpOutput(allocator: std.mem.Allocator, from: std.Io.File, state: *SessionState) void {
    var buffer: [4096]u8 = undefined;
    var next_ping = nowMs() + ping_ms;
    while (!state.finished.load(.acquire)) {
        const n = readAvailableOutput(from, &buffer) catch break;
        if (state.socket()) |ws| {
            defer ws.release(allocator);
            if (n != 0) ws.writeBinary(buffer[0..n]) catch ws.shutdown();
            const now = nowMs();
            if (now >= next_ping) {
                ws.writePing() catch ws.shutdown();
                next_ping = now + ping_ms;
            }
        }
    }
    if (!state.finished.swap(true, .acq_rel)) {
        if (state.socket()) |ws| {
            defer ws.release(allocator);
            ws.writeText(protocol.terminate_message) catch {};
            ws.shutdown();
        }
    }
}

fn readAvailableOutput(from: std.Io.File, buffer: []u8) !usize {
    var fds = [_]std.posix.pollfd{.{ .fd = from.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    if (try std.posix.poll(&fds, @intCast(poll_ms)) == 0) return 0;
    const rc = std.c.read(@intCast(from.handle), buffer.ptr, buffer.len);
    if (rc < 0) {
        const err = @as(std.posix.E, @enumFromInt(std.c._errno().*));
        if (err == .INTR or err == .AGAIN) return 0;
        return error.ShellOutputClosed;
    }
    return if (rc == 0) error.ShellOutputClosed else @intCast(rc);
}

fn writeInputBounded(fd: std.posix.fd_t, bytes: []const u8, ws: *const ws_client.Client) !void {
    const deadline = nowMs() + input_wait_ms;
    var offset: usize = 0;
    while (offset < bytes.len) {
        if (ws.isClosed()) return error.TerminalTransportClosed;
        if (nowMs() >= deadline) return error.ShellInputBackpressure;
        const written = compat.writeFdOnce(fd, bytes[offset..]) catch |err| switch (err) {
            error.Interrupted => continue,
            error.WouldBlock => {
                var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.OUT, .revents = 0 }};
                _ = try std.posix.poll(&fds, @intCast(poll_ms));
                continue;
            },
            else => return err,
        };
        if (written == 0) return error.WriteFailed;
        offset += written;
    }
}

const LegacyOutputState = struct {
    stop: std.atomic.Value(bool) = .init(false),
    started: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
};

pub const LegacyOutputStateForTest = LegacyOutputState;
pub const legacyPipeShellOutputForTest = legacyPipeShellOutput;
pub const cancelLegacyOutputReadForTest = platform.cancelLegacyOutputRead;

fn legacyPipeShellOutput(from: std.Io.File, ws: *ws_client.Client, state: *LegacyOutputState) void {
    defer state.done.store(true, .release);
    var buffer: [4096]u8 = undefined;
    while (!state.stop.load(.acquire) and !ws.isClosed()) {
        if (builtin.is_test) state.started.store(true, .release);
        const len = if (builtin.os.tag == .windows)
            platform.readWindowsSliceShort(from.handle, &buffer) catch return
        else
            readAvailableOutput(from, &buffer) catch return;
        if (len != 0) ws.writeBinary(buffer[0..len]) catch return;
    }
}
