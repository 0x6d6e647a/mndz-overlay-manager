## Purpose

Define the shared on-disk cache of successful outdated-check and runtime-lane plan results used by `outdated` and `update`, including location, schema, TTL, fingerprint validity, disable and refresh semantics, concurrency, and summary logging.

## Requirements

### Requirement: Check cache directory under XDG cache

When the check cache is enabled, the program SHALL store overlay check-cache files under `${XDG_CACHE_HOME}/mndz/overlay-manager/check-cache` when `XDG_CACHE_HOME` is set and non-empty, and under `${HOME}/.cache/mndz/overlay-manager/check-cache` when `XDG_CACHE_HOME` is unset or empty.

#### Scenario: XDG_CACHE_HOME set

- **WHEN** `XDG_CACHE_HOME` is `/tmp/cache` and the check cache is enabled
- **THEN** check-cache files for overlays are stored under `/tmp/cache/mndz/overlay-manager/check-cache`

#### Scenario: XDG_CACHE_HOME unset

- **WHEN** `XDG_CACHE_HOME` is unset, `HOME` is `/home/op`, and the check cache is enabled
- **THEN** check-cache files are stored under `/home/op/.cache/mndz/overlay-manager/check-cache`

### Requirement: Per-overlay cache file name is friendly prefix plus path hash

For a resolved absolute overlay path, the program SHALL use a single JSON cache file named `<friendly>-<hash12>.json` in the check-cache directory, where `<friendly>` is a sanitized basename of the absolute overlay path (characters outside `[A-Za-z0-9._-]` replaced, empty result becomes `overlay`) and `<hash12>` is the first twelve hexadecimal characters of a SHA-256 digest of that absolute overlay path. Distinct absolute overlay paths SHALL map to distinct file names.

#### Scenario: Basename and hash disambiguate

- **WHEN** the absolute overlay path is `/home/op/overlays/mndz`
- **THEN** the cache file name starts with a friendly form of `mndz` and ends with a twelve-hex-character hash segment before `.json`

#### Scenario: Same basename different paths

- **WHEN** two overlays have the same directory basename but different absolute paths
- **THEN** they use different check-cache file names because the hash segments differ

### Requirement: Cache file stores latest or plan payloads

A check-cache file SHALL include a schema version field and a map of package keys to entries. Each successful entry SHALL record a checked-at timestamp, a fingerprint, and either a latest-remote payload (remote PV for non-`DepsAndAssets` techniques without release channels), a channels payload (one remote PV per release channel, by label, for a `GitMvAndManifest` package whose policy names channels), or a deps payload (full runtime-lane plan sufficient for apply without re-listing or re-probing upstream). The program SHALL NOT require a separate config key for the cache file path.

#### Scenario: GitMv-style entry has remote PV

- **WHEN** a successful latest-only check for a package is stored
- **THEN** the entry includes a remote PV suitable for comparison and apply without another upstream latest fetch

#### Scenario: Deps entry has runtime-lane plan

- **WHEN** a successful `DepsAndAssets` plan for a package is stored
- **THEN** the entry includes a runtime-lane plan usable by apply without repeating upstream version listing and per-PV probes

#### Scenario: Channel entry has one PV per channel

- **WHEN** a successful check of `dev-util/claude-code-bin` is stored
- **THEN** the entry records the remote PV for `latest` and for `stable`
- **AND** an `update` within the TTL applies from those versions without fetching either feed again

### Requirement: Configurable TTL with default five minutes

The program SHALL read optional config key `check-cache-ttl` as a human duration string. When the key is omitted, the effective TTL SHALL be five minutes. A valid duration SHALL be a single non-negative integer coefficient and one unit suffix among seconds, minutes, hours, or days (`s`, `m`, `h`, `d`), case-insensitive (for example `30s`, `5m`, `1h`, `2d`). Invalid duration strings SHALL cause configuration load to fail. A duration of zero (`0` or `0s`) SHALL disable the check cache: the program SHALL NOT read or write check-cache files for that run.

#### Scenario: Default TTL when key omitted

- **WHEN** config omits `check-cache-ttl` and the cache is otherwise usable
- **THEN** entries younger than five minutes may be treated as fresh for TTL purposes

#### Scenario: Custom TTL

- **WHEN** config sets `check-cache-ttl = "1h"`
- **THEN** entries may remain valid for TTL purposes up to one hour of age

#### Scenario: Zero disables cache

- **WHEN** config sets `check-cache-ttl = "0s"`
- **THEN** the program neither reads nor writes check-cache files during that run

#### Scenario: Invalid duration fails config load

- **WHEN** config sets `check-cache-ttl` to a value that is not a single-unit duration (for example `1h30m` or `abc`)
- **THEN** configuration loading fails with an error

### Requirement: Strong fingerprint invalidates stale local state

