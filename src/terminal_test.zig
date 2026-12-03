const std = @import("std");
const terminal = @import("terminal/terminal.zig");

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

test "terminal disabled message instructs explicit opt-in" {
    const msg = terminal.startDisabledMessage();
    try std.testing.expect(std.mem.indexOf(u8, msg, "disabled") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "--enable-web-ssh") != null);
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
