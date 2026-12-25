//! Read-only Linux Btrfs subvolume qgroup quota discovery from mountinfo and sysfs.
const std = @import("std");
const common = @import("common.zig");
const compat = @import("compat");

/// One visible mount; parsed entries and their strings belong to the allocator.
pub const MountEntry = struct {
    major_minor: []const u8,
    mountpoint: []const u8,
    fstype: []const u8,
    device: []const u8,
    btrfs_subvolid: ?u64 = null,
};
/// Adopted quota; the caller owns fsid and must free it with the supplied allocator.
pub const ResolvedQuota = struct { fsid: []const u8, subvolid: u64, usage: common.DiskInfo };
const max_uint_file_bytes = 128;

/// Decodes mount-table octal escapes, returning null for malformed input or OOM.
pub fn unescapeMountOctal(allocator: std.mem.Allocator, raw: []const u8) ?[]const u8 {
    return decodeMountOctal(allocator, raw) catch null;
}

fn decodeMountOctal(allocator: std.mem.Allocator, raw: []const u8) !?[]const u8 {
    var i: usize = 0;
    var len: usize = 0;
    while (i < raw.len) : (len += 1) {
        if (raw[i] == '\\') {
            if (raw.len - i < 4 or raw[i + 1] < '0' or raw[i + 1] > '3' or
                raw[i + 2] < '0' or raw[i + 2] > '7' or raw[i + 3] < '0' or raw[i + 3] > '7') return null;
            i += 4;
        } else i += 1;
    }
    const out = try allocator.alloc(u8, len);
    i = 0;
    for (out) |*c| {
        if (raw[i] == '\\') {
            c.* = (raw[i + 1] - '0') * 64 + (raw[i + 2] - '0') * 8 + (raw[i + 3] - '0');
            i += 4;
        } else {
            c.* = raw[i];
            i += 1;
        }
    }
    return out;
}

/// Returns a borrowed path without trailing slashes, preserving root; rejects empty.
pub fn normalizeMountpoint(raw: []const u8) ?[]const u8 {
    var end = raw.len;
    while (end > 1 and raw[end - 1] == '/') : (end -= 1) {}
    return if (end == 0) null else raw[0..end];
}

fn freeMount(allocator: std.mem.Allocator, mount: MountEntry) void {
    allocator.free(mount.major_minor);
    allocator.free(mount.mountpoint);
    allocator.free(mount.fstype);
    allocator.free(mount.device);
}

/// Parses mountinfo, skipping malformed lines and retaining later exact overmounts.
/// Free each entry's four string fields and the slice, or use an arena allocator.
pub fn parseMountinfo(allocator: std.mem.Allocator, bytes: []const u8) ![]MountEntry {
    var mounts: std.ArrayList(MountEntry) = .empty;
    errdefer {
        for (mounts.items) |mount| freeMount(allocator, mount);
        mounts.deinit(allocator);
    }
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        const sep = std.mem.indexOf(u8, line, " - ") orelse continue;
        var pre = std.mem.tokenizeAny(u8, line[0..sep], " \t\r");
        _ = pre.next() orelse continue;
        _ = pre.next() orelse continue;
        const major_minor = pre.next() orelse continue;
        _ = pre.next() orelse continue;
        const raw_mountpoint = pre.next() orelse continue;
        _ = pre.next() orelse continue;
        var post = std.mem.tokenizeAny(u8, line[sep + 3 ..], " \t\r");
        const fstype = post.next() orelse continue;
        const raw_device = post.next() orelse continue;
        const super_opts = post.next() orelse continue;
        const decoded = (try decodeMountOctal(allocator, raw_mountpoint)) orelse continue;
        defer allocator.free(decoded);
        const mountpoint = normalizeMountpoint(decoded) orelse continue;
        const device = (try decodeMountOctal(allocator, raw_device)) orelse continue;
        errdefer allocator.free(device);
        const owned_mountpoint = try allocator.dupe(u8, mountpoint);
        errdefer allocator.free(owned_mountpoint);
        const owned_fstype = try allocator.dupe(u8, fstype);
        errdefer allocator.free(owned_fstype);
        const owned_major_minor = try allocator.dupe(u8, major_minor);
        errdefer allocator.free(owned_major_minor);
        const mount: MountEntry = .{
            .major_minor = owned_major_minor,
            .mountpoint = owned_mountpoint,
            .fstype = owned_fstype,
            .device = device,
            .btrfs_subvolid = if (std.ascii.eqlIgnoreCase(fstype, "btrfs")) subvolid(super_opts) else null,
        };
        for (mounts.items) |*existing| {
            if (!std.mem.eql(u8, existing.mountpoint, mountpoint)) continue;
            freeMount(allocator, existing.*);
            existing.* = mount;
            break;
        } else try mounts.append(allocator, mount);
    }
    return mounts.toOwnedSlice(allocator);
}

