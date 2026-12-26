//! HTTP v2 reporting and event tracking, with workers shared by both transports.

const std = @import("std");
const config = @import("../config.zig");
const debug = @import("debug");
const http = @import("http.zig");
const ping = @import("ping.zig");
const task = @import("task.zig");
const terminal = @import("../terminal/terminal.zig");
const update = @import("../update.zig");
const v2 = @import("v2.zig");
const v2_state = @import("v2_state.zig");
const ws_client = @import("ws_client.zig");
const compat = @import("compat");
const thread_stacks = @import("../thread_stacks.zig");
const ServerMessage = @import("ws_message.zig").ServerMessage;

var v2_ack_mutex: compat.Mutex = .{};
var v2_ack_event_ids: AckEventQueue = .{};
var v2_seen_mutex: compat.Mutex = .{};
var v2_seen_event_ids: SeenEventRing = .{};

const max_v2_seen_event_ids: usize = 256;
const max_v2_ack_event_ids: usize = 512;

pub const SeenEventRing = EventIDRing(max_v2_seen_event_ids, true);
pub const AckEventQueue = EventIDRing(max_v2_ack_event_ids, false);

const EventID = union(enum) {
    short: struct { bytes: [64]u8, len: u8 },
    long: []u8,

    fn init(allocator: std.mem.Allocator, id: []const u8) !EventID {
        var item: EventID = .{ .short = .{ .bytes = undefined, .len = 0 } };
        if (id.len > item.short.bytes.len) return .{ .long = try allocator.dupe(u8, id) };
        @memcpy(item.short.bytes[0..id.len], id);
        item.short.len = @intCast(id.len);
        return item;
    }

    fn bytes(item: *const EventID) []const u8 {
        return switch (item.*) {
            .short => |*short| short.bytes[0..short.len],
            .long => |long| long,
        };
    }

    fn deinit(item: *EventID, allocator: std.mem.Allocator) void {
        if (item.* == .long) allocator.free(item.long);
    }
};

fn EventIDRing(comptime capacity: usize, comptime evict_oldest: bool) type {
    return struct {
        slots: [capacity]EventID = undefined,
        head: usize = 0,
        len: usize = 0,

        const Ring = @This();

        fn slotIndex(ring: *const Ring, offset: usize) usize {
            std.debug.assert(offset < capacity);
            return (ring.head + offset) % capacity;
        }

        fn find(ring: *const Ring, id: []const u8) ?usize {
            for (0..ring.len) |offset| {
                if (std.mem.eql(u8, ring.slots[ring.slotIndex(offset)].bytes(), id)) {
                    return offset;
                }
            }
            return null;
        }

        pub fn contains(ring: *const Ring, id: []const u8) bool {
            return ring.find(id) != null;
        }

        pub fn insert(ring: *Ring, allocator: std.mem.Allocator, id: []const u8) !bool {
            if (id.len == 0) return true;
            if (ring.contains(id)) return false;
            if (!evict_oldest and ring.len == capacity) return error.AckQueueFull;
            const item = try EventID.init(allocator, id);
            if (evict_oldest and ring.len == capacity) ring.remove(allocator, 0);
            ring.slots[ring.slotIndex(ring.len)] = item;
            ring.len += 1;
            return true;
        }

        fn remove(ring: *Ring, allocator: std.mem.Allocator, offset: usize) void {
            std.debug.assert(offset < ring.len);
            ring.slots[ring.slotIndex(offset)].deinit(allocator);
            ring.len -= 1;
            if (offset == 0) {
                ring.head = (ring.head + 1) % capacity;
                return;
            }
            // Keep later entries in FIFO order when forgetting a middle entry.
            for (offset..ring.len) |current| {
                ring.slots[ring.slotIndex(current)] = ring.slots[ring.slotIndex(current + 1)];
            }
        }

        pub fn forget(ring: *Ring, allocator: std.mem.Allocator, id: []const u8) void {
            const offset = ring.find(id) orelse return;
            ring.remove(allocator, offset);
        }

        pub fn reset(ring: *Ring, allocator: std.mem.Allocator) void {
            for (0..ring.len) |offset| ring.slots[ring.slotIndex(offset)].deinit(allocator);
            ring.head = 0;
            ring.len = 0;
        }
    };
}

