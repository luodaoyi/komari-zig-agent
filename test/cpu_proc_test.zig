const std = @import("std");
const linux = @import("platform_linux");
const cgroup = linux.cgroup_cpu;
const gpa = std.testing.allocator;
const second = std.time.ns_per_s;

// Fixtures use real files and the production reader. Keep the native absolute
// path (including Windows drive letters) when placing it into mountinfo.
const CpuFixture = struct {
    tmp: std.testing.TmpDir,
    path: [std.Io.Dir.max_path_bytes]u8 = undefined,
    path_len: usize,

    fn init() !CpuFixture {
        var fixture: CpuFixture = .{ .tmp = std.testing.tmpDir(.{}), .path_len = 0 };
        errdefer fixture.tmp.cleanup();
        fixture.path_len = try fixture.tmp.dir.realPath(std.testing.io, &fixture.path);
        return fixture;
    }

    fn root(self: *const CpuFixture) []const u8 {
        return self.path[0..self.path_len];
    }

    fn write(self: *CpuFixture, path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(path)) |parent| try self.tmp.dir.createDirPath(std.testing.io, parent);
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = data });
    }

    fn mkdir(self: *CpuFixture, path: []const u8) !void {
        try self.tmp.dir.createDirPath(std.testing.io, path);
    }

    fn deinit(self: *CpuFixture) void {
        self.tmp.cleanup();
    }

    fn v2(self: *CpuFixture, usage: []const u8, quota: ?[]const u8, cpuset: ?[]const u8) !void {
        try self.write("cpu.stat", usage);
        if (quota) |data| try self.write("cpu.max", data);
        if (cpuset) |data| try self.write("cpuset.cpus.effective", data);
    }
};

fn expectPercent(expected: f64, actual: f64) !void {
    try std.testing.expect(std.math.isFinite(actual));
    try std.testing.expectApproxEqAbs(expected, actual, 0.000001);
}

fn mountLine(fixture: *CpuFixture, directory: []const u8, fs: []const u8, controllers: []const u8) ![]u8 {
    const absolute = try std.fs.path.join(gpa, &.{ fixture.root(), directory });
    defer gpa.free(absolute);
    try std.testing.expect(std.fs.path.isAbsolute(absolute));
    var encoded: std.ArrayList(u8) = .empty;
    defer encoded.deinit(gpa);
    for (absolute) |byte| {
        const escape: ?[]const u8 = switch (byte) {
            ' ' => "\\040",
            '\t' => "\\011",
            '\n' => "\\012",
            '\\' => "\\134",
            else => null,
        };
        if (escape) |value| try encoded.appendSlice(gpa, value) else try encoded.append(gpa, byte);
    }
    return std.fmt.allocPrint(gpa, "31 20 0:28 /container {s} rw,nosuid,nodev shared:1 - {s} cgroup rw,{s}\n", .{ encoded.items, fs, controllers });
}

test "cgroup read failure recovery maintains regular proc deltas without a cross gap" {
    var fixture = try CpuFixture.init();
    defer fixture.deinit();
    defer linux.resetCpuSamplersForTest();
    const stats = [_][]const u8{
        "cpu 100 0 0 100\n", "cpu 125 0 0 175\n", "cpu 175 0 0 225\n",
        "cpu 200 0 0 300\n", "cpu 225 0 0 375\n",
    };
    var regular: [stats.len]f64 = undefined;
    linux.resetCpuSamplersForTest();
    for (stats, 0..) |stat, tick| {
        try fixture.write("stat", stat);
        regular[tick] = linux.sampleCpuUsageForTest(.{ .host_proc = fixture.root() }, "broken-root", null, 8, @as(i128, @intCast(tick)) * second);
    }
    linux.resetCpuSamplersForTest();
    try fixture.write("cpu.max", "200000 100000\n");
    const usage = [_][]const u8{ "usage_usec 1000000\n", "usage_usec 2000000\n", "", "usage_usec 9000000\n", "usage_usec 10000000\n" };
    const options: linux.SnapshotOptions = .{ .cgroup_cpu = true, .host_proc = fixture.root() };
    for (stats, usage, 0..) |stat, cpu, tick| {
        try fixture.write("stat", stat);
        if (tick == 2) {
            try fixture.tmp.dir.deleteFile(std.testing.io, "cpu.stat");
            try fixture.mkdir("cpu.stat");
        } else {
            if (tick == 3) try fixture.tmp.dir.deleteDir(std.testing.io, "cpu.stat");
            try fixture.write("cpu.stat", cpu);
        }
        const actual = linux.sampleCpuUsageForTest(options, fixture.root(), null, 8, @as(i128, @intCast(tick)) * second);
        try expectPercent(if (tick == 1 or tick == 4) 50 else regular[tick], actual);
    }
}

