# Proposal

## Why

`just check` once stalled for 7.5 hours in its coverage step: the `coverage-dev` test binary sat idle on `-p Integration` and was killed by hand, and the stuck test was never identified. Nothing bounds a single test, so a blocked test turns the blocking gate into an unbounded wait with no name attached. A per-test timeout turns the same hang into a one-minute failure that names the test. The `src/` cause of the observed hang is already fixed; this change is the backstop for the next one.

## What Changes

- The test suite SHALL apply a default per-test timeout of 60 seconds to every test, set once on the tasty tree in `test/Main.hs`. It replaces only tasty's "no timeout" default, so `--timeout` and `TASTY_TIMEOUT` still override it.
- A test that exceeds the timeout fails with `Timed out after <value>` and its name, and the suite exits non-zero. Other tests keep running.
- The bound reaches every way the suite is run (`just check`, `just coverage`, `just test`, `just test-release`, and a direct `cabal test`) with no change to `scripts/coverage`, `scripts/with-flavor`, or the `justfile`.
- CONTRIBUTING documents the default, how to override it, and that a timeout failure is rerun like any other (`just coverage <pattern>`).
- The `test-coverage` capability gains a requirement that a hung test fails the run with its name.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `test-coverage`: adds a requirement that every test is bounded by a per-test timeout, so a test that never finishes fails the coverage entrypoint with its name instead of stalling it.

## Impact

- `test/Main.hs`: one `adjustOption` wrapper around the root test group.
- `CONTRIBUTING.md`: the pipeline paragraph under step 3, the Tests section, and the "coverage gate fails" row in the "If a hook or gate fails" table.
- `openspec/specs/test-coverage/spec.md`: one added requirement (via this change's delta).
- No change to product code, CLI behavior, `hk.pkl`, `scripts/`, or `justfile`.

## Non-goals

- A step-level cap on the coverage step (a `timeout` wrapper in `hk.pkl` or an `hk` step timeout). The observed hang was an idle process, which tasty can interrupt. A test stuck in an uninterruptible foreign call or a tight non-allocating loop would still not be stopped; revisit if a hang ever escapes the per-test timeout.
- Fixing any flake or hang. Those are separate changes; this one only makes a hang fail with a name.
- Per-test timeout overrides for individual slow tests, or a QuickCheck inner timeout (`--quickcheck-timeout` is a separate option and is left at its default).
- Numeric coverage floors, which remain unenforced.
