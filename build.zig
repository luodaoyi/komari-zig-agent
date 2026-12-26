//! Build configuration and unit-test registration.
const std = @import("std");

/// Configures the executable and platform test suites.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const version = b.option([]const u8, "version", "agent version") orelse "0.0.1";
    const coverage = b.option(bool, "coverage", "Run tests through kcov") orelse false;
    const coverage_all = b.option(bool, "coverage-all", "Run all Linux unit tests through kcov") orelse false;
    const coverage_dir = b.option([]const u8, "coverage-dir", "kcov output directory") orelse "zig-out/coverage";
    const crash_trace = b.option(bool, "crash-trace", "Keep debug symbols, unwind tables, and crash stack traces") orelse (optimize == .Debug);
    const enable_crash_trace = crash_trace and !(target.result.os.tag == .freebsd and target.result.cpu.arch == .x86);
    const crash_trace_options: CrashTraceOptions = .{
        .strip = !enable_crash_trace,
        .unwind_tables = if (enable_crash_trace) std.builtin.UnwindTables.sync else std.builtin.UnwindTables.none,
        .omit_frame_pointer = !enable_crash_trace,
        .error_tracing = enable_crash_trace,
    };

    const opts = b.addOptions();
    opts.addOption([]const u8, "version", version);
    opts.addOption(bool, "crash_trace", enable_crash_trace);
    const runtime_module = b.createModule(.{
        .root_source_file = b.path("src/runtime.zig"),
        .target = target,
        .optimize = optimize,
    });
    const compat_module = b.createModule(.{
        .root_source_file = b.path("src/compat.zig"),
        .target = target,
        .optimize = optimize,
    });
    compat_module.addImport("runtime", runtime_module);
    const net_module = b.createModule(.{
        .root_source_file = b.path("src/net.zig"),
        .target = target,
        .optimize = optimize,
    });
    const debug_module = b.createModule(.{
        .root_source_file = b.path("src/protocol/debug.zig"),
        .target = target,
        .optimize = optimize,
    });
    const zigpty_module = createZigptyModule(b, target, optimize, null);
    const exe_zigpty_module = createZigptyModule(b, target, optimize, crash_trace_options);

    const exe_runtime = createExeModule(b, "src/runtime.zig", target, optimize, crash_trace_options);
    const exe_compat = createExeModule(b, "src/compat.zig", target, optimize, crash_trace_options);
    exe_compat.addImport("runtime", exe_runtime);
    const exe_net = createExeModule(b, "src/net.zig", target, optimize, crash_trace_options);
    const exe_debug = createExeModule(b, "src/protocol/debug.zig", target, optimize, crash_trace_options);

    const exe = b.addExecutable(.{
        .name = "komari-agent",
        .root_module = createExeModule(b, "src/main.zig", target, optimize, crash_trace_options),
    });
    exe.root_module.addOptions("build_options", opts);
    exe.root_module.addImport("runtime", exe_runtime);
    if (exe_zigpty_module) |mod| exe.root_module.addImport("zigpty", mod);
    addCompatImports(exe.root_module, exe_compat, exe_net);
    exe.root_module.addImport("debug", exe_debug);
    if (target.result.os.tag == .linux or target.result.os.tag == .freebsd or target.result.os.tag == .macos) {
        exe.root_module.linkSystemLibrary("c", .{});
    }
    linkPtyUtilIfNeeded(exe.root_module, target);
    if (target.result.os.tag == .windows) {
        exe.root_module.linkSystemLibrary("advapi32", .{});
        exe.root_module.linkSystemLibrary("iphlpapi", .{});
    }
    const exe_idna = createExeModule(b, "src/idna.zig", target, optimize, crash_trace_options);
    const exe_dns = createExeModule(b, "src/dns.zig", target, optimize, crash_trace_options);
    addCompatImports(exe_dns, exe_compat, exe_net);
    exe.root_module.addImport("idna", exe_idna);
    exe.root_module.addImport("dns", exe_dns);
    const exe_report_netstatic = createExeModule(b, "src/report/netstatic.zig", target, optimize, crash_trace_options);
    addCompatImports(exe_report_netstatic, exe_compat, exe_net);
    exe.root_module.addImport("report_netstatic", exe_report_netstatic);
    b.installArtifact(exe);

    const version_module = b.createModule(.{
        .root_source_file = b.path("src/version.zig"),
        .target = target,
        .optimize = optimize,
    });
    version_module.addOptions("build_options", opts);

    const test_step = b.step("test", "Run unit tests");
    const fake_zpool = b.addExecutable(.{
        .name = "fake_zpool",
        .root_module = b.createModule(.{ .root_source_file = b.path("test/fixtures/fake_zpool.zig"), .target = target, .optimize = optimize }),
    });
    if (target.result.os.tag != .windows) fake_zpool.root_module.link_libc = true;
    const test_paths = [_][]const u8{
        "test/zfs_test.zig",
        "test/bootstrap_test.zig",
        "test/config_test.zig",
        "test/protocol_json_test.zig",
        "src/autodiscovery_test.zig",
        "test/http_test.zig",
        "test/net_http_update_coverage_test.zig",
        "test/dns_idna_test.zig",
        "test/basic_info_flow_test.zig",
        "test/linux_basic_info_test.zig",
        "test/linux_collector_coverage_test.zig",
        "test/freebsd_basic_info_test.zig",
        "test/freebsd_collector_coverage_test.zig",
        "test/darwin_basic_info_test.zig",
        "test/darwin_disk_test.zig",
        "src/platform/gpu.zig",
        "test/windows_provider_test.zig",
        "test/disk_filter_test.zig",
        "test/disk_total_eval_test.zig",
        "test/network_filter_test.zig",
        "test/cpu_proc_test.zig",
        "test/task_test.zig",
        "test/ping_test.zig",
        "test/ping_loopback_test.zig",
        "test/windows_process_test.zig",
        "test/ip_extract_test.zig",
        "test/coverage_test.zig",
        "src/terminal_test.zig",
        "src/terminal_session_test.zig",
        "test/ws_message_test.zig",
        "test/v2_state_test.zig",
        "test/ws_client_test.zig",
        "test/raw_conn_test.zig",
        "test/raw_errno_test.zig",
        "test/thread_stack_test.zig",
        "test/report_interval_test.zig",
        "test/netstatic_test.zig",
        "test/netstatic_concurrency_test.zig",
        "test/update_test.zig",
    };
    for (test_paths) |test_path| {
        addTest(b, test_step, test_path, target, optimize, opts, version_module, compat_module, net_module, debug_module, zigpty_module, coverage, coverage_all, coverage_dir, fake_zpool.getEmittedBin());
    }
    addStandaloneV2Test(b, test_step, "basic_info_v2_test.zig", target, optimize, opts, runtime_module, compat_module, net_module, debug_module, zigpty_module, coverage, coverage_all, coverage_dir);
    addStandaloneV2Test(b, test_step, "report_ws_v2_test.zig", target, optimize, opts, runtime_module, compat_module, net_module, debug_module, zigpty_module, coverage, coverage_all, coverage_dir);
    addStandaloneV2Test(b, test_step, "src/report_ws_v2_dispatch_test.zig", target, optimize, opts, runtime_module, compat_module, net_module, debug_module, zigpty_module, coverage, coverage_all, coverage_dir);
    addStandaloneV2Test(b, test_step, "src/smokeping_test.zig", target, optimize, opts, runtime_module, compat_module, net_module, debug_module, zigpty_module, coverage, coverage_all, coverage_dir);
}

