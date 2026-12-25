//! Issue #83 evaluation only. Read fixed counters, never walk tenant files.
const std = @import("std");
const linux = @import("platform_linux");
const disk = linux.linux_disk;
const quota = linux.btrfs_quota;
const fixtures = @import("disk_filter_test.zig");
const DiskFixture = fixtures.DiskFixture;
const GiB = fixtures.GiB;
const Pair = @FieldType(disk.DiskCache, "value");
const BasicInfo = @typeInfo(@typeInfo(@TypeOf(linux.basicInfo)).@"fn".return_type.?).error_union.payload;
const Snapshot = @typeInfo(@typeInfo(@TypeOf(linux.snapshot)).@"fn".return_type.?).error_union.payload;
const t = std.testing;

fn pair(total: u64, used: u64) Pair {
    return .{ .total = total * GiB, .used = used * GiB };
}

fn poolStat(ctx: ?*const anyopaque, _: std.mem.Allocator, _: []const u8, _: *?std.StringHashMap(Pair)) !Pair {
    const pool: *const Pair = @ptrCast(@alignCast(ctx.?));
    return pool.*;
}

fn counter(f: *DiskFixture, path: []const u8) !u64 {
    const raw = try f.tmp.dir.readFileAlloc(t.io, path, t.allocator, .limited(128));
    defer t.allocator.free(raw);
    return quota.parseSysfsUint64(raw) orelse error.BadCounter;
}

test "83 step 1: only B grows, A referenced is stable but pool fallback moves" {
    for ([_][]const u8{ "1", "0" }) |flags| {
        var f: DiskFixture = try .init();
        defer f.deinit();
        try f.multiSubvol();
        const limited = flags[0] == '1';
        try f.qgroup("fs-a", 256, flags, if (limited) 20 * GiB else 0, 5 * GiB, 0, 0);
        var pool = pair(2048, 800);
        var env = f.env();
        env.statfs_ctx = &pool;
        env.statfs_fn = poolStat;
        const absent = try std.fs.path.join(t.allocator, &.{ f.root, "absent" });
        defer t.allocator.free(absent);
        for ([_]u64{ 5, 300 }, [_]u64{ 800, 1095 }) |b, used| {
            pool = pair(2048, used);
            try f.qgroup("fs-a", 257, "1", 500 * GiB, b * GiB, 0, 0);
            try fixtures.expectUsage(env, "/data", 500 * GiB, b * GiB);
            try t.expectEqual(5 * GiB, try counter(&f, "sysfs/fs-a/qgroups/0_256/referenced"));
            const a = try disk.diskInfoWithEnv(t.allocator, "/", env);
            try t.expectEqual(if (limited) pair(20, 5) else pool, a);
            var missing = env;
            missing.btrfs_sysfs_root = absent;
            try fixtures.expectUsage(missing, "/", pool.total, pool.used);
        }
    }
}

const SizeError = error{InvalidSize};
fn parseDiskSizeBytes(spec: []const u8) SizeError!u64 {
    const s = std.mem.trim(u8, spec, &std.ascii.whitespace);
    var end: usize = 0;
    while (end < s.len and (std.ascii.isDigit(s[end]) or s[end] == '.')) end += 1;
    const suffix = s[end..];
    var scale: u64 = 1;
    if (suffix.len != 0 and !std.ascii.eqlIgnoreCase(suffix, "B")) {
        const index = std.mem.indexOfScalar(u8, "KMGTP", std.ascii.toUpper(suffix[0])) orelse return error.InvalidSize;
        if (suffix.len > 1 and !std.ascii.eqlIgnoreCase(suffix[1..], "B") and
            !std.ascii.eqlIgnoreCase(suffix[1..], "iB")) return error.InvalidSize;
        scale <<= @intCast(10 * (index + 1));
    }
    var parts = std.mem.splitScalar(u8, s[0..end], '.');
    const whole = parts.first();
    if (whole.len == 0) return error.InvalidSize;
    const n = std.fmt.parseInt(u64, whole, 10) catch return error.InvalidSize;
    var bytes = std.math.mul(u64, n, scale) catch return error.InvalidSize;
    if (parts.next()) |digits| {
        if (digits.len == 0 or parts.next() != null) return error.InvalidSize;
        // Multiply decimal digits right to left. Reject fractional bytes.
        var carry: u64 = 0;
        var i = digits.len;
        while (i > 0) {
            i -= 1;
            const product = (digits[i] - '0') * scale + carry;
            if (product % 10 != 0) return error.InvalidSize;
            carry = product / 10;
        }
        bytes = std.math.add(u64, bytes, carry) catch return error.InvalidSize;
    }
    if (bytes == 0) return error.InvalidSize;
    return bytes;
}

fn resolveDiskTotalLayer(cli: ?[]const u8, env: ?[]const u8, json: ?[]const u8) SizeError!?u64 {
    const spec = json orelse env orelse cli orelse return null;
    return try parseDiskSizeBytes(spec);
}

