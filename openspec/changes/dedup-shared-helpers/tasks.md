# Tasks: dedup-shared-helpers

- [ ] Move cross-module helpers (`csvMatches`, `globMatch`, `utf16BufLen`, `civilFromTimestamp`, `readSmallFile`, `copyFileAbsolute`, `writeFdOnce`, `rawErrno`) into `src/compat/*` and remove duplicates in `task.zig`, `netstatic.zig`, `update.zig`, `net.zig`, and `platform/*`
- [ ] Extract shared platform helpers into `src/platform/common.zig` and BSD helpers into `src/platform/bsd_common.zig`, updating `darwin.zig`, `freebsd.zig`, `linux.zig`, and `windows.zig`
- [ ] Extract `test/json_test_helpers.zig` and add cross-OS parsing unit tests for `bsd_common`, `common`, and `compat`
- [ ] Verify `zig build test`, `check_comment_coverage.py`, no BOM, and cross-compile `x86_64-linux-musl`, `x86_64-freebsd`, `x86_64-macos`
