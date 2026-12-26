//! HTTP client entry point, request dispatch, and address failover.

const std = @import("std");
const flate = std.compress.flate;
const idna = @import("idna");
const raw_conn = @import("raw_conn.zig");
pub const raw_conn_for_test = raw_conn;
const he = raw_conn.happy_eyeballs;
const net = @import("net");
const compat = @import("compat");
const debug = @import("debug");
const dns = @import("dns");
const url_helpers = @import("http/url.zig");
pub const proxy = @import("http/proxy.zig");
pub const response_helpers = @import("http/response.zig");

pub const resolveRedirectUrlForTest = url_helpers.resolveRedirectUrlForTest;
pub const trimEndpoint = url_helpers.trimEndpoint;
pub const formatHostHeader = url_helpers.formatHostHeader;
pub const basicInfoUrl = url_helpers.basicInfoUrl;
pub const v2RpcUrl = url_helpers.v2RpcUrl;
pub const taskResultUrl = url_helpers.taskResultUrl;
pub const registerUrl = url_helpers.registerUrl;
pub const reportWsUrl = url_helpers.reportWsUrl;
pub const reportWsUrlForProtocol = url_helpers.reportWsUrlForProtocol;
pub const isSafeTerminalRequestId = url_helpers.isSafeTerminalRequestId;
pub const terminalWsUrl = url_helpers.terminalWsUrl;
pub const uriPathQuery = url_helpers.uriPathQuery;

pub const ProxyEnv = proxy.ProxyEnv;
pub const RawConnection = proxy.RawConnection;
pub const processProxyUrl = proxy.processProxyUrl;
pub const proxyEnvForScheme = proxy.proxyEnvForScheme;
pub const proxyEnvForRequest = proxy.proxyEnvForRequest;
pub const parseProxyUrlForTest = proxy.parseProxyUrlForTest;
pub const prefixMatchesForTest = proxy.prefixMatchesForTest;
pub const connectRawHttp = proxy.connectRawHttp;

pub const max_response_body_bytes = response_helpers.max_response_body_bytes;
pub const collectBoundedResponseForTest = response_helpers.collectBoundedResponseForTest;
pub const writeResponseToFileSha256ForTest = response_helpers.writeResponseToFileSha256ForTest;
pub const AddressStatusDecision = response_helpers.AddressStatusDecision;
pub const httpStatusAddressDecision = response_helpers.httpStatusAddressDecision;
pub const httpStatusAddressDecisionForTest = response_helpers.httpStatusAddressDecisionForTest;
pub const readLine = response_helpers.readLine;

const max_redirects: u32 = 5;
pub const default_timeout_ms: u64 = 30_000;

pub const Headers = struct {
    cf_access_client_id: ?[]const u8 = null,
    cf_access_client_secret: ?[]const u8 = null,
    authorization: ?[]const u8 = null,
    content_encoding: ?[]const u8 = null,
};

pub const ClientOptions = struct {
    timeout_ms: u64 = default_timeout_ms,
    ignore_unsafe_cert: bool = false,
    max_retries: u32 = 3,
};

pub const Client = struct {
    timeout_ms: u64,
    ignore_unsafe_cert: bool,
    max_retries: u32,
    proxy_url: ?[]const u8,

    pub fn init(options: ClientOptions) Client {
        return .{
            .timeout_ms = options.timeout_ms,
            .ignore_unsafe_cert = options.ignore_unsafe_cert,
            .max_retries = options.max_retries,
            .proxy_url = null,
        };
    }

    pub fn shouldRetry(self: Client, attempt: u32, err: ?anyerror, status: ?u16) bool {
        if (attempt >= self.max_retries) return false;
        if (err != null) return true;
        if (status) |code| return code != 200;
        return false;
    }
};

/// Test helper: try each address for a plain HTTP GET until 200.
pub fn requestReadViaAddressesForTest(
    allocator: std.mem.Allocator,
    addrs: []const net.Address,
    path: []const u8,
    host: []const u8,
    timeout_ms: u64,
) ![]u8 {
    return requestViaAddressesForTest(allocator, addrs, path, host, timeout_ms, "GET", .{ .prefer_ip_version = "" }, null);
}

