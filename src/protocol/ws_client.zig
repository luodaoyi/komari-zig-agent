//! WebSocket transport, upgrade, and framing.
const net = @import("net");
const he = raw_conn.happy_eyeballs;
const std = @import("std");
const builtin = @import("builtin");
const debug = @import("debug");
const http = @import("http.zig");
const idna = @import("idna");
const raw_conn = @import("raw_conn.zig");
const compat = @import("compat");

pub const default_read_timeout_ms: u64 = 45_000;
pub const heartbeat_interval_ms: u64 = 15 * std.time.ms_per_s;

/// Websocket client, framing, and buffer-pool management for agent links.
pub const Target = struct {
    host: []const u8,
    port: u16,
    path: []const u8,
    tls: bool,
};

const codec = @import("ws_frame.zig");
pub const Frame = codec.Frame;
pub const MaskEntropyPool = codec.MaskEntropyPool;
pub const max_frame_payload_bytes = codec.max_frame_payload_bytes;
pub const writeMaskedFrameForTest = codec.writeMaskedFrame;
pub const expectedAcceptForTest = codec.expectedAccept;
pub const default_write_timeout_ms: u64 = 10_000;

/// Terminal writes have their own budget, independent of setup and reads.
pub fn writeTimeoutMsForConfig(cfg: anytype) u64 {
    if (@hasField(@TypeOf(cfg), "ws_write_timeout_ms")) return cfg.ws_write_timeout_ms;
    return default_write_timeout_ms;
}

pub const Client = struct {
    raw: ?*raw_conn.RawConn = null,
    read_pool: codec.FrameBufferPool = .{},
    write_mutex: compat.Mutex = .{},
    refs: std.atomic.Value(usize) = std.atomic.Value(usize).init(1),
    closed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    track_write: bool = false,
    write_started_tick: std.atomic.Value(u32) = .init(0),

    pub fn close(self: *Client, allocator: std.mem.Allocator) void {
        self.shutdown();
        self.release(allocator);
    }

    pub fn acquire(self: *Client) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    pub fn release(self: *Client, allocator: std.mem.Allocator) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) self.deinit(allocator);
    }

    pub fn shutdown(self: *Client) void {
        if (self.closed.swap(true, .acq_rel)) return;
        // Keep the handle valid until every in-flight reader and writer releases it.
        if (self.raw) |raw| raw.interrupt();
    }

    fn deinit(self: *Client, allocator: std.mem.Allocator) void {
        self.read_pool.deinit(allocator);
        if (self.raw) |raw| raw.close();
        allocator.destroy(self);
    }

    pub fn writeText(self: *Client, payload: []const u8) !void {
        try self.writeFrame(0x1, payload);
    }

    pub fn writeBinary(self: *Client, payload: []const u8) !void {
        try self.writeFrame(0x2, payload);
    }

    pub fn writePing(self: *Client) !void {
        try self.writeFrame(0x9, "");
    }

    pub fn isClosed(self: *const Client) bool {
        return self.closed.load(.acquire);
    }

    pub fn writeStalled(self: *const Client, now: i64, limit_ms: i64) bool {
        const started = self.write_started_tick.load(.acquire);
        return started != 0 and @as(i32, @bitCast(writeTick(now) -% started)) >= limit_ms;
    }

    pub fn writeFrame(self: *Client, opcode: u8, payload: []const u8) !void {
        self.write_mutex.lock();
        defer self.write_mutex.unlock();
        if (self.closed.load(.acquire)) return error.WebSocketClosed;
        if (self.track_write) self.write_started_tick.store(writeTick(monotonicMs()), .release);
        defer if (self.track_write) self.write_started_tick.store(0, .release);
        const raw = self.raw orelse return error.WebSocketClosed;
        try codec.writeMaskedFrame(raw.writer(), opcode, payload);
        try raw.flush();
    }

    pub fn readFrame(self: *Client, allocator: std.mem.Allocator) !Frame {
        if (self.closed.load(.acquire)) return error.WebSocketClosed;
        const raw = self.raw orelse return error.WebSocketClosed;
        return codec.readFrameFromReader(self, allocator, raw.reader());
    }

    pub fn readTextFrame(self: *Client, allocator: std.mem.Allocator) !Frame {
        while (true) {
            const frame = try self.readFrame(allocator);
            if (frame.opcode == 0x8) {
                frame.deinit(self, allocator);
                return error.WebSocketClosed;
            }
            if (frame.opcode == 0x9) {
                defer frame.deinit(self, allocator);
                try self.writeFrame(0xA, frame.payload);
                continue;
            }
            if (frame.opcode == 0xA) {
                frame.deinit(self, allocator);
                continue;
            }
            if (frame.opcode != 0x1) {
                frame.deinit(self, allocator);
                return error.UnsupportedWebSocketFrame;
            }
            return frame;
        }
    }

    pub fn setWriteTimeout(self: *Client, timeout_ms: u64) !void {
        self.write_mutex.lock();
        defer self.write_mutex.unlock();
        if (self.isClosed()) return error.WebSocketClosed;
        const raw = self.raw orelse return error.WebSocketClosed;
        try raw.setWriteTimeout(timeout_ms);
    }
};

