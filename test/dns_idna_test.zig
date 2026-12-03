const std = @import("std");
const builtin = @import("builtin");
const compat = @import("compat");
const dns = @import("dns");
const idna = @import("idna");
const net = @import("net");

const allocator = std.testing.allocator;

fn resolveLiteral(worker_allocator: std.mem.Allocator, host: []const u8, port: u16) ![]net.Address {
    const address = try net.parseIp(host, port);
    return worker_allocator.dupe(net.Address, &.{address});
}

var release_timeout_resolver: std.Io.Event = .unset;
var release_shutdown_resolver: std.Io.Event = .unset;

fn resolveAfterTimeout(worker_allocator: std.mem.Allocator, host: []const u8, port: u16) ![]net.Address {
    release_timeout_resolver.waitUncancelable(std.Options.debug_io);
    return resolveLiteral(worker_allocator, host, port);
}

fn resolveAfterShutdown(worker_allocator: std.mem.Allocator, host: []const u8, port: u16) ![]net.Address {
    compat.notifyShutdownFromSignal();
    release_shutdown_resolver.waitUncancelable(std.Options.debug_io);
    return resolveLiteral(worker_allocator, host, port);
}

test "interruptible DNS copies worker results and propagates resolver errors" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const expected = try net.parseIp("192.0.2.1", 8443);
    const addresses = try dns.resolveAllInterruptibleWith(allocator, "192.0.2.1", 8443, 0, resolveLiteral);
    defer allocator.free(addresses);
    try std.testing.expectEqual(1, addresses.len);
    try std.testing.expect(expected.eql(&addresses[0]));

    try std.testing.expectError(
        error.ParseFailed,
        dns.resolveAllInterruptibleWith(allocator, "", 8443, 0, resolveLiteral),
    );
}

test "interruptible DNS returns on timeout while the resolver is blocked" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    release_timeout_resolver.reset();
    defer release_timeout_resolver.set(std.Options.debug_io);
    try std.testing.expectError(
        error.Timeout,
        dns.resolveAllInterruptibleWith(allocator, "192.0.2.1", 8443, 10, resolveAfterTimeout),
    );
}

test "interruptible DNS wakes on shutdown while the resolver is blocked" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    try compat.initShutdownSignal();
    defer compat.resetShutdownSignalForTest();
    release_shutdown_resolver.reset();
    defer release_shutdown_resolver.set(std.Options.debug_io);

    const start_ms = compat.monotonicMilliTimestamp();
    try std.testing.expectError(
        error.ShutdownRequested,
        dns.resolveAllInterruptibleWith(allocator, "192.0.2.1", 8443, 5_000, resolveAfterShutdown),
    );
    try std.testing.expect(compat.monotonicMilliTimestamp() - start_ms < 5_000);
    try std.testing.expectError(
        error.ShutdownRequested,
        dns.resolveAllInterruptibleWith(allocator, "192.0.2.1", 8443, 0, resolveLiteral),
    );
}

test "custom DNS uses the supplied deadline with a silent UDP server" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const loopback = net.initIp4(.{ 127, 0, 0, 1 }, 0);
    const socket = try loopback.bind(io, .{ .mode = .dgram });
    defer socket.close(io);
    var server_buf: [32]u8 = undefined;
    const server = try std.fmt.bufPrint(&server_buf, "127.0.0.1:{d}", .{socket.address.getPort()});
    try std.testing.expectError(
        error.Timeout,
        dns.resolveHostWithTimeout(allocator, "server.example", 8443, server, 20),
    );
}

fn requestShutdownOnQuery(fd: std.posix.fd_t, shutdown_fd: std.posix.fd_t) void {
    var fds = [_]std.posix.pollfd{
        .{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 },
        .{ .fd = shutdown_fd, .events = std.posix.POLL.IN, .revents = 0 },
    };
    _ = std.posix.poll(&fds, 5_000) catch @panic("UDP poll failed");
    if ((fds[0].revents & std.posix.POLL.IN) != 0) compat.notifyShutdownFromSignal();
}

test "custom DNS stops on shutdown without trying fallback servers" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    try compat.initShutdownSignal();
    defer compat.resetShutdownSignalForTest();

    const io = std.testing.io;
    const loopback = net.initIp4(.{ 127, 0, 0, 1 }, 0);
    const socket = try loopback.bind(io, .{ .mode = .dgram });
    defer socket.close(io);
    var server_buf: [32]u8 = undefined;
    const server = try std.fmt.bufPrint(&server_buf, "127.0.0.1:{d}", .{socket.address.getPort()});
    const shutdown_fd = compat.shutdownReadFd() orelse return error.MissingShutdownFd;
    const worker = try std.Thread.spawn(.{}, requestShutdownOnQuery, .{ socket.handle, shutdown_fd });
    defer {
        compat.notifyShutdownFromSignal();
        worker.join();
    }
    try std.testing.expectError(
        error.ShutdownRequested,
        dns.resolveHostWithTimeout(allocator, "server.example", 8443, server, 5_000),
    );
}

