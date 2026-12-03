const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");
const http = @import("http.zig");
const v2 = @import("v2.zig");
const compat = @import("compat");

pub const max_command_output_bytes: usize = 4 * 1024 * 1024;
const safe_command_path = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/opt/rocm/bin";

/// Remote command execution and task result upload helpers.
pub const CommandResult = struct {
    output: []const u8,
    exit_code: i32,

    pub fn deinit(self: CommandResult, allocator: std.mem.Allocator) void {
        allocator.free(self.output);
    }
};

pub fn allocTaskResultJson(allocator: std.mem.Allocator, task_id: []const u8, result: []const u8, exit_code: i32, finished_at: []const u8) ![]const u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    try types.writeTaskResultJson(&out.writer, .{
        .task_id = task_id,
        .result = result,
        .exit_code = exit_code,
        .finished_at = finished_at,
    });
    return out.toOwnedSlice();
}

pub fn runCommandWithRunner(allocator: std.mem.Allocator, command: []const u8, runner: CommandRunner) ![]const u8 {
    const result = try runCommandDetailedWithRunner(allocator, command, runner);
    return result.output;
}

pub fn runCommandDetailed(allocator: std.mem.Allocator, command: []const u8) !CommandResult {
    if (command.len == 0) return .{ .output = try allocator.dupe(u8, "No command provided"), .exit_code = 0 };
    const result = if (builtin.os.tag == .windows)
        runCommandDetailedWindows(allocator, command)
    else
        runCommandDetailedPosix(allocator, command);
    return result catch |err| switch (err) {
        error.StreamTooLong => streamTooLongResult(allocator),
        else => err,
    };
}

fn streamTooLongResult(allocator: std.mem.Allocator) !CommandResult {
    return .{
        .output = try std.fmt.allocPrint(allocator, "Command output exceeded {d} bytes", .{max_command_output_bytes}),
        .exit_code = -1,
    };
}

fn runCommandDetailedWindows(allocator: std.mem.Allocator, command: []const u8) !CommandResult {
    const work_allocator = std.heap.page_allocator;
    const script_path = try createWindowsTaskScript(work_allocator, command);
    defer {
        compat.deleteFileAbsolute(script_path) catch {};
        work_allocator.free(script_path);
    }

    const io = std.Options.debug_io;
    var child = try compat.spawnWindowsInheritStdin(
        work_allocator,
        &.{ "powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", script_path },
        null,
    );
    defer child.stdout.close(io);
    defer compat.closeWindowsProcessHandles(&child.process);

    var child_reaped = false;
    errdefer if (!child_reaped) {
        compat.terminateWindowsProcess(child.process.process, 1);
        _ = compat.waitWindowsProcess(child.process.process, 2000);
    };

    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    var normalizer: CrlfNormalizer = .{};
    var total: usize = 0;
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = child.stdout.readStreaming(io, &.{&buf}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        try writeCommandOutputChunk(&out, &normalizer, &total, buf[0..n]);
    }
    try normalizer.finish(&out.writer);

    if (!compat.waitWindowsProcess(child.process.process, std.math.maxInt(u32))) return error.CommandFailed;
    child_reaped = true;
    const exit_code = try child.process.exitCode();
    return .{
        .output = try out.toOwnedSlice(),
        .exit_code = exit_code,
    };
}

