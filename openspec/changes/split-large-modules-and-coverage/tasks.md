# Tasks: split-large-modules-and-coverage

- [ ] Split `src/protocol/http.zig` into `src/protocol/http/{url,proxy,response}.zig` and deduplicate `readLine` (`ws_client.zig`) and `uriPathQuery` (`ping.zig`)
- [ ] Extract `src/terminal/protocol.zig` from `src/terminal/terminal.zig` while preserving public API
- [ ] Extract `src/protocol/report_ws_v2.zig` from `src/protocol/report_ws.zig` while preserving public and `*ForTest` APIs
- [ ] Add concise, leak-checked unit tests in `test/http_test.zig`, `test/ws_client_test.zig`, `test/ping_test.zig`, `src/terminal_test.zig`, and `report_ws_v2_test.zig`
- [ ] Verify `zig build test`, `check_comment_coverage.py`, no BOM, and cross-compile `x86_64-linux-musl`, `x86_64-freebsd`, `x86_64-macos`
