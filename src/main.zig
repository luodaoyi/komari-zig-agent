//! Agent entry point and reporting coordination.
const std = @import("std");
const config = @import("config.zig");
const autodiscovery = @import("protocol/autodiscovery.zig");
const basic_info = @import("protocol/basic_info.zig");
const basic_info_flow = @import("basic_info_flow.zig");
const debug = @import("debug");
const common = @import("platform/common.zig");
const provider = @import("platform/provider.zig");
const ip = @import("protocol/ip.zig");
const netstatic = @import("report_netstatic");
const net = @import("net");
const ping = @import("protocol/ping.zig");
const smokeping = @import("protocol/smokeping.zig");
const report_ws = @import("protocol/report_ws.zig");
const report_timing = @import("protocol/report_timing.zig");
const v2_state = @import("protocol/v2_state.zig");
const update = @import("update.zig");
const version = @import("version.zig");
const builtin = @import("builtin");
const build_options = @import("build_options");
const compat = @import("compat");
const runtime = @import("runtime");
const thread_stacks = @import("thread_stacks.zig");

/// Agent entrypoint that wires config, reporting, updates, and shutdown.
pub const std_options: std.Options = .{
    .enable_segfault_handler = build_options.crash_trace,
    .unexpected_error_tracing = false,
};

var shutdown_requested = std.atomic.Value(bool).init(false);
var netstatic_active = std.atomic.Value(bool).init(false);

pub fn main(init: std.process.Init.Minimal) !void {
    runAgent(init) catch |err| switch (err) {
        error.ShutdownRequested => {},
        else => return err,
    };
}

