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
    try std.testing.expect(info.cpu.physical_cores > 0);
    try std.testing.expect(std.ascii.indexOfIgnoreCase(info.os_name, "windows") != null);
    try std.testing.expect(!std.mem.eql(u8, info.os_name, "Linux"));
    try std.testing.expect(info.gpu_name.len > 0);
    try std.testing.expect(info.virtualization.len > 0);
    try std.testing.expect(info.ipv4.len > 0 or info.ipv6.len > 0);
}

test "windows provider snapshot does not use linux collector" {
    if (builtin.os.tag != .windows) return;
    const provider = @import("platform_provider");

    const io = std.testing.io;
    const loopback: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var tcp = try loopback.listen(io, .{});
    defer tcp.deinit(io);
    const udp = try loopback.bind(io, .{ .mode = .dgram, .protocol = .udp });
    defer udp.close(io);

    const snap = try provider.snapshot();
    try std.testing.expect(snap.ram.total > 0);
    try std.testing.expect(snap.disk.total > 0);
    try std.testing.expect(snap.uptime > 0);
    try std.testing.expect(snap.connections.tcp > 0);
    try std.testing.expect(snap.connections.udp > 0);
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

test "windows connection table uses row bytes and headroom for shrink capacity" {
    const net = @import("net");
    const allocator = std.testing.allocator;
    const capacity = 512 * 1024;
    var table: net.WindowsConnectionTable = .{ .last_good = 12 };
    var reader: GrowingTableReader = .{ .growths = 0, .rows = 3000 };
    try std.testing.expectEqual(12, table.count(allocator, &reader));

    table.buffer = try allocator.alignedAlloc(u8, .of(u32), capacity);
    defer allocator.free(table.buffer);

    for (0..7) |_| try std.testing.expectEqual(3000, table.count(allocator, &reader));
    reader.rows = std.math.maxInt(u32);
    try std.testing.expectEqual(reader.rows, table.count(allocator, &reader));
    try std.testing.expectEqual(capacity, table.buffer.len);
    try std.testing.expectEqual(0, table.low_usage_streak);

    reader.rows = 3000;
    for (0..7) |_| {
        try std.testing.expectEqual(3000, table.count(allocator, &reader));
        try std.testing.expectEqual(capacity, table.buffer.len);
    }
    try std.testing.expectEqual(3000, table.count(allocator, &reader));
    try std.testing.expectEqual(4 + 3000 * 24 + 1024, table.buffer.len);
    try std.testing.expectEqual(3000, table.last_good);
}

const GrowingTableReader = struct {
    row_size: usize = 24,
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
        if (buffer.len >= @sizeOf(u32)) std.mem.writeInt(u32, buffer[0..4], self.rows, .little);
        // Leave size unchanged on success, as Win32 is allowed to do.
        return 0;
    }
};

fn windowsTesting() ?type {
    if (builtin.os.tag != .windows) return null;
    return @import("platform_windows").windows_testing;
}

test "windows collector builds NVIDIA SMI paths from absolute local directories" {
    const win = (comptime windowsTesting()) orelse return error.SkipZigTest;
    const allocator = std.testing.allocator;

    const system_path = (try win.nvidiaSmiPath(allocator, .SystemRoot, "D:\\Windows\\")) orelse
        return error.TestUnexpectedResult;
    defer allocator.free(system_path);
    try std.testing.expectEqualStrings("D:\\Windows\\System32\\nvidia-smi.exe", system_path);

    const program_path = (try win.nvidiaSmiPath(allocator, .ProgramFiles, "C:\\Program Files")) orelse
        return error.TestUnexpectedResult;
    defer allocator.free(program_path);
    try std.testing.expectEqualStrings(
        "C:\\Program Files\\NVIDIA Corporation\\NVSMI\\nvidia-smi.exe",
        program_path,
    );

    for ([_][]const u8{ "", "Windows", "C:Windows", "\\Windows", "\\\\server\\share" }) |path| {
        try std.testing.expectEqual(null, try win.nvidiaSmiPath(allocator, .SystemRoot, path));
    }
}

