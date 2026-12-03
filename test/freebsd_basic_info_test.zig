const std = @import("std");
const freebsd = @import("platform_freebsd");

test "freebsd ifconfig parser fills public NIC IPv4 like hostuno ixl0" {
    const text =
        \\lo0: flags=8049<UP,LOOPBACK,RUNNING,MULTICAST> metric 0 mtu 16384
        \\        inet 127.0.0.1 netmask 0xff000000
        \\        inet6 ::1 prefixlen 128
        \\ixl0: flags=8843<UP,BROADCAST,RUNNING,SIMPLEX,MULTICAST> metric 0 mtu 1500
        \\        inet 203.0.114.10 netmask 0xffffff00 broadcast 203.0.114.255
        \\        inet6 2001:db8::10 prefixlen 64
        \\        inet6 fe80::1%ixl0 prefixlen 64 scopeid 0x1
        \\ixl1: flags=8802<BROADCAST,SIMPLEX,MULTICAST> metric 0 mtu 1500
        \\        inet 198.51.100.20 netmask 0xffffff00 broadcast 198.51.100.255
    ;

    const parsed = freebsd.parseIfconfigLocalIp(text, "", "");
    try std.testing.expectEqualStrings("203.0.114.10", parsed.ipv4);
    try std.testing.expectEqualStrings("2001:db8::10", parsed.ipv6);
}

test "freebsd ifconfig parser skips loopback and honors include list" {
    const text =
        \\lo0: flags=8049<UP,LOOPBACK,RUNNING,MULTICAST> metric 0 mtu 16384
        \\        inet 127.0.0.1 netmask 0xff000000
        \\ixl0: flags=8843<UP,BROADCAST,RUNNING,SIMPLEX,MULTICAST> metric 0 mtu 1500
        \\        inet 203.0.114.10 netmask 0xffffff00 broadcast 203.0.114.255
        \\ixl1: flags=8802<BROADCAST,SIMPLEX,MULTICAST> metric 0 mtu 1500
        \\        inet 198.51.100.20 netmask 0xffffff00 broadcast 198.51.100.255
    ;

    const only_ixl1 = freebsd.parseIfconfigLocalIp(text, "ixl1", "");
    try std.testing.expectEqualStrings("198.51.100.20", only_ixl1.ipv4);

    const empty = freebsd.parseIfconfigLocalIp(text, "", "ixl0,ixl1");
    try std.testing.expectEqualStrings("", empty.ipv4);
}

test "freebsd netstat strips trailing asterisk from down interfaces" {
    try std.testing.expectEqualStrings("ixl1", freebsd.normalizeNetstatIfaceName("ixl1*"));
    try std.testing.expectEqualStrings("ixl0", freebsd.normalizeNetstatIfaceName("ixl0"));
    try std.testing.expectEqualStrings("", freebsd.normalizeNetstatIfaceName(""));

    const text =
        \\Name            Mtu Network       Address              Ipkts Ierrs Idrop     Ibytes    Opkts Oerrs      Obytes  Coll
        \\ixl0         1500 <Link#1>                            100     0     0      1000      200     0       3000     0
        \\ixl1*        1500 <Link#2>                              0     0     0         0        0     0          0     0
        \\lo0         16384 <Link#3>                            10     0     0       100       10     0        100     0
    ;

    const names = try freebsd.parseNetstatInterfaceNames(std.testing.allocator, text, "", "");
    defer {
        for (names) |name| std.testing.allocator.free(name);
        std.testing.allocator.free(names);
    }

    try std.testing.expectEqual(@as(usize, 2), names.len);
    try std.testing.expectEqualStrings("ixl0", names[0]);
    try std.testing.expectEqualStrings("ixl1", names[1]);
}

test "shared BSD netstat parser reads macOS and FreeBSD counters" {
    const macos =
        \\Name Mtu Network Address Ipkts Ierrs Ibytes Opkts Oerrs Obytes Coll
        \\en0* 1500 <Link#4> 00:11:22:33:44:55 100 0 1000 200 0 3000 0
        \\en1 1500 <Link#5> 00:11:22:33:44:56 1 0 100 2 0 200 0
        \\lo0 16384 <Link#1> localhost 1 0 20 1 0 20 0
        \\en0 1500 <Link#4>
    ;
    const freebsd_output =
        \\Name Mtu Network Address Ipkts Ierrs Idrop Ibytes Opkts Oerrs Obytes Coll
        \\ixl0* 1500 <Link#1> 100 0 0 1000 200 0 3000 0
        \\ixl1 1500 <Link#2> 1 0 0 100 2 0 200 0
        \\lo0 16384 <Link#3> 1 0 0 20 1 0 20 0
        \\ixl0 1500 <Link#1>
    ;
    const cases = [_]struct { output: []const u8, included: []const u8, excluded: []const u8 }{
        .{ .output = macos, .included = "en0", .excluded = "en1" },
        .{ .output = freebsd_output, .included = "ixl0", .excluded = "ixl1" },
    };
    for (cases) |case| {
        const totals = freebsd.parseNetstatFiltered(case.output, "", case.excluded);
        try std.testing.expectEqual(@as(u64, 1000), totals.totalDown);
        try std.testing.expectEqual(@as(u64, 3000), totals.totalUp);
        const names = try freebsd.parseNetstatInterfaceNames(std.testing.allocator, case.output, "", case.excluded);
        defer {
            for (names) |name| std.testing.allocator.free(name);
            std.testing.allocator.free(names);
        }
        try std.testing.expectEqual(@as(usize, 1), names.len);
        try std.testing.expectEqualStrings(case.included, names[0]);
    }
}