fn runCommandDetailedPosix(allocator: std.mem.Allocator, command: []const u8) !CommandResult {
    const fds = try compat.pipe();
    var out_read: ?std.posix.fd_t = fds[0];
    var out_write: ?std.posix.fd_t = fds[1];
    defer if (out_read) |fd| compat.closeFd(fd);
    defer if (out_write) |fd| compat.closeFd(fd);

    const stdin_fds = try compat.pipe();
    var in_read: ?std.posix.fd_t = stdin_fds[0];
    var in_write: ?std.posix.fd_t = stdin_fds[1];
    defer if (in_read) |fd| compat.closeFd(fd);
    defer if (in_write) |fd| compat.closeFd(fd);

    const pid = try compat.fork();
    if (pid == 0) {
        compat.closeFd(out_read.?);
        compat.closeFd(in_write.?);
        compat.dup2(in_read.?, 0) catch std.process.exit(127);
        compat.dup2(out_write.?, 1) catch std.process.exit(127);
        compat.dup2(out_write.?, 2) catch std.process.exit(127);
        compat.closeFd(in_read.?);
        compat.closeFd(out_write.?);
        const shell: [:0]const u8 = "/bin/sh";
        const env_path: [:0]const u8 = "PATH=" ++ safe_command_path;
        const arg_s: [:0]const u8 = "-s";
        const argv = [_:null]?[*:0]const u8{ shell.ptr, arg_s.ptr };
        const envp = [_:null]?[*:0]const u8{env_path.ptr};
        compat.execveZ(shell.ptr, &argv, &envp) catch std.process.exit(127);
    }

    var child_reaped = false;
    errdefer if (!child_reaped) {
        compat.killChild(pid);
        _ = compat.waitPid(pid, 0) catch {};
    };

    compat.closeFd(in_read.?);
    in_read = null;
    compat.closeFd(out_write.?);
    out_write = null;

    const stdin_payload = try std.fmt.allocPrint(allocator, "PATH={s}; export PATH\n{s}\n", .{ safe_command_path, command });
    defer allocator.free(stdin_payload);
    try writeAllFd(in_write.?, stdin_payload);
    compat.closeFd(in_write.?);
    in_write = null;

    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    var normalizer: CrlfNormalizer = .{};
    var total: usize = 0;
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = try std.posix.read(out_read.?, &buf);
        if (n == 0) break;
        try writeCommandOutputChunk(&out, &normalizer, &total, buf[0..n]);
    }
    try normalizer.finish(&out.writer);
    compat.closeFd(out_read.?);
    out_read = null;

    const waited = try compat.waitPid(pid, 0);
    child_reaped = true;
    return .{
        .output = try out.toOwnedSlice(),
        .exit_code = exitCodeFromStatus(waited.status),
    };
}

fn writeCommandOutputChunk(
    out: *std.Io.Writer.Allocating,
    normalizer: *CrlfNormalizer,
    total: *usize,
    chunk: []const u8,
) !void {
    total.* += chunk.len;
    if (total.* > max_command_output_bytes) return error.StreamTooLong;

    // Reserve space for raw bytes, including any CR held by the normalizer.
    const needed = out.writer.end + chunk.len + @intFromBool(normalizer.pending_cr);
    if (needed > out.writer.buffer.len) {
        const grown = @max(needed, @max(@as(usize, 8192), out.writer.buffer.len *| 2));
        try out.ensureTotalCapacityPrecise(@min(max_command_output_bytes, grown));
    }
    try normalizer.writeChunk(&out.writer, chunk);
}

pub const writeCommandOutputChunkForTest = writeCommandOutputChunk;

pub const CommandRunner = *const fn (std.mem.Allocator, *std.process.Environ.Map, []const u8) anyerror!std.process.RunResult;

pub fn runCommandDetailedWithRunner(allocator: std.mem.Allocator, command: []const u8, runner: CommandRunner) !CommandResult {
    if (command.len == 0) return .{ .output = try allocator.dupe(u8, "No command provided"), .exit_code = 0 };
    var env = if (builtin.os.tag == .windows) try compat.currentEnvMap(allocator) else compat.emptyEnvMap(allocator);
    defer env.deinit();
    if (builtin.os.tag != .windows) try env.put("PATH", safe_command_path);
    const result = runner(allocator, &env, command) catch |err| switch (err) {
        error.StreamTooLong => return streamTooLongResult(allocator),
        else => return err,
    };
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    const separator = if (result.stderr.len > 0) "\n" else "";
    const capacity = result.stdout.len + separator.len + result.stderr.len;
    var out = try std.Io.Writer.Allocating.initCapacity(allocator, capacity);
    defer out.deinit();
    var normalizer: CrlfNormalizer = .{};
    try normalizer.writeChunk(&out.writer, result.stdout);
    try normalizer.writeChunk(&out.writer, separator);
    try normalizer.writeChunk(&out.writer, result.stderr);
    try normalizer.finish(&out.writer);
    return .{
        .output = try out.toOwnedSlice(),
        .exit_code = exitCode(result.term),
    };
}

