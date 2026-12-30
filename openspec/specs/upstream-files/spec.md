# upstream-files Specification

## Purpose

Define where the files that state a package's runtime requirements are read from at an upstream GitHub repository, and how fetched files are kept so that a later run does not request them again.

## Requirements

### Requirement: Upstream files come from the API when a token is available

When a run has resolved a GitHub token, `outdated`, `update` and `rebuild` SHALL read the files that state a version's runtime requirement (such as `Cargo.toml`, `go.mod` or `uv.lock`) from `api.github.com`. Without a token they SHALL read them from `raw.githubusercontent.com`. The program SHALL NOT switch to the other host when a read fails.

#### Scenario: The file CDN is failing

- **WHEN** `outdated` runs with a token while `raw.githubusercontent.com` answers every request with HTTP 503
- **THEN** every package is planned
- **AND** no request goes to `raw.githubusercontent.com`

#### Scenario: No token is configured

- **WHEN** `outdated` runs without a token and needs a `Cargo.toml` that is not stored
- **THEN** the file is requested from `raw.githubusercontent.com`
- **AND** the read makes no `api.github.com` call

#### Scenario: The API keeps failing for one file

- **WHEN** `api.github.com` answers every attempt for one `Cargo.toml` with HTTP 502
- **THEN** that package fails with the error
- **AND** the file is not requested from `raw.githubusercontent.com`

### Requirement: Upstream files are requested by commit

The program SHALL request an upstream file at the commit that the version's tag pointed to when the run, or the cached plan it uses, listed the tags. When that commit is not known, for example because the tag is no longer listed, the program SHALL request the file by tag and SHALL NOT store it.

#### Scenario: A tag moves during a run

- **WHEN** a tag is moved to another commit after the run listed the tags and before it reads the version's files
- **THEN** every file of that version is read at the commit that was listed

#### Scenario: A tag is no longer listed

- **WHEN** a file is needed at a tag that upstream has deleted
- **THEN** the program requests it by tag and treats HTTP 404 as a missing file
- **AND** it stores nothing for it

#### Scenario: Update after outdated

- **WHEN** `update` uses a plan that `outdated` stored a minute earlier, and reads the `go.mod` of a planned version again
- **THEN** it uses the stored file, without listing the tags to find its commit

### Requirement: Fetched upstream files are kept and reused

The program SHALL store each upstream file that it fetched by commit, and SHALL read it from the store instead of requesting it whenever the same repository, commit and path are needed again, in the same or a later run. This SHALL apply to files from either host. A file is stored as soon as it was fetched, also when its package or the run fails later.

#### Scenario: Second run

- **WHEN** `outdated --refresh` runs twice and no upstream tag changed in between
- **THEN** the second run requests no upstream file that the first one fetched
- **AND** both runs print the same version lines

#### Scenario: A package failed halfway

- **WHEN** a run fetched 20 of the 30 files of a new version before one request failed
- **THEN** the next run requests only the files that are not stored

#### Scenario: A tag moved between runs

- **WHEN** the tag of a version points to another commit than in the run before
- **THEN** the files of that version are requested at the new commit

### Requirement: Missing upstream files are not remembered

The program SHALL NOT store the answer that a file does not exist. The next run that needs the file SHALL request it again.

#### Scenario: Optional file is absent

- **WHEN** a version has no `rust-toolchain.toml` and `outdated --refresh` runs twice
- **THEN** both runs request that file

#### Scenario: A repository is unavailable for a while

- **WHEN** GitHub answers HTTP 404 for a file because the repository is temporarily unavailable, and a later run needs the file after the repository is back
- **THEN** the later run reads the file

### Requirement: Stored files outlive refresh and cache settings

`--refresh` and `check-cache-ttl`, including a value of zero, SHALL NOT make the program request a stored file again and SHALL NOT stop it from storing files. No command SHALL remove stored files.

#### Scenario: Check cache is disabled

- **WHEN** `check-cache-ttl` is `"0s"` and `outdated` runs twice
- **THEN** the second run lists the tags again
- **AND** it reads the files of unchanged versions from the store

#### Scenario: Distfiles cleanup

- **WHEN** the operator runs `eclean`
- **THEN** the stored upstream files are still there

### Requirement: Location of stored upstream files

The program SHALL store upstream files under `${XDG_CACHE_HOME}/mndz/overlay-manager/upstream-files` when `XDG_CACHE_HOME` is set and non-empty, and under `${HOME}/.cache/mndz/overlay-manager/upstream-files` otherwise. Every overlay SHALL share them. A path that an upstream file names SHALL NOT make the program read or write outside that directory.

#### Scenario: XDG_CACHE_HOME set

- **WHEN** `XDG_CACHE_HOME` is `/tmp/cache`
- **THEN** fetched files are stored under `/tmp/cache/mndz/overlay-manager/upstream-files`

#### Scenario: The directory was deleted

- **WHEN** the operator deletes the directory between two runs
- **THEN** the next run fetches what it needs, creates the directory again, and logs no warning about it

#### Scenario: Path with parent directories

- **WHEN** an upstream `Cargo.toml` names a member path that contains `..`
- **THEN** nothing is written outside the directory of stored files

### Requirement: Damaged stored files are fetched again

Before it uses a stored file, the program SHALL check that its content is what was stored. A stored file that is empty, cut short or changed SHALL be treated as absent and replaced after the next successful fetch.

#### Scenario: File cut short by a power failure

- **WHEN** a stored `Cargo.toml` is empty because the machine lost power while it was written
- **THEN** the next run requests the file again and plans from the fetched content
- **AND** the run after that uses the stored file

### Requirement: Store problems do not fail a run

When stored files cannot be read or written, for example because the filesystem is full, the program SHALL request the files as if none were stored and SHALL log one warning for the run that names the directory and the cause. The results and the exit status SHALL be the same as with a working store.

#### Scenario: Filesystem is full

- **WHEN** `outdated` cannot write any fetched file because the filesystem is full
- **THEN** it prints the same version lines as with free space
- **AND** it logs exactly one warning about the store

#### Scenario: Two commands at once

- **WHEN** two commands fetch and store the same file at the same time
- **THEN** both succeed and the stored file is complete

### Requirement: Files fetched before a rate limit are kept

When a read of an upstream file gets a rate-limit or token-rejected answer from `api.github.com`, the command SHALL end as `github-api-resilience` specifies. The files that were fetched before SHALL stay stored.

#### Scenario: Quota runs out on a first run

- **WHEN** 300 API calls are left and a first run needs about 650
- **THEN** the command exits with status `1` and an error that includes the reset time
- **AND** a rerun after the reset requests only the files that are not stored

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
