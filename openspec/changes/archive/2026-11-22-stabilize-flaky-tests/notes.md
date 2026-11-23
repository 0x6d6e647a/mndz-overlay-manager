# Notes

Measurements for `stabilize-flaky-tests`, taken against the pristine `coverage-dev` test binary built from `8469408`
(harness: `load.sh` and `classify.sh` from the wiki handoff, scratch `TMPDIR`, one `HPCTIXFILE` per process, `nice -n 19`).

## Baseline (pristine `8469408`)

| Measurement | Result |
|-------------|--------|
| Waves group, 6 procs x 20 runs (task 1.1) | 111/120 pass; 9 failed: 5 run-root exceptions, 4 flake-1 deadlocks |
| Full suite, 30 sequential runs (task 1.2) | 30/30 pass (gate-level baseline is weak, as the design expected) |
| Run roots leaked into the scratch `TMPDIR` by those 30 full-suite runs | 2758 (about 92 per run) |
| Real `/tmp/mndz/overlay-manager` around one pristine `just check` (task 1.3) | 11634 -> 11818 entries (+184); the gate aborted in its Integration pass, so this is two full passes plus part of a third |
| That pristine `just check` | failed: `GitMv-only never calls image ensure` threw `removePathForcibly ... Directory not empty` on run root `20260810T154207-0700-4242.a8f3` (the shared run id, flake 2) |

An operator `update` run was live on this machine throughout, which is why the soaks use a scratch `TMPDIR` and `nice 19`.

## Candidate

- Longest `AF_UNIX` path under the per-process root (template `omt`, 7-digit pid, 33-character run id, default `/tmp`): 99 bytes for `S.gpg-agent.extra`, 101 for `S.gpg-agent.browser` (limit 108). The `omt` template keeps every agent socket under the limit.
- Waves group, 6 procs x 100 runs: 600/600 pass, scratch `TMPDIR` empty afterwards (baseline: 9 failures in 120).
- Overlap test alone, 8 procs x 60 runs: 480/480 pass.
- `testReadyOrder` spike (100 ms delay on the first span-start hook, `-N4`): unfixed shape failed 11/20 with `["cancelled","provider","oldest"]`; handshake shape failed 0/20. Real test: 100/100 isolated runs pass.
- `testWaitStatuses` spike (100 ms delay before `ghGate`): unfixed shape (30 ms sleep) failed 5/5 on "names the dependency"; handshake shape passed 5/5. Real test: 100/100 isolated runs pass.
- Gastown group, 8 procs x 60 runs: 480/480 pass, scratch `TMPDIR` empty afterwards, no `/tmp/gastown-gate-*` left.
- Full suite, 10 sequential runs at `nice -n 19`: 10/10 pass, scratch `TMPDIR` empty afterwards (pristine baseline: 30/30 pass, 2758 leaked run roots).
- `just check` x3 on the candidate: green each time (ormolu, hlint, stan, weeder over `dist/release/hie/test`). Real `/tmp/mndz/overlay-manager` entries: 11818 before and 11818 after, every run (pristine: +184 and a failed gate).
- `git diff --stat`: only `test/`, `CONTRIBUTING.md`, and `openspec/` changed; nothing under `src/`, and the handoff B `src/Update/Apply.hs` hunk is not included.