pub fn requestViaAddressesForTest(allocator: std.mem.Allocator, addrs: []const net.Address, path: []const u8, host: []const u8, timeout_ms: u64, method: []const u8, cfg: anytype, comptime handshake: anytype) ![]u8 {
    var sent = false;
    const settings = .{ .ignore_unsafe_cert = true, .cf_access_client_id = "", .cf_access_client_secret = "" };
    const response = try requestReadOverAddresses(allocator, addrs, dashboardAddressFamily(cfg), method, path, "", "", "komari-zig-agent", .{}, @TypeOf(handshake) != @TypeOf(null), host, settings, timeout_ms, &sent, handshake);
    errdefer response.deinit(allocator);
    if (response.status != 200) return error.HttpStatusNotOk;
    return response.body;
}

fn replaySafe(method: []const u8) bool {
    return std.mem.eql(u8, method, "GET") or std.mem.eql(u8, method, "HEAD");
}

pub fn postJson(allocator: std.mem.Allocator, url: []const u8, payload: []const u8, cfg: anytype) !void {
    const body = try postJsonRead(allocator, url, payload, cfg);
    allocator.free(body);
}

pub fn postJsonRead(allocator: std.mem.Allocator, url: []const u8, payload: []const u8, cfg: anytype) ![]u8 {
    return postJsonReadAuth(allocator, url, payload, cfg, "");
}

pub fn postJsonReadAuth(allocator: std.mem.Allocator, url: []const u8, payload: []const u8, cfg: anytype, bearer_token: []const u8) ![]u8 {
    return postJsonReadAuthHeaders(allocator, url, payload, cfg, bearer_token, .{});
}

pub fn postJsonReadAuthHeaders(
    allocator: std.mem.Allocator,
    url: []const u8,
    payload: []const u8,
    cfg: anytype,
    bearer_token: []const u8,
    extra_headers: Headers,
) ![]u8 {
    const ascii_url = try idna.convertUrlToAscii(allocator, url);
    defer allocator.free(ascii_url);
    const authorization = if (bearer_token.len == 0) "" else try std.fmt.allocPrint(allocator, "Bearer {s}", .{bearer_token});
    defer if (bearer_token.len != 0) allocator.free(authorization);
    var headers = extra_headers;
    if (authorization.len != 0) headers.authorization = authorization;
    return requestReadWithFamilyHeaders(allocator, ascii_url, "POST", payload, "application/json", cfg, dashboardAddressFamily(cfg), "komari-zig-agent", headers);
}

pub fn getReadCfg(allocator: std.mem.Allocator, url: []const u8, cfg: anytype) ![]u8 {
    const ascii_url = try idna.convertUrlToAscii(allocator, url);
    defer allocator.free(ascii_url);
    return requestRead(allocator, ascii_url, "GET", "", "", cfg);
}

pub fn getReadCfgFamily(allocator: std.mem.Allocator, url: []const u8, cfg: anytype, family: raw_conn.AddressFamily, user_agent: []const u8) ![]u8 {
    const ascii_url = try idna.convertUrlToAscii(allocator, url);
    defer allocator.free(ascii_url);
    return requestReadWithFamily(allocator, ascii_url, "GET", "", "", cfg, family, user_agent);
}

pub fn getToFileSha256Cfg(allocator: std.mem.Allocator, url: []const u8, cfg: anytype, file: std.Io.File) ![32]u8 {
    const ascii_url = try idna.convertUrlToAscii(allocator, url);
    defer allocator.free(ascii_url);
    return requestToFileSha256(allocator, ascii_url, cfg, file);
}

pub fn postV2Rpc(allocator: std.mem.Allocator, cfg: anytype, payload: []const u8) ![]u8 {
    const body = try maybeGzipBorrowed(allocator, payload, !cfg.disable_compression);
    defer body.deinit(allocator);
    var headers = Headers{};
    if (body.compressed) headers.content_encoding = "gzip";
    const url = try v2RpcUrl(allocator, cfg.endpoint, cfg.token);
    defer allocator.free(url);
    return postJsonReadAuthHeaders(allocator, url, body.body, cfg, "", headers);
}

