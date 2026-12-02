const std = @import("std");
const config = @import("src/config.zig");
const json_helpers = @import("test/json_test_helpers.zig");
const local_http = @import("test/local_http.zig");
const report_ws = @import("src/protocol/report_ws.zig");
const report_v2 = @import("src/protocol/report_ws_v2.zig");

const expectObject = json_helpers.expectObject;
const expectObjectValue = json_helpers.expectObjectValue;
const expectStringField = json_helpers.expectStringField;

test "v2 pull sends capabilities and ack ids and clears acknowledged ids" {
    const first_body = "{\"jsonrpc\":\"2.0\",\"result\":{\"events\":[{\"id\":\"ev-1\",\"method\":\"agent.message\",\"params\":{\"text\":\"hello\"}}]}}";
    const second_body = "{\"jsonrpc\":\"2.0\",\"result\":{\"events\":[{\"id\":\"ev-1\",\"method\":\"agent.message\",\"params\":{\"text\":\"hello\"}},{\"id\":\"ev-2\",\"method\":\"agent.event\",\"params\":{}}],\"status\":\"ok\"}}";
    const third_body = "{\"jsonrpc\":\"2.0\",\"result\":{\"events\":[],\"status\":\"ok\"}}";
    const responses = [_][]const u8{
        std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ first_body.len, first_body }),
        std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ second_body.len, second_body }),
        std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ third_body.len, third_body }),
    };
    var server = try local_http.Server.start(std.testing.allocator, &responses);

    report_ws.initRequestedProtocolVersionForTest(2);
    report_ws.resetConnectionProtocolVersionForTest();
    defer report_ws.resetConnectionProtocolVersionForTest();
    report_ws.resetV2ResponseTrackingForTest();
    defer report_ws.resetV2ResponseTrackingForTest();
    const endpoint = try server.url(std.testing.allocator, "");
    defer std.testing.allocator.free(endpoint);
    var cfg = config.Config{
        .endpoint = endpoint,
        .token = "tok",
        .disable_compression = true,
        .max_retries = 0,
    };
    const cases = [_]struct {
        disable_web_ssh: bool,
        capabilities: []const []const u8,
        ack_ids: []const []const u8,
    }{
        .{
            .disable_web_ssh = true,
            .capabilities = &.{ "ping", "message", "event" },
            .ack_ids = &.{},
        },
        .{
            .disable_web_ssh = false,
            .capabilities = &.{ "exec", "ping", "message", "event", "terminal" },
            .ack_ids = &.{"ev-1"},
        },
        .{
            .disable_web_ssh = true,
            .capabilities = &.{ "ping", "message", "event" },
            .ack_ids = &.{ "ev-1", "ev-2" },
        },
    };
    for (cases) |case| {
        cfg.disable_web_ssh = case.disable_web_ssh;
        try report_ws.postV2PullOnceForTest(std.testing.allocator, cfg);
    }

    var completed = try server.finish();
    defer completed.deinit();

    try std.testing.expectEqual(cases.len, completed.requests.len);
    for (cases, completed.requests) |case, request| {
        try std.testing.expectEqualStrings(
            "POST /api/clients/v2/rpc?token=tok HTTP/1.1",
            request.requestLine(),
        );
        const parsed = try std.json.parseFromSlice(
            std.json.Value,
            std.testing.allocator,
            request.body,
            .{},
        );
        defer parsed.deinit();
        const params = try expectObjectValue(try expectObject(parsed.value), "params");
        try expectStringArray(try expectArrayValue(params, "capabilities"), case.capabilities);
        try expectStringArray(try expectArrayValue(params, "ack_event_ids"), case.ack_ids);
    }
    try expectV2Acks(&.{});
}

test "v2 response rejects invalid jsonrpc payloads" {
    const cases = [_]struct { body: []const u8, err: anyerror }{
        .{ .body = "{\"jsonrpc\":\"1.0\"}", .err = error.InvalidV2Response },
        .{ .body = "{\"jsonrpc\":\"2.0\",\"error\":[]}", .err = error.InvalidV2Response },
        .{ .body = "{\"jsonrpc\":\"2.0\",\"error\":{}}", .err = error.InvalidV2Response },
        .{ .body = "{\"jsonrpc\":\"2.0\",\"result\":[]}", .err = error.InvalidV2EventResult },
        .{
            .body = "{\"jsonrpc\":\"2.0\",\"result\":{\"events\":{}}}",
            .err = error.InvalidV2EventResult,
        },
    };
    for (cases) |case| {
        try std.testing.expectError(case.err, report_ws.processV2ResponseBodyForTest(
            std.testing.allocator,
            .{},
            case.body,
        ));
    }
}

