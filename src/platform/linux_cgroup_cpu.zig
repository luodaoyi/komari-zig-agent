//! Container-wide Linux cgroup v1/v2 CPU accounting and quota normalization.
const std = @import("std");
const compat = @import("compat");

/// Maximum accepted size of one cgroup accounting or limit file.
pub const max_cgroup_file_bytes: usize = 4096;
/// Cumulative container CPU time and its effective CPU capacity.
pub const Sample = struct { usage_ns: u64, cores: f64 };
/// Tracks consecutive samples without spanning failures or capacity changes.
pub const Tracker = struct {
    previous: ?TimedSample = null,
    const TimedSample = struct { at_ns: i128, sample: Sample };

    /// Discards the baseline after disabling collection or a read failure.
    pub fn reset(self: *Tracker) void {
        self.previous = null;
    }

    /// Stores every baseline and returns a bounded percentage for valid deltas.
    pub fn update(self: *Tracker, current: Sample, now_ns: i128) ?f64 {
        const previous = self.previous;
        self.previous = .{ .at_ns = now_ns, .sample = current };
        const p = previous orelse return null;
        if (now_ns <= p.at_ns or current.usage_ns < p.sample.usage_ns or
            !std.math.isFinite(current.cores) or current.cores <= 0 or
            !std.math.isFinite(p.sample.cores) or p.sample.cores <= 0 or
            @abs(current.cores - p.sample.cores) > 1e-9) return null;
        const elapsed: f64 = @floatFromInt(std.math.sub(i128, now_ns, p.at_ns) catch return null);
        const pct = 100.0 * @as(f64, @floatFromInt(current.usage_ns - p.sample.usage_ns)) / (elapsed * current.cores);
        if (!std.math.isFinite(pct)) return null;
        return std.math.clamp(pct, 0.0, 100.0);
    }
};

const Read = union(enum) { missing, err, ok: []const u8 };

fn readBounded(path: []const u8, buf: []u8) Read {
    const file = compat.openFile(path, .{}) catch |err| return switch (err) {
        error.FileNotFound, error.NotDir => .missing,
        else => .err,
    };
    defer file.close(std.Options.debug_io);
    const n = compat.readAll(file, buf) catch return .err;
    if (n == buf.len) return .err;
    return .{ .ok = std.mem.trim(u8, buf[0..n], " \t\r\n") };
}

fn readAt(dir: []const u8, name: []const u8, buf: []u8) Read {
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    return readBounded(std.fmt.bufPrint(&path, "{s}/{s}", .{ dir, name }) catch return .err, buf);
}

fn parseStrictUint(comptime T: type, s: []const u8) ?T {
    if (s.len == 0) return null;
    for (s) |c| if (c < '0' or c > '9') return null;
    return std.fmt.parseInt(T, s, 10) catch null;
}

fn parseCpusetCount(s: []const u8) ?u32 {
    var count: u32 = 0;
    var spans = std.mem.splitScalar(u8, s, ',');
    while (spans.next()) |span| {
        var range = std.mem.splitScalar(u8, span, '-');
        const lo = parseStrictUint(u32, range.next() orelse return null) orelse return null;
        const hi = if (range.next()) |end| parseStrictUint(u32, end) orelse return null else lo;
        if (range.next() != null or hi < lo) return null;
        count = std.math.add(u32, count, std.math.add(u32, hi - lo, 1) catch return null) catch return null;
    }
    return if (count > 0) count else null;
}

fn capacity(visible: u32, quota: ?f64, cpuset: ?u32) ?f64 {
    var cores: f64 = @floatFromInt(visible);
    if (quota) |q| cores = @min(cores, q);
    if (cpuset) |c| cores = @min(cores, @as(f64, @floatFromInt(c)));
    return if (std.math.isFinite(cores) and cores > 0) cores else null;
}

