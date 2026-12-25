const std = @import("std");
const builtin = @import("builtin");
const compat = @import("compat");
const terminal = @import("terminal/terminal.zig");
const ws_client = @import("protocol/ws_client.zig");

const windows = std.os.windows;
extern "kernel32" fn CreatePipe(
    read: *windows.HANDLE,
    write: *windows.HANDLE,
    attributes: ?*windows.SECURITY_ATTRIBUTES,
    size: windows.DWORD,
) callconv(.winapi) windows.BOOL;

test "legacy terminal output stops while the pipe writer stays open" {
    const pipe = try legacyOutputTestPipe();
    const io = std.Options.debug_io;
    defer pipe[0].close(io);
    var ws: ws_client.Client = .{};
    var state: terminal.LegacyOutputStateForTest = .{};
    var worker: ?std.Thread = null;
    defer {
        // Release a stuck read on failure before joining the worker.
        pipe[1].close(io);
        if (worker) |thread| thread.join();
    }
    const thread = try std.Thread.spawn(
        .{},
        terminal.legacyPipeShellOutputForTest,
        .{ pipe[0], &ws, &state },
    );
    worker = thread;

    while (!state.started.load(.acquire)) std.Thread.yield() catch {};
    try std.testing.expect(!state.done.load(.acquire));
    state.stop.store(true, .release);
    const deadline_ms = compat.monotonicMilliTimestamp() + 1000;
    while (!state.done.load(.acquire) and compat.monotonicMilliTimestamp() < deadline_ms) {
        if (builtin.os.tag == .windows) terminal.cancelLegacyOutputReadForTest(thread);
        std.Thread.yield() catch {};
    }
    try std.testing.expect(state.done.load(.acquire));
    thread.join();
    worker = null;
}

fn legacyOutputTestPipe() ![2]std.Io.File {
    const handles = if (builtin.os.tag == .windows) blk: {
        var pipe_handles: [2]windows.HANDLE = undefined;
        if (CreatePipe(&pipe_handles[0], &pipe_handles[1], null, 0) == .FALSE)
            return error.PipeCreationFailed;
        break :blk pipe_handles;
    } else try compat.pipe();
    return .{
        .{ .handle = handles[0], .flags = .{ .nonblocking = false } },
        .{ .handle = handles[1], .flags = .{ .nonblocking = false } },
    };
}

test "terminal formats heartbeat replies in the stack buffer" {
    var buffer: [256]u8 = undefined;
    const reply = try terminal.formatHeartbeatReply(std.testing.failing_allocator, &buffer, "42");
    try std.testing.expect(reply.ptr == buffer[0..].ptr);
    try std.testing.expectEqualStrings("{\"type\":\"heartbeat\",\"id\":\"42\"}", reply);
}

test "terminal JSON escapes heartbeat ids" {
    var buffer: [256]u8 = undefined;
    const reply = try terminal.formatHeartbeatReply(
        std.testing.failing_allocator,
        &buffer,
        "quote\" slash\\ newline\n",
    );
    try std.testing.expectEqualStrings(
        "{\"type\":\"heartbeat\",\"id\":\"quote\\\" slash\\\\ newline\\n\"}",
        reply,
    );
}

test "terminal allocates heartbeat replies that exceed the stack buffer" {
    const allocator = std.testing.allocator;
    const id = "x" ** 257;
    var buffer: [256]u8 = undefined;
    const reply = try terminal.formatHeartbeatReply(allocator, &buffer, id);
    defer if (reply.ptr != buffer[0..].ptr) allocator.free(reply);
    try std.testing.expect(reply.ptr != buffer[0..].ptr);
    try std.testing.expectEqualStrings("{\"type\":\"heartbeat\",\"id\":\"" ++ id ++ "\"}", reply);
}