fn v2EventFormat(comptime event_format: []const u8) []const u8 {
    return "{{\"jsonrpc\":\"2.0\",\"result\":{{\"events\":[" ++ event_format ++ "]}}}}";
}

test "v2 worker events with malformed params leave their ids available for retry" {
    const allocator = std.testing.allocator;
    defer report_ws.resetV2ResponseTrackingForTest();
    const cases = [_]struct { method: []const u8, params_field: []const u8 }{
        .{ .method = "agent.exec", .params_field = ",\"params\":[]" },
        .{ .method = "agent.ping", .params_field = ",\"params\":null" },
        .{ .method = "agent.terminal.request", .params_field = "" },
    };
    const terminal = std.fmt.comptimePrint(v2EventFormat("{s}"), .{
        "{\"id\":\"retry\",\"method\":\"agent.terminal.request\",\"params\":{\"request_id\":\"valid\"}}",
    });
    const valid = std.fmt.comptimePrint(v2EventFormat("{s}"), .{
        "{\"id\":\"retry\",\"method\":\"agent.event\",\"params\":{}}",
    });
    for (cases) |case| {
        report_ws.resetV2ResponseTrackingForTest();
        var buffer: [256]u8 = undefined;
        const malformed = try std.fmt.bufPrint(&buffer, v2EventFormat(
            "{{\"id\":\"retry\",\"method\":\"{s}\"{s}}}",
        ), .{ case.method, case.params_field });
        try report_ws.processV2ResponseBodyForTest(allocator, .{}, malformed);
        try expectV2Acks(&.{});

        // Fail the request-ID copy after dedup, before a worker can start.
        var failing = try failAfterParsingV2Response(terminal);
        try report_ws.processV2ResponseBodyForTest(failing.allocator(), .{}, terminal);
        try std.testing.expect(failing.has_induced_failure);
        try expectV2Acks(&.{});

        try report_ws.processV2ResponseBodyForTest(allocator, .{}, valid);
        try expectV2Acks(&.{"retry"});
    }
}

test "v2 terminal drops unsafe request ids and acknowledges their events" {
    defer report_ws.resetV2ResponseTrackingForTest();
    for ([_][]const u8{ "../etc/passwd", "", " ", "a" ** 257 }) |request_id| {
        report_ws.resetV2ResponseTrackingForTest();
        var buffer: [512]u8 = undefined;
        const body = try std.fmt.bufPrint(&buffer, v2EventFormat(
            "{{\"id\":\"terminal\",\"method\":\"agent.terminal.request\"," ++
                "\"params\":{{\"request_id\":\"{s}\"}}}}",
        ), .{request_id});
        var failing = try failAfterParsingV2Response(body);
        try report_ws.processV2ResponseBodyForTest(failing.allocator(), .{}, body);
        try std.testing.expect(!failing.has_induced_failure);
        try expectV2Acks(&.{"terminal"});
    }
}

test "reconnect sleep defaults for nonpositive values and preserves positive intervals" {
    const cases = [_]struct { interval: i32, seconds: u64 }{
        .{ .interval = std.math.minInt(i32), .seconds = 5 },
        .{ .interval = -1, .seconds = 5 },
        .{ .interval = 0, .seconds = 5 },
        .{ .interval = 1, .seconds = 1 },
        .{ .interval = 30, .seconds = 30 },
        .{ .interval = std.math.maxInt(i32), .seconds = std.math.maxInt(i32) },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.seconds, report_ws.reconnectSleepSeconds(case.interval));
    }
}

