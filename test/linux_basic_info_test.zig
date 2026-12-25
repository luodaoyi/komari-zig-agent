const std = @import("std");
const linux = @import("platform_linux");
const disk_fixtures = @import("disk_filter_test.zig");
const disk = linux.linux_disk;
const GiB = disk_fixtures.GiB;

test "os release parser prefers PRETTY_NAME" {
    const text =
        \\ID=debian
        \\PRETTY_NAME="Debian GNU/Linux 12 (bookworm)"
        \\VERSION_CODENAME=bookworm
    ;

    const name = try linux.parseOsReleaseName(std.testing.allocator, text);
    defer std.testing.allocator.free(name);
    try std.testing.expectEqualStrings("Debian GNU/Linux 12 (bookworm)", name);
}

test "os release parser falls back to ID then Linux" {
    const id_name = try linux.parseOsReleaseName(std.testing.allocator, "ID=alpine\n");
    defer std.testing.allocator.free(id_name);
    try std.testing.expectEqualStrings("alpine", id_name);

    const fallback = try linux.parseOsReleaseName(std.testing.allocator, "NAME=");
    defer std.testing.allocator.free(fallback);
    try std.testing.expectEqualStrings("Linux", fallback);

    const openwrt = try linux.parseOsReleaseName(std.testing.allocator, "PRETTY_NAME=\"OpenWrt 23.05.5\"\nID=openwrt\n");
    defer std.testing.allocator.free(openwrt);
    try std.testing.expectEqualStrings("OpenWrt 23.05.5", openwrt);

    const raspberry_pi_os = try linux.parseOsReleaseName(std.testing.allocator, "PRETTY_NAME=\"Raspberry Pi OS GNU/Linux 12 (bookworm)\"\nID=raspbian\n");
    defer std.testing.allocator.free(raspberry_pi_os);
    try std.testing.expectEqualStrings("Raspberry Pi OS GNU/Linux 12 (bookworm)", raspberry_pi_os);
}

test "synology info parser recognizes dsm model and version" {
    const with_version =
        \\unique="synology_apollolake_918+"
        \\udc_check_state="7.2.1"
    ;
    const name = (try linux.parseSynologyInfoBytes(std.testing.allocator, with_version)).?;
    defer std.testing.allocator.free(name);
    try std.testing.expectEqualStrings("Synology 918+ DSM 7.2.1", name);

    const without_version = (try linux.parseSynologyInfoBytes(std.testing.allocator, "unique=\"synology_rtd1296_ds220j\"\n")).?;
    defer std.testing.allocator.free(without_version);
    try std.testing.expectEqualStrings("Synology DS220J DSM", without_version);

    try std.testing.expect((try linux.parseSynologyInfoBytes(std.testing.allocator, "unique=\"qnap_x86\"\n")) == null);
}

test "arch names match Go runtime labels" {
    try std.testing.expectEqualStrings("amd64", linux.normalizeArch("x86_64"));
    try std.testing.expectEqualStrings("arm64", linux.normalizeArch("aarch64"));
    try std.testing.expectEqualStrings("386", linux.normalizeArch("x86"));
    try std.testing.expectEqualStrings("arm", linux.normalizeArch("arm"));
    try std.testing.expectEqualStrings("loong64", linux.normalizeArch("loongarch64"));
}

test "container virtualization parser recognizes common cgroup forms" {
    try std.testing.expectEqualStrings("docker", linux.detectContainerFromCgroup("0::/docker/0123456789abcdef\n"));
    try std.testing.expectEqualStrings("podman", linux.detectContainerFromCgroup("0::/libpod-0123456789abcdef.scope\n"));
    try std.testing.expectEqualStrings("kubernetes", linux.detectContainerFromCgroup("0::/kubepods.slice/pod123\n"));
    try std.testing.expectEqualStrings("", linux.detectContainerFromCgroup("0::/user.slice\n"));
}

