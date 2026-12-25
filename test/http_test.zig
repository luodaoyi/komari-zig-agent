const std = @import("std");
const config = @import("config");
const http = @import("protocol_http");
const net = @import("net");
const local_http = @import("local_http.zig");

test "endpoint helpers trim slash and place token query" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    try std.testing.expectEqualStrings(
        "https://panel.example/api/clients/uploadBasicInfo?token=tok",
        try http.basicInfoUrl(allocator, "https://panel.example/", "tok"),
    );
    try std.testing.expectEqualStrings(
        "https://panel.example/api/clients/task/result?token=tok",
        try http.taskResultUrl(allocator, "https://panel.example/", "tok"),
    );
    try std.testing.expectEqualStrings(
        "https://xn--bcher-kva.example:8443/api/clients/v2/rpc?token=tok",
        try http.v2RpcUrl(allocator, "https://bücher.example:8443/", "tok"),
    );
    try std.testing.expectEqualStrings(
        "https://panel.example/api/clients/register?name=host%20one",
        try http.registerUrl(allocator, "https://panel.example/", "host one"),
    );
    try std.testing.expectEqualStrings(
        "https://xn--bcher-kva.example/api/clients/register?name=a%2Fb%3Fc%3Dd",
        try http.registerUrl(allocator, "https://bücher.example/", "a/b?c=d"),
    );
}

test "websocket helpers convert scheme" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const cases = [_]struct { i32, []const u8 }{
        .{ 1, "wss://panel.example/api/clients/report?token=tok" },
        .{ 2, "wss://panel.example/api/clients/v2/rpc?token=tok" },
    };
    for (cases) |row| {
        const url = try http.reportWsUrlForProtocol(allocator, "https://panel.example/", "tok", row[0]);
        try std.testing.expectEqualStrings(row[1], url);
    }
    try std.testing.expectEqualStrings(
        "wspanel.example/api/clients/report?token=tok",
        try http.reportWsUrl(allocator, "panel.example/", "tok"),
    );
}

test "terminal websocket IDs are restricted to unreserved ASCII" {
    const allocator = std.testing.allocator;
    const endpoint = "http://bücher.example/";
    const expected_prefix = "ws://xn--bcher-kva.example/api/clients/terminal?token=tok&id=";
    const cases = [_]struct { []const u8, bool }{
        .{ "a", true },
        .{ "a" ** 256, true },
        .{ "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~", true },
        .{ "", false },
        .{ "a" ** 257, false },
        .{ "a/b", false },
        .{ "a\\b", false },
        .{ "a?b", false },
        .{ "a&b", false },
        .{ "a#b", false },
        .{ "a b", false },
        .{ "a%b", false },
        .{ "a\r\nb", false },
    };
    for (cases) |row| {
        const id, const safe = row;
        try std.testing.expectEqual(safe, http.isSafeTerminalRequestId(id));
        const result = http.terminalWsUrl(allocator, endpoint, "tok", id);
        if (safe) {
            const url = try result;
            defer allocator.free(url);
            try std.testing.expect(std.mem.startsWith(u8, url, expected_prefix));
            try std.testing.expectEqualStrings(id, url[expected_prefix.len..]);
        } else {
            try std.testing.expectError(error.InvalidTerminalRequestId, result);
        }
    }
}

test "process proxy lookup always bypasses loopback" {
    for ([_][]const u8{ "localhost", "127.0.0.1", "::1" }) |host| {
        const proxy = try http.processProxyUrl(std.testing.allocator, "https", host, 443);
        defer if (proxy) |value| std.testing.allocator.free(value);
        try std.testing.expectEqual(null, proxy);
    }
}

test "maybeGzipBorrowed borrows disabled and empty payloads without allocations" {
    const allocator = std.testing.failing_allocator;
    for ([_][]const u8{ "payload", "" }, [_]bool{ false, true }) |payload, enabled| {
        const encoded = try http.maybeGzipBorrowed(allocator, payload, enabled);
        defer encoded.deinit(allocator);
        try std.testing.expect(!encoded.owned);
        try std.testing.expect(!encoded.compressed);
        try std.testing.expectEqual(payload.ptr, encoded.body.ptr);
        try std.testing.expectEqual(payload.len, encoded.body.len);
    }
}

test "maybeGzipBorrowed round-trips gzip and frees allocations on OOM" {
    const allocator = std.testing.allocator;
    const payload = try allocator.alloc(u8, 256 * 1024);
    defer allocator.free(payload);
    var prng = std.Random.DefaultPrng.init(0);
    prng.random().bytes(payload);

    try std.testing.checkAllAllocationFailures(allocator, expectOwnedGzip, .{payload});
}

fn expectOwnedGzip(allocator: std.mem.Allocator, payload: []const u8) !void {
    const encoded = try http.maybeGzipBorrowed(allocator, payload, true);
    defer encoded.deinit(allocator);
    try std.testing.expect(encoded.owned);
    try std.testing.expect(encoded.compressed);
    try expectGzipPayload(payload, encoded.body);
}

