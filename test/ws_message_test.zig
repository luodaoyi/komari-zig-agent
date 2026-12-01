const std = @import("std");
const report_ws = @import("protocol_ws_message");

test "websocket terminal message parses by request id" {
    const msg = try report_ws.parseServerMessage(std.testing.allocator, "{\"request_id\":\"term-1\"}");
    defer msg.deinit(std.testing.allocator);
    try std.testing.expectEqual(report_ws.ServerMessageKind.terminal, msg.kind);
    try std.testing.expectEqualStrings("term-1", msg.request_id);
}

test "websocket exec and ping messages parse" {
    const exec = try report_ws.parseServerMessage(std.testing.allocator, "{\"message\":\"exec\",\"task_id\":\"t1\",\"command\":\"id\"}");
    defer exec.deinit(std.testing.allocator);
    try std.testing.expectEqual(report_ws.ServerMessageKind.exec, exec.kind);
    try std.testing.expectEqualStrings("t1", exec.task_id);
    try std.testing.expectEqualStrings("id", exec.command);

    const ping = try report_ws.parseServerMessage(std.testing.allocator, "{\"message\":\"ping\",\"ping_task_id\":7,\"ping_type\":\"tcp\",\"ping_target\":\"example.com:443\"}");
    defer ping.deinit(std.testing.allocator);
    try std.testing.expectEqual(report_ws.ServerMessageKind.ping, ping.kind);
    try std.testing.expectEqual(@as(u64, 7), ping.ping_task_id);
    try std.testing.expectEqualStrings("tcp", ping.ping_type);
    try std.testing.expectEqualStrings("example.com:443", ping.ping_target);
}

test "websocket ping task accepts task id field variants" {
    const numeric = try report_ws.parseServerMessage(std.testing.allocator, "{\"message\":\"ping\",\"task_id\":8,\"ping_type\":\"icmp\",\"ping_target\":\"1.1.1.1\"}");
    defer numeric.deinit(std.testing.allocator);
    try std.testing.expectEqual(report_ws.ServerMessageKind.ping, numeric.kind);
    try std.testing.expectEqual(@as(u64, 8), numeric.ping_task_id);

    const text = try report_ws.parseServerMessage(std.testing.allocator, "{\"message\":\"ping\",\"task_id\":\"9\",\"ping_type\":\"http\",\"ping_target\":\"example.com\"}");
    defer text.deinit(std.testing.allocator);
    try std.testing.expectEqual(report_ws.ServerMessageKind.ping, text.kind);
    try std.testing.expectEqual(@as(u64, 9), text.ping_task_id);
}

test "websocket message parses into caller arena without owned field frees" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const bytes = "{\"message\":\"exec\",\"task_id\":\"t2\",\"command\":\"uname -a\"}";
    const msg = try report_ws.parseServerMessageLeaky(arena.allocator(), bytes);
    defer msg.deinit(std.testing.allocator);
    try std.testing.expect(!msg.owns_fields);
    try std.testing.expectEqual(report_ws.ServerMessageKind.exec, msg.kind);
    try std.testing.expectEqualStrings("t2", msg.task_id);
    try std.testing.expectEqualStrings("uname -a", msg.command);
    try std.testing.expect(sliceInside(bytes, msg.task_id));
    try std.testing.expect(sliceInside(bytes, msg.command));

    try std.testing.expect(arena.reset(.retain_capacity));
}

test "websocket leaky ping parser accepts numeric task id" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const bytes = "{\"message\":\"ping\",\"task_id\":10,\"ping_type\":\"tcp\",\"ping_target\":\"example.com:443\"}";
    const msg = try report_ws.parseServerMessageLeaky(arena.allocator(), bytes);
    defer msg.deinit(std.testing.allocator);
    try std.testing.expect(!msg.owns_fields);
    try std.testing.expectEqual(report_ws.ServerMessageKind.ping, msg.kind);
    try std.testing.expectEqual(@as(u64, 10), msg.ping_task_id);
    try std.testing.expectEqualStrings("tcp", msg.ping_type);
    try std.testing.expectEqualStrings("example.com:443", msg.ping_target);
}

test "v2 websocket ping message parses from params" {
    const msg = try report_ws.parseServerMessage(
        std.testing.allocator,
        "{\"jsonrpc\":\"2.0\",\"method\":\"agent.ping\",\"params\":{\"ping_task_id\":11,\"ping_type\":\"http\",\"ping_target\":\"example.com\"}}",
    );
    defer msg.deinit(std.testing.allocator);
    try std.testing.expectEqual(report_ws.ServerMessageKind.ping, msg.kind);
    try std.testing.expectEqual(@as(u64, 11), msg.ping_task_id);
    try std.testing.expectEqualStrings("http", msg.ping_type);
    try std.testing.expectEqualStrings("example.com", msg.ping_target);
}

test "v2 websocket terminal message parses from params" {
    const msg = try report_ws.parseServerMessage(
        std.testing.allocator,
        "{\"jsonrpc\":\"2.0\",\"method\":\"agent.terminal.request\",\"params\":{\"request_id\":\"term-v2\"}}",
    );
    defer msg.deinit(std.testing.allocator);
    try std.testing.expectEqual(report_ws.ServerMessageKind.terminal, msg.kind);
    try std.testing.expectEqualStrings("term-v2", msg.request_id);
}