test "cpuinfo parser handles common non-x86 model keys" {
    try std.testing.expectEqualStrings("AMD Ryzen 9", linux.parseCpuNameFromCpuInfo("model name\t: AMD Ryzen 9\n") orelse "");
    try std.testing.expectEqualStrings("Loongson-3A6000", linux.parseCpuNameFromCpuInfo("cpu model\t\t: Loongson-3A6000\n") orelse "");
    try std.testing.expectEqualStrings("ARMv8 Processor rev 4", linux.parseCpuNameFromCpuInfo("Processor\t: ARMv8 Processor rev 4\n") orelse "");
    try std.testing.expectEqualStrings("BCM2835", linux.parseCpuNameFromCpuInfo("Hardware\t: BCM2835\n") orelse "");
    try std.testing.expect(linux.parseCpuNameFromCpuInfo("bogomips\t: 100.00\n") == null);
}

test "cpuinfo parser ignores processor indexes and prefers real model names" {
    const mixed =
        \\processor   : 0
        \\vendor_id   : GenuineIntel
        \\cpu family  : 6
        \\model name  : Intel(R) Xeon(R) CPU E5-2690 v4 @ 2.60GHz
        \\
    ;
    try std.testing.expectEqualStrings("Intel(R) Xeon(R) CPU E5-2690 v4 @ 2.60GHz", linux.parseCpuNameFromCpuInfo(mixed) orelse "");
    try std.testing.expect(linux.parseCpuNameFromCpuInfo("Processor\t: 0\n") == null);
}

test "cpuinfo parser decodes arm implementer and part when model keys are missing" {
    const openwrt_arm64 =
        \\processor       : 0
        \\BogoMIPS        : 26.00
        \\Features        : fp asimd evtstrm aes pmull sha1 sha2 crc32 cpuid
        \\CPU implementer : 0x41
        \\CPU architecture: 8
        \\CPU variant     : 0x0
        \\CPU part        : 0xd03
        \\CPU revision    : 4
        \\
    ;
    try std.testing.expectEqualStrings("ARM Cortex-A53", linux.parseCpuNameFromCpuInfo(openwrt_arm64) orelse "");
}

test "meminfo parser honors memory modes" {
    const text =
        \\MemTotal:       1000 kB
        \\MemFree:         100 kB
        \\MemAvailable:    400 kB
        \\Buffers:          50 kB
        \\Cached:          150 kB
    ;
    const normal = linux.parseMemInfo(text, .{});
    try std.testing.expectEqual(@as(u64, 1000 * 1024), normal.total);
    try std.testing.expectEqual(@as(u64, 700 * 1024), normal.used);
    const include_cache = linux.parseMemInfo(text, .{ .include_cache = true });
    try std.testing.expectEqual(@as(u64, 900 * 1024), include_cache.used);
    const raw = linux.parseMemInfo(text, .{ .report_raw_used = true });
    try std.testing.expectEqual(@as(u64, 700 * 1024), raw.used);
}

test "proc meminfo parser keeps check-mem fields" {
    const text =
        \\MemTotal:       1000 kB
        \\MemFree:         100 kB
        \\MemAvailable:    400 kB
        \\Buffers:          50 kB
        \\Cached:          150 kB
        \\SwapTotal:       200 kB
        \\SwapFree:         80 kB
        \\SwapCached:       20 kB
        \\Shmem:            30 kB
        \\SReclaimable:     70 kB
        \\Zswap:             5 kB
        \\Zswapped:          6 kB
    ;
    const info = linux.parseProcMemInfo(text);
    try std.testing.expectEqual(@as(u64, 1000 * 1024), info.mem_total);
    try std.testing.expectEqual(@as(u64, 400 * 1024), info.mem_available);
    try std.testing.expectEqual(@as(u64, 70 * 1024), info.sreclaimable);
    try std.testing.expectEqual(@as(u64, 6 * 1024), info.zswapped);
}

test "swap parser matches meminfo semantics" {
    const text =
        \\SwapTotal:      1000 kB
        \\SwapFree:        200 kB
        \\SwapCached:      100 kB
    ;
    const swap = linux.parseSwapInfo(text);
    try std.testing.expectEqual(@as(u64, 1000 * 1024), swap.total);
    try std.testing.expectEqual(@as(u64, 700 * 1024), swap.used);
}

