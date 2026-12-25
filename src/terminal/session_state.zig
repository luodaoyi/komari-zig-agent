//! Terminal request ownership and generation-checked retention.
const std = @import("std");
const compat = @import("compat");
const Client = @import("../protocol/ws_client.zig").Client;

/// Dispatch buffers may be recycled while the session still owns its ID.
pub const RequestRegistry = struct {
    mutex: compat.Mutex = .{},
    keys: std.StringHashMapUnmanaged(void) = .empty,

    pub fn claim(self: *RequestRegistry, allocator: std.mem.Allocator, id: []const u8) !bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.keys.contains(id)) return false;
        const key = try allocator.dupe(u8, id);
        errdefer allocator.free(key);
        try self.keys.putNoClobber(allocator, key, {});
        return true;
    }

    pub fn release(self: *RequestRegistry, allocator: std.mem.Allocator, id: []const u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const entry = self.keys.fetchRemove(id) orelse return;
        allocator.free(entry.key);
        if (self.keys.count() == 0) self.keys.clearAndFree(allocator);
    }

    pub fn isActive(self: *RequestRegistry, id: []const u8) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.keys.contains(id);
    }
};

pub const RetentionLease = struct { deadline: i64, gen: u64 };

/// The connection owner keeps its reference until it detaches the socket.
pub const SessionState = struct {
    mutex: compat.Mutex = .{},
    ws: ?*Client = null,
    finished: std.atomic.Value(bool) = .init(false),
    retention_deadline: i64 = 0,
    retention_gen: u64 = 0,
    closed: bool = false,
    close_count: usize = 0,

    pub fn attach(self: *SessionState, ws: *Client) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.closed) return false;
        self.ws = ws;
        return true;
    }

    pub fn detachIf(self: *SessionState, ws: *Client) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.ws == ws) self.ws = null;
    }

    pub fn socket(self: *SessionState) ?*Client {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.closed) return null;
        const ws = self.ws orelse return null;
        ws.acquire();
        return ws;
    }

    /// Repeated disconnects cannot extend an existing lease.
    pub fn beginRetentionAt(self: *SessionState, now: i64, duration_ms: i64) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.closed or self.retention_deadline != 0) return;
        self.retention_gen += 1;
        self.retention_deadline = now + duration_ms;
    }

    pub fn retentionLease(self: *SessionState) RetentionLease {
        self.mutex.lock();
        defer self.mutex.unlock();
        return .{ .deadline = self.retention_deadline, .gen = self.retention_gen };
    }

    pub fn canReconnectAt(self: *SessionState, now: i64) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return !self.closed and (self.retention_deadline == 0 or now < self.retention_deadline);
    }

    pub fn markActiveAt(self: *SessionState, now: i64) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.closed) return false;
        if (self.retention_deadline > 0) {
            if (now >= self.retention_deadline) return false;
            self.retention_gen += 1;
            self.retention_deadline = 0;
        }
        return true;
    }

    pub fn expireGeneration(self: *SessionState, allocator: std.mem.Allocator, expected_gen: u64, now: i64) bool {
        return self.close(allocator, expected_gen, now);
    }

    pub fn closeExplicit(self: *SessionState, allocator: std.mem.Allocator) bool {
        return self.close(allocator, null, 0);
    }

    /// Validate and take the socket in one critical section. Shutdown may block.
    fn close(self: *SessionState, allocator: std.mem.Allocator, expected: ?u64, now: i64) bool {
        self.mutex.lock();
        if (self.closed or (expected != null and (expected.? != self.retention_gen or
            self.retention_deadline <= 0 or now < self.retention_deadline)))
        {
            self.mutex.unlock();
            return false;
        }
        self.closed = true;
        self.close_count += 1;
        self.retention_gen += 1;
        self.retention_deadline = -1;
        const socket_to_close = self.ws;
        self.ws = null;
        if (socket_to_close) |ws| ws.acquire();
        self.finished.store(true, .release);
        self.mutex.unlock();
        if (socket_to_close) |ws| {
            ws.shutdown();
            ws.release(allocator);
        }
        return true;
    }
};
