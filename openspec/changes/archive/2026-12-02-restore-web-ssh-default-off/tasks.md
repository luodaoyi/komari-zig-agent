# Tasks: restore-web-ssh-default-off

- [x] Restore PTY/terminal, `zigpty`, and remote command execution from baseline while preserving size/frame/header/TLS hardenings
- [x] Default `disable_web_ssh` to `true` and enforce fail-closed CLI/Env/JSON parsing
- [x] Gate v2 capabilities, validate `request_id`, and deduplicate `postV2Rpc`
- [x] Verify `zig build test`, `check_comment_coverage.py`, Windows E2E, 5-target cross-builds, and `ccs` Linux E2E matrix
