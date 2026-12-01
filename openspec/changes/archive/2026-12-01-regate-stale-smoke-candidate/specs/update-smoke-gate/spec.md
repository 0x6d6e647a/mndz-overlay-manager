## MODIFIED Requirements

### Requirement: Gate runs see HEAD plus the unit's own changes

Each gated run SHALL see a read-only snapshot of the candidate tree built from the committed parent plus the gated unit's exact path changes, including deletions. Unrelated worktree and index changes SHALL be absent. If HEAD advances before signing, the program SHALL recheck closure against the latest candidate. It SHALL treat the passed gate as still valid when the latest candidate and the smoked candidate agree on every path the gate could observe, and SHALL treat it as stale otherwise. A stale gate follows the re-gate requirement.

#### Scenario: Concurrent unit is invisible

- **WHEN** unit A is gated while unit B of another package has renamed its ebuild but not committed
- **THEN** A's run sees B's package as it is at `HEAD`

#### Scenario: Earlier committed unit is visible

- **WHEN** unit B committed before unit A's gate starts
- **THEN** A's run sees B's committed ebuild

#### Scenario: A different candidate tree requires a fresh gate

- **WHEN** another commit lands after a unit passes smoke and the latest candidate differs from the smoked candidate on a path the gate could observe
- **THEN** closure is rechecked against the latest candidate
- **AND** if closure passes, the passed gate is stale

#### Scenario: The unit may reuse its gate for the identical tree

- **WHEN** the parent changes but the latest candidate agrees with the smoked candidate on every path the gate could observe, including when another unit committed only unrelated package directories
- **THEN** the unit may proceed after closure is rechecked, without another smoke run

#### Scenario: A resolved provider changed

- **WHEN** another commit lands after unit A passes smoke and it changes an overlay package A's gate resolved as a dependency
- **THEN** closure is rechecked against the latest candidate
- **AND** A's passed gate is stale

#### Scenario: A shared path changed

- **WHEN** another commit lands after unit A passes smoke and it changes a file under `eclass/` or `profiles/`
- **THEN** A's passed gate is stale

#### Scenario: Closure still decides validity

- **WHEN** the latest candidate fails closure validation
- **THEN** the unit is rejected for closure whether or not its gate is stale

### Requirement: Gate failures are final within the command

A failed gated run SHALL NOT be retried in the same `update` command, including when it failed in its dependencies stage or because storage was exhausted. A gate that passed and then became stale is not a failed run and follows the re-gate requirement. `update` SHALL NOT estimate or reserve free space for gated builds.

#### Scenario: Mirror timeout in dependencies

- **WHEN** a gated run fails in its dependencies stage because a mirror timed out
- **THEN** the gate fails and no second attempt is made

#### Scenario: Storage exhausted

- **WHEN** a gated run's package step fails because container storage is full
- **THEN** the gate fails and other units continue

#### Scenario: A failed re-gate is final

- **WHEN** a unit's re-gate fails a gated run
- **THEN** the gate fails as for any gate failure and no further attempt is made

### Requirement: Prune gate uses the exact deletion candidate

Every prune run SHALL use the same read-only candidate tree of committed parent plus the prune unit's exact ebuild, Manifest, and cache changes, including deletions. Unrelated worktree and index changes SHALL be excluded. Existing closure and stale-gate rules SHALL apply before signing, including the observable-path rule and the re-gate budget. For a prune unit the observable paths are the package's directories, the overlay providers its retained PVs resolved, and the shared paths. Prune SHALL stage and publish no assets.

#### Scenario: Concurrent work is excluded

- **WHEN** another package has uncommitted edits during a prune gate
- **THEN** the gate sees that package at the committed parent and sees the prune deletions

#### Scenario: HEAD changes after the gate

- **WHEN** the latest closure-valid candidate differs from the gated candidate on a path the prune gate could observe
- **THEN** the prune is re-gated once and then follows the hold rule

#### Scenario: HEAD changes only elsewhere

- **WHEN** the latest closure-valid candidate differs from the gated candidate only in package directories the prune gate did not resolve
- **THEN** the prune is signed without another smoke run

## ADDED Requirements

### Requirement: A stale gate is re-run once

When a unit's passed gate is stale, the program SHALL gate the unit again, once, against the latest candidate. The unit SHALL wait for dependencies and an execution slot as for its first gate, and the re-gate SHALL replace the first gate's results and logs for that unit. The program SHALL NOT run a third gate. The one re-gate SHALL cover both the check before assets are published and the check before signing: a unit that went stale before publishing and again before signing is held, not gated a third time. A unit whose assets are already published SHALL be re-gated against its published release instead of its staged distfiles. When the re-gated candidate is stale, the unit is held as specified by `held-units`.

#### Scenario: Stale before assets publish

- **WHEN** a unit that must publish assets passes smoke, a resolved provider commits, and the unit has not yet published
- **THEN** the unit is gated again against the latest candidate and signs and publishes if the re-gate passes and is current

#### Scenario: Stale after assets publish

- **WHEN** a unit passed smoke, published its assets, and a resolved provider then commits before signing
- **THEN** the unit is gated again against its published release and signs if the re-gate passes and is current

#### Scenario: Stale again after the re-gate

- **WHEN** a unit's re-gate passes and a resolved provider commits again before signing
- **THEN** the unit is held with reason `stale-gate`
- **AND** no third smoke run starts

#### Scenario: Budget is shared by both checks

- **WHEN** a unit went stale and was re-gated before publishing, and goes stale again after publishing
- **THEN** the unit is held with reason `stale-gate` and the already-published assets are reported

#### Scenario: Re-gate finds a provider outcome

- **WHEN** a re-gate's candidate now names a selected provider that is still in progress
- **THEN** the re-gate waits for that provider's outcome as the first gate would

### Requirement: Observable paths of a smoked unit

The program SHALL compute, for each passed gate, the set of paths the gate could observe: the unit's own package directories and md5-cache entries, the directories and md5-cache entries of every overlay package reached by following the unit's overlay-internal dependencies transitively in the smoked candidate, and every path outside any package directory (`eclass/`, `profiles/`, `licenses/`, `metadata/` other than per-package cache, and root files). A change to any other path SHALL NOT make the gate stale.

#### Scenario: Transitive provider

- **WHEN** unit A's ebuild depends on overlay package B, B's ebuild depends on overlay package C, and C changes in a later commit
- **THEN** A's passed gate is stale

#### Scenario: Unselected consumer

- **WHEN** a later commit changes overlay package D, which depends on A but is not depended on by A
- **THEN** A's passed gate is still valid

#### Scenario: Gentoo-only atom

- **WHEN** a unit's dependencies name only Gentoo-tree packages
- **THEN** a later commit to any other overlay package directory leaves the passed gate valid
