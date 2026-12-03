//! Web terminal session setup and PTY/process I/O.

const std = @import("std");
const http = @import("../protocol/http.zig");
const ws_client = @import("../protocol/ws_client.zig");
const builtin = @import("builtin");
const compat = @import("compat");
const thread_stacks = @import("../thread_stacks.zig");
const zigpty = if (builtin.os.tag == .linux or builtin.os.tag == .macos) @import("zigpty") else struct {};
const protocol = @import("protocol.zig");

pub const Input = protocol.Input;
pub const parseInput = protocol.parseInput;
pub const isCloseInput = protocol.isCloseInput;

pub const posix_motd_shell = "/bin/sh";
pub const posix_motd_command =
    "for f in /etc/update-motd.d/*; do " ++
    "[ -e \"$f\" ] && [ -x \"$f\" ] && \"$f\"; done; " ++
    "[ -r /etc/motd ] && cat /etc/motd; exec \"$1\"";

extern "c" fn openpty(amaster: *c_int, aslave: *c_int, name: ?[*]u8, termp: ?*const anyopaque, winp: ?*const std.posix.winsize) c_int;
extern "c" fn ioctl(fd: std.posix.fd_t, request: c_ulong, ...) c_int;

const windows = std.os.windows;
extern "kernel32" fn CancelSynchronousIo(thread: windows.HANDLE) callconv(.winapi) windows.BOOL;
extern "kernel32" fn ReadFile(
    file: windows.HANDLE,
    buffer: [*]u8,
    len: windows.DWORD,
    read: *windows.DWORD,
    overlapped: ?*anyopaque,
) callconv(.winapi) windows.BOOL;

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
const write_wait_ms: i64 = 10_000;
const input_wait_ms: i64 = 5_000;

var requests_mutex: compat.Mutex = .{};
var requests: std.StringHashMapUnmanaged(void) = .empty;

fn clockTick(now: i64) u32 {
    // Sessions use differences of seconds/minutes, not the absolute uptime.
    return @truncate(@as(u64, @bitCast(now)));
}

fn nowMs() i64 {
    return std.Io.Timestamp.now(std.Options.debug_io, .awake).toMilliseconds();
}

/// A duplicate dispatch must not start another shell or displace the owning socket.
fn claimRequest(id: []const u8) !bool {
    requests_mutex.lock();
    defer requests_mutex.unlock();
    const entry = try requests.getOrPut(std.heap.page_allocator, id);
    return !entry.found_existing;
}

fn releaseRequest(id: []const u8) void {
    requests_mutex.lock();
    defer requests_mutex.unlock();
    _ = requests.remove(id);
    if (requests.count() == 0) requests.clearAndFree(std.heap.page_allocator);
}

pub fn startSession(allocator: std.mem.Allocator, cfg: anytype, request_id: []const u8) !void {
    // Zig 0.16 only gives us a proven cancellable resolver on Linux. Other
    // platforms keep their existing one-socket terminal, with no retained PTY.
    if (builtin.os.tag != .linux) return startLegacySession(allocator, cfg, request_id);
    if (!try claimRequest(request_id)) return;
    defer releaseRequest(request_id);
    const url = try http.terminalWsUrl(allocator, cfg.endpoint, cfg.token, request_id);
    defer allocator.free(url);

    if (cfg.disable_web_ssh) {
        const ws = try ws_client.connectTerminal(allocator, url, cfg, nowMs() + connect_ms);
        defer ws.close(allocator);
        try ws.writeText(startDisabledMessage());
        return;
    }

    const initial_deadline = nowMs() + retention_ms;
    var state: SessionState = .{};
    var shell: ?ShellSession = null;
    var output_worker: ?std.Thread = null;
    defer {
        state.finished.store(true, .release);
        if (output_worker) |worker| worker.join();
        if (shell) |*session| session.closeForced();
    }

    while (!state.finished.load(.acquire)) {
        const deadline = if (shell == null) initial_deadline else state.deadline();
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
            try setInputNonblocking(shell.?.input.handle);
        }
        state.attach(ws);
        defer state.detach();
        if (output_worker == null) {
            output_worker = try std.Thread.spawn(.{ .stack_size = thread_stacks.terminal_worker_stack_size }, pumpOutput, .{ allocator, shell.?.output, &state });
        }
        if (!try serveConnection(allocator, ws, &state, &shell.?)) return;
        // Loss of transport must not extend a browser-detach lease already in force.
        state.beginRetention();
        state.detach();
        ws.shutdown();
        sleepUntilRetry(&state, retry_ms, state.deadline());
    }
}

