# Spec Delta

## RENAMED Requirements

- FROM: `### Requirement: Soft warnings on stderr`
- TO: `### Requirement: Warnings and errors on stderr`
- FROM: `### Requirement: Exit zero on successful check`
- TO: `### Requirement: Outdated exit status`

## MODIFIED Requirements

### Requirement: Warnings and errors on stderr

The program SHALL log a warning for each package that is unconfigured (no source) or ahead of upstream (local PV greater than remote). It SHALL log an error for each package whose check failed, whether the cause is upstream or the overlay, and SHALL continue with the remaining packages. GitHub rate-limit class, token-rejected, remaining-zero, and required Statuspage outage failures SHALL follow `github-api-resilience` (command error, exit `1`) instead.

#### Scenario: Unconfigured package

- **WHEN** a package has no hardcoded update source in the policy map
- **THEN** the program logs a warning naming that `category/package` and continues

#### Scenario: Ahead of upstream

- **WHEN** local PV is greater than remote PV for a package
- **THEN** the program logs a warning for that package and does not write an outdated stdout line for it

#### Scenario: Fetch failure

- **WHEN** upstream fetch fails for a package for a reason other than `api.github.com` rate-limit class or HTTP 401
- **THEN** the program logs an error describing the failure and continues checking remaining packages

#### Scenario: Stale metadata cache

- **WHEN** an ebuild was edited and its md5-cache entry no longer matches
- **THEN** the program logs an error for that package that names the `gencache` command to run, and continues checking remaining packages

### Requirement: Outdated exit status

`outdated` SHALL exit with status `1` when the check of at least one selected package failed, also when a part of its result was printed, and otherwise with status `0`. The results of the other packages SHALL be printed in both cases. An available update, a package that is ahead of upstream, unconfigured or unsupported, a skipped upstream version, a moved tag and a provider-refuse line SHALL NOT make it exit non-zero.

#### Scenario: Outdated packages still exit zero

- **WHEN** at least one package is outdated and no package failed
- **THEN** the program exits with status `0`

#### Scenario: All current exits zero with empty stdout

- **WHEN** every configured package is up to date and no package failed
- **THEN** the program exits with status `0` and stdout has no outdated lines

#### Scenario: One package failed

- **WHEN** the download for `dev-db/badger` fails with HTTP 503 and `dev-lang/deno-bin` is outdated
- **THEN** stdout contains the line of `dev-lang/deno-bin`, and the program exits with status `1`

#### Scenario: Only the removals are unknown

- **WHEN** a package has a newer upstream version, and the program cannot tell which of its old versions are still needed
- **THEN** stdout contains the version line of the package, an error is logged for it, and the program exits with status `1`

#### Scenario: Warnings only

- **WHEN** one package is ahead of upstream, another has no update source, and no package failed
- **THEN** the program logs a warning for each and exits with status `0`

#### Scenario: Reason of a recorded run

- **WHEN** two packages fail in a recorded `outdated` run
- **THEN** `run_end` records outcome `failed` and a `reason` that counts and names the two packages

### Requirement: Deferred outdated report emission

When activity indicators were shown for the check phase, the program SHALL emit `outdated` stdout lines and the log lines about packages only after the check multi-progress panel is cleared. When indicators are disabled, emission timing MAY remain immediate after each report is known or after the batch completes, but stdout format and log messages SHALL be the same.

#### Scenario: Stdout lines appear after panel clear

- **WHEN** indicators are enabled and at least one package is outdated
- **THEN** the `category/package LOCAL -> REMOTE` lines are written to stdout only after the check progress panel has been cleared

### Requirement: Outdated consumer line indicates overlay provider block

