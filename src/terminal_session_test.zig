//! Passwd parsing and bounded Linux PTY sessions over a real loopback WebSocket.
const std = @import("std");
const builtin = @import("builtin");
const terminal = @import("terminal/terminal.zig");
const shell = @import("terminal/shell.zig");
const protocol = @import("terminal/protocol.zig");
const ws_client = @import("protocol/ws_client.zig");

test "passwd parser trims shell field six, skips empty shells and rejects missing homes" {
    const allocator = std.testing.allocator;
    const bytes = "other:x:1:1::/home/other:/bin/false\n" ++
        "empty:x:2:2::/home/test:\n" ++
        "test:x:3:3::/home/test: \t/bin/sh \t\r\n";
    const result = try shell.passwdShellFromBytesForTest(allocator, bytes, "/home/test");
    defer allocator.free(result);
    try std.testing.expectEqualStrings("/bin/sh", result);
    try std.testing.expectError(error.NoSupportedShell, shell.passwdShellFromBytesForTest(allocator, bytes, "/home/missing"));
    try std.testing.expectError(error.NoSupportedShell, shell.passwdShellFromBytesForTest(allocator, "test:x:1:1::/home/test:\n", "/home/test"));
}

// These declarations are analyzed only after the platform guards in the tests.
const linux = std.os.linux;
const timeout_ms = 10_000;

fn nowMs() i64 {
    return std.Io.Timestamp.now(std.testing.io, .awake).toMilliseconds();
}

fn checked(rc: usize) !usize {
    return switch (linux.errno(rc)) {
        .SUCCESS => rc,
        .INTR => error.Interrupted,
        .AGAIN => error.SocketTimeout,
        else => error.SocketFailed,
    };
}

fn setTimeouts(fd: i32) !void {
    // SO_*TIMEO use the kernel's long/long ABI, including on 32-bit Linux.
    const tv = extern struct { sec: c_long, usec: c_long }{ .sec = 5, .usec = 0 };
    inline for (.{ linux.SO.RCVTIMEO, linux.SO.SNDTIMEO }) |option| {
        _ = try checked(linux.setsockopt(fd, linux.SOL.SOCKET, option, std.mem.asBytes(&tv).ptr, @sizeOf(@TypeOf(tv))));
    }
}

const Listener = struct {
    fd: i32,
    port: u16,

    fn init() !Listener {
        const fd: i32 = @intCast(try checked(linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0)));
        errdefer _ = linux.close(fd);
        try setTimeouts(fd);
        var address: linux.sockaddr.in = .{ .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
        _ = try checked(linux.bind(fd, @ptrCast(&address), @sizeOf(@TypeOf(address))));
        _ = try checked(linux.listen(fd, 2));
        var size: linux.socklen_t = @sizeOf(@TypeOf(address));
        _ = try checked(linux.getsockname(fd, @ptrCast(&address), &size));
        return .{ .fd = fd, .port = std.mem.bigToNative(u16, address.port) };
    }

    fn deinit(self: Listener) void {
        _ = linux.close(self.fd);
    }

    fn accept(self: Listener) !Connection {
        const fd: i32 = @intCast(try checked(linux.accept4(self.fd, null, null, linux.SOCK.CLOEXEC)));
        errdefer _ = linux.close(fd);
        try setTimeouts(fd);
        return .{ .fd = fd };
    }
};

const Frame = struct {
    opcode: u8,
    data: [16 * 1024]u8 = undefined,
    len: usize,

    fn payload(self: *const Frame) []const u8 {
        return self.data[0..self.len];
    }
};