var release_custom_server_resolver: std.Io.Event = .unset;

fn resolveBlockedCustomServer(_: std.mem.Allocator, host: []const u8, _: u16) ![]net.Address {
    if (std.mem.eql(u8, host, "shutdown.example")) compat.notifyShutdownFromSignal();
    release_custom_server_resolver.waitUncancelable(std.Options.debug_io);
    return error.UnknownHostName;
}

test "custom DNS hostname lookup honors the deadline and shutdown" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    try compat.initShutdownSignal();
    defer compat.resetShutdownSignalForTest();
    dns.testing.server_resolver = resolveBlockedCustomServer;
    defer dns.testing.server_resolver = net.resolveAll;
    defer release_custom_server_resolver.set(std.Options.debug_io);

    try std.testing.expectError(
        error.Timeout,
        dns.resolveHostWithTimeout(allocator, "server.example", 8443, "timeout.example:53", 20),
    );
    try std.testing.expectError(
        error.ShutdownRequested,
        dns.resolveHostWithTimeout(allocator, "server.example", 8443, "shutdown.example:53", 5_000),
    );
}

test "custom dns server normalization" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "dns.example", "dns.example:53" },
        .{ " \tdns.example:5353\r\n", "dns.example:5353" },
        .{ "192.0.2.1", "192.0.2.1:53" },
        .{ "192.0.2.1:5353", "192.0.2.1:5353" },
        .{ "2001:db8::1", "[2001:db8::1]:53" },
        .{ "[2001:db8::1]:5353", "[2001:db8::1]:5353" },
        .{ " \t\r\n", "" },
    };
    for (cases) |row| {
        const actual = try dns.normalizeDnsServer(allocator, row[0]);
        defer allocator.free(actual);
        try std.testing.expectEqualStrings(row[1], actual);
    }
}

test "literal addresses resolve before DNS and honor expired deadlines" {
    const port = 8443;
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "192.0.2.1", "192.0.2.1" },
        .{ "2001:db8::1", "2001:db8::1" },
        .{ "[2001:db8::1]", "2001:db8::1" },
    };
    for (cases) |row| {
        const expected = try std.Io.net.IpAddress.parse(row[1], port);
        const addresses = try dns.resolveHost(allocator, row[0], port, "");
        defer allocator.free(addresses);
        try std.testing.expectEqual(1, addresses.len);
        try std.testing.expect(expected.eql(&addresses[0]));

        const before_deadline = try dns.resolveHostUntil(allocator, row[0], port, "", std.math.maxInt(i64));
        defer allocator.free(before_deadline);
        try std.testing.expectEqual(1, before_deadline.len);
        try std.testing.expect(expected.eql(&before_deadline[0]));
        try std.testing.expectError(
            error.DeadlineExpired,
            dns.resolveHostUntil(allocator, row[0], port, "", std.math.minInt(i64)),
        );
    }
}

test "IDNA preserves ASCII host labels and encodes Unicode labels" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "panel.example", "panel.example" },
        .{ "PANEL.Example", "PANEL.Example" },
        .{ "bücher.Example", "xn--bcher-kva.Example" },
        .{ "xn--bcher-kva.example", "xn--bcher-kva.example" },
        .{ "", "" },
    };
    for (cases) |row| {
        const actual = try idna.convertHostToAscii(allocator, row[0]);
        defer allocator.free(actual);
        try std.testing.expectEqualStrings(row[1], actual);
    }
    try std.testing.expectError(error.InvalidUtf8, idna.convertHostToAscii(allocator, "\xff.example"));
}

test "IDNA URL conversion preserves components outside the host" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "http://PANEL.example/api?q=1#part", "http://PANEL.example/api?q=1#part" },
        .{ "http://192.0.2.1:8080", "http://192.0.2.1:8080" },
        .{ "https://[2001:db8::1]:8443/api", "https://[2001:db8::1]:8443/api" },
        .{
            "https://user:p%40ss@中文.域名.com:8443/api?q=a%2Fb#part",
            "https://user:p%40ss@xn--fiq228c.xn--eqrt2g.com:8443/api?q=a%2Fb#part",
        },
        .{ "https:///api", "https:///api" },
    };
    for (cases) |row| {
        const actual = try idna.convertUrlToAscii(allocator, row[0]);
        defer allocator.free(actual);
        try std.testing.expectEqualStrings(row[1], actual);
    }
    try std.testing.expectError(
        error.InvalidUtf8,
        idna.convertUrlToAscii(allocator, "https://\xff.example/api"),
    );
}
