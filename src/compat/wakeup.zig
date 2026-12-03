//! Sticky wakeups for shutdown and worker teardown.

const std = @import("std");
const builtin = @import("builtin");
const time = @import("time.zig");
const posix = @import("posix.zig");
const windows = std.os.windows;
const linux = std.os.linux;

extern "kernel32" fn CreateEventW(
    attributes: ?*windows.SECURITY_ATTRIBUTES,
    manual_reset: windows.BOOL,
    initial_state: windows.BOOL,
    name: ?[*:0]const u16,
) callconv(.winapi) ?windows.HANDLE;
extern "kernel32" fn SetEvent(event: windows.HANDLE) callconv(.winapi) windows.BOOL;
extern "kernel32" fn WaitForSingleObject(event: windows.HANDLE, timeout_ms: u32) callconv(.winapi) u32;

pub const Wakeup = if (builtin.os.tag == .windows) WindowsWakeup else PosixWakeup;

const WindowsWakeup = struct {
    event: windows.HANDLE,

    const wait_object_0 = 0;
    const wait_timeout = 258;

    pub fn init() !WindowsWakeup {
        return .{ .event = CreateEventW(null, .TRUE, .FALSE, null) orelse
            return error.CreateWakeupFailed };
    }

    pub fn deinit(self: WindowsWakeup) void {
        windows.CloseHandle(self.event);
    }

    pub fn signal(self: WindowsWakeup) void {
        if (SetEvent(self.event) == .FALSE) @panic("SetEvent failed");
    }

    pub fn waitMs(self: WindowsWakeup, timeout_ms: u64) bool {
        const start_ms = time.monotonicMilliTimestamp();
        var remaining_ms = timeout_ms;
        while (true) {
            // INFINITE is reserved, including when the caller supplies a finite u64 timeout.
            const chunk_ms: u32 = @intCast(@min(remaining_ms, std.math.maxInt(u32) - 1));
            switch (WaitForSingleObject(self.event, chunk_ms)) {
                wait_object_0 => return true,
                wait_timeout => {},
                else => @panic("WaitForSingleObject failed"),
            }
            remaining_ms = remainingMs(start_ms, timeout_ms);
            if (remaining_ms == 0) return false;
        }
    }
};

const PosixWakeup = struct {
    read_fd: std.posix.fd_t,
    write_fd: std.posix.fd_t,

    pub fn init() !PosixWakeup {
        var fds: [2]std.posix.fd_t = undefined;
        const flags: std.posix.O = .{ .NONBLOCK = true, .CLOEXEC = true };
        if (builtin.os.tag == .linux and !builtin.link_libc) {
            if (linux.errno(linux.pipe2(&fds, flags)) != .SUCCESS)
                return error.CreateWakeupFailed;
        } else if (@TypeOf(std.c.pipe2) != void) {
            if (std.c.pipe2(&fds, flags) != 0) return error.CreateWakeupFailed;
        } else {
            if (std.c.pipe(&fds) != 0) return error.CreateWakeupFailed;
            errdefer for (fds) |fd| posix.closeFd(fd);
            for (fds) |fd| {
                if (std.c.fcntl(fd, std.posix.F.SETFD, @as(c_int, std.posix.FD_CLOEXEC)) < 0 or
                    std.c.fcntl(fd, std.posix.F.SETFL, @as(c_int, @bitCast(std.posix.O{
                        .NONBLOCK = true,
                    }))) < 0)
                    return error.ConfigureWakeupFailed;
            }
        }
        return .{ .read_fd = fds[0], .write_fd = fds[1] };
    }

    pub fn deinit(self: PosixWakeup) void {
        posix.closeFd(self.write_fd);
        posix.closeFd(self.read_fd);
    }

    /// May run inside a signal handler. The byte stays in the pipe for all waiters.
    pub fn signal(self: PosixWakeup) void {
        if (builtin.os.tag == .linux and !builtin.link_libc) {
            _ = linux.write(self.write_fd, "\x01", 1);
        } else {
            const saved_errno = std.c._errno().*;
            _ = std.c.write(self.write_fd, "\x01", 1);
            std.c._errno().* = saved_errno;
        }
    }

    pub fn waitMs(self: PosixWakeup, timeout_ms: u64) bool {
        const start_ms = time.monotonicMilliTimestamp();
        var remaining_ms = timeout_ms;
        var fd: std.posix.pollfd = .{ .fd = self.read_fd, .events = std.posix.POLL.IN, .revents = 0 };
        while (true) {
            const chunk_ms: i32 = @intCast(@min(remaining_ms, std.math.maxInt(i32)));
            const err, const ready = if (builtin.os.tag == .linux and !builtin.link_libc) blk: {
                const result = linux.poll(@ptrCast(&fd), 1, chunk_ms);
                break :blk .{ linux.errno(result), result != 0 };
            } else blk: {
                const result = std.c.poll(@ptrCast(&fd), 1, chunk_ms);
                break :blk .{ std.posix.errno(result), result > 0 };
            };
            switch (err) {
                .SUCCESS => if (ready) {
                    if (fd.revents != std.posix.POLL.IN) @panic("Invalid wakeup pipe");
                    return true;
                },
                .INTR => {},
                else => @panic("Wakeup poll failed"),
            }
            remaining_ms = remainingMs(start_ms, timeout_ms);
            if (remaining_ms == 0) return false;
        }
    }
};

fn remainingMs(start_ms: i64, timeout_ms: u64) u64 {
    return timeout_ms -| @as(u64, @intCast(time.monotonicMilliTimestamp() - start_ms));
}

// Main initializes this before registering handlers. It lives as long as the handlers.
var shutdown_wakeup: ?Wakeup = null;

pub fn initShutdownSignal() !void {
    if (shutdown_wakeup == null) shutdown_wakeup = try Wakeup.init();
}

pub fn notifyShutdownFromSignal() void {
    if (shutdown_wakeup) |wakeup| wakeup.signal();
}

/// Call after initShutdownSignal has installed the process-wide wakeup.
pub fn waitShutdownMs(timeout_ms: u64) bool {
    if (shutdown_wakeup) |wakeup| return wakeup.waitMs(timeout_ms);

    time.sleep(timeout_ms *| std.time.ns_per_ms);
    return false;
}

/// Returns the sticky shutdown pipe's read end when available.
pub fn shutdownReadFd() ?std.posix.fd_t {
    if (builtin.os.tag == .windows) return null;
    return if (shutdown_wakeup) |wakeup| wakeup.read_fd else null;
}

/// Reports whether the process-wide wakeup has been signaled.
pub fn isShutdownRequested() bool {
    return if (shutdown_wakeup) |wakeup| wakeup.waitMs(0) else false;
}

/// Releases the global wakeup after a test with no live waiters or signal handlers.
pub fn resetShutdownSignalForTest() void {
    comptime std.debug.assert(builtin.is_test);
    if (shutdown_wakeup) |wakeup| wakeup.deinit();
    shutdown_wakeup = null;
}
