const std = @import("std");
const platform_common = @import("src/platform/common.zig");
const json_helpers = @import("test/json_test_helpers.zig");
const basic_info = @import("src/protocol/basic_info.zig");
const v2 = @import("src/protocol/v2.zig");
const config = @import("src/config.zig");
const local_http = @import("test/local_http.zig");

test "basic info v2 upload sends rpc request and accepts response" {
    const body = "{\"jsonrpc\":\"2.0\",\"result\":{\"status\":\"ok\"}}";
    const response = std.fmt.comptimePrint(
        "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
        .{ body.len, body },
    );
    const responses = [_][]const u8{response};
    var server = try local_http.Server.start(std.testing.allocator, &responses);

    basic_info.initRequestedProtocolVersionForTest(2);
    basic_info.resetConnectionProtocolVersionForTest();
    defer basic_info.resetConnectionProtocolVersionForTest();

    const endpoint = try server.url(std.testing.allocator, "");
    defer std.testing.allocator.free(endpoint);
    const cfg = config.Config{
        .endpoint = endpoint,
        .token = "tok",
        .disable_compression = true,
        .max_retries = 0,
    };
    try basic_info.uploadV2(std.testing.allocator, cfg, sampleBasicInfo(), true);

    var completed = try server.finish();
    defer completed.deinit();

    try std.testing.expectEqual(@as(usize, 1), completed.requests.len);
    const request = completed.requests[0];
    try std.testing.expectEqualStrings("POST /api/clients/v2/rpc?token=tok HTTP/1.1", request.requestLine());
    try std.testing.expectEqualStrings("komari-zig-agent", request.header("User-Agent").?);
    try std.testing.expectEqualStrings("application/json", request.header("Content-Type").?);
    try std.testing.expect(request.header("Content-Encoding") == null);

    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, request.body, .{});
    defer parsed.deinit();
    const root = try json_helpers.expectObject(parsed.value);
    try json_helpers.expectStringField(root, "jsonrpc", "2.0");
    try json_helpers.expectStringField(root, "method", "agent.basicInfo");
}

test "basic info v2 upload gzips body by default" {
    const body = "{\"jsonrpc\":\"2.0\",\"result\":{\"status\":\"ok\"}}";
    const response = std.fmt.comptimePrint(
        "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
        .{ body.len, body },
    );
    const responses = [_][]const u8{response};
    var server = try local_http.Server.start(std.testing.allocator, &responses);
    errdefer server.join() catch unreachable;

    basic_info.initRequestedProtocolVersionForTest(2);
    basic_info.resetConnectionProtocolVersionForTest();
    defer basic_info.resetConnectionProtocolVersionForTest();

    const endpoint = try server.url(std.testing.allocator, "");
    defer std.testing.allocator.free(endpoint);
    const cfg = config.Config{
        .endpoint = endpoint,
        .token = "tok",
        .max_retries = 0,
    };
    try basic_info.uploadV2(std.testing.allocator, cfg, sampleBasicInfo(), true);

    var completed = try server.finish();
    defer completed.deinit();

    try std.testing.expectEqual(@as(usize, 1), completed.requests.len);
    const request = completed.requests[0];
    try std.testing.expectEqualStrings("gzip", request.header("Content-Encoding").?);

    const decoded = try decompressGzip(std.testing.allocator, request.body);
    defer std.testing.allocator.free(decoded);

    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, decoded, .{});
    defer parsed.deinit();
    const root = try json_helpers.expectObject(parsed.value);
    try json_helpers.expectStringField(root, "jsonrpc", "2.0");
    try json_helpers.expectStringField(root, "method", "agent.basicInfo");
}

