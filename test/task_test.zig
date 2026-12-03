const std = @import("std");
const json_helpers = @import("json_test_helpers.zig");
const builtin = @import("builtin");
const compat = @import("compat");
const config = @import("config");
const local_http = @import("local_http.zig");
const task = @import("protocol_task");
const windows = std.os.windows;

const STD_INPUT_HANDLE: windows.DWORD = @bitCast(@as(i32, -10));

extern "kernel32" fn CreatePipe(
    read_pipe: *windows.HANDLE,
    write_pipe: *windows.HANDLE,
    attributes: *windows.SECURITY_ATTRIBUTES,
    size: windows.DWORD,
) callconv(.winapi) windows.BOOL;

extern "kernel32" fn SetHandleInformation(
    handle: windows.HANDLE,
    mask: windows.DWORD,
    flags: windows.DWORD,
) callconv(.winapi) windows.BOOL;

extern "kernel32" fn GetStdHandle(handle_id: windows.DWORD) callconv(.winapi) ?windows.HANDLE;
extern "kernel32" fn SetStdHandle(
    handle_id: windows.DWORD,
    handle: ?windows.HANDLE,
) callconv(.winapi) windows.BOOL;

test "empty exec task matches go result text" {
    const result = try task.runCommandDetailed(std.testing.allocator, "");
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("No command provided", result.output);
    try std.testing.expectEqual(@as(i32, 0), result.exit_code);
}

test "command output normalizes CRLF and preserves bare CR" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "", "" },
        .{ "a\rb\r", "a\rb\r" },
        .{ "a\r\nb\nc\r\n", "a\nb\nc\n" },
    };
    for (cases) |row| {
        const normalized = try task.normalizeCommandOutput(allocator, row[0]);
        defer allocator.free(normalized);
        try std.testing.expectEqualStrings(row[1], normalized);
    }
}

test "CRLF normalizer handles one-byte chunks" {
    const input = "a\r\n\r\r\nb\rc\r";
    var buf: [input.len]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    var normalizer: task.CrlfNormalizer = .{};
    for (0..input.len) |index| {
        try normalizer.writeChunk(&writer, input[index..][0..1]);
    }
    try std.testing.expectEqualStrings("a\n\r\nb\rc", writer.buffered());
    try normalizer.finish(&writer);
    try normalizer.finish(&writer);
    try std.testing.expectEqualStrings("a\n\r\nb\rc\r", writer.buffered());
}

test "CRLF normalizer handles multi-byte chunks and empty chunks" {
    const input = "a\r\n\r\r\nb\rc\r";
    for (0..input.len + 1) |split| {
        var buf: [input.len]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        var normalizer: task.CrlfNormalizer = .{};
        try normalizer.writeChunk(&writer, input[0..split]);
        try normalizer.writeChunk(&writer, "");
        try normalizer.writeChunk(&writer, input[split..]);
        try normalizer.finish(&writer);
        try std.testing.expectEqualStrings("a\n\r\nb\rc\r", writer.buffered());
    }
}

test "CRLF normalizer carries a trailing CR across 8 KiB chunks" {
    const first = "a" ** 8191 ++ "\r";
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var normalizer: task.CrlfNormalizer = .{};

    try normalizer.writeChunk(&out.writer, first);
    try std.testing.expectEqualStrings(first[0..8191], out.written());
    try normalizer.writeChunk(&out.writer, "\nb\r");
    try normalizer.finish(&out.writer);
    try std.testing.expectEqualStrings("a" ** 8191 ++ "\nb\r", out.written());
}

