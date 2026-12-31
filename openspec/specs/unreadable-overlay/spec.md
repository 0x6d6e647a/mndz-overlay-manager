# unreadable-overlay Specification

## Purpose
Define what happens when a file or directory of the overlay cannot be read: which packages fail, which commands stop, and what the operator sees.

## Requirements

### Requirement: An unreadable overlay file fails only the packages that need it

An ebuild or `Manifest` of the overlay is unreadable when it cannot be opened or is not valid UTF-8, whatever the locale. In `outdated`, `update` and `rebuild`, an unreadable file SHALL fail each selected package whose check or plan reads it. The other selected packages SHALL continue, and the command SHALL exit with status `1`. For a file of an image tool, `update-command` and `ensure-materialize-image` specify when it ends the whole run.

#### Scenario: Outdated with an ebuild that cannot be opened

- **WHEN** an ebuild of `dev-util/opencode` has no read permission and `dev-lang/deno-bin` has a newer upstream version
- **THEN** `outdated` prints the line of `dev-lang/deno-bin` and logs one error for `dev-util/opencode`
- **AND** it exits with status `1`

#### Scenario: Update commits the other packages

- **WHEN** an ebuild of `dev-util/opencode` has no read permission and `update` selects it together with an outdated `dev-lang/deno-bin`
- **THEN** `dev-lang/deno-bin` is committed and pushed
- **AND** `dev-util/opencode` fails, its files stay as they are, and `update` exits with status `1`

#### Scenario: Ebuild that is not UTF-8

- **WHEN** an ebuild of `dev-util/opencode` contains the byte `0xFF`
- **THEN** `outdated`, `update` and `rebuild` fail `dev-util/opencode` in every locale

#### Scenario: Manifest with other letters in the C locale

- **WHEN** the `Manifest` of a `DepsAndAssets` package is valid UTF-8 and contains a letter outside ASCII, and the locale is `C`
- **THEN** the package is checked as in a UTF-8 locale

#### Scenario: Ebuild disappears during the run

- **WHEN** an ebuild has been listed and is removed by another program before it is read
- **THEN** its package fails and the other packages continue

#### Scenario: File of another package

- **WHEN** the only `dev-lang/bun-bin` ebuild has no read permission and the operator runs `outdated`, or runs `update` while no package needs the materialize image
- **THEN** `dev-lang/bun-bin` and the packages that use Bun fail with an error that names the `dev-lang/bun-bin` ebuild
- **AND** the other packages continue

#### Scenario: Unreadable package is not selected

- **WHEN** an ebuild of `dev-util/opencode` has no read permission and the operator runs `outdated dev-util/grok-bot-bin`
- **THEN** the result and the exit status are the same as with a readable ebuild

### Requirement: An unreadable package directory fails only the packages that need it

In `outdated`, `update` and `rebuild`, a selected package whose directory is unreadable, as `ebuild-discovery` defines it, SHALL fail with an error that names the directory. So SHALL each selected package whose check or plan reads that directory. The other selected packages SHALL continue, and the command SHALL exit with status `1`. The package SHALL stay a valid target and a valid exclusion.

#### Scenario: Update with a directory that cannot be listed

- **WHEN** the directory of `dev-util/opencode` cannot be listed and `update` selects it together with an outdated `dev-lang/deno-bin`
- **THEN** `dev-lang/deno-bin` is committed and pushed
- **AND** `dev-util/opencode` fails with an error that names its directory, and `update` exits with status `1`

#### Scenario: Named as a target

- **WHEN** the directory of `dev-util/opencode` cannot be listed and the operator runs `outdated opencode`
- **THEN** the error names the directory and does not say that the package is unknown

#### Scenario: Excluded

- **WHEN** the directory of `dev-util/opencode` cannot be listed and the operator runs `outdated --exclude dev-util/opencode`
- **THEN** no error names `dev-util/opencode`, and the exit status depends on the other packages only

#### Scenario: Directory of a package that others need

- **WHEN** the directory of `dev-lang/bun-bin` cannot be listed and the operator runs `outdated dev-util/opencode`
- **THEN** `dev-util/opencode` fails with an error that names the directory of `dev-lang/bun-bin`

### Requirement: Gencache and smoke stop at an unreadable package

`gencache` and `smoke` SHALL stop with exit status `1` when the directory of a selected package is unreadable, before any cache is generated and before any container is created. `gencache` SHALL also stop with exit status `1` when it cannot read an ebuild of a selected package, and SHALL NOT create a commit. The error SHALL name the package and the path.

#### Scenario: Gencache with an unreadable ebuild

- **WHEN** an ebuild of `dev-build/node-gyp` has no read permission and the operator runs `gencache node-gyp`
- **THEN** one error names `dev-build/node-gyp` and the ebuild, no commit is created, and the exit status is `1`

#### Scenario: Smoke with an unreadable directory

- **WHEN** the directory of `dev-util/opencode` cannot be listed and the operator runs `smoke opencode`
- **THEN** one error names the directory, no container is created, and the exit status is `1`

#### Scenario: Unreadable package is not selected

- **WHEN** the directory of `dev-util/opencode` cannot be listed and the operator runs `gencache dev-util/crush`
- **THEN** `gencache` works as with a readable directory

### Requirement: An unreadable category directory stops the command

When the overlay's root directory or the directory of a category is unreadable, as `ebuild-discovery` defines it, `list`, `outdated`, `update`, `rebuild`, `gencache` and `smoke` SHALL log one error that names the directory and the reason, and SHALL exit with status `1`. They SHALL do so before any package work, whichever packages are selected, and SHALL print no package line and change nothing.

#### Scenario: Category without any permission

- **WHEN** the directory `sec-keys` has no permissions and the operator runs `outdated`
- **THEN** one error names `sec-keys`, no package line is printed, and the exit status is `1`

#### Scenario: Category that can be listed but not entered

- **WHEN** the directory `dev-util` has mode `644` and the operator runs `list`
- **THEN** one error names `dev-util`, no package line is printed, and the exit status is `1`

#### Scenario: Selected package is in another category

- **WHEN** the directory `sec-keys` has no permissions and the operator runs `update dev-lang/deno-bin`
- **THEN** one error names `sec-keys`, nothing is changed, and the exit status is `1`

### Requirement: Errors about unreadable paths are short and logged once

An error about an unreadable overlay path SHALL be one line that names the package if there is one, the path once, and the reason. It SHALL be logged once for each package that fails because of it. It SHALL NOT be shown as an uncaught exception.

#### Scenario: Update with an unreadable ebuild

- **WHEN** `update` fails `dev-util/opencode` because one of its ebuilds has no read permission
- **THEN** exactly one error line names `dev-util/opencode`
- **AND** that line contains the path of the ebuild once and `permission denied`

### Requirement: Other input and output errors are not blamed on a package

While `outdated` checks packages, and while `update` or `rebuild` plans them, an unexpected input or output error that does not come from reading the overlay SHALL end the command. It SHALL NOT be reported as the failure of a package. An interrupt SHALL NOT be reported as the failure of a package either.

#### Scenario: Error outside the overlay

- **WHEN** `outdated` checks a package and an unexpected input or output error is raised while it does something other than reading the overlay
- **THEN** the command ends with that error and a non-zero exit status, and no package is reported as failed because of it

#### Scenario: Interrupt during planning

- **WHEN** the operator presses Ctrl-C while `update` plans packages
- **THEN** the command stops, and no package is reported as failed because of it
