//! Deterministic Linux GPU and disk collector coverage.
const std = @import("std");
const builtin = @import("builtin");
const linux = @import("platform_linux");
const compat = @import("compat");
const a = std.testing.allocator;
const disk = linux.disk_for_test;
const DiskInfo = @typeInfo(@TypeOf(disk.diskInfoWithMountpoints)).@"fn".return_type.?;
const Discovery = @typeInfo(@typeInfo(@TypeOf(linux.gpuNameWithForTest)).@"fn".params[1].type.?).pointer.child;

const Step = struct { exe: []const u8, output: ?[]const u8 = null, query: ?[]const u8 = null };
const Script = struct {
    var steps: []const Step = &.{};
    var index: usize = 0;
    fn reset(value: []const Step) void {
        steps = value;
        index = 0;
    }
    fn command(gpa: std.mem.Allocator, argv: []const []const u8) anyerror![]const u8 {
        try std.testing.expect(index < steps.len);
        const step = steps[index];
        index += 1;
        try std.testing.expectEqualStrings(step.exe, argv[0]);
        if (step.query) |query| try std.testing.expectEqualStrings(query, argv[1]);
        return gpa.dupe(u8, step.output orelse return error.FileNotFound);
    }
    fn sysfs(gpa: std.mem.Allocator) anyerror![]const u8 {
        return command(gpa, &.{"sysfs"});
    }
    fn done() !void {
        try std.testing.expectEqual(steps.len, index);
    }
};

test "lspci priorities virtual devices fallback vendors and malformed names" {
    const cases = [_]struct { pci: []const u8, expected: []const u8 }{
        .{ .pci = "00 VGA: ASPEED AST\n01 VGA: NVIDIA RTX 5090 (rev a1)\n02 Display: AMD RX 9070\n03 3D: Intel Graphics", .expected = "NVIDIA RTX 5090, AMD RX 9070, Intel Graphics" },
        .{ .pci = "00 VGA: ASPEED AST (rev 01)\n01 VGA: Matrox G200", .expected = "ASPEED AST, Matrox G200" },
        .{ .pci = "00 VGA: virtio GPU\n01 VGA: VMware SVGA\n02 VGA: QXL GPU\n03 VGA: Cirrus Logic\n04 VGA: Hyper-V Video\n05 VGA: 1111 adapter\n06 Ethernet: NVIDIA NIC\nVGA without colon\nVGA:   ", .expected = "None" },
        .{ .pci = "VGA without colon\nVGA:   \n00 VGA: Intel Graphics (rev 02)", .expected = "Intel Graphics" },
    };
    for (cases) |case| {
        const steps = [_]Step{
            .{ .exe = "lspci", .output = case.pci },
            .{ .exe = "sysfs", .output = "None" },
            .{ .exe = "nvidia-smi", .output = "" },
            .{ .exe = "/opt/rocm/bin/rocm-smi", .output = "" },
            .{ .exe = "rocm-smi", .output = "" },
        };
        Script.reset(if (std.mem.eql(u8, case.expected, "None")) &steps else steps[0..1]);
        var discovery: Discovery = .{ .probes = .{ .command = Script.command, .sysfs = Script.sysfs } };
        const name = try linux.gpuNameWithForTest(a, &discovery);
        defer a.free(name);
        try std.testing.expectEqualStrings(case.expected, name);
        try Script.done();
    }
}

test "GPU names stop at each successful stage in fallback order" {
    for (1..6) |winner| {
        var steps = [_]Step{
            .{ .exe = "lspci", .output = "" },
            .{ .exe = "sysfs", .output = "None" },
            .{ .exe = "nvidia-smi", .output = "" },
            .{ .exe = "/opt/rocm/bin/rocm-smi", .output = "" },
            .{ .exe = "rocm-smi", .output = "" },
        };
        if (winner < steps.len) steps[winner].output = "Fixture GPU";
        Script.reset(steps[0..@min(winner + 1, steps.len)]);
        var discovery: Discovery = .{ .probes = .{ .command = Script.command, .sysfs = Script.sysfs } };
        const name = try linux.gpuNameWithForTest(a, &discovery);
        defer a.free(name);
        try std.testing.expectEqualStrings(if (winner < steps.len) "Fixture GPU" else "None", name);
        try Script.done();
    }
}

fn clearCache(cache: *?linux.CachedGpuReportForTest) void {
    if (cache.*) |entry| std.heap.page_allocator.free(entry.value);
    cache.* = null;
}

const Detail = struct { name: []const u8, memory_total: u64, memory_used: u64, utilization: f64, temperature: u64 };
const Report = struct { count: u64, average_usage: f64, detailed_info: []const Detail };