pub fn readTimeoutMsForConfig(cfg: anytype) u64 {
    if (@hasField(@TypeOf(cfg), "ws_read_timeout_ms")) return cfg.ws_read_timeout_ms;
    return default_read_timeout_ms;
}

pub fn connect(allocator: std.mem.Allocator, url: []const u8, cfg: anytype) !*Client {
    const ascii_url = try idna.convertUrlToAscii(allocator, url);
    defer allocator.free(ascii_url);
    return connectRaw(allocator, ascii_url, cfg, null);
}

/// Race the entire terminal connection setup against one cancellable deadline.
pub fn connectTerminal(allocator: std.mem.Allocator, url: []const u8, cfg: anytype, deadline_ms: i64) !*Client {
    return connectTerminalWithIo(compat.io(), allocator, url, cfg, deadline_ms);
}

fn connectTerminalWithIo(io: std.Io, allocator: std.mem.Allocator, url: []const u8, cfg: anytype, deadline_ms: i64) !*Client {
    const Connect = struct {
        fn run(a: std.mem.Allocator, endpoint: []const u8, config: @TypeOf(cfg), deadline: i64) anyerror!*Client {
            const ascii_url = try idna.convertUrlToAscii(a, endpoint);
            defer a.free(ascii_url);
            return connectRaw(a, ascii_url, config, deadline);
        }
    };
    const Result = union(enum) { connection: anyerror!*Client, timeout: void };
    var results: [2]Result = undefined;
    var race = std.Io.Select(Result).init(io, &results);
    defer while (race.cancel()) |pending| switch (pending) {
        .connection => |outcome| if (outcome) |ws| ws.close(allocator) else |_| {},
        .timeout => {},
    };
    try checkConnectDeadline(deadline_ms);
    try race.concurrent(.timeout, sleepUntilConnectDeadline, .{deadline_ms});
    try race.concurrent(.connection, Connect.run, .{ allocator, url, cfg, deadline_ms });
    switch (try race.await()) {
        .timeout => return error.TerminalConnectDeadline,
        .connection => |outcome| {
            const ws = try outcome;
            errdefer ws.close(allocator);
            try checkConnectDeadline(deadline_ms);
            return ws;
        },
    }
}

fn sleepUntilConnectDeadline(deadline: i64) void {
    const remaining = @max(0, deadline - monotonicMs());
    std.Io.sleep(std.Options.debug_io, .fromMilliseconds(remaining), .awake) catch {};
}

fn writeTick(now: i64) u32 {
    // Reserve zero for idle; this loses at most a millisecond at wrap.
    return @truncate(@as(u64, @bitCast(now)) | 1);
}

fn monotonicMs() i64 {
    return std.Io.Timestamp.now(std.Options.debug_io, .awake).toMilliseconds();
}

fn checkConnectDeadline(deadline_ms: ?i64) !void {
    if (deadline_ms) |deadline| {
        try std.Options.debug_io.checkCancel();
        if (monotonicMs() >= deadline) return error.TerminalConnectDeadline;
    }
}