When `outdated` checks a `DepsAndAssets` package that has an overlay wait-edge provider as specified by `overlay-apply-waves`, the program SHALL evaluate plan-delta using the same hypothetical overlay ceilings and provider latest-fetch rules as `update` refuse (including check-cache for the provider's latest payload when valid). After a successful provider latest-fetch, the program SHALL compute hypothetical overlay ceilings and compare them to on-disk overlay ceilings from the same provider package. When the two ceiling results are equal, plan-delta does not hold. In that case the program SHALL NOT re-list upstream package versions or re-probe per-PV upstream metadata solely to evaluate plan-delta, and SHALL NOT print a provider-refuse line for the consumer. When the two ceiling results differ, the program SHALL evaluate plan-delta by planning the consumer against the hypothetical ceilings as already specified for `update` refuse. The program SHALL NOT store that hypothetical plan as a check-cache deps payload, as specified by `check-cache`.

The provider is in the `outdated` check set when the resolved selection contains that provider package key (including an untargeted `outdated`, which checks every discovered package). The provider is GitMv-outdated when the fetched remote latest is strictly greater than the newest non-live on-disk provider PV. That comparison SHALL use this provider latest fetch and SHALL NOT wait on the provider package's own outdated result.

When the provider is in the check set and GitMv-outdated and plan-delta holds, the program SHALL emit the consumer's runtime-lane gap lines for the hypothetical working plan, using the same lane-line rules as an on-disk gap (including `[assets reusable]` only when that plan's PV qualifies). The program SHALL NOT emit the on-disk plan's gap lines in their place, and SHALL NOT collapse several hypothetical lane gaps into one line that names only the highest PV. The program SHALL NOT append a provider-refuse line. When that hypothetical plan has no runtime-lane gap lines and ebuild-removal reporting has no removal lines, the program SHALL print no stdout line for the consumer.

When the provider is not in the check set and plan-delta holds, the program SHALL emit those same hypothetical gap lines, then exactly one further stdout line of the form `category/package: <refuse message>`, where `<refuse message>` is the unselected-provider refuse message specified by `overlay-apply-waves` (it names the provider and tells the operator to update that provider or run untargeted `update`). That refuse line SHALL be the consumer's only stdout line when the hypothetical plan has no gap lines and no removal lines. Consumer stdout for this check SHALL NOT contain the words "blocked on". The refuse line SHALL NOT by itself make `outdated` exit non-zero.

When the provider is in the check set and is not GitMv-outdated, the program SHALL emit the on-disk plan's gap lines and SHALL NOT print a provider-refuse line, including when the fetched remote latest is older than the on-disk provider PV.

When the provider is in the check set and is itself GitMv-outdated, that provider SHALL still produce its own unlabeled `LOCAL -> REMOTE` line. When the provider is not in the check set, the program SHALL still latest-check the provider for plan-delta. Provider latest-fetch failure SHALL NOT omit the consumer as current: the consumer SHALL hard-fail that package check or emit an error-class report that names the provider (fail-closed), matching `overlay-apply-waves` fail-closed policy, and SHALL NOT print an ordinary up-to-date omission for that consumer.

`outdated` SHALL NOT create an overlay git commit and SHALL NOT start a materialize-image build while producing these lines.

#### Scenario: Selected bun-bin prints the hypothetical ralph lines

- **WHEN** `outdated` includes `dev-lang/bun-bin` and `dev-util/ralph-tui`, bun-bin's remote latest is strictly greater than the on-disk bun-bin PV, on-disk ceilings would keep ralph-tui at an installed PV, and hypothetical ceilings would select a newer ralph-tui PV on one or more lanes
- **THEN** stdout includes a ralph-tui lane line for each such hypothetical gap, naming the bun-bin lane
- **AND** those lines do not contain "blocked on"
- **AND** stdout does not contain a `dev-util/ralph-tui:` refuse line
- **AND** stdout does not contain the on-disk plan's gap in place of the hypothetical gap

#### Scenario: Several hypothetical lanes stay several lines

- **WHEN** `outdated` includes bun-bin and ralph-tui, bun-bin is GitMv-outdated, and the hypothetical plan has two unsatisfied lanes with different target PVs
- **THEN** stdout includes two ralph-tui lane lines, one per lane
- **AND** stdout does not replace them with a single line whose only label is a provider block

