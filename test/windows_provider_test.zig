const builtin = @import("builtin");
const std = @import("std");

test "windows provider basic info reports windows data" {
    if (builtin.os.tag != .windows) return;
    const provider = @import("platform_provider");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const info = try provider.basicInfo(arena.allocator());
    try std.testing.expect(info.mem_total > 0);
    try std.testing.expect(info.disk_total > 0);
    try std.testing.expect(std.ascii.indexOfIgnoreCase(info.os_name, "windows") != null);
    try std.testing.expect(!std.mem.eql(u8, info.os_name, "Linux"));
    try std.testing.expect(info.gpu_name.len > 0);
    try std.testing.expect(info.virtualization.len > 0);
    try std.testing.expect(info.ipv4.len > 0 or info.ipv6.len > 0);
}

test "windows provider snapshot does not use linux collector" {
    if (builtin.os.tag != .windows) return;
    const provider = @import("platform_provider");

    const snap = try provider.snapshot();
    try std.testing.expect(snap.ram.total > 0);
    try std.testing.expect(snap.disk.total > 0);
    try std.testing.expect(snap.uptime > 0);
    try std.testing.expect(snap.connections.tcp + snap.connections.udp >= 0);
}

test "windows provider exposes filtered interfaces" {
    if (builtin.os.tag != .windows) return;
    const provider = @import("platform_provider");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const nics = try provider.interfaceList(arena.allocator(), "", "");
    try std.testing.expect(nics.len > 0);
}

test "windows connection tables retry growth and keep independent last-good counts" {
    const net = @import("net");
    const allocator = std.testing.allocator;
    var tcp: net.WindowsConnectionTable = .{};
    defer allocator.free(tcp.buffer);
    var udp: net.WindowsConnectionTable = .{};
    defer allocator.free(udp.buffer);

    var tcp_reader: GrowingTableReader = .{ .growths = 4, .rows = 12 };
    var udp_reader: GrowingTableReader = .{ .growths = 1, .rows = 3 };
    try std.testing.expectEqual(12, tcp.count(allocator, &tcp_reader));
    try std.testing.expectEqual(5, tcp_reader.calls);
    try std.testing.expectEqual(3, udp.count(allocator, &udp_reader));
    const udp_buffer = udp.buffer.ptr;

    tcp_reader.failed = true;
    udp_reader.rows = 4;
    try std.testing.expectEqual(12, tcp.count(allocator, &tcp_reader));
    try std.testing.expectEqual(4, udp.count(allocator, &udp_reader));
    try std.testing.expectEqual(udp_buffer, udp.buffer.ptr);
    try std.testing.expectEqual(3, udp_reader.calls);

    tcp_reader = .{ .growths = 5, .rows = 99 };
    try std.testing.expectEqual(12, tcp.count(allocator, &tcp_reader));
    try std.testing.expectEqual(5, tcp_reader.calls);
    try std.testing.expectEqual(99, tcp.count(allocator, &tcp_reader));
}

test "windows connection table shrinks after eight consecutive low-usage reads" {
    const net = @import("net");
    const capacity = 128 * 1024;
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{
        .fail_index = 1,
        .resize_fail_index = 0,
    });
    const allocator = failing.allocator();
    var table: net.WindowsConnectionTable = .{
        .buffer = try allocator.alignedAlloc(u8, .of(u32), capacity),
    };
    defer allocator.free(table.buffer);
    var reader: GrowingTableReader = .{ .growths = 0, .rows = 12 };

    for (0..7) |_| try std.testing.expectEqual(12, table.count(allocator, &reader));
    reader.failed = true;
    try std.testing.expectEqual(12, table.count(allocator, &reader));
    reader.failed = false;
    try std.testing.expectEqual(0, table.low_usage_streak);

    for (0..7) |_| {
        try std.testing.expectEqual(12, table.count(allocator, &reader));
        try std.testing.expectEqual(capacity, table.buffer.len);
    }
    try std.testing.expectEqual(12, table.count(allocator, &reader));
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(capacity, table.buffer.len);
    try std.testing.expectEqual(0, table.low_usage_streak);

    failing.fail_index = std.math.maxInt(usize);
    for (0..7) |_| {
        try std.testing.expectEqual(12, table.count(allocator, &reader));
        try std.testing.expectEqual(capacity, table.buffer.len);
    }
    try std.testing.expectEqual(12, table.count(allocator, &reader));
    try std.testing.expectEqual(64 * 1024, table.buffer.len);
    try std.testing.expectEqual(12, table.last_good);
}

const GrowingTableReader = struct {
    growths: usize,
    rows: u32,
    calls: usize = 0,
    failed: bool = false,

    pub fn read(self: *GrowingTableReader, buffer: []u8, size: *u32) u32 {
        self.calls += 1;
        std.debug.assert(size.* == buffer.len);
        if (self.failed) return 5; // ERROR_ACCESS_DENIED
        if (self.growths != 0) {
            self.growths -= 1;
            size.* += 128;
            return 122; // ERROR_INSUFFICIENT_BUFFER
        }
        std.mem.writeInt(u32, buffer[0..4], self.rows, .little);
        size.* = 4;
        return 0;
    }
};
