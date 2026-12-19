const std = @import("std");
const types = @import("types.zig");
const http_url = @import("http/url.zig");
const http_response = @import("http/response.zig");
const builtin = @import("builtin");
const dns = @import("dns");
const raw_conn = @import("raw_conn.zig");
const net = @import("net");
const compat = @import("compat");

/// Ping task implementations for ICMP, TCP, and HTTP probes.
const ping_connect_timeout_ms: u64 = 10_000;

pub const TcpTarget = struct {
    host: []const u8,
    port: []const u8,
};

const PingKind = enum {
    tcp,
    http,
    icmp,
    icmp6,
};

pub const BurstResult = struct {
    pings: u32,
    loss: u32,
    rtts: []f64,

    pub fn deinit(self: BurstResult, allocator: std.mem.Allocator) void {
        allocator.free(self.rtts);
    }
};

const IcmpMode = enum {
    auto,
    raw,
    datagram,
};

const high_latency_threshold_ms: i64 = 1000;
const retry_drop_threshold_tcping_ms: i64 = 800;

// Concurrent ICMP tasks need unique request markers so replies are not
// accidentally consumed by a sibling socket on the same host. Keep the atomic
// counter 32-bit so cross-compiles to 32-bit targets can still use fetchAdd.
var icmp_probe_counter = std.atomic.Value(u32).init(1);

const IcmpProbeIdentity = struct {
    ident: u16,
    seq: u16,
    payload: [8]u8,
};

pub fn allocPingResultJson(allocator: std.mem.Allocator, task_id: u64, ping_type: []const u8, value: i64, finished_at: []const u8) ![]const u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    try types.writePingResultJson(&out.writer, .{
        .task_id = task_id,
        .ping_type = ping_type,
        .value = value,
        .finished_at = finished_at,
    });
    return out.toOwnedSlice();
}

pub fn measure(allocator: std.mem.Allocator, ping_type: []const u8, target: []const u8, custom_dns: []const u8) i64 {
    return measureWithIcmpMode(allocator, ping_type, target, custom_dns, .auto) catch -1;
}

pub fn measureDiagnostic(allocator: std.mem.Allocator, ping_type: []const u8, target: []const u8, custom_dns: []const u8, icmp_mode: []const u8) i64 {
    const mode = parseIcmpMode(icmp_mode) orelse .auto;
    return measureWithIcmpMode(allocator, ping_type, target, custom_dns, mode) catch -1;
}

pub const measureWithIcmpModeForTest = measureWithIcmpMode;

fn measureWithIcmpMode(allocator: std.mem.Allocator, ping_type: []const u8, target: []const u8, custom_dns: []const u8, icmp_mode: IcmpMode) error{ShutdownRequested}!i64 {
    if (compat.isShutdownRequested()) return error.ShutdownRequested;
    const kind = normalizePingType(ping_type) orelse return -1;
    const http_target = if (kind == .http)
        parseHttpPingTarget(allocator, target) catch return -1
    else
        null;
    defer if (http_target) |parsed| parsed.deinit(allocator);

    const host, const port = switch (kind) {
        .tcp => blk: {
            const parsed = parseTcpTarget(target) catch return -1;
            break :blk .{ parsed.host, std.fmt.parseInt(u16, parsed.port, 10) catch return -1 };
        },
        .http => .{ http_target.?.host, http_target.?.port },
        .icmp, .icmp6 => .{ parseHostOnly(target), @as(u16, 0) },
    };
    const addrs = dns.resolveHost(allocator, host, port, custom_dns) catch |err| {
        if (@as(anyerror, err) == error.ShutdownRequested) return error.ShutdownRequested;
        return -1;
    };
    defer allocator.free(addrs);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var samples = [_]i64{ -1, -1, -1 };
    for (&samples) |*sample| {
        if (compat.isShutdownRequested()) return error.ShutdownRequested;
        sample.* = (switch (kind) {
            .tcp => tcpPing(addrs),
            .http => httpPing(arena.allocator(), addrs, http_target.?),
            .icmp, .icmp6 => icmpPing(addrs, icmp_mode),
        }) catch |err| switch (err) {
            error.ShutdownRequested => return error.ShutdownRequested,
            else => -1,
        };
        // Reset still clears the arena when retaining capacity fails.
        _ = arena.reset(.{ .retain_with_limit = 16 * 1024 });
    }

    return selectLatencyFromSamples(kind, &samples);
}