fn connectRaw(allocator: std.mem.Allocator, url: []const u8, cfg: anytype, deadline_ms: ?i64) !*Client {
    try checkConnectDeadline(deadline_ms);
    const terminal = deadline_ms != null;
    const target = try parseUrl(url);
    const scheme = if (target.tls) "wss" else "ws";
    const family = http.dashboardAddressFamily(cfg);
    // Terminal uses cancellable Zig I/O instead of platform socket timeouts.
    const connect_timeout_ms = if (terminal) 0 else http.timeoutMsForConfig(cfg);
    debug.log("websocket transport connect start host={s} port={d} tls={}", .{ target.host, target.port, target.tls });

    const proxy_url = try http.processProxyUrl(allocator, scheme, target.host, target.port);
    defer if (proxy_url) |value| allocator.free(value);
    if (proxy_url != null) {
        const raw_http = try http.connectRawHttp(allocator, scheme, target.host, target.port, target.tls, cfg.ignore_unsafe_cert, cfg.custom_dns, family, connect_timeout_ms);
        return finishConnectHandshake(allocator, url, target, cfg, raw_http, terminal);
    }

    const addrs = if (deadline_ms) |deadline|
        try raw_conn.resolveAddressesUntil(allocator, target.host, target.port, cfg.custom_dns, deadline)
    else
        try raw_conn.resolveAddresses(allocator, target.host, target.port, cfg.custom_dns);
    defer allocator.free(addrs);
    return connectOverAddresses(allocator, url, target, cfg, deadline_ms, addrs);
}

pub fn connectOverAddressesForTest(allocator: std.mem.Allocator, url: []const u8, cfg: anytype, deadline_ms: ?i64, addrs: []const net.Address) !*Client {
    return connectOverAddresses(allocator, url, try parseUrl(url), cfg, deadline_ms, addrs);
}

fn connectOverAddresses(allocator: std.mem.Allocator, url: []const u8, target: Target, cfg: anytype, deadline_ms: ?i64, addrs: []const net.Address) !*Client {
    const terminal = deadline_ms != null;
    const connect_timeout_ms = if (terminal) 0 else http.timeoutMsForConfig(cfg);
    const excluded = try allocator.alloc(bool, addrs.len);
    defer allocator.free(excluded);
    @memset(excluded, false);
    // A disabled terminal sends a single notification. Do not race or retry addresses.
    if (@hasField(@TypeOf(cfg), "disable_web_ssh") and cfg.disable_web_ssh and
        (terminal or std.mem.endsWith(u8, std.mem.sliceTo(target.path, '?'), "/api/clients/terminal")))
    {
        const family = http.dashboardAddressFamily(cfg);
        for (addrs, 0..) |addr, i| {
            if (!raw_conn.familyMatches(addr, family)) continue;
            @memset(excluded, true);
            excluded[i] = false;
            break;
        }
    }
    var last_err: ?anyerror = null;
    while (std.mem.indexOfScalar(bool, excluded, false) != null) {
        const options = he.Options{
            .deadline_ms = deadline_ms orelse he.deadlineAfter(connect_timeout_ms),
            .timeout_err = if (terminal) error.TerminalConnectDeadline else error.Timeout,
            .cancellable_io = terminal,
            .io_timeout_ms = connect_timeout_ms,
        };
        try checkConnectDeadline(deadline_ms);
        const won = he.connectDashboardTcp(allocator, addrs, excluded, http.dashboardAddressFamily(cfg), target.host, target.port, options) catch |err| {
            if (err == error.ConnectFailed) return last_err orelse err;
            return err;
        };
        he.markExcludedDuplicates(addrs, excluded, won.index);
        const conn = raw_conn.RawConn.fromConnectedStream(allocator, won.handle, target.host, target.tls, cfg.ignore_unsafe_cert, connect_timeout_ms) catch |err| {
            if (stopFailover(err)) return err;
            last_err = err;
            continue;
        };
        return finishConnectHandshake(allocator, url, target, cfg, .{ .conn = conn }, terminal) catch |err| {
            if (stopFailover(err)) return err;
            last_err = err;
            continue;
        };
    }
    return last_err orelse error.ConnectFailed;
}

