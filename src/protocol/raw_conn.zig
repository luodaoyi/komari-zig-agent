//! TCP and TLS stream ownership for dashboard transports.
pub const happy_eyeballs = @import("happy_eyeballs.zig");
const std = @import("std");
const builtin = @import("builtin");
const dns = @import("dns");
const compat = @import("compat");
const debug = @import("debug");
const net = @import("net");

/// Raw TCP/TLS connection wrapper used by HTTP and websocket clients.
pub const AddressFamily = enum {
    any,
    ipv4,
    ipv6,
};

pub const tls_ca_bundle_storage = if (std.http.Client.disable_tls) "disabled" else "cached";

const ca_bundle_ttl_ms = 600_000;
var ca_bundle_lock: std.Io.RwLock = .init;
var cached_ca_bundle: std.crypto.Certificate.Bundle = .empty;
var cached_ca_bundle_loaded_ms: ?i64 = null;

/// FreeBSD CA bundle files, ordered like Go crypto/x509 root_bsd.go.
/// Zig std only tries `/etc/ssl/cert.pem` (ziglang/zig#20516), which misses
/// ca_root_nss installs that Go finds first under `/usr/local/...`.
pub const freebsd_ca_cert_file_paths = [_][]const u8{
    "/usr/local/etc/ssl/cert.pem",
    "/etc/ssl/cert.pem",
    "/usr/local/share/certs/ca-root-nss.crt",
};

/// FreeBSD CA directories, matching Go crypto/x509 root_bsd.go.
pub const freebsd_ca_cert_dir_paths = [_][]const u8{
    "/etc/ssl/certs",
    "/usr/local/share/certs",
};

pub const TlsBuffers = struct {
    read_buf: [std.crypto.tls.Client.min_buffer_len]u8 = undefined,
    write_buf: [2048]u8 = undefined,
};

