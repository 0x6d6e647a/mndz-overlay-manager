# smoke-command Specification

## Purpose

Install every on-disk ebuild version of the selected overlay packages in a clean container and run each package's checks, so the operator learns whether the overlay installs and works without touching the host system.

## Requirements

### Requirement: Smoke subcommand spine

The CLI SHALL provide a `smoke` subcommand that loads configuration, resolves and validates the overlay, and discovers ebuilds before any smoke work, like `outdated`. Hard failures on that spine SHALL log an error and exit with status `1`. Empty inventory SHALL be an error with exit status `1`.

#### Scenario: Successful spine

- **WHEN** the operator runs `smoke` against a valid overlay containing ebuilds
- **THEN** the program loads config, validates the overlay, discovers ebuilds, and proceeds to selection

#### Scenario: Empty inventory

- **WHEN** the operator runs `smoke` against a valid overlay with zero ebuilds
- **THEN** the program logs an error and exits with status `1`

### Requirement: Smoke package targets

`smoke` SHALL accept zero or more package targets and no subcommand-local flag other than those in "Smoke subcommand-local flags". Each target SHALL be `category/package` or an unambiguous bare package name, resolved with the rules shared with `outdated`. With zero targets the base SHALL be every discovered package. Unknown and ambiguous tokens SHALL hard-fail with exit status `1` before any smoke work. Version or PV values SHALL NOT be accepted as arguments.

#### Scenario: Zero targets selects the whole inventory

- **WHEN** the operator runs `smoke` with no package arguments
- **THEN** every discovered package is selected

#### Scenario: Bare package name

- **WHEN** the operator runs `smoke crush` and exactly one discovered package is named `crush`
- **THEN** only `dev-util/crush` is selected

#### Scenario: Unknown package hard-fails

- **WHEN** the operator runs `smoke missing/pkg`
- **THEN** the program logs an error and exits with status `1` before any container is created

#### Scenario: Refresh is rejected

- **WHEN** the operator runs `smoke --refresh`
- **THEN** option parsing fails with exit status `1` before configuration is loaded

#### Scenario: Version atom is not a target

- **WHEN** the operator runs `smoke =dev-lang/bun-bin-1.4.4`
- **THEN** the program hard-fails as for an unknown package

#### Scenario: Reset with an unknown package

- **WHEN** the operator runs `smoke --reset-compile-cache missing/pkg`
- **THEN** the program exits with status `1` before any compile cache is deleted

### Requirement: Every on-disk version is tested

For each selected package, `smoke` SHALL test every non-live ebuild version present in the overlay worktree, not only the newest. Live ebuilds SHALL NOT be tested. The worktree SHALL be used as it is, including uncommitted changes.

#### Scenario: Two versions on disk

- **WHEN** `dev-util/beads` has ebuilds `1.0.4` and `1.3.4` and the operator runs `smoke beads`
- **THEN** both versions are tested

#### Scenario: Uncommitted edit is tested

- **WHEN** an ebuild has uncommitted edits in the worktree
- **THEN** the run installs the edited ebuild

### Requirement: Ebuild not keyworded for the host is skipped

An ebuild whose `KEYWORDS` contains neither the host architecture token nor its `~` form SHALL NOT be installed. Each such ebuild SHALL produce one `skip` result naming the missing keyword. A skip SHALL NOT make the command fail.

#### Scenario: amd64-only package on arm64

- **WHEN** the host is arm64 and an ebuild has `KEYWORDS="-* ~amd64"`
- **THEN** that ebuild is reported as skipped with a reason naming `arm64`
- **AND** no container is created for it

### Requirement: Ebuilds outside runtime lanes get one run

An ebuild of a `GitMvAndManifest` or `Unsupported` package, and an ebuild of a `DepsAndAssets` Uv or Pdm package, SHALL have exactly one run, apart from an added languages-off run. That run SHALL carry no lane label.

#### Scenario: Binary package

- **WHEN** `dev-lang/deno-bin` has one ebuild on disk
- **THEN** `smoke deno-bin` performs one run with no lane label

#### Scenario: Uv package

- **WHEN** `dev-util/codex-as-mcp` has one ebuild naming Python slot `3.13`
- **THEN** `smoke codex-as-mcp` performs one run

### Requirement: Runtime ceilings come from local trees only