/// Processes a fixture response with the ACKs sent in its request.
pub const processV2ResponseBodyWithSentAcksForTest = processV2ResponseBody;

/// Parses a fixture response to request ID "test".
pub fn processV2ResponseBodyForTest(allocator: std.mem.Allocator, cfg: config.Config, body: []const u8) !void {
    return processV2ResponseBody(allocator, cfg, body, "test", &.{});
}

pub fn postReportPayload(allocator: std.mem.Allocator, cfg: config.Config, report_json: []const u8) !void {
    const ack_ids = try snapshotV2AckEventIDs(allocator);
    defer freeAckSnapshot(allocator, ack_ids);
    const request_id = try std.fmt.allocPrint(allocator, "report-{d}", .{compat.nanoTimestamp()});
    defer allocator.free(request_id);
    const request = try v2.allocReportRequest(allocator, request_id, report_json, ack_ids);
    defer allocator.free(request);
    const body = try http.postV2Rpc(allocator, cfg, request);
    defer allocator.free(body);
    try processV2ResponseBody(allocator, cfg, body, request_id, ack_ids);
    clearV2AckEventIDs(ack_ids);
    v2_state.resetV2ProtocolFailures(2);
}

/// The caller frees each ID and the snapshot slice.
pub fn snapshotV2AckEventIDsForTest(allocator: std.mem.Allocator) ![][]const u8 {
    return snapshotV2AckEventIDs(allocator);
}

pub fn resetV2ResponseTrackingForTest() void {
    resetV2ResponseTracking();
}

pub fn handleServerMessage(allocator: std.mem.Allocator, conn: *ws_client.Client, cfg: config.Config, msg: ServerMessage) !void {
    if (msg.event_id.len != 0 and !markV2EventSeen(msg.event_id)) return;
    switch (msg.kind) {
        .ping => {
            const args = PingTaskArgs.init(allocator, conn, cfg, v2_state.uploadProtocolVersion(), msg) catch |err| {
                forgetV2EventSeen(msg.event_id);
                return err;
            };
            queuePingTask(allocator, args, thread_stacks.tls_worker_stack_size) catch |err| {
                args.deinit(allocator);
                forgetV2EventSeen(msg.event_id);
                if (err != error.PingBusy) return err;
            };
        },
        .exec => {
            const args = ExecTaskArgs.init(allocator, cfg, v2_state.uploadProtocolVersion(), msg) catch |err| {
                forgetV2EventSeen(msg.event_id);
                return err;
            };
            queueExecTask(allocator, args) catch |err| {
                args.deinit(allocator);
                forgetV2EventSeen(msg.event_id);
                if (err != error.ExecBusy) return err;
            };
        },
        .terminal => {
            if (!http.isSafeTerminalRequestId(msg.request_id)) return;
            const args = TerminalTaskArgs.init(allocator, cfg, msg) catch |err| {
                forgetV2EventSeen(msg.event_id);
                return err;
            };
            queueTerminalTask(allocator, args) catch |err| {
                args.deinit(allocator);
                forgetV2EventSeen(msg.event_id);
                if (err != error.TerminalBusy) return err;
            };
        },
        .message, .event, .unknown => {},
    }
}

const TerminalTaskArgs = struct {
    cfg: config.Config,
    request_id: []const u8,

    fn init(allocator: std.mem.Allocator, cfg: config.Config, msg: ServerMessage) !TerminalTaskArgs {
        return .{
            .cfg = cfg,
            .request_id = try allocator.dupe(u8, msg.request_id),
        };
    }

    fn deinit(self: TerminalTaskArgs, allocator: std.mem.Allocator) void {
        allocator.free(self.request_id);
    }
};

