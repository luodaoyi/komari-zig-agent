//! Loopback coverage for v2 dispatch, detached workers, ACK delivery, and burst probes.
const std = @import("std");
const builtin = @import("builtin");
const report = @import("protocol/report_ws_v2.zig");
const ws_client = @import("protocol/ws_client.zig");
const ws_message = @import("protocol/ws_message.zig");
const v2 = @import("protocol/v2.zig");
const v2_state = @import("protocol/v2_state.zig");
const ping_burst = @import("protocol/ping_burst.zig");
const ws = @import("protocol/ws.zig");
const runtime = @import("runtime");
const config = @import("config.zig");
const compat = @import("compat");
const debug = @import("debug");
const net = @import("net");
const a = std.heap.page_allocator;

fn io() std.Io {
    return std.testing.io;
}

fn sleep(ms: u64) void {
    std.Io.sleep(io(), .fromMilliseconds(@intCast(ms)), .awake) catch {};
}

fn listen() !std.Io.net.Server {
    var server = try net.initIp4(.{ 127, 0, 0, 1 }, 0).listen(io(), .{});
    errdefer server.deinit(io());
    if (builtin.os.tag != .windows) try net.setStreamTimeouts(.{ .socket = server.socket }, 5_000);
    return server;
}

fn acceptWithin(server: *std.Io.net.Server, ms: u64) !net.Stream {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fds = [_]std.posix.pollfd{.{ .fd = server.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    const timeout_ms: i32 = @intCast(@min(ms, std.math.maxInt(i32)));
    if (try std.posix.poll(&fds, timeout_ms) == 0) return error.TestPeerTimeout;
    const stream = try server.accept(io());
    errdefer stream.close(io());
    try net.setStreamTimeouts(stream, 5_000);
    return stream;
}

fn cfgFor(server: *const std.Io.net.Server) !config.Config {
    // Detached tasks retain cfg slices: keep this small endpoint process-lived.
    return .{
        .endpoint = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{server.socket.address.getPort()}),
        .token = "tok",
        .disable_compression = true,
        .disable_web_ssh = true,
        .max_retries = 0,
    };
}

fn reset() void {
    report.resetV2ResponseTrackingForTest();
    v2_state.initRequestedProtocolVersion(2);
    v2_state.resetConnectionProtocolVersion();
}

fn drainPingProbes(server: *std.Io.net.Server) !void {
    // Ordinary ping.measure takes three samples before publishing one result.
    for (0..3) |_| (try acceptWithin(server, 5_000)).close(io());
}

const Peer = struct {
    stream: net.Stream,
    client: *ws_client.Client,

    fn connect(url: []const u8, result: *anyerror!*ws_client.Client) void {
        result.* = ws_client.connect(a, url, .{
            .timeout_ms = @as(u64, 5_000),
            .ws_read_timeout_ms = @as(u64, 5_000),
            .ws_write_timeout_ms = @as(u64, 5_000),
            .ignore_unsafe_cert = false,
            .custom_dns = "",
            .cf_access_client_id = "",
            .cf_access_client_secret = "",
        });
    }

    fn upgrade(server: *std.Io.net.Server) !net.Stream {
        const stream = try acceptWithin(server, 5_000);
        errdefer stream.close(io());
        var rb: [4096]u8 = undefined;
        var reader = stream.reader(io(), &rb);
        var accept: ?[]u8 = null;
        defer if (accept) |value| a.free(value);
        while (true) {
            const line = try reader.interface.takeDelimiterInclusive('\n');
            if (std.mem.eql(u8, line, "\r\n")) break;
            const header = "Sec-WebSocket-Key: ";
            if (std.mem.startsWith(u8, line, header)) {
                accept = try ws_client.expectedAcceptForTest(a, std.mem.trim(u8, line[header.len..], "\r\n"));
            }
        }
        var wb: [512]u8 = undefined;
        var writer = stream.writer(io(), &wb);
        try writer.interface.print("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n", .{accept orelse return error.MissingKey});
        try writer.interface.flush();
        return stream;
    }

    fn open() !Peer {
        var server = try listen();
        defer server.deinit(io());
        const url = try std.fmt.allocPrint(a, "ws://127.0.0.1:{d}/", .{server.socket.address.getPort()});
        defer a.free(url);
        var result: anyerror!*ws_client.Client = error.NotConnected;
        const connector = try std.Thread.spawn(.{}, connect, .{ url, &result });
        const stream = upgrade(&server);
        connector.join();
        const client = result catch |err| {
            if (stream) |accepted| accepted.close(io()) else |_| {}
            return err;
        };
        errdefer client.close(a);
        return .{ .stream = try stream, .client = client };
    }

    fn close(self: Peer) void {
        // Ping releases its client reference after writing the received frame.
        const until = compat.monotonicMilliTimestamp() + 5_000;
        while (self.client.refs.load(.acquire) != 1 and compat.monotonicMilliTimestamp() < until) sleep(5);
        sleep(100);
        self.client.close(a);
        self.stream.close(io());
    }
};

fn readText(reader: *std.Io.Reader) !std.json.Parsed(std.json.Value) {
    const header = (try reader.takeArray(2)).*;
    try std.testing.expectEqual(@as(u8, 0x81), header[0]);
    try std.testing.expect(header[1] & 0x80 != 0);
    const len: usize = switch (header[1] & 0x7f) {
        126 => std.mem.readInt(u16, try reader.takeArray(2), .big),
        127 => @intCast(std.mem.readInt(u64, try reader.takeArray(8), .big)),
        else => header[1] & 0x7f,
    };
    try std.testing.expect(len <= 4096);
    const mask = (try reader.takeArray(4)).*;
    const payload = try a.dupe(u8, try reader.take(len));
    defer a.free(payload);
    for (payload, 0..) |*byte, i| byte.* ^= mask[i % 4];
    return std.json.parseFromSlice(std.json.Value, a, payload, .{});
}

fn field(value: std.json.Value, key: []const u8) !std.json.Value {
    if (value != .object) return error.ExpectedObject;
    return value.object.get(key) orelse error.MissingField;
}

fn string(value: std.json.Value, key: []const u8, expected: []const u8) !void {
    const actual = try field(value, key);
    try std.testing.expect(actual == .string);
    try std.testing.expectEqualStrings(expected, actual.string);
}

fn stringArray(value: std.json.Value, expected: []const []const u8) !void {
    try std.testing.expect(value == .array);
    try std.testing.expectEqual(expected.len, value.array.items.len);
    for (value.array.items, expected) |item, want| {
        try std.testing.expect(item == .string);
        try std.testing.expectEqualStrings(want, item.string);
    }
}

const Received = enum { pull, ping, exec, terminal };

fn serveOne(server: *std.Io.net.Server, events: []const u8, acks: ?[]const []const u8) !Received {
    const stream = try acceptWithin(server, 5_000);
    defer stream.close(io());
    var rb: [8192]u8 = undefined;
    var wb: [8192]u8 = undefined;
    var reader = stream.reader(io(), &rb);
    var writer = stream.writer(io(), &wb);
    var http = std.http.Server.init(&reader.interface, &writer.interface);
    var request = try http.receiveHead();
    if (request.head.method == .GET) {
        try std.testing.expectEqualStrings("/api/clients/terminal?token=tok&id=safe-terminal", request.head.target);
        try request.respond("", .{ .status = .forbidden, .keep_alive = false });
        return .terminal;
    }
    try std.testing.expectEqual(.POST, request.head.method);
    try std.testing.expectEqualStrings("/api/clients/v2/rpc?token=tok", request.head.target);
    var body_buf: [8192]u8 = undefined;
    var json_reader = std.json.Reader.init(a, try request.readerExpectContinue(&body_buf));
    defer json_reader.deinit();
    const parsed = try std.json.parseFromTokenSource(std.json.Value, a, &json_reader, .{});
    defer parsed.deinit();
    try string(parsed.value, "jsonrpc", v2.Version);
    const method = try field(parsed.value, "method");
    try std.testing.expect(method == .string);
    const params = try field(parsed.value, "params");
    if (std.mem.eql(u8, method.string, v2.MethodAgentPull)) {
        try stringArray(try field(params, "ack_event_ids"), acks orelse return error.UnexpectedPull);
        try stringArray(try field(params, "capabilities"), &.{ "ping", "message", "event" });
        const id = try field(parsed.value, "id");
        const body = try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{f},\"result\":{{\"events\":{s}}}}}", .{ std.json.fmt(id, .{}), events });
        defer a.free(body);
        try request.respond(body, .{ .keep_alive = false });
        return .pull;
    }
    const received: Received = if (std.mem.eql(u8, method.string, v2.MethodAgentPingResult)) .ping else .exec;
    if (received == .ping) {
        try string(params, "ping_type", "tcp");
        try std.testing.expectEqual(@as(i64, 41), (try field(params, "task_id")).integer);
        try std.testing.expect((try field(params, "value")).integer >= 0);
    } else {
        try string(parsed.value, "method", v2.MethodAgentTaskResult);
        try string(params, "task_id", "exec-task");
        try string(params, "result", "Remote control is disabled.");
        try std.testing.expectEqual(@as(i64, -1), (try field(params, "exit_code")).integer);
    }
    try request.respond("{}", .{ .keep_alive = false });
    return received;
}

