# Spec Delta

## MODIFIED Requirements

### Requirement: Compile cache cleanup at start

Before the first cache-enabled standalone or gated run, `smoke` and `update` SHALL clean only the selected types' volumes. After requested resets, cleanup SHALL remove packages outside inventory, then caches unused for 30 days, then whole eligible caches oldest first until both volumes together fit the budget or no candidates remain. It SHALL prune Go and Zig entries unused for 30 days in kept caches of selected types. The budget SHALL apply only at startup.

#### Scenario: Package removed from the overlay

- **WHEN** `dev-util/old` is no longer in the overlay and its cache exists
- **THEN** its cache is removed before the first run

#### Scenario: Over budget

- **WHEN** the caches of both volumes total 4 GiB and the budget is 3 GiB with enough eligible caches
- **THEN** whole package caches are removed, least recently used first, until the total is at most 3 GiB

#### Scenario: Update cleans before its first gate

- **WHEN** `update` will gate at least one unit with the compile cache
- **THEN** cleanup runs before that unit's first gated run

#### Scenario: Single type counts both volumes

- **WHEN** a prefix-only command finds 4 GiB of native caches and 1 GiB of eligible prefix caches with a 3 GiB budget
- **THEN** it removes the eligible prefix caches, leaves the native volume unchanged and explains the remaining excess

#### Scenario: Growth during a command

- **WHEN** a build takes the combined cache above its startup budget
- **THEN** no additional budget cleanup runs during that command

### Requirement: Compile cache use is recorded

A package's cache SHALL count as used when a run starting with that cache begins. Cleanup SHALL NOT remove for age or budget a cache used within the last 24 hours, so it never removes a cache that a concurrent smoke command is using. When cleanup leaves the combined size over budget, it SHALL warn with the remaining size and budget in human-readable units and identify the applicable reasons, including recent use, command protection or an unselected volume.

#### Scenario: Concurrent command

- **WHEN** one `smoke` command is building `dev-util/crush` and a second command's cleanup finds the caches over budget
- **THEN** the `dev-util/crush` cache is not removed

#### Scenario: Only planned caches remain

- **WHEN** cleanup keeps 46.5 GiB solely because the command needs those caches and the budget is 24 GiB
- **THEN** the warning gives both sizes and explains command protection

### Requirement: Compile cache size budget

The config key `smoke-compile-cache-max-size` SHALL default to `"auto"` and accept `"auto"` or a non-negative byte size with an optional `KiB`, `MiB` or `GiB` suffix. Invalid values SHALL be configuration errors. An explicit size SHALL override automatic sizing subject to the free-space ceiling with a 2 GiB reserve. Within one package's cache, ccache SHALL be limited to the smaller of 1 GiB and the budget, and sccache to the smaller of 4 GiB and the budget.

#### Scenario: Default budget

- **WHEN** the config file has no `smoke-compile-cache-max-size` on a 100 GiB filesystem with 60 GiB available, 20 GiB cached and 30 GiB recent demand
- **THEN** the budget is 50 GiB, the same as with `"auto"`

#### Scenario: Little free space

- **WHEN** an explicit `"24GiB"` is configured, eligible caches use 1 GiB and the volume filesystem has 1.5 GiB free
- **THEN** the budget is 0.5 GiB and cleanup removes eligible caches to fit it

#### Scenario: Invalid size

- **WHEN** the config file sets `smoke-compile-cache-max-size = "lots"`
- **THEN** the program reports a configuration error and exits with status `1`

#### Scenario: Per-package Rust cache limit

- **WHEN** the budget is 24 GiB and one package's Rust results grow past 4 GiB
- **THEN** sccache drops that package's least recently used Rust entries to stay within 4 GiB

## ADDED Requirements

### Requirement: Protect the command's planned caches

Cleanup SHALL exclude from budget eviction every planned package in each selected type for `smoke` and both types of every package needing work for `update`, including units later held or skipped. This protection SHALL leave explicit resets, inventory removal and 30-day expiry in effect.

