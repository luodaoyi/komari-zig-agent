//! Network I/O helpers for the agent and tests.

const builtin = @import("builtin");
const std = @import("std");

pub const net = std.Io.net;
pub const Address = net.IpAddress;
pub const Stream = net.Stream;

var shutdown_read_fd: ?std.posix.fd_t = null;
var isShutdownRequested: ?*const fn () bool = null;

/// Supplies the process-wide wakeup before starting network workers.
pub fn setShutdownWakeup(read_fd: ?std.posix.fd_t, requested: ?*const fn () bool) void {
    shutdown_read_fd = read_fd;
    isShutdownRequested = requested;
}

fn checkShutdown() error{ShutdownRequested}!void {
    if (isShutdownRequested) |requested| {
        if (requested()) return error.ShutdownRequested;
    }
}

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

pub fn connect(addr: Address) !Stream {
    if (builtin.os.tag == .windows) return connectWithTimeoutWindows(addr, 0);
    return addr.connect(std.Options.debug_io, .{ .mode = .stream });
}

pub fn connectWithTimeout(addr: Address, timeout_ms: u64) !Stream {
    try checkShutdown();
    if (timeout_ms == 0) return connect(addr);
    const stream = switch (builtin.os.tag) {
        .linux => try connectWithTimeoutLinux(addr, timeout_ms),
        .windows => try connectWithTimeoutWindows(addr, timeout_ms),
        else => try connectWithTimeoutPosix(addr, timeout_ms),
    };
    errdefer close(stream);
    try setStreamTimeouts(stream, timeout_ms);
    return stream;
}

pub fn close(stream: Stream) void {
    if (builtin.os.tag == .windows) {
        _ = Winsock.closesocket(stream.socket.handle);
        return;
    }
    stream.close(std.Options.debug_io);
}

pub fn reader(stream: Stream, buffer: []u8) Stream.Reader {
    return stream.reader(if (builtin.os.tag == .windows) Winsock.io else std.Options.debug_io, buffer);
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
    waitSocketReadyOrShutdown(fd, std.posix.POLL.IN, timeout_ms.*) catch |err| switch (err) {
        error.ShutdownRequested => return error.Canceled,
        else => |read_err| return read_err,
    };
    const io = std.Options.debug_io;
    return io.vtable.netRead(io.userdata, fd, data);
}

pub fn writer(stream: Stream, buffer: []u8) Stream.Writer {
    return stream.writer(if (builtin.os.tag == .windows) Winsock.io else std.Options.debug_io, buffer);
}

const shutdown_writer_vtable: std.Io.VTable = blk: {
    var vtable = std.Io.failing.vtable.*;
    vtable.netWrite = writeOrShutdown;
    break :blk vtable;
};

