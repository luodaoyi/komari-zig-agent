//! ZFS parsing, subprocess boundaries, warning state and shared disk fixtures.
const std = @import("std");
const builtin = @import("builtin");
const compat = @import("compat");
const zfs = @import("zfs");
const options = @import("zfs_test_options");
const allocator = std.testing.allocator;
/// Deterministic pool output shared by Linux and FreeBSD capacity tests.
pub const pool_output = "tank\t100\t40\t60\nrpool\t50\t20\t30\n";
/// Isolated executable and injectable command state, never using a host ZFS installation.
pub const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []const u8,
    bin: []const u8,
    dirs: [1][]const u8,
    output: []const u8 = pool_output,
    failure: ?anyerror = null,
    calls: usize = 0,
    warnings: usize = 0,
    warning_text: [256]u8 = @splat(0),
    warning_len: usize = 0,
    /// Copies the compiled fixture with executable permissions into an isolated directory.
    pub fn init() !Fixture {
        var tmp: std.testing.TmpDir = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try allocator.dupe(u8, buffer[0..len]);
        errdefer allocator.free(root);
        const bin_name = if (builtin.os.tag == .windows) "zpool.exe" else "zpool";
        const bin = try std.fs.path.join(allocator, &.{ root, bin_name });
        errdefer allocator.free(bin);
        try std.Io.Dir.cwd().copyFile(options.fake_zpool_bin, tmp.dir, bin_name, std.testing.io, .{
            .permissions = compat.executable_file_permissions,
            .replace = true,
        });
        return .{ .tmp = tmp, .root = root, .bin = bin, .dirs = .{root} };
    }
    /// Releases paths and removes the isolated executable and recorded files.
    pub fn deinit(self: *Fixture) void {
        self.tmp.cleanup();
        allocator.free(self.bin);
        allocator.free(self.root);
    }
    /// Builds a correctly typed injectable environment for either platform module.
    pub fn env(self: *Fixture, comptime Z: type) Z.ZfsEnv {
        return .{ .ctx = self, .search_dirs = &self.dirs, .run_fn = run, .warn_fn = warning };
    }
    /// Writes behavior and stdout used by the real child executable.
    pub fn behavior(self: *Fixture, value: []const u8) !void {
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "behavior.txt", .data = value });
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "stdout.txt", .data = self.output });
    }
    fn run(ctx: ?*anyopaque, a: std.mem.Allocator, _: []const u8, _: u64, _: usize) anyerror![]u8 {
        const self: *Fixture = @ptrCast(@alignCast(ctx.?));
        self.calls += 1;
        if (self.failure) |err| return err;
        return a.dupe(u8, self.output);
    }
    fn warning(ctx: ?*anyopaque, message: []const u8) void {
        const self: *Fixture = @ptrCast(@alignCast(ctx.?));
        self.warnings += 1;
        self.warning_len = @min(self.warning_text.len, message.len);
        @memcpy(self.warning_text[0..self.warning_len], message[0..self.warning_len]);
    }
};

test "pool normalization preserves case, first occurrence and wildcard dominance" {
    try std.testing.expect(!zfs.isEnabled(" , ; \t\r\n\x0b\x0c"));
    try std.testing.expect(zfs.isEnabled(" ; tank ; "));
    const selected = try zfs.parsePoolSelection(allocator, " tank;Tank,tank ; rpool, ");
    defer selected.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), selected.names.len);
    try std.testing.expectEqualStrings("tank", selected.names[0]);
    try std.testing.expectEqualStrings("Tank", selected.names[1]);
    try std.testing.expectEqualStrings("rpool", selected.names[2]);
    const all = try zfs.parsePoolSelection(allocator, "tank;*;rpool");
    defer all.deinit(allocator);
    try std.testing.expect(all.wildcard);
    try std.testing.expectEqual(@as(usize, 0), all.names.len);
    try std.testing.expectEqualStrings("tank", zfs.poolNameFromDataset("tank/data@snap"));
    try std.testing.expectEqualStrings("tank", zfs.poolNameFromDataset("tank@snap"));
    try std.testing.expect(zfs.pathWithinMount("/tank/data", "/tank/"));
    try std.testing.expect(zfs.pathWithinMount("/boot", "/"));
    try std.testing.expect(!zfs.pathWithinMount("/tank2/data", "/tank"));
    try std.testing.expect(!zfs.pathWithinMount("/tank", ""));
}