fn subvolid(options: []const u8) ?u64 {
    var fields = std.mem.splitScalar(u8, options, ',');
    while (fields.next()) |field| {
        if (!std.mem.startsWith(u8, field, "subvolid=")) continue;
        const value = strictUint(field[9..], 10) orelse return null;
        return if (value > 0) value else null;
    }
    return null;
}

fn strictUint(raw: []const u8, base: u8) ?u64 {
    if (raw.len == 0) return null;
    for (raw) |c| {
        if (base == 10) {
            if (c < '0' or c > '9') return null;
        } else if (!std.ascii.isHex(c)) return null;
    }
    return std.fmt.parseInt(u64, raw, base) catch null;
}

/// Parses a whitespace-trimmed decimal or 0x-prefixed hexadecimal unsigned value.
pub fn parseSysfsUint64(raw: []const u8) ?u64 {
    const text = std.mem.trim(u8, raw, " \t\r\n\x0b\x0c");
    if (text.len >= 2 and text[0] == '0' and (text[1] == 'x' or text[1] == 'X')) return strictUint(text[2..], 16);
    return strictUint(text, 10);
}

const Read = union(enum) { missing, err, ok: u64 };

fn readUint(dir: []const u8, name: []const u8) Read {
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ dir, name }) catch return .err;
    const file = compat.openFile(path, .{}) catch |err| return switch (err) {
        error.FileNotFound, error.NotDir => .missing,
        else => .err,
    };
    defer file.close(std.Options.debug_io);
    var buf: [max_uint_file_bytes + 1]u8 = undefined;
    const n = compat.readAll(file, &buf) catch return .err;
    if (n > max_uint_file_bytes) return .err;
    return .{ .ok = parseSysfsUint64(buf[0..n]) orelse return .err };
}

fn exists(path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(std.Options.debug_io, path, .{}) catch return false;
    return true;
}

fn matchesMountFs(fs_dir: []const u8, device: []const u8, major_minor: []const u8) bool {
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var link_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (device.len != 0) {
        const path = std.fmt.bufPrint(&path_buf, "{s}/devices/{s}", .{ fs_dir, std.fs.path.basename(device) }) catch return false;
        if (exists(path)) return true;
        if (compat.readLinkAbsolute(device, &link_buf)) |target| {
            const linked = std.fmt.bufPrint(&path_buf, "{s}/devices/{s}", .{ fs_dir, std.fs.path.basename(target) }) catch return false;
            if (exists(linked)) return true;
        } else |_| {}
    }
    if (major_minor.len == 0) return false;
    const bdi = std.fmt.bufPrint(&path_buf, "{s}/bdi", .{fs_dir}) catch return false;
    if (compat.readLinkAbsolute(bdi, &link_buf)) |target| {
        if (std.mem.eql(u8, std.fs.path.basename(target), major_minor)) return true;
    } else |_| {}
    const nested = std.fmt.bufPrint(&path_buf, "{s}/bdi/{s}", .{ fs_dir, major_minor }) catch return false;
    return exists(nested);
}

