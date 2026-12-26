//! Loopback integration coverage for HTTP, updates, DNS, and compatibility I/O.
const std = @import("std");
const builtin = @import("builtin");
const update = @import("update");
const http = update.http_for_test;
const raw_conn = http.raw_conn_for_test;
const dns = @import("dns");
const net = @import("net");
const compat = @import("compat");
const config = update.config_for_test;

const a = std.testing.allocator;
const io = std.Options.debug_io;
const timeout_ms: u64 = 5_000;
const payload = "loopback update payload\n";
const ok = "HTTP/1.1 200 OK\r\nContent-Length: 24\r\nConnection: close\r\n\r\n" ++ payload;
const redirect = "HTTP/1.1 302 Found\r\nLocation: /payload\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";

// Poll bounds accept; socket and stream deadlines bound reads and writes.
// The caller keeps this context at a stable address until the worker joins.
const HttpServer = struct {
    listener: std.Io.net.Server,
    responses: []const []const u8,
    accept_timeout_ms: i32 = 10_000,
    thread: ?std.Thread = null,
    failure: ?anyerror = null,
    requests: usize = 0,

    fn init(responses: []const []const u8) !HttpServer {
        if (builtin.os.tag == .windows) return error.SkipZigTest;
        const address = net.initIp4(.{ 127, 0, 0, 1 }, 0);
        var listener = try address.listen(io, .{ .reuse_address = true });
        errdefer listener.deinit(io);
        try net.setStreamTimeouts(.{ .socket = listener.socket }, 10_000);
        return .{ .listener = listener, .responses = responses };
    }

    fn start(self: *HttpServer) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn deinit(self: *HttpServer) void {
        if (self.thread) |thread| thread.join();
        self.listener.deinit(io);
    }

    fn url(self: *const HttpServer, path: []const u8) ![]u8 {
        return std.fmt.allocPrint(a, "http://127.0.0.1:{d}{s}", .{ self.listener.socket.address.getPort(), path });
    }

    fn finish(self: *HttpServer) !void {
        if (self.thread) |thread| thread.join();
        self.thread = null;
        if (self.failure) |err| return err;
        try std.testing.expectEqual(self.responses.len, self.requests);
    }

    fn run(self: *HttpServer) void {
        self.serve() catch |err| {
            self.failure = err;
        };
    }

    fn serve(self: *HttpServer) !void {
        if (builtin.os.tag == .windows) return error.SkipZigTest;
        for (self.responses) |response| {
            var fds = [_]std.posix.pollfd{.{ .fd = self.listener.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
            if (try std.posix.poll(&fds, self.accept_timeout_ms) == 0) return error.Timeout;
            const stream = try self.listener.accept(io);
            defer stream.close(io);
            try net.setStreamTimeouts(stream, timeout_ms);
            var deadline = timeout_ms;
            var buffer: [1024]u8 = undefined;
            var reader = net.readerWithTimeout(stream, &buffer, &deadline);
            var head: [4096]u8 = undefined;
            var used: usize = 0;
            while (used < head.len) {
                head[used] = try reader.interface.takeByte();
                used += 1;
                if (std.mem.endsWith(u8, head[0..used], "\r\n\r\n")) break;
            }
            if (!std.mem.endsWith(u8, head[0..used], "\r\n\r\n")) return error.HeaderTooLong;
            var writer = net.writerWithTimeout(stream, &buffer, &deadline);
            try writer.interface.writeAll(response);
            try writer.interface.flush();
            self.requests += 1;
        }
    }
};

test "coverage proxy parsing preserves encoded credentials and owns allocations" {
    const plain = try http.parseProxyUrlForTest(a, "proxy.example.com:8080");
    defer plain.deinit(a);
    try std.testing.expectEqualStrings("proxy.example.com", plain.host);
    try std.testing.expectEqual(@as(u16, 8080), plain.port);
    try std.testing.expect(!plain.tls);
    try std.testing.expectEqual(null, plain.authorization);
    const proxy_url = try std.fmt.allocPrint(a, "http://{s}:{s}@proxy.example.com", .{ "us%65r", "p%61ss" });
    defer a.free(proxy_url);
    const authenticated = try http.parseProxyUrlForTest(a, proxy_url);
    defer authenticated.deinit(a);
    // Existing componentText passes percent-encoded bytes through.
    var encoded: [64]u8 = undefined;
    const expected = std.base64.standard.Encoder.encode(&encoded, "us%65r:p%61ss");
    try std.testing.expectEqualStrings("Basic ", authenticated.authorization.?[0..6]);
    try std.testing.expectEqualStrings(expected, authenticated.authorization.?[6..]);
    try std.testing.expectEqual(@as(u16, 80), authenticated.port);
    const secure = try http.parseProxyUrlForTest(a, "https://proxy.example.com");
    defer secure.deinit(a);
    try std.testing.expect(secure.tls);
    try std.testing.expectEqual(@as(u16, 443), secure.port);
    try std.testing.expectError(error.UnsupportedProxyScheme, http.parseProxyUrlForTest(a, "socks5://proxy.example.com:1080"));
}

test "coverage NO_PROXY CIDR prefix boundaries and bracket handling" {
    const cases = [_]struct { rule: []const u8, host: []const u8, bypass: bool }{
        .{ .rule = "10.20.16.0/20", .host = "10.20.31.255", .bypass = true },
        .{ .rule = "10.20.16.0/20", .host = "10.20.32.0", .bypass = false },
        .{ .rule = "10.20.16.0/20", .host = "10.20.15.255", .bypass = false },
        .{ .rule = "10.20.30.0/24", .host = "10.20.30.99", .bypass = true },
        .{ .rule = "10.20.30.0/24", .host = "10.20.31.0", .bypass = false },
        .{ .rule = "2001:db8::/36", .host = "2001:db8:fff::1", .bypass = true },
        .{ .rule = "2001:db8::/36", .host = "2001:db8:1000::1", .bypass = false },
        .{ .rule = "[::1]:8080", .host = "::1", .bypass = true },
        .{ .rule = "[::1", .host = "example.com", .bypass = false },
        .{ .rule = "[2001:db8::1]:8080", .host = "2001:db8::1", .bypass = true },
        .{ .rule = "[2001:db8::1", .host = "2001:db8::1", .bypass = false },
    };
    for (cases) |case| {
        const result = http.proxyEnvForRequest("http", case.host, 8080, .{ .http_proxy = "http://proxy", .no_proxy = case.rule });
        if (case.bypass) try std.testing.expectEqual(null, result) else try std.testing.expectEqualStrings("http://proxy", result.?);
    }
    try std.testing.expect(http.prefixMatchesForTest(&.{ 10, 20, 16, 0 }, &.{ 10, 20, 31, 255 }, 20));
    try std.testing.expect(!http.prefixMatchesForTest(&.{ 10, 20, 16, 0 }, &.{ 10, 20, 32, 0 }, 20));
    try std.testing.expect(http.prefixMatchesForTest(&.{ 10, 20, 30, 0 }, &.{ 10, 20, 30, 255 }, 24));
    try std.testing.expect(!http.prefixMatchesForTest(&.{ 10, 20, 30, 0 }, &.{ 10, 21, 30, 0 }, 24));
    const base = try net.parseIp("2001:db8::", 0);
    const inside = try net.parseIp("2001:db8:fff::1", 0);
    const outside = try net.parseIp("2001:db8:1000::1", 0);
    try std.testing.expect(http.prefixMatchesForTest(&base.ip6.bytes, &inside.ip6.bytes, 36));
    try std.testing.expect(!http.prefixMatchesForTest(&base.ip6.bytes, &outside.ip6.bytes, 36));
    try std.testing.expectEqual(null, http.proxyEnvForRequest("ftp", "example.com", 21, .{ .all_proxy = "http://proxy" }));
}

test "coverage process proxy lookup for non-loopback when unset" {
    for ([_][]const u8{ "HTTP_PROXY", "http_proxy", "ALL_PROXY", "all_proxy" }) |name| {
        const value = compat.getEnvVarOwned(a, name) catch |err| switch (err) {
            error.EnvironmentVariableMissing => continue,
            else => return err,
        };
        defer a.free(value);
        if (value.len != 0) return error.SkipZigTest;
    }
    const result = try http.processProxyUrl(a, "http", "proxy-coverage.example", 80);
    defer if (result) |value| a.free(value);
    try std.testing.expectEqual(null, result);
}

test "coverage CONNECT request authentication and response status" {
    for ([_]?[]const u8{ null, "Basic dTpw" }) |authorization| {
        var buffer: [512]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        try http.proxy.writeConnectRequest(&writer, "example.com", 443, authorization);
        const expected = if (authorization != null)
            "CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\nProxy-Authorization: Basic dTpw\r\n\r\n"
        else
            "CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n";
        try std.testing.expectEqualStrings(expected, writer.buffered());
    }
    var good = std.Io.Reader.fixed("HTTP/1.1 200 Connection Established\r\n\r\ntunnel");
    try http.proxy.checkConnectResponse(a, &good);
    var tunnel: [6]u8 = undefined;
    try good.readSliceAll(&tunnel);
    try std.testing.expectEqualStrings("tunnel", &tunnel);
    var denied = std.Io.Reader.fixed("HTTP/1.1 407 Proxy Authentication Required\r\n\r\n");
    try std.testing.expectError(error.ProxyConnectFailed, http.proxy.checkConnectResponse(a, &denied));
}

test "coverage HTTP redirects and error statuses" {
    const cases = [_]struct { responses: []const []const u8, failure: ?anyerror = null }{
        .{ .responses = &.{ redirect, ok } },
        .{ .responses = &.{"HTTP/1.1 302 Found\r\nContent-Length: 0\r\n\r\n"}, .failure = error.HttpRedirectMissingLocation },
        .{ .responses = &([_][]const u8{redirect} ** 6), .failure = error.HttpTooManyRedirects },
        .{ .responses = &.{"HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\n\r\n"}, .failure = error.HttpUnauthorized },
        .{ .responses = &.{"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n"}, .failure = error.HttpUnauthorized },
        .{ .responses = &.{"HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\n\r\n"}, .failure = error.HttpStatusNotOk },
    };
    var cfg = config.Config{};
    cfg.max_retries = 0;
    for (cases) |case| {
        var server = try HttpServer.init(case.responses);
        defer server.deinit();
        try server.start();
        const url = try server.url("/start");
        defer a.free(url);
        if (case.failure) |err| {
            try std.testing.expectError(err, http.getReadCfg(a, url, cfg));
        } else {
            const body = try http.getReadCfg(a, url, cfg);
            defer a.free(body);
            try std.testing.expectEqualStrings(payload, body);
        }
        try server.finish();
    }
}

fn expectPayloadFile(tmp: *std.testing.TmpDir, name: []const u8, digest: [32]u8) !void {
    var expected: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(payload, &expected, .{});
    try std.testing.expectEqualSlices(u8, &expected, &digest);
    const body = try tmp.dir.readFileAlloc(io, name, a, .limited(128));
    defer a.free(body);
    try std.testing.expectEqualStrings(payload, body);
}

test "coverage HTTP file SHA256 redirects and redirect loops" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "download", .{ .read = true });
    defer file.close(io);
    var cfg = config.Config{};
    cfg.max_retries = 0;
    for ([_]bool{ false, true }) |loop| {
        const responses: []const []const u8 = if (loop) &([_][]const u8{redirect} ** 6) else &.{ redirect, ok };
        var server = try HttpServer.init(responses);
        defer server.deinit();
        try server.start();
        const url = try server.url("/start");
        defer a.free(url);
        if (loop) {
            try std.testing.expectError(error.HttpTooManyRedirects, http.getToFileSha256Cfg(a, url, cfg, file));
        } else {
            try expectPayloadFile(&tmp, "download", try http.getToFileSha256Cfg(a, url, cfg, file));
        }
        try server.finish();
    }
}