pub fn measureBurstMs(
    allocator: std.mem.Allocator,
    probe_type: []const u8,
    host_raw: []const u8,
    port_override: u16,
    pings_count: u32,
    ping_interval_ms: u64,
    timeout_ms: u64,
    custom_dns: []const u8,
) error{ ShutdownRequested, OutOfMemory }!BurstResult {
    if (compat.isShutdownRequested()) return error.ShutdownRequested;
    const kind = normalizePingType(probe_type) orelse .icmp;
    const total_pings: u32 = @max(1, @min(60, pings_count));
    const effective_timeout: u64 = @max(200, @min(15_000, timeout_ms));
    const interval: u64 = @min(5_000, ping_interval_ms);

    const http_target = if (kind == .http)
        parseHttpPingTarget(allocator, host_raw) catch return .{ .pings = total_pings, .loss = total_pings, .rtts = try allocator.alloc(f64, 0) }
    else
        null;
    defer if (http_target) |parsed| parsed.deinit(allocator);

    const host, const port: u16 = switch (kind) {
        .tcp => blk: {
            if (port_override != 0) {
                break :blk .{ parseHostOnly(host_raw), port_override };
            }
            const parsed = parseTcpTarget(host_raw) catch return .{ .pings = total_pings, .loss = total_pings, .rtts = try allocator.alloc(f64, 0) };
            break :blk .{ parsed.host, std.fmt.parseInt(u16, parsed.port, 10) catch 80 };
        },
        .http => .{ http_target.?.host, if (port_override != 0) port_override else http_target.?.port },
        .icmp, .icmp6 => .{ parseHostOnly(host_raw), 0 },
    };

    const resolved = dns.resolveHostWithTimeout(allocator, host, port, custom_dns, effective_timeout) catch |err| {
        if (@as(anyerror, err) == error.ShutdownRequested) return error.ShutdownRequested;
        return .{ .pings = total_pings, .loss = total_pings, .rtts = try allocator.alloc(f64, 0) };
    };
    defer allocator.free(resolved);

    const filtered = try filterAddrsForProbeKind(allocator, resolved, kind);
    defer allocator.free(filtered);
    if (filtered.len == 0) {
        return .{ .pings = total_pings, .loss = total_pings, .rtts = try allocator.alloc(f64, 0) };
    }

    var rtts = std.ArrayList(f64).empty;
    errdefer rtts.deinit(allocator);
    var loss: u32 = 0;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var idx: u32 = 0;
    while (idx < total_pings) : (idx += 1) {
        if (compat.isShutdownRequested()) return error.ShutdownRequested;
        const deadline_ms = compat.monotonicMilliTimestamp() + @as(i64, @intCast(effective_timeout));
        const ns_opt: ?i64 = switch (kind) {
            .tcp => tcpPingNs(filtered, effective_timeout) catch |err| blk: {
                if (err == error.ShutdownRequested) return error.ShutdownRequested;
                break :blk null;
            },
            .http => httpPingNs(arena.allocator(), filtered, http_target.?, effective_timeout) catch |err| blk: {
                if (err == error.ShutdownRequested) return error.ShutdownRequested;
                break :blk null;
            },
            .icmp, .icmp6 => blk: {
                const v = icmpPingAddressesNs(filtered, deadline_ms, .auto, icmpPingAddressNs) catch |err| {
                    if (err == error.ShutdownRequested) return error.ShutdownRequested;
                    break :blk null;
                };
                break :blk if (v >= 0) v else null;
            },
        };
        _ = arena.reset(.{ .retain_with_limit = 16 * 1024 });

        if (ns_opt) |ns| {
            const clamped_ns = @max(@as(i64, 0), ns);
            const hundredths = @divFloor(clamped_ns, 10_000);
            const ms_rounded = @as(f64, @floatFromInt(hundredths)) / 100.0;
            try rtts.append(allocator, ms_rounded);
        } else {
            loss += 1;
        }

        if (idx + 1 < total_pings and interval > 0) {
            if (compat.waitShutdownMs(interval)) return error.ShutdownRequested;
        }
    }

    return .{
        .pings = total_pings,
        .loss = loss,
        .rtts = try rtts.toOwnedSlice(allocator),
    };
}

