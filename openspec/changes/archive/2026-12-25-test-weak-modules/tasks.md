# Tasks

## 1. Confirm the starting point

- [x] 1.1 Compare the MODIFIED requirements in this change with their current text in `openspec/specs/`, and rebase them if they moved. Verify that only the intended differences remain and that `openspec validate test-weak-modules` passes. With `--strict`, the only warning allowed is the length of "Suite exercises required product surfaces", which was that long before.
- [x] 1.2 If `src/`, `test/` or the package file changed since 7cbf302, run `just coverage` and record the Overall counts here. Otherwise the counts in the design apply. Verify that every exempt module still has the count in the design or here.
  - Nothing had changed since 7cbf302, so the counts in the design apply.
- [x] 1.3 Move this change's `fixtures/` to `test/fixtures/` with `git mv` where possible, README included, as `test/fixtures/{uv,pdm,pypi}` and `test/fixtures/README-tool-output.md`. Verify that every file named in the README exists, that every fixture is named in it, and that no file contains a home directory, a user name or an email address.

## 2. Shared groundwork

- [x] 2.1 Make free space injectable as in design D7: a reader field in the Go, Bun, Cargo, Sbcl, uv and pdm operations and in `ApplyEnv`, an argument for `checkPostCloneForClass`, and one reader with plenty of space in the test support module. Give it to every existing test that builds or materializes. Verify that the only production use of `getFreeBytes` outside `Update.DiskSpace` is where the operations and `ApplyEnv` are filled.
- [x] 2.2 Add one test for each of the six builders and one for the admission check in materialize, each with an injected measurement that is too small. Verify that each fails with its free-space error, that the command log ends after the clone (or before any command, for the admission check), and that the unit reports no archive.
- [x] 2.3 Run the test binary twice in a copy of the tree, once with 600 MB and once with 12 GB of temp space, each split into Unit and the rest, so that all four parts run at the same time. Use a tmpfs mounted inside `unshare --user --map-current-user --keep-caps --mount`, and start the binary through a second `unshare --user --map-current-user`, so that it runs without the extra capabilities. Verify that all tests pass in all four parts. Before this change, 101 fail with 600 MB.
  - All 1993 tests at that time passed in all four parts: 1570 Unit and 423 others, with 600 MB and with 12 GB. The temp filesystem has to be mounted at a short path, because `ssh-agent` sockets have a length limit.
- [x] 2.4 Replace the four copies of the name rule with one exported `normalizeName` (design D1), and key `sdistRequires` in `Update.Pdm.Pack` by the normalized name. Verify with tests for case, `-`, `_`, `.`, and runs of them, and with a test that a backend `dotty.name` finds the locked `dotty-name`.
- [x] 2.5 Move `verifyFileHash` to `Update.Assets.Hash` and let its error name the file. Verify with tests for a match in a different case, a mismatch, and a missing hash, and that the pdm builder still uses it.

## 3. The uv builder

- [x] 3.1 Change the lock model as in design D2, and remove the parts that D8 lists. Verify with tests on the captured locks that all four parse with the expected names, versions, sources and hashes, that a project without a version is accepted, and that a package-index entry without a version is rejected. Verify that no hand-written lock remains that imitates a form a captured file has.
- [x] 3.2 Add `Test.UvBuilder` with the fake runner and the hash helper from design D9, and a first success test on the captured `codex-as-mcp` lock with two backend rounds. Verify that it compares the full command log, the archive members and the progress order, that the log has no `uv lock`, and that an unknown command fails the test.
- [x] 3.3 Replace `freezeNames` with the entry parser, match packages by name and version, and refuse dependencies from outside a package index before any download. Remove `packGit` and the code that only it needs (design D3). Verify with the captured output that `forked` 2.0.0 is packed, that git, directory, archive and workspace dependencies are named in one error with no download in the log, that an unselected git entry does not fail, and that a version missing from the lock is named.
- [x] 3.4 Verify every download against its hash (design D4). Verify with tests that a locked and a backend sdist with a wrong hash fail before any unpack or `cargo vendor`, that a lookup without a hash fails, and that a correct Rust sdist is vendored, repacked and present in the archive with `vendor/` and `.cargo/config.toml`.
- [x] 3.5 Run the backend lookup script once with the slot's Python, with `urlopen` replaced by a function that returns the captured PyPI response of `coverage` 7.4.4. Verify that it prints the URL and the SHA-256 of the sdist, and record the output here.
  - Run with Python 3.13 as `sdist_url.py coverage 7.4.4`. It printed these two lines, and the builder read both:

    ```text
    https://files.pythonhosted.org/packages/bf/d5/f809d8b630cf4c11fe490e20037a343d12a74ec2783c6cdb5aee725e7137/coverage-7.4.4.tar.gz
    c901df83d097649e257e803be22592aedfd5182f07b3cc87d640bbb9afd50f49
    ```