const CrashTraceOptions = struct {
    strip: bool,
    unwind_tables: std.builtin.UnwindTables,
    omit_frame_pointer: bool,
    error_tracing: bool,
};

fn createExeModule(
    b: *std.Build,
    path: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    crash_trace_options: CrashTraceOptions,
) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path(path),
        .target = target,
        .optimize = optimize,
        .strip = crash_trace_options.strip,
        .unwind_tables = crash_trace_options.unwind_tables,
        .omit_frame_pointer = crash_trace_options.omit_frame_pointer,
        .error_tracing = crash_trace_options.error_tracing,
    });
}

fn addCompatImports(module: *std.Build.Module, compat_module: *std.Build.Module, net_module: *std.Build.Module) void {
    module.addImport("compat", compat_module);
    module.addImport("net", net_module);
}

fn addTest(
    b: *std.Build,
    test_step: *std.Build.Step,
    path: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    opts: *std.Build.Step.Options,
    version_module: *std.Build.Module,
    compat_module: *std.Build.Module,
    net_module: *std.Build.Module,
    debug_module: *std.Build.Module,
    zigpty_module: ?*std.Build.Module,
    coverage: bool,
    coverage_all: bool,
    coverage_dir: []const u8,
    fake_zpool_bin: std.Build.LazyPath,
) void {
    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path(path),
            .target = target,
            .optimize = optimize,
        }),
    });
    const zfs_options = b.addOptions();
    zfs_options.addOptionPath("fake_zpool_bin", fake_zpool_bin);
    tests.root_module.addOptions("zfs_test_options", zfs_options);
    tests.root_module.addOptions("build_options", opts);
    if (zigpty_module) |mod| tests.root_module.addImport("zigpty", mod);
    addCompatImports(tests.root_module, compat_module, net_module);
    tests.root_module.addImport("debug", debug_module);
    // Match the shipped binaries, which always link libc. Without this the suite runs
    // with `builtin.link_libc == false`, where `std.posix.errno` resolves to the
    // correct `std.os.linux.errno` and whole classes of libc-dependent bugs (see
    // test/raw_errno_test.zig) become invisible to the tests.
    if (target.result.os.tag != .windows) {
        tests.root_module.link_libc = true;
    }
    linkPtyUtilIfNeeded(tests.root_module, target);
    const report_netstatic = b.createModule(.{
        .root_source_file = b.path("src/report/netstatic.zig"),
        .target = target,
        .optimize = optimize,
    });
    addCompatImports(report_netstatic, compat_module, net_module);
    const platform_windows_gpu_idd = b.createModule(.{
        .root_source_file = b.path("src/platform/windows_gpu_idd.zig"),
        .target = target,
        .optimize = optimize,
    });
    tests.root_module.addImport("platform_windows_gpu_idd", platform_windows_gpu_idd);
    if (target.result.os.tag == .windows) {
        tests.root_module.linkSystemLibrary("advapi32", .{});
        tests.root_module.linkSystemLibrary("iphlpapi", .{});
        const platform_windows = b.createModule(.{
            .root_source_file = b.path("src/platform/windows.zig"),
            .target = target,
            .optimize = optimize,
        });
        addCompatImports(platform_windows, compat_module, net_module);
        platform_windows.addImport("debug", debug_module);
        platform_windows.addImport("report_netstatic", report_netstatic);
        platform_windows.addImport("windows_gpu_idd.zig", platform_windows_gpu_idd);
        tests.root_module.addImport("platform_windows", platform_windows);

        const platform_provider = b.createModule(.{
            .root_source_file = b.path("src/platform/provider.zig"),
            .target = target,
            .optimize = optimize,
        });
        addCompatImports(platform_provider, compat_module, net_module);
        platform_provider.addImport("debug", debug_module);
        platform_provider.addImport("report_netstatic", report_netstatic);
        tests.root_module.addImport("platform_provider", platform_provider);

        // Route shared files to a single module when testing both entry points.
        platform_provider.addImport("windows.zig", platform_windows);
        for ([_][]const u8{ "common.zig", "gpu.zig" }) |file| {
            const shared = b.createModule(.{
                .root_source_file = b.path(b.fmt("src/platform/{s}", .{file})),
                .target = target,
                .optimize = optimize,
            });
            shared.addImport("compat", compat_module);
            platform_windows.addImport(file, shared);
            platform_provider.addImport(file, shared);
            if (std.mem.eql(u8, file, "gpu.zig")) platform_windows_gpu_idd.addImport(file, shared);
        }
    }
    tests.root_module.addImport("version", version_module);
    tests.root_module.addImport("thread_stacks", b.createModule(.{
        .root_source_file = b.path("src/thread_stacks.zig"),
        .target = target,
        .optimize = optimize,
    }));
    const config_module = b.createModule(.{
        .root_source_file = b.path("src/config.zig"),
        .target = target,
        .optimize = optimize,
    });
    config_module.addImport("compat", compat_module);
    tests.root_module.addImport("config", config_module);
    tests.root_module.addImport("protocol_types", b.createModule(.{
        .root_source_file = b.path("src/protocol/types.zig"),
        .target = target,
        .optimize = optimize,
    }));
    const idna_module = b.createModule(.{
        .root_source_file = b.path("src/idna.zig"),
        .target = target,
        .optimize = optimize,
    });
    const dns_module = b.createModule(.{
        .root_source_file = b.path("src/dns.zig"),
        .target = target,
        .optimize = optimize,
    });
    addCompatImports(dns_module, compat_module, net_module);
    const protocol_http = b.createModule(.{
        .root_source_file = b.path("src/protocol/http.zig"),
        .target = target,
        .optimize = optimize,
    });
    addCompatImports(protocol_http, compat_module, net_module);
    protocol_http.addImport("debug", debug_module);
    protocol_http.addImport("idna", idna_module);
    protocol_http.addImport("dns", dns_module);
    tests.root_module.addImport("protocol_http", protocol_http);
    const protocol_raw_conn = b.createModule(.{
        .root_source_file = b.path("src/protocol/raw_conn.zig"),
        .target = target,
        .optimize = optimize,
    });
    addCompatImports(protocol_raw_conn, compat_module, net_module);
    protocol_raw_conn.addImport("debug", debug_module);
    protocol_raw_conn.addImport("dns", dns_module);
    tests.root_module.addImport("protocol_raw_conn", protocol_raw_conn);
    const update_module = b.createModule(.{
        .root_source_file = b.path("src/update.zig"),
        .target = target,
        .optimize = optimize,
    });
    addCompatImports(update_module, compat_module, net_module);
    update_module.addImport("debug", debug_module);
    update_module.addOptions("build_options", opts);
    update_module.addImport("idna", idna_module);
    update_module.addImport("dns", dns_module);
    tests.root_module.addImport("update", update_module);
    tests.root_module.addImport("dns", dns_module);
    tests.root_module.addImport("idna", idna_module);
    tests.root_module.addImport("basic_info_flow", b.createModule(.{
        .root_source_file = b.path("src/basic_info_flow.zig"),
        .target = target,
        .optimize = optimize,
    }));
    const disk_common = b.createModule(.{ .root_source_file = b.path("src/platform/common.zig"), .target = target, .optimize = optimize });
    disk_common.addImport("compat", compat_module);
    const zfs_module = b.createModule(.{ .root_source_file = b.path("src/platform/zfs.zig"), .target = target, .optimize = optimize });
    zfs_module.addImport("common.zig", disk_common);
    zfs_module.addImport("compat", compat_module);
    zfs_module.addImport("debug", debug_module);
    tests.root_module.addImport("zfs", zfs_module);
    const platform_linux = b.createModule(.{
        .root_source_file = b.path("src/platform/linux.zig"),
        .target = target,
        .optimize = optimize,
    });
    platform_linux.addImport("common.zig", disk_common);
    platform_linux.addImport("zfs.zig", zfs_module);
    addCompatImports(platform_linux, compat_module, net_module);
    platform_linux.addImport("debug", debug_module);
    platform_linux.addImport("report_netstatic", report_netstatic);
    tests.root_module.addImport("platform_linux", platform_linux);
    const platform_freebsd = b.createModule(.{
        .root_source_file = b.path("src/platform/freebsd.zig"),
        .target = target,
        .optimize = optimize,
    });
    platform_freebsd.addImport("common.zig", disk_common);
    platform_freebsd.addImport("zfs.zig", zfs_module);
    addCompatImports(platform_freebsd, compat_module, net_module);
    platform_freebsd.addImport("debug", debug_module);
    platform_freebsd.addImport("report_netstatic", report_netstatic);
    tests.root_module.addImport("platform_freebsd", platform_freebsd);
    const platform_darwin = b.createModule(.{
        .root_source_file = b.path("src/platform/darwin.zig"),
        .target = target,
        .optimize = optimize,
    });
    platform_darwin.addImport("common.zig", disk_common);
    platform_darwin.addImport("zfs.zig", zfs_module);
    addCompatImports(platform_darwin, compat_module, net_module);
    platform_darwin.addImport("debug", debug_module);
    platform_darwin.addImport("report_netstatic", report_netstatic);
    tests.root_module.addImport("platform_darwin", platform_darwin);
    const protocol_task = b.createModule(.{
        .root_source_file = b.path("src/protocol/task.zig"),
        .target = target,
        .optimize = optimize,
    });
    addCompatImports(protocol_task, compat_module, net_module);
    protocol_task.addImport("debug", debug_module);
    protocol_task.addImport("idna", idna_module);
    protocol_task.addImport("dns", dns_module);
    tests.root_module.addImport("protocol_task", protocol_task);
    const protocol_ping = b.createModule(.{
        .root_source_file = b.path("src/protocol/ping.zig"),
        .target = target,
        .optimize = optimize,
    });
    addCompatImports(protocol_ping, compat_module, net_module);
    protocol_ping.addImport("debug", debug_module);
    protocol_ping.addImport("dns", dns_module);
    tests.root_module.addImport("protocol_ping", protocol_ping);
    const protocol_ip = b.createModule(.{
        .root_source_file = b.path("src/protocol/ip.zig"),
        .target = target,
        .optimize = optimize,
    });
    addCompatImports(protocol_ip, compat_module, net_module);
    protocol_ip.addImport("debug", debug_module);
    protocol_ip.addImport("idna", idna_module);
    protocol_ip.addImport("dns", dns_module);
    tests.root_module.addImport("protocol_ip", protocol_ip);
    tests.root_module.addImport("protocol_ws_message", b.createModule(.{
        .root_source_file = b.path("src/protocol/ws_message.zig"),
        .target = target,
        .optimize = optimize,
    }));
    tests.root_module.addImport("protocol_v2_state", b.createModule(.{
        .root_source_file = b.path("src/protocol/v2_state.zig"),
        .target = target,
        .optimize = optimize,
    }));
    const protocol_ws_client = b.createModule(.{
        .root_source_file = b.path("src/protocol/ws_client.zig"),
        .target = target,
        .optimize = optimize,
    });
    addCompatImports(protocol_ws_client, compat_module, net_module);
    protocol_ws_client.addImport("debug", debug_module);
    protocol_ws_client.addImport("idna", idna_module);
    protocol_ws_client.addImport("dns", dns_module);
    tests.root_module.addImport("protocol_ws_client", protocol_ws_client);
    tests.root_module.addImport("protocol_report_timing", b.createModule(.{
        .root_source_file = b.path("src/protocol/report_timing.zig"),
        .target = target,
        .optimize = optimize,
    }));
    tests.root_module.addImport("report_netstatic", report_netstatic);

    attachCoverageOrRun(b, test_step, tests, path, target, coverage, coverage_all, coverage_dir);
}