fn filterAddrsForProbeKind(allocator: std.mem.Allocator, addrs: []const net.Address, kind: PingKind) ![]net.Address {
    var list = std.ArrayList(net.Address).empty;
    errdefer list.deinit(allocator);
    if (kind == .icmp6) {
        for (addrs) |a| {
            if (net.isIpv6(a)) try list.append(allocator, a);
        }
        return list.toOwnedSlice(allocator);
    }
    if (kind == .icmp) {
        for (addrs) |a| {
            if (!net.isIpv6(a)) try list.append(allocator, a);
        }
        if (list.items.len > 0) return list.toOwnedSlice(allocator);
    }
    for (addrs) |a| try list.append(allocator, a);
    return list.toOwnedSlice(allocator);
}

pub fn bestLatencyFromSamplesForTest(samples: []const i64) i64 {
    var best: ?i64 = null;
    for (samples) |value| {
        if (value >= 0) {
            best = if (best) |current| @min(current, value) else value;
        }
    }
    return best orelse -1;
}

fn selectLatencyFromSamples(kind: PingKind, samples: []const i64) i64 {
    // Match newer Go-agent behavior for tcp ping: if the first successful
    // handshake is very slow, but a retry drops by ~one SYN retransmit window,
    // treat it as failure instead of reporting a misleading low retry latency.
    if (kind == .tcp and samples.len != 0) {
        const first = samples[0];
        if (first > high_latency_threshold_ms) {
            for (samples[1..]) |value| {
                if (value >= 0 and value <= high_latency_threshold_ms and first - value > retry_drop_threshold_tcping_ms) {
                    return -1;
                }
            }
        }
    }

    return bestLatencyFromSamplesForTest(samples);
}

pub fn selectLatencyFromSamplesForTest(ping_type: []const u8, samples: []const i64) i64 {
    const kind = normalizePingType(ping_type) orelse return -1;
    return selectLatencyFromSamples(kind, samples);
}

fn parseIcmpMode(value: []const u8) ?IcmpMode {
    if (value.len == 0 or std.ascii.eqlIgnoreCase(value, "auto")) return .auto;
    if (std.ascii.eqlIgnoreCase(value, "raw") or std.ascii.eqlIgnoreCase(value, "privileged")) return .raw;
    if (std.ascii.eqlIgnoreCase(value, "datagram") or std.ascii.eqlIgnoreCase(value, "dgram") or std.ascii.eqlIgnoreCase(value, "ping_socket")) return .datagram;
    return null;
}

fn normalizePingType(ping_type: []const u8) ?PingKind {
    if (std.ascii.eqlIgnoreCase(ping_type, "tcp") or
        std.ascii.eqlIgnoreCase(ping_type, "tcp_ping") or
        std.ascii.eqlIgnoreCase(ping_type, "tcping"))
    {
        return .tcp;
    }
    if (std.ascii.eqlIgnoreCase(ping_type, "http") or
        std.ascii.eqlIgnoreCase(ping_type, "http_ping") or
        std.ascii.eqlIgnoreCase(ping_type, "httping"))
    {
        return .http;
    }
    if (std.ascii.eqlIgnoreCase(ping_type, "icmp6") or
        std.ascii.eqlIgnoreCase(ping_type, "icmpv6"))
    {
        return .icmp6;
    }
    if (std.ascii.eqlIgnoreCase(ping_type, "icmp") or
        std.ascii.eqlIgnoreCase(ping_type, "icmp_ping") or
        std.ascii.eqlIgnoreCase(ping_type, "ping"))
    {
        return .icmp;
    }
    return null;
}

pub fn normalizePingTypeForTest(ping_type: []const u8) ?[]const u8 {
    return switch (normalizePingType(ping_type) orelse return null) {
        .tcp => "tcp",
        .http => "http",
        .icmp => "icmp",
        .icmp6 => "icmp6",
    };
}