#### Scenario: Update will gate the oldest package

- **WHEN** both five-day-old `dev-db/dolt` caches are oldest and `update` needs to gate that package
- **THEN** cleanup evicts other eligible caches first and keeps both even if the total remains over budget
- **AND** a package needing work that is subsequently held receives the same protection

#### Scenario: Selected stale package

- **WHEN** `smoke` selects a package unused for 31 days
- **THEN** cleanup still expires its old cache

### Requirement: Automatic compile cache budget

The automatic target SHALL be the larger of half the volume filesystem capacity and 110% of recent demand. The automatic reserve SHALL be the larger of 24 GiB and 10% of capacity. For either mode the effective budget SHALL be the smaller of its target and the free-space ceiling. That ceiling SHALL be the apparent cache total before cleanup plus available bytes on that filesystem minus the applicable reserve, floored at zero.

#### Scenario: Demand above half capacity

- **WHEN** a 100 GiB filesystem has 54 GiB available, 40 GiB cached and 60 GiB recent demand including evictions
- **THEN** the automatic budget is 66 GiB

#### Scenario: Free space limits automatic sizing

- **WHEN** a 100 GiB filesystem has 20 GiB available and 30 GiB cached
- **THEN** the automatic budget is 26 GiB
- **AND** an explicit `"48GiB"` under the same conditions gives 48 GiB

#### Scenario: No space above the reserve

- **WHEN** available bytes plus the current cache total fall below the reserve
- **THEN** the budget is zero and protection still applies

### Requirement: Recent demand survives budget eviction

Recent demand SHALL sum the apparent bytes of package caches across both types last used within 14 days, before headroom. Budget eviction SHALL retain a marker in the volume with original last use, removal time and removed size. A marker SHALL contribute its former size only while last use qualifies, count as zero stored cache bytes and remain outside budget eviction. Reset, inventory removal and 30-day expiry SHALL clear the corresponding history.

#### Scenario: Separate last use and removal times

- **WHEN** a 3 GiB cache last used 13 days ago was evicted yesterday
- **THEN** it contributes 3 GiB to demand and zero to the stored total
- **AND** two days later it contributes zero demand even though the eviction is still recent

#### Scenario: Reset clears history

- **WHEN** a marked cache is explicitly reset, including with `--no-compile-cache`
- **THEN** its former size and eviction no longer affect later commands

### Requirement: Re-creation is counted on first use

Only the first run that actually starts with a package and type after a budget eviction SHALL consume its marker. It SHALL count as a recent re-creation if removal was within 14 days. Preparation alone SHALL neither refresh last use nor consume a marker. Each cache SHALL be counted at most once per eviction across lanes, repeated gates and concurrent commands.

#### Scenario: Two types and repeated gates

- **WHEN** both types were evicted yesterday and two lanes of each type run twice
- **THEN** only the first native and first prefix runs report re-creation, for a total of two

#### Scenario: Held before first use

- **WHEN** an update prepares a marked cache but the package never reaches its gate
- **THEN** the next command that starts a run within the removal window still counts that re-creation

### Requirement: Report cleanup removals

Whenever enabled cleanup removes package caches, the command SHALL log one summary giving the count, total apparent size removed, reasons and size kept. For budget removals it SHALL also give their count and bytes, the budget and the age of the most recently used cache among them. Expiring a marker alone SHALL NOT count as evicting its contents again.

#### Scenario: Budget removals

- **WHEN** cleanup removes 33 caches totaling 17.7 GiB for a 24 GiB budget, the newest last used a day ago
- **THEN** one line gives those figures and the remaining size

#### Scenario: Ordinary turnover

- **WHEN** cleanup removes two idle caches and one package outside inventory
- **THEN** one line reports both reasons without attributing them to the budget

### Requirement: Warn about oversized overrides