fn sleepUntilRetry(state: *const SessionState, delay: i64, deadline: i64) void {
    const until = @min(nowMs() + delay, deadline);
    while (!state.finished.load(.acquire) and nowMs() < until) {
        compat.sleep(poll_ms * std.time.ns_per_ms);
    }
}

const SessionState = struct {
    mutex: compat.Mutex = .{},
    ws: ?*ws_client.Client = null,
    finished: std.atomic.Value(bool) = .init(false),
    retention_deadline: i64 = 0,

    fn deadline(self: *SessionState) i64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.retention_deadline;
    }

    fn attach(self: *SessionState, ws: *ws_client.Client) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.ws = ws;
    }

    fn detach(self: *SessionState) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.ws = null;
    }

    fn socket(self: *SessionState) ?*ws_client.Client {
        self.mutex.lock();
        defer self.mutex.unlock();
        const ws = self.ws orelse return null;
        ws.acquire();
        return ws;
    }

    fn beginRetention(self: *SessionState) void {
        self.beginRetentionAt(nowMs());
    }

    fn beginRetentionAt(self: *SessionState, now: i64) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.retention_deadline == 0) self.retention_deadline = now + retention_ms;
    }

    fn markActive(self: *SessionState) bool {
        return self.markActiveAt(nowMs());
    }

    fn markActiveAt(self: *SessionState, now: i64) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.retention_deadline != 0 and now >= self.retention_deadline) return false;
        self.retention_deadline = 0;
        return true;
    }

    fn expire(self: *SessionState, now: i64) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.retention_deadline <= 0 or now < self.retention_deadline) return false;
        self.retention_deadline = -1;
        return true;
    }
};