pub const RawConn = struct {
    allocator: std.mem.Allocator,
    stream: net.Stream,
    read_timeout_ms: u64,
    write_timeout_ms: u64,
    stream_reader: net.Stream.Reader,
    stream_writer: net.Stream.Writer,
    tls_client: ?std.crypto.tls.Client = null,
    tls_bufs: ?*TlsBuffers = null,
    socket_read_buf: [std.crypto.tls.Client.min_buffer_len]u8 = undefined,
    socket_write_buf: [std.crypto.tls.Client.min_buffer_len]u8 = undefined,
    closed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn connect(
        allocator: std.mem.Allocator,
        host: []const u8,
        port: u16,
        use_tls: bool,
        ignore_unsafe_cert: bool,
        custom_dns: []const u8,
        timeout_ms: u64,
    ) !*RawConn {
        return connectWithFamily(allocator, host, port, use_tls, ignore_unsafe_cert, custom_dns, .any, timeout_ms);
    }

    pub fn connectWithFamily(
        allocator: std.mem.Allocator,
        host: []const u8,
        port: u16,
        use_tls: bool,
        ignore_unsafe_cert: bool,
        custom_dns: []const u8,
        family: AddressFamily,
        timeout_ms: u64,
    ) !*RawConn {
        if (compat.isShutdownRequested()) return error.ShutdownRequested;
        const addrs = try dns.resolveHostWithTimeout(allocator, host, port, custom_dns, timeout_ms);
        defer allocator.free(addrs);
        var last_err: ?anyerror = null;
        for (addrs) |addr| {
            if (!familyMatches(addr, family)) continue;
            var addr_buf: [96]u8 = undefined;
            debug.log("tcp connect start {s}:{d} via {s} tls={}", .{ host, port, formatAddress(&addr_buf, addr), use_tls });
            return connectResolved(allocator, addr, host, use_tls, ignore_unsafe_cert, timeout_ms) catch |err| {
                if (err == error.ShutdownRequested) return err;
                last_err = err;
                debug.log("tcp connect failed via {s}: {s}", .{ formatAddress(&addr_buf, addr), @errorName(err) });
                continue;
            };
        }
        return last_err orelse error.ConnectFailed;
    }

    pub fn connectResolved(
        allocator: std.mem.Allocator,
        addr: net.Address,
        tls_host: []const u8,
        use_tls: bool,
        ignore_unsafe_cert: bool,
        timeout_ms: u64,
    ) !*RawConn {
        const stream = try connectStreamAddress(addr, timeout_ms);

        var addr_buf: [96]u8 = undefined;
        debug.log("tcp connect established via {s}", .{formatAddress(&addr_buf, addr)});
        return fromConnectedStream(allocator, stream, tls_host, use_tls, ignore_unsafe_cert, timeout_ms);
    }

    /// Takes ownership even when allocation or TLS negotiation fails.
    pub fn fromConnectedStream(allocator: std.mem.Allocator, stream: net.Stream, tls_host: []const u8, use_tls: bool, ignore_unsafe_cert: bool, io_timeout_ms: u64) !*RawConn {
        errdefer net.close(stream);
        return fromStreamWithTimeout(allocator, stream, tls_host, use_tls, ignore_unsafe_cert, io_timeout_ms);
    }

    pub fn fromStream(
        allocator: std.mem.Allocator,
        stream: net.Stream,
        tls_host: []const u8,
        use_tls: bool,
        ignore_unsafe_cert: bool,
    ) !*RawConn {
        return fromStreamWithTimeout(allocator, stream, tls_host, use_tls, ignore_unsafe_cert, 0);
    }

    fn fromStreamWithTimeout(
        allocator: std.mem.Allocator,
        stream: net.Stream,
        tls_host: []const u8,
        use_tls: bool,
        ignore_unsafe_cert: bool,
        timeout_ms: u64,
    ) !*RawConn {
        const raw = try allocator.create(RawConn);
        errdefer allocator.destroy(raw);
        raw.* = .{
            .allocator = allocator,
            .stream = stream,
            .read_timeout_ms = timeout_ms,
            .write_timeout_ms = timeout_ms,
            .stream_reader = undefined,
            .stream_writer = undefined,
        };
        raw.stream_reader = net.readerWithTimeout(raw.stream, &raw.socket_read_buf, &raw.read_timeout_ms);
        raw.stream_writer = net.writerWithTimeout(raw.stream, &raw.socket_write_buf, &raw.write_timeout_ms);
        if (use_tls) try raw.startTls(tls_host, ignore_unsafe_cert);
        return raw;
    }

    pub fn setReadTimeout(self: *RawConn, timeout_ms: u64) !void {
        try net.setStreamReadTimeout(self.stream, timeout_ms);
        const old_timeout_ms = self.read_timeout_ms;
        self.read_timeout_ms = timeout_ms;
        if ((old_timeout_ms == 0) != (timeout_ms == 0)) {
            // Switch the I/O backend while preserving any buffered input.
            self.stream_reader.io = net.readerWithTimeout(
                self.stream,
                &self.socket_read_buf,
                &self.read_timeout_ms,
            ).io;
        }
    }

    /// Preserve buffered output when switching the writer backend.
    pub fn setWriteTimeout(self: *RawConn, timeout_ms: u64) !void {
        try net.setStreamWriteTimeout(self.stream, timeout_ms);
        const old_timeout_ms = self.write_timeout_ms;
        self.write_timeout_ms = timeout_ms;
        if ((old_timeout_ms == 0) != (timeout_ms == 0)) {
            self.stream_writer.io = net.writerWithTimeout(
                self.stream,
                &self.socket_write_buf,
                &self.write_timeout_ms,
            ).io;
        }
    }

    pub fn startTls(self: *RawConn, tls_host: []const u8, ignore_unsafe_cert: bool) !void {
        if (self.tls_client != null) return error.TlsAlreadyStarted;
        if (std.http.Client.disable_tls) return error.TlsInitializationFailed;
        const tls_bufs = try self.allocator.create(TlsBuffers);
        errdefer self.allocator.destroy(tls_bufs);
        var random_buffer: [std.crypto.tls.Client.Options.entropy_len]u8 = undefined;
        std.Options.debug_io.random(&random_buffer);
        if (ignore_unsafe_cert) {
            self.tls_client = std.crypto.tls.Client.init(
                &self.stream_reader.interface,
                &self.stream_writer.interface,
                .{
                    .host = .{ .explicit = tls_host },
                    .ca = .{ .no_verification = {} },
                    .read_buffer = tls_bufs.read_buf[0..],
                    .write_buffer = tls_bufs.write_buf[0..],
                    .entropy = &random_buffer,
                    .realtime_now = std.Io.Timestamp.now(std.Options.debug_io, .real),
                    .allow_truncation_attacks = true,
                },
            ) catch |err| {
                if (compat.isShutdownRequested()) return error.ShutdownRequested;
                debug.log("tls handshake failed host={s} verify=off: {s}", .{ tls_host, @errorName(err) });
                return err;
            };
        } else {
            _ = ensureCaBundle() catch |err| {
                debug.log("tls ca bundle load failed host={s}: {s}", .{ tls_host, @errorName(err) });
                return err;
            };
            self.tls_client = std.crypto.tls.Client.init(
                &self.stream_reader.interface,
                &self.stream_writer.interface,
                .{
                    .host = .{ .explicit = tls_host },
                    .ca = .{ .bundle = .{
                        .gpa = std.heap.page_allocator,
                        .io = std.Options.debug_io,
                        .lock = &ca_bundle_lock,
                        .bundle = &cached_ca_bundle,
                    } },
                    .read_buffer = tls_bufs.read_buf[0..],
                    .write_buffer = tls_bufs.write_buf[0..],
                    .entropy = &random_buffer,
                    .realtime_now = std.Io.Timestamp.now(std.Options.debug_io, .real),
                    .allow_truncation_attacks = true,
                },
            ) catch |err| {
                if (compat.isShutdownRequested()) return error.ShutdownRequested;
                debug.log("tls handshake failed host={s} verify=on: {s}", .{ tls_host, @errorName(err) });
                return err;
            };
        }
        self.tls_bufs = tls_bufs;
    }

    pub fn shutdown(self: *RawConn) void {
        if (self.closed.swap(true, .acq_rel)) return;
        net.close(self.stream);
    }

    extern "kernel32" fn CancelIoEx(std.os.windows.HANDLE, ?*anyopaque) callconv(.winapi) std.os.windows.BOOL;

    /// Shutdown rejects later sends. Cancel requests already queued in Winsock
    /// without recycling the handle underneath the reader or writer.
    pub fn interrupt(self: *RawConn) void {
        self.stream.shutdown(std.Options.debug_io, .both) catch {};
        if (builtin.os.tag == .windows) _ = CancelIoEx(self.stream.socket.handle, null);
    }

    pub fn close(self: *RawConn) void {
        self.shutdown();
        if (self.tls_bufs) |tls_bufs| self.allocator.destroy(tls_bufs);
        self.allocator.destroy(self);
    }

    pub fn reader(self: *RawConn) *std.Io.Reader {
        if (self.tls_client) |*tls| return &tls.reader;
        return &self.stream_reader.interface;
    }

    pub fn writer(self: *RawConn) *std.Io.Writer {
        if (self.tls_client) |*tls| return &tls.writer;
        return &self.stream_writer.interface;
    }

    pub fn flush(self: *RawConn) !void {
        try self.writer().flush();
        try self.stream_writer.interface.flush();
    }
};