test "basic info v2 rejects rpc error responses" {
    const body = "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32000,\"message\":\"boom\"}}";
    const response = std.fmt.comptimePrint(
        "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
        .{ body.len, body },
    );
    const responses = [_][]const u8{response};
    var server = try local_http.Server.start(std.testing.allocator, &responses);
    defer server.join() catch unreachable;

    basic_info.initRequestedProtocolVersionForTest(2);
    basic_info.resetConnectionProtocolVersionForTest();
    defer basic_info.resetConnectionProtocolVersionForTest();

    const endpoint = try server.url(std.testing.allocator, "");
    defer std.testing.allocator.free(endpoint);
    const cfg = config.Config{
        .endpoint = endpoint,
        .token = "tok",
        .disable_compression = true,
        .max_retries = 0,
    };
    try std.testing.expectError(error.InvalidV2Response, basic_info.uploadV2(std.testing.allocator, cfg, sampleBasicInfo(), true));
}

test "basic info v2 falls back to v1 after three transport failures" {
    const responses = [_][]const u8{
        "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
    };
    var server = try local_http.Server.start(std.testing.allocator, &responses);

    basic_info.initRequestedProtocolVersionForTest(2);
    basic_info.resetConnectionProtocolVersionForTest();
    defer basic_info.resetConnectionProtocolVersionForTest();

    const endpoint = try server.url(std.testing.allocator, "");
    defer std.testing.allocator.free(endpoint);
    const cfg = config.Config{
        .endpoint = endpoint,
        .token = "tok",
        .disable_compression = true,
        .max_retries = 0,
    };

    try std.testing.expectError(error.HttpStatusNotOk, basic_info.uploadV2(std.testing.allocator, cfg, sampleBasicInfo(), true));
    try std.testing.expectError(error.HttpStatusNotOk, basic_info.uploadV2(std.testing.allocator, cfg, sampleBasicInfo(), true));
    try basic_info.uploadV2(std.testing.allocator, cfg, sampleBasicInfo(), true);

    var completed = try server.finish();
    defer completed.deinit();

    try std.testing.expectEqual(@as(usize, 4), completed.requests.len);
    try std.testing.expectEqualStrings("POST /api/clients/v2/rpc?token=tok HTTP/1.1", completed.requests[0].requestLine());
    try std.testing.expectEqualStrings("POST /api/clients/v2/rpc?token=tok HTTP/1.1", completed.requests[1].requestLine());
    try std.testing.expectEqualStrings("POST /api/clients/v2/rpc?token=tok HTTP/1.1", completed.requests[2].requestLine());
    try std.testing.expectEqualStrings("POST /api/clients/uploadBasicInfo?token=tok HTTP/1.1", completed.requests[3].requestLine());
    try std.testing.expectEqual(@as(i32, 1), basic_info.uploadProtocolVersionForTest());
}

test "basic info v2 falls back to v1 after three invalid rpc responses" {
    const invalid_body = "{\"jsonrpc\":\"1.0\"}";
    const invalid_response = std.fmt.comptimePrint(
        "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
        .{ invalid_body.len, invalid_body },
    );
    const responses = [_][]const u8{
        invalid_response,
        invalid_response,
        invalid_response,
        "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
    };
    var server = try local_http.Server.start(std.testing.allocator, &responses);
    errdefer server.join() catch unreachable;

    basic_info.initRequestedProtocolVersionForTest(2);
    basic_info.resetConnectionProtocolVersionForTest();
    defer basic_info.resetConnectionProtocolVersionForTest();

    const endpoint = try server.url(std.testing.allocator, "");
    defer std.testing.allocator.free(endpoint);
    const cfg = config.Config{
        .endpoint = endpoint,
        .token = "tok",
        .disable_compression = true,
        .max_retries = 0,
    };

    try std.testing.expectError(error.InvalidV2Response, basic_info.uploadV2(std.testing.allocator, cfg, sampleBasicInfo(), true));
    try std.testing.expectError(error.InvalidV2Response, basic_info.uploadV2(std.testing.allocator, cfg, sampleBasicInfo(), true));
    try basic_info.uploadV2(std.testing.allocator, cfg, sampleBasicInfo(), true);

    var completed = try server.finish();
    defer completed.deinit();

    try std.testing.expectEqual(@as(usize, 4), completed.requests.len);
    try std.testing.expectEqualStrings("POST /api/clients/v2/rpc?token=tok HTTP/1.1", completed.requests[0].requestLine());
    try std.testing.expectEqualStrings("POST /api/clients/v2/rpc?token=tok HTTP/1.1", completed.requests[1].requestLine());
    try std.testing.expectEqualStrings("POST /api/clients/v2/rpc?token=tok HTTP/1.1", completed.requests[2].requestLine());
    try std.testing.expectEqualStrings("POST /api/clients/uploadBasicInfo?token=tok HTTP/1.1", completed.requests[3].requestLine());
    try std.testing.expectEqual(@as(i32, 1), basic_info.uploadProtocolVersionForTest());
}