pub fn icmpChecksum(bytes: []const u8) u16 {
    var sum: u32 = 0;
    var i: usize = 0;
    while (i + 1 < bytes.len) : (i += 2) {
        sum += (@as(u32, bytes[i]) << 8) | bytes[i + 1];
    }
    if (i < bytes.len) sum += @as(u32, bytes[i]) << 8;
    while ((sum >> 16) != 0) sum = (sum & 0xffff) + (sum >> 16);
    return @as(u16, @intCast(~sum & 0xffff));
}

fn icmpProbeIdentityFromNonce(nonce: u64) IcmpProbeIdentity {
    const value = if (nonce == 0) 1 else nonce;
    var payload: [8]u8 = undefined;
    std.mem.writeInt(u64, payload[0..], value, .big);
    return .{
        .ident = @truncate(value >> 16),
        .seq = @truncate(value),
        .payload = payload,
    };
}

fn nextIcmpProbeIdentity() IcmpProbeIdentity {
    return icmpProbeIdentityFromNonce(@as(u64, icmp_probe_counter.fetchAdd(1, .monotonic)));
}

pub fn icmpProbeIdentityForTest(nonce: u64) IcmpProbeIdentity {
    return icmpProbeIdentityFromNonce(nonce);
}

fn icmpPing(addrs: []const net.Address, icmp_mode: IcmpMode) !i64 {
    const deadline_ms = compat.monotonicMilliTimestamp() + 3000;
    return icmpPingAddresses(addrs, deadline_ms, icmp_mode, icmpPingAddress);
}

pub const icmpPingAddressesForTest = icmpPingAddresses;

fn icmpPingAddresses(
    addrs: []const net.Address,
    deadline_ms: i64,
    context: anytype,
    comptime probe: anytype,
) !i64 {
    for (addrs) |addr| {
        if (compat.isShutdownRequested()) return error.ShutdownRequested;
        if (compat.monotonicMilliTimestamp() >= deadline_ms) return error.Timeout;
        const latency: anyerror!i64 = probe(addr, context, deadline_ms);
        return latency catch |err| switch (err) {
            error.ShutdownRequested => return error.ShutdownRequested,
            else => continue,
        };
    }
    return -1;
}

fn icmpPingAddressesNs(
    addrs: []const net.Address,
    deadline_ms: i64,
    context: anytype,
    comptime probe: anytype,
) !i64 {
    for (addrs) |addr| {
        if (compat.isShutdownRequested()) return error.ShutdownRequested;
        if (compat.monotonicMilliTimestamp() >= deadline_ms) return error.Timeout;
        const latency: anyerror!i64 = probe(addr, context, deadline_ms);
        return latency catch |err| switch (err) {
            error.ShutdownRequested => return error.ShutdownRequested,
            else => continue,
        };
    }
    return -1;
}

const windows = std.os.windows;

const IpOptionInformation = extern struct {
    ttl: u8,
    tos: u8,
    flags: u8,
    options_size: u8,
    options_data: ?[*]u8,
};

const ICMP_ECHO_REPLY = extern struct {
    address: u32,
    status: u32,
    round_trip_time: u32,
    data_size: u16,
    reserved: u16,
    data: ?*anyopaque,
    options: IpOptionInformation,
};

const IPV6_ADDRESS_EX = extern struct {
    port: u16 align(1),
    flowinfo: u32 align(1),
    address: [16]u8,
    scope_id: u32 align(1),
};

const ICMPV6_ECHO_REPLY = extern struct {
    address: IPV6_ADDRESS_EX,
    // IPExport.h packs the address to 26 bytes and aligns Status to 4 bytes.
    padding: [2]u8,
    status: u32 align(1),
    round_trip_time: u32 align(1),
};

const IoStatusBlock = extern struct {
    status_or_pointer: usize,
    information: usize,
};

comptime {
    std.debug.assert(@sizeOf(IPV6_ADDRESS_EX) == 26);
    std.debug.assert(@offsetOf(ICMPV6_ECHO_REPLY, "status") == 28);
    std.debug.assert(@sizeOf(ICMPV6_ECHO_REPLY) == 36);
}