test "terminal parses raw, control and close inputs" {
    const allocator = std.testing.allocator;
    const cases = [_]struct {
        bytes: []const u8,
        input: terminal.Input,
        closes: bool = false,
    }{
        .{ .bytes = "hello\n", .input = .{ .raw = "hello\n" } },
        .{ .bytes = "", .input = .{ .raw = "" } },
        .{ .bytes = "{\"type\":", .input = .{ .raw = "{\"type\":" } },
        .{ .bytes = "[]", .input = .{ .raw = "[]" } },
        .{ .bytes = "42", .input = .{ .raw = "42" } },
        .{ .bytes = " exit\r\n", .input = .{ .raw = " exit\r\n" }, .closes = true },
        .{ .bytes = "\x04", .input = .{ .raw = "\x04" }, .closes = true },
        .{ .bytes = "{\"type\":\"future_control\"}", .input = .ignored },
        .{ .bytes = "{\"type\":\"input\"}", .input = .ignored },
        .{ .bytes = "{\"type\":\"input\",\"input\":3}", .input = .ignored },
        .{ .bytes = "{\"type\":\"input\",\"input\":\"ls\\n\"}", .input = .{ .input = "ls\n" } },
        .{
            .bytes = "{\"type\":\"input\",\"input\":\"logout\\n\"}",
            .input = .{ .input = "logout\n" },
            .closes = true,
        },
        .{
            .bytes = "{\"type\":\"resize\",\"cols\":120,\"rows\":40}",
            .input = .{ .resize = .{ .cols = 120, .rows = 40 } },
        },
        .{
            .bytes = "{\"type\":\"resize\",\"rows\":40}",
            .input = .{ .resize = .{ .cols = 0, .rows = 40 } },
        },
        .{
            .bytes = "{\"type\":\"resize\",\"cols\":0,\"rows\":40}",
            .input = .{ .resize = .{ .cols = 0, .rows = 40 } },
        },
        .{
            .bytes = "{\"type\":\"resize\",\"cols\":-1,\"rows\":65536}",
            .input = .{ .resize = .{ .cols = 0, .rows = 0 } },
        },
        .{ .bytes = "{\"type\":\"heartbeat\"}", .input = .ready },
        .{
            .bytes = "{\"type\":\"heartbeat\",\"id\":\"probe\"}",
            .input = .{ .heartbeat = "probe" },
        },
        .{ .bytes = "{\"type\":\"abort\"}", .input = .abort },
        .{ .bytes = "{\"type\":\"terminate\"}", .input = .terminate, .closes = true },
        .{ .bytes = "{\"type\":\"close\"}", .input = .terminate, .closes = true },
    };
    for (cases) |case| {
        const input = terminal.parseInput(allocator, case.bytes);
        defer input.deinit(allocator);
        try std.testing.expectEqualDeep(case.input, input);
        try std.testing.expectEqual(case.closes, terminal.isCloseInput(input));
    }
}

test "terminal MOTD prelude always uses POSIX sh before the login shell" {
    // MOTD scripts must not be interpreted by zsh or another user-selected shell.
    try std.testing.expectEqualStrings("/bin/sh", terminal.posix_motd_shell);
    try std.testing.expect(std.mem.indexOf(u8, terminal.posix_motd_command, "exec \"$1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, terminal.posix_motd_command, "unsetopt") == null);
}

test "terminal disabled message points to the disable flag" {
    const msg = terminal.startDisabledMessage();
    try std.testing.expect(std.mem.indexOf(u8, msg, "disabled") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "--disable-web-ssh") != null);
}

test "terminal treats out-of-range resize dimensions independently" {
    const allocator = std.testing.allocator;
    const input = terminal.parseInput(allocator, "{\"type\":\"resize\",\"cols\":65536,\"rows\":65535}");
    defer input.deinit(allocator);
    try std.testing.expectEqual(.resize, std.meta.activeTag(input));
    try std.testing.expectEqual(@as(u16, 0), input.resize.cols);
    try std.testing.expectEqual(@as(u16, 65535), input.resize.rows);
}

test "pipe fallback returns an owned default shell and propagates OOM" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkFallbackShell, .{});
}

fn checkFallbackShell(allocator: std.mem.Allocator) !void {
    const shell = try terminal.shellPathFallbackAllocForTest(allocator);
    defer allocator.free(shell);
    try std.testing.expectEqualStrings("/bin/sh", shell);
}

