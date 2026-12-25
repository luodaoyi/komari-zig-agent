//! Optional bounded ZFS pool capacity discovery shared by Linux and FreeBSD.
const std = @import("std");
const builtin = @import("builtin");
const compat = @import("compat");
const common = @import("common.zig");
const debug = @import("debug");
/// Maximum duration of a production zpool query, including child reaping.
pub const default_timeout_ms = 5_000;
/// Maximum captured output from zpool.
pub const max_output_bytes = 256 * 1024;
/// Fixed executable search path; configuration never changes command arguments.
pub const trusted_search_dirs = [_][]const u8{ "/sbin", "/usr/sbin", "/usr/local/sbin", "/usr/bin", "/usr/local/bin", "/bin" };
const argv_tail = [_][:0]const u8{ "list", "-Hp", "-o", "name,size,alloc,free" };
const whitespace = " \t\r\n\x0b\x0c";
/// Allocator-owned selection with case-sensitive, first-seen pool names.
pub const PoolSelection = struct {
    names: []const []const u8,
    wildcard: bool,
    /// Releases every selected name and the name list.
    pub fn deinit(self: PoolSelection, allocator: std.mem.Allocator) void {
        for (self.names) |name| allocator.free(name);
        allocator.free(self.names);
    }
};
/// Detects nonempty tokens without allocating or starting a process.
pub fn isEnabled(raw: []const u8) bool {
    var tokens = std.mem.tokenizeAny(u8, raw, ",;");
    while (tokens.next()) |token| if (std.mem.trim(u8, token, whitespace).len != 0) return true;
    return false;
}
/// Normalizes delimiters and whitespace while preserving pool-name case.
pub fn parsePoolSelection(allocator: std.mem.Allocator, raw: []const u8) !PoolSelection {
    var tokens = std.mem.tokenizeAny(u8, raw, ",;");
    while (tokens.next()) |token| {
        if (std.mem.eql(u8, std.mem.trim(u8, token, whitespace), "*")) return .{ .names = try allocator.alloc([]const u8, 0), .wildcard = true };
    }
    var names: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    tokens = std.mem.tokenizeAny(u8, raw, ",;");
    while (tokens.next()) |token| {
        const name = std.mem.trim(u8, token, whitespace);
        if (name.len == 0) continue;
        for (names.items) |existing| {
            if (std.mem.eql(u8, existing, name)) break;
        } else {
            try names.ensureUnusedCapacity(allocator, 1);
            names.appendAssumeCapacity(try allocator.dupe(u8, name));
        }
    }
    return .{ .names = try names.toOwnedSlice(allocator), .wildcard = false };
}
/// Returns the pool component of a dataset or snapshot device name.
pub fn poolNameFromDataset(device: []const u8) []const u8 {
    return device[0 .. std.mem.indexOfAny(u8, device, "/@") orelse device.len];
}
/// Matches mount boundaries without treating /tank2 as a child of /tank.
pub fn pathWithinMount(path: []const u8, mountpoint: []const u8) bool {
    const mount = std.mem.trimEnd(u8, mountpoint, "/");
    if (mount.len == 0) return mountpoint.len != 0 and std.mem.startsWith(u8, path, "/");
    return std.mem.eql(u8, path, mount) or (std.mem.startsWith(u8, path, mount) and path.len > mount.len and path[mount.len] == '/');
}
/// Removes explicit paths covered by selected pools; longest mount wins, last on ties.
pub fn independentMountpoints(allocator: std.mem.Allocator, include: []const u8, mounts: anytype, pools: []const PoolStat) ![]const u8 {
    var remaining: std.ArrayList(u8) = .empty;
    errdefer remaining.deinit(allocator);
    var paths = std.mem.splitScalar(u8, include, ';');
    paths: while (paths.next()) |raw| {
        const path = std.mem.trim(u8, raw, whitespace);
        if (path.len == 0) continue;
        var best: ?usize = null;
        for (mounts, 0..) |mount, i| {
            if (pathWithinMount(path, mount.mountpoint) and (best == null or mount.mountpoint.len >= mounts[best.?].mountpoint.len)) best = i;
        }
        if (best) |i| {
            const mount = mounts[i];
            if (std.ascii.eqlIgnoreCase(mount.fstype, "zfs")) {
                for (pools) |pool| if (std.mem.eql(u8, pool.name, poolNameFromDataset(mount.device))) continue :paths;
            }
        }
        if (remaining.items.len != 0) try remaining.append(allocator, ';');
        try remaining.appendSlice(allocator, path);
    }
    return remaining.toOwnedSlice(allocator);
}
/// One validated, allocator-owned zpool output row.
pub const PoolStat = struct {
    name: []const u8,
    size: u64,
    alloc: u64,
    free: u64,
    /// Reports pool capacity with allocated bytes clamped to capacity.
    pub fn usage(self: PoolStat) common.DiskInfo {
        return .{ .total = self.size, .used = @min(self.alloc, self.size) };
    }
};
/// Frees an owned pool list.
pub fn freePools(allocator: std.mem.Allocator, pools: []const PoolStat) void {
    for (pools) |pool| allocator.free(pool.name);
    allocator.free(pools);
}
fn decimal(text: []const u8) !u64 {
    if (text.len == 0) return error.InvalidCharacter;
    for (text) |byte| if (byte < '0' or byte > '9') return error.InvalidCharacter;
    return std.fmt.parseInt(u64, text, 10);
}
/// Parses strict four-column TSV, retaining the first valid row per pool.
pub fn parseZpoolListOutput(allocator: std.mem.Allocator, output: []const u8) ![]PoolStat {
    var pools: std.ArrayList(PoolStat) = .empty;
    errdefer {
        for (pools.items) |pool| allocator.free(pool.name);
        pools.deinit(allocator);
    }
    var lines = std.mem.splitScalar(u8, output, '\n');
    rows: while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        var columns = std.mem.splitScalar(u8, line, '\t');
        const name = columns.next().?;
        if (name.len == 0) continue;
        for (name) |byte| if (byte <= 32 or byte == 127) continue :rows;
        const size = decimal(columns.next() orelse continue) catch continue;
        const allocated = decimal(columns.next() orelse continue) catch continue;
        const free = decimal(columns.next() orelse continue) catch continue;
        if (columns.next() != null) continue;
        for (pools.items) |pool| if (std.mem.eql(u8, pool.name, name)) continue :rows;
        try pools.ensureUnusedCapacity(allocator, 1);
        pools.appendAssumeCapacity(.{ .name = try allocator.dupe(u8, name), .size = size, .alloc = allocated, .free = free });
    }
    return pools.toOwnedSlice(allocator);
}
/// Fixed-storage warning deduplication; clearing permits a later recurrence.
pub const WarningTracker = struct {
    mutex: compat.Mutex = .{},
    active: bool = false,
    len: usize = 0,
    hash: u64 = 0,
    prefix: [256]u8 = @splat(0),
    /// Returns true for a new or changed warning, and resets on null.
    pub fn update(self: *WarningTracker, message: ?[]const u8) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        const msg = message orelse {
            self.active = false;
            return false;
        };
        const hash = std.hash.Wyhash.hash(0, msg);
        const prefix = msg[0..@min(msg.len, self.prefix.len)];
        if (self.active and self.len == msg.len and self.hash == hash and std.mem.eql(u8, self.prefix[0..prefix.len], prefix)) return false;
        self.active = true;
        self.len = msg.len;
        self.hash = hash;
        @memcpy(self.prefix[0..prefix.len], prefix);
        return true;
    }
};
/// Injectable command execution, trusted discovery, bounds and warning sink.
pub const ZfsEnv = struct {
    ctx: ?*anyopaque = null,
    search_dirs: []const []const u8 = &trusted_search_dirs,
    timeout_ms: u64 = default_timeout_ms,
    max_bytes: usize = max_output_bytes,
    run_fn: *const fn (?*anyopaque, std.mem.Allocator, []const u8, u64, usize) anyerror![]u8 = runZpoolProcess,
    warn_fn: *const fn (?*anyopaque, []const u8) void = logWarning,
    warn_state: ?*WarningTracker = null,
};
var warning_tracker: WarningTracker = .{};
fn logWarning(_: ?*anyopaque, message: []const u8) void {
    std.log.warn("{s}", .{message});
    debug.log("{s}", .{message});
}
/// Returns the production environment with process-global warning state.
pub fn productionEnv() ZfsEnv {
    return .{ .warn_state = &warning_tracker };
}
fn warn(env: ZfsEnv, message: ?[]const u8) void {
    if (env.warn_state) |state| {
        if (!state.update(message)) return;
    }
    if (message) |msg| env.warn_fn(env.ctx, msg);
}
/// Finds an executable regular file only inside the supplied trusted directories.
pub fn resolveZpoolBinary(allocator: std.mem.Allocator, search_dirs: []const []const u8) ![]u8 {
    for (search_dirs) |dir| {
        const path = try std.fs.path.join(allocator, &.{ dir, if (builtin.os.tag == .windows) "zpool.exe" else "zpool" });
        errdefer allocator.free(path);
        const stat = compat.statFile(path) catch |err| {
            if (err == error.OutOfMemory) return err;
            allocator.free(path);
            continue;
        };
        const executable = if (builtin.os.tag != .windows and @hasDecl(std.Io.File.Permissions, "toMode")) (stat.permissions.toMode() & 0o111) != 0 else true;
        if (stat.kind == .file and executable) return path;
        allocator.free(path);
    }
    return error.ZpoolUnavailable;
}
/// Query outcome; active pools and their names belong to the caller.
pub const QueryResult = union(enum) { disabled, active: struct { pools: []PoolStat, usage: common.DiskInfo }, fallback };
/// Queries selected pools, preserving partial matches and propagating allocator failure.
pub fn queryPools(allocator: std.mem.Allocator, raw: []const u8, env: ZfsEnv) !QueryResult {
    if (!isEnabled(raw)) return .disabled;
    const selection = try parsePoolSelection(allocator, raw);
    defer selection.deinit(allocator);
    const bin = resolveZpoolBinary(allocator, env.search_dirs) catch |err| return fallback(env, err);
    defer allocator.free(bin);
    const output = env.run_fn(env.ctx, allocator, bin, env.timeout_ms, env.max_bytes) catch |err| return fallback(env, err);
    defer allocator.free(output);
    const parsed = try parseZpoolListOutput(allocator, output);
    defer freePools(allocator, parsed);
    var pools: std.ArrayList(PoolStat) = .empty;
    errdefer {
        for (pools.items) |pool| allocator.free(pool.name);
        pools.deinit(allocator);
    }
    var usage: common.DiskInfo = .{};
    for (parsed) |pool| {
        if (!selection.wildcard) {
            for (selection.names) |name| {
                if (std.mem.eql(u8, name, pool.name)) break;
            } else continue;
        }
        try pools.ensureUnusedCapacity(allocator, 1);
        var owned: PoolStat = pool;
        owned.name = try allocator.dupe(u8, pool.name);
        pools.appendAssumeCapacity(owned);
        usage.total +|= pool.usage().total;
        usage.used +|= pool.usage().used;
    }
    if (pools.items.len == 0) {
        pools.deinit(allocator);
        return fallback(env, error.NoMatchingPools);
    }
    var missing: std.ArrayList(u8) = .empty;
    defer missing.deinit(allocator);
    if (!selection.wildcard) for (selection.names) |name| {
        for (pools.items) |pool| {
            if (std.mem.eql(u8, name, pool.name)) break;
        } else {
            if (missing.items.len == 0) try missing.appendSlice(allocator, "ZFS missing pools: ") else try missing.appendSlice(allocator, ", ");
            try missing.appendSlice(allocator, name);
        }
    };
    const owned_pools = try pools.toOwnedSlice(allocator);
    warn(env, if (missing.items.len == 0) null else missing.items);
    return .{ .active = .{ .pools = owned_pools, .usage = usage } };
}
fn fallback(env: ZfsEnv, err: anyerror) !QueryResult {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    var buffer: [256]u8 = undefined;
    warn(env, std.fmt.bufPrint(&buffer, "ZFS query failed ({s}); using mountpoint fallback", .{@errorName(err)}) catch unreachable);
    return .fallback;
}
/// Runs the fixed command with bounded stdout, a deadline, and guaranteed reaping.
pub fn runZpoolProcess(_: ?*anyopaque, allocator: std.mem.Allocator, bin: []const u8, timeout_ms: u64, max_bytes: usize) ![]u8 {
    if (builtin.os.tag == .windows) return runWindows(allocator, bin, timeout_ms, max_bytes);
    const bin_z = try allocator.dupeZ(u8, bin);
    defer allocator.free(bin_z);
    const argv_z: [5:null]?[*:0]const u8 = .{ bin_z.ptr, argv_tail[0].ptr, argv_tail[1].ptr, argv_tail[2].ptr, argv_tail[3].ptr };
    const envp_z: [0:null]?[*:0]const u8 = .{};
    const pipe = try compat.pipe();
    var stdout_open = true;
    defer if (stdout_open) compat.closeFd(pipe[0]);
    var write_open = true;
    defer if (write_open) compat.closeFd(pipe[1]);
    const flags = std.c.fcntl(pipe[0], std.c.F.GETFL);
    if (flags < 0 or std.c.fcntl(pipe[0], std.c.F.SETFL, flags | @as(c_int, @bitCast(std.posix.O{ .NONBLOCK = true }))) < 0) return error.CommandFailed;
    const null_file = try compat.openFileAbsolute("/dev/null", .{ .mode = .read_write });
    defer null_file.close(compat.io());
    const deadline = compat.monotonicMilliTimestamp() +| @as(i64, @intCast(@min(timeout_ms, std.math.maxInt(i64))));
    const pid = try compat.fork();
    if (pid == 0) {
        compat.dup2(null_file.handle, 0) catch childExit();
        compat.dup2(pipe[1], 1) catch childExit();
        compat.dup2(null_file.handle, 2) catch childExit();
        compat.closeFd(pipe[0]);
        compat.closeFd(pipe[1]);
        compat.execveZ(bin_z.ptr, &argv_z, &envp_z) catch childExit();
        childExit();
    }
    compat.closeFd(pipe[1]);
    write_open = false;
    var reaped = false;
    defer if (!reaped) {
        compat.killChild(pid);
        _ = waitChild(pid, 0) catch null;
    };
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var buffer: [8192]u8 = undefined;
    while (true) {
        if (compat.monotonicMilliTimestamp() >= deadline) return error.CommandTimedOut;
        if (stdout_open) {
            var pollfds: [1]std.posix.pollfd = .{.{ .fd = pipe[0], .events = std.posix.POLL.IN, .revents = 0 }};
            const rc = std.c.poll(&pollfds, 1, 5);
            if (rc < 0 and std.posix.errno(rc) != .INTR) return error.CommandFailed;
            if (rc > 0) {
                const n = std.c.read(pipe[0], &buffer, buffer.len);
                if (n > 0) {
                    const count: usize = @intCast(n);
                    if (count > max_bytes -| out.items.len) return error.StreamTooLong;
                    try out.appendSlice(allocator, buffer[0..count]);
                } else if (n == 0) {
                    compat.closeFd(pipe[0]);
                    stdout_open = false;
                } else if (std.posix.errno(n) != .AGAIN and std.posix.errno(n) != .INTR) return error.CommandFailed;
            }
        } else {
            if (try waitChild(pid, std.posix.W.NOHANG)) |status| {
                reaped = true;
                if (!std.posix.W.IFEXITED(status) or std.posix.W.EXITSTATUS(status) != 0) return error.CommandFailed;
                return out.toOwnedSlice(allocator);
            }
            compat.sleep(5 * std.time.ns_per_ms);
        }
    }
}
fn waitChild(pid: std.posix.pid_t, flags: u32) !?u32 {
    while (true) {
        var status: c_int = 0;
        const rc = std.c.waitpid(pid, &status, @intCast(flags));
        if (rc > 0) return @bitCast(status);
        if (rc == 0) return null;
        if (std.posix.errno(rc) != .INTR) return error.CommandFailed;
    }
}
fn childExit() noreturn {
    if (builtin.os.tag == .linux) std.os.linux.exit_group(127) else std.c._exit(127);
}
const win = std.os.windows;
extern "kernel32" fn CreatePipe(*win.HANDLE, *win.HANDLE, ?*win.SECURITY_ATTRIBUTES, win.DWORD) callconv(.winapi) win.BOOL;
extern "kernel32" fn CreateFileW([*:0]const u16, win.DWORD, win.DWORD, ?*win.SECURITY_ATTRIBUTES, win.DWORD, win.DWORD, ?win.HANDLE) callconv(.winapi) win.HANDLE;
extern "kernel32" fn SetHandleInformation(win.HANDLE, win.DWORD, win.DWORD) callconv(.winapi) win.BOOL;
extern "kernel32" fn PeekNamedPipe(win.HANDLE, ?*anyopaque, win.DWORD, ?*win.DWORD, ?*win.DWORD, ?*win.DWORD) callconv(.winapi) win.BOOL;
extern "kernel32" fn ReadFile(win.HANDLE, [*]u8, win.DWORD, *win.DWORD, ?*anyopaque) callconv(.winapi) win.BOOL;
extern "kernel32" fn WaitForSingleObject(win.HANDLE, win.DWORD) callconv(.winapi) win.DWORD;
extern "kernel32" fn TerminateProcess(win.HANDLE, win.UINT) callconv(.winapi) win.BOOL;
extern "kernel32" fn GetExitCodeProcess(win.HANDLE, *win.DWORD) callconv(.winapi) win.BOOL;
fn runWindows(allocator: std.mem.Allocator, bin: []const u8, timeout_ms: u64, max_bytes: usize) ![]u8 {
    const command = try std.fmt.allocPrint(allocator, "\"{s}\" list -Hp -o name,size,alloc,free", .{bin});
    defer allocator.free(command);
    const command_w = try std.unicode.wtf8ToWtf16LeAllocZ(allocator, command);
    defer allocator.free(command_w);
    const bin_w = try std.unicode.wtf8ToWtf16LeAllocZ(allocator, bin);
    defer allocator.free(bin_w);
    var security: win.SECURITY_ATTRIBUTES = .{ .nLength = @sizeOf(win.SECURITY_ATTRIBUTES), .lpSecurityDescriptor = null, .bInheritHandle = .TRUE };
    var reader: win.HANDLE = undefined;
    var writer: win.HANDLE = undefined;
    if (CreatePipe(&reader, &writer, &security, 0) == .FALSE) return error.CommandFailed;
    defer win.CloseHandle(reader);
    var writer_open = true;
    defer if (writer_open) win.CloseHandle(writer);
    if (SetHandleInformation(reader, 1, 0) == .FALSE) return error.CommandFailed;
    const nul_w = std.unicode.utf8ToUtf16LeStringLiteral("\\\\.\\NUL");
    const nul = CreateFileW(nul_w, 0xC0000000, 0x3, &security, 3, 0, null);
    if (nul == win.INVALID_HANDLE_VALUE) return error.CommandFailed;
    defer win.CloseHandle(nul);
    var startup: win.STARTUPINFOW = std.mem.zeroes(win.STARTUPINFOW);
    startup.cb = @sizeOf(win.STARTUPINFOW);
    startup.dwFlags = win.STARTF_USESTDHANDLES;
    startup.hStdInput = nul;
    startup.hStdOutput = writer;
    startup.hStdError = nul;
    var process: win.PROCESS.INFORMATION = std.mem.zeroes(win.PROCESS.INFORMATION);
    if (win.kernel32.CreateProcessW(bin_w.ptr, command_w.ptr, null, null, .TRUE, .{ .create_no_window = true }, null, null, &startup, &process) == .FALSE) return error.CommandFailed;
    defer win.CloseHandle(process.hProcess);
    defer win.CloseHandle(process.hThread);
    var reaped = false;
    defer if (!reaped) {
        _ = TerminateProcess(process.hProcess, 127);
        _ = WaitForSingleObject(process.hProcess, 0xffffffff);
    };
    win.CloseHandle(writer);
    writer_open = false;
    const deadline = compat.monotonicMilliTimestamp() +| @as(i64, @intCast(@min(timeout_ms, std.math.maxInt(i64))));
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var buffer: [8192]u8 = undefined;
    while (true) {
        if (compat.monotonicMilliTimestamp() >= deadline) return error.CommandTimedOut;
        var available: win.DWORD = 0;
        const peek = PeekNamedPipe(reader, null, 0, null, &available, null);
        if (peek != .FALSE and available > 0) {
            var count: win.DWORD = 0;
            if (ReadFile(reader, &buffer, @min(available, buffer.len), &count, null) == .FALSE) return error.CommandFailed;
            if (count > max_bytes -| out.items.len) return error.StreamTooLong;
            try out.appendSlice(allocator, buffer[0..count]);
            continue;
        }
        const wait = WaitForSingleObject(process.hProcess, 5);
        if (wait == 0) {
            // Drain bytes written immediately before process termination.
            if (PeekNamedPipe(reader, null, 0, null, &available, null) != .FALSE and available > 0) continue;
            reaped = true;
            var code: win.DWORD = 0;
            if (GetExitCodeProcess(process.hProcess, &code) == .FALSE or code != 0) return error.CommandFailed;
            return out.toOwnedSlice(allocator);
        }
        if (wait != 0x102) return error.CommandFailed;
    }
}