extern "iphlpapi" fn IcmpCreateFile() callconv(.winapi) windows.HANDLE;
extern "iphlpapi" fn Icmp6CreateFile() callconv(.winapi) windows.HANDLE;
extern "iphlpapi" fn IcmpCloseHandle(handle: windows.HANDLE) callconv(.winapi) windows.BOOL;
extern "iphlpapi" fn IcmpSendEcho(
    handle: windows.HANDLE,
    destination: u32,
    request: [*]const u8,
    request_size: u16,
    options: ?*const IpOptionInformation,
    reply: [*]u8,
    reply_size: u32,
    timeout_ms: u32,
) callconv(.winapi) u32;
extern "iphlpapi" fn Icmp6SendEcho2(
    handle: windows.HANDLE,
    event: ?windows.HANDLE,
    apc_routine: ?*const anyopaque,
    apc_context: ?*anyopaque,
    source: *const std.posix.sockaddr.in6,
    destination: *const std.posix.sockaddr.in6,
    request: [*]const u8,
    request_size: u16,
    options: ?*const IpOptionInformation,
    reply: [*]u8,
    reply_size: u32,
    timeout_ms: u32,
) callconv(.winapi) u32;

pub const parseWindowsIcmp4ReplyForTest = parseWindowsIcmp4Reply;
pub const parseWindowsIcmp6ReplyForTest = parseWindowsIcmp6Reply;
pub const windowsIcmp6ReplyBufferSizeForTest = windowsIcmp6ReplyBufferSize;

fn parseWindowsIcmp4Reply(count: u32, reply: []const u8) !i64 {
    if (count == 0 or reply.len < @sizeOf(ICMP_ECHO_REPLY)) return error.IcmpEchoFailed;
    const header: *align(1) const ICMP_ECHO_REPLY = @ptrCast(reply.ptr);
    if (header.status != 0) return error.IcmpEchoFailed;
    return @as(i64, header.round_trip_time);
}

fn parseWindowsIcmp6Reply(count: u32, reply: []const u8) !i64 {
    if (count == 0 or reply.len < @sizeOf(ICMPV6_ECHO_REPLY)) return error.IcmpEchoFailed;
    const header: *align(1) const ICMPV6_ECHO_REPLY = @ptrCast(reply.ptr);
    if (header.status != 0) return error.IcmpEchoFailed;
    return @as(i64, header.round_trip_time);
}

fn windowsIcmp6ReplyBufferSize(request_len: usize) usize {
    return @sizeOf(ICMPV6_ECHO_REPLY) + request_len + 8 + @sizeOf(IoStatusBlock);
}

fn icmpPingWindows(addr: net.Address, deadline_ms: i64) !i64 {
    const handle = if (net.isIpv6(addr)) Icmp6CreateFile() else IcmpCreateFile();
    if (handle == windows.INVALID_HANDLE_VALUE) return error.IcmpOpenFailed;
    defer {
        if (IcmpCloseHandle(handle) == .FALSE) std.log.warn("IcmpCloseHandle failed", .{});
    }

    const request = nextIcmpProbeIdentity().payload;
    const remaining_ms = deadline_ms - compat.monotonicMilliTimestamp();
    if (remaining_ms <= 0) return error.Timeout;
    const timeout_ms: u32 = @intCast(remaining_ms);
    switch (addr) {
        .ip4 => |ip| {
            var reply: [@sizeOf(ICMP_ECHO_REPLY) + request.len + 8]u8 align(@alignOf(ICMP_ECHO_REPLY)) = undefined;
            const count = IcmpSendEcho(
                handle,
                @bitCast(ip.bytes),
                &request,
                request.len,
                null,
                &reply,
                reply.len,
                timeout_ms,
            );
            return parseWindowsIcmp4Reply(count, &reply);
        },
        .ip6 => {
            const source: std.posix.sockaddr.in6 = .{
                .port = 0,
                .flowinfo = 0,
                .addr = .{0} ** 16,
                .scope_id = 0,
            };
            const socket_address = net.sockAddr(addr);
            const destination: *const std.posix.sockaddr.in6 = @ptrCast(@alignCast(socket_address.ptr()));
            var reply: [windowsIcmp6ReplyBufferSize(request.len)]u8 align(@alignOf(usize)) = undefined;
            const count = Icmp6SendEcho2(
                handle,
                null,
                null,
                null,
                &source,
                destination,
                &request,
                request.len,
                null,
                &reply,
                reply.len,
                timeout_ms,
            );
            return parseWindowsIcmp6Reply(count, &reply);
        },
    }
}

