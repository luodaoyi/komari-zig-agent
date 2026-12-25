//! Parse probe targets, inspect IPv6 traffic class and time TCP/HTTP probes.
const std = @import("std");
const http_url = @import("http/url.zig");
const http_response = @import("http/response.zig");
const raw_conn = @import("raw_conn.zig");
const net = @import("net");
const compat = @import("compat");

pub const ping_connect_timeout_ms: u64 = 10_000;

pub const TcpTarget = struct {
    host: []const u8,
    port: []const u8,
};

pub const ParsedHttpPing = struct {
    host: []const u8,
    host_header: []const u8,
    path: []const u8,
    port: u16,
    use_tls: bool,

    pub fn deinit(self: ParsedHttpPing, allocator: std.mem.Allocator) void {
        allocator.free(self.host);
        allocator.free(self.host_header);
        allocator.free(self.path);
    }
};

pub const TrafficClass = struct { dscp: u6, ecn: u2 };

pub fn decodeTrafficClass(tclass: u8) TrafficClass {
    return .{ .dscp = @truncate(tclass >> 2), .ecn = @truncate(tclass) };
}

pub fn parseIpv6HeaderTrafficClass(packet: []const u8) error{InvalidIpv6Packet}!TrafficClass {
    if (packet.len < 40 or packet[0] >> 4 != 6) return error.InvalidIpv6Packet;
    return decodeTrafficClass(((packet[0] & 0xf) << 4) | (packet[1] >> 4));
}

pub fn parseTcpdumpIpv6TrafficClass(text: []const u8) !TrafficClass {
    // Keep just the link header and fixed IPv6 header.
    var bytes: [60]u8 = undefined;
    var used: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    dump: while (lines.next()) |line| {
        var words = std.mem.tokenizeAny(u8, line, " \t\r");
        const offset = words.next() orelse continue;
        if (!std.mem.startsWith(u8, offset, "0x") or offset[offset.len - 1] != ':') continue;
        if (try std.fmt.parseInt(usize, offset[2 .. offset.len - 1], 16) != used) break;
        while (words.next()) |word| {
            if (word.len != 4 and word.len != 2) return error.InvalidIpv6Packet;
            _ = try std.fmt.hexToBytes(bytes[used..], word);
            used += word.len / 2;
            if (used == bytes.len) break :dump;
        }
    }
    const packet = bytes[0..used];
    // Ethernet and Linux cooked capture v1 end in the protocol field.
    for ([_]usize{ 14, 16 }) |start| {
        if (used >= start + 40 and std.mem.eql(u8, packet[start - 2 .. start], "\x86\xdd") and packet[start] >> 4 == 6)
            return parseIpv6HeaderTrafficClass(packet[start..]);
    }
    if (std.mem.startsWith(u8, packet, "\x86\xdd") and used >= 60)
        return parseIpv6HeaderTrafficClass(packet[20..]); // Linux cooked v2
    return parseIpv6HeaderTrafficClass(packet);
}

pub fn parseTcpTarget(target: []const u8) !TcpTarget {
    if (std.mem.startsWith(u8, target, "[")) {
        const end = std.mem.indexOfScalar(u8, target, ']') orelse return error.InvalidTarget;
        const rest = target[end + 1 ..];
        if (end == 1 or (rest.len != 0 and (rest[0] != ':' or rest.len == 1))) return error.InvalidTarget;
        return .{ .host = target[1..end], .port = if (rest.len == 0) "80" else rest[1..] };
    }
    if (std.mem.lastIndexOfScalar(u8, target, ':')) |idx| {
        if (idx != 0 and idx + 1 < target.len and std.mem.indexOfScalar(u8, target[0..idx], ':') == null) {
            return .{ .host = target[0..idx], .port = target[idx + 1 ..] };
        }
    }
    return .{ .host = target, .port = "80" };
}

pub fn normalizeHttpTarget(allocator: std.mem.Allocator, target: []const u8) ![]const u8 {
    if (!isSafeHttpHeaderValue(target)) return error.InvalidUrl;
    if (std.mem.startsWith(u8, target, "http://") or std.mem.startsWith(u8, target, "https://")) {
        return allocator.dupe(u8, target);
    }
    if (std.mem.indexOf(u8, target, "://") != null) return error.InvalidUrl;
    if (net.parseIp(target, 0)) |addr| {
        if (net.isIpv6(addr)) return std.fmt.allocPrint(allocator, "http://[{s}]", .{target});
    } else |_| {}
    return std.fmt.allocPrint(allocator, "http://{s}", .{target});
}

pub fn tcpPing(addrs: []const net.Address) !i64 {
    const ns = try tcpPingNs(addrs, ping_connect_timeout_ms);
    return @divFloor(ns, std.time.ns_per_ms);
}

/// All addresses in a sample share one connection budget.
fn remainingMs(deadline_ms: i64) !u64 {
    const left = deadline_ms - compat.monotonicMilliTimestamp();
    if (left <= 0) return error.Timeout;
    return @intCast(left);
}

pub fn tcpPingNs(addrs: []const net.Address, timeout_ms: u64) !i64 {
    const start_ns = compat.monotonicNanoTimestamp();
    const deadline_ms = compat.monotonicMilliTimestamp() + @as(i64, @intCast(timeout_ms));
    var last_err: ?anyerror = null;
    for (addrs) |addr| {
        const stream = net.connectWithTimeout(addr, try remainingMs(deadline_ms)) catch |err| {
            if (err == error.ShutdownRequested) return err;
            last_err = err;
            continue;
        };
        net.close(stream);
        _ = try remainingMs(deadline_ms);
        return @intCast(@max(@as(i128, 0), compat.monotonicNanoTimestamp() - start_ns));
    }
    return last_err orelse error.ConnectFailed;
}

