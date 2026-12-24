# Tasks

Apply this change after `fix-prefix-cmake-language-server`, which edits the same smoke files.

## 1. Manager: assets for every CPU

- [x] 1.1 In `src/Update/Bun/Cache.hs`, pass `--os linux --cpu '*'` in `bunInstallCache` (design D5). Test the command in `test/Test/Ecosystems.hs`: the BunCache install has both options, and the InstallTree install has neither. Verify with `just coverage Ecosystems`.

## 2. Manager: smoke checks

- [x] 2.1 In `src/Smoke/Definitions.hs`, replace the ralph-tui floor entry with a definition that has `version`, `skills`, `info` and `tui`, in that order (design D7). Verify that none declares network, `tui` has a 60 s timeout, and `definitionErrors` stays empty.
- [x] 2.2 Cover it in `test/Test/SmokeDefinitions.hs`, in native and prefix contexts. Verify with `just coverage SmokeDefinitions` that:
  - each check fails on its own;
  - `tui` fails without `drawn` and on `Theme loading failed`, and ignores the exit status;
  - the EPREFIX audit passes.
- [x] 2.3 Confirm that README and CONTRIBUTING do not describe these checks, and update them if they do. Then run `openspec validate install-ralph-tui-runtime --strict` and `just check`. Verify that both pass.

## 3. Overlay: ralph-tui-0.12.0-r3

This group runs in the sibling `mndz-overlay` repository. Check its working tree first and leave unrelated changes alone. From 3.6 until 4.1 finishes, run no `update` that includes ralph-tui (design D8).

- [x] 3.1 Rename the ebuild to `-r3` with plain `mv`. Keep its `# Upstream commit:` line. Apply the install phase, launcher and `QA_PREBUILT` of design D1, the `LICENSE`, `IUSE` and `RESTRICT` of D4, and `KEYWORDS="~amd64"`. Verify with `bash -n`, and with `grep` that no `dosym` or `/usr/bin/cli.js` remains.
- [x] 3.2 Describe `ralph-sounds` in `metadata.xml`. Verify with `xmllint --noout` that the file is well formed.
- [x] 3.3 In throwaway containers from the smoke images, with a scratch copy of the overlay, verify:
  - the default install has no `.wav` file, and `USE=ralph-sounds` installs eight;
  - the installed `libopentui.so` is byte-identical to the one in the asset, and the build log has no QA notice for it;
  - the build stops and names the module when `scheduler` is removed, and the package when the UI library is removed;
  - the launcher passes an argument with a space unchanged.
- [x] 3.4 On the operator's TTY, run `just run gencache ralph-tui` with nothing staged in the overlay. Verify that only this package and its cache entry changed, and that the `DIST` lines are unchanged.
- [x] 3.5 After the operator confirms, make sure the overlay has one signed commit, `dev-util/ralph-tui: 0.12.0-r3`, including anything `gencache` committed. Verify with `git log --show-signature -1`. Then run `just run smoke --type all ralph-tui`, and verify that both runs pass all four checks.
- [x] 3.6 When the operator is ready to do group 4 right away, push the overlay after they confirm. Verify that `HEAD` matches `origin/master`.

## 4. Rebuild and publish the asset

- [x] 4.1 On the operator's TTY, run `just run rebuild ralph-tui`, with the manager built from groups 1 and 2 (design D6). Verify that:
  - it logs no moved tag, and the output does not say `[assets reused]`;
  - both gates pass, and `dev-util/ralph-tui: 0.12.0-r4` is signed and pushed with `KEYWORDS="~amd64 ~arm64"` and `ASSETS_REV="-r4"`;
  - only `-r4` remains in the package directory;
  - the release `ralph-tui-0.12.0-r4` exists, and `ralph-tui-0.12.0` still exists with its asset of 33,424,304 bytes.

  If nothing was committed to the overlay, investigate before running it again. **Stop and ask the operator** before deleting an unused `-r4` release (design, Risks).
- [x] 4.2 Download the published asset into a new directory. Verify that its SHA512 matches the Manifest, and that it contains `libopentui.so` for both `core-linux-x64` and `core-linux-arm64`.
- [x] 4.3 Build from the published asset with an arm64 Bun under `qemu-aarch64`, without network. Verify that `--version`, `skills list`, `info` and the `tui` script pass on the installed layout. If one fails, tell the operator before going on.

## 5. Wiki

- [x] 5.1 Mark ralph-tui resolved in `package-failure-latent-overlay-defects-handoff.md` (section 3) and `package-failure-prefix-smoke-handoff.md` (section 4.2), with the run ids from 3.5 and 4.1. Verify that both sections name the runs.
- [x] 5.2 In `done/ralph-tui-bun-cache-republish-handoff.md`, note that `rebuild` replaces the procedure and that its step with an uncommitted Manifest edit no longer works. Give the sequence from design D8 with its warning. Verify that the note is at the top of the file.
- [x] 5.3 Record a follow-up: the `dev-util/opencode` 2.4.5 asset holds only x64 native packages, although the ebuild is keyworded `~arm64`. Check the current version's asset first. Verify that the note names the version and the packages found.

## Workflow follow-up

- At archive, sync the deltas into `bun-deps-assets` and `smoke-checks`, and create `dev-util-ralph-tui-seed`.
