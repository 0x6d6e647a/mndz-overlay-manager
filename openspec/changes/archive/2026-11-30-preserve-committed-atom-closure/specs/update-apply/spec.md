# Spec Delta

## MODIFIED Requirements

### Requirement: bun-bin GitMv adds latest when a compile pin must stay

When `GitMvAndManifest` for `dev-lang/bun-bin` would otherwise rename the newest non-live ebuild from PV Old to remote PV New, and dropping Old would leave a retained consumer’s compile-pin overlay atom in the prospective commit (`=dev-lang/bun-bin-Old` or `~dev-lang/bun-bin-Old`) unsatisfied, the program SHALL **not** rename Old away. It SHALL instead: (1) add `bun-bin-New.ebuild` with `SLOT="0"` (copying the template body from Old, then setting SLOT and install-layout conditionals for newest); (2) rewrite Old’s ebuild to `SLOT="${Old PV}"` so it remains the versioned-only pin; (3) run `ebuild … manifest` and package `egencache` covering both ebuilds; (4) create the signed overlay commit staging the new ebuild, the rewritten Old ebuild, `Manifest`, and md5-cache paths. When Old is not required as an exact pin, bun-bin GitMv SHALL keep renaming the newest ebuild to New as specified for other `GitMvAndManifest` packages.

#### Scenario: Pin kept while latest is added

- **WHEN** bun-bin newest is `1.3.14` with `SLOT="0"`, remote latest is `1.4.2`, and a remaining opencode ebuild contains `=dev-lang/bun-bin-1.3.14` or `~dev-lang/bun-bin-1.3.14`
- **THEN** apply adds `bun-bin-1.4.2.ebuild` with `SLOT="0"`
- **AND** `bun-bin-1.3.14.ebuild` remains with `SLOT="1.3.14"`
- **AND** `1.3.14` is not renamed away

#### Scenario: Unpinned bun-bin still renames

- **WHEN** bun-bin newest is `1.4.2` and no remaining overlay ebuild contains `=dev-lang/bun-bin-1.4.2` or `~dev-lang/bun-bin-1.4.2`
- **THEN** GitMv may rename `bun-bin-1.4.2.ebuild` to the remote newer PV as for other GitMv packages

## ADDED Requirements

### Requirement: Signed overlay commits contain only the validated unit changes

Each signed overlay commit SHALL use the validated candidate tree formed by applying only the unit's exact path changes to its committed parent. The program SHALL verify that the parent is current when advancing the branch. Unrelated staged and unstaged changes SHALL remain intact.

#### Scenario: Unrelated staged work stays out of the signed commit

- **WHEN** usage has a ready update candidate and a user already staged an unrelated ebuild edit
- **THEN** the usage commit contains only the validated usage unit changes
- **AND** the unrelated edit remains staged

### Requirement: Candidate rejection preserves unrelated overlay work

If closure validation or a stale smoke gate rejects a prepared unit, the program SHALL restore only that unit's uncommitted changes when safe. If safe restoration cannot be established, it SHALL preserve the prepared changes and identify the affected paths. The outcome SHALL name the reason and report any assets already published by the unit.

#### Scenario: A rejected prune leaves earlier commits and unrelated edits intact

- **WHEN** a prepared prune is rejected because a newly committed consumer requires a version the prune would remove
- **THEN** the program restores the prune's ebuild, Manifest, and cache changes when safe
- **AND** the consumer commit, earlier provider commits, and unrelated staged and unstaged edits remain intact

#### Scenario: A concurrent edit prevents safe restoration

- **WHEN** a rejected unit's prepared paths can no longer be safely restored without overwriting other work
- **THEN** the program leaves the affected changes in place and reports the paths

#### Scenario: A stale gate is discovered after asset publication

- **WHEN** assets were published for a gated unit whose overlay candidate subsequently changes before signing
- **THEN** the program defers the overlay commit and reports the already-published assets
