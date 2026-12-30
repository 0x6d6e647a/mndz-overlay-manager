# run-metrics Specification

## Purpose

Records how long each part of a work-command run takes, along with process resource use, machine load, and the build that ran it, in a per-run file so performance can be compared across builds and runs.

## Requirements

### Requirement: Work commands record a run by default

When the operator runs `outdated`, `update`, `rebuild`, `gencache`, `smoke`, or `eclean` without `--no-metrics`, the program SHALL record that run to a run metrics directory. `list` and `github-token` SHALL NOT record a run.

#### Scenario: Update records a run

- **WHEN** the operator runs `update` with no `--no-metrics`
- **THEN** a new run metrics directory exists after the command finishes
- **AND** it contains a `run.jsonl` file for that run

#### Scenario: Smoke records a run

- **WHEN** the operator runs `smoke` with no `--no-metrics`
- **THEN** a new run metrics directory whose name ends in `-smoke` exists after the command finishes

#### Scenario: List does not record

- **WHEN** the operator runs `list`
- **THEN** no run metrics directory is created for that invocation

#### Scenario: Rebuild records a run

- **WHEN** the operator runs `rebuild opencode` with no `--no-metrics`
- **THEN** a new run metrics directory whose name ends in `-rebuild` exists after the command finishes

### Requirement: --no-metrics disables recording with a warning

The global option `--no-metrics` SHALL disable run recording for that invocation. When a work command that would otherwise record runs with `--no-metrics`, the program SHALL log a warning at the start of the run stating that metrics are disabled by `--no-metrics`. There SHALL be no configuration key that enables or disables metrics.

#### Scenario: Opt-out warns and writes nothing

- **WHEN** the operator runs `outdated --no-metrics`
- **THEN** the program logs a warning that metrics are disabled by `--no-metrics`
- **AND** no run metrics directory is created
- **AND** the command's exit status and results are the same as they would be with metrics on

### Requirement: --no-metrics on a command that never records

When `--no-metrics` is given with `list` or `github-token`, the program SHALL accept it and SHALL log a warning that metrics are not collected for that command, so the option has no effect. The exit status SHALL NOT change.

#### Scenario: List with --no-metrics

- **WHEN** the operator runs `list --no-metrics`
- **THEN** the program logs a warning that metrics are not collected for `list`
- **AND** `list` output and exit status are unchanged

### Requirement: GNU time is required unless metrics are disabled

Before loading configuration, a work command that will record SHALL verify that `/usr/bin/time` exists, runs, and reports itself as GNU Time. If it does not, the program SHALL log an error naming `/usr/bin/time` and the `--no-metrics` option, and SHALL exit with status `1` before any package, network, or Docker work. With `--no-metrics` this check SHALL NOT run.

#### Scenario: Missing GNU time fails early

- **WHEN** `/usr/bin/time` is absent and the operator runs `update`
- **THEN** the program exits with status `1`
- **AND** the error names `/usr/bin/time` and `--no-metrics`
- **AND** no GitHub request, package check, or Docker command was made

#### Scenario: Non-GNU time fails early

- **WHEN** `/usr/bin/time --version` does not identify GNU Time and the operator runs `gencache`
- **THEN** the program exits with status `1` with the same guidance

#### Scenario: Opt-out bypasses the check

- **WHEN** `/usr/bin/time` is absent and the operator runs `update --no-metrics`
- **THEN** the GNU time check does not fail the command

### Requirement: Metrics directory must be writable

Before loading configuration, a work command that will record SHALL create its run metrics directory. If the directory cannot be created or written, the program SHALL log an error naming the path and `--no-metrics`, and SHALL exit with status `1` before any package work.

#### Scenario: Unwritable state directory

- **WHEN** the metrics parent directory is not writable and the operator runs `outdated`
- **THEN** the program exits with status `1`
- **AND** the error names the directory and `--no-metrics`

### Requirement: Run metrics directory location

The program SHALL create each run's directory at `<state>/mndz/overlay-manager/metrics/<run-id>-<command>/`, where `<state>` is `XDG_STATE_HOME` when set and non-empty, otherwise `$HOME/.local/state`, and `<command>` is the work command name. The run's event file SHALL be `run.jsonl` in that directory.

#### Scenario: Default state home

- **WHEN** `XDG_STATE_HOME` is unset, `HOME` is `/home/op`, and `update` records run id `20261111T101500-0700-4242.a8f3`
- **THEN** the event file is `/home/op/.local/state/mndz/overlay-manager/metrics/20261111T101500-0700-4242.a8f3-update/run.jsonl`

### Requirement: One run id per invocation

The run id SHALL use the format defined for temp-workspace run roots. A work command SHALL create one run id at startup and SHALL use it for the run metrics directory, for the product temporary workspace run root when one is opened, and for the run label on materialize containers.

#### Scenario: Temp root and metrics share the id

- **WHEN** `update` opens a temp workspace run root and records metrics
- **THEN** the temp run root directory name and the metrics directory name begin with the same run id
- **AND** the run header's `run_id` equals that id

### Requirement: Runs are retained

The program SHALL NOT delete or prune run metrics directories.

#### Scenario: Older runs remain

- **WHEN** the operator runs `outdated` twice
- **THEN** both run metrics directories exist afterwards

### Requirement: Event file is JSON Lines with a schema version

`run.jsonl` SHALL contain one JSON object per line. Every object SHALL have an `ev` field naming the event kind (`run_start`, `span_start`, `span_end`, `sample`, `container`, `priority`, `counts`, `interrupt`, `sweep`, `log`, `upstream_tag`, `unreadable_version`, `upstream_file`, `run_end`). Every object except `run_start` SHALL have `t_ns`, the monotonic nanoseconds since the run started. The `run_start` line SHALL be first and SHALL carry `schema`, an integer format version, which is 4.

#### Scenario: First line is the header

- **WHEN** a recorded run's `run.jsonl` is read
- **THEN** its first line has `"ev":"run_start"` and an integer `schema`
- **AND** every other line has an `ev` and a non-negative integer `t_ns`

