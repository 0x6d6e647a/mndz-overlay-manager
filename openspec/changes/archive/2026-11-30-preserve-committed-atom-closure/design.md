# Design

## Context

See [proposal.md](proposal.md) for the failure mode. The ebuild exclusion protects a worktree observation and mutation. The overlay repository lock separately serializes cache generation, Git staging, commits, and pushes. Gates run outside that lock. The current snapshot copies a package directory and package cache entries, while the current signer commits the shared index after adding unit paths.

## Goals / Non-Goals

### Goals

- Give early provider guards and the authoritative validation a committed view of consumers and providers.
- Give smoke and signing a common tree identity for GitMvAndManifest and DepsAndAssets units.
- Preserve GPG readiness, exact-commit push behavior, and existing partitioning of wait, gate, and repository work.

### Non-Goals

- Deletion-only smoke selection and held metadata.
- New runtime-lane edges or a second pass over provider prunes.
- Changes to signing and staging for assets or standalone gencache.

## Decisions

1. **Build a path-scoped immutable candidate.** After Manifest and egencache, capture the unit delta against its base, including deleted ebuilds and stale cache entries. Seed an isolated index from the committed parent and apply that delta to get a tree ID. Preserve the original delta across rebases. Check unit paths for competing changes before rebasing. Use the same tree to generate the read-only gate snapshot. Copying the whole package directory admits unrelated local changes, and staging through the shared index admits preexisting staged changes.
2. **Make the repository lock the final authority.** Route the normal publication tail, the delayed GitMv commit after image ensure, and the direct prune commit through the same closure guard. Under the lock, rebuild against the latest HEAD as needed, check closure, and compare tree IDs for gated units. Sign the accepted tree with the configured overlay signing key and the existing readiness and terminal environment. Use an isolated detached signing checkout with `git commit -S` and verify its tree and parent before advancing the overlay branch with an expected-parent comparison. Reconcile only unit entries in the live index under Git's index locking and preserve other entries. Handle a post-advance index error as a committed outcome with recovery details. Push the resulting commit ID using the existing checked publication target and halt behavior.
3. **Read early guards from the committed parent plus the proposed ebuild changes.** For reverse-dependency keep, start with all existing candidate provider ebuilds and test removals in a stable order against the remaining set. Keep every ebuild at a planned PV as required by the lane contract. Evaluate version and SLOT alternatives from the candidate and retain the concrete revisions that satisfy the needs. For GitMv, evaluate the actual rename or bun-bin add-and-keep result before publishing ebuild mutations. A locked final check still handles a HEAD change after either guard. Wait decisions may consult selected provider plans and re-observe the committed provider after a wait.
4. **Share the atom parser and matcher across observations.** Traverse the candidate's non-live ebuilds with their paths. Use the union of parent and candidate package keys to classify internal needs, including when a package has only live ebuilds or loses its last ebuild. Compare candidate violations to parent violations for diagnostics. A historical parse or read error that the candidate repairs must leave the candidate eligible. A candidate read or parse error fails closed with its path. For bun-bin equality, compare revisions in addition to PV and treat an omitted revision as zero. Preserve the existing tilde and SLOT rules.
5. **Defer stale gated candidates and recover unit changes.** A parent change can preserve the tree, for example after an empty commit. Reuse the gate in that case after rechecking closure. Otherwise report a retryable candidate rejection and end the unit for the run. Automatic re-gating can extend full-path publication and introduce retry loops. Check freshness before publishing assets where possible and again under the commit lock. Route final rejection through unit-scoped restoration. Restore a path only while its index and worktree still match the unit's recorded state. Preserve conflicting paths and report them, and report any assets already published.
6. **Preserve lock boundaries.** Read committed trees independently of worktree ebuild observations. Keep the existing ebuild exclusion around worktree observation and mutation. Take no package wait or smoke gate under either lock. Record successful commit and publish transitions at the existing points so that a later rejection cannot roll back an earlier commit.

## Risks / Trade-offs

- Concurrent successful commits can cause other gated units to defer even when the committed changes concern independent packages. A later update can retry those units.
- A strict scan exposes inherited violations during unrelated work. Report the consumer path and offending atom so operators can repair the overlay. Closure enforcement can be tried before asset publication to avoid unnecessary external effects.
- Reverse-dependency retention can leave extras for another run. The normal planning route must still admit prune-only work after the last committed pin disappears.
- Scan cost grows with the overlay. Parse and index each immutable tree once per validation and reuse observations by tree identity where practical.

## Migration Plan

Deploy with the normal update binary replacement. Existing repositories and held entries need no schema migration. Repair any reported inherited closure violations in the overlay before resuming unrelated updates.
