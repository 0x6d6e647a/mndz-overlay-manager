# Spec Delta

## MODIFIED Requirements

### Requirement: Overlay write waits for atom closure

Before overlay mutation of a selected package (ebuild rewrite or GitMv rename, Manifest, egencache, signed commit), `update` apply SHALL enforce overlay-internal atom closure as specified by `overlay-atom-closure`: wait for an in-selection provider whose planned remaining PVs would satisfy an unsatisfied atom, otherwise hard-fail that package without overlay mutation. Language materialize MAY overlap that provider. Assets publication SHALL follow overlay preparation and the gate order specified by `update-smoke-gate`. The wait SHALL occur before the overlay critical section and SHALL NOT be held inside it. Admission to phase-1 for ceiling wait-edges SHALL remain as specified by `overlay-apply-waves`; atom-closure wait SHALL NOT by itself withhold a package from phase-1 materialize.

#### Scenario: hk materialize overlaps usage

- **WHEN** untargeted `update` selects usage and hk, usage needs GitMv or DepsAndAssets work, and hk’s to-be-written ebuild is already satisfiable or will be after usage’s planned commit
- **THEN** hk MAY start language materialize while usage applies
- **AND** hk overlay mutation waits when current usage PVs would not satisfy the to-be-written ebuild

#### Scenario: Unsatisfied targeted consumer does not pull the provider

- **WHEN** `update dev-util/hk` would write an ebuild whose overlay-internal usage atom is unsatisfied and usage is not selected
- **THEN** hk hard-fails without overlay mutation
- **AND** usage is not added to the selection