#### Scenario: Unknown fields are additive

- **WHEN** a later build adds a new span name or a new attribute to an existing event
- **THEN** `schema` does not change

#### Scenario: Removals raise the version

- **WHEN** a later build stops writing an event kind, a span name or a kind of `slot.wait`
- **THEN** `schema` goes up

#### Scenario: Priority event is additive

- **WHEN** a recorded run includes a `priority` event
- **THEN** `schema` is the same as for runs without one

#### Scenario: Counts moved out of the header

- **WHEN** a recorded run's header is read
- **THEN** it has no `jobs`, `net_jobs`, `make_jobs` or `xz_threads` field and no `*_source` field
- **AND** its `schema` is 2 or later

#### Scenario: Interrupt event is additive

- **WHEN** a recorded run includes an `interrupt` event or a `run_end` with a `shutdown` field
- **THEN** `schema` is the same as for runs without them

#### Scenario: Outcome labels are told apart by schema

- **WHEN** a recorded run's header has `schema` 3 or later
- **THEN** a `run_end` outcome of `completed` means exit status `0`
- **AND** in a run with `schema` 2 it can also mean a non-zero exit status

#### Scenario: Planning waits are told apart by schema

- **WHEN** a recorded run's header has `schema` 4 or later
- **THEN** no `slot.wait` span has kind `work`
- **AND** in a run with `schema` 3 or lower, `outdated`, `update` and `rebuild` can have such spans

#### Scenario: Upstream tag event is additive

- **WHEN** a recorded run includes an `upstream_tag` event
- **THEN** `schema` is the same as for runs without one

#### Scenario: Unreadable version event is additive

- **WHEN** a recorded run includes an `unreadable_version` event
- **THEN** `schema` is the same as for runs without one

#### Scenario: Sweep event is additive

- **WHEN** a recorded run includes a `sweep` event
- **THEN** `schema` is the same as for runs without one

#### Scenario: Upstream file event is additive

- **WHEN** a recorded run includes an `upstream_file` event
- **THEN** `schema` is the same as for runs without one

### Requirement: Run header records build identity

The `run_start` event SHALL include a `build` object with the package version, the git revision the binary was built from, whether tracked files differed from that revision at build time, the build flavor (`dev`, `release`, `coverage-dev`, `coverage-release`, or `unknown`), the GHC version, and the SHA-256 of the running executable file. When the revision is not known at build time, it SHALL be recorded as `unknown`.

#### Scenario: Release build header

- **WHEN** a binary built with the release flavor from a clean checkout records a run
- **THEN** `build.flavor` is `release`, `build.git_dirty` is `false`, and `build.git_rev` is that commit's full hash
- **AND** `build.exe_sha256` is the SHA-256 of the executable that ran

#### Scenario: Stale revision is detectable

- **WHEN** two runs report the same `build.git_rev` from executables with different contents
- **THEN** their `build.exe_sha256` values differ

### Requirement: Run header records host, invocation, and time tool

The `run_start` event SHALL include the run id, the command, the local start time in ISO 8601 extended form with offset, the host CPU count, kernel release, machine architecture and total memory, `--refresh` when applicable, package targets and excludes as given, the `/usr/bin/time` version, and the number of runtime capabilities. It SHALL NOT include the parallelism counts, which are recorded by the `counts` event.

#### Scenario: Invocation is reproducible from the header

- **WHEN** the operator runs `update --refresh dev-util/foo`
- **THEN** the header records command `update`, refresh `true`, and targets `["dev-util/foo"]`

#### Scenario: Outdated header records net jobs only

- **WHEN** the operator runs `outdated --net-jobs 3`
- **THEN** the header records no jobs, net jobs, make jobs or xz threads value
- **AND** the `counts` event records net jobs `3` as `cli`

#### Scenario: Update header records both limits

- **WHEN** the operator runs `update --jobs 2` on a host with eight processors
- **THEN** the header records no count values
- **AND** the `counts` event records jobs `2` as `cli` and net jobs `8` as `default`

### Requirement: Spans are nested start and end events

The program SHALL record each measured step as a `span_start` event when it begins and a `span_end` event when it ends. `span_start` SHALL carry an `id` unique within the run (a positive integer, increasing in start order), the `parent` span id or `null`, a dotted `name`, and an `attrs` object. `span_end` SHALL carry the same `id`, an `outcome` (`ok`, `skip`, or `fail`), and may add `attrs`. Span names are not a closed set.

#### Scenario: Sub-step nests under its step

- **WHEN** a package step starts a sub-step during `update`
- **THEN** the sub-step's `span_start.parent` is the package step's `id`

#### Scenario: Crash leaves open spans visible

- **WHEN** the process is killed while a span is running
- **THEN** `run.jsonl` contains that span's `span_start` and no matching `span_end`

### Requirement: Spans cover phases and package steps

Each recorded run SHALL have a root span for the command. Command phases (for `update`: plan, preflight, classify, disk gate, mutate) SHALL be spans under it. Every package progress step the operator can see (per-package start, step changes, success, skip, failure) SHALL produce a span carrying the package `category/package` in its attrs.

#### Scenario: Package step timeline

- **WHEN** `update` advances `dev-util/foo` through steps it shows as progress
- **THEN** each of those steps appears as a span whose attrs name `dev-util/foo`
- **AND** a soft-skipped package's span ends with outcome `skip`

### Requirement: HTTP requests are spans

Each HTTP request the program makes SHALL be recorded as a span with attrs for method, host, path, response status, and response body size. For `api.github.com`, the path SHALL be a route template with owner, repository, tag, and asset identifiers replaced by placeholders. Query strings, request headers, and tokens SHALL NOT be recorded.

#### Scenario: GitHub API call

- **WHEN** `outdated` fetches the latest release for a GitHub-hosted package
- **THEN** a span records host `api.github.com`, a path template, and the status code
- **AND** the span contains no token or `Authorization` value

### Requirement: Interactive waits are marked