test "cgroup toggles reset baselines and disabled samples ignore broken roots" {
    var fixture = try CpuFixture.init();
    defer fixture.deinit();
    linux.resetCpuSamplersForTest();
    defer linux.resetCpuSamplersForTest();
    try fixture.write("cpu.max", "200000 100000\n");
    try fixture.mkdir("broken/cpu.stat");
    const broken = try std.fs.path.join(gpa, &.{ fixture.root(), "broken" });
    defer gpa.free(broken);
    const enabled = [_]bool{ false, true, false, true, true };
    for (enabled, 0..) |on, tick| {
        var buf: [96]u8 = undefined;
        const stat = try std.fmt.bufPrint(&buf, "cpu {d} 0 0 {d}\n", .{ 100 + tick * 25, 100 + tick * 75 });
        try fixture.write("stat", stat);
        const usage = try std.fmt.bufPrint(&buf, "usage_usec {d}\n", .{1000000 + tick * 1000000});
        try fixture.write("cpu.stat", usage);
        const actual = linux.sampleCpuUsageForTest(.{ .host_proc = fixture.root(), .cgroup_cpu = on }, if (on) fixture.root() else broken, null, 8, @as(i128, @intCast(tick)) * second);
        try expectPercent(if (tick == 0) 0.001 else if (tick == 4) 50 else 25, actual);
    }
}

test "cgroup quota change resets effective capacity before the next percentage" {
    var fixture = try CpuFixture.init();
    defer fixture.deinit();
    linux.resetCpuSamplersForTest();
    defer linux.resetCpuSamplersForTest();
    try fixture.v2("usage_usec 1000000\n", "50000 100000\n", null);
    try fixture.write("stat", "cpu 100 0 0 100\n");
    const options: linux.SnapshotOptions = .{ .host_proc = fixture.root(), .cgroup_cpu = true };
    try expectPercent(0.001, linux.sampleCpuUsageForTest(options, fixture.root(), null, 8, 0));
    try fixture.write("cpu.stat", "usage_usec 1500000\n");
    try fixture.write("stat", "cpu 125 0 0 175\n");
    try expectPercent(100, linux.sampleCpuUsageForTest(options, fixture.root(), null, 8, second));
    try fixture.write("cpu.max", "200000 100000\n");
    try fixture.write("cpu.stat", "usage_usec 2500000\n");
    try fixture.write("stat", "cpu 150 0 0 250\n");
    try expectPercent(25, linux.sampleCpuUsageForTest(options, fixture.root(), null, 8, 2 * second));
    try fixture.write("cpu.stat", "usage_usec 3500000\n");
    try expectPercent(50, linux.sampleCpuUsageForTest(options, fixture.root(), null, 8, 3 * second));
}

test "proc CPU baselines own path keys and clear after a missing stat" {
    var fixture = try CpuFixture.init();
    defer fixture.deinit();
    linux.resetCpuSamplersForTest();
    defer linux.resetCpuSamplersForTest();
    try fixture.write("a/stat", "cpu 100 0 0 100\n");
    try fixture.write("b/stat", "cpu 125 0 0 175\n");
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try std.fmt.bufPrint(&path_buffer, "{s}/a", .{fixture.root()});
    const options: linux.SnapshotOptions = .{ .host_proc = @as([]const u8, root) };
    try expectPercent(0.001, linux.sampleCpuUsageForTest(options, "unused", null, 8, 0));
    root[root.len - 1] = 'b';
    try expectPercent(0.001, linux.sampleCpuUsageForTest(options, "unused", null, 8, second));
    try fixture.write("b/stat", "cpu 150 0 0 250\n");
    try expectPercent(25, linux.sampleCpuUsageForTest(options, "unused", null, 8, 2 * second));
    try fixture.tmp.dir.deleteFile(std.testing.io, "b/stat");
    try expectPercent(0.001, linux.sampleCpuUsageForTest(options, "unused", null, 8, 3 * second));
    try fixture.write("b/stat", "cpu 175 0 0 325\n");
    try expectPercent(0.001, linux.sampleCpuUsageForTest(options, "unused", null, 8, 4 * second));
    try fixture.write("b/stat", "cpu 200 0 0 400\n");
    try expectPercent(25, linux.sampleCpuUsageForTest(options, "unused", null, 8, 5 * second));
}

test "cpu usage is calculated from proc stat delta" {
    const previous = linux.parseCpuStat("cpu  100 0 100 800 0 0 0 0 0 0\n").?;
    const current = linux.parseCpuStat("cpu  150 0 150 900 0 0 0 0 0 0\n").?;
    try std.testing.expectEqual(@as(f64, 50.0), linux.cpuUsagePercent(previous, current));
}