fn runAgent(init: std.process.Init.Minimal) !void {
    runtime.init(init);
    const allocator = std.heap.page_allocator;
    var config_arena = std.heap.ArenaAllocator.init(allocator);
    // Detached workers can still hold config slices until the process exits.
    var config_shared_with_workers = false;
    defer if (!config_shared_with_workers) config_arena.deinit();
    const config_allocator = config_arena.allocator();
    try compat.initShutdownSignal();
    net.setShutdownWakeup(compat.shutdownReadFd(), compat.isShutdownRequested);
    installSignalHandlers();

    var args_iter = try std.process.Args.Iterator.initAllocator(init.args, config_allocator);
    defer args_iter.deinit();
    var args_list: std.ArrayList([]const u8) = .empty;
    while (args_iter.next()) |arg| try args_list.append(config_allocator, arg);
    const args = try args_list.toOwnedSlice(config_allocator);

    if (try runPingDiagnostic(allocator, args)) return;
    if (try smokeping.runCliDiagnostic(allocator, args)) return;

    var cfg = try config.parseArgs(config_allocator, args);
    try cfg.loadEnv(config_allocator);
    if (cfg.config_file.len != 0) try cfg.loadJsonFile(config_allocator, cfg.config_file);
    try cfg.normalize();
    v2_state.initRequestedProtocolVersion(cfg.protocol_version);
    v2_state.resetConnectionProtocolVersion();
    debug.setEnabled(cfg.debug_log);

    if (cfg.command == .list_disk) {
        const disks = try provider.diskList(allocator);
        defer freeDiskMounts(allocator, disks);
        var stdout_buf: [4096]u8 = undefined;
        var stdout = compat.fileWriter(std.Io.File.stdout(), &stdout_buf);
        defer stdout.flush() catch {};
        try stdout.writeAll("All Disk Partitions:\n");
        try stdout.writeAll("Mountpoint\tFstype\n");
        for (disks) |disk| {
            try stdout.print("{s}\t{s}\n", .{ disk.mountpoint, disk.fstype });
        }
        const monitoring = try provider.monitoringDiskListWithOptions(allocator, .{ .include_mountpoints = cfg.include_mountpoints, .zfs_pools = cfg.zfs_pools });
        defer freeStringSlice(allocator, monitoring);
        try printStringList(&stdout, "Monitoring Mountpoints", monitoring);
        return;
    }

    if (cfg.command == .check_mem) {
        var stdout_buf: [4096]u8 = undefined;
        var stdout = compat.fileWriter(std.Io.File.stdout(), &stdout_buf);
        defer stdout.flush() catch {};
        try provider.printMemoryCheck(allocator, &stdout, cfg.memory_include_cache, cfg.memory_report_raw_used);
        return;
    }

    if (cfg.command == .socket_timeout_smoke) {
        try net.socketTimeoutSmoke(30_000);
        return;
    }

    if (cfg.show_warning) return;

    try update.recoverPendingUpdate(allocator);
    autodiscovery.applyExistingToken(config_allocator, &cfg) catch |err| {
        if (compat.isShutdownRequested()) return error.ShutdownRequested;
        return err;
    };

    var stdout_buf: [4096]u8 = undefined;
    var stdout = compat.fileWriter(std.Io.File.stdout(), &stdout_buf);
    defer stdout.flush() catch {};
    try stdout.print("Komari Agent {s}\nGithub Repo: {s}\n", .{ version.current, update.repo });

    if (cfg.endpoint.len == 0 or cfg.token.len == 0) {
        try stdout.writeAll("Usage: komari-agent --endpoint <url> --token <token>\n");
        return;
    }

    defer if (netstatic_active.load(.acquire)) netstatic.stop() catch |err| {
        std.log.warn("Failed to save netstatic state at shutdown: {s}", .{@errorName(err)});
    };
    if (cfg.month_rotate != 0) {
        const nics = listMonitoringInterfaces(allocator, cfg) catch |err| blk: {
            try stdout.print("Failed to list netstatic interfaces: {s}\n", .{@errorName(err)});
            break :blk &.{};
        };
        defer freeStringSlice(allocator, nics);
        if (netstatic.startOrContinueWithConfig(.{ .nics = nics, .host_proc = cfg.host_proc })) |_| {
            netstatic_active.store(true, .release);
            netstatic.save() catch |err|
                try stdout.print("Failed to save netstatic state: {s}\n", .{@errorName(err)});
        } else |err| {
            try stdout.print("Failed to start netstatic monitoring: {s}; existing state file was not modified\n", .{@errorName(err)});
        }
    }

    if (!cfg.disable_auto_update) {
        const has_pending_update = update.hasPendingUpdate(allocator);
        const update_policy = update.startupUpdatePolicy(has_pending_update);
        // The pending marker is cleared later from the report loop after the new
        // binary successfully uploads a normal report. Do not gate the background
        // updater on this marker, or the node gets stranded on its first updated
        // version until an operator manually restarts it.
        if (update_policy.run_startup_check) {
            update.checkAndUpdate(allocator, cfg) catch |err| {
                if (err == error.ShutdownRequested or compat.isShutdownRequested()) {
                    return error.ShutdownRequested;
                }
                try stdout.print("Auto update check failed: {s}\n", .{@errorName(err)});
            };
        }
        if (update_policy.start_background_loop) {
            config_shared_with_workers = true;
            update.startBackground(allocator, cfg);
        }
    }

    printMonitoringLists(allocator, cfg) catch {};

    if (shutdown_requested.load(.acquire)) return;
    const initial_outcome = try runForegroundBasicInfoUpload(allocator, cfg, false, .startup);
    const startup_outcome = try refreshAutoDiscoveryAfterUnauthorized(
        config_allocator,
        &cfg,
        allocator,
        initial_outcome,
    );
    if (shutdown_requested.load(.acquire)) return;
    config_shared_with_workers = true;
    startBasicInfoLoop(allocator, cfg, basic_info_flow.shouldStartBackgroundLoopImmediately(startup_outcome));
    smokeping.startBackground(allocator, cfg);

    if (shutdown_requested.load(.acquire)) return;

    while (!shutdown_requested.load(.acquire)) {
        report_ws.loop(allocator, cfg, &shutdown_requested) catch |err| {
            if (err == error.ShutdownRequested) break;
            try stdout.print("Report websocket exited: {s}\n", .{@errorName(err)});
        };
        if (shutdown_requested.load(.acquire)) break;
        _ = try runForegroundBasicInfoUpload(allocator, cfg, false, .websocket_reconnect);
    }
    try stdout.writeAll("shutting down gracefully...\n");
}

fn refreshAutoDiscoveryAfterUnauthorized(
    config_allocator: std.mem.Allocator,
    cfg: *config.Config,
    allocator: std.mem.Allocator,
    outcome: basic_info_flow.ForegroundUploadOutcome,
) !basic_info_flow.ForegroundUploadOutcome {
    if (compat.isShutdownRequested()) return error.ShutdownRequested;
    const err = switch (outcome) {
        .failure => |e| e,
        else => return outcome,
    };
    if (err != error.HttpUnauthorized) return outcome;
    if (cfg.auto_discovery_key.len == 0) return outcome;
    debug.log("basic info unauthorized with auto-discovery; invalidating cached token", .{});
    autodiscovery.invalidateAndRegister(config_allocator, cfg) catch |register_err| {
        if (compat.isShutdownRequested()) return error.ShutdownRequested;
        return register_err;
    };
    return try runForegroundBasicInfoUpload(allocator, cfg.*, false, .startup);
}

fn runPingDiagnostic(allocator: std.mem.Allocator, args: []const []const u8) !bool {
    if (args.len < 4 or !std.mem.eql(u8, args[1], "ping-test")) return false;
    const custom_dns = if (args.len >= 5) args[4] else "";
    const icmp_mode = if (args.len >= 6) args[5] else "";
    const value = ping.measureDiagnostic(allocator, args[2], args[3], custom_dns, icmp_mode);
    var stdout_buf: [256]u8 = undefined;
    var stdout = compat.fileWriter(std.Io.File.stdout(), &stdout_buf);
    defer stdout.flush() catch {};
    try stdout.print("{d}\n", .{value});
    return true;
}