test "shared BSD ifconfig parser reads macOS addresses after a link-local address" {
    const macos =
        \\en0: flags=8863<UP,BROADCAST,SMART,RUNNING,SIMPLEX,MULTICAST> mtu 1500
        \\    inet6 fe80::1%en0 prefixlen 64 secured scopeid 0x4
        \\    inet 192.0.2.10 netmask 0xffffff00 broadcast 192.0.2.255
        \\    inet6 2001:db8::10 prefixlen 64 autoconf secured
    ;
    const parsed = freebsd.parseIfconfigLocalIp(macos, "en0", "");
    try std.testing.expectEqualStrings("192.0.2.10", parsed.ipv4);
    try std.testing.expectEqualStrings("2001:db8::10", parsed.ipv6);
}

test "FreeBSD monitoring disk list releases configured names on OOM" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkConfiguredMounts, .{});
}

fn checkConfiguredMounts(allocator: std.mem.Allocator) !void {
    const names = try freebsd.monitoringDiskList(allocator, " / ; ; /data ");
    defer {
        for (names) |name| allocator.free(name);
        allocator.free(names);
    }
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "/", "/data" }), names);
}

test "FreeBSD monitoring disk list releases native mount fields" {
    if (@import("builtin").os.tag != .freebsd) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const names = try freebsd.monitoringDiskList(allocator, "");
    defer {
        for (names) |name| allocator.free(name);
        allocator.free(names);
    }
    try std.testing.expect(names.len != 0);
}

test "FreeBSD native process and interface collectors return filtered data" {
    if (@import("builtin").os.tag != .freebsd) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    try std.testing.expect(try freebsd.processCountNative(allocator) > 0);
    const names = try freebsd.interfaceList(allocator, "lo0", "");
    defer {
        for (names) |name| allocator.free(name);
        allocator.free(names);
    }
    try std.testing.expectEqual(@as(usize, 0), names.len);
    const local = try freebsd.localIpFromInterfaces(allocator, "lo0", "");
    defer allocator.free(local.ipv4);
    defer allocator.free(local.ipv6);
    try std.testing.expectEqualStrings("", local.ipv4);
    try std.testing.expectEqualStrings("", local.ipv6);
}

test "FreeBSD snapshot samples memory, uptime, processes and CPU" {
    if (@import("builtin").os.tag != .freebsd) return error.SkipZigTest;

    const first = try freebsd.snapshot(.{});
    try std.testing.expect(first.ram.total > 0);
    try std.testing.expect(first.ram.used <= first.ram.total);
    try std.testing.expect(first.uptime > 0);
    try std.testing.expect(first.process > 0);

    const second = try freebsd.snapshot(.{});
    try std.testing.expect(second.process > 0);
    try std.testing.expect(second.cpu.usage >= 0.001 and second.cpu.usage <= 100);
}

test "FreeBSD connection counts preserve both successful counts" {
    var cache: freebsd.ConnectionCache = .{};
    const counter = socketCounter(12, 5);
    const info = try freebsd.collectConnectionsWith(&cache, std.testing.allocator, counter);
    try std.testing.expectEqual(@as(u64, 12), info.tcp);
    try std.testing.expectEqual(@as(u64, 5), info.udp);
    try std.testing.expectEqual(info, cache.entry.?.value);
}

test "FreeBSD connection counts preserve UDP when TCP fails without caching" {
    var cache: freebsd.ConnectionCache = .{};
    const counter = socketCounter(error.TcpCountFailed, 5);
    const info = try freebsd.collectConnectionsWith(&cache, std.testing.allocator, counter);
    try std.testing.expectEqual(@as(u64, 0), info.tcp);
    try std.testing.expectEqual(@as(u64, 5), info.udp);
    try std.testing.expect(cache.entry == null);
}

test "FreeBSD connection counts preserve TCP when UDP fails without caching" {
    var cache: freebsd.ConnectionCache = .{};
    const counter = socketCounter(12, error.UdpCountFailed);
    const info = try freebsd.collectConnectionsWith(&cache, std.testing.allocator, counter);
    try std.testing.expectEqual(@as(u64, 12), info.tcp);
    try std.testing.expectEqual(@as(u64, 0), info.udp);
    try std.testing.expect(cache.entry == null);
}

test "FreeBSD connection counts return an error when both protocols fail" {
    var cache: freebsd.ConnectionCache = .{};
    const counter = socketCounter(error.TcpCountFailed, error.UdpCountFailed);
    try std.testing.expectError(
        error.TcpCountFailed,
        freebsd.collectConnectionsWith(&cache, std.testing.allocator, counter),
    );
}

fn socketCounter(
    comptime tcp: anyerror!u64,
    comptime udp: anyerror!u64,
) *const fn (std.mem.Allocator, []const u8) anyerror!u64 {
    return struct {
        fn count(_: std.mem.Allocator, protocol: []const u8) anyerror!u64 {
            if (std.mem.eql(u8, protocol, "tcp")) return tcp;
            try std.testing.expectEqualStrings("udp", protocol);
            return udp;
        }
    }.count;
}
