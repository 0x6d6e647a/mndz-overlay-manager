# Spec Delta

## ADDED Requirements

### Requirement: README documents unreadable overlay packages

`README.md` SHALL state, with an example error, that an overlay file or package directory that cannot be read fails only the packages that need it in `outdated`, `update` and `rebuild`, and that an unreadable category directory stops every command that reads the overlay. It SHALL state what `list`, `gencache` and `smoke` do.

#### Scenario: Operator sees the error

- **WHEN** `outdated` logs an error about an ebuild that it cannot open and the operator reads the `outdated` section of `README.md`
- **THEN** the text explains which packages were still checked, why the exit status is `1`, and what to repair

### Requirement: README documents the exit status of outdated

The `outdated` section of `README.md` SHALL state that the command exits with status `1` when a selected package failed, for example because of a failed download, that the results of the other packages are printed all the same, and which messages keep status `0`.

#### Scenario: Operator writes a script

- **WHEN** an operator wants to call `outdated` from a script and reads its section of `README.md`
- **THEN** the text says that available updates give status `0`, and that status `1` can come with valid lines on standard output

### Requirement: README documents which packages the dirty preflight covers

The `update` section of `README.md` SHALL state that the dirty preflight leaves out a selected package whose planning failed, that it covers the tools an existing image already has when the run needs the image, and that it covers `dev-lang/bun-bin` when a selected Bun package needs work, even without an image.

#### Scenario: Operator updates a Bun package

- **WHEN** `update dev-util/opencode` stops because of an uncommitted edit of `dev-lang/bun-bin` and the operator reads the `update` section of `README.md`
- **THEN** the text explains why a package that was not selected stops the run, and what to do