const Connection = struct {
    fd: i32,

    fn close(self: *Connection) void {
        if (self.fd < 0) return;
        _ = linux.close(self.fd);
        self.fd = -1;
    }

    fn cleanup(self: *Connection) void {
        if (self.fd < 0) return;
        self.send(1, protocol.terminate_message) catch {};
        self.close();
    }

    fn writeAll(self: Connection, bytes: []const u8) !void {
        const deadline = nowMs() + timeout_ms;
        var offset: usize = 0;
        while (offset < bytes.len) {
            if (nowMs() >= deadline) return error.SocketTimeout;
            const n = checked(linux.sendto(self.fd, bytes[offset..].ptr, bytes.len - offset, linux.MSG.NOSIGNAL, null, 0)) catch |err| {
                if (err == error.Interrupted) continue;
                return err;
            };
            if (n == 0) return error.EndOfStream;
            offset += n;
        }
    }

    fn readAll(self: Connection, bytes: []u8) !void {
        const deadline = nowMs() + timeout_ms;
        var offset: usize = 0;
        while (offset < bytes.len) {
            if (nowMs() >= deadline) return error.SocketTimeout;
            const n = checked(linux.recvfrom(self.fd, bytes[offset..].ptr, bytes.len - offset, 0, null, null)) catch |err| {
                if (err == error.Interrupted) continue;
                return err;
            };
            if (n == 0) return error.EndOfStream;
            offset += n;
        }
    }

    fn upgrade(self: Connection, reject: bool) !void {
        var request: [8192]u8 = undefined;
        var len: usize = 0;
        const deadline = nowMs() + timeout_ms;
        while (len < request.len) {
            if (nowMs() >= deadline) return error.SocketTimeout;
            try self.readAll(request[len..][0..1]);
            len += 1;
            if (std.mem.endsWith(u8, request[0..len], "\r\n\r\n")) break;
        } else return error.HeadersTooLong;
        if (reject) return self.writeAll("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
        var lines = std.mem.splitSequence(u8, request[0..len], "\r\n");
        var key: ?[]const u8 = null;
        while (lines.next()) |line| {
            const header = "Sec-WebSocket-Key:";
            if (std.ascii.startsWithIgnoreCase(line, header)) key = std.mem.trim(u8, line[header.len..], " \t");
        }
        var hash = std.crypto.hash.Sha1.init(.{});
        hash.update(key orelse return error.MissingWebSocketKey);
        hash.update("258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
        var digest: [20]u8 = undefined;
        hash.final(&digest);
        var encoded: [28]u8 = undefined;
        const accept = std.base64.standard.Encoder.encode(&encoded, &digest);
        var response: [256]u8 = undefined;
        try self.writeAll(try std.fmt.bufPrint(&response, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n", .{accept}));
    }

    fn send(self: Connection, opcode: u8, bytes: []const u8) !void {
        if (bytes.len > 125) return error.TestFrameTooLarge;
        const header = [2]u8{ 0x80 | opcode, @intCast(bytes.len) };
        try self.writeAll(&header);
        try self.writeAll(bytes);
    }

    fn sendInput(self: Connection, command: []const u8) !void {
        const bytes = try std.json.Stringify.valueAlloc(std.testing.allocator, .{ .type = "input", .input = command }, .{});
        defer std.testing.allocator.free(bytes);
        try self.send(1, bytes);
    }

    fn receive(self: Connection) !Frame {
        var header: [2]u8 = undefined;
        try self.readAll(&header);
        try std.testing.expect(header[0] & 0x80 != 0);
        try std.testing.expect(header[1] & 0x80 != 0);
        var len: u64 = header[1] & 0x7f;
        if (len == 126) {
            var ext: [2]u8 = undefined;
            try self.readAll(&ext);
            len = std.mem.readInt(u16, &ext, .big);
        } else if (len == 127) {
            var ext: [8]u8 = undefined;
            try self.readAll(&ext);
            len = std.mem.readInt(u64, &ext, .big);
        }
        var frame: Frame = .{ .opcode = header[0] & 0x0f, .len = 0 };
        if (len > frame.data.len or len > ws_client.max_frame_payload_bytes) return error.TestFrameTooLarge;
        frame.len = @intCast(len);
        var mask: [4]u8 = undefined;
        try self.readAll(&mask);
        try self.readAll(frame.data[0..frame.len]);
        for (frame.data[0..frame.len], 0..) |*byte, i| byte.* ^= mask[i % 4];
        if (frame.opcode == 9) try self.send(10, frame.payload());
        return frame;
    }

    fn waitOpcode(self: Connection, opcode: u8) !Frame {
        const deadline = nowMs() + timeout_ms;
        while (nowMs() < deadline) {
            const frame = try self.receive();
            if (frame.opcode == opcode) return frame;
        }
        return error.SocketTimeout;
    }
};

const Output = struct {
    bytes: [64 * 1024]u8 = undefined,
    len: usize = 0,

    fn add(self: *Output, frame: *const Frame) !void {
        if (frame.opcode != 2) return;
        if (frame.len > self.bytes.len - self.len) return error.TestOutputTooLarge;
        @memcpy(self.bytes[self.len..][0..frame.len], frame.payload());
        self.len += frame.len;
    }

    fn contains(self: *const Output, needle: []const u8) bool {
        return std.mem.indexOf(u8, self.bytes[0..self.len], needle) != null;
    }

    fn wait(self: *Output, conn: Connection, needles: []const []const u8) !void {
        const deadline = nowMs() + timeout_ms;
        while (nowMs() < deadline) {
            var complete = true;
            for (needles) |needle| complete = complete and self.contains(needle);
            if (complete) return;
            const frame = try conn.receive();
            try self.add(&frame);
        }
        return error.SocketTimeout;
    }
};

const Session = struct {
    endpoint: []const u8,
    id: []const u8,
    done: std.atomic.Value(bool) = .init(false),
    failure: ?anyerror = null,
    joined: bool = false,

    fn run(self: *Session) void {
        defer self.done.store(true, .release);
        const cfg = .{ .endpoint = self.endpoint, .token = "test", .disable_web_ssh = false, .ignore_unsafe_cert = false, .custom_dns = "", .cf_access_client_id = "", .cf_access_client_secret = "", .ws_write_timeout_ms = @as(u64, 5_000) };
        terminal.startSession(std.heap.page_allocator, cfg, self.id) catch |err| {
            self.failure = err;
        };
    }

    fn join(self: *Session, thread: std.Thread) void {
        if (self.joined) return;
        const deadline = nowMs() + timeout_ms;
        while (!self.done.load(.acquire)) {
            if (nowMs() >= deadline) @panic("terminal session did not stop within 10 seconds");
            std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake) catch {};
        }
        thread.join();
        self.joined = true;
    }

    fn check(self: *Session) !void {
        if (self.failure) |err| return err;
        try std.testing.expect(!terminal.requestActiveForTest(self.id));
    }
};

test "Linux interactive PTY resize heartbeat ping pong and retained reconnect" {
    if (builtin.os.tag != .linux) return;
    const listener = try Listener.init();
    defer listener.deinit();
    var endpoint: [64]u8 = undefined;
    var session: Session = .{ .endpoint = try std.fmt.bufPrint(&endpoint, "http://127.0.0.1:{d}", .{listener.port}), .id = "pty-reconnect" };
    const worker = try std.Thread.spawn(.{}, Session.run, .{&session});
    defer session.join(worker);
    var first = try listener.accept();
    defer first.cleanup();
    try first.upgrade(false);
    try first.send(9, "server-ping");
    const pong = try first.waitOpcode(10);
    try std.testing.expectEqualStrings("server-ping", pong.payload());
    try first.send(10, "server-pong");
    try first.send(1, "{\"type\":\"ready\"}");
    try first.send(1, "{\"type\":\"heartbeat\",\"id\":\"hb-1\"}");
    const heartbeat = try first.waitOpcode(1);
    const reply = try std.json.parseFromSlice(struct { type: []const u8, id: []const u8 }, std.testing.allocator, heartbeat.payload(), .{});
    defer reply.deinit();
    try std.testing.expectEqualStrings("heartbeat", reply.value.type);
    try std.testing.expectEqualStrings("hb-1", reply.value.id);
    try first.send(1, "{\"type\":\"resize\",\"cols\":120,\"rows\":40}");
    try first.sendInput("KEEP_VAR=alive77; printf 'OUT1_%s\\n' \"$KEEP_VAR\"; printf 'SIZE_'; stty size\n");
    try first.send(2, "printf 'BIN1_%s\n' OK\n");
    var output: Output = .{};
    try output.wait(first, &.{ "OUT1_alive77", "BIN1_OK", "SIZE_40 120" });
    try first.send(1, "{\"type\":\"abort\"}");
    first.close();
    var second = try listener.accept();
    defer second.cleanup();
    try second.upgrade(false);
    try second.send(1, "printf 'OUT2_%s\n' \"$KEEP_VAR\"\n");
    output = .{};
    try output.wait(second, &.{"OUT2_alive77"});
    try second.send(1, protocol.terminate_message);
    session.join(worker);
    try session.check();
}

test "Linux HTTP 403 upgrade rejection never starts a shell" {
    if (builtin.os.tag != .linux) return;
    const listener = try Listener.init();
    defer listener.deinit();
    var endpoint: [64]u8 = undefined;
    var session: Session = .{ .endpoint = try std.fmt.bufPrint(&endpoint, "http://127.0.0.1:{d}", .{listener.port}), .id = "pty-forbidden" };
    const before = shell.starts_for_test.load(.monotonic);
    const worker = try std.Thread.spawn(.{}, Session.run, .{&session});
    defer session.join(worker);
    var conn = try listener.accept();
    defer conn.close();
    try conn.upgrade(true);
    conn.close();
    session.join(worker);
    try session.check();
    try std.testing.expectEqual(before, shell.starts_for_test.load(.monotonic));
}

test "Linux natural shell exit pumps output before terminate" {
    if (builtin.os.tag != .linux) return;
    const listener = try Listener.init();
    defer listener.deinit();
    var endpoint: [64]u8 = undefined;
    var session: Session = .{ .endpoint = try std.fmt.bufPrint(&endpoint, "http://127.0.0.1:{d}", .{listener.port}), .id = "pty-natural-exit" };
    const worker = try std.Thread.spawn(.{}, Session.run, .{&session});
    defer session.join(worker);
    var conn = try listener.accept();
    defer conn.cleanup();
    try conn.upgrade(false);
    const command = "exec sh -c 'printf NATURAL_%s EXIT_OK; exit 0'\n";
    try std.testing.expect(!protocol.isCloseInput(.{ .raw = command }));
    try conn.send(1, command);
    var output: Output = .{};
    const deadline = nowMs() + timeout_ms;
    while (true) {
        if (nowMs() >= deadline) return error.SocketTimeout;
        const frame = try conn.receive();
        try output.add(&frame);
        if (frame.opcode == 1 and std.mem.eql(u8, frame.payload(), protocol.terminate_message)) {
            try std.testing.expect(output.contains("NATURAL_EXIT_OK"));
            break;
        }
    }
    session.join(worker);
    try session.check();
}
