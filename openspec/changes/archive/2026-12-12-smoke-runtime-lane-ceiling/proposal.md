# Proposal

## Why

A successful smoke run can test the wrong runtime and let an update through on misleading evidence. On amd64, dropping the revision masked stable Node.js 26.13.1-r1, while missing testing dependencies let the tilde run silently fall back from 26.15.0.

## What Changes

- Select ceilings by full version including Gentoo revision. Keep upstream update comparisons unchanged.
- Replace blanket testing accepts through the ceiling with stable plain lanes and exact, per-run tilde exceptions for the expected runtime and its necessary dependencies. Extend narrow discovery to testing-only Uv and Pdm Python slots.
- Respect explicit compiler pins within the cap. Prefer rust-bin at the Cargo union maximum and allow an eligible source fallback during resolution.
- **BREAKING** — Both standalone smoke and update gates fail at dependencies when the expected installation cannot be established. Record resolution, timing and installed versions in run logs.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `runtime-lanes` — Order eligible runtime releases by revision when upstream versions tie.
- `smoke-environment` — Constrain keyword discovery and verify runtime, pin or slot installation before building in either container type.

## Impact

The shared ceiling calculation, smoke planning, Portage configuration, container execution, tests and README are affected. Extra resolver passes and source builds can increase run time. Correct plain prefix runs may expose the Node.js 26.13.1-r1 header failure and hold dependent updates. Both lanes ship together without a waiver.

## Non-goals

No system-wide testing keywords, new CLI pins, compiler tracing, persistent probe cache, Gentoo patching, or changes to publication dependencies and held-unit recovery.