fn icmpPingAddress(addr: net.Address, icmp_mode: IcmpMode, deadline_ms: i64) !i64 {
    const ns = try icmpPingAddressNs(addr, icmp_mode, deadline_ms);
    return @divFloor(ns, std.time.ns_per_ms);
}

fn icmpPingAddressNs(addr: net.Address, icmp_mode: IcmpMode, deadline_ms: i64) !i64 {
    if (builtin.os.tag == .windows) return (try icmpPingWindows(addr, deadline_ms)) * std.time.ns_per_ms;
    if (net.isIpv6(addr)) return icmp6PingAddressNs(addr, icmp_mode, deadline_ms);
    const opened = try openIcmp4Socket(icmp_mode);
    const sock = opened.fd;
    const privileged = opened.privileged;
    defer compat.closeFd(sock);

    var packet: [16]u8 = .{0} ** 16;
    const probe = nextIcmpProbeIdentity();
    packet[0] = 8;
    packet[1] = 0;
    std.mem.writeInt(u16, packet[4..6], probe.ident, .big);
    std.mem.writeInt(u16, packet[6..8], probe.seq, .big);
    @memcpy(packet[8..16], probe.payload[0..]);
    const payload = packet[8..16];
    const csum = icmpChecksum(&packet);
    std.mem.writeInt(u16, packet[2..4], csum, .big);

    const start_ns = compat.monotonicNanoTimestamp();
    if (compat.monotonicMilliTimestamp() >= deadline_ms) return error.Timeout;
    const sa = net.sockAddr(addr);
    _ = try compat.sendTo(sock, &packet, sa.ptr(), sa.len);
    while (true) {
        try waitForIcmpReply(sock, deadline_ms);
        var buf: [1500]u8 = undefined;
        const n = try compat.recvFrom(sock, &buf);
        if (isEchoReply(buf[0..n], probe.ident, probe.seq, payload, privileged))
            return @intCast(@max(@as(i128, 0), compat.monotonicNanoTimestamp() - start_ns));
    }
}

const IcmpSocket = struct {
    fd: std.posix.fd_t,
    privileged: bool,
};

fn openIcmp4Socket(icmp_mode: IcmpMode) !IcmpSocket {
    const dgram_flags = std.posix.SOCK.DGRAM | if (builtin.os.tag == .linux) std.posix.SOCK.CLOEXEC else 0;
    const raw_flags = std.posix.SOCK.RAW | if (builtin.os.tag == .linux) std.posix.SOCK.CLOEXEC else 0;
    return switch (icmp_mode) {
        .raw => .{ .fd = try compat.socket(std.posix.AF.INET, raw_flags, std.posix.IPPROTO.ICMP), .privileged = true },
        .datagram => .{ .fd = try compat.socket(std.posix.AF.INET, dgram_flags, std.posix.IPPROTO.ICMP), .privileged = false },
        .auto => blk: {
            const raw = compat.socket(std.posix.AF.INET, raw_flags, std.posix.IPPROTO.ICMP) catch |err| switch (err) {
                error.AccessDenied => break :blk .{ .fd = try compat.socket(std.posix.AF.INET, dgram_flags, std.posix.IPPROTO.ICMP), .privileged = false },
                else => return err,
            };
            break :blk .{ .fd = raw, .privileged = true };
        },
    };
}

fn icmp6PingAddressNs(addr: net.Address, icmp_mode: IcmpMode, deadline_ms: i64) !i64 {
    const opened = try openIcmp6Socket(icmp_mode);
    const sock = opened.fd;
    const privileged = opened.privileged;
    defer compat.closeFd(sock);

    var packet: [16]u8 = .{0} ** 16;
    const probe = nextIcmpProbeIdentity();
    packet[0] = 128;
    packet[1] = 0;
    std.mem.writeInt(u16, packet[4..6], probe.ident, .big);
    std.mem.writeInt(u16, packet[6..8], probe.seq, .big);
    @memcpy(packet[8..16], probe.payload[0..]);
    const payload = packet[8..16];

    const start_ns = compat.monotonicNanoTimestamp();
    if (compat.monotonicMilliTimestamp() >= deadline_ms) return error.Timeout;
    const sa = net.sockAddr(addr);
    _ = try compat.sendTo(sock, &packet, sa.ptr(), sa.len);
    while (true) {
        try waitForIcmpReply(sock, deadline_ms);
        var buf: [1500]u8 = undefined;
        const n = try compat.recvFrom(sock, &buf);
        if (isEchoReply6(buf[0..n], probe.ident, probe.seq, payload, privileged))
            return @intCast(@max(@as(i128, 0), compat.monotonicNanoTimestamp() - start_ns));
    }
}

