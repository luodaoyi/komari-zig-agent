const std = @import("std");
const common = @import("src/platform/common.zig");
const linux = @import("src/platform/linux.zig");
const config = @import("src/config.zig");
const json_helpers = @import("test/json_test_helpers.zig");
const report_json = @import("src/report/report.zig");
const report_ws = @import("src/protocol/report_ws.zig");
const report_v2 = @import("src/protocol/report_ws_v2.zig");
const v2 = @import("src/protocol/v2.zig");

const expectObject = json_helpers.expectObject;
const expectObjectValue = json_helpers.expectObjectValue;
const expectStringField = json_helpers.expectStringField;

test "snapshot options default to host CPU and forward cgroup CPU configuration" {
    try std.testing.expect(!@as(common.SnapshotOptions, .{}).cgroup_cpu);
    try std.testing.expect(!report_ws.snapshotOptionsForTest(.{}).cgroup_cpu);
    for ([_]bool{ false, true }) |enabled| {
        const cfg: config.Config = .{
            .cgroup_cpu = enabled,
            .host_proc = "/fixture/proc",
            .include_nics = "eth*",
            .exclude_nics = "docker*",
            .include_mountpoints = "/data",
            .zfs_pools = "tank",
            .month_rotate = 3,
            .enable_gpu = true,
            .memory_include_cache = true,
            .memory_report_raw_used = true,
        };
        try std.testing.expectEqualDeep(common.SnapshotOptions{
            .cgroup_cpu = enabled,
            .host_proc = cfg.host_proc,
            .include_nics = cfg.include_nics,
            .exclude_nics = cfg.exclude_nics,
            .include_mountpoints = cfg.include_mountpoints,
            .zfs_pools = cfg.zfs_pools,
            .month_rotate = cfg.month_rotate,
            .enable_gpu = cfg.enable_gpu,
            .memory_include_cache = cfg.memory_include_cache,
            .memory_report_raw_used = cfg.memory_report_raw_used,
        }, report_ws.snapshotOptionsForTest(cfg));
    }
}

test "real host and cgroup CPU samples preserve v1 and v2 report schema at 50 percent" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var directory: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const directory_len = try tmp.dir.realPath(io, &directory);
    const root = directory[0..directory_len];
    try tmp.dir.writeFile(io, .{ .sub_path = "cpu.max", .data = "100000 100000\n" });

    for ([_]bool{ false, true }) |enabled| {
        linux.resetCpuSamplersForTest();
        defer linux.resetCpuSamplersForTest();
        const options = report_ws.snapshotOptionsForTest(.{ .cgroup_cpu = enabled, .host_proc = root });
        try tmp.dir.writeFile(io, .{ .sub_path = "stat", .data = "cpu 100 0 0 100 0 0 0 0 0 0\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = "cpu.stat", .data = "usage_usec 1000000\n" });
        _ = linux.sampleCpuUsageForTest(options, root, null, 4, std.time.ns_per_s);
        // The enabled case has only 25% host usage, so a host fallback cannot pass.
        try tmp.dir.writeFile(io, .{ .sub_path = "stat", .data = if (enabled)
            "cpu 125 0 0 175 0 0 0 0 0 0\n"
        else
            "cpu 150 0 0 150 0 0 0 0 0 0\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = "cpu.stat", .data = if (enabled)
            "usage_usec 1500000\n"
        else
            "usage_usec 1750000\n" });
        const usage = linux.sampleCpuUsageForTest(options, root, null, 4, 2 * std.time.ns_per_s);
        try std.testing.expect(std.math.isFinite(usage));
        try std.testing.expectApproxEqAbs(@as(f64, 50), usage, 0.000001);
        const snap: common.Snapshot = .{ .cpu = .{ .usage = usage }, .message = "sampled" };
        for ([_]i32{ 1, 2 }) |version| {
            var stack: [8192]u8 = undefined;
            var overflow: std.Io.Writer.Allocating = .init(std.testing.failing_allocator);
            defer overflow.deinit();
            const payload = try report_ws.formatReportMessageForTest(&stack, &overflow, snap, version);
            const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, payload, .{});
            defer parsed.deinit();
            const envelope = try expectObject(parsed.value);
            const body = if (version == 2) blk: {
                try std.testing.expectEqual(@as(usize, 3), envelope.count());
                try expectStringField(envelope, "jsonrpc", "2.0");
                try expectStringField(envelope, "method", "agent.report");
                const params = try expectObjectValue(envelope, "params");
                try std.testing.expectEqual(@as(usize, 1), params.count());
                break :blk try expectObjectValue(params, "report");
            } else envelope;
            try expectSampledReportSchema(body);
        }
    }
}

