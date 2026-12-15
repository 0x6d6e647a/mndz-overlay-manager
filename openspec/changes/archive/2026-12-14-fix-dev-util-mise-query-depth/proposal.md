# Proposal

## Why

`dev-util/mise` 2026.12.7 fails its native update gate. On the plain lane, rust-bin 1.99.1 stops compiling the `mise` binary with `queries overflow the depth limit` while computing the layout of the `cli::bootstrap` `run()` future. The tilde lane (1.100.0) never ran. The update stays held, and 2026.12.8 (released 2026-12-14, same `src/main.rs` and `rust-version`) will fail the same way unless the overlay's ebuild template changes first.

The failure needs three things at once:
- a rustc from 1.94.0 to 1.99.1, which nest `ManuallyDrop` one field deeper (rust-lang/rust#149775, fixed in 1.100.0 by rust-lang/rust#160745, tracked in rust-lang/rust#152942);
- mise newer than 2026.11.14, whose bootstrap future tree grew;
- the ebuild's `--no-default-features --features native-tls`, which leaves out upstream's `self_update` feature.

Upstream's default build passes on 1.99.1, so upstream CI cannot see this.

## What Changes

- In the separate mndz overlay, rename `dev-util/mise/mise-2026.11.14.ebuild` to `mise-2026.11.14-r1.ebuild`. Add a `src_prepare` that inserts `#![recursion_limit = "256"]` at the top of `src/main.rs`, unless that file already sets a recursion limit. Move the package's md5-cache entry to the revision.
- Verify the revision with `smoke` (both lanes and both types), then run a targeted `update` that gates and publishes 2026.12.8 or newer from the revision's ebuild body.
- Track the fix here for historical context. The manager's code, specs, and docs do not change.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

None. The change declares `skip_specs: true`. The living specs already cover how this repair carries forward:
- `cargo-crates-assets`: a new PV takes the highest non-live local ebuild as its template, and a cross-PV template's `RUST_MIN_VER` is not carried.
- `update-apply`: `dev-util/mise` uses `DepsAndAssets Cargo`.
- `overlay-test-use`: non-version ebuild edits require an `-rN` revision.

## Impact

- **mndz-overlay:** the revision ebuild and its md5-cache entry, in signed commits pushed before the update. The `Manifest` does not change; the revision reuses the 2026.11.14 distfiles. The targeted update then adds the newer PV and its Manifest lines, and prunes the revision when no runtime lane or reverse dependency keeps it.
- **mndz-overlay-assets:** the targeted update publishes the newer PV's crates tarball, as for any Cargo bump. The revision publishes nothing.
- **mndz-overlay-manager:** planning artifacts only. No Haskell, smoke definition, policy, or seed spec change.
- **Operators:** stable amd64 users who sync between the revision and the update rebuild 2026.11.14 once. Running the update right after pushing the revision keeps that window short.

## Non-goals

- Raising `RUST_MIN_VER` or adding a manager-side Rust floor override. The updater derives the floor from upstream for each new PV, and a 1.100 floor would move stable amd64 back to 2026.11.14.
- Enabling `self_update` in the ebuild to avoid the overflow.
- Changing the update gate to run the remaining lanes after a lane fails.
- Filing upstream reports. The operator files the mise report separately; rustc already tracks its side.
- Changes to `dev-util/hk`, `dev-util/usage`, or other Cargo packages. None of them has shown this failure.