/// Identifies the unique Btrfs fsid for a mount even when no qgroup quota applies.
pub fn identifyFsid(allocator: std.mem.Allocator, sysfs_root: []const u8, mount: MountEntry) error{OutOfMemory}!?[]const u8 {
    if (!std.ascii.eqlIgnoreCase(mount.fstype, "btrfs")) return null;
    var dir = compat.openDir(sysfs_root, .{ .iterate = true }) catch return null;
    defer dir.close(std.Options.debug_io);
    var iterator = dir.iterate();
    var fs_count: usize = 0;
    var matching_count: usize = 0;
    var only_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var only_fsid: []const u8 = "";
    var match_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var matched_fsid: []const u8 = "";
    while (iterator.next(std.Options.debug_io) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return null;
    }) |entry| {
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "features")) continue;
        if (entry.kind != .directory and entry.kind != .sym_link and entry.kind != .unknown) continue;
        fs_count += 1;
        if (fs_count == 1) only_fsid = std.fmt.bufPrint(&only_buf, "{s}", .{entry.name}) catch return null;
        var fs_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const fs_dir = std.fmt.bufPrint(&fs_buf, "{s}/{s}", .{ sysfs_root, entry.name }) catch return null;
        if (matchesMountFs(fs_dir, mount.device, mount.major_minor)) {
            matching_count += 1;
            if (matching_count == 1) matched_fsid = std.fmt.bufPrint(&match_buf, "{s}", .{entry.name}) catch return null;
        }
    }
    const chosen = if (matching_count == 1) matched_fsid else if (matching_count == 0 and fs_count == 1) only_fsid else return null;
    return try allocator.dupe(u8, chosen);
}

/// Resolves an unambiguous, complete qgroup pair smaller than the statfs pool.
/// All discovery is read-only; missing, invalid, inaccessible or ambiguous data falls back.
pub fn resolve(allocator: std.mem.Allocator, sysfs_root: []const u8, mount: MountEntry, statfs_usage: common.DiskInfo) error{OutOfMemory}!?ResolvedQuota {
    if (!std.ascii.eqlIgnoreCase(mount.fstype, "btrfs")) return null;
    const id = mount.btrfs_subvolid orelse return null;
    var dir = compat.openDir(sysfs_root, .{ .iterate = true }) catch return null;
    defer dir.close(std.Options.debug_io);
    var iterator = dir.iterate();
    var fs_count: usize = 0;
    var all_count: usize = 0;
    var matching_count: usize = 0;
    var had_error_candidate = false;
    var matching_error = false;
    var matched_without_qgroup = false;
    var selected_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var selected: []const u8 = "";
    while (iterator.next(std.Options.debug_io) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return null;
    }) |entry| {
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "features")) continue;
        if (entry.kind != .directory and entry.kind != .sym_link and entry.kind != .unknown) continue;
        fs_count += 1;
        var fs_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const fs_dir = std.fmt.bufPrint(&fs_buf, "{s}/{s}", .{ sysfs_root, entry.name }) catch return null;
        var group_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const group = std.fmt.bufPrint(&group_buf, "{s}/qgroups/0_{d}", .{ fs_dir, id }) catch return null;
        const flags = readUint(group, "limit_flags");
        const matches = matchesMountFs(fs_dir, mount.device, mount.major_minor);
        if (flags == .missing) {
            if (matches) matched_without_qgroup = true;
            continue;
        }
        all_count += 1;
        if (flags == .err) had_error_candidate = true;
        if (matches) {
            matching_count += 1;
            if (flags == .err) matching_error = true;
        }
        if (matches or (matching_count == 0 and all_count == 1)) {
            selected = std.fmt.bufPrint(&selected_buf, "{s}", .{entry.name}) catch return null;
        }
    }
    if (matching_count > 1 or matching_error or matched_without_qgroup) return null;
    if (matching_count == 0 and (had_error_candidate or fs_count != 1 or all_count != 1)) return null;
    var group_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const group = std.fmt.bufPrint(&group_buf, "{s}/{s}/qgroups/0_{d}", .{ sysfs_root, selected, id }) catch return null;
    const flags = readUint(group, "limit_flags");
    if (flags != .ok) return null;
    const referenced = flags.ok & 1 != 0;
    if (!referenced and flags.ok & 2 == 0) return null;
    const limit = readUint(group, if (referenced) "max_referenced" else "max_exclusive");
    const used = readUint(group, if (referenced) "referenced" else "exclusive");
    if (limit != .ok or used != .ok) return null;
    if (limit.ok == 0 or limit.ok >= statfs_usage.total) return null;
    return .{ .fsid = try allocator.dupe(u8, selected), .subvolid = id, .usage = .{ .total = limit.ok, .used = @min(used.ok, limit.ok) } };
}
