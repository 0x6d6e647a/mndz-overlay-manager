# Design

## Context

The suite is one tasty tree started by `defaultMain` in `test/Main.hs`. Every entry path reaches that binary: `scripts/coverage` (three runs: Overall, `-p Unit`, `-p Integration`), `just test`, `just test-release`, `just coverage <pattern>`, and a direct `cabal test`. Nothing sets a tasty timeout today; only two Waves tests guard themselves with a 15 s `race`. Re-entered probe processes (GPG/SSH supervisor, TTY and priority probes) return before `defaultMain` and never see the tree. See `proposal.md` for the motivating 7.5-hour stall.

Verified while exploring:

- The built test binary accepts `-t|--timeout` and reads `TASTY_TIMEOUT`; `TASTY_TIMEOUT=1ms` fails tests with `Timed out after 1ms` and a rerun hint.
- A scratch program on the project's pinned tasty (1.5.4) showed that wrapping a tree in `adjustOption (\t -> if t == NoTimeout then mkTimeout n else t)` applies `n` by default, while `TASTY_TIMEOUT=5s` and `--timeout=100ms` both take precedence.
- The slowest legitimate tests measured about 3 s on the `coverage-dev` binary, even oversubscribed.

## Goals / Non-Goals

**Goals:**

- Every test is bounded by 60 s by default, on every entry path, from one definition.
- A timeout failure names the test and fails the run, so `just check` ends instead of stalling.
- The default stays overridable per run without editing the repo.

**Non-Goals:**

- Bounding an uninterruptible foreign call or non-allocating loop, or the coverage step as a whole (see proposal Non-goals).
- Changing how any individual test synchronizes, or tuning per-test budgets.
- Adding a new ingredient, dependency, or wrapper script.

## Decisions

**D1. The default lives in `test/Main.hs` as an `adjustOption` on the root group.** The function replaces only `NoTimeout` with `mkTimeout 60_000_000` (microseconds) and passes any explicit value through. Because tasty parses the command line and environment first and then applies the tree's `adjustOption`, an explicit `--timeout` or `TASTY_TIMEOUT` wins. The value is defined once, as a named constant next to `main`, with a comment saying it is the hang backstop and is about 20 times the slowest legitimate test.

- Alternative: export `TASTY_TIMEOUT` in `scripts/with-flavor` for the `test` verb. One site and overridable, but raw `cabal test` is unbounded and the default is hidden in shell.
- Alternative: pass `--timeout` in `scripts/coverage` and three `justfile` recipes. Four copies can drift, raw `cabal test` stays unbounded, and hand-built nested quoting has already produced false failures.
- Alternative: `localOption`. It would force the value and break the override path, so it is rejected.

**D2. 60 s.** About 20 times the slowest legitimate test, so a loaded machine needs a large slowdown to cause a false failure, while a hang costs one minute. 30 s was judged too close to loaded-machine variance; 120 s only delays the signal.

**D3. No script, justfile, or `hk.pkl` change.** The entrypoint inherits the bound from the binary it runs. The "entrypoint SHALL fail on a hung test" behavior in the spec is therefore delivered by the suite, and the spec states it as suite behavior that the entrypoint inherits.

**D4. Documentation scope.** CONTRIBUTING gets the default, the override (`TASTY_TIMEOUT=<value>` or `--test-options='--timeout=<value>'`), and a sentence that a timeout failure names the test to rerun with `just coverage <pattern>`. It lands in three places: the paragraph under pipeline step 3, the Tests section, and the "coverage gate fails" row. AGENTS.md keeps only pointers and needs no edit.

## Risks / Trade-offs

- [A slow but healthy test times out on a loaded machine] → 20 times margin; the override documented in CONTRIBUTING; verification runs the full suite sequentially and under moderate load and expects no timeouts.
- [Timeout interrupts a test mid-cleanup and leaves a temp tree or child process] → Tests already run under a per-process temp root that is removed at suite exit; the rare leftover is the same class as a killed run. Verify no new leftovers in the scratch proof.
- [Uninterruptible hang still stalls the gate] → Accepted and recorded as a non-goal; revisit with a step-level cap if one ever escapes.
- [Timeout applies to `-p` single-test reruns too] → Intended; a rerun behaves like the gate. Override for debugging under `+RTS -xc` or a debugger with a larger `TASTY_TIMEOUT`.
- [QuickCheck properties have their own inner timeout] → Left at its default; unrelated to this bound.

## Verification

- In a scratch copy only, add a test that blocks forever, run it, and confirm `Timed out after 1m` (or a shortened override), the test name, and a non-zero exit.
- Run the full `coverage-dev` suite sequentially and under moderate load (`waves-flake-evidence/load.sh` with `NICE=1` and a scratch `TMPDIR`, never while the machine is in use) and confirm zero timeouts.
- Run `just check` and confirm the three `.tix` files and the reports are still written.