fn readV2(root: []const u8, stat: []const u8, visible: u32) ?Sample {
    var usage: ?u64 = null;
    var lines = std.mem.splitScalar(u8, stat, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t\r");
        if (!std.mem.eql(u8, fields.next() orelse continue, "usage_usec")) continue;
        const us = parseStrictUint(u64, fields.next() orelse return null) orelse return null;
        if (fields.next() != null or usage != null) return null;
        usage = std.math.mul(u64, us, 1000) catch return null;
    }
    var buf: [max_cgroup_file_bytes + 1]u8 = undefined;
    var quota: ?f64 = null;
    switch (readAt(root, "cpu.max", &buf)) {
        .err => return null,
        .missing => {},
        .ok => |value| {
            var fields = std.mem.tokenizeAny(u8, value, " \t\r\n");
            const q = fields.next() orelse return null;
            const period = parseStrictUint(u64, fields.next() orelse return null) orelse return null;
            if (period == 0 or fields.next() != null) return null;
            if (!std.mem.eql(u8, q, "max")) {
                const n = parseStrictUint(u64, q) orelse return null;
                if (n == 0) return null;
                quota = @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(period));
            }
        },
    }
    const cpuset: ?u32 = switch (readAt(root, "cpuset.cpus.effective", &buf)) {
        .missing => null,
        .err => return null,
        .ok => |value| parseCpusetCount(value) orelse return null,
    };
    return .{ .usage_ns = usage orelse return null, .cores = capacity(visible, quota, cpuset) orelse return null };
}

const cpu_dirs = [_][]const u8{ "cpu", "cpu,cpuacct", "cpuacct,cpu", "" };
const usage_paths = [_][]const u8{ "cpuacct/cpuacct.usage", "cpu,cpuacct/cpuacct.usage", "cpuacct,cpu/cpuacct.usage", "cpuacct.usage" };

fn readV1(root: []const u8, usage: []const u8, cpu_dir: ?[]const u8, cpuset_dir: ?[]const u8, visible: u32) ?Sample {
    const ns = parseStrictUint(u64, usage) orelse return null;
    var qbuf: [max_cgroup_file_bytes + 1]u8 = undefined;
    var pbuf: [max_cgroup_file_bytes + 1]u8 = undefined;
    var quota: ?f64 = null;
    for (cpu_dirs) |candidate| {
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const dir = cpu_dir orelse (std.fmt.bufPrint(&path, "{s}/{s}", .{ root, candidate }) catch return null);
        const q = readAt(dir, "cpu.cfs_quota_us", &qbuf);
        const p = readAt(dir, "cpu.cfs_period_us", &pbuf);
        if (q == .err or p == .err) return null;
        if (q == .missing and p == .missing) {
            if (cpu_dir != null) break;
            continue;
        }
        const period: ?u64 = if (p == .ok) parseStrictUint(u64, p.ok) orelse return null else null;
        if (period == 0) return null;
        if (q == .ok and !std.mem.eql(u8, q.ok, "-1")) {
            const n = parseStrictUint(u64, q.ok) orelse return null;
            if (n == 0) return null;
            quota = @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(period orelse return null));
        }
        break;
    }
    var cpuset: ?u32 = null;
    if (cpuset_dir) |dir| {
        for ([_][]const u8{ "cpuset.effective_cpus", "cpuset.cpus" }) |name| {
            switch (readAt(dir, name, &qbuf)) {
                .err => return null,
                .missing => {},
                .ok => |s| {
                    cpuset = parseCpusetCount(s) orelse return null;
                    break;
                },
            }
        }
    } else {
        for ([_][]const u8{ "cpuset/cpuset.effective_cpus", "cpuset.effective_cpus", "cpuset/cpuset.cpus", "cpuset.cpus" }) |name| {
            switch (readAt(root, name, &qbuf)) {
                .err => return null,
                .missing => {},
                .ok => |s| {
                    cpuset = parseCpusetCount(s) orelse return null;
                    break;
                },
            }
        }
    }
    return .{ .usage_ns = ns, .cores = capacity(visible, quota, cpuset) orelse return null };
}