const WorkerGate = struct {
    in_flight: std.atomic.Value(usize) = .init(0),
    limit: usize,

    fn acquire(self: *WorkerGate) bool {
        var count = self.in_flight.load(.monotonic);
        while (true) {
            if (count >= self.limit) return false;
            count = self.in_flight.cmpxchgWeak(count, count + 1, .monotonic, .monotonic) orelse return true;
        }
    }

    fn release(self: *WorkerGate) void {
        _ = self.in_flight.fetchSub(1, .monotonic);
    }
};

fn logWorkerError(comptime label: []const u8, err: anyerror) void {
    var stdout_buf: [4096]u8 = undefined;
    // Zig test runners use stdout (fd 1) for --listen=- binary IPC framing.
    const out_file = if (@import("builtin").is_test) std.Io.File.stderr() else std.Io.File.stdout();
    var stdout = compat.fileWriter(out_file, &stdout_buf);
    defer stdout.flush() catch {};
    stdout.print(label ++ ": {s}\n", .{@errorName(err)}) catch {};
}

var terminal_gate: WorkerGate = .{ .limit = 16 };

fn queueTerminalTask(allocator: std.mem.Allocator, args: TerminalTaskArgs) !void {
    if (!terminal_gate.acquire()) return error.TerminalBusy;
    errdefer terminal_gate.release();
    const thread = try std.Thread.spawn(.{ .stack_size = thread_stacks.terminal_worker_stack_size }, runTerminalTask, .{ allocator, args });
    thread.detach();
}

fn runTerminalTask(allocator: std.mem.Allocator, args: TerminalTaskArgs) void {
    defer terminal_gate.release();
    defer args.deinit(allocator);
    terminal.startSession(allocator, args.cfg, args.request_id) catch |err| {
        logWorkerError("Terminal session failed", err);
    };
}

const PingTaskArgs = struct {
    conn: ?*ws_client.Client,
    cfg: config.Config,
    protocol_version: i32,
    ping_task_id: u64,
    ping_type: []const u8,
    ping_target: []const u8,

    fn init(allocator: std.mem.Allocator, conn: ?*ws_client.Client, cfg: config.Config, protocol_version: i32, msg: ServerMessage) !PingTaskArgs {
        if (conn) |ws| ws.acquire();
        errdefer if (conn) |ws| ws.release(allocator);
        const ping_type = try allocator.dupe(u8, msg.ping_type);
        errdefer allocator.free(ping_type);
        const ping_target = try allocator.dupe(u8, msg.ping_target);
        return .{
            .conn = conn,
            .cfg = cfg,
            .protocol_version = protocol_version,
            .ping_task_id = msg.ping_task_id,
            .ping_type = ping_type,
            .ping_target = ping_target,
        };
    }

    fn deinit(self: PingTaskArgs, allocator: std.mem.Allocator) void {
        allocator.free(self.ping_type);
        allocator.free(self.ping_target);
        if (self.conn) |conn| conn.release(allocator);
    }
};

var ping_gate: WorkerGate = .{ .limit = 16 };

fn queuePingTask(allocator: std.mem.Allocator, args: PingTaskArgs, stack_size: usize) !void {
    if (!ping_gate.acquire()) return error.PingBusy;
    errdefer ping_gate.release();
    const thread = try std.Thread.spawn(.{ .stack_size = stack_size }, runPingTask, .{ allocator, args });
    thread.detach();
}

fn runPingTask(allocator: std.mem.Allocator, args: PingTaskArgs) void {
    defer ping_gate.release();
    defer args.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const value = ping.measure(scratch, args.ping_type, args.ping_target, args.cfg.custom_dns);
    const finished = task.utcNow(scratch) catch return;
    const payload = if (args.protocol_version >= 2)
        v2.allocPingResultNotification(scratch, args.ping_task_id, args.ping_type, value, finished) catch return
    else
        ping.allocPingResultJson(scratch, args.ping_task_id, args.ping_type, value, finished) catch return;
    if (args.conn) |conn| {
        conn.writeText(payload) catch {};
        return;
    }
    if (args.protocol_version >= 2) {
        if (http.postV2Rpc(scratch, args.cfg, payload)) |response| {
            scratch.free(response);
        } else |_| {}
    }
}