- [x] 3.6 Stop at the first failure in `fetchSets` and `requirementSets` (design D6). Add the remaining uv cases of the table in design D9. Verify for each failing step that the error reaches the caller, that the command log ends at that step, and that no archive is reported.
- [x] 3.7 Give `productionProbeUvSync` a runner argument, and test it as in design D9. Verify that the order of the slots, the first success, a missing interpreter, a failed clone and a missing project directory are covered, and that the production caller still passes the timed runner.
- [x] 3.8 Break the uv builder in the four places of design D13, one at a time. Verify that at least one test fails each time, record its name here, and verify with `git diff` that every edit is reverted.
  - Skip the hash check: "locked sdist with a wrong hash" and "backend sdist with a wrong hash" fail.
  - Look up by name only: "packs the installed version of a forked name" and "installed version missing from the lock" fail.
  - Skip `-e` lines: "uv pip freeze lines" and "dependencies from outside an index are refused together" fail.
  - Keep downloading after a failed backend: "a failed command ends packing" and "backend sdist with a wrong hash" fail.
- [x] 3.9 Pack `codex-as-mcp` 2026.6.29.1 once with the fake runner, with the sdists of the archive in `/var/cache/distfiles` as downloads. Verify that the archive has the same file list as the published one. Files that `cargo vendor` changed have no original to check, so give them their own hash, and list them here.
  - 91 files packed (58 locked, 33 backends) and 91 published, with the same names and the same bytes. `cargo vendor` had rewritten these four, which were given their own hash: `cryptography-45.0.6.tar.gz`, `nh3-0.3.0.tar.gz`, `pydantic_core-2.33.2.tar.gz` and `rpds_py-0.27.0.tar.gz`.

## 4. The pdm builder

- [x] 4.1 Add `Test.PdmBuilder` with a success test on the captured `cmake-language-server` lock, including the `coverage` sdist and its `setuptools` backend, and one in a lock subdirectory. Verify that it compares the full command log, the archive members and the progress order.
- [x] 4.2 Delete `platformOnlyNames` and the parts that design D8 lists for pdm. Change `testPackPlan` so that it no longer adds `colorama` to pdm's selection. Verify with the captured Windows-marker lock that `colorish` is packed, and with the `cmake-language-server` lock that `colorama` is not.
- [x] 4.3 Accept yanked files that the lock names, and choose only final releases as backends (design D5). Verify with the captured responses that `pytest` 8.1.0 is packed, that a yanked backend release is skipped, that `0.0.0` wins when `2.0.0a4` is the only newer release, and that a backend with only pre-releases fails with its name.
- [x] 4.4 Stop at the first failure in `growRequires` (design D6). Add the remaining pdm cases of the table in design D9. Verify for each failing step that the error reaches the caller, that the command log ends at that step, and that no archive is reported.
- [x] 4.5 Break the pdm builder in the four places of design D13, one at a time. Verify that at least one test fails each time, record its name here, and verify with `git diff` that every edit is reverted.
  - Skip the hash check: "a yanked file that the lock names is packed" and "file with a wrong hash" fail.
  - Drop Windows-only names: "a direct dependency with Windows-only edges is packed" fails.
  - Allow pre-releases: "order of backend releases" and "choice of an unlocked backend" fail.
  - Drop yanked locked files: "a yanked file that the lock names is packed" fails.