fn expectGzipPayload(expected: []const u8, encoded: []const u8) !void {
    const allocator = std.testing.allocator;
    const flate = std.compress.flate;
    var window: [flate.max_window_len]u8 = undefined;
    var input = std.Io.Reader.fixed(encoded);
    var gzip = flate.Decompress.init(&input, .gzip, &window);
    const decoded = try gzip.reader.allocRemaining(allocator, .limited(expected.len + 1));
    defer allocator.free(decoded);
    try std.testing.expectEqualStrings(expected, decoded);
}

test "v2 RPC sends large bodies with configured compression and Cloudflare headers" {
    const allocator = std.testing.allocator;
    var params: [128 * 1024]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(0);
    prng.random().bytes(&params);
    const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    for (&params) |*byte| byte.* = alphabet[byte.* % alphabet.len];
    const payload = try std.fmt.allocPrint(
        allocator,
        "{{\"method\":\"agent.test\",\"params\":\"{s}\"}}",
        .{&params},
    );
    defer allocator.free(payload);
    const ok = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}";
    const rejected = "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    var server = try local_http.Server.start(allocator, &.{ ok, rejected });
    defer if (!server.joined) server.join() catch unreachable;
    const endpoint = try server.url(allocator, "");
    defer allocator.free(endpoint);
    var cfg = config.Config{
        .endpoint = endpoint,
        .token = "tok",
        .cf_access_client_id = "test-id",
        .cf_access_client_secret = "test-only",
        .max_retries = 0,
    };

    const body = try http.postV2Rpc(allocator, cfg, payload);
    defer allocator.free(body);
    cfg.disable_compression = true;
    const rejected_result = http.postV2Rpc(allocator, cfg, payload);

    var completed = try server.finish();
    defer completed.deinit();
    try std.testing.expectEqualStrings("{}", body);
    try std.testing.expectError(error.HttpStatusNotOk, rejected_result);
    try std.testing.expectEqual(2, completed.requests.len);
    for (completed.requests) |request| {
        try std.testing.expectEqualStrings(
            "POST /api/clients/v2/rpc?token=tok HTTP/1.1",
            request.requestLine(),
        );
        try std.testing.expectEqualStrings("test-id", request.header("CF-Access-Client-Id").?);
        try std.testing.expectEqualStrings("test-only", request.header("CF-Access-Client-Secret").?);
    }
    const compressed, const plain = completed.requests[0..2].*;
    try std.testing.expectEqualStrings("gzip", compressed.header("Content-Encoding").?);
    try std.testing.expect(compressed.body.len > 64 * 1024);
    try expectGzipPayload(payload, compressed.body);
    try std.testing.expectEqual(null, plain.header("Content-Encoding"));
    try std.testing.expectEqualStrings(payload, plain.body);
}

test "postJsonRead sends a large uncompressed body" {
    const allocator = std.testing.allocator;
    const payload = "{\"data\":\"" ++ "a" ** (64 * 1024) ++ "\"}";
    const ok = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}";
    var server = try local_http.Server.start(allocator, &.{ok});
    defer if (!server.joined) server.join() catch unreachable;

    const url = try server.url(allocator, "/upload");
    defer allocator.free(url);
    const body = try http.postJsonRead(allocator, url, payload, config.Config{ .max_retries = 0 });
    defer allocator.free(body);

    var completed = try server.finish();
    defer completed.deinit();
    try std.testing.expectEqualStrings("{}", body);
    try std.testing.expectEqual(1, completed.requests.len);
    const request = completed.requests[0];
    try std.testing.expectEqualStrings("POST /upload HTTP/1.1", request.requestLine());
    try std.testing.expectEqual(null, request.header("Content-Encoding"));
    try std.testing.expectEqualStrings(payload, request.body);
}

test "http rejects response headers larger than 64 KiB" {
    const allocator = std.testing.allocator;
    const response = "HTTP/1.1 200 OK\r\nX-Large: " ++ "a" ** (64 * 1024) ++
        "\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    var server = try local_http.Server.start(allocator, &.{response});
    defer if (!server.joined) server.join() catch unreachable;
    const url = try server.url(allocator, "/");
    defer allocator.free(url);
    try std.testing.expectError(
        error.HttpResponseTooLarge,
        http.getReadCfg(allocator, url, config.Config{ .max_retries = 0 }),
    );
    try server.join();
}

test "dashboard address family follows prefer ip version" {
    try std.testing.expectEqualStrings("any", @tagName(http.dashboardAddressFamily(config.Config{})));
    try std.testing.expectEqualStrings("ipv4", @tagName(http.dashboardAddressFamily(config.Config{ .prefer_ip_version = "4" })));
    try std.testing.expectEqualStrings("ipv6", @tagName(http.dashboardAddressFamily(config.Config{ .prefer_ip_version = "6" })));
}

