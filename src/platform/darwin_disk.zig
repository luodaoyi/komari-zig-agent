//! macOS filesystem discovery, APFS container deduplication, and disk caching.
const std = @import("std");
const builtin = @import("builtin");
const common = @import("common.zig");
const bsd = @import("bsd_common.zig");
const compat = @import("compat");
const debug = @import("debug");
const ws = " \t\r\n\x0b\x0c";
const eq = std.mem.eql;

/// Borrowed identifiers of a canonical APFS volume or snapshot device.
pub const ApfsDeviceRef = struct {
    container_bsd: []const u8,
    container_dev: []const u8,
    volume_bsd: []const u8,
    snapshot_bsd: ?[]const u8 = null,
};
/// Parses diskNsM[sK], optionally preceded by a named snapshot and @.
pub fn parseApfsMountDevice(device: []const u8) ?ApfsDeviceRef {
    var dev = device;
    if (std.mem.indexOfScalar(u8, dev, '@')) |at| {
        if (at == 0) return null;
        dev = dev[at + 1 ..];
    }
    if (!std.mem.startsWith(u8, dev, "/dev/disk")) return null;
    var i: usize = 9;
    const start = i;
    while (i < dev.len and std.ascii.isDigit(dev[i])) : (i += 1) {}
    if (i == start or i == dev.len or dev[i] != 's') return null;
    const container_end = i;
    i += 1;
    const volume_start = i;
    while (i < dev.len and std.ascii.isDigit(dev[i])) : (i += 1) {}
    if (i == volume_start) return null;
    const volume_end = i;
    if (i < dev.len) {
        if (dev[i] != 's') return null;
        i += 1;
        const snapshot_start = i;
        while (i < dev.len and std.ascii.isDigit(dev[i])) : (i += 1) {}
        if (i == snapshot_start or i != dev.len) return null;
    }
    return .{ .container_bsd = dev[5..container_end], .container_dev = dev[0..container_end], .volume_bsd = dev[5..volume_end], .snapshot_bsd = if (volume_end < dev.len) dev[5..] else null };
}
/// Trims outer ASCII whitespace and redundant trailing separators.
pub fn normalizeMountpoint(raw: []const u8) []const u8 {
    var path = std.mem.trim(u8, raw, ws);
    while (path.len > 1 and path[path.len - 1] == '/') path = path[0 .. path.len - 1];
    return path;
}
/// Chooses a safe fallback identity without merging malformed APFS devices.
pub const FallbackKeyKind = enum { apfs_container, partition, unmerged };
/// Classifies device identities without allocating.
pub fn classifyFallbackKey(fstype: []const u8, device: []const u8, mountpoint: []const u8) FallbackKeyKind {
    _ = mountpoint;
    if (std.ascii.eqlIgnoreCase(fstype, "apfs")) return if (parseApfsMountDevice(device) != null) .apfs_container else .unmerged;
    if (std.mem.startsWith(u8, device, "/dev/") and device.len > 5 and std.mem.indexOfAny(u8, device, ws) == null) return .partition;
    return .unmerged;
}
/// Excludes pseudo, remote, and nonlocal filesystems before stat queries.
pub fn isPhysicalMount(mountpoint: []const u8, fstype: []const u8, device: []const u8, is_local: bool) bool {
    if (mountpoint.len == 0 or eq(u8, mountpoint, "/dev") or std.mem.startsWith(u8, mountpoint, "/dev/") or !is_local) return false;
    for ([_][]const u8{ "devfs", "autofs", "fdesc", "procfs", "tmpfs", "nfs", "smbfs", "afpfs", "cifs", "webdav", "ftp", "nullfs", "fuse", "fusefs", "osxfuse", "macfuse" }) |fs| {
        if (std.ascii.eqlIgnoreCase(fstype, fs)) return false;
    }
    return eq(u8, mountpoint, "/") or (std.mem.startsWith(u8, device, "/dev/") and device.len > 5 and std.mem.indexOfAny(u8, device, ws) == null) or (std.ascii.eqlIgnoreCase(fstype, "apfs") and parseApfsMountDevice(device) != null);
}
/// One APFS container and all known volume and snapshot identifiers.
pub const ApfsContainer = struct {
    id: []const u8,
    reference: []const u8,
    ceiling: u64,
    free: u64,
    volumes: []const []const u8,
    /// Returns saturated container usage.
    pub fn usage(self: ApfsContainer) common.DiskInfo {
        return .{ .total = self.ceiling, .used = self.ceiling -| self.free };
    }
};
/// Owns parsed container metadata independently of the XML input.
pub const ApfsCatalog = struct {
    arena: std.heap.ArenaAllocator,
    containers: []const ApfsContainer,
    /// Releases all catalog allocations.
    pub fn deinit(self: *ApfsCatalog) void {
        self.arena.deinit();
    }
    /// Exact slice identity takes priority over container-number fallback.
    pub fn findForDevice(self: ApfsCatalog, parsed: ApfsDeviceRef) ?ApfsContainer {
        for ([_]?[]const u8{ parsed.snapshot_bsd, parsed.volume_bsd }) |candidate| {
            if (candidate) |name| for (self.containers) |c| {
                for (c.volumes) |v| {
                    if (eq(u8, name, v)) return c;
                }
            };
        }
        for (self.containers) |c| {
            if (eq(u8, parsed.container_bsd, c.reference)) return c;
        }
        return null;
    }
};
const Node = struct {
    tag: []const u8,
    text: []const u8,
    children: []const Node,
    fn field(self: Node, key: []const u8) ?Node {
        if (!eq(u8, self.tag, "dict")) return null;
        var i: usize = 0;
        while (i + 1 < self.children.len) : (i += 2) {
            if (eq(u8, self.children[i].text, key)) return self.children[i + 1];
        }
        return null;
    }
    fn string(self: Node, key: []const u8) []const u8 {
        const n = self.field(key) orelse return "";
        return if (eq(u8, n.tag, "string")) n.text else "";
    }
    fn integer(self: Node, key: []const u8) ?u64 {
        const n = self.field(key) orelse return null;
        return if (eq(u8, n.tag, "integer")) std.fmt.parseInt(u64, std.mem.trim(u8, n.text, ws), 10) catch null else null;
    }
};
const Parser = struct {
    xml: []const u8,
    pos: usize = 0,
    a: std.mem.Allocator,
    fn decode(self: *Parser, raw: []const u8) error{ InvalidPlist, OutOfMemory }![]const u8 {
        if (std.mem.indexOfScalar(u8, raw, '&') == null) return raw;
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < raw.len) {
            if (raw[i] != '&') {
                try out.append(self.a, raw[i]);
                i += 1;
                continue;
            }
            const end = i + (std.mem.indexOfScalar(u8, raw[i..], ';') orelse return error.InvalidPlist);
            const entity = raw[i + 1 .. end];
            if (entity.len > 1 and entity[0] == '#') {
                const hex = entity.len > 2 and entity[1] == 'x';
                const offset: usize = if (hex) 2 else 1;
                const scalar = std.fmt.parseInt(u21, entity[offset..], if (hex) 16 else 10) catch return error.InvalidPlist;
                var bytes: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(scalar, &bytes) catch return error.InvalidPlist;
                if (scalar < 0x20 and scalar != 9 and scalar != 10 and scalar != 13) return error.InvalidPlist;
                try out.appendSlice(self.a, bytes[0..n]);
            } else {
                const ch: u8 = if (eq(u8, entity, "amp")) '&' else if (eq(u8, entity, "lt")) '<' else if (eq(u8, entity, "gt")) '>' else if (eq(u8, entity, "quot")) '"' else if (eq(u8, entity, "apos")) '\'' else return error.InvalidPlist;
                try out.append(self.a, ch);
            }
            i = end + 1;
        }
        return out.toOwnedSlice(self.a);
    }
    fn misc(self: *Parser) !void {
        while (true) {
            while (self.pos < self.xml.len and std.ascii.isWhitespace(self.xml[self.pos])) self.pos += 1;
            const tail = self.xml[self.pos..];
            const end: []const u8 = if (std.mem.startsWith(u8, tail, "<?xml")) "?>" else if (std.mem.startsWith(u8, tail, "<!--")) "-->" else if (std.mem.startsWith(u8, tail, "<!DOCTYPE")) ">" else return;
            // Doctype internal subsets and quoted '>' are consumed as a unit.
            if (eq(u8, end, ">")) {
                var quote: u8 = 0;
                var brackets: usize = 0;
                self.pos += 9;
                while (self.pos < self.xml.len) : (self.pos += 1) {
                    const ch = self.xml[self.pos];
                    if (quote != 0) {
                        if (ch == quote) quote = 0;
                    } else switch (ch) {
                        '\'', '"' => quote = ch,
                        '[' => brackets += 1,
                        ']' => {
                            if (brackets == 0) return error.InvalidPlist;
                            brackets -= 1;
                        },
                        '>' => {
                            if (brackets == 0) {
                                self.pos += 1;
                                break;
                            }
                        },
                        else => {},
                    }
                } else return error.InvalidPlist;
            } else {
                const stop = std.mem.indexOf(u8, tail, end) orelse return error.InvalidPlist;
                if (eq(u8, end, "-->") and (stop < 4 or std.mem.indexOf(u8, tail[4..stop], "--") != null)) return error.InvalidPlist;
                self.pos += stop + end.len;
            }
        }
    }
    fn node(self: *Parser, depth: usize) error{ InvalidPlist, OutOfMemory }!Node {
        if (depth > 32) return error.InvalidPlist;
        try self.misc();
        if (self.pos >= self.xml.len or self.xml[self.pos] != '<') return error.InvalidPlist;
        const start = self.pos + 1;
        const end = start + (std.mem.indexOfScalar(u8, self.xml[start..], '>') orelse return error.InvalidPlist);
        if (start == end or std.ascii.isWhitespace(self.xml[start])) return error.InvalidPlist;
        const header = std.mem.trim(u8, self.xml[start..end], ws);
        if (std.mem.endsWith(u8, header, "/") and self.xml[end - 1] != '/') return error.InvalidPlist;
        const name_end = std.mem.indexOfAny(u8, header, " /\t\r\n") orelse header.len;
        const tag = header[0..name_end];
        const suffix = std.mem.trim(u8, header[name_end..], ws);
        if (!eq(u8, tag, "plist") and suffix.len != 0 and !eq(u8, suffix, "/")) return error.InvalidPlist;
        if (eq(u8, tag, "plist") and suffix.len != 0 and !eq(u8, suffix, "/")) {
            var attribute = std.mem.trimEnd(u8, suffix, " /");
            if (!std.mem.startsWith(u8, attribute, "version")) return error.InvalidPlist;
            attribute = std.mem.trimStart(u8, attribute[7..], ws);
            if (attribute.len == 0 or attribute[0] != '=') return error.InvalidPlist;
            attribute = std.mem.trimStart(u8, attribute[1..], ws);
            if (attribute.len < 2 or (attribute[0] != '"' and attribute[0] != '\'') or attribute[attribute.len - 1] != attribute[0]) return error.InvalidPlist;
            if (!eq(u8, attribute[1 .. attribute.len - 1], "1.0")) return error.InvalidPlist;
        }
        const compound = eq(u8, tag, "dict") or eq(u8, tag, "array") or eq(u8, tag, "plist");
        if (!compound and !eq(u8, tag, "key") and !eq(u8, tag, "string") and !eq(u8, tag, "integer") and !eq(u8, tag, "true") and !eq(u8, tag, "false") and !eq(u8, tag, "data") and !eq(u8, tag, "date") and !eq(u8, tag, "real")) return error.InvalidPlist;
        self.pos = end + 1;
        if (std.mem.endsWith(u8, header, "/")) return .{ .tag = tag, .text = "", .children = &.{} };
        var children: std.ArrayList(Node) = .empty;
        const text_start = self.pos;
        if (compound) {
            while (true) {
                try self.misc();
                if (std.mem.startsWith(u8, self.xml[self.pos..], "</")) break;
                try children.append(self.a, try self.node(depth + 1));
            }
        } else {
            self.pos += std.mem.indexOfScalar(u8, self.xml[self.pos..], '<') orelse return error.InvalidPlist;
        }
        const text = if (compound) "" else try self.decode(self.xml[text_start..self.pos]);
        if (!std.mem.startsWith(u8, self.xml[self.pos..], "</")) return error.InvalidPlist;
        self.pos += 2;
        const close_end = self.pos + (std.mem.indexOfScalar(u8, self.xml[self.pos..], '>') orelse return error.InvalidPlist);
        if (!eq(u8, std.mem.trimEnd(u8, self.xml[self.pos..close_end], ws), tag)) return error.InvalidPlist;
        self.pos = close_end + 1;
        if (eq(u8, tag, "dict")) {
            if (children.items.len % 2 != 0) return error.InvalidPlist;
            var i: usize = 0;
            while (i < children.items.len) : (i += 2) {
                if (!eq(u8, children.items[i].tag, "key")) return error.InvalidPlist;
            }
        }
        return .{ .tag = tag, .text = text, .children = try children.toOwnedSlice(self.a) };
    }
};
/// Parses a bounded XML plist; the returned catalog owns its storage.
pub fn parseApfsPlist(allocator: std.mem.Allocator, xml: []const u8) !ApfsCatalog {
    if (!std.unicode.utf8ValidateSlice(xml)) return error.InvalidPlist;
    for (xml) |ch| {
        if (ch < 0x20 and ch != 9 and ch != 10 and ch != 13) return error.InvalidPlist;
    }
    var arena: std.heap.ArenaAllocator = .init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    var parser: Parser = .{ .a = a, .xml = try a.dupe(u8, xml) };
    var root = try parser.node(1);
    try parser.misc();
    if (parser.pos != parser.xml.len) return error.InvalidPlist;
    if (eq(u8, root.tag, "plist")) {
        if (root.children.len != 1) return error.InvalidPlist;
        root = root.children[0];
    }
    if (!eq(u8, root.tag, "dict")) return error.InvalidPlist;
    var containers: std.ArrayList(ApfsContainer) = .empty;
    if (root.field("Containers")) |array| {
        if (!eq(u8, array.tag, "array")) return error.InvalidPlist;
        for (array.children) |c| {
            const ref_primary = c.string("ContainerReference");
            const reference = if (ref_primary.len != 0) ref_primary else c.string("APFSContainerReference");
            if (!std.mem.startsWith(u8, reference, "disk") or reference.len == 4) continue;
            var valid = true;
            for (reference[4..]) |ch| {
                if (!std.ascii.isDigit(ch)) valid = false;
            }
            if (!valid) continue;
            const ceiling = c.integer("CapacityCeiling") orelse continue;
            const free = c.integer("CapacityFree") orelse continue;
            if (ceiling == 0) continue;
            var volumes: std.ArrayList([]const u8) = .empty;
            if (c.field("Volumes")) |vs| {
                for (vs.children) |v| {
                    const name = v.string("DeviceIdentifier");
                    if (name.len != 0) try volumes.append(a, name);
                    if (v.field("Snapshots")) |ss| {
                        for (ss.children) |s| {
                            const disk = s.string("SnapshotDisk");
                            const identifier = s.string("DeviceIdentifier");
                            if (disk.len != 0) try volumes.append(a, disk);
                            if (identifier.len != 0) try volumes.append(a, identifier);
                        }
                    }
                }
            }
            const uuid = c.string("APFSContainerUUID");
            try containers.append(a, .{ .id = if (uuid.len != 0) uuid else reference, .reference = reference, .ceiling = ceiling, .free = free, .volumes = try volumes.toOwnedSlice(a) });
        }
    }
    const owned = try containers.toOwnedSlice(a);
    return .{ .arena = arena, .containers = owned };
}
/// Injectable filesystem observation. Callback strings live in the supplied allocator.
pub const MountStat = struct {
    mountpoint: []const u8,
    device: []const u8,
    fstype: []const u8,
    total_bytes: u64,
    free_bytes: u64,
    is_local: bool = true,
};
/// Explicit callbacks keep native wrappers out of pure-helper coverage binaries.
pub const DiskEnv = struct {
    ctx: ?*const anyopaque = null,
    list_mounts_fn: *const fn (?*const anyopaque, std.mem.Allocator) anyerror![]const MountStat,
    stat_mount_fn: *const fn (?*const anyopaque, std.mem.Allocator, []const u8) anyerror!MountStat,
    apfs_plist_fn: *const fn (?*const anyopaque, std.mem.Allocator) anyerror![]const u8,
    log_fn: ?*const fn (?*const anyopaque, []const u8) void = null,
    fn log(self: DiskEnv, message: []const u8) void {
        if (self.log_fn) |f| f(self.ctx, message);
    }
};
/// An aggregated disk identity and deterministic display representative.
pub const SelectedMount = struct {
    key: []const u8,
    display_mountpoint: []const u8,
    fstype: []const u8,
    usage: common.DiskInfo,
    from_container_catalog: bool,
};
/// Owns selected identities and all temporary observations.
pub const Selection = struct {
    arena: std.heap.ArenaAllocator,
    items: []SelectedMount,
    explicit_mountpoints: []const []const u8,
    /// Releases selection storage.
    pub fn deinit(self: *Selection) void {
        self.arena.deinit();
    }
};
fn earlier(_: void, a: SelectedMount, b: SelectedMount) bool {
    return std.mem.lessThan(u8, a.display_mountpoint, b.display_mountpoint);
}
/// Filters before stat, resolves APFS identities, and merges order-independently.
pub fn selectMounts(allocator: std.mem.Allocator, include: []const u8, env: DiskEnv) !Selection {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const mounts = env.list_mounts_fn(env.ctx, a) catch |err| blk: {
        if (err == error.OutOfMemory or include.len == 0) return err;
        env.log("mount listing failed");
        break :blk &.{};
    };
    var catalog: ?ApfsCatalog = null;
    defer if (catalog) |*c| c.deinit();
    if (env.apfs_plist_fn(env.ctx, a)) |xml| {
        catalog = parseApfsPlist(allocator, xml) catch |err| blk: {
            if (err == error.OutOfMemory) return err;
            env.log("invalid APFS plist; using statfs");
            break :blk null;
        };
    } else |err| {
        if (err == error.OutOfMemory) return err;
        env.log("diskutil failed; using statfs");
    }
    var paths: std.ArrayList([]const u8) = .empty;
    if (include.len == 0) {
        for (mounts) |m| {
            if (isPhysicalMount(m.mountpoint, m.fstype, m.device, m.is_local)) try paths.append(a, m.mountpoint);
        }
    } else {
        var split = std.mem.splitScalar(u8, include, ';');
        while (split.next()) |raw| {
            const path = normalizeMountpoint(raw);
            if (path.len == 0) continue;
            var seen = false;
            for (paths.items) |p| {
                if (eq(u8, p, path)) seen = true;
            }
            if (!seen) try paths.append(a, path);
        }
    }
    var result: std.ArrayList(SelectedMount) = .empty;
    var explicit: std.ArrayList([]const u8) = .empty;
    for (paths.items) |path| {
        var m = env.stat_mount_fn(env.ctx, a, path) catch |err| {
            if (err == error.OutOfMemory) return err;
            env.log("mount disappeared; skipping");
            continue;
        };
        for (mounts) |listed| {
            if (eq(u8, normalizeMountpoint(listed.mountpoint), path)) {
                if (m.device.len == 0) m.device = listed.device;
                if (m.fstype.len == 0) m.fstype = listed.fstype;
                break;
            }
        }
        var item: SelectedMount = .{ .key = "", .display_mountpoint = try a.dupe(u8, path), .fstype = try a.dupe(u8, m.fstype), .usage = .{ .total = m.total_bytes, .used = m.total_bytes -| m.free_bytes }, .from_container_catalog = false };
        if (include.len != 0) try explicit.append(a, item.display_mountpoint);
        switch (classifyFallbackKey(m.fstype, m.device, path)) {
            .apfs_container => {
                const parsed = parseApfsMountDevice(m.device).?;
                const c = if (catalog) |cat| cat.findForDevice(parsed) else null;
                if (c) |container| {
                    item.key = try std.fmt.allocPrint(a, "apfs-container:{s}", .{container.id});
                    item.usage = container.usage();
                    item.from_container_catalog = true;
                } else {
                    item.key = try std.fmt.allocPrint(a, "apfs-dev:{s}", .{parsed.container_dev});
                }
            },
            .partition => item.key = try std.fmt.allocPrint(a, "part:{s}", .{m.device}),
            .unmerged => item.key = try std.fmt.allocPrint(a, "raw:{s}\x00{s}", .{ path, m.device }),
        }
        var merged = false;
        for (result.items) |*old| {
            if (eq(u8, old.key, item.key)) {
                if (item.usage.total > old.usage.total or (item.usage.total == old.usage.total and item.usage.used > old.usage.used)) old.usage = item.usage;
                if (item.display_mountpoint.len < old.display_mountpoint.len or (item.display_mountpoint.len == old.display_mountpoint.len and (std.mem.lessThan(u8, item.display_mountpoint, old.display_mountpoint) or (eq(u8, item.display_mountpoint, old.display_mountpoint) and std.mem.lessThan(u8, item.fstype, old.fstype))))) {
                    old.display_mountpoint = item.display_mountpoint;
                    old.fstype = item.fstype;
                }
                old.from_container_catalog = old.from_container_catalog or item.from_container_catalog;
                merged = true;
                break;
            }
        }
        if (!merged) try result.append(a, item);
    }
    if (include.len == 0) std.mem.sort(SelectedMount, result.items, {}, earlier);
    const owned = try result.toOwnedSlice(a);
    const labels = try explicit.toOwnedSlice(a);
    return .{ .arena = arena, .items = owned, .explicit_mountpoints = labels };
}
/// Sums each selected physical identity once.
pub fn diskInfoWithEnv(a: std.mem.Allocator, include: []const u8, env: DiskEnv) !common.DiskInfo {
    var selected = try selectMounts(a, include, env);
    defer selected.deinit();
    var total: common.DiskInfo = .{};
    for (selected.items) |m| {
        total.total +|= m.usage.total;
        total.used +|= m.usage.used;
    }
    return total;
}
/// Returns owned monitoring labels, with filesystem names only in default mode.
pub fn monitoringDiskListWithEnv(a: std.mem.Allocator, include: []const u8, env: DiskEnv) ![]const []const u8 {
    var selected = try selectMounts(a, include, env);
    defer selected.deinit();
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |s| a.free(s);
        out.deinit(a);
    }
    if (include.len != 0) {
        for (selected.explicit_mountpoints) |path| {
            try out.ensureUnusedCapacity(a, 1);
            out.appendAssumeCapacity(try a.dupe(u8, path));
        }
    } else {
        for (selected.items) |m| {
            try out.ensureUnusedCapacity(a, 1);
            out.appendAssumeCapacity(try std.fmt.allocPrint(a, "{s} ({s})", .{ m.display_mountpoint, m.fstype }));
        }
    }
    return out.toOwnedSlice(a);
}
/// Returns owned real paths and filesystem types, tolerating nonallocation failures.
pub fn diskListWithEnv(a: std.mem.Allocator, env: DiskEnv) ![]common.DiskMount {
    var selected = selectMounts(a, "", env) catch |err| {
        if (err == error.OutOfMemory) return err;
        return a.alloc(common.DiskMount, 0);
    };
    defer selected.deinit();
    var out: std.ArrayList(common.DiskMount) = .empty;
    errdefer {
        for (out.items) |m| {
            a.free(m.mountpoint);
            a.free(m.fstype);
        }
        out.deinit(a);
    }
    for (selected.items) |m| {
        try out.ensureUnusedCapacity(a, 1);
        const path = try a.dupe(u8, m.display_mountpoint);
        errdefer a.free(path);
        out.appendAssumeCapacity(.{ .mountpoint = path, .fstype = try a.dupe(u8, m.fstype) });
    }
    return out.toOwnedSlice(a);
}
/// Zero-heap cache keyed by full filter length, hash, and bounded prefix.
pub const DiskCache = struct {
    populated: bool = false,
    key_len: usize = 0,
    key_hash: u64 = 0,
    key_prefix: [256]u8 = @splat(0),
    value: common.DiskInfo = .{},
    collected_ms: i64 = 0,
};
/// Refreshes atomically after success; failed collections leave the cache intact.
pub fn cachedDiskInfoWithEnv(cache: *DiskCache, a: std.mem.Allocator, include: []const u8, now_ms: i64, env: DiskEnv) !common.DiskInfo {
    const hash = std.hash.Wyhash.hash(0, include);
    const prefix = include[0..@min(include.len, 256)];
    if (cache.populated and cache.key_len == include.len and cache.key_hash == hash and eq(u8, cache.key_prefix[0..prefix.len], prefix) and bsd.cacheFresh(now_ms, cache.collected_ms, 30_000)) return cache.value;
    const value = try diskInfoWithEnv(a, include, env);
    cache.* = .{ .populated = true, .key_len = include.len, .key_hash = hash, .value = value, .collected_ms = now_ms };
    @memcpy(cache.key_prefix[0..prefix.len], prefix);
    return value;
}
var cache_mutex: compat.Mutex = .{};
var global_cache: DiskCache = .{};
/// Collects or reuses disk totals under the process-wide cache mutex.
pub fn cachedDiskInfo(a: std.mem.Allocator, include: []const u8) !common.DiskInfo {
    cache_mutex.lock();
    defer cache_mutex.unlock();
    return cachedDiskInfoWithEnv(&global_cache, a, include, compat.monotonicMilliTimestamp(), productionEnv());
}
const DarwinStatfs = extern struct {
    f_bsize: u32,
    f_iosize: i32,
    f_blocks: u64,
    f_bfree: u64,
    f_bavail: u64,
    f_files: u64,
    f_ffree: u64,
    f_fsid: [2]i32,
    f_owner: u32,
    f_type: u32,
    f_flags: u32,
    f_fssubtype: u32,
    f_fstypename: [16]u8,
    f_mntonname: [1024]u8,
    f_mntfromname: [1024]u8,
    f_flags_ext: u32,
    reserved: [7]u32,
};
comptime {
    std.debug.assert(@sizeOf(DarwinStatfs) == 2168);
    for (.{ .{ "f_blocks", 8 }, .{ "f_fsid", 48 }, .{ "f_fstypename", 72 }, .{ "f_mntonname", 88 }, .{ "f_mntfromname", 1112 }, .{ "f_flags_ext", 2136 } }) |field| std.debug.assert(@offsetOf(DarwinStatfs, field[0]) == field[1]);
}
extern "c" fn @"getfsstat$INODE64"(?[*]DarwinStatfs, c_int, c_int) c_int;
extern "c" fn getfsstat(?[*]DarwinStatfs, c_int, c_int) c_int;
extern "c" fn @"statfs$INODE64"([*:0]const u8, *DarwinStatfs) c_int;
extern "c" fn statfs([*:0]const u8, *DarwinStatfs) c_int;
fn nativeMount(a: std.mem.Allocator, s: DarwinStatfs) !MountStat {
    return .{ .mountpoint = try a.dupe(u8, std.mem.sliceTo(&s.f_mntonname, 0)), .device = try a.dupe(u8, std.mem.sliceTo(&s.f_mntfromname, 0)), .fstype = try a.dupe(u8, std.mem.sliceTo(&s.f_fstypename, 0)), .total_bytes = s.f_blocks *| s.f_bsize, .free_bytes = s.f_bfree *| s.f_bsize, .is_local = s.f_flags & 0x1000 != 0 };
}
fn nativeList(_: ?*const anyopaque, a: std.mem.Allocator) ![]const MountStat {
    if (builtin.os.tag != .macos) return error.UnsupportedPlatform;
    const call = if (builtin.cpu.arch == .x86_64) @"getfsstat$INODE64" else getfsstat;
    const count = call(null, 0, 2);
    if (count < 0) return error.GetfsstatFailed;
    const raw = try a.alloc(DarwinStatfs, @as(usize, @intCast(count)) + 16);
    defer a.free(raw);
    const buf_bytes = std.math.cast(c_int, raw.len * @sizeOf(DarwinStatfs)) orelse return error.GetfsstatFailed;
    const n = call(raw.ptr, buf_bytes, 2);
    if (n < 0) return error.GetfsstatFailed;
    if (@as(usize, @intCast(n)) > raw.len) return error.GetfsstatFailed;
    const out = try a.alloc(MountStat, @intCast(n));
    for (out, raw[0..out.len]) |*m, s| m.* = try nativeMount(a, s);
    return out;
}
fn nativeStat(_: ?*const anyopaque, a: std.mem.Allocator, path: []const u8) !MountStat {
    if (builtin.os.tag != .macos) return error.UnsupportedPlatform;
    const name = try a.dupeZ(u8, path);
    defer a.free(name);
    var s: DarwinStatfs = undefined;
    const rc = if (builtin.cpu.arch == .x86_64) @"statfs$INODE64"(name.ptr, &s) else statfs(name.ptr, &s);
    if (rc != 0) return error.StatfsFailed;
    return nativeMount(a, s);
}
fn nativePlist(_: ?*const anyopaque, a: std.mem.Allocator) ![]const u8 {
    return bsd.commandOutput(a, &.{ "/usr/sbin/diskutil", "apfs", "list", "-plist" });
}
fn nativeLog(_: ?*const anyopaque, message: []const u8) void {
    debug.log("darwin disks: {s}", .{message});
}
/// Constructs native callbacks only when production collection is requested.
pub fn productionEnv() DiskEnv {
    return .{ .list_mounts_fn = nativeList, .stat_mount_fn = nativeStat, .apfs_plist_fn = nativePlist, .log_fn = nativeLog };
}
