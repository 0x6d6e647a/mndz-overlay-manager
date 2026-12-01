# Proposal

## Why

Overlay publication currently checks credentials against `origin`, checks sync against the branch's upstream, and lets Git select the destination and refspecs for the push. A run can therefore write to a different endpoint or update refs beyond the branch it checked.

## What Changes

- Resolve one overlay publication target from the current branch's configured upstream, including its remote, destination branch ref, and effective URL. Use it for SSH readiness, the fresh sync check, publication, and recovery.
- **BREAKING** — A publishing run rejects distinct effective fetch and push URLs, multiple push URLs, and mirror mode on the upstream remote before signing or publication.
- After each signed overlay commit, push its object ID to the resolved destination ref without force. Keep the Git Operations check, commit and push ordering, and publication halt with local commit retention on failure.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `overlay-push` binds preflight, the single-ref push, and recovery to the same upstream target.
- `ssh-agent-session` identifies the resolved overlay endpoint as the input to the shared transport and identity checks.

## Impact

The update spine, overlay Git helpers, commit and push wiring, recovery diagnostics, and README need updates. Tests cover both the injected publication flow and actual ref changes in local bare repositories.

## Non-goals

- Changing assets repository sync, push, or release behavior.
- Changing the per-unit publication sequence, smoke gates, or SSH agent lifecycle.
