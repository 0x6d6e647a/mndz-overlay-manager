# Design

## Context

See proposal.md for the observed fallback. Update.Runtime.Ceilings uses revision-insensitive comparisons for maxima. Smoke.Plan distinguishes revisions but carries only a merged Rust ceiling. Smoke.Container writes revisionless ranges, installs dependencies with --onlydeps and proceeds directly to build. Both gate and standalone runs share this path.

## Goals / Non-Goals

**Goals** — Keep the cap, expected installation and actual dependency resolution consistent for each run. Preserve the stable image baseline and existing per-package exceptions.

**Non-Goals** — Leave upstream release ordering, asset naming, CLI targeting, lane labels and container isolation unchanged. Installed package evidence cannot establish which executable every build invoked.

## Decisions

### Carry the expected atom separately from the upper bound (Q1, Q6, Q7)

Share a numeric revision tie-breaker across ceiling discovery, union merging and smoke deduplication. Normalize missing revisions to zero. Keep comparePV for upstream releases and runtime floors. A global comparison change would affect unrelated update decisions.

For DepsAndAssets Go, Npm, Bun, Cargo and Sbcl, carry the full ceiling through Smoke.Ceilings and Smoke.Plan. Use renderPV for masks, exact atoms and diagnostic versions. Retain provider eligibility at the Rust union maximum. For compile-pinned Bun, read the declared atom from the actual ebuild, preserving ~ versus = semantics. A floor alone loses the pin. Reject an unsatisfiable pin within the mask. Uv and Pdm carry the declared Python slot independently.

### Discover narrow exceptions inside the run (Q2–Q5, Q9, Q10, Q14)

After setup, keep overlay and definition accepts. Plain runs skip automatic keyword discovery. For Python check stable slot availability against the snapshot before granting a slot accept. A stable slot with broken dependencies fails normally. For tilde, grant only the eligible exact runtime version where needed. The overlay accept already covers Bun.

Use the session's native root or prefix owner and prefix wrapper for non-installing Portage resolution. Probe only the runtime, declared pin or testing-only slot. A package-wide probe could hide an unrelated missing dependency. Use a deterministic locale, no color and pretend mode with autounmask enabled, writes off, masks kept and USE and license proposals disabled. Keep raw stdout, stderr, status and duration.

Distinguish clean success from a recognized keyword proposal even when Portage exits nonzero. Parse only the keyword section, validate exact versioned atoms with the single host testing keyword, deduplicate and reject malformed, mixed or unexplained errors. Write validated data through the existing quoted configuration path. Confirm resolution with further changes disabled before installation. Keep exceptions local to this run. Static lists and shared caches risk stale results across images, USE settings and snapshots.

### Choose a single Cargo provider (Q8)

Try rust-bin first among providers at the ceiling. Check the actual ebuild's provider constraints and confirm selection with a non-installing dependency plan using the installation settings. This check cannot supply keyword suggestions. Keep provider-specific configuration provisional until selection succeeds. Discard it before trying source Rust if the binary is absent or demonstrably incompatible. Require the source provider to meet the same ceiling. Combining proposals would expose unrelated testing libraries. Ambiguous resolution, probe errors and build failures stop the run.

### Verify before building (Q11–Q13, Q15)

Keep the existing dependency-only installation to expose missing declarations. Query the installed package database in the same environment and effective root, matching the expected atom across installed versions. Record the selected provider, expected atom, accepts and observed versions or absence. An unrelated co-installed version cannot satisfy a pin. Treat query errors separately from absence. Route failures through FailDependencies with lane, expectation, observation and log path before Go checks or package build. Do not preinstall, retry or silently exempt missing runtimes. Only documented packaging exceptions qualify and none are assumed.

## Risks / Trade-offs

- Portage output changes → exercise recorded native and prefix transcripts and reject ambiguous results.
- Additional resolver passes and source builds → measure per-run time and retain existing binary package reuse.
- Stable Node.js 26.13.1-r1 uses host headers in RAP Prefix → surface the dependency failure and resulting holds without weakening the gate.

## Migration Plan

Deliver both lanes together. Recheck the managed snapshot before verification and compare expected versions with run logs. A changed Gentoo ceiling can remove the known prefix failure. No persistent state migration is needed. If rollback is necessary, revert the manager change as a unit and treat older successful logs as unverified.