fn expectSampledReportSchema(body: std.json.ObjectMap) !void {
    const objects = [_]struct { key: []const u8, fields: []const []const u8 }{
        .{ .key = "cpu", .fields = &.{"usage"} },
        .{ .key = "ram", .fields = &.{ "total", "used" } },
        .{ .key = "swap", .fields = &.{ "total", "used" } },
        .{ .key = "load", .fields = &.{ "load1", "load5", "load15" } },
        .{ .key = "disk", .fields = &.{ "total", "used" } },
        .{ .key = "network", .fields = &.{ "up", "down", "totalUp", "totalDown" } },
        .{ .key = "connections", .fields = &.{ "tcp", "udp" } },
    };
    const counters = [_][]const u8{ "uptime", "process" };
    try std.testing.expectEqual(@as(usize, objects.len + counters.len + 1), body.count());
    for (objects) |object| {
        const fields = try expectObjectValue(body, object.key);
        try std.testing.expectEqual(object.fields.len, fields.count());
        for (object.fields) |key| {
            const value = fields.get(key) orelse return error.TestUnexpectedResult;
            const number: f64 = switch (value) {
                .integer => |n| @floatFromInt(n),
                .float => |n| n,
                else => return error.TestUnexpectedResult,
            };
            try std.testing.expect(std.math.isFinite(number));
            if (std.mem.eql(u8, object.key, "cpu")) {
                try std.testing.expectApproxEqAbs(@as(f64, 50), number, 0.000001);
            }
        }
    }
    for (counters) |key| {
        const value = body.get(key) orelse return error.TestUnexpectedResult;
        try std.testing.expect(value == .integer);
    }
    try expectStringField(body, "message", "sampled");
}

test "v2 pull sends capabilities and ack ids and clears acknowledged ids" {
    report_ws.initRequestedProtocolVersionForTest(2);
    report_ws.resetConnectionProtocolVersionForTest();
    defer report_ws.resetConnectionProtocolVersionForTest();
    report_ws.resetV2ResponseTrackingForTest();
    defer report_ws.resetV2ResponseTrackingForTest();
    const cases = [_]struct {
        disable_web_ssh: bool,
        capabilities: []const []const u8,
        ack_ids: []const []const u8,
        result: []const u8,
    }{
        .{
            .disable_web_ssh = true,
            .capabilities = &.{ "ping", "message", "event" },
            .ack_ids = &.{},
            .result =
            \\{"events":[{"id":"ev-1","method":"agent.message","params":{"text":"hello"}}]}
            ,
        },
        .{
            .disable_web_ssh = false,
            .capabilities = &.{ "exec", "ping", "message", "event", "terminal" },
            .ack_ids = &.{"ev-1"},
            .result =
            \\{"events":[{"id":"ev-1","method":"agent.message","params":{"text":"hello"}},
            \\{"id":"ev-2","method":"agent.event","params":{}}],"status":"ok"}
            ,
        },
        .{
            .disable_web_ssh = true,
            .capabilities = &.{ "ping", "message", "event" },
            .ack_ids = &.{ "ev-1", "ev-2" },
            .result = "{\"events\":[],\"status\":\"ok\"}",
        },
    };
    for (cases) |case| {
        const body = try std.fmt.allocPrint(
            std.testing.allocator,
            "{{\"jsonrpc\":\"2.0\",\"id\":\"$request_id\",\"result\":{s}}}",
            .{case.result},
        );
        defer std.testing.allocator.free(body);
        const exchange = try postV2Test(null, case.disable_web_ssh, body);
        defer exchange.request.deinit();
        try exchange.result;
        const params = try expectObjectValue(try expectObject(exchange.request.value), "params");
        try expectStringArray(try expectArrayValue(params, "capabilities"), case.capabilities);
        try expectStringArray(try expectArrayValue(params, "ack_event_ids"), case.ack_ids);
    }
    try expectV2Acks(&.{});
}

