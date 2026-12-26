//! Proxy selection, bypass rules, and HTTP CONNECT tunneling.

const std = @import("std");
const compat = @import("compat");
const net = @import("net");
const raw_conn = @import("../raw_conn.zig");
const response = @import("response.zig");

pub const parseProxyUrlForTest = parseProxyUrl;
pub const prefixMatchesForTest = prefixMatches;

pub const ProxyEnv = struct {
    http_proxy: ?[]const u8 = null,
    https_proxy: ?[]const u8 = null,
    all_proxy: ?[]const u8 = null,
    http_proxy_lower: ?[]const u8 = null,
    https_proxy_lower: ?[]const u8 = null,
    all_proxy_lower: ?[]const u8 = null,
    no_proxy: ?[]const u8 = null,
    no_proxy_lower: ?[]const u8 = null,
};

pub const RawConnection = struct {
    conn: *raw_conn.RawConn,
    proxied_plain: bool = false,
    proxy_authorization: ?[]const u8 = null,

    pub fn close(self: RawConnection, allocator: std.mem.Allocator) void {
        if (self.proxy_authorization) |value| allocator.free(value);
        self.conn.close();
    }
};

pub fn proxyEnvForScheme(scheme: []const u8, env: ProxyEnv) ?[]const u8 {
    if (std.ascii.eqlIgnoreCase(scheme, "https") or std.ascii.eqlIgnoreCase(scheme, "wss")) {
        return firstNonEmpty(&.{ env.https_proxy, env.https_proxy_lower, env.all_proxy, env.all_proxy_lower });
    }
    if (std.ascii.eqlIgnoreCase(scheme, "http") or std.ascii.eqlIgnoreCase(scheme, "ws")) {
        return firstNonEmpty(&.{ env.http_proxy, env.http_proxy_lower, env.all_proxy, env.all_proxy_lower });
    }
    return null;
}

pub fn proxyEnvForRequest(scheme: []const u8, host: []const u8, port: u16, env: ProxyEnv) ?[]const u8 {
    if (noProxyMatchesEnv(host, port, env)) return null;
    return proxyEnvForScheme(scheme, env);
}

pub fn connectRawHttp(
    allocator: std.mem.Allocator,
    scheme: []const u8,
    host: []const u8,
    port: u16,
    use_tls: bool,
    ignore_unsafe_cert: bool,
    custom_dns: []const u8,
    family: raw_conn.AddressFamily,
    timeout_ms: u64,
) !RawConnection {
    const proxy_url = try processProxyUrl(allocator, scheme, host, port);
    defer if (proxy_url) |value| allocator.free(value);
    if (proxy_url) |value| {
        const proxy = try parseProxyUrl(allocator, value);
        defer proxy.deinit(allocator);
        if (proxy.tls) return error.UnsupportedProxyScheme;
        var conn = try raw_conn.RawConn.connectWithFamily(allocator, proxy.host, proxy.port, false, false, "", .any, timeout_ms);
        errdefer conn.close();
        if (use_tls) {
            try sendConnectTunnel(allocator, conn, host, port, proxy.authorization);
            try conn.startTls(host, ignore_unsafe_cert);
            return .{ .conn = conn };
        }
        const authorization = if (proxy.authorization) |auth| try allocator.dupe(u8, auth) else null;
        errdefer if (authorization) |auth| allocator.free(auth);
        return .{ .conn = conn, .proxied_plain = true, .proxy_authorization = authorization };
    }
    return .{
        .conn = try raw_conn.RawConn.connectWithFamily(allocator, host, port, use_tls, ignore_unsafe_cert, custom_dns, family, timeout_ms),
    };
}

const ProxyTarget = struct {
    host: []const u8,
    port: u16,
    tls: bool,
    authorization: ?[]const u8 = null,

    pub fn deinit(self: ProxyTarget, allocator: std.mem.Allocator) void {
        allocator.free(self.host);
        if (self.authorization) |value| allocator.free(value);
    }
};

fn firstNonEmpty(values: []const ?[]const u8) ?[]const u8 {
    for (values) |value| {
        if (value) |v| if (v.len != 0) return v;
    }
    return null;
}

/// Expose process proxy lookup for websocket address failover.
pub fn processProxyUrl(allocator: std.mem.Allocator, scheme: []const u8, host: []const u8, port: u16) !?[]const u8 {
    if (try noProxyMatchesProcess(allocator, host, port)) return null;
    const names: []const []const u8 = if (std.ascii.eqlIgnoreCase(scheme, "https") or std.ascii.eqlIgnoreCase(scheme, "wss"))
        &.{ "HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy" }
    else if (std.ascii.eqlIgnoreCase(scheme, "http") or std.ascii.eqlIgnoreCase(scheme, "ws"))
        &.{ "HTTP_PROXY", "http_proxy", "ALL_PROXY", "all_proxy" }
    else
        return null;
    for (names) |name| {
        const value = compat.getEnvVarOwned(allocator, name) catch |err| switch (err) {
            error.EnvironmentVariableMissing => continue,
            else => |e| return e,
        };
        if (value.len != 0) return value;
        allocator.free(value);
    }
    return null;
}