For `DepsAndAssets` Go, Npm, Bun, Cargo, and Sbcl packages, `smoke` SHALL read the host architecture's plain and tilde runtime ceilings from the same sources `runtime-lanes` names (the managed Gentoo tree, or the overlay for Bun). `smoke` SHALL NOT contact upstream sources or read the check cache to decide its runs.

#### Scenario: No upstream requests while planning

- **WHEN** the operator runs `smoke crush`
- **THEN** no request is made to GitHub, a package registry, or a module proxy to decide which runs exist

### Requirement: Lanes served are derived from on-disk ebuilds

For each lane of the host architecture that has a ceiling, the lane SHALL be served by the newest on-disk non-live version of the package whose own runtime floor is at or below that ceiling. The runtime floor SHALL be read from the ebuild text. An ebuild that states no floor SHALL qualify under every ceiling.

#### Scenario: Newest version serves both lanes

- **WHEN** `dev-util/beads` has `1.0.4` (Go floor `1.26.2`) and `1.3.4` (Go floor `1.26.5`), the plain Go ceiling is `1.26.11`, and the tilde ceiling is `1.27.4`
- **THEN** `1.3.4` serves the plain lane and the tilde lane
- **AND** `1.0.4` serves no lane

#### Scenario: Split lanes

- **WHEN** the newest version's floor is above the plain ceiling and at or below the tilde ceiling, and an older version's floor is at or below the plain ceiling
- **THEN** the older version serves the plain lane and the newest version serves the tilde lane

### Requirement: One run per distinct ceiling served

A lane-gated ebuild SHALL have one run for each distinct ceiling among the lanes it serves, with the runtime capped at that ceiling as specified by `smoke-environment`. When the plain and tilde ceilings are equal, the two runs SHALL collapse to one. An ebuild with one ceiling can have an added languages-off run. Each run SHALL carry the lane label form used by `runtime-lanes`.

#### Scenario: Two runs for two ceilings

- **WHEN** `dev-util/beads-1.3.4` serves the plain lane (ceiling `1.26.11`) and the tilde lane (ceiling `1.27.4`) on amd64
- **THEN** it has a run labeled `(dev-lang/go amd64)` and a run labeled `(dev-lang/go ~amd64)`

#### Scenario: Equal ceilings collapse

- **WHEN** an ebuild serves both lanes and both ceilings are `1.27.4`
- **THEN** it has exactly one run

#### Scenario: Runtime with only a tilde ceiling

- **WHEN** every `dev-lang/bun-bin` ebuild is keyworded `~amd64` only and a Bun package's newest ebuild serves the tilde lane
- **THEN** that ebuild has one run labeled `(dev-lang/bun-bin ~amd64)`

### Requirement: Ebuild serving no lane gets one run

A lane-gated ebuild that serves no lane SHALL have exactly one run, apart from an added languages-off run. The runtime SHALL be capped at the plain ceiling when the ebuild's floor is at or below it, otherwise at the tilde ceiling. When the floor is above every ceiling for the host architecture, or the runtime has no ceiling there, the ebuild SHALL be reported as failed without creating a container, naming the floor and the ceilings.

#### Scenario: Retained older version

- **WHEN** `dev-util/beads-1.0.4` serves no lane and its floor `1.26.2` is at or below the plain ceiling
- **THEN** it has one run labeled `(dev-lang/go amd64)`

#### Scenario: Floor above every ceiling

- **WHEN** an ebuild's Go floor is `1.28.0` and the tilde ceiling is `1.27.4`
- **THEN** that ebuild is reported as failed with a reason naming `1.28.0` and `1.27.4`
- **AND** no container is created for it

### Requirement: A failed run does not stop the command

When a run fails, `smoke` SHALL record the failure and continue with the next run. Only failures before the first run (spine, selection, preflight, tree, image, snapshot, sandbox probe) SHALL stop the command.

#### Scenario: Later packages still run

- **WHEN** the run for the first selected package fails to build
- **THEN** the runs for the remaining packages are still performed

### Requirement: One result line per run on stdout

When a run finishes, or an ebuild is skipped or failed without a container, `smoke` SHALL write exactly one line to standard output: the ebuild atom `category/package-PVR`, the smoke type label `[native]` or `[prefix]`, the lane label in parentheses when the run has one, a colon, and the outcome. The outcome SHALL be `pass`, `skip: <reason>`, or `fail: <stage>`, where the stage is `plan`, `container`, `dependencies`, `build`, or `check` followed by the names of the failed checks. Lines SHALL appear in run order.

