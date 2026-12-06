const std = @import("std");
const builtin = @import("builtin");
const compat = @import("compat");
const net = @import("net");
const raw_conn = @import("protocol_raw_conn");

fn nonblockingSocketPair() ![2]std.posix.fd_t {
    var fds: [2]std.posix.fd_t = undefined;
    const rc = std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &fds);
    if (rc != 0) return std.posix.unexpectedErrno(std.posix.errno(rc));
    errdefer for (fds) |fd| compat.closeFd(fd);
    const flags: c_int = @bitCast(std.posix.O{ .NONBLOCK = true });
    const set_rc = std.c.fcntl(fds[0], std.posix.F.SETFL, flags);
    if (set_rc < 0) return std.posix.unexpectedErrno(std.posix.errno(set_rc));
    return fds;
}

test "updating the POSIX socket read timeout leaves the write timeout alone" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const fds = try nonblockingSocketPair();
    defer compat.closeFd(fds[1]);
    const raw = connect: {
        errdefer compat.closeFd(fds[0]);
        const stream: net.Stream = .{ .socket = .{
            .handle = fds[0],
            .address = net.initIp4(.{ 127, 0, 0, 1 }, 0),
        } };
        break :connect try raw_conn.RawConn.fromStream(std.testing.allocator, stream, "", false, false);
    };
    defer raw.close();

    try raw.setReadTimeout(5_000);
    try raw.setReadTimeout(40);
    try std.testing.expectEqual(@as(u64, 40), raw.read_timeout_ms);
    try std.testing.expectEqual(@as(u64, 0), raw.write_timeout_ms);

    const start_ms = compat.monotonicMilliTimestamp();
    try std.testing.expectError(error.ReadFailed, raw.reader().takeByte());
    try std.testing.expectEqual(error.Timeout, raw.stream_reader.err.?);
    const elapsed_ms = compat.monotonicMilliTimestamp() - start_ms;
    try std.testing.expect(elapsed_ms >= 40);
    try std.testing.expect(elapsed_ms < 2_000);
}

test "shutdown wakeup interrupts writes with a full POSIX socket send buffer" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const fds = try nonblockingSocketPair();
    defer for (fds) |fd| compat.closeFd(fd);

    try compat.initShutdownSignal();
    defer compat.resetShutdownSignalForTest();
    net.setShutdownWakeup(compat.shutdownReadFd(), compat.isShutdownRequested);
    defer net.setShutdownWakeup(null, null);

    const stream: net.Stream = .{ .socket = .{
        .handle = fds[0],
        .address = net.initIp4(.{ 127, 0, 0, 1 }, 0),
    } };
    var timeout_ms: u64 = 0;
    var plain = net.writerWithTimeout(stream, &.{}, &timeout_ms);
    try plain.interface.writeAll("a");

    timeout_ms = 5_000;
    var buffer: [1]u8 = undefined;
    var output = net.writerWithTimeout(stream, &buffer, &timeout_ms);
    try output.interface.writeAll("b");
    var parts = [_][]const u8{ "", "c", "de" };
    try output.interface.writeSplatAll(&parts, 2);
    var without_splat = [_][]const u8{ "f", "unused" };
    try output.interface.writeSplatAll(&without_splat, 0);
    try output.interface.flush();
    const expected = "abcdedef";
    var received: [expected.len]u8 = undefined;
    const peer: net.Stream = .{ .socket = .{
        .handle = fds[1],
        .address = stream.socket.address,
    } };
    var input = net.readerWithTimeout(peer, &.{}, &timeout_ms);
    try input.interface.readSliceAll(&received);
    try std.testing.expectEqualStrings(expected, &received);
    const payload = [_]u8{0} ** 4096;
    while (true) {
        const sent = std.c.send(fds[0], &payload, payload.len, 0);
        if (sent > 0) continue;
        if (sent == 0) break;
        const err = std.posix.errno(sent);
        if (err == .AGAIN or err == .MSGSIZE or err == .NOBUFS) break;
        return std.posix.unexpectedErrno(err);
    }
    // A failed 4096-byte send can leave space for a smaller write.
    while (true) {
        const sent = std.c.send(fds[0], &payload, 1, 0);
        if (sent > 0) continue;
        if (sent == 0) break;
        const err = std.posix.errno(sent);
        if (err == .AGAIN or err == .NOBUFS) break;
        return std.posix.unexpectedErrno(err);
    }
    var write_poll = [_]std.posix.pollfd{
        .{ .fd = fds[0], .events = std.posix.POLL.OUT, .revents = 0 },
    };
    try std.testing.expectEqual(0, try std.posix.poll(&write_poll, 0));

    output = net.writerWithTimeout(stream, &.{}, &timeout_ms);
    timeout_ms = 1;
    try std.testing.expectError(error.WriteFailed, output.interface.writeAll("c"));
    try std.testing.expectEqual(error.Unexpected, output.err.?);

    timeout_ms = 5_000;
    const signal = try std.Thread.spawn(.{}, signalShutdownAfterDelay, .{});
    defer signal.join();
    const start = compat.monotonicMilliTimestamp();
    try std.testing.expectError(error.WriteFailed, output.interface.writeAll("c"));
    try std.testing.expectEqual(error.Canceled, output.err.?);
    try std.testing.expect(compat.monotonicMilliTimestamp() - start < 2_000);
}

