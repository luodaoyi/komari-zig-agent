//! Network I/O helpers for the agent and tests.

const builtin = @import("builtin");
const std = @import("std");

pub const net = std.Io.net;
pub const Address = net.IpAddress;
pub const Stream = net.Stream;

const tcp = @import("net/connect.zig");
pub const setShutdownWakeup = tcp.setShutdownWakeup;
pub const connect = tcp.connect;
pub const ConnectStart = tcp.ConnectStart;
pub const PollConnectSlot = tcp.PollConnectSlot;
pub const startNonblockingConnect = tcp.startNonblockingConnect;
pub const pollPendingConnects = tcp.pollPendingConnects;
pub const finalizeConnectedStream = tcp.finalizeConnectedStream;
pub const close = tcp.close;
pub const reader = tcp.reader;
pub const writer = tcp.writer;
pub const waitSocketReadyOrShutdown = tcp.waitSocketReadyOrShutdown;
pub const waitForConnectTimeoutForTest = tcp.waitForConnectTimeoutForTest;
const Winsock = tcp.Winsock;
const checkShutdown = tcp.checkShutdown;

/// Reuses one buffer and preserves the last successful count for one Windows connection table.
pub const WindowsConnectionTable = struct {
    buffer: []align(@alignOf(u32)) u8 = &.{},
    last_good: u32 = 0,
    low_usage_streak: u8 = 0,

    /// The caller serializes access. The reader follows the GetExtended*Table size contract
    /// and provides the size of one table row in bytes as `row_size`.
    pub fn count(self: *WindowsConnectionTable, allocator: std.mem.Allocator, table_reader: anytype) u64 {
        const insufficient_buffer = @intFromEnum(std.os.windows.Win32Error.INSUFFICIENT_BUFFER);
        const max_retries = 4;
        const headroom_bytes = 1024;
        const min_shrink_bytes = 64 * 1024;
        for (0..max_retries + 1) |attempt| {
            var size: u32 = @intCast(self.buffer.len);
            switch (table_reader.read(self.buffer, &size)) {
                0 => {
                    // Win32 can leave size unchanged on success.
                    var used_bytes = self.buffer.len;
                    if (self.buffer.len >= @sizeOf(u32)) {
                        const num_entries = std.mem.readInt(u32, self.buffer[0..4], .little);
                        self.last_good = num_entries;
                        used_bytes = @min(
                            self.buffer.len,
                            @sizeOf(u32) +| @as(usize, num_entries) *| table_reader.row_size,
                        );
                    }
                    if (self.buffer.len > min_shrink_bytes and used_bytes <= self.buffer.len / 4) {
                        self.low_usage_streak += 1;
                        if (self.low_usage_streak >= 8) {
                            self.low_usage_streak = 0;
                            const capacity = @max(used_bytes +| headroom_bytes, min_shrink_bytes);
                            self.buffer = allocator.realloc(self.buffer, capacity) catch break;
                        }
                    } else {
                        self.low_usage_streak = 0;
                    }
                    break;
                },
                insufficient_buffer => {
                    self.low_usage_streak = 0;
                    if (attempt == max_retries or size <= self.buffer.len) break;
                    self.buffer = allocator.realloc(self.buffer, size +| headroom_bytes) catch
                        break;
                },
                else => {
                    self.low_usage_streak = 0;
                    break;
                },
            }
        }
        return self.last_good;
    }
};

const LinuxSocketTimeval = extern struct {
    sec: c_long,
    usec: c_long,
};

pub fn parseIp(text: []const u8, p: u16) !Address {
    return Address.parse(text, p);
}

pub fn parseIpAndPort(text: []const u8) !Address {
    return Address.parseLiteral(text);
}

pub fn initIp4(bytes: [4]u8, p: u16) Address {
    return .{ .ip4 = .{ .bytes = bytes, .port = p } };
}