test "connection parser counts tcp and udp entries excluding headers" {
    const table =
        \\  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode
        \\   0: 0100007F:0016 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 1 1 0000000000000000 100 0 0 10 0
        \\   1: 0100007F:9C4C 0100007F:0016 01 00000000:00000000 00:00000000 00000000  1000        0 2 1 0000000000000000 20 4 30 10 -1
    ;
    try std.testing.expectEqual(@as(u64, 2), linux.countProcNetConnections(table));
}

test "proc stat reader takes only the aggregate CPU line" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var directory: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const directory_len = try tmp.dir.realPath(io, &directory);
    const root = directory[0..directory_len];

    const aggregate = "cpu 100 0 100 800 5 0 0 0 0 0";
    const per_core = "cpu0 999 0 0 0\n" ** 1024;
    try tmp.dir.writeFile(io, .{ .sub_path = "stat", .data = aggregate ++ "\n" ++ per_core });
    try std.testing.expectEqual(linux.parseCpuStat(aggregate), try linux.readCpuStatForTest(root));

    try tmp.dir.writeFile(io, .{ .sub_path = "stat", .data = aggregate });
    try std.testing.expectEqual(linux.parseCpuStat(aggregate), try linux.readCpuStatForTest(root));

    const oversized_line = "cpu 1 2 3" ++ (" " ** 256) ++ "4\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "stat", .data = oversized_line });
    try std.testing.expectEqual(null, try linux.readCpuStatForTest(root));
}

test "production v2 CPU capacity matrix uses the tightest available limit" {
    const Row = struct {
        quota: ?[]const u8,
        cpuset: ?[]const u8,
        cores: u32 = 8,
        expected: f64,
    };
    const rows = [_]Row{
        .{ .quota = "200000 100000\n", .cpuset = "0-3\n", .expected = 12.5 },
        .{ .quota = "400000 100000\n", .cpuset = "0-1\n", .expected = 12.5 },
        .{ .quota = "200000 100000\n", .cpuset = "0-1\n", .expected = 12.5 },
        .{ .quota = "50000 100000\n", .cpuset = "0-3\n", .expected = 50 },
        .{ .quota = "max 100000\n", .cpuset = "0-3\n", .expected = 6.25 },
        .{ .quota = null, .cpuset = "0-3\n", .expected = 6.25 },
        .{ .quota = "200000 100000\n", .cpuset = null, .expected = 12.5 },
        .{ .quota = "max 100000\n", .cpuset = null, .expected = 3.125 },
        .{ .quota = null, .cpuset = null, .expected = 3.125 },
        .{ .quota = null, .cpuset = "0,2-3,7\n", .expected = 6.25 },
        .{ .quota = "1600000 100000\n", .cpuset = "0-15\n", .cores = 4, .expected = 6.25 },
    };
    defer linux.resetCpuSamplersForTest();
    for (rows, 0..) |row, index| {
        errdefer std.debug.print("v2 capacity matrix row {d}\n", .{index});
        var fixture = try CpuFixture.init();
        defer fixture.deinit();
        linux.resetCpuSamplersForTest();
        try fixture.v2("usage_usec 1000000\n", row.quota, row.cpuset);
        const sample = cgroup.readContainerSample(fixture.root(), null, row.cores).?;
        try std.testing.expectEqual(@as(u64, second), sample.usage_ns);
        try expectPercent(25.0 / row.expected, sample.cores);
        try fixture.write("stat", "cpu 100 0 100 800\n");
        const options: linux.SnapshotOptions = .{ .cgroup_cpu = true, .host_proc = fixture.root() };
        try expectPercent(0.001, linux.sampleCpuUsageForTest(options, fixture.root(), null, row.cores, second));
        try fixture.write("cpu.stat", "usage_usec 1250000\n");
        try expectPercent(row.expected, linux.sampleCpuUsageForTest(options, fixture.root(), null, row.cores, 2 * second));
    }
}

test "production cgroup CPU uses the visible root and never sums child groups" {
    var fixture = try CpuFixture.init();
    defer fixture.deinit();
    defer linux.resetCpuSamplersForTest();
    linux.resetCpuSamplersForTest();
    try fixture.v2("user_usec 400000\nsystem_usec 600000\nusage_usec 1000000\nnr_periods 10\n", "200000 100000\n", "0-7\n");
    try fixture.write("system.slice/agent.service/cpu.stat", "usage_usec 100000\n");
    try fixture.write("system.slice/agent.service/cpu.max", "10000 100000\n");
    const options: linux.SnapshotOptions = .{ .cgroup_cpu = true, .host_proc = fixture.root() };
    try expectPercent(0.001, linux.sampleCpuUsageForTest(options, fixture.root(), null, 8, second));
    try fixture.write("cpu.stat", "usage_usec 2000000\nuser_usec 1000000\nsystem_usec 1000000\n");
    try fixture.write("system.slice/agent.service/cpu.stat", "usage_usec 200000\n");
    try expectPercent(50, linux.sampleCpuUsageForTest(options, fixture.root(), null, 8, 2 * second));
}