fn noProxyMatchesProcess(allocator: std.mem.Allocator, host: []const u8, port: u16) !bool {
    if (isAlwaysDirectHost(host)) return true;
    const names = [_][]const u8{ "NO_PROXY", "no_proxy" };
    for (&names) |name| {
        const value = compat.getEnvVarOwned(allocator, name) catch |err| switch (err) {
            error.EnvironmentVariableMissing => continue,
            else => |e| return e,
        };
        defer allocator.free(value);
        if (value.len != 0 and noProxyMatches(value, host, port)) return true;
    }
    return false;
}

fn noProxyMatchesEnv(host: []const u8, port: u16, env: ProxyEnv) bool {
    if (isAlwaysDirectHost(host)) return true;
    if (env.no_proxy) |value| if (noProxyMatches(value, host, port)) return true;
    if (env.no_proxy_lower) |value| if (noProxyMatches(value, host, port)) return true;
    return false;
}

fn noProxyMatches(value: []const u8, host_raw: []const u8, port: u16) bool {
    const host = std.mem.trim(u8, host_raw, "[]");
    var entries = std.mem.splitScalar(u8, value, ',');
    while (entries.next()) |raw_entry| {
        const entry = std.mem.trim(u8, raw_entry, " \t\r\n");
        if (entry.len == 0) continue;
        if (std.mem.eql(u8, entry, "*")) return true;
        if (cidrNoProxyMatches(entry, host)) return true;
        const token = splitNoProxyEntry(entry);
        if (token.port) |expected_port| {
            if (expected_port != port) continue;
        }
        if (hostMatchesNoProxy(host, token.host)) return true;
    }
    return false;
}

const NoProxyEntry = struct {
    host: []const u8,
    port: ?u16 = null,
};

fn splitNoProxyEntry(entry: []const u8) NoProxyEntry {
    if (entry.len == 0) return .{ .host = entry };
    if (entry[0] == '[') {
        const close = std.mem.indexOfScalar(u8, entry, ']') orelse return .{ .host = entry };
        const host = entry[1..close];
        if (close + 2 < entry.len and entry[close + 1] == ':') {
            const port = std.fmt.parseInt(u16, entry[close + 2 ..], 10) catch return .{ .host = host };
            return .{ .host = host, .port = port };
        }
        return .{ .host = host };
    }
    const colon = std.mem.lastIndexOfScalar(u8, entry, ':') orelse return .{ .host = entry };
    if (std.mem.indexOfScalar(u8, entry, ':') != colon) return .{ .host = entry };
    const port_text = entry[colon + 1 ..];
    if (port_text.len == 0) return .{ .host = entry };
    for (port_text) |b| {
        if (!std.ascii.isDigit(b)) return .{ .host = entry };
    }
    const parsed_port = std.fmt.parseInt(u16, port_text, 10) catch return .{ .host = entry };
    return .{ .host = entry[0..colon], .port = parsed_port };
}

fn hostMatchesNoProxy(host: []const u8, token_raw: []const u8) bool {
    var token = std.mem.trimEnd(u8, token_raw, ".");
    if (token.len == 0) return false;
    if (std.mem.indexOfScalar(u8, token, ':') != null) {
        return std.ascii.eqlIgnoreCase(host, token);
    }
    if (std.mem.startsWith(u8, token, "*.")) token = token[1..];
    const match_host = token[0] != '.';
    const domain = if (match_host) token else token[1..];
    if (domain.len == 0) return false;
    if (match_host and std.ascii.eqlIgnoreCase(host, domain)) return true;
    if (host.len <= domain.len) return false;
    const suffix_start = host.len - domain.len;
    if (host[suffix_start - 1] != '.') return false;
    return std.ascii.eqlIgnoreCase(host[suffix_start..], domain);
}

fn isAlwaysDirectHost(host_raw: []const u8) bool {
    const host = std.mem.trim(u8, host_raw, "[]");
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return true;
    if (std.mem.startsWith(u8, host, "127.")) return true;
    if (std.mem.eql(u8, host, "::1") or std.mem.eql(u8, host, "0:0:0:0:0:0:0:1")) return true;
    return false;
}

const IpBytes = struct {
    bytes: [16]u8,
    len: u8,
};

fn cidrNoProxyMatches(cidr: []const u8, host: []const u8) bool {
    const slash = std.mem.indexOfScalar(u8, cidr, '/') orelse return false;
    const base_text = cidr[0..slash];
    const prefix_text = cidr[slash + 1 ..];
    if (prefix_text.len == 0) return false;
    const prefix = std.fmt.parseInt(u8, prefix_text, 10) catch return false;
    const base = parseIpBytes(base_text) orelse return false;
    const target = parseIpBytes(std.mem.trim(u8, host, "[]")) orelse return false;
    if (base.len != target.len) return false;
    if (prefix > base.len * 8) return false;
    return prefixMatches(base.bytes[0..base.len], target.bytes[0..target.len], prefix);
}

