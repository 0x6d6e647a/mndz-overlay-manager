# Design: vendor Storytold craft git crates

## Context

See proposal.md for the motivation. Today, a full-path Cargo unit for a craft app works like this:

1. It clones the tag inside the materialize container and runs `pycargoebuild --use-crate-tarball`, which writes `GIT_CRATES`.
2. `stripWindowsOnlyGitCrates` filters that block, and `gitCratesConflict` checks it.
3. `packCratesTarballWith` stages and packs only registry crates under `cargo_home/gentoo/`.
4. At emerge time, `${CARGO_CRATE_URIS}` fetches one GitHub archive per git revision. cargo.eclass writes `[patch.'<url>']` path entries, and `mndz-cargo_rewrite_patch_git_pins` (a ~500-line Python script in `mndz-cargo.eclass`) rewrites the root `Cargo.toml`.

Constraints that shape the approach:

- Cargo needs a workspace root to resolve inherited fields (`version.workspace = true`). A raw copy of a crate from an archive fails with "failed to find a workspace root". `cargo vendor` fills in those fields and rewrites in-repo path dependencies to sibling directories. It refuses one name and version from two sources, so it has to run once per revision.
- A directory source replacing a git source must contain every package Cargo asks for: all lock git packages, including target-only ones, and every `[[patch.unused]]` target.
- The materialize image already carries Portage Rust (cargo) and git, and has network access. The materialize container runs under the operator's uid with `HOME=/home/builder`.
- Evidence comes from the 2026-11-29 spikes and the real-package measurement in the wiki handoff `handoffs/cargo-git-vendor-source-replacement-handoff.typ`. The decisions are recorded there as Q1–Q10, and Q11–Q13 come from the follow-up drill.

## Goals / Non-Goals

**Goals:**

- One vendor path for all 13 craft apps, used on every full-path unit, so the rare multi-revision case is exercised by every build.
- Detect an incomplete vendored set inside the materialize container, not in the smoke gate.
- Keep the tarball deterministic for the same inputs and Cargo version, so a rerun of the same PV packs the same bytes.

**Non-Goals:**

- Moving codex or cargo-llvm-cov off `GIT_CRATES`.
- Writing our own manifest normalization. Cargo does that.
- Sharing a Cargo git cache across units or runs.

## Decisions

### D1. One throwaway project per locked git source (Q2)

For each distinct `(url, kind, ref, commit)` in the lock, generate a throwaway project under the unit work area:

- its `Cargo.toml` depends on each lock package at that source as `dN = { package, version = "=<v>", default-features = false, git, <kind> = <ref> }`, plus an empty `[workspace]` table;
- the root manifest's `[patch.*]` tables are copied in, with relative `path` values made absolute against the lock root;
- a copy of the real `Cargo.lock` sits next to it.

Run `cargo vendor --respect-source-config` with a Cargo home whose config replaces crates-io with the staged `cargo_home/gentoo` directory. Then keep only the output directories whose package `(name, version)` belongs to that source, and copy them, with the directory names vendor chose, into `cargo_home/git/<repo>-<commit8>/`. Each run's vendor output is deleted right after this pruning.

- `default-features = false` keeps the throwaway's graph a subset of the real lock. With default features, the cadcraft spike failed on `krilla`'s optional `rustybuzz`.
- The copied lock pins every registry version, so vendoring needs no crates.io access for locked packages.
- Alternatives considered:
  - One `cargo vendor` of the real project, split per revision afterwards. That is two code paths, and the multi-revision path would be the rarely used one.
  - Normalizing manifests ourselves. That reimplements Cargo behavior that changes between Cargo versions.

### D2. Shallow git input (Q3)

Vendor commands run with `RUSTC_BOOTSTRAP=1`, `-Zgit=shallow-deps`, and `net.git-fetch-with-cli = true`. These are set on those commands only, never on the session or any build.

