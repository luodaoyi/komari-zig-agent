//! WebSocket frame codec, buffer reuse and handshake entropy.
const std = @import("std");
const compat = @import("compat");
const Client = @import("ws_client.zig").Client;

pub const Frame = struct {
    opcode: u8,
    payload: []u8,
    pooled: bool = false,

    pub fn deinit(self: Frame, client: *Client, allocator: std.mem.Allocator) void {
        if (self.pooled) {
            client.read_pool.release(self.payload);
        } else {
            allocator.free(self.payload);
        }
    }
};

const read_pool_capacity = 4 * 1024;
pub const max_frame_payload_bytes: usize = 256 * 1024;

pub const FrameBufferPool = struct {
    buffer: ?[]u8 = null,
    in_use: bool = false,
    mutex: compat.Mutex = .{},

    pub fn deinit(self: *FrameBufferPool, allocator: std.mem.Allocator) void {
        if (self.buffer) |buffer| allocator.free(buffer);
        self.* = .{};
    }

    pub fn acquire(self: *FrameBufferPool, allocator: std.mem.Allocator, len: usize) !?[]u8 {
        if (len == 0 or len > read_pool_capacity) return null;
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.in_use) return null;
        if (self.buffer == null) self.buffer = try allocator.alloc(u8, read_pool_capacity);
        self.in_use = true;
        return self.buffer.?[0..len];
    }

    pub fn release(self: *FrameBufferPool, payload: []u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const buffer = self.buffer orelse return;
        if (payload.ptr == buffer.ptr and payload.len <= buffer.len) self.in_use = false;
    }
};

pub fn readFrameFromReader(client: *Client, allocator: std.mem.Allocator, reader: anytype) !Frame {
    const b0 = try reader.takeByte();
    const opcode = b0 & 0x0f;
    const b1 = try reader.takeByte();
    const masked = (b1 & 0x80) != 0;
    var len: u64 = b1 & 0x7f;
    if (len == 126) {
        len = (@as(u64, try reader.takeByte()) << 8) | try reader.takeByte();
    } else if (len == 127) {
        var tmp: [8]u8 = undefined;
        for (&tmp) |*b| b.* = try reader.takeByte();
        len = std.mem.readInt(u64, &tmp, .big);
    }
    if (len > max_frame_payload_bytes) return error.WebSocketPayloadTooLarge;
    var mask: [4]u8 = .{ 0, 0, 0, 0 };
    if (masked) {
        for (&mask) |*m| m.* = try reader.takeByte();
    }
    const payload_len: usize = @intCast(len);
    const pooled = try client.read_pool.acquire(allocator, payload_len);
    const payload = pooled orelse try allocator.alloc(u8, payload_len);
    errdefer if (pooled == null) allocator.free(payload) else client.read_pool.release(payload);
    try reader.readSliceAll(payload);
    if (masked) {
        for (payload, 0..) |*b, i| b.* ^= mask[i % 4];
    }
    return .{ .opcode = opcode, .payload = payload, .pooled = pooled != null };
}

var mask_entropy_pool: MaskEntropyPool = .{};

/// Supplies one four-byte mask from a batch of secure random bytes.
pub const MaskEntropyPool = struct {
    const batch_size = 256;

    mutex: compat.Mutex = .{},
    bytes: [batch_size]u8 = undefined,
    offset: usize = batch_size,

    pub fn take(self: *MaskEntropyPool) [4]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.offset == self.bytes.len) {
            fillRandomBytes(&self.bytes);
            self.offset = 0;
        }
        const mask = self.bytes[self.offset..][0..4].*;
        self.offset += mask.len;
        return mask;
    }
};

pub fn randomBytes(allocator: std.mem.Allocator, len: usize) ![]u8 {
    const out = try allocator.alloc(u8, len);
    fillRandomBytes(out);
    return out;
}

fn fillRandomBytes(buf: []u8) void {
    std.Options.debug_io.randomSecure(buf) catch @panic("secure random source unavailable");
}

pub fn encodeBase64(allocator: std.mem.Allocator, data: []const u8) ![]u8 {
    const encoded_len = std.base64.standard.Encoder.calcSize(data.len);
    const out = try allocator.alloc(u8, encoded_len);
    _ = std.base64.standard.Encoder.encode(out, data);
    return out;
}

pub fn expectedAccept(allocator: std.mem.Allocator, nonce: []const u8) ![]u8 {
    const input = try std.fmt.allocPrint(allocator, "{s}258EAFA5-E914-47DA-95CA-C5AB0DC85B11", .{nonce});
    defer allocator.free(input);
    var digest: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(input, &digest, .{});
    const encoded_len = std.base64.standard.Encoder.calcSize(digest.len);
    const out = try allocator.alloc(u8, encoded_len);
    _ = std.base64.standard.Encoder.encode(out, &digest);
    return out;
}

pub fn writeMaskedFrame(writer: anytype, opcode: u8, payload: []const u8) !void {
    var header: [14]u8 = undefined;
    var header_len: usize = 0;
    header[header_len] = 0x80 | opcode;
    header_len += 1;
    if (payload.len < 126) {
        header[header_len] = 0x80 | @as(u8, @intCast(payload.len));
        header_len += 1;
    } else if (payload.len <= 0xffff) {
        header[header_len] = 0x80 | 126;
        header_len += 1;
        header[header_len] = @intCast((payload.len >> 8) & 0xff);
        header_len += 1;
        header[header_len] = @intCast(payload.len & 0xff);
        header_len += 1;
    } else {
        header[header_len] = 0x80 | 127;
        header_len += 1;
        std.mem.writeInt(u64, header[header_len..][0..8], payload.len, .big);
        header_len += 8;
    }
    const mask = mask_entropy_pool.take();
    @memcpy(header[header_len..][0..4], &mask);
    header_len += 4;

    if (payload.len <= 512) {
        var small: [14 + 512]u8 = undefined;
        @memcpy(small[0..header_len], header[0..header_len]);
        maskPayload(small[header_len..][0..payload.len], payload, mask);
        try writer.writeAll(small[0 .. header_len + payload.len]);
        return;
    }

    try writer.writeAll(header[0..header_len]);

    var masked: [4096]u8 = undefined;
    comptime std.debug.assert(masked.len % mask.len == 0);
    var offset: usize = 0;
    while (offset < payload.len) {
        const n = @min(masked.len, payload.len - offset);
        maskPayload(masked[0..n], payload[offset..][0..n], mask);
        try writer.writeAll(masked[0..n]);
        offset += n;
    }
}

fn maskPayload(dest: []u8, src: []const u8, mask: [4]u8) void {
    std.debug.assert(dest.len == src.len);
    const mask_word: u32 = @bitCast(mask);
    const mask_double_word = (@as(u64, mask_word) << 32) | mask_word;
    var offset: usize = 0;
    while (src.len - offset >= 8) : (offset += 8) {
        const word: u64 = @bitCast(src[offset..][0..8].*);
        dest[offset..][0..8].* = @bitCast(word ^ mask_double_word);
    }
    if (src.len - offset >= 4) {
        const word: u32 = @bitCast(src[offset..][0..4].*);
        dest[offset..][0..4].* = @bitCast(word ^ mask_word);
        offset += 4;
    }
    for (src[offset..], dest[offset..], mask[0 .. src.len - offset]) |plain, *masked, byte| {
        masked.* = plain ^ byte;
    }
}