test "strict TSV skips malformed rows and retains first valid duplicate" {
    const output = "\nempty\t1\t2\n\t1\t2\t3\nwhite space\t1\t2\t3\n" ++
        "tank\tbad\t4\t6\ntank\t100\t140\t0\r\ntank\t200\t20\t180\n" ++
        "extra\t1\t2\t3\t4\noverflow\t18446744073709551616\t0\t0\n" ++
        "negative\t-1\t0\t0\nplus\t+1\t0\t0\nspace\t 1\t0\t0\n" ++
        "control\x7f\t1\t0\t1\nmissing\t1\t0\t\nmax\t18446744073709551615\t1\t0\n";
    const pools = try zfs.parseZpoolListOutput(allocator, output);
    defer zfs.freePools(allocator, pools);
    try std.testing.expectEqual(@as(usize, 2), pools.len);
    try std.testing.expectEqualStrings("tank", pools[0].name);
    try std.testing.expectEqual(@as(u64, 100), pools[0].usage().used);
    try std.testing.expectEqual(std.math.maxInt(u64), pools[1].size);
}

test "dataset dedup uses mount boundaries, longest paths and last equal-length entry" {
    const Mount = struct { mountpoint: []const u8, fstype: []const u8, device: []const u8 };
    const mounts = [_]Mount{
        .{ .mountpoint = "/", .fstype = "zfs", .device = "tank/root" },
        .{ .mountpoint = "/tank", .fstype = "ZFS", .device = "tank/data" },
        .{ .mountpoint = "/tank/independent", .fstype = "ufs", .device = "/dev/ada0" },
        .{ .mountpoint = "/tank2", .fstype = "zfs", .device = "rpool/data" },
        .{ .mountpoint = "/tie", .fstype = "zfs", .device = "tank/data" },
        .{ .mountpoint = "/tie", .fstype = "ext4", .device = "/dev/sda1" },
    };
    const pools = [_]zfs.PoolStat{.{ .name = "tank", .size = 100, .alloc = 40, .free = 60 }};
    const remaining = try zfs.independentMountpoints(allocator, "/tank/data;/tank/independent/file;/tank2/data;/tie/file", &mounts, &pools);
    defer allocator.free(remaining);
    try std.testing.expectEqualStrings("/tank/independent/file;/tank2/data;/tie/file", remaining);
}

test "warning tracker suppresses repeats, detects suffix changes and clears" {
    var tracker: zfs.WarningTracker = .{};
    try std.testing.expect(tracker.update("missing tank"));
    try std.testing.expect(!tracker.update("missing tank"));
    try std.testing.expect(tracker.update("missing rpool"));
    var message: [300]u8 = @splat('x');
    try std.testing.expect(tracker.update(&message));
    message[299] = 'y';
    try std.testing.expect(tracker.update(&message));
    try std.testing.expect(!tracker.update(null));
    try std.testing.expect(!tracker.active);
    try std.testing.expect(tracker.update(&message));
}

test "disabled queries allocate nothing and never discover or execute tools" {
    const env: zfs.ZfsEnv = .{ .search_dirs = &.{} };
    const result = try zfs.queryPools(std.testing.failing_allocator, " ,; \t", env);
    try std.testing.expect(result == .disabled);
}

test "query partial matches warn and full recovery clears warning state" {
    var f: Fixture = try .init();
    defer f.deinit();
    var state: zfs.WarningTracker = .{};
    var env: zfs.ZfsEnv = f.env(zfs);
    env.warn_state = &state;
    for ([_][]const u8{ "tank,missing", "tank,missing", "tank", "tank,missing" }, 0..) |raw, i| {
        const result = try zfs.queryPools(allocator, raw, env);
        defer zfs.freePools(allocator, result.active.pools);
        try std.testing.expectEqual(@as(u64, 100), result.active.usage.total);
        try std.testing.expectEqual(@as(usize, if (i == 3) 2 else 1), f.warnings);
        try std.testing.expectEqual(i != 2, state.active);
    }
    const fallback = try zfs.queryPools(allocator, "missing", env);
    try std.testing.expect(fallback == .fallback);
    try std.testing.expect(std.mem.indexOf(u8, f.warning_text[0..f.warning_len], "mountpoint fallback") != null);
    f.failure = error.OutOfMemory;
    try std.testing.expectError(error.OutOfMemory, zfs.queryPools(allocator, "tank", env));
    f.failure = null;
    const full = try zfs.queryPools(allocator, "*", f.env(zfs));
    defer zfs.freePools(allocator, full.active.pools);
    try std.testing.expectEqual(@as(u64, 150), full.active.usage.total);
}

test "wildcard sums saturate rather than overflow" {
    var f: Fixture = try .init();
    defer f.deinit();
    f.output = "a\t18446744073709551615\t18446744073709551615\t0\nb\t1\t1\t0\n";
    const result = try zfs.queryPools(allocator, "*", f.env(zfs));
    defer zfs.freePools(allocator, result.active.pools);
    try std.testing.expectEqual(std.math.maxInt(u64), result.active.usage.total);
    try std.testing.expectEqual(std.math.maxInt(u64), result.active.usage.used);
}

