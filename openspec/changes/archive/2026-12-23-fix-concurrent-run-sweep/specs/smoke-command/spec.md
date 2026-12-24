# Spec Delta

## ADDED Requirements

### Requirement: Container failures have their own stage

A run SHALL fail with stage `container` when its container could not be created or started, was not started because an earlier container's removal is unconfirmed, failed its setup script, or stopped before the run finished. This stage SHALL take the place of the step that was running. A failure while the container is still running SHALL keep its own stage.

#### Scenario: Container removed during the package step

- **WHEN** another program removes a run's container while the package step is running
- **THEN** the run's outcome is `fail: container`

#### Scenario: Setup script fails

- **WHEN** the script that configures Portage in the container fails
- **THEN** the run's outcome is `fail: container` and the reason names the setup and its log file

#### Scenario: Package fails in a healthy container

- **WHEN** the package step fails and the container is still running
- **THEN** the run's outcome is `fail: build`

### Requirement: Container failure reasons name the interrupted step

When a run's container stopped before the run finished, the failure reason SHALL say that the container stopped, name the step that was running, and include that step's own diagnostic and log path.

#### Scenario: Stopped during build

- **WHEN** a run's container stops during the package step
- **THEN** the logged reason says the container stopped during `build` and names the build log

## MODIFIED Requirements

### Requirement: One result line per run on stdout

When a run finishes, or an ebuild is skipped or failed without a container, `smoke` SHALL write exactly one line to standard output: the ebuild atom `category/package-PVR`, the smoke type label `[native]` or `[prefix]`, the lane label in parentheses when the run has one, a colon, and the outcome. The outcome SHALL be `pass`, `skip: <reason>`, or `fail: <stage>`, where the stage is `plan`, `container`, `dependencies`, `build`, or `check` followed by the names of the failed checks. Lines SHALL appear in run order.

#### Scenario: Pass line with a lane

- **WHEN** the tilde-lane native run of `dev-util/beads-1.3.4` passes on amd64
- **THEN** stdout contains `dev-util/beads-1.3.4 [native] (dev-lang/go ~amd64): pass`

#### Scenario: Failed checks are named

- **WHEN** the prefix run of `dev-lisp/qlot-1.8.4` installs and its check named `version` fails
- **THEN** stdout contains `dev-lisp/qlot-1.8.4 [prefix]: fail: check version`

#### Scenario: Build failure

- **WHEN** the package step of a run fails
- **THEN** that run's line ends with `fail: build`

#### Scenario: Label with a single type

- **WHEN** the operator runs `smoke --type native deno-bin` and the run passes
- **THEN** stdout contains `dev-lang/deno-bin-<PVR> [native]: pass`

#### Scenario: Container failure

- **WHEN** the container of a run cannot be created
- **THEN** that run's line ends with `fail: container`