test "shutdown interrupts a large write after the POSIX socket stops being writable" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const fds = try nonblockingSocketPair();
    defer for (fds) |fd| compat.closeFd(fd);
    const send_buffer_size: c_int = 4096;
    const rc = std.c.setsockopt(
        fds[0],
        std.posix.SOL.SOCKET,
        std.posix.SO.SNDBUF,
        &send_buffer_size,
        @sizeOf(c_int),
    );
    if (rc < 0) return std.posix.unexpectedErrno(std.posix.errno(rc));

    try compat.initShutdownSignal();
    defer compat.resetShutdownSignalForTest();
    net.setShutdownWakeup(compat.shutdownReadFd(), compat.isShutdownRequested);
    defer net.setShutdownWakeup(null, null);

    var write_poll = [_]std.posix.pollfd{
        .{ .fd = fds[0], .events = std.posix.POLL.OUT, .revents = 0 },
    };
    try std.testing.expectEqual(1, try std.posix.poll(&write_poll, 0));
    try std.testing.expect(write_poll[0].revents & std.posix.POLL.OUT != 0);

    const stream: net.Stream = .{ .socket = .{
        .handle = fds[0],
        .address = net.initIp4(.{ 127, 0, 0, 1 }, 0),
    } };
    var timeout_ms: u64 = 5_000;
    var output = net.writerWithTimeout(stream, &.{}, &timeout_ms);
    const signal = try std.Thread.spawn(.{}, signalShutdownAfterDelay, .{});
    defer signal.join();
    const start = compat.monotonicMilliTimestamp();
    const payload = &([_]u8{0} ** (256 * 1024));
    try std.testing.expectError(error.WriteFailed, output.interface.writeAll(payload));
    try std.testing.expectEqual(error.Canceled, output.err.?);
    try std.testing.expect(compat.monotonicMilliTimestamp() - start < 2_000);
    try std.testing.expectEqual(0, try std.posix.poll(&write_poll, 0));
}

fn signalShutdownAfterDelay() void {
    compat.sleep(20 * std.time.ns_per_ms);
    compat.notifyShutdownFromSignal();
}

test "tls ca bundle storage is cached when TLS is enabled" {
    if (std.http.Client.disable_tls) {
        try std.testing.expectEqualStrings("disabled", raw_conn.tls_ca_bundle_storage);
    } else {
        try std.testing.expectEqualStrings("cached", raw_conn.tls_ca_bundle_storage);
    }
}

test "tls plaintext write buffer uses 2048 bytes" {
    const buffers: raw_conn.TlsBuffers = .{};
    try std.testing.expectEqual(2048, buffers.write_buf.len);
}

test "tls ca cache reuses fresh roots and refreshes expired roots" {
    if (std.http.Client.disable_tls) return;

    try std.testing.expect(try raw_conn.refreshCaBundleForTest(0));
    try std.testing.expect(!try raw_conn.refreshCaBundleForTest(300_000));
    try std.testing.expect(try raw_conn.refreshCaBundleForTest(600_000));
    try std.testing.expect(!try raw_conn.refreshCaBundleForTest(0));
}

test "tls ca bundle can be rescanned without global cache" {
    try raw_conn.rescanCaBundleForTest();
}

test "linux socket timeout ABI follows kernel long width" {
    if (builtin.os.tag != .linux) return;
    try std.testing.expectEqual(@sizeOf(c_long) * 2, net.linuxSocketTimevalSize());
}

test "freebsd ca cert file paths match Go root_bsd order" {
    try std.testing.expectEqualStrings("/usr/local/etc/ssl/cert.pem", raw_conn.freebsd_ca_cert_file_paths[0]);
    try std.testing.expectEqualStrings("/etc/ssl/cert.pem", raw_conn.freebsd_ca_cert_file_paths[1]);
    try std.testing.expectEqualStrings("/usr/local/share/certs/ca-root-nss.crt", raw_conn.freebsd_ca_cert_file_paths[2]);
    try std.testing.expectEqualStrings("/etc/ssl/certs", raw_conn.freebsd_ca_cert_dir_paths[0]);
    try std.testing.expectEqualStrings("/usr/local/share/certs", raw_conn.freebsd_ca_cert_dir_paths[1]);
}

