//! Platform shell startup, PTY ownership and pipe cleanup.
const std = @import("std");
const builtin = @import("builtin");
const compat = @import("compat");
const zigpty = if (builtin.os.tag == .linux or builtin.os.tag == .macos) @import("zigpty") else struct {};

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

pub var starts_for_test = std.atomic.Value(usize).init(0);

pub const ShellSession = struct {
    input: std.Io.File,
    output: std.Io.File,
    pid: if (builtin.os.tag == .windows) compat.WindowsProcessHandles else std.posix.pid_t,

    pub fn start(allocator: std.mem.Allocator) !ShellSession {
        if (builtin.is_test) _ = starts_for_test.fetchAdd(1, .monotonic);
        if (builtin.os.tag == .linux or builtin.os.tag == .macos) return startZigPty(allocator);
        if (builtin.os.tag == .freebsd) return startBsdPty(allocator);
        return startPipeFallback(allocator);
    }

    pub fn closeForced(self: *ShellSession) void {
        self.closeProcess();
        self.closeInput();
        self.output.close(std.Options.debug_io);
    }

    pub fn closeInput(self: *ShellSession) void {
        if (self.input.handle != self.output.handle) self.input.close(std.Options.debug_io);
    }

    /// Do not enqueue an exit command into a backpressured terminal before
    /// signalling the process; that can prevent cleanup from ever starting.
    pub fn closeProcess(self: *ShellSession) void {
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

    pub fn writeInput(self: *ShellSession, bytes: []const u8) !void {
        if (builtin.os.tag != .windows and self.input.handle == self.output.handle) {
            try writeUnixFdAll(self.input.handle, bytes);
            return;
        }
        try self.input.writeStreamingAll(std.Options.debug_io, bytes);
    }

    pub fn resize(self: *ShellSession, cols: u16, rows: u16) !void {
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
    var argv = [_:null]?[*:0]const u8{ "sh", "-c", posix_motd_command, "komari-motd", shell.ptr };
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
        var argv = [_:null]?[*:0]const u8{ "sh", "-c", posix_motd_command, "komari-motd", shell.ptr };
        compat.execveZ(posix_motd_shell, &argv, env.slice.ptr) catch std.process.exit(127);
    }

    compat.closeFd(slave.?);
    slave = null;
    const pty_file = std.Io.File{ .handle = master.?, .flags = .{ .nonblocking = false } };
    master = null;
    return finishZigPty(pty_file, pid, compat.waitPid);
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
    const pid = child.id orelse return error.ShellPipeFailed;
    return .{ .input = child.stdin.?, .output = child.stdout.?, .pid = pid };
}

fn startWindowsPipeFallback(allocator: std.mem.Allocator) !ShellSession {
    const cwd = try terminalCwdAlloc(allocator);
    defer allocator.free(cwd);
    const child = try compat.spawnWindowsPiped(allocator, &.{ "powershell.exe", "-NoLogo" }, cwd);
    return .{ .input = child.stdin, .output = child.stdout, .pid = child.process };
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
    return passwdShellFromBytes(allocator, bytes, home);
}

pub const passwdShellFromBytesForTest = passwdShellFromBytes;

fn passwdShellFromBytes(allocator: std.mem.Allocator, bytes: []const u8, home: []const u8) ![]const u8 {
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

pub fn cancelLegacyOutputRead(thread: std.Thread) void {
    _ = CancelSynchronousIo(thread.getHandle());
}

// Zig's threaded file reader retries external cancellations on std.Thread workers.
pub fn readWindowsSliceShort(file: windows.HANDLE, buffer: []u8) !usize {
    var len: windows.DWORD = undefined;
    if (ReadFile(file, buffer.ptr, @intCast(buffer.len), &len, null) == .FALSE)
        return error.ReadFailed;
    if (len == 0) return error.EndOfStream;
    return len;
}

pub fn setInputNonblocking(fd: std.posix.fd_t) !void {
    const flags = std.c.fcntl(fd, std.posix.F.GETFL);
    if (flags < 0) return error.ShellInputConfigurationFailed;
    var updated: std.posix.O = @bitCast(@as(u32, @bitCast(flags)));
    updated.NONBLOCK = true;
    if (std.c.fcntl(fd, std.posix.F.SETFL, @as(c_int, @bitCast(updated))) < 0)
        return error.ShellInputConfigurationFailed;
}
