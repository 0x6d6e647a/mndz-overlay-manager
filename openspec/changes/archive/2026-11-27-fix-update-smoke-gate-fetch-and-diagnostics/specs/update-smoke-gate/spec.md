# Update smoke gate delta

## MODIFIED Requirements

### Requirement: Staged distfiles are served to gated runs

Distfiles that the unit built and has not yet published SHALL be staged for its gated runs in a read-only location that holds only that unit's distfiles. When Portage requests a URL under an assets release tag the unit will publish, the fetch SHALL deliver the corresponding staged distfile if present. Portage SHALL verify it against the unit's Manifest as for any fetch.

#### Scenario: Unpublished crates tarball

- **WHEN** the gated ebuild's `SRC_URI` names `https://github.com/<owner>/<assets-repo>/releases/download/hk-2.13.0/hk-2.13.0-crates.tar.xz` and that file is staged
- **THEN** the package step obtains that file without contacting GitHub

#### Scenario: Staged file differs from the Manifest

- **WHEN** a staged file's hashes do not match the unit's Manifest
- **THEN** the run fails in the package step

### Requirement: Unstaged assets URLs fail the fetch

For a URL under the configured assets repository's release download prefix, if its release tag is one the gated unit will publish and the requested asset is absent from staging, the fetch SHALL fail with an error naming the full URL. It SHALL NOT fall back to the network for that URL. All other URLs SHALL use Portage's normal fetch or resume behavior.

#### Scenario: Misnamed asset

- **WHEN** the ebuild names `hk-2.13.0-crate.tar.xz` under the gated unit's unpublished release tag but the unit staged `hk-2.13.0-crates.tar.xz`
- **THEN** the run fails in the package step and its log names the unstaged URL

#### Scenario: Empty staging for a release to be published

- **WHEN** a gate requests an asset under a release tag the unit will publish and the staging area is empty
- **THEN** the fetch fails and names the requested URL without fetching that URL from the network

#### Scenario: Upstream archive

- **WHEN** the ebuild also names an upstream `https://github.com/<upstream>/hk/archive/v2.13.0.tar.gz`
- **THEN** that file is downloaded from the network

#### Scenario: Reuse path fetches the real release

- **WHEN** a reuse-path unit is gated
- **THEN** nothing is staged and its assets distfiles are downloaded from the published release

#### Scenario: Published dependency asset

- **WHEN** Portage requests an overlay dependency's published asset under a different release tag
- **THEN** Portage uses its normal fetch or resume behavior even if the unit staged a file with the same basename

#### Scenario: Unavailable dependency asset

- **WHEN** Portage cannot obtain a required dependency distfile that satisfies its Manifest
- **THEN** the gate fails in the dependencies stage and the diagnostic names the failed URL when available

#### Scenario: Missing asset under a secondary release tag

- **WHEN** an ebuild requests a missing staged asset under the secondary release tag for a newly harvested V8 snapshot that the unit will publish
- **THEN** the fetch fails and names the requested URL without fetching that URL from the network

### Requirement: Gate after a dependency's outcome uses HEAD

After a dependency reaches an outcome, the waiting unit's gate SHALL run against the snapshot specified for gated runs. When the dependency committed, the snapshot includes its new ebuild. When the dependency failed or was held, the snapshot includes the version at `HEAD`. The dependent SHALL NOT fail solely because its dependency failed.

#### Scenario: Dependency commits its update

- **WHEN** a selected dependency publishes its assets and commits its updated ebuild before the dependent's gate starts
- **THEN** the dependent sees the committed ebuild and can fetch its published assets using Portage's normal fetch

#### Scenario: Dependency fails its gate

- **WHEN** `codex-0.164.0` fails its gate and `codex-acp-2.7.0` depends on `dev-util/codex` without a version bound
- **THEN** `codex-acp-2.7.0` is gated against `codex-0.163.0` from `HEAD`
- **AND** it can fetch that version's published assets and may pass, publish, and commit

#### Scenario: Version bound on the failed dependency

- **WHEN** `codex-0.164.0` fails its gate and `codex-acp-2.7.0` requires `>=dev-util/codex-0.164.0`
- **THEN** `codex-acp-2.7.0`'s gate fails in its dependencies stage

### Requirement: Gate results are reported and logged

The package row SHALL show the gate as its own step. Each gated run's output SHALL be written under the smoke run-log directory for the `update` run id, as for `smoke`. A gate failure SHALL be logged as an error naming the run, its `fail: <stage>` or skip reason, and the log path. The gate error and held entry's detail SHALL include the selected smoke diagnostic when available. Success stdout lines SHALL NOT change.

#### Scenario: Failure names its log

- **WHEN** a gated run of `dev-util/hk-2.13.0` fails in check `version`
- **THEN** the logged error names `fail: check version` and a file under `smoke/logs/<run-id>/`

#### Scenario: Held fetch failure names its URL

- **WHEN** a gated run fails on an unstaged asset and its dependencies log ends with repeated loopback notices
- **THEN** the gate error and the held entry's detail name the failing URL and the dependencies log

#### Scenario: Held check failure names the condition

- **WHEN** a gated registry check fails with an undefined function and then prints a traceback
- **THEN** the gate error and the held entry's detail identify the failed check and the undefined function concisely
- **AND** the check log contains the full traceback

### Requirement: One gate covers every distfile a unit publishes

When a unit publishes more than one assets distfile, all of them SHALL be staged for the same gate. This includes a Codex unit that publishes crates and a rusty_v8 snapshot. None of them SHALL be published before that gate passes.

#### Scenario: Codex with a rusty_v8 harvest

- **WHEN** a Codex full-path unit builds `codex-0.164.0-crates.tar.xz` and `rusty-v8-150.5.0-with-submodules.tar.xz`
- **THEN** both are staged for its gate and fetches under their respective release tags obtain the staged files
- **AND** neither publish cycle starts until the gate passes