test "coverage update SemVer prerelease identifiers and metadata" {
    const pairs = [_][2][]const u8{
        .{ "1.2.3-rc.1", "1.2.3" },
        .{ "1.2.3-rc.2", "1.2.3-rc.10" },
        .{ "1.2.3-2", "1.2.3-alpha" },
        .{ "1.2.3-alpha", "1.2.3-beta" },
        .{ "1.2.3-alpha", "1.2.3-alpha.1" },
    };
    for (pairs) |pair| {
        try std.testing.expect(update.newerThan(pair[0], pair[1]));
        try std.testing.expect(!update.newerThan(pair[1], pair[0]));
    }
    try std.testing.expect(!update.newerThan("1.2.3+one", "1.2.3+two"));
    try std.testing.expect(!update.newerThan("1.2.3+two", "1.2.3+one"));
    try std.testing.expect(!update.newerThan("1.2.3-rc.2+one", "1.2.3-rc.2+two"));
}

test "coverage pending update state invalid shapes and round trip" {
    const prefix = "{\"previous_version\":\"1\",\"target_version\":\"2\",\"backup_path\":\"backup\",\"attempts\":";
    for ([_][]const u8{
        "null",                         "[]",                                                "42",                                                                         "{}",
        "{\"previous_version\":false}", "{\"previous_version\":\"1\",\"target_version\":4}", "{\"previous_version\":\"1\",\"target_version\":\"2\",\"backup_path\":null}", "{\"previous_version\":\"1\",\"target_version\":\"2\",\"backup_path\":\"backup\"}",
        prefix ++ "-1}",                prefix ++ "4294967296}",                             prefix ++ "1.5}",                                                             prefix ++ "\"0\"}",
    }) |body| try std.testing.expectError(error.InvalidPendingUpdateState, update.parsePendingState(a, body));
    const state: update.PendingUpdateState = .{ .previous_version = "v1.2.3", .target_version = "v1.2.4", .backup_path = "backup/quoted\"file", .attempts = 1 };
    const json = try update.allocPendingStateJson(a, state);
    defer a.free(json);
    const parsed = try update.parsePendingState(a, json);
    defer parsed.deinit(a);
    try std.testing.expectEqualStrings(state.previous_version, parsed.previous_version);
    try std.testing.expectEqualStrings(state.target_version, parsed.target_version);
    try std.testing.expectEqualStrings(state.backup_path, parsed.backup_path);
    try std.testing.expectEqual(state.attempts, parsed.attempts);
}