/// Uses the configured send timeout while waiting on the socket and wakeup.
pub fn writerWithTimeout(stream: Stream, buffer: []u8, timeout_ms: *u64) Stream.Writer {
    if (builtin.os.tag == .windows or timeout_ms.* == 0) return writer(stream, buffer);
    return stream.writer(.{ .userdata = timeout_ms, .vtable = &shutdown_writer_vtable }, buffer);
}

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
    checkShutdown() catch return error.Canceled;
    const start = std.Io.Timestamp.now(std.Options.debug_io, .awake);
    const saved_flags = try socketFcntl(dest, std.posix.F.GETFL, 0);
    const nonblock: u32 = @bitCast(std.posix.O{ .NONBLOCK = true });
    const changed_flags = saved_flags & nonblock == 0;
    if (changed_flags) _ = try socketFcntl(dest, std.posix.F.SETFL, saved_flags | nonblock);
    defer if (changed_flags) {
        _ = socketFcntl(dest, std.posix.F.SETFL, saved_flags) catch |err| {
            std.log.warn("Restoring socket flags failed ({t})", .{err});
        };
    };

    while (true) {
        checkShutdown() catch return error.Canceled;
        // Preserve SIGPIPE suppression when the peer has closed the connection.
        const flags = std.posix.MSG.NOSIGNAL;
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

fn socketFcntl(fd: std.posix.fd_t, cmd: c_int, flags: u32) std.posix.UnexpectedError!u32 {
    while (true) {
        const errno, const result = if (builtin.os.tag == .linux and !builtin.link_libc) blk: {
            const rc = std.os.linux.fcntl(fd, cmd, flags);
            break :blk .{ std.os.linux.errno(rc), @as(u32, @truncate(rc)) };
        } else blk: {
            const rc = std.c.fcntl(fd, cmd, @as(c_int, @bitCast(flags)));
            break :blk .{ std.posix.errno(rc), @as(u32, @bitCast(rc)) };
        };
        switch (errno) {
            .SUCCESS => return result,
            .INTR => continue,
            else => return std.posix.unexpectedErrno(errno),
        }
    }
}

fn remainingSocketTimeoutMs(start: std.Io.Timestamp, timeout_ms: u64) u64 {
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

fn connectWithTimeoutLinux(addr: Address, timeout_ms: u64) !Stream {
    const socket_type = std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC | std.posix.SOCK.NONBLOCK;
    const fd = try socketLinux(@intCast(family(addr)), socket_type, std.posix.IPPROTO.TCP);
    errdefer _ = std.os.linux.close(fd);

    const sa = sockAddr(addr);
    switch (std.os.linux.errno(std.os.linux.connect(fd, sa.ptr(), sa.len))) {
        .SUCCESS => {},
        .INPROGRESS, .ALREADY, .AGAIN => try waitForConnectPosix(fd, timeout_ms),
        else => |err| return std.posix.unexpectedErrno(err),
    }

    try clearNonblockingLinux(fd);
    return .{ .socket = .{ .handle = fd, .address = addr } };
}

fn connectWithTimeoutPosix(addr: Address, timeout_ms: u64) !Stream {
    const fd = std.c.socket(@intCast(family(addr)), std.posix.SOCK.STREAM, std.posix.IPPROTO.TCP);
    if (fd < 0) return std.posix.unexpectedErrno(std.posix.errno(fd));
    errdefer _ = std.c.close(fd);

    try checkFcntl(std.c.fcntl(fd, std.posix.F.SETFD, @as(c_int, std.posix.FD_CLOEXEC)));
    const nonblocking: c_int = @bitCast(std.posix.O{ .NONBLOCK = true });
    try checkFcntl(std.c.fcntl(fd, std.posix.F.SETFL, nonblocking));
    const sa = sockAddr(addr);
    switch (std.posix.errno(std.c.connect(fd, sa.ptr(), sa.len))) {
        .SUCCESS => {},
        .INPROGRESS, .ALREADY, .AGAIN => try waitForConnectPosix(fd, timeout_ms),
        else => |err| return connectErrno(err),
    }
    try checkFcntl(std.c.fcntl(fd, std.posix.F.SETFL, @as(c_int, 0)));
    return .{ .socket = .{ .handle = fd, .address = addr } };
}

fn checkFcntl(result: c_int) !void {
    if (result < 0) return std.posix.unexpectedErrno(std.posix.errno(result));
}

fn setStreamTimeouts(stream: Stream, timeout_ms: u64) !void {
    switch (builtin.os.tag) {
        .windows => {
            const ms: std.os.windows.DWORD = @intCast(@min(timeout_ms, std.math.maxInt(u32)));
            const ws2_32 = std.os.windows.ws2_32;
            for ([_]c_int{ ws2_32.SO.RCVTIMEO, ws2_32.SO.SNDTIMEO }) |option| {
                if (Winsock.setsockopt(
                    stream.socket.handle,
                    ws2_32.SOL.SOCKET,
                    option,
                    std.mem.asBytes(&ms),
                    @sizeOf(@TypeOf(ms)),
                ) != 0) return Winsock.unexpected(Winsock.WSAGetLastError());
            }
        },
        .linux => {
            // SO_{RCV,SND}TIMEO use the kernel's legacy long/long ABI on
            // 32-bit Linux. Zig 0.16's std.posix.timeval is time64 there and
            // is rejected with EDOM (TimeoutTooBig), notably on MIPS/OpenWrt.
            const tv = timeoutToLinuxSocketTimeval(timeout_ms);
            try std.posix.setsockopt(stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&tv));
            try std.posix.setsockopt(stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&tv));
        },
        else => {
            const tv = timeoutToTimeval(timeout_ms);
            try std.posix.setsockopt(stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&tv));
            try std.posix.setsockopt(stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&tv));
        },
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