const ExecTaskArgs = struct {
    cfg: config.Config,
    protocol_version: i32,
    task_id: []const u8,
    command: []const u8,

    fn init(allocator: std.mem.Allocator, cfg: config.Config, protocol_version: i32, msg: ServerMessage) !ExecTaskArgs {
        const task_id = try allocator.dupe(u8, msg.task_id);
        errdefer allocator.free(task_id);
        const command = if (cfg.disable_web_ssh) "" else try allocator.dupe(u8, msg.command);
        return .{
            .cfg = cfg,
            .protocol_version = protocol_version,
            .task_id = task_id,
            .command = command,
        };
    }

    fn deinit(self: ExecTaskArgs, allocator: std.mem.Allocator) void {
        allocator.free(self.task_id);
        if (self.command.len != 0) allocator.free(self.command);
    }
};

var exec_gate: WorkerGate = .{ .limit = 4 };

fn queueExecTask(allocator: std.mem.Allocator, args: ExecTaskArgs) !void {
    if (!exec_gate.acquire()) return error.ExecBusy;
    errdefer exec_gate.release();
    const thread = try std.Thread.spawn(.{ .stack_size = thread_stacks.http_worker_stack_size }, runExecTask, .{ allocator, args });
    thread.detach();
}

fn runExecTask(allocator: std.mem.Allocator, args: ExecTaskArgs) void {
    defer exec_gate.release();
    defer args.deinit(allocator);
    task.uploadExecResult(allocator, args.cfg, args.protocol_version, args.task_id, args.command) catch |err| {
        logWorkerError("Failed to upload task result", err);
    };
}

pub fn postV2PullOnce(allocator: std.mem.Allocator, cfg: config.Config) !void {
    const ack_ids = try snapshotV2AckEventIDs(allocator);
    defer freeAckSnapshot(allocator, ack_ids);
    const request_id = try std.fmt.allocPrint(allocator, "pull-{d}", .{compat.nanoTimestamp()});
    defer allocator.free(request_id);
    const capabilities: []const []const u8 = if (cfg.disable_web_ssh)
        &.{ "ping", "message", "event" }
    else
        &.{ "exec", "ping", "message", "event", "terminal" };
    const request = try v2.allocPullRequest(allocator, request_id, .{
        .capabilities = capabilities,
        .ack_event_ids = ack_ids,
    });
    defer allocator.free(request);
    const body = try http.postV2Rpc(allocator, cfg, request);
    defer allocator.free(body);
    try processV2ResponseBody(allocator, cfg, body, request_id, ack_ids);
    clearV2AckEventIDs(ack_ids);
    v2_state.resetV2ProtocolFailures(2);
}

fn processV2ResponseBody(
    allocator: std.mem.Allocator,
    cfg: config.Config,
    body: []const u8,
    expected_request_id: []const u8,
    sent: [][]const u8,
) !void {
    return processV2ResponseBodyWith(allocator, cfg, body, expected_request_id, sent, processV2Event);
}

