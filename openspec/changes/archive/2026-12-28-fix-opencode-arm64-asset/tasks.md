# Tasks

The overlay is `../mndz-overlay`. Groups 1 to 3 change only the manager. Group 4 publishes. Never run `pkgcheck` in the overlay itself, because it rewrites cache files there.

## 1. The archive

- [x] 1.1 Check the starting point. Verify that no other change has a finished task that is not archived, that both worktrees are clean apart from `openspec/changes/`, and note opencode's version in the overlay and upstream's newest full release.
- [x] 1.2 Check the compile folder before the install and hand it to the install (design D2). Verify with tests in `test/Test/Materialize.hs` that a missing folder and a missing `script/build.ts` fail with the same messages as before, and that `bun install` has not run in either case.
- [x] 1.3 Install `InstallTree` packages with `--os linux --cpu x64 --cpu arm64 --filter ./ --filter ./<folder>` (design D1, D2). Verify by extending `testBunInstallPlatforms` in `test/Test/Ecosystems.hs`: the options are exact, the folder follows the donor ebuild, and the options of `BunCache` are unchanged.
- [x] 1.4 Add the space class for `InstallTree` packages (design D5). Verify with tests in `test/Test/DiskSpace.hs` for the three scenarios of "Opencode's estimate covers its unpacked packages", and that the check after the clone uses the same class.

## 2. The arm64 build check

- [x] 2.1 Build the arm64 program after the install and check its ELF header (design D3). Verify with tests that:
  - the command, its variables and its output folder are exact;
  - a failing build and an output without an arm64 executable each fail the PV before packing, with the end of the output in the error;
  - the output folder is gone before packing starts;
  - neither ralph-tui nor a reused release runs the check;
  - the progress total is unchanged and the row shows the check's status text.
- [x] 2.2 Let every smoke type state whether it tests arm64 on an amd64 host, and add the test of design D4. Verify that the test fails with its message when one type's answer is changed to yes for a moment, and that a third type without an answer fails `just build-release`. Undo both.

## 3. Documentation and gate

- [x] 3.1 Describe the check in "Gated publishing" of `README.md`: what it builds, that it does not run the program, that it downloads Bun's arm64 program, and what an operator sees when it fails. Verify that `CONTRIBUTING.md` and `AGENTS.md` need no change.
- [x] 3.2 Run `just check` and `openspec validate fix-opencode-arm64-asset --strict`. Verify that both pass with no new coverage exception, disabled warning, or stan or weeder change.

## 4. Publish

- [x] 4.1 After the operator approves publishing, ask them to run `just run rebuild dev-util/opencode` on their TTY. If 1.1 or a later look finds a newer full release upstream, use `just run update dev-util/opencode` instead. Verify that:
  - the arm64 build check ran, and the native and prefix gates passed;
  - the overlay has one signed and pushed commit with the new revision and `KEYWORDS="~amd64 ~arm64"`;
  - the new release exists, and the release `opencode-2.6.7-r1` still exists with its asset of 577,193,088 bytes.
- [x] 4.2 Download the published asset into a new, empty folder. Verify that its size and SHA512 match the Manifest, that it contains `@opencode/pty`, `@parcel/watcher`, `@number0/iroh` and `@opentui/core` for both architectures, and that it is smaller than 450 MB.
- [x] 4.3 In an emulated arm64 container without network, build from the published source and asset with the ebuild's compile command and the pinned Bun. The build takes 6 to 10 minutes. Verify that `--version` reports the PV, that the three shell completions are written, that the search of the smoke check finds its file with `rg` installed, and that the start screen is drawn in a pseudo-terminal. If one fails, tell the operator before going on.
- [x] 4.4 Remove the containers, volumes and images that 4.3 created. Verify with `docker ps -a`, `docker volume ls` and `docker images`.

## 5. Wiki

- [x] 5.1 Mark `handoffs/opencode-asset-arm64-natives-handoff.md` in the wiki as resolved, with the version published in 4.1 and the run id. Verify that the status line names both. Leave `MNDZ.md` alone.

## Workflow follow-up

- Sync the deltas into the living specs and archive this change (`/mndz-openspec-finish`).
- Next: `set-ebuild-architectures`.
- When arm64 smoke tests are added: remove the check, its test, the function in `Smoke.Type`, and the requirements "Opencode's arm64 program is built before packing" and "The arm64 build check ends with arm64 smoke tests". `just check` fails until that is done.
