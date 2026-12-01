//! BSD command execution and parsers shared by macOS and FreeBSD collectors.

const builtin = @import("builtin");
const std = @import("std");
const common = @import("common.zig");
const compat = @import("compat");

const safe_command_path = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";

pub fn parseNetstatFiltered(out: []const u8, include_nics: []const u8, exclude_nics: []const u8) common.NetworkInfo {
    var up: u64 = 0;
    var down: u64 = 0;
    var lines = std.mem.splitScalar(u8, out, '\n');
    _ = lines.next();
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        const name = normalizeNetstatIfaceName(fields.next() orelse continue);
        if (!common.shouldIncludeNetworkInterface(name, include_nics, exclude_nics, .bsd)) continue;
        var vals: [12][]const u8 = undefined;
        var n: usize = 0;
        while (fields.next()) |f| : (n += 1) {
            if (n < vals.len) vals[n] = f;
        }
        if (n < 10) continue;
        down += std.fmt.parseInt(u64, vals[5], 10) catch 0;
        up += std.fmt.parseInt(u64, vals[8], 10) catch 0;
    }
    return .{ .totalUp = up, .totalDown = down };
}

/// BSD netstat appends an asterisk to down interfaces.
pub fn normalizeNetstatIfaceName(name: []const u8) []const u8 {
    if (std.mem.endsWith(u8, name, "*")) return name[0 .. name.len - 1];
    return name;
}

pub fn parseNetstatInterfaceNames(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    include_nics: []const u8,
    exclude_nics: []const u8,
) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |item| allocator.free(item);
        out.deinit(allocator);
    }
    var seen = std.StringHashMap(void).init(allocator);
    defer seen.deinit();
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    _ = lines.next();
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        const name = normalizeNetstatIfaceName(fields.next() orelse continue);
        if (!common.shouldIncludeNetworkInterface(name, include_nics, exclude_nics, .bsd)) continue;
        const entry = try seen.getOrPut(name);
        if (entry.found_existing) continue;
        const owned_name = try allocator.dupe(u8, name);
        errdefer allocator.free(owned_name);
        try out.append(allocator, owned_name);
    }
    return out.toOwnedSlice(allocator);
}

/// The returned addresses borrow the ifconfig output.
pub fn parseIfconfigLocalIp(bytes: []const u8, include_nics: []const u8, exclude_nics: []const u8) common.LocalIpInfo {
    var ipv4: []const u8 = "";
    var ipv6: []const u8 = "";
    var allowed = false;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trimEnd(u8, line_raw, " \t\r");
        if (line.len == 0) continue;
        if (line[0] != ' ' and line[0] != '\t') {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const current = line[0..colon];
            allowed = common.shouldIncludeNetworkInterface(current, include_nics, exclude_nics, .bsd);
            continue;
        }
        if (!allowed) continue;
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        const kind = fields.next() orelse continue;
        if (std.mem.eql(u8, kind, "inet")) {
            const addr = fields.next() orelse continue;
            if (ipv4.len == 0) ipv4 = addr;
        } else if (std.mem.eql(u8, kind, "inet6")) {
            const addr = fields.next() orelse continue;
            if (ipv6.len == 0 and !std.mem.startsWith(u8, addr, "fe80:")) ipv6 = addr;
        }
        if (ipv4.len != 0 and ipv6.len != 0) break;
    }
    return .{ .ipv4 = ipv4, .ipv6 = ipv6 };
}

pub fn sysctlInt(allocator: std.mem.Allocator, name: []const u8) !u64 {
    // FreeBSD uses the 64-byte sysctl path with the inherited environment.
    const out = if (builtin.os.tag == .freebsd) blk: {
        const result = try compat.runOutputIgnoreStderr(allocator, &.{ "sysctl", "-n", name }, null, 64);
        break :blk result.stdout;
    } else try commandOutput(allocator, &.{ "sysctl", "-n", name });
    defer allocator.free(out);
    return std.fmt.parseInt(u64, std.mem.trim(u8, out, " \t\r\n"), 10);
}

pub fn commandFirstLine(allocator: std.mem.Allocator, argv: []const []const u8, fallback: []const u8) ![]const u8 {
    const out = commandOutput(allocator, argv) catch return allocator.dupe(u8, fallback);
    defer allocator.free(out);
    var it = std.mem.splitScalar(u8, out, '\n');
    return allocator.dupe(u8, std.mem.trim(u8, it.next() orelse fallback, " \t\r"));
}

pub fn commandOutput(allocator: std.mem.Allocator, argv: []const []const u8) ![]u8 {
    var env = compat.emptyEnvMap(allocator);
    defer env.deinit();
    try env.put("PATH", safe_command_path);
    const max_bytes = if (builtin.os.tag == .freebsd) 256 * 1024 else 512 * 1024;
    const result = try compat.runOutputIgnoreStderr(allocator, argv, &env, max_bytes);
    errdefer allocator.free(result.stdout);
    if (result.term != .exited or result.term.exited != 0) return error.CommandFailed;
    return result.stdout;
}

pub fn mountedDiskUsage(allocator: std.mem.Allocator, mountpoint: []const u8) !common.DiskInfo {
    const out = try commandOutput(allocator, &.{ "df", "-k", "-P", mountpoint });
    defer allocator.free(out);
    return common.diskUsageFromDf(out, 1024);
}
