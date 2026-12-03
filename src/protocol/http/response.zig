//! HTTP response parsing, body limits, and streaming downloads.

const std = @import("std");

pub const max_response_body_bytes: usize = 64 * 1024 * 1024;
const max_header_bytes: usize = 64 * 1024;

pub fn collectBoundedResponseForTest(allocator: std.mem.Allocator, limit: usize, chunks: []const []const u8) ![]u8 {
    var response_writer = BoundedResponseWriter.init(allocator, limit);
    defer response_writer.deinit();
    for (chunks) |chunk| {
        response_writer.writer.writeAll(chunk) catch |err| {
            if (response_writer.too_large) return error.HttpResponseTooLarge;
            return err;
        };
    }
    return response_writer.toOwnedSlice();
}

pub fn writeResponseToFileSha256ForTest(allocator: std.mem.Allocator, response: []const u8, file: std.Io.File) ![32]u8 {
    var reader: std.Io.Reader = .fixed(response);
    const result = try readHttpBodyToFileSha256OrRedirect(allocator, file, &reader);
    return switch (result) {
        .ok => |digest| digest,
        .redirect => |location| {
            allocator.free(location);
            return error.HttpRedirectUnexpected;
        },
    };
}

pub const AddressStatusDecision = enum {
    accept,
    unauthorized,
    try_next,
};

/// Decide whether an HTTP status should accept the address, fail auth, or rotate.
pub fn httpStatusAddressDecision(status: u16) AddressStatusDecision {
    if (status == 200 or isRedirectStatus(status)) return .accept;
    if (status == 401 or status == 403) return .unauthorized;
    return .try_next;
}

pub fn httpStatusAddressDecisionForTest(status: u16) AddressStatusDecision {
    return httpStatusAddressDecision(status);
}

pub fn isRedirectStatus(status: u16) bool {
    return status >= 300 and status < 400;
}

pub const HttpResponse = struct {
    status: u16,
    body: []u8,
    location: ?[]u8 = null,

    pub fn deinit(self: HttpResponse, allocator: std.mem.Allocator) void {
        allocator.free(self.body);
        if (self.location) |location| allocator.free(location);
    }
};

pub const FileFetchResult = union(enum) {
    ok: [32]u8,
    redirect: []u8,
};

pub fn readHttpResponse(allocator: std.mem.Allocator, reader: *std.Io.Reader) !HttpResponse {
    const final = try readFinalHeader(allocator, reader);
    const header = final.header;
    defer allocator.free(header);
    const status = final.status;
    const location = if (isRedirectStatus(status)) blk: {
        const value = headerValue(header, "Location") orelse break :blk null;
        break :blk try allocator.dupe(u8, value);
    } else null;
    errdefer if (location) |value| allocator.free(value);
    if (status == 101 or status == 204 or status == 304) {
        return .{ .status = status, .body = try allocator.dupe(u8, ""), .location = location };
    }
    const body = switch (try determineBodyFraming(header)) {
        .chunked => try readChunked(allocator, reader),
        .content_length => |len| blk: {
            const body = try allocator.alloc(u8, len);
            errdefer allocator.free(body);
            try reader.readSliceAll(body);
            break :blk body;
        },
        .close_delimited => blk: {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(allocator);
            var buf: [16 * 1024]u8 = undefined;
            while (true) {
                const n = try reader.readSliceShort(&buf);
                if (n == 0) break;
                if (n > max_response_body_bytes - out.items.len) return error.HttpResponseTooLarge;
                try out.appendSlice(allocator, buf[0..n]);
            }
            break :blk try out.toOwnedSlice(allocator);
        },
    };
    return .{ .status = status, .body = body, .location = location };
}

pub fn readConnectResponseStatus(allocator: std.mem.Allocator, reader: *std.Io.Reader) !u16 {
    const final = try readFinalHeader(allocator, reader);
    allocator.free(final.header);
    return final.status;
}