- In the spike, output was byte-identical to a full fetch, and the 5 to 10 revisions per app took 7 to 35 s.
- A plain shallow mirror with `insteadOf` fails: git refuses to copy shallow roots into Cargo's non-shallow database.
- The stable fallback is a full-history fetch: drop the flag and `RUSTC_BOOTSTRAP`. Section R2 says when.

### D3. Unused patch targets get their own online run (Q11)

Read `[[patch.unused]]` from the lock and group its git entries by source.

- The first attempt adds them to that source's throwaway.
- If that resolve fails, rerun the throwaway with only the locked packages. Then run a second throwaway with only the unused targets, using no copied lock and a Cargo home without source replacement, so its registry dependencies resolve online.
- Only the unused targets' git packages are kept from the online run.

The root `Cargo.toml` and `Cargo.lock` stay untouched. Editing out unused patches would make the lock's `[[patch.unused]]` stale, and `--frozen` builds would then fail.

### D4. Fragment and eclass (Q4, Q5)

Pack writes `cargo_home/git/sources.toml`. For each locked source it holds one pair:

- `[source.mndz-git-<i>]`, carrying `git`, the reference kind and reference text from the lock, and `replace-with`;
- `[source.mndz-git-<i>-dir]`, with `directory = "@ECARGO_HOME@/git/<repo>-<commit8>"`.

`<i>` follows the sorted order of the sources, so the bytes are deterministic. The overlay's `mndz-cargo.eclass` gains `mndz-cargo_git_sources`:

1. It dies if `${ECARGO_HOME}/git/sources.toml` is missing.
2. It checks that every named directory exists.
3. It appends the file to `${ECARGO_HOME}/config.toml` with the placeholder replaced.

The eclass still exports no phase. Absolute paths are fine here: a replaced source keeps its original git `SourceId`, so `-C metadata` does not depend on the directory. The spike measured identical metadata in two build directories.

### D5. Offline resolve check after pack (Q13)

After the tarball is written, run `cargo metadata --format-version 1 --offline --locked` in the clone's lock root, inside the materialize container. Its Cargo home holds a config built from crates-io replaced by the staged directory, plus the fragment with `@ECARGO_HOME@` pointing at the stage tree. A failure is a unit hard-fail that carries Cargo's stderr.

Task 3.3 confirmed that `cargo metadata` performs the patch-location check. On a designcraft 0.21.1 stage with `egui_demo_lib` removed, it failed with "patch location ... does not contain packages matching `egui_demo_lib`", so the `cargo tree` fallback is not used.

### D6. Ebuild rewrite and hook (Q5, Q7)

For packages in `storytoldPatchPinPackageNames`, which is renamed to fit its new role:

- the Cargo rewrite removes the `GIT_CRATES` block and the `SRC_URI+=" ${CARGO_CRATE_URIS}"` line;
- `ensureGitCrateSrcUri` skips these packages, so the fetch line is never added back;
- the hook logic replaces any `mndz-cargo_rewrite_patch_git_pins` call with `mndz-cargo_git_sources`, or inserts the new call after `default`. The inherit insertion and the missing-`default` hard-fail stay as they are.
- the hook runs before the `SRC_URI` rewrite strips `GIT_CRATES`, because that declaration is how the rewrite knows the lock has git packages. A craft ebuild that declares no `GIT_CRATES` and calls neither hook is left without the hook: its lock has no git package, so its tarball has no `sources.toml`, and `mndz-cargo_git_sources` would die.
- the craft app set (`storytoldCraftAppNames`) lives in `Update.Hardcoded` beside the policies it is derived from, so `Update.DiskSpace` can classify craft units without an import cycle through `Update.EbuildEdit`.

pycargoebuild's license block is kept, because it already covers the git crates.

### D7. Guards (Q8)

- `Spine.hs` skips `gitLockConflict` for Storytold craft apps, as it already does for codex.
- `Crates.hs` skips `gitCratesConflict` for them.
- The `winprint` exception in `Lock.hs` and its tests are deleted.
- The README paragraph and its `--exclude` advice are rewritten so they apply only to the remaining `GIT_CRATES` packages.

