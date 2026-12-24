# Design

## Context

See proposal.md for the incident. The relevant state of the code:

- `isLiveOverlayManagerPid` (`src/Update/Process/Docker.hs`) compares `/proc/<pid>/exe` with the sweeper's own executable path. Both sweeps use it: `sweepStaleMaterializeSessions` (all product containers) and `sweepStaleSnapshots` (`src/Smoke/Tree.hs`). The sweep test passes in a stub, so the real check has no coverage.
- Six places write the owner label by hand: materialize, tools, smoke, sandbox probe, compile-cache helper, and the snapshot (its `tar` container and the imported image). A seventh, the container that reads the prefix image's toolchain key, carries no labels at all.
- `withPackageContainer` turns any `docker rm -f` error into a run-wide latch (`sdRemovalFailure`) and returns that error in place of the run's result. The archived `bound-materialize-container-concurrency` design requires that a free slot is never inferred from a failed removal attempt.
- Package containers are created with `--rm`, so when one is killed the daemon removes it and our own `rm -f` gets "already in progress". In the incident, removal took 3.9 to 6.5 seconds after the container died.
- `app/Main.hs` maps every container-level failure to `FailDependencies`.
- The default log level is `warn`.

## Goals / Non-Goals

**Goals:**

- One definition of "owner is alive", used by both sweeps and tested against real processes.
- Keep the job limit on live package containers as strict as it is.
- Tell a package failure from a container failure in output, held entries and metrics.

**Non-Goals:**

- A registry of running commands, or any lock shared between them.
- A general retry policy for Docker commands.

## Decisions

### D1. Identify an owner by pid and start time

A new module, `Process.Owner`, holds the owner identity: the pid and the start time from field 22 of `/proc/<pid>/stat`. The parser splits after the last `)`, because the command name can contain spaces and parentheses. It provides the current process's identity, the liveness check, and the one function that builds the product, run, pid and start labels. All seven places call that function, and each container config carries the owner identity instead of a pid string. The new label is `mndz.overlay-manager.start`.

| Label start | `/proc/<pid>` | Verdict |
|---|---|---|
| recorded | same start, not a zombie | alive |
| recorded | different start | gone (`pid-reused`) |
| recorded or absent | missing, or state `Z` or `X` | gone (`owner-gone`) |
| recorded or absent | exists but cannot be read | alive |
| absent | exists | alive (`unverified`) |
| no usable pid label | not checked | gone (`no-owner`) |

If the program cannot read its own start time it leaves the label out, which falls back to the `unverified` row.

*Alternatives:* a lock file held by each run also survives any path, but adds files to clean up and fails when two commands use different cache directories. Checking only that the pid exists would keep a leftover for as long as an unrelated process holds a reused pid. Comparing executable hashes fails after a rebuild. The boot id is left out: a snapshot surviving a reboot would need the same pid and the same start tick to be mistaken for live.

### D2. List with labels, then decide

The container sweep reads id, name and the run, pid and start labels from one `docker ps -a` call with a format string, instead of one `inspect` per container. A container that disappears during the sweep therefore cannot be mistaken for one without an owner. `docker images` cannot print labels, so the snapshot sweep keeps its `image inspect`, now reading all labels at once. A snapshot whose inspect fails is skipped.

Items owned by the sweeping process itself are ignored: `update` sweeps twice, and its own containers are not news.

### D3. Report sweeps at warning level

Each successful removal logs one warning with the item's name, its run id and why its owner counts as gone. Info would be hidden at the default level, and compile-cache cleanup already logs its removals as warnings. Kept items and failed removals go only to metrics.

The `sweep` event carries `kind` (`container` or `snapshot`), `name`, `owner_run`, `owner_pid`, `result` (`removed`, `kept` or `failed`), `cause` (`alive`, `unverified`, `owner-gone`, `pid-reused` or `no-owner`) and, for a failure, `reason`. Using `reason` for the error text means the existing redaction applies. A new event kind is additive, so `schema` stays 3.

### D4. Confirm removal by listing, not by error text

After `docker rm -f` returns an error, the program polls `docker ps -a` for that exact name every second, up to a 60-second monotonic deadline. A successful listing without the name confirms removal. A failed listing confirms nothing. This does not depend on Docker's wording, and covers "already in progress", a removed container and a restarting daemon alike. The name is compared exactly in the output, because Docker's name filter is a pattern.

The wait runs inside the existing teardown step, so the "waiting on" report names it and a second stop press still cancels it. The clock and delay are parameters so tests do not sleep.

Standalone `smoke` uses the same confirmation. It never blocks later runs, and an unconfirmed removal there is only logged.

*Alternative:* treating "already in progress" as success would be faster, but frees a job while the old container may still run.

### D5. Cleanup never replaces a result

`withPackageContainer` returns what its body returned. An unconfirmed removal logs one warning, sets the latch and keeps the live-container count unchanged. The latch stays set for the rest of the run. The exit status does not change because of the warning alone.

A later unit refused by the latch says that its container was not started, and names the container whose removal could not be confirmed. The `Teardown` value gains the warning action, since the shutdown code has no logger of its own.

A native pass whose removal is unconfirmed still leads to a failed gate, because the prefix run is refused. Only a unit whose last run passed benefits.

### D6. Classify container failures once, at the end of a run

`FailStage` gains `FailContainer`, rendered `container`. It is set in three places:

1. Any failure returned before the session body runs: create, start, latch refusal, or unreadable prefix toolchain data.
2. The setup script inside the container failing.
3. When a run ends in failure, the program inspects the container once. If it is not running, the stage becomes `container` and the reason becomes `container stopped during <stage>: <original reason>`, with the original log file.

Checking once covers every step, including a network detach or several checks that all fail after the container died. The container uses `sleep infinity` as its main process, so no package failure can stop it.

*Alternative:* checking after each command, as materialize sessions do, needs the same logic in every step.

### D7. New hold reason

`HeldContainer` renders as `container`. The gate picks it when the failing run's stage is `container`; every other gate failure stays `gate`. The logged message keeps the `smoke gate failed:` prefix. Versions follow the `stale-gate` precedent: 5 for PV units and 6 for prune units. Nothing in the program reads these files back.

## Risks / Trade-offs

- [Older binaries still remove new containers] → Documented in the README. The risk ends when old copies are rebuilt or deleted.
- [An unlabelled leftover is kept while its pid belongs to another process] → Only affects items made by older builds, and only until that process exits.
- [A failed Docker daemon adds up to 60 seconds before `update` reports it] → Concurrent waits overlap, and no new container starts after the first one is unconfirmed.
- [Scripts filtering held entries on `gate` miss container failures] → New schema versions and README text.
- [A removal reported as failed, then completed after 60 seconds, still blocks the run] → Accepted. The limit is about nine times the slowest removal seen.

## Migration Plan

1. Finish or stop running commands, then rebuild every flavor in use.
2. Delete copied binaries built before the change.

Rolling back needs no data change. Older builds ignore the new label.
