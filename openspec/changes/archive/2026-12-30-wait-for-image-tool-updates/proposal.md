# Proposal

## Why

A rebuilt materialize image installs the tools that the run needs and those that the old image had. `update` waits only for updates of the tools that the run needs. When it updates `dev-lang/bun-bin` and `dev-util/autolith` together, Autolith needs no Bun, so the image build can start while the `bun-bin` ebuild is renamed and its `Manifest` is still the old one. The build then fails, and with it every package that waits for the image. If the build starts a little later, the image contains a `bun-bin` whose smoke test has not passed.

Tests with the real image step, the real overlay lock and a fake Docker showed both. Updating `bun-bin`, `node-gyp` and Autolith together failed 5 times out of 5 without any added delay when the first image for `node-gyp` could not be built.

`fail-unreadable-overlay-packages-alone`, which edited the same code, is committed as `6b85ea2`.

## What Changes

- **Waiting:** when a rebuild of the image is expected, it waits for every tool that it would install and that the same run updates: `dev-lang/bun-bin`, `dev-lisp/qlot` and `dev-build/node-gyp`. When the image can be reused, nothing waits for a tool that only the old image lists. In 55 of 72 recorded runs the image was reused.
- **Failed tools:** a tool that only the old image lists, and that fails and leaves changes in the overlay, fails the packages that wait for the image only when a rebuild is expected.
- **Missing image:** Portage tools run in a container of that image. When Docker no longer has the recorded image, `update` and `rebuild` now build it again before they change the overlay, with the tools that the record lists. Until now the first package that needed it started the build, when the overlay was already half changed.
- **Clean stop:** when that image cannot be built, no package could be updated. The run now ends with one error and exit status `1` before it changes anything. Until now each package failed by itself and could leave a renamed ebuild behind.
- **Record:** after a rebuild, the record names the version of `bun-bin`, `qlot` and `node-gyp` that was installed. Until now it kept the old number, and the next run that needed the new version rebuilt the image for nothing. The 18 recorded builds took a median of 13 minutes.

Example, with the recorded image deleted and no network:

```text
$ update bun-bin deno-bin
[Error]   could not build the image for the Portage tools: …
$ echo $?
1
$ git -C "$overlay" status --short
$
```

## Non-goals

- Always waiting for these tools. In three recorded runs that would have held a reusable image back for about 5 to 14 minutes.
- Building the missing image and the newer tools of the run in one step. A newer tool that cannot be built would then stop packages that do not need it.
- The order in which waiting steps get a job slot. In one recorded run the image step waited hours for a slot after `node-gyp` had finished.
- `gencache`. It changes nothing before it needs the image.
- Checking for uncommitted changes in image tools when no package needs the final image but the missing image is built again.
- Which version of a tool counts as needed by the run. Only the versions taken from the record change.
- The gate check for functions that only tests reach, and the rename of `Update.Go.Plan` and `Update.Go.Lanes`. Both are later changes.
- New options or config keys. Package targets work as before, and PVs are still selected by planning.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `ensure-materialize-image`: which tools the image waits for, when a tool that only the record lists counts, which version of a recorded tool a rebuild installs and records, and that a run without full-path work can still need an image for the Portage tools.
- `portage-tools-container`: the image exists before the first overlay change, or the run stops.

## Impact

- **Phases of `update` and `rebuild`:** `src/Update/Spine.hs`, and `src/Update/Apply.hs` for the order of the delayed `bun-bin` commit and the packages that wait for the image.
- **Image step:** `src/Update/Materialize/Ensure.hs`, `src/Update/Materialize/Floors.hs`.
- **Wiring:** `app/Main.hs`.
- **Tests:** `test/Test/Ensure.hs`, `test/Test/Waves.hs`.
- **Coverage floors:** `.config/coverage.floors` rises to 88.0 and 79.0, because the new tests raise the coverage.
- **Documentation:** the paragraphs on the materialize image in `README.md`. `CONTRIBUTING.md` and `AGENTS.md` mention nothing that changes. The progress rows and their texts stay as they are.
- No new dependency.
