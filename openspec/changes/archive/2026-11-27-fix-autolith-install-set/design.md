# Design

## Context

The held 0.67.57 and 0.70.0 candidates failed after installation, with a missing `VERSION` followed by Git clone status 128. The 0.67.47, 0.67.57, and 0.70.0 ebuild bodies matched. Scratch ASDF metadata loading passed after restoring `VERSION`, but the active probe still rejected the tree even after all 336 recorded hashes matched. The cause of that remaining rejection is unverified. The recovery probe passed independently.

## Goals / Non-Goals

**Goals**

- Make installed runtime inputs and Git provenance consistent with the packaged cores.
- Exercise the exact non-root recovery path and make stale-image guidance actionable.
- Give each installed regression check a known failure case and capture output by lane.

**Non-goals**

- A parallel manager-side build-tree install validator or a new package-selection interface.
- Broad audits, upstream changes, and policy changes listed in the proposal.

## Decisions

1. Use one tracked selection after package source modifications and SBCL identity stamping. Fabricate and pack Git provenance from that selection before building either core, then stage the same selected contents. Preserve usable refs and the stat-less index. Keep runtime Qlot and synthetic SBCL sources as explicit exclusions from tracking and require clean porcelain. Clear UIOP's cached temporary directory before dumping either core so an installed process resolves temporary storage from its own environment. Keeping the old independent selections would preserve the cause of the tree drift. Installing the whole checkout would expand the payload unnecessarily.
2. Validate at the end of `src_install`, where both manifests and the staged share tree exist. Read exactly one form per manifest with read-time evaluation disabled. Require the active v1 manifest and nested record with a nonempty list of relative path and blob pairs. Reject malformed paths, paths escaping share, and missing or unreadable regular files. The recovery v2 manifest has a commit and named blobs, with no source-file list. Validate its schema and packaged commit and use the builder's existing path mapping or a build-produced input list for recovery coverage. Report missing paths through the failed Portage phase. Check onboarding separately because the active manifest does not record it. Emit an active-probe post-install warning where the installed runtime can be probed reliably. The installed smoke probe must pass.
3. Keep Git trust scoped to the wrapper with entries for both share and share's `.git`. Git 2.56.1 reproduced exit 128 with one entry and exit 0 with two under its ownership-test switch. Require a genuine foreign-owned clone during acceptance. Use the package's actual runtime environment in smoke. Prefer a shared package-owned setup over duplicated exports or sourcing an executable wrapper. The Gentoo bootstrap stub returns a defined nonzero status with re-emerge guidance and is tracked before the builds. Upstream telemetry and installation-kind semantics stay in place.
4. Reuse existing independent non-root offline smoke checks and version assertions. Use disposable baselines for both original versions. Prove each new check detects its specific fault. The recovery probe is expected to pass on the original 0.67.47 core and needs its own invalid-core fixture.
5. Force failure with an executable SBCL shim that delegates probes and recovery to real SBCL, but returns a distinctive failure from normal active-core execution. Use fresh user state. Require the injected status, the pristine source marker, successful candidate version output, and a checkout at packaged HEAD. A nonexistent SBCL path may trigger launcher substitution. For a broken baseline that cannot enter the active core, capture its natural failure or force only the active source path while preserving real recovery.

## Risks / Trade-offs

- Active probe mismatch after restoring `VERSION` → Compare the fresh build's runtime identity and discovered input list and require a passing installed probe in each lane.
- Manifest schema drift or omissions outside the active record → Fail with a diagnostic for unsupported formats and check required runtime data separately.
- Baseline clone simulation and retained state can conceal bugs → Use root-owned containers, a real smoke user, fresh XDG state, and assert pristine checkout identity.
- A negative startup grep can conceal helper failures → Exercise the relocated worker and default tool registry offline and prove sensitivity with a missing or misdirected helper.

## Migration Plan

Build and test the original snapshots. Ship the same-PV repair as `0.67.47-r1`, validate both SBCL lanes and the operator emerge, then regenerate package metadata and follow the overlay's signed commit flow. Run a fresh update through the gate for the latest eligible version. The latest fetched upstream tag during exploration was `v0.71.1`. Keep the held 0.70.0 patch and unpublished assets as baseline evidence. If release acceptance fails, hold publication and diagnose using the staged or smoke logs.

## Open Questions

The precise bounded offline helper invocation is an implementation verification item. It must positively exercise the relocated helper without opening a provider session. The unexplained scratch active probe rejection is also a verification item, with successful fixed probes required in both planned lanes.
