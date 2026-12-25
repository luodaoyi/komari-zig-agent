//! Non-blocking TCP connection setup, readiness polling, and Winsock stream I/O.

const std = @import("std");
const builtin = @import("builtin");
const network = @import("../net.zig");
const Address = network.Address;
const Stream = network.Stream;

var shutdown_read_fd: ?std.posix.fd_t = null;
var isShutdownRequested: ?*const fn () bool = null;

/// Supplies the process-wide wakeup before starting network workers.
pub fn setShutdownWakeup(read_fd: ?std.posix.fd_t, requested: ?*const fn () bool) void {
    shutdown_read_fd = read_fd;
    isShutdownRequested = requested;
}

pub fn checkShutdown() error{ShutdownRequested}!void {
    if (isShutdownRequested) |requested| {
        if (requested()) return error.ShutdownRequested;
    }
}

pub fn connect(addr: Address) !Stream {
    if (builtin.os.tag == .windows) return (try startWindows(addr, false)).connected;
    return addr.connect(std.Options.debug_io, .{ .mode = .stream });
}

/// Both variants transfer socket ownership to the caller.
pub const ConnectStart = union(enum) { connected: Stream, pending: Stream };
pub const PollConnectSlot = union(enum) { idle, ready, failed: anyerror };

/// Starts TCP only. No protocol bytes may be written until finalization.
pub fn startNonblockingConnect(addr: Address) !ConnectStart {
    try checkShutdown();
    if (builtin.os.tag == .windows) return startWindows(addr, true);
    const linux = builtin.os.tag == .linux;
    const fd = if (linux)
        try network.socketLinux(@intCast(network.family(addr)), std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC | std.posix.SOCK.NONBLOCK, std.posix.IPPROTO.TCP)
    else
        std.c.socket(@intCast(network.family(addr)), std.posix.SOCK.STREAM, std.posix.IPPROTO.TCP);
    if (fd < 0) return std.posix.unexpectedErrno(std.posix.errno(fd));
    const stream: Stream = .{ .socket = .{ .handle = fd, .address = addr } };
    errdefer close(stream);
    if (!linux) {
        try checkFcntl(std.c.fcntl(fd, std.posix.F.SETFD, @as(c_int, std.posix.FD_CLOEXEC)));
        const flags: c_int = @bitCast(std.posix.O{ .NONBLOCK = true });
        try checkFcntl(std.c.fcntl(fd, std.posix.F.SETFL, flags));
    }
    const sa = network.sockAddr(addr);
    const result = if (linux) std.os.linux.errno(std.os.linux.connect(fd, sa.ptr(), sa.len)) else std.posix.errno(std.c.connect(fd, sa.ptr(), sa.len));
    return switch (result) {
        .SUCCESS => .{ .connected = stream },
        .INPROGRESS, .ALREADY, .AGAIN, .INTR => .{ .pending = stream },
        else => connectErrno(result),
    };
}

/// A timeout leaves both slots idle. Readiness consumes SO_ERROR exactly once.
pub fn pollPendingConnects(primary: ?Stream, fallback: ?Stream, timeout_ms: u64) ![2]PollConnectSlot {
    const streams = [2]?Stream{ primary, fallback };
    var slots = [2]PollConnectSlot{ .idle, .idle };
    const start = std.Io.Timestamp.now(std.Options.debug_io, .awake);
    var remaining = timeout_ms;
    while (true) {
        try checkShutdown();
        if (primary == null and fallback == null) return slots;
        if (builtin.os.tag == .windows) {
            var writable: Winsock.SocketSet = .{ .count = 0, .sockets = undefined };
            for (streams) |maybe| if (maybe) |stream| {
                writable.sockets[writable.count] = stream.socket.handle;
                writable.count += 1;
            };
            var failed = writable;
            const timeout = network.timeoutToTimeval(@min(remaining, 25));
            const n = Winsock.select(0, null, &writable, &failed, &timeout);
            if (n < 0) return Winsock.unexpected(Winsock.WSAGetLastError());
            try checkShutdown();
            if (n > 0) {
                for (streams, &slots) |maybe, *slot| {
                    const socket = (maybe orelse continue).socket.handle;
                    const ok = std.mem.indexOfScalar(Winsock.Socket, writable.sockets[0..writable.count], socket) != null;
                    if (!ok and std.mem.indexOfScalar(Winsock.Socket, failed.sockets[0..failed.count], socket) == null) continue;
                    slot.* = if (Winsock.checkResult(socket, ok)) .ready else |err| .{ .failed = err };
                }
                return slots;
            }
        } else {
            var fds: [3]std.posix.pollfd = undefined;
            for (streams, 0..) |maybe, i| fds[i] = .{ .fd = if (maybe) |stream| stream.socket.handle else -1, .events = std.posix.POLL.OUT, .revents = 0 };
            fds[2] = .{ .fd = shutdown_read_fd orelse -1, .events = std.posix.POLL.IN, .revents = 0 };
            const n = std.posix.system.poll(&fds, fds.len, pollTimeoutMs(remaining));
            switch (std.posix.errno(n)) {
                .SUCCESS => {
                    if (fds[2].revents != 0) return error.ShutdownRequested;
                    try checkShutdown();
                    if (n != 0) {
                        for (fds[0..2], &slots) |pfd, *slot| {
                            if (pfd.revents == 0) continue;
                            slot.* = if (checkConnectPosix(pfd.fd)) .ready else |err| .{ .failed = err };
                        }
                        return slots;
                    }
                },
                .INTR => {},
                .NOMEM => return error.SystemResources,
                else => |err| return std.posix.unexpectedErrno(err),
            }
        }
        remaining = network.remainingSocketTimeoutMs(start, timeout_ms);
        if (remaining == 0) return slots;
    }
}