test "production v1 CPU reads both combined and split direct controllers" {
    for ([_]bool{ false, true }) |combined| {
        var fixture = try CpuFixture.init();
        defer fixture.deinit();
        defer linux.resetCpuSamplersForTest();
        linux.resetCpuSamplersForTest();
        const accounting = if (combined) "cpu,cpuacct/cpuacct.usage" else "cpuacct/cpuacct.usage";
        const quota = if (combined) "cpu,cpuacct/cpu.cfs_quota_us" else "cpu/cpu.cfs_quota_us";
        const period = if (combined) "cpu,cpuacct/cpu.cfs_period_us" else "cpu/cpu.cfs_period_us";
        try fixture.write(accounting, "1000000000\n");
        try fixture.write(quota, "200000\n");
        try fixture.write(period, "100000\n");
        try fixture.write("cpuset/cpuset.cpus", "0-3\n");
        const child = if (combined) "cpu,cpuacct/system.slice/agent.service/cpuacct.usage" else "cpuacct/system.slice/agent.service/cpuacct.usage";
        try fixture.write(child, "100000000\n");
        const options: linux.SnapshotOptions = .{ .cgroup_cpu = true, .host_proc = fixture.root() };
        try expectPercent(0.001, linux.sampleCpuUsageForTest(options, fixture.root(), null, 8, second));
        try fixture.write(accounting, "2000000000\n");
        try fixture.write(child, "200000000\n");
        try expectPercent(50, linux.sampleCpuUsageForTest(options, fixture.root(), null, 8, 2 * second));
    }
}

test "production mountinfo discovers v2 and combined or split v1 in hybrid layouts" {
    const Layout = enum { v2, combined, split };
    for ([_]Layout{ .v2, .combined, .split }) |layout| {
        var fixture = try CpuFixture.init();
        defer fixture.deinit();
        defer linux.resetCpuSamplersForTest();
        linux.resetCpuSamplersForTest();
        try fixture.mkdir("empty-root");
        // A hybrid unified mount without CPU accounting must not hide v1.
        try fixture.mkdir("unified mount");
        const unified = try mountLine(&fixture, "unified mount", "cgroup2", "");
        defer gpa.free(unified);
        const acct_dir = if (layout == .v2) "unified mount" else "accounting mount";
        const cpu_dir = if (layout == .combined) acct_dir else "quota mount";
        const usage_file = if (layout == .v2) "unified mount/cpu.stat" else "accounting mount/cpuacct.usage";
        try fixture.write(usage_file, if (layout == .v2) "usage_usec 1000000\n" else "1000000000\n");
        if (layout == .v2) {
            try fixture.write("unified mount/cpu.max", "200000 100000\n");
            try fixture.write("unified mount/cpuset.cpus.effective", "0-7\n");
            try fixture.write("unified mount/system.slice/agent.service/cpu.stat", "usage_usec 100000\n");
        } else {
            const q = try std.fs.path.join(gpa, &.{ cpu_dir, "cpu.cfs_quota_us" });
            defer gpa.free(q);
            const p = try std.fs.path.join(gpa, &.{ cpu_dir, "cpu.cfs_period_us" });
            defer gpa.free(p);
            try fixture.write(q, "200000\n");
            try fixture.write(p, "100000\n");
            try fixture.write("cpuset mount/cpuset.cpus", "0-7\n");
            try fixture.write("accounting mount/system.slice/agent.service/cpuacct.usage", "100000000\n");
        }
        const acct = try mountLine(&fixture, acct_dir, "cgroup", if (layout == .combined) "cpu,cpuacct" else "cpuacct");
        defer gpa.free(acct);
        const cpu = try mountLine(&fixture, cpu_dir, "cgroup", "cpu");
        defer gpa.free(cpu);
        const cpuset = try mountLine(&fixture, "cpuset mount", "cgroup", "cpuset");
        defer gpa.free(cpuset);
        const mounts = try std.fmt.allocPrint(gpa, "{s}{s}{s}{s}", .{ unified, acct, cpu, cpuset });
        defer gpa.free(mounts);
        try fixture.write("mountinfo", mounts);
        const root = try std.fs.path.join(gpa, &.{ fixture.root(), "empty-root" });
        defer gpa.free(root);
        const mountinfo = try std.fs.path.join(gpa, &.{ fixture.root(), "mountinfo" });
        defer gpa.free(mountinfo);
        const sample = cgroup.readContainerSample(root, mountinfo, 8).?;
        try std.testing.expectEqual(@as(u64, second), sample.usage_ns);
        try expectPercent(2, sample.cores);
        const options: linux.SnapshotOptions = .{ .cgroup_cpu = true, .host_proc = fixture.root() };
        try expectPercent(0.001, linux.sampleCpuUsageForTest(options, root, mountinfo, 8, second));
        try fixture.write(usage_file, if (layout == .v2) "usage_usec 2000000\n" else "2000000000\n");
        try fixture.write(if (layout == .v2) "unified mount/system.slice/agent.service/cpu.stat" else "accounting mount/system.slice/agent.service/cpuacct.usage", if (layout == .v2) "usage_usec 200000\n" else "200000000\n");
        try expectPercent(50, linux.sampleCpuUsageForTest(options, root, mountinfo, 8, 2 * second));
    }
}

