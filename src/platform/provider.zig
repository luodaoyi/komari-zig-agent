//! Operating-system dispatch for monitoring collectors.
const builtin = @import("builtin");
const std = @import("std");

/// OS-agnostic dispatch layer for platform collectors.
pub const common = @import("common.zig");
const impl = switch (builtin.os.tag) {
    .linux => @import("linux.zig"),
    .freebsd => @import("freebsd.zig"),
    .macos => @import("darwin.zig"),
    .windows => @import("windows.zig"),
    else => @import("linux.zig"),
};

pub fn basicInfo(allocator: std.mem.Allocator) !common.BasicInfo {
    return impl.basicInfo(allocator);
}

/// Collects basic information with platform-specific snapshot options when supported.
pub fn basicInfoWithOptions(allocator: std.mem.Allocator, options: common.SnapshotOptions) !common.BasicInfo {
    if (@hasDecl(impl, "basicInfoWithOptions")) return impl.basicInfoWithOptions(allocator, options);
    return impl.basicInfo(allocator);
}

pub fn snapshot() !common.Snapshot {
    return impl.snapshot(.{});
}

pub fn snapshotWithOptions(options: common.SnapshotOptions) !common.Snapshot {
    return impl.snapshot(options);
}

pub fn diskList(allocator: std.mem.Allocator) ![]common.DiskMount {
    return impl.diskList(allocator);
}

pub fn monitoringDiskList(allocator: std.mem.Allocator, include_mountpoints: []const u8) ![]const []const u8 {
    if (@hasDecl(impl, "monitoringDiskList")) return impl.monitoringDiskList(allocator, include_mountpoints);
    return formatMonitoringDisks(allocator, try impl.diskList(allocator));
}

/// Lists monitored disks using all supported platform options.
pub fn monitoringDiskListWithOptions(allocator: std.mem.Allocator, options: common.SnapshotOptions) ![]const []const u8 {
    if (@hasDecl(impl, "monitoringDiskListWithOptions")) return impl.monitoringDiskListWithOptions(allocator, options);
    return monitoringDiskList(allocator, options.include_mountpoints);
}

pub const formatMonitoringDisksForTest = formatMonitoringDisks;

fn formatMonitoringDisks(allocator: std.mem.Allocator, disks: []common.DiskMount) ![]const []const u8 {
    defer {
        for (disks) |disk| {
            allocator.free(disk.mountpoint);
            allocator.free(disk.fstype);
        }
        allocator.free(disks);
    }
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |item| allocator.free(item);
        out.deinit(allocator);
    }
    for (disks) |disk| {
        try out.ensureUnusedCapacity(allocator, 1);
        out.appendAssumeCapacity(try std.fmt.allocPrint(allocator, "{s} ({s})", .{ disk.mountpoint, disk.fstype }));
    }
    return out.toOwnedSlice(allocator);
}

pub fn interfaceList(allocator: std.mem.Allocator, include_nics: []const u8, exclude_nics: []const u8) ![]const []const u8 {
    if (@hasDecl(impl, "interfaceList")) return impl.interfaceList(allocator, include_nics, exclude_nics);
    return allocator.alloc([]const u8, 0);
}

pub fn localIpFromInterfaces(allocator: std.mem.Allocator, include_nics: []const u8, exclude_nics: []const u8) !common.LocalIpInfo {
    if (@hasDecl(impl, "localIpFromInterfaces")) return impl.localIpFromInterfaces(allocator, include_nics, exclude_nics);
    return .{ .ipv4 = "", .ipv6 = "" };
}

pub fn canProbeIpv6(allocator: std.mem.Allocator, include_nics: []const u8, exclude_nics: []const u8) bool {
    if (@hasDecl(impl, "canProbeIpv6")) return impl.canProbeIpv6(allocator, include_nics, exclude_nics) catch false;
    return true;
}

pub fn printMemoryCheck(
    allocator: std.mem.Allocator,
    writer: anytype,
    include_cache: bool,
    report_raw_used: bool,
) !void {
    if (@hasDecl(impl, "printMemoryCheck")) {
        return impl.printMemoryCheck(allocator, writer, include_cache, report_raw_used);
    }

    try writer.writeAll("--- Memory Check ---\n");
    const snap = try impl.snapshot(.{
        .memory_include_cache = include_cache,
        .memory_report_raw_used = report_raw_used,
    });
    try printRamInfo(writer, "current", snap.ram);
}

pub fn printRamInfo(writer: anytype, mode: []const u8, info: common.MemInfo) !void {
    try writer.print("[{s}] Total: {d} bytes ({d} MiB), Used: {d} bytes ({d} MiB)\n", .{
        mode,
        info.total,
        info.total / (1024 * 1024),
        info.used,
        info.used / (1024 * 1024),
    });
}
