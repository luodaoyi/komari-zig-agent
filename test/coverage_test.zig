const std = @import("std");
const ip = @import("protocol_ip");
const timing = @import("protocol_report_timing");

test "coverage basic info interval defaults and positive overrides" {
    for ([_]i32{ 0, -1, -30 }) |minutes| {
        try std.testing.expectEqual(@as(u64, 5), timing.basicInfoIntervalMinutes(minutes));
    }
    try std.testing.expectEqual(@as(u64, 1), timing.basicInfoIntervalMinutes(1));
    try std.testing.expectEqual(@as(u64, 15), timing.basicInfoIntervalMinutes(15));
}

test "coverage converts valid report intervals and clamps unsafe ones" {
    try std.testing.expectEqual(@as(u64, 1000), timing.reportIntervalMs(std.math.nan(f64)));
    try std.testing.expectEqual(@as(u64, 1000), timing.reportIntervalMs(std.math.inf(f64)));
    try std.testing.expectEqual(@as(u64, 1000), timing.reportIntervalMs(-1));
    try std.testing.expectEqual(@as(u64, 1000), timing.reportIntervalMs(0.5));
    try std.testing.expectEqual(@as(u64, 1000), timing.reportIntervalMs(0x1p64));
    try std.testing.expectEqual(@as(u64, 2500), timing.reportIntervalMs(2.5));
}

test "coverage handles time before the start, inside the interval, and at the deadline" {
    try std.testing.expectEqual(@as(u64, 1000), timing.remainingSleepMs(1000, 1000, 900));
    try std.testing.expectEqual(@as(u64, 900), timing.remainingSleepMs(1000, 1000, 1100));
    try std.testing.expectEqual(@as(u64, 0), timing.remainingSleepMs(1000, 1000, 2000));
}

test "coverage extracts ipv4 from trace and json bodies" {
    try std.testing.expectEqualStrings("203.0.113.8", ip.findIPv4("fl=1\nip=203.0.113.8\n") orelse "");
    try std.testing.expectEqualStrings("198.51.100.9", ip.findIPv4("{\"ip\":\"198.51.100.9\"}") orelse "");
}

test "coverage extracts ipv6 from json and plain bodies" {
    try std.testing.expectEqualStrings("2001:db8::1", ip.findIPv6("{\"ip\":\"2001:db8::1\"}") orelse "");
    try std.testing.expectEqualStrings("2400:3200::1", ip.findIPv6("addr=2400:3200::1\n") orelse "");
}

test "coverage returns null when no address is present" {
    try std.testing.expect(ip.findIPv4("status=ok\nno-address-here\n") == null);
    try std.testing.expect(ip.findIPv6("status=ok\nno-address-here\n") == null);
}

test "coverage external lookup runs in automatic mode unless explicitly overridden" {
    try std.testing.expect(ip.shouldLookupExternalAddress("", "", true));
    try std.testing.expect(ip.shouldLookupExternalAddress("192.0.2.10", "", true));
    try std.testing.expect(ip.shouldLookupExternalAddress("203.0.113.9", "", true));
    try std.testing.expect(!ip.shouldLookupExternalAddress("", "198.51.100.8", true));
    try std.testing.expect(!ip.shouldLookupExternalAddress("", "", false));
}

test "coverage classifies public and non-public IPv4 addresses" {
    try std.testing.expect(ip.isPubliclyRoutableIPv4("1.1.1.1"));
    try std.testing.expect(ip.isPubliclyRoutableIPv4("198.20.0.1"));
    try std.testing.expect(!ip.isPubliclyRoutableIPv4(""));
    try std.testing.expect(!ip.isPubliclyRoutableIPv4("10.91.0.28"));
    try std.testing.expect(!ip.isPubliclyRoutableIPv4("100.64.0.1"));
    try std.testing.expect(!ip.isPubliclyRoutableIPv4("192.168.1.1"));
    try std.testing.expect(!ip.isPubliclyRoutableIPv4("203.0.113.1"));
    try std.testing.expect(!ip.isPubliclyRoutableIPv4("255.255.255.255"));
}