pub fn uploadExecResult(allocator: std.mem.Allocator, cfg: anytype, protocol_version: i32, task_id: []const u8, command: []const u8) !void {
    if (task_id.len == 0) return;
    const result = if (cfg.disable_web_ssh)
        try disabledRemoteControlResult(allocator)
    else
        runCommandDetailed(allocator, command) catch |err| try commandFailureResult(allocator, err);
    defer result.deinit(allocator);

    const finished = try utcNow(allocator);
    defer allocator.free(finished);
    if (protocol_version >= 2) {
        // Go agent 1.5+ / Komari 1.5+: agent.taskResult over POST /api/clients/v2/rpc.
        const rpc = try v2.allocTaskResultNotification(allocator, task_id, result.output, result.exit_code, finished);
        defer allocator.free(rpc);
        if (http.postV2Rpc(allocator, cfg, rpc)) |response| {
            allocator.free(response);
            return;
        } else |err| switch (err) {
            // Komari 1.2-1.4 speak v2 but reject agent.taskResult; they still serve the legacy endpoint.
            error.HttpStatusNotOk => {},
            else => return err,
        }
    }
    const payload = try allocTaskResultJson(allocator, task_id, result.output, result.exit_code, finished);
    defer allocator.free(payload);
    const url = try http.taskResultUrl(allocator, cfg.endpoint, cfg.token);
    defer allocator.free(url);
    try http.postJson(allocator, url, payload, cfg);
}

pub fn disabledRemoteControlResult(allocator: std.mem.Allocator) !CommandResult {
    return .{
        .output = try allocator.dupe(u8, "Remote control is disabled."),
        .exit_code = -1,
    };
}

pub fn commandFailureResult(allocator: std.mem.Allocator, err: anyerror) !CommandResult {
    return .{
        .output = try std.fmt.allocPrint(allocator, "Command failed: {s}", .{@errorName(err)}),
        .exit_code = -1,
    };
}

/// Replaces CRLF pairs with LF while retaining bare CR bytes.
pub const CrlfNormalizer = struct {
    pending_cr: bool = false,

    /// Writes a chunk, holding its final CR until the next byte is known.
    pub fn writeChunk(self: *CrlfNormalizer, writer: anytype, chunk: []const u8) !void {
        if (chunk.len == 0) return;
        if (self.pending_cr and chunk[0] != '\n') try writer.writeByte('\r');

        const trailing_cr = chunk[chunk.len - 1] == '\r';
        var remaining = chunk[0 .. chunk.len - @intFromBool(trailing_cr)];
        while (std.mem.indexOf(u8, remaining, "\r\n")) |index| {
            try writer.writeAll(remaining[0..index]);
            remaining = remaining[index + 1 ..];
        }
        try writer.writeAll(remaining);
        self.pending_cr = trailing_cr;
    }

    /// Flushes a bare CR at the end of the stream.
    pub fn finish(self: *CrlfNormalizer, writer: anytype) !void {
        if (!self.pending_cr) return;
        try writer.writeByte('\r');
        self.pending_cr = false;
    }
};

pub fn normalizeCommandOutput(allocator: std.mem.Allocator, output: []const u8) ![]const u8 {
    if (std.mem.indexOf(u8, output, "\r\n") == null) return allocator.dupe(u8, output);

    var out = try std.Io.Writer.Allocating.initCapacity(allocator, output.len);
    defer out.deinit();
    var normalizer: CrlfNormalizer = .{};
    try normalizer.writeChunk(&out.writer, output);
    try normalizer.finish(&out.writer);
    return out.toOwnedSlice();
}