#### Scenario: Pass line with a lane

- **WHEN** the tilde-lane native run of `dev-util/beads-1.3.4` passes on amd64
- **THEN** stdout contains `dev-util/beads-1.3.4 [native] (dev-lang/go ~amd64): pass`

#### Scenario: Failed checks are named

- **WHEN** the prefix run of `dev-lisp/qlot-1.8.4` installs and its check named `version` fails
- **THEN** stdout contains `dev-lisp/qlot-1.8.4 [prefix]: fail: check version`

#### Scenario: Build failure

- **WHEN** the package step of a run fails
- **THEN** that run's line ends with `fail: build`

#### Scenario: Label with a single type

- **WHEN** the operator runs `smoke --type native deno-bin` and the run passes
- **THEN** stdout contains `dev-lang/deno-bin-<PVR> [native]: pass`

#### Scenario: Container failure

- **WHEN** the container of a run cannot be created
- **THEN** that run's line ends with `fail: container`

### Requirement: Summary and exit status

After the last run, `smoke` SHALL log a summary with the counts of passed, failed, and skipped results and the log directory. The exit status SHALL be `0` when no result is a failure and `1` otherwise. Skips SHALL NOT change the exit status.

#### Scenario: All pass

- **WHEN** every run passes
- **THEN** the summary reports zero failures and the exit status is `0`

#### Scenario: One failure

- **WHEN** one of ten runs fails
- **THEN** the summary reports one failure and nine passes and the exit status is `1`

#### Scenario: Only skips

- **WHEN** every selected ebuild is skipped for its keywords
- **THEN** the exit status is `0`

### Requirement: Uncommitted packages are named

The summary SHALL name each tested package whose package directory in the overlay had uncommitted changes (modified, staged, or untracked files) when the command started.

#### Scenario: Edited ebuild

- **WHEN** `dev-util/hk` has a modified ebuild in the worktree and `smoke hk` finishes
- **THEN** the summary states that `dev-util/hk` was tested with uncommitted changes

### Requirement: Run logs are kept under the manager cache

`smoke` SHALL write the full output of each emerge step and of every check command to files under `<cache>/mndz/overlay-manager/smoke/logs/<run-id>/`, where `<cache>` is `XDG_CACHE_HOME` when set and non-empty and `$HOME/.cache` otherwise. For every failed run, the program SHALL log the path of that run's log files. Logs SHALL be written for passing runs as well.

#### Scenario: Failure names its log

- **WHEN** a run fails in the package step
- **THEN** the error logged for that run names a file under `smoke/logs/<run-id>/` that contains the Portage output

### Requirement: Old run logs are pruned

At the start of a `smoke` command, the program SHALL keep the log directories of the ten most recent earlier smoke commands and SHALL delete older ones. `eclean` SHALL NOT delete smoke logs.

#### Scenario: Eleventh run prunes the oldest

- **WHEN** ten earlier smoke log directories exist and the operator runs `smoke` twice more
- **THEN** the oldest earlier directory no longer exists and the ten most recent earlier ones do

### Requirement: Smoke host preflight

Before any tree, image, or container work, `smoke` SHALL verify that `git`, `gpg`, and `docker` are on `PATH`, that the overlay path is a git work tree, that the Docker engine is version 28.0 or newer, and that the engine uses the containerd image store. A failed check SHALL exit with status `1` and name what is missing.

#### Scenario: Classic storage driver

- **WHEN** the Docker engine does not use the containerd image store
- **THEN** `smoke` exits with status `1` naming the containerd image store requirement
- **AND** no image is built and no container is created

#### Scenario: Old engine

- **WHEN** the Docker engine reports version `27.5.1`
- **THEN** `smoke` exits with status `1` naming the minimum version `28.0`

### Requirement: Smoke does not change the overlay or publish anything

`smoke` SHALL NOT write to the overlay worktree, including ebuilds, `Manifest` files, and `metadata/md5-cache`. It SHALL NOT create commits, push, or publish assets, and SHALL NOT require or read the GitHub token, the operator's GPG keys, or the SSH agent.

#### Scenario: Worktree unchanged

- **WHEN** `smoke` finishes, with any mix of passes and failures
- **THEN** `git status` in the overlay shows the same state as before the command

#### Scenario: No token needed

- **WHEN** no GitHub token is configured
- **THEN** `smoke` runs without a token error