test "coverage update mirror fallback after a dead mirror" {
    var server = try HttpServer.init(&.{ok});
    server.accept_timeout_ms = 30_000;
    defer server.deinit();
    try server.start();
    const mirror = try server.url("");
    defer a.free(mirror);
    // Reserve and release an ephemeral port so the first mirror refuses connects.
    const dead = try net.initIp4(.{ 127, 0, 0, 1 }, 0).bind(io, .{ .mode = .stream });
    const dead_port = dead.address.getPort();
    dead.close(io);
    const dead_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{dead_port});
    defer a.free(dead_url);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "asset", .{ .read = true });
    defer file.close(io);
    const digest = try update.downloadGithubUrlToFileViaProxyListForTest(a, "https://github.com/example/repo/releases/download/v1/asset", file, &.{ dead_url, mirror });
    try std.testing.expect(digest != null);
    try expectPayloadFile(&tmp, "asset", digest.?);
    try server.finish();
}

test "coverage localhost resolution family mismatch and missing CA candidates" {
    const addresses = try net.resolveAll(a, "localhost", 80);
    defer a.free(addresses);
    try std.testing.expect(addresses.len >= 1);
    try std.testing.expectError(error.ConnectFailed, raw_conn.RawConn.connectWithFamily(a, "127.0.0.1", 80, false, false, "", .ipv6, timeout_ms));
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const missing = try std.fs.path.join(a, &.{ root, "absent-ca.pem" });
    defer a.free(missing);
    var bundle: std.crypto.Certificate.Bundle = .empty;
    defer bundle.deinit(a);
    try std.testing.expectError(error.FileNotFound, raw_conn.loadCaBundleFromCandidatePaths(&bundle, a, io, std.Io.Clock.real.now(io), &.{missing}, &.{}));
}

