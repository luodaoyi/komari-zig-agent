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

const FakeHooks = struct {
    const Script = struct {
        addr: net.Address,
        fail_sync: ?anyerror = null,
        ready_after_ms: ?i64 = null,
        fail_after_ms: ?struct { delay: i64, err: anyerror } = null,
    };

    const Slot = struct {
        handle: usize,
        started_at: i64,
        script: Script,
    };

    scripts: []const Script,
    now_ms: i64 = 0,
    next_handle: usize = 1,
    open_count: usize = 0,
    cancel_at_ms: ?i64 = null,
    starts: [16]struct { addr: net.Address, at_ms: i64 } = undefined,
    start_count: usize = 0,
    slots: [2]?Slot = .{ null, null },

    pub fn now(self: *FakeHooks) i64 {
        return self.now_ms;
    }

    pub fn check(self: *FakeHooks) !void {
        if (self.cancel_at_ms) |at| if (self.now_ms >= at) return error.ShutdownRequested;
    }

    fn scriptFor(self: *FakeHooks, addr: net.Address) Script {
        for (self.scripts) |s| {
            if (net.addressEql(s.addr, addr)) return s;
        }
        return .{ .addr = addr, .ready_after_ms = 0 };
    }

    pub fn start(self: *FakeHooks, addr: net.Address) anyerror!union(enum) { connected: usize, pending: usize } {
        self.starts[self.start_count] = .{ .addr = addr, .at_ms = self.now_ms };
        self.start_count += 1;
        const script = self.scriptFor(addr);
        if (script.fail_sync) |err| return err;
        const handle = self.next_handle;
        self.next_handle += 1;
        self.open_count += 1;
        if (script.ready_after_ms) |d| if (d == 0) return .{ .connected = handle };
        const lane: usize = if (self.slots[0] == null) 0 else 1;
        self.slots[lane] = .{ .handle = handle, .started_at = self.now_ms, .script = script };
        return .{ .pending = handle };
    }

    pub fn close(self: *FakeHooks, handle: usize) void {
        self.open_count -= 1;
        for (&self.slots) |*slot| {
            if (slot.*) |s| if (s.handle == handle) {
                slot.* = null;
            };
        }
    }

    fn eventTime(slot: Slot) ?i64 {
        if (slot.script.ready_after_ms) |d| return slot.started_at + d;
        if (slot.script.fail_after_ms) |f| return slot.started_at + f.delay;
        return null;
    }

    fn slotForHandle(self: *FakeHooks, handle: ?usize) ?Slot {
        const h = handle orelse return null;
        for (self.slots) |maybe| {
            if (maybe) |s| if (s.handle == h) return s;
        }
        return null;
    }

    pub fn poll(self: *FakeHooks, a: ?usize, b: ?usize, wait_ms: u64) ![2]net.PollConnectSlot {
        const limit = self.now_ms + @as(i64, @intCast(wait_ms));
        var next_t = limit;
        if (self.cancel_at_ms) |c| if (c < next_t) {
            next_t = c;
        };
        const active = [2]?Slot{ self.slotForHandle(a), self.slotForHandle(b) };
        for (active) |maybe| {
            const s = maybe orelse continue;
            if (eventTime(s)) |t| if (t <= next_t) {
                next_t = t;
            };
        }
        self.now_ms = next_t;
        if (self.cancel_at_ms) |c| if (self.now_ms >= c) return error.ShutdownRequested;
        var out = [2]net.PollConnectSlot{ .idle, .idle };
        for (active, &out) |maybe, *res| {
            const s = maybe orelse continue;
            if (s.script.ready_after_ms) |d| if (self.now_ms >= s.started_at + d) {
                res.* = .ready;
                continue;
            };
            if (s.script.fail_after_ms) |f| if (self.now_ms >= s.started_at + f.delay) {
                res.* = .{ .failed = f.err };
            };
        }
        return out;
    }
};

test "happy eyeballs races dual-stack families with 300ms delay and closes loser" {
    const he = raw_conn.happy_eyeballs;
    he.resetFamilyCacheForTest();
    defer he.resetFamilyCacheForTest();
    const v6 = try net.parseIp("2001:db8::1", 443);
    const v4 = try net.parseIp("192.0.2.1", 443);

    var hooks = FakeHooks{ .scripts = &.{
        .{ .addr = v6 },
        .{ .addr = v4, .ready_after_ms = 20 },
    } };
    const won = try he.raceWithHooks(usize, std.testing.allocator, &.{ v6, v4 }, &.{}, .any, "panel-a.example", 443, .{ .deadline_ms = 5_000 }, &hooks);
    hooks.close(won.handle);
    try std.testing.expectEqual(@as(usize, 1), won.index);
    try std.testing.expectEqual(@as(usize, 2), hooks.start_count);
    try std.testing.expectEqual(@as(i64, 0), hooks.starts[0].at_ms);
    try std.testing.expectEqual(@as(i64, 300), hooks.starts[1].at_ms);
    try std.testing.expectEqual(@as(i64, 320), hooks.now_ms);
    try std.testing.expectEqual(@as(usize, 0), hooks.open_count);
    try std.testing.expectEqual(raw_conn.AddressFamily.ipv4, he.cachedFamilyForTest("PANEL-A.EXAMPLE", 443).?);
}