test "cloudflare access headers are added when both values exist" {
    const cfg = config.Config{
        .cf_access_client_id = "id",
        .cf_access_client_secret = "secret",
    };
    var headers = http.Headers{};
    http.addCloudflareHeaders(&headers, cfg);

    try std.testing.expectEqualStrings("id", headers.cf_access_client_id.?);
    try std.testing.expectEqualStrings("secret", headers.cf_access_client_secret.?);

    var raw: [2]std.http.Header = undefined;
    const built = http.cloudflareHeaders(cfg, &raw);
    try std.testing.expectEqual(@as(usize, 2), built.len);
    try std.testing.expectEqualStrings("CF-Access-Client-Id", built[0].name);

    var missing = http.Headers{};
    http.addCloudflareHeaders(&missing, config.Config{ .cf_access_client_id = "id" });
    try std.testing.expect(missing.cf_access_client_id == null);
    try std.testing.expectEqual(@as(usize, 0), http.cloudflareHeaders(config.Config{ .cf_access_client_secret = "secret" }, &raw).len);
}

test "http client shell keeps timeout tls and retry settings" {
    const client = http.Client.init(.{
        .timeout_ms = 30000,
        .ignore_unsafe_cert = true,
        .max_retries = 3,
    });

    try std.testing.expectEqual(@as(u64, 30000), client.timeout_ms);
    try std.testing.expect(client.ignore_unsafe_cert);
    try std.testing.expectEqual(@as(u32, 3), client.max_retries);
    try std.testing.expect(client.shouldRetry(0, error.TemporaryNetworkFailure, null));
    try std.testing.expect(!client.shouldRetry(3, error.TemporaryNetworkFailure, null));
    try std.testing.expect(client.shouldRetry(0, null, 500));
    try std.testing.expect(client.shouldRetry(0, null, 204));
    try std.testing.expect(!client.shouldRetry(0, null, 200));
}

test "http timeout falls back to default when config omits it" {
    try std.testing.expectEqual(http.default_timeout_ms, http.timeoutMsForConfig(config.Config{}));
    try std.testing.expectEqual(@as(u64, 1234), http.timeoutMsForConfig(struct {
        timeout_ms: u64 = 1234,
    }{}));
}

test "bounded response writer enforces limit while writing" {
    const exact = try http.collectBoundedResponseForTest(std.testing.allocator, 4, &.{ "ab", "cd" });
    defer std.testing.allocator.free(exact);
    try std.testing.expectEqualStrings("abcd", exact);

    try std.testing.expectError(
        error.HttpResponseTooLarge,
        http.collectBoundedResponseForTest(std.testing.allocator, 4, &.{ "ab", "cde" }),
    );
    try std.testing.expectError(
        error.HttpResponseTooLarge,
        http.collectBoundedResponseForTest(std.testing.allocator, 0, &.{"x"}),
    );
}

test "CONNECT response leaves buffered TLS bytes unread" {
    const tls_bytes = "\x16\x03\x03\x00\x02\x01\x00";
    var reader: std.Io.Reader = .fixed(
        "HTTP/1.1 100 Continue\r\n\r\n" ++
            "HTTP/1.1 200 Connection Established\r\n\r\n" ++ tls_bytes,
    );

    const status = try http.response_helpers.readConnectResponseStatus(std.testing.allocator, &reader);
    try std.testing.expectEqual(@as(u16, 200), status);
    try std.testing.expectEqualSlices(u8, tls_bytes, reader.buffered());
}

test "CONNECT writes the proxy authorization header and leaves TLS bytes unread" {
    const tls_bytes = "\x16\x03\x03\x00\x02\x01\x00";
    var reader: std.Io.Reader = .fixed(
        "HTTP/1.1 100 Continue\r\n\r\n" ++
            "HTTP/1.1 200 Connection Established\r\n\r\n" ++ tls_bytes,
    );
    reader.vtable = std.Io.Reader.failing.vtable;
    var request_buf: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&request_buf);

    try http.proxy.writeConnectRequest(&writer, "example.com", 443, "Basic dXNlcjpwYXNz");
    try std.testing.expectEqualStrings(
        "CONNECT example.com:443 HTTP/1.1\r\n" ++
            "Host: example.com:443\r\n" ++
            "Proxy-Authorization: Basic dXNlcjpwYXNz\r\n\r\n",
        writer.buffered(),
    );
    try http.proxy.checkConnectResponse(std.testing.allocator, &reader);
    try std.testing.expectEqualSlices(u8, tls_bytes, reader.buffered());
}

test "CONNECT rejects a non-200 response without reading its body" {
    var reader: std.Io.Reader = .fixed(
        "HTTP/1.1 407 Proxy Authentication Required\r\nContent-Length: 10\r\n\r\n",
    );
    reader.vtable = std.Io.Reader.failing.vtable;
    try std.testing.expectError(
        error.ProxyConnectFailed,
        http.proxy.checkConnectResponse(std.testing.allocator, &reader),
    );
}

test "101 response returns an empty body without waiting for EOF" {
    const allocator = std.testing.allocator;
    var reader: std.Io.Reader = .fixed("HTTP/1.1 101 Switching Protocols\r\n\r\n");
    reader.vtable = std.Io.Reader.failing.vtable;

    const response = try http.response_helpers.readHttpResponse(allocator, &reader);
    defer response.deinit(allocator);
    try std.testing.expectEqual(@as(u16, 101), response.status);
    try std.testing.expectEqual(@as(usize, 0), response.body.len);
}

