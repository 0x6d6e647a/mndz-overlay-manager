## ADDED Requirements

### Requirement: Shared builds occupy one slot after prerequisite file work

An executing shared image build SHALL take one slot. Image waiters take none. Independent GitMv and reuse work may overlap the build when capacity permits. Full-path work SHALL wait for image success at its required floors and the signed commits of required needs-work overlay predecessors. Preserve recipe file prerequisites and delayed provider commits.

#### Scenario: bun-bin overlaps first image build

- **WHEN** untargeted `update` needs work on `dev-lang/bun-bin` and on a full-path Cargo or Go package, and the materialize image is missing
- **THEN** bun-bin rename, Manifest, and egencache complete before a bun-layer `docker build`
- **AND** the full-path package does not start container materialize until ensure succeeds
- **AND** bun-bin’s signed overlay commit MAY be delayed until ensure finishes as specified by `update-apply`

#### Scenario: bun-bin file work precedes bun-layer docker

- **WHEN** untargeted `update` needs work on `dev-lang/bun-bin` and on a full-path Go package, and the materialize image recipe will emerge overlay bun-bin
- **THEN** bun-bin rename, Manifest, and egencache complete before that `docker build`
- **AND** the Go package does not start container materialize until ensure succeeds

#### Scenario: grok-build-bin overlaps first image build

- **WHEN** untargeted `update` needs work on `dev-util/grok-build-bin` and on a full-path Go package, and the materialize image is missing
- **THEN** grok-build-bin phase-1 may overlap the image build when another slot is free
- **AND** the full-path package does not start container materialize until ensure succeeds

#### Scenario: Waiting packages yield the only job

- **WHEN** `--jobs 1` and bun-bin needs work while a full-path package waits on ensure
- **THEN** bun-bin may occupy the job slot for prerequisite file work before the build takes that slot
- **AND** waiting on ensure does not occupy that slot

### Requirement: Full-path node-gyp can prepare before the final image

When the final materialize image and full-path node-gyp preparation depend on each other, update SHALL prepare node-gyp in a compatible existing image or build a separate Node/npm bootstrap image. The final build SHALL wait for the prepared files and available distfiles. Other full-path work SHALL wait for the final image.

#### Scenario: Cold node-gyp update with one slot

- **WHEN** node-gyp needs full materialization and no compatible image is available
- **THEN** the bootstrap build and node-gyp preparation execute in order on the single slot
- **AND** the bootstrap image omits the overlay node-gyp layer and preserves the final image's tag and recorded state
- **AND** the final build sees the new files and can fetch their published distfiles before other full-path work starts

## REMOVED Requirements

### Requirement: GitMv and reuse overlap ensure; full-path waits

**Reason**: Replaced by Shared builds occupy one slot after prerequisite file work.
**Migration**: Follow the shared slot and tool limits specified in cli-concurrency.