test "PTY descriptor closes when waitPid fails" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = std.Options.debug_io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "pty-fd", .{});
    try std.testing.expectError(
        error.ShellExitedEarly,
        terminal.finishZigPtyForTest(file, 1, failPtyWait),
    );
    const rc = std.os.linux.fcntl(file.handle, std.os.linux.F.GETFD, 0);
    const errno: std.os.linux.E = @enumFromInt(-@as(isize, @bitCast(rc)));
    try std.testing.expectEqual(std.os.linux.E.BADF, errno);
}

fn failPtyWait(_: std.posix.pid_t, _: u32) error{NoChild}!@import("compat").WaitPidResult {
    return error.NoChild;
}

const sessions = @import("terminal/session_state.zig");
const http = @import("protocol/http.zig");
const net = @import("net");
const alloc = std.testing.allocator;

const Expiry = struct {
    state: *sessions.SessionState,
    snapshot: std.Io.Event = .unset,
    proceed: std.Io.Event = .unset,
    now: i64,
    expired: bool = false,

    fn run(self: *Expiry) void {
        const lease = self.state.retentionLease();
        self.snapshot.set(std.testing.io);
        self.proceed.waitUncancelable(std.testing.io);
        self.expired = self.state.expireGeneration(alloc, lease.gen, self.now);
    }
};

test "paused expiry cannot close a resumed and rearmed terminal" {
    for ([_]i64{ 299_999, 300_000, 300_001 }) |now| {
        var state: sessions.SessionState = .{};
        var first: ws_client.Client = .{};
        var second: ws_client.Client = .{};
        try std.testing.expect(state.attach(&first));
        state.beginRetentionAt(0, 300_000);
        state.beginRetentionAt(100, 300_000);
        try std.testing.expectEqualDeep(sessions.RetentionLease{ .gen = 1, .deadline = 300_000 }, state.retentionLease());
        try std.testing.expect(!state.expireGeneration(alloc, 1, 299_999));
        var expiry = Expiry{ .state = &state, .now = @max(now, 300_000) };
        const thread = try std.Thread.spawn(.{}, Expiry.run, .{&expiry});
        expiry.snapshot.waitUncancelable(std.testing.io);
        const allowed = state.canReconnectAt(now);
        const resumed = state.markActiveAt(now);
        const attached = resumed and state.attach(&second);
        if (attached) {
            state.detachIf(&first);
            state.beginRetentionAt(now, 300_000);
            // Even when the new deadline has elapsed, generation 1 cannot commit.
            expiry.now = now + 300_000;
        }
        expiry.proceed.set(std.testing.io);
        thread.join();
        try std.testing.expectEqual(now < 300_000, allowed);
        try std.testing.expectEqual(allowed, resumed);
        try std.testing.expectEqual(allowed, attached);
        try std.testing.expectEqual(!allowed, expiry.expired);
        if (allowed) {
            try std.testing.expectEqualDeep(sessions.RetentionLease{ .gen = 3, .deadline = 599_999 }, state.retentionLease());
            const ws = state.socket() orelse return error.MissingSocket;
            defer ws.release(alloc);
            try std.testing.expect(ws == &second and !ws.isClosed());
            try std.testing.expect(!state.finished.load(.acquire));
            try std.testing.expect(state.closeExplicit(alloc));
            try std.testing.expect(second.isClosed());
        } else try std.testing.expect(first.isClosed());
        try std.testing.expect(!state.closeExplicit(alloc));
        try std.testing.expect(!state.expireGeneration(alloc, 1, 600_000));
        try std.testing.expect(!state.attach(&second));
        try std.testing.expect(!state.markActiveAt(now));
        try std.testing.expect(state.socket() == null);
        try std.testing.expect(state.finished.load(.acquire));
        try std.testing.expectEqual(1, state.close_count);
        try std.testing.expectEqual(-1, state.retentionLease().deadline);
        try std.testing.expectEqual(1, first.refs.load(.acquire));
        try std.testing.expectEqual(1, second.refs.load(.acquire));
    }
}

