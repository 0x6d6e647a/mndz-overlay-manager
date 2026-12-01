# Proposal

## Why

A full progress bar can appear while preflight is still running, and concurrent smoke items overwrite one another's stage descriptions. On smaller terminals long reasons wrap outside the area the renderer clears, while retained rows can push active work out of view.

## What Changes

- Count completed work and report the current action independently. Protect worker updates during animation.
- Give each active standalone smoke item a row beneath an aggregate item count.
- Label and group package states, placing the action before the step bar. Show outcome counts when a skip or failure occurs.
- Wrap to the terminal width and bound the panel height. Preserve every skip and failure reason after the panel clears.

## Capabilities

### New Capabilities

### Modified Capabilities

- `cli-activity` gains completion-based counters, concurrent smoke rows, explicit states and viewport-aware rendering, including revised row retention.

## Impact

Affects interactive stderr, progress callbacks in the CLI, check/apply and smoke paths, progress tests and README usage guidance.

## Non-goals

Changes to package selection, run scheduling, smoke outcomes, machine stdout formats, exit policy and metrics schema are outside scope.