fn installSignalHandlers() void {
    if (builtin.os.tag == .windows) return;
    const action = std.posix.Sigaction{
        .handler = .{ .handler = handleSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.INT, &action, null);
    std.posix.sigaction(std.posix.SIG.TERM, &action, null);
}

fn handleSignal(_: std.posix.SIG) callconv(.c) void {
    shutdown_requested.store(true, .release);
    compat.notifyShutdownFromSignal();
}

fn listMonitoringInterfaces(
    allocator: std.mem.Allocator,
    cfg: config.Config,
) ![]const []const u8 {
    if (builtin.os.tag == .linux and cfg.host_proc.len != 0) {
        return netstatic.listProcNics(allocator, cfg.host_proc, cfg.include_nics, cfg.exclude_nics);
    }
    return provider.interfaceList(allocator, cfg.include_nics, cfg.exclude_nics);
}

fn printMonitoringLists(allocator: std.mem.Allocator, cfg: config.Config) !void {
    var stdout_buf: [4096]u8 = undefined;
    var stdout = compat.fileWriter(std.Io.File.stdout(), &stdout_buf);
    defer stdout.flush() catch {};
    const disks = try provider.monitoringDiskListWithOptions(allocator, .{ .include_mountpoints = cfg.include_mountpoints, .zfs_pools = cfg.zfs_pools });
    defer freeStringSlice(allocator, disks);
    try printStringList(&stdout, "Monitoring Mountpoints", disks);
    const nics = try listMonitoringInterfaces(allocator, cfg);
    defer freeStringSlice(allocator, nics);
    try printStringList(&stdout, "Monitoring Interfaces", nics);
}

fn printStringList(writer: anytype, label: []const u8, values: []const []const u8) !void {
    try writer.print("{s}: [", .{label});
    for (values, 0..) |value, i| {
        if (i != 0) try writer.writeAll(" ");
        try writer.print("{s}", .{value});
    }
    try writer.writeAll("]\n");
}

fn freeDiskMounts(allocator: std.mem.Allocator, disks: []common.DiskMount) void {
    for (disks) |disk| {
        allocator.free(disk.mountpoint);
        allocator.free(disk.fstype);
    }
    allocator.free(disks);
}

fn freeStringSlice(allocator: std.mem.Allocator, values: []const []const u8) void {
    for (values) |value| allocator.free(value);
    allocator.free(values);
}

fn uploadBasicInfoOnce(allocator: std.mem.Allocator, cfg: config.Config, allow_external_ip_lookup: bool) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var stdout_buf: [4096]u8 = undefined;
    var stdout = compat.fileWriter(std.Io.File.stdout(), &stdout_buf);
    defer stdout.flush() catch {};
    debug.log("starting basic info collection (allow_external_ip_lookup={})", .{allow_external_ip_lookup});
    var info = try provider.basicInfoWithOptions(scratch, .{
        .include_mountpoints = cfg.include_mountpoints,
        .zfs_pools = cfg.zfs_pools,
        .host_proc = cfg.host_proc,
        .memory_include_cache = cfg.memory_include_cache,
        .memory_report_raw_used = cfg.memory_report_raw_used,
    });
    debug.log("basic info collected: local_ipv4={s} local_ipv6={s}", .{ info.ipv4, info.ipv6 });
    try applyIpConfig(scratch, cfg, &info, allow_external_ip_lookup);
    if (basic_info_flow.shouldDeferForPublicIPv4(
        allow_external_ip_lookup,
        cfg.get_ip_addr_from_nic,
        cfg.custom_ipv4,
        ip.isPubliclyRoutableIPv4(info.ipv4),
    )) {
        debug.log("deferring foreground basic info upload until public IP refresh because IPv4 is not publicly routable: {s}", .{info.ipv4});
        return error.BasicInfoDeferredUntilPublicIp;
    }
    const info_json = try basic_info.allocBasicInfoJson(scratch, info, true, true);
    try stdout.print("Basic info ready: {d} bytes\n", .{info_json.len});
    debug.log("basic info prepared: upload_bytes={d} final_ipv4={s} final_ipv6={s}", .{ info_json.len, info.ipv4, info.ipv6 });
    try basic_info.uploadPrepared(scratch, cfg, info, info_json);
}