pub fn readHttpBodyToFileSha256OrRedirect(allocator: std.mem.Allocator, file: std.Io.File, reader: *std.Io.Reader) !FileFetchResult {
    const final = try readFinalHeader(allocator, reader);
    const header = final.header;
    defer allocator.free(header);
    const status = final.status;
    if (isRedirectStatus(status)) {
        const location = headerValue(header, "Location") orelse return error.HttpRedirectMissingLocation;
        return .{ .redirect = try allocator.dupe(u8, location) };
    }
    if (status != 200) return error.HttpStatusNotOk;
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    switch (try determineBodyFraming(header)) {
        .chunked => try readChunkedToFileSha256(file, reader, &hasher),
        .content_length => |len| try readFixedToFileSha256(file, reader, len, &hasher),
        .close_delimited => try readUntilEndToFileSha256(file, reader, &hasher),
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return .{ .ok = digest };
}

fn readFixedToFileSha256(file: std.Io.File, reader: *std.Io.Reader, len: usize, hasher: *std.crypto.hash.sha2.Sha256) !void {
    var remaining = len;
    var buf: [16 * 1024]u8 = undefined;
    while (remaining != 0) {
        const n = @min(remaining, buf.len);
        try reader.readSliceAll(buf[0..n]);
        try file.writeStreamingAll(std.Options.debug_io, buf[0..n]);
        hasher.update(buf[0..n]);
        remaining -= n;
    }
}

fn readUntilEndToFileSha256(file: std.Io.File, reader: *std.Io.Reader, hasher: *std.crypto.hash.sha2.Sha256) !void {
    var total: usize = 0;
    var buf: [16 * 1024]u8 = undefined;
    while (true) {
        const n = try reader.readSliceShort(&buf);
        if (n == 0) break;
        if (n > max_response_body_bytes - total) return error.HttpResponseTooLarge;
        try file.writeStreamingAll(std.Options.debug_io, buf[0..n]);
        hasher.update(buf[0..n]);
        total += n;
    }
}

fn readFinalHeader(allocator: std.mem.Allocator, reader: *std.Io.Reader) !struct {
    header: []u8,
    status: u16,
} {
    for (0..8) |_| {
        const header = try readHeader(allocator, reader);
        errdefer allocator.free(header);
        const status = try parseStatus(header);
        if (status >= 100 and status < 200 and status != 101) {
            allocator.free(header);
            continue;
        }
        return .{ .header = header, .status = status };
    }
    return error.InvalidHttpResponse;
}

test "readHttpResponse returns 101 Switching Protocols" {
    const allocator = std.testing.allocator;
    var reader: std.Io.Reader = .fixed("HTTP/1.1 101 Switching Protocols\r\n\r\n");
    const response = try readHttpResponse(allocator, &reader);
    defer response.deinit(allocator);
    try std.testing.expectEqual(@as(u16, 101), response.status);
}

fn readHeader(allocator: std.mem.Allocator, reader: *std.Io.Reader) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    while (true) {
        const b = try reader.takeByte();
        try out.append(allocator, b);
        if (std.mem.endsWith(u8, out.items, "\r\n\r\n")) break;
        if (out.items.len > max_header_bytes) return error.HttpResponseTooLarge;
    }
    return out.toOwnedSlice(allocator);
}

fn parseStatus(bytes: []const u8) !u16 {
    const first_line_end = std.mem.indexOf(u8, bytes, "\r\n") orelse return error.InvalidHttpResponse;
    const first = bytes[0..first_line_end];
    if (first.len < 12 or !std.mem.startsWith(u8, first, "HTTP/1.")) return error.InvalidHttpResponse;
    return std.fmt.parseInt(u16, first[9..12], 10);
}

fn headerValue(header: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, header, "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const idx = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..idx], " \t"), name)) {
            return std.mem.trim(u8, line[idx + 1 ..], " \t");
        }
    }
    return null;
}

const BodyFraming = union(enum) {
    chunked,
    content_length: usize,
    close_delimited,
};

fn determineBodyFraming(header: []const u8) !BodyFraming {
    var lines = std.mem.splitSequence(u8, header, "\r\n");
    _ = lines.next();
    var has_transfer_encoding = false;
    var coding_count: usize = 0;
    var is_chunked = false;
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const sep = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..sep], " \t");
        if (!std.ascii.eqlIgnoreCase(name, "Transfer-Encoding")) continue;
        has_transfer_encoding = true;
        var codings = std.mem.splitScalar(u8, line[sep + 1 ..], ',');
        while (codings.next()) |coding| {
            const token = std.mem.trim(u8, coding, " \t");
            if (token.len == 0) continue;
            coding_count += 1;
            is_chunked = std.ascii.eqlIgnoreCase(token, "chunked");
        }
    }
    // RFC 9112 section 6.3 gives Transfer-Encoding precedence over Content-Length.
    if (has_transfer_encoding) {
        if (coding_count == 1 and is_chunked) return .chunked;
        return error.UnsupportedTransferEncoding;
    }

    lines.reset();
    _ = lines.next();
    var content_length: ?[]const u8 = null;
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const sep = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..sep], " \t");
        if (!std.ascii.eqlIgnoreCase(name, "Content-Length")) continue;
        const value = std.mem.trim(u8, line[sep + 1 ..], " \t");
        if (value.len == 0) return error.InvalidHttpResponse;
        for (value) |digit| {
            if (!std.ascii.isDigit(digit)) return error.InvalidHttpResponse;
        }
        // Compare decimal values before conversion so even oversized duplicates must agree.
        const digits = std.mem.trimStart(u8, value, "0");
        if (content_length) |previous| {
            if (!std.mem.eql(u8, previous, digits)) return error.InvalidHttpResponse;
        }
        content_length = digits;
    }
    if (content_length) |digits| {
        const len = if (digits.len == 0) 0 else std.fmt.parseInt(usize, digits, 10) catch return error.HttpResponseTooLarge;
        if (len > max_response_body_bytes) return error.HttpResponseTooLarge;
        return .{ .content_length = len };
    }
    return .close_delimited;
}