const chunked_response_without_trailer_end =
    "HTTP/1.1 200 OK\r\n" ++
    "Transfer-Encoding: Chunked\r\n" ++
    "Content-Length: 0\r\n" ++
    "\r\n" ++
    "5\r\nhello\r\n" ++
    "6\r\n world\r\n" ++
    "0\r\nX-First: one\r\nX-Second: " ++ ("a" ** 128) ++ "\r\n";

test "http reads chunked bodies before content length and drains all trailers" {
    const allocator = std.testing.allocator;
    var server = try local_http.Server.start(allocator, &.{
        chunked_response_without_trailer_end ++ "\r\n",
        chunked_response_without_trailer_end,
    });
    defer server.join() catch unreachable;
    const url = try server.url(allocator, "/");
    defer allocator.free(url);
    const cfg = config.Config{ .max_retries = 0 };

    const body = http.getReadCfg(allocator, url, cfg);
    defer if (body) |value| allocator.free(value) else |_| {};
    const truncated = http.getReadCfg(allocator, url, cfg);
    defer if (truncated) |value| allocator.free(value) else |_| {};

    try std.testing.expectEqualStrings("hello world", try body);
    try std.testing.expectError(error.EndOfStream, truncated);
}

test "http reads close-delimited responses through EOF" {
    const allocator = std.testing.allocator;
    const response = "HTTP/1.1 200 OK\r\n\r\nhello world";
    var server = try local_http.Server.start(allocator, &.{response});
    defer server.join() catch unreachable;
    const url = try server.url(allocator, "/");
    defer allocator.free(url);

    const body = try http.getReadCfg(allocator, url, config.Config{ .max_retries = 0 });
    defer allocator.free(body);
    try std.testing.expectEqualStrings("hello world", body);
}

test "streaming response writer prioritizes chunked framing, drains trailers and returns sha256" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const digest = blk: {
        var file = try tmp.dir.createFile(std.testing.io, "body", .{ .read = true });
        defer file.close(std.testing.io);
        break :blk try http.writeResponseToFileSha256ForTest(
            std.testing.allocator,
            chunked_response_without_trailer_end ++ "\r\n",
            file,
        );
    };

    var expected: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("hello world", &expected, .{});
    try std.testing.expectEqualSlices(u8, &expected, &digest);

    const body = try tmp.dir.readFileAlloc(std.testing.io, "body", std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(body);
    try std.testing.expectEqualStrings("hello world", body);

    var truncated = try tmp.dir.createFile(std.testing.io, "truncated", .{});
    defer truncated.close(std.testing.io);
    try std.testing.expectError(error.EndOfStream, http.writeResponseToFileSha256ForTest(
        std.testing.allocator,
        chunked_response_without_trailer_end,
        truncated,
    ));
}

test "buffered HTTP responses skip interim headers and retain protocol switches" {
    const allocator = std.testing.allocator;
    const ok_response = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";
    const continue_response = "HTTP/1.1 100 Continue\r\n\r\n";
    const hints_response = "HTTP/1.1 103 Early Hints\r\nLink: </style.css>; rel=preload\r\n\r\n";
    const switching_response = "HTTP/1.1 101 Switching Protocols\r\n\r\n";

    const cases = [_]struct { response: []const u8, expected: anyerror![]const u8 }{
        .{ .response = continue_response ++ ok_response, .expected = "ok" },
        .{ .response = hints_response ++ ok_response, .expected = "ok" },
        .{ .response = switching_response ++ ok_response, .expected = error.HttpStatusNotOk },
        .{ .response = (continue_response ** 9) ++ ok_response, .expected = error.InvalidHttpResponse },
        .{ .response = continue_response ++ "invalid\r\n\r\n", .expected = error.InvalidHttpResponse },
    };
    for (cases) |case| {
        var server = try local_http.Server.start(allocator, &.{case.response});
        defer server.join() catch unreachable;
        const addr = try net.parseIp("127.0.0.1", server.ctx.listener.socket.address.getPort());
        const body = http.requestReadViaAddressesForTest(allocator, &.{addr}, "/", "127.0.0.1", 5_000);
        defer if (body) |value| allocator.free(value) else |_| {};

        if (case.expected) |expected| {
            try std.testing.expectEqualStrings(expected, try body);
        } else |err| {
            try std.testing.expectError(err, body);
        }
    }
}

test "streaming HTTP response skips 100 Continue before writing and hashing the body" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const digest = blk: {
        const file = try tmp.dir.createFile(std.testing.io, "body", .{});
        defer file.close(std.testing.io);
        break :blk try http.writeResponseToFileSha256ForTest(
            allocator,
            "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok",
            file,
        );
    };
    var expected_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("ok", &expected_digest, .{});
    try std.testing.expectEqual(expected_digest, digest);

    const body = try tmp.dir.readFileAlloc(std.testing.io, "body", allocator, .limited(64));
    defer allocator.free(body);
    try std.testing.expectEqualStrings("ok", body);
}

