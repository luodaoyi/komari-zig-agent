# Proposal: Deduplicate Shared Platform, Compat, and Test Helpers

## Why
Multiple copies of `csvMatches`, `globMatch`, `civilFromTimestamp`, `readSmallFile`, `copyFileAbsolute`, `writeFdOnce`, `rawErrno`, `utf16BufLen`, BSD `netstat`/`ifconfig`/`sysctl` parsers, platform metric helpers, and JSON test assertion helpers have accumulated across modules, increasing maintenance and drift risk.

## What Changes
- Consolidate cross-module primitives into `src/compat/*` (`format.zig`, `time.zig`, `fs.zig`, `posix.zig`) and re-export from `src/compat.zig`.
- Consolidate platform-shared helpers into `src/platform/common.zig` and BSD-shared (`darwin.zig` + `freebsd.zig`) helpers into `src/platform/bsd_common.zig`.
- Consolidate duplicated JSON test assertion helpers into `test/json_test_helpers.zig` and expand cross-OS parsing unit tests.

## Non-Goals
- Do not modify `src/protocol/http.zig`, `src/protocol/ws_client.zig`, `src/protocol/ping.zig`, `src/terminal/*`, `src/protocol/report_ws.zig`, or `build.zig`.