test "proc path uses host proc root when provided" {
    const path = try linux.procPath(std.testing.allocator, "/host/proc", "net/dev");
    defer std.testing.allocator.free(path);
    const normalized = try std.mem.replaceOwned(u8, std.testing.allocator, path, "\\", "/");
    defer std.testing.allocator.free(normalized);
    try std.testing.expect(std.mem.endsWith(u8, normalized, "host/proc/net/dev"));
}

test "per second rate handles deltas and resets" {
    try std.testing.expectEqual(@as(u64, 2000), linux.perSecond(3000, 1000, 1000));
    try std.testing.expectEqual(@as(u64, 1000), linux.perSecond(3000, 1000, 2000));
    try std.testing.expectEqual(@as(u64, 0), linux.perSecond(1000, 3000, 1000));
    try std.testing.expectEqual(@as(u64, 0), linux.perSecond(3000, 1000, 0));
}

test "cache freshness is ttl bounded and rejects clock rollback" {
    try std.testing.expect(linux.cacheFresh(1099, 1000, 100));
    try std.testing.expect(!linux.cacheFresh(1100, 1000, 100));
    try std.testing.expect(!linux.cacheFresh(999, 1000, 100));
}

test "CPU totals count guest ticks only through user and nice" {
    const sample = linux.parseCpuStat("cpu  100 20 30 40 5 6 7 8 90 19\n") orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(216, sample.total);
    try std.testing.expectEqual(45, sample.idle);
    const short = linux.parseCpuStat("cpu  1 2 3 4\n") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(10, short.total);
    try std.testing.expectEqual(4, short.idle);
}

test "Linux monitoring disks use the shortest device mount and release allocations" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkMonitoringDisks, .{});
}

fn checkMonitoringDisks(allocator: std.mem.Allocator) !void {
    const mounts =
        \\pool/child /data/long zfs rw 0 0
        \\pool/root /data zfs rw 0 0
        \\/dev/sda1 / ext4 rw 0 0
    ;
    const names = try linux.monitoringDiskListFromMountsForTest(allocator, mounts);
    defer {
        for (names) |name| allocator.free(name);
        allocator.free(names);
    }
    try std.testing.expectEqual(2, names.len);
    for ([_][]const u8{ "/data (zfs)", "/ (ext4)" }) |expected| {
        for (names) |name| {
            if (std.mem.eql(u8, expected, name)) break;
        } else return error.TestUnexpectedResult;
    }
}

test "Linux first line can be freed for both multi-line and single-line files" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var directory: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const directory_len = try tmp.dir.realPath(io, &directory);
    const path = try std.fs.path.join(allocator, &.{ directory[0..directory_len], "input" });
    defer allocator.free(path);
    for ([_][]const u8{ "first\nsecond\n", "first", "first\n" }) |contents| {
        try tmp.dir.writeFile(io, .{ .sub_path = "input", .data = contents });
        try std.testing.checkAllAllocationFailures(allocator, checkFirstLine, .{path});
    }
}

fn checkFirstLine(allocator: std.mem.Allocator, path: []const u8) !void {
    const line = try linux.readFirstLineForTest(allocator, path);
    defer allocator.free(line);
    try std.testing.expectEqualStrings("first", line);
}

test "combined meminfo collection matches the separate RAM and swap parsers" {
    const contents =
        \\MemTotal: 1000 kB
        \\MemFree: 100 kB
        \\Buffers: 50 kB
        \\Cached: 150 kB
        \\Shmem: 30 kB
        \\SReclaimable: 70 kB
        \\SwapTotal: 200 kB
        \\SwapFree: 80 kB
        \\SwapCached: 20 kB
    ;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var directory: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const directory_len = try tmp.dir.realPath(io, &directory);
    try tmp.dir.writeFile(io, .{ .sub_path = "meminfo", .data = contents });

    for ([_]linux.MemMode{ .{}, .{ .include_cache = true }, .{ .report_raw_used = true } }) |mode| {
        const combined = try linux.memAndSwapInfoWithOptionsForTest(.{
            .host_proc = directory[0..directory_len],
            .memory_include_cache = mode.include_cache,
            .memory_report_raw_used = mode.report_raw_used,
        });
        try std.testing.expectEqual(linux.parseMemInfo(contents, mode), combined.ram);
        try std.testing.expectEqual(linux.parseSwapInfo(contents), combined.swap);
    }
}