test "happy eyeballs skips fallback when primary wins fast and starts immediately on refusal" {
    const he = raw_conn.happy_eyeballs;
    he.resetFamilyCacheForTest();
    defer he.resetFamilyCacheForTest();
    const v6 = try net.parseIp("2001:db8::2", 443);
    const v4 = try net.parseIp("192.0.2.2", 443);

    var fast = FakeHooks{ .scripts = &.{
        .{ .addr = v6, .ready_after_ms = 100 },
        .{ .addr = v4, .ready_after_ms = 10 },
    } };
    const won_fast = try he.raceWithHooks(usize, std.testing.allocator, &.{ v6, v4 }, &.{}, .any, "fast.example", 443, .{ .deadline_ms = 5_000 }, &fast);
    fast.close(won_fast.handle);
    try std.testing.expectEqual(@as(usize, 1), fast.start_count);
    try std.testing.expectEqual(@as(i64, 100), fast.now_ms);
    try std.testing.expectEqual(@as(usize, 0), fast.open_count);

    var refused = FakeHooks{ .scripts = &.{
        .{ .addr = v6, .fail_after_ms = .{ .delay = 40, .err = error.ConnectionRefused } },
        .{ .addr = v4, .ready_after_ms = 15 },
    } };
    const won_refused = try he.raceWithHooks(usize, std.testing.allocator, &.{ v6, v4 }, &.{}, .any, "refused.example", 443, .{ .deadline_ms = 5_000 }, &refused);
    refused.close(won_refused.handle);
    try std.testing.expectEqual(@as(usize, 2), refused.start_count);
    try std.testing.expectEqual(@as(i64, 40), refused.starts[1].at_ms);
    try std.testing.expectEqual(@as(i64, 55), refused.now_ms);
    try std.testing.expectEqual(@as(usize, 0), refused.open_count);
}

test "happy eyeballs enforces short budget, explicit family, dedup, simultaneous win, and cancel" {
    const he = raw_conn.happy_eyeballs;
    he.resetFamilyCacheForTest();
    defer he.resetFamilyCacheForTest();
    const v6 = try net.parseIp("2001:db8::3", 443);
    const v6_b = try net.parseIp("2001:db8::4", 443);
    const v4 = try net.parseIp("192.0.2.3", 443);

    // Empty list -> 0 dials.
    var empty = FakeHooks{ .scripts = &.{} };
    try std.testing.expectError(error.ConnectFailed, he.raceWithHooks(usize, std.testing.allocator, &.{}, &.{}, .any, "empty.example", 443, .{ .deadline_ms = 1_000 }, &empty));
    try std.testing.expectEqual(@as(usize, 0), empty.start_count);

    // Short 200ms budget exits before 300ms fallback delay.
    var short = FakeHooks{ .scripts = &.{ .{ .addr = v6 }, .{ .addr = v4 } } };
    try std.testing.expectError(error.Timeout, he.raceWithHooks(usize, std.testing.allocator, &.{ v6, v6, v4 }, &.{}, .any, "short.example", 443, .{ .deadline_ms = 200 }, &short));
    try std.testing.expectEqual(@as(usize, 1), short.start_count);
    try std.testing.expectEqual(@as(i64, 200), short.now_ms);
    try std.testing.expectEqual(@as(usize, 0), short.open_count);

    // Explicit family ignores faster opposite family and does not mutate cache.
    var only4 = FakeHooks{ .scripts = &.{
        .{ .addr = v6, .ready_after_ms = 5 },
        .{ .addr = v4, .ready_after_ms = 30 },
    } };
    const won4 = try he.raceWithHooks(usize, std.testing.allocator, &.{ v6, v4 }, &.{}, .ipv4, "explicit.example", 443, .{ .deadline_ms = 1_000 }, &only4);
    only4.close(won4.handle);
    try std.testing.expectEqual(@as(usize, 1), only4.start_count);
    try std.testing.expectEqual(@as(usize, 1), won4.index);
    try std.testing.expectEqual(@as(?raw_conn.AddressFamily, null), he.cachedFamilyForTest("explicit.example", 443));

    // Simultaneous ready closes losing handle; intra-family order preserved.
    var both = FakeHooks{ .scripts = &.{
        .{ .addr = v6, .ready_after_ms = 310 },
        .{ .addr = v4, .ready_after_ms = 10 },
    } };
    const won_both = try he.raceWithHooks(usize, std.testing.allocator, &.{ v6, v6_b, v4 }, &.{}, .any, "both.example", 443, .{ .deadline_ms = 5_000 }, &both);
    both.close(won_both.handle);
    try std.testing.expectEqual(@as(usize, 0), won_both.index);
    try std.testing.expectEqual(@as(usize, 0), both.open_count);

    // Single-stack call does not overwrite dual-stack preference; panels stay isolated.
    var single = FakeHooks{ .scripts = &.{.{ .addr = v4, .ready_after_ms = 10 }} };
    const won_single = try he.raceWithHooks(usize, std.testing.allocator, &.{v4}, &.{}, .any, "both.example", 443, .{ .deadline_ms = 1_000 }, &single);
    single.close(won_single.handle);
    try std.testing.expectEqual(raw_conn.AddressFamily.ipv6, he.cachedFamilyForTest("both.example", 443).?);
    var other = FakeHooks{ .scripts = &.{
        .{ .addr = v6 },
        .{ .addr = v4, .ready_after_ms = 10 },
    } };
    const won_other = try he.raceWithHooks(usize, std.testing.allocator, &.{ v6, v4 }, &.{}, .any, "other.example", 443, .{ .deadline_ms = 5_000 }, &other);
    other.close(won_other.handle);
    try std.testing.expectEqual(raw_conn.AddressFamily.ipv6, he.cachedFamilyForTest("both.example", 443).?);
    try std.testing.expectEqual(raw_conn.AddressFamily.ipv4, he.cachedFamilyForTest("other.example", 443).?);

    // Cancel while both are in-flight closes both handles.
    var cancelled = FakeHooks{ .scripts = &.{ .{ .addr = v6 }, .{ .addr = v4 } }, .cancel_at_ms = 350 };
    try std.testing.expectError(error.ShutdownRequested, he.raceWithHooks(usize, std.testing.allocator, &.{ v6, v4 }, &.{}, .any, "cancel.example", 443, .{ .deadline_ms = 5_000 }, &cancelled));
    try std.testing.expectEqual(@as(usize, 2), cancelled.start_count);
    try std.testing.expectEqual(@as(usize, 0), cancelled.open_count);
}

