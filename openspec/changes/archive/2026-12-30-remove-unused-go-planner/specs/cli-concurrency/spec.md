# Spec Delta

## RENAMED Requirements

- FROM: `### Requirement: Threaded RTS for concurrent package and nested work`
- TO: `### Requirement: Threaded RTS for concurrent package work`

## MODIFIED Requirements

### Requirement: Threaded RTS for concurrent package work

The `mndz-overlay-manager` executable and its test suite SHALL be linked with GHC’s threaded runtime (`-threaded`). Concurrent package jobs rely on other green threads continuing while one thread blocks on network or other IO. Without the threaded RTS, blocking HTTP MAY freeze the entire process so that only one package job progresses at a time even when the net jobs or jobs limit is greater than one.

The executable SHOULD enable multi-capability RTS defaults (for example `-with-rtsopts=-N`) so multiple OS threads are used when available.

#### Scenario: Multiple packages in flight during long network work

- **WHEN** the user runs `outdated` against more packages than one, with `--net-jobs` greater than 1 (or the default host processor count when that value is greater than 1), and at least one package performs long blocking network work (for example many go.mod probes)
- **THEN** more than one package-level check may be in flight at once, subject to the net jobs limit, rather than only a single package progressing until its network work completes

## REMOVED Requirements

### Requirement: Work budget for nested Go planning work

**Reason**: The budget never limited anything. A package check or plan does one step at a time, so `--net-jobs` already bounds the listings, version reads and release lookups that run at once.

**Migration**: None for the operator. "Package execution slots" bounds concurrent checks and plans by net jobs, "Concurrent outdated checks" in `outdated-command` does so for `outdated`, and "Parallel work then serial signed commits" in `update-apply` keeps commits one at a time.