const prepared_info_json =
    \\{"cpu_name": "prepared CPU", "kernel_version": "prepared kernel", "cpu_physical_cores": 4}
;
const prepared_rpc = "{\"jsonrpc\":\"2.0\",\"method\":\"agent.basicInfo\",\"params\":{\"info\":" ++
    prepared_info_json ++ "}}";
const prepared_v1_request_line = "POST /api/clients/uploadBasicInfo?token=tok HTTP/1.1";
const prepared_v2_request_line = "POST /api/clients/v2/rpc?token=tok HTTP/1.1";
const ok_response = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";

test "prepared basic info v2 sends the supplied JSON with gzip" {
    try expectPreparedV2Upload(false);
}

test "prepared basic info v2 sends the supplied JSON without compression" {
    try expectPreparedV2Upload(true);
}

fn expectPreparedV2Upload(disable_compression: bool) !void {
    const allocator = std.testing.allocator;
    var server = try local_http.Server.start(allocator, &.{ok_response});
    const endpoint = try server.url(allocator, "");
    defer allocator.free(endpoint);
    basic_info.initRequestedProtocolVersionForTest(2);
    basic_info.resetConnectionProtocolVersionForTest();
    defer basic_info.resetConnectionProtocolVersionForTest();

    const cfg = config.Config{
        .endpoint = endpoint,
        .token = "tok",
        .disable_compression = disable_compression,
        .max_retries = 0,
    };
    try basic_info.uploadPrepared(allocator, cfg, sampleBasicInfo(), prepared_info_json);
    var completed = try server.finish();
    defer completed.deinit();

    try std.testing.expectEqual(@as(usize, 1), completed.requests.len);
    const request = completed.requests[0];
    try std.testing.expectEqualStrings(prepared_v2_request_line, request.requestLine());
    if (disable_compression) {
        try std.testing.expectEqual(null, request.header("Content-Encoding"));
        try std.testing.expectEqualStrings(prepared_rpc, request.body);
    } else {
        try std.testing.expectEqualStrings("gzip", request.header("Content-Encoding") orelse "");
        const decoded = try decompressGzip(allocator, request.body);
        defer allocator.free(decoded);
        try std.testing.expectEqualStrings(prepared_rpc, decoded);
    }
}