test "83 step 2: binary units, exact integer boundaries and layer priority" {
    inline for (.{ "K", "M", "G", "T", "P" }, 1..) |unit, i| {
        inline for (.{ "", "B", "iB" }) |tail| {
            try t.expectEqual(@as(u64, 1) << (10 * i), try parseDiskSizeBytes("1" ++ unit ++ tail));
        }
    }
    try t.expectEqual(1610612736, try parseDiskSizeBytes("1.5GiB"));
    try t.expectEqual(536870912, try parseDiskSizeBytes("512M"));
    try t.expectEqual(10737418240, try parseDiskSizeBytes("10G"));
    try t.expectEqual(21474836480, try parseDiskSizeBytes("20G"));
    try t.expectEqual(GiB, try parseDiskSizeBytes(" 1gIb\t"));
    try t.expectEqual(7, try parseDiskSizeBytes("7b"));
    try t.expectEqual(std.math.maxInt(u64), try parseDiskSizeBytes("18446744073709551615"));
    for ([_][]const u8{ "", " ", "0", "0G", "-1", "NaN", "Inf", "2GBB", "1Ki", "1..2", "0.5B", "18446744073709551616", "16384PiB" }) |bad| {
        try t.expectError(error.InvalidSize, parseDiskSizeBytes(bad));
    }
    try t.expectEqual(null, try resolveDiskTotalLayer(null, null, null));
    try t.expectEqual(@as(?u64, 10 * GiB), try resolveDiskTotalLayer("10G", null, null));
    try t.expectEqual(@as(?u64, 15 * GiB), try resolveDiskTotalLayer("10G", "15G", null));
    try t.expectEqual(@as(?u64, 20 * GiB), try resolveDiskTotalLayer("10G", null, "20G"));
    try t.expectEqual(@as(?u64, 20 * GiB), try resolveDiskTotalLayer("10G", "15G", "20G"));
    try t.expectError(error.InvalidSize, resolveDiskTotalLayer("10G", null, "bad"));
}

const Evidence = union(enum) {
    tenant: u64,
    auto: Pair,
    pool,
    missing,
    EACCES,
    ENOENT,
};
const Mode = enum { manual, automatic, ambiguous, unavailable, over_limit };
const Decision = struct {
    mode: Mode,
    value: Pair,
    evidence: Evidence,
};

fn evaluateDiskTotalOverride(original: Pair, mounts: usize, limit: u64, evidence: Evidence) Decision {
    var result: Decision = .{ .mode = .ambiguous, .value = original, .evidence = evidence };
    if (mounts != 1) return result;
    result.mode = .unavailable;
    const used = switch (evidence) {
        .tenant => |bytes| bytes,
        .auto => |q| q.used,
        else => return result,
    };
    const automatic = evidence == .auto and evidence.auto.total <= limit;
    const total = if (automatic) evidence.auto.total else limit;
    if (used > total) {
        result.mode = .over_limit;
        return result;
    }
    result.mode = if (automatic) .automatic else .manual;
    result.value = .{ .total = total, .used = used };
    return result;
}

fn check(original: Pair, mounts: usize, evidence: Evidence, mode: Mode, expected: Pair) !void {
    const decision = evaluateDiskTotalOverride(original, mounts, 20 * GiB, evidence);
    try t.expectEqual(mode, decision.mode);
    try t.expectEqualDeep(evidence, decision.evidence);
    const basic: BasicInfo = .{ .disk_total = decision.value.total };
    const snapshot: Snapshot = .{ .disk = decision.value };
    try t.expectEqual(expected, snapshot.disk);
    try t.expectEqual(basic.disk_total, snapshot.disk.total);
    if (mode == .manual) try t.expectEqual(25, snapshot.disk.used * 100 / snapshot.disk.total);
}

test "83 step 2: scope and over-limit rejection retain original evidence" {
    const pool = pair(2048, 800);
    try check(pair(50, 5), 1, .{ .tenant = 5 * GiB }, .manual, pair(20, 5));
    try check(pool, 1, .pool, .unavailable, pool);
    try check(pool, 1, .missing, .unavailable, pool);
    try check(pair(50, 25), 1, .{ .tenant = 25 * GiB }, .over_limit, pair(50, 25));
    var f: DiskFixture = try .init();
    defer f.deinit();
    try f.multiSubvol();
    for ([_][]const u8{ "/;/srv/sub1-bind", "/;/data", "/;/backup" }, [_]usize{ 1, 2, 2 }) |selection, count| {
        const names = try disk.monitoringDiskListWithEnv(t.allocator, selection, f.env());
        defer fixtures.freeNames(t.allocator, names);
        try t.expectEqual(count, names.len);
        const raw = try disk.diskInfoWithEnv(t.allocator, selection, f.env());
        try check(raw, names.len, .{ .tenant = 5 * GiB }, if (count == 1) .manual else .ambiguous, if (count == 1) pair(20, 5) else raw);
    }
}

test "83 step 2: fresh quota shrinks and revoked evidence drops both fields" {
    var f: DiskFixture = try .init();
    defer f.deinit();
    try f.multiSubvol();
    const pool = pair(2048, 800);
    var env = f.env();
    env.statfs_ctx = &pool;
    env.statfs_fn = poolStat;
    for ([_]u64{ 15, 12 }) |limit| {
        try f.qgroup("fs-a", 256, "1", limit * GiB, 5 * GiB, 0, 0);
        const q = try disk.diskInfoWithEnv(t.allocator, "/", env);
        try check(pool, 1, .{ .auto = q }, .automatic, pair(limit, 5));
    }
    try check(pool, 1, .EACCES, .unavailable, pool);
    try f.tmp.dir.deleteFile(t.io, "sysfs/fs-a/qgroups/0_256/referenced");
    try t.expectError(error.FileNotFound, counter(&f, "sysfs/fs-a/qgroups/0_256/referenced"));
    try fixtures.expectUsage(env, "/", pool.total, pool.used);
    try check(pool, 1, .ENOENT, .unavailable, pool);
}