test "v2 response rejects invalid jsonrpc payloads" {
    const cases = [_]struct { body: []const u8, err: anyerror }{
        .{ .body = "[]", .err = error.InvalidV2Response },
        .{ .body = "{}", .err = error.InvalidV2Response },
        .{ .body = "{\"jsonrpc\":2}", .err = error.InvalidV2Response },
        .{ .body = "{\"jsonrpc\":\"1.0\"}", .err = error.InvalidV2Response },
        .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":\"test\",\"error\":[]}", .err = error.InvalidV2Response },
        .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":\"test\",\"error\":{}}", .err = error.InvalidV2Response },
        .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":\"test\",\"result\":[]}", .err = error.InvalidV2EventResult },
        .{
            .body = "{\"jsonrpc\":\"2.0\",\"id\":\"test\",\"result\":{\"events\":{}}}",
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
    return "{{\"jsonrpc\":\"2.0\",\"id\":\"test\",\"result\":{{\"events\":[" ++ event_format ++ "]}}}}";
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
    report_ws.resetV2ResponseTrackingForTest();
    defer report_ws.resetV2ResponseTrackingForTest();
    try report_ws.processV2ResponseBodyForTest(std.testing.allocator, .{},
        \\{"jsonrpc":"2.0","id":"test","result":{"events":[
        \\{"id":"ev-report-1","method":"agent.message","params":{"text":"hello"}}],"status":"ok"}}
    );

    const exchange = try postV2Test("{\"counter\":1}", false,
        \\{"jsonrpc":"2.0","id":"$request_id","result":{"status":"ok"}}
    );
    defer exchange.request.deinit();
    try exchange.result;
    const root = try expectObject(exchange.request.value);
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

const V2TestExchange = struct {
    request: std.json.Parsed(std.json.Value),
    result: anyerror!void,
};

fn postV2Test(
    report: ?[]const u8,
    disable_web_ssh: bool,
    response_template: []const u8,
) !V2TestExchange {
    const allocator = std.testing.allocator;
    const io = std.Options.debug_io;
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const endpoint = try std.fmt.allocPrint(
        allocator,
        "http://127.0.0.1:{d}",
        .{listener.socket.address.getPort()},
    );
    defer allocator.free(endpoint);
    const cfg: config.Config = .{
        .endpoint = endpoint,
        .token = "tok",
        .disable_compression = true,
        .disable_web_ssh = disable_web_ssh,
        .max_retries = 0,
    };
    var result: anyerror!void = undefined;
    const client = try std.Thread.spawn(.{}, postV2TestRequest, .{ cfg, report, &result });
    const request = serveV2TestResponse(&listener, response_template);
    client.join();
    return .{ .request = try request, .result = result };
}

fn postV2TestRequest(cfg: config.Config, report: ?[]const u8, result: *anyerror!void) void {
    result.* = if (report) |payload|
        report_ws.postV2ReportPayloadForTest(std.testing.allocator, cfg, payload)
    else
        report_ws.postV2PullOnceForTest(std.testing.allocator, cfg);
}

fn serveV2TestResponse(
    listener: *std.Io.net.Server,
    response_template: []const u8,
) !std.json.Parsed(std.json.Value) {
    const allocator = std.testing.allocator;
    const io = std.Options.debug_io;
    const stream = try listener.accept(io);
    defer stream.close(io);
    var read_buffer: [4096]u8 = undefined;
    var write_buffer: [4096]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    var writer = stream.writer(io, &write_buffer);
    var server = std.http.Server.init(&reader.interface, &writer.interface);
    var request = try server.receiveHead();
    try std.testing.expectEqual(.POST, request.head.method);
    try std.testing.expectEqualStrings("/api/clients/v2/rpc?token=tok", request.head.target);
    var body_buffer: [4096]u8 = undefined;
    var json_reader = std.json.Reader.init(allocator, try request.readerExpectContinue(&body_buffer));
    defer json_reader.deinit();
    const parsed = try std.json.parseFromTokenSource(std.json.Value, allocator, &json_reader, .{});
    errdefer parsed.deinit();
    const id = (try expectObject(parsed.value)).get("id") orelse return error.TestUnexpectedResult;
    if (id != .string) return error.TestUnexpectedResult;
    const response = try std.mem.replaceOwned(u8, allocator, response_template, "$request_id", id.string);
    defer allocator.free(response);
    try request.respond(response, .{ .keep_alive = false });
    return parsed;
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
        \\{"jsonrpc":"2.0","id":"test","result":{"events":[
        \\  null,
        \\  {"id":"same","method":"agent.message"},
        \\  {"id":"same","method":"agent.event"},
        \\  {"id":"","method":"agent.event"},
        \\  {"method":"agent.event"},
        \\  {"id":42,"method":"agent.event"},
        \\  {"id":"missing-method"},
        \\  {"id":"invalid-method","method":42},
        \\  {"id":"unknown","method":"agent.unknown"}
        \\]}}
    ;
    try report_ws.processV2ResponseBodyForTest(std.testing.allocator, .{}, body);
    try expectV2Acks(&.{"same"});
}

test "v2 report and pull keep ACKs after HTTP 200 invalid responses" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { body: []const u8, err: anyerror }{
        .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":\"$request_id\",\"error\":{\"code\":-32000}}", .err = error.InvalidV2Response },
        .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":\"$request_id\"}", .err = error.InvalidV2Response },
        .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":\"$request_id\",\"result\":[]}", .err = error.InvalidV2EventResult },
        .{
            .body =
            \\{"jsonrpc":"2.0","id":"wrong","result":{"events":[
            \\{"id":"unexpected","method":"agent.message"}]}}
            ,
            .err = error.InvalidV2Response,
        },
        .{ .body = "{\"jsonrpc\":\"2.0\",\"result\":{}}", .err = error.InvalidV2Response },
        .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":42,\"result\":{}}", .err = error.InvalidV2Response },
        .{ .body = "{\"jsonrpc\":", .err = error.UnexpectedEndOfInput },
        .{ .body = "", .err = error.UnexpectedEndOfInput },
    };
    report_ws.resetV2ResponseTrackingForTest();
    defer report_ws.resetV2ResponseTrackingForTest();
    try report_ws.processV2ResponseBodyForTest(allocator, .{},
        \\{"jsonrpc":"2.0","id":"test","result":{"events":[{"id":"retry","method":"agent.message"}]}}
    );
    for ([_]?[]const u8{ "{}", null }) |report| {
        for (cases) |case| {
            const exchange = try postV2Test(report, false, case.body);
            defer exchange.request.deinit();
            try std.testing.expectError(case.err, exchange.result);
            try expectV2Acks(&.{"retry"});
        }
    }
}