fn pull(cfg: config.Config, result: *anyerror!void) void {
    result.* = report.postV2PullOnce(a, cfg);
}

fn exchange(server: *std.Io.net.Server, cfg: config.Config, events: []const u8, acks: []const []const u8) !void {
    var result: anyerror!void = error.NotFinished;
    const worker = try std.Thread.spawn(.{}, pull, .{ cfg, &result });
    const received = serveOne(server, events, acks);
    worker.join();
    try result;
    try std.testing.expectEqual(.pull, try received);
}

fn expectAcks(expected: []const []const u8) !void {
    const ids = try report.snapshotV2AckEventIDsForTest(a);
    defer {
        for (ids) |id| a.free(id);
        a.free(ids);
    }
    try std.testing.expectEqual(expected.len, ids.len);
    for (ids, expected) |id, want| try std.testing.expectEqualStrings(want, id);
}

test "safe connection, enabled debug, and runtime facades" {
    var conn: ws.SafeConn = .{};
    try conn.writeText("coverage");
    debug.setEnabled(true);
    defer debug.setEnabled(false);
    try std.testing.expect(debug.isEnabled());
    debug.log("dispatch fixture on {t}", .{builtin.os.tag});
    _ = compat.io();
    _ = runtime.io();
    var env = try compat.currentEnvMap(std.testing.allocator);
    defer env.deinit();
    try env.put("DISPATCH_FIXTURE", "ready");
    try std.testing.expectEqualStrings("ready", env.get("DISPATCH_FIXTURE").?);
}

