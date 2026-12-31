# Spec Delta

## MODIFIED Requirements

### Requirement: Rate-limit and 401 on api.github.com are command hard-fails

HTTP 403 or 429 from `api.github.com` SHALL be treated as a **rate-limit class** failure when `x-ratelimit-remaining` is `0` or the JSON `message` indicates a primary or secondary rate limit. HTTP 401 from `api.github.com` SHALL be treated as a **token-rejected** failure. Other HTTP 403 responses (for example a missing repository) SHALL remain per-package fetch errors as specified by `outdated-command` and `update-command`.

A rate-limit class or token-rejected failure SHALL hard-fail the command with exit status `1`. After the first such failure, the program SHALL NOT start new `api.github.com` work for that run. Requests already in flight MAY finish. HTTP errors from `raw.githubusercontent.com` SHALL NOT by themselves trip this latch. The program SHALL NOT wait for `x-ratelimit-reset` or `retry-after` before exiting.

#### Scenario: Rate-limit 403 aborts remaining GitHub work

- **WHEN** `outdated` or `update` receives an `api.github.com` HTTP 403 whose remaining header is `0` while other packages still need GitHub fetches
- **THEN** the command logs an error that includes the GitHub message and reset
- **AND** it does not start further `api.github.com` requests
- **AND** it exits with status `1`

#### Scenario: 401 aborts the command

- **WHEN** `api.github.com` returns HTTP 401 for a version or rate-limit request in this run
- **THEN** the command logs an error that the GitHub token was rejected
- **AND** it exits with status `1`
- **AND** it does not continue checking remaining GitHub packages as soft fetch failures

#### Scenario: Non-rate-limit 403 stays per-package

- **WHEN** `api.github.com` returns HTTP 403 for one repository and the remaining header is not `0` and the message is not a rate-limit message
- **THEN** that package fails with an error
- **AND** other packages continue
- **AND** `outdated` exits with status `1` after it has reported them

#### Scenario: raw.githubusercontent.com 403 does not latch

- **WHEN** a go.mod or similar fetch from `raw.githubusercontent.com` returns HTTP 403
- **THEN** that failure is reported for that package or plan
- **AND** the program does not treat it as the `api.github.com` rate-limit latch