test "buffered and streaming responses use the same body framing" {
    const cases = [_]struct {
        fields_and_body: []const u8,
        expected: anyerror![]const u8,
    }{
        .{
            .fields_and_body = "Transfer-Encoding: chunked\r\n\r\n" ++
                "2;name=value\r\nok\r\n0;end=true\r\n\r\n",
            .expected = "ok",
        },
        .{
            .fields_and_body = "Transfer-Encoding: chunked\r\n\r\n2\r\nokXX0\r\n\r\n",
            .expected = error.InvalidHttpResponse,
        },
        .{
            .fields_and_body = "Content-Length: invalid\r\n" ++
                "transfer-encoding: \t, ChUnKeD ,\t\r\n\r\n2\r\nok\r\n0\r\n\r\n",
            .expected = "ok",
        },
        .{
            .fields_and_body = "Content-Length: 2\r\ncontent-length:\t02 \r\n\r\nokextra",
            .expected = "ok",
        },
        .{ .fields_and_body = "Content-Length: 0\r\n\r\n", .expected = "" },
        .{ .fields_and_body = "X-Other: ignored\r\n\r\nok", .expected = "ok" },
        .{
            .fields_and_body = "Transfer-Encoding: gzip\r\nTransfer-Encoding: chunked\r\n\r\n",
            .expected = error.UnsupportedTransferEncoding,
        },
        .{
            .fields_and_body = "Transfer-Encoding: chunked\r\nTransfer-Encoding: gzip\r\n\r\n",
            .expected = error.UnsupportedTransferEncoding,
        },
        .{
            .fields_and_body = "Transfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n\r\n",
            .expected = error.UnsupportedTransferEncoding,
        },
        .{
            .fields_and_body = "Transfer-Encoding: gzip\r\nContent-Length: 2\r\n\r\nok",
            .expected = error.UnsupportedTransferEncoding,
        },
        .{
            .fields_and_body = "Transfer-Encoding:\r\n\r\n",
            .expected = error.UnsupportedTransferEncoding,
        },
        .{
            .fields_and_body = "Transfer-Encoding: chunked, gzip\r\n\r\n",
            .expected = error.UnsupportedTransferEncoding,
        },
        .{
            .fields_and_body = "Content-Length: 2\r\nContent-Length: 3\r\n\r\nok",
            .expected = error.InvalidHttpResponse,
        },
        .{
            .fields_and_body = "Content-Length: 2\r\nContent-Length: +2\r\n\r\nok",
            .expected = error.InvalidHttpResponse,
        },
        .{ .fields_and_body = "Content-Length: \t\r\n\r\n", .expected = error.InvalidHttpResponse },
        .{
            .fields_and_body = "Content-Length: 67108865\r\n\r\n",
            .expected = error.HttpResponseTooLarge,
        },
        .{
            .fields_and_body = "Content-Length: 18446744073709551616\r\n\r\n",
            .expected = error.HttpResponseTooLarge,
        },
        .{
            .fields_and_body = "Content-Length: 18446744073709551616\r\nContent-Length: 2\r\n\r\n",
            .expected = error.InvalidHttpResponse,
        },
    };
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    for (cases) |case| {
        const response = try std.mem.concat(allocator, u8, &.{
            "HTTP/1.1 200 OK\r\n",
            case.fields_and_body,
        });
        defer allocator.free(response);
        var server = try local_http.Server.start(allocator, &.{response});
        defer server.join() catch unreachable;
        const addr = try net.parseIp("127.0.0.1", server.ctx.listener.socket.address.getPort());
        const buffered = http.requestReadViaAddressesForTest(
            allocator,
            &.{addr},
            "/",
            "127.0.0.1",
            5_000,
        );
        defer if (buffered) |body| allocator.free(body) else |_| {};

        const file = try tmp.dir.createFile(std.testing.io, "body", .{});
        defer file.close(std.testing.io);
        const streamed = http.writeResponseToFileSha256ForTest(allocator, response, file);
        if (case.expected) |expected_body| {
            try std.testing.expectEqualStrings(expected_body, try buffered);
            var expected_digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(expected_body, &expected_digest, .{});
            try std.testing.expectEqual(expected_digest, try streamed);
        } else |expected_error| {
            try std.testing.expectError(expected_error, buffered);
            try std.testing.expectError(expected_error, streamed);
        }
    }
}

test "redirect locations resolve for release asset downloads" {
    const absolute = try http.resolveRedirectUrlForTest(
        std.testing.allocator,
        "https://github.com/o/r/releases/download/v1/a",
        "https://objects.githubusercontent.com/github-production-release-asset/x",
    );
    defer std.testing.allocator.free(absolute);
    try std.testing.expectEqualStrings("https://objects.githubusercontent.com/github-production-release-asset/x", absolute);

    const root_relative = try http.resolveRedirectUrlForTest(
        std.testing.allocator,
        "https://github.com/o/r/releases/latest/download/a",
        "/o/r/releases/download/v1/a",
    );
    defer std.testing.allocator.free(root_relative);
    try std.testing.expectEqualStrings("https://github.com/o/r/releases/download/v1/a", root_relative);
}