pub fn addCloudflareHeaders(headers: *Headers, cfg: anytype) void {
    if (cfg.cf_access_client_id.len != 0 and cfg.cf_access_client_secret.len != 0) {
        headers.cf_access_client_id = cfg.cf_access_client_id;
        headers.cf_access_client_secret = cfg.cf_access_client_secret;
    }
}

pub fn cloudflareHeaders(cfg: anytype, out: *[2]std.http.Header) []const std.http.Header {
    if (cfg.cf_access_client_id.len == 0 or cfg.cf_access_client_secret.len == 0) return &.{};
    out[0] = .{ .name = "CF-Access-Client-Id", .value = cfg.cf_access_client_id };
    out[1] = .{ .name = "CF-Access-Client-Secret", .value = cfg.cf_access_client_secret };
    return out[0..2];
}

pub fn dashboardAddressFamily(cfg: anytype) raw_conn.AddressFamily {
    if (@hasField(@TypeOf(cfg), "prefer_ip_version")) {
        const prefer = @field(cfg, "prefer_ip_version");
        if (std.mem.eql(u8, prefer, "4")) return .ipv4;
        if (std.mem.eql(u8, prefer, "6")) return .ipv6;
    }
    return .any;
}

/// A request body that either borrows the input or owns gzip bytes.
pub const EncodedBody = struct {
    body: []const u8,
    owned: bool,
    compressed: bool,

    pub fn deinit(self: EncodedBody, allocator: std.mem.Allocator) void {
        if (self.owned) allocator.free(self.body);
    }
};

/// Borrows the payload when no compression is needed.
pub fn maybeGzipBorrowed(
    allocator: std.mem.Allocator,
    payload: []const u8,
    enabled: bool,
) !EncodedBody {
    if (!enabled or payload.len == 0) {
        return .{ .body = payload, .owned = false, .compressed = false };
    }

    // The allocating writer reports allocation failure as WriteFailed.
    const body = gzipPayload(allocator, payload) catch |err| switch (err) {
        error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
    };
    return .{ .body = body, .owned = true, .compressed = true };
}

fn gzipPayload(allocator: std.mem.Allocator, payload: []const u8) ![]u8 {
    var out = try std.Io.Writer.Allocating.initCapacity(allocator, payload.len + 64);
    errdefer out.deinit();
    const deflate_buf = try allocator.alloc(u8, flate.max_window_len);
    defer allocator.free(deflate_buf);
    var gzip = try flate.Compress.init(&out.writer, deflate_buf, .gzip, .default);
    try gzip.writer.writeAll(payload);
    try gzip.finish();
    return out.toOwnedSlice();
}

fn requestRead(allocator: std.mem.Allocator, url: []const u8, method: []const u8, payload: []const u8, content_type: []const u8, cfg: anytype) ![]u8 {
    return requestReadAuth(allocator, url, method, payload, content_type, cfg, "");
}

fn requestReadAuth(allocator: std.mem.Allocator, url: []const u8, method: []const u8, payload: []const u8, content_type: []const u8, cfg: anytype, authorization: []const u8) ![]u8 {
    return requestReadWithFamilyAuth(allocator, url, method, payload, content_type, cfg, .any, "komari-zig-agent", authorization);
}

fn requestReadWithFamily(allocator: std.mem.Allocator, url: []const u8, method: []const u8, payload: []const u8, content_type: []const u8, cfg: anytype, family: raw_conn.AddressFamily, user_agent: []const u8) ![]u8 {
    return requestReadWithFamilyAuth(allocator, url, method, payload, content_type, cfg, family, user_agent, "");
}

fn requestReadWithFamilyAuth(allocator: std.mem.Allocator, url: []const u8, method: []const u8, payload: []const u8, content_type: []const u8, cfg: anytype, family: raw_conn.AddressFamily, user_agent: []const u8, authorization: []const u8) ![]u8 {
    return requestReadWithFamilyHeaders(allocator, url, method, payload, content_type, cfg, family, user_agent, .{ .authorization = if (authorization.len == 0) null else authorization });
}