test "production v1 quota cpuset and visible core capacity matrix" {
    const Row = struct { quota: ?[]const u8, period: ?[]const u8 = "100000\n", cpuset: ?[]const u8, cores: u32 = 8, expected: f64 };
    const rows = [_]Row{
        .{ .quota = "200000\n", .cpuset = "0-7\n", .expected = 2 },
        .{ .quota = "400000\n", .cpuset = "0-1\n", .expected = 2 },
        .{ .quota = "50000\n", .cpuset = "0-7\n", .expected = 0.5 },
        .{ .quota = "-1\n", .cpuset = "0-3\n", .expected = 4 },
        .{ .quota = "-1\n", .cpuset = null, .expected = 8 },
        .{ .quota = null, .period = null, .cpuset = "0,2-3,7\n", .expected = 4 },
        .{ .quota = null, .period = null, .cpuset = null, .expected = 8 },
        .{ .quota = "200000\n", .cpuset = null, .expected = 2 },
        .{ .quota = "1600000\n", .cpuset = "0-15\n", .cores = 4, .expected = 4 },
    };
    for (rows, 0..) |row, index| {
        errdefer std.debug.print("v1 capacity matrix row {d}\n", .{index});
        var fixture = try CpuFixture.init();
        defer fixture.deinit();
        try fixture.write("cpuacct/cpuacct.usage", "1234567890\n");
        if (row.quota) |data| try fixture.write("cpu/cpu.cfs_quota_us", data);
        if (row.period) |data| try fixture.write("cpu/cpu.cfs_period_us", data);
        if (row.cpuset) |data| try fixture.write("cpuset/cpuset.cpus", data);
        const sample = cgroup.readContainerSample(fixture.root(), null, row.cores).?;
        try std.testing.expectEqual(@as(u64, 1234567890), sample.usage_ns);
        try expectPercent(row.expected, sample.cores);
    }
}

test "production CPU uses sparse cpuset capacity and clamps fractional v1 quota" {
    var fixture = try CpuFixture.init();
    defer fixture.deinit();
    try fixture.v2("usage_usec 1000000\n", "max 100000\n", "0-1,4\n");
    var tracker: cgroup.Tracker = .{};
    try std.testing.expectEqual(null, tracker.update(cgroup.readContainerSample(fixture.root(), null, 8).?, second));
    try fixture.write("cpu.stat", "usage_usec 2500000\n");
    try expectPercent(50, tracker.update(cgroup.readContainerSample(fixture.root(), null, 8).?, 2 * second).?);

    var v1 = try CpuFixture.init();
    defer v1.deinit();
    try v1.write("cpuacct/cpuacct.usage", "1000000000\n");
    try v1.write("cpu/cpu.cfs_quota_us", "50000\n");
    try v1.write("cpu/cpu.cfs_period_us", "100000\n");
    tracker.reset();
    try std.testing.expectEqual(null, tracker.update(cgroup.readContainerSample(v1.root(), null, 8).?, second));
    try v1.write("cpuacct/cpuacct.usage", "1500000000\n");
    try expectPercent(100, tracker.update(cgroup.readContainerSample(v1.root(), null, 8).?, 2 * second).?);
    try v1.write("cpuacct/cpuacct.usage", "2300000000\n");
    try expectPercent(100, tracker.update(cgroup.readContainerSample(v1.root(), null, 8).?, 3 * second).?);
}

