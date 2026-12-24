# Spec Delta

## MODIFIED Requirements

### Requirement: Gate runs are the new PV per lane ceiling

A PV unit's gate SHALL consist of the smoke runs that the `smoke` command would plan for the unit's PV alone. That is one run per distinct lane ceiling the PV serves, or one run when it serves no lane, with the checks of the package's smoke definition, and the languages-off run that `smoke-command` specifies for an ebuild with language flags. Other on-disk versions SHALL NOT be run for a PV unit. The gate passes only when every one of its runs passes.

#### Scenario: Two lane ceilings

- **WHEN** the unit's PV `dev-util/beads-1.3.5` serves the plain Go lane (ceiling `1.26.11`) and the tilde lane (ceiling `1.27.4`)
- **THEN** the gate runs `dev-util/beads-1.3.5` twice, once per ceiling, and passes only if both pass

#### Scenario: Older versions are not run

- **WHEN** a PV unit is gated and `dev-util/beads-1.0.4` is also on disk
- **THEN** the gate does not run `1.0.4`

#### Scenario: Build fails only with languages off

- **WHEN** a unit's native run passes with all languages and its languages-off run fails to build
- **THEN** the gate fails and nothing for that unit is published or committed
- **AND** the gate error names the `(languages off)` run

### Requirement: Gates cover every smoke type

Every gated run that a PV gate, prune gate, or re-gate plans SHALL be performed as a native run and then as a prefix run. An added languages-off run is native only and runs between them. The prefix run SHALL start only after every native run of the same version and lane has passed. When a native run fails, the prefix run SHALL NOT start and the gate fails. The gate passes only when every native and every prefix run passes. There SHALL be no option that leaves out a type.

#### Scenario: Native fails first

- **WHEN** the native gated run of `dev-util/hk-2.13.0` fails in its package step
- **THEN** no prefix run of `dev-util/hk-2.13.0` starts and the gate fails

#### Scenario: Prefix fails

- **WHEN** the native gated run passes and the prefix gated run fails in check `version`
- **THEN** the gate fails and nothing for that unit is published or committed

#### Scenario: Two ceilings

- **WHEN** a unit's PV serves two distinct lane ceilings
- **THEN** its gate performs four runs, each ceiling's prefix run after that ceiling's native run passes

#### Scenario: One ceiling with language flags

- **WHEN** a unit's PV has language flags and serves one ceiling
- **THEN** its gate performs a native run, a native run with languages off, and a prefix run, each only after the previous one passes
