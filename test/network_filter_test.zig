const std = @import("std");
const linux = @import("platform_linux");
const compat = @import("compat");
const nc = compat.net_counter;
const freebsd = linux.NetworkParsersForTest.bsd;
const darwin = linux.NetworkParsersForTest.darwin;
const builtin = @import("builtin");
const gpa = std.testing.allocator;

fn nic(name: []const u8, rx: u64, tx: u64) nc.NicSample {
    return .{ .name = name, .counters = .{ .rx = rx, .tx = tx } };
}

fn tick(tracker: *nc.SpeedTracker, samples: []const nc.NicSample, time: i64) !nc.RateTotals {
    return tracker.update(gpa, samples, time, time, "");
}

test "per NIC rates isolate resets by interface and direction" {
    var tracker: nc.SpeedTracker = .{};
    defer tracker.deinit(gpa);
    _ = try tick(&tracker, &.{ nic("A", 20, 100), nic("B", 0, 10) }, 0);
    const result = try tick(&tracker, &.{ nic("A", 27, 0), nic("B", 0, 15) }, 1000);
    try std.testing.expectEqual(@as(u64, 5), result.up);
    try std.testing.expectEqual(@as(u64, 7), result.down);
}

test "short rebound suppresses old traffic and resumes at the new baseline" {
    var tracker: nc.SpeedTracker = .{};
    defer tracker.deinit(gpa);
    const values = [_]u64{ 1000, 0, 1010, 1020 };
    const expected = [_]u64{ 0, 0, 0, 10 };
    for (values, expected, 0..) |value, rate, i| {
        const result = try tick(&tracker, &.{nic("A", value, value)}, @intCast(i * 1000));
        try std.testing.expectEqual(rate, result.up);
        try std.testing.expectEqual(rate, result.down);
    }
}

test "rebound window consumes only increasing samples and expires after thirty" {
    var tracker: nc.SpeedTracker = .{};
    defer tracker.deinit(gpa);
    _ = try tick(&tracker, &.{nic("A", 1000, 1000)}, 0);
    _ = try tick(&tracker, &.{nic("A", 0, 0)}, 1000);
    for (1..31) |value| {
        const time: i64 = @intCast(value * 2000);
        const result = try tick(&tracker, &.{nic("A", value, value)}, time);
        try std.testing.expectEqual(@as(u64, 1), result.up);
        // Duplicate rows must not consume another active sample in this tick.
        const stationary = try tick(&tracker, &.{ nic("A", value, value), nic("A", value, value) }, time + 1000);
        try std.testing.expectEqual(@as(u64, 0), stationary.up);
        if (value < 30) try std.testing.expect(tracker.entries.get("A").?.track.tx.high_water != null);
    }
    const result = try tick(&tracker, &.{nic("A", 1001, 1001)}, 62000);
    try std.testing.expectEqual(@as(u64, 971), result.up);
}

test "duplicate NIC rows coalesce before advancing the rebound state" {
    var tracker: nc.SpeedTracker = .{};
    defer tracker.deinit(gpa);
    _ = try tick(&tracker, &.{nic("A", 100, 100)}, 0);
    const result = try tick(&tracker, &.{ nic("A", 0, 0), nic("A", 110, 110) }, 1000);
    try std.testing.expectEqual(@as(u64, 10), result.up);
    try std.testing.expectEqual(@as(u64, 110), result.total_up);
    try std.testing.expect(tracker.entries.get("A").?.track.tx.high_water == null);
}

test "filtered and unplugged NICs are pruned and reappear with fresh baselines" {
    var tracker: nc.SpeedTracker = .{};
    defer tracker.deinit(gpa);
    _ = try tick(&tracker, &.{ nic("A", 100, 100), nic("B", 100, 100) }, 0);
    const filtered = try tick(&tracker, &.{nic("B", 110, 110)}, 1000);
    try std.testing.expectEqual(@as(u64, 10), filtered.up);
    try std.testing.expectEqual(@as(usize, 1), tracker.count());
    const included = try tick(&tracker, &.{ nic("A", 1000, 1000), nic("B", 120, 120) }, 2000);
    try std.testing.expectEqual(@as(u64, 10), included.up);
    _ = try tick(&tracker, &.{}, 3000);
    try std.testing.expectEqual(@as(usize, 0), tracker.count());
    const plugged = try tick(&tracker, &.{nic("A", 2000, 2000)}, 4000);
    try std.testing.expectEqual(@as(u64, 0), plugged.up);
    const changed_root = try tracker.update(gpa, &.{nic("A", 3000, 3000)}, 5000, 5000, "/host/proc");
    try std.testing.expectEqual(@as(u64, 0), changed_root.up);
}

