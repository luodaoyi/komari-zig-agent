//! Windows provider integration and portable DXGI/IDD regression tests.
const builtin = @import("builtin");
const std = @import("std");
const idd = @import("platform_windows_gpu_idd");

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
    const again = try win.gpuName(allocator);
    defer allocator.free(again);
    try std.testing.expect(again.len > 0);
    const snap = try @import("platform_provider").snapshotWithOptions(.{ .enable_gpu = false });
    try std.testing.expectEqualStrings("", snap.gpu_json);

    const virt = try win.virtualization(allocator);
    defer allocator.free(virt);
    try std.testing.expect(virt.len > 0);
}

const Device = struct {
    raw: idd.RawAdapterDesc,
    bits: ?u32 = 0,
};
fn device(comptime name: []const u8, luid: u32, bits: ?u32, flags: u32) Device {
    var raw: idd.RawAdapterDesc = .{ .luid = .{ .low_part = luid, .high_part = -1 }, .flags = flags };
    const wide = std.unicode.utf8ToUtf16LeStringLiteral(name);
    @memcpy(raw.description_utf16[0..wide.len], wide);
    return .{ .raw = raw, .bits = bits };
}
var fallback_calls: usize = 0;
fn fallback(allocator: std.mem.Allocator) ![]const u8 {
    fallback_calls += 1;
    return allocator.dupe(u8, "Registry");
}
const Fake = struct {
    devices: []const Device = &.{},
    dxgi_missing: bool = false,
    factory_fail: bool = false,
    kmt_missing: bool = false,
    enum_fail: ?u32 = null,
    desc_fail: ?usize = null,
    open_fail: ?u32 = null,
    query_fail: ?u32 = null,
    cyclic: bool = false,
    acquired: [5]usize = @splat(0), // DXGI, factory, adapters, GDI, KMT handles.
    released: [5]usize = @splat(0),
    open_attempts: usize = 0,
    queries: usize = 0,
    fn self(ctx: ?*anyopaque) *Fake {
        return @ptrCast(@alignCast(ctx.?));
    }
    fn backend(f: *Fake) idd.Backend {
        return .{
            .ctx = f,
            .open_dxgi_fn = openDxgi,
            .close_dxgi_fn = closeDxgi,
            .create_factory_fn = factory,
            .release_factory_fn = releaseFactory,
            .enum_adapter_fn = enumerate,
            .get_desc_fn = desc,
            .release_adapter_fn = release,
            .open_kmt_lib_fn = openKmt,
            .close_kmt_lib_fn = closeKmt,
            .kmt_open_adapter_fn = open,
            .kmt_query_type_fn = query,
            .kmt_close_adapter_fn = close,
        };
    }
    fn openDxgi(ctx: ?*anyopaque) ?*anyopaque {
        const f = self(ctx);
        if (f.dxgi_missing) return null;
        f.acquired[0] += 1;
        return f;
    }
    fn closeDxgi(ctx: ?*anyopaque, _: *anyopaque) void {
        self(ctx).released[0] += 1;
    }
    fn factory(ctx: ?*anyopaque, _: *anyopaque) ?*anyopaque {
        const f = self(ctx);
        if (f.factory_fail) return null;
        f.acquired[1] += 1;
        return f;
    }
    fn releaseFactory(ctx: ?*anyopaque, _: *anyopaque) void {
        self(ctx).released[1] += 1;
    }
    fn enumerate(ctx: ?*anyopaque, _: *anyopaque, index: u32) idd.EnumStep {
        const f = self(ctx);
        if (f.enum_fail == index) return .failed;
        if (!f.cyclic and index >= f.devices.len) return .end_of_list;
        f.acquired[2] += 1;
        return .{ .adapter = @ptrFromInt(@as(usize, if (f.cyclic) 0 else index) + 1) };
    }
    fn desc(ctx: ?*anyopaque, adapter: *anyopaque, raw: *idd.RawAdapterDesc) bool {
        const f = self(ctx);
        const index = @intFromPtr(adapter) - 1;
        if (f.desc_fail == index) return false;
        raw.* = f.devices[index].raw;
        return true;
    }
    fn release(ctx: ?*anyopaque, _: *anyopaque) void {
        self(ctx).released[2] += 1;
    }
    fn openKmt(ctx: ?*anyopaque) ?*anyopaque {
        const f = self(ctx);
        if (f.kmt_missing) return null;
        f.acquired[3] += 1;
        return f;
    }
    fn closeKmt(ctx: ?*anyopaque, _: *anyopaque) void {
        self(ctx).released[3] += 1;
    }
    fn open(ctx: ?*anyopaque, _: *anyopaque, luid: idd.Luid) ?u32 {
        const f = self(ctx);
        f.open_attempts += 1;
        if (f.open_fail == luid.low_part) return null;
        f.acquired[4] += 1;
        return luid.low_part;
    }
    fn query(ctx: ?*anyopaque, _: *anyopaque, handle: u32) ?u32 {
        const f = self(ctx);
        f.queries += 1;
        if (f.query_fail == handle) return null;
        for (f.devices) |d| {
            if (d.raw.luid.low_part == handle) return d.bits;
        }
        unreachable;
    }
    fn close(ctx: ?*anyopaque, _: *anyopaque, _: u32) void {
        self(ctx).released[4] += 1;
    }
    fn balanced(f: *const Fake) !void {
        try std.testing.expectEqualSlices(usize, &f.acquired, &f.released);
    }
};
fn expectNames(f: *Fake, expected: []const u8, fallbacks: usize) !void {
    fallback_calls = 0;
    const names = try idd.collectGpuNameWithBackend(std.testing.allocator, f.backend(), fallback);
    defer std.testing.allocator.free(names);
    try std.testing.expectEqualStrings(expected, names);
    try std.testing.expectEqual(fallbacks, fallback_calls);
    try f.balanced();
}
test "IDD upstream RTX 5880 and software filtering is independent of order" {
    var devices = [_]Device{
        device("NVIDIA RTX 5880", 1, 0, 0),  device("NVIDIA RTX 5880", 2, 64, 0),
        device("NVIDIA RTX 5880", 3, 64, 0), device("Microsoft Basic Render Driver", 4, 0, 2),
    };
    for (0..2) |_| {
        var f: Fake = .{ .devices = &devices };
        try expectNames(&f, "NVIDIA RTX 5880", 0);
        try std.testing.expectEqual(3, f.open_attempts);
        try std.testing.expectEqualSlices(usize, &.{ 1, 1, 4, 1, 3 }, &f.released);
        std.mem.reverse(Device, &devices);
    }
}
test "IDD section 6 matrix preserves physical unknown and virtual-sounding names" {
    const cases = [_]struct { devices: []const Device, expected: []const u8 }{
        .{ .devices = &.{ device("Physical", 1, 0, 0), device("IDD", 2, 64, 0) }, .expected = "Physical" },
        .{ .devices = &.{ device("Same", 1, 64, 0), device("Same", 2, null, 0) }, .expected = "Same" },
        .{ .devices = &.{ device("Same", 1, 0, 0), device("Same", 2, 0, 0) }, .expected = "Same × 2" },
        .{ .devices = &.{device("Virtual Remote Display Hardware", 1, 0, 0)}, .expected = "Virtual Remote Display Hardware" },
        .{ .devices = &.{ device("IDD", 1, 64, 0), device("IDD", 2, 64, 0) }, .expected = "None" },
        .{ .devices = &.{device("Software", 1, 0, 2)}, .expected = "None" },
        .{ .devices = &.{}, .expected = "None" },
    };
    for (cases) |case| {
        var f: Fake = .{ .devices = case.devices };
        try expectNames(&f, case.expected, 0);
    }
    var missing: Fake = .{ .dxgi_missing = true };
    try expectNames(&missing, "Registry", 1);
    var failed: Fake = .{ .factory_fail = true };
    try expectNames(&failed, "Registry", 1);
    var enumeration: Fake = .{ .enum_fail = 0 };
    try expectNames(&enumeration, "Registry", 1);
    var description: Fake = .{ .devices = &.{device("Bad", 1, 0, 0)}, .desc_fail = 0 };
    try expectNames(&description, "Registry", 1);
    try std.testing.expectEqual(idd.IddStatus.unknown, idd.classifyAdapterTypeBits(null));
    try std.testing.expectEqual(idd.IddStatus.physical_or_regular, idd.classifyAdapterTypeBits(1 << 5));
    try std.testing.expectEqual(idd.IddStatus.confirmed_idd, idd.classifyAdapterTypeBits(65));
    try std.testing.expect(idd.shouldIncludeAdapter(0, .unknown));
    try std.testing.expect(!idd.shouldIncludeAdapter(2, .unknown));
}
test "IDD resource counts remain exact on second device failures and missing KMT" {
    const devices = [_]Device{ device("Physical", 1, 0, 0), device("IDD", 2, 64, 0) };
    var missing: Fake = .{ .devices = &devices, .kmt_missing = true };
    try expectNames(&missing, "Physical, IDD", 0);
    try std.testing.expectEqualSlices(usize, &.{ 1, 1, 2, 0, 0 }, &missing.released);
    var open: Fake = .{ .devices = &devices, .open_fail = 2 };
    try expectNames(&open, "Physical, IDD", 0);
    try std.testing.expectEqualSlices(usize, &.{ 1, 1, 2, 1, 1 }, &open.released);
    var query: Fake = .{ .devices = &devices, .query_fail = 2 };
    try expectNames(&query, "Physical, IDD", 0);
    try std.testing.expectEqualSlices(usize, &.{ 1, 1, 2, 1, 2 }, &query.released);
    var desc: Fake = .{ .devices = &devices, .desc_fail = 1 };
    try expectNames(&desc, "Physical", 0);
    try std.testing.expectEqualSlices(usize, &.{ 1, 1, 2, 1, 1 }, &desc.released);
    var partial: Fake = .{ .devices = &devices, .enum_fail = 1 };
    try expectNames(&partial, "Physical", 0);
}
test "IDD LUID deduplication cyclic cap UTF16 and repeated calls" {
    const devices = [_]Device{ device("Physical", 1, 0, 0), device("Physical", 1, 0, 0) };
    var f: Fake = .{ .devices = &devices };
    try expectNames(&f, "Physical", 0);
    try expectNames(&f, "Physical", 0);
    try std.testing.expectEqual(2, f.queries);
    var cycle: Fake = .{ .devices = &devices, .cyclic = true };
    try expectNames(&cycle, "Physical", 0);
    try std.testing.expectEqual(256, cycle.released[2]);
    try std.testing.expectEqual(1, cycle.queries);
    var unicode: Device = device("網", 1, 0, 0);
    var wide: Fake = .{ .devices = &.{unicode} };
    try expectNames(&wide, "網", 0);
    unicode.raw.description_utf16 = @splat(0);
    unicode.raw.description_utf16[0] = std.mem.nativeToLittle(u16, 0xd800);
    var surrogate: Fake = .{ .devices = &.{unicode} };
    try expectNames(&surrogate, "\xed\xa0\x80", 0);
}
fn allocationFailures(allocator: std.mem.Allocator) !void {
    var malformed: Device = device("", 4, 0, 0);
    malformed.raw.description_utf16[0] = std.mem.nativeToLittle(u16, 0xd800);
    const devices = [_]Device{ device("Physical", 1, 0, 0), device("IDD", 2, 64, 0), device("Second", 3, null, 0), malformed, device("Physical", 5, 0, 0) };
    var f: Fake = .{ .devices = &devices };
    defer f.balanced() catch @panic("unbalanced DXGI/KMT resources on allocation failure");
    const names = try idd.collectGpuNameWithBackend(allocator, f.backend(), fallback);
    defer allocator.free(names);
    try std.testing.expectEqualStrings("Physical × 2, Second, \xed\xa0\x80", names);
}
fn emptyAndFallbackAllocations(allocator: std.mem.Allocator) !void {
    var cases: [5]Fake = .{
        .{},                       .{ .devices = &.{device("IDD", 1, 64, 0)} },
        .{ .dxgi_missing = true }, .{ .factory_fail = true },
        .{ .enum_fail = 0 },
    };
    for (&cases, 0..) |*f, i| {
        defer f.balanced() catch @panic("unbalanced resources on fallback allocation failure");
        const names = try idd.collectGpuNameWithBackend(allocator, f.backend(), fallback);
        defer allocator.free(names);
        try std.testing.expectEqualStrings(if (i < 2) "None" else "Registry", names);
    }
}
test "IDD every allocation failure releases all acquired resources" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationFailures, .{});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, emptyAndFallbackAllocations, .{});
}