fn addStandaloneV2Test(
    b: *std.Build,
    test_step: *std.Build.Step,
    path: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    opts: *std.Build.Step.Options,
    runtime_module: *std.Build.Module,
    compat_module: *std.Build.Module,
    net_module: *std.Build.Module,
    debug_module: *std.Build.Module,
    zigpty_module: ?*std.Build.Module,
    coverage: bool,
    coverage_all: bool,
    coverage_dir: []const u8,
) void {
    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path(path),
            .target = target,
            .optimize = optimize,
        }),
    });
    tests.root_module.addOptions("build_options", opts);
    if (zigpty_module) |mod| tests.root_module.addImport("zigpty", mod);
    tests.root_module.addImport("runtime", runtime_module);
    addCompatImports(tests.root_module, compat_module, net_module);
    tests.root_module.addImport("debug", debug_module);
    const idna_module = b.createModule(.{
        .root_source_file = b.path("src/idna.zig"),
        .target = target,
        .optimize = optimize,
    });
    const dns_module = b.createModule(.{
        .root_source_file = b.path("src/dns.zig"),
        .target = target,
        .optimize = optimize,
    });
    addCompatImports(dns_module, compat_module, net_module);
    tests.root_module.addImport("idna", idna_module);
    tests.root_module.addImport("dns", dns_module);
    const report_netstatic = b.createModule(.{
        .root_source_file = b.path("src/report/netstatic.zig"),
        .target = target,
        .optimize = optimize,
    });
    addCompatImports(report_netstatic, compat_module, net_module);
    tests.root_module.addImport("report_netstatic", report_netstatic);
    if (target.result.os.tag != .windows) {
        tests.root_module.link_libc = true;
    }
    linkPtyUtilIfNeeded(tests.root_module, target);
    if (target.result.os.tag == .windows) {
        tests.root_module.linkSystemLibrary("advapi32", .{});
        tests.root_module.linkSystemLibrary("iphlpapi", .{});
    }

    attachCoverageOrRun(b, test_step, tests, path, target, coverage, coverage_all, coverage_dir);
}