test "http client follows redirects when reading response bodies" {
    const responses = [_][]const u8{
        "HTTP/1.1 302 Found\r\nLocation: /final\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: 11\r\nConnection: close\r\n\r\nhello world",
    };
    var server = try local_http.Server.start(std.testing.allocator, &responses);
    defer server.join() catch unreachable;

    const url = try server.url(std.testing.allocator, "/redirect");
    defer std.testing.allocator.free(url);
    const body = try http.getReadCfg(std.testing.allocator, url, config.Config{});
    defer std.testing.allocator.free(body);

    try std.testing.expectEqualStrings("hello world", body);
}

test "http client follows redirects while streaming files and hashing" {
    const responses = [_][]const u8{
        "HTTP/1.1 302 Found\r\nLocation: /asset\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n",
    };
    var server = try local_http.Server.start(std.testing.allocator, &responses);
    defer server.join() catch unreachable;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "asset", .{ .read = true });
    defer file.close(std.testing.io);

    const url = try server.url(std.testing.allocator, "/download");
    defer std.testing.allocator.free(url);
    const digest = try http.getToFileSha256Cfg(std.testing.allocator, url, config.Config{}, file);

    var expected: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("hello world", &expected, .{});
    try std.testing.expectEqualSlices(u8, &expected, &digest);

    const body = try tmp.dir.readFileAlloc(std.testing.io, "asset", std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(body);
    try std.testing.expectEqualStrings("hello world", body);
}

test "proxy environment follows request scheme" {
    try std.testing.expectEqualStrings(
        "http://http-proxy.example:8080",
        http.proxyEnvForScheme("http", .{
            .http_proxy = "http://http-proxy.example:8080",
            .https_proxy = "http://https-proxy.example:8443",
        }).?,
    );
    try std.testing.expectEqualStrings(
        "http://https-proxy.example:8443",
        http.proxyEnvForScheme("https", .{
            .http_proxy = "http://http-proxy.example:8080",
            .https_proxy = "http://https-proxy.example:8443",
        }).?,
    );
}

test "proxy environment accepts lowercase and all proxy fallback" {
    try std.testing.expectEqualStrings(
        "http://lower-proxy.example:8080",
        http.proxyEnvForScheme("http", .{ .http_proxy_lower = "http://lower-proxy.example:8080" }).?,
    );
    try std.testing.expectEqualStrings(
        "http://all-proxy.example:8080",
        http.proxyEnvForScheme("https", .{ .all_proxy = "http://all-proxy.example:8080" }).?,
    );
    try std.testing.expectEqualStrings(
        "http://ws-proxy.example:8080",
        http.proxyEnvForScheme("ws", .{ .http_proxy = "http://ws-proxy.example:8080" }).?,
    );
    try std.testing.expectEqualStrings(
        "http://wss-proxy.example:8080",
        http.proxyEnvForScheme("wss", .{ .https_proxy = "http://wss-proxy.example:8080" }).?,
    );
    try std.testing.expectEqual(@as(?[]const u8, null), http.proxyEnvForScheme("https", .{}));
    try std.testing.expectEqual(@as(?[]const u8, null), http.proxyEnvForScheme("ftp", .{ .all_proxy = "http://all-proxy.example:8080" }));
}

test "proxy environment honors no proxy hosts" {
    const env = http.ProxyEnv{
        .http_proxy = "http://proxy.example:8080",
        .no_proxy = ".internal.example,api.example.com:8443,[2001:db8::1],10.0.0.0/8,fd00::/8",
    };

    try std.testing.expectEqual(@as(?[]const u8, null), http.proxyEnvForRequest("http", "localhost", 80, env));
    try std.testing.expectEqual(@as(?[]const u8, null), http.proxyEnvForRequest("http", "127.0.0.1", 80, env));
    try std.testing.expectEqual(@as(?[]const u8, null), http.proxyEnvForRequest("http", "::1", 80, env));
    try std.testing.expectEqual(@as(?[]const u8, null), http.proxyEnvForRequest("https", "node.internal.example", 443, env));
    try std.testing.expectEqual(@as(?[]const u8, null), http.proxyEnvForRequest("https", "api.example.com", 8443, env));
    try std.testing.expectEqual(@as(?[]const u8, null), http.proxyEnvForRequest("http", "2001:db8::1", 80, env));
    try std.testing.expectEqual(@as(?[]const u8, null), http.proxyEnvForRequest("http", "10.9.8.7", 80, env));
    try std.testing.expectEqual(@as(?[]const u8, null), http.proxyEnvForRequest("http", "fd00::1234", 80, env));
    try std.testing.expectEqualStrings(
        "http://proxy.example:8080",
        http.proxyEnvForRequest("http", "internal.example", 80, env).?,
    );
    try std.testing.expectEqualStrings(
        "http://proxy.example:8080",
        http.proxyEnvForRequest("http", "api.example.com", 443, env).?,
    );
}

test "proxy environment wildcard bypasses all proxy use" {
    try std.testing.expectEqual(@as(?[]const u8, null), http.proxyEnvForRequest("http", "example.com", 80, .{
        .http_proxy = "http://proxy.example:8080",
        .no_proxy_lower = "*",
    }));
}

