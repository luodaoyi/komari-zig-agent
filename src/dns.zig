const std = @import("std");
const builtin = @import("builtin");
const net = @import("net");
const compat = @import("compat");

const fallback_servers = [_][]const u8{
    "[2606:4700:4700::1111]:53",
    "114.114.114.114:53",
    "[2606:4700:4700::1001]:53",
    "1.1.1.1:53",
    "[2001:4860:4860::8888]:53",
    "8.8.8.8:53",
    "[2001:4860:4860::8844]:53",
    "8.8.4.4:53",
    "223.5.5.5:53",
    "119.29.29.29:53",
};

/// DNS resolution helpers with custom resolver fallback and address ordering.
pub fn normalizeDnsServer(allocator: std.mem.Allocator, input: []const u8) ![]const u8 {
    const s = std.mem.trim(u8, input, " \t\r\n");
    if (s.len == 0) return allocator.dupe(u8, "");
    if (std.mem.startsWith(u8, s, "[") and std.mem.indexOf(u8, s, "]:") != null) {
        return allocator.dupe(u8, s);
    }
    if (std.mem.count(u8, s, ":") == 1) {
        return allocator.dupe(u8, s);
    }
    if (std.mem.count(u8, s, ":") >= 2) {
        return std.fmt.allocPrint(allocator, "[{s}]:53", .{s});
    }
    return std.fmt.allocPrint(allocator, "{s}:53", .{s});
}

pub fn resolveHost(allocator: std.mem.Allocator, host: []const u8, port: u16, custom_dns: []const u8) ![]net.Address {
    return resolveHostWithTimeout(allocator, host, port, custom_dns, 0);
}

pub fn resolveHostWithTimeout(
    allocator: std.mem.Allocator,
    host: []const u8,
    port: u16,
    custom_dns: []const u8,
    timeout_ms: u64,
) ![]net.Address {
    const deadline_ms = if (builtin.os.tag != .windows and custom_dns.len != 0 and timeout_ms != 0)
        compat.monotonicMilliTimestamp() +| std.math.lossyCast(i64, timeout_ms)
    else
        null;
    return resolveHostInternal(allocator, host, port, custom_dns, deadline_ms, timeout_ms) catch |err| return switch (err) {
        error.DeadlineExpired => error.Timeout,
        else => err,
    };
}

/// The terminal caller owns cancellation for std DNS; raw custom DNS polls
/// also cap each wait by the same absolute monotonic attempt deadline.
pub fn resolveHostUntil(allocator: std.mem.Allocator, host: []const u8, port: u16, custom_dns: []const u8, deadline_ms: ?i64) ![]net.Address {
    return resolveHostInternal(allocator, host, port, custom_dns, deadline_ms, null);
}

fn resolveHostInternal(
    allocator: std.mem.Allocator,
    host: []const u8,
    port: u16,
    custom_dns: []const u8,
    deadline_ms: ?i64,
    system_timeout_ms: ?u64,
) ![]net.Address {
    try checkDeadline(deadline_ms);
    const trimmed = std.mem.trim(u8, host, "[]");
    if (net.parseIp(trimmed, port)) |addr| {
        const out = try allocator.alloc(net.Address, 1);
        out[0] = addr;
        return out;
    } else |_| {}

    if (custom_dns.len == 0 or builtin.os.tag == .windows) {
        const out = if (builtin.os.tag == .windows or system_timeout_ms == null)
            try net.resolveAll(allocator, trimmed, port)
        else
            try resolveAllInterruptibleWith(allocator, trimmed, port, system_timeout_ms.?, net.resolveAll);
        errdefer allocator.free(out);
        try checkDeadline(deadline_ms);
        sortAddresses(out);
        return out;
    }

    const normalized = try normalizeDnsServer(allocator, custom_dns);
    defer allocator.free(normalized);
    const deadline = deadline_ms orelse compat.monotonicMilliTimestamp() + 10_000;
    // Keep part of the default budget for fallback, even if resolving the
    // configured server itself is slow. Explicit caller deadlines are unchanged.
    const primary_budget_ms: ?i64 = if (deadline_ms == null) 6_000 else null;
    const fallback_budget_ms: ?i64 = if (deadline_ms == null) 1_500 else null;
    const fallback = if (builtin.is_test) testing.fallback_order else &fallback_servers;
    return resolveWithServers(allocator, trimmed, port, &.{normalized}, deadline, primary_budget_ms) catch |err| switch (err) {
        error.Canceled, error.DeadlineExpired, error.InvalidDnsName, error.ShutdownRequested => return err,
        else => resolveWithServers(allocator, trimmed, port, fallback, deadline, fallback_budget_ms),
    };
}