test "ROCm path fallback multi GPU metrics fresh cache and replacement" {
    const json = "{\"card0\":{\"Card series\":\"AMD Series\",\"GPU use (%)\":\" 30 %\",\"VRAM Total Memory (B)\":\"8388608\",\"VRAM Total Used Memory (B)\":\"2097152\",\"Temperature (Sensor junction) (C)\":\"65 C\"},\"card1\":{\"Card model\":\"AMD Model\",\"GPU use (%)\":\"60\",\"VRAM Total Used Memory (B)\":\"1024\"},\"card2\":{},\"ignored\":false}";
    Script.reset(&.{
        .{ .exe = "nvidia-smi", .query = "--query-gpu=name,memory.total,memory.used,utilization.gpu,temperature.gpu" },
        .{ .exe = "/opt/rocm/bin/rocm-smi", .query = "--showallinfo" },
        .{ .exe = "rocm-smi", .output = json, .query = "--showallinfo" },
    });
    var cache: ?linux.CachedGpuReportForTest = null;
    defer clearCache(&cache);
    const value = try linux.gpuReportJsonForTest(a, &cache, .{ .command = Script.command, .sysfs = Script.sysfs });
    defer a.free(value);
    const parsed = try std.json.parseFromSlice(Report, a, value, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(u64, 3), parsed.value.count);
    try std.testing.expectEqual(@as(f64, 30), parsed.value.average_usage);
    try std.testing.expectEqual(@as(usize, 3), parsed.value.detailed_info.len);
    const expected = [_]Detail{
        .{ .name = "AMD Series", .memory_total = 8388608, .memory_used = 2097152, .utilization = 30, .temperature = 65 },
        .{ .name = "AMD Model", .memory_total = 1024, .memory_used = 1024, .utilization = 60, .temperature = 0 },
        .{ .name = "card2", .memory_total = 0, .memory_used = 0, .utilization = 0, .temperature = 0 },
    };
    for (expected, parsed.value.detailed_info) |want, got| {
        try std.testing.expectEqualStrings(want.name, got.name);
        try std.testing.expectEqual(want.memory_total, got.memory_total);
        try std.testing.expectEqual(want.memory_used, got.memory_used);
        try std.testing.expectEqual(want.utilization, got.utilization);
        try std.testing.expectEqual(want.temperature, got.temperature);
    }
    try Script.done();
    Script.reset(&.{});
    cache.?.timestamp_ms = compat.monotonicMilliTimestamp();
    const hit = try linux.gpuReportJsonForTest(a, &cache, .{ .command = Script.command, .sysfs = Script.sysfs });
    defer a.free(hit);
    try std.testing.expectEqualStrings(value, hit);
    try std.testing.expect(hit.ptr != cache.?.value.ptr);
    try Script.done();
    cache.?.timestamp_ms = compat.monotonicMilliTimestamp() - 6000;
    Script.reset(&.{.{ .exe = "nvidia-smi", .output = "Replacement GPU, 8, 2, 10, 45" }});
    const replacement = try linux.gpuReportJsonForTest(a, &cache, .{ .command = Script.command, .sysfs = Script.sysfs });
    defer a.free(replacement);
    const replaced = try std.json.parseFromSlice(Report, a, replacement, .{});
    defer replaced.deinit();
    try std.testing.expectEqualStrings("Replacement GPU", replaced.value.detailed_info[0].name);
    try std.testing.expectEqualStrings(replacement, cache.?.value);
    try Script.done();
}

