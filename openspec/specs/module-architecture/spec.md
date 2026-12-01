# module-architecture Specification

## Purpose

Preserve clean vertical module boundaries and facade compatibility when splitting oversized protocol and terminal modules.

## Requirements

### Requirement: Facade-Preserving Vertical Module Splits
Splitting oversized protocol or terminal modules SHALL preserve all existing public APIs and test hooks without duplicating helper functions.

#### Scenario: Facade compatibility and deduplication
- **WHEN** `http.zig`, `terminal.zig`, or `report_ws.zig` are split into focused submodules
- **THEN** all existing callers and `*ForTest` exports remain compatible and `readLine` / `uriPathQuery` have a single shared implementation
