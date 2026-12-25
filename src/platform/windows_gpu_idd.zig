//! Windows DXGI + D3DKMT display-adapter discovery and Indirect Display Device (IDD) filtering.
const std = @import("std");
const builtin = @import("builtin");
const gpu = @import("gpu.zig");

/// DXGI software adapter flag.
pub const dxgi_adapter_flag_software: u32 = 0x2;
/// D3DKMT adapter-type query selector.
pub const kmtqai_type_adapter_type: u32 = 15;
/// D3DKMT indirect display device bit.
pub const kmt_adapter_type_idd: u32 = 1 << 6;
/// Bound enumeration even for a malfunctioning driver.
pub const max_dxgi_adapters: u32 = 256;
/// Restrict DLL lookup to the Windows system directory.
pub const load_library_search_system32: u32 = 0x00000800;
/// DXGI enumeration exhaustion HRESULT.
pub const dxgi_error_not_found: i32 = @bitCast(@as(u32, 0x887A0002));
/// Windows locally unique adapter identifier.
pub const Luid = extern struct { low_part: u32, high_part: i32 };
/// COM interface identifier.
pub const Guid = extern struct { data1: u32, data2: u16, data3: u16, data4: [8]u8 };
/// IDXGIFactory1 interface identifier.
pub const iid_idxgi_factory1: Guid = .{ .data1 = 0x770AAE78, .data2 = 0xF26F, .data3 = 0x4DBA, .data4 = .{ 0xA8, 0x29, 0x25, 0x3C, 0x83, 0xD1, 0xB3, 0x87 } };
/// Native DXGI_ADAPTER_DESC1 layout.
pub const DxgiAdapterDesc1 = extern struct {
    description: [128]u16,
    vendor_id: u32,
    device_id: u32,
    subsys_id: u32,
    revision: u32,
    dedicated_video_memory: usize,
    dedicated_system_memory: usize,
    shared_system_memory: usize,
    adapter_luid: Luid,
    flags: u32,
};
/// Native D3DKMT_OPENADAPTERFROMLUID layout.
pub const D3dkmtOpenAdapterFromLuid = extern struct { adapter_luid: Luid, adapter: u32 = 0 };
/// Native D3DKMT_QUERYADAPTERINFO layout.
pub const D3dkmtQueryAdapterInfo = extern struct { adapter: u32, query_type: u32, private_data: *anyopaque, private_data_size: u32 };
/// Native D3DKMT_CLOSEADAPTER layout.
pub const D3dkmtCloseAdapter = extern struct { adapter: u32 };

comptime {
    std.debug.assert(@sizeOf(Luid) == 8 and @alignOf(Luid) == 4);
    std.debug.assert(@sizeOf(Guid) == 16);
    std.debug.assert(@sizeOf(D3dkmtOpenAdapterFromLuid) == 12);
    std.debug.assert(@sizeOf(D3dkmtCloseAdapter) == 4);
    if (@sizeOf(usize) == 4) {
        std.debug.assert(@sizeOf(DxgiAdapterDesc1) == 296);
        std.debug.assert(@offsetOf(DxgiAdapterDesc1, "adapter_luid") == 284);
        std.debug.assert(@sizeOf(D3dkmtQueryAdapterInfo) == 16);
    } else if (@sizeOf(usize) == 8) {
        std.debug.assert(@sizeOf(DxgiAdapterDesc1) == 312);
        std.debug.assert(@offsetOf(DxgiAdapterDesc1, "adapter_luid") == 296);
        std.debug.assert(@sizeOf(D3dkmtQueryAdapterInfo) == 24);
    }
}