fn stopFailover(err: anyerror) bool {
    return switch (err) {
        error.TerminalUpgradeRejected, error.Canceled, error.ShutdownRequested, error.OutOfMemory, error.TerminalConnectDeadline => true,
        else => false,
    };
}

fn finishConnectHandshake(allocator: std.mem.Allocator, url: []const u8, target: Target, cfg: anytype, raw_http: http.RawConnection, terminal: bool) !*Client {
    errdefer raw_http.close(allocator);
    const raw = raw_http.conn;
    debug.log("websocket transport connected host={s} port={d}", .{ target.host, target.port });
    const nonce_bytes = try codec.randomBytes(allocator, 16);
    defer allocator.free(nonce_bytes);
    const nonce = try codec.encodeBase64(allocator, nonce_bytes);
    defer allocator.free(nonce);
    var req = std.Io.Writer.Allocating.init(allocator);
    defer req.deinit();
    const request_target = if (raw_http.proxied_plain) url else target.path;
    const host_header = try http.formatHostHeader(allocator, target.host, target.port, target.tls);
    defer allocator.free(host_header);
    try req.writer.print(
        "GET {s} HTTP/1.1\r\nHost: {s}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {s}\r\nSec-WebSocket-Version: 13\r\nUser-Agent: komari-zig-agent\r\n",
        .{ request_target, host_header, nonce },
    );
    if (raw_http.proxy_authorization) |authorization| try req.writer.print("Proxy-Authorization: {s}\r\n", .{authorization});
    var cf: [2]std.http.Header = undefined;
    for (http.cloudflareHeaders(cfg, &cf)) |header| try req.writer.print("{s}: {s}\r\n", .{ header.name, header.value });
    try req.writer.writeAll("\r\n");
    const request = try req.toOwnedSlice();
    defer allocator.free(request);
    try raw.writer().writeAll(request);
    try raw.flush();
    if (!terminal) debug.log("websocket upgrade request sent", .{});
    try readHandshake(raw.reader(), nonce, allocator, terminal);
    if (terminal) {
        try raw.setWriteTimeout(writeTimeoutMsForConfig(cfg));
    } else {
        if (@hasField(@TypeOf(cfg), "ws_write_timeout_ms")) try raw.setWriteTimeout(writeTimeoutMsForConfig(cfg));
        try raw.setReadTimeout(readTimeoutMsForConfig(cfg));
        debug.log("websocket handshake accepted", .{});
    }
    const client = try allocator.create(Client);
    client.* = .{ .raw = raw, .track_write = terminal };
    if (raw_http.proxy_authorization) |authorization| allocator.free(authorization);
    return client;
}
pub fn parseUrl(url: []const u8) !Target {
    const prefix = if (std.mem.startsWith(u8, url, "wss://")) "wss://" else if (std.mem.startsWith(u8, url, "ws://")) "ws://" else return error.InvalidWebSocketUrl;
    const tls = std.mem.eql(u8, prefix, "wss://");
    const rest = url[prefix.len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return error.InvalidWebSocketUrl;
    const hostport = rest[0..slash];
    const path = rest[slash..];
    if (std.mem.startsWith(u8, hostport, "[")) {
        const close = std.mem.indexOfScalar(u8, hostport, ']') orelse return error.InvalidWebSocketUrl;
        const host = hostport[1..close];
        if (close + 1 < hostport.len) {
            if (hostport[close + 1] != ':') return error.InvalidWebSocketUrl;
            const port = try std.fmt.parseInt(u16, hostport[close + 2 ..], 10);
            return .{ .host = host, .port = port, .path = path, .tls = tls };
        }
        return .{ .host = host, .port = if (tls) 443 else 80, .path = path, .tls = tls };
    }
    if (std.mem.lastIndexOfScalar(u8, hostport, ':')) |idx| {
        if (std.mem.indexOfScalar(u8, hostport[0..idx], ':') != null) {
            return .{ .host = hostport, .port = if (tls) 443 else 80, .path = path, .tls = tls };
        }
        const port = try std.fmt.parseInt(u16, hostport[idx + 1 ..], 10);
        return .{ .host = hostport[0..idx], .port = port, .path = path, .tls = tls };
    }
    return .{ .host = hostport, .port = if (tls) 443 else 80, .path = path, .tls = tls };
}

fn readHandshake(reader: *std.Io.Reader, nonce: []const u8, allocator: std.mem.Allocator, terminal: bool) !void {
    var line: [1024]u8 = undefined;
    const n = try http.readLine(reader, &line);
    const first = line[0..n];
    if (first.len < 12 or !std.mem.startsWith(u8, first, "HTTP/1.")) return error.WebSocketHandshakeFailed;
    const code = try std.fmt.parseInt(u16, first[9..12], 10);
    if (terminal and (code == 401 or code == 403 or code == 404 or code == 410)) return error.TerminalUpgradeRejected;
    if (code != 101) return error.WebSocketHandshakeFailed;
    var accept: ?[]const u8 = null;
    defer if (accept) |value| allocator.free(value);
    while (true) {
        const len = try http.readLine(reader, &line);
        if (len == 0) break;
        const header = line[0..len];
        if (header.len >= "Sec-WebSocket-Accept:".len and std.ascii.startsWithIgnoreCase(header, "Sec-WebSocket-Accept:")) {
            if (accept != null) return error.WebSocketHandshakeFailed;
            accept = try allocator.dupe(u8, std.mem.trim(u8, header["Sec-WebSocket-Accept:".len..], " \t"));
        }
    }
    const expected = try codec.expectedAccept(allocator, nonce);
    defer allocator.free(expected);
    if (accept == null or !std.mem.eql(u8, accept.?, expected)) return error.WebSocketHandshakeFailed;
}

pub fn readHandshakeForTest(allocator: std.mem.Allocator, bytes: []const u8, nonce: []const u8) !void {
    var reader: std.Io.Reader = .fixed(bytes);
    try readHandshake(&reader, nonce, allocator, false);
}

pub fn readFrameFromBytesForTest(client: *Client, allocator: std.mem.Allocator, bytes: []const u8) !Frame {
    var reader: std.Io.Reader = .fixed(bytes);
    return codec.readFrameFromReader(client, allocator, &reader);
}

test "terminal setup deadline cancels a stalled WSS TLS handshake" {
    if (builtin.os.tag != .linux or std.http.Client.disable_tls) return error.SkipZigTest;

    const io = std.testing.io;
    var addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    var saw_hello = std.atomic.Value(bool).init(false);
    const Peer = struct {
        fn run(server: *std.Io.net.Server, hello: *std.atomic.Value(bool)) !void {
            const stream = try server.accept(std.testing.io);
            defer stream.close(std.testing.io);
            var buffer: [512]u8 = undefined;
            var reader = stream.reader(std.testing.io, &buffer);
            hello.store(try reader.interface.takeByte() == 0x16, .release);
            // Never complete TLS. A bounded setup must close the socket.
            while (reader.interface.takeByte()) |_| {} else |_| {}
        }
    };
    var peer = try io.concurrent(Peer.run, .{ &listener, &saw_hello });
    defer peer.cancel(io) catch {};
    const url = try std.fmt.allocPrint(std.testing.allocator, "wss://127.0.0.1:{d}/terminal", .{listener.socket.address.getPort()});
    defer std.testing.allocator.free(url);
    const started = monotonicMs();
    const cfg = .{
        .ignore_unsafe_cert = false,
        .custom_dns = "",
        .cf_access_client_id = "",
        .cf_access_client_secret = "",
    };
    try std.testing.expectError(error.TerminalConnectDeadline, connectTerminalWithIo(io, std.testing.allocator, url, cfg, started + 1_000));
    try std.testing.expect(saw_hello.load(.acquire));
    try std.testing.expect(monotonicMs() - started < 3_000);
}
