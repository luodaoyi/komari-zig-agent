const std = @import("std");

/// Formatting helper for appending into existing array lists.
pub fn appendPrint(
    allocator: std.mem.Allocator,
    list: *std.ArrayList(u8),
    comptime fmt: []const u8,
    args: anytype,
) !void {
    var writer = std.Io.Writer.Allocating.fromArrayList(allocator, list);
    errdefer list.* = writer.toArrayList();
    try writer.writer.print(fmt, args);
    list.* = writer.toArrayList();
}

/// NIC list syntax used by the existing collectors.
pub const NicListSyntax = enum { comma_glob, semicolon_glob, comma_exact };

pub fn csvMatches(csv: []const u8, needle: []const u8, syntax: NicListSyntax) bool {
    var it = std.mem.splitAny(u8, csv, if (syntax == .semicolon_glob) ",;" else ",");
    while (it.next()) |part| {
        const entry = std.mem.trim(u8, part, if (syntax == .comma_exact) " \t\r\n" else " \t");
        switch (syntax) {
            .comma_exact => if (std.mem.eql(u8, entry, needle)) return true,
            .comma_glob => if (globMatch(entry, needle)) return true,
            .semicolon_glob => if (entry.len != 0 and globMatch(entry, needle)) return true,
        }
    }
    return false;
}

pub fn globMatch(pattern: []const u8, value: []const u8) bool {
    if (std.mem.eql(u8, pattern, "*")) return true;
    const star = std.mem.indexOfScalar(u8, pattern, '*') orelse return std.mem.eql(u8, pattern, value);
    return std.mem.startsWith(u8, value, pattern[0..star]) and std.mem.endsWith(u8, value, pattern[star + 1 ..]);
}

pub fn utf16BufLen(buf: []const u16) usize {
    return std.mem.indexOfScalar(u16, buf, 0) orelse buf.len;
}