test "v2 report helper includes ack ids and clears them after success" {
    const seed_cfg = config.Config{
        .endpoint = "http://127.0.0.1:1",
        .token = "tok",
        .disable_compression = true,
        .max_retries = 0,
    };
    const response_body = "{\"jsonrpc\":\"2.0\",\"result\":{\"status\":\"ok\"}}";
    const response = std.fmt.comptimePrint(
        "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
        .{ response_body.len, response_body },
    );
    const responses = [_][]const u8{response};
    var server = try local_http.Server.start(std.testing.allocator, &responses);
    errdefer server.join() catch unreachable;

    report_ws.resetV2ResponseTrackingForTest();
    defer report_ws.resetV2ResponseTrackingForTest();
    try report_ws.processV2ResponseBodyForTest(
        std.testing.allocator,
        seed_cfg,
        "{\"jsonrpc\":\"2.0\",\"result\":{\"events\":[{\"id\":\"ev-report-1\",\"method\":\"agent.message\",\"params\":{\"text\":\"hello\"}}],\"status\":\"ok\"}}",
    );

    const endpoint = try server.url(std.testing.allocator, "");
    defer std.testing.allocator.free(endpoint);
    const cfg = config.Config{
        .endpoint = endpoint,
        .token = "tok",
        .disable_compression = true,
        .max_retries = 0,
    };
    try report_ws.postV2ReportPayloadForTest(std.testing.allocator, cfg, "{\"counter\":1}");

    var completed = try server.finish();
    defer completed.deinit();

    try std.testing.expectEqual(@as(usize, 1), completed.requests.len);
    try std.testing.expectEqualStrings("POST /api/clients/v2/rpc?token=tok HTTP/1.1", completed.requests[0].requestLine());

    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, completed.requests[0].body, .{});
    defer parsed.deinit();
    const root = try expectObject(parsed.value);
    try expectStringField(root, "jsonrpc", "2.0");
    try expectStringField(root, "method", "agent.report");
    const params = try expectObjectValue(root, "params");
    const report_value = try expectObjectValue(params, "report");
    const counter = report_value.get("counter") orelse return error.TestUnexpectedResult;
    if (counter != .integer) return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i64, 1), counter.integer);
    const ack_ids = try expectArrayValue(params, "ack_event_ids");
    try std.testing.expectEqual(@as(usize, 1), ack_ids.items.len);
    try std.testing.expectEqualStrings("ev-report-1", ack_ids.items[0].string);

    try expectV2Acks(&.{});
}

fn failAfterParsingV2Response(body: []const u8) !std.testing.FailingAllocator {
    const allocator = std.testing.allocator;
    var counting = std.testing.FailingAllocator.init(allocator, .{});
    const parsed = try std.json.parseFromSlice(std.json.Value, counting.allocator(), body, .{});
    parsed.deinit();
    return .init(allocator, .{ .fail_index = counting.alloc_index });
}

fn expectV2Acks(expected: []const []const u8) !void {
    const allocator = std.testing.allocator;
    const snapshot = try report_ws.snapshotV2AckEventIDsForTest(allocator);
    defer {
        for (snapshot) |id| allocator.free(id);
        allocator.free(snapshot);
    }
    try std.testing.expectEqualDeep(expected, snapshot);
}

fn expectStringArray(array: std.json.Array, expected: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, array.items.len);
    for (expected, array.items) |text, item| {
        try std.testing.expectEqual(std.json.Value.string, std.meta.activeTag(item));
        try std.testing.expectEqualStrings(text, item.string);
    }
}

fn expectArrayValue(object: std.json.ObjectMap, key: []const u8) !std.json.Array {
    const value = object.get(key) orelse return error.TestUnexpectedResult;
    if (value != .array) return error.TestUnexpectedResult;
    return value.array;
}

test "sticky v1 is set only after successful v1 fallback connect" {
    report_ws.initRequestedProtocolVersionForTest(2);
    report_ws.resetConnectionProtocolVersionForTest();
    defer report_ws.resetConnectionProtocolVersionForTest();

    report_ws.applyV1FallbackConnectResultForTest(false);
    try std.testing.expectEqual(@as(i32, 2), report_ws.uploadProtocolVersionForTest());

    report_ws.applyV1FallbackConnectResultForTest(true);
    try std.testing.expectEqual(@as(i32, 1), report_ws.uploadProtocolVersionForTest());

    report_ws.prepareReconnectCycleForTest();
    try std.testing.expectEqual(@as(i32, 2), report_ws.uploadProtocolVersionForTest());
}