const Keepalive = struct {
    state: *SessionState,
    ws: *ws_client.Client,
    last_read: std.atomic.Value(u32),
    wakeup: compat.Wakeup,

    fn run(self: *Keepalive) void {
        while (true) {
            const now = nowMs();
            const retention_deadline = self.state.deadline();
            if (retention_deadline > 0 and retention_deadline <= now and self.state.expire(now)) {
                self.state.finished.store(true, .release);
                self.ws.shutdown();
                return;
            }
            // The watchdog must never wait for the writer lock or perform I/O.
            const read_elapsed_ms: i32 = @bitCast(clockTick(now) -%
                self.last_read.load(.acquire));
            const write_started = self.ws.write_started_tick.load(.acquire);
            const write_elapsed_ms: i32 = @bitCast((clockTick(now) | 1) -% write_started);
            const write_remaining_ms = if (write_started != 0)
                write_wait_ms - write_elapsed_ms
            else
                write_wait_ms;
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
                if (!state.markActive()) break;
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
                    .abort => state.beginRetention(),
                    .ready => if (!state.markActive()) break,
                    .heartbeat => |id| {
                        if (!state.markActive()) break;
                        var buffer: [256]u8 = undefined;
                        const payload = try formatHeartbeatReply(allocator, &buffer, id);
                        defer if (payload.ptr != buffer[0..].ptr) allocator.free(payload);
                        ws.writeText(payload) catch return true;
                    },
                    .input, .raw => |bytes| {
                        if (!state.markActive()) break;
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
                        if (!state.markActive()) break;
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

fn startLegacySession(allocator: std.mem.Allocator, cfg: anytype, request_id: []const u8) !void {
    const url = try http.terminalWsUrl(allocator, cfg.endpoint, cfg.token, request_id);
    defer allocator.free(url);
    const ws = try ws_client.connect(allocator, url, cfg);
    defer ws.close(allocator);

    if (cfg.disable_web_ssh) {
        try ws.writeText(startDisabledMessage());
        return;
    }

    var session = ShellSession.start(allocator) catch |err| {
        const message = try std.fmt.allocPrint(allocator, "Error: {s}\r\n", .{@errorName(err)});
        defer allocator.free(message);
        try ws.writeText(message);
        return;
    };
    var output_state: LegacyOutputState = .{};
    var out_thread: ?std.Thread = null;
    defer {
        session.closeInput();
        session.closeProcess();
        ws.shutdown();
        output_state.stop.store(true, .release);
        if (out_thread) |thread| {
            if (builtin.os.tag == .windows) {
                // A cancel can miss the read if the worker has passed its stop check.
                while (!output_state.done.load(.acquire)) {
                    cancelLegacyOutputRead(thread);
                    compat.sleep(1 * std.time.ns_per_ms);
                }
            }
            thread.join();
        }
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

const ShellSession = struct {
    input: std.Io.File,
    output: std.Io.File,
    pid: if (builtin.os.tag == .windows) compat.WindowsProcessHandles else std.posix.pid_t,

    fn start(allocator: std.mem.Allocator) !ShellSession {
        if (builtin.os.tag == .linux or builtin.os.tag == .macos) return startZigPty(allocator);
        if (builtin.os.tag == .freebsd) return startBsdPty(allocator);
        return startPipeFallback(allocator);
    }

    fn closeForced(self: *ShellSession) void {
        self.closeProcess();
        self.closeInput();
        self.output.close(std.Options.debug_io);
    }

    fn closeInput(self: *ShellSession) void {
        if (self.input.handle != self.output.handle) self.input.close(std.Options.debug_io);
    }

    /// Do not enqueue an exit command into a backpressured terminal before
    /// signalling the process; that can prevent cleanup from ever starting.
    fn closeProcess(self: *ShellSession) void {
        if (builtin.os.tag == .windows) {
            if (!compat.waitWindowsProcess(self.pid.process, 2000)) {
                compat.terminateWindowsProcess(self.pid.process, 1);
                _ = compat.waitWindowsProcess(self.pid.process, 3000);
            }
            compat.closeWindowsProcessHandles(&self.pid);
        } else {
            _ = std.posix.kill(-self.pid, std.posix.SIG.TERM) catch {
                _ = std.posix.kill(self.pid, std.posix.SIG.TERM) catch {};
            };
            const deadline = compat.milliTimestamp() + 5000;
            while (compat.milliTimestamp() < deadline) {
                const result = compat.waitPid(self.pid, childNoHangFlag()) catch break;
                if (result.pid != 0) break;
                compat.sleep(50 * std.time.ns_per_ms);
            } else {
                _ = std.posix.kill(-self.pid, std.posix.SIG.KILL) catch {
                    _ = std.posix.kill(self.pid, std.posix.SIG.KILL) catch {};
                };
                _ = compat.waitPid(self.pid, 0) catch {};
            }
        }
    }

    fn writeInput(self: *ShellSession, bytes: []const u8) !void {
        if (builtin.os.tag != .windows and self.input.handle == self.output.handle) {
            try writeUnixFdAll(self.input.handle, bytes);
            return;
        }
        try self.input.writeStreamingAll(std.Options.debug_io, bytes);
    }

    fn resize(self: *ShellSession, cols: u16, rows: u16) !void {
        if (cols == 0 or rows == 0) return;
        if (builtin.os.tag == .linux or builtin.os.tag == .macos) {
            try zigpty.resize(self.output.handle, cols, rows, 0, 0);
            return;
        }
        if (builtin.os.tag == .freebsd) {
            var wsz = std.posix.winsize{ .row = rows, .col = cols, .xpixel = 0, .ypixel = 0 };
            const rc = ioctl(self.output.handle, tiocswinszRequest(), @intFromPtr(&wsz));
            if (std.posix.errno(rc) != .SUCCESS) return error.ResizeFailed;
            return;
        }
        if (builtin.os.tag == .windows) return;
        var buf: [64]u8 = undefined;
        const cmd = try std.fmt.bufPrint(&buf, "stty cols {d} rows {d}\n", .{ cols, rows });
        try self.writeInput(cmd);
    }
};

fn startZigPty(allocator: std.mem.Allocator) !ShellSession {
    const shell_path = try shellPathAlloc(allocator);
    defer allocator.free(shell_path);
    const shell = try allocator.dupeZ(u8, shell_path);
    defer allocator.free(shell);
    const prelude = try allocator.dupeZ(u8, posix_motd_command);
    defer allocator.free(prelude);
    const cwd = try terminalCwdAlloc(allocator);
    defer allocator.free(cwd);
    const cwd_z = try allocator.dupeZ(u8, cwd);
    defer allocator.free(cwd_z);
    var env_arena = std.heap.ArenaAllocator.init(allocator);
    defer env_arena.deinit();
    var env_map = try compat.currentEnvMap(env_arena.allocator());
    try env_map.put("TERM", "xterm-256color");
    try env_map.put("LANG", "C.UTF-8");
    try env_map.put("LC_ALL", "C.UTF-8");
    const envp = try env_map.createPosixBlock(env_arena.allocator(), .{});
    var argv = [_:null]?[*:0]const u8{
        "sh",
        "-c",
        prelude.ptr,
        "komari-motd",
        shell.ptr,
    };
    const result = try zigpty.forkPty(.{
        .file = posix_motd_shell,
        .argv = &argv,
        .envp = envp.slice.ptr,
        .cwd = cwd_z.ptr,
        .cols = 80,
        .rows = 24,
        .use_utf8 = true,
    });
    const pty_file = std.Io.File{ .handle = result.fd, .flags = .{ .nonblocking = false } };
    return finishZigPty(pty_file, result.pid, compat.waitPid);
}

pub const finishZigPtyForTest = finishZigPty;

fn finishZigPty(pty_file: std.Io.File, pid: std.posix.pid_t, comptime wait_pid: anytype) !ShellSession {
    errdefer pty_file.close(std.Options.debug_io);
    compat.sleep(50 * std.time.ns_per_ms);
    const wait_result = wait_pid(pid, childNoHangFlag()) catch return error.ShellExitedEarly;
    if (wait_result.pid != 0) return error.ShellExitedEarly;
    return .{ .input = pty_file, .output = pty_file, .pid = pid };
}

fn startBsdPty(allocator: std.mem.Allocator) !ShellSession {
    const shell_path = try shellPathAlloc(allocator);
    defer allocator.free(shell_path);
    const shell = try allocator.dupeZ(u8, shell_path);
    defer allocator.free(shell);
    const prelude = try allocator.dupeZ(u8, posix_motd_command);
    defer allocator.free(prelude);
    var env_arena = std.heap.ArenaAllocator.init(allocator);
    defer env_arena.deinit();
    var env_map = try compat.currentEnvMap(env_arena.allocator());
    try env_map.put("TERM", "xterm-256color");
    try env_map.put("LANG", "C.UTF-8");
    try env_map.put("LC_ALL", "C.UTF-8");
    const env = try env_map.createPosixBlock(env_arena.allocator(), .{});

    var master_fd: c_int = -1;
    var slave_fd: c_int = -1;
    var initial_size = std.posix.winsize{ .row = 24, .col = 80, .xpixel = 0, .ypixel = 0 };
    if (openpty(&master_fd, &slave_fd, null, null, &initial_size) != 0) return error.PtyOpenFailed;
    var master: ?std.posix.fd_t = @intCast(master_fd);
    var slave: ?std.posix.fd_t = @intCast(slave_fd);
    errdefer if (master) |fd| compat.closeFd(fd);
    errdefer if (slave) |fd| compat.closeFd(fd);

    const pid = try compat.fork();
    if (pid == 0) {
        _ = compat.setsid() catch {};
        _ = ioctl(slave.?, tiocscttyRequest(), @as(c_int, 0));
        compat.dup2(slave.?, std.posix.STDIN_FILENO) catch std.process.exit(127);
        compat.dup2(slave.?, std.posix.STDOUT_FILENO) catch std.process.exit(127);
        compat.dup2(slave.?, std.posix.STDERR_FILENO) catch std.process.exit(127);
        if (slave.? > 2) compat.closeFd(slave.?);
        compat.closeFd(master.?);
        var argv = [_:null]?[*:0]const u8{
            "sh",
            "-c",
            prelude.ptr,
            "komari-motd",
            shell.ptr,
        };
        compat.execveZ(posix_motd_shell, &argv, env.slice.ptr) catch std.process.exit(127);
    }

    compat.closeFd(slave.?);
    slave = null;
    const pty_file = std.Io.File{ .handle = master.?, .flags = .{ .nonblocking = false } };
    compat.sleep(50 * std.time.ns_per_ms);
    const result = compat.waitPid(pid, childNoHangFlag()) catch return error.ShellExitedEarly;
    if (result.pid != 0) {
        return error.ShellExitedEarly;
    }
    master = null;
    return .{ .input = pty_file, .output = pty_file, .pid = pid };
}

fn childNoHangFlag() u32 {
    return if (builtin.os.tag == .linux) std.os.linux.W.NOHANG else std.c.W.NOHANG;
}

fn startPipeFallback(allocator: std.mem.Allocator) !ShellSession {
    if (builtin.os.tag == .windows) return startWindowsPipeFallback(allocator);

    const shell = try shellPathFallbackAlloc(allocator);
    defer allocator.free(shell);
    const env = try terminalEnv(allocator);
    defer {
        env.deinit();
        allocator.destroy(env);
    }
    const cwd = try terminalCwdAlloc(allocator);
    defer allocator.free(cwd);
    const argv = &.{ "script", "-q", "-c", shell, "/dev/null" };
    const io = compat.io();
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .environ_map = env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    if (child.stdin == null or child.stdout == null) {
        child.kill(io);
        return error.ShellPipeFailed;
    }
    return .{
        .input = child.stdin.?,
        .output = child.stdout.?,
        .pid = child.id orelse return error.ShellPipeFailed,
    };
}

fn startWindowsPipeFallback(allocator: std.mem.Allocator) !ShellSession {
    const cwd = try terminalCwdAlloc(allocator);
    defer allocator.free(cwd);
    const child = try compat.spawnWindowsPiped(allocator, &.{ "powershell.exe", "-NoLogo" }, cwd);
    return .{
        .input = child.stdin,
        .output = child.stdout,
        .pid = child.process,
    };
}

fn tiocswinszRequest() c_ulong {
    return switch (builtin.os.tag) {
        .freebsd, .macos => 0x80087467,
        else => @intCast(std.posix.T.IOCSWINSZ),
    };
}

fn tiocscttyRequest() c_ulong {
    return switch (builtin.os.tag) {
        .freebsd, .macos => 0x20007461,
        else => @intCast(std.posix.T.IOCSCTTY),
    };
}

pub const shellPathFallbackAllocForTest = shellPathFallbackAlloc;

fn shellPathFallbackAlloc(allocator: std.mem.Allocator) ![]const u8 {
    if (compat.getEnvVarOwned(allocator, "SHELL")) |value| {
        if (value.len != 0) return value;
        allocator.free(value);
    } else |err| {
        if (err != error.EnvironmentVariableMissing) return err;
    }
    return allocator.dupe(u8, "/bin/sh");
}

fn shellPathAlloc(allocator: std.mem.Allocator) ![]const u8 {
    if (compat.getEnvVarOwned(allocator, "HOME")) |home| {
        defer allocator.free(home);
        if (passwdShellForHome(allocator, home)) |shell| {
            if (isExecutable(shell)) return shell;
            allocator.free(shell);
        } else |_| {}
    } else |_| {}

    const candidates = [_][]const u8{ "/bin/zsh", "/usr/bin/zsh", "/bin/bash", "/usr/bin/bash", "/bin/sh", "/usr/bin/sh" };
    for (&candidates) |candidate| {
        if (isExecutable(candidate)) return allocator.dupe(u8, candidate);
    }
    return error.NoSupportedShell;
}

fn passwdShellForHome(allocator: std.mem.Allocator, home: []const u8) ![]const u8 {
    const bytes = try compat.readFileAlloc(allocator, "/etc/passwd", 1024 * 1024);
    defer allocator.free(bytes);
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, home) == null) continue;
        var fields = std.mem.splitScalar(u8, line, ':');
        var idx: usize = 0;
        while (fields.next()) |field| : (idx += 1) {
            if (idx == 6 and field.len != 0) return allocator.dupe(u8, std.mem.trim(u8, field, " \t\r\n"));
        }
    }
    return error.NoSupportedShell;
}

fn isExecutable(path: []const u8) bool {
    const file = compat.openFile(path, .{}) catch return false;
    file.close(std.Options.debug_io);
    return true;
}

fn terminalEnv(allocator: std.mem.Allocator) !*std.process.Environ.Map {
    var env = try allocator.create(std.process.Environ.Map);
    env.* = if (builtin.os.tag == .windows) try compat.currentEnvMap(allocator) else compat.emptyEnvMap(allocator);
    if (builtin.os.tag != .windows) {
        try env.put("TERM", "xterm-256color");
        try env.put("LANG", "C.UTF-8");
        try env.put("LC_ALL", "C.UTF-8");
    }
    return env;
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

fn setInputNonblocking(fd: std.posix.fd_t) !void {
    const flags = std.c.fcntl(fd, std.posix.F.GETFL);
    if (flags < 0) return error.ShellInputConfigurationFailed;
    var updated: std.posix.O = @bitCast(@as(u32, @bitCast(flags)));
    updated.NONBLOCK = true;
    if (std.c.fcntl(fd, std.posix.F.SETFL, @as(c_int, @bitCast(updated))) < 0)
        return error.ShellInputConfigurationFailed;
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
    done: std.atomic.Value(bool) = .init(false),
};

pub const LegacyOutputStateForTest = LegacyOutputState;
pub const legacyPipeShellOutputForTest = legacyPipeShellOutput;
pub const cancelLegacyOutputReadForTest = cancelLegacyOutputRead;

fn cancelLegacyOutputRead(thread: std.Thread) void {
    _ = CancelSynchronousIo(thread.getHandle());
}

// Zig's threaded file reader retries external cancellations on std.Thread workers.
fn readWindowsSliceShort(file: windows.HANDLE, buffer: []u8) !usize {
    var len: windows.DWORD = undefined;
    if (ReadFile(file, buffer.ptr, @intCast(buffer.len), &len, null) == .FALSE)
        return error.ReadFailed;
    if (len == 0) return error.EndOfStream;
    return len;
}

fn legacyPipeShellOutput(from: std.Io.File, ws: *ws_client.Client, state: *LegacyOutputState) void {
    defer state.done.store(true, .release);
    var buffer: [4096]u8 = undefined;
    while (!state.stop.load(.acquire) and !ws.isClosed()) {
        const len = if (builtin.os.tag == .windows)
            readWindowsSliceShort(from.handle, &buffer) catch return
        else
            readAvailableOutput(from, &buffer) catch return;
        if (len != 0) ws.writeBinary(buffer[0..len]) catch return;
    }
}

fn terminalCwdAlloc(allocator: std.mem.Allocator) ![]u8 {
    if (builtin.os.tag == .windows) {
        const exe = compat.selfExePathAlloc(allocator) catch return allocator.dupe(u8, ".");
        defer allocator.free(exe);
        return allocator.dupe(u8, std.fs.path.dirname(exe) orelse ".");
    }
    if (compat.getEnvVarOwned(allocator, "HOME")) |home| {
        if (home.len != 0) return home;
        allocator.free(home);
    } else |_| {}
    return allocator.dupe(u8, "/");
}

fn writeUnixFdAll(fd: std.posix.fd_t, bytes: []const u8) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const written = compat.writeFdOnce(fd, bytes[offset..]) catch |err| switch (err) {
            error.Interrupted => continue,
            else => return err,
        };
        offset += written;
    }
}

test "terminal recovery lease only resets on browser activity" {
    var state: SessionState = .{};
    state.beginRetentionAt(1_000);
    state.beginRetentionAt(3_000);
    try std.testing.expectEqual(@as(i64, 301_000), state.deadline());
    try std.testing.expect(state.markActiveAt(3_001));
    state.beginRetentionAt(4_000);
    try std.testing.expectEqual(@as(i64, 304_000), state.deadline());
    try std.testing.expect(!state.expire(303_999));
    try std.testing.expect(!state.markActiveAt(304_000));
    try std.testing.expect(state.expire(304_000));
    try std.testing.expect(!state.markActiveAt(304_001));
}