fn caBundleIsFresh() bool {
    const loaded_ms = cached_ca_bundle_loaded_ms orelse return false;
    return cached_ca_bundle.map.count() != 0 and
        compat.monotonicMilliTimestamp() - loaded_ms < ca_bundle_ttl_ms;
}

fn ensureCaBundle() !bool {
    const io = std.Options.debug_io;
    {
        try ca_bundle_lock.lockShared(io);
        defer ca_bundle_lock.unlockShared(io);
        if (caBundleIsFresh()) return false;
    }

    try ca_bundle_lock.lock(io);
    defer ca_bundle_lock.unlock(io);
    if (caBundleIsFresh()) return false;

    var previous_bundle = try loadCaBundle();
    std.mem.swap(std.crypto.Certificate.Bundle, &cached_ca_bundle, &previous_bundle);
    cached_ca_bundle_loaded_ms = compat.monotonicMilliTimestamp();
    previous_bundle.deinit(std.heap.page_allocator);
    return true;
}

fn loadCaBundle() !std.crypto.Certificate.Bundle {
    if (std.http.Client.disable_tls) return error.TlsInitializationFailed;
    var bundle: std.crypto.Certificate.Bundle = .empty;
    errdefer bundle.deinit(std.heap.page_allocator);
    if (builtin.os.tag == .freebsd) {
        try loadCaBundleFreeBsd(&bundle);
    } else {
        try bundle.rescan(std.heap.page_allocator, std.Options.debug_io, std.Io.Timestamp.now(std.Options.debug_io, .real));
    }
    return bundle;
}

