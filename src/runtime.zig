const std = @import("std");

var process_environ: std.process.Environ = .empty;
var process_io: std.Io.Threaded = .init_single_threaded;
// 0 = uninitialized, 1 = initializing, 2 = ready.
var process_io_state = std.atomic.Value(u8).init(0);

/// Captures process data supplied by Zig 0.16 startup when using
/// `std.process.Init.Minimal`.
pub fn init(minimal: std.process.Init.Minimal) void {
    process_environ = minimal.environ;
    process_io = .init(std.heap.page_allocator, .{
        .argv0 = .init(minimal.args),
        .environ = process_environ,
    });
    process_io_state.store(2, .release);
}

pub fn io() std.Io {
    if (process_io_state.load(.acquire) == 2) return process_io.io();

    if (process_io_state.cmpxchgStrong(0, 1, .acq_rel, .acquire) == null) {
        process_io = .init(std.heap.page_allocator, .{ .environ = process_environ });
        process_io_state.store(2, .release);
    } else {
        while (process_io_state.load(.acquire) != 2) std.atomic.spinLoopHint();
    }
    return process_io.io();
}

/// Releases the process I/O backend after all external users have stopped.
pub fn deinit() void {
    const state = process_io_state.load(.acquire);
    std.debug.assert(state != 1);
    if (state == 2) {
        process_io.deinit();
        process_io_state.store(0, .release);
    }
}

pub fn currentEnvMap(allocator: std.mem.Allocator) !std.process.Environ.Map {
    return process_environ.createMap(allocator);
}

pub fn getEnvVarOwned(allocator: std.mem.Allocator, key: []const u8) ![]u8 {
    return process_environ.getAlloc(allocator, key);
}
