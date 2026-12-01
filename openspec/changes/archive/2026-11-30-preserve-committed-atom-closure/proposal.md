# Proposal

## Why

A provider can prune the only version satisfying a committed consumer because reverse-dependency checks use planned consumer versions and worktree bodies. If the consumer commits later, fails, or is held, the provider can leave a broken signed overlay commit.

## What Changes

- Validate every signed `update` candidate using its committed parent and the unit's exact path changes.
- Keep provider versions required by retained consumers. Run the normal prune attempt once and allow a later update to remove any extra that becomes eligible afterward.
- Bind existing smoke gates to the candidate they exercised. Defer a changed candidate, restore the rejected unit's paths when safe, and report any assets already published.
- Apply the specified revision-sensitive equality rule for `bun-bin` compile pins.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `overlay-atom-closure` covers committed-tree validation, reverse-dependency retention, rename-away, and failure diagnostics.
- `runtime-lanes` defines exact-set convergence when committed dependencies require extras.
- `update-apply` covers isolated commit ownership and safe candidate rejection.
- `update-smoke-gate` binds the existing gates to the candidate tree.

## Impact

Affects overlay Git staging and signing, atom matching, GitMv preparation, DepsAndAssets pruning, smoke snapshots, and failure recovery. Updates may be deferred when another commit changes a gated candidate. An inherited closure violation can block unrelated commits until repaired.

## Non-goals

- A second prune pass, automatic re-gating, or a new package selection rule.
- The deletion-only smoke matrix and held-entry format, which belong to the prune-gating follow-up.
- A broader change to version matching for other providers or to Portage dependency evaluation.
