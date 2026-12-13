# Spec Delta

## ADDED Requirements

### Requirement: Units blocked by a dirty image provider report their own failure

When the final image cannot be built because a failed image provider left changes in the overlay, each unit waiting for that image SHALL hard-fail with its own message. The message SHALL name the provider and its changed paths and say the unit did not start. It SHALL NOT repeat the provider's diagnostic or held path. The waiting unit SHALL NOT get a held entry.

#### Scenario: Cargo unit blocked by node-gyp's leftover changes

- **WHEN** node-gyp's gate fails, its held entry cannot be saved, and hk waits for the final image
- **THEN** hk hard-fails with a message naming `dev-build/node-gyp` and its changed paths and saying hk did not start
- **AND** hk's message does not contain node-gyp's smoke diagnostic or a held-entry path
- **AND** no held entry is written for hk
- **AND** `update` exits with status `1`

#### Scenario: Clean provider failure does not block

- **WHEN** node-gyp's gate fails and its hold rolls it back to `HEAD`
- **THEN** units waiting for the final image are not failed because of node-gyp

## MODIFIED Requirements

### Requirement: Overlay ceiling-provider GitMv commit after ensure when ensure ran

When `update` **will ensure** a materialize image in this run (at least one classified full-path unit will mutate, as specified by `ensure-materialize-image`) and the overlay wait-edge provider `dev-lang/bun-bin` is selected and needs GitMv work, the program SHALL complete bun-bin rename, `ebuild … manifest`, and package `egencache` as specified for `GitMvAndManifest`, SHALL run bun-bin's smoke gate before the image's `docker build` when the recipe emerges overlay bun-bin, and SHALL **delay** that unit’s signed overlay commit until ensure **finishes** (success or fail) and bun-bin's smoke gate has passed. After both, the program SHALL create that signed overlay commit (GPG as already specified) before treating bun-bin as apply success, then admit withheld consumers. If ensure is **not** running in this run, bun-bin SHALL commit immediately after its gate passes as specified for other GitMv packages. A failed ensure SHALL NOT skip the bun-bin overlay commit when bun-bin file work and its gate succeeded. A failed bun-bin gate SHALL prevent the commit regardless of ensure.

Other GitMv packages SHALL keep commit-on-unit-success. The program SHALL NOT defer all overlay commits until every selected package has finished apply work.

#### Scenario: bun-bin commits after docker when ensure ran

- **WHEN** untargeted `update` needs bun-bin GitMv work and a full-path unit so ensure `docker build`s, and bun-bin's gate passes
- **THEN** bun-bin's gate passes before that `docker build` starts
- **AND** bun-bin’s signed overlay commit is created after that ensure attempt finishes
- **AND** withheld Bun consumers are not admitted before that commit

#### Scenario: bun-bin still commits when docker fails

- **WHEN** bun-bin rename, Manifest, egencache, and gate succeeded and ensure then fails
- **THEN** the program still creates the bun-bin signed overlay commit
- **AND** full-path units hard-fail as specified for failed ensure

#### Scenario: bun-bin gate failure prevents its commit

- **WHEN** bun-bin's gate fails before ensure starts
- **THEN** no bun-bin overlay commit is created and bun-bin is held as specified by `held-units`
- **AND** ensure proceeds with bun-bin's version at `HEAD` as specified by `ensure-materialize-image`

#### Scenario: GitMv-only bun-bin commits after egencache

- **WHEN** the only needs-work package is `dev-lang/bun-bin` and no full-path unit requires ensure
- **THEN** bun-bin’s signed overlay commit is created after egencache and its gate without waiting on docker

### Requirement: Known apply hard-fail classes are identifiable

When an apply unit hard-fails for one of the following known classes, the operator-facing message SHALL identify the class of problem and remain actionable (recovery or next step when applicable):

1. Involved paths dirty in git  
2. Package md5-cache incomplete or mismatched (with gencache / gencache --force guidance as already required by md5-cache capability)  
3. Missing `assets-path` when DepsAndAssets requires assets publish  
4. Missing GitHub token when DepsAndAssets requires release publish  
5. Invalid package key  
6. Runtime-lane planning produced zero planned package PVs  
7. Missing donor or template ebuild path when a DepsAndAssets unit must read an existing ebuild to rewrite or create a planned PV  
8. `ebuild … manifest` failure attributable to sticky DISTDIR or distfiles ownership (operation not permitted on rename under distfiles), with guidance toward a user-owned manager distfiles path as specified by `manager-distfiles`
9. Overlay wait-edge refuse (unselected provider, plan-delta) or fail-closed provider latest-fetch, naming the provider, as specified by `overlay-apply-waves`
10. Overlay wait-edge provider hard-fail causing a withheld consumer to fail, naming the provider, as specified by `overlay-apply-waves`
11. Smoke gate failure, naming the failed run, its stage or skip reason, and its log, as specified by `update-smoke-gate`
12. Gate dependency cycle, naming every package in the cycle
13. Published-asset verification failure, naming the URL and the mismatch, as specified by `assets-publish`
14. Overlay push failure, naming the `git push` the operator can run, as specified by `overlay-push`
15. Unit stopped because publishing halted, naming the push failure that halted it
16. Unit not started because a failed image provider left changes in the overlay, naming the provider and its changed paths, as specified by "Units blocked by a dirty image provider report their own failure"

When the selected template or donor ebuild path does not exist on disk at read time, the unit SHALL hard-fail with a message that identifies the missing template/donor (including package and path or planned PV when known) and SHALL NOT abort the process with an uncaught filesystem exception. Internal representation of these failures MAY be structured types, but the operator message SHALL NOT be an opaque empty string.

#### Scenario: Dirty paths message is identifiable

- **WHEN** a unit hard-fails because involved ebuild and/or Manifest paths are dirty
- **THEN** the hard-fail message indicates dirty involved paths (or equivalent clear wording)

#### Scenario: Missing assets-path message is identifiable

- **WHEN** a DepsAndAssets unit hard-fails because assets-path is not configured
- **THEN** the hard-fail message indicates that assets-path is required

#### Scenario: Missing donor template is hard-fail not crash

- **WHEN** a DepsAndAssets unit would read a template or donor ebuild path that does not exist
- **THEN** that unit hard-fails with a message identifying missing donor or template
- **AND** the process does not terminate solely via an uncaught openFile / does-not-exist IOException for that path

#### Scenario: Sticky distfiles manifest failure is identifiable

- **WHEN** a unit hard-fails because `ebuild … manifest` failed with an operation-not-permitted rename under distfiles
- **THEN** the hard-fail message indicates a sticky or ownership distfiles problem and points at configuring a private manager distfiles path

#### Scenario: Overlay refuse names the provider

- **WHEN** ralph-tui hard-fails because bun-bin is unselected and plan-delta holds
- **THEN** the hard-fail message names `dev-lang/bun-bin` and is not an opaque empty string

#### Scenario: Gate failure is identifiable

- **WHEN** a unit hard-fails because its gated run failed in its build stage
- **THEN** the hard-fail message says the smoke gate failed, names `fail: build`, and names the run's log path

#### Scenario: Halted unit is identifiable

- **WHEN** a unit is stopped because an earlier overlay push failed
- **THEN** the hard-fail message says publishing halted and names the unit whose push failed

#### Scenario: Unit blocked by a dirty image provider is identifiable

- **WHEN** a unit waiting for the final image hard-fails because node-gyp failed and left `dev-build/node-gyp` changed
- **THEN** the hard-fail message says the unit did not start and names `dev-build/node-gyp` and the changed paths
