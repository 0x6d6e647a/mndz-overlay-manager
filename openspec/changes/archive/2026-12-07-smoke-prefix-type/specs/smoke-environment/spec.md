# Spec Delta

## MODIFIED Requirements

### Requirement: One fresh container per run

Each run SHALL use a new container created from the image of the run's smoke type (the smoke image for native runs, the prefix image for prefix runs) and SHALL remove it when the run ends, whatever the outcome. No state inside a container SHALL carry over to another run except the binary-package and dependency-distfiles volumes and the package's compile cache (see `smoke-compile-cache`). Containers SHALL carry the product and run labels used for materialize sessions and a name beginning `mndz-smoke-<run-id>-`.

#### Scenario: Failed run leaves no container

- **WHEN** a run fails in a check
- **THEN** its container no longer exists when the next run starts

#### Scenario: Previous install is not visible

- **WHEN** the run for `dev-util/beads-1.0.4` has finished and the run for `dev-util/beads-1.3.4` starts
- **THEN** no `dev-util/beads` version is installed in the new container before its emerge

#### Scenario: Compile cache carries over

- **WHEN** the run for `dev-util/beads-1.0.4` has finished and the run for `dev-util/beads-1.3.4` starts with the compile cache on
- **THEN** the new container sees the compile cache written by the earlier run

#### Scenario: Prefix run image

- **WHEN** a prefix run starts
- **THEN** its container is created from `mndz-overlay-manager/smoke-prefix:local`

### Requirement: Sandbox probe before the first emerge

Before the first run, `smoke`, and `update` when it needs gated runs, SHALL verify that network, IPC, and PID namespaces can be created, once for each selected smoke type. The check SHALL run in a container from that type's image, created with the same privileges as a run container. When any cannot be created, `smoke` SHALL exit with status `1` before any emerge, and `update` SHALL act as specified by `update-smoke-gate` for unready gate prerequisites. The error SHALL state that Portage's sandboxes cannot be enforced on this host.

#### Scenario: Namespaces denied

- **WHEN** the host's Docker configuration denies namespace creation even with `SYS_ADMIN`
- **THEN** `smoke` exits with status `1` naming the sandbox requirement
- **AND** no emerge was run

#### Scenario: Namespaces denied during update

- **WHEN** `update` needs gated runs and namespace creation is denied
- **THEN** no unit is published or committed and `update` exits with status `1` naming the sandbox requirement

#### Scenario: Probe per type

- **WHEN** the operator runs `smoke --type all`
- **THEN** one probe runs in a native smoke image container and one in a prefix image container before any emerge

### Requirement: Smoke binary-package and distfiles volumes

Dependency binary packages of native runs SHALL be kept in the Docker volume `mndz-smoke-binpkgs`, and dependency distfiles of every smoke type in the Docker volume `mndz-smoke-distfiles`. Prefix runs keep binary packages as specified by `smoke-prefix-environment`. Both volumes SHALL persist across smoke commands. `smoke` SHALL NOT read or write the materialize image's build caches or the manager distfiles directory, and `eclean` SHALL NOT remove these volumes.

#### Scenario: Second command reuses a built dependency

- **WHEN** a Gentoo dependency was compiled during one native smoke command and is needed again in the next
- **THEN** the next command installs it from `mndz-smoke-binpkgs`

#### Scenario: Distfiles shared across types

- **WHEN** a native run downloaded a dependency distfile and a prefix run needs the same file
- **THEN** the prefix run reads it from `mndz-smoke-distfiles` without downloading it again

### Requirement: Compile cache volume is kept by eclean

`eclean` SHALL NOT remove or prune `mndz-smoke-compile-cache` or `mndz-smoke-prefix-compile-cache`. Removing a whole volume SHALL be a manual operator action.

#### Scenario: Eclean leaves the volume

- **WHEN** the operator runs `eclean`
- **THEN** `mndz-smoke-compile-cache`, `mndz-smoke-prefix-compile-cache`, and their contents are unchanged