test "sleep wake jump suppresses only rates and wall rollback remains valid" {
    var tracker: nc.SpeedTracker = .{};
    defer tracker.deinit(gpa);
    _ = try tracker.update(gpa, &.{nic("A", 100, 100)}, 0, 0, "");
    const wake = try tracker.update(gpa, &.{nic("A", 110, 110)}, 1000, 17000, "");
    try std.testing.expectEqual(@as(u64, 0), wake.up);
    try std.testing.expectEqual(@as(u64, 110), wake.total_up);
    const next = try tracker.update(gpa, &.{nic("A", 120, 120)}, 2000, 18000, "");
    try std.testing.expectEqual(@as(u64, 10), next.up);
    const rollback = try tracker.update(gpa, &.{nic("A", 130, 130)}, 3000, -1000, "");
    try std.testing.expectEqual(@as(u64, 10), rollback.up);
    try std.testing.expect(!nc.isSleepWakeJump(0, 1000, 0, 16000));
    try std.testing.expect(nc.isSleepWakeJump(0, 1000, 0, 16001));
    try std.testing.expect(nc.isSleepWakeJump(std.math.minInt(i64), std.math.minInt(i64) + 1, std.math.minInt(i64), std.math.maxInt(i64)));
}

test "invalid monotonic intervals advance baselines and retain rebound protection" {
    var tracker: nc.SpeedTracker = .{};
    defer tracker.deinit(gpa);
    _ = try tick(&tracker, &.{nic("A", 1000, 1000)}, 1000);
    const zero = try tick(&tracker, &.{nic("A", 0, 0)}, 1000);
    try std.testing.expectEqual(@as(u64, 0), zero.up);
    const negative = try tick(&tracker, &.{nic("A", 1, 1)}, 0);
    try std.testing.expectEqual(@as(u64, 0), negative.up);
    const rebound = try tick(&tracker, &.{nic("A", 1010, 1010)}, 1000);
    try std.testing.expectEqual(@as(u64, 0), rebound.up);
    const next = try tick(&tracker, &.{nic("A", 1020, 1020)}, 2000);
    try std.testing.expectEqual(@as(u64, 10), next.up);
}

test "widened rate math saturates instead of overflowing" {
    const max = std.math.maxInt(u64);
    try std.testing.expectEqual(max, nc.ratePerSecondWidened(max, 1000));
    try std.testing.expectEqual(max, nc.ratePerSecondWidened(max, 1));
    try std.testing.expectEqual(max / 2, nc.ratePerSecondWidened(max, 2000));
    try std.testing.expectEqual(@as(u64, 0), nc.ratePerSecondWidened(max, 0));
    try std.testing.expectEqual(max, nc.ratePerSecondWidened(std.math.maxInt(u128), max));
    var tracker: nc.SpeedTracker = .{};
    defer tracker.deinit(gpa);
    _ = try tick(&tracker, &.{ nic("A", 0, 0), nic("B", 0, 0) }, 0);
    const result = try tick(&tracker, &.{ nic("A", max, max), nic("B", max, max) }, 2000);
    try std.testing.expectEqual(max, result.up);
}