test "explicit close wins over an outstanding expiry" {
    var state: sessions.SessionState = .{};
    var socket: ws_client.Client = .{};
    try std.testing.expect(state.attach(&socket));
    state.beginRetentionAt(0, 300_000);
    var expiry = Expiry{ .state = &state, .now = 300_000 };
    const worker = try std.Thread.spawn(.{}, Expiry.run, .{&expiry});
    expiry.snapshot.waitUncancelable(std.testing.io);
    const closed = state.closeExplicit(alloc);
    expiry.proceed.set(std.testing.io);
    worker.join();
    try std.testing.expect(closed and !expiry.expired and socket.isClosed());
    try std.testing.expect(!state.closeExplicit(alloc));
    try std.testing.expectEqual(1, state.close_count);
}

test "request registry owns keys and releases them for reuse" {
    var registry: sessions.RequestRegistry = .{};
    var key = "alpha".*;
    try std.testing.expect(try registry.claim(alloc, &key));
    defer registry.release(alloc, "alpha");
    key[0] = 'X';
    try std.testing.expect(registry.isActive("alpha"));
    try std.testing.expect(!try registry.claim(alloc, "alpha"));
    try std.testing.expect(try registry.claim(alloc, &key));
    defer registry.release(alloc, &key);
    registry.release(alloc, "alpha");
    try std.testing.expect(!registry.isActive("alpha") and registry.isActive(&key));
    try std.testing.expect(try registry.claim(alloc, "alpha"));
}

test "request validation precedes registry and dial on every platform" {
    const io = std.testing.io;
    var listener = try net.initIp4(.{ 127, 0, 0, 1 }, 0).listen(io, .{});
    defer listener.deinit(io);
    var buf: [64]u8 = undefined;
    const endpoint = try std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}", .{listener.socket.address.getPort()});
    for ([_][]const u8{ "a" ** 256, "a-_.~1" }) |id| {
        try std.testing.expect(http.isSafeTerminalRequestId(id));
        const url = try http.terminalWsUrl(alloc, endpoint, "t", id);
        defer alloc.free(url);
        try std.testing.expectEqualStrings(id, url[url.len - id.len ..]);
    }
    for ([_][]const u8{ "", "   ", "\t\n", "a" ** 257, "id&x=1", "id?x=1" }) |id| {
        try std.testing.expect(!http.isSafeTerminalRequestId(id));
        try std.testing.expectError(error.InvalidTerminalRequestId, http.terminalWsUrl(alloc, endpoint, "t", id));
        for ([_]bool{ false, true }) |disabled| {
            const cfg = @import("config.zig").Config{ .endpoint = endpoint, .token = "t", .disable_web_ssh = disabled };
            try std.testing.expectError(error.InvalidTerminalRequestId, terminal.startSession(alloc, cfg, id));
            try std.testing.expect(!terminal.requestActiveForTest(id));
            try std.testing.expect(!try net.hasPendingConnectionForTest(&listener));
        }
    }
}

