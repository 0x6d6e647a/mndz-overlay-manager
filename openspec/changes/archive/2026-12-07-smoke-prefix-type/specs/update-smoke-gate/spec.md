# Spec Delta

## ADDED Requirements

### Requirement: Gates cover every smoke type

Every gated run that a PV gate, prune gate, or re-gate plans SHALL be performed as a native run and then as a prefix run. The prefix run SHALL start only after the native run of the same version and lane has passed. When the native run fails, the prefix run SHALL NOT start and the gate fails. The gate passes only when every native and every prefix run passes. There SHALL be no option that leaves out a type.

#### Scenario: Native fails first

- **WHEN** the native gated run of `dev-util/hk-2.13.0` fails in its package step
- **THEN** no prefix run of `dev-util/hk-2.13.0` starts and the gate fails

#### Scenario: Prefix fails

- **WHEN** the native gated run passes and the prefix gated run fails in check `version`
- **THEN** the gate fails and nothing for that unit is published or committed

#### Scenario: Two ceilings

- **WHEN** a unit's PV serves two distinct lane ceilings
- **THEN** its gate performs four runs, each ceiling's prefix run after that ceiling's native run passes

### Requirement: Prefix-unsupported packages pass the prefix part of the gate

When a package's smoke definition declares it unsupported in prefix, its prefix gated runs SHALL be recorded as `skip: prefix unsupported: <reason>` and SHALL NOT fail the gate. The gate then depends only on its native runs.

#### Scenario: Declared unsupported

- **WHEN** `dev-util/kiro-ide-bin`'s definition declares prefix unsupported and its native gated run passes
- **THEN** its gate passes and the prefix skip with its reason is logged

## MODIFIED Requirements

### Requirement: Gate prerequisites are set up only when work exists

When at least one unit needs work, including a prune-only unit, `update` SHALL verify the smoke prerequisites before any overlay mutation or materialize `docker build`. These are Docker 28.0 or newer, the containerd image store, and a host architecture that `smoke-prefix-image` supports. Failure SHALL exit with status `1` naming what is missing. When no unit needs work, `update` SHALL NOT check them, build either smoke image, or take a tree snapshot.

#### Scenario: Old engine with work

- **WHEN** a package needs work and the Docker engine reports version `27.5.1`
- **THEN** `update` exits with status `1` naming `28.0` before mutating any package

#### Scenario: Nothing to do

- **WHEN** no selected package needs work
- **THEN** `update` neither inspects the Docker engine version for smoke nor builds either smoke image

#### Scenario: Unsupported architecture with work

- **WHEN** a package needs work and the host architecture is not supported for prefix
- **THEN** `update` exits with status `1` naming the architecture before mutating any package

### Requirement: Smoke image, snapshot, and probe are ready before the first gate

When at least one unit needs work, including a prune-only unit, `update` SHALL ensure the native smoke image and the prefix image, take one tree snapshot for the command, and run the sandbox probe for each type, as specified by `smoke-image`, `smoke-prefix-image`, `smoke-environment`, and `smoke-prefix-environment`. This MAY overlap materialize image ensure and phase-1 work, and SHALL complete before the first gated run. On failure, units not yet started SHALL NOT start. Units already in progress SHALL hard-fail.

#### Scenario: Probe fails mid-run

- **WHEN** the sandbox probe fails while a GitMv unit has already renamed its ebuild
- **THEN** that unit hard-fails without being committed and no further unit starts
- **AND** the command exits with status `1`

#### Scenario: Cold prefix image

- **WHEN** `update` has work and no prefix image exists
- **THEN** the prefix image is bootstrapped before the first gated run, and no unit is committed if that bootstrap fails

### Requirement: Gate runs use the smoke definitions and environment

Each gated run SHALL use the container environment, checks, extra atoms, keywords, USE settings, network rules, and compile cache that a `smoke` run of the same ebuild, lane, and smoke type would use. The exceptions are the overlay view and fetch behavior this capability specifies.

#### Scenario: Same checks as smoke

- **WHEN** a unit for `dev-util/hk` is gated
- **THEN** its native and prefix runs execute the checks of `dev-util/hk`'s smoke definition

#### Scenario: Prefix gate uses the prefix environment

- **WHEN** a unit's prefix gated run starts
- **THEN** it runs in a container from the prefix image with the prefix compile cache, as a standalone prefix smoke run would
