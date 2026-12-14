# Tasks

## 1. Manager: spec delta and gates

- [x] 1.1 Run `openspec validate fix-autolith-image-source-root --strict`. Verify that it passes with no findings, or that the only findings are long-description warnings inherited from the MODIFIED blocks. Keep those blocks whole.
- [x] 1.2 Confirm that no project doc describes the autolith install set, the validator or the clone check, so README, CONTRIBUTING and AGENTS stay unchanged. Run `grep -n -i 'autolith' README.md CONTRIBUTING.md AGENTS.md`. Verify that the matches are only about qlot and the materialize image.
- [x] 1.3 Run `just check`. Verify that it passes; no Haskell changed.

## 2. Overlay: live-root record wrapper (design D1)

Complete groups 2 to 5 in the sibling `mndz-overlay` repository, under `dev-util/autolith/`.

- [x] 2.1 `git mv autolith-0.71.1-r2.ebuild autolith-0.71.1-r3.ebuild` and `git mv autolith-0.72.2-r1.ebuild autolith-0.72.2-r2.ebuild`. Verify that `git status` shows two renames and no other change.
- [x] 2.2 In both ebuilds, add the exported `install-live-source-root-record` to the `GENTOO_FHS_LISP` heredoc, as described in D1:
  - Translation applies only when both environment variables are set and the truenames of the given root and the dump root match.
  - It replaces `:source-root` only when the key is present.
  - The compatibility wrapper swaps the dump root back in before calling the original.
  - It signals an error when either `SBCL-GENERATIONS` symbol is missing.

  Verify offline with `sbcl --script` from a scratch directory:
  - Load the extracted heredoc.
  - Define a stub `SBCL-GENERATIONS` package whose two functions behave like the version 2 ones (record the root's namestring; compare with `string=`).
  - Assert that a record built at a scratch "dump" root names the "live" root.
  - Assert that the compatibility wrapper accepts it against the dump root, and that both are identity with the variables unset or with a record that has no `:source-root`.
  - Assert that a missing symbol signals.
- [x] 2.3 In both ebuilds, add the `replace_once` splice in `script/build-active.lisp` after `(asdf:load-system :autolith)`, calling `install-live-source-root-record`. Verify by running the ebuild's whole Python splice block against fresh unpacks of `autolith-0.71.1.tar.gz`, `0.72.2.tar.gz` and `0.76.0.tar.gz` in scratch directories (the tarballs are in the manager or system distfiles). Every `replace_once` must match exactly once in all three.

## 3. Overlay: probe-first validator (design D2)

- [x] 3.1 Rewrite `files/validate-install.lisp` in the D2 step order:
  1. Version-agnostic read of the active manifest: `:record`, `:source-files` naming any missing path, `:source-clean-p`.
  2. Walk the `autolith` system's file components in the staged `autolith.asd`, naming any missing path.
  3. Recovery checks, unchanged.
  4. Onboarding check, unchanged.
  5. Active probe through `sb-ext:*runtime-pathname*`, with `:source-commit` read from its output.

  Keep the `share cores commit` arguments. Verify against this host's installed 0.72.2-r1, a version 1 image, the way `installed-check inputs` runs it: source `/usr/lib64/autolith/autolith-runtime-env` and pass `"$share/" "$lib/cores/" "$(git -C "$share" rev-parse HEAD)"`. It must print the success line and exit `0`.
- [x] 3.2 Prove the new failure paths offline against a scratch copy of the installed share (`cp -a`, then edit the copy):
  - Removing `docs/onboarding-sources.org` fails before the probe and names that path.
  - Removing one active `:source-files` entry fails and names it.
  - Passing a different commit fails provenance.
  - Probing the unmodified copy without the translation variables fails at the probe step. The copy's root differs from the recorded one only when the image records a root, so for version 1 instead check that the probe step runs and passes.
- [x] 3.3 In both ebuilds' `src_install`, run the validator with the D2 caller environment:
  - `AUTOLITH_DUMP_SOURCE_ROOT="${ED}${autolith_share}"`
  - `AUTOLITH_LIVE_SOURCE_ROOT="${EPREFIX}${autolith_share}"`
  - `GIT_CONFIG_*` `safe.directory` entries for the staged share and its `.git`
  - `GIT_OPTIONAL_LOCKS=0`

  Verify with `bash -n` on the extracted phase function and `shellcheck` on the ebuild (excluding the warnings the current ebuild already has). Groups 6 and 7 prove it in a real build.

## 4. Overlay: clone check and docs (design D3, D5)

- [x] 4.1 In `files/installed-check clone`, compare the owner of `$share/.git` with the owner of `${share%/usr/share/autolith}/` (that is `/` when the result is empty), not with `0`. Verify with `bash -n` and `shellcheck`, then run the installed `installed-check` copied to a scratch libexec layout, or the edited file sourced against this host's runtime environment, as an unprivileged user with `clone`. It must exit `0` natively.
- [x] 4.2 In both ebuilds, delete the `find docs … -exec rm -rf` line from `src_compile` (design D3), and add `datalisp` and `lisp-layout` to the COLL-Attribution line of the LICENSE inventory comment. Verify that `grep -n 'find docs' dev-util/autolith/*.ebuild` prints nothing, and that `diff` between the two ebuilds shows only KEYWORDS and the SBCL floor.

## 5. Overlay: metadata and commit

- [x] 5.1 Regenerate the Manifest and md5-cache for `dev-util/autolith`. Verify that the diff touches only `dev-util/autolith` (two renamed ebuilds, two `files/` scripts, Manifest) and its md5-cache entries, and that the Manifest `DIST` lines are unchanged.
- [x] 5.2 Commit after the operator confirms, as two signed commits: `dev-util/autolith: 0.71.1-r3` (with the shared `files/` changes) and `dev-util/autolith: 0.72.2-r2`. Verify with `git log --show-signature -2`.

## 6. Smoke the revisions

- [x] 6.1 Run `just run smoke --type all autolith` in the manager after the operator confirms. Verify that every native and prefix run of `0.71.1-r3` and `0.72.2-r2` passes every check, including `inputs` (the new validator at runtime) and prefix `clone` (handoff 4.10). Record any other new prefix failure in the wiki handoff before going on.

## 7. Smoke a temporary 0.76.0 (design D7)

- [x] 7.1 In the overlay, copy `autolith-0.72.2-r2.ebuild` to `autolith-0.76.0.ebuild`, add the two 0.76.0 `DIST` lines from the held `overlay.patch` to the Manifest, and regenerate its md5-cache entry. Do not commit. Verify that both 0.76.0 distfiles are in the manager distfiles cache with the Manifest sizes, and that `diff` against `0.72.2-r2` shows only the filename.
- [x] 7.2 Run the native `~amd64` smoke of 0.76.0 by hand in the native smoke image, because `smoke` cannot fetch the unpublished deps asset: its package step uses an empty `DISTDIR`, and only `update`'s gate serves staged distfiles. Mirror the smoke's setup, dependency, package and check steps, giving the package step the two local distfiles through `PORTAGE_RO_DISTDIRS`. Prefix is left to the `update` gate (8.3). Verify:
  - The build passes, with the install phase validating.
  - Every autolith check passes as an unprivileged user with the network detached.
  - The `active` check output shows `:SOURCE-ROOT "/usr/share/autolith/"`.
  - `forced-failure` exits `86` with the pristine advice.
- [x] 7.3 Remove the temporary ebuild, its md5-cache entry and the two `DIST` lines. Verify that `git status` in the overlay is clean.

## 8. Publish 0.76.0

- [x] 8.1 Push the overlay after the operator confirms. Verify that the branch matches its upstream.
- [x] 8.2 Run `just run outdated autolith`. Verify that it reports the 0.76.0 gap and lists which versions `update` would remove. Expect `0.72.2 -> removed`, with `0.71.1` kept for the stable lane. (The operator went straight to `update` without a separate `outdated` run. Update run `20261214T084642-0800-1127045.d0de` confirmed the same plan: it generated 0.76.0, pruned `0.72.2-r2`, and kept `0.71.1-r3` on the stable lane.)
- [x] 8.3 Run `just run update autolith` after the operator confirms. Verify:
  - `autolith-0.76.0.ebuild` is generated from `0.72.2-r2`: it contains `install-live-source-root-record` and no docs `find`.
  - Its gate passes on every lane, native and prefix. The prefix `active` output shows `:SOURCE-ROOT "/home/prefix/gentoo/usr/share/autolith/"`.
  - The `autolith-0.76.0` assets release is published.
  - The signed overlay commit and any prune commit are pushed, and the run holds no autolith entry.

## 9. Record the outcome

- [x] 9.1 Update the wiki handoff `package-failure-prefix-smoke-handoff.md`: mark 4.10 and 4.11 resolved with the run ids from 6.1, 7.2 and 8.3, update the autolith row of 8.1, and adjust section 5. Verify that those sections name the runs.

## Workflow follow-up

- Archive with the delta synced into the living `dev-util-autolith-seed` spec (for example `/mndz-openspec-finish fix-autolith-image-source-root`).
- Add a short note to "Work B" in `package-failure-autolith-upstream-followups-handoff.md`. The upstream ask now includes a supported way to record the install root, which would replace the D1 wrapper.
- The held entry `20261212T140333-0800-2546553.3141/dev-util/autolith-0.76.0` is not resumed. Clean it up with the run's other held entries when convenient.