pub const waitForIcmpReplyForTest = waitForIcmpReply;

fn waitForIcmpReply(sock: std.posix.fd_t, deadline_ms: i64) !void {
    var fds = [_]std.posix.pollfd{
        .{ .fd = sock, .events = std.posix.POLL.IN, .revents = 0 },
        .{ .fd = compat.shutdownReadFd() orelse -1, .events = std.posix.POLL.IN, .revents = 0 },
    };
    while (true) {
        if (compat.isShutdownRequested()) return error.ShutdownRequested;
        const remaining_ms = deadline_ms - compat.monotonicMilliTimestamp();
        if (remaining_ms <= 0) return error.Timeout;
        const ready = std.posix.system.poll(&fds, fds.len, @intCast(remaining_ms));
        switch (std.posix.errno(ready)) {
            .SUCCESS => {
                if (fds[1].revents & std.posix.POLL.IN != 0 or compat.isShutdownRequested())
                    return error.ShutdownRequested;
                if (ready == 0) return error.Timeout;
                return;
            },
            .INTR => continue,
            .NOMEM => return error.SystemResources,
            else => |err| return std.posix.unexpectedErrno(err),
        }
    }
}

fn openIcmp6Socket(icmp_mode: IcmpMode) !IcmpSocket {
    const dgram_flags = std.posix.SOCK.DGRAM | if (builtin.os.tag == .linux) std.posix.SOCK.CLOEXEC else 0;
    const raw_flags = std.posix.SOCK.RAW | if (builtin.os.tag == .linux) std.posix.SOCK.CLOEXEC else 0;
    return switch (icmp_mode) {
        .raw => .{ .fd = try compat.socket(std.posix.AF.INET6, raw_flags, std.posix.IPPROTO.ICMPV6), .privileged = true },
        .datagram => .{ .fd = try compat.socket(std.posix.AF.INET6, dgram_flags, std.posix.IPPROTO.ICMPV6), .privileged = false },
        .auto => blk: {
            const raw = compat.socket(std.posix.AF.INET6, raw_flags, std.posix.IPPROTO.ICMPV6) catch |err| switch (err) {
                error.AccessDenied => break :blk .{ .fd = try compat.socket(std.posix.AF.INET6, dgram_flags, std.posix.IPPROTO.ICMPV6), .privileged = false },
                else => return err,
            };
            break :blk .{ .fd = raw, .privileged = true };
        },
    };
}

fn isEchoReply(bytes: []const u8, ident: u16, seq: u16, payload: []const u8, privileged: bool) bool {
    var off: usize = 0;
    if (bytes.len >= 20 and (bytes[0] >> 4) == 4) off = (bytes[0] & 0x0f) * 4;
    if (bytes.len < off + 8) return false;
    if (bytes[off] != 0 or bytes[off + 1] != 0) return false;
    if (privileged) {
        const got_ident = (@as(u16, bytes[off + 4]) << 8) | bytes[off + 5];
        if (got_ident != ident) return false;
    }
    const got_seq = (@as(u16, bytes[off + 6]) << 8) | bytes[off + 7];
    if (got_seq != seq) return false;
    const body = bytes[off + 8 ..];
    return body.len == payload.len and std.mem.eql(u8, body, payload);
}