test "server message dispatch uses both ping envelopes, suppresses duplicates, and starts guarded workers" {
    if (builtin.single_threaded or builtin.os.tag == .windows) return error.SkipZigTest;
    reset();
    defer reset();
    var server = try listen();
    defer server.deinit(io());
    const cfg = try cfgFor(&server);
    var probe = try listen();
    defer probe.deinit(io());
    const target = try std.fmt.allocPrint(a, "127.0.0.1:{d}", .{probe.socket.address.getPort()});
    defer a.free(target);
    const peer = try Peer.open();
    defer peer.close();
    var rb: [4096]u8 = undefined;
    var reader = peer.stream.reader(io(), &rb);
    for ([_]i32{ 2, 1 }) |version| {
        v2_state.setConnectionProtocolVersion(version);
        const msg: ws_message.ServerMessage = .{ .kind = .ping, .event_id = if (version == 2) "ping-v2" else "ping-v1", .ping_task_id = 41, .ping_type = "tcp", .ping_target = target };
        try report.handleServerMessage(a, peer.client, cfg, msg);
        const frame = try readText(&reader.interface);
        defer frame.deinit();
        const params = if (version == 2) blk: {
            try string(frame.value, "method", v2.MethodAgentPingResult);
            try string(frame.value, "jsonrpc", v2.Version);
            break :blk try field(frame.value, "params");
        } else blk: {
            try string(frame.value, "type", "ping_result");
            try std.testing.expect(frame.value.object.get("jsonrpc") == null);
            break :blk frame.value;
        };
        try std.testing.expectEqual(@as(i64, 41), (try field(params, "task_id")).integer);
        try string(params, "ping_type", "tcp");
        try std.testing.expect((try field(params, "value")).integer >= 0);
        try drainPingProbes(&probe);
        sleep(100);
        try report.handleServerMessage(a, peer.client, cfg, msg);
        try std.testing.expectError(error.TestPeerTimeout, acceptWithin(&probe, 100));
        try peer.client.writeText("{\"sentinel\":true}");
        const sentinel = try readText(&reader.interface);
        defer sentinel.deinit();
        try std.testing.expect((try field(sentinel.value, "sentinel")).bool);
    }
    v2_state.setConnectionProtocolVersion(2);
    try report.handleServerMessage(a, peer.client, cfg, .{ .kind = .exec, .task_id = "exec-task", .command = "must never execute" });
    try std.testing.expectEqual(.exec, try serveOne(&server, "[]", null));
    try report.handleServerMessage(a, peer.client, cfg, .{ .kind = .terminal, .request_id = "../bad" });
    try std.testing.expectError(error.TestPeerTimeout, acceptWithin(&server, 100));
    try report.handleServerMessage(a, peer.client, cfg, .{ .kind = .terminal, .request_id = "safe-terminal" });
    try std.testing.expectEqual(.terminal, try serveOne(&server, "[]", null));
    for ([_]ws_message.ServerMessageKind{ .message, .event, .unknown }) |kind| try report.handleServerMessage(a, peer.client, cfg, .{ .kind = kind });
    sleep(100);
}