fn parseIpBytes(value: []const u8) ?IpBytes {
    if (parseIpv4Bytes(value)) |bytes| {
        var out: [16]u8 = [_]u8{0} ** 16;
        @memcpy(out[0..4], &bytes);
        return .{ .bytes = out, .len = 4 };
    }
    const parsed = net.net.IpAddress.parseIp6(value, 0) catch return null;
    return .{ .bytes = parsed.ip6.bytes, .len = 16 };
}

fn parseIpv4Bytes(value: []const u8) ?[4]u8 {
    var out: [4]u8 = undefined;
    var count: usize = 0;
    var parts = std.mem.splitScalar(u8, value, '.');
    while (parts.next()) |part| {
        if (count >= 4 or part.len == 0) return null;
        out[count] = std.fmt.parseInt(u8, part, 10) catch return null;
        count += 1;
    }
    if (count != 4) return null;
    return out;
}

fn prefixMatches(base: []const u8, target: []const u8, prefix: u8) bool {
    const full_bytes = prefix / 8;
    const rest_bits = prefix % 8;
    if (!std.mem.eql(u8, base[0..full_bytes], target[0..full_bytes])) return false;
    if (rest_bits == 0) return true;
    const shift: u3 = @intCast(8 - rest_bits);
    const mask: u8 = @as(u8, 0xff) << shift;
    return (base[full_bytes] & mask) == (target[full_bytes] & mask);
}

fn parseProxyUrl(allocator: std.mem.Allocator, value: []const u8) !ProxyTarget {
    const with_scheme = if (std.mem.indexOf(u8, value, "://") == null)
        try std.fmt.allocPrint(allocator, "http://{s}", .{value})
    else
        try allocator.dupe(u8, value);
    defer allocator.free(with_scheme);
    const uri = try std.Uri.parse(with_scheme);
    const is_https = std.ascii.eqlIgnoreCase(uri.scheme, "https");
    if (!is_https and !std.ascii.eqlIgnoreCase(uri.scheme, "http")) return error.UnsupportedProxyScheme;
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const host_name = try uri.getHost(&host_buf);
    const host = try allocator.dupe(u8, host_name.bytes);
    errdefer allocator.free(host);
    const authorization = try basicProxyAuthorization(allocator, uri);
    errdefer if (authorization) |auth| allocator.free(auth);
    return .{
        .host = host,
        .port = uri.port orelse if (is_https) 443 else 80,
        .tls = is_https,
        .authorization = authorization,
    };
}

fn basicProxyAuthorization(allocator: std.mem.Allocator, uri: std.Uri) !?[]const u8 {
    if (uri.user == null and uri.password == null) return null;
    const user = componentText(uri.user) orelse "";
    const password = componentText(uri.password) orelse "";
    const raw = try std.fmt.allocPrint(allocator, "{s}:{s}", .{ user, password });
    defer allocator.free(raw);
    const encoded_len = std.base64.standard.Encoder.calcSize(raw.len);
    const out = try allocator.alloc(u8, "Basic ".len + encoded_len);
    @memcpy(out[0.."Basic ".len], "Basic ");
    _ = std.base64.standard.Encoder.encode(out["Basic ".len..], raw);
    return out;
}

fn componentText(component: ?std.Uri.Component) ?[]const u8 {
    const c = component orelse return null;
    return switch (c) {
        .raw => |value| value,
        .percent_encoded => |value| value,
    };
}

fn sendConnectTunnel(
    allocator: std.mem.Allocator,
    conn: *raw_conn.RawConn,
    host: []const u8,
    port: u16,
    authorization: ?[]const u8,
) !void {
    try writeConnectRequest(conn.writer(), host, port, authorization);
    try conn.flush();
    try checkConnectResponse(allocator, conn.reader());
}

/// Write the CONNECT request to the proxy.
pub fn writeConnectRequest(
    writer: *std.Io.Writer,
    host: []const u8,
    port: u16,
    authorization: ?[]const u8,
) !void {
    try writer.print("CONNECT {s}:{d} HTTP/1.1\r\nHost: {s}:{d}\r\n", .{ host, port, host, port });
    if (authorization) |value| try writer.print("Proxy-Authorization: {s}\r\n", .{value});
    try writer.writeAll("\r\n");
}

/// Require a successful CONNECT response and leave tunnel bytes in the reader.
pub fn checkConnectResponse(allocator: std.mem.Allocator, reader: *std.Io.Reader) !void {
    const status = try response.readConnectResponseStatus(allocator, reader);
    if (status != 200) return error.ProxyConnectFailed;
}
