# code-deduplication Specification

## Purpose

Ensure cross-module, platform, BSD, and test utilities maintain a single canonical shared implementation without per-file duplication.

## Requirements

### Requirement: Single Canonical Shared Helpers
Cross-module and platform utilities SHALL have a single canonical implementation instead of per-file copies.

#### Scenario: Compat and platform helper reuse
- **WHEN** `platform/*`, `report/netstatic.zig`, `protocol/task.zig`, `update.zig`, or `net.zig` need `csvMatches`, `globMatch`, `civilFromTimestamp`, `readSmallFile`, `copyFileAbsolute`, `utf16BufLen`, or `rawErrno`
- **THEN** they call the shared `compat` or `platform/common.zig` / `platform/bsd_common.zig` implementation with identical observable behavior
