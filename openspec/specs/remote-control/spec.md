# remote-control Specification

## Purpose

Keep Web SSH and remote command execution enabled by default for backward compatibility with existing installations. Support explicit opt-out, fail closed on configuration conflicts or invalid explicit booleans, and validate terminal requests.

## Requirements

### Requirement: Default-On Remote Control with Explicit Fail-Closed Opt-Out
The agent SHALL enable Web SSH and remote command execution by default (`disable_web_ssh = false`) when no disable option is supplied, preserving backward compatibility with existing installations.

#### Scenario: No disable option supplied
- **WHEN** the agent starts without a disable option and the remote-control configuration is valid
- **THEN** `disable_web_ssh` is `false`

#### Scenario: Remote control explicitly disabled
- **WHEN** the effective configuration disables remote control via `--disable-web-ssh`, `AGENT_DISABLE_WEB_SSH=true`, JSON `disable_web_ssh: true`, or `--enable-web-ssh=false`
- **THEN** `disable_web_ssh` is `true`, remote exec returns `"Remote control is disabled."` with exit code `-1`, and v2 `agent.pull` advertises only `["ping", "message", "event"]`

#### Scenario: Same-layer conflict or invalid explicit boolean
- **WHEN** a config layer supplies conflicting remote-control options or an invalid explicit boolean for remote control
- **THEN** the agent fails closed (`disable_web_ssh = true`) regardless of key order

### Requirement: Terminal Request Validation
The agent SHALL validate terminal `request_id` values (`1..256` URL-safe characters) before spawning a terminal session.

#### Scenario: Path traversal or whitespace in request_id
- **WHEN** the server sends a terminal event with `../etc/passwd` or spaces in `request_id`
- **THEN** the agent drops the request without connecting to `/api/clients/terminal`