test "v2 seen ring wraps and evicts oldest IDs without refreshing duplicates" {
    const allocator = std.testing.failing_allocator;
    var seen: report_v2.SeenEventRing = .{};
    defer seen.reset(allocator);
    var buffer: [32]u8 = undefined;
    for (0..258) |index| {
        const id = try std.fmt.bufPrint(&buffer, "ev-{d}", .{index});
        try std.testing.expect(try seen.insert(allocator, id));
    }
    try std.testing.expect(!try seen.insert(allocator, "ev-2"));
    try std.testing.expect(!try seen.insert(allocator, "ev-257"));
    try std.testing.expect(try seen.insert(allocator, "ev-0"));
    try std.testing.expect(try seen.insert(allocator, "ev-1"));
    try std.testing.expect(!try seen.insert(allocator, "ev-4"));
    try std.testing.expect(try seen.insert(allocator, "ev-2"));
    try std.testing.expect(try seen.insert(allocator, "ev-3"));
}

test "v2 seen ring forgets and re-marks a wrapped entry in FIFO order" {
    const allocator = std.testing.failing_allocator;
    var seen: report_v2.SeenEventRing = .{};
    defer seen.reset(allocator);
    var buffer: [32]u8 = undefined;
    for (0..257) |index| {
        const id = try std.fmt.bufPrint(&buffer, "ev-{d}", .{index});
        try std.testing.expect(try seen.insert(allocator, id));
    }
    seen.forget(allocator, "ev-2");
    try std.testing.expect(try seen.insert(allocator, "ev-2"));
    try std.testing.expect(try seen.insert(allocator, "ev-257"));
    try std.testing.expect(try seen.insert(allocator, "ev-258"));
    try std.testing.expect(!try seen.insert(allocator, "ev-256"));
    try std.testing.expect(!try seen.insert(allocator, "ev-2"));
    try std.testing.expect(try seen.insert(allocator, "ev-3"));
}