test "real command receives only fixed argv even for malicious-styled pool selections" {
    var f: Fixture = try .init();
    defer f.deinit();
    const malicious = "$(touch-pwned)|--help";
    f.output = malicious ++ "\t100\t40\t60\n";
    try f.behavior("ok");
    var env: zfs.ZfsEnv = f.env(zfs);
    env.run_fn = zfs.runZpoolProcess;
    const result = try zfs.queryPools(allocator, malicious, env);
    defer zfs.freePools(allocator, result.active.pools);
    try std.testing.expectEqualStrings(malicious, result.active.pools[0].name);
    const recorded = try f.tmp.dir.readFileAlloc(std.testing.io, "recorded_argv.txt", allocator, .limited(1024));
    defer allocator.free(recorded);
    try std.testing.expectEqualStrings("list\n-Hp\n-o\nname,size,alloc,free\n", recorded);
}

test "real subprocess enforces nonzero, output cap and both timeout paths" {
    var f: Fixture = try .init();
    defer f.deinit();
    const cases = [_]struct { behavior: []const u8, expected: anyerror }{
        .{ .behavior = "nonzero", .expected = error.CommandFailed },
        .{ .behavior = "oversize", .expected = error.StreamTooLong },
        .{ .behavior = "hang", .expected = error.CommandTimedOut },
        .{ .behavior = "close_stdout_hang", .expected = error.CommandTimedOut },
    };
    for (cases) |case| {
        try f.behavior(case.behavior);
        const start = compat.monotonicMilliTimestamp();
        try std.testing.expectError(case.expected, zfs.runZpoolProcess(null, allocator, f.bin, 1000, zfs.max_output_bytes));
        try std.testing.expect(compat.monotonicMilliTimestamp() - start < 5000);
        if (builtin.os.tag != .windows) {
            const pid_text = try f.tmp.dir.readFileAlloc(std.testing.io, "pid.txt", allocator, .limited(32));
            defer allocator.free(pid_text);
            const pid = try std.fmt.parseInt(std.posix.pid_t, pid_text, 10);
            var status: c_int = 0;
            const rc = std.c.waitpid(pid, &status, @intCast(std.posix.W.NOHANG));
            try std.testing.expectEqual(@as(std.posix.pid_t, -1), rc);
            try std.testing.expectEqual(std.posix.E.CHILD, std.posix.errno(rc));
        }
        // Reusing the same executable also catches leaked Windows executable handles.
        try f.behavior("ok");
        const output = try zfs.runZpoolProcess(null, allocator, f.bin, 5000, zfs.max_output_bytes);
        defer allocator.free(output);
        try std.testing.expectEqualStrings(pool_output, output);
    }
}

test "trusted discovery rejects directories and non-executable POSIX files" {
    var f: Fixture = try .init();
    defer f.deinit();
    const found = try zfs.resolveZpoolBinary(allocator, &f.dirs);
    defer allocator.free(found);
    try std.testing.expectEqualStrings(f.bin, found);
    if (builtin.os.tag != .windows) {
        const file = try compat.openFile(f.bin, .{});
        defer file.close(std.testing.io);
        try file.setPermissions(std.testing.io, .fromMode(0o600));
        try std.testing.expectError(error.ZpoolUnavailable, zfs.resolveZpoolBinary(allocator, &f.dirs));
    }
    try f.tmp.dir.deleteFile(std.testing.io, if (builtin.os.tag == .windows) "zpool.exe" else "zpool");
    try f.tmp.dir.createDir(std.testing.io, if (builtin.os.tag == .windows) "zpool.exe" else "zpool", .default_dir);
    try std.testing.expectError(error.ZpoolUnavailable, zfs.resolveZpoolBinary(allocator, &f.dirs));
}

fn allocations(a: std.mem.Allocator, f: *Fixture) !void {
    const selection = try zfs.parsePoolSelection(a, "tank,Tank,tank;rpool");
    defer selection.deinit(a);
    const parsed = try zfs.parseZpoolListOutput(a, pool_output);
    defer zfs.freePools(a, parsed);
    const result = try zfs.queryPools(a, "tank,missing", f.env(zfs));
    defer zfs.freePools(a, result.active.pools);
}
test "selection, parser and query release every allocation on OOM" {
    var f: Fixture = try .init();
    defer f.deinit();
    try std.testing.checkAllAllocationFailures(allocator, allocations, .{&f});
}
