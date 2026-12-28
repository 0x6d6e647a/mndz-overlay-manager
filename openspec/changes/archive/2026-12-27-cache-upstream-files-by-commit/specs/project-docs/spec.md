# Spec Delta

## ADDED Requirements

### Requirement: README documents where upstream files are read from

`README.md` SHALL state, next to the GitHub token documentation, that `outdated`, `update` and `rebuild` read the files that state a version's runtime requirement from `api.github.com` with a token and from `raw.githubusercontent.com` without one. It SHALL give the approximate number of API calls of a first run and of a later run, compared with the hourly limit, and say that reaching the limit ends the command with exit status `1`.

#### Scenario: Operator wonders about the API quota

- **WHEN** an operator reads the README before a first run
- **THEN** it says roughly how many API calls that run makes and what happens when the quota runs out

### Requirement: README documents stored upstream files

`README.md` SHALL document the directory of stored upstream files, that files are kept by commit and never removed by the program, and that the directory can be deleted at any time at the cost of fetching the files again. It SHALL state that `--refresh` and `check-cache-ttl` do not affect them, and what the warning about an unusable store means.

#### Scenario: Operator frees disk space

- **WHEN** an operator looks for directories that can be deleted to free space
- **THEN** the README says that this one can be deleted and what that costs

#### Scenario: Operator uses refresh

- **WHEN** an operator reads what `--refresh` does
- **THEN** the README says that files stored by commit are still used, and why that cannot hide a new version

### Requirement: README documents upstream file metrics

The run metrics section of `README.md` SHALL describe the `upstream_file` event with its fields and results, and the counters `upstream_files.fetched` and `upstream_files.reused`.

#### Scenario: Operator checks whether a run reused files

- **WHEN** an operator wants to know why a run made many requests
- **THEN** the README names the counters and the event that show which files were fetched

## MODIFIED Requirements

### Requirement: README documents request retries and failing hosts

`README.md` SHALL state that failed reads are retried, how many attempts are made and over what time, and that HTTP 403, 404 and 429 are not retried. It SHALL explain the warning that names a failing host and that such a failure comes from the host or the connection to it. It SHALL state that a package whose upstream files could not be fetched is left unchanged, and that a rerun requests only the files that are not stored yet.

#### Scenario: Operator sees many HTTP 503 errors

- **WHEN** an operator reads the README after a run that ended with a failing-host warning
- **THEN** it says what the warning means and to run the command again later
- **AND** it says that the files fetched so far are kept