Time spent waiting on the operator (passphrase or token prompts, and signing or SSH steps that may prompt) SHALL be recorded in spans whose attrs include `interactive: true`. While the progress display is paused for a prompt, the program SHALL record a `prompt` span covering that pause.

#### Scenario: Passphrase prompt

- **WHEN** `update` pauses its progress display for a GPG passphrase prompt
- **THEN** a `prompt` span with `interactive: true` covers the time until the display resumes

### Requirement: Subprocesses are measured with GNU time

When recording, each subprocess run for command work through the product's shared command execution SHALL be started as `/usr/bin/time -o <file> --quiet -f <format> -- <command> <args…>` and SHALL be recorded as a `proc` span. Wrapping SHALL NOT change the command's stdout, stderr, stdin, or exit status as seen by the program.

#### Scenario: Wrapped command output is unchanged

- **WHEN** a wrapped command writes to stderr and exits with status `2`
- **THEN** the program sees the same stderr text and exit status `2` as an unwrapped run

#### Scenario: Missing tool keeps its failure

- **WHEN** a command run through the shared execution names an executable that does not exist
- **THEN** the program reports the same missing-tool failure it reports with `--no-metrics`

### Requirement: Process span contents

A `proc` span SHALL record the command basename, the argument list after redaction, the working directory when set, the exit status, stdout and stderr byte counts, and a `time` object read from the time file with keys `wall_s`, `user_s`, `sys_s`, `cpu_pct` (string, as reported), `max_rss_kb`, `major_faults`, `minor_faults`, `swaps`, `invol_ctx`, `vol_ctx`, `fs_in`, `fs_out`, `exit`.

#### Scenario: Time data is attached

- **WHEN** a wrapped `xz` process finishes
- **THEN** its `proc` span's `time.max_rss_kb` and `time.wall_s` are numbers
- **AND** `time.cpu_pct` is a string such as `"387%"`

### Requirement: Time files are per process and read into the run

Each wrapped process SHALL write its own time file under the run metrics directory's `time/` subdirectory, named `<span-id>-<slug>[.outer|.inner].json` where the slug identifies the package and command basename. After the process ends the program SHALL read the file into the `proc` span and delete it. When the file cannot be read or parsed, the program SHALL keep it and record `time_parse_error` on the span.

#### Scenario: Successful ingest removes the file

- **WHEN** a wrapped process ends and its time file parses
- **THEN** the file is gone from `time/` and its data is on the `proc` span

#### Scenario: Unparseable file is kept

- **WHEN** a time file is empty or malformed
- **THEN** the file remains in `time/`
- **AND** the `proc` span has a `time_parse_error` attribute

### Requirement: Container commands are measured inside and outside

For each command run in a materialize container, the program SHALL wrap the host `docker exec` invocation (`.outer` time file) and the command inside the container (`.inner` time file). Both SHALL be recorded under one parent span so outer and inner results can be compared, and the inner span SHALL name the container.

#### Scenario: Inner and outer pair

- **WHEN** full-path materialize runs `go mod vendor` in the container
- **THEN** the run has a `.outer` result for the `docker exec` and an `.inner` result for `go`, both under the same parent span

### Requirement: Long-lived processes are not wrapped