test "command output chunks grow geometrically within the output limit" {
    const limit = task.max_command_output_bytes;
    const small_chunk = "0123456789";
    const initial_capacity = 8192;
    const large_chunk = "x" ** (initial_capacity + 1);
    var allocations = std.testing.FailingAllocator.init(std.testing.allocator, .{
        .resize_fail_index = 0,
    });
    var out: std.Io.Writer.Allocating = .init(allocations.allocator());
    defer out.deinit();
    var normalizer: task.CrlfNormalizer = .{};
    var total: usize = 0;

    for (0..500) |_| {
        try task.writeCommandOutputChunkForTest(&out, &normalizer, &total, small_chunk);
    }
    try std.testing.expectEqual(@as(usize, 1), allocations.alloc_index);
    try std.testing.expectEqual(initial_capacity, out.writer.buffer.len);
    try std.testing.expectEqual(500 * small_chunk.len, out.writer.end);

    const remainder = large_chunk[0 .. initial_capacity - total];
    try task.writeCommandOutputChunkForTest(&out, &normalizer, &total, remainder);

    // Start one byte above a power of two so the last doubling exceeds the limit.
    try task.writeCommandOutputChunkForTest(&out, &normalizer, &total, large_chunk);
    var capacity: usize = initial_capacity + large_chunk.len;
    var expected_allocations: usize = 2;
    try std.testing.expectEqual(capacity, out.writer.buffer.len);
    try std.testing.expectEqual(expected_allocations, allocations.alloc_index);

    while (capacity < limit) {
        capacity = @min(capacity * 2, limit);
        while (total < capacity) {
            const chunk = large_chunk[0..@min(large_chunk.len, capacity - total)];
            try task.writeCommandOutputChunkForTest(&out, &normalizer, &total, chunk);
        }
        expected_allocations += 1;
        try std.testing.expectEqual(capacity, out.writer.buffer.len);
        try std.testing.expectEqual(expected_allocations, allocations.alloc_index);
    }

    try std.testing.expectEqual(limit, out.writer.end);
    try std.testing.expectError(
        error.StreamTooLong,
        task.writeCommandOutputChunkForTest(&out, &normalizer, &total, small_chunk[0..1]),
    );
    try std.testing.expectEqual(limit, out.writer.buffer.len);
    try std.testing.expectEqual(expected_allocations, allocations.alloc_index);
}

test "command output without CRLF uses a single exact-size allocation" {
    const input = "one\rtwo\nthree\r";
    var buf: [input.len]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buf);
    const allocator = fixed.allocator();
    const normalized = try task.normalizeCommandOutput(allocator, input);
    defer allocator.free(normalized);
    try std.testing.expectEqualStrings(input, normalized);
}

test "disabled remote control result does not execute command" {
    const result = try task.disabledRemoteControlResult(std.testing.allocator);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("Remote control is disabled.", result.output);
    try std.testing.expectEqual(@as(i32, -1), result.exit_code);
}

test "command failure result is uploadable" {
    const result = try task.commandFailureResult(std.testing.allocator, error.OutOfMemory);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("Command failed: OutOfMemory", result.output);
    try std.testing.expectEqual(@as(i32, -1), result.exit_code);
}

test "runCommand returns command stdout" {
    const output = try task.runCommandWithRunner(std.testing.allocator, "stdout", stdoutRunner);
    defer std.testing.allocator.free(output);
    try std.testing.expectEqualStrings("hello", output);
}

test "runCommandDetailed executes real shell command on posix" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const result = try task.runCommandDetailed(std.testing.allocator, "printf 'e2e\r\nexec-ok\r'");
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("e2e\nexec-ok\r", result.output);
    try std.testing.expectEqual(@as(i32, 0), result.exit_code);
}

test "runCommandDetailed executes real shell command on windows" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const result = try task.runCommandDetailed(std.testing.allocator,
        \\[Console]::Out.Write("e2e`r`n")
        \\[Console]::Error.Write("exec-ok`r")
        \\exit 7
    );
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("e2e\nexec-ok\r", result.output);
    try std.testing.expectEqual(@as(i32, 7), result.exit_code);
}

test "windows command execution inherits parent stdin with streaming crlf normalization" {
    if (builtin.os.tag != .windows) {
        try std.testing.expectError(
            error.UnsupportedOs,
            compat.spawnWindowsInheritStdin(std.testing.allocator, &.{"cmd"}, null),
        );
        return;
    }

    var read_handle: windows.HANDLE = undefined;
    var write_handle: windows.HANDLE = undefined;
    var security = windows.SECURITY_ATTRIBUTES{
        .nLength = @sizeOf(windows.SECURITY_ATTRIBUTES),
        .lpSecurityDescriptor = null,
        .bInheritHandle = .TRUE,
    };
    try std.testing.expect(CreatePipe(&read_handle, &write_handle, &security, 0) != .FALSE);
    defer windows.CloseHandle(read_handle);
    {
        // Closing the writer before launch lets ReadToEnd see EOF.
        defer windows.CloseHandle(write_handle);
        try std.testing.expect(SetHandleInformation(write_handle, 1, 0) != .FALSE);
        const stdin_writer: std.Io.File = .{
            .handle = write_handle,
            .flags = .{ .nonblocking = false },
        };
        try stdin_writer.writeStreamingAll(std.Options.debug_io, "line1\r\nline2\r\n");
    }

    const prev_stdin = GetStdHandle(STD_INPUT_HANDLE);
    try std.testing.expect(SetStdHandle(STD_INPUT_HANDLE, read_handle) != .FALSE);
    defer _ = SetStdHandle(STD_INPUT_HANDLE, prev_stdin);

    const result = try task.runCommandDetailed(std.testing.allocator,
        \\$in = [Console]::In.ReadToEnd(); [Console]::Out.Write($in); [Console]::Error.Write('err-line')
    );
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(i32, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "line1\nline2\n") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, result.output, '\r') == null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "err-line") != null);
}