const Resolver = *const fn (std.mem.Allocator, []const u8, u16) anyerror![]net.Address;

const ResolveState = struct {
    const allocator = std.heap.page_allocator;

    host: []const u8,
    done: compat.Wakeup,
    // The waiter and worker each retain a reference, including after detach.
    refs: std.atomic.Value(u8) = .init(2),
    result: ?(anyerror![]net.Address) = null,

    fn run(
        state: *ResolveState,
        port: u16,
        resolver_fn: Resolver,
    ) void {
        defer state.release();
        const result = resolver_fn(allocator, state.host, port);
        state.result = result;
        state.done.signal();
    }

    fn release(state: *ResolveState) void {
        if (state.refs.fetchSub(1, .acq_rel) != 1) return;
        if (state.result) |result| {
            if (result) |addresses| allocator.free(addresses) else |_| {}
        }
        state.done.deinit();
        allocator.free(state.host);
        allocator.destroy(state);
    }
};

/// Resolves on POSIX without retaining caller memory if the wait is interrupted.
pub fn resolveAllInterruptibleWith(
    allocator: std.mem.Allocator,
    host: []const u8,
    port: u16,
    timeout_ms: u64,
    resolver_fn: Resolver,
) ![]net.Address {
    if (compat.isShutdownRequested()) return error.ShutdownRequested;
    const deadline_ms = @as(i128, compat.monotonicMilliTimestamp()) + timeout_ms;
    const page_allocator = ResolveState.allocator;
    const state, const worker = blk: {
        const state = try page_allocator.create(ResolveState);
        errdefer page_allocator.destroy(state);
        const host_copy = try page_allocator.dupe(u8, host);
        errdefer page_allocator.free(host_copy);
        const done = try compat.Wakeup.init();
        errdefer done.deinit();
        state.* = .{ .host = host_copy, .done = done };
        break :blk .{ state, try std.Thread.spawn(.{}, ResolveState.run, .{ state, port, resolver_fn }) };
    };
    defer state.release();

    {
        errdefer worker.detach();
        var fds = [_]std.posix.pollfd{
            .{ .fd = state.done.read_fd, .events = std.posix.POLL.IN, .revents = 0 },
            .{ .fd = compat.shutdownReadFd() orelse -1, .events = std.posix.POLL.IN, .revents = 0 },
        };
        while (true) {
            const remaining_ms = @max(0, deadline_ms - compat.monotonicMilliTimestamp());
            const wait_ms: i32 = if (timeout_ms == 0) -1 else @intCast(@min(remaining_ms, std.math.maxInt(i32)));
            fds[0].revents = 0;
            fds[1].revents = 0;
            const ready = try std.posix.poll(&fds, wait_ms);
            if ((fds[1].revents & std.posix.POLL.IN) != 0 or compat.isShutdownRequested())
                return error.ShutdownRequested;
            if (ready != 0 and (fds[0].revents & (std.posix.POLL.IN | std.posix.POLL.HUP)) != 0)
                break;
            if (timeout_ms != 0 and compat.monotonicMilliTimestamp() >= deadline_ms)
                return error.Timeout;
        }
    }
    worker.join();
    return allocator.dupe(net.Address, try state.result.?);
}