const DnsServer = struct {
    socket: std.Io.net.Socket,
    failure: ?anyerror = null,

    fn run(self: *DnsServer) void {
        self.serve() catch |err| {
            self.failure = err;
        };
    }

    fn serve(self: *DnsServer) !void {
        for (0..2) |_| {
            var buffer: [512]u8 = undefined;
            const request = try self.socket.receiveTimeout(io, &buffer, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
            const size = request.data.len;
            if (size < 16) return error.InvalidDnsQuery;
            const kind = std.mem.readInt(u16, buffer[size - 4 ..][0..2], .big);
            const answer: []const u8 = switch (kind) {
                1 => "\xc0\x0c\x00\x01\x00\x01\x00\x00\x00\x3c\x00\x04\x7f\x00\x00\x02",
                28 => "\xc0\x0c\x00\x1c\x00\x01\x00\x00\x00\x3c\x00\x10" ++ ("\x00" ** 15) ++ "\x01",
                else => return error.InvalidDnsQuery,
            };
            if (size + answer.len > buffer.len) return error.InvalidDnsQuery;
            buffer[2] = 0x81;
            buffer[3] = 0x80;
            buffer[6] = 0;
            buffer[7] = 1;
            @memcpy(buffer[size..][0..answer.len], answer);
            try self.socket.send(io, &request.from, buffer[0 .. size + answer.len]);
        }
    }
};

test "coverage custom UDP DNS compressed A AAAA and bracketed IPv6" {
    const literal = try dns.resolveHostWithTimeout(a, "[::1]", 8443, "", timeout_ms);
    defer a.free(literal);
    try std.testing.expectEqual(@as(usize, 1), literal.len);
    try std.testing.expect(net.addressEql(try net.parseIp("::1", 8443), literal[0]));
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var server: DnsServer = .{ .socket = try net.initIp4(.{ 127, 0, 0, 1 }, 0).bind(io, .{ .mode = .dgram }) };
    defer server.socket.close(io);
    try net.setStreamTimeouts(.{ .socket = server.socket }, timeout_ms);
    const thread = try std.Thread.spawn(.{}, DnsServer.run, .{&server});
    var joined = false;
    defer if (!joined) thread.join();
    const custom = try std.fmt.allocPrint(a, "127.0.0.1:{d}", .{server.socket.address.getPort()});
    defer a.free(custom);
    const addresses = try dns.resolveHostWithTimeout(a, "coverage.example", 8443, custom, timeout_ms);
    defer a.free(addresses);
    thread.join();
    joined = true;
    if (server.failure) |err| return err;
    try std.testing.expectEqual(@as(usize, 2), addresses.len);
    var found4 = false;
    var found6 = false;
    for (addresses) |address| {
        found4 = found4 or net.addressEql(address, try net.parseIp("127.0.0.2", 8443));
        found6 = found6 or net.addressEql(address, try net.parseIp("::1", 8443));
    }
    try std.testing.expect(found4 and found6);
}

test "coverage compat relative absolute filesystem helpers and writer" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const relative_dir = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer a.free(relative_dir);
    const absolute_dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(absolute_dir);
    const file = try tmp.dir.createFile(io, "content", .{});
    defer file.close(io);
    var buffer: [32]u8 = undefined;
    var writer = compat.fileWriter(file, &buffer);
    try writer.writeAll("value=");
    try writer.print("{d}\n", .{42});
    try writer.flush();
    for ([_][]const u8{ relative_dir, absolute_dir }) |directory| {
        const path = try std.fs.path.join(a, &.{ directory, "content" });
        defer a.free(path);
        const body = try compat.readFileAlloc(a, path, 64);
        defer a.free(body);
        try std.testing.expectEqualStrings("value=42\n", body);
        try std.testing.expectError(error.StreamTooLong, compat.readFileAlloc(a, path, 2));
        try std.testing.expectEqual(@as(u64, 9), (try compat.statFile(path)).size);
        const opened = try compat.openFile(path, .{});
        opened.close(io);
        var dir = try compat.openDir(directory, .{});
        dir.close(io);
        try std.testing.expectEqualStrings("value=42\n", compat.readSmallFile(path, &buffer).?);
    }
    const missing = try std.fs.path.join(a, &.{ absolute_dir, "absent" });
    defer a.free(missing);
    try std.testing.expectEqual(null, compat.readSmallFile(missing, &buffer));
}

test "coverage Linux virtual file streaming and pipe fd helpers" {
    if (builtin.os.tag == .linux) {
        const version = try compat.readFileAlloc(a, "/proc/version", 4096);
        defer a.free(version);
        try std.testing.expect(version.len > 2);
        try std.testing.expectError(error.StreamTooLong, compat.readFileAlloc(a, "/proc/version", 2));
        const fds = try compat.pipe();
        defer compat.closeFd(fds[0]);
        defer compat.closeFd(fds[1]);
        try std.testing.expectEqual(@as(usize, 4), try compat.writeFdOnce(fds[1], "pipe"));
        var buffer: [4]u8 = undefined;
        const count = std.c.read(fds[0], &buffer, buffer.len);
        try std.testing.expectEqual(@as(isize, 4), count);
        try std.testing.expectEqualStrings("pipe", &buffer);
    }
}
