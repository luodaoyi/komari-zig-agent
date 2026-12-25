//! Deterministic zpool substitute for real subprocess boundary tests.
const std = @import("std");
/// Records arguments beside the executable and executes the requested fixture behavior.
pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const root = std.fs.path.dirname(args[0]) orelse ".";
    var dir = try std.Io.Dir.cwd().openDir(io, root, .{});
    defer dir.close(io);
    var recorded: std.ArrayList(u8) = .empty;
    defer recorded.deinit(allocator);
    for (args[1..]) |arg| {
        try recorded.appendSlice(allocator, arg);
        try recorded.append(allocator, '\n');
    }
    try dir.writeFile(io, .{ .sub_path = "recorded_argv.txt", .data = recorded.items });
    if (@import("builtin").os.tag != .windows) {
        var pid_buffer: [32]u8 = undefined;
        const pid = try std.fmt.bufPrint(&pid_buffer, "{d}", .{std.c.getpid()});
        try dir.writeFile(io, .{ .sub_path = "pid.txt", .data = pid });
    }
    const raw = try dir.readFileAlloc(io, "behavior.txt", allocator, .limited(100));
    defer allocator.free(raw);
    const behavior = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.eql(u8, behavior, "nonzero")) {
        try std.Io.File.stderr().writeStreamingAll(io, "fixture error\n");
        std.process.exit(1);
    }
    if (std.mem.eql(u8, behavior, "hang") or std.mem.eql(u8, behavior, "close_stdout_hang")) {
        if (std.mem.eql(u8, behavior, "close_stdout_hang")) std.Io.File.stdout().close(io);
        try std.Io.sleep(io, .fromSeconds(30), .awake);
        return;
    }
    if (std.mem.eql(u8, behavior, "oversize")) {
        const row = "tank\t100\t40\t60\n";
        var written: usize = 0;
        while (written < 300 * 1024) : (written += row.len) try std.Io.File.stdout().writeStreamingAll(io, row);
        return;
    }
    const output = try dir.readFileAlloc(io, "stdout.txt", allocator, .limited(1024 * 1024));
    defer allocator.free(output);
    try std.Io.File.stdout().writeStreamingAll(io, output);
}
