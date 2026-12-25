# Spec Delta

## ADDED Requirements

### Requirement: README documents request retries and failing hosts

`README.md` SHALL state that failed reads are retried, how many attempts are made and over what time, and that HTTP 403, 404 and 429 are not retried. It SHALL explain the warning that names a failing host and that such a failure comes from the host or the connection to it. It SHALL state that a package whose upstream files could not be fetched is left unchanged.

#### Scenario: Operator sees many HTTP 503 errors

- **WHEN** an operator reads the README after a run that ended with a failing-host warning
- **THEN** it says what the warning means and to run the command again later

### Requirement: README documents recovery from a failed publication

`README.md` SHALL describe what the program does after a failed release creation or upload: the check, the one repeated upload, and the removal of the release and its tag. It SHALL state that running `update` for the package again reuses checksums that are already committed. It SHALL explain how to delete a leftover tag that names another commit.

#### Scenario: Operator reruns after a failed upload

- **WHEN** an operator reads the README about a `publish` hold
- **THEN** it says that `update` can be run again for that package without first repairing the assets repository, unless the error names a leftover tag or a release whose deletion was not confirmed

#### Scenario: Operator reads the held record

- **WHEN** an operator reads the description of `held.json`
- **THEN** it names the schema version that added the tag's cleanup outcome