/// Unknown queries retain the adapter rather than guessing from its name.
pub const IddStatus = enum { physical_or_regular, confirmed_idd, unknown };
/// Classify a successful adapter-type query or a missing result.
pub fn classifyAdapterTypeBits(bits: ?u32) IddStatus {
    const value = bits orelse return .unknown;
    return if (value & kmt_adapter_type_idd != 0) .confirmed_idd else .physical_or_regular;
}
/// Exclude only software adapters and positively identified IDDs.
pub fn shouldIncludeAdapter(flags: u32, idd_status: IddStatus) bool {
    return flags & dxgi_adapter_flag_software == 0 and idd_status != .confirmed_idd;
}
/// Portable description supplied by a live or injected backend.
pub const RawAdapterDesc = struct { description_utf16: [128]u16 = @splat(0), luid: Luid, flags: u32 = 0 };
/// One enumeration result; adapter ownership transfers to the collector.
pub const EnumStep = union(enum) { adapter: *anyopaque, end_of_list, failed };
/// Registry-compatible fallback returning an allocator-owned name.
pub const Fallback = *const fn (std.mem.Allocator) anyerror![]const u8;
/// Resource operations injected independently of the host operating system.
pub const Backend = struct {
    ctx: ?*anyopaque = null,
    open_dxgi_fn: *const fn (?*anyopaque) ?*anyopaque,
    close_dxgi_fn: *const fn (?*anyopaque, *anyopaque) void,
    create_factory_fn: *const fn (?*anyopaque, *anyopaque) ?*anyopaque,
    release_factory_fn: *const fn (?*anyopaque, *anyopaque) void,
    enum_adapter_fn: *const fn (?*anyopaque, *anyopaque, u32) EnumStep,
    get_desc_fn: *const fn (?*anyopaque, *anyopaque, *RawAdapterDesc) bool,
    release_adapter_fn: *const fn (?*anyopaque, *anyopaque) void,
    open_kmt_lib_fn: *const fn (?*anyopaque) ?*anyopaque,
    close_kmt_lib_fn: *const fn (?*anyopaque, *anyopaque) void,
    kmt_open_adapter_fn: *const fn (?*anyopaque, *anyopaque, Luid) ?u32,
    kmt_query_type_fn: *const fn (?*anyopaque, *anyopaque, u32) ?u32,
    kmt_close_adapter_fn: *const fn (?*anyopaque, *anyopaque, u32) void,
};

/// Discover, classify, deduplicate by LUID, and aggregate adapter names.
pub fn collectGpuNameWithBackend(allocator: std.mem.Allocator, backend: Backend, fallback_fn: Fallback) ![]const u8 {
    const ctx = backend.ctx;
    const dxgi = backend.open_dxgi_fn(ctx) orelse return fallback_fn(allocator);
    defer backend.close_dxgi_fn(ctx, dxgi);
    const factory = backend.create_factory_fn(ctx, dxgi) orelse return fallback_fn(allocator);
    defer backend.release_factory_fn(ctx, factory);
    const kmt = backend.open_kmt_lib_fn(ctx);
    defer if (kmt) |lib| backend.close_kmt_lib_fn(ctx, lib);
    var seen_luids: std.ArrayList(Luid) = .empty;
    defer seen_luids.deinit(allocator);
    var names: gpu.NameList = .{};
    defer names.deinit(allocator);
    var usable_count: usize = 0;
    var had_device_error = false;
    var index: u32 = 0;
    while (index < max_dxgi_adapters) : (index += 1) {
        switch (backend.enum_adapter_fn(ctx, factory, index)) {
            .end_of_list => break,
            .failed => {
                had_device_error = true;
                break;
            },
            .adapter => |adapter| {
                defer backend.release_adapter_fn(ctx, adapter);
                var raw: RawAdapterDesc = undefined;
                if (!backend.get_desc_fn(ctx, adapter, &raw)) {
                    had_device_error = true;
                    continue;
                }
                usable_count += 1;
                if (raw.flags & dxgi_adapter_flag_software != 0) continue;
                for (seen_luids.items) |seen| {
                    if (seen.low_part == raw.luid.low_part and seen.high_part == raw.luid.high_part) break;
                } else {
                    var status: IddStatus = .unknown;
                    if (kmt) |lib| {
                        if (backend.kmt_open_adapter_fn(ctx, lib, raw.luid)) |handle| {
                            defer backend.kmt_close_adapter_fn(ctx, lib, handle);
                            status = classifyAdapterTypeBits(backend.kmt_query_type_fn(ctx, lib, handle));
                        }
                    }
                    try seen_luids.append(allocator, raw.luid);
                    if (!shouldIncludeAdapter(raw.flags, status)) continue;
                    const end = std.mem.indexOfScalar(u16, &raw.description_utf16, 0) orelse raw.description_utf16.len;
                    const text = raw.description_utf16[0..end];
                    const name = std.unicode.utf16LeToUtf8Alloc(allocator, text) catch |err| switch (err) {
                        error.OutOfMemory => return err,
                        else => try std.unicode.wtf16LeToWtf8Alloc(allocator, text),
                    };
                    defer allocator.free(name);
                    // NameList duplicates before append; reserve first to make that append infallible.
                    try names.items.ensureUnusedCapacity(allocator, 1);
                    try names.append(allocator, name);
                }
            },
        }
    }
    if (usable_count == 0 and had_device_error) return fallback_fn(allocator);
    return names.format(allocator, "None") catch |err| switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => err,
    };
}

