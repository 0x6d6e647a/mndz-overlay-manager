# Spec Delta

## RENAMED Requirements

- FROM: `### Requirement: Host keeps publish and Manifest`
- TO: `### Requirement: Host orchestrates publish and Portage tools`

## MODIFIED Requirements

### Requirement: Full-path materialize runs in Docker

When `update` classifies a DepsAndAssets unit as **full path**, the program SHALL perform that unit’s language materialize (clone, ecosystem toolchain, pack to unit `out/`) inside a Docker container using a product Gentoo materialize image on the **host CPU architecture**. The Haskell CLI process, overlay and assets git worktrees, GPG signing, SSH, and GitHub release upload SHALL remain on the host. `ebuild … manifest` and `egencache` SHALL NOT run in the materialize container or on the host; they run in the Portage tools container as specified by `portage-tools-container`. The reuse path SHALL NOT start a materialize container solely to download or verify an existing release asset, and MAY still invoke Portage tools for Manifest and package cache.

#### Scenario: Full-path Go uses the container

- **WHEN** `update` classifies a Go unit as full path
- **THEN** `go mod download` and vendor pack run inside the materialize container and the host CLI receives the tarball under the unit `out/` directory

#### Scenario: Reuse does not start Docker

- **WHEN** `update` classifies a unit as reuse because the assets release already has every required basename
- **THEN** the program downloads the asset on the host and does not start a materialize container for that unit

### Requirement: Host orchestrates publish and Portage tools

After a successful full-path container materialize, the host CLI SHALL prepare the overlay ebuild and launch `ebuild … manifest` and md5-cache commands in the Portage tools container specified by `portage-tools-container`. After the gate passes as specified by `update-smoke-gate`, the host CLI SHALL write the checksum sidecars, sign the assets commit, push the assets worktree, and upload the release as specified by `assets-publish`. The materialize session SHALL NOT run those steps. Neither container SHALL receive the GitHub token, GPG agent, or SSH agent solely to perform those steps.

#### Scenario: Token stays on the host

- **WHEN** full-path materialize finishes and assets publish begins
- **THEN** release create/upload runs in the host CLI using the host-resolved token

#### Scenario: Manifest runs in the tools container after materialize

- **WHEN** full-path materialize finishes and the host CLI needs the unit’s Manifest
- **THEN** `ebuild … manifest` runs in the Portage tools container, not in the materialize session and not on the host
