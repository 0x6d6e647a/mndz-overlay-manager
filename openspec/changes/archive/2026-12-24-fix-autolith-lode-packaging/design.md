# Design

## Context

See proposal.md for the motivation. Constraints that shape the approach:

- The ebuild fabricates a Git commit in `${S}` before building the cores. Upstream's image builder asks Git whether the image inputs are clean and stores the answer in the manifest. From 0.79.0 the inputs include every `.lisp` and `.asd` file under `lodes/*/`, test files included.
- `src_install` exports the same commit to the share, then `files/validate-install.lisp` rejects a manifest that records dirty source. Its message names no file.
- The active core preloads the lodes. At image entry, the ebuild's `relocate-to-live-source-root` moves the ASDF source paths from `${S}` to the share.
- `update` copies the newest local ebuild as the template for a new version, and `files/` is shared by every retained version. `0.71.1-r3` stays for the plain lane.
- Plain `smoke` cannot fetch the dependency archive of an unpublished version. Only `update`'s gate serves staged distfiles.

### Evidence

Scratch builds ran the held 0.79.0 ebuild's own phases as an unprivileged user, with a prefix-style layout, host SBCL 2.6.11 and the native libraries of the installed 0.78.0.

| Test | Result |
|------|--------|
| Held ebuild unchanged | Fails with `Active manifest records dirty source`, as in the gate |
| Same ebuild with `lodes` in the payload | Installs; `--version` and all nine `installed-check` modes behave as expected |
| Lodes activated from the build tree | All four activate |
| Same core, only the path differs | None activates (`overwriting old FUN-INFO`) |
| Same core, only the timestamps differ | None activates (same error) |
| Installed share, build directory hidden | None of the four, nor a user-written lode, activates (`The lode manifest … failed`) |
| Same, with loaded systems marked immutable | All five activate |
| Payload selected by removal instead of a list | Same Git tree as the list for 0.71.1 and 0.78.0; same tree as list plus `lodes` for 0.79.0 |

The marking was tried from `init.lisp`, not yet from the relocation code. No fixed ebuild has been through a real gate, native or prefix.

## Goals / Non-Goals

**Goals:**

- Publish 0.79.0 or newer through the normal gate.
- Stop new upstream directories from breaking the package.
- Make a broken lode visible in smoke.

**Non-Goals:**

- Matching the share's timestamps or paths to the build tree. Either difference alone breaks activation, and an installed copy cannot avoid both.
- Changing `files/validate-install.lisp` or `files/relocate-images.py`. Both accept 0.79.0 as they are.

## Decisions

### D1. Select the payload by removal

Replace the `payload` array with one `git add --force --all` over the tree, excluding `.qlot`, after the existing removals. Add `Formula`, `justfile` and `release` to the removals.

- `--force` stays, because upstream's `.gitignore` matches paths that a release could ship. It also overrides `.git/info/exclude`, so `.qlot` needs an explicit pathspec exclusion.
- Adding `lodes` to the list was rejected because the next directory would break it again.
- Stopping on unknown paths was rejected because it would also hold harmless additions, such as `justfile` in 0.74.1.
- Lode test files ship. Deleting them before the commit would add a second list that can go stale, to save about 224 KB.

### D2. Mark loaded systems immutable at relocation

At the end of `relocate-to-live-source-root` in the `GENTOO_FHS_LISP` heredoc, call `asdf:register-immutable-system` for every name in `asdf:already-loaded-systems`. ASDF then uses the loaded definition instead of comparing timestamps and reloading.

- It must run after the source paths are translated, because Autolith checks that a declared lode's registered manifest is the one at the declared location.
- It runs only when an image is relocated. Builds, `--from-source` and pristine recovery load from source and are unaffected.
- The recovery core uses the same function. It starts pristine source in a child process, so the marking does not reach that load.
- It is unconditional. User-written lodes need it whichever packaged lodes are present.

### D3. Name the files behind a dirty tree

At the end of `src_compile`, after the active core exists, run `git status --porcelain --untracked-files=all` in `${S}` and `die` with its output if it is not empty.

D1 already prevents the failure in this run. This check covers a builder that changes the tree, and replaces a message that names nothing. In the scratch build, the only stray files after both cores were the ones D1 now removes. `.qlot` stays out through the existing exclude entry.