fn checkEphemeralNics(allocator: std.mem.Allocator) !void {
    var tracker: nc.SpeedTracker = .{};
    defer tracker.deinit(allocator);
    var names: [600][16]u8 = undefined;
    var samples: [600]nc.NicSample = undefined;
    for (&samples, 0..) |*sample, i| sample.* = nic(try std.fmt.bufPrint(&names[i], "eth{d}", .{i}), 100, 100);
    _ = try tracker.update(allocator, &samples, 0, 0, "");
    try std.testing.expectEqual(@as(usize, 256), tracker.count());
    // Insertion into a full map evicts a previous-generation NIC.
    _ = try tracker.update(allocator, &.{nic("new", 10, 10)}, 1000, 1000, "");
    try std.testing.expectEqual(@as(usize, 1), tracker.count());
    try std.testing.expect(tracker.entries.contains("new"));
    _ = try tracker.update(allocator, &.{nic("new", 20, 20)}, 2000, 2000, "/new/proc");
    try std.testing.expectEqual(@as(usize, 1), tracker.count());
}

test "six hundred ephemeral NICs remain bounded and leak free under allocation failures" {
    try checkEphemeralNics(gpa);
    try std.testing.checkAllAllocationFailures(gpa, checkEphemeralNics, .{});
}

test "host proc replacement retains the old root and baseline on OOM" {
    var failing = std.testing.FailingAllocator.init(gpa, .{});
    const allocator = failing.allocator();
    var tracker: nc.SpeedTracker = .{};
    defer tracker.deinit(allocator);
    _ = try tracker.update(allocator, &.{nic("A", 100, 100)}, 0, 0, "/old");
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, tracker.update(allocator, &.{nic("A", 200, 200)}, 1000, 1000, "/new"));
    try std.testing.expectEqualStrings("/old", tracker.host_proc.?);
    try std.testing.expectEqual(@as(u64, 100), tracker.entries.get("A").?.track.tx.previous);
    try std.testing.expectEqual(@as(?i64, 0), tracker.prev_mono_ms);
}

fn checkLinuxSamples(allocator: std.mem.Allocator) !void {
    const samples = try linux.parseProcNetDevSamples(allocator, "eth0: 100 0 0 0 0 0 0 0 200\nlo: 999 0 0 0 0 0 0 0 999\neth1: broken\n", "eth*", "eth0");
    defer allocator.free(samples);
    try std.testing.expectEqual(@as(usize, 1), samples.len);
    var tracker: nc.SpeedTracker = .{};
    defer tracker.deinit(allocator);
    _ = try tracker.update(allocator, samples, 0, 0, "");
    const next = try linux.parseProcNetDevSamples(allocator, "eth0: 107 0 0 0 0 0 0 0 205\n", "", "");
    defer allocator.free(next);
    const result = try tracker.update(allocator, next, 1000, 1000, "");
    try std.testing.expectEqual(@as(u64, 5), result.up);
    try std.testing.expectEqual(@as(u64, 7), result.down);
    const filtered = try linux.parseProcNetDevSamples(allocator, "eth0: 108 0 0 0 0 0 0 0 206\n", "", "eth0");
    defer allocator.free(filtered);
    _ = try tracker.update(allocator, filtered, 2000, 2000, "");
    const reinclude = try tracker.update(allocator, next, 3000, 3000, "");
    try std.testing.expectEqual(@as(u64, 0), reinclude.up);
}

const bsd_rows =
    "Name Mtu Network Address Ipkts Ierrs Idrop Ibytes Opkts Oerrs Obytes Coll\n" ++
    "em0* 1500 10.0.0.0 10.0.0.1 1 - - 7 1 - 8 -\n" ++
    "em0 1500 <Link#1> 00:01:02:03:04:05 1 0 0 70 1 0 80 0\n" ++
    "em0 1500 10.0.0.0 10.0.0.2 1 - - 9 1 - 10 -\n" ++
    "utun0 1500 <Link#2> 1 0 0 90 1 0 100 0\n" ++
    "lo0 1500 <Link#3> 1 0 0 999 1 0 999 0\n";

