# Tasks

## 1. Overlay package prerequisite

Complete these steps in the sibling overlay workspace.

- [x] 1.1 Inspect the published HK 2.15.0 crate for `pkl/Builtins.pkl` and `pkl/builtins_meta.json` and verify compatibility with the vendored crates. If the crate is unsuitable, verify that upstream's generator produces both files from the tag source with declared build dependencies and network access disabled.
- [x] 1.2 Prepare the `dev-util/hk-2.15.0-r1` ebuild and update the overlay's package metadata. Verify an offline Portage build with `HK_REQUIRE_EMBEDDED_PKL=1` using the selected source.
- [x] 1.3 Add and run the ebuild's offline `hk validate` test of both `hk:/` imports using the built executable and empty caches. Confirm the fixture fails with the original package and passes with the revision.

## 2. Manager integration

- [x] 2.1 Verify the installed HK package revision, then run `hk validate` on the manager's real hook configuration with empty caches and no network access.
- [x] 2.2 Run `openspec validate fix-hk-embedded-pkl --strict` and `just check` with the revised HK package. Mark the integration tasks complete when both pass.

## 3. Smoke coverage

- [x] 3.1 Replace the `dev-util/hk` floor definition with one that keeps the version check and adds an offline `embedded-pkl` check of both module entry points. Confirm the script fails with the original package and passes with the revision.
- [x] 3.2 Run `just run smoke dev-util/hk` against the committed overlay revision. Both checks pass.

## Workflow follow-up

- At archive, sync the delta into the living quality-gate spec. Verify that it retains the manager's existing minimum-version and offline requirements and that the merged text reads as a durable contract.