fn attachCoverageOrRun(
    b: *std.Build,
    test_step: *std.Build.Step,
    tests: *std.Build.Step.Compile,
    path: []const u8,
    target: std.Build.ResolvedTarget,
    coverage: bool,
    coverage_all: bool,
    coverage_dir: []const u8,
) void {
    const collect_coverage = coverage and (isCoverageTest(path) or
        (coverage_all and target.result.os.tag == .linux and !isWindowsOnlyTest(path)));
    if (collect_coverage) {
        tests.use_llvm = true;
        const coverage_path = coverageOutputPath(b, coverage_dir, path);
        const make_coverage_dir = b.addSystemCommand(&.{ "mkdir", "-p", coverage_path });
        const run_tests = b.addSystemCommand(&.{
            "kcov",
            "--skip-solibs",
            "--include-path=src",
            "--exclude-path=src/autodiscovery_test.zig,src/smokeping_test.zig,src/terminal_test.zig,src/terminal_session_test.zig,src/report_ws_v2_dispatch_test.zig",
            coverage_path,
        });
        run_tests.addFileArg(tests.getEmittedBin());
        run_tests.has_side_effects = true;
        run_tests.step.dependOn(&make_coverage_dir.step);
        test_step.dependOn(&run_tests.step);
        return;
    }
    const run_tests = b.addRunArtifact(tests);
    test_step.dependOn(&run_tests.step);
}

