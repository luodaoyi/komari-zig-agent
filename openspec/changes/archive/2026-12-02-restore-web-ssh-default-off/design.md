# Design: Fail-Closed Remote Control Opt-In

- `Config.disable_web_ssh` defaults to `true`.
- Precedence remains `JSON > Env > CLI > Default`. Within a single layer (JSON or Env), `applyFailClosedWebSshPair` ensures any disabling or malformed value forces `disable_web_ssh = true` regardless of key order.
- `report_ws.zig` advertises `exec` and `terminal` in v2 `agent.pull` capabilities only when `disable_web_ssh == false`, validates `http.isSafeTerminalRequestId` before spawning terminal workers, and rolls back `markV2EventSeen` on queue errors.
- `terminal.zig` returns `startDisabledMessage()` instructing explicit `--enable-web-ssh` opt-in when disabled.