fn isEchoReply6(bytes: []const u8, ident: u16, seq: u16, payload: []const u8, privileged: bool) bool {
    var off: usize = 0;
    if (bytes.len >= 40 and (bytes[0] >> 4) == 6) off = 40;
    if (bytes.len < off + 8) return false;
    if (bytes[off] != 129 or bytes[off + 1] != 0) return false;
    if (privileged) {
        const got_ident = (@as(u16, bytes[off + 4]) << 8) | bytes[off + 5];
        if (got_ident != ident) return false;
    }
    const got_seq = (@as(u16, bytes[off + 6]) << 8) | bytes[off + 7];
    if (got_seq != seq) return false;
    const body = bytes[off + 8 ..];
    return body.len == payload.len and std.mem.eql(u8, body, payload);
}

pub fn isIcmpEchoReplyForTest(bytes: []const u8, ident: u16, seq: u16, payload: []const u8, privileged: bool) bool {
    return isEchoReply(bytes, ident, seq, payload, privileged);
}

pub fn isIcmp6EchoReplyForTest(bytes: []const u8, ident: u16, seq: u16, payload: []const u8, privileged: bool) bool {
    return isEchoReply6(bytes, ident, seq, payload, privileged);
}

pub fn parseTcpTarget(target: []const u8) !TcpTarget {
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
    return std.fmt.allocPrint(allocator, "http://{s}", .{target});
}

fn tcpPing(addrs: []const net.Address) !i64 {
    const ns = try tcpPingNs(addrs, ping_connect_timeout_ms);
    return @divFloor(ns, std.time.ns_per_ms);
}

fn tcpPingNs(addrs: []const net.Address, timeout_ms: u64) !i64 {
    const start_ns = compat.monotonicNanoTimestamp();
    var last_err: ?anyerror = null;
    for (addrs) |addr| {
        const stream = net.connectWithTimeout(addr, timeout_ms) catch |err| {
            last_err = err;
            continue;
        };
        net.close(stream);
        return @intCast(@max(@as(i128, 0), compat.monotonicNanoTimestamp() - start_ns));
    }
    return last_err orelse error.ConnectFailed;
}

fn parseHostOnly(target: []const u8) []const u8 {
    if (std.mem.startsWith(u8, target, "[")) {
        if (std.mem.indexOfScalar(u8, target, ']')) |idx| return target[1..idx];
    }
    if (std.mem.lastIndexOfScalar(u8, target, ':')) |idx| {
        if (std.mem.indexOfScalar(u8, target[0..idx], ':') == null) return target[0..idx];
    }
    return target;
}

const ParsedHttpPing = struct {
    host: []const u8,
    host_header: []const u8,
    path: []const u8,
    port: u16,
    use_tls: bool,

    fn deinit(self: ParsedHttpPing, allocator: std.mem.Allocator) void {
        allocator.free(self.host);
        allocator.free(self.host_header);
        allocator.free(self.path);
    }
};

fn isSafeHttpHeaderValue(value: []const u8) bool {
    if (value.len == 0) return false;
    for (value) |b| {
        if (b < 0x21 or b >= 0x7f) return false;
    }
    return true;
}

fn parseHttpPingTarget(allocator: std.mem.Allocator, target: []const u8) !ParsedHttpPing {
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
    const port: u16 = uri.port orelse default_port;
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

fn httpPing(allocator: std.mem.Allocator, addrs: []const net.Address, parsed: ParsedHttpPing) !i64 {
    const ns = try httpPingNs(allocator, addrs, parsed, ping_connect_timeout_ms);
    if (ns < 0) return -1;
    return @divFloor(ns, std.time.ns_per_ms);
}

fn httpPingNs(allocator: std.mem.Allocator, addrs: []const net.Address, parsed: ParsedHttpPing, timeout_ms: u64) !i64 {
    const start_ns = compat.monotonicNanoTimestamp();
    for (addrs) |addr| {
        var conn = raw_conn.RawConn.connectResolved(allocator, addr, parsed.host, parsed.use_tls, false, timeout_ms) catch continue;
        defer conn.close();
        const request = try std.fmt.allocPrint(allocator, "GET {s} HTTP/1.1\r\nHost: {s}\r\nUser-Agent: komari-zig-agent\r\nConnection: close\r\n\r\n", .{ parsed.path, parsed.host_header });
        defer allocator.free(request);
        try conn.writer().writeAll(request);
        try conn.flush();
        var buf: [8192]u8 = undefined;
        const len = try http_response.readLine(conn.reader(), &buf);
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