test "prepared basic info v2 reuses the supplied JSON on v1 fallback" {
    const allocator = std.testing.allocator;
    const invalid_rpc = "{\"jsonrpc\":\"1.0\"}";
    const invalid_response = std.fmt.comptimePrint(
        "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
        .{ invalid_rpc.len, invalid_rpc },
    );
    const responses = [_][]const u8{ invalid_response, invalid_response, invalid_response, ok_response };
    var server = try local_http.Server.start(allocator, &responses);
    const endpoint = try server.url(allocator, "");
    defer allocator.free(endpoint);
    basic_info.initRequestedProtocolVersionForTest(2);
    basic_info.resetConnectionProtocolVersionForTest();
    defer basic_info.resetConnectionProtocolVersionForTest();

    const cfg = config.Config{
        .endpoint = endpoint,
        .token = "tok",
        .disable_compression = true,
        .max_retries = 0,
    };
    const info = sampleBasicInfo();
    for (0..2) |_| {
        try std.testing.expectError(
            error.InvalidV2Response,
            basic_info.uploadPrepared(allocator, cfg, info, prepared_info_json),
        );
    }
    try basic_info.uploadPrepared(allocator, cfg, info, prepared_info_json);
    var completed = try server.finish();
    defer completed.deinit();

    try std.testing.expectEqual(responses.len, completed.requests.len);
    for (completed.requests[0..3]) |request| {
        try std.testing.expectEqualStrings(prepared_v2_request_line, request.requestLine());
        try std.testing.expectEqualStrings(prepared_rpc, request.body);
    }
    const fallback = completed.requests[3];
    try std.testing.expectEqualStrings(prepared_v1_request_line, fallback.requestLine());
    try std.testing.expectEqualStrings(prepared_info_json, fallback.body);
    try std.testing.expectEqual(@as(i32, 1), basic_info.uploadProtocolVersionForTest());
}

test "prepared basic info v1 uses the supplied JSON and serializes the reduced fallback" {
    const allocator = std.testing.allocator;
    const responses = [_][]const u8{
        "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        ok_response,
    };
    var server = try local_http.Server.start(allocator, &responses);
    const endpoint = try server.url(allocator, "");
    defer allocator.free(endpoint);
    basic_info.initRequestedProtocolVersionForTest(1);
    basic_info.resetConnectionProtocolVersionForTest();
    defer basic_info.initRequestedProtocolVersionForTest(2);
    defer basic_info.resetConnectionProtocolVersionForTest();

    const cfg = config.Config{ .endpoint = endpoint, .token = "tok", .max_retries = 0 };
    const info = sampleBasicInfo();
    try basic_info.uploadPrepared(allocator, cfg, info, prepared_info_json);
    var completed = try server.finish();
    defer completed.deinit();

    try std.testing.expectEqual(responses.len, completed.requests.len);
    for (completed.requests) |request| {
        try std.testing.expectEqualStrings(prepared_v1_request_line, request.requestLine());
    }
    try std.testing.expectEqualStrings(prepared_info_json, completed.requests[0].body);
    const reduced_json = try basic_info.allocBasicInfoJson(allocator, info, false, false);
    defer allocator.free(reduced_json);
    try std.testing.expectEqualStrings(reduced_json, completed.requests[1].body);
}

fn sampleBasicInfo() basic_info.BasicInfo {
    return .{
        .cpu = .{
            .name = "CPU",
            .architecture = "amd64",
            .cores = 8,
            .physical_cores = 4,
        },
        .os_name = "linux",
        .kernel_version = "6.1.0",
        .ipv4 = "192.0.2.1",
        .ipv6 = "2001:db8::1",
        .mem_total = 1024,
        .swap_total = 2048,
        .disk_total = 4096,
        .gpu_name = "GPU",
        .virtualization = "kvm",
    };
}

fn decompressGzip(allocator: std.mem.Allocator, compressed: []const u8) ![]u8 {
    var reader: std.Io.Reader = .fixed(compressed);
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    var history: [std.compress.flate.max_window_len]u8 = undefined;
    var decompress: std.compress.flate.Decompress = .init(&reader, .gzip, history[0..]);
    _ = try decompress.reader.streamRemaining(&out.writer);
    return try out.toOwnedSlice();
}

