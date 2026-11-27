# Design

## Context

See [the proposal](proposal.md) for the build failure. The overlay checkout is the separate repository selected by the manager's `overlay-path` setting. Its sole Dolt ebuild is 2.7.3.

## Goals / Non-Goals

**Goals**

- Make ICU available to the native compiler and installed executable while preserving the ICU ABI rebuild relationship.
- Carry the dependency forward through the existing Go update workflow.

**Non-Goals**

- Repair test-enabled builds or Gastown's staged dependency fetching.

## Decisions

- Declare `RDEPEND="dev-libs/icu:="` and `DEPEND="${RDEPEND}"`. The build compiles against ICU headers, and `ldd /usr/bin/dolt` shows ICU 78 shared libraries. The slot operator records the resolved ICU subslot for rebuilds. The `gms_pure_go` alternative would select a different regex implementation and would require separate compatibility verification.
- Rename the existing ebuild to `dolt-2.7.3-r1.ebuild` and publish the revision first. Shipping only with the next upstream version would leave 2.7.3 broken until the newer version passes its gate. The same PV reuses the existing source and vendor archives and their thin Manifest entries.
- Let the targeted update select the next eligible PV. For a new PV without its own ebuild, `findTemplate` uses the latest discovered ebuild. The Go rewrite carries the donor's ICU assignments through to the generated ebuild.
- Set a test name and email in the smoke user's Dolt configuration before `gt install`. The container keeps that configuration for the town status check and discards it at teardown.

## Risks / Trade-offs

- Gastown's staged update gate can reject a published dependency vendor URL with `mndz: unstaged assets URL`. Standalone Gastown smoke uses ordinary fetching and provides the acceptance check for this revision.
- A failed newer-PV gate can leave a held unit. The published revision stays available and serves as the baseline while the later failure is investigated.

## Migration Plan

Run standalone smoke against the renamed revision, generate and verify its package cache, and push the signed overlay commits before invoking the targeted update. Verify the updated ebuild and cache carry ICU and confirm whether the runtime lane plan still needs 2.7.3. If follow-up repair is needed after publishing, use a new signed revision consistent with the overlay's revision policy.
