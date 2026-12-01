# remote-control Specification

## Purpose

Enforce fail-closed default-off remote shell and remote command execution semantics, explicit opt-in precedence, and strict terminal request validation.

## Requirements

### Requirement: Default-Off Fail-Closed Remote Control
The agent SHALL disable Web SSH and remote command execution by default (`disable_web_ssh = true`) unless explicitly enabled at runtime.

#### Scenario: No opt-in provided
- **WHEN** the agent starts without `--enable-web-ssh`, `AGENT_ENABLE_WEB_SSH=true`, `enable_web_ssh: true`, or `--disable-web-ssh=false`
- **THEN** `disable_web_ssh` is `true`, remote exec returns `"Remote control is disabled."` with exit code `-1`, and v2 `agent.pull` advertises only `["ping", "message", "event"]`

#### Scenario: Same-layer conflict or invalid boolean
- **WHEN** a config layer sets both `enable_web_ssh` and `disable_web_ssh` with one disabling or invalid value
- **THEN** the agent fails closed (`disable_web_ssh = true`) regardless of key order

### Requirement: Terminal Request Validation
The agent SHALL validate terminal `request_id` values (`1..256` URL-safe characters) before spawning a terminal session.

#### Scenario: Path traversal or whitespace in request_id
- **WHEN** the server sends a terminal event with `../etc/passwd` or spaces in `request_id`
- **THEN** the agent drops the request without connecting to `/api/clients/terminal`