fn checkBsdSamples(allocator: std.mem.Allocator) !void {
    const samples = try freebsd.parseNetstatNicSamples(allocator, bsd_rows, "em0,utun0", "em0");
    defer freebsd.freeNicSamples(allocator, samples);
    try std.testing.expectEqual(@as(usize, 2), samples.len);
    try std.testing.expectEqualStrings("em0", samples[0].name);
    try std.testing.expectEqual(nc.ByteCounters{ .rx = 70, .tx = 80 }, samples[0].counters);
    try std.testing.expectEqual(nc.ByteCounters{ .rx = 90, .tx = 100 }, samples[1].counters);
    var tracker: nc.SpeedTracker = .{};
    defer tracker.deinit(allocator);
    _ = try tracker.update(allocator, samples, 0, 0, "");
    const next = try darwin.parseNetstatNicSamples(allocator, "Name Mtu Network Address Ipkts Ierrs Idrop Ibytes Opkts Oerrs Obytes Coll\n" ++
        "em0* 1500 <Link#1> 00:01 1 0 0 77 1 0 85 0\n", "", "");
    defer darwin.freeNicSamples(allocator, next);
    const result = try tracker.update(allocator, next, 1000, 1000, "");
    try std.testing.expectEqual(@as(u64, 5), result.up);
    try std.testing.expectEqual(@as(u64, 7), result.down);
}

fn routeMessage(rx: u64, tx: u64) [171]u8 {
    var bytes = [_]u8{0} ** 171;
    const endian = builtin.cpu.arch.endian();
    std.mem.writeInt(u16, bytes[0..2], bytes.len, endian);
    bytes[2] = 5;
    bytes[3] = 0x12;
    std.mem.writeInt(i32, bytes[4..8], 0x10, endian);
    std.mem.writeInt(u64, bytes[96..104], rx, endian);
    std.mem.writeInt(u64, bytes[104..112], tx, endian);
    bytes[160] = 11;
    bytes[161] = 18;
    bytes[165] = 3;
    @memcpy(bytes[168..171], "en0");
    return bytes;
}

fn checkDarwinSamples(allocator: std.mem.Allocator) !void {
    const initial = routeMessage(100, 200);
    const samples = try darwin.parseInterfaceMessageSamples(allocator, &initial, .{});
    defer darwin.freeNicSamples(allocator, samples);
    try std.testing.expectEqual(@as(usize, 1), samples.len);
    try std.testing.expectEqualStrings("en0", samples[0].name);
    var tracker: nc.SpeedTracker = .{};
    defer tracker.deinit(allocator);
    _ = try tracker.update(allocator, samples, 0, 0, "");
    const changed = routeMessage(107, 205);
    const next = try darwin.parseInterfaceMessageSamples(allocator, &changed, .{});
    defer darwin.freeNicSamples(allocator, next);
    const result = try tracker.update(allocator, next, 1000, 1000, "");
    try std.testing.expectEqual(@as(u64, 5), result.up);
    try std.testing.expectEqual(@as(u64, 7), result.down);
}

test "Linux BSD and Darwin parser samples drive the production speed tracker without leaks" {
    try checkLinuxSamples(gpa);
    try checkBsdSamples(gpa);
    try checkDarwinSamples(gpa);
    try std.testing.checkAllAllocationFailures(gpa, checkLinuxSamples, .{});
    try std.testing.checkAllAllocationFailures(gpa, checkBsdSamples, .{});
    try std.testing.checkAllAllocationFailures(gpa, checkDarwinSamples, .{});
    try std.testing.expectError(error.InvalidRouteMessage, darwin.parseInterfaceMessageSamples(gpa, &.{0}, .{}));
}