test "v2 notifications and pull requests encode their wire payloads" {
    const allocator = std.testing.allocator;
    const finished_at = "2024-02-29T00:00:00Z";
    const cases = .{
        .{
            v2.allocReportNotification, .{"{\"cpu\":15}"},
            \\{"jsonrpc":"2.0","method":"agent.report","params":{"report":{"cpu":15}}}
            ,
        },
        .{
            v2.allocPingResultNotification, .{ 42, "icmp", -1, finished_at },
            \\{"jsonrpc":"2.0","method":"agent.pingResult","params":{"task_id":42,"ping_type":"icmp","value":-1,"finished_at":"2024-02-29T00:00:00Z"}}
            ,
        },
        .{
            v2.allocTaskResultNotification, .{ "task-42", "a\"b\n", 3, finished_at },
            \\{"jsonrpc":"2.0","method":"agent.taskResult","params":{"task_id":"task-42","result":"a\"b\n","exit_code":3,"finished_at":"2024-02-29T00:00:00Z"}}
            ,
        },
        .{
            v2.allocPullRequest,
            .{ "pull-1", v2.PullParams{
                .capabilities = &.{ "ping", "exec" },
                .ack_event_ids = &.{ "event-1", "event-2" },
            } },
            \\{"jsonrpc":"2.0","method":"agent.pull","params":{"capabilities":["ping","exec"],"ack_event_ids":["event-1","event-2"]},"id":"pull-1"}
            ,
        },
    };
    inline for (cases) |case| {
        const json = try @call(.auto, case[0], .{allocator} ++ case[1]);
        defer allocator.free(json);
        try std.testing.expectEqualStrings(case[2], json);
    }
}

test "v2 response parser distinguishes results, RPC errors and invalid input" {
    const allocator = std.testing.allocator;

    var body = "{\"jsonrpc\":\"2.0\",\"result\":{\"status\":\"ok\"}}".*;
    const result = try v2.parseResponse(allocator, &body);
    defer result.deinit();
    @memset(&body, 0);
    try std.testing.expectEqual(null, result.rpc_error);
    try json_helpers.expectStringField(try json_helpers.expectObject(result.result orelse return error.TestUnexpectedResult), "status", "ok");

    const failure = try v2.parseResponse(allocator,
        \\{"jsonrpc":"2.0","error":{"code":-32000,"message":"request failed"}}
    );
    defer failure.deinit();
    try std.testing.expectEqual(null, failure.result);
    const rpc_error = failure.rpc_error orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(-32000, rpc_error.code);
    try std.testing.expectEqualStrings("request failed", rpc_error.message);

    const invalid = [_]struct { json: []const u8, expected: anyerror }{
        .{ .json = "{\"jsonrpc\":\"1.0\",\"result\":{}}", .expected = error.InvalidV2Response },
        .{ .json = "{\"jsonrpc\":", .expected = error.UnexpectedEndOfInput },
    };
    for (invalid) |case| {
        try std.testing.expectError(case.expected, v2.parseResponse(allocator, case.json));
    }
}

test "v2 event results parse arrays and reject invalid shapes" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { json: []const u8, count: usize }{
        .{
            .json =
            \\{"status":"ok","events":[{"id":"evt-1","method":"agent.ping","params":{"host":"example.com"}}]}
            ,
            .count = 1,
        },
        .{ .json = "{\"status\":\"ok\",\"events\":[]}", .count = 0 },
    };
    for (cases) |case| {
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, case.json, .{});
        defer parsed.deinit();
        const result = try v2.parseEventResult(allocator, parsed.value);
        defer v2.deinitEventResult(allocator, result);
        try std.testing.expectEqualStrings("ok", result.status);
        try std.testing.expectEqual(case.count, result.events.len);
        for (result.events) |event| {
            try std.testing.expectEqualStrings("evt-1", event.id);
            try std.testing.expectEqualStrings("agent.ping", event.method);
            const params = try json_helpers.expectObject(event.params orelse return error.TestUnexpectedResult);
            try json_helpers.expectStringField(params, "host", "example.com");
        }
    }
    for ([_][]const u8{ "[]", "{\"events\":{}}" }) |json| {
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
        defer parsed.deinit();
        try std.testing.expectError(error.InvalidV2EventResult, v2.parseEventResult(allocator, parsed.value));
    }
}