fn processV2ResponseBodyWith(
    allocator: std.mem.Allocator,
    dispatch_context: anytype,
    body: []const u8,
    expected_request_id: []const u8,
    sent: [][]const u8,
    comptime dispatch: anytype,
) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidV2Response;
    const object = parsed.value.object;
    const jsonrpc = object.get("jsonrpc") orelse return error.InvalidV2Response;
    if (jsonrpc != .string or !std.mem.eql(u8, jsonrpc.string, v2.Version)) return error.InvalidV2Response;
    const response_id = object.get("id") orelse return error.InvalidV2Response;
    if (response_id != .string) return error.InvalidV2Response;
    if (!std.mem.eql(u8, response_id.string, expected_request_id)) return error.InvalidV2Response;
    if (object.get("error") != null) return error.InvalidV2Response;
    const result_value = object.get("result") orelse return error.InvalidV2Response;
    if (result_value != .object) return error.InvalidV2EventResult;
    if (result_value.object.get("events")) |events_value| {
        if (events_value != .array) return error.InvalidV2EventResult;
        for (events_value.array.items) |item| {
            if (item != .object) continue;
            const event = item.object;
            const event_id = if (event.get("id")) |id_value| if (id_value == .string) id_value.string else "" else "";
            const method = if (event.get("method")) |method_value| if (method_value == .string) method_value.string else "" else "";
            const params = event.get("params");
            if (event_id.len == 0) {
                _ = dispatch(allocator, null, dispatch_context, method, params, event_id);
                continue;
            }

            v2_ack_mutex.lock();
            defer v2_ack_mutex.unlock();
            // Keep the reservation private until dispatch succeeds.
            const reserved = v2_ack_event_ids.insert(std.heap.page_allocator, event_id) catch |err| {
                // Leave this event for redelivery once pending ACKs drain.
                if (err == error.AckQueueFull) continue;
                return err;
            };
            if (reserved and !dispatch(allocator, null, dispatch_context, method, params, event_id)) {
                v2_ack_event_ids.forget(std.heap.page_allocator, event_id);
                continue;
            }

            // Keep an ACK pending if the server redelivered its event.
            for (sent) |*id| {
                if (!std.mem.eql(u8, id.*, event_id)) continue;
                allocator.free(id.*);
                id.* = "";
                break;
            }
        }
    }
    v2_state.resetV2ProtocolFailures(2);
}

pub const processV2EventForTest = processV2Event;

fn processV2Event(allocator: std.mem.Allocator, conn: ?*ws_client.Client, cfg: config.Config, method: []const u8, params: ?std.json.Value, event_id: []const u8) bool {
    if (method.len == 0) return false;
    if (std.mem.eql(u8, method, v2.MethodAgentExec)) {
        const object = expectV2Object(params) catch return false;
        const task_id = dupJsonString(allocator, object, "task_id") catch return false;
        const command = if (cfg.disable_web_ssh) "" else dupJsonString(allocator, object, "command") catch {
            allocator.free(task_id);
            return false;
        };
        const args = ExecTaskArgs{ .cfg = cfg, .protocol_version = 2, .task_id = task_id, .command = command };
        if (event_id.len != 0 and !markV2EventSeen(event_id)) {
            args.deinit(allocator);
            return true;
        }
        queueExecTask(allocator, args) catch {
            args.deinit(allocator);
            forgetV2EventSeen(event_id);
            return false;
        };
        return true;
    }
    if (std.mem.eql(u8, method, v2.MethodAgentPing)) {
        const p = parseV2PingParams(allocator, params) catch return false;
        if (event_id.len != 0 and !markV2EventSeen(event_id)) {
            allocator.free(p.ping_type);
            allocator.free(p.ping_target);
            return true;
        }
        if (conn) |ws| ws.acquire();
        const args = PingTaskArgs{
            .conn = conn,
            .cfg = cfg,
            .protocol_version = 2,
            .ping_task_id = p.ping_task_id,
            .ping_type = p.ping_type,
            .ping_target = p.ping_target,
        };
        const stack_size = if (conn == null) thread_stacks.http_worker_stack_size else thread_stacks.tls_worker_stack_size;
        queuePingTask(allocator, args, stack_size) catch {
            args.deinit(allocator);
            forgetV2EventSeen(event_id);
            return false;
        };
        return true;
    }
    if (std.mem.eql(u8, method, v2.MethodAgentTerminal)) {
        const object = expectV2Object(params) catch return false;
        const raw_id = borrowJsonString(object, "request_id");
        if (!http.isSafeTerminalRequestId(raw_id)) {
            if (event_id.len != 0) _ = markV2EventSeen(event_id);
            return true;
        }
        if (event_id.len != 0 and !markV2EventSeen(event_id)) return true;
        const request_id = allocator.dupe(u8, raw_id) catch {
            forgetV2EventSeen(event_id);
            return false;
        };
        const args = TerminalTaskArgs{ .cfg = cfg, .request_id = request_id };
        queueTerminalTask(allocator, args) catch {
            args.deinit(allocator);
            forgetV2EventSeen(event_id);
            return false;
        };
        return true;
    }
    if (std.mem.eql(u8, method, v2.MethodAgentMessage) or std.mem.eql(u8, method, v2.MethodAgentEvent)) {
        if (event_id.len != 0) _ = markV2EventSeen(event_id);
        return true;
    }
    return false;
}