test "formatHostHeader includes non-default port and brackets ipv6" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    try std.testing.expectEqualStrings("panel.example", try http.formatHostHeader(allocator, "panel.example", 443, true));
    try std.testing.expectEqualStrings("panel.example", try http.formatHostHeader(allocator, "panel.example", 80, false));
    try std.testing.expectEqualStrings("panel.example:25774", try http.formatHostHeader(allocator, "panel.example", 25774, false));
    try std.testing.expectEqualStrings("panel.example:8443", try http.formatHostHeader(allocator, "panel.example", 8443, true));
    try std.testing.expectEqualStrings("[2001:db8::1]", try http.formatHostHeader(allocator, "2001:db8::1", 443, true));
    try std.testing.expectEqualStrings("[2001:db8::1]:25774", try http.formatHostHeader(allocator, "2001:db8::1", 25774, false));
}

test "http client sends Host with non-default port" {
    const responses = [_][]const u8{
        "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok",
    };
    var server = try local_http.Server.start(std.testing.allocator, &responses);
    const url = try server.url(std.testing.allocator, "/ping");
    defer std.testing.allocator.free(url);
    const body = try http.getReadCfg(std.testing.allocator, url, config.Config{});
    defer std.testing.allocator.free(body);
    try std.testing.expectEqualStrings("ok", body);

    var finished = try server.finish();
    defer finished.deinit();
    try std.testing.expectEqual(@as(usize, 1), finished.requests.len);
    const host = finished.requests[0].header("Host") orelse return error.TestUnexpectedResult;
    // Ephemeral listen port is never 80, so Host must include :port (matches Go net/http).
    try std.testing.expect(std.mem.startsWith(u8, host, "127.0.0.1:"));
    try std.testing.expect(!std.mem.eql(u8, host, "127.0.0.1"));
}

test "http status address decision accepts redirects and rejects unauthorized" {
    try std.testing.expectEqual(http.AddressStatusDecision.accept, http.httpStatusAddressDecisionForTest(200));
    try std.testing.expectEqual(http.AddressStatusDecision.accept, http.httpStatusAddressDecisionForTest(302));
    try std.testing.expectEqual(http.AddressStatusDecision.unauthorized, http.httpStatusAddressDecisionForTest(401));
    try std.testing.expectEqual(http.AddressStatusDecision.unauthorized, http.httpStatusAddressDecisionForTest(403));
    try std.testing.expectEqual(http.AddressStatusDecision.try_next, http.httpStatusAddressDecisionForTest(404));
    try std.testing.expectEqual(http.AddressStatusDecision.try_next, http.httpStatusAddressDecisionForTest(502));
}

test "http client rotates to next address after non-200 status" {
    const bad_responses = [_][]const u8{
        "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
    };
    const good_responses = [_][]const u8{
        "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok",
    };
    var bad = try local_http.Server.start(std.testing.allocator, &bad_responses);
    defer bad.join() catch {};
    var good = try local_http.Server.start(std.testing.allocator, &good_responses);
    defer good.join() catch {};

    const bad_port = bad.ctx.listener.socket.address.getPort();
    const good_port = good.ctx.listener.socket.address.getPort();
    const addrs = [_]net.Address{
        try net.parseIp("127.0.0.1", bad_port),
        try net.parseIp("127.0.0.1", good_port),
    };

    const body = try http.requestReadViaAddressesForTest(std.testing.allocator, &addrs, "/", "127.0.0.1", 5_000);
    defer std.testing.allocator.free(body);
    try std.testing.expectEqualStrings("ok", body);
}

test "HTTP request target preserves encoded query without a fragment" {
    const allocator = std.testing.allocator;
    const uri = try std.Uri.parse("https://example.com?key=a%2Fb#section");
    const path = try http.uriPathQuery(allocator, uri);
    defer allocator.free(path);
    try std.testing.expectEqualStrings("/?key=a%2Fb", path);
}

test "HTTP proxy bypass requires a domain boundary" {
    const env: http.ProxyEnv = .{
        .https_proxy = "http://proxy.example:8080",
        .no_proxy = "example.com",
    };
    try std.testing.expect(http.proxyEnvForRequest("https", "api.example.com", 443, env) == null);
    try std.testing.expectEqualStrings(env.https_proxy.?, http.proxyEnvForRequest("https", "notexample.com", 443, env).?);
}

test "HTTP streaming response rejects truncated chunk data" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "body", .{});
    defer file.close(std.testing.io);
    try std.testing.expectError(error.EndOfStream, http.writeResponseToFileSha256ForTest(
        std.testing.allocator,
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhi",
        file,
    ));
}

test "single-address HTTP test hook releases rejected redirect responses" {
    const allocator = std.testing.allocator;
    var server = try local_http.Server.start(allocator, &.{
        "HTTP/1.1 302 Found\r\nLocation: /next\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok",
    });
    defer server.join() catch {};
    const addr = try net.parseIp("127.0.0.1", server.ctx.listener.socket.address.getPort());
    try std.testing.expectError(error.HttpStatusNotOk, http.requestReadViaAddressesForTest(
        allocator,
        &.{addr},
        "/",
        "127.0.0.1",
        5_000,
    ));
}