Processes that live for the session (the materialize container's idle process and the GPG and SSH session supervisors) SHALL NOT be wrapped with GNU time. Each SHALL have a lifecycle span from start to stop.

#### Scenario: Container session span

- **WHEN** a materialize container session starts and is later removed
- **THEN** one span covers the session's lifetime
- **AND** no time file is written for the container's idle process

### Requirement: Arguments are redacted and environment is never recorded

Before recording command arguments, the program SHALL replace every occurrence of a known secret value (the GitHub token in use and secret environment values the product passes to commands) with `<redacted>`. The program SHALL NOT record environment variable values of any process.

#### Scenario: Token in an argument

- **WHEN** a command argument contains the GitHub token in use
- **THEN** the recorded argument shows `<redacted>` in place of the token

### Requirement: Git operations are measured subprocesses

When recording, every `git` subprocess the program starts for overlay or assets-worktree work (work-tree detection, dirty-path checks, staging, signed commits, `HEAD` lookup, push, and remote URL lookup) SHALL be a `proc` span with a `time` object, recorded like any other subprocess run through the product's shared command execution.

#### Scenario: Git status is measured

- **WHEN** `update` checks whether overlay paths are dirty
- **THEN** a `proc` span for `git` exists with its exit status and a `time` object
- **AND** the span does not include `interactive`

#### Scenario: Remote URL lookup is measured

- **WHEN** `update` reads the assets worktree's `origin` URL
- **THEN** a `proc` span for `git` with a `time` object records the lookup

#### Scenario: Missing git keeps its failure

- **WHEN** the `git` executable cannot be found on `PATH`
- **THEN** the program reports the same missing-tool failure it reports with `--no-metrics`

### Requirement: Signed commit and push spans are interactive

The `proc` spans for `git commit -S` and `git push` SHALL include `interactive: true`, because they can wait on the operator. Their stdout, stderr, stdin, signing environment, and exit status as seen by the program SHALL be unchanged by recording.

#### Scenario: Push and signed commit are marked interactive

- **WHEN** `update` creates a signed assets commit and pushes it
- **THEN** the `git commit` span and the `git push` span each include `interactive: true` and a `time` object

#### Scenario: Signed commit CPU use is not the signing cost

- **WHEN** a signed commit's `proc` span is read
- **THEN** its `time` object describes only the `git` process and its children
- **AND** the signing work done by the GPG agent is not attributed to it

#### Scenario: Signing environment is not recorded

- **WHEN** a signed commit runs with a signing-specific child environment
- **THEN** the recorded span contains the command arguments after redaction
- **AND** it contains no environment variable values

### Requirement: Interrupted measured subprocesses do not outlive the run

When a measured subprocess is cancelled, for example by an interrupt, the program SHALL terminate the processes that subprocess started, so recording does not leave a command running that would have stopped without it. A subprocess that completes SHALL NOT have its background processes terminated.

#### Scenario: Interrupt stops the command

- **WHEN** a measured subprocess is interrupted while its command is running
- **THEN** its `proc` span ends `fail`
- **AND** the command it started is no longer running afterwards

#### Scenario: Completed subprocess keeps its background processes

- **WHEN** a measured subprocess exits normally after starting a background process
- **THEN** that background process is left running

### Requirement: Remaining subprocesses have wall-clock spans

Subprocesses the program starts outside the shared command execution (GPG commands that build the session key home, and Portage `DISTDIR` and rusty_v8 snapshot reads) SHALL each be recorded as a `proc` span with wall-clock timing and exit status, without a `time` object. Interactive `ssh-add` SHALL be recorded the same way with `interactive: true`.

#### Scenario: Portage DISTDIR lookup is timed

- **WHEN** `eclean` queries Portage for its `DISTDIR`
- **THEN** a `proc` span for `portageq` with its duration and exit status exists in the run
- **AND** the span has no `time` object

### Requirement: Machine telemetry samples

While recording, the program SHALL write a `sample` event at run start, every 5 seconds, and at run end. Each sample SHALL include CPU utilisation by mode, load averages and running and total process counts, memory and swap use, CPU, memory, and IO pressure stall averages when the kernel provides them, and disk read and write bytes since the previous sample.

#### Scenario: Pressure is recorded

- **WHEN** the kernel exposes `/proc/pressure/io`
- **THEN** each sample includes IO pressure `some` and `full` averages

#### Scenario: Short run still has samples

- **WHEN** a recorded run lasts under 5 seconds
- **THEN** `run.jsonl` contains a start sample and an end sample

### Requirement: Samples list our processes and the busiest others

Each sample SHALL list every running process that belongs to this run (descendants of the manager process or processes in its materialize containers) and the 10 other processes with the highest CPU use since the previous sample. Each entry SHALL give pid, parent pid, short command name, CPU percent, resident memory, state, and `ours`. Full command lines SHALL NOT be recorded.

#### Scenario: Foreign load is attributable

- **WHEN** an unrelated process uses most of the CPU during a recorded `update`
- **THEN** samples list it with `ours: false` and its short command name

### Requirement: Container resource snapshot

Before removing a materialize container, the program SHALL read the container's control-group CPU totals and peak memory and SHALL record them in a `container` event naming the container. When the values cannot be read, the event SHALL record the reason instead.

#### Scenario: Snapshot at teardown

- **WHEN** a full-path unit's container is removed after materialize
- **THEN** a `container` event for that container records CPU microseconds and peak memory bytes

### Requirement: Run footer

When the command finishes, including early exits and handled interrupts, the program SHALL write a `run_end` event with the exit status, an `outcome` (`completed` for exit status `0`, `early-exit`, `failed`, `crashed`, or `interrupted`), the last phase entered, total wall time, CPU time and peak resident memory for the process and its waited-for children, runtime memory and garbage-collection totals when available, and the run's counters.

#### Scenario: Early exit is recorded

- **WHEN** `update` exits with status `1` because a package target is unknown
- **THEN** `run_end` records outcome `early-exit`, exit status `1`, and the phase it stopped in

#### Scenario: Closed terminal is recorded as an interrupt

- **WHEN** the terminal running `update` closes while packages are being applied
- **THEN** `run_end` records outcome `interrupted` and exit status `130`

### Requirement: Comparison counters

The `run_end` counters SHALL include check-cache hits and misses, GitHub API calls and the last observed rate-limit remaining, whether the materialize image was built, reused, not needed, or failed, package counts (selected, needing work, applied, skipped, failed), and total bytes of packed assets. The image counter SHALL record failed when units needed the final image and it was not ensured, either because ensure failed or because an image provider left changes in the overlay.

#### Scenario: Cold and warm runs differ in counters

- **WHEN** `outdated --refresh` runs and then `outdated` runs within the check-cache TTL
- **THEN** the first run's counters show cache misses and the second run's show cache hits

#### Scenario: Image prerequisite failure is counted

- **WHEN** `update` has full-path units waiting for the final image and a failed image provider left changes in the overlay, so the image is not built
- **THEN** the `run_end` image counter is `failed`, not `not-needed`

### Requirement: Recording never changes a run's outcome

After the startup checks pass, a failure to write metrics, read a time file, sample telemetry, or snapshot a container SHALL NOT change the command's exit status or results. On the first write failure the program SHALL log one warning and stop recording for the rest of the run.

#### Scenario: Disk full during a run

- **WHEN** writing `run.jsonl` fails partway through `update`
- **THEN** the program logs one warning that metrics recording stopped
- **AND** `update` continues and exits with the status it would have had without metrics

### Requirement: Smoke container commands are measured

When recording, each emerge step and each check command that `smoke` runs in a container SHALL be measured like a materialize container command: the host `docker exec` invocation (`.outer`) and the command inside the container (`.inner`) under one parent span that names the container. Each run SHALL have a span naming the ebuild atom and lane label, and each container SHALL have a `container` resource event before it is removed.

#### Scenario: Emerge step pair

- **WHEN** `smoke` runs the package step for `dev-util/crush-0.101.0` while recording
- **THEN** the run has a `.outer` result for the `docker exec` and an `.inner` result for `emerge`, both under the span for that smoke run

#### Scenario: Container snapshot

- **WHEN** a smoke container is removed after its run
- **THEN** a `container` event for it records CPU microseconds and peak memory bytes, or the reason they could not be read

#### Scenario: No-metrics run

- **WHEN** the operator runs `--no-metrics smoke`
- **THEN** commands in the container are not wrapped with GNU time and no run metrics directory is created

### Requirement: Smoke compile cache statistics are recorded

When recording, each standalone or gated smoke run that used the compile cache SHALL record its ccache hits and misses, its Rust cache hits and misses, the number of Rust compiles that could not be cached grouped by reason, the number of Go cache entries it added, and the result of a Go trim check when one ran. Each run SHALL also record post-run cache bytes and recent re-creation. Commands SHALL record sizes before and after cleanup and the number of caches removed.

#### Scenario: Run statistics

- **WHEN** the run of `dev-util/crush-0.101.0` finishes with the compile cache on while recording
- **THEN** the run metrics for that run contain its ccache hit and miss counts and its Go cache entries added

#### Scenario: Failed trim check is recorded

- **WHEN** the Go trim check fails during a recorded smoke command
- **THEN** the run metrics record the failed check and the Go version it ran with

#### Scenario: Opt-out run

- **WHEN** the operator runs `smoke --no-compile-cache` while recording
- **THEN** no compile cache statistics are recorded for its runs

#### Scenario: Rust statistics

- **WHEN** the run of `media-gfx/cadcraft-0.20.0` finishes with the compile cache on while recording
- **THEN** the run metrics for that run contain its Rust cache hits and misses
- **AND** the counts of uncacheable Rust compiles by reason, such as binaries and proc-macros

#### Scenario: Run without Rust

- **WHEN** a run that compiled no Rust finishes with the compile cache on while recording
- **THEN** its Rust cache hits and misses are recorded as zero

#### Scenario: First use across lanes

- **WHEN** two lanes use the same package and type after a recent budget eviction
- **THEN** both `compile-cache` events retain the run span, atom and counters and add `cache_bytes` in apparent bytes
- **AND** `recreated` is true only for the first run

#### Scenario: Missing measurement

- **WHEN** the post-run size cannot be measured
- **THEN** `cache_bytes` is null with a diagnostic reason and the run outcome and available counters are preserved

#### Scenario: Recording disabled

- **WHEN** a cache-enabled run uses `--no-metrics`
- **THEN** it skips the post-run size measurement and records no events
- **AND** cache protection, marker consumption and operator warnings still apply

### Requirement: Cleanup records its budget decision

While recording, each successful cache cleanup for `smoke` or `update` SHALL emit one `compile-cache.cleanup` with `size_before`, `size_after`, `budget`, `packages_removed` and `removed`. It SHALL include the mode, configured and automatic budgets, limiting factor, filesystem capacity and available bytes, applicable reserve, raw recent demand, possible suggestion, removal details, planned re-creations and caches protected for this command. Sizes SHALL be bytes.

#### Scenario: Automatic budget limited by space

- **WHEN** a 100 GiB filesystem has 20 GiB available, 30 GiB cached and a 24 GiB automatic reserve
- **THEN** `budget_mode` is `auto`, `max_size` is null, `budget_bound` is `free-space` and `budget` and `auto_budget` represent 26 GiB
- **AND** `fs_size`, `fs_available`, `free_reserve`, `recent_use_14d` and `suggested_max_size` describe the decision, with no numeric suggestion represented by null

#### Scenario: Explicit budget and removals

- **WHEN** a configured size limits cleanup and a package cache is evicted for budget
- **THEN** `budget_mode` is `size`, `max_size` holds the configured bytes and `budget_bound` is `size`
- **AND** `removed` labels the cache `category/package`, without a smoke type, and `removed_detail` gives each cache's label, reason, bytes and last-use age in seconds when known
- **AND** `removed_for_budget_bytes` and `newest_removed_age_s` describe only budget removals

#### Scenario: Prepared cache never used

- **WHEN** a marked package is selected and held before its gate
- **THEN** cleanup lists it in `recreated` as a candidate only, separately from `kept_for_command` for live caches protected against budget eviction
- **AND** no run claims that re-creation

### Requirement: Record final compile cache advice separately

When recording completes normally after cache cleanup, a separate `compile-cache.advice` event SHALL report the actual re-creation count, recommendation if any and final advice outcome. The outcomes SHALL distinguish `logged`, `repeated` (suppressed by cooldown) and `not-due`. An interrupted command SHALL NOT claim undelivered advice was logged.

#### Scenario: Two commands finish within the cooldown

- **WHEN** two qualifying commands finish minutes apart with identical advice
- **THEN** their final events report `logged` and `repeated`, respectively

#### Scenario: Oversized override only

- **WHEN** cleanup warns about an oversized override and no churn advice qualifies
- **THEN** the final event reports `not-due`

### Requirement: Smoke runs record disk use

When recording, each smoke run, standalone or gated, SHALL record the Portage build-directory size of every package it builds at the end of that package's install phase, the container's writable-layer size before removal, and the package step's distfiles size. An unreadable value SHALL be recorded as its reason. Measuring SHALL NOT change a run's outcome or disable a Portage sandbox.

#### Scenario: Build directory peak per package

- **WHEN** a run builds `dev-libs/foo` in its dependencies step and `dev-util/hk-2.13.0` in its package step while recording
- **THEN** the run records a build-directory peak for each of the two packages

#### Scenario: Writable layer at teardown

- **WHEN** a smoke container is removed after its run
- **THEN** its writable-layer size, or the reason it could not be read, is recorded

#### Scenario: No-metrics run measures nothing

- **WHEN** the operator runs `--no-metrics smoke`
- **THEN** no disk measurement is taken inside the containers

### Requirement: Gated runs are recorded under their unit

When recording, each gated run of `update` SHALL be recorded as a span under the unit's package span. The span SHALL carry the package, the PV, and the lane label when the run has one. When the gate ends, the span SHALL record the stage the run reached and the gate outcome. The run's measured commands and disk use SHALL be recorded under that span as for `smoke`.

#### Scenario: Gate span nests

- **WHEN** `update` gates `dev-util/hk-2.13.0` while recording
- **THEN** the gated run's span has the `dev-util/hk` package span as an ancestor and records the gate outcome

### Requirement: Applied process priority is recorded

When the manager applies its effective priority, a recorded run SHALL contain one `priority` event. The event SHALL give the requested nice and I/O priority (absent when unset), the effective nice and I/O priority, and whether the floor kept an inherited value for each.

#### Scenario: Floored nice is recorded

- **WHEN** the operator runs `update --nice 10` from a shell at nice 15
- **THEN** the `priority` event records requested nice 10, effective nice 15, and that the nice floor applied

#### Scenario: Unset priority is recorded

- **WHEN** the operator runs `update` with no priority options or keys from a shell at nice 0
- **THEN** the `priority` event records no requested values and effective nice 0

### Requirement: Shared scheduler waits are spans

Execution, package check and plan, pack, disk admission and gate dependency waits SHALL emit slot.wait spans with kind and capacity, ending on acquisition or termination of the wait. Use jobs for execution slots, net for package check and plan slots, pack for compression, disk with device and byte demand for admission, and gate-dependency with the dependency package for gate waits.

#### Scenario: Pack slot contention is visible

- **WHEN** two units are ready to pack at the same time during `update`
- **THEN** one unit has a `slot.wait` span with kind `pack` whose duration covers the other unit's compression

#### Scenario: Gate slot wait is visible

- **WHEN** two units reach their gates at the same time during `--jobs 1 update`
- **THEN** one unit has a `slot.wait` span with kind `jobs` whose duration covers the other unit's gated runs

#### Scenario: Dependency wait is visible

- **WHEN** `codex-acp` waits at its gate for `dev-util/codex`
- **THEN** `codex-acp` has a `slot.wait` span with kind `gate-dependency` that names `dev-util/codex`

#### Scenario: Check slot wait is visible

- **WHEN** more packages than the net jobs limit are checked by `--net-jobs 2 outdated` with a cold check cache
- **THEN** a waiting package has a `slot.wait` span with kind `net` and capacity `2`
- **AND** no check wait carries kind `jobs`

#### Scenario: Plan slot wait is separate from execution slots

- **WHEN** `update` plans more packages than the net jobs limit and later gates more units than the jobs limit
- **THEN** plan waits carry kind `net` with the net jobs capacity and gate waits carry kind `jobs` with the jobs capacity

### Requirement: Smoke storage observations

Smoke and update SHALL record relevant filesystem free space and per-gate storage observations when available. Runtime smoke snapshots and builds remain outside the hard staging estimate. Attribute ENOSPC to the package and gate or standalone run.

#### Scenario: Concurrent smoke consumes storage

- **WHEN** a gated build exhausts container storage
- **THEN** the affected package’s gate reports its disk failure and recorded observations remain available

### Requirement: Resolved counts are recorded

After the config loads and the counts are resolved, a recorded run SHALL contain one `counts` event. The event SHALL give, for each count that applies to the command (`jobs`, `net_jobs`, `make_jobs`, `xz_threads`), its resolved value and its source: `cli` when set by an option, `config` when set by a config key, or `default` otherwise. A count that does not apply to the command SHALL be absent.

#### Scenario: Outdated records net jobs only

- **WHEN** the operator runs `outdated --net-jobs 3`
- **THEN** the `counts` event records net jobs `3` with source `cli`
- **AND** the event records no jobs, make jobs or xz threads value

#### Scenario: Update records every source

- **WHEN** the config contains `jobs = 1`, and the operator runs `update --xz-threads 2` on a host with eight processors
- **THEN** the `counts` event records jobs `1` as `config`, xz threads `2` as `cli`, and net jobs `8` and make jobs `8` as `default`

#### Scenario: Counts event follows config load

- **WHEN** a recorded `update` run loads its config
- **THEN** the `counts` event is emitted after the config load and before any package work starts

### Requirement: Stop signals are recorded

During `update`'s package work, each Ctrl-C, SIGTERM or hangup the program counts as a stop press SHALL be recorded as an `interrupt` event. The event SHALL carry the signal name (`INT`, `TERM` or `HUP`) and the press count after that signal. It SHALL be written when the signal arrives, before the shutdown it starts.

#### Scenario: Two presses are recorded

- **WHEN** the operator presses Ctrl-C twice during package work
- **THEN** `run.jsonl` has two `interrupt` events with `signal` `INT` and `count` 1 and 2, in that order

#### Scenario: Hangup then SIGTERM

- **WHEN** the terminal hangs up during package work and the process later receives SIGTERM
- **THEN** `run.jsonl` has an `interrupt` event with `signal` `HUP` and `count` 1, and one with `signal` `TERM` and `count` 2

### Requirement: Interrupted runs record how far stopping got

A `run_end` with outcome `interrupted` SHALL carry `shutdown`. Its value is `complete` when every stopping step ran, `skipped-cleanup` when a second press skipped cleanup and units were still held, or `abandoned` when a third press quit at once. An abandoned run SHALL write its `run_end` before exiting, and MAY omit the resource and runtime totals it cannot gather in time.

#### Scenario: Shutdown depth is recorded

- **WHEN** the operator presses Ctrl-C once during package work and the run stops normally
- **THEN** `run_end` records outcome `interrupted` and `shutdown` `complete`

#### Scenario: Abandoned run still has a footer

- **WHEN** the operator presses Ctrl-C three times during package work
- **THEN** the last line of `run.jsonl` is a `run_end` with outcome `interrupted`, exit status `130` and `shutdown` `abandoned`

### Requirement: Update package container occupancy

Each recorded update sample SHALL include the current and peak combined number of live materialize and smoke containers for that run. The peak SHALL include sessions between samples and exclude Portage tools and image build containers.

#### Scenario: Short mixed overlap

- **WHEN** one smoke container stays live and a materialize container starts and stops between samples while tools are running
- **THEN** the next sample reports one live package container and a peak of at least two

### Requirement: Compression wait diagnostics

Recorded update pack waits SHALL retain their duration, kind and capacity and distinguish immediate admission from contention with an owner or earlier waiter. For a contended materialize session the record SHALL identify the container and report current memory in bytes at wait entry and exit when available. Missing measurements SHALL be distinguishable from zero and SHALL NOT fail the operation.

#### Scenario: Immediate compression

- **WHEN** a job requests an idle compressor with no queue
- **THEN** the pack span indicates immediate admission without an intervening jobs wait

#### Scenario: Contended compression

- **WHEN** a package waits behind another request and both memory readings succeed
- **THEN** the pack wait identifies contention and both current readings independently of the container lifetime peak

#### Scenario: Missing cgroup at cancellation

- **WHEN** a contended wait is cancelled and the final memory reading is unavailable
- **THEN** the wait ends with its cancellation outcome and missing reading, preserving any entry reading

### Requirement: Runs record whether they used the shared results

When recording, each smoke run that used the compile cache SHALL record in its `compile-cache` event, as `shared`, whether it used the package's shared Go and Rust results.

#### Scenario: Prefix run with private results

- **WHEN** a recorded prefix run keeps its Go and Rust results privately because the shared results are unavailable
- **THEN** its `compile-cache` event records `shared` as false

#### Scenario: Runs using the shared results

- **WHEN** a recorded native run and a recorded prefix run both use the package's shared results
- **THEN** both `compile-cache` events record `shared` as true

### Requirement: Failed runs record a reason

A `run_end` whose exit status is not zero and whose outcome is not `interrupted` SHALL carry `reason`, a non-empty text saying why the run failed. For a refusal it SHALL be the error text the operator saw. A `run_end` with outcome `completed` or `interrupted` SHALL NOT carry `reason`.

#### Scenario: Overlay ahead of its upstream

- **WHEN** `update` has work and refuses because the overlay branch is ahead of its upstream
- **THEN** `run_end` records outcome `early-exit`, exit status `1` and last phase `mutate`
- **AND** its `reason` is the refusal text, including the branch, its upstream and the commits it names

#### Scenario: Several target errors

- **WHEN** `update` exits because two package targets are unknown
- **THEN** `reason` contains both target errors

#### Scenario: Successful run

- **WHEN** a recorded run exits with status `0`
- **THEN** its `run_end` has no `reason`

#### Scenario: Interrupted run

- **WHEN** the operator interrupts `update` while packages are being applied
- **THEN** `run_end` records outcome `interrupted` and `shutdown`, and has no `reason`

### Requirement: Reasons for failed packages and smoke runs name them

When a run exits non-zero because packages or smoke runs failed, `reason` SHALL give how many failed and name each one once. When the whole run also failed for a reason of its own, that text SHALL come first.

#### Scenario: Two packages fail

- **WHEN** `update` applies some packages, and `dev-util/codex` and `dev-util/mise` fail
- **THEN** `run_end` records outcome `failed`
- **AND** `reason` says that 2 packages failed and names `dev-util/codex` and `dev-util/mise`

#### Scenario: Two versions of one package fail

- **WHEN** two versions of `dev-util/codex` fail in one `update`
- **THEN** `reason` names `dev-util/codex` once and counts one package

#### Scenario: Smoke run fails

- **WHEN** one of six runs of a `smoke` command fails
- **THEN** `run_end` records outcome `failed`
- **AND** `reason` says that 1 smoke run failed and names its atom and type

### Requirement: Early exit ends when a command's own work begins

A non-zero exit SHALL be recorded as `early-exit` until the command's own work begins, and as `failed` afterwards. Work begins when `update` or `rebuild` starts its package units, `smoke` its first item, `gencache` its first package, `eclean` its removals, and `outdated` its package checks. Planning progress, prerequisite checks and image builds before the first smoke item SHALL NOT count as work.

#### Scenario: Signing unlock fails

- **WHEN** `update` has work, and the signing key cannot be unlocked before any package unit starts
- **THEN** `run_end` records outcome `early-exit`

#### Scenario: Every package fails planning

- **WHEN** planning fails for every selected package of an `update`, and no refusal stops the run
- **THEN** `run_end` records outcome `failed` and `reason` names the packages

#### Scenario: Smoke image cannot be built

- **WHEN** `smoke` exits with status `1` because its image build failed
- **THEN** `run_end` records outcome `early-exit`

#### Scenario: Gencache stops at a package

- **WHEN** `gencache` exits with status `1` because cache generation failed for a package
- **THEN** `run_end` records outcome `failed`

#### Scenario: Eclean refuses the system distfiles directory

- **WHEN** `eclean` refuses because its path is the system Portage `DISTDIR`
- **THEN** `run_end` records outcome `early-exit`

### Requirement: Uncaught exceptions are recorded as crashes

When a recorded run ends with an uncaught exception that is neither an exit nor an interrupt, `run_end` SHALL record outcome `crashed`, and its `reason` SHALL be the exception's text without a call-stack backtrace. The exception SHALL still end the program as it would without metrics.

#### Scenario: Crash during package work

- **WHEN** an unexpected exception ends `update` while packages are being applied
- **THEN** `run_end` records outcome `crashed`, exit status `1` and the exception's text as `reason`

#### Scenario: Crash before package work

- **WHEN** an unexpected exception ends `update` during planning
- **THEN** `run_end` records outcome `crashed`, not `early-exit`

### Requirement: Errors and warnings are recorded as log events

Each error and warning the program logs during a recorded run SHALL be written once as a `log` event with `level` (`error` or `warning`) and `message`. It SHALL be written when the message is logged, even if the activity panel defers showing it, and even if the verbosity setting hides it. Informational and debug messages SHALL NOT be recorded.

#### Scenario: Failed smoke run leaves its cause

- **WHEN** a `smoke` run fails its check step
- **THEN** `run.jsonl` has a `log` event with level `error` whose message names the run, the cause and its log file

#### Scenario: Message deferred by the panel

- **WHEN** a warning is logged while the activity panel is open and is shown after the panel closes
- **THEN** `run.jsonl` has exactly one `log` event for it, timed when it was logged

#### Scenario: Quiet run

- **WHEN** the operator's verbosity setting hides warnings and the run logs one
- **THEN** `run.jsonl` still has a `log` event with level `warning` for it

### Requirement: Recorded messages are redacted and bounded

Before a `reason` or a `log` message is recorded, on `run_end`, on an event or on a span, the program SHALL replace known secret values with `<redacted>` and remove terminal colour codes. A text longer than 4,096 characters SHALL then be cut to its first 4,096 characters, followed by a marker giving how many were left out. Line breaks SHALL be kept.

#### Scenario: Token in an error

- **WHEN** an error text contains the GitHub token in use
- **THEN** the recorded `log` message and `reason` show `<redacted>` in its place

#### Scenario: Token across the cut

- **WHEN** a known secret starts before the 4,096th character of a longer text and ends after it
- **THEN** no part of the secret is recorded

#### Scenario: Multi-line tool error

- **WHEN** a failure text has several lines and colour codes
- **THEN** the recorded text keeps its line breaks and has no colour codes

### Requirement: Unstarted packages keep their reason

A package that fails or is skipped before its progress starts SHALL still produce a span carrying its `category/package`, the outcome and the reason.

#### Scenario: Image build fails before a package starts

- **WHEN** the materialize image cannot be built and `dev-util/hk` fails while waiting for it
- **THEN** a span for `dev-util/hk` ends with outcome `fail` and the image failure as its reason

### Requirement: Failed smoke runs end their span as failed

The span of a smoke run, standalone or gated, SHALL end with outcome `fail`, the stage it reached and the reason when the run fails, and with outcome `ok` when it passes.

#### Scenario: Check step fails

- **WHEN** a run of `dev-util/grok-bot-bin-1.6.0` fails its check step while recording
- **THEN** that run's span ends with outcome `fail` and carries the stage and the reason

### Requirement: Failed package count covers packages only

The `run_end` count of failed packages SHALL include only failures of a named package. A failure of the whole run SHALL NOT be counted as a failed package.

#### Scenario: Run-level failure is not a failed package

- **WHEN** `update` has work and stops because the signing key cannot be unlocked
- **THEN** the `run_end` counters record `0` failed packages

### Requirement: Upstream tag findings are recorded

Each skipped version and each moved or missing tag that a recorded run reports SHALL be written once as an `upstream_tag` event with `package`, `version`, `tag`, `reason` (`no-release`, `moved` or `missing`), `level` (`info` or `warning`) and whether it came from the check cache. A `no-release` event SHALL include the commit's date when known. A `moved` event SHALL include the recorded and current commits. The event SHALL be written whatever the log level.

#### Scenario: Skipped version at info level

- **WHEN** `outdated` skips a version whose tag is two hours old, at the default log level
- **THEN** `run.jsonl` has an `upstream_tag` event with reason `no-release` and level `info`

#### Scenario: Moved tag

- **WHEN** `update` reports a moved tag
- **THEN** its event has reason `moved` and both commits

### Requirement: Upstream tag totals are counted

The `run_end` counters of `outdated`, `update` and `rebuild` SHALL include the number of versions skipped for lack of a full release and the number of versions whose tag has moved or is missing.

#### Scenario: Nothing found

- **WHEN** `outdated` finds no such version
- **THEN** both counters are `0`

### Requirement: Sweep results are recorded

For each container or tree snapshot a sweep examines, except those of the command itself, the program SHALL record one `sweep` event. It SHALL give the kind of item, its name, its owner's run id and process id when known, whether it was removed, kept, or could not be removed, and the cause of that decision. A failed removal SHALL include its reason.

#### Scenario: Leftover removed

- **WHEN** a recorded command removes a container whose owner no longer runs
- **THEN** `run.jsonl` has one `sweep` event naming the container and its owner's run id and process id, with result `removed` and cause `owner-gone`

#### Scenario: Overlapping command

- **WHEN** a recorded `smoke` starts while an `update` has two containers running
- **THEN** `run.jsonl` has a `sweep` event with result `kept` for each of them
- **AND** nothing about them is logged

#### Scenario: Own containers

- **WHEN** `update` sweeps while its own Portage tools container is running
- **THEN** no `sweep` event is recorded for that container

### Requirement: Unreadable versions are recorded

Each version that a recorded `outdated` or `update` run reports as skipped because its runtime requirement could not be read SHALL be written once as an `unreadable_version` event with `package`, `version`, `reason` and `from_cache` (whether it came from the check cache). The event SHALL be written whatever the log level. The `run_end` counters of `outdated`, `update` and `rebuild` SHALL include the number of these versions.

#### Scenario: Several versions in one package

- **WHEN** `outdated` skips 27 unreadable versions of one package at the default log level
- **THEN** `run.jsonl` has 27 `unreadable_version` events, each with its own version and reason
- **AND** the counter is `27`

#### Scenario: Nothing skipped

- **WHEN** `update` skips no unreadable version
- **THEN** the counter is `0`

### Requirement: Requested upstream files are recorded

Each upstream file that a recorded run requests over the network, as specified by `upstream-files`, SHALL be written once as an `upstream_file` event with `repository`, `tag`, `path`, `host` and `result` (`fetched`, `missing` or `failed`). It SHALL carry `commit` when the file was requested by commit, and `reason` when the result is `failed`. A file read from the store SHALL NOT produce an event. The number of attempts SHALL NOT change the number of events.

#### Scenario: File fetched

- **WHEN** `outdated` fetches `crates/engine/Cargo.toml` of `storytold/designcraft` at tag `v0.23.0` from the API
- **THEN** `run.jsonl` has one `upstream_file` event with that repository, tag and path, host `api.github.com`, the commit, and result `fetched`

#### Scenario: File failed after retries

- **WHEN** a file gets HTTP 503 on all 6 attempts
- **THEN** `run.jsonl` has one `upstream_file` event for it with result `failed` and the reason

#### Scenario: Every file was stored

- **WHEN** a run finds every upstream file it needs in the store
- **THEN** `run.jsonl` has no `upstream_file` event

### Requirement: Upstream file totals are counted

The `run_end` counters of `outdated`, `update` and `rebuild` SHALL include `upstream_files.fetched`, the number of upstream files fetched over the network, and `upstream_files.reused`, the number read from the store. Both SHALL be `0` when there were none. A file that a run uses several times SHALL count once.

#### Scenario: First and second run

- **WHEN** `outdated --refresh` runs twice with an empty store and no upstream change in between
- **THEN** the first run's counters show fetched files and `0` reused
- **AND** the second run's counters show `0` fetched and the same number reused

#### Scenario: Plans come from the check cache

- **WHEN** `outdated` uses a cached plan for every package
- **THEN** both counters are `0`