fn checkWindowsSamples(allocator: std.mem.Allocator) !void {
    const windows = linux.NetworkParsersForTest.windows;
    var row = std.mem.zeroes(windows.NetworkRow);
    row.InterfaceLuid = 1;
    row.OperStatus = 1;
    row.Alias[0] = 'E';
    row.InOctets = 100;
    row.OutOctets = 200;
    var alias = row;
    alias.Alias[0] = 'X';
    var duplicate_name = row;
    duplicate_name.InterfaceLuid = 2;
    duplicate_name.OutOctets = 999;
    var down = row;
    down.InterfaceLuid = 3;
    down.OperStatus = 2;
    const samples = try windows.parseWindowsNicSamples(allocator, &.{ row, alias, duplicate_name, down }, "E*", "");
    defer windows.freeNicSamples(allocator, samples);
    try std.testing.expectEqual(@as(usize, 1), samples.len);
    try std.testing.expectEqual(nc.ByteCounters{ .rx = 100, .tx = 200 }, samples[0].counters);
    const excluded_first = try windows.parseWindowsNicSamples(allocator, &.{ row, alias }, "X*", "");
    defer windows.freeNicSamples(allocator, excluded_first);
    try std.testing.expectEqual(@as(usize, 0), excluded_first.len);
    var tracker: nc.SpeedTracker = .{};
    defer tracker.deinit(allocator);
    _ = try tracker.update(allocator, samples, 0, 0, "");
    row.InOctets = 107;
    row.OutOctets = 205;
    const next = try windows.parseWindowsNicSamples(allocator, &.{row}, "", "");
    defer windows.freeNicSamples(allocator, next);
    const result = try tracker.update(allocator, next, 1000, 1000, "");
    try std.testing.expectEqual(@as(u64, 5), result.up);
    try std.testing.expectEqual(@as(u64, 7), result.down);
}

test "Windows LUID rows drive the speed tracker and free all allocations" {
    try checkWindowsSamples(gpa);
    try std.testing.checkAllAllocationFailures(gpa, checkWindowsSamples, .{});
}

test "Linux missing proc net dev errors without replacing the baseline" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "net", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "net/dev", .data = "eth0: 1000 0 0 0 0 0 0 0 1000\n" });
    var path: [4096]u8 = undefined;
    const length = try tmp.dir.realPath(io, &path);
    const tracker = linux.networkTrackerForTest;
    tracker.deinit(std.heap.page_allocator);
    defer tracker.deinit(std.heap.page_allocator);
    _ = try linux.networkInfo(.{ .host_proc = path[0..length] });
    const previous_time = tracker.prev_mono_ms;
    try tmp.dir.deleteFile(io, "net/dev");
    try std.testing.expectError(error.ProcNetDevUnavailable, linux.networkInfo(.{ .host_proc = path[0..length] }));
    try std.testing.expectEqual(@as(u64, 1000), tracker.entries.get("eth0").?.track.tx.previous);
    try std.testing.expectEqual(previous_time, tracker.prev_mono_ms);
    try tmp.dir.writeFile(io, .{ .sub_path = "net/dev", .data = "eth0: 1010 0 0 0 0 0 0 0 1010\n" });
    _ = try linux.networkInfo(.{ .host_proc = path[0..length] });
    try std.testing.expectEqual(@as(u64, 1010), tracker.entries.get("eth0").?.track.tx.previous);
    try std.testing.expect(tracker.entries.get("eth0").?.track.tx.high_water == null);
}

test "network interface filter matches go defaults" {
    try std.testing.expect(!linux.shouldIncludeNetworkInterface("lo", "", ""));
    try std.testing.expect(!linux.shouldIncludeNetworkInterface("docker0", "", ""));
    try std.testing.expect(!linux.shouldIncludeNetworkInterface("vethabc", "", ""));
    try std.testing.expect(linux.shouldIncludeNetworkInterface("eth0", "", ""));
    try std.testing.expect(linux.shouldIncludeNetworkInterface("eth0", "eth0,wlan0", ""));
    try std.testing.expect(linux.shouldIncludeNetworkInterface("eth0", "eth*", ""));
    try std.testing.expect(!linux.shouldIncludeNetworkInterface("eth1", "eth0,wlan0", ""));
    try std.testing.expect(!linux.shouldIncludeNetworkInterface("eth0", "", "eth0"));
    try std.testing.expect(!linux.shouldIncludeNetworkInterface("ens18", "", "ens*"));
}

test "glob matcher supports simple star patterns" {
    try std.testing.expect(linux.globMatch("*", "eth0"));
    try std.testing.expect(linux.globMatch("eth*", "eth0"));
    try std.testing.expect(linux.globMatch("*0", "eth0"));
    try std.testing.expect(!linux.globMatch("enp*", "eth0"));
}