fn fillV2AckQueue(allocator: std.mem.Allocator) !void {
    var buffer: [256]u8 = undefined;
    for (0..512) |index| {
        const prefix = if (index == 0) "long" ** 17 else "ack";
        const body = try std.fmt.bufPrint(&buffer, v2EventFormat(
            "{{\"id\":\"{s}-{d}\",\"method\":\"agent.event\"}}",
        ), .{ prefix, index });
        try report_ws.processV2ResponseBodyForTest(allocator, .{}, body);
    }
}

test "v2 response accepts the skipped overflow event after ACKs drain" {
    const allocator = std.testing.allocator;
    report_ws.resetV2ResponseTrackingForTest();
    defer report_ws.resetV2ResponseTrackingForTest();
    try fillV2AckQueue(allocator);

    const overflow_event =
        \\{"id":"overflow","method":"agent.event"}
    ;
    const redelivery = std.fmt.comptimePrint(v2EventFormat("{s}"), .{overflow_event});
    try report_ws.processV2ResponseBodyForTest(allocator, .{}, redelivery);

    const snapshot = try report_ws.snapshotV2AckEventIDsForTest(allocator);
    defer {
        for (snapshot) |id| allocator.free(id);
        allocator.free(snapshot);
    }
    try std.testing.expectEqual(512, snapshot.len);
    var buffer: [256]u8 = undefined;
    for (snapshot, 0..) |id, index| {
        const prefix = if (index == 0) "long" ** 17 else "ack";
        const expected = try std.fmt.bufPrint(&buffer, "{s}-{d}", .{ prefix, index });
        try std.testing.expectEqualStrings(expected, id);
    }

    report_v2.clearV2AckEventIDsForTest(snapshot);
    try expectV2Acks(&.{});

    // A seen ID would bypass the request-ID allocation and acknowledge the probe.
    const probe = std.fmt.comptimePrint(v2EventFormat("{s}"), .{
        \\{"id":"overflow","method":"agent.terminal.request","params":{"request_id":"valid"}}
        ,
    });
    var probe_allocator = try failAfterParsingV2Response(probe);
    try report_ws.processV2ResponseBodyForTest(probe_allocator.allocator(), .{}, probe);
    try std.testing.expect(probe_allocator.has_induced_failure);
    try expectV2Acks(&.{});

    try report_ws.processV2ResponseBodyForTest(allocator, .{}, redelivery);
    try expectV2Acks(&.{"overflow"});
}