test "GPU report cache uses separate positive and negative TTLs" {
    const allocator = std.testing.allocator;
    const json = "{\"models\":[\"test GPU\"]}";
    const positive: linux.CachedGpuReportForTest = .{ .value = json, .timestamp_ms = 1000 };
    const negative: linux.CachedGpuReportForTest = .{ .value = "", .timestamp_ms = 1000 };

    const hit = (try positive.get(allocator, 5999)) orelse return error.TestUnexpectedResult;
    defer allocator.free(hit);
    try std.testing.expectEqualStrings(json, hit);
    try std.testing.expect(hit.ptr != json.ptr);
    try std.testing.expectEqual(null, try positive.get(allocator, 6000));

    const empty = (try negative.get(allocator, 60_999)) orelse return error.TestUnexpectedResult;
    defer allocator.free(empty);
    try std.testing.expectEqualStrings("", empty);
    try std.testing.expectEqual(null, try negative.get(allocator, 61_000));
}

test "GPU cache allocation failure preserves the cached report" {
    const allocator = std.testing.allocator;
    const positive: linux.CachedGpuReportForTest = .{ .value = "{}", .timestamp_ms = 1000 };
    const negative: linux.CachedGpuReportForTest = .{ .value = "", .timestamp_ms = 1000 };

    try std.testing.expectError(error.OutOfMemory, positive.get(std.testing.failing_allocator, 1001));
    const hit = (try positive.get(allocator, 1001)) orelse return error.TestUnexpectedResult;
    defer allocator.free(hit);
    try std.testing.expectEqualStrings("{}", hit);

    const empty = (try negative.get(std.testing.failing_allocator, 1001)) orelse
        return error.TestUnexpectedResult;
    std.testing.failing_allocator.free(empty);
    try std.testing.expectEqualStrings("", empty);
}

test "GPU report caches clean absence and retries failed NVIDIA queries" {
    const allocator = std.testing.allocator;
    var cache: ?linux.CachedGpuReportForTest = null;

    inline for (.{ "--format=csv,noheader,nounits", "--format=csv,noheader" }) |failed_format| {
        const probe = struct {
            fn command(gpa: std.mem.Allocator, argv: []const []const u8) anyerror![]const u8 {
                if (!std.mem.eql(u8, argv[0], "nvidia-smi")) return error.FileNotFound;
                if (std.mem.eql(u8, argv[2], failed_format)) return error.CommandFailed;
                return gpa.dupe(u8, "");
            }
        };
        try std.testing.expectError(error.CommandFailed, linux.gpuReportJsonForTest(
            allocator,
            &cache,
            .{ .command = probe.command, .sysfs = noGpuInSysfs },
        ));
        try std.testing.expect(cache == null);
    }

    const value = try linux.gpuReportJsonForTest(
        allocator,
        &cache,
        .{ .command = noGpuCommand, .sysfs = noGpuInSysfs },
    );
    defer allocator.free(value);
    try std.testing.expectEqualStrings("", value);
    const entry = cache orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("", entry.value);
}

fn noGpuCommand(allocator: std.mem.Allocator, argv: []const []const u8) anyerror![]const u8 {
    if (std.mem.eql(u8, argv[0], "nvidia-smi")) return allocator.dupe(u8, "");
    return error.FileNotFound;
}

fn noGpuInSysfs(_: std.mem.Allocator) anyerror![]const u8 {
    return error.FileNotFound;
}