fn requestReadWithFamilyHeaders(
    allocator: std.mem.Allocator,
    url: []const u8,
    method: []const u8,
    payload: []const u8,
    content_type: []const u8,
    cfg: anytype,
    family: raw_conn.AddressFamily,
    user_agent: []const u8,
    headers: Headers,
) ![]u8 {
    var current_url: []const u8 = try allocator.dupe(u8, url);
    defer allocator.free(current_url);
    var redirects: u32 = 0;
    const timeout_ms = timeoutMsForConfig(cfg);
    while (true) {
        var response = try requestReadWithFamilyHeadersOnce(allocator, current_url, method, payload, content_type, cfg, family, user_agent, headers, timeout_ms);
        errdefer response.deinit(allocator);
        if (response.status == 200) return response.body;
        if (response_helpers.isRedirectStatus(response.status)) {
            const location = response.location orelse return error.HttpRedirectMissingLocation;
            if (redirects >= max_redirects) return error.HttpTooManyRedirects;
            const next_url = try url_helpers.resolveRedirectUrl(allocator, current_url, location);
            response.deinit(allocator);
            allocator.free(current_url);
            current_url = next_url;
            redirects += 1;
            continue;
        }
        debug.log("http request failed status={d}", .{response.status});
        const failed_status = response.status;
        response.deinit(allocator);
        if (failed_status == 401 or failed_status == 403) return error.HttpUnauthorized;
        return error.HttpStatusNotOk;
    }
}

fn requestReadWithFamilyHeadersOnce(
    allocator: std.mem.Allocator,
    url: []const u8,
    method: []const u8,
    payload: []const u8,
    content_type: []const u8,
    cfg: anytype,
    family: raw_conn.AddressFamily,
    user_agent: []const u8,
    headers: Headers,
    timeout_ms: u64,
) !response_helpers.HttpResponse {
    const uri = try std.Uri.parse(url);
    const host = try url_helpers.uriHost(allocator, uri);
    defer allocator.free(host);
    const use_tls = std.mem.eql(u8, uri.scheme, "https");
    const port: u16 = uri.port orelse if (use_tls) 443 else 80;
    const path = try uriPathQuery(allocator, uri);
    defer allocator.free(path);

    const max_retries: u32 = if (cfg.max_retries < 0) 0 else @intCast(cfg.max_retries);
    var attempt: u32 = 0;
    while (true) : (attempt += 1) {
        var request_sent = false;
        const response = requestReadAttemptWithAddressFailover(
            allocator,
            uri.scheme,
            host,
            port,
            use_tls,
            path,
            url,
            method,
            payload,
            content_type,
            cfg,
            family,
            user_agent,
            headers,
            timeout_ms,
            &request_sent,
        ) catch |err| {
            if (err == error.HttpUnauthorized or (request_sent and !replaySafe(method))) return err;
            if (attempt < max_retries) {
                compat.sleep(2 * std.time.ns_per_s);
                continue;
            }
            return err;
        };
        return response;
    }
}

fn requestReadAttemptWithAddressFailover(
    allocator: std.mem.Allocator,
    scheme: []const u8,
    host: []const u8,
    port: u16,
    use_tls: bool,
    path: []const u8,
    full_url: []const u8,
    method: []const u8,
    payload: []const u8,
    content_type: []const u8,
    cfg: anytype,
    family: raw_conn.AddressFamily,
    user_agent: []const u8,
    headers: Headers,
    timeout_ms: u64,
    request_sent: *bool,
) !response_helpers.HttpResponse {
    const proxy_url = try processProxyUrl(allocator, scheme, host, port);
    defer if (proxy_url) |value| allocator.free(value);
    if (proxy_url != null) {
        const response = try requestReadViaRawConnection(
            allocator,
            try connectRawHttp(allocator, scheme, host, port, use_tls, cfg.ignore_unsafe_cert, cfg.custom_dns, family, timeout_ms),
            method,
            path,
            full_url,
            host,
            port,
            use_tls,
            payload,
            content_type,
            cfg,
            user_agent,
            headers,
            null,
        );
        switch (httpStatusAddressDecision(response.status)) {
            .accept => return response,
            .unauthorized => {
                response.deinit(allocator);
                return error.HttpUnauthorized;
            },
            .try_next => {
                debug.log("http attempt failed status={d}", .{response.status});
                response.deinit(allocator);
                return error.HttpStatusNotOk;
            },
        }
    }

    const addrs = try dns.resolveHost(allocator, host, port, cfg.custom_dns);
    defer allocator.free(addrs);
    return requestReadOverAddresses(allocator, addrs, family, method, path, payload, content_type, user_agent, headers, use_tls, host, cfg, timeout_ms, request_sent, raw_conn.RawConn.startTls);
}

