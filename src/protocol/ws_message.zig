const std = @import("std");
const v2 = @import("v2.zig");

/// Parsing for websocket messages delivered by the Komari server.
pub const ServerMessageKind = enum {
    unknown,
    terminal,
    exec,
    ping,
    message,
    event,
};

pub const ServerMessage = struct {
    kind: ServerMessageKind = .unknown,
    message: []const u8 = "",
    jsonrpc: []const u8 = "",
    method: []const u8 = "",
    event_id: []const u8 = "",
    request_id: []const u8 = "",
    task_id: []const u8 = "",
    command: []const u8 = "",
    ping_task_id: u64 = 0,
    ping_type: []const u8 = "",
    ping_target: []const u8 = "",
    owns_fields: bool = true,

    pub fn deinit(self: ServerMessage, allocator: std.mem.Allocator) void {
        if (!self.owns_fields) return;
        if (self.message.len != 0) allocator.free(self.message);
        if (self.jsonrpc.len != 0) allocator.free(self.jsonrpc);
        if (self.method.len != 0) allocator.free(self.method);
        if (self.event_id.len != 0) allocator.free(self.event_id);
        if (self.request_id.len != 0) allocator.free(self.request_id);
        if (self.task_id.len != 0) allocator.free(self.task_id);
        if (self.command.len != 0) allocator.free(self.command);
        if (self.ping_type.len != 0) allocator.free(self.ping_type);
        if (self.ping_target.len != 0) allocator.free(self.ping_target);
    }
};

pub fn parseServerMessage(allocator: std.mem.Allocator, bytes: []const u8) !ServerMessage {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const raw = try parseServerMessageLeaky(arena.allocator(), bytes);
    var msg = ServerMessage{
        .kind = raw.kind,
        .ping_task_id = raw.ping_task_id,
        .owns_fields = true,
    };
    errdefer msg.deinit(allocator);
    msg.message = try dupeNonEmpty(allocator, raw.message);
    msg.jsonrpc = try dupeNonEmpty(allocator, raw.jsonrpc);
    msg.method = try dupeNonEmpty(allocator, raw.method);
    msg.event_id = try dupeNonEmpty(allocator, raw.event_id);
    msg.request_id = try dupeNonEmpty(allocator, raw.request_id);
    msg.task_id = try dupeNonEmpty(allocator, raw.task_id);
    msg.command = try dupeNonEmpty(allocator, raw.command);
    msg.ping_type = try dupeNonEmpty(allocator, raw.ping_type);
    msg.ping_target = try dupeNonEmpty(allocator, raw.ping_target);
    return msg;
}

pub fn parseServerMessageLeaky(allocator: std.mem.Allocator, bytes: []const u8) !ServerMessage {
    var scanner = std.json.Scanner.initCompleteInput(allocator, bytes);
    defer scanner.deinit();
    const first = try scanner.next();
    if (first != .object_begin) return .{ .owns_fields = false };

    var msg = ServerMessage{ .owns_fields = false };
    var v2_params = ServerMessage{ .owns_fields = false };
    var numeric_task_id: u64 = 0;
    while (true) {
        const key_token = try scanner.nextAlloc(allocator, .alloc_if_needed);
        const key = switch (key_token) {
            .object_end => break,
            .string => |value| value,
            .allocated_string => |value| value,
            else => return error.InvalidJson,
        };
        if (std.mem.eql(u8, key, "message")) {
            msg.message = try readStringValueLeaky(allocator, &scanner);
        } else if (std.mem.eql(u8, key, "jsonrpc")) {
            msg.jsonrpc = try readStringValueLeaky(allocator, &scanner);
        } else if (std.mem.eql(u8, key, "method")) {
            msg.method = try readStringValueLeaky(allocator, &scanner);
        } else if (std.mem.eql(u8, key, "id")) {
            msg.event_id = try readStringValueLeaky(allocator, &scanner);
        } else if (std.mem.eql(u8, key, "request_id")) {
            msg.request_id = try readStringValueLeaky(allocator, &scanner);
        } else if (std.mem.eql(u8, key, "task_id")) {
            if (try scanner.peekNextTokenType() == .number) {
                numeric_task_id = try readU64Value(allocator, &scanner);
            } else {
                msg.task_id = try readStringValueLeaky(allocator, &scanner);
            }
        } else if (std.mem.eql(u8, key, "command")) {
            msg.command = try readStringValueLeaky(allocator, &scanner);
        } else if (std.mem.eql(u8, key, "ping_task_id")) {
            msg.ping_task_id = try readU64Value(allocator, &scanner);
        } else if (std.mem.eql(u8, key, "ping_type")) {
            msg.ping_type = try readStringValueLeaky(allocator, &scanner);
        } else if (std.mem.eql(u8, key, "ping_target")) {
            msg.ping_target = try readStringValueLeaky(allocator, &scanner);
        } else if (std.mem.eql(u8, key, "params")) {
            try readV2ParamsLeaky(allocator, &scanner, &v2_params);
        } else {
            try scanner.skipValue();
        }
    }
    if (msg.jsonrpc.len != 0 and std.mem.eql(u8, msg.jsonrpc, v2.Version)) {
        if (v2_params.request_id.len != 0) msg.request_id = v2_params.request_id;
        if (v2_params.task_id.len != 0) msg.task_id = v2_params.task_id;
        if (v2_params.command.len != 0) msg.command = v2_params.command;
        if (v2_params.ping_task_id != 0) msg.ping_task_id = v2_params.ping_task_id;
        if (v2_params.ping_type.len != 0) msg.ping_type = v2_params.ping_type;
        if (v2_params.ping_target.len != 0) msg.ping_target = v2_params.ping_target;
    }
    if (std.mem.eql(u8, msg.message, "ping") and msg.ping_task_id == 0) {
        msg.ping_task_id = numeric_task_id;
        if (msg.ping_task_id == 0 and msg.task_id.len != 0) msg.ping_task_id = std.fmt.parseInt(u64, msg.task_id, 10) catch 0;
    }
    classify(&msg);
    return msg;
}

