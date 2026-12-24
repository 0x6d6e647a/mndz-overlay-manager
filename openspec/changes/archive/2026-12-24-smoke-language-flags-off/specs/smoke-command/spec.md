# Spec Delta

## ADDED Requirements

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

## MODIFIED Requirements

### Requirement: Ebuilds outside runtime lanes get one run

An ebuild of a `GitMvAndManifest` or `Unsupported` package, and an ebuild of a `DepsAndAssets` Uv or Pdm package, SHALL have exactly one run, apart from an added languages-off run. That run SHALL carry no lane label.

#### Scenario: Binary package

- **WHEN** `dev-lang/deno-bin` has one ebuild on disk
- **THEN** `smoke deno-bin` performs one run with no lane label

#### Scenario: Uv package

- **WHEN** `dev-util/codex-as-mcp` has one ebuild naming Python slot `3.13`
- **THEN** `smoke codex-as-mcp` performs one run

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

### Requirement: Every planned run is repeated per selected type

Run planning (versions, lanes, ceilings, keyword skips, and planning failures) SHALL be the same for each smoke type. Each planned run, skip, or planning failure SHALL produce one result per selected type. A languages-off run added for an ebuild with one run SHALL be native only. A run of one type failing SHALL NOT prevent the run of the other type.

#### Scenario: Two lanes, two types

- **WHEN** `dev-util/beads-1.3.4` serves two distinct ceilings and `--type all` is given
- **THEN** it has four runs: native and prefix for each ceiling

#### Scenario: Native failure in standalone smoke

- **WHEN** the native run of an ebuild fails and `--type all` is given
- **THEN** the prefix run of that ebuild and lane is still performed