fn requestReadOverAddresses(
    allocator: std.mem.Allocator,
    addrs: []const net.Address,
    family: raw_conn.AddressFamily,
    method: []const u8,
    path: []const u8,
    payload: []const u8,
    content_type: []const u8,
    user_agent: []const u8,
    headers: Headers,
    use_tls: bool,
    host: []const u8,
    cfg: anytype,
    timeout_ms: u64,
    request_sent: *bool,
    comptime handshake: anytype,
) !response_helpers.HttpResponse {
    const excluded = try allocator.alloc(bool, addrs.len);
    defer allocator.free(excluded);
    @memset(excluded, false);
    var last_err: ?anyerror = null;
    while (std.mem.indexOfScalar(bool, excluded, false) != null) {
        const options = he.Options{ .deadline_ms = he.deadlineAfter(timeout_ms), .io_timeout_ms = timeout_ms };
        const won = he.connectDashboardTcp(allocator, addrs, excluded, family, host, net.getPort(addrs[0]), options) catch |err| {
            if (err == error.ConnectFailed) return last_err orelse err;
            return err;
        };
        he.markExcludedDuplicates(addrs, excluded, won.index);
        const conn = try raw_conn.RawConn.fromConnectedStream(allocator, won.handle, host, false, cfg.ignore_unsafe_cert, timeout_ms);
        if (@TypeOf(handshake) != @TypeOf(null) and use_tls) {
            handshake(conn, host, cfg.ignore_unsafe_cert) catch |err| {
                conn.close();
                if (err == error.ShutdownRequested or err == error.Canceled or err == error.OutOfMemory) return err;
                last_err = err;
                continue;
            };
        }
        const port = net.getPort(addrs[won.index]);
        request_sent.* = false;
        const response = requestReadViaRawConnection(allocator, .{ .conn = conn }, method, path, path, host, port, use_tls, payload, content_type, cfg, user_agent, headers, request_sent) catch |err| {
            if (request_sent.* and !replaySafe(method)) return err;
            if (err == error.ShutdownRequested or err == error.Canceled or err == error.OutOfMemory) return err;
            last_err = err;
            continue;
        };
        switch (httpStatusAddressDecision(response.status)) {
            .accept => return response,
            .unauthorized => {
                response.deinit(allocator);
                return error.HttpUnauthorized;
            },
            .try_next => {
                defer response.deinit(allocator);
                // DDNS failover (#33) only permits these explicit POST responses.
                if (!replaySafe(method)) switch (response.status) {
                    404, 421, 502, 503 => {},
                    else => return error.HttpStatusNotOk,
                };
                last_err = error.HttpStatusNotOk;
            },
        }
    }
    return last_err orelse error.ConnectFailed;
}

fn requestReadViaRawConnection(
    allocator: std.mem.Allocator,
    raw: RawConnection,
    method: []const u8,
    path: []const u8,
    full_url: []const u8,
    host: []const u8,
    port: u16,
    use_tls: bool,
    payload: []const u8,
    content_type: []const u8,
    cfg: anytype,
    user_agent: []const u8,
    headers: Headers,
    request_sent: ?*bool,
) !response_helpers.HttpResponse {
    var conn = raw.conn;
    defer raw.close(allocator);
    var req = std.Io.Writer.Allocating.init(allocator);
    defer req.deinit();
    const request_target = if (raw.proxied_plain) full_url else path;
    const host_header = try formatHostHeader(allocator, host, port, use_tls);
    defer allocator.free(host_header);
    try req.writer.print("{s} {s} HTTP/1.1\r\nHost: {s}\r\nUser-Agent: {s}\r\nConnection: close\r\n", .{ method, request_target, host_header, user_agent });
    if (raw.proxy_authorization) |authorization_value| try req.writer.print("Proxy-Authorization: {s}\r\n", .{authorization_value});
    if (payload.len != 0) {
        try req.writer.print("Content-Type: {s}\r\nContent-Length: {d}\r\n", .{ content_type, payload.len });
    }
    var cf: [2]std.http.Header = undefined;
    for (cloudflareHeaders(cfg, &cf)) |header| try req.writer.print("{s}: {s}\r\n", .{ header.name, header.value });
    if (headers.authorization) |authorization| try req.writer.print("Authorization: {s}\r\n", .{authorization});
    if (headers.content_encoding) |content_encoding| try req.writer.print("Content-Encoding: {s}\r\n", .{content_encoding});
    try req.writer.writeAll("\r\n");
    if (request_sent) |sent| sent.* = true;
    try conn.writer().writeAll(req.writer.buffered());
    if (payload.len != 0) try conn.writer().writeAll(payload);
    try conn.flush();
    return try response_helpers.readHttpResponse(allocator, conn.reader());
}

