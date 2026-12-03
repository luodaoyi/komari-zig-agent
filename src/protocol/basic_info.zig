const std = @import("std");
const version = @import("../version.zig");
const types = @import("types.zig");
const http = @import("http.zig");
const common = @import("../platform/common.zig");
const v2 = @import("v2.zig");
const v2_state = @import("v2_state.zig");

/// BasicInfo payload serialization and upload helpers.
pub const BasicInfo = common.BasicInfo;

pub fn allocBasicInfoJson(allocator: std.mem.Allocator, info: common.BasicInfo, include_kernel: bool, include_physical_cores: bool) ![]const u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    try types.writeBasicInfoJson(&out.writer, .{
        .cpu_name = info.cpu.name,
        .cpu_cores = info.cpu.cores,
        .cpu_physical_cores = info.cpu.physical_cores,
        .arch = info.cpu.architecture,
        .os = info.os_name,
        .kernel_version = info.kernel_version,
        .ipv4 = info.ipv4,
        .ipv6 = info.ipv6,
        .mem_total = info.mem_total,
        .swap_total = info.swap_total,
        .disk_total = info.disk_total,
        .gpu_name = info.gpu_name,
        .virtualization = info.virtualization,
        .version = version.current,
    }, include_kernel, include_physical_cores);
    return out.toOwnedSlice();
}

pub fn upload(allocator: std.mem.Allocator, cfg: anytype, info: common.BasicInfo) !void {
    const full_info_json = try allocBasicInfoJson(allocator, info, true, true);
    defer allocator.free(full_info_json);
    try uploadPrepared(allocator, cfg, info, full_info_json);
}

/// Uploads a caller-owned JSON payload serialized with both optional fields enabled.
pub fn uploadPrepared(
    allocator: std.mem.Allocator,
    cfg: anytype,
    info: common.BasicInfo,
    full_info_json: []const u8,
) !void {
    const protocol_version = v2_state.uploadProtocolVersion();
    if (protocol_version >= 2) {
        try uploadV2WithPrepared(allocator, cfg, info, full_info_json, true);
        return;
    }

    try uploadV1WithPrepared(allocator, cfg, info, full_info_json);
}

pub fn initRequestedProtocolVersionForTest(protocol_version: i32) void {
    v2_state.initRequestedProtocolVersion(protocol_version);
}

pub fn resetConnectionProtocolVersionForTest() void {
    v2_state.resetConnectionProtocolVersion();
}

pub fn uploadProtocolVersionForTest() i32 {
    return v2_state.uploadProtocolVersion();
}

pub fn uploadV1(allocator: std.mem.Allocator, cfg: anytype, info: common.BasicInfo) !void {
    const full_info_json = try allocBasicInfoJson(allocator, info, true, true);
    defer allocator.free(full_info_json);
    try uploadV1WithPrepared(allocator, cfg, info, full_info_json);
}

fn uploadV1WithPrepared(
    allocator: std.mem.Allocator,
    cfg: anytype,
    info: common.BasicInfo,
    full_info_json: []const u8,
) !void {
    const url = try http.basicInfoUrl(allocator, cfg.endpoint, cfg.token);
    defer allocator.free(url);
    http.postJson(allocator, url, full_info_json, cfg) catch {
        const fallback = try allocBasicInfoJson(allocator, info, false, false);
        defer allocator.free(fallback);
        try http.postJson(allocator, url, fallback, cfg);
    };
}

pub fn uploadV2(allocator: std.mem.Allocator, cfg: anytype, info: common.BasicInfo, include_physical_cores: bool) !void {
    const payload = try allocBasicInfoJson(allocator, info, true, include_physical_cores);
    defer allocator.free(payload);
    try uploadV2WithPrepared(allocator, cfg, info, payload, include_physical_cores);
}

fn uploadV2WithPrepared(
    allocator: std.mem.Allocator,
    cfg: anytype,
    info: common.BasicInfo,
    payload: []const u8,
    include_physical_cores: bool,
) !void {
    const full_info_json = if (include_physical_cores) payload else null;
    const url = try http.v2RpcUrl(allocator, cfg.endpoint, cfg.token);
    defer allocator.free(url);
    const rpc = try v2.allocBasicInfoNotification(allocator, payload);
    defer allocator.free(rpc);
    const body = try http.maybeGzipBorrowed(allocator, rpc, !cfg.disable_compression);
    defer body.deinit(allocator);
    var headers = http.Headers{};
    if (body.compressed) headers.content_encoding = "gzip";
    const response = http.postJsonReadAuthHeaders(allocator, url, body.body, cfg, "", headers) catch |err| {
        return handleV2UploadFailure(allocator, cfg, info, full_info_json, err);
    };
    defer allocator.free(response);
    validateV2UploadResponse(allocator, response) catch |err| {
        return handleV2UploadFailure(allocator, cfg, info, full_info_json, err);
    };
    v2_state.resetV2ProtocolFailures(2);
}

fn validateV2UploadResponse(allocator: std.mem.Allocator, response: []const u8) !void {
    if (std.mem.trim(u8, response, " \t\r\n").len == 0) return;
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, response, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidV2Response;
    const object = parsed.value.object;
    const jsonrpc = object.get("jsonrpc") orelse return error.InvalidV2Response;
    if (jsonrpc != .string or !std.mem.eql(u8, jsonrpc.string, v2.Version)) {
        return error.InvalidV2Response;
    }
    if (object.contains("error")) return error.InvalidV2Response;
}

fn handleV2UploadFailure(
    allocator: std.mem.Allocator,
    cfg: anytype,
    info: common.BasicInfo,
    full_info_json: ?[]const u8,
    err: anyerror,
) !void {
    const attempt = v2_state.noteV2AttemptResult(2, err);
    if (attempt.fallback) {
        v2_state.setConnectionProtocolVersion(1);
        if (full_info_json) |prepared| {
            return uploadV1WithPrepared(allocator, cfg, info, prepared);
        }
        return uploadV1(allocator, cfg, info);
    }
    return err;
}
