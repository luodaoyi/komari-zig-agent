pub const tls_worker_stack_size: usize = 1024 * 1024;
pub const update_worker_stack_size: usize = 2 * 1024 * 1024;

/// Debug gzip initialization uses more stack than the WebSocket TLS reader.
pub const http_worker_stack_size: usize = 4 * 1024 * 1024;
