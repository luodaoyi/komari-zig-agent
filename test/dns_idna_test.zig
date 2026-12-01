const std = @import("std");
const dns = @import("dns");
const idna = @import("idna");

const allocator = std.testing.allocator;

test "custom dns server normalization" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "dns.example", "dns.example:53" },
        .{ " \tdns.example:5353\r\n", "dns.example:5353" },
        .{ "192.0.2.1", "192.0.2.1:53" },
        .{ "192.0.2.1:5353", "192.0.2.1:5353" },
        .{ "2001:db8::1", "[2001:db8::1]:53" },
        .{ "[2001:db8::1]:5353", "[2001:db8::1]:5353" },
        .{ " \t\r\n", "" },
    };
    for (cases) |row| {
        const actual = try dns.normalizeDnsServer(allocator, row[0]);
        defer allocator.free(actual);
        try std.testing.expectEqualStrings(row[1], actual);
    }
}

test "literal addresses resolve before DNS and honor expired deadlines" {
    const port = 8443;
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "192.0.2.1", "192.0.2.1" },
        .{ "2001:db8::1", "2001:db8::1" },
        .{ "[2001:db8::1]", "2001:db8::1" },
    };
    for (cases) |row| {
        const expected = try std.Io.net.IpAddress.parse(row[1], port);
        const addresses = try dns.resolveHost(allocator, row[0], port, "");
        defer allocator.free(addresses);
        try std.testing.expectEqual(1, addresses.len);
        try std.testing.expect(expected.eql(&addresses[0]));

        const before_deadline = try dns.resolveHostUntil(allocator, row[0], port, "", std.math.maxInt(i64));
        defer allocator.free(before_deadline);
        try std.testing.expectEqual(1, before_deadline.len);
        try std.testing.expect(expected.eql(&before_deadline[0]));
        try std.testing.expectError(
            error.DeadlineExpired,
            dns.resolveHostUntil(allocator, row[0], port, "", std.math.minInt(i64)),
        );
    }
}

test "IDNA preserves ASCII host labels and encodes Unicode labels" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "panel.example", "panel.example" },
        .{ "PANEL.Example", "PANEL.Example" },
        .{ "bücher.Example", "xn--bcher-kva.Example" },
        .{ "xn--bcher-kva.example", "xn--bcher-kva.example" },
        .{ "", "" },
    };
    for (cases) |row| {
        const actual = try idna.convertHostToAscii(allocator, row[0]);
        defer allocator.free(actual);
        try std.testing.expectEqualStrings(row[1], actual);
    }
    try std.testing.expectError(error.InvalidUtf8, idna.convertHostToAscii(allocator, "\xff.example"));
}

test "IDNA URL conversion preserves components outside the host" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "http://PANEL.example/api?q=1#part", "http://PANEL.example/api?q=1#part" },
        .{ "http://192.0.2.1:8080", "http://192.0.2.1:8080" },
        .{ "https://[2001:db8::1]:8443/api", "https://[2001:db8::1]:8443/api" },
        .{
            "https://user:p%40ss@中文.域名.com:8443/api?q=a%2Fb#part",
            "https://user:p%40ss@xn--fiq228c.xn--eqrt2g.com:8443/api?q=a%2Fb#part",
        },
        .{ "https:///api", "https:///api" },
    };
    for (cases) |row| {
        const actual = try idna.convertUrlToAscii(allocator, row[0]);
        defer allocator.free(actual);
        try std.testing.expectEqualStrings(row[1], actual);
    }
    try std.testing.expectError(
        error.InvalidUtf8,
        idna.convertUrlToAscii(allocator, "https://\xff.example/api"),
    );
}