test "runCommandDetailed merges stderr and exit code" {
    const result = try task.runCommandDetailedWithRunner(std.testing.allocator, "stderr", stdoutStderrRunner);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("out\nerr", result.output);
    try std.testing.expectEqual(@as(i32, 7), result.exit_code);
}

test "runCommandDetailed normalizes CRLF across the runner output separator" {
    try checkCrlfRunnerOutput(std.testing.allocator);
}

test "command output normalization and runner merging clean up on allocation failures" {
    // Exercise cleanup when taking ownership requires a new allocation.
    var no_remap = std.testing.FailingAllocator.init(std.testing.allocator, .{
        .resize_fail_index = 0,
    });
    const allocator = no_remap.allocator();
    try std.testing.checkAllAllocationFailures(
        allocator,
        checkNormalizedOutput,
        .{ "a\rb\r", "a\rb\r" },
    );
    try std.testing.checkAllAllocationFailures(
        allocator,
        checkNormalizedOutput,
        .{ "a\r\nb\r", "a\nb\r" },
    );
    try std.testing.checkAllAllocationFailures(allocator, checkCrlfRunnerOutput, .{});
}

fn checkNormalizedOutput(
    allocator: std.mem.Allocator,
    input: []const u8,
    expected: []const u8,
) !void {
    const normalized = try task.normalizeCommandOutput(allocator, input);
    defer allocator.free(normalized);
    try std.testing.expectEqualStrings(expected, normalized);
}

fn checkCrlfRunnerOutput(allocator: std.mem.Allocator) !void {
    const result = try task.runCommandDetailedWithRunner(allocator, "crlf", crlfRunner);
    defer result.deinit(allocator);
    try std.testing.expectEqualStrings("out\nnext\nerr\r\nlast\r", result.output);
    try std.testing.expectEqual(@as(i32, 7), result.exit_code);
}

test "runCommandDetailed maps signaled shell exit" {
    const result = try task.runCommandDetailedWithRunner(std.testing.allocator, "signal", signalRunner);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(i32, 143), result.exit_code);
}

test "runCommandDetailed reports oversized output" {
    const result = try task.runCommandDetailedWithRunner(std.testing.allocator, "long", streamTooLongRunner);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("Command output exceeded 4194304 bytes", result.output);
    try std.testing.expectEqual(@as(i32, -1), result.exit_code);
}

test "runCommandDetailed accepts the raw output limit and rejects one extra byte" {
    const allocator = std.testing.allocator;
    const limit = task.max_command_output_bytes;
    const command = if (builtin.os.tag == .windows)
        std.fmt.comptimePrint("[Console]::Out.Write((' ' * {d}) + \"`r`n\")", .{limit - 2})
    else
        std.fmt.comptimePrint("printf '%{d}s\\r\\n' ''", .{limit - 2});
    const extra = if (builtin.os.tag == .windows) "\n[Console]::Out.Write('x')" else "\nprintf x";

    const exact = try task.runCommandDetailed(allocator, command);
    defer exact.deinit(allocator);
    try std.testing.expectEqual(@as(i32, 0), exact.exit_code);
    try std.testing.expectEqual(limit - 1, exact.output.len);
    try std.testing.expect(std.mem.allEqual(u8, exact.output[0 .. limit - 2], ' '));
    try std.testing.expectEqual(@as(u8, '\n'), exact.output[limit - 2]);

    const oversized = try task.runCommandDetailed(allocator, command ++ extra);
    defer oversized.deinit(allocator);
    try std.testing.expectEqualStrings(std.fmt.comptimePrint("Command output exceeded {d} bytes", .{limit}), oversized.output);
    try std.testing.expectEqual(@as(i32, -1), oversized.exit_code);
}