fn runForegroundBasicInfoUpload(
    allocator: std.mem.Allocator,
    cfg: config.Config,
    allow_external_ip_lookup: bool,
    context: basic_info_flow.UploadContext,
) !basic_info_flow.ForegroundUploadOutcome {
    if (compat.isShutdownRequested()) return error.ShutdownRequested;
    var stdout_buf: [4096]u8 = undefined;
    var stdout = compat.fileWriter(std.Io.File.stdout(), &stdout_buf);
    defer stdout.flush() catch {};

    const upload_result = uploadBasicInfoOnce(allocator, cfg, allow_external_ip_lookup);
    if (compat.isShutdownRequested()) return error.ShutdownRequested;
    const outcome = try basic_info_flow.handleForegroundUploadResult(&stdout, context, upload_result);
    switch (outcome) {
        .success => debug.log("basic info upload finished successfully during {s}", .{basic_info_flow.contextLabel(context)}),
        .deferred => debug.log("basic info upload deferred during {s}", .{basic_info_flow.contextLabel(context)}),
        .failure => |err| debug.log("basic info upload failed during {s}: {s}", .{ basic_info_flow.contextLabel(context), @errorName(err) }),
    }
    return outcome;
}

fn startBasicInfoLoop(allocator: std.mem.Allocator, cfg: config.Config, start_immediately: bool) void {
    const thread = std.Thread.spawn(.{ .stack_size = thread_stacks.tls_worker_stack_size }, basicInfoLoop, .{ allocator, cfg, start_immediately }) catch return;
    thread.detach();
}

fn basicInfoLoop(allocator: std.mem.Allocator, cfg: config.Config, start_immediately: bool) void {
    const mins = report_timing.basicInfoIntervalMinutes(cfg.info_report_interval);
    var first = true;
    while (!shutdown_requested.load(.acquire)) {
        if (!start_immediately or !first) {
            if (compat.waitShutdownMs(mins *| (60 * std.time.ms_per_s))) return;
        }
        if (shutdown_requested.load(.acquire)) return;
        first = false;
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const scratch = arena.allocator();
        var info = provider.basicInfoWithOptions(scratch, .{
            .include_mountpoints = cfg.include_mountpoints,
            .zfs_pools = cfg.zfs_pools,
            .host_proc = cfg.host_proc,
            .memory_include_cache = cfg.memory_include_cache,
            .memory_report_raw_used = cfg.memory_report_raw_used,
        }) catch {
            continue;
        };
        applyIpConfig(scratch, cfg, &info, true) catch {};
        basic_info.upload(scratch, cfg, info) catch |err| {
            if (compat.isShutdownRequested()) return;
            debug.log("background basic info upload failed: {s}", .{@errorName(err)});
        };
    }
}

fn applyIpConfig(allocator: std.mem.Allocator, cfg: config.Config, info: *common.BasicInfo, allow_external_ip_lookup: bool) !void {
    if (cfg.get_ip_addr_from_nic) {
        const local = try provider.localIpFromInterfaces(allocator, cfg.include_nics, cfg.exclude_nics);
        if (local.ipv4.len != 0 or local.ipv6.len != 0) {
            info.ipv4 = local.ipv4;
            info.ipv6 = local.ipv6;
            debug.log("using interface IPs from config override: ipv4={s} ipv6={s}", .{ info.ipv4, info.ipv6 });
            return;
        }
    }

    if (cfg.custom_ipv4.len != 0) {
        info.ipv4 = cfg.custom_ipv4;
        debug.log("using custom IPv4 override: {s}", .{info.ipv4});
    } else if (ip.shouldLookupExternalAddress(info.ipv4, cfg.custom_ipv4, allow_external_ip_lookup)) {
        debug.log("probing public IPv4 (current={s})", .{info.ipv4});
        info.ipv4 = try ip.getIPv4Address(allocator, cfg);
        debug.log("public IPv4 probe result: {s}", .{info.ipv4});
    } else if (!allow_external_ip_lookup and info.ipv4.len == 0) {
        debug.log("skipping public IPv4 lookup during synchronous startup upload", .{});
    }

    if (cfg.custom_ipv6.len != 0) {
        info.ipv6 = cfg.custom_ipv6;
        debug.log("using custom IPv6 override: {s}", .{info.ipv6});
    } else if (ip.shouldLookupExternalAddress(info.ipv6, cfg.custom_ipv6, allow_external_ip_lookup)) {
        if (!provider.canProbeIpv6(allocator, cfg.include_nics, cfg.exclude_nics)) {
            debug.log("skipping public IPv6 lookup because no usable IPv6 route was detected", .{});
        } else {
            debug.log("probing public IPv6 (current={s})", .{info.ipv6});
            info.ipv6 = try ip.getIPv6Address(allocator, cfg);
            debug.log("public IPv6 probe result: {s}", .{info.ipv6});
        }
    } else if (!allow_external_ip_lookup and info.ipv6.len == 0) {
        debug.log("skipping public IPv6 lookup during synchronous startup upload", .{});
    }
}
