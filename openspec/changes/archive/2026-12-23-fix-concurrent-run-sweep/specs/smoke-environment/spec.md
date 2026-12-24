# Spec Delta

## MODIFIED Requirements

### Requirement: Dependencies are installed first

The first installing emerge step of a run SHALL install the dependencies of the package under test and not the package itself. Gentoo packages MAY be installed from the Gentoo binhost or from the smoke binary-package volume. A failure in this step SHALL be reported as stage `dependencies`, or as `container` when the container stopped as specified by `smoke-command`, and the package step SHALL NOT run.

#### Scenario: Dependency from the binhost

- **WHEN** a dependency has a binary package on the Gentoo binhost for the snapshot's tree
- **THEN** the dependencies step installs that binary package without compiling it

#### Scenario: Dependency failure is labeled

- **WHEN** a dependency fails to build
- **THEN** the run's result is `fail: dependencies`
