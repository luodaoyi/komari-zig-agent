//! Race resolved dashboard TCP addresses before TLS or application traffic.
const std = @import("std");
const net = @import("net");
const compat = @import("compat");
const raw = @import("raw_conn.zig");
const Family = raw.AddressFamily;

pub const fallback_delay_ms = 300;
pub const min_attempt_timeout_ms = 2_000;
pub const default_connect_budget_ms = 30_000;

const Entry = struct {
    host: [255]u8 = undefined,
    len: usize = 0,
    port: u16 = 0,
    family: Family = .any,

    fn matches(self: *const Entry, host: []const u8, port: u16) bool {
        return self.family != .any and self.port == port and std.ascii.eqlIgnoreCase(self.host[0..self.len], host);
    }
};
var cache: [16]Entry = @splat(.{});
var next_slot: usize = 0;
var mutex: compat.Mutex = .{};

pub fn resetFamilyCacheForTest() void {
    mutex.lock();
    defer mutex.unlock();
    cache = @splat(.{});
    next_slot = 0;
}

pub const cachedFamilyForTest = cachedFamily;
fn cachedFamily(host: []const u8, port: u16) ?Family {
    mutex.lock();
    defer mutex.unlock();
    for (&cache) |*entry| if (entry.matches(host, port)) return entry.family;
    return null;
}

fn remember(host: []const u8, port: u16, family: Family) void {
    if (host.len > 255) return;
    mutex.lock();
    defer mutex.unlock();
    const slot = for (&cache) |*entry| {
        if (entry.matches(host, port)) break entry;
    } else blk: {
        const entry = &cache[next_slot];
        next_slot = (next_slot + 1) % cache.len;
        break :blk entry;
    };
    slot.* = .{ .family = family, .port = port, .len = host.len };
    _ = std.ascii.lowerString(&slot.host, host);
}

pub fn markExcludedDuplicates(addrs: []const net.Address, excluded: []bool, index: usize) void {
    for (addrs, excluded) |addr, *skip| {
        if (net.addressEql(addr, addrs[index])) skip.* = true;
    }
}

fn familyOf(addr: net.Address) Family {
    return if (net.isIpv4(addr)) .ipv4 else .ipv6;
}

pub fn nowMs() i64 {
    return std.Io.Timestamp.now(std.Options.debug_io, .awake).toMilliseconds();
}

pub fn deadlineAfter(timeout_ms: u64) i64 {
    return nowMs() +| (std.math.cast(i64, if (timeout_ms == 0) default_connect_budget_ms else timeout_ms) orelse std.math.maxInt(i64));
}

pub const Options = struct {
    deadline_ms: i64,
    timeout_err: anyerror = error.Timeout,
    io_timeout_ms: u64 = 0,
    cancellable_io: bool = false,
};

pub fn WonConnect(comptime Handle: type) type {
    return struct { handle: Handle, index: usize };
}