A cache entry SHALL be used only when its age is within the effective TTL (when the cache is enabled), the operator did not request refresh for the run, and its fingerprint matches the package’s current state: the set of non-live local PVs, a stable identifier of the configured update source, and a content hash of the package’s non-live ebuild file contents and Manifest content when present. When any fingerprint component differs, the program SHALL treat the entry as a miss and perform live check or plan work for that package.

For a successful `DepsAndAssets` (deps payload) entry whose technique has an overlay ceiling provider as specified by `overlay-apply-waves`, the fingerprint SHALL also include that overlay provider package’s fingerprint computed the same way (non-live local PVs, that provider’s configured update source id, content hash of that provider’s non-live ebuild file contents and Manifest when present). A deps entry that lacks the overlay-provider fingerprint component SHALL be a miss. Every successful `DepsAndAssets` (deps payload) entry SHALL also include the managed Gentoo tree identity (commit id, as specified by `gentoo-tree`) it was planned against; a deps entry whose tree identity differs from the current tree, or that lacks one, SHALL be a miss. Individual Gentoo-sourced runtime packages SHALL NOT be fingerprinted separately. GitMv latest-only entries SHALL NOT require an overlay-provider fingerprint component.

#### Scenario: Local PV change is a miss

- **WHEN** a cache entry exists within TTL but the package’s non-live local PVs differ from the entry fingerprint
- **THEN** the program does not use that entry for remote or plan data

#### Scenario: Ebuild content change is a miss

- **WHEN** a cache entry exists within TTL but the content hash of package ebuilds or Manifest differs
- **THEN** the program does not use that entry for remote or plan data

#### Scenario: Overlay bun-bin tree change misses ralph deps entry

- **WHEN** a valid TTL deps cache entry exists for `dev-util/ralph-tui` and overlay `dev-lang/bun-bin` non-live ebuilds or Manifest change
- **THEN** the program does not use that ralph-tui entry for the runtime-lane plan

#### Scenario: Missing overlay-provider fingerprint is a miss

- **WHEN** a deps cache entry for a `DepsAndAssets Bun` package has no overlay-provider fingerprint component
- **THEN** the program treats the entry as a miss

#### Scenario: Tree commit change misses deps entry

- **WHEN** a valid TTL deps cache entry for a `DepsAndAssets Go` package was planned against tree commit `A` and the managed tree is now at commit `B`
- **THEN** the program does not use that entry for the runtime-lane plan

#### Scenario: GitMv entry ignores tree commit

- **WHEN** a valid TTL latest-only entry exists for a GitMv package and the managed tree commit changed
- **THEN** the program uses that entry

### Requirement: Hypothetical-ceiling deps plans are not stored

When `update` computes a `DepsAndAssets` runtime-lane plan against **hypothetical** overlay ceiling-provider ceilings (provider selected and needs work, as specified by `overlay-apply-waves`), the program SHALL NOT write that plan as a successful check-cache deps payload for that consumer. After the provider’s signed overlay commit, a later successful consumer apply MAY store a deps payload fingerprinted against **on-disk** provider state as already specified. `outdated` SHALL NOT be required to store or hit a hypo-ceiling plan.

#### Scenario: Hypo ralph plan is not cached under pre-bump bun-bin

- **WHEN** `update` plans ralph-tui against bun-bin remote `1.4.0` while overlay bun-bin on disk is `1.3.14` and the check cache is enabled
- **THEN** the program does not store a ralph-tui deps entry whose overlay-provider fingerprint is bun-bin `1.3.14` with a `1.4.0` plan
- **AND** a later run whose bun-bin on-disk fingerprint is still `1.3.14` does not hit that `1.4.0` plan as a valid cache entry

#### Scenario: After bun-bin lands, ralph may cache against disk

- **WHEN** bun-bin has committed `1.4.0` and ralph-tui later applies successfully with the cache enabled
- **THEN** a ralph-tui deps entry MAY be stored with overlay-provider fingerprint matching on-disk bun-bin `1.4.0`

### Requirement: Never cache fetch or plan failures

The program SHALL NOT write check-cache entries for packages whose check or plan ends in fetch failure or plan failure. An outcome whose version waits for an architecture SHALL NOT be written either. Every other successful outcome, including up-to-date (Ok), ahead-of-upstream, and outdated, SHALL be eligible to store when the cache is enabled.

#### Scenario: Fetch error not stored

- **WHEN** upstream fetch fails for a package during `outdated` or `update`
- **THEN** no successful cache entry for that failure outcome is written for reuse as a hit

#### Scenario: Waiting version not stored

- **WHEN** the feeds of `dev-util/grok-bot-bin` report different versions
- **THEN** the next run asks both feeds again, also within the TTL

#### Scenario: Ok packages stored

