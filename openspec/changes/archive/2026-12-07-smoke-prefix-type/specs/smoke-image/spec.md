# Spec Delta

## ADDED Requirements

### Requirement: Smoke image refresh interval

The config key `smoke-image-refresh-interval` SHALL set the longest time a smoke image is used before it is refreshed against the current managed tree. It uses the duration format of `materialize-base-check-interval` and defaults to seven days. It SHALL apply to the native smoke image and to the prefix image's refresh layer. An invalid value SHALL be a configuration error. The materialize image SHALL NOT use it.

#### Scenario: Default interval

- **WHEN** the config file has no `smoke-image-refresh-interval` and the native smoke image was built eight days ago
- **THEN** the next command that needs the native smoke image builds a new one

#### Scenario: Invalid interval

- **WHEN** the config file sets `smoke-image-refresh-interval = "soon"`
- **THEN** the program reports a configuration error and exits with status `1`

## MODIFIED Requirements

### Requirement: When the smoke image is built

`smoke`, and `update` when it needs the smoke image, SHALL build the image when no image is recorded, when the recorded image id no longer exists in Docker, when the recorded generator identity differs from the program's, when the base check finds a different stage3 digest, when the `dev-util/sccache` version at overlay `HEAD` differs from the recorded one, or when `smoke-image-refresh-interval` has passed since the recorded build time. Otherwise it SHALL reuse the recorded image. A changed managed tree commit alone, or any other overlay commit, SHALL NOT cause a build.

#### Scenario: Recorded image is reused

- **WHEN** the recorded image exists, its generator identity matches, the base check is not due, and the refresh interval has not passed
- **THEN** `smoke` does not run `docker build`

#### Scenario: Tree moved

- **WHEN** only the managed tree commit differs from the one in the sidecar
- **THEN** `smoke` does not run `docker build`

#### Scenario: Recipe changed

- **WHEN** the sidecar's generator identity differs from the program's
- **THEN** `smoke` builds a new image before any run

#### Scenario: Update reuses the recorded image

- **WHEN** `update` needs the smoke image and the recorded image exists with a matching generator identity
- **THEN** `update` does not run `docker build` for the smoke image

#### Scenario: sccache bump committed

- **WHEN** `update` commits `dev-util/sccache-0.20.2` and a later command needs the smoke image recorded with `0.20.1`
- **THEN** that command builds a new image before any run

#### Scenario: Unrelated overlay commit

- **WHEN** the overlay's `HEAD` moved but its `dev-util/sccache` version matches the sidecar
- **THEN** `smoke` does not run `docker build`

#### Scenario: Refresh interval passed

- **WHEN** the stage3 digest is unchanged and the recorded build time is older than `smoke-image-refresh-interval`
- **THEN** `smoke` builds a new image against the current managed tree before any run