fn expectModels(expected: []const []const u8) !void {
    var cache: ?linux.CachedGpuReportForTest = null;
    defer clearCache(&cache);
    const value = try linux.gpuReportJsonForTest(a, &cache, .{ .command = Script.command, .sysfs = Script.sysfs });
    defer a.free(value);
    const parsed = try std.json.parseFromSlice(struct { models: []const []const u8 }, a, value, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(expected.len, parsed.value.models.len);
    for (expected, parsed.value.models) |want, got| try std.testing.expectEqualStrings(want, got);
    try Script.done();
}

test "GPU report falls back to AMD models then GPU name discovery" {
    Script.reset(&.{
        .{ .exe = "nvidia-smi" },
        .{ .exe = "/opt/rocm/bin/rocm-smi", .output = "{}" },
        .{ .exe = "nvidia-smi", .query = "--query-gpu=name" },
        .{ .exe = "/opt/rocm/bin/rocm-smi", .output = "{\"a\":{\"Card series\":\"Series\"},\"b\":{\"Card model\":\"Model\"},\"c\":{},\"skip\":0}" },
    });
    try expectModels(&.{ "Series", "Model", "c" });
    Script.reset(&.{
        .{ .exe = "nvidia-smi" },
        .{ .exe = "/opt/rocm/bin/rocm-smi", .output = "[]" },
        .{ .exe = "nvidia-smi" },
        .{ .exe = "/opt/rocm/bin/rocm-smi", .output = "[]" },
        .{ .exe = "lspci", .output = "00 VGA: Intel Fixture (rev 01)" },
    });
    try expectModels(&.{"Intel Fixture"});
}

test "empty and non object AMD output yield clean cached GPU absence" {
    for ([_][]const u8{ "{}", "[]", "{\"skip\":42}" }) |json| {
        const steps = [_]Step{
            .{ .exe = "nvidia-smi" },
            .{ .exe = "/opt/rocm/bin/rocm-smi", .output = json },
            .{ .exe = "nvidia-smi" },
            .{ .exe = "/opt/rocm/bin/rocm-smi", .output = json },
            .{ .exe = "lspci", .output = "" },
            .{ .exe = "sysfs", .output = "None" },
            .{ .exe = "nvidia-smi", .output = "" },
            .{ .exe = "/opt/rocm/bin/rocm-smi", .output = "" },
            .{ .exe = "rocm-smi", .output = "" },
        };
        Script.reset(&steps);
        var cache: ?linux.CachedGpuReportForTest = null;
        defer clearCache(&cache);
        const value = try linux.gpuReportJsonForTest(a, &cache, .{ .command = Script.command, .sysfs = Script.sysfs });
        defer a.free(value);
        try std.testing.expectEqualStrings("", value);
        try std.testing.expectEqualStrings("", cache.?.value);
        try Script.done();
    }
}

fn drmCase(driver: []const u8, compatible: ?[]const u8, expected: []const u8) !void {
    if (builtin.os.tag == .windows) return;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "drm/card0");
    try tmp.dir.createDirPath(io, "device/of_node");
    const driver_path = try std.fs.path.join(a, &.{ "drivers", driver });
    defer a.free(driver_path);
    try tmp.dir.createDirPath(io, driver_path);
    const target = try std.fs.path.join(a, &.{ "../drivers", driver });
    defer a.free(target);
    try tmp.dir.symLink(io, target, "device/driver", .{ .is_directory = true });
    try tmp.dir.symLink(io, "../../device", "drm/card0/device", .{ .is_directory = true });
    if (compatible) |data| try tmp.dir.writeFile(io, .{ .sub_path = "device/of_node/compatible", .data = data });
    // A connector with a usable driver must still be skipped.
    try tmp.dir.createDirPath(io, "drm/card0-HDMI-A-1");
    try tmp.dir.symLink(io, "../../device", "drm/card0-HDMI-A-1/device", .{ .is_directory = true });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &buffer);
    const root = try std.fs.path.join(a, &.{ buffer[0..len], "drm" });
    defer a.free(root);
    const model = try std.fs.path.join(a, &.{ buffer[0..len], "model" });
    defer a.free(model);
    const name = try linux.gpuNameFromSysfsDrmAtForTest(a, root, model);
    defer a.free(name);
    try std.testing.expectEqualStrings(expected, name);
}

test "DRM compatible files identify SoC models through real device and driver symlinks" {
    if (builtin.os.tag == .windows) return;
    const cases = [_]struct { driver: []const u8, compatible: []const u8, name: []const u8 }{
        .{ .driver = "virtio_gpu", .compatible = "vendor,board\x00", .name = "None" },
        .{ .driver = "msm", .compatible = "qcom,board\x00qcom,adreno-660\x00", .name = "Qualcomm Adreno 660" },
        .{ .driver = "msm", .compatible = "qcom,adreno-\x00", .name = "Qualcomm Adreno" },
        .{ .driver = "panfrost", .compatible = "arm,board\x00arm,mali-g610\x00", .name = "ARM Mali G610" },
        .{ .driver = "panfrost", .compatible = "arm,mali-\x00", .name = "ARM Mali" },
        .{ .driver = "vc4", .compatible = "brcm,bcm2712\x00", .name = "Broadcom VideoCore VII (Pi 5)" },
        .{ .driver = "vc4", .compatible = "brcm,bcm2711\x00", .name = "Broadcom VideoCore VI (Pi 4)" },
        .{ .driver = "vc4", .compatible = "brcm,bcm2837\x00", .name = "Broadcom VideoCore IV" },
        .{ .driver = "sun4i-drm", .compatible = "allwinner,sun50i-h6\x00", .name = "Allwinner Display Engine" },
        .{ .driver = "tegra", .compatible = "nvidia,tegra194\x00", .name = "NVIDIA Tegra Xavier" },
        .{ .driver = "tegra", .compatible = "nvidia,tegra234\x00", .name = "NVIDIA Orin" },
        .{ .driver = "tegra", .compatible = "nvidia,tegra210\x00", .name = "NVIDIA Tegra X1" },
        .{ .driver = "xe", .compatible = "vendor,unknown\x00", .name = "Direct Render Manager xe" },
    };
    for (cases) |case| try drmCase(case.driver, case.compatible, case.name);
}