- **WHEN** a configured package is successfully determined to be up to date and the cache is enabled
- **THEN** an entry for that package may be stored so a later run can skip network for it within TTL

### Requirement: Trust valid cache without re-fetch

When a package has a valid cache entry, `outdated` and `update` SHALL use the cached remote PV or runtime-lane plan for that package’s check or apply planning path and SHALL NOT perform the corresponding upstream latest fetch or upstream list/probe plan network work for that package. Content-fix and Manifest adequacy determinations SHALL still be computed from the current overlay files on disk.

#### Scenario: Valid latest entry skips HTTP latest

- **WHEN** `update` applies a non-deps package with a valid latest cache entry
- **THEN** apply uses the cached remote PV without issuing a new latest-version network fetch for that package

#### Scenario: Valid deps entry skips plan network

- **WHEN** `update` applies a `DepsAndAssets` package with a valid deps plan cache entry
- **THEN** apply uses the cached plan without re-listing upstream versions or re-probing per-PV upstream metadata for planning

### Requirement: Rewrite entry after successful apply

After a package is successfully updated (committed apply success for that package’s work in the run), the program SHALL update that package’s check-cache entry to reflect the post-apply local fingerprint and a non-stale success payload when the cache is enabled, so a subsequent run within TTL need not repeat network discovery solely because the entry still described the pre-apply tree.

#### Scenario: Successful GitMv updates cache

- **WHEN** `update` successfully bumps a latest-only package and the cache is enabled
- **THEN** that package’s cache entry is rewritten with a fingerprint matching the post-apply tree

### Requirement: Atomic write and exclusive lock

When writing a check-cache file, the program SHALL use an exclusive lock for the read-modify-write sequence and SHALL publish the new file contents via an atomic replace (write temporary file then rename) so concurrent manager processes do not leave a truncated JSON file as the only durable content.

#### Scenario: Concurrent writers do not leave truncated JSON as sole content

- **WHEN** two manager processes update the same overlay check-cache file
- **THEN** each durable replace is atomic with respect to readers and locking serializes writers

### Requirement: Update opens check cache before plan phase

On `update`, when the check cache is enabled or `--refresh` forces live work with write-back enabled, the program SHALL open the check-cache handle **before** the plan phase that determines needs-work, so plan can record hits and fetches and store successful live plans. The program SHALL NOT defer opening the check cache until after the disk-space feasibility gate.

#### Scenario: Cache available during plan

- **WHEN** the user runs `update` with the check cache enabled
- **THEN** plan-phase lookups and stores can use the open cache before package mutation begins

### Requirement: One info summary of hits and fetches

At the end of an `outdated` or `update` run that performs package check or plan work with the cache enabled or refresh forced, the program SHALL log exactly one informational summary that reports how many packages used a valid cache hit and how many performed live fetch or plan network work (for example hit and fetch counts). The program SHALL NOT be required to log per-package hit or miss at info level. For `update`, plan-phase and mutate-phase cache traffic SHALL be included in that single end-of-run summary (not one summary per phase).

#### Scenario: Summary after mixed run

- **WHEN** a run uses valid cache entries for some packages and live network for others
- **THEN** one info log line (or equivalent single info message) reports both hit and fetch counts

#### Scenario: Update plan and mutate one summary

- **WHEN** `update` records cache hits during plan and additional fetches during the same run
- **THEN** exactly one hit/fetch summary is emitted for the run

### Requirement: Cargo deps plans cache selected direct floor snapshots

A successful cached `DepsAndAssets Cargo` runtime-lane plan SHALL retain, for every planned Cargo PV, the selected normalized tag floor or explicit tag-floor absence, coverage (`Complete` or `Incomplete` with reasons), resolved-path provenance, and the floor-policy/parser version that produced them. A valid cache hit SHALL provide those snapshots to content assessment, materialize-image floor planning, reuse/full classification, and apply without another tagged Cargo.toml fetch. Donor floors SHALL NOT be cached as tag facts because they belong to current overlay state. Facts about candidates that were probed but not selected SHALL NOT be required in the persisted payload.

Newly stored Cargo plans SHALL include those snapshots inside the existing deps plan payload. A Cargo deps entry that lacks the required selected-PV snapshots, coverage, or current floor-policy version SHALL be treated as a cache miss and replaced by live planning; a missing Cargo snapshot SHALL NOT be interpreted as a successfully probed absent floor. Existing non-Cargo deps entries SHALL remain usable when otherwise valid.

Cargo deps-plan validity SHALL include the configured tag prefix, Cargo package subdirectory, Cargo lock subdirectory, and floor-policy/parser version in addition to existing source and local-state fingerprint inputs. Changing any of those inputs SHALL make a cached Cargo plan a miss.

#### Scenario: Valid Cargo deps hit does not re-probe tag metadata

