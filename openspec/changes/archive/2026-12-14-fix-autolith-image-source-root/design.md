# Design

## Context

See proposal.md (Why) for the failure. The facts below were read from the held distfiles (`autolith-0.76.0.tar.gz`, `autolith-0.76.0-deps.tar.xz`) and from the overlay at `603474c`.

**Upstream change.** Autolith 0.76.0's qlfile moves `sbcl-generations` from `a6d1a97` to `c69264f`. That library writes the active image manifest and the image record. It changes four things:

- `*image-record-version*` goes from 1 to 2. That number drives both the `:SBCL-GENERATIONS-IMAGE-MANIFEST` header and the inner `:SBCL-GENERATIONS-IMAGE` record.
- `image-build-record` adds `:source-root`: `(uiop:native-namestring root)`, where `root` is the truename of the tree the image was built from.
- `image-build-record-compatible-p` also requires that field to equal the truename of the root it is given.
- `image--toplevel`, the probe handler saved in the core, calls `image-build-record-compatible-p` with the root the launcher passes.

Both functions are exported. The record is kept inside the core (`*image-build-record*`), not only in the manifest.

**Unchanged upstream:**

- The recovery manifest (`:RECOVERY-IMAGE` version 2, same 14 blob keys).
- The recovery `--probe`.
- The registry and search-worker internals that `smoke-registry.lisp` uses.
- The `installed-check` entry points.
- Every `src_prepare` splice target.

**Ebuild today (`0.72.2-r1`; the generated 0.76.0 is byte-identical).**

- `src_compile` builds both cores in `${S}` (via `${S}/script/build-*.lisp`) into `${T}/cores/`. It exports `AUTOLITH_DUMP_SOURCE_ROOT="${S}"` and `AUTOLITH_LIVE_SOURCE_ROOT="${EPREFIX}/usr/share/autolith"`. Today these drive only the compile-time debug namestrings in the ebuild's own `script/gentoo-fhs.lisp`.
- `src_install` exports the tracked payload into `${ED}/usr/share/autolith` and installs the cores. It then runs `files/validate-install.lisp share cores commit`, which pins active manifest version 1.
- The docs keep-list deletes every `docs/` entry except three files, before the provenance commit.

**Updater (manager).**

- Apply copies the body of the highest non-live ebuild (`selectHighestNonLive`). It rewrites only KEYWORDS, the SBCL floor atom and the deps `SRC_URI` PV.
- It never copies `files/`; every retained ebuild shares `FILESDIR`.
- `pruneExtras` removes only `.ebuild` files and md5-cache entries, then regenerates the Manifest.
- Lanes: stable SBCL is 2.6.9, so 0.71.1 is the stable-lane version. 0.76.0 needs `>=2.6.10` and is tilde only.

## Goals / Non-Goals

**Goals:**

- The installed 0.76.0 active core passes its own probe at `${EPREFIX}/usr/share/autolith`, both native and in prefix.
- Validation does not pin a manifest format version. It still rejects a staged image that its own runtime would reject, or that misses a declared file.
- The 0.71.1 and 0.72.2 versions keep building and validating unchanged: their version 1 images have no `:source-root`.
- The fix reaches 0.76.0 and later bumps through the template, with no manager code change.

**Non-Goals:**

- Removing the prebuilt-core design, or moving image builds to first run or `pkg_postinst`.
- Patching `sbcl-generations` source text inside `.qlot`.
- Changing the recovery validation, the stale manifest `:core` paths, or the upstream repository name.

## Decisions

### D1. Record the live root by wrapping the two exported functions (ledger Q1 A)