fn isWindowsOnlyTest(test_path: []const u8) bool {
    return std.mem.eql(u8, test_path, "test/windows_process_test.zig");
}

fn linkPtyUtilIfNeeded(module: *std.Build.Module, target: std.Build.ResolvedTarget) void {
    if ((target.result.os.tag == .linux and !target.result.abi.isMusl()) or
        target.result.os.tag == .freebsd)
    {
        module.linkSystemLibrary("util", .{});
    }
}

fn createZigptyModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    crash_trace_options: ?CrashTraceOptions,
) ?*std.Build.Module {
    if (target.result.os.tag != .linux and target.result.os.tag != .macos) return null;
    const mod = if (crash_trace_options) |ct|
        createExeModule(b, "src/third_party/zigpty/lib.zig", target, optimize, ct)
    else
        b.createModule(.{
            .root_source_file = b.path("src/third_party/zigpty/lib.zig"),
            .target = target,
            .optimize = optimize,
        });
    mod.link_libc = true;
    linkPtyUtilIfNeeded(mod, target);
    return mod;
}

fn isCoverageTest(test_path: []const u8) bool {
    return std.mem.eql(u8, test_path, "test/coverage_test.zig") or
        std.mem.eql(u8, test_path, "test/darwin_basic_info_test.zig");
}

fn coverageOutputPath(b: *std.Build, coverage_dir: []const u8, test_path: []const u8) []const u8 {
    const name = b.dupe(test_path);
    for (name) |*ch| switch (ch.*) {
        '/', '\\', '.' => ch.* = '_',
        else => {},
    };
    return b.fmt("{s}/{s}", .{ coverage_dir, name });
}