fn requestToFileSha256(allocator: std.mem.Allocator, url: []const u8, cfg: anytype, file: std.Io.File) ![32]u8 {
    var current_url: []const u8 = try allocator.dupe(u8, url);
    defer allocator.free(current_url);
    var redirects: u32 = 0;
    const timeout_ms = timeoutMsForConfig(cfg);
    while (true) {
        const result = try requestToFileSha256Once(allocator, current_url, cfg, file, timeout_ms);
        switch (result) {
            .ok => |digest| return digest,
            .redirect => |location| {
                defer allocator.free(location);
                if (redirects >= max_redirects) return error.HttpTooManyRedirects;
                const next_url = try url_helpers.resolveRedirectUrl(allocator, current_url, location);
                allocator.free(current_url);
                current_url = next_url;
                redirects += 1;
            },
        }
    }
}

fn requestToFileSha256Once(allocator: std.mem.Allocator, url: []const u8, cfg: anytype, file: std.Io.File, timeout_ms: u64) !response_helpers.FileFetchResult {
    const uri = try std.Uri.parse(url);
    const host = try url_helpers.uriHost(allocator, uri);
    defer allocator.free(host);
    const use_tls = std.mem.eql(u8, uri.scheme, "https");
    const port: u16 = uri.port orelse if (use_tls) 443 else 80;
    const path = try uriPathQuery(allocator, uri);
    defer allocator.free(path);

    const max_retries: u32 = if (cfg.max_retries < 0) 0 else @intCast(cfg.max_retries);
    var attempt: u32 = 0;
    while (true) : (attempt += 1) {
        var reset_writer = file.writer(std.Options.debug_io, &.{});
        try reset_writer.seekTo(0);
        try file.setLength(std.Options.debug_io, 0);
        const raw = connectRawHttp(allocator, uri.scheme, host, port, use_tls, cfg.ignore_unsafe_cert, cfg.custom_dns, .any, timeout_ms) catch |err| {
            if (attempt < max_retries) {
                compat.sleep(2 * std.time.ns_per_s);
                continue;
            }
            return err;
        };
        var conn = raw.conn;
        defer raw.close(allocator);
        var req = std.Io.Writer.Allocating.init(allocator);
        defer req.deinit();
        const request_target = if (raw.proxied_plain) url else path;
        const host_header = try formatHostHeader(allocator, host, port, use_tls);
        defer allocator.free(host_header);
        try req.writer.print("GET {s} HTTP/1.1\r\nHost: {s}\r\nUser-Agent: komari-zig-agent\r\nConnection: close\r\n", .{ request_target, host_header });
        if (raw.proxy_authorization) |authorization_value| try req.writer.print("Proxy-Authorization: {s}\r\n", .{authorization_value});
        try req.writer.writeAll("\r\n");
        const request = try req.toOwnedSlice();
        defer allocator.free(request);
        try conn.writer().writeAll(request);
        try conn.flush();

        const result = response_helpers.readHttpBodyToFileSha256OrRedirect(allocator, file, conn.reader()) catch |err| {
            if (attempt < max_retries) {
                compat.sleep(2 * std.time.ns_per_s);
                continue;
            }
            return err;
        };
        switch (result) {
            .ok => return result,
            .redirect => return result,
        }
    }
}

pub fn timeoutMsForConfig(cfg: anytype) u64 {
    if (@hasField(@TypeOf(cfg), "timeout_ms")) return @field(cfg, "timeout_ms");
    return default_timeout_ms;
}