pub fn initIp6(bytes: [16]u8, p: u16, flow: u32, scope_id: u32) Address {
    return .{ .ip6 = .{
        .bytes = bytes,
        .port = p,
        .flow = flow,
        .interface = .{ .index = scope_id },
    } };
}

pub fn resolveOne(host: []const u8, p: u16) !Address {
    return Address.resolve(std.Options.debug_io, host, p);
}

pub fn resolveAll(allocator: std.mem.Allocator, host: []const u8, p: u16) ![]Address {
    const host_name = try net.HostName.init(host);
    var lookup_buffer: [32]net.HostName.LookupResult = undefined;
    var lookup_queue: std.Io.Queue(net.HostName.LookupResult) = .init(&lookup_buffer);
    try net.HostName.lookup(host_name, std.Options.debug_io, &lookup_queue, .{ .port = p });
    var out: std.ArrayList(Address) = .empty;
    errdefer out.deinit(allocator);
    while (lookup_queue.getOne(std.Options.debug_io)) |result| {
        switch (result) {
            .address => |addr| try out.append(allocator, addr),
            .canonical_name => {},
        }
    } else |err| {
        switch (err) {
            error.Closed => {},
            error.Canceled => return err,
        }
    }
    if (out.items.len == 0) return error.UnknownHostName;
    return out.toOwnedSlice(allocator);
}

pub fn family(addr: Address) std.posix.sa_family_t {
    return switch (addr) {
        .ip4 => std.posix.AF.INET,
        .ip6 => std.posix.AF.INET6,
    };
}

pub fn isIpv4(addr: Address) bool {
    return switch (addr) {
        .ip4 => true,
        .ip6 => false,
    };
}

pub fn isIpv6(addr: Address) bool {
    return switch (addr) {
        .ip4 => false,
        .ip6 => true,
    };
}

pub fn getPort(addr: Address) u16 {
    return addr.getPort();
}

pub fn connectWithTimeout(addr: Address, timeout_ms: u64) !Stream {
    try checkShutdown();
    if (timeout_ms == 0) return connect(addr);
    const started = try startNonblockingConnect(addr);
    const stream = switch (started) {
        .connected, .pending => |stream| stream,
    };
    errdefer close(stream);
    if (started == .pending) switch ((try pollPendingConnects(stream, null, timeout_ms))[0]) {
        .idle => return error.Timeout,
        .failed => |err| return err,
        .ready => {},
    };
    return finalizeConnectedStream(stream, timeout_ms);
}

pub fn addressEql(a: Address, b: Address) bool {
    return a.eql(&b);
}

const shutdown_reader_vtable: std.Io.VTable = blk: {
    var vtable = std.Io.failing.vtable.*;
    vtable.netRead = readOrShutdown;
    break :blk vtable;
};

/// Uses the configured receive timeout while waiting on the socket and wakeup.
pub fn readerWithTimeout(stream: Stream, buffer: []u8, timeout_ms: *u64) Stream.Reader {
    if (builtin.os.tag == .windows or timeout_ms.* == 0) return reader(stream, buffer);
    return stream.reader(.{ .userdata = timeout_ms, .vtable = &shutdown_reader_vtable }, buffer);
}