test "v2 response acknowledges duplicate IDs once and ignores empty IDs" {
    report_ws.resetV2ResponseTrackingForTest();
    defer report_ws.resetV2ResponseTrackingForTest();
    const body =
        \\{"jsonrpc":"2.0","result":{"events":[
        \\  {"id":"same","method":"agent.message"},
        \\  {"id":"same","method":"agent.event"},
        \\  {"id":"","method":"agent.event"},
        \\  {"id":"unknown","method":"agent.unknown"}
        \\]}}
    ;
    try report_ws.processV2ResponseBodyForTest(std.testing.allocator, .{}, body);
    try expectV2Acks(&.{"same"});
}

test "v2 report and pull keep ACKs after HTTP 200 RPC and JSON errors" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { body: []const u8, err: anyerror }{
        .{ .body = "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32000}}", .err = error.InvalidV2Response },
        .{ .body = "{\"jsonrpc\":", .err = error.UnexpectedEndOfInput },
        .{ .body = "", .err = error.UnexpectedEndOfInput },
    };
    report_ws.resetV2ResponseTrackingForTest();
    defer report_ws.resetV2ResponseTrackingForTest();
    try report_ws.processV2ResponseBodyForTest(allocator, .{},
        \\{"jsonrpc":"2.0","result":{"events":[{"id":"retry","method":"agent.message"}]}}
    );
    for ([_]bool{ false, true }) |pull| {
        for (cases) |case| {
            const response = try std.fmt.allocPrint(
                allocator,
                "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                .{ case.body.len, case.body },
            );
            defer allocator.free(response);
            var server = try local_http.Server.start(allocator, &.{response});
            const endpoint = try server.url(allocator, "");
            defer allocator.free(endpoint);
            const cfg = config.Config{
                .endpoint = endpoint,
                .token = "tok",
                .disable_compression = true,
                .max_retries = 0,
            };
            const result = if (pull)
                report_ws.postV2PullOnceForTest(allocator, cfg)
            else
                report_ws.postV2ReportPayloadForTest(allocator, cfg, "{}");
            try server.join();
            try std.testing.expectError(case.err, result);
            try expectV2Acks(&.{"retry"});
        }
    }
}

test "v2 ACK append releases the copied ID if the queue allocation fails" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    const allocator = failing.allocator();
    var ids: std.ArrayList([]const u8) = .empty;
    defer {
        for (ids.items) |id| allocator.free(id);
        ids.deinit(allocator);
    }
    try std.testing.expectError(error.OutOfMemory, report_v2.addV2AckEventIDForTest(allocator, &ids, "ack"));
    try std.testing.expectEqual(0, ids.items.len);
    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
}

test "v2 ACK snapshots own their IDs and release partial copies on OOM" {
    const allocator = std.testing.allocator;
    report_ws.resetV2ResponseTrackingForTest();
    defer report_ws.resetV2ResponseTrackingForTest();
    try report_ws.processV2ResponseBodyForTest(allocator, .{},
        \\{"jsonrpc":"2.0","result":{"events":[
        \\{"id":"first","method":"agent.message"},{"id":"second","method":"agent.event"}]}}
    );
    try std.testing.checkAllAllocationFailures(allocator, checkAckSnapshot, .{});
    const snapshot = try report_ws.snapshotV2AckEventIDsForTest(allocator);
    defer {
        for (snapshot) |id| allocator.free(id);
        allocator.free(snapshot);
    }
    report_ws.resetV2ResponseTrackingForTest();
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "first", "second" }), snapshot);
}

fn checkAckSnapshot(allocator: std.mem.Allocator) !void {
    const snapshot = try report_ws.snapshotV2AckEventIDsForTest(allocator);
    defer {
        for (snapshot) |id| allocator.free(id);
        allocator.free(snapshot);
    }
    try std.testing.expectEqual(2, snapshot.len);
}

test "v2 ping drops a partially allocated task on OOM" {
    report_ws.resetV2ResponseTrackingForTest();
    defer report_ws.resetV2ResponseTrackingForTest();
    const body =
        \\{"jsonrpc":"2.0","result":{"events":[{"id":"retry","method":"agent.ping",
        \\"params":{"ping_task_id":1,"ping_type":"tcp","ping_target":"localhost:80"}}]}}
    ;
    var failing = try failAfterParsingV2Response(body);
    failing.fail_index += 1;
    try report_ws.processV2ResponseBodyForTest(failing.allocator(), .{}, body);
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    try expectV2Acks(&.{});
}