const DisabledPeer = struct {
    mode: enum { accept, reject, reset },
    attempts: usize = 0,
    accepts: usize = 0,
    upgraded: std.Io.Event = .unset,

    pub fn beforeWrite(self: *DisabledPeer, ws: *ws_client.Client) !void {
        try std.testing.expect(terminal.requestActiveForTest("disabled"));
        try std.testing.expectEqual(80, ws.raw.?.write_timeout_ms);
        if (builtin.os.tag == .linux) try std.testing.expectEqual(0, ws.raw.?.read_timeout_ms);
        self.attempts += 1;
        if (self.mode == .reset) {
            self.upgraded.set(std.testing.io);
            // Wait for the RST to reach the client before its first send.
            if (ws.raw.?.reader().takeByte()) |_| return error.UnexpectedData else |_| {}
        }
    }

    fn run(self: *DisabledPeer, listener: *std.Io.net.Server) !void {
        const io = std.testing.io;
        const stream = try listener.accept(io);
        self.accepts += 1;
        defer stream.close(io);
        var buf: [2048]u8 = undefined;
        var input = stream.reader(io, &buf);
        var nonce: [24]u8 = undefined;
        var found = false;
        while (true) {
            const line = try input.interface.takeDelimiterInclusive('\n');
            if (line.len == 2) break;
            const header = "Sec-WebSocket-Key: ";
            if (std.ascii.startsWithIgnoreCase(line, header)) {
                const key = std.mem.trim(u8, line[header.len..], " \r\n");
                if (key.len != nonce.len) return error.InvalidKey;
                @memcpy(&nonce, key);
                found = true;
            }
        }
        if (!found) return error.MissingKey;
        var output_buf: [512]u8 = undefined;
        var output = stream.writer(io, &output_buf);
        if (self.mode == .reject) {
            try output.interface.writeAll("HTTP/1.1 503 Unavailable\r\nContent-Length: 0\r\n\r\n");
            return output.interface.flush();
        }
        const accept = try ws_client.expectedAcceptForTest(alloc, &nonce);
        defer alloc.free(accept);
        try output.interface.print("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n", .{accept});
        try output.interface.flush();
        if (self.mode == .reset) {
            try self.upgraded.wait(io);
            if (builtin.os.tag == .windows) {
                const result = try io.operate(.{ .device_io_control = .{
                    .file = .{ .handle = stream.socket.handle, .flags = .{ .nonblocking = false } },
                    .code = windows.IOCTL.AFD.PARTIAL_DISCONNECT,
                    .in = @ptrCast(&windows.AFD.PARTIAL_DISCONNECT_INFO{
                        .DisconnectMode = .{ .ABORTIVE = true },
                        .Timeout = -1,
                    }),
                } });
                if (result.device_io_control.u.Status != .SUCCESS) return error.ResetFailed;
            } else {
                const linger = [2]c_int{ 1, 0 };
                try std.posix.setsockopt(stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.LINGER, std.mem.asBytes(&linger));
            }
            return;
        }
        var client: ws_client.Client = .{};
        defer client.read_pool.deinit(alloc);
        for ([_][]const u8{ terminal.startDisabledMessage(), @import("terminal/protocol.zig").terminate_message }) |expected| {
            const frame = try @import("protocol/ws_frame.zig").readFrameFromReader(&client, alloc, &input.interface);
            defer frame.deinit(&client, alloc);
            try std.testing.expectEqual(1, frame.opcode);
            try std.testing.expectEqualStrings(expected, frame.payload);
        }
        try std.testing.expectError(error.EndOfStream, input.interface.takeByte());
    }
};

test "disabled terminal dials once and never starts a shell on upgrade, rejection or reset" {
    const io = std.testing.io;
    const starts = &@import("terminal/shell.zig").starts_for_test;
    inline for (.{ .accept, .reject, .reset }) |mode| {
        var listener = try net.initIp4(.{ 127, 0, 0, 1 }, 0).listen(io, .{});
        defer listener.deinit(io);
        var buf: [64]u8 = undefined;
        var peer = DisabledPeer{ .mode = mode };
        const cfg = .{
            .endpoint = try std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}", .{listener.socket.address.getPort()}),
            .token = "t",
            .disable_web_ssh = true,
            .ignore_unsafe_cert = false,
            .custom_dns = "",
            .cf_access_client_id = "",
            .cf_access_client_secret = "",
            .timeout_ms = 1500,
            .ws_write_timeout_ms = 80,
            .probe = &peer,
        };
        const before = starts.load(.monotonic);
        var worker = try io.concurrent(DisabledPeer.run, .{ &peer, &listener });
        defer worker.cancel(io) catch {};
        const start = compat.monotonicMilliTimestamp();
        const result = terminal.startSession(alloc, cfg, "disabled");
        const elapsed = compat.monotonicMilliTimestamp() - start;
        switch (mode) {
            .accept => try result,
            .reject => {
                try std.testing.expectError(error.WebSocketHandshakeFailed, result);
                try std.testing.expect(elapsed < 2000);
            },
            .reset => try std.testing.expectError(error.WriteFailed, result),
            else => unreachable,
        }
        try worker.await(io);
        try std.testing.expectEqual(1, peer.accepts);
        try std.testing.expectEqual(before, starts.load(.monotonic));
        try std.testing.expectEqual(@as(usize, switch (mode) {
            .accept => 2,
            .reject => 0,
            .reset => 1,
            else => unreachable,
        }), peer.attempts);
        try std.testing.expect(!terminal.requestActiveForTest("disabled"));
        try std.testing.expect(!try net.hasPendingConnectionForTest(&listener));
    }
}
