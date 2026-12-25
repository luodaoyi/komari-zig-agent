//! Per-interface counter tracking with bounded rebound and sleep/wake suppression.
const std = @import("std");

pub const rebound_active_samples = 30;
pub const max_sleep_clock_skew_ms = 15_000;
pub const default_max_tracked_nics = 256;

pub const ByteCounters = struct { rx: u64 = 0, tx: u64 = 0 };
pub const NicSample = struct { name: []const u8, counters: ByteCounters };
pub const RateTotals = struct { up: u64 = 0, down: u64 = 0, total_up: u64 = 0, total_down: u64 = 0 };

/// A decrease retains the old high-water mark for thirty increasing samples.
pub const CounterTrackState = struct {
    previous: u64,
    high_water: ?u64 = null,
    active_samples: u8 = 0,

    pub fn initBaseline(value: u64) CounterTrackState {
        return .{ .previous = value };
    }

    pub fn advance(self: *CounterTrackState, value: u64) u64 {
        const previous = self.previous;
        self.previous = value;
        if (value < previous) {
            self.high_water = @max(self.high_water orelse previous, previous);
            self.active_samples = 0;
            return 0;
        }
        if (self.high_water) |high| {
            if (value >= high) {
                self.high_water = null;
                self.active_samples = 0;
                return 0;
            }
            if (value > previous) {
                self.active_samples += 1;
                if (self.active_samples >= rebound_active_samples) {
                    self.high_water = null;
                    self.active_samples = 0;
                }
            }
        }
        return value - previous;
    }
};

pub const PairTrackState = struct { rx: CounterTrackState, tx: CounterTrackState };

/// Wall rollback is harmless; only wall time exceeding monotonic time suppresses rates.
pub fn isSleepWakeJump(prev_mono_ms: i64, now_mono_ms: i64, prev_wall_ms: i64, now_wall_ms: i64) bool {
    const mono = @as(i128, now_mono_ms) - prev_mono_ms;
    const wall = @as(i128, now_wall_ms) - prev_wall_ms;
    return wall - mono > max_sleep_clock_skew_ms;
}

/// Widen before multiplication and saturate the public u64 result.
pub fn ratePerSecondWidened(delta_bytes: u128, elapsed_ms: u64) u64 {
    if (elapsed_ms == 0) return 0;
    const scaled = std.math.mul(u128, delta_bytes, 1000) catch return std.math.maxInt(u64);
    return @intCast(@min(scaled / elapsed_ms, std.math.maxInt(u64)));
}

/// Owns names and the proc root; callers supply a complete, successfully read tick.
pub const SpeedTracker = struct {
    pub const Entry = struct { track: PairTrackState, generation: u64 };
    entries: std.StringArrayHashMapUnmanaged(Entry) = .empty,
    prev_mono_ms: ?i64 = null,
    prev_wall_ms: ?i64 = null,
    host_proc: ?[]const u8 = null,
    generation: u64 = 0,
    max_entries: usize = default_max_tracked_nics,

    pub fn deinit(self: *SpeedTracker, allocator: std.mem.Allocator) void {
        for (self.entries.keys()) |name| allocator.free(name);
        self.entries.deinit(allocator);
        if (self.host_proc) |path| allocator.free(path);
        self.* = .{};
    }

    pub fn count(self: *const SpeedTracker) usize {
        return self.entries.count();
    }

    fn remove(self: *SpeedTracker, allocator: std.mem.Allocator, index: usize) void {
        allocator.free(self.entries.keys()[index]);
        self.entries.orderedRemoveAt(index);
    }

    pub fn update(self: *SpeedTracker, allocator: std.mem.Allocator, samples: []const NicSample, mono_ms: i64, wall_ms: i64, host_proc: []const u8) !RateTotals {
        if (self.host_proc == null or !std.mem.eql(u8, self.host_proc.?, host_proc)) {
            const owned = try allocator.dupe(u8, host_proc);
            if (self.host_proc) |old| allocator.free(old);
            self.host_proc = owned;
            while (self.count() != 0) self.remove(allocator, 0);
            self.prev_mono_ms = null;
            self.prev_wall_ms = null;
        }
        // Reserve the bounded map before advancing existing counters.
        try self.entries.ensureTotalCapacity(allocator, @min(self.max_entries, self.count() + samples.len));
        self.generation +%= 1;
        // Mark retained NICs before insertion so a full map never evicts a later sample.
        for (samples) |sample| {
            if (self.entries.getPtr(sample.name)) |entry| entry.generation = self.generation;
        }
        var totals = RateTotals{};
        var up: u128 = 0;
        var down: u128 = 0;
        for (samples, 0..) |sample, index| {
            var duplicate = false;
            for (samples[0..index]) |earlier| {
                if (std.mem.eql(u8, earlier.name, sample.name)) {
                    duplicate = true;
                    break;
                }
            }
            if (duplicate) continue;
            // Duplicate rows are snapshots of the same NIC, not additive traffic.
            var counters = sample.counters;
            for (samples[index + 1 ..]) |other| {
                if (!std.mem.eql(u8, other.name, sample.name)) continue;
                counters.rx = @max(counters.rx, other.counters.rx);
                counters.tx = @max(counters.tx, other.counters.tx);
            }
            totals.total_up +|= counters.tx;
            totals.total_down +|= counters.rx;
            if (self.entries.getPtr(sample.name)) |entry| {
                up += entry.track.tx.advance(counters.tx);
                down += entry.track.rx.advance(counters.rx);
            } else {
                if (self.max_entries == 0) continue;
                if (self.count() >= self.max_entries) {
                    var stale: ?usize = null;
                    for (self.entries.values(), 0..) |entry, i| {
                        if (entry.generation != self.generation) {
                            stale = i;
                            break;
                        }
                    }
                    if (stale) |i| self.remove(allocator, i) else continue;
                }
                const name = try allocator.dupe(u8, sample.name);
                errdefer allocator.free(name);
                try self.entries.put(allocator, name, .{ .generation = self.generation, .track = .{
                    .rx = .initBaseline(counters.rx),
                    .tx = .initBaseline(counters.tx),
                } });
            }
        }
        var i: usize = 0;
        while (i < self.count()) {
            if (self.entries.values()[i].generation != self.generation) self.remove(allocator, i) else i += 1;
        }
        if (self.prev_mono_ms) |previous| {
            if (mono_ms > previous and !isSleepWakeJump(previous, mono_ms, self.prev_wall_ms.?, wall_ms)) {
                const elapsed: u64 = @intCast(@as(i128, mono_ms) - previous);
                totals.up = ratePerSecondWidened(up, elapsed);
                totals.down = ratePerSecondWidened(down, elapsed);
            }
        }
        self.prev_mono_ms = mono_ms;
        self.prev_wall_ms = wall_ms;
        return totals;
    }
};