fn checkDeadline(deadline_ms: ?i64) !void {
    if (deadline_ms) |deadline| {
        try std.Options.debug_io.checkCancel();
        if (compat.monotonicMilliTimestamp() >= deadline) return error.DeadlineExpired;
    }
}

fn resolveWithServers(
    allocator: std.mem.Allocator,
    host: []const u8,
    port: u16,
    servers: []const []const u8,
    deadline_ms: i64,
    server_budget_ms: ?i64,
) ![]net.Address {
    for (servers) |server| {
        try checkDeadline(deadline_ms);
        const attempt_deadline = if (server_budget_ms) |budget|
            @min(deadline_ms, compat.monotonicMilliTimestamp() + budget)
        else
            deadline_ms;
        if (queryServer(allocator, server, host, port, attempt_deadline)) |addrs| {
            if (addrs.len != 0) {
                errdefer allocator.free(addrs);
                sortAddresses(addrs);
                try checkDeadline(deadline_ms);
                return addrs;
            }
            allocator.free(addrs);
        } else |err| switch (err) {
            error.DeadlineExpired => try checkDeadline(deadline_ms),
            error.Canceled, error.InvalidDnsName, error.ShutdownRequested => return err,
            else => {},
        }
    }
    try checkDeadline(deadline_ms);
    return error.DnsResolveFailed;
}

pub const testing = if (builtin.is_test) struct {
    pub var server_resolver: Resolver = net.resolveAll;
    pub var fallback_order: []const []const u8 = &fallback_servers;
} else struct {};

fn resolveServerAddress(host: []const u8, port: u16, deadline_ms: i64) !net.Address {
    if (compat.isShutdownRequested()) return error.ShutdownRequested;
    try checkDeadline(deadline_ms);

    // Preserve support for scoped IPv6 literals.
    if (net.resolveOne(host, port)) |address| return address else |err| {
        if (err == error.Canceled) return err;
    }

    const remaining_ms = deadline_ms - compat.monotonicMilliTimestamp();
    if (remaining_ms <= 0) return error.DeadlineExpired;
    const timeout_ms: u64 = @intCast(remaining_ms);
    const allocator = std.heap.page_allocator;
    const resolver = if (builtin.is_test) testing.server_resolver else net.resolveAll;
    const addresses = resolveAllInterruptibleWith(allocator, host, port, timeout_ms, resolver) catch |err| switch (err) {
        error.Timeout => return error.DeadlineExpired,
        else => return err,
    };
    defer allocator.free(addresses);
    try checkDeadline(deadline_ms);
    return addresses[0];
}

fn queryServer(allocator: std.mem.Allocator, server: []const u8, host: []const u8, port: u16, deadline_ms: i64) ![]net.Address {
    var server_addr = net.parseIpAndPort(server) catch blk: {
        const parsed = parseHostPort(server);
        break :blk resolveServerAddress(parsed.host, parsed.port, deadline_ms) catch |err| switch (err) {
            error.Canceled, error.DeadlineExpired, error.ShutdownRequested => return err,
            else => return error.DnsServerResolveFailed,
        };
    };
    try checkDeadline(deadline_ms);
    const addr_family = net.family(server_addr);
    const sock = try udpSocket(addr_family);
    defer compat.closeFd(sock);

    var out: std.ArrayList(net.Address) = .empty;
    defer out.deinit(allocator);
    try queryType(allocator, sock, &server_addr, host, port, 0x4b5a, 1, &out, deadline_ms);
    queryType(allocator, sock, &server_addr, host, port, 0x4b5b, 28, &out, deadline_ms) catch |err| {
        // A server's attempt can time out after already returning an A answer.
        if (err != error.DeadlineExpired or out.items.len == 0) return err;
    };
    return out.toOwnedSlice(allocator);
}