fn readOrShutdown(
    userdata: ?*anyopaque,
    fd: net.Socket.Handle,
    data: [][]u8,
) Stream.Reader.Error!usize {
    const timeout_ms: *const u64 = @ptrCast(@alignCast(userdata.?));
    const slice = for (data) |bytes| {
        if (bytes.len != 0) break bytes;
    } else return 0;
    const start = std.Io.Timestamp.now(std.Options.debug_io, .awake);

    while (true) {
        checkShutdown() catch return error.Canceled;
        const flags = std.posix.MSG.DONTWAIT;
        const recv_errno, const received = if (builtin.os.tag == .linux and !builtin.link_libc) blk: {
            const rc = std.os.linux.recvfrom(fd, slice.ptr, slice.len, flags, null, null);
            break :blk .{ std.os.linux.errno(rc), @as(isize, @bitCast(rc)) };
        } else blk: {
            const rc = std.c.recv(fd, slice.ptr, slice.len, flags);
            break :blk .{ std.posix.errno(rc), rc };
        };
        switch (recv_errno) {
            .SUCCESS => return @intCast(received),
            .AGAIN, .INTR => {},
            .CONNRESET => return error.ConnectionResetByPeer,
            .TIMEDOUT => return error.Timeout,
            .NOBUFS, .NOMEM => return error.SystemResources,
            .PIPE, .NOTCONN => return error.SocketUnconnected,
            .NETDOWN => return error.NetworkDown,
            else => return std.posix.unexpectedErrno(recv_errno),
        }
        const remaining_ms = remainingSocketTimeoutMs(start, timeout_ms.*);
        if (remaining_ms == 0) return error.Timeout;
        if (recv_errno == .INTR) continue;
        waitSocketReadyOrShutdown(fd, std.posix.POLL.IN, remaining_ms) catch |err| switch (err) {
            error.ShutdownRequested => return error.Canceled,
            else => |read_err| return read_err,
        };
    }
}

const shutdown_writer_vtable: std.Io.VTable = blk: {
    var vtable = std.Io.failing.vtable.*;
    vtable.netWrite = writeOrShutdown;
    break :blk vtable;
};

/// Uses the configured send timeout while waiting on the socket and wakeup.
pub fn writerWithTimeout(stream: Stream, buffer: []u8, timeout_ms: *u64) Stream.Writer {
    if (timeout_ms.* == 0) return writer(stream, buffer);
    return stream.writer(.{ .userdata = timeout_ms, .vtable = &shutdown_writer_vtable }, buffer);
}

extern "ws2_32" fn send(std.os.windows.HANDLE, [*]const u8, c_int, c_int) callconv(.winapi) c_int;

fn writeOrShutdown(
    userdata: ?*anyopaque,
    dest: net.Socket.Handle,
    header: []const u8,
    data: []const []const u8,
    splat: usize,
) Stream.Writer.Error!usize {
    const timeout_ms: *const u64 = @ptrCast(@alignCast(userdata.?));
    const slice = if (header.len != 0) header else blk: {
        const count = data.len -| @as(usize, @intFromBool(splat == 0));
        for (data[0..count]) |bytes| {
            if (bytes.len != 0) break :blk bytes;
        }
        return 0;
    };
    if (builtin.os.tag == .windows) {
        // SO_SNDTIMEO reports a Winsock code, not a Win32 GetLastError enum.
        // Stream.Writer has no Timeout variant, just like the POSIX branch below.
        const sent = send(dest, slice.ptr, @intCast(@min(slice.len, std.math.maxInt(c_int))), 0);
        if (sent > 0) return @intCast(sent);
        if (sent == 0) return error.SocketUnconnected;
        return switch (Winsock.WSAGetLastError()) {
            .connection_reset => error.ConnectionResetByPeer,
            .not_connected, .shutdown => error.SocketUnconnected,
            .network_down => error.NetworkDown,
            .no_buffers => error.SystemResources,
            else => error.Unexpected,
        };
    }
    const start = std.Io.Timestamp.now(std.Options.debug_io, .awake);

    while (true) {
        checkShutdown() catch return error.Canceled;
        // Preserve SIGPIPE suppression when the peer has closed the connection.
        const flags = std.posix.MSG.NOSIGNAL | std.posix.MSG.DONTWAIT;
        const send_errno, const sent = if (builtin.os.tag == .linux and !builtin.link_libc) blk: {
            const rc = std.os.linux.sendto(dest, slice.ptr, slice.len, flags, null, 0);
            break :blk .{ std.os.linux.errno(rc), @as(isize, @bitCast(rc)) };
        } else blk: {
            const rc = std.c.send(dest, slice.ptr, slice.len, flags);
            break :blk .{ std.posix.errno(rc), rc };
        };
        switch (send_errno) {
            .SUCCESS => return if (sent > 0) @intCast(sent) else error.Unexpected,
            .AGAIN, .INTR => {},
            .ALREADY => return error.FastOpenAlreadyInProgress,
            .CONNRESET => return error.ConnectionResetByPeer,
            .NOBUFS, .NOMEM => return error.SystemResources,
            .PIPE, .NOTCONN => return error.SocketUnconnected,
            .AFNOSUPPORT => return error.AddressFamilyUnsupported,
            .HOSTUNREACH => return error.HostUnreachable,
            .NETUNREACH => return error.NetworkUnreachable,
            .NETDOWN => return error.NetworkDown,
            else => return std.posix.unexpectedErrno(send_errno),
        }
        const remaining_ms = remainingSocketTimeoutMs(start, timeout_ms.*);
        if (remaining_ms == 0) return error.Unexpected; // Stream.Writer.Error has no Timeout.
        if (send_errno == .INTR) continue;
        waitSocketReadyOrShutdown(dest, std.posix.POLL.OUT, remaining_ms) catch |err| switch (err) {
            error.ShutdownRequested => return error.Canceled,
            error.Timeout => return error.Unexpected,
            else => |write_err| return write_err,
        };
    }
}