pub fn parseHostOnly(target: []const u8) []const u8 {
    if (std.mem.startsWith(u8, target, "[")) {
        if (std.mem.indexOfScalar(u8, target, ']')) |idx| return target[1..idx];
    }
    if (std.mem.lastIndexOfScalar(u8, target, ':')) |idx| {
        if (std.mem.indexOfScalar(u8, target[0..idx], ':') == null) return target[0..idx];
    }
    return target;
}

fn isSafeHttpHeaderValue(value: []const u8) bool {
    if (value.len == 0) return false;
    for (value) |b| {
        if (b < 0x21 or b >= 0x7f) return false;
    }
    return true;
}

pub fn parseHttpPingTarget(allocator: std.mem.Allocator, target: []const u8) !ParsedHttpPing {
    return parseHttpPingTargetWithPort(allocator, target, 0);
}

/// Derive the connection port and HTTP authority from the same effective URL.
pub fn parseHttpPingTargetWithPort(allocator: std.mem.Allocator, target: []const u8, port_override: u16) !ParsedHttpPing {
    const url = try normalizeHttpTarget(allocator, target);
    defer allocator.free(url);
    const uri = try std.Uri.parse(url);
    if (!std.mem.eql(u8, uri.scheme, "http") and !std.mem.eql(u8, uri.scheme, "https")) {
        return error.InvalidUrl;
    }
    const host_component = uri.host orelse return error.InvalidUrl;
    const host_raw = switch (host_component) {
        .raw => |raw| raw,
        .percent_encoded => |raw| raw,
    };
    const host = std.mem.trim(u8, host_raw, "[]");
    if (!isSafeHttpHeaderValue(host)) return error.InvalidUrl;
    const use_tls = std.mem.eql(u8, uri.scheme, "https");
    const default_port: u16 = if (use_tls) 443 else 80;
    const port = if (port_override != 0) port_override else uri.port orelse default_port;
    const path = try http_url.uriPathQuery(allocator, uri);
    errdefer allocator.free(path);
    if (!isSafeHttpHeaderValue(path)) return error.InvalidUrl;

    const host_copy = try allocator.dupe(u8, host);
    errdefer allocator.free(host_copy);
    const is_ipv6 = std.mem.indexOfScalar(u8, host, ':') != null;
    const host_header = if (port == default_port) blk: {
        break :blk if (is_ipv6) try std.fmt.allocPrint(allocator, "[{s}]", .{host}) else try allocator.dupe(u8, host);
    } else blk: {
        break :blk if (is_ipv6) try std.fmt.allocPrint(allocator, "[{s}]:{d}", .{ host, port }) else try std.fmt.allocPrint(allocator, "{s}:{d}", .{ host, port });
    };
    return .{
        .host = host_copy,
        .host_header = host_header,
        .path = path,
        .port = port,
        .use_tls = use_tls,
    };
}

pub fn validateHttpPingTargetForTest(allocator: std.mem.Allocator, target: []const u8) !void {
    const parsed = try parseHttpPingTarget(allocator, target);
    parsed.deinit(allocator);
}

pub fn httpPing(allocator: std.mem.Allocator, addrs: []const net.Address, parsed: ParsedHttpPing) !i64 {
    const ns = try httpPingNs(allocator, addrs, parsed, ping_connect_timeout_ms);
    if (ns < 0) return -1;
    return @divFloor(ns, std.time.ns_per_ms);
}

pub fn httpPingNs(allocator: std.mem.Allocator, addrs: []const net.Address, parsed: ParsedHttpPing, timeout_ms: u64) !i64 {
    const start_ns = compat.monotonicNanoTimestamp();
    const deadline_ms = compat.monotonicMilliTimestamp() + @as(i64, @intCast(timeout_ms));
    for (addrs) |addr| {
        var conn = raw_conn.RawConn.connectResolved(allocator, addr, parsed.host, false, false, try remainingMs(deadline_ms)) catch |err| {
            if (err == error.ShutdownRequested) return err;
            continue;
        };
        defer conn.close();
        if (parsed.use_tls) {
            try conn.setReadTimeout(try remainingMs(deadline_ms));
            conn.startTls(parsed.host, false) catch |err| {
                if (err == error.ShutdownRequested) return err;
                continue;
            };
        }
        const request = try std.fmt.allocPrint(allocator, "GET {s} HTTP/1.1\r\nHost: {s}\r\nUser-Agent: komari-zig-agent\r\nConnection: close\r\n\r\n", .{ parsed.path, parsed.host_header });
        defer allocator.free(request);
        try conn.writer().writeAll(request);
        try conn.flush();
        try conn.setReadTimeout(try remainingMs(deadline_ms));
        var buf: [8192]u8 = undefined;
        const len = try http_response.readLine(conn.reader(), &buf);
        _ = try remainingMs(deadline_ms);
        const line = buf[0..len];
        if (len < 12 or !std.mem.startsWith(u8, line, "HTTP/1.")) return -1;
        if (!std.ascii.isDigit(line[7]) or line[8] != ' ') return -1;
        if (line[9] < '1' or line[9] > '5') return -1;
        if (!std.ascii.isDigit(line[10]) or !std.ascii.isDigit(line[11])) return -1;
        if (len > 12 and line[12] != ' ') return -1;
        return @intCast(@max(@as(i128, 0), compat.monotonicNanoTimestamp() - start_ns));
    }
    return error.ConnectFailed;
}