test "v2 websocket exec message parses command and task id from params" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const msg = try report_ws.parseServerMessageLeaky(
        arena.allocator(),
        "{\"jsonrpc\":\"2.0\",\"method\":\"agent.exec\",\"params\":{\"command\":\"echo ok\",\"task_id\":\"task-1\"}}",
    );
    try std.testing.expectEqual(report_ws.ServerMessageKind.exec, msg.kind);
    try std.testing.expectEqualStrings("task-1", msg.task_id);
    try std.testing.expectEqualStrings("echo ok", msg.command);
}

test "v2 websocket message parses params regardless of json key order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const msg = try report_ws.parseServerMessageLeaky(
        arena.allocator(),
        "{\"params\":{\"command\":\"echo order\",\"task_id\":\"task-2\"},\"method\":\"agent.exec\",\"jsonrpc\":\"2.0\"}",
    );
    try std.testing.expectEqual(report_ws.ServerMessageKind.exec, msg.kind);
    try std.testing.expectEqualStrings("task-2", msg.task_id);
    try std.testing.expectEqualStrings("echo order", msg.command);
}

test "v1 websocket message ignores nested params object" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const msg = try report_ws.parseServerMessageLeaky(
        arena.allocator(),
        "{\"message\":\"ping\",\"ping_task_id\":5,\"params\":{\"request_id\":\"hijack\",\"task_id\":\"override\"}}",
    );
    try std.testing.expectEqual(report_ws.ServerMessageKind.ping, msg.kind);
    try std.testing.expectEqual(@as(u64, 5), msg.ping_task_id);
    try std.testing.expectEqualStrings("", msg.request_id);
    try std.testing.expectEqualStrings("", msg.task_id);
}

test "v2 params override conflicting top-level fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const msg = try report_ws.parseServerMessageLeaky(
        arena.allocator(),
        "{\"jsonrpc\":\"2.0\",\"method\":\"agent.exec\",\"command\":\"whoami\",\"task_id\":\"top\",\"params\":{\"task_id\":\"inner\",\"command\":\"uname -a\"}}",
    );
    try std.testing.expectEqual(report_ws.ServerMessageKind.exec, msg.kind);
    try std.testing.expectEqualStrings("inner", msg.task_id);
    try std.testing.expectEqualStrings("uname -a", msg.command);
}

test "websocket message rejects malformed JSON" {
    try std.testing.expectError(
        error.SyntaxError,
        report_ws.parseServerMessage(std.testing.allocator, "{\"message\":!}"),
    );
}

test "websocket classifies unknown messages and v2 events with owned fields" {
    const allocator = std.testing.allocator;
    const cases = [_]struct {
        bytes: []const u8,
        kind: report_ws.ServerMessageKind,
        event_id: []const u8 = "",
    }{
        .{ .bytes = "{\"message\":\"future\"}", .kind = .unknown },
        .{
            .bytes = "{\"jsonrpc\":\"2.0\",\"method\":\"agent.future\",\"message\":\"exec\"}",
            .kind = .unknown,
        },
        .{
            .bytes = "{\"jsonrpc\":\"2.0\",\"method\":\"agent.message\",\"id\":\"msg-1\"}",
            .kind = .message,
            .event_id = "msg-1",
        },
        .{
            .bytes = "{\"jsonrpc\":\"2.0\",\"method\":\"agent.event\",\"id\":\"evt-1\"}",
            .kind = .event,
            .event_id = "evt-1",
        },
    };
    for (cases) |case| {
        const msg = try report_ws.parseServerMessage(allocator, case.bytes);
        defer msg.deinit(allocator);
        try std.testing.expectEqual(case.kind, msg.kind);
        try std.testing.expectEqualStrings(case.event_id, msg.event_id);
        try std.testing.expect(msg.owns_fields);
        for ([_][]const u8{ msg.message, msg.jsonrpc, msg.method, msg.event_id }) |field| {
            if (field.len != 0) try std.testing.expect(!sliceInside(case.bytes, field));
        }
    }
}

test "websocket ping ignores malformed and negative ping_task_id values" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{ "\"bad\"", "-1", "1.5", "18446744073709551616" }) |value| {
        var buffer: [96]u8 = undefined;
        const bytes = try std.fmt.bufPrint(
            &buffer,
            "{{\"message\":\"ping\",\"ping_task_id\":{s}}}",
            .{value},
        );
        const msg = try report_ws.parseServerMessage(allocator, bytes);
        defer msg.deinit(allocator);
        try std.testing.expectEqual(report_ws.ServerMessageKind.ping, msg.kind);
        try std.testing.expectEqual(@as(u64, 0), msg.ping_task_id);
    }
}

test "v2 message does not fall back to top-level request_id when params omits it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const msg = try report_ws.parseServerMessageLeaky(
        arena.allocator(),
        "{\"jsonrpc\":\"2.0\",\"method\":\"agent.terminal\",\"request_id\":\"top-only\",\"params\":{}}",
    );
    try std.testing.expectEqual(report_ws.ServerMessageKind.unknown, msg.kind);
    try std.testing.expectEqualStrings("", msg.request_id);
}

fn sliceInside(container: []const u8, slice: []const u8) bool {
    const start = @intFromPtr(container.ptr);
    const end = start + container.len;
    const ptr = @intFromPtr(slice.ptr);
    return ptr >= start and ptr + slice.len <= end;
}