test "production reader rejects invalid missing oversized and directory accounting files" {
    const Row = struct { path: []const u8, data: []const u8, v1: bool = false };
    const rows = [_]Row{
        .{ .path = "cpu.stat", .data = "" },
        .{ .path = "cpu.stat", .data = "user_usec 10\nsystem_usec 20\n" },
        .{ .path = "cpu.stat", .data = "usage_usec\n" },
        .{ .path = "cpu.stat", .data = "usage_usec -1\n" },
        .{ .path = "cpu.stat", .data = "usage_usec +1\n" },
        .{ .path = "cpu.stat", .data = "usage_usec nope\n" },
        .{ .path = "cpu.stat", .data = "usage_usec 1 extra\n" },
        .{ .path = "cpu.stat", .data = "usage_usec 1\nusage_usec 2\n" },
        .{ .path = "cpu.stat", .data = "usage_usec 18446744073709551616\n" },
        .{ .path = "cpu.stat", .data = "usage_usec 18446744073709552\n" },
        .{ .path = "cpu.max", .data = "" },
        .{ .path = "cpu.max", .data = "max\n" },
        .{ .path = "cpu.max", .data = "-1 100000\n" },
        .{ .path = "cpu.max", .data = "0 100000\n" },
        .{ .path = "cpu.max", .data = "200000 0\n" },
        .{ .path = "cpu.max", .data = "10000 0\n" },
        .{ .path = "cpu.max", .data = "max 0\n" },
        .{ .path = "cpu.max", .data = "nope 100000\n" },
        .{ .path = "cpu.max", .data = "200000 nope\n" },
        .{ .path = "cpu.max", .data = "200000 100000 extra\n" },
        .{ .path = "cpu.max", .data = "18446744073709551616 100000\n" },
        .{ .path = "cpuset.cpus.effective", .data = "" },
        .{ .path = "cpuset.cpus.effective", .data = "\n" },
        .{ .path = "cpuset.cpus.effective", .data = "0,,1\n" },
        .{ .path = "cpuset.cpus.effective", .data = "8-3\n" },
        .{ .path = "cpuset.cpus.effective", .data = "-1\n" },
        .{ .path = "cpuset.cpus.effective", .data = "+1\n" },
        .{ .path = "cpuset.cpus.effective", .data = "3-1\n" },
        .{ .path = "cpuset.cpus.effective", .data = "0,,2\n" },
        .{ .path = "cpuset.cpus.effective", .data = "0-1-2\n" },
        .{ .path = "cpuset.cpus.effective", .data = "0-4294967295\n" },
        .{ .path = "cpuset.cpus.effective", .data = "4294967296\n" },
        .{ .path = "cpuacct/cpuacct.usage", .data = "-1\n", .v1 = true },
        .{ .path = "cpuacct/cpuacct.usage", .data = "18446744073709551616\n", .v1 = true },
        .{ .path = "cpuacct/cpuacct.usage", .data = "1 2\n", .v1 = true },
        .{ .path = "cpu/cpu.cfs_quota_us", .data = "0\n", .v1 = true },
        .{ .path = "cpu/cpu.cfs_quota_us", .data = "-2\n", .v1 = true },
        .{ .path = "cpu/cpu.cfs_quota_us", .data = "max\n", .v1 = true },
        .{ .path = "cpu/cpu.cfs_period_us", .data = "0\n", .v1 = true },
        .{ .path = "cpu/cpu.cfs_period_us", .data = "bad\n", .v1 = true },
        .{ .path = "cpuset/cpuset.cpus", .data = "bad\n", .v1 = true },
    };
    for (rows, 0..) |row, index| {
        errdefer std.debug.print("invalid cgroup matrix row {d}\n", .{index});
        var fixture = try CpuFixture.init();
        defer fixture.deinit();
        if (row.v1) {
            try fixture.write("cpuacct/cpuacct.usage", "1000000000\n");
            try fixture.write("cpu/cpu.cfs_quota_us", "200000\n");
            try fixture.write("cpu/cpu.cfs_period_us", "100000\n");
        } else try fixture.v2("usage_usec 1000000\n", "200000 100000\n", null);
        try fixture.write(row.path, row.data);
        try std.testing.expectEqual(null, cgroup.readContainerSample(fixture.root(), null, 8));
    }
    for ([_][]const u8{ "cpu.stat", "cpu.max", "cpuset.cpus.effective", "cpuacct/cpuacct.usage", "cpu/cpu.cfs_quota_us", "cpu/cpu.cfs_period_us", "cpuset/cpuset.cpus" }) |path| {
        for ([_]bool{ false, true }) |directory| {
            var fixture = try CpuFixture.init();
            defer fixture.deinit();
            const v1 = std.mem.indexOfScalar(u8, path, '/') != null;
            if (v1) {
                try fixture.write("cpuacct/cpuacct.usage", "1000000000\n");
            } else if (!std.mem.eql(u8, path, "cpu.stat")) try fixture.v2("usage_usec 1000000\n", null, null);
            if (directory) {
                if (v1 and std.mem.eql(u8, path, "cpuacct/cpuacct.usage")) try fixture.tmp.dir.deleteFile(std.testing.io, path);
                try fixture.mkdir(path);
            } else try fixture.write(path, "1" ** (cgroup.max_cgroup_file_bytes + 1));
            try std.testing.expectEqual(null, cgroup.readContainerSample(fixture.root(), null, 8));
        }
    }
    var missing = try CpuFixture.init();
    defer missing.deinit();
    try std.testing.expectEqual(null, cgroup.readContainerSample(missing.root(), null, 8));
    try missing.v2("usage_usec 1\n", null, null);
    try std.testing.expectEqual(null, cgroup.readContainerSample(missing.root(), null, 0));
}