### D4. Put the lode check in both repositories

`installed-check lodes` holds the work, and the manager adds one entry beside the others:

```haskell
installedCheck 60 "lodes" [exitsWith 0, outputContains "Lodes OK"],
```

The script:

1. Below 0.79.0, prints `Lodes OK` with a note that none are packaged, and exits. It compares versions the way `forced-failure` does. A directory test alone would let a release that loses its lodes pass.
2. Collects system names from `$share/lodes/*/*.asd`, and fails if there are none.
3. Writes a one-file lode that depends on `autolith`, and an `init.lisp` that declares and activates each lode and prints one status line per lode.
4. Runs `autolith models`, which loads `init.lisp` without a terminal or network.
5. Requires an active status line for every lode. `autolith models` exits `0` even when activation fails, so its exit status proves nothing.

A separate check was preferred over extending `active`, which probes the core without loading user configuration and has a 30 s limit. Five activations took about 2 s in the scratch install.

### D5. Print the upgrade message only when it applies

In `pkg_postinst`, print the message when the installed share has `lodes/` and any of `REPLACING_VERSIONS` is below 0.79.0. The directory test keeps the donor `0.78.0-r1`, which has the same body, from printing it.

Use `elog` for the declaration, with `${EPREFIX}` in the path, and `optfeature` for `app-emacs/sly` and `app-emacs/agent-shell`. `ast-grep` is named as text because neither the Gentoo tree nor the overlay packages it.

USE flags were rejected. The lodes and their libraries take about 1.5 MB, add no build dependency and stay inactive until declared, while each flag would add combinations to test.

### D6. Deliver through a donor revision

Rename `autolith-0.78.0.ebuild` to `0.78.0-r1`. D2 changes installed files, so an in-place edit would be wrong. `update autolith` copies the revision, and prunes it once the new version is committed.

### D7. Rehearse 0.79.0 before committing the donor

Run a native 0.79.0 build by hand in the native smoke image, from an uncommitted copy of the donor. The package step gets the two local distfiles through `PORTAGE_RO_DISTDIRS`. The donor's own smoke cannot exercise D2 or `installed-check lodes`, because 0.78.0 ships no top-level `lodes/`. Without a rehearsal, a mistake would surface only in the `update` gate, after the donor was pushed. The prefix lane is left to that gate.

### D8. Let the post-install probe run

Test `[[ -z ${ROOT} ]]` in `pkg_postinst`. From EAPI 7 on, `ROOT` has no trailing slash, so the old `[[ ${ROOT} == / ]]` always returned before the probe.

- The upgrade message of D5 stays above the guard, because it also applies to an install into another root.
- A failed probe still only warns. The package is already merged, and the installed files are what the user has to repair.
- `src_compile` exports paths under `${T}`, and Portage carries them into later phases, also from a binary package. The wrapper's environment keeps any value that is set, so the probe unsets the interpreter and core paths it uses. Both install paths need a test, because this code has never run.

## Risks / Trade-offs

- [An unneeded upstream file ships unnoticed] → It costs little, and the version bump's commit and the installed share show it. The removal list can grow.
- [An immutable system cannot be force-reloaded in the packaged image] → The share is read-only, so there is nothing newer to load. `--from-source` still works.
- [`register-immutable-system` behaves differently when called during image entry than from `init.lisp`] → D7 proves the real call site before the donor is committed.
- [Upstream changes the lode API used by the check] → The `lodes` check fails by name and the update is held, which is the purpose of the check.
- [The manager gains the check before the overlay script supports it] → `installed-check` exits `64` for unknown modes and every autolith smoke fails. The overlay commit goes first.
- [A newer release than 0.79.0 appears first] → `update` selects it, and the same gate applies. Tasks name the version that `update` selects.

## Migration Plan

1. Edit both repositories, then smoke the retained versions and rehearse 0.79.0.
2. Commit and push the overlay donor. Commit the manager change when it is archived.
3. Run `update autolith`.

Rollback before step 3 is a revert of the donor commit. If the gate fails in step 3, `update` holds the new version and publishes nothing, so `0.78.0-r1` stays current.