fn unescapeMount(s: []const u8, buf: []u8) ?[]const u8 {
    var i: usize = 0;
    var n: usize = 0;
    while (i < s.len) : (i += 1) {
        if (n == buf.len) return null;
        if (s[i] == '\\') {
            if (s.len - i < 4) return null;
            const code = s[i + 1 ..][0..3];
            buf[n] = if (std.mem.eql(u8, code, "040")) ' ' else if (std.mem.eql(u8, code, "011")) '\t' else if (std.mem.eql(u8, code, "012")) '\n' else if (std.mem.eql(u8, code, "134")) '\\' else return null;
            i += 3;
        } else buf[n] = s[i];
        n += 1;
    }
    const path = buf[0..n];
    return if (std.fs.path.isAbsolute(path)) path else null;
}

fn readMounts(path: []const u8, visible: u32) ?Sample {
    var mountbuf: [64 * 1024 + 1]u8 = undefined;
    const mounts = switch (readBounded(path, &mountbuf)) {
        .ok => |s| s,
        else => return null,
    };
    var dirs: [3][std.Io.Dir.max_path_bytes]u8 = undefined;
    var controllers: [3]?[]const u8 = .{ null, null, null };
    var lines = std.mem.splitScalar(u8, mounts, '\n');
    while (lines.next()) |line| {
        const sep = std.mem.indexOf(u8, line, " - ") orelse continue;
        var before = std.mem.tokenizeScalar(u8, line[0..sep], ' ');
        for (0..4) |_| _ = before.next() orelse return null;
        const encoded = before.next() orelse return null;
        var decoded: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const mount = unescapeMount(encoded, &decoded) orelse return null;
        var after = std.mem.tokenizeScalar(u8, line[sep + 3 ..], ' ');
        const fs = after.next() orelse return null;
        _ = after.next() orelse return null;
        const options = after.next() orelse return null;
        var buf: [max_cgroup_file_bytes + 1]u8 = undefined;
        if (std.mem.eql(u8, fs, "cgroup2")) {
            switch (readAt(mount, "cpu.stat", &buf)) {
                .ok => |s| return readV2(mount, s, visible),
                .err => return null,
                .missing => {},
            }
        } else if (std.mem.eql(u8, fs, "cgroup")) {
            var tokens = std.mem.splitScalar(u8, options, ',');
            while (tokens.next()) |token| {
                for ([_][]const u8{ "cpuacct", "cpu", "cpuset" }, 0..) |controller, index| {
                    if (controllers[index] == null and std.mem.eql(u8, controller, token)) {
                        @memcpy(dirs[index][0..mount.len], mount);
                        controllers[index] = dirs[index][0..mount.len];
                    }
                }
            }
        }
    }
    var buf: [max_cgroup_file_bytes + 1]u8 = undefined;
    const acct = controllers[0] orelse return null;
    return switch (readAt(acct, "cpuacct.usage", &buf)) {
        .ok => |s| readV1(acct, s, controllers[1], controllers[2], visible),
        else => null,
    };
}

fn isV1CpuStat(stat: []const u8) bool {
    var has_v1_marker = false;
    var lines = std.mem.splitScalar(u8, stat, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t\r");
        const key = fields.next() orelse continue;
        if (std.mem.eql(u8, key, "usage_usec")) return false;
        if (std.mem.eql(u8, key, "nr_periods") or
            std.mem.eql(u8, key, "nr_throttled") or
            std.mem.eql(u8, key, "throttled_time")) has_v1_marker = true;
    }
    return has_v1_marker;
}

/// Reads only the mounted container root, never a process leaf or child sum.
pub fn readContainerSample(cgroup_root: []const u8, mountinfo_path: ?[]const u8, visible_cores: u32) ?Sample {
    if (visible_cores == 0) return null;
    var buf: [max_cgroup_file_bytes + 1]u8 = undefined;
    switch (readAt(cgroup_root, "cpu.stat", &buf)) {
        .ok => |s| if (!isV1CpuStat(s)) return readV2(cgroup_root, s, visible_cores),
        .err => return null,
        .missing => {},
    }
    for (usage_paths) |name| {
        switch (readAt(cgroup_root, name, &buf)) {
            .ok => |s| return readV1(cgroup_root, s, null, null, visible_cores),
            .err => return null,
            .missing => {},
        }
    }
    return readMounts(mountinfo_path orelse return null, visible_cores);
}