pub fn remainingSocketTimeoutMs(start: std.Io.Timestamp, timeout_ms: u64) u64 {
    const now = std.Io.Timestamp.now(std.Options.debug_io, .awake);
    const elapsed_ms: u64 = @intCast(@max(0, start.durationTo(now).toMilliseconds()));
    return timeout_ms -| elapsed_ms;
}

pub const SockAddr = struct {
    storage: std.posix.sockaddr.storage = undefined,
    len: std.posix.socklen_t,

    pub fn ptr(self: *const SockAddr) *const std.posix.sockaddr {
        return @ptrCast(@alignCast(&self.storage));
    }
};

const PosixAddress = extern union {
    any: std.posix.sockaddr,
    in: std.posix.sockaddr.in,
    in6: std.posix.sockaddr.in6,
};

pub fn sockAddr(addr: Address) SockAddr {
    var out: SockAddr = undefined;
    var posix_addr: PosixAddress = undefined;
    out.len = addressToPosix(addr, &posix_addr);
    out.storage = undefined;
    @memset(std.mem.asBytes(&out.storage), 0);
    @memcpy(std.mem.asBytes(&out.storage)[0..out.len], std.mem.asBytes(&posix_addr)[0..out.len]);
    return out;
}

fn addressToPosix(addr: Address, storage: *PosixAddress) std.posix.socklen_t {
    return switch (addr) {
        .ip4 => |ip4| {
            storage.in = .{
                .port = std.mem.nativeToBig(u16, ip4.port),
                .addr = @bitCast(ip4.bytes),
            };
            return @sizeOf(std.posix.sockaddr.in);
        },
        .ip6 => |ip6| {
            storage.in6 = .{
                .port = std.mem.nativeToBig(u16, ip6.port),
                .flowinfo = ip6.flow,
                .addr = ip6.bytes,
                .scope_id = ip6.interface.index,
            };
            return @sizeOf(std.posix.sockaddr.in6);
        },
    };
}

const SocketOptions = if (builtin.os.tag == .windows) std.os.windows.ws2_32.SO else std.posix.SO;

pub fn setStreamReadTimeout(stream: Stream, timeout_ms: u64) !void {
    try setStreamTimeout(stream, timeout_ms, SocketOptions.RCVTIMEO);
}

pub fn setStreamTimeouts(stream: Stream, timeout_ms: u64) !void {
    try setStreamReadTimeout(stream, timeout_ms);
    try setStreamWriteTimeout(stream, timeout_ms);
}

/// Change only the socket send deadline.
pub fn setStreamWriteTimeout(stream: Stream, timeout_ms: u64) !void {
    try setStreamTimeout(stream, timeout_ms, SocketOptions.SNDTIMEO);
}

