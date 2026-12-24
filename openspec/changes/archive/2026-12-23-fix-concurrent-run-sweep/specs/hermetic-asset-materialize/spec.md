# Spec Delta

## MODIFIED Requirements

### Requirement: One container session per full-path unit

When `update` full-path materializes a DepsAndAssets unit, the program SHALL use **one** Docker container session for that unit’s language work (clone, ecosystem toolchain, pack to unit `out/`). The session SHALL be created and started before those commands, each language/`git`/`tar`/`pycargoebuild` (and equivalent) invocation SHALL run as `docker exec` into that session (not a new `docker run` per command), and the session SHALL be removed when that unit’s materialize ends (success or hard-fail). Sequential PVs of the same package SHALL use sequential sessions (a new session per unit). Concurrent package jobs under `--jobs` MAY have one live session each. Reuse-path units SHALL NOT start a materialize session. PID 1 in the session MAY be a long-sleep (or equivalent) so exec can attach; the program SHALL NOT use a restart policy that brings the container back after remove.

The session SHALL be named so an operator can identify it while it runs (name containing a product prefix, the run id, category, package, and PV, with `/` replaced so the name is a legal Docker name). The session SHALL carry the owner labels specified by `leftover-sweep` so leftovers can be swept. After start, the program SHALL wait until the session is running before the first exec, or hard-fail that unit. If session create/start fails, that unit SHALL hard-fail. If an exec fails because the session is not running, that unit SHALL hard-fail; the program SHALL NOT silently open a replacement session for that unit.

At the start of a mutate that will full-path materialize, the program SHALL best-effort remove leftover product-labeled materialize sessions whose owner is gone, as specified by `leftover-sweep`. Sweep SHALL NOT hard-fail the run. Sweep SHALL NOT remove sessions whose owner is alive (another concurrent run). At unit end the program SHALL `docker rm -f` that session (and `--rm` MAY also be set on create). Failed units keep the host unit directory as specified by `temp-workspace`; the program SHALL NOT keep the container after the unit ends solely for debugging.

#### Scenario: Cargo extract uses one session

- **WHEN** full-path materialize runs for a Cargo unit whose lock lists many registry crates
- **THEN** the program starts one materialize container for that unit
- **AND** crate extract `tar` invocations run as `docker exec` into that container
- **AND** the container is removed when that unit’s materialize ends

#### Scenario: Sequential PVs get sequential sessions

- **WHEN** a package job full-path materializes two PVs in order
- **THEN** the second PV does not reuse the first PV’s container
- **AND** at most one of those two sessions is live at a time for that package job

#### Scenario: Session create failure hard-fails the unit

- **WHEN** full-path materialize cannot create or start the unit session
- **THEN** that unit hard-fails
- **AND** the program does not fall back to host language toolchains

#### Scenario: Exec into a dead session hard-fails the unit

- **WHEN** a language command is issued and the unit session is not running
- **THEN** that unit hard-fails
- **AND** the program does not start a new session for the same unit to retry that command

#### Scenario: Named session is visible while the unit runs

- **WHEN** a full-path unit session is running for category `dev-util`, package `mise`, PV `2026.8.12`
- **THEN** `docker ps` lists a container whose name includes `mndz-mat-`, the run id, `dev-util`, `mise`, and `2026.8.12`

#### Scenario: Leftover session from a dead CLI is swept

- **WHEN** mutate starts and a product-labeled materialize container exists whose owner is gone
- **THEN** the program removes that container
- **AND** mutate does not hard-fail solely because that leftover existed

#### Scenario: Live concurrent run is not swept

- **WHEN** mutate starts and a product-labeled materialize container exists whose owner is alive, whatever path that command was started from
- **THEN** the program does not remove that container as a leftover
