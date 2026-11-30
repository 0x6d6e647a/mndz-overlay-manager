# Spec Delta

## MODIFIED Requirements

### Requirement: Forward wait or refuse at overlay write

Before overlay mutation (ebuild rewrite or GitMv rename, Manifest, egencache, signed commit) of a selected package C, the program SHALL evaluate C’s to-be-written ebuild against the overlay tree as it will be after providers that must land first have committed. If every overlay-internal atom is already satisfiable by the current retained provider ebuilds, C MAY proceed. If an atom on provider P is unsatisfied:

- When P is in this `update` selection and P’s **planned remaining** non-live PVs would satisfy the atom, the program SHALL wait until P has a terminal overlay outcome that is not a hard-fail (signed overlay commit, or a no-work / soft-skip plan result), then re-check the tree and proceed only if the atom is satisfiable.
- Otherwise the program SHALL hard-fail C without overlay mutation. The error SHALL name C, P, and the atom, and SHALL NOT add P to the selection. Recovery SHALL mention updating P or running untargeted `update`.

The program SHALL NOT use hypothetical runtime-lane ceilings or plan-delta for this decision. Other selected packages SHALL continue.

Waiting for P SHALL happen **before** entering the overlay `egencache` / `git add` / `git commit` critical section. The program SHALL NOT wait while holding that critical section. Language materialize for C MAY overlap P. Assets publication for C SHALL follow C's overlay preparation and gate in the order specified by `update-smoke-gate`.

If P hard-fails while C is waiting, C SHALL hard-fail naming P and SHALL NOT overlay-mutate. If waiting would require a cycle of overlay-internal atom waits (C needs P’s planned PV and P needs C’s), the program SHALL hard-fail the involved packages with an error that names the cycle.

#### Scenario: Untargeted update commits usage before hk overlay write

- **WHEN** untargeted `update` selects usage and hk, usage needs work, and hk’s to-be-written ebuild has an overlay-internal atom that current usage PVs do not satisfy but usage’s planned remaining PVs would satisfy
- **THEN** hk does not overlay-mutate until usage has a signed overlay commit
- **AND** hk language materialize MAY run while usage applies

#### Scenario: Targeted hk refuses when usage cannot satisfy

- **WHEN** the user runs `update dev-util/hk`, usage is not selected, and hk’s to-be-written ebuild has an overlay-internal usage atom that overlay usage PVs do not satisfy
- **THEN** hk hard-fails naming `dev-util/usage` and the atom
- **AND** the run does not apply `dev-util/usage`

#### Scenario: Unversioned usage does not wait

- **WHEN** untargeted `update` selects usage and hk, hk’s to-be-written ebuild has unversioned `dev-util/usage`, and overlay already has some non-live usage PV
- **THEN** hk overlay write is not withheld solely because usage also needs work

#### Scenario: Wait does not hold the overlay commit lock

- **WHEN** hk is waiting for usage’s signed overlay commit
- **THEN** usage can still enter the overlay critical section
- **AND** hk is not inside that critical section while waiting
