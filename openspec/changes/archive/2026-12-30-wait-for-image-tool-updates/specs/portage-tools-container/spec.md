# Spec Delta

## ADDED Requirements

### Requirement: The image exists before the first overlay change

When `update` or `rebuild` will change the overlay and the image that the tools container uses is missing, the program SHALL build it before the first overlay change. When `image.json` names an image that Docker no longer has, that build SHALL install the toolchains that the record lists, from the overlay as it is at that point. It is not the final image of `ensure-materialize-image` and SHALL NOT wait for image providers. Its progress SHALL be visible as specified by `cli-activity`.

#### Scenario: Deleted image and an updated image tool

- **WHEN** Docker no longer has the recorded image, the record lists overlay bun-bin, and `update` has work for `dev-lang/bun-bin`
- **THEN** the image is built before the bun-bin ebuild is renamed
- **AND** bun-bin's Manifest is then regenerated and bun-bin is committed

#### Scenario: The run also needs a newer toolchain

- **WHEN** Docker no longer has the recorded image, the record lists Go `1.27.5`, `update` has work for a package that needs Go `1.28.0` and for `dev-lang/deno-bin`, and no image with Go `1.28.0` can be built
- **THEN** the image with the recorded toolchains is built first
- **AND** deno-bin is committed
- **AND** the packages that wait for the final image fail

#### Scenario: The image exists

- **WHEN** Docker has the recorded image
- **THEN** no `docker build` runs for the tools container

#### Scenario: Nothing to change

- **WHEN** Docker no longer has the recorded image and no selected package needs work
- **THEN** `update` does not `docker build`

### Requirement: A run without an image for the tools stops before any change

When that image cannot be built, `update` and `rebuild` SHALL end with exit status `1` and one error that gives the reason. They SHALL NOT change an overlay file, commit, push or publish an asset.

#### Scenario: No network

- **WHEN** Docker no longer has the recorded image, the build fails because the network is down, and two packages need work
- **THEN** the command logs one error with the reason and exits with status `1`
- **AND** the overlay worktree is unchanged and has no new commit
