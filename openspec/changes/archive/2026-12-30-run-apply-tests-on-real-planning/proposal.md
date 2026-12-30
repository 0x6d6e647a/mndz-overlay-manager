# Proposal

## Why

`update` plans every package first and then applies the plans. Most apply tests take another way in: a copy of the planning step that only tests use. The copy has drifted from the real one, and those tests would pass even if `update` handed the wrong plan to its apply step.

It has already hidden two mistakes. `cli-activity` describes a step total that only the copy shows. And the copy names a package that is newer than upstream, while `update` calls it "already at latest upstream version".

This was waiting for `remove-unused-go-planner`, which edited the same tests and is now committed as `4784e6d`.

## What Changes

- Run the apply tests through the planning step that `update` uses, and remove the copy.
- For a package that is newer than upstream, `update` says `local version is ahead of upstream (1.5.0 > 1.4.4)`. It stays a warning and the package is still skipped. When the package also waits for an architecture, `update` shows both warnings, as `outdated` does.
- Correct `cli-activity`: the step total of a row in the apply phase counts building and publishing, not planning. The program already does this.
- Test three things on the real code that only the copy was tested for: the error for an overlay that is not a git work tree, the outcome of a planning row, and the check of a version's Manifest.
- Remove a second function that only tests use, an older entry for building Go packages.

Which packages are updated, the exit statuses and the requests stay the same.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `cli-activity`: "Step progress of long package work" replaces "Step telemetry for long package pipelines". The total of a row in the apply phase no longer counts planning steps. "Reuse path progress status strings" refers to the new name.
- `update-command`: a new requirement that `update` names a package that is ahead of upstream.

## Impact

- **Code:** `src/Update/Apply.hs`, `src/Update/Apply/GitMv.hs`, `src/Update/Apply/Materialize.hs`, `src/Update/Apply/Plan.hs`, `src/Update/Apply/Env.hs`, `src/Update/Apply/TestSupport.hs`, `src/Update/Check.hs` and `src/Update/Spine.hs`. About 420 lines go.
- **Tests:** `test/Test/Support.hs`, `test/Test/Apply.hs`, `test/Test/Materialize.hs`, `test/Test/GatedPublish.hs`, `test/Test/PythonPackages.hs`, `test/Test/ChannelApply.hs`, `test/Test/Md5Cache.hs`, `test/Test/Progress.hs` and `test/Test/ArchitectureRuns.hs`.
- **Documentation:** one sentence in `README.md`. `CONTRIBUTING.md` and `AGENTS.md` mention nothing that changes.

## Non-goals

- An ebuild that cannot be read. In the plan phase it seems to stop the whole command instead of failing its own package. `outdated` and `rebuild` do the same, so it is the next change.
- A check in the gate that finds code only tests reach. It needs this change first.
- New names for `Update.Go.Plan` and `Update.Go.Lanes`.
- The warnings of `outdated`, and those for packages with release channels.