- [x] 4.6 Pack `cmake-language-server` 0.1.11 once with the fake runner, with the files of the archive in `/var/cache/distfiles` as downloads. Verify that every packed file is identical to the published one.
  - 15 files packed and 15 published, all identical.

## 5. Planning and materializing

- [x] 5.1 Test `planUv` and `planPdm` with the lock in a subdirectory, a lock without a version, and a source that is not GitHub. Verify that both files are requested from the subdirectory and that the uv probe gets it.
- [x] 5.2 Test the full materialize path for a uv and a pdm package in the Integration group, up to the published assets and the written ebuild. Verify the distfile name, the release tag, the raw git tag in the archive URL, the Python slot, and the progress steps.
- [x] 5.3 Test the errors of the dispatch: no Python slot in the plan, no git tag in the plan, and a source that is not GitHub, for uv and for pdm. Verify that no command runs and that nothing is published.

## 6. The small modules

- [x] 6.1 Add the tests for `Update.GitHubToken` from design D11. Verify that the file is unchanged after every failure, that it has mode 0600 after a success, and that no error or result contains the token or the password.
- [x] 6.2 Add the tests for `Smoke.Ceilings`, `Update.Manifest.Dist` and `Update.Gate.Staging` from design D11. Verify that each asserts the resulting values or files, not only success.
- [x] 6.3 Add the tests for `Update.SshAgent` from design D11, through the exported functions. Verify that the export list is unchanged and that no test starts an agent or reads the operator's keys.
- [x] 6.4 Run `just coverage`. Verify that each of the seven modules is at 60% or more. If one is not, add tests for behaviour that is still untested, or stop and ask the user. Do not add tests that only execute code.
  - `Update.Manifest.Dist` 100.00%, `Smoke.Ceilings` 98.09%, `Update.Gate.Staging` 96.90%, `Update.Pdm.Deps` 93.73%, `Update.Uv.Deps` 93.42%, `Update.GitHubToken` 88.62%, `Update.SshAgent` 66.37%.

## 7. Floors, documentation and the gate

- [x] 7.1 Remove the seven exceptions from `.config/coverage.floors`, and raise the Overall floors to the values that the gate suggests. Verify that `Process.Hangup` is the only exception left and that `just coverage` passes.
- [x] 7.2 Update `CONTRIBUTING.md`: the notes on tests say where captured tool output lives and how to add to it, and that tests must not depend on free disk space. Verify that the statements match the new requirements in `test-coverage` and that every path exists.
- [x] 7.3 Update `README.md` where it describes `update`: uv dependencies from outside a package index are refused, and why. Verify that the wording matches the error the program prints.
- [x] 7.4 Run `just format`, then the release build, then stan and weeder. Verify that all pass and that `.config/stan.toml` and `.config/weeder.toml` are unchanged.
  - `hk check --all` of task 7.5 ran the release build, stan and weeder after `just format`.
- [x] 7.5 Run `HK_CACHE=0 hk check --all`, because `just check` skips most steps on a clean tree. Verify that every step runs and passes. Then repeat the check of task 2.3 on the final binary.
  - All steps ran and passed: tools-preflight, ormolu, cabal-build, coverage, hlint, stan and weeder. The final release test binary passes all 2022 tests (1585 Unit, 437 others) with 600 MB and with 12 GB.
- [x] 7.6 Replace the estimates in the summary table of the design with the measured coverage, the final floors and the exceptions left. Add any fault found on the way. Verify the numbers against `coverage/summary.json`.
  - Two faults were added: number 13, fixed here, and number 14 in `Update.Runtime.Ceilings`, not fixed.
- [x] 7.7 Run `openspec validate test-weak-modules` and check that the design and the deltas still describe the code. Verify that `git status --short` shows no leftover from the temporary edits, and that `fixtures/` is gone from this change.

## Workflow follow-up

- At archive, sync the deltas into the living specs. No Purpose has to change.
- A real rebuild of `codex-as-mcp` would test the new hash check against PyPI and the container. It needs the network and Docker, so ask the user first.
- Take the summary table, the known gaps and the list for property tests back to the planning session.
