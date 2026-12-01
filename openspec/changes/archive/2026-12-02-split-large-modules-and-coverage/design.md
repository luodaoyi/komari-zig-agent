# Design: Vertical Module Splits with Facade Re-Exports

- `src/protocol/http.zig`, `src/terminal/terminal.zig`, and `src/protocol/report_ws.zig` remain the public entry points and re-export all existing `pub` types, constants, and functions (including `*ForTest` hooks) so callers and `build.zig` require zero signature changes.
- Submodules live alongside or under each owner directory (`src/protocol/http/*.zig`, `src/terminal/protocol.zig`, `src/protocol/report_ws_v2.zig`) and include top-level comments for `check_comment_coverage.py`.
- `readLine` and `uriPathQuery` are exported from `http.zig` (or its submodules) and reused by `ws_client.zig` and `ping.zig` (which already exist inside the same `src/protocol/` tree).
