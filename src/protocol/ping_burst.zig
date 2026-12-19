const std = @import("std");
const dns = @import("dns");
const net = @import("net");
const compat = @import("compat");
const ping = @import("ping.zig");

pub const BurstResult = struct {
    pings: u32,
    loss: u32,
    rtts: []f64,

    pub fn deinit(self: BurstResult, allocator: std.mem.Allocator) void {
        allocator.free(self.rtts);
    }
};

fn allLossResult(allocator: std.mem.Allocator, total_pings: u32) error{OutOfMemory}!BurstResult {
    return .{
        .pings = total_pings,
        .loss = total_pings,
        .rtts = try allocator.alloc(f64, 0),
    };
}

/// A slow sample consumes the interval. Never add another full delay after it.
pub fn sampleDelayMs(interval: u64, elapsed_ms: i64) u64 {
    return interval -| @as(u64, @intCast(@max(0, elapsed_ms)));
}

pub fn measureBurstMs(
    allocator: std.mem.Allocator,
    probe_type: []const u8,
    host_raw: []const u8,
    port_override: u16,
    pings_count: u32,
    ping_interval_ms: u64,
    timeout_ms: u64,
    custom_dns: []const u8,
    cancelled: ?*const std.atomic.Value(bool),
) error{ ShutdownRequested, OutOfMemory, InvalidProbeType }!BurstResult {
    if (compat.isShutdownRequested()) return error.ShutdownRequested;
    const kind = ping.normalizePingType(probe_type) orelse return error.InvalidProbeType;
    const total_pings: u32 = @max(1, @min(60, pings_count));
    const effective_timeout: u64 = @max(200, @min(15_000, timeout_ms));
    const interval: u64 = @min(5_000, ping_interval_ms);

    const http_target = if (kind == .http)
        ping.parseHttpPingTargetWithPort(allocator, host_raw, port_override) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return allLossResult(allocator, total_pings),
        }
    else
        null;
    defer if (http_target) |parsed| parsed.deinit(allocator);

    const host, const port: u16 = switch (kind) {
        .tcp => blk: {
            if (port_override != 0) {
                break :blk .{ ping.parseHostOnly(host_raw), port_override };
            }
            const parsed = ping.parseTcpTarget(host_raw) catch return allLossResult(allocator, total_pings);
            const parsed_port = std.fmt.parseInt(u16, parsed.port, 10) catch return allLossResult(allocator, total_pings);
            break :blk .{ parsed.host, parsed_port };
        },
        .http => .{ http_target.?.host, http_target.?.port },
        .icmp, .icmp6 => .{ ping.parseHostOnly(host_raw), 0 },
    };

    const resolved = dns.resolveHostWithTimeout(allocator, host, port, custom_dns, effective_timeout) catch |err| {
        if (@as(anyerror, err) == error.ShutdownRequested) return error.ShutdownRequested;
        return allLossResult(allocator, total_pings);
    };
    defer allocator.free(resolved);

    const filtered = ping.filterAddrsForProbeKind(resolved, kind);
    if (filtered.len == 0) {
        return allLossResult(allocator, total_pings);
    }

    var rtts = std.ArrayList(f64).empty;
    errdefer rtts.deinit(allocator);
    try rtts.ensureTotalCapacityPrecise(allocator, total_pings);
    var loss: u32 = 0;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var idx: u32 = 0;
    while (idx < total_pings) : (idx += 1) {
        if (compat.isShutdownRequested()) return error.ShutdownRequested;
        if (cancelled) |flag| if (flag.load(.acquire)) return error.ShutdownRequested;
        const started_ms = compat.monotonicMilliTimestamp();
        const deadline_ms = started_ms + @as(i64, @intCast(effective_timeout));
        const ns_opt: ?i64 = switch (kind) {
            .tcp => ping.tcpPingNs(filtered, effective_timeout) catch |err| blk: {
                if (err == error.ShutdownRequested) return error.ShutdownRequested;
                break :blk null;
            },
            .http => blk: {
                const ns = ping.httpPingNs(arena.allocator(), filtered, http_target.?, effective_timeout) catch |err| {
                    if (err == error.ShutdownRequested) return error.ShutdownRequested;
                    break :blk null;
                };
                break :blk if (ns >= 0) ns else null;
            },
            .icmp, .icmp6 => blk: {
                const v = ping.icmpPingAddresses(filtered, deadline_ms, ping.IcmpMode.auto, ping.icmpPingAddressNs) catch |err| {
                    if (err == error.ShutdownRequested) return error.ShutdownRequested;
                    break :blk null;
                };
                break :blk if (v >= 0) v else null;
            },
        };
        _ = arena.reset(.{ .retain_with_limit = 16 * 1024 });

        if (ns_opt) |ns| {
            const clamped_ns = @max(@as(i64, 0), ns);
            const hundredths = @divFloor(clamped_ns, 10_000);
            const ms_rounded = @as(f64, @floatFromInt(hundredths)) / 100.0;
            rtts.appendAssumeCapacity(ms_rounded);
        } else {
            loss += 1;
        }

        if (idx + 1 < total_pings and interval > 0) {
            const delay = sampleDelayMs(interval, compat.monotonicMilliTimestamp() - started_ms);
            if (delay > 0 and compat.waitShutdownMs(delay)) return error.ShutdownRequested;
        }
    }

    return .{
        .pings = total_pings,
        .loss = loss,
        .rtts = try rtts.toOwnedSlice(allocator),
    };
}