test "v2 full ACK queue still handles ID-less events and pending ACK redeliveries" {
    const allocator = std.testing.allocator;
    report_ws.resetV2ResponseTrackingForTest();
    defer report_ws.resetV2ResponseTrackingForTest();
    try fillV2AckQueue(allocator);

    const sent = try report_ws.snapshotV2AckEventIDsForTest(allocator);
    defer {
        for (sent) |id| allocator.free(id);
        allocator.free(sent);
    }
    try std.testing.expectEqual(512, sent.len);

    const batch =
        \\{"jsonrpc":"2.0","id":"test","result":{"events":[
        \\{"id":"overflow","method":"agent.event"},
        \\{"method":"agent.ping","params":{
        \\"ping_task_id":1,"ping_type":"tcp","ping_target":"localhost:80"}},
        \\{"id":"ack-511","method":"agent.event"}
        \\]}}
    ;
    // The ping's first allocation proves dispatch reached it without starting a worker.
    var failing = try failAfterParsingV2Response(batch);
    try report_v2.processV2ResponseBodyWithSentAcksForTest(
        failing.allocator(),
        .{},
        batch,
        "test",
        sent,
    );
    try std.testing.expect(failing.has_induced_failure);

    report_v2.clearV2AckEventIDsForTest(sent);
    try expectV2Acks(&.{"ack-511"});
}

test "v2 tracking frees long IDs on forget, backpressure and reset, including on OOM" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkLongEventIDs, .{});
}

fn checkLongEventIDs(allocator: std.mem.Allocator) !void {
    const inline_id = "a" ** 64;
    const long_id = inline_id ++ "b";
    var seen: report_v2.SeenEventRing = .{};
    defer seen.reset(allocator);
    try std.testing.expect(try seen.insert(std.testing.failing_allocator, inline_id));
    try std.testing.expect(try seen.insert(allocator, long_id));
    try std.testing.expect(!try seen.insert(std.testing.failing_allocator, long_id));
    seen.forget(allocator, long_id);
    try std.testing.expect(try seen.insert(allocator, long_id));
    try std.testing.expect(!try seen.insert(std.testing.failing_allocator, inline_id));

    var acks: report_v2.AckEventQueue = .{};
    defer acks.reset(allocator);
    try std.testing.expect(try acks.insert(allocator, long_id));
    try std.testing.expect(!try acks.insert(std.testing.failing_allocator, long_id));
    var buffer: [32]u8 = undefined;
    for (0..511) |index| {
        const id = try std.fmt.bufPrint(&buffer, "ack-{d}", .{index});
        try std.testing.expect(try acks.insert(std.testing.failing_allocator, id));
    }
    try std.testing.expectError(
        error.AckQueueFull,
        acks.insert(std.testing.failing_allocator, long_id ++ "c"),
    );
    try std.testing.expectEqual(512, acks.len);
    try std.testing.expect(!try acks.insert(std.testing.failing_allocator, long_id));
    for (0..511) |index| {
        const id = try std.fmt.bufPrint(&buffer, "ack-{d}", .{index});
        try std.testing.expect(!try acks.insert(std.testing.failing_allocator, id));
    }
}