/// Use DXGI on Windows, or the supplied fallback on other hosts.
pub fn gpuName(allocator: std.mem.Allocator, fallback_fn: Fallback) ![]const u8 {
    if (builtin.os.tag == .windows) return collectGpuNameWithBackend(allocator, Live.backend, fallback_fn);
    return fallback_fn(allocator);
}

const Live = if (builtin.os.tag == .windows) struct {
    const IdxgiFactory1 = extern struct { vtable: *const [14]usize };
    const IdxgiAdapter1 = extern struct { vtable: *const [11]usize };
    extern "kernel32" fn LoadLibraryExW([*:0]const u16, ?*anyopaque, u32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn FreeLibrary(*anyopaque) callconv(.winapi) i32;
    extern "kernel32" fn GetProcAddress(*anyopaque, [*:0]const u8) callconv(.winapi) ?*const anyopaque;
    const Create = *const fn (*const Guid, *?*anyopaque) callconv(.winapi) i32;
    const Release = *const fn (*anyopaque) callconv(.winapi) u32;
    const Enum = *const fn (*anyopaque, u32, *?*anyopaque) callconv(.winapi) i32;
    const Desc = *const fn (*anyopaque, *DxgiAdapterDesc1) callconv(.winapi) i32;
    const Open = *const fn (*D3dkmtOpenAdapterFromLuid) callconv(.winapi) i32;
    const Query = *const fn (*D3dkmtQueryAdapterInfo) callconv(.winapi) i32;
    const Close = *const fn (*const D3dkmtCloseAdapter) callconv(.winapi) i32;
    const backend: Backend = .{
        .open_dxgi_fn = openDxgi,
        .close_dxgi_fn = closeLib,
        .create_factory_fn = createFactory,
        .release_factory_fn = releaseFactory,
        .enum_adapter_fn = enumAdapter,
        .get_desc_fn = getDesc,
        .release_adapter_fn = releaseAdapter,
        .open_kmt_lib_fn = openKmt,
        .close_kmt_lib_fn = closeLib,
        .kmt_open_adapter_fn = openAdapter,
        .kmt_query_type_fn = queryType,
        .kmt_close_adapter_fn = closeAdapter,
    };

    fn proc(comptime T: type, lib: *anyopaque, name: [*:0]const u8) ?T {
        return @ptrCast(@alignCast(GetProcAddress(lib, name) orelse return null));
    }
    fn openDxgi(_: ?*anyopaque) ?*anyopaque {
        return LoadLibraryExW(std.unicode.utf8ToUtf16LeStringLiteral("dxgi.dll"), null, load_library_search_system32);
    }
    fn closeLib(_: ?*anyopaque, lib: *anyopaque) void {
        _ = FreeLibrary(lib);
    }
    fn createFactory(_: ?*anyopaque, lib: *anyopaque) ?*anyopaque {
        const create = proc(Create, lib, "CreateDXGIFactory1") orelse return null;
        var factory: ?*anyopaque = null;
        if (create(&iid_idxgi_factory1, &factory) < 0) {
            if (factory) |value| releaseFactory(null, value);
            return null;
        }
        return factory;
    }
    fn releaseFactory(_: ?*anyopaque, value: *anyopaque) void {
        const factory: *IdxgiFactory1 = @ptrCast(@alignCast(value));
        const release: Release = @ptrFromInt(factory.vtable[2]);
        _ = release(value);
    }
    fn releaseAdapter(_: ?*anyopaque, value: *anyopaque) void {
        const adapter: *IdxgiAdapter1 = @ptrCast(@alignCast(value));
        const release: Release = @ptrFromInt(adapter.vtable[2]);
        _ = release(value);
    }
    fn enumAdapter(_: ?*anyopaque, value: *anyopaque, index: u32) EnumStep {
        const factory: *IdxgiFactory1 = @ptrCast(@alignCast(value));
        const enumerate: Enum = @ptrFromInt(factory.vtable[12]);
        var adapter: ?*anyopaque = null;
        const hr = enumerate(value, index, &adapter);
        if (hr < 0) {
            if (adapter) |item| releaseAdapter(null, item);
            return if (hr == dxgi_error_not_found) .end_of_list else .failed;
        }
        return .{ .adapter = adapter orelse return .failed };
    }
    fn getDesc(_: ?*anyopaque, value: *anyopaque, raw: *RawAdapterDesc) bool {
        const adapter: *IdxgiAdapter1 = @ptrCast(@alignCast(value));
        const describe: Desc = @ptrFromInt(adapter.vtable[10]);
        var desc: DxgiAdapterDesc1 = undefined;
        if (describe(value, &desc) < 0) return false;
        raw.* = .{ .description_utf16 = desc.description, .luid = desc.adapter_luid, .flags = desc.flags };
        return true;
    }
    fn openKmt(_: ?*anyopaque) ?*anyopaque {
        const lib = LoadLibraryExW(std.unicode.utf8ToUtf16LeStringLiteral("gdi32.dll"), null, load_library_search_system32) orelse return null;
        if (proc(Open, lib, "D3DKMTOpenAdapterFromLuid") == null or
            proc(Query, lib, "D3DKMTQueryAdapterInfo") == null or
            proc(Close, lib, "D3DKMTCloseAdapter") == null)
        {
            _ = FreeLibrary(lib);
            return null;
        }
        return lib;
    }
    fn openAdapter(_: ?*anyopaque, lib: *anyopaque, luid: Luid) ?u32 {
        const open = proc(Open, lib, "D3DKMTOpenAdapterFromLuid") orelse return null;
        var args: D3dkmtOpenAdapterFromLuid = .{ .adapter_luid = luid };
        if (open(&args) != 0) return null;
        return args.adapter;
    }
    fn queryType(_: ?*anyopaque, lib: *anyopaque, handle: u32) ?u32 {
        const query = proc(Query, lib, "D3DKMTQueryAdapterInfo") orelse return null;
        var bits: u32 = 0;
        var args: D3dkmtQueryAdapterInfo = .{ .adapter = handle, .query_type = kmtqai_type_adapter_type, .private_data = &bits, .private_data_size = @sizeOf(u32) };
        if (query(&args) != 0) return null;
        return bits;
    }
    fn closeAdapter(_: ?*anyopaque, lib: *anyopaque, handle: u32) void {
        const close = proc(Close, lib, "D3DKMTCloseAdapter") orelse unreachable;
        const args: D3dkmtCloseAdapter = .{ .adapter = handle };
        _ = close(&args);
    }
} else struct {};