fn absPathInTmp(tmp: *std.testing.TmpDir, name: []const u8, buf: []u8) ![]const u8 {
    const n = try tmp.dir.realPathFile(std.testing.io, name, buf);
    return buf[0..n];
}

fn absDirPath(tmp: *std.testing.TmpDir, buf: []u8) ![]const u8 {
    const n = try tmp.dir.realPath(std.testing.io, buf);
    return buf[0..n];
}

fn writePem(tmp: *std.testing.TmpDir, name: []const u8, pem_bytes: []const u8) !void {
    var file = try tmp.dir.createFile(std.testing.io, name, .{});
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, pem_bytes);
}

test "ca bundle loader skips missing file and loads next path" {
    if (std.http.Client.disable_tls) return;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const pem_bytes = @embedFile("testdata_ca_root.pem");
    try writePem(&tmp, "good.pem", pem_bytes);

    var good_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const good_path = try absPathInTmp(&tmp, "good.pem", &good_buf);

    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const tmp_dir_path = try absDirPath(&tmp, &dir_buf);
    const missing_path = try std.fs.path.join(std.testing.allocator, &.{ tmp_dir_path, "missing-does-not-exist.pem" });
    defer std.testing.allocator.free(missing_path);

    const file_paths = [_][]const u8{ missing_path, good_path };
    const dir_paths = [_][]const u8{};

    var bundle: std.crypto.Certificate.Bundle = .empty;
    defer bundle.deinit(std.testing.allocator);

    try raw_conn.loadCaBundleFromCandidatePaths(
        &bundle,
        std.testing.allocator,
        std.testing.io,
        std.Io.Timestamp.now(std.testing.io, .real),
        &file_paths,
        &dir_paths,
    );
    try std.testing.expect(bundle.map.count() >= 1);
}

test "ca bundle loader returns FileNotFound when all candidates missing" {
    if (std.http.Client.disable_tls) return;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const tmp_dir_path = try absDirPath(&tmp, &dir_buf);
    const missing_file = try std.fs.path.join(std.testing.allocator, &.{ tmp_dir_path, "missing-a.pem" });
    defer std.testing.allocator.free(missing_file);
    const missing_dir = try std.fs.path.join(std.testing.allocator, &.{ tmp_dir_path, "missing-dir" });
    defer std.testing.allocator.free(missing_dir);

    const file_paths = [_][]const u8{missing_file};
    const dir_paths = [_][]const u8{missing_dir};

    var bundle: std.crypto.Certificate.Bundle = .empty;
    defer bundle.deinit(std.testing.allocator);

    const result = raw_conn.loadCaBundleFromCandidatePaths(
        &bundle,
        std.testing.allocator,
        std.testing.io,
        std.Io.Timestamp.now(std.testing.io, .real),
        &file_paths,
        &dir_paths,
    );
    try std.testing.expectError(error.FileNotFound, result);
}

test "ca bundle loader loads file and still scans dir with distinct CAs" {
    if (std.http.Client.disable_tls) return;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const file_pem = @embedFile("testdata_ca_root.pem");
    const dir_pem = @embedFile("testdata_ca_dir.pem");
    try writePem(&tmp, "file-ca.pem", file_pem);
    try tmp.dir.createDirPath(std.testing.io, "certs");
    {
        var certs_dir = try tmp.dir.openDir(std.testing.io, "certs", .{});
        defer certs_dir.close(std.testing.io);
        var file = try certs_dir.createFile(std.testing.io, "dir-ca.pem", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, dir_pem);
    }

    var file_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const file_path = try absPathInTmp(&tmp, "file-ca.pem", &file_buf);

    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const parent_path = try absDirPath(&tmp, &dir_buf);
    const certs_dir_path = try std.fs.path.join(std.testing.allocator, &.{ parent_path, "certs" });
    defer std.testing.allocator.free(certs_dir_path);

    // File-only baseline: one CA from the file path.
    var file_only: std.crypto.Certificate.Bundle = .empty;
    defer file_only.deinit(std.testing.allocator);
    const file_paths_only = [_][]const u8{file_path};
    const empty_dirs = [_][]const u8{};
    try raw_conn.loadCaBundleFromCandidatePaths(
        &file_only,
        std.testing.allocator,
        std.testing.io,
        std.Io.Timestamp.now(std.testing.io, .real),
        &file_paths_only,
        &empty_dirs,
    );
    const file_only_count = file_only.map.count();
    try std.testing.expect(file_only_count >= 1);

    // File + dir: Go-aligned loader must still scan the directory after the file succeeds.
    var both: std.crypto.Certificate.Bundle = .empty;
    defer both.deinit(std.testing.allocator);
    const file_paths = [_][]const u8{file_path};
    const dir_paths = [_][]const u8{certs_dir_path};
    try raw_conn.loadCaBundleFromCandidatePaths(
        &both,
        std.testing.allocator,
        std.testing.io,
        std.Io.Timestamp.now(std.testing.io, .real),
        &file_paths,
        &dir_paths,
    );
    try std.testing.expect(both.map.count() > file_only_count);
}

