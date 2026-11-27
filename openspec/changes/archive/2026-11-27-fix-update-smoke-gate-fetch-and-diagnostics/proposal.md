# Proposal

## Why

The update smoke gate rejects published distfiles needed to build overlay dependencies from source. This blocks Codex ACP and can block full-path Gas Town updates. The failure detail can also bury the rejected URL or a failed check's cause beneath incidental output.

## What Changes

- Require staged distfiles for each assets release the gated unit will publish, including a freshly harvested Codex V8 snapshot. Route other URLs through Portage's normal fetch and resume commands.
- Report the failed fetch URL, specific build diagnostic, or short check failure reason in the smoke error. Carry the same reason into update gate errors and held metadata.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `update-smoke-gate` defines the scope of staged fetching, dependency fetches after settlement, and diagnostics in held entries.
- `smoke-command` defines the logged diagnostic shared by standalone smoke and the update gate.

## Impact

The affected paths are update materialization and gate setup, the smoke container's fetch and process diagnostics, the smoke check runner, and their tests. Existing package targets and outcome formats still apply.

## Non-Goals

- Temp-space admission, retention, or cleanup.
- Overlay ebuild fixes, including Codex's GLib dependency.
- Dependency binpkgs, dependency prefetching, or changes to gate scheduling.