var tls_fail_once_calls: usize = 0;

fn failFirstRawTls(_: anytype, _: []const u8, _: bool) !void {
    tls_fail_once_calls += 1;
    if (tls_fail_once_calls == 1) return error.TlsInitializationFailed;
}

test "HTTP rotates past TLS handshake failure and sends business request once" {
    try expectHttpTlsFailover(5_000, failFirstRawTls);
}

test "HTTP failover refreshes the TCP deadline after a slow TLS failure" {
    try expectHttpTlsFailover(40, struct {
        fn handshake(stream: anytype, host: []const u8, insecure: bool) !void {
            if (tls_fail_once_calls == 0) try std.testing.io.sleep(.fromMilliseconds(60), .awake);
            try failFirstRawTls(stream, host, insecure);
        }
    }.handshake);
}

fn expectHttpTlsFailover(timeout_ms: u64, comptime handshake: anytype) !void {
    const allocator = std.testing.allocator;
    tls_fail_once_calls = 0;
    const ok = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok";
    var server = try local_http.Server.start(allocator, &.{ok});
    defer if (!server.joined) server.join() catch {};
    const port = server.ctx.listener.socket.address.getPort();
    const addr = try net.parseIp("127.0.0.1", port);
    var server_a = try local_http.Server.start(allocator, &.{});
    defer if (!server_a.joined) server_a.join() catch {};
    const addrs_two = [_]net.Address{
        try net.parseIp("127.0.0.1", server_a.ctx.listener.socket.address.getPort()),
        addr,
    };
    const body = try http.requestViaAddressesForTest(allocator, &addrs_two, "/report", "127.0.0.1", timeout_ms, "POST", .{ .prefer_ip_version = "" }, handshake);
    defer allocator.free(body);
    try std.testing.expectEqualStrings("ok", body);
    try std.testing.expectEqual(@as(usize, 2), tls_fail_once_calls);
    var finished_a = try server_a.finish();
    defer finished_a.deinit();
    var finished_b = try server.finish();
    defer finished_b.deinit();
    try std.testing.expectEqual(@as(usize, 0), finished_a.requests.len);
    try std.testing.expectEqual(@as(usize, 1), finished_b.requests.len);
}

fn dropAfterRead(listener: *std.Io.net.Server) !void {
    const io = std.testing.io;
    const stream = try listener.accept(io);
    defer stream.close(io);
    var buf: [512]u8 = undefined;
    var r = stream.reader(io, &buf);
    _ = r.interface.takeDelimiterInclusive('\n') catch {};
}

test "HTTP does not replay non-idempotent POST after request bytes are written" {
    const allocator = std.testing.allocator;
    var drop_listener = try net.initIp4(.{ 127, 0, 0, 1 }, 0).listen(std.testing.io, .{});
    defer drop_listener.deinit(std.testing.io);
    var drop_task = try std.testing.io.concurrent(dropAfterRead, .{&drop_listener});
    errdefer drop_task.cancel(std.testing.io) catch {};

    const ok = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok";
    var good = try local_http.Server.start(allocator, &.{ok});
    defer if (!good.joined) good.join() catch {};

    const addrs = [_]net.Address{
        try net.parseIp("127.0.0.1", drop_listener.socket.address.getPort()),
        try net.parseIp("127.0.0.1", good.ctx.listener.socket.address.getPort()),
    };
    const res = http.requestViaAddressesForTest(allocator, &addrs, "/submit", "127.0.0.1", 3_000, "POST", .{ .prefer_ip_version = "4" }, null);
    try std.testing.expectError(error.EndOfStream, res);
    try drop_task.await(std.testing.io);

    // Connect directly to good server to confirm it never received the replayed POST.
    const good_addr = addrs[1];
    const body = try http.requestViaAddressesForTest(allocator, &.{good_addr}, "/check", "127.0.0.1", 3_000, "GET", .{ .prefer_ip_version = "4" }, null);
    defer allocator.free(body);
    try std.testing.expectEqualStrings("ok", body);
    var done = try good.finish();
    defer done.deinit();
    try std.testing.expectEqual(@as(usize, 1), done.requests.len);
    try std.testing.expectEqualStrings("GET /check HTTP/1.1", done.requests[0].requestLine());
}

test "HTTP explicit prefer_ip_version skips non-matching address family" {
    const allocator = std.testing.allocator;
    const ok = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok";
    var server = try local_http.Server.start(allocator, &.{ok});
    defer if (!server.joined) server.join() catch {};
    const v4 = try net.parseIp("127.0.0.1", server.ctx.listener.socket.address.getPort());
    try std.testing.expectError(error.ConnectFailed, http.requestViaAddressesForTest(allocator, &.{v4}, "/", "127.0.0.1", 2_000, "GET", .{ .prefer_ip_version = "6" }, null));
    const body = try http.requestViaAddressesForTest(allocator, &.{v4}, "/", "127.0.0.1", 2_000, "GET", .{ .prefer_ip_version = "4" }, null);
    defer allocator.free(body);
    try std.testing.expectEqualStrings("ok", body);
    try server.join();
}
