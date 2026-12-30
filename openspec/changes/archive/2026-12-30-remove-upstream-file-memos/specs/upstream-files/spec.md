# Spec Delta

## ADDED Requirements

### Requirement: A slow upstream file does not hold up others

While the program waits for the answer to one upstream file, it SHALL go on requesting and reading other upstream files. Only the limits on simultaneous work, such as `--net-jobs`, SHALL bound how many files are requested at the same time.

#### Scenario: One repository answers slowly

- **WHEN** `outdated --net-jobs 2` checks two packages, and GitHub takes 30 seconds to answer for the `go.mod` of the first one
- **THEN** the `Cargo.toml` of the second package is requested and read during those 30 seconds

### Requirement: A fetched upstream file is not requested twice in a run

A file that a run fetched at a commit, or at a tag whose commit is not known, SHALL NOT be requested again at that commit or tag in the same run. This SHALL also hold when the file could not be stored.

#### Scenario: Filesystem is full

- **WHEN** `update` cannot store the `package.json` of a version that it plans, and reads that file again to write the ebuild
- **THEN** the file is requested once

#### Scenario: The commit of a tag is not known

- **WHEN** a run reads the `go.mod` of a tag whose commit it does not know, and later needs that file again
- **THEN** the file is requested once