test "v2 ACK snapshots own their IDs and release partial copies on OOM" {
    const allocator = std.testing.allocator;
    report_ws.resetV2ResponseTrackingForTest();
    defer report_ws.resetV2ResponseTrackingForTest();
    try report_ws.processV2ResponseBodyForTest(allocator, .{},
        \\{"jsonrpc":"2.0","id":"test","result":{"events":[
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
        \\{"jsonrpc":"2.0","id":"test","result":{"events":[{"id":"retry","method":"agent.ping",
        \\"params":{"ping_task_id":1,"ping_type":"tcp","ping_target":"localhost:80"}}]}}
    ;
    var failing = try failAfterParsingV2Response(body);
    failing.fail_index += 1;
    try report_ws.processV2ResponseBodyForTest(failing.allocator(), .{}, body);
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    try expectV2Acks(&.{});
}

test "v1 and v2 WebSocket reports larger than 4 KiB fit the 8 KiB stack without allocating" {
    const snap: common.Snapshot = .{ .gpu_json = "{\"name\":\"" ++ "g" ** 4096 ++ "\"}", .message = "ok\nready" };
    for ([_]i32{ 1, 2 }) |version| {
        var stack: [8192]u8 = undefined;
        var overflow: std.Io.Writer.Allocating = .init(std.testing.failing_allocator);
        defer overflow.deinit();
        const payload = try report_ws.formatReportMessageForTest(&stack, &overflow, snap, version);
        try std.testing.expect(payload.len > 4096);
        try std.testing.expect(payload.ptr == @as([*]const u8, &stack));
        try std.testing.expectEqual(0, overflow.written().len);
        try expectReportMessage(payload, snap, version);
    }
}

test "v1 and v2 WebSocket reports with oversized GPU JSON skip the stack writer" {
    const snap: common.Snapshot = .{
        .gpu_json = "{\"name\":\"" ++ "g" ** 8192 ++ "\"}",
        .message = "after gpu",
    };
    for ([_]i32{ 1, 2 }) |version| {
        var stack = [_]u8{0} ** 8192;
        var overflow: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer overflow.deinit();
        const payload = try report_ws.formatReportMessageForTest(&stack, &overflow, snap, version);
        try std.testing.expect(payload.len > stack.len);
        try std.testing.expect(payload.ptr == overflow.written().ptr);
        try std.testing.expect(std.mem.allEqual(u8, &stack, 0));
        try expectReportMessage(payload, snap, version);
    }
}

test "WebSocket reports fall back to overflow when the message fills the stack" {
    const snap: common.Snapshot = .{ .message = "m" ** 8192 };
    var stack = [_]u8{0} ** 8192;
    var failing: std.Io.Writer.Allocating = .init(std.testing.failing_allocator);
    defer failing.deinit();
    try std.testing.expectError(error.OutOfMemory, report_ws.formatReportMessageForTest(&stack, &failing, snap, 2));
    try std.testing.expectEqual(@as(u8, '{'), stack[0]);

    var overflow: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer overflow.deinit();
    const payload = try report_ws.formatReportMessageForTest(&stack, &overflow, snap, 2);
    try std.testing.expect(payload.ptr == overflow.written().ptr);
    try expectReportMessage(payload, snap, 2);
}

fn expectReportMessage(payload: []const u8, snap: common.Snapshot, version: i32) !void {
    var buf: [16384]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    if (version >= 2) {
        try writer.writeAll(
            \\{"jsonrpc":"2.0","method":"agent.report","params":{"report":
        );
    }
    try report_json.writeReportJson(&writer, snap);
    if (version >= 2) try writer.writeAll("}}");
    try std.testing.expectEqualStrings(writer.buffered(), payload);
}

test "v2 alloc helpers preserve exact wire bytes and clean up after allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkV2AllocWire, .{});
}

fn checkV2AllocWire(allocator: std.mem.Allocator) !void {
    const raw = "{ \"n\": 1 }";
    const id = "r\"1";
    const acks: []const []const u8 = &.{ "a\n1", "b\\2" };
    try expectOwnedWire(allocator, try v2.allocReportNotification(allocator, raw),
        \\{"jsonrpc":"2.0","method":"agent.report","params":{"report":{ "n": 1 }}}
    );
    try expectOwnedWire(allocator, try v2.allocReportRequest(allocator, id, raw, acks),
        \\{"jsonrpc":"2.0","method":"agent.report","params":{"report":{ "n": 1 },"ack_event_ids":["a\n1","b\\2"]},"id":"r\"1"}
    );
    try expectOwnedWire(allocator, try v2.allocBasicInfoNotification(allocator, raw),
        \\{"jsonrpc":"2.0","method":"agent.basicInfo","params":{"info":{ "n": 1 }}}
    );
    try expectOwnedWire(allocator, try v2.allocPingResultNotification(allocator, 42, "t\"cp", -5, "now"),
        \\{"jsonrpc":"2.0","method":"agent.pingResult","params":{"task_id":42,"ping_type":"t\"cp","value":-5,"finished_at":"now"}}
    );
    try expectOwnedWire(allocator, try v2.allocTaskResultNotification(allocator, id, "out\n\\", -2, "now\t"),
        \\{"jsonrpc":"2.0","method":"agent.taskResult","params":{"task_id":"r\"1","result":"out\n\\","exit_code":-2,"finished_at":"now\t"}}
    );
    try expectOwnedWire(allocator, try v2.allocPullRequest(allocator, id, .{
        .capabilities = &.{ "e\"xec", "ping" },
        .ack_event_ids = acks,
    }),
        \\{"jsonrpc":"2.0","method":"agent.pull","params":{"capabilities":["e\"xec","ping"],"ack_event_ids":["a\n1","b\\2"]},"id":"r\"1"}
    );
}

fn expectOwnedWire(allocator: std.mem.Allocator, actual: []u8, expected: []const u8) !void {
    defer allocator.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
}

test "v1 and v2 terminal dispatch reject unsafe IDs before allocating a worker or dialing" {
    const net = @import("net");
    const messages = @import("src/protocol/ws_message.zig");
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var listener = try net.initIp4(.{ 127, 0, 0, 1 }, 0).listen(io, .{});
    defer listener.deinit(io);
    var buf: [64]u8 = undefined;
    const endpoint = try std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}", .{listener.socket.address.getPort()});
    var conn: @import("src/protocol/ws_client.zig").Client = .{};
    defer report_ws.resetV2ResponseTrackingForTest();
    for ([_]bool{ false, true }) |disabled| {
        const cfg: config.Config = .{ .endpoint = endpoint, .token = "t", .disable_web_ssh = disabled };
        for ([_][]const u8{ "", "   ", "\t\n", "a" ** 257, "id&x=1", "id?x=1" }) |id| {
            const v1 = .{ .message = "terminal", .request_id = id };
            const event = .{ .jsonrpc = "2.0", .method = "agent.terminal.request", .params = .{ .request_id = id } };
            inline for (.{ v1, event }) |wire| {
                const bytes = try std.json.Stringify.valueAlloc(allocator, wire, .{});
                defer allocator.free(bytes);
                const msg = try messages.parseServerMessage(allocator, bytes);
                defer msg.deinit(allocator);
                try std.testing.expectEqual(.terminal, msg.kind);
                try std.testing.expectEqualStrings(id, msg.request_id);
                var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
                try report_v2.handleServerMessage(failing.allocator(), &conn, cfg, msg);
                try std.testing.expect(!failing.has_induced_failure);
                try std.testing.expect(!try net.hasPendingConnectionForTest(&listener));
            }
            report_ws.resetV2ResponseTrackingForTest();
            var body_buf: [768]u8 = undefined;
            const body = try std.fmt.bufPrint(&body_buf, v2EventFormat(
                "{{\"id\":\"invalid\",\"method\":\"agent.terminal.request\",\"params\":{f}}}",
            ), .{std.json.fmt(event.params, .{})});
            var failing = try failAfterParsingV2Response(body);
            try report_ws.processV2ResponseBodyForTest(failing.allocator(), cfg, body);
            try std.testing.expect(!failing.has_induced_failure);
            try expectV2Acks(&.{"invalid"});
            try std.testing.expect(!try net.hasPendingConnectionForTest(&listener));
        }
    }
}