### D8. Reuse layout check (Q6, clarified)

After a craft app's crates tarball is downloaded and verified on the reuse path, the host lists its members with `tar -tJf`, as V8Deps already runs host `tar`.

- If the PV's lock records git packages and `cargo_home/git/sources.toml` is absent, the package hard-fails before mutation, with guidance to remove the release.

Q6 said such a release "takes the full path", but the living reuse rule already forbids a full path from replacing an existing release tag. The consistent reading of Q6 is a hard-fail with removal guidance. With the tag absent, the full path runs as before. In practice this only happens for a PV whose release was published before this change and never committed.

### D9. Failure reporting

Vendor failures follow the pattern of `pycargoebuild.log` and `crate-staging.log`:

- the message starts with `cargo git vendor failed:` and names the URL and reference, or the duplicate package and both sources;
- `git-vendor.log` in the unit directory holds the full output;
- after a successful vendor step there is no log file.

The duplicate case (Q9) is detected from vendor's "found duplicate version of package" error and reported with both sources.

## Risks / Trade-offs

- **[R1] Transient disk use.** Every throwaway's vendor output copies the registry closure out of the staged crates, several GB per app in the spike. → Delete each run's output right after pruning, so peak extra use is about one copy of the staged crates. Raise the unit's free-space estimate by one staged-crates size, so the disk-admission model stays honest.
- **[R2] The unstable flag goes away.** A future image Cargo could drop or rename `-Zgit=shallow-deps`. → Materialize fails loudly with Cargo's error. The fallback in D2 is a two-line change, kept in design and tasks.
- **[R3] Online resolve for unused targets drifts.** A fresh resolve can pick newer registry versions over time. → Only the git package's own normalized manifest is kept, and that doesn't depend on the resolve. If upstream yanks a dependency and the resolve fails, the unit fails with a clear vendor message.
- **[R4] Normalized manifests depend on the image's Cargo version.** A later image can change the formatting of vendored `Cargo.toml` files. → The bytes only matter within one published release. Consumers need Cargo ≥ `RUST_MIN_VER` (1.95 for the craft apps), and Cargo has accepted normalized manifests since well before that.
- **[R5] Bigger crates tarballs.** Measured growth was 3 to 12 MB. → Total downloads still drop by 23 to 137 MB per app, because the GitHub archives go away.
- **[R6] A craft bump that upgrades registry crates gains little from sccache.** designcraft went from 182 misses to 178. → Accepted: Q12 does not make sccache gains an acceptance criterion.

## Migration Plan

1. Ship the overlay eclass function first. The operator commits it in mndz-overlay. Old ebuilds are unaffected: `mndz-cargo_rewrite_patch_git_pins` stays.
2. Ship the manager change. The next full-path bump of each craft app writes the new ebuild shape and a vendored tarball. pdfcraft, deckcraft, and effectcraft become updatable on their next selection.
3. Once no committed ebuild calls `mndz-cargo_rewrite_patch_git_pins`, a follow-up change removes it, its spec rules, and the "Patch-pin rules apply only to the old hook" requirement.
4. Rollback: revert the manager commit. Ebuilds already written in the new shape keep building, because their tarballs and the eclass function stay published. Later bumps go back to `GIT_CRATES`, which brings back the multi-revision rejection.

## Open Questions

None remain. The R1 free-space estimate was tuned from a real craft unit in task 3.3. For designcraft 0.21.1, the staged registry crates took 654,475,038 bytes, against a 50,580,748-byte crates tarball baseline, about 12.9x. The vendored git directories took 50,325,101 bytes, and the new tarball is 61,108,980 bytes. A Storytold craft app's full-path estimate therefore uses factor 25 (Cargo's 12 plus 13 for one staged-crates copy). Its floor and post-clone estimate are 1 GiB above Cargo's.
