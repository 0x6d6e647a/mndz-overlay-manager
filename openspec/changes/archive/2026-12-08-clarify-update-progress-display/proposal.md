# Proposal

## Why

Single-space column gaps make live package rows hard to scan. The update gate also repeats the package name in its action, pushing the smoke stage toward the right edge of the terminal.

## What Changes

- Use two spaces between state, package or smoke item, and action in the shared multi-progress panel. Fall back to single-space separation when the wider layout would force a wrap.
- In update apply, show the exact version in the package column whenever the current step or wait belongs to one version. Use the package name alone for package-wide or multi-version work.
- Show the smoke type, current stage when available, and active lane when present in the update gate action.

## Capabilities

### New Capabilities

### Modified Capabilities

- `cli-activity` covers readable column gaps, version-aware apply labels, and concise gate actions.

## Impact

The shared terminal renderer, update apply status reporting, and gate status reporting need updates. Renderer and apply tests cover the display and version transitions.

## Non-goals

- CLI target selection, automatic version selection, and gate execution policy are outside scope.
- Standalone smoke item labels and diagnostic formats are outside scope.
