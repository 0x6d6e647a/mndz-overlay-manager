# Design

## Context

`CLI.Progress` computes group alignment and terminal fit from rendered text. Update rows use a package key for their lifetime, while version context lives in the apply work and gate session. The smoke callback currently formats the atom and stage together in the update status.

## Goals / Non-Goals

**Goals** include reusing the shared progress renderer and keeping the displayed version synchronized with the current action.

**Non-goals** include changing package job identity, execution ordering, and progress counters.

## Decisions

- Use two-space gaps in aligned text columns. Account for both gaps in the existing terminal-cell fit calculation and use its unaligned single-space fallback. A visible pipe would consume another cell per gap. Keep the spinner and state together, and retain the step bar spacing.
- Carry an optional exact ebuild version as display data on the package row. Keep package identity and sort order keyed by category/package. Publish the current status and version together so a redraw sees a consistent pair. A versioned job key would complicate row transitions and could affect package counts.
- Set the label from the version-scoped work when entering materialize, a unit wait, a gate run, or a publication step. Clear it when reporting package-wide work. A prune gate uses the current planned item's ebuild version while testing a retained ebuild. The smoke-only approach would leave other version-scoped steps without the same context.
- Format the gate action from the smoke type, stage, and existing lane label. Reuse the lane's existing punctuation. Keep full atom formatting in the gate's diagnostic paths and standalone smoke presentation.

## Risks / Trade-offs

- Long version labels can move aligned columns or trigger compact rendering. Cover both layouts using measured terminal widths.
- A stale version could identify the wrong work after a transition. Cover transitions between versions and from version-scoped to package-wide steps, including prune gates.

## Migration Plan

The change affects transient terminal frames and requires no data migration.