test "pull dispatch posts worker results and acknowledges only admitted nonempty event IDs" {
    if (builtin.single_threaded or builtin.os.tag == .windows) return error.SkipZigTest;
    reset();
    defer reset();
    defer sleep(100);
    var server = try listen();
    defer server.deinit(io());
    const cfg = try cfgFor(&server);
    var probe = try listen();
    defer probe.deinit(io());
    const target = try std.fmt.allocPrint(a, "127.0.0.1:{d}", .{probe.socket.address.getPort()});
    defer a.free(target);
    const fixture =
        \\[{"id":"p","method":"agent.ping","params":{"ping_task_id":41,"ping_type":"tcp","ping_target":"$target"}},
        \\{"id":"x","method":"agent.exec","params":{"task_id":"exec-task","command":"must never execute"}},
        \\{"id":"tu","method":"agent.terminal.request","params":{"request_id":"../bad"}},
        \\{"id":"ts","method":"agent.terminal.request","params":{"request_id":"safe-terminal"}},
        \\{"id":"m","method":"agent.message"},{"id":"e","method":"agent.event"},
        \\{"id":"u","method":"agent.unknown"},{"id":"bad-p","method":"agent.ping","params":[]},
        \\{"id":"bad-x","method":"agent.exec","params":null},{"id":"bad-t","method":"agent.terminal.request"},
        \\{"id":"","method":"agent.message"}]
    ;
    const events = try std.mem.replaceOwned(u8, a, fixture, "$target", target);
    defer a.free(events);
    try exchange(&server, cfg, events, &.{});
    var counts = [_]usize{0} ** 4;
    for (0..3) |_| counts[@intFromEnum(try serveOne(&server, "[]", null))] += 1;
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 1, 1 }, &counts);
    try drainPingProbes(&probe);
    const accepted: []const []const u8 = &.{ "p", "x", "tu", "ts", "m", "e" };
    try expectAcks(accepted);
    try exchange(&server, cfg, "[]", accepted);
    try expectAcks(&.{});

    const params_json = try std.fmt.allocPrint(a, "{{\"ping_task_id\":41,\"ping_type\":\"tcp\",\"ping_target\":\"{s}\"}}", .{target});
    defer a.free(params_json);
    const params = try std.json.parseFromSlice(std.json.Value, a, params_json, .{});
    defer params.deinit();
    // The rejected unknown method must not poison dedup when its ID is retried.
    try std.testing.expect(!report.processV2EventForTest(a, null, cfg, "agent.unknown", null, "u"));
    try std.testing.expect(!report.processV2EventForTest(a, null, cfg, "", null, "u"));
    try std.testing.expect(report.processV2EventForTest(a, null, cfg, v2.MethodAgentPing, params.value, "u"));
    try std.testing.expectEqual(.ping, try serveOne(&server, "[]", null));
    try drainPingProbes(&probe);
    try std.testing.expect(report.processV2EventForTest(a, null, cfg, v2.MethodAgentPing, params.value, "u"));
    try std.testing.expectError(error.TestPeerTimeout, acceptWithin(&server, 100));
    try std.testing.expect(!report.processV2EventForTest(a, null, cfg, v2.MethodAgentExec, null, "bad-x"));
    try std.testing.expect(!report.processV2EventForTest(a, null, cfg, v2.MethodAgentTerminal, .null, "bad-t"));
    try expectAcks(&.{});
}

test "burst probes validate type, deliver two TCP samples, report HTTP loss, and honor cancellation" {
    try std.testing.expectError(error.InvalidProbeType, ping_burst.measureBurstMs(a, "udp", "127.0.0.1", 0, 2, 5, 200, "", null));
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var probe = try listen();
    defer probe.deinit(io());
    const result = try ping_burst.measureBurstMs(a, "tcp", "127.0.0.1:1", probe.socket.address.getPort(), 2, 5, 1_000, "", null);
    defer result.deinit(a);
    try std.testing.expectEqual(@as(u32, 2), result.pings);
    try std.testing.expectEqual(@as(u32, 0), result.loss);
    try std.testing.expectEqual(@as(usize, 2), result.rtts.len);
    for (result.rtts) |rtt| try std.testing.expect(std.math.isFinite(rtt) and rtt >= 0);
    for (0..2) |_| (try acceptWithin(&probe, 5_000)).close(io());
    for ([_][]const u8{ "http://[", "http://127.0.0.1:0/" }) |target| {
        const lost = try ping_burst.measureBurstMs(a, "http", target, 0, 2, 5, 200, "", null);
        defer lost.deinit(a);
        try std.testing.expectEqual(@as(u32, 2), lost.pings);
        try std.testing.expectEqual(lost.pings, lost.loss);
        try std.testing.expectEqual(@as(usize, 0), lost.rtts.len);
    }
    const cancelled = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.ShutdownRequested, ping_burst.measureBurstMs(a, "tcp", "127.0.0.1", probe.socket.address.getPort(), 2, 5, 200, "", &cancelled));
}