fn dupeNonEmpty(allocator: std.mem.Allocator, value: []const u8) ![]const u8 {
    if (value.len == 0) return "";
    return allocator.dupe(u8, value);
}

fn readStringValueLeaky(allocator: std.mem.Allocator, scanner: *std.json.Scanner) ![]const u8 {
    if (try scanner.peekNextTokenType() != .string) {
        try scanner.skipValue();
        return "";
    }
    const token = try scanner.nextAlloc(allocator, .alloc_if_needed);
    return switch (token) {
        .string => |value| value,
        .allocated_string => |value| value,
        else => "",
    };
}

fn readU64Value(allocator: std.mem.Allocator, scanner: *std.json.Scanner) !u64 {
    if (try scanner.peekNextTokenType() != .number) {
        try scanner.skipValue();
        return 0;
    }
    const token = try scanner.nextAlloc(allocator, .alloc_if_needed);
    const text = switch (token) {
        .number => |value| value,
        .allocated_number => |value| value,
        else => return 0,
    };
    return std.fmt.parseInt(u64, text, 10) catch 0;
}

fn classify(msg: *ServerMessage) void {
    if (msg.jsonrpc.len != 0 and std.mem.eql(u8, msg.jsonrpc, v2.Version)) {
        if (std.mem.eql(u8, msg.method, v2.MethodAgentTerminal)) {
            msg.kind = .terminal;
        } else if (std.mem.eql(u8, msg.method, v2.MethodAgentExec)) {
            msg.kind = .exec;
        } else if (std.mem.eql(u8, msg.method, v2.MethodAgentPing)) {
            msg.kind = .ping;
        } else if (std.mem.eql(u8, msg.method, v2.MethodAgentMessage)) {
            msg.kind = .message;
        } else if (std.mem.eql(u8, msg.method, v2.MethodAgentEvent)) {
            msg.kind = .event;
        }
        return;
    }
    if (std.mem.eql(u8, msg.message, "terminal") or msg.request_id.len != 0) {
        msg.kind = .terminal;
    } else if (std.mem.eql(u8, msg.message, "exec")) {
        msg.kind = .exec;
    } else if (std.mem.eql(u8, msg.message, "ping") or msg.ping_task_id != 0 or msg.ping_type.len != 0 or msg.ping_target.len != 0) {
        msg.kind = .ping;
    }
}

fn readV2ParamsLeaky(allocator: std.mem.Allocator, scanner: *std.json.Scanner, msg: *ServerMessage) !void {
    if (try scanner.peekNextTokenType() != .object_begin) {
        try scanner.skipValue();
        return;
    }
    _ = try scanner.next();
    while (true) {
        const key_token = try scanner.nextAlloc(allocator, .alloc_if_needed);
        const key = switch (key_token) {
            .object_end => break,
            .string => |value| value,
            .allocated_string => |value| value,
            else => return error.InvalidJson,
        };
        if (std.mem.eql(u8, key, "request_id")) {
            msg.request_id = try readStringValueLeaky(allocator, scanner);
        } else if (std.mem.eql(u8, key, "task_id")) {
            if (try scanner.peekNextTokenType() == .number) {
                msg.ping_task_id = try readU64Value(allocator, scanner);
            } else {
                msg.task_id = try readStringValueLeaky(allocator, scanner);
            }
        } else if (std.mem.eql(u8, key, "command")) {
            msg.command = try readStringValueLeaky(allocator, scanner);
        } else if (std.mem.eql(u8, key, "ping_task_id")) {
            msg.ping_task_id = try readU64Value(allocator, scanner);
        } else if (std.mem.eql(u8, key, "ping_type")) {
            msg.ping_type = try readStringValueLeaky(allocator, scanner);
        } else if (std.mem.eql(u8, key, "ping_target")) {
            msg.ping_target = try readStringValueLeaky(allocator, scanner);
        } else {
            try scanner.skipValue();
        }
    }
}
