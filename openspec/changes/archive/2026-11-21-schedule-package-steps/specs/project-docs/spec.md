## MODIFIED Requirements

### Requirement: README documents the smoke command

`README.md` SHALL have a `smoke` section that documents: `PACKAGE...` targets and `--exclude` with an example; that every on-disk version of one package is tested sequentially in a fresh container; the result line and exit status; that `--jobs` sets concurrent packages and `--make-jobs` sets build parallelism; and that the worktree is tested as it is, including uncommitted changes.

#### Scenario: Operator reads the smoke section

- **WHEN** an operator reads the `smoke` section of `README.md`
- **THEN** it shows an invocation with a package target and one with `--exclude`
- **AND** it states that the exit status is `1` when any run fails

## ADDED Requirements

### Requirement: Document package slots and tool limits

Operator documentation and release notes SHALL describe immediate command-specific flag semantics, defaults, example invocations, reservations across waits and runtime smoke disk exposure.

#### Scenario: Operator updates an existing script

- **WHEN** an operator needs serial smoke packages with four make workers
- **THEN** the documented command uses `--jobs 1 --make-jobs 4 smoke`