test "basic-info disk aggregation and monitoring agree on subvolumes and bind mounts" {
    var fixture: disk_fixtures.DiskFixture = try .init();
    defer fixture.deinit();
    try fixture.multiSubvol();
    const env: disk.DiskEnv = fixture.env();
    try disk_fixtures.expectUsage(env, "", 80 * GiB, 20 * GiB);
    const names = try disk.monitoringDiskListWithEnv(std.testing.allocator, "", env);
    defer disk_fixtures.freeNames(std.testing.allocator, names);
    const expected = [_][]const u8{ "/ (btrfs)", "/data (btrfs)", "/backup (ext4)" };
    try std.testing.expectEqual(expected.len, names.len);
    for (names, expected) |actual, wanted| try std.testing.expectEqualStrings(wanted, actual);

    const explicit = "/;/srv/sub1-bind;/data;/backup";
    try disk_fixtures.expectUsage(env, explicit, 80 * GiB, 20 * GiB);
    // A repeated normalized path must not reappear even when the same qgroup is bound elsewhere.
    const explicit_names = try disk.monitoringDiskListWithEnv(std.testing.allocator, explicit ++ ";/data/;/backup///;/", env);
    defer disk_fixtures.freeNames(std.testing.allocator, explicit_names);
    const expected_explicit = [_][]const u8{ "/", "/data", "/backup" };
    try std.testing.expectEqual(expected_explicit.len, explicit_names.len);
    for (explicit_names, expected_explicit) |actual, wanted| try std.testing.expectEqualStrings(wanted, actual);
    try disk_fixtures.expectUsage(env, explicit ++ ";/data/;/backup///;/", 80 * GiB, 20 * GiB);
}

test "production disk cache retains quota until TTL and refreshes both total and used" {
    var fixture: disk_fixtures.DiskFixture = try .init();
    defer fixture.deinit();
    try fixture.multiSubvol();
    const env: disk.DiskEnv = fixture.env();
    var cache: disk.DiskCache = .{};
    const before = try disk.cachedDiskInfoWithEnv(&cache, "", 0, env);
    try std.testing.expectEqual(80 * GiB, before.total);
    try std.testing.expectEqual(20 * GiB, before.used);
    try fixture.qgroup("fs-a", 256, "1", 30 * GiB, 9 * GiB, 10 * GiB, 3 * GiB);
    try std.testing.expectEqual(before, try disk.cachedDiskInfoWithEnv(&cache, "", 15_000, env));
    const after = try disk.cachedDiskInfoWithEnv(&cache, "", 31_000, env);
    try std.testing.expectEqual(90 * GiB, after.total);
    try std.testing.expectEqual(24 * GiB, after.used);
    try std.testing.expectEqual(null, cache.get("/data", 31_001));
    try std.testing.expectEqual(null, cache.get("", 30_999));
    try std.testing.expectEqual(null, cache.get("", 61_000));
}

test "multi-subvolume disk aggregation and monitoring release every failed allocation" {
    var fixture: disk_fixtures.DiskFixture = try .init();
    defer fixture.deinit();
    try fixture.multiSubvol();
    const env: disk.DiskEnv = fixture.env();
    for ([_][]const u8{ "", "/;/srv/sub1-bind;/data;/backup;/data/" }) |include| {
        try std.testing.checkAllAllocationFailures(std.testing.allocator, checkDiskAggregation, .{ include, env });
        try std.testing.checkAllAllocationFailures(std.testing.allocator, checkDiskMonitoring, .{ include, env });
    }
}

fn checkDiskAggregation(allocator: std.mem.Allocator, include: []const u8, env: disk.DiskEnv) !void {
    const value = try disk.diskInfoWithEnv(allocator, include, env);
    try std.testing.expectEqual(80 * GiB, value.total);
    try std.testing.expectEqual(20 * GiB, value.used);
}

fn checkDiskMonitoring(allocator: std.mem.Allocator, include: []const u8, env: disk.DiskEnv) !void {
    const names = try disk.monitoringDiskListWithEnv(allocator, include, env);
    defer disk_fixtures.freeNames(allocator, names);
    try std.testing.expectEqual(@as(usize, 3), names.len);
    if (include.len == 0) {
        const expected = [_][]const u8{ "/ (btrfs)", "/data (btrfs)", "/backup (ext4)" };
        for (names, expected) |actual, wanted| try std.testing.expectEqualStrings(wanted, actual);
    } else {
        const expected = [_][]const u8{ "/", "/data", "/backup" };
        for (names, expected) |actual, wanted| try std.testing.expectEqualStrings(wanted, actual);
    }
}
