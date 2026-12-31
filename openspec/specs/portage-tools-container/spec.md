# portage-tools-container Specification

## Purpose

Run Portage `ebuild … manifest` and `egencache` for the overlay inside a container from the materialize image family, against the managed Gentoo tree, so the host needs no Portage installation.

## Requirements

### Requirement: Portage tools run in a container

The program SHALL run every Portage `ebuild … manifest` and `egencache` invocation inside a Portage tools container, not on the host. The program SHALL NOT require host `ebuild`, `egencache`, or `portageq` for any work command.

#### Scenario: Host without Portage regenerates a Manifest

- **WHEN** `update` renames a GitMv ebuild on a host without Portage and `docker` is on `PATH`
- **THEN** `ebuild … manifest` runs in the Portage tools container and the Manifest is written to the overlay

#### Scenario: gencache without host egencache

- **WHEN** the operator runs `gencache` on a host without `egencache`
- **THEN** cache generation runs in the Portage tools container

### Requirement: Tools container image selection

The tools container SHALL use the image recorded as current by the materialize sidecar, or the `MNDZ_MATERIALIZE_IMAGE` tag when that is set. When no image is recorded and no override is set, the program SHALL first ensure a base-only image (no toolchains), as specified by `ensure-materialize-image`.

#### Scenario: Existing image is reused

- **WHEN** `image.json` records an existing image and `update` needs a Manifest before `docker build`
- **THEN** the tools container runs from that recorded image

#### Scenario: Fresh host builds a base-only image

- **WHEN** no image is recorded, no override is set, and `gencache` needs `egencache`
- **THEN** the program builds a base-only image before starting the tools container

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

### Requirement: One tools container per run

The program SHALL start at most one tools container per command run, on first need, and SHALL run each tool invocation in it. The container SHALL carry the product label and run labels used for materialize sessions, and SHALL be removed when the command exits.

#### Scenario: Several Manifests share one container

- **WHEN** one `update` regenerates Manifests for three packages
- **THEN** all three `ebuild … manifest` invocations run in the same tools container

#### Scenario: Container removed at exit

- **WHEN** the command exits after using the tools container
- **THEN** no tools container from that run remains

### Requirement: Tools container mounts

The tools container SHALL bind the managed tree read-only at `/var/db/repos/gentoo`. It SHALL bind the effective overlay path and the effective manager distfiles path read-write at the same absolute paths as on the host. It SHALL run as the operator's uid and gid with a writable home and a writable `egencache` cache directory. It SHALL NOT receive the GitHub token, GPG agent, or SSH agent.

#### Scenario: Files owned by the operator

- **WHEN** `ebuild … manifest` writes `Manifest` and fetches a distfile in the tools container
- **THEN** both files are owned by the operator's uid and gid on the host

#### Scenario: Tree is read-only

- **WHEN** a tool in the container attempts to write under `/var/db/repos/gentoo`
- **THEN** the write fails and the managed tree is unchanged

### Requirement: Tools container repository configuration

Tool invocations SHALL see a repository configuration in which `gentoo` is at `/var/db/repos/gentoo` and `mndz` is at the effective overlay path with master `gentoo`. That configuration SHALL NOT depend on the host `repos.conf` or profile.

#### Scenario: Overlay eclass resolves

- **WHEN** the tools container generates a Manifest for an overlay ebuild that inherits an overlay eclass
- **THEN** the eclass resolves from the overlay and the Manifest is written

### Requirement: Tool failures keep their existing meaning

A non-zero exit from `ebuild … manifest` or `egencache` in the tools container SHALL be treated exactly as the same failure of a host invocation is treated by `update-apply` and `md5-cache`. A failure to start the tools container SHALL hard-fail every unit that needs it.

#### Scenario: Manifest failure in container

- **WHEN** `ebuild … manifest` exits non-zero in the tools container
- **THEN** the unit hard-fails as specified for a Manifest failure

#### Scenario: Container cannot start

- **WHEN** `docker` cannot create the tools container
- **THEN** units that need Manifest or md5-cache work hard-fail with an error naming the container failure

### Requirement: Host orchestrates and the tools container executes

The host program SHALL manage worktrees, launch tool commands, sign commits, push, hold the GitHub token and upload releases. Every `ebuild … manifest` and `egencache` it launches SHALL execute in the Portage tools container against the bind-mounted overlay, managed tree and manager distfiles. Full-path language materialize SHALL execute in its own materialize container, and smoke in its own environment.

#### Scenario: GitMv Manifest and cache

- **WHEN** `update` renames a GitMv ebuild
- **THEN** the host performs the rename and git operations, and `ebuild … manifest` and package `egencache` run in the tools container

#### Scenario: Reuse path still uses Portage tools

- **WHEN** a DepsAndAssets unit takes the reuse path and needs a Manifest and package cache
- **THEN** no materialize container starts for that unit
- **AND** `ebuild … manifest` and `egencache` run in the tools container

#### Scenario: Full-path materialize separates the containers

- **WHEN** a full-path unit finishes language materialize
- **THEN** the pack ran in the materialize container and its Manifest and package cache run in the tools container

#### Scenario: Prune regenerates cache in the tools container

- **WHEN** `update` prunes ebuilds and regenerates the package Manifest and cache
- **THEN** those tool invocations run in the tools container

#### Scenario: Standalone gencache

- **WHEN** the operator runs `gencache`
- **THEN** every `egencache` invocation runs in the tools container and the host performs the signed commit

#### Scenario: Container receives no credentials

- **WHEN** a tool request carries `GITHUB_TOKEN`, `GH_TOKEN`, `GNUPGHOME`, `SSH_AUTH_SOCK`, `SSH_AGENT_PID`, or another `SSH_`-prefixed variable
- **THEN** none of them reach the tools container command