test "Tracker handles first zero reset rollback time capacity and clamp edges" {
    var tracker: cgroup.Tracker = .{};
    try std.testing.expectEqual(null, tracker.update(.{ .usage_ns = second, .cores = 2 }, second));
    try expectPercent(0, tracker.update(.{ .usage_ns = second, .cores = 2 }, 2 * second).?);
    try expectPercent(50, tracker.update(.{ .usage_ns = 2 * second, .cores = 2 }, 3 * second).?);
    try expectPercent(100, tracker.update(.{ .usage_ns = 5 * second, .cores = 2 }, 4 * second).?);
    try std.testing.expectEqual(null, tracker.update(.{ .usage_ns = 0, .cores = 2 }, 5 * second));
    try expectPercent(50, tracker.update(.{ .usage_ns = second, .cores = 2 }, 6 * second).?);
    try std.testing.expectEqual(null, tracker.update(.{ .usage_ns = 2 * second, .cores = 2 }, 6 * second));
    try expectPercent(50, tracker.update(.{ .usage_ns = 3 * second, .cores = 2 }, 7 * second).?);
    try std.testing.expectEqual(null, tracker.update(.{ .usage_ns = 4 * second, .cores = 2 }, 6 * second));
    try expectPercent(50, tracker.update(.{ .usage_ns = 5 * second, .cores = 2 }, 7 * second).?);
    try std.testing.expectEqual(null, tracker.update(.{ .usage_ns = 6 * second, .cores = 4 }, 8 * second));
    try expectPercent(25, tracker.update(.{ .usage_ns = 7 * second, .cores = 4 }, 9 * second).?);
    tracker.reset();
    try std.testing.expectEqual(null, tracker.update(.{ .usage_ns = 8 * second, .cores = 4 }, 10 * second));
    for ([_]f64{ 0, -1, std.math.inf(f64), -std.math.inf(f64), std.math.nan(f64) }) |cores| {
        tracker.reset();
        try std.testing.expectEqual(null, tracker.update(.{ .usage_ns = 0, .cores = 2 }, 0));
        try std.testing.expectEqual(null, tracker.update(.{ .usage_ns = second, .cores = cores }, second));
        try std.testing.expectEqual(null, tracker.update(.{ .usage_ns = 2 * second, .cores = 2 }, 2 * second));
        try expectPercent(50, tracker.update(.{ .usage_ns = 3 * second, .cores = 2 }, 3 * second).?);
    }
    tracker.reset();
    try std.testing.expectEqual(null, tracker.update(.{ .usage_ns = 0, .cores = 1 }, std.math.minInt(i128)));
    try std.testing.expectEqual(null, tracker.update(.{ .usage_ns = 1, .cores = 1 }, std.math.maxInt(i128)));
    tracker.reset();
    try std.testing.expectEqual(null, tracker.update(.{ .usage_ns = std.math.maxInt(u64) - 1, .cores = 1 }, -1));
    try expectPercent(100, tracker.update(.{ .usage_ns = std.math.maxInt(u64), .cores = 1 }, 0).?);
}

test "production cgroup permission denial fails closed and recovers after chmod" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    for ([_][]const u8{ "cpu.stat", "cpu.max", "cpuset.cpus.effective", "cpuacct/cpuacct.usage", "cpu/cpu.cfs_quota_us", "cpu/cpu.cfs_period_us", "cpuset/cpuset.cpus" }) |path| {
        var fixture = try CpuFixture.init();
        defer fixture.deinit();
        if (std.mem.indexOfScalar(u8, path, '/') == null) {
            try fixture.v2("usage_usec 1000000\n", "200000 100000\n", "0-3\n");
        } else {
            try fixture.write("cpuacct/cpuacct.usage", "1000000000\n");
            try fixture.write("cpu/cpu.cfs_quota_us", "200000\n");
            try fixture.write("cpu/cpu.cfs_period_us", "100000\n");
            try fixture.write("cpuset/cpuset.cpus", "0-3\n");
        }
        const file = try fixture.tmp.dir.openFile(io, path, .{});
        defer file.close(io);
        const original = (try file.stat(io)).permissions;
        defer file.setPermissions(io, original) catch {};
        try file.setPermissions(io, .fromMode(0));
        // Root and privileged runners can bypass mode bits. Explicitly skip
        // only when the real open confirms that denial cannot be reproduced.
        if (fixture.tmp.dir.openFile(io, path, .{})) |readable| {
            readable.close(io);
            return error.SkipZigTest;
        } else |err| switch (err) {
            error.AccessDenied, error.PermissionDenied => {},
            else => return err,
        }
        try std.testing.expectEqual(null, cgroup.readContainerSample(fixture.root(), null, 8));
        try file.setPermissions(io, original);
        const recovered = cgroup.readContainerSample(fixture.root(), null, 8).?;
        try std.testing.expectEqual(@as(u64, second), recovered.usage_ns);
        try expectPercent(2, recovered.cores);
    }
}

