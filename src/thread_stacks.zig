const builtin = @import("builtin");

/// Worker thread stack budgets (larger in Debug where Zig stack frames are unoptimized).
pub const tls_worker_stack_size: usize = if (builtin.mode == .Debug) 1024 * 1024 else 512 * 1024;
pub const terminal_worker_stack_size: usize = if (builtin.mode == .Debug) 1024 * 1024 else 512 * 1024;
pub const update_worker_stack_size: usize = if (builtin.mode == .Debug) 2 * 1024 * 1024 else 512 * 1024;
pub const http_worker_stack_size: usize = if (builtin.mode == .Debug) 4 * 1024 * 1024 else 1024 * 1024;