/// Each queue contains original DNS indices. Only a dequeued handle can be
/// pending, and only the winner is removed from the deferred cleanup.
pub fn raceWithHooks(
    comptime Handle: type,
    allocator: std.mem.Allocator,
    addrs: []const net.Address,
    excluded: []const bool,
    requested_family: Family,
    host: []const u8,
    port: u16,
    options: Options,
    hooks: anytype,
) !WonConnect(Handle) {
    var primary = if (requested_family == .any) cachedFamily(host, port) orelse Family.any else requested_family;
    var queues: [2]std.ArrayList(usize) = .{ .empty, .empty };
    defer for (&queues) |*q| q.deinit(allocator);
    candidates: for (addrs, 0..) |addr, i| {
        if ((excluded.len != 0 and excluded[i]) or !raw.familyMatches(addr, requested_family)) continue;
        if (primary == .any) primary = familyOf(addr);
        const q = &queues[@intFromBool(primary != familyOf(addr))];
        for (q.items) |j| if (net.addressEql(addr, addrs[j])) continue :candidates;
        try q.append(allocator, i);
    }
    const dual_stack_competition = queues[0].items.len > 0 and queues[1].items.len > 0;
    var pending: [2]?Handle = .{ null, null };
    defer for (pending) |maybe| if (maybe) |h| hooks.close(h);
    var next = [2]usize{ 0, 0 };
    var expires: [2]i64 = undefined;
    var last_err: anyerror = error.ConnectFailed;
    const fallback_at = hooks.now() +| fallback_delay_ms;
    var results = [2]net.PollConnectSlot{ .idle, .idle };
    while (true) {
        try hooks.check();
        const now = hooks.now();
        if (now >= options.deadline_ms) return options.timeout_err;
        var wake = options.deadline_ms;
        for (&queues, 0..) |*q, i| {
            if (pending[i]) |h| {
                switch (results[i]) {
                    .ready => {},
                    .failed => |err| last_err = err,
                    .idle => {
                        if (now < expires[i]) {
                            wake = @min(wake, expires[i]);
                            continue;
                        }
                        last_err = options.timeout_err;
                    },
                }
                if (results[i] != .ready) {
                    hooks.close(h);
                    pending[i] = null;
                }
            }
            if (i == 1 and pending[0] != null and now < fallback_at and q.items.len != 0) {
                wake = @min(wake, fallback_at);
                continue;
            }
            while (pending[i] == null and next[i] < q.items.len) {
                try hooks.check();
                const start = hooks.now();
                if (start >= options.deadline_ms) return options.timeout_err;
                const count: i64 = @intCast(q.items.len - next[i]);
                const share = @divTrunc(options.deadline_ms - start, count);
                expires[i] = @min(options.deadline_ms, start +| @max(min_attempt_timeout_ms, share));
                const index = q.items[next[i]];
                next[i] += 1;
                const attempt = hooks.start(addrs[index]) catch |err| switch (err) {
                    error.ShutdownRequested, error.Canceled, error.OutOfMemory => return err,
                    else => {
                        last_err = err;
                        continue;
                    },
                };
                switch (attempt) {
                    .connected => |h| {
                        pending[i] = h;
                        results[i] = .ready;
                    },
                    .pending => |h| {
                        pending[i] = h;
                        results[i] = .idle;
                        wake = @min(wake, expires[i]);
                    },
                }
            }
            if (results[i] == .ready) {
                try hooks.check();
                const index = q.items[next[i] - 1];
                const winner = pending[i].?;
                pending[i] = null;
                if (requested_family == .any and dual_stack_competition) remember(host, port, familyOf(addrs[index]));
                return .{ .index = index, .handle = winner };
            }
        }
        if (pending[0] == null and pending[1] == null) return last_err;
        const wait = @max(0, wake - hooks.now());
        results = try hooks.poll(pending[0], pending[1], @intCast(wait));
    }
}

const SocketHooks = struct {
    cancellable: bool,

    fn now(_: SocketHooks) i64 {
        return nowMs();
    }
    fn check(self: SocketHooks) !void {
        if (compat.isShutdownRequested()) return error.ShutdownRequested;
        if (self.cancellable) try std.Options.debug_io.checkCancel();
    }
    fn start(_: SocketHooks, addr: net.Address) anyerror!net.ConnectStart {
        return net.startNonblockingConnect(addr);
    }
    fn close(_: SocketHooks, stream: net.Stream) void {
        net.close(stream);
    }
    fn poll(self: SocketHooks, a: ?net.Stream, b: ?net.Stream, ms: u64) ![2]net.PollConnectSlot {
        return net.pollPendingConnects(a, b, if (self.cancellable) @min(ms, 25) else ms);
    }
};

pub fn connectDashboardTcp(allocator: std.mem.Allocator, addrs: []const net.Address, excluded: []const bool, requested_family: Family, host: []const u8, port: u16, options: Options) !WonConnect(net.Stream) {
    const hooks = SocketHooks{ .cancellable = options.cancellable_io };
    const won = try raceWithHooks(net.Stream, allocator, addrs, excluded, requested_family, host, port, options, hooks);
    errdefer net.close(won.handle);
    return .{ .index = won.index, .handle = try net.finalizeConnectedStream(won.handle, options.io_timeout_ms) };
}
