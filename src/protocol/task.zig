const std = @import("std");
const types = @import("types.zig");
const http = @import("http.zig");
const v2 = @import("v2.zig");
const compat = @import("compat");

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

/// Return the legacy task failure receipt without retaining or evaluating command text.
pub fn uploadExecRefusal(allocator: std.mem.Allocator, cfg: anytype, protocol_version: i32, task_id: []const u8) !void {
    const result = "Remote control is disabled.";
    const exit_code = -1;
    if (task_id.len == 0) return;
    const finished = try utcNow(allocator);
    defer allocator.free(finished);
    if (protocol_version >= 2) {
        // Go agent 1.5+ / Komari 1.5+: agent.taskResult over POST /api/clients/v2/rpc.
        const rpc = try v2.allocTaskResultNotification(allocator, task_id, result, exit_code, finished);
        defer allocator.free(rpc);
        if (postV2Rpc(allocator, cfg, rpc)) |_| {
            return;
        } else |err| switch (err) {
            // Komari 1.2-1.4 speak v2 but reject agent.taskResult; they still serve the legacy endpoint.
            error.HttpStatusNotOk => {},
            else => return err,
        }
    }
    const payload = try allocTaskResultJson(allocator, task_id, result, exit_code, finished);
    defer allocator.free(payload);
    const url = try http.taskResultUrl(allocator, cfg.endpoint, cfg.token);
    defer allocator.free(url);
    try http.postJson(allocator, url, payload, cfg);
}

fn postV2Rpc(allocator: std.mem.Allocator, cfg: anytype, payload: []const u8) !void {
    const body = try http.maybeGzip(allocator, payload, !cfg.disable_compression);
    defer allocator.free(body.body);
    var headers = http.Headers{};
    if (body.compressed) headers.content_encoding = "gzip";
    const url = try http.v2RpcUrl(allocator, cfg.endpoint, cfg.token);
    defer allocator.free(url);
    const response = try http.postJsonReadAuthHeaders(allocator, url, body.body, cfg, "", headers);
    allocator.free(response);
}

pub fn utcNow(allocator: std.mem.Allocator) ![]const u8 {
    return utcFromTimestamp(allocator, compat.unixTimestamp());
}

pub fn utcFromTimestamp(allocator: std.mem.Allocator, timestamp: i64) ![]const u8 {
    const date = civilFromTimestamp(timestamp);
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

const CivilDate = struct { year: i32, month: i32, day: i32 };

fn civilFromTimestamp(timestamp: i64) CivilDate {
    const days = @divFloor(timestamp, std.time.s_per_day);
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe: i32 = @intCast(z - era * 146097);
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    var year: i32 = @intCast(yoe + era * 400);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const day = doy - @divFloor(153 * mp + 2, 5) + 1;
    const month = mp + @as(i32, if (mp < 10) 3 else -9);
    year += if (month <= 2) 1 else 0;
    return .{ .year = year, .month = month, .day = day };
}
