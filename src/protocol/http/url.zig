//! URL construction and request-target formatting for protocol clients.

const std = @import("std");
const idna = @import("idna");

pub fn resolveRedirectUrlForTest(allocator: std.mem.Allocator, base_url: []const u8, location: []const u8) ![]const u8 {
    return resolveRedirectUrl(allocator, base_url, location);
}

pub fn trimEndpoint(endpoint: []const u8) []const u8 {
    return std.mem.trimEnd(u8, endpoint, "/");
}

/// Format an HTTP Host header value (hostname or [ipv6], plus non-default port).
pub fn formatHostHeader(allocator: std.mem.Allocator, host: []const u8, port: u16, use_tls: bool) ![]const u8 {
    const default_port: u16 = if (use_tls) 443 else 80;
    const is_ipv6 = std.mem.indexOfScalar(u8, host, ':') != null;
    if (port == default_port) {
        if (is_ipv6) return std.fmt.allocPrint(allocator, "[{s}]", .{host});
        return allocator.dupe(u8, host);
    }
    if (is_ipv6) return std.fmt.allocPrint(allocator, "[{s}]:{d}", .{ host, port });
    return std.fmt.allocPrint(allocator, "{s}:{d}", .{ host, port });
}

pub fn basicInfoUrl(allocator: std.mem.Allocator, endpoint: []const u8, token: []const u8) ![]const u8 {
    const raw = try std.fmt.allocPrint(allocator, "{s}/api/clients/uploadBasicInfo?token={s}", .{ trimEndpoint(endpoint), token });
    defer allocator.free(raw);
    return idna.convertUrlToAscii(allocator, raw);
}

pub fn v2RpcUrl(allocator: std.mem.Allocator, endpoint: []const u8, token: []const u8) ![]const u8 {
    const raw = try std.fmt.allocPrint(allocator, "{s}/api/clients/v2/rpc?token={s}", .{ trimEndpoint(endpoint), token });
    defer allocator.free(raw);
    return idna.convertUrlToAscii(allocator, raw);
}

pub fn taskResultUrl(allocator: std.mem.Allocator, endpoint: []const u8, token: []const u8) ![]const u8 {
    const raw = try std.fmt.allocPrint(allocator, "{s}/api/clients/task/result?token={s}", .{ trimEndpoint(endpoint), token });
    defer allocator.free(raw);
    return idna.convertUrlToAscii(allocator, raw);
}

pub fn smokepingTargetsUrl(allocator: std.mem.Allocator, endpoint: []const u8, token: []const u8) ![]const u8 {
    const raw = try std.fmt.allocPrint(allocator, "{s}/api/plugin/smokeping/targets?token={s}", .{ trimEndpoint(endpoint), token });
    defer allocator.free(raw);
    return idna.convertUrlToAscii(allocator, raw);
}

pub fn smokepingIngestUrl(allocator: std.mem.Allocator, endpoint: []const u8, token: []const u8) ![]const u8 {
    const raw = try std.fmt.allocPrint(allocator, "{s}/api/plugin/smokeping/ingest?token={s}", .{ trimEndpoint(endpoint), token });
    defer allocator.free(raw);
    return idna.convertUrlToAscii(allocator, raw);
}

pub fn registerUrl(allocator: std.mem.Allocator, endpoint: []const u8, hostname: []const u8) ![]const u8 {
    const escaped = try percentEncode(allocator, hostname);
    defer allocator.free(escaped);
    const raw = try std.fmt.allocPrint(allocator, "{s}/api/clients/register?name={s}", .{ trimEndpoint(endpoint), escaped });
    defer allocator.free(raw);
    return idna.convertUrlToAscii(allocator, raw);
}

pub fn reportWsUrl(allocator: std.mem.Allocator, endpoint: []const u8, token: []const u8) ![]const u8 {
    return reportWsUrlForProtocol(allocator, endpoint, token, 1);
}

