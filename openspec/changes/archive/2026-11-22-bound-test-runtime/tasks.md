# Tasks

## 1. Default per-test timeout

- [x] 1.1 In `test/Main.hs`, add a named constant for the 60 s default and wrap the root test group passed to `defaultMain` in an `adjustOption` that replaces only `NoTimeout` with that value. Comment it as the hang backstop. Verify with `just build` and `just test Properties` (the suite still runs and passes).
- [x] 1.2 Prove the override path on the built dev binary: run a single fast test with `--timeout=1ms` (fails, named, non-zero exit) and with `TASTY_TIMEOUT=5m` (passes), via `just test` using `--test-option=--timeout=1ms` and the environment variable. Verify the output shows `Timed out after 1ms` and the passing run is green.
- [x] 1.3 Prove the guard fires on a never-finishing test, in a scratch copy of the repo only (not this tree): add a test that blocks forever, run it with a shortened `TASTY_TIMEOUT` and with the default, and verify `Timed out after <value>`, the test name in the output, and a non-zero exit. Discard the scratch copy.

## 2. Documentation

- [x] 2.1 In `CONTRIBUTING.md`, update the paragraph under pipeline step 3 and the Tests section to state the 60 s default, the override (`TASTY_TIMEOUT=<value>` or `--test-options='--timeout=<value>'`), and that a timeout failure names the test. Verify the text matches the delta spec's documentation requirement.
- [x] 2.2 In `CONTRIBUTING.md`, extend the "coverage gate fails" row of the "If a hook or gate fails" table so a timed-out test is rerun with `just coverage <pattern>`. Verify by reading the row against the spec scenario "Docs describe the timeout".
- [x] 2.3 Confirm `AGENTS.md` still holds only pointers (no pipeline restatement needed) per `project-docs`; verify no edit is required, or add one sentence if the rerun guidance there would otherwise be stale.

## 3. Gate and spec

- [x] 3.1 Run the full `coverage-dev` suite sequentially and then under moderate load (`waves-flake-evidence/load.sh` with `NICE=1` and a scratch `TMPDIR`, not while the machine is in use) and verify zero timeouts.
- [x] 3.2 Run `just check` and verify it is green, the three `.tix` files and reports are written, and `coverage entrypoint OK` prints.
- [x] 3.3 Run `openspec validate bound-test-runtime --strict` and verify it passes. Mark tasks complete only once 3.1 and 3.2 are green. Then sync the delta into `openspec/specs/test-coverage/spec.md` at archive and verify the main spec has no change-delta wording.