test "runCommandDetailed returns runner errors" {
    try std.testing.expectError(
        error.UnexpectedTestError,
        task.runCommandDetailedWithRunner(std.testing.allocator, "err", errorRunner),
    );
}

test "runCommandDetailed maps unknown term to failure" {
    const result = try task.runCommandDetailedWithRunner(std.testing.allocator, "unknown", unknownRunner);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(i32, -1), result.exit_code);
}

test "utc timestamp formats dates as RFC3339" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { i64, []const u8 }{
        .{ -1, "1969-12-31T23:59:59Z" },
        .{ 0, "1970-01-01T00:00:00Z" },
        .{ 1_709_210_096, "2024-02-29T12:34:56Z" },
    };
    for (cases) |row| {
        const formatted = try task.utcFromTimestamp(allocator, row[0]);
        defer allocator.free(formatted);
        try std.testing.expectEqualStrings(row[1], formatted);
    }
}

test "uploadExecResult skips HTTP for empty task IDs" {
    const cfg = uploadTestConfig("http://127.0.0.1:invalid");
    for ([_]i32{ 1, 2 }) |version| {
        try task.uploadExecResult(std.testing.allocator, cfg, version, "", "");
    }
}

test "uploadExecResult posts disabled and empty-command results over v2 RPC" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { disabled: bool, output: []const u8, exit_code: i64 }{
        .{ .disabled = true, .output = "Remote control is disabled.", .exit_code = -1 },
        .{ .disabled = false, .output = "No command provided", .exit_code = 0 },
    };
    const response = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    const responses = [_][]const u8{response} ** cases.len;
    var server = try local_http.Server.start(allocator, &responses);
    defer if (!server.joined) server.join() catch unreachable;
    const endpoint = try server.url(allocator, "");
    defer allocator.free(endpoint);
    var cfg = uploadTestConfig(endpoint);
    for (cases) |row| {
        cfg.disable_web_ssh = row.disabled;
        try task.uploadExecResult(allocator, cfg, 2, "task-1", "");
    }

    var completed = try server.finish();
    defer completed.deinit();

    try std.testing.expectEqual(cases.len, completed.requests.len);
    for (cases, completed.requests) |row, request| {
        try std.testing.expectEqualStrings(
            "POST /api/clients/v2/rpc?token=tok HTTP/1.1",
            request.requestLine(),
        );
        try std.testing.expectEqualStrings("application/json", request.header("Content-Type").?);
        try std.testing.expect(request.header("Content-Encoding") == null);

        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, request.body, .{});
        defer parsed.deinit();
        const root = try json_helpers.expectObject(parsed.value);
        try json_helpers.expectStringField(root, "jsonrpc", "2.0");
        try json_helpers.expectStringField(root, "method", "agent.taskResult");
        try std.testing.expect(root.get("id") == null);
        try expectTaskResultFields(try json_helpers.expectObjectValue(root, "params"), row.output, row.exit_code);
    }
}

test "uploadExecResult falls back to legacy endpoint when v2 rpc rejects agent.taskResult" {
    const rejected = "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    const ok = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    const responses = [_][]const u8{ rejected, ok };
    var server = try local_http.Server.start(std.testing.allocator, &responses);
    errdefer server.join() catch unreachable;

    const endpoint = try server.url(std.testing.allocator, "");
    defer std.testing.allocator.free(endpoint);
    try task.uploadExecResult(std.testing.allocator, uploadTestConfig(endpoint), 2, "task-1", "ignored");

    var completed = try server.finish();
    defer completed.deinit();

    try std.testing.expectEqual(@as(usize, 2), completed.requests.len);
    try std.testing.expectEqualStrings("POST /api/clients/v2/rpc?token=tok HTTP/1.1", completed.requests[0].requestLine());
    try expectLegacyTaskResultRequest(completed.requests[1]);
}

test "uploadExecResult keeps legacy task result upload for v1 sessions" {
    const response = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    const responses = [_][]const u8{response};
    var server = try local_http.Server.start(std.testing.allocator, &responses);
    errdefer server.join() catch unreachable;

    const endpoint = try server.url(std.testing.allocator, "");
    defer std.testing.allocator.free(endpoint);
    try task.uploadExecResult(std.testing.allocator, uploadTestConfig(endpoint), 1, "task-1", "ignored");

    var completed = try server.finish();
    defer completed.deinit();

    try std.testing.expectEqual(@as(usize, 1), completed.requests.len);
    try expectLegacyTaskResultRequest(completed.requests[0]);
}