At every successful cache cleanup where the configured size strictly exceeds the automatic budget from the same inspection, the command SHALL warn with both values, the explicit reserve, any lower effective size and how to select `"auto"`. It SHALL honor the override subject to its own ceiling. This warning SHALL be independent of eviction, recent demand signals and advice cooldown.

#### Scenario: Repeated explicit override

- **WHEN** `smoke` and gated `update` each use `"80GiB"` an hour apart with an automatic budget of 50 GiB and adequate space
- **THEN** both warn at cleanup and both use 80 GiB even if neither evicts anything

#### Scenario: Constrained override

- **WHEN** an 80 GiB override is limited to 48 GiB and automatic sizing gives 26 GiB
- **THEN** the warning identifies all three sizes

#### Scenario: No oversized override

- **WHEN** the configured size equals or falls below the automatic budget, automatic sizing is used, or caching is disabled
- **THEN** there is no override warning

### Requirement: Detect harmful budget evictions

Budget advice SHALL be eligible only when raw recent demand exceeds the effective budget and either budget cleanup removed at least 1 GiB in total from caches used within seven days or at least one run encountered a recent re-creation. The warning SHALL give the budget, raw demand, recently removed bytes, newest relevant last-use age when available and actual re-creation count.

#### Scenario: Threshold reached

- **WHEN** demand exceeds the budget and cleanup evicts two 512 MiB caches last used three days ago
- **THEN** advice qualifies even without a re-creation

#### Scenario: Re-creation without new removals

- **WHEN** demand exceeds the budget and one run re-creates a cache evicted yesterday with no new evictions
- **THEN** advice qualifies and reports one re-creation and zero newly removed bytes

#### Scenario: Normal turnover or headroom alone

- **WHEN** only caches last used eight days ago are evicted and no recent re-creation occurs
- **THEN** no advice qualifies
- **AND** even a recent re-creation does not qualify when 76 GiB of demand fits an 80 GiB budget

### Requirement: Recommend a compile cache setting

Advice SHALL prefer `smoke-compile-cache-max-size = "auto"` when automatic sizing covers 110% of raw demand before 4 GiB rounding. Otherwise it SHALL suggest that target rounded up to a multiple of 4 GiB, capped at the automatic free-space ceiling rounded down to a multiple of 4 GiB, only if that increases the budget. If no increase fits it SHALL explain the free-space limit and reserve without suggesting a size.

#### Scenario: Automatic sizing covers unrounded demand

- **WHEN** advice is due for 70 GiB of demand, a 24 GiB budget and a 77 GiB automatic budget
- **THEN** the recommendation is `"auto"` even though rounding would give 80 GiB

#### Scenario: Partial increase fits

- **WHEN** advice is due for 76 GiB of demand, a 24 GiB budget and an automatic ceiling of 81 GiB
- **THEN** the recommendation is `smoke-compile-cache-max-size = "80GiB"`

#### Scenario: Free space prevents growth

- **WHEN** advice is due with an automatic budget limited to 26 GiB by a 24 GiB reserve
- **THEN** it identifies free space on the volume filesystem as the limit and suggests freeing space or moving Docker data

### Requirement: Deliver budget advice once per day

Eligible advice SHALL be logged after the `smoke` summary or at gated `update` session close, including with `--no-progress`, without changing stdout. Interrupted commands SHALL skip advice. At delivery the program SHALL suppress repeats within 24 hours unless the suggested size grew by at least 25% since the last delivery. Only delivered advice SHALL start the cooldown.

#### Scenario: Concurrent completions

- **WHEN** two commands qualify for the same advice and finish minutes apart
- **THEN** only the first logs it

#### Scenario: Material increase

- **WHEN** three hours after an 80 GiB suggestion the new suggestion is 100 GiB
- **THEN** advice is delivered again

#### Scenario: Interrupted gate

- **WHEN** an update stops before advice delivery
- **THEN** it issues no advice and leaves the next eligible command's cooldown unchanged