fn readChunked(allocator: std.mem.Allocator, reader: *std.Io.Reader) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    var line_buf: [128]u8 = undefined;
    while (true) {
        const n = try readLine(reader, &line_buf);
        const size_text = std.mem.sliceTo(line_buf[0..n], ';');
        const size = try std.fmt.parseInt(usize, std.mem.trim(u8, size_text, " \t"), 16);
        if (size == 0) {
            try drainChunkedTrailers(reader);
            break;
        }
        const old = out.items.len;
        if (size > max_response_body_bytes - old) return error.HttpResponseTooLarge;
        try out.resize(allocator, old + size);
        try reader.readSliceAll(out.items[old..]);
        var crlf: [2]u8 = undefined;
        try reader.readSliceAll(&crlf);
        if (!std.mem.eql(u8, &crlf, "\r\n")) return error.InvalidHttpResponse;
    }
    return out.toOwnedSlice(allocator);
}

fn readChunkedToFileSha256(file: std.Io.File, reader: *std.Io.Reader, hasher: *std.crypto.hash.sha2.Sha256) !void {
    var total: usize = 0;
    var line_buf: [128]u8 = undefined;
    while (true) {
        const n = try readLine(reader, &line_buf);
        const size_text = std.mem.sliceTo(line_buf[0..n], ';');
        const size = try std.fmt.parseInt(usize, std.mem.trim(u8, size_text, " \t"), 16);
        if (size == 0) {
            try drainChunkedTrailers(reader);
            break;
        }
        if (size > max_response_body_bytes - total) return error.HttpResponseTooLarge;
        try readFixedToFileSha256(file, reader, size, hasher);
        total += size;
        var crlf: [2]u8 = undefined;
        try reader.readSliceAll(&crlf);
        if (!std.mem.eql(u8, &crlf, "\r\n")) return error.InvalidHttpResponse;
    }
}

fn drainChunkedTrailers(reader: *std.Io.Reader) !void {
    var line_buf: [4096]u8 = undefined;
    var total: usize = 0;
    while (true) {
        const len = try readLine(reader, &line_buf);
        total += len + 2; // Include the CRLF delimiter in the trailer budget.
        if (total > max_header_bytes) return error.HttpResponseTooLarge;
        if (len == 0) return;
    }
}

/// Read a newline-terminated line, stripping a preceding carriage return.
pub fn readLine(reader: *std.Io.Reader, buf: []u8) !usize {
    var i: usize = 0;
    while (i < buf.len) {
        const b = try reader.takeByte();
        if (b == '\n') {
            if (i > 0 and buf[i - 1] == '\r') i -= 1;
            return i;
        }
        buf[i] = b;
        i += 1;
    }
    return error.LineTooLong;
}

const BoundedResponseWriter = struct {
    inner: std.Io.Writer.Allocating,
    writer: std.Io.Writer,
    limit: usize,
    too_large: bool = false,

    const vtable: std.Io.Writer.VTable = .{ .drain = drain };

    fn init(allocator: std.mem.Allocator, limit: usize) BoundedResponseWriter {
        return .{
            .inner = std.Io.Writer.Allocating.init(allocator),
            .writer = .{ .buffer = &.{}, .vtable = &vtable },
            .limit = limit,
        };
    }

    fn deinit(self: *BoundedResponseWriter) void {
        self.inner.deinit();
        self.* = undefined;
    }

    fn written(self: *BoundedResponseWriter) []u8 {
        return self.inner.written();
    }

    fn toOwnedSlice(self: *BoundedResponseWriter) ![]u8 {
        return self.inner.toOwnedSlice();
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *BoundedResponseWriter = @fieldParentPtr("writer", w);
        const incoming = drainLen(data, splat) orelse {
            self.too_large = true;
            return error.WriteFailed;
        };
        if (incoming > self.limit or self.inner.written().len > self.limit - incoming) {
            self.too_large = true;
            return error.WriteFailed;
        }
        if (data.len > 1) {
            for (data[0 .. data.len - 1]) |bytes| try self.inner.writer.writeAll(bytes);
        }
        const pattern = data[data.len - 1];
        var i: usize = 0;
        while (i < splat) : (i += 1) try self.inner.writer.writeAll(pattern);
        return incoming;
    }
};

fn drainLen(data: []const []const u8, splat: usize) ?usize {
    if (data.len == 0) return 0;
    var total: usize = 0;
    for (data[0 .. data.len - 1]) |bytes| {
        if (bytes.len > std.math.maxInt(usize) - total) return null;
        total += bytes.len;
    }
    const pattern_len = data[data.len - 1].len;
    if (splat != 0 and pattern_len > @divFloor(std.math.maxInt(usize) - total, splat)) return null;
    total += pattern_len * splat;
    return total;
}