fn uploadTestConfig(endpoint: []const u8) config.Config {
    return .{
        .endpoint = endpoint,
        .token = "tok",
        .disable_compression = true,
        .disable_web_ssh = true,
        .max_retries = 0,
    };
}

fn expectLegacyTaskResultRequest(request: local_http.RecordedRequest) !void {
    try std.testing.expectEqualStrings("POST /api/clients/task/result?token=tok HTTP/1.1", request.requestLine());
    try std.testing.expectEqualStrings("komari-zig-agent", request.header("User-Agent").?);
    try std.testing.expectEqualStrings("application/json", request.header("Content-Type").?);
    try std.testing.expect(request.header("Content-Encoding") == null);

    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, request.body, .{});
    defer parsed.deinit();
    try expectTaskResultFields(try json_helpers.expectObject(parsed.value), "Remote control is disabled.", -1);
}

fn expectTaskResultFields(object: std.json.ObjectMap, output: []const u8, exit_code: i64) !void {
    try json_helpers.expectStringField(object, "task_id", "task-1");
    try json_helpers.expectStringField(object, "result", output);
    try expectIntField(object, "exit_code", exit_code);
    const finished_at = object.get("finished_at") orelse return error.TestUnexpectedResult;
    if (finished_at != .string) return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.endsWith(u8, finished_at.string, "Z"));
}

fn expectIntField(object: std.json.ObjectMap, key: []const u8, expected: i64) !void {
    const value = object.get(key) orelse return error.TestUnexpectedResult;
    if (value != .integer) return error.TestUnexpectedResult;
    try std.testing.expectEqual(expected, value.integer);
}

fn stdoutRunner(allocator: std.mem.Allocator, env: *std.process.Environ.Map, command: []const u8) !std.process.RunResult {
    _ = env;
    try std.testing.expectEqualStrings("stdout", command);
    return .{
        .stdout = try allocator.dupe(u8, "hello"),
        .stderr = try allocator.dupe(u8, ""),
        .term = .{ .exited = 0 },
    };
}

fn stdoutStderrRunner(allocator: std.mem.Allocator, env: *std.process.Environ.Map, command: []const u8) !std.process.RunResult {
    _ = env;
    try std.testing.expectEqualStrings("stderr", command);
    return .{
        .stdout = try allocator.dupe(u8, "out"),
        .stderr = try allocator.dupe(u8, "err"),
        .term = .{ .exited = 7 },
    };
}

fn crlfRunner(
    allocator: std.mem.Allocator,
    env: *std.process.Environ.Map,
    command: []const u8,
) !std.process.RunResult {
    _ = env;
    try std.testing.expectEqualStrings("crlf", command);
    const stdout = try allocator.dupe(u8, "out\r\nnext\r");
    errdefer allocator.free(stdout);
    return .{
        .stdout = stdout,
        .stderr = try allocator.dupe(u8, "err\r\r\nlast\r"),
        .term = .{ .exited = 7 },
    };
}

fn signalRunner(allocator: std.mem.Allocator, env: *std.process.Environ.Map, command: []const u8) !std.process.RunResult {
    _ = env;
    _ = command;
    return .{
        .stdout = try allocator.dupe(u8, ""),
        .stderr = try allocator.dupe(u8, ""),
        .term = .{ .signal = @enumFromInt(15) },
    };
}

fn streamTooLongRunner(allocator: std.mem.Allocator, env: *std.process.Environ.Map, command: []const u8) !std.process.RunResult {
    _ = allocator;
    _ = env;
    _ = command;
    return error.StreamTooLong;
}

fn errorRunner(allocator: std.mem.Allocator, env: *std.process.Environ.Map, command: []const u8) !std.process.RunResult {
    _ = allocator;
    _ = env;
    _ = command;
    return error.UnexpectedTestError;
}

fn unknownRunner(allocator: std.mem.Allocator, env: *std.process.Environ.Map, command: []const u8) !std.process.RunResult {
    _ = env;
    _ = command;
    return .{
        .stdout = try allocator.dupe(u8, ""),
        .stderr = try allocator.dupe(u8, ""),
        .term = .{ .unknown = 1 },
    };
}