fn udpSocket(addr_family: std.posix.sa_family_t) !std.posix.fd_t {
    const flags = std.posix.SOCK.DGRAM | if (builtin.os.tag == .linux) std.posix.SOCK.CLOEXEC else 0;
    if (builtin.os.tag == .linux) {
        const rc = std.os.linux.socket(@intCast(addr_family), @intCast(flags), @intCast(std.posix.IPPROTO.UDP));
        return switch (compat.rawErrno(rc)) {
            .SUCCESS => @intCast(rc),
            else => |err| std.posix.unexpectedErrno(err),
        };
    }
    const rc = std.c.socket(@intCast(addr_family), @intCast(flags), @intCast(std.posix.IPPROTO.UDP));
    return switch (std.posix.errno(rc)) {
        .SUCCESS => @intCast(rc),
        else => |err| std.posix.unexpectedErrno(err),
    };
}

fn queryType(
    allocator: std.mem.Allocator,
    sock: std.posix.socket_t,
    server_addr: *const net.Address,
    host: []const u8,
    port: u16,
    id: u16,
    qtype: u16,
    out: *std.ArrayList(net.Address),
    deadline_ms: i64,
) !void {
    if (compat.isShutdownRequested()) return error.ShutdownRequested;
    try checkDeadline(deadline_ms);
    var request_buf: [512]u8 = undefined;
    const request = try buildQueryInto(&request_buf, host, id, qtype);
    const sa = net.sockAddr(server_addr.*);
    _ = try compat.sendTo(sock, request, sa.ptr(), sa.len);
    var fds = [_]std.posix.pollfd{
        .{ .fd = sock, .events = std.posix.POLL.IN, .revents = 0 },
        .{ .fd = compat.shutdownReadFd() orelse -1, .events = std.posix.POLL.IN, .revents = 0 },
    };
    const remaining_ms = deadline_ms -| compat.monotonicMilliTimestamp();
    const wait: i32 = @intCast(@max(0, @min(3000, remaining_ms)));
    const fd_count: usize = if (fds[1].fd == -1) 1 else 2;
    _ = try std.posix.poll(fds[0..fd_count], wait);
    if ((fds[1].revents & std.posix.POLL.IN) != 0 or compat.isShutdownRequested()) return error.ShutdownRequested;
    try checkDeadline(deadline_ms);
    if ((fds[0].revents & std.posix.POLL.IN) == 0) return;
    var buf: [1500]u8 = undefined;
    const n = try compat.recvFrom(sock, &buf);
    parseResponse(allocator, buf[0..n], id, port, out) catch {};
}

const HostPort = struct { host: []const u8, port: u16 };

fn parseHostPort(value: []const u8) HostPort {
    if (std.mem.startsWith(u8, value, "[")) {
        if (std.mem.indexOfScalar(u8, value, ']')) |idx| {
            const port = if (idx + 2 < value.len and value[idx + 1] == ':') std.fmt.parseInt(u16, value[idx + 2 ..], 10) catch 53 else 53;
            return .{ .host = value[1..idx], .port = port };
        }
    }
    if (std.mem.lastIndexOfScalar(u8, value, ':')) |idx| {
        if (std.mem.indexOfScalar(u8, value[0..idx], ':') == null) {
            return .{ .host = value[0..idx], .port = std.fmt.parseInt(u16, value[idx + 1 ..], 10) catch 53 };
        }
    }
    return .{ .host = value, .port = 53 };
}

pub const buildQueryIntoForTest = buildQueryInto;

fn buildQueryInto(buf: *[512]u8, host: []const u8, id: u16, qtype: u16) ![]const u8 {
    // Label lengths and the root terminator use two more bytes than the dotted input.
    if (host.len > 253) return error.InvalidDnsName;

    @memset(buf[0..12], 0);
    std.mem.writeInt(u16, buf[0..2], id, .big);
    std.mem.writeInt(u16, buf[2..4], 0x0100, .big);
    std.mem.writeInt(u16, buf[4..6], 1, .big);
    var offset: usize = 12;
    var labels = std.mem.splitScalar(u8, host, '.');
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63) return error.InvalidDnsName;
        buf[offset] = @intCast(label.len);
        offset += 1;
        @memcpy(buf[offset..][0..label.len], label);
        offset += label.len;
    }
    buf[offset] = 0;
    std.mem.writeInt(u16, buf[offset + 1 ..][0..2], qtype, .big);
    std.mem.writeInt(u16, buf[offset + 3 ..][0..2], 1, .big);
    return buf[0 .. offset + 5];
}

