# Design

## Context

See [the proposal](proposal.md) for the failure and its three-part cause. The overlay checkout is the separate repository named by the manager's `overlay-path` setting. Its only mise ebuild is `mise-2026.11.14.ebuild` (`RUST_MIN_VER="1.95.0"`, built with `--no-default-features --features native-tls`). It has no `src_prepare`.

A local build matrix on 2026-12-14 settled the cause. Each build ran the ebuild's `cargo build --release` against vendored crates, with plain `rustc` and no compile-cache wrapper:

| mise | rustc | Features | Result |
|---|---|---|---|
| 2026.12.7 | 1.99.1 | `native-tls` | fails, same error and depth (130) as the gate |
| 2026.12.7 | 1.99.1 | `native-tls`, with `#![recursion_limit = "256"]` | builds; `mise --version` runs |
| 2026.12.7 | 1.99.1 | `native-tls,self_update` | builds |
| 2026.12.7 | 1.99.1 | default | builds |
| 2026.12.7 | 1.100.0 | `native-tls`, at limit 128 and at limit 112 | builds |
| 2026.11.14 | 1.99.1 | `native-tls` | builds |

The compile cache is not involved. Whether the query overflows depends on which inner future layouts rustc has already computed, and the feature set changes that. So the margin is a property of this build configuration, not of mise in general.

The updater builds each new mise PV from the highest non-live local ebuild. `pycargoebuild --inplace` rewrites only `CRATES` and `LICENSE`, and the manager rewrites `SRC_URI`, `KEYWORDS`, and `RUST_MIN_VER`. A `src_prepare` in the template therefore reaches every later PV. A hand-set `RUST_MIN_VER` does not, because a new PV's floor comes from upstream's tag and crate harvest.

## Goals / Non-Goals

**Goals:**
- Let the ebuild's feature set build on every stable rustc that the generated `RUST_MIN_VER` admits, starting with the plain lane's 1.99.1.
- Carry the repair into every later mise bump with no manager change and no per-bump handwork.

**Non-Goals:**
- Reducing mise's async nesting, or patching any other crate in the workspace or the crates tarball.
- Measuring the exact depth each configuration needs.

## Decisions

1. **Raise the crate's recursion limit in `src_prepare` with a guarded `sed`.** The revision adds:

   ```bash
   src_prepare() {
   	default

   	# rustc 1.94 through 1.99 nest ManuallyDrop one field deeper, so laying
   	# out mise's nested async futures passes the default limit of 128 when
   	# self_update is off (rust-lang/rust#152942; fixed in 1.100).
   	if ! grep -q 'recursion_limit' src/main.rs; then
   		sed -i '1i #![recursion_limit = "256"]' src/main.rs || die
   	fi
   }
   ```

   The attribute changes a compile-time limit only, not the binary. Alternatives:
   - A patch file in `files/` is conventional, but it breaks or duplicates the attribute when upstream's first lines change.
   - A manager-side floor override to 1.100 needs Haskell work and holds stable users back.
   - Enabling `self_update` avoids the overflow only by luck of evaluation order, and ships a self-updater in a Portage-managed binary.

   Stable rustc has no flag for the limit. `-Zcrate-attr` is nightly-only.

2. **Ship it as `mise-2026.11.14-r1`, then run the update right away.** `overlay-test-use` requires an `-rN` for any non-version edit. The revision becomes the template for the next PV. An in-place edit would spare users a rebuild, but it breaks that rule.

3. **Use 256, and skip the edit when `src/main.rs` already sets any `recursion_limit`.** 256 is rustc's own suggestion and about twice the observed need. The guard leaves an upstream limit alone, whatever its value, and avoids a duplicate attribute. If `src/main.rs` disappears, the `sed` fails in `src_prepare` instead of the build overflowing later.

4. **Keep the edit permanently.** rustc 1.100 removes the extra layer, but this build configuration keeps only about 16 levels of headroom there, and no upstream CI job builds it. When upstream sets its own limit, the guard retires the edit. Dropping it once Gentoo stabilizes rust 1.100 was considered and rejected.

5. **Regenerate the cache with `gencache`.** `just run gencache dev-util/mise` adds the revision's md5-cache entry and drops the old one in its own signed commit. The revision commit then carries only the ebuild rename. This follows `fix-dolt-icu-dependency`. Running package-scoped `egencache` by hand (the jitter repair's route) would duplicate the manager's own command.

6. **Leave the update gate and upstream reporting alone.** The gate still stops at the first failed lane; running the rest would have pointed at the compiler sooner, but one case does not justify the gate time. The operator files the mise report separately. rustc tracks its side in rust-lang/rust#152942.

## Risks / Trade-offs

- [`smoke` on the revision cannot hit the overflow, because 2026.11.14 never overflowed] → It proves only that the edit applies under Portage and the package still passes. The proof of the fix is the targeted update's plain-lane gate on 1.99.1, backed by the local build of the patched 2026.12.7.
- [A newer PV needs more than 256, or a workspace crate other than the `mise` binary overflows] → The gate fails with the same error, naming the crate and future. Raise the value, or guard that crate, in a new revision.
- [Upstream adds a limit lower than this configuration needs] → The guard skips the edit and the gate fails. Revisit the guard then.
- [The update fails for an unrelated reason] → The unit is held. The published revision builds and stays the baseline while the hold is investigated.
- [Users rebuild 2026.11.14 once] → Running the update right after pushing the revision keeps that window short, and the update prunes the revision once the newer PV takes both lanes.

## Migration Plan

1. Prepare the revision in the overlay worktree and run `smoke` against the uncommitted worktree.
2. Create the signed revision commit, then regenerate the cache with `gencache`, and push. The revision commit comes first because `gencache` commits the whole index. At apply time the operator squashed the cache commit into the revision commit, so the overlay received one commit.
3. Run `update dev-util/mise`. Confirm the newer PV passed both lanes, carries the `src_prepare`, was published, and that the revision was pruned or kept as the lane plan requires.

Rollback is another overlay revision. The manager has nothing to roll back.