### Requirement: Smoke subcommand-local flags

`smoke` SHALL accept the subcommand-local flags `--exclude` (see `package-exclude`), `--no-compile-cache` and `--reset-compile-cache` (see `smoke-compile-cache`), `--type`, and `--reset-prefix-image`.

#### Scenario: Compile cache flags with a target

- **WHEN** the operator runs `smoke --no-compile-cache --reset-compile-cache crush`
- **THEN** option parsing succeeds and only `dev-util/crush` is selected

#### Scenario: Type and reset with a target

- **WHEN** the operator runs `smoke --type prefix --reset-prefix-image crush`
- **THEN** option parsing succeeds and only `dev-util/crush` is selected

### Requirement: Stable order within each package

Smoke SHALL run up to the resolved jobs count of distinct packages concurrently. Within each package all PVs and lanes run sequentially in ascending version order and plain before tilde, and for each version and lane the native run precedes the prefix run. An added languages-off run comes between them. With one slot preserve package-key order. Each emerge runs one package job.

#### Scenario: Only one selected package

- **WHEN** four slots are available for one package with two versions and multiple lanes
- **THEN** at most one of its runs executes at any time

#### Scenario: Native before prefix

- **WHEN** `smoke crush` runs with `--type all`
- **THEN** each `dev-util/crush` native run finishes before the prefix run of the same version and lane starts

#### Scenario: Added languages-off run

- **WHEN** an ebuild with language flags and one ceiling is tested with `--type all`
- **THEN** its runs are, in order, native with all languages, native with languages off, and prefix

### Requirement: Logged failure diagnostics

A failed smoke process or check SHALL log its failure reason and the relevant stage log path. When the stage output identifies the cause, the reason SHALL include a concise diagnostic. A failed distfile fetch SHALL name the full failing URL when available. A failed check SHALL identify the failed expectation or timeout and keep the full command output in its check log.

#### Scenario: Final distfile fetch fails

- **WHEN** a mirror attempt returns 404 and a later fetch for the same distfile fails at its published URL
- **THEN** the failure reason names the final failed URL when present in the output

#### Scenario: Portage reports a compile failure

- **WHEN** an emerge fails in its compile phase and Portage reports the phase and reason
- **THEN** the failure reason includes the Portage diagnostic and any available specific cause, such as the name of a missing pkg-config package

#### Scenario: Check failure prints a traceback

- **WHEN** a failed check reports an exception followed by a long traceback
- **THEN** the logged reason includes a short diagnostic identifying the exception and the check log path
- **AND** the check log contains the full command output

### Requirement: Smoke type selection

`smoke` SHALL accept `--type native`, `--type prefix`, or `--type all`, defaulting to `all`. `native` runs only in the native smoke image, `prefix` only in the prefix smoke image (see `smoke-prefix-image`), and `all` in both. Any other value SHALL fail option parsing with exit status `1` before configuration is loaded. Only the images of selected types SHALL be built or used.

#### Scenario: Default is all

- **WHEN** the operator runs `smoke crush`
- **THEN** `dev-util/crush` has native runs and prefix runs

#### Scenario: Native only

- **WHEN** the operator runs `smoke --type native crush`
- **THEN** only native runs are performed and the prefix image is neither built nor used

#### Scenario: Invalid type

- **WHEN** the operator runs `smoke --type chroot`
- **THEN** option parsing fails with exit status `1`

### Requirement: Every planned run is repeated per selected type

Run planning (versions, lanes, ceilings, keyword skips, and planning failures) SHALL be the same for each smoke type. Each planned run, skip, or planning failure SHALL produce one result per selected type. A languages-off run added for an ebuild with one run SHALL be native only. A run of one type failing SHALL NOT prevent the run of the other type.

#### Scenario: Two lanes, two types

- **WHEN** `dev-util/beads-1.3.4` serves two distinct ceilings and `--type all` is given
- **THEN** it has four runs: native and prefix for each ceiling

#### Scenario: Native failure in standalone smoke

- **WHEN** the native run of an ebuild fails and `--type all` is given
- **THEN** the prefix run of that ebuild and lane is still performed

### Requirement: Prefix type needs a supported architecture

When the prefix type is selected and the host architecture is not supported by `smoke-prefix-image`, `smoke` SHALL exit with status `1` before any run, naming the architecture. It SHALL NOT fall back to native only.

#### Scenario: All on an unsupported architecture