fn timeoutToTimeval(timeout_ms: u64) std.posix.timeval {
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

fn socketLinux(domain: u32, socket_type: u32, protocol: u32) !std.posix.fd_t {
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

/// Waits for socket readiness, giving shutdown priority if both fds are ready.
pub fn waitSocketReadyOrShutdown(fd: std.posix.fd_t, events: i16, timeout_ms: u64) !void {
    var fds = [_]std.posix.pollfd{
        .{ .fd = fd, .events = events, .revents = 0 },
        .{ .fd = shutdown_read_fd orelse -1, .events = std.posix.POLL.IN, .revents = 0 },
    };
    const start = std.Io.Timestamp.now(std.Options.debug_io, .awake);
    var remaining_ms = timeout_ms;
    while (true) {
        try checkShutdown();
        const ready = std.posix.system.poll(&fds, fds.len, pollTimeoutMs(remaining_ms));
        switch (std.posix.errno(ready)) {
            .SUCCESS => {
                if (fds[1].revents & std.posix.POLL.IN != 0) return error.ShutdownRequested;
                try checkShutdown();
                if (ready != 0) return;
            },
            .INTR => {},
            .NOMEM => return error.SystemResources,
            else => |err| return std.posix.unexpectedErrno(err),
        }
        remaining_ms = remainingSocketTimeoutMs(start, timeout_ms);
        if (remaining_ms == 0) return error.Timeout;
    }
}

fn waitForConnectPosix(fd: std.posix.fd_t, timeout_ms: u64) !void {
    try waitSocketReadyOrShutdown(fd, std.posix.POLL.OUT, timeout_ms);
    var err_code: c_int = 0;
    var err_len: std.posix.socklen_t = @sizeOf(c_int);
    const socket_errno = if (builtin.os.tag == .linux)
        std.os.linux.errno(std.os.linux.getsockopt(
            fd,
            std.posix.SOL.SOCKET,
            std.posix.SO.ERROR,
            std.mem.asBytes(&err_code).ptr,
            &err_len,
        ))
    else
        std.posix.errno(std.c.getsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.ERROR, &err_code, &err_len));
    switch (socket_errno) {
        .SUCCESS => {},
        else => |err| return std.posix.unexpectedErrno(err),
    }
    if (err_code == 0) return;
    return connectErrno(@enumFromInt(err_code));
}

fn connectErrno(err: std.posix.E) anyerror {
    return switch (err) {
        .CONNREFUSED => error.ConnectionRefused,
        .HOSTUNREACH => error.HostUnreachable,
        .NETUNREACH => error.NetworkUnreachable,
        .NETDOWN => error.NetworkDown,
        .TIMEDOUT => error.Timeout,
        .ACCES, .PERM => error.AccessDenied,
        else => std.posix.unexpectedErrno(err),
    };
}

fn clearNonblockingLinux(fd: std.posix.fd_t) !void {
    const current_rc = std.os.linux.fcntl(fd, std.posix.F.GETFL, 0);
    const current_bits: u32 = switch (std.os.linux.errno(current_rc)) {
        .SUCCESS => @intCast(current_rc),
        else => |err| return std.posix.unexpectedErrno(err),
    };
    var next_flags: std.posix.O = @bitCast(current_bits);
    next_flags.NONBLOCK = false;
    const next_bits: u32 = @bitCast(next_flags);
    switch (std.os.linux.errno(std.os.linux.fcntl(fd, std.posix.F.SETFL, @as(usize, next_bits)))) {
        .SUCCESS => {},
        else => |err| return std.posix.unexpectedErrno(err),
    }
}

fn pollTimeoutMs(timeout_ms: u64) i32 {
    return std.math.cast(i32, timeout_ms) orelse std.math.maxInt(i32);
}

/// Waits on an unconnected TCP socket with no connect result to report.
pub fn waitForConnectTimeoutForTest(timeout_ms: u64) !void {
    const socket = try Winsock.open(initIp4(.{ 127, 0, 0, 1 }, 0));
    defer _ = Winsock.closesocket(socket);
    try Winsock.waitForConnect(socket, timeout_ms);
}

fn connectWithTimeoutWindows(addr: Address, timeout_ms: u64) !Stream {
    try checkShutdown();
    const socket = try Winsock.open(addr);
    errdefer _ = Winsock.closesocket(socket);

    var nonblocking: u32 = 1;
    if (timeout_ms != 0) try Winsock.setNonblocking(socket, &nonblocking);
    const sa = sockAddr(addr);
    if (Winsock.connect(socket, sa.ptr(), @intCast(sa.len)) != 0) {
        const code = Winsock.WSAGetLastError();
        if (timeout_ms == 0 or code != .would_block) return Winsock.connectError(code);
        try Winsock.waitForConnect(socket, timeout_ms);
    }
    if (timeout_ms != 0) {
        nonblocking = 0;
        try Winsock.setNonblocking(socket, &nonblocking);
    }
    return .{ .socket = .{ .handle = socket, .address = addr } };
}

const Winsock = struct {
    const windows = std.os.windows;
    const ws2_32 = windows.ws2_32;
    const Socket = windows.HANDLE;
    const SocketSet = extern struct {
        count: u32,
        sockets: [64]Socket,
    };
    const Code = enum(c_int) {
        access_denied = 10013,
        would_block = 10035,
        network_down = 10050,
        network_unreachable = 10051,
        connection_reset = 10054,
        no_buffers = 10055,
        not_connected = 10057,
        shutdown = 10058,
        timed_out = 10060,
        connection_refused = 10061,
        host_unreachable = 10065,
        _,
    };

    extern "ws2_32" fn WSAStartup(u16, *anyopaque) callconv(.winapi) Code;
    extern "ws2_32" fn WSAGetLastError() callconv(.winapi) Code;
    extern "ws2_32" fn WSASocketW(c_int, c_int, c_int, ?*anyopaque, u32, u32) callconv(.winapi) Socket;
    extern "ws2_32" fn closesocket(Socket) callconv(.winapi) c_int;
    extern "ws2_32" fn ioctlsocket(Socket, c_long, *u32) callconv(.winapi) c_int;
    extern "ws2_32" fn connect(Socket, *const ws2_32.sockaddr, c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn select(c_int, ?*SocketSet, ?*SocketSet, ?*SocketSet, *const std.posix.timeval) callconv(.winapi) c_int;
    extern "ws2_32" fn getsockopt(Socket, c_int, c_int, [*]u8, *c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn setsockopt(Socket, c_int, c_int, [*]const u8, c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn recv(Socket, [*]u8, c_int, c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn send(Socket, [*]const u8, c_int, c_int) callconv(.winapi) c_int;

    var startup_mutex: std.Io.Mutex = .init;
    var started = false;

    // Zig's default Windows stream I/O uses overlapped AFD requests.
    // The Winsock timeout options apply to synchronous calls on blocking sockets.
    const io_vtable: std.Io.VTable = blk: {
        var vtable = std.Io.failing.vtable.*;
        vtable.netRead = read;
        vtable.netWrite = write;
        break :blk vtable;
    };
    const io: std.Io = .{ .userdata = null, .vtable = &io_vtable };

    fn open(addr: Address) !Socket {
        {
            const debug_io = std.Options.debug_io;
            startup_mutex.lockUncancelable(debug_io);
            defer startup_mutex.unlock(debug_io);
            if (!started) {
                // WSADATA fits in 512 bytes on both Windows ABIs.
                var startup_data: [512]u8 align(@alignOf(usize)) = undefined;
                const code = WSAStartup(0x0202, &startup_data);
                if (@intFromEnum(code) != 0) return unexpected(code);
                started = true;
            }
        }

        const overlapped = 0x01;
        const no_handle_inherit = 0x80;
        const socket = WSASocketW(
            family(addr),
            ws2_32.SOCK.STREAM,
            ws2_32.IPPROTO.TCP,
            null,
            0,
            overlapped | no_handle_inherit,
        );
        if (socket == windows.INVALID_HANDLE_VALUE) return connectError(WSAGetLastError());
        return socket;
    }

    fn setNonblocking(socket: Socket, enabled: *u32) !void {
        const fionbio: c_long = @bitCast(@as(u32, 0x8004667e));
        if (ioctlsocket(socket, fionbio, enabled) != 0) return unexpected(WSAGetLastError());
    }

    fn waitForConnect(socket: Socket, timeout_ms: u64) !void {
        var writable: SocketSet = .{ .count = 1, .sockets = undefined };
        writable.sockets[0] = socket;
        var failed = writable;
        const timeout = timeoutToTimeval(timeout_ms);
        const ready = select(0, null, &writable, &failed, &timeout);
        if (ready == 0) return error.Timeout;
        if (ready < 0) return unexpected(WSAGetLastError());

        var code: Code = @enumFromInt(0);
        var len: c_int = @sizeOf(Code);
        if (getsockopt(socket, ws2_32.SOL.SOCKET, ws2_32.SO.ERROR, std.mem.asBytes(&code), &len) != 0) {
            return unexpected(WSAGetLastError());
        }
        if (@intFromEnum(code) != 0) return connectError(code);
        if (writable.count == 0) return error.ConnectionFailed;
    }

    fn connectError(code: Code) anyerror {
        return switch (code) {
            .access_denied => error.AccessDenied,
            .network_down => error.NetworkDown,
            .network_unreachable => error.NetworkUnreachable,
            .host_unreachable => error.HostUnreachable,
            .no_buffers => error.SystemResources,
            .connection_refused => error.ConnectionRefused,
            .timed_out => error.Timeout,
            else => unexpected(code),
        };
    }

    fn unexpected(code: Code) error{Unexpected} {
        return windows.unexpectedError(@enumFromInt(@as(u32, @bitCast(@intFromEnum(code)))));
    }

    fn read(_: ?*anyopaque, socket: Socket, data: [][]u8) Stream.Reader.Error!usize {
        const buffer = for (data) |part| {
            if (part.len != 0) break part;
        } else return 0;
        const length: c_int = @intCast(@min(buffer.len, std.math.maxInt(c_int)));
        const received = recv(socket, buffer.ptr, length, 0);
        if (received >= 0) return @intCast(received);
        return switch (WSAGetLastError()) {
            .timed_out => error.Timeout,
            .connection_reset => error.ConnectionResetByPeer,
            .not_connected, .shutdown => error.SocketUnconnected,
            .access_denied => error.AccessDenied,
            .network_down => error.NetworkDown,
            .no_buffers => error.SystemResources,
            else => |code| unexpected(code),
        };
    }

    fn write(
        _: ?*anyopaque,
        socket: Socket,
        header: []const u8,
        data: []const []const u8,
        splat: usize,
    ) Stream.Writer.Error!usize {
        const buffer = if (header.len != 0) header else blk: {
            if (data.len == 0) return 0;
            for (data[0 .. data.len - @intFromBool(splat == 0)]) |part| {
                if (part.len != 0) break :blk part;
            }
            return 0;
        };
        const length: c_int = @intCast(@min(buffer.len, std.math.maxInt(c_int)));
        const sent = send(socket, buffer.ptr, length, 0);
        if (sent > 0) return @intCast(sent);
        if (sent == 0) return error.SocketUnconnected;
        return switch (WSAGetLastError()) {
            // SO_SNDTIMEO can yield WSAETIMEDOUT, but Writer.Error has no Timeout.
            .timed_out => unexpected(.timed_out),
            .connection_reset => error.ConnectionResetByPeer,
            .not_connected, .shutdown => error.SocketUnconnected,
            .network_down => error.NetworkDown,
            .no_buffers => error.SystemResources,
            else => |code| unexpected(code),
        };
    }
};