fn borrowJsonString(object: std.json.ObjectMap, key: []const u8) []const u8 {
    if (object.get(key)) |value| {
        if (value == .string) return value.string;
    }
    return "";
}

fn parseV2PingParams(allocator: std.mem.Allocator, params: ?std.json.Value) !struct { ping_task_id: u64, ping_type: []const u8, ping_target: []const u8 } {
    const object = try expectV2Object(params);
    const ping_type = try dupJsonString(allocator, object, "ping_type");
    errdefer allocator.free(ping_type);
    return .{
        .ping_task_id = jsonInt(object, "ping_task_id"),
        .ping_type = ping_type,
        .ping_target = try dupJsonString(allocator, object, "ping_target"),
    };
}

fn expectV2Object(params: ?std.json.Value) !std.json.ObjectMap {
    const value = params orelse return error.InvalidV2EventResult;
    if (value != .object) return error.InvalidV2EventResult;
    return value.object;
}

fn dupJsonString(allocator: std.mem.Allocator, object: std.json.ObjectMap, key: []const u8) ![]const u8 {
    if (object.get(key)) |value| {
        if (value == .string) return allocator.dupe(u8, value.string);
    }
    return allocator.dupe(u8, "");
}

fn jsonInt(object: std.json.ObjectMap, key: []const u8) u64 {
    if (object.get(key)) |value| {
        return switch (value) {
            .integer => |n| @intCast(n),
            .string => |text| std.fmt.parseInt(u64, text, 10) catch 0,
            else => 0,
        };
    }
    return 0;
}

fn snapshotV2AckEventIDs(allocator: std.mem.Allocator) ![][]const u8 {
    v2_ack_mutex.lock();
    defer v2_ack_mutex.unlock();
    const out = try allocator.alloc([]const u8, v2_ack_event_ids.len);
    @memset(out, "");
    errdefer freeAckSnapshot(allocator, out);
    for (out, 0..) |*dest, offset| {
        const slot = &v2_ack_event_ids.slots[v2_ack_event_ids.slotIndex(offset)];
        dest.* = try allocator.dupe(u8, slot.bytes());
    }
    return out;
}

fn freeAckSnapshot(allocator: std.mem.Allocator, snapshot: []const []const u8) void {
    for (snapshot) |id| allocator.free(id);
    allocator.free(snapshot);
}

pub const clearV2AckEventIDsForTest = clearV2AckEventIDs;

fn clearV2AckEventIDs(sent: []const []const u8) void {
    if (sent.len == 0) return;
    v2_ack_mutex.lock();
    defer v2_ack_mutex.unlock();
    for (sent) |id| v2_ack_event_ids.forget(std.heap.page_allocator, id);
}

fn markV2EventSeen(id: []const u8) bool {
    if (id.len == 0) return true;
    v2_seen_mutex.lock();
    defer v2_seen_mutex.unlock();
    return v2_seen_event_ids.insert(std.heap.page_allocator, id) catch true;
}

fn forgetV2EventSeen(id: []const u8) void {
    if (id.len == 0) return;
    v2_seen_mutex.lock();
    defer v2_seen_mutex.unlock();
    v2_seen_event_ids.forget(std.heap.page_allocator, id);
}