test "proc net dev parser sums included interfaces" {
    const text =
        \\Inter-|   Receive                                                |  Transmit
        \\ face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets errs drop fifo colls carrier compressed
        \\    lo:     100       0    0    0    0     0          0         0      200       0    0    0    0     0       0          0
        \\  eth0:    1000       0    0    0    0     0          0         0     3000       0    0    0    0     0       0          0
        \\docker0:   500       0    0    0    0     0          0         0      600       0    0    0    0     0       0          0
    ;

    const totals = linux.parseProcNetDev(text, "", "");
    try std.testing.expectEqual(@as(u64, 3000), totals.totalUp);
    try std.testing.expectEqual(@as(u64, 1000), totals.totalDown);

    const included = linux.parseProcNetDev(text, "eth0", "");
    try std.testing.expectEqual(@as(u64, 3000), included.totalUp);
    try std.testing.expectEqual(@as(u64, 1000), included.totalDown);

    const excluded = linux.parseProcNetDev(text, "", "eth0");
    try std.testing.expectEqual(@as(u64, 0), excluded.totalUp);
    try std.testing.expectEqual(@as(u64, 0), excluded.totalDown);
}

test "ip addr parser handles aliased interface names and global addresses" {
    const text =
        \\2: eth0@if42    inet 198.51.100.10/24 brd 198.51.100.255 scope global eth0
        \\2: eth0@if42    inet6 2001:db8::10/64 scope global dynamic noprefixroute
        \\2: eth0@if42    inet6 fe80::1/64 scope link
    ;

    const parsed = linux.parseIpAddrOutput(text, "", "");
    try std.testing.expectEqualStrings("198.51.100.10", parsed.ipv4);
    try std.testing.expectEqualStrings("2001:db8::10", parsed.ipv6);
}

test "ip route parser extracts source address from allowed interface" {
    const ipv4 = linux.parseIpRouteGetSource(
        "1.1.1.1 via 198.51.100.1 dev eth0 src 198.51.100.10 uid 0",
        "",
        "",
        .ipv4,
    ) orelse "";
    try std.testing.expectEqualStrings("198.51.100.10", ipv4);

    const ipv6 = linux.parseIpRouteGetSource(
        "2001:4860:4860::8888 from :: via 2001:db8::1 dev eth0 src 2001:db8::10 metric 100 pref medium",
        "",
        "",
        .ipv6,
    ) orelse "";
    try std.testing.expectEqualStrings("2001:db8::10", ipv6);

    try std.testing.expect(
        linux.parseIpRouteGetSource(
            "2001:4860:4860::8888 from :: via 2001:db8::1 dev lo src fe80::1 metric 100 pref medium",
            "",
            "",
            .ipv6,
        ) == null,
    );
}

test "ip route parser extracts IPv6 source from multiline route output" {
    const ipv6 = linux.parseIpRouteGetSource(
        \\2001:4860:4860::8888 from :: via fe80::1 dev ens3 proto ra metric 100 pref medium
        \\    cache from :: src 2001:db8::10 metric 100 pref medium
    ,
        "",
        "",
        .ipv6,
    ) orelse "";
    try std.testing.expectEqualStrings("2001:db8::10", ipv6);
}

test "ip route parser extracts IPv6 source from RA route output" {
    const ipv6 = linux.parseIpRouteGetSource(
        "2001:4860:4860::8888 from :: via fe80::1 dev ens3 proto ra src 2001:db8::20 metric 1024 pref medium",
        "",
        "",
        .ipv6,
    ) orelse "";
    try std.testing.expectEqualStrings("2001:db8::20", ipv6);
}

test "ipv6 probe route accepts allowed interface without explicit source" {
    try std.testing.expect(linux.canProbeRoute(
        "2001:4860:4860::8888 from :: via fe80::1 dev ens3 proto ra metric 100 pref medium",
        "",
        "",
        .ipv6,
    ));

    try std.testing.expect(!linux.canProbeRoute(
        "2001:4860:4860::8888 from :: via fe80::1 dev vmbr0 proto ra metric 100 pref medium",
        "",
        "",
        .ipv6,
    ));
}