fn createWindowsTaskScript(allocator: std.mem.Allocator, command: []const u8) ![]const u8 {
    const temp_dir_result = try windowsTaskTempDir(allocator);
    const temp_dir = temp_dir_result.path;
    defer if (temp_dir_result.owned) allocator.free(temp_dir);
    var seed: u64 = @truncate(@as(u128, @bitCast(compat.nanoTimestamp())));
    var attempt: usize = 0;
    while (attempt < 32) : (attempt += 1) {
        seed +%= 0x9e3779b97f4a7c15;
        const candidate = try std.fmt.allocPrint(allocator, "{s}\\komari-task-{x}-{d}.ps1", .{ temp_dir, seed, attempt });
        errdefer allocator.free(candidate);
        var file = compat.createFileAbsolute(candidate, .{ .exclusive = true, .read = true, .permissions = compat.private_file_permissions }) catch |err| switch (err) {
            error.PathAlreadyExists => {
                allocator.free(candidate);
                continue;
            },
            else => return err,
        };
        errdefer {
            file.close(std.Options.debug_io);
            compat.deleteFileAbsolute(candidate) catch {};
        }
        var writer_buf: [1024]u8 = undefined;
        var writer = compat.fileWriter(file, &writer_buf);
        try writer.writeAll(&.{ 0xEF, 0xBB, 0xBF });
        try writer.writeAll("[Console]::OutputEncoding = [System.Text.Encoding]::UTF8\n");
        try writer.writeAll(command);
        try writer.flush();
        file.close(std.Options.debug_io);
        return candidate;
    }
    return error.FileBusy;
}

const TempDirResult = struct {
    path: []const u8,
    owned: bool,
};

fn windowsTaskTempDir(allocator: std.mem.Allocator) !TempDirResult {
    if (builtin.os.tag != .windows) return .{ .path = ".", .owned = false };
    if (compat.getEnvVarOwned(allocator, "TEMP")) |value| {
        if (value.len != 0) return .{ .path = value, .owned = true };
        allocator.free(value);
    } else |_| {}
    if (compat.getEnvVarOwned(allocator, "TMP")) |value| {
        if (value.len != 0) return .{ .path = value, .owned = true };
        allocator.free(value);
    } else |_| {}
    return .{ .path = windowsFallbackTempDir(), .owned = false };
}

fn windowsFallbackTempDir() []const u8 {
    return "C:\\Windows\\Temp";
}

fn writeAllFd(fd: std.posix.fd_t, bytes: []const u8) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const written = compat.writeFdOnce(fd, bytes[offset..]) catch |err| switch (err) {
            error.Interrupted => continue,
            else => return err,
        };
        offset += written;
    }
}

fn exitCode(term: std.process.Child.Term) i32 {
    return switch (term) {
        .exited => |code| @intCast(code),
        .signal => |signal| 128 + @as(i32, @intCast(@intFromEnum(signal))),
        else => -1,
    };
}

fn exitCodeFromStatus(status: u32) i32 {
    const signal = status & 0x7f;
    if (signal == 0) return @intCast((status >> 8) & 0xff);
    if (signal != 0x7f) return 128 + @as(i32, @intCast(signal));
    return -1;
}

pub fn utcNow(allocator: std.mem.Allocator) ![]const u8 {
    return utcFromTimestamp(allocator, compat.unixTimestamp());
}

pub fn utcFromTimestamp(allocator: std.mem.Allocator, timestamp: i64) ![]const u8 {
    const date = compat.civilFromTimestamp(timestamp);
    const seconds_of_day = @mod(timestamp, std.time.s_per_day);
    const hour = @divFloor(seconds_of_day, 3600);
    const minute = @divFloor(@mod(seconds_of_day, 3600), 60);
    const second = @mod(seconds_of_day, 60);
    return std.fmt.allocPrint(
        allocator,
        "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z",
        .{
            @as(u32, @intCast(date.year)),
            @as(u8, @intCast(date.month)),
            @as(u8, @intCast(date.day)),
            @as(u8, @intCast(hour)),
            @as(u8, @intCast(minute)),
            @as(u8, @intCast(second)),
        },
    );
}