/// Restore blocking mode for synchronous Winsock and cancellable Zig I/O.
pub fn finalizeConnectedStream(stream: Stream, io_timeout_ms: u64) !Stream {
    try checkShutdown();
    if (builtin.os.tag == .windows) {
        var disabled: u32 = 0;
        try Winsock.setNonblocking(stream.socket.handle, &disabled);
    } else if (io_timeout_ms == 0) {
        if (builtin.os.tag == .linux) {
            const rc = std.os.linux.fcntl(stream.socket.handle, std.posix.F.SETFL, 0);
            switch (std.os.linux.errno(rc)) {
                .SUCCESS => {},
                else => |err| return std.posix.unexpectedErrno(err),
            }
        } else try checkFcntl(std.c.fcntl(stream.socket.handle, std.posix.F.SETFL, @as(c_int, 0)));
    }
    if (io_timeout_ms != 0) try network.setStreamTimeouts(stream, io_timeout_ms);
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

pub fn writer(stream: Stream, buffer: []u8) Stream.Writer {
    return stream.writer(if (builtin.os.tag == .windows) Winsock.io else std.Options.debug_io, buffer);
}

fn checkFcntl(result: c_int) !void {
    if (result < 0) return std.posix.unexpectedErrno(std.posix.errno(result));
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
        remaining_ms = network.remainingSocketTimeoutMs(start, timeout_ms);
        if (remaining_ms == 0) return error.Timeout;
    }
}

fn checkConnectPosix(fd: std.posix.fd_t) !void {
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

fn pollTimeoutMs(timeout_ms: u64) i32 {
    return std.math.cast(i32, timeout_ms) orelse std.math.maxInt(i32);
}

/// Waits on an unconnected TCP socket with no connect result to report.
pub fn waitForConnectTimeoutForTest(timeout_ms: u64) !void {
    const socket = try Winsock.open(network.initIp4(.{ 127, 0, 0, 1 }, 0));
    defer _ = Winsock.closesocket(socket);
    const stream: Stream = .{ .socket = .{ .handle = socket, .address = network.initIp4(.{ 127, 0, 0, 1 }, 0) } };
    switch ((try pollPendingConnects(stream, null, timeout_ms))[0]) {
        .idle => return error.Timeout,
        .failed => |err| return err,
        .ready => {},
    }
}

fn startWindows(addr: Address, async_connect: bool) !ConnectStart {
    try checkShutdown();
    const socket = try Winsock.open(addr);
    errdefer _ = Winsock.closesocket(socket);
    const stream: Stream = .{ .socket = .{ .handle = socket, .address = addr } };
    var enabled: u32 = 1;
    if (async_connect) try Winsock.setNonblocking(socket, &enabled);
    const sa = network.sockAddr(addr);
    if (Winsock.connect(socket, sa.ptr(), @intCast(sa.len)) == 0) return .{ .connected = stream };
    const code = Winsock.WSAGetLastError();
    if (async_connect and code == .would_block) return .{ .pending = stream };
    return Winsock.connectError(code);
}

pub const Winsock = struct {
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
    pub extern "ws2_32" fn WSAGetLastError() callconv(.winapi) Code;
    extern "ws2_32" fn WSASocketW(c_int, c_int, c_int, ?*anyopaque, u32, u32) callconv(.winapi) Socket;
    extern "ws2_32" fn closesocket(Socket) callconv(.winapi) c_int;
    extern "ws2_32" fn ioctlsocket(Socket, c_long, *u32) callconv(.winapi) c_int;
    extern "ws2_32" fn connect(Socket, *const ws2_32.sockaddr, c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn select(c_int, ?*SocketSet, ?*SocketSet, ?*SocketSet, *const std.posix.timeval) callconv(.winapi) c_int;
    extern "ws2_32" fn getsockopt(Socket, c_int, c_int, [*]u8, *c_int) callconv(.winapi) c_int;
    pub extern "ws2_32" fn setsockopt(Socket, c_int, c_int, [*]const u8, c_int) callconv(.winapi) c_int;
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

    pub fn open(addr: Address) !Socket {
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
            network.family(addr),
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

    fn checkResult(socket: Socket, writable: bool) !void {
        var code: Code = @enumFromInt(0);
        var len: c_int = @sizeOf(Code);
        if (getsockopt(socket, ws2_32.SOL.SOCKET, ws2_32.SO.ERROR, std.mem.asBytes(&code), &len) != 0) {
            return unexpected(WSAGetLastError());
        }
        if (@intFromEnum(code) != 0) return connectError(code);
        if (!writable) return error.ConnectionFailed;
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

    pub fn unexpected(code: Code) error{Unexpected} {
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
