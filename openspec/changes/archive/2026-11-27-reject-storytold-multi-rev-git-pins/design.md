# Design

## Context

See [proposal.md](proposal.md). The full Cargo path opens a materialize session before cloning. Currently it invokes pycargoebuild, stages and packs crates, and then strips package-specific git entries. The update spine computes shared image requirements before unit materialization. Reuse carries forward an ebuild body and can skip generation.

## Goals / Non-Goals

**Goals**

- Reject the three known releases before any container-backed work.
- Prevent conflicting generated or reused literals from reaching Portage.
- Preserve pdfcraft 0.21.1 compatibility and normal Cargo update paths.

**Non-goals**

- Windows packaging or generalized target-graph reachability.
- Extending the early lock check to `CargoGitTagGenerateLock` or `CargoCratesIo`.
- Changing the overlay eclass or its direct-git and patch-pin prepare contracts.

## Decisions

1. **Q7 C — Validate both inputs.** Add the update-only lock check at the plan-to-apply handoff in `Update.Spine`, before classification, disk admission and image ensure. Check every relevant planned PV, including reuse and withheld work. Use the policy lock root and existing authenticated, bounded GitHub request path. Bind the inspected immutable revision to subsequent apply source selection. Convert rejection to `PlanHardFail` so ordinary progress, summary and exit behavior apply. A builder-only check starts too late for zero-container acceptance.
2. **Q7 C — Read the literal before Bash collapses keys.** In `buildCargoCratesTarball`, move the generated-body read and `stripWindowsOnlyGitCrates` ahead of `coPackCrates`, then validate the filtered body. Inspect the reused body before overlay write and Manifest. Reuse the assignment boundary logic where it fits. Tokenize the associative array, single-line quoted string and multiline quoted string as text. The legacy forms get parsing coverage and no new Gentoo eclass behavior. Group by crate key and distinct checkout, including URL and path for literal comparisons. Identical entries and cosmetic quoting differences are harmless. Missing assignments are valid. Keep the parser focused on supported literal assignments.
3. **Q10 B — Cover committed-lock `CargoGitTag` policies.** This includes all 13 Storytold apps and hk, mise, usage and Codex. The shipped locks of the four additional packages had no duplicated git names. A Codex raw-lock conflict may disappear after the existing strip. Treat a conflict whose survival is uncertain as provisional and resolve it from the filtered literal.
4. **Q9 B — Share a narrow compatibility exception.** Match `app-text/pdfcraft`, crate `winprint`, repository `https://github.com/storytold/winprint.rs`, and exactly one of these full commit pairs:

   - `5f80b9baf6b58937c401656634e42d33f00ddf49` and `bc06a7c48b768eb27a828c7986f6d2868b245ee0`
   - `5f80b9baf6b58937c401656634e42d33f00ddf49` and `72951d7455ebcab569fbd9386c513d3d9f53fb02`

   Both verified consumers were Windows-only. Cargo can still require target-specific checkouts during Linux workspace resolution. The archived `keep-target-table-git-crates` change records the FilmCraft regression caused by stripping such a checkout. The exception preserves literal entries and does not excuse an unrelated checkout ambiguity.
5. **Q11 A — Report on every selection.** Give a stable, sorted diagnostic with full revisions, checkout detail if needed, and exempt entries annotated when reporting a blocking conflict. Include the known Storytold bug pack path `computing/projects/mndz-overlay-manager/bugs/storytold/storytold-multi-rev-git-pins.typ`. Early rejection has no unit workspace. A later literal failure follows existing pre-gate work retention and produces no held entry. Operators can use `--exclude`. A persistent known-unsupported state is deferred because it needs separate invalidation, explicit-target and exit-status rules.

## Risks / Trade-offs

- A retag can invalidate the preflight result. Use the same resolved source for inspection and apply.
- Additional lock requests can cost time or fail. Reuse normal auth, network limits and error reporting. Report unavailable or invalid locks distinctly from conflicts.
- Unverified Windows-only pairs can fail the guard. Extend the exception only with evidence. Broad stripping would require offline resolution proof.
- The effectcraft held literal still needs reconstruction during implementation. Its public tag lock independently confirms all eight conflicts.

## Migration Plan

Document the failure under README update usage. Ship the guard with the existing update commands and package policy. No overlay migration is needed. Revisit the guard if T3 adds a representation that preserves multiple checkouts. The bug pack retains T3 and the unfiled T1 upstream report.

