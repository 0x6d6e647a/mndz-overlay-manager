# Spec Delta

## MODIFIED Requirements

### Requirement: Gate runs see HEAD plus the unit's own changes

Each gated run SHALL see a read-only snapshot of the candidate tree built from the committed parent plus the gated unit's exact path changes, including deletions. Unrelated worktree and index changes SHALL be absent. If HEAD advances before signing, the program SHALL recheck closure against the latest candidate and SHALL defer a closure-valid candidate if its tree differs from the tree used by the passed gate.

#### Scenario: Concurrent unit is invisible

- **WHEN** unit A is gated while unit B of another package has renamed its ebuild but not committed
- **THEN** A's run sees B's package as it is at `HEAD`

#### Scenario: Earlier committed unit is visible

- **WHEN** unit B committed before unit A's gate starts
- **THEN** A's run sees B's committed ebuild

#### Scenario: A different candidate tree requires a fresh gate

- **WHEN** another commit lands after a unit passes smoke and the unit combined with the latest HEAD produces a different tree
- **THEN** closure is rechecked against that tree
- **AND** if closure passes, the unit is deferred without signing or automatically rerunning smoke

#### Scenario: The unit may reuse its gate for the identical tree

- **WHEN** the parent changes but the latest candidate tree is identical to the tree used by the passed gate
- **THEN** the unit may proceed after closure is rechecked