test "platform df parser preserves Linux byte and BSD block units" {
    const linux_df =
        \\Filesystem       1-blocks   Used Available Capacity Mounted on
        \\/dev/sda1           40960   8192     32768      20% /
    ;
    const bsd_df =
        \\Filesystem     1024-blocks   Used Available Capacity Mounted on
        \\/dev/ada0p2             40      8        32      20% /
    ;
    const expected: platform_common.DiskInfo = .{ .total = 40960, .used = 8192 };
    try std.testing.expectEqual(expected, try platform_common.diskUsageFromDf(linux_df, 1));
    try std.testing.expectEqual(expected, try platform_common.diskUsageFromDf(bsd_df, 1024));
    try std.testing.expectError(error.BadDfOutput, platform_common.diskUsageFromDf("Filesystem\n/dev/sda1 40960", 1));
}

test "platform interface filters retain OS list rules and precedence" {
    const include = platform_common.shouldIncludeNetworkInterface;
    try std.testing.expect(include("eth0", "eth*", "eth0", .linux));
    try std.testing.expect(!include("en0", "en*", "", .bsd));
    try std.testing.expect(include("en0", " en0\r\n", "en0", .bsd));
    try std.testing.expect(include("Ethernet 2", "Wi-Fi; Ethernet*", "", .windows));
    try std.testing.expect(!include("Ethernet 2", "", "Wi-Fi; Ethernet*", .windows));
    try std.testing.expect(!include("VETH0", "VETH0", "", .windows));
    try std.testing.expect(!include("Adapter Loopback", "", "", .windows));
    try std.testing.expect(include("VETH0", "", "", .linux));
}

test "platform network samples track only the collector's active inputs" {
    var sample: platform_common.NetworkSample = .{
        .total_up = 0,
        .total_down = 0,
        .timestamp_ms = 0,
        .include_nics = "en0",
        .exclude_nics = "en1",
    };
    var options: platform_common.SnapshotOptions = .{
        .host_proc = "/host/proc",
        .include_nics = "en0",
        .exclude_nics = "en1",
    };
    try std.testing.expect(platform_common.networkSampleMatches(sample, options));
    sample.host_proc = "";
    try std.testing.expect(!platform_common.networkSampleMatches(sample, options));
    sample.host_proc = options.host_proc;
    try std.testing.expect(platform_common.networkSampleMatches(sample, options));
    options.exclude_nics = "";
    try std.testing.expect(!platform_common.networkSampleMatches(sample, options));
}

test "v2 event results release partially allocated fields on OOM" {
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"status":"ok","events":[{"id":"evt-1","method":"agent.ping"},{"id":"evt-2","method":"agent.message"}]}
    , .{});
    defer parsed.deinit();
    try std.testing.checkAllAllocationFailures(std.testing.allocator, parseAndFreeEvents, .{parsed.value});
}

fn parseAndFreeEvents(allocator: std.mem.Allocator, value: std.json.Value) !void {
    const result = try v2.parseEventResult(allocator, value);
    defer v2.deinitEventResult(allocator, result);
    try std.testing.expectEqual(@as(usize, 2), result.events.len);
}

test "provider formats and releases owned mount fields on success and OOM" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, formatAndFreeMounts, .{});
}

fn formatAndFreeMounts(allocator: std.mem.Allocator) !void {
    const provider = @import("src/platform/provider.zig");
    const disks = try allocator.alloc(provider.common.DiskMount, 1);
    {
        errdefer allocator.free(disks);
        const mountpoint = try allocator.dupe(u8, "/data");
        errdefer allocator.free(mountpoint);
        disks[0] = .{ .mountpoint = mountpoint, .fstype = try allocator.dupe(u8, "zfs") };
    }
    const names = try provider.formatMonitoringDisksForTest(allocator, disks);
    defer {
        for (names) |name| allocator.free(name);
        allocator.free(names);
    }
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"/data (zfs)"}), names);
}