fn loadCaBundleFreeBsd(bundle: *std.crypto.Certificate.Bundle) !void {
    try loadCaBundleFromCandidatePaths(
        bundle,
        std.heap.page_allocator,
        std.Options.debug_io,
        std.Io.Timestamp.now(std.Options.debug_io, .real),
        &freebsd_ca_cert_file_paths,
        &freebsd_ca_cert_dir_paths,
    );
}

/// Load CA certs by trying file paths then directories (Go root_bsd-style).
/// Files: stop after the first successful load. Directories: always scan all.
/// Continues on FileNotFound/AccessDenied for individual candidates so a
/// locked `/etc/ssl/cert.pem` does not block ca_root_nss under `/usr/local`.
pub fn loadCaBundleFromCandidatePaths(
    bundle: *std.crypto.Certificate.Bundle,
    gpa: std.mem.Allocator,
    io: std.Io,
    now: std.Io.Timestamp,
    file_paths: []const []const u8,
    dir_paths: []const []const u8,
) !void {
    bundle.bytes.clearRetainingCapacity();
    bundle.map.clearRetainingCapacity();

    var last_err: ?anyerror = null;
    var loaded_file = false;
    var loaded_dir = false;

    // Files: stop after the first successful load (Go crypto/x509 root_bsd.go).
    for (file_paths) |cert_file_path| {
        if (bundle.addCertsFromFilePathAbsolute(gpa, io, now, cert_file_path)) |_| {
            loaded_file = true;
            debug.log("tls ca bundle loaded from file {s}", .{cert_file_path});
            break;
        } else |err| switch (err) {
            error.FileNotFound, error.AccessDenied => {
                last_err = err;
                continue;
            },
            else => |e| return e,
        }
    }

    // Directories: always scan all candidates, even after a successful file load.
    for (dir_paths) |cert_dir_path| {
        if (bundle.addCertsFromDirPathAbsolute(gpa, io, now, cert_dir_path)) |_| {
            loaded_dir = true;
            debug.log("tls ca bundle loaded from dir {s}", .{cert_dir_path});
        } else |err| switch (err) {
            error.FileNotFound, error.AccessDenied => {
                last_err = err;
                continue;
            },
            else => |e| return e,
        }
    }

    if (!loaded_file and !loaded_dir) return last_err orelse error.FileNotFound;

    bundle.bytes.shrinkAndFree(gpa, bundle.bytes.items.len);
}

pub fn rescanCaBundleForTest() !void {
    if (std.http.Client.disable_tls) return;
    var bundle = try loadCaBundle();
    defer bundle.deinit(std.heap.page_allocator);
}

pub fn refreshCaBundleForTest(age_ms: i64) !bool {
    {
        const io = std.Options.debug_io;
        try ca_bundle_lock.lock(io);
        defer ca_bundle_lock.unlock(io);
        if (cached_ca_bundle_loaded_ms != null) {
            cached_ca_bundle_loaded_ms = compat.monotonicMilliTimestamp() - age_ms;
        }
    }
    return ensureCaBundle();
}

pub fn resolveAddresses(
    allocator: std.mem.Allocator,
    host: []const u8,
    port: u16,
    custom_dns: []const u8,
) ![]net.Address {
    return dns.resolveHost(allocator, host, port, custom_dns);
}

pub fn resolveAddressesUntil(
    allocator: std.mem.Allocator,
    host: []const u8,
    port: u16,
    custom_dns: []const u8,
    deadline_ms: i64,
) ![]net.Address {
    return dns.resolveHostUntil(allocator, host, port, custom_dns, deadline_ms);
}

pub fn familyMatches(addr: net.Address, family: AddressFamily) bool {
    return switch (family) {
        .any => true,
        .ipv4 => net.isIpv4(addr),
        .ipv6 => net.isIpv6(addr),
    };
}

fn connectStreamAddress(addr: net.Address, timeout_ms: u64) !net.Stream {
    _ = builtin;
    return net.connectWithTimeout(addr, timeout_ms);
}

pub fn formatAddress(buf: *[96]u8, addr: net.Address) []const u8 {
    var writer: std.Io.Writer = .fixed(buf);
    addr.format(&writer) catch return "<invalid-address>";
    return writer.buffered();
}
