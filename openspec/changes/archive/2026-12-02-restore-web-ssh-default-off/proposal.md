# Proposal: Restore Web SSH & Remote Exec Disabled by Default

## Why
Removing remote shell and remote exec broke existing Komari users who rely on Web SSH and panel tasks, while leaving remote control enabled by default created an unnecessary security exposure.

## What Changes
- Restore `src/terminal/terminal.zig`, `src/third_party/zigpty/*`, `src/protocol/task.zig` execution, and `.exec` / `.terminal` dispatch in `src/protocol/report_ws.zig`.
- Change `disable_web_ssh` default to `true` (fail-closed) and add explicit opt-in flags (`--enable-web-ssh`, `AGENT_ENABLE_WEB_SSH`, JSON `enable_web_ssh`) with strict boolean validation and same-layer conflict fail-closed handling.
- Gate v2 `capabilities` dynamically (`["ping", "message", "event"]` when disabled) and validate terminal `request_id` before queuing workers.
- Expand unit and E2E tests for default-off, precedence, fail-closed, and terminal/exec behavior.

## Non-Goals
- Do not auto-enable remote shell on upgrade or alter existing `kcov` CI gate scope.