test "macOS monitoring disk list releases native mount fields" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const darwin = @import("src/platform/darwin.zig");
    const allocator = std.testing.allocator;
    const names = try darwin.monitoringDiskList(allocator, "");
    defer {
        for (names) |name| allocator.free(name);
        allocator.free(names);
    }
    try std.testing.expect(names.len != 0);
}

test "BSD native sysctl, load averages and uptime" {
    const os = @import("builtin").os.tag;
    if (os != .macos and os != .freebsd) return error.SkipZigTest;
    const bsd = @import("src/platform/bsd_common.zig");
    const allocator = std.testing.allocator;

    try std.testing.expect(try bsd.sysctlIntNative("hw.ncpu") > 0);
    const memory_key = if (os == .macos) "hw.memsize" else "hw.physmem";
    try std.testing.expect(try bsd.sysctlIntNative(memory_key) > 0);
    try std.testing.expectError(error.SysctlFailed, bsd.sysctlIntNative("kern.komari_missing"));
    const kernel = try bsd.sysctlStringNative(allocator, "kern.ostype");
    defer allocator.free(kernel);
    try std.testing.expectEqualStrings(if (os == .macos) "Darwin" else "FreeBSD", kernel);

    const load = try bsd.loadInfoNative();
    for ([_]f64{ load.load1, load.load5, load.load15 }) |average| {
        try std.testing.expect(std.math.isFinite(average) and average >= 0);
    }
    try std.testing.expect(try bsd.uptimeNative() > 0);
}

test "macOS Mach and routing sysctl collectors" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const darwin = @import("src/platform/darwin.zig");

    const memory = try darwin.memInfo();
    try std.testing.expect(memory.total > 0);
    try std.testing.expect(memory.used <= memory.total);
    _ = try darwin.cpuUsage();
    const usage = try darwin.cpuUsage();
    try std.testing.expect(usage >= 0.001 and usage <= 100);

    const totals = try darwin.networkTotalsNative(std.testing.allocator, .{ .include_nics = "lo0" });
    try std.testing.expectEqual(@as(u64, 0), totals.totalDown);
    try std.testing.expectEqual(@as(u64, 0), totals.totalUp);
    const snapshot = try darwin.snapshot(.{});
    try std.testing.expect(snapshot.process > 0);
}

test "BSD cache freshness expires at 5 and 30 seconds of monotonic time" {
    const bsd = @import("src/platform/bsd_common.zig");
    const collected_ms = 1_000;
    for ([_]u64{ 5_000, 30_000 }) |ttl_ms| {
        const expires_ms = collected_ms + @as(i64, @intCast(ttl_ms));
        try std.testing.expect(bsd.cacheFresh(collected_ms, collected_ms, ttl_ms));
        try std.testing.expect(bsd.cacheFresh(expires_ms - 1, collected_ms, ttl_ms));
        try std.testing.expect(!bsd.cacheFresh(expires_ms, collected_ms, ttl_ms));
        try std.testing.expect(!bsd.cacheFresh(collected_ms - 1, collected_ms, ttl_ms));
    }
}

test "BSD timed cache reuses a value and refreshes after expiry" {
    const bsd = @import("src/platform/bsd_common.zig");
    const compat = @import("compat");
    const collect = struct {
        fn run(_: std.mem.Allocator) !u64 {
            return 42;
        }
    }.run;

    const allocator = std.testing.allocator;
    var cache: bsd.TimedCache(u64, 5_000) = .{};
    try std.testing.expectEqual(@as(u64, 42), try cache.get(allocator, collect));
    cache.entry = .{ .value = 7, .collected_ms = compat.monotonicMilliTimestamp() };
    try std.testing.expectEqual(@as(u64, 7), try cache.get(allocator, collect));
    cache.entry.?.collected_ms -= 5_000;
    try std.testing.expectEqual(@as(u64, 42), try cache.get(allocator, collect));
}