#### Scenario: Satisfied hypothetical plan prints nothing for the consumer

- **WHEN** `outdated` includes bun-bin and ralph-tui, bun-bin is GitMv-outdated, plan-delta holds because the on-disk plan needs work, and the hypothetical plan has no lane gap and would delete no ebuild
- **THEN** stdout has no ralph-tui line
- **AND** bun-bin still prints its unlabeled `LOCAL -> REMOTE` line when bun-bin itself is GitMv-outdated

#### Scenario: Bun-bin still has its own outdated line when checked

- **WHEN** `outdated` includes both `dev-lang/bun-bin` and `dev-util/ralph-tui` and bun-bin is GitMv-outdated with ralph plan-delta
- **THEN** stdout includes bun-bin's unlabeled `LOCAL -> REMOTE` line
- **AND** ralph-tui's lines do not contain "blocked on"

#### Scenario: Left-out bun-bin prints hypothetical lines and one refuse line

- **WHEN** `outdated` checks `dev-util/ralph-tui`, bun-bin is not in the check set, bun-bin's remote latest would change the ceilings, and the hypothetical plan selects a newer ralph-tui PV
- **THEN** stdout includes the hypothetical ralph-tui lane line
- **AND** stdout includes exactly one line that starts with `dev-util/ralph-tui:` and is the unselected-provider refuse message for `dev-lang/bun-bin`, including recovery by updating that provider or running untargeted `update`
- **AND** the command exits `0` when no package failed

#### Scenario: Left-out plan-delta with nothing to print still refuses

- **WHEN** `outdated` checks `dev-util/ralph-tui`, bun-bin is not in the check set, plan-delta holds, and the hypothetical plan has no lane gap and would delete no ebuild
- **THEN** stdout for ralph-tui is only the `dev-util/ralph-tui:` refuse line naming `dev-lang/bun-bin`
- **AND** the program does not omit ralph-tui as current

#### Scenario: Provider already current uses on-disk lines

- **WHEN** `outdated` includes bun-bin and ralph-tui and bun-bin's remote latest is not strictly greater than the on-disk bun-bin PV
- **THEN** ralph-tui stdout follows the on-disk plan
- **AND** stdout does not contain a `dev-util/ralph-tui:` refuse line

#### Scenario: Ralph line indicates blocked on bun-bin

- **WHEN** `outdated` checks `dev-util/ralph-tui` without `dev-lang/bun-bin` in the check set, on-disk bun-bin ceilings keep ralph-tui at a PV already present, bun-bin remote latest would raise the ceiling, and ralph-tui would select a newer PV under hypothetical ceilings
- **THEN** stdout includes the hypothetical ralph-tui lane line and exactly one `dev-util/ralph-tui:` refuse line naming `dev-lang/bun-bin`
- **AND** those lines do not contain "blocked on"
- **AND** the program does not treat ralph-tui as having no outdated output solely because the on-disk plan matches local ebuilds

#### Scenario: Equal ceilings do not indicate blocked-on

- **WHEN** `outdated` checks `dev-util/ralph-tui` and bun-bin's remote latest yields hypothetical overlay ceilings equal to on-disk bun-bin ceilings
- **THEN** ralph-tui stdout does not contain "blocked on" and does not contain a provider-refuse line
- **AND** the program does not re-list ralph-tui upstream versions or re-probe per-PV metadata solely to evaluate plan-delta

#### Scenario: Provider latest failure does not look current

- **WHEN** `outdated` checks `dev-util/ralph-tui` and bun-bin's upstream latest cannot be fetched
- **THEN** the ralph-tui check emits an error-class report that names `dev-lang/bun-bin`
- **AND** stdout does not omit ralph-tui as an ordinary up-to-date package

#### Scenario: Outdated does not commit or build

- **WHEN** `outdated` includes bun-bin and ralph-tui and prints ralph-tui's hypothetical gap lines
- **THEN** the program does not create an overlay git commit
- **AND** the program does not start a materialize-image build
