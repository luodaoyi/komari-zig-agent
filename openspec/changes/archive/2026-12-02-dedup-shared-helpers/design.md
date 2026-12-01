# Design: Canonical Shared Helpers

- Because `compat` is imported by every module in `build.zig` (`platform_*`, `report_netstatic`, `protocol_*`, `update`, `dns`, `exe`), cross-module helpers (`csvMatches`, `globMatch`, `utf16BufLen`, `civilFromTimestamp`, `readSmallFile`, `copyFileAbsolute`, `writeFdOnce`, `rawErrno`) live in `src/compat/*` and re-export via `src/compat.zig` without altering `build.zig`.
- Platform-only helpers (`shouldIncludeNetworkInterface`, `networkSampleMatches`, `perSecond`, `normalizeArch`, `cpuUsagePercent`, `diskUsageFromDf`) live in `src/platform/common.zig`, and BSD-only helpers (`parseNetstat*`, `normalizeNetstatIfaceName`, `parseIfconfigLocalIp`, `sysctlInt`, `commandFirstLine`, `commandOutput`) live in `src/platform/bsd_common.zig`.
- Every new file under `src/` includes top-level comments to satisfy `check_comment_coverage.py`.