test "DRM driver only names and excluded virtual drivers" {
    if (builtin.os.tag == .windows) return;
    const cases = [_][2][]const u8{
        .{ "vc4", "Broadcom VideoCore IV/VI (Raspberry Pi)" },
        .{ "v3d", "Broadcom V3D (Raspberry Pi 4/5)" },
        .{ "msm", "Qualcomm Adreno (Unknown Model)" },
        .{ "panfrost", "ARM Mali (Panfrost)" },
        .{ "lima", "ARM Mali (Lima)" },
        .{ "sun4i-drm", "Allwinner Display Engine" },
        .{ "tegra", "NVIDIA Tegra" },
        .{ "ast", "ASPEED Technology, Inc. ASPEED Graphics Family" },
        .{ "i915", "Intel Integrated Graphics" },
        .{ "mgag200", "Matrox G200 Series" },
        .{ "xe", "Direct Render Manager xe" },
        .{ "virtio_gpu", "None" },
    };
    for (cases) |case| try drmCase(case[0], null, case[1]);
}

test "empty DRM uses Raspberry Pi model but ignores generic boards" {
    if (builtin.os.tag == .windows) return;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &buffer);
    const model = try std.fs.path.join(a, &.{ buffer[0..len], "model" });
    defer a.free(model);
    for ([_][2][]const u8{ .{ "Raspberry Pi 5\x00", "Broadcom VideoCore (Integrated)" }, .{ "Generic Board\x00", "None" } }) |case| {
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "model", .data = case[0] });
        const name = try linux.gpuNameFromSysfsDrmAtForTest(a, buffer[0..len], model);
        defer a.free(name);
        try std.testing.expectEqualStrings(case[1], name);
    }
}

test "executable resolution explicit paths cached shell and cached misses" {
    if (builtin.os.tag == .windows) return;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "file", .data = "fixture" });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &buffer);
    const file = try std.fs.path.join(a, &.{ buffer[0..len], "file" });
    defer a.free(file);
    const missing = try std.fs.path.join(a, &.{ buffer[0..len], "missing" });
    defer a.free(missing);
    const resolved = try linux.resolveExecutable(a, file);
    try std.testing.expect(resolved.ptr == file.ptr);
    try std.testing.expectEqualStrings(file, resolved);
    try std.testing.expectError(error.FileNotFound, linux.resolveExecutable(a, buffer[0..len]));
    try std.testing.expectError(error.FileNotFound, linux.resolveExecutable(a, missing));
    for (0..2) |_| {
        const shell = try linux.resolveExecutable(a, "sh");
        defer a.free(shell);
        try std.testing.expectEqualStrings("sh", std.fs.path.basename(shell));
        try std.testing.expectEqual(std.Io.File.Kind.file, (try compat.statFile(shell)).kind);
    }
    for (0..2) |_| try std.testing.expectError(error.FileNotFound, linux.resolveExecutable(a, "komari-coverage-missing-command-4815"));
}

test "command output validates argv returns stdout and rejects failing children" {
    if (builtin.os.tag == .windows) return;
    try std.testing.expectError(error.InvalidArgs, linux.commandOutput(a, &.{}));
    const output = try linux.commandOutput(a, &.{ "sh", "-c", "printf ok" });
    defer a.free(output);
    try std.testing.expectEqualStrings("ok", output);
    try std.testing.expectError(error.CommandFailed, linux.commandOutput(a, &.{ "sh", "-c", "exit 5" }));
}

test "disk byte multiplication saturates on u64 overflow" {
    try std.testing.expectEqual(@as(u64, 12288), disk.diskBytesForTest(3, 4096));
    try std.testing.expectEqual(@as(u64, 0), disk.diskBytesForTest(0, std.math.maxInt(u64)));
    try std.testing.expectEqual(std.math.maxInt(u64), disk.diskBytesForTest(std.math.maxInt(u64), 2));
}

test "Linux root disk usage and missing mount df fallback" {
    if (builtin.os.tag == .linux) {
        const usage = try disk.diskInfoWithMountpoints("/");
        try std.testing.expect(usage.total > 0);
        try std.testing.expect(usage.used <= usage.total);
        var map: ?std.StringHashMap(@typeInfo(DiskInfo).error_union.payload) = null;
        defer if (map) |*entries| {
            var keys = entries.keyIterator();
            while (keys.next()) |key| a.free(key.*);
            entries.deinit();
        };
        try std.testing.expectError(error.CommandFailed, disk.diskUsageForMountForTest(a, "/komari-coverage-no-mount-4815/absent", &map));
        try std.testing.expect(map != null);
    }
}