test "production mountinfo rejects invalid missing oversized and directory files" {
    var fixture = try CpuFixture.init();
    defer fixture.deinit();
    const path = try std.fs.path.join(gpa, &.{ fixture.root(), "mountinfo" });
    defer gpa.free(path);
    try std.testing.expectEqual(null, cgroup.readContainerSample(fixture.root(), path, 8));
    for ([_][]const u8{
        "",
        "malformed\n",
        "1 2 - cgroup2\n",
        "31 20 0:28 / relative rw - cgroup2 cgroup rw\n",
        "31 20 0:28 / /bad\\999 rw - cgroup2 cgroup rw\n",
        "31 20 0:28 / /bad\\0 rw - cgroup2 cgroup rw\n",
        "31 20 0:28 / /missing rw - cgroup2 cgroup\n",
        "x" ** (64 * 1024 + 1),
    }) |data| {
        try fixture.write("mountinfo", data);
        try std.testing.expectEqual(null, cgroup.readContainerSample(fixture.root(), path, 8));
    }
    try fixture.tmp.dir.deleteFile(std.testing.io, "mountinfo");
    try fixture.mkdir("mountinfo");
    try std.testing.expectEqual(null, cgroup.readContainerSample(fixture.root(), path, 8));
}

test "production reader accepts exact file bound and zero usage without child fallback" {
    var fixture = try CpuFixture.init();
    defer fixture.deinit();
    try fixture.write("system.slice/agent.service/cpu.stat", "usage_usec 1000000\n");
    try fixture.write("system.slice/agent.service/cpu.max", "200000 100000\n");
    try std.testing.expectEqual(null, cgroup.readContainerSample(fixture.root(), null, 8));
    const prefix = "usage_usec 0\n";
    try fixture.write("cpu.stat", prefix ++ (" " ** (cgroup.max_cgroup_file_bytes - prefix.len)));
    const sample = cgroup.readContainerSample(fixture.root(), null, 8).?;
    try std.testing.expectEqual(@as(u64, 0), sample.usage_ns);
    try expectPercent(8, sample.cores);
    try fixture.write("cpuacct/cpuacct.usage", "1000000000\n");
    try fixture.write("cpu.stat", "usage_usec nope\n");
    // A broken primary hierarchy must trigger the sampler's proc fallback,
    // rather than silently changing accounting sources to v1 or a child.
    try std.testing.expectEqual(null, cgroup.readContainerSample(fixture.root(), null, 8));
}

test "direct v1 combined root with v1 cpu.stat is not misclassified as v2" {
    var fixture = try CpuFixture.init();
    defer fixture.deinit();
    try fixture.write("cpu.stat", "nr_periods 10\nnr_throttled 1\nthrottled_time 500\n");
    try fixture.write("cpuacct.usage", "1000000000\n");
    try fixture.write("cpu.cfs_quota_us", "200000\n");
    try fixture.write("cpu.cfs_period_us", "100000\n");
    try fixture.write("cpuset.effective_cpus", "0-3\n");
    // Child cgroups named like controllers must never shadow the container root.
    try fixture.write("cpuacct/cpuacct.usage", "123\n");
    try fixture.write("cpu/cpu.cfs_quota_us", "100000\n");
    try fixture.write("cpu/cpu.cfs_period_us", "100000\n");
    try fixture.write("cpuset/cpuset.effective_cpus", "0\n");
    const sample = cgroup.readContainerSample(fixture.root(), null, 8).?;
    try std.testing.expectEqual(@as(u64, second), sample.usage_ns);
    try expectPercent(2, sample.cores);
    // A cpu.stat containing usage_usec must stay fail-closed as v2.
    try fixture.write("cpu.stat", "nr_periods 10\nusage_usec bad\n");
    try std.testing.expectEqual(null, cgroup.readContainerSample(fixture.root(), null, 8));
}

test "v1 cpuset prefers effective_cpus and fails closed when effective is empty" {
    var fixture = try CpuFixture.init();
    defer fixture.deinit();
    try fixture.write("cpuacct/cpuacct.usage", "1000000000\n");
    try fixture.write("cpuset/cpuset.cpus", "0-7\n");
    // Without effective_cpus, fall back to requested cpuset.cpus.
    try expectPercent(8, cgroup.readContainerSample(fixture.root(), null, 16).?.cores);
    // When effective_cpus is present, prefer it over requested cpuset.cpus.
    try fixture.write("cpuset/cpuset.effective_cpus", "0-3\n");
    try expectPercent(4, cgroup.readContainerSample(fixture.root(), null, 16).?.cores);
    // Empty effective_cpus must fail closed instead of falling back to requested.
    try fixture.write("cpuset/cpuset.effective_cpus", "\n");
    try std.testing.expectEqual(null, cgroup.readContainerSample(fixture.root(), null, 16));
}
