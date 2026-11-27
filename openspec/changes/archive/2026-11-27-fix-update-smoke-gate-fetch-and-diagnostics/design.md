# Design

## Context

See [the proposal](proposal.md) for motivation. `runUnitGate` snapshots committed `HEAD` plus the gated package's own files. Portage resolves dependencies from that view and excludes overlay packages from binpkg use. The current shim checks the entire assets download prefix against a per-unit staging directory. Process and check failures use separate diagnostic paths.

## Goals / Non-Goals

**Goals**

- Keep staged fetching tied to the unit's actual publish plan and preserve Portage's Manifest verification.
- Report the cause through the existing process and check failure paths, including the held entry.

**Non-Goals**

- Resolve dependencies outside Portage or change snapshot and settlement semantics.
- Add log line offsets, a new log format, or new held metadata fields.

## Decisions

### Carry all intended publish tags

Derive the primary tag from the same `releaseTag pn pvNoRev` value used to publish. Add `rustyV8ReleaseTag ver` only for a newly harvested snapshot with a planned publish. Carry the tag set from the full-path `UnitTail` through `gateUnitStep`, `GateRequest`, and `runUnitGate` to `StagedFetch` and `fetchShimScript`. The held entry's primary `release` value continues to describe the primary asset release. Reuse-path and `GitMvAndManifest` units carry an empty tag set.

Install the shim for a nonempty tag set even when its staged directory is empty. Match the exact configured release download prefix followed by a protected tag and a literal slash before looking up the URI basename. Copy to Portage's requested destination filename so temporary downloads work. Requests outside those tag paths delegate to the captured stock command, preserving the fetch versus resume selection and its exit status.

The scheduler still waits for recognized selected direct dependencies to settle before taking the snapshot. A committed provider has published and verified assets. A held provider's consumer resolves from `HEAD`, which may contain an earlier version or no satisfiable version. Stock fetch exposes missing or invalid published assets as actual dependency failures. Prefetching would duplicate Portage resolution and transfers. Overlay binpkgs would change what the gate builds.

### Select a concise diagnostic at the source of each failure

For process stages, prefer the shim's explicit URL on a terminal fetch failure. For stock failures, use Portage's download failure and the associated final attempted URL when it is identifiable. An isolated mirror 404 is insufficient evidence of failure. Retain the Portage error and its explanation for compile failures. Surface a specific missing pkg-config package when present. Exclude the known loopback notice from the generic nonblank fallback. Preserve disk-full and configure-cache notes.

For check commands, retain the failed expectation or timeout. Use a bounded excerpt, giving priority to a recognizable condition and its explanation before falling back to the last useful nonblank line. Prefer the missing `VERSION` condition in the Autolith version fixture and the undefined function in the registry fixture. Keep the full command, output, and traceback in the check log. Limit summary verbosity without truncating an identified failed fetch URL.

The existing failure result carries the reason and stage log path to the standalone smoke error, gate error, and held detail. The update progress row continues to use its existing 60-character display budget. Run metrics and stdout outcome formats continue to report stages and check names.

## Risks / Trade-offs

- Tag matching can accidentally serve staged bytes for another release. Test slash boundaries, overlapping tag names, and a shared basename across tags.
- A mirror 404 or a warning can appear before the actual failure. Use the recorded fetch and check fixtures to pin precedence.
- Live verification depends on release availability, cold distfiles, and a compatible lane. A missing published dependency asset legitimately fails the gate. Codex may build successfully if the verification environment already supplies GLib.

## Migration Plan

The change ships with the manager binary and requires no metadata migration.
