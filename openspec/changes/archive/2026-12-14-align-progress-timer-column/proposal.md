# Proposal

## Why

Elapsed times on the update progress panel follow each row's final field with a single space. Different action and fraction lengths make timers drift across rows and harder to scan.

## What Changes

- Give RUNNING and WAITING their own elapsed-time columns, with at least two terminal cells between each timer and the preceding field.
- Place each column using the widest single-line row in its group whose timer has reached 30 seconds, including rows folded by viewport height.
- Hide the column for its whole group when it cannot fit and restore live elapsed values when space returns.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `cli-activity` gains per-state elapsed-time alignment and a group-wide fit rule.

## Impact

The update progress renderer, its timer tests, the CLI activity spec, and the README's update progress description are affected.

## Non-goals

- Timer eligibility, clock and reset behavior, and duration formatting.
- Changes to CLI flags, configuration, or sequential progress panels.