test "IP parsers preserve address bytes and reject invalid literals" {
    const cases = [_]struct {
        host: []const u8,
        literal: []const u8,
        expected: net.Address,
    }{
        .{
            .host = "192.0.2.1",
            .literal = "192.0.2.1:65535",
            .expected = .{ .ip4 = .{ .bytes = .{ 192, 0, 2, 1 }, .port = 65535 } },
        },
        .{
            .host = "2001:db8::1",
            .literal = "[2001:db8::1]:443",
            .expected = .{ .ip6 = .{
                .bytes = [_]u8{ 0x20, 1, 0x0d, 0xb8 } ++ [_]u8{0} ** 11 ++ .{1},
                .port = 443,
            } },
        },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.expected, try net.parseIp(case.host, case.expected.getPort()));
        try std.testing.expectEqual(case.expected, try net.parseIpAndPort(case.literal));
    }
    for ([_][]const u8{ "192.0.2.256", "2001:db8::g" }) |text| {
        try std.testing.expectError(error.ParseFailed, net.parseIp(text, 80));
    }
    const invalid_literals = [_]struct { text: []const u8, expected: anyerror }{
        .{ .text = "192.0.2.1:65536", .expected = error.InvalidPort },
        .{ .text = "[2001:db8::1]:https", .expected = error.InvalidPort },
        .{ .text = "2001:db8::1:443", .expected = error.InvalidAddress },
    };
    for (invalid_literals) |case| {
        try std.testing.expectError(case.expected, net.parseIpAndPort(case.text));
    }
}

test "IP constructors and socket addresses round trip" {
    const ipv4 = [_]u8{ 192, 0, 2, 1 };
    const ipv6 = [_]u8{ 0xfe, 0x80 } ++ [_]u8{0} ** 13 ++ .{1};
    const cases = [_]struct { address: net.Address, family: std.posix.sa_family_t, port: u16 }{
        .{ .address = net.initIp4(ipv4, 0x1234), .family = std.posix.AF.INET, .port = 0x1234 },
        .{ .address = net.initIp6(ipv6, 443, 0x12345, 7), .family = std.posix.AF.INET6, .port = 443 },
    };
    for (cases) |case| {
        const address = case.address;
        const socket_address = net.sockAddr(address);
        try std.testing.expectEqual(case.family, net.family(address));
        try std.testing.expectEqual(case.family, socket_address.ptr().family);
        try std.testing.expectEqual(case.family == std.posix.AF.INET, net.isIpv4(address));
        try std.testing.expectEqual(case.family == std.posix.AF.INET6, net.isIpv6(address));
        try std.testing.expectEqual(case.port, net.getPort(address));

        switch (address) {
            .ip4 => |ip| {
                const native: *const std.posix.sockaddr.in = @ptrCast(&socket_address.storage);
                try std.testing.expectEqual(@sizeOf(std.posix.sockaddr.in), socket_address.len);
                try std.testing.expectEqual(ipv4, ip.bytes);
                try std.testing.expectEqual(ipv4, @as([4]u8, @bitCast(native.addr)));
                try std.testing.expectEqual(case.port, std.mem.bigToNative(u16, native.port));
            },
            .ip6 => |ip| {
                const native: *const std.posix.sockaddr.in6 = @ptrCast(&socket_address.storage);
                try std.testing.expectEqual(@sizeOf(std.posix.sockaddr.in6), socket_address.len);
                try std.testing.expectEqual(ipv6, ip.bytes);
                try std.testing.expectEqual(ipv6, native.addr);
                try std.testing.expectEqual(case.port, std.mem.bigToNative(u16, native.port));
                try std.testing.expectEqual(@as(u32, 0x12345), native.flowinfo);
                try std.testing.expectEqual(@as(u32, 7), native.scope_id);
            },
        }
    }
}