- **WHEN** a valid Cargo deps cache entry includes selected tag-floor snapshots with coverage and provenance for its planned PVs under the current floor-policy version
- **THEN** `outdated` or `update` uses those snapshots for assessment and apply without another tagged Cargo.toml fetch

#### Scenario: Old Cargo plan without snapshots misses

- **WHEN** an otherwise fresh pre-change Cargo deps entry lacks selected tag-floor snapshots
- **THEN** the program treats it as a miss, performs live planning, and does not treat the missing field as an absent Rust declaration

#### Scenario: Prior floor-policy version misses

- **WHEN** a cached Cargo plan was stored under a previous floor-policy/parser version
- **THEN** the program treats the entry as a miss and replaces it after a successful live plan

#### Scenario: Existing non-Cargo plan remains compatible

- **WHEN** an otherwise valid Go, Npm, Bun, or Sbcl deps entry has no Cargo floor snapshot field
- **THEN** it remains eligible for a cache hit

#### Scenario: Cargo probe policy change invalidates snapshot

- **WHEN** a cached Cargo plan was produced with a different tag prefix, package subdirectory, lock subdirectory, or floor-policy/parser version
- **THEN** the program treats the entry as a miss

### Requirement: Channel entries fingerprint every channel feed

For a package whose policy names release channels, the stable identifier of the configured update source in the entry fingerprint SHALL cover every channel's label and source, in policy order. A change to a channel's label, source or order SHALL make the entry a miss.

#### Scenario: Channel source changes

- **WHEN** a stored entry for `dev-util/claude-code-bin` was written while the `stable` channel used a different URL
- **THEN** the entry is a miss and both channels are fetched again

### Requirement: Deps entries keep upstream tag findings

A successful `DepsAndAssets` entry for a GitHub source SHALL store the versions skipped for lack of a full release with their commit dates, the commit date of the newest local version when a version was skipped, and the commits that planning saw for the tags of the local and planned versions. A run that uses the entry SHALL report skipped versions and moved tags from it as a live run would, judging age at the time of that run. An entry without these fields SHALL be a miss.

#### Scenario: Second run within the TTL

- **WHEN** `outdated` warns about a moved tag and runs again within the TTL
- **THEN** the second run logs the same warning without listing tags again

#### Scenario: Entry from an older build

- **WHEN** a deps entry for a GitHub source was written before these fields existed
- **THEN** the package is planned live once and the entry is rewritten

#### Scenario: Skipped version passes 24 hours

- **WHEN** a cached skipped version's commit was 23 hours and 59 minutes old when stored and is over 24 hours old now
- **THEN** the message is a warning

### Requirement: Deps entries keep unreadable versions

A successful `DepsAndAssets` entry SHALL store the versions that planning skipped as unreadable, as specified by `runtime-lanes`, each with its reason. A run that uses the entry SHALL report them as a live run would. An entry without this field SHALL be a miss, for every ecosystem and source.

#### Scenario: Second run within the TTL

- **WHEN** `outdated` warns about a skipped unreadable version and runs again within the TTL
- **THEN** the second run logs the same warning without reading that version again

#### Scenario: Entry from an older build

- **WHEN** a deps entry was written before this field existed
- **THEN** the package is planned live once and the entry is rewritten

#### Scenario: Nothing was skipped

- **WHEN** planning skips no unreadable version
- **THEN** the entry records that and is usable, and no warning is logged

### Requirement: Apt entries fingerprint the package and every index

For a package with an apt package index source, the stable identifier of the configured update source in the entry fingerprint SHALL cover the Debian package name and every index URL, in policy order. A change to any of them SHALL make the entry a miss. A successful entry SHALL store the one fetched version, as for other latest-only sources.

#### Scenario: Index URL changes

- **WHEN** a stored entry for `dev-util/claude-desktop-bin` was written while the arm64 index had a different URL
- **THEN** the entry is a miss and both indexes are fetched again

#### Scenario: Update within the TTL

- **WHEN** `update` runs within the TTL after `outdated` reported `dev-util/claude-desktop-bin`
- **THEN** it applies from the stored version without fetching either index again

### Requirement: Cache file with another schema version is not used

When the schema version of a check-cache file is not the one that the program writes, the program SHALL treat the file as empty and SHALL log one warning that names the file and the version it found. The next result that the program stores SHALL replace the file with one in its own schema version.

#### Scenario: File from an earlier build

- **WHEN** `outdated` runs, and an earlier build with a lower schema version wrote the cache file less than one TTL ago
- **THEN** the run logs the warning and checks every selected package live
- **AND** a second `outdated` within the TTL uses the new results and logs no such warning

#### Scenario: File from a later build

- **WHEN** a later build with a higher schema version wrote the cache file
- **THEN** the program ignores it in the same way, with the same warning
