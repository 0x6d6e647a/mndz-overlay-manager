# Spec Delta

## MODIFIED Requirements

### Requirement: Parser accepts uv.lock documents

The parser SHALL accept a `uv.lock` document at version 1, revision 2 or later, including registry distributions, file hashes, environment markers, dependency groups, and dependencies from git, a directory, an archive, a workspace or an editable path. A document the parser cannot read SHALL hard-fail the package.

#### Scenario: Revisions 2 and 3

- **WHEN** a lock is version 1 at revision 2 or revision 3 and uses package entries
- **THEN** the parser accepts the document

#### Scenario: Later revision

- **WHEN** a lock is version 1 at revision 5 and uses package entries
- **THEN** the parser accepts the document

#### Scenario: Git or path dependency

- **WHEN** a package entry is a git dependency or a path dependency
- **THEN** the parser accepts that entry

#### Scenario: Archive entry without a download URL

- **WHEN** a package entry comes from a local archive and records a hash but no URL
- **THEN** the parser accepts that entry

## ADDED Requirements

### Requirement: Parser accepts dynamic versions and forked names

The parser SHALL accept a project entry that records no version, and several entries for one name at different versions.

#### Scenario: Project with a dynamic version

- **WHEN** the project computes its version at build time, so its lock entry has no `version`
- **THEN** the parser accepts the document and planning continues

#### Scenario: One name at two versions

- **WHEN** a lock holds one distribution at two versions for different Python versions
- **THEN** the parser accepts both entries

### Requirement: Packed versions are the installed versions

For each distribution that the frozen install selects, the deps tarball SHALL contain the source distribution of the installed version. When the lock has no entry for that name and version, packing SHALL fail with an error that names both.

#### Scenario: One name locked at two versions

- **WHEN** the lock holds `forked` at `1.0.0` for Python below 3.13 and at `2.0.0` from 3.13 on, and the chosen slot is `3.13`
- **THEN** the deps tarball contains the source distribution of `forked` `2.0.0`
- **AND** it does not contain `forked` `1.0.0`

#### Scenario: Installed version is not in the lock

- **WHEN** the frozen install reports a name and version that no lock entry has
- **THEN** packing fails with an error that names the distribution and the version

### Requirement: Dependencies from outside a package index are refused

When the frozen install selects a dependency from git, a directory, an archive, a workspace member or an editable path, packing SHALL fail before it downloads a source distribution. The error SHALL name every such dependency and say where it comes from, or give its path when the install reports only a path. A lock entry that the install does not select SHALL NOT fail packing.

#### Scenario: Git dependency is selected

- **WHEN** the frozen install of a Uv package selects `tool` from a git repository
- **THEN** packing fails with an error that names `tool` and says that it comes from git
- **AND** no source distribution is downloaded

#### Scenario: Workspace member is selected

- **WHEN** the frozen install selects the workspace member at `libs/member`
- **THEN** packing fails with an error that contains that path

#### Scenario: Git dependency is not selected

- **WHEN** the lock has a git dependency that is needed only on Windows
- **THEN** packing continues without it

### Requirement: Source distribution hashes are verified

Each downloaded source distribution SHALL match a SHA-256 before the program unpacks or changes it. For a locked distribution that is the hash in the lock. For a build backend it is the hash that the package index records for the file. A mismatch or a missing hash SHALL hard-fail packing with an error that names the file, and the program SHALL NOT publish a tarball.

#### Scenario: Locked file does not match

- **WHEN** a downloaded source distribution differs from the hash in `uv.lock`
- **THEN** packing fails with an error that names the file, and no deps tarball is published

#### Scenario: Backend file does not match

- **WHEN** the downloaded source distribution of a build backend differs from the hash that the package index records
- **THEN** packing fails with an error that names the file, and no deps tarball is published

#### Scenario: Rust distribution is checked before vendoring

- **WHEN** a Rust source distribution needs a `cargo vendor` tree
- **THEN** the downloaded file is verified first, and `cargo vendor` does not run when it does not match

### Requirement: A failed Uv packing step ends packing

When a step of Uv packing fails, the program SHALL fail the package with that step's error. It SHALL NOT run a later step, and it SHALL NOT report a deps tarball.

#### Scenario: One backend download fails

- **WHEN** two build backends have to be downloaded and the first download fails
- **THEN** packing fails with the error of the first download
- **AND** the second download does not start

#### Scenario: Frozen sync fails

- **WHEN** `uv sync --frozen` fails for the chosen slot
- **THEN** packing fails with uv's error, and nothing is downloaded or packed