test "windows collector memory derives RAM and swap from the same status" {
    const win = (comptime windowsTesting()) orelse return error.SkipZigTest;
    var status = std.mem.zeroes(win.MemoryStatus);
    status.ullTotalPhys = 100;
    status.ullAvailPhys = 75;
    status.ullTotalPageFile = 300;
    status.ullAvailPageFile = 225;

    const memory = win.memAndSwapFromStatus(status);
    try std.testing.expectEqual(100, memory.ram.total);
    try std.testing.expectEqual(25, memory.ram.used);
    try std.testing.expectEqual(200, memory.swap.total);
    try std.testing.expectEqual(50, memory.swap.used);

    status.ullTotalPageFile = 90;
    status.ullAvailPageFile = 70;
    const no_swap = win.memAndSwapFromStatus(status);
    try std.testing.expectEqual(0, no_swap.swap.total);
    try std.testing.expectEqual(0, no_swap.swap.used);

    const live = try win.memAndSwapInfo();
    try std.testing.expect(live.ram.total > 0);
    try std.testing.expect(live.ram.used <= live.ram.total);
    try std.testing.expect(live.swap.used <= live.swap.total);
}

test "windows collector classifies virtualization from BIOS strings" {
    const win = (comptime windowsTesting()) orelse return error.SkipZigTest;
    const cases = [_]struct { manufacturer: []const u8, model: []const u8, expected: []const u8 }{
        .{ .manufacturer = "VMWARE, Inc.", .model = "", .expected = "vmware" },
        .{ .manufacturer = "Microsoft Corporation", .model = "Virtual Machine", .expected = "microsoft" },
        .{ .manufacturer = "Microsoft Corporation", .model = "Surface", .expected = "none" },
        .{ .manufacturer = "", .model = "VirtualBox", .expected = "oracle" },
        .{ .manufacturer = "QEMU", .model = "", .expected = "qemu" },
        .{ .manufacturer = "", .model = "KVM", .expected = "kvm" },
        .{ .manufacturer = "", .model = "HVM domU", .expected = "xen" },
        .{ .manufacturer = "Parallels", .model = "", .expected = "parallels" },
        .{ .manufacturer = "", .model = "Generic Virtual PC", .expected = "virtualized" },
        .{ .manufacturer = "", .model = "", .expected = "none" },
    };
    for (cases) |case| {
        try std.testing.expectEqualStrings(case.expected, win.virtualizationFromBios(case.manufacturer, case.model));
    }
}

test "windows collector skips MIB_IF_ROW2 metadata before decoding names" {
    const win = (comptime windowsTesting()) orelse return error.SkipZigTest;
    var row = std.mem.zeroes(win.InterfaceRow);
    row.Alias[0] = 'A';
    row.Description[0] = 0x7db2;
    var buffer: [1024]u8 = undefined;

    try expectInterfaceRejected(win, &row, &buffer);
    row.OperStatus = 1;
    row.InterfaceAndOperStatusFlags = 0x02;
    try expectInterfaceRejected(win, &row, &buffer);
    row.InterfaceAndOperStatusFlags = 0;
    row.Type = 24;
    try expectInterfaceRejected(win, &row, &buffer);
    row.Type = 6;
    row.AccessType = 1;
    try expectInterfaceRejected(win, &row, &buffer);
    row.AccessType = 2;
    try std.testing.expectEqualStrings("A", win.interfaceName(&row, &buffer).?);
    row.Alias[0] = 0;
    try std.testing.expectEqualStrings("網", win.interfaceName(&row, &buffer).?);
}

fn expectInterfaceRejected(
    comptime win: type,
    row: *const win.InterfaceRow,
    buffer: *[1024]u8,
) !void {
    buffer[0] = 0xff;
    try std.testing.expectEqual(null, win.interfaceName(row, buffer));
    try std.testing.expectEqual(0xff, buffer[0]);
}

test "windows collector TTL cache expires at the monotonic deadline" {
    const win = (comptime windowsTesting()) orelse return error.SkipZigTest;
    const Result = error{NoGpuDetails}!u32;
    var cache: win.Cache(Result) = .{};
    try std.testing.expect(cache.get(0) == null);

    cache.put(0, 5_000, 42);
    try std.testing.expectEqual(42, try cache.get(4_999).?);
    try std.testing.expect(cache.get(5_000) == null);

    cache.put(5_000, 60_000, error.NoGpuDetails);
    try std.testing.expectError(error.NoGpuDetails, cache.get(64_999).?);
    try std.testing.expect(cache.get(65_000) == null);
}

test "windows collector native CPU, GPU and virtualization queries" {
    const win = (comptime windowsTesting()) orelse return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const cores = try win.cpuPhysicalCoreCount(allocator);
    try std.testing.expect(cores > 0);
    try std.testing.expectEqual(cores, try win.cpuPhysicalCoreCount(allocator));

    const names = try win.gpuName(allocator);
    defer allocator.free(names);
    try std.testing.expect(names.len > 0);

    const virt = try win.virtualization(allocator);
    defer allocator.free(virt);
    try std.testing.expect(virt.len > 0);
}