fn setStreamTimeout(stream: Stream, timeout_ms: u64, comptime option: comptime_int) !void {
    if (builtin.os.tag == .windows) {
        const ms: std.os.windows.DWORD = @intCast(@min(timeout_ms, std.math.maxInt(u32)));
        if (Winsock.setsockopt(
            stream.socket.handle,
            std.os.windows.ws2_32.SOL.SOCKET,
            option,
            std.mem.asBytes(&ms),
            @sizeOf(@TypeOf(ms)),
        ) != 0) return Winsock.unexpected(Winsock.WSAGetLastError());
    } else {
        // SO_{RCV,SND}TIMEO use the kernel's legacy long/long ABI on
        // 32-bit Linux. Zig 0.16's std.posix.timeval is time64 there and
        // is rejected with EDOM (TimeoutTooBig), notably on MIPS/OpenWrt.
        const tv = if (builtin.os.tag == .linux)
            timeoutToLinuxSocketTimeval(timeout_ms)
        else
            timeoutToTimeval(timeout_ms);
        try std.posix.setsockopt(
            stream.socket.handle,
            std.posix.SOL.SOCKET,
            option,
            std.mem.asBytes(&tv),
        );
    }
}

fn timeoutToLinuxSocketTimeval(timeout_ms: u64) LinuxSocketTimeval {
    const seconds = timeout_ms / 1000;
    const microseconds = (timeout_ms % 1000) * 1000;
    return .{
        .sec = std.math.cast(c_long, seconds) orelse std.math.maxInt(c_long),
        .usec = @intCast(microseconds),
    };
}

pub fn socketTimeoutSmoke(timeout_ms: u64) !void {
    const addr = initIp4(.{ 127, 0, 0, 1 }, 0);
    const fd = switch (builtin.os.tag) {
        .linux => try socketLinux(
            std.posix.AF.INET,
            std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC,
            std.posix.IPPROTO.TCP,
        ),
        .windows => try Winsock.open(addr),
        else => return,
    };
    const stream: Stream = .{ .socket = .{ .handle = fd, .address = addr } };
    defer close(stream);
    try setStreamTimeouts(stream, timeout_ms);
}

pub fn linuxSocketTimevalSize() usize {
    return @sizeOf(LinuxSocketTimeval);
}

pub fn timeoutToTimeval(timeout_ms: u64) std.posix.timeval {
    const Timeval = std.posix.timeval;
    const sec_type = @FieldType(Timeval, "sec");
    const usec_type = @FieldType(Timeval, "usec");
    const seconds = timeout_ms / 1000;
    const microseconds = (timeout_ms % 1000) * 1000;
    return .{
        .sec = std.math.cast(sec_type, seconds) orelse std.math.maxInt(sec_type),
        .usec = std.math.cast(usec_type, microseconds) orelse std.math.maxInt(usec_type),
    };
}

pub fn socketLinux(domain: u32, socket_type: u32, protocol: u32) !std.posix.fd_t {
    const rc = std.os.linux.socket(domain, socket_type, protocol);
    return switch (std.os.linux.errno(rc)) {
        .SUCCESS => @intCast(rc),
        .ACCES, .PERM => error.AccessDenied,
        .AFNOSUPPORT => error.AddressFamilyUnsupported,
        .PROTONOSUPPORT => error.ProtocolNotSupported,
        .NFILE => error.SystemFdQuotaExceeded,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NOBUFS, .NOMEM => error.SystemResources,
        else => |err| std.posix.unexpectedErrno(err),
    };
}

/// A marker queued after dispatch must be first if the client made no extra dials.
pub fn hasPendingConnectionForTest(server: *net.Server) !bool {
    const io = std.testing.io;
    const marker = try server.socket.address.connect(io, .{ .mode = .stream });
    defer marker.close(io);
    var out = marker.writer(io, &.{});
    try out.interface.writeAll(&.{0});
    const next = try server.accept(io);
    defer next.close(io);
    var buf: [1]u8 = undefined;
    var input = next.reader(io, &buf);
    return (input.interface.takeByte() catch return true) != 0;
}