test "unadmitted v2 event can be retried without losing other dedup entries" {
    resetV2ResponseTracking();
    defer resetV2ResponseTracking();
    try std.testing.expect(markV2EventSeen("accepted"));
    try std.testing.expect(markV2EventSeen("retry"));
    forgetV2EventSeen("retry");
    try std.testing.expect(!markV2EventSeen("accepted"));
    try std.testing.expect(markV2EventSeen("retry"));
    try std.testing.expect(!markV2EventSeen("retry"));
}

test "v2 seen event id cache evicts oldest entries past capacity" {
    resetV2ResponseTracking();
    defer resetV2ResponseTracking();
    var buf: [32]u8 = undefined;
    var i: usize = 0;
    while (i < max_v2_seen_event_ids) : (i += 1) {
        const id = try std.fmt.bufPrint(&buf, "ev-{d}", .{i});
        try std.testing.expect(markV2EventSeen(id));
    }
    try std.testing.expect(!markV2EventSeen("ev-0"));
    try std.testing.expect(markV2EventSeen("ev-next"));
    try std.testing.expect(!markV2EventSeen("ev-1"));
    try std.testing.expect(!markV2EventSeen("ev-next"));
    try std.testing.expect(markV2EventSeen("ev-0"));
}

fn resetV2ResponseTracking() void {
    v2_ack_mutex.lock();
    defer v2_ack_mutex.unlock();
    v2_seen_mutex.lock();
    defer v2_seen_mutex.unlock();
    v2_ack_event_ids.reset(std.heap.page_allocator);
    v2_seen_event_ids.reset(std.heap.page_allocator);
}

test "v2 redelivery skips dispatch while an evicted seen ID still has a pending ACK" {
    const allocator = std.testing.allocator;
    const Counter = struct {
        first_dispatch_count: usize = 0,

        fn dispatch(
            event_allocator: std.mem.Allocator,
            conn: ?*ws_client.Client,
            counter: *@This(),
            method: []const u8,
            params: ?std.json.Value,
            event_id: []const u8,
        ) bool {
            if (std.mem.eql(u8, event_id, "E0")) counter.first_dispatch_count += 1;
            return processV2Event(event_allocator, conn, .{}, method, params, event_id);
        }
    };

    resetV2ResponseTracking();
    defer resetV2ResponseTracking();
    var counter: Counter = .{};
    const event_format =
        "{{\"jsonrpc\":\"2.0\",\"id\":\"test\",\"result\":{{\"events\":[" ++
        "{{\"id\":\"E{d}\",\"method\":\"agent.event\"}}]}}}}";
    const first = std.fmt.comptimePrint(event_format, .{0});
    try processV2ResponseBodyWith(allocator, &counter, first, "test", &.{}, Counter.dispatch);
    try std.testing.expectEqual(1, counter.first_dispatch_count);
    try std.testing.expect(v2_ack_event_ids.contains("E0"));
    try std.testing.expect(v2_seen_event_ids.contains("E0"));

    var buffer: [128]u8 = undefined;
    for (1..261) |index| {
        const body = try std.fmt.bufPrint(&buffer, event_format, .{index});
        try processV2ResponseBodyWith(allocator, &counter, body, "test", &.{}, Counter.dispatch);
    }
    try std.testing.expectEqual(261, v2_ack_event_ids.len);
    try std.testing.expect(v2_ack_event_ids.contains("E0"));
    try std.testing.expect(!v2_seen_event_ids.contains("E0"));

    const sent = try snapshotV2AckEventIDs(allocator);
    defer freeAckSnapshot(allocator, sent);
    try processV2ResponseBodyWith(allocator, &counter, first, "test", sent, Counter.dispatch);
    try std.testing.expectEqual(1, counter.first_dispatch_count);
    clearV2AckEventIDs(sent);
    try std.testing.expectEqual(1, v2_ack_event_ids.len);
    try std.testing.expect(v2_ack_event_ids.contains("E0"));
}