test "connectDashboardTcp reaches live loopback listener past a refused address" {
    const io = std.testing.io;
    var listener = try net.initIp4(.{ 127, 0, 0, 1 }, 0).listen(io, .{});
    defer listener.deinit(io);
    const live_port = listener.socket.address.getPort();
    var closed = try net.initIp4(.{ 127, 0, 0, 1 }, 0).listen(io, .{});
    const closed_port = closed.socket.address.getPort();
    closed.deinit(io);

    const addrs = [_]net.Address{
        net.initIp4(.{ 127, 0, 0, 1 }, closed_port),
        net.initIp4(.{ 127, 0, 0, 1 }, live_port),
    };
    const won = try raw_conn.happy_eyeballs.connectDashboardTcp(
        std.testing.allocator,
        &addrs,
        &.{ false, false },
        .any,
        "127.0.0.1",
        live_port,
        .{ .deadline_ms = raw_conn.happy_eyeballs.deadlineAfter(3_000), .io_timeout_ms = 3_000 },
    );
    defer net.close(won.handle);
    try std.testing.expectEqual(@as(usize, 1), won.index);
    const accepted = try listener.accept(io);
    accepted.close(io);
}

test "loopback TCP write deadline bounds backpressure independently of reads" {
    const io = std.testing.io;
    var server = try net.initIp4(.{ 127, 0, 0, 1 }, 0).listen(io, .{});
    defer server.deinit(io);
    const stream = try net.connect(server.socket.address);
    const raw = try raw_conn.RawConn.fromConnectedStream(std.testing.allocator, stream, "", false, false, 0);
    defer raw.close();
    const peer = try server.accept(io);
    defer peer.close(io);

    try raw.setWriteTimeout(1000);
    try std.testing.expectEqual(0, raw.read_timeout_ms);
    try raw.setReadTimeout(5000);
    try std.testing.expectEqual(1000, raw.write_timeout_ms);
    try raw.setWriteTimeout(0);
    try std.testing.expectEqual(5000, raw.read_timeout_ms);
    try raw.setWriteTimeout(80);
    try std.testing.expectEqual(80, raw.write_timeout_ms);

    const chunk = [_]u8{0} ** 65536;
    const start = compat.monotonicMilliTimestamp();
    for (0..1024) |_| {
        raw.writer().writeAll(&chunk) catch |err| {
            try std.testing.expectEqual(error.WriteFailed, err);
            const elapsed = compat.monotonicMilliTimestamp() - start;
            try std.testing.expect(elapsed >= 70 and elapsed < 2000);
            try std.testing.expectEqual(5000, raw.read_timeout_ms);
            return;
        };
    }
    return error.SendBufferDidNotFill;
}
