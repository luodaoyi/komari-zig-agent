# Proposal: Split Oversized Protocol/Terminal Modules and Expand Tests

## Why
`src/protocol/http.zig` (1,300 lines), `src/terminal/terminal.zig` (864 lines), and `src/protocol/report_ws.zig` (842 lines) mix multiple responsibilities in single files and duplicate `readLine` and `uriPathQuery`.

## What Changes
- Split `src/protocol/http.zig` into focused submodules under `src/protocol/http/` (`url.zig`, `proxy.zig`, `response.zig`) with `http.zig` as a clean facade preserving all public symbols.
- Deduplicate `readLine` (shared with `ws_client.zig`) and `uriPathQuery` (shared with `ping.zig`).
- Extract terminal input/control parsing from `src/terminal/terminal.zig` into `src/terminal/protocol.zig`.
- Extract v2 HTTP pull/report/event tracking from `src/protocol/report_ws.zig` into `src/protocol/report_ws_v2.zig`.
- Expand concise, leak-checked unit tests for the extracted submodules and edge cases without breaking CI's `kcov` gate.

## Non-Goals
- Do not modify `src/platform/*`, `src/compat*`, `src/protocol/task.zig`, `src/report/netstatic.zig`, `src/update.zig`, `src/net.zig`, or `build.zig`.