`script/gentoo-fhs.lisp` (the ebuild's heredoc) gains an exported `install-live-source-root-record`. It wraps `sbcl-generations:image-build-record` and `sbcl-generations:image-build-record-compatible-p` through their global function definitions. The translation applies only when both `AUTOLITH_DUMP_SOURCE_ROOT` and `AUTOLITH_LIVE_SOURCE_ROOT` are set and the truename of the given root equals the truename of the dump root:

- **`image-build-record`:** call the original. If translation applies and the result has a `:source-root` key, replace its value with `(uiop:native-namestring (uiop:ensure-directory-pathname live))`.
- **`image-build-record-compatible-p`:** if translation applies and the record's `:source-root` equals the live namestring, call the original with a copy of the record whose `:source-root` is the dump root's namestring. Then the original compares paths, file hashes and runtime identity against the tree it was given. Otherwise, call the original unchanged.

The wrapper reads the environment on each call, so behavior depends on context:

- **Saved cores at run time:** the variables are unset, so the wrapper does nothing.
- **Version 1 records:** these have no `:source-root` key, so the wrapper does nothing.
- **Build-time probe:** the saved temporary core is probed in a child process that inherits the build environment, so it translates `${S}` correctly.
- **Install-time validation:** the dump root is set to the staged share (D2).

If either symbol is missing from the `SBCL-GENERATIONS` package, `install-live-source-root-record` signals an error, so a future rename fails `src_compile` loudly.

**Install point.** A new `replace_once` splice in `script/build-active.lisp` calls `(uiop:symbol-call '#:autolith-gentoo-fhs '#:install-live-source-root-record)` right after `(asdf:load-system :autolith)`. That is before `active-image-install` records, forks, saves and probes. The recovery build is unchanged: its manifest has no source root.

**Alternatives:**

- Edit the dependency's `image.lisp` in `.qlot` by text: rejected, because it breaks whenever that function body moves.
- Build the core in `pkg_postinst`: rejected, because of minutes of compile at merge, files Portage doesn't own, and no support for `ROOT` other than `/`.
- Per-user first-run images: rejected as a redesign of the package.
- A mount namespace that shows `${S}` at the final path: rejected, because it needs user namespaces (off on the CentOS 7 RAP host) and clashes with Portage's sandbox.

### D2. Validate with the image's own probe, not a pinned version (ledger Q2 C, Q8 B)

`files/validate-install.lisp` keeps its arguments (`share cores commit`) so `installed-check inputs` keeps working. It runs these steps in order:

1. **Active manifest, version-agnostic.** Read exactly one form with `*read-eval*` nil. Take its `:record`. Every `:source-files` path must be a safe relative path to a readable regular file under share; a failure names the path. `:source-clean-p` must be `t`. Neither the tag nor the version is checked.
2. **Declared files.** `asdf:load-asd` the staged `autolith.asd`. It has no `defsystem-depends-on`, so nothing else loads. Walk the `autolith` system's components. Every file component, static files included, must be a readable regular file under share; a failure names the path. Only the `autolith` system is checked, not tests or release-server.
3. **Recovery manifest.** Unchanged: `:recovery-image` version 2, the blob keys and their files, and provenance.
4. **Onboarding resource.** Unchanged. Step 2 now also covers it, because it is a static file.
5. **Probe.** Run `sb-ext:*runtime-pathname*` with `--noinform --core <cores>/active/autolith-active.core --end-runtime-options <share> --autolith-internal-active-image-probe`. The command inherits the caller's environment. It must exit with 0. Its stdout is read as one form with `*read-eval*` nil, and its `:source-commit` must equal the packaged commit.

The probe argument is the interface upstream's own launchers use (`bin/autolith`, the Nix materializer, `bin/autolith-release`).

**Callers:**

- **`src_install`** runs the script with these variables set, so the D1 translation maps the staged tree to the live root:
  - `AUTOLITH_DUMP_SOURCE_ROOT="${ED}/usr/share/autolith"`
  - `AUTOLITH_LIVE_SOURCE_ROOT="${EPREFIX}/usr/share/autolith"`
  - wrapper-style `GIT_CONFIG_*` `safe.directory` entries for the staged share and its `.git`, because the git provenance runs `git hash-object` there
  - `GIT_OPTIONAL_LOCKS=0`

  Portage keeps the exported natives and `SBCL_HOME` from `src_compile`.
- **`installed-check inputs`** (run by smoke) uses live paths and the installed runtime environment with no translation. It is therefore a strict runtime check.

**Alternatives:**

- Accept version 2 only: breaks 0.71.1 and 0.72.2, which share `files/`.
- Accept {1, 2} and check `:source-root`: breaks the same way at the next format bump.
- Probe only: loses the diagnostic that names the missing path, which the spec requires.

### D3. Install `docs/` whole (ledger Q3 D)

Delete the `find docs … -exec rm -rf` line in `src_compile`. `docs` is already in the payload `git add` list, so the full tree is tracked before the provenance commit. Nothing else changes.

That keep-list came from the 2026-08 install-hygiene change, whose target was the 141 MB of ColorLisp C and the CI and test trees; the docs trim was incidental. It caused the 0.67.57/0.70.0 failures and this one. `docs/` is about 1.5 MB of a roughly 300 MB install, and upstream's Nix package (`src = inputs.self`) ships all of it.

### D4. Two revisions with identical bodies (ledger Q4 A)

Rename `autolith-0.71.1-r2.ebuild` to `-r3` and `autolith-0.72.2-r1.ebuild` to `-r2`. Apply D1, D2's caller environment and D3 to both. Also add `datalisp` and `lisp-layout` to the COLL-Attribution line of the LICENSE inventory comment (0.76.0 ships both; the token is already listed).

The two bodies keep differing only in KEYWORDS and the SBCL floor, as now. `0.72.2-r2` becomes the template. `update autolith` then writes `autolith-0.76.0.ebuild` from it, publishes the deps asset, and probably prunes `0.72.2-r2`, since no lane picks it. Adding 0.76.0 by hand would leave its deps asset unpublished.

### D5. Clone check compares with the prefix root's owner (ledger Q5 A)

In `files/installed-check clone`, replace `test "$(stat -c %u "$share/.git")" -eq 0` with a comparison against the owner of `${share%/usr/share/autolith}/`, which is `/` for a native install. The runtime environment file already expands `EPREFIX` into `share`, so the check needs no new variable.

### D6. Spec-only manager change (ledger Q6 B)

Only `dev-util-autolith-seed` changes (see `specs/`). The `smoke-checks` autolith scenario ("required runtime data and manifest inputs", "non-root trailing-slash clone") and the `update-apply` template-carry scenario already describe the result. No Haskell, test, README or CONTRIBUTING change. `just check` still gates the change.

### D7. Verification order (ledger Q7 A)

Smoke the revisions, then a temporary uncommitted `autolith-0.76.0.ebuild` (a copy of `0.72.2-r2` plus the two `DIST` lines from the held `overlay.patch`). The `smoke` command cannot test it: its package step fetches from `SRC_URI` into an empty `DISTDIR`, only `update`'s gate serves staged distfiles, and the 0.76.0 deps asset is unpublished. So the native `~amd64` run is reproduced by hand in the native smoke image, with the two distfiles from the manager distfiles cache given through `PORTAGE_RO_DISTDIRS`. The prefix lane of 0.76.0 is first exercised by the `update` gate. Then delete the temporary files, push, preview with `outdated autolith`, and run `update autolith`. See tasks.md.

## Risks / Trade-offs

- [Risk] An `sbcl-generations` bump renames or stops exporting the two functions. → The installer signals in `src_compile` and the smoke build fails with that error. Fix the template.
- [Risk] SBCL inlines or otherwise bypasses the global definition for an internal call, so the wrapper misses it. → The install-time probe (D2 step 5) fails with "does not match the source", and the smoke `active` check backs it up.
- [Risk] On a target where a component of `${EPREFIX}/usr/share/autolith` is a symlink, truename differs from the recorded path and the runtime probe fails. → The install-time check cannot see this. The existing `pkg_postinst` probe warns and points at re-emerge. No known lane has such a path.
- [Risk] The install-time probe depends on build-phase variables (natives, `SBCL_HOME`) surviving into `src_install`. → Portage preserves exported variables between phases. A failure would show up as a probe failure in the smoke build, not after install.
- [Risk] The `autolith.asd` walk is the first time `validate-install` loads ASDF system definitions. → It runs `load-asd` only, and `installed-check runtime-data` has done the same at runtime since 0.71.
- [Risk] The image's new fields or 0.76.0's new features (annealing) are not exercised by smoke. → D3 installs the files they read. A feature-level check stays out of scope.
- [Trade-off] Full `docs/` adds about 1.5 MB, including PNG screenshots, to the share. It is accepted for zero list maintenance.
- [Trade-off] The ebuild now wraps two functions of a dependency. That is a public-API coupling, and the upstream "Work B" ask (a supported way to record the install root) would remove it.

## Migration Plan

1. Overlay: two signed commits. `dev-util/autolith: 0.71.1-r3` covers that ebuild, `files/validate-install.lisp`, `files/installed-check` and its md5-cache entry. `dev-util/autolith: 0.72.2-r2` covers that ebuild and its md5-cache entry. The Manifest is unchanged (thin manifests, same `DIST` lines).
2. Smoke the revisions, then a temporary 0.76.0, on all lanes and both types. Delete the temporary files.
3. Push, run `update autolith`, and check the result.
4. Archive this change, which syncs `dev-util-autolith-seed`.

Rollback: revert the overlay commit. The previous revisions come back, and 0.76.0 stays held as before. Once `update` has published 0.76.0, a failure found later is fixed with a new `-rN` from the template, not by a revert.