- **WHEN** the host architecture has no CentOS 7 image and the operator runs `smoke`
- **THEN** `smoke` exits with status `1` naming the architecture and performs no run

### Requirement: Resetting the prefix image

With `--reset-prefix-image`, `smoke` SHALL rebuild the prefix bootstrap before its first prefix run, as specified by `smoke-prefix-image`. With `--type native`, the flag SHALL fail option validation with exit status `1`.

#### Scenario: Reset with native only

- **WHEN** the operator runs `smoke --type native --reset-prefix-image`
- **THEN** the program exits with status `1` before any image work

### Requirement: Container failures have their own stage

A run SHALL fail with stage `container` when its container could not be created or started, was not started because an earlier container's removal is unconfirmed, failed its setup script, or stopped before the run finished. This stage SHALL take the place of the step that was running. A failure while the container is still running SHALL keep its own stage.

#### Scenario: Container removed during the package step

- **WHEN** another program removes a run's container while the package step is running
- **THEN** the run's outcome is `fail: container`

#### Scenario: Setup script fails

- **WHEN** the script that configures Portage in the container fails
- **THEN** the run's outcome is `fail: container` and the reason names the setup and its log file

#### Scenario: Package fails in a healthy container

- **WHEN** the package step fails and the container is still running
- **THEN** the run's outcome is `fail: build`

### Requirement: Container failure reasons name the interrupted step

When a run's container stopped before the run finished, the failure reason SHALL say that the container stopped, name the step that was running, and include that step's own diagnostic and log path.

#### Scenario: Stopped during build

- **WHEN** a run's container stops during the package step
- **THEN** the logged reason says the container stopped during `build` and names the build log

### Requirement: Ebuilds with language flags are built with languages off

For each on-disk ebuild with language flags, `smoke` SHALL perform exactly one native run with languages off, as specified by `smoke-environment`. When the ebuild has a plain and a tilde run, the native tilde run SHALL be that run. When it has one run, `smoke` SHALL add a second native run with the same ceiling. Every other run SHALL keep the flags' defaults. Without the native type, there SHALL be no languages-off run.

#### Scenario: Two lanes

- **WHEN** `media-gfx/photocraft` has one ebuild with language flags that serves two distinct Rust ceilings, and `--type all` is given
- **THEN** it has four runs
- **AND** only the native tilde run has languages off

#### Scenario: One lane

- **WHEN** an ebuild with language flags has one ceiling and `--type all` is given
- **THEN** it has a native run with all languages, a native run with languages off, and a prefix run with all languages

#### Scenario: Prefix only

- **WHEN** the operator runs `smoke --type prefix photocraft`
- **THEN** no run has languages off

#### Scenario: Package without language flags

- **WHEN** `dev-util/beads` is tested
- **THEN** its runs are the same as if languages-off runs did not exist

### Requirement: Language flags are recognized from the ebuild text

An ebuild SHALL count as having language flags when a line that is not a comment assigns a non-empty `CRAFT_LANGS` or contains `l10n_`. `smoke` SHALL NOT use a list of packages for this.

#### Scenario: Another app gains flags

- **WHEN** a new `app-office/deckcraft` ebuild has `CRAFT_LANGS="de fr"`
- **THEN** it gets a languages-off run with no change to the manager

#### Scenario: Flags written directly

- **WHEN** an ebuild has `IUSE="+l10n_de +l10n_fr"` and no `CRAFT_LANGS`
- **THEN** it gets a languages-off run

#### Scenario: Mentioned in a comment

- **WHEN** an ebuild contains `l10n_` only in a comment
- **THEN** it gets no languages-off run

### Requirement: Languages-off runs are labeled

A run with languages off SHALL carry the label `(languages off)`, directly after the lane label or in its place when there is none, in result lines, progress rows, failure messages, gate records and run metrics. Its container name and log directory SHALL differ from those of a run of the same version, lane and type with all languages.

#### Scenario: Failure with a lane

- **WHEN** the native tilde run of `media-gfx/cadcraft-0.22.1` fails to build with languages off
- **THEN** stdout contains `media-gfx/cadcraft-0.22.1 [native] (dev-lang/rust|rust-bin ~amd64) (languages off): fail: build`

#### Scenario: Two native runs of one lane

- **WHEN** an ebuild with one ceiling has a native run with all languages and one with languages off
- **THEN** each run keeps its own logs
