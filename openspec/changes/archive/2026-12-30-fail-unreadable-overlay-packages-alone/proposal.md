# Proposal

## Why

One file or directory of the overlay that cannot be read ends the whole command. After `chmod 000` on one `opencode` ebuild, `outdated` and `update` stop with an uncaught exception and show no result for any package. If the package directory itself cannot be listed, even `outdated grok-bot-bin` stops.

Other faults go unnoticed. After `chmod 644 dev-util`, `list` leaves out 31 of 61 lines without a message and exits `0`. A broken link in place of a package or category directory is left out in the same way.

An overlay ebuild with wrong syntax already fails only its own package. `run-apply-tests-on-real-planning`, which edited the same code, is committed as `44555fc`.

## What Changes

- **Files:** in `outdated`, `update` and `rebuild`, an ebuild or `Manifest` that cannot be opened or is not valid UTF-8 fails only the packages that need it. The other packages go on, and the command exits `1`.
- **Package directories:** one that cannot be listed or entered, or that is a broken link, also fails only its package. `list` prints the other packages, names the directory and exits `1`. `gencache` and `smoke` stop with one error.
- **Category directories:** with the same faults, every command that reads the overlay stops before any work, names the directory and exits `1`.
- **BREAKING:** `outdated` exits `1` when the check of a selected package failed for any reason, including a failed download. It logs that failure as an error instead of a warning. The results of the other packages are still printed. Available updates, a package that is ahead of upstream and the other warnings keep exit `0`.
- **Uncommitted changes:** a package whose planning failed no longer counts in `update`'s check for uncommitted changes. A damaged ebuild that is not committed therefore does not stop the other packages. `dev-lang/bun-bin` is no longer checked in every run, but when it is selected, when the materialize image would install it, or when a selected Bun package needs work.
- **Image tools:** an unreadable ebuild of `dev-build/node-gyp`, `dev-lisp/qlot` or `dev-lang/bun-bin` ends `update` only when the run needs the materialize image. Uncommitted changes in one of them end it when that image would install the tool, which includes the tools it already has. Until now, `node-gyp` and `qlot` counted only when a package of the run needed them, so a rebuilt image could contain an uncommitted edit.
- **Messages:** each error names the path once and is logged once.

Example, with one unreadable ebuild:

```text
$ outdated
dev-lang/deno-bin 2.9.9 -> 2.9.10
[Error]   dev-util/opencode: …/dev-util/opencode/opencode-2.7.0.ebuild: withBinaryFile: permission denied (Permission denied)
$ echo $?
1
```

## Non-goals

- Continuing past an unreadable category. Its packages would be unknown, and `outdated` would then propose wrong changes, such as turning off `verify-sig` because `sec-keys` looks empty.
- Exit `1` for a moved tag or for a package without an update policy. Both stay warnings in `outdated` and `update`.
- A damaged ebuild that is already committed. It still keeps every other package from committing, as `overlay-atom-closure` requires.
- Unreadable files under `profiles/` and `metadata/`, unless a package's check reads them.
- Errors while applying. An unexpected failure there still ends the update.
- Predicting whether the image will be rebuilt. Uncommitted changes in a tool of the image also stop a run that would have reused it.
- Letting the image wait for every tool that the same run updates. That is a separate fault with its own change.
- New options or config keys. Package targets work as before, and PVs are still selected by planning.

## Capabilities

### New Capabilities

- `unreadable-overlay`: what happens when a file or directory of the overlay cannot be read: which packages fail, which commands stop, and what the operator sees.

### Modified Capabilities

- `ebuild-discovery`: what counts as an unreadable directory, and that discovery reports it instead of leaving it out.
- `list-command`: the exit status and message when a package directory cannot be read.
- `outdated-command`: a failed package is an error and gives exit `1`.
- `github-api-resilience`: a refused request for one repository makes `outdated` exit `1`.
- `update-command`: which packages the check for uncommitted changes covers.
- `ensure-materialize-image`: the overlay ebuilds of image tools matter only when an image is needed.
- `held-units`: what the next `update` does after an abandoned shutdown.
- `smoke-compile-cache`: a package that cannot be read keeps its compile cache.
- `project-docs`: the README explains unreadable packages, the exit status of `outdated` and which packages the check for uncommitted changes covers.

## Impact

- **Reading and planning:** `src/Update/OverlayTree.hs`, `src/Update/Check.hs`, `src/Update/Apply/Plan.hs`, `src/Update/Md5Cache.hs`.
- **Phases of `update` and `rebuild`:** `src/Update/Spine.hs`, `src/Update/Apply.hs`, `src/Update/Apply/Rebuild.hs`.
- **Tools of the image:** `src/Update/Materialize/Floors.hs`, `src/Update/Materialize/Ensure.hs`.
- **Discovery and selection:** `src/Overlay/Discovery.hs`, `src/Update/Targets.hs`, `app/Main.hs`.
- **Reports:** `src/Update/Types.hs`, `src/CLI/Results.hs`.
- **Tests:** mainly `test/Test/Overlay.hs`, `test/Test/OverlayTree.hs`, `test/Test/CheckPlan.hs`, `test/Test/LeftoverRuns.hs`, `test/Test/Waves.hs`, `test/Test/Ensure.hs`, `test/Test/Md5Cache.hs` and `test/Test/Targets.hs`.
- **Documentation:** `README.md`. `CONTRIBUTING.md` and `AGENTS.md` mention nothing that changes.
- **Scripts** that call `outdated` and treat a non-zero exit status as "nothing was checked" have to read its output as well.
- No new dependency.