pub fn reportWsUrlForProtocol(allocator: std.mem.Allocator, endpoint: []const u8, token: []const u8, protocol_version: i32) ![]const u8 {
    const base = try wsEndpoint(allocator, endpoint);
    defer allocator.free(base);
    const raw = if (protocol_version >= 2)
        try std.fmt.allocPrint(allocator, "{s}/api/clients/v2/rpc?token={s}", .{ trimEndpoint(base), token })
    else
        try std.fmt.allocPrint(allocator, "{s}/api/clients/report?token={s}", .{ trimEndpoint(base), token });
    defer allocator.free(raw);
    return idna.convertUrlToAscii(allocator, raw);
}

pub fn isSafeTerminalRequestId(id: []const u8) bool {
    if (id.len == 0 or id.len > 256) return false;
    for (id) |b| {
        if (!std.ascii.isAlphanumeric(b) and b != '-' and b != '_' and b != '.' and b != '~') return false;
    }
    return true;
}

pub fn terminalWsUrl(allocator: std.mem.Allocator, endpoint: []const u8, token: []const u8, id: []const u8) ![]const u8 {
    if (!isSafeTerminalRequestId(id)) return error.InvalidTerminalRequestId;
    const base = try wsEndpoint(allocator, endpoint);
    defer allocator.free(base);
    const raw = try std.fmt.allocPrint(allocator, "{s}/api/clients/terminal?token={s}&id={s}", .{ trimEndpoint(base), token, id });
    defer allocator.free(raw);
    return idna.convertUrlToAscii(allocator, raw);
}

fn wsEndpoint(allocator: std.mem.Allocator, endpoint: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, endpoint, "https://")) {
        return std.fmt.allocPrint(allocator, "wss://{s}", .{endpoint["https://".len..]});
    }
    if (std.mem.startsWith(u8, endpoint, "http://")) {
        return std.fmt.allocPrint(allocator, "ws://{s}", .{endpoint["http://".len..]});
    }
    return std.fmt.allocPrint(allocator, "ws{s}", .{endpoint});
}

fn percentEncode(allocator: std.mem.Allocator, value: []const u8) ![]const u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    for (value) |b| {
        if (isUnreserved(b)) {
            try out.writer.writeByte(b);
        } else {
            try out.writer.print("%{X:0>2}", .{b});
        }
    }
    return out.toOwnedSlice();
}

fn isUnreserved(b: u8) bool {
    return (b >= 'a' and b <= 'z') or
        (b >= 'A' and b <= 'Z') or
        (b >= '0' and b <= '9') or
        b == '-' or b == '_' or b == '.' or b == '~';
}

pub fn uriHost(allocator: std.mem.Allocator, uri: std.Uri) ![]const u8 {
    const h = uri.host orelse return error.InvalidUrl;
    const raw = switch (h) {
        .raw => |v| v,
        .percent_encoded => |v| v,
    };
    return allocator.dupe(u8, std.mem.trim(u8, raw, "[]"));
}

/// Allocate the encoded request target, including any query string.
pub fn uriPathQuery(allocator: std.mem.Allocator, uri: std.Uri) ![]const u8 {
    const path = if (uri.path.percent_encoded.len == 0) "/" else uri.path.percent_encoded;
    if (uri.query) |query| {
        return std.fmt.allocPrint(allocator, "{s}?{s}", .{ path, query.percent_encoded });
    }
    return allocator.dupe(u8, path);
}

pub fn resolveRedirectUrl(allocator: std.mem.Allocator, base_url: []const u8, location: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, location, "http://") or std.mem.startsWith(u8, location, "https://")) {
        return idna.convertUrlToAscii(allocator, location);
    }

    const base = try std.Uri.parse(base_url);
    const host = try uriHost(allocator, base);
    defer allocator.free(host);
    const port = if (base.port) |p| try std.fmt.allocPrint(allocator, ":{d}", .{p}) else try allocator.dupe(u8, "");
    defer allocator.free(port);

    if (std.mem.startsWith(u8, location, "/")) {
        return std.fmt.allocPrint(allocator, "{s}://{s}{s}{s}", .{ base.scheme, host, port, location });
    }

    const base_path = if (base.path.percent_encoded.len == 0) "/" else base.path.percent_encoded;
    const slash = std.mem.lastIndexOfScalar(u8, base_path, '/') orelse 0;
    return std.fmt.allocPrint(allocator, "{s}://{s}{s}{s}/{s}", .{ base.scheme, host, port, base_path[0..slash], location });
}