fn parseResponse(allocator: std.mem.Allocator, bytes: []const u8, id: u16, port: u16, out: *std.ArrayList(net.Address)) !void {
    if (bytes.len < 12 or std.mem.readInt(u16, bytes[0..2], .big) != id) return error.InvalidDnsResponse;
    const qd = std.mem.readInt(u16, bytes[4..6], .big);
    const an = std.mem.readInt(u16, bytes[6..8], .big);
    var off: usize = 12;
    var i: u16 = 0;
    while (i < qd) : (i += 1) {
        off = try skipName(bytes, off);
        if (off + 4 > bytes.len) return error.InvalidDnsResponse;
        off += 4;
    }
    i = 0;
    while (i < an) : (i += 1) {
        off = try skipName(bytes, off);
        if (off + 10 > bytes.len) return error.InvalidDnsResponse;
        const typ = std.mem.readInt(u16, bytes[off..][0..2], .big);
        const class = std.mem.readInt(u16, bytes[off + 2 ..][0..2], .big);
        const rdlen = std.mem.readInt(u16, bytes[off + 8 ..][0..2], .big);
        off += 10;
        if (off + rdlen > bytes.len) return error.InvalidDnsResponse;
        if (class == 1 and typ == 1 and rdlen == 4) {
            try out.append(allocator, net.initIp4(bytes[off..][0..4].*, port));
        } else if (class == 1 and typ == 28 and rdlen == 16) {
            try out.append(allocator, net.initIp6(bytes[off..][0..16].*, port, 0, 0));
        }
        off += rdlen;
    }
}

fn skipName(bytes: []const u8, start: usize) !usize {
    var off = start;
    while (true) {
        if (off >= bytes.len) return error.InvalidDnsResponse;
        const len = bytes[off];
        if ((len & 0xc0) == 0xc0) {
            if (off + 2 > bytes.len) return error.InvalidDnsResponse;
            return off + 2;
        }
        off += 1;
        if (len == 0) return off;
        off += len;
        if (off > bytes.len) return error.InvalidDnsResponse;
    }
}

fn sortAddresses(addrs: []net.Address) void {
    const prefer_v4 = preferIPv4First();
    var insert: usize = 0;
    for (addrs, 0..) |addr, i| {
        const preferred = if (prefer_v4) net.isIpv4(addr) else !net.isIpv4(addr);
        if (!preferred) continue;
        if (i != insert) {
            var j = i;
            while (j > insert) : (j -= 1) addrs[j] = addrs[j - 1];
            addrs[insert] = addr;
        }
        insert += 1;
    }
}

fn preferIPv4First() bool {
    return switch (builtin.os.tag) {
        .linux => hasLinuxIPv4Route(),
        else => true,
    };
}

fn hasLinuxIPv4Route() bool {
    const file = compat.openFile("/proc/net/route", .{}) catch return true;
    defer file.close(std.Options.debug_io);
    var buf: [8192]u8 = undefined;
    const n = compat.readAll(file, &buf) catch return true;
    var lines = std.mem.splitScalar(u8, buf[0..n], '\n');
    _ = lines.next();
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t\r\n");
        const iface = fields.next() orelse continue;
        if (std.mem.eql(u8, iface, "lo")) continue;
        _ = fields.next() orelse continue;
        _ = fields.next() orelse continue;
        const flags_hex = fields.next() orelse continue;
        const flags = std.fmt.parseInt(u32, flags_hex, 16) catch continue;
        if ((flags & 0x1) != 0) return true;
    }
    return false;
}
