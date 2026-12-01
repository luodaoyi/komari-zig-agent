//! Web terminal input messages and WebSocket close handling.

const std = @import("std");

pub const terminate_message = "{\"type\":\"terminate\"}";

pub const Input = union(enum) {
    input: []const u8,
    resize: struct { cols: u16, rows: u16 },
    raw: []const u8,
    heartbeat: []const u8,
    ready: void,
    abort: void,
    terminate: void,
    ignored: void,

    pub fn deinit(self: Input, allocator: std.mem.Allocator) void {
        switch (self) {
            .input, .heartbeat => |bytes| allocator.free(bytes),
            .resize, .raw, .ready, .abort, .terminate, .ignored => {},
        }
    }
};

pub fn parseInput(allocator: std.mem.Allocator, bytes: []const u8) Input {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch return .{ .raw = bytes };
    defer parsed.deinit();
    if (parsed.value != .object) return .{ .raw = bytes };
    const obj = parsed.value.object;
    const typ = obj.get("type") orelse return .{ .ignored = {} };
    if (typ != .string) return .{ .ignored = {} };
    if (std.mem.eql(u8, typ.string, "ready")) return .{ .ready = {} };
    if (std.mem.eql(u8, typ.string, "abort")) return .{ .abort = {} };
    if (std.mem.eql(u8, typ.string, "terminate") or std.mem.eql(u8, typ.string, "close")) return .{ .terminate = {} };
    if (std.mem.eql(u8, typ.string, "heartbeat")) {
        if (obj.get("id")) |id| if (id == .string and id.string.len != 0)
            return .{ .heartbeat = allocator.dupe(u8, id.string) catch return .{ .ignored = {} } };
        return .{ .ready = {} };
    }
    if (std.mem.eql(u8, typ.string, "input")) {
        if (obj.get("input")) |v| if (v == .string) return .{ .input = allocator.dupe(u8, v.string) catch return .{ .raw = bytes } };
    }
    if (std.mem.eql(u8, typ.string, "resize")) {
        const cols = dimension(obj.get("cols"));
        const rows = dimension(obj.get("rows"));
        return .{ .resize = .{ .cols = cols, .rows = rows } };
    }
    return .{ .ignored = {} };
}

fn dimension(value: ?std.json.Value) u16 {
    const v = value orelse return 0;
    return if (v == .integer) std.math.cast(u16, v.integer) orelse 0 else 0;
}

pub fn isCloseInput(input: Input) bool {
    return switch (input) {
        .input => |bytes| isCloseBytes(bytes),
        .raw => |bytes| isCloseBytes(bytes),
        .terminate => true,
        .resize, .heartbeat, .ready, .abort, .ignored => false,
    };
}

fn isCloseBytes(bytes: []const u8) bool {
    const trimmed = std.mem.trim(u8, bytes, " \t\r\n");
    return std.mem.eql(u8, trimmed, "exit") or
        std.mem.eql(u8, trimmed, "logout") or
        std.mem.eql(u8, bytes, "\x04");
}

pub fn isNormalWsClose(payload: []const u8) bool {
    return payload.len == 0 or (payload.len >= 2 and std.mem.readInt(u16, payload[0..2], .big) == 1000);
}

test "normal legacy websocket closure is final" {
    try std.testing.expect(isNormalWsClose(&.{}));
    try std.testing.expect(isNormalWsClose(&.{ 0x03, 0xe8 }));
    try std.testing.expect(!isNormalWsClose(&.{ 0x03, 0xe9 }));
}
