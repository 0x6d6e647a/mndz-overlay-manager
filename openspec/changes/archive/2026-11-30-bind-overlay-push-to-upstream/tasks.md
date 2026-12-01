# Tasks

## 1. Resolve and check the overlay upstream

- [x] 1.1 Add an overlay target resolver in `Update.Git` and wire it through `app/Main.hs` and `Update.Spine` for runs with work, before SSH setup. In `Test.Git` and the publishing preflight cases in `Test.Waves`, verify a differently named branch on a non-origin upstream, refusal of detached or missing upstream state, split effective URLs, multiple push URLs, and mirror mode, and no SSH setup or signing for a rejected target.
- [x] 1.2 Use the resolved endpoint for overlay transport and identity checks. Keep assets URL lookup and SSH session lifecycle on their existing paths. Extend `Test.Ssh` and the preflight cases in `Test.Waves` for SSH and web upstreams that differ from origin, supported and unsupported destinations, and no setup when there is no work.
- [x] 1.3 Fetch the exact resolved destination after credential readiness and the Git Operations check. Compare the local branch with the freshly fetched commit and retain sync diagnostics. Verify in `Test.Git` and `Test.Waves` that a stale tracking ref cannot stand in for a missing or unfetched remote branch, ahead/behind/diverged states refuse work, and assets sync still runs only when required.
- [x] 1.4 Update the README preflight guidance and verify it describes the configured upstream, effective URL matching, rejected remote configurations, and recovery from each refusal.

## 2. Publish the signed commit to one ref

- [x] 2.1 Pass the resolved target and signed commit ID through the overlay publication callback. Build a single-ref non-forced push and ensure URL rewriting, push remote preferences, configured refspecs, tag following, and recursive submodule settings cannot redirect or widen it. Use local bare origin and upstream repositories in `Test.Git` to assert the exact ref changes under `remote.pushDefault`, branch push-remote settings, forced and additional refspecs, follow-tags, and URL rewriting.
- [x] 2.2 Keep the Git Operations check at the point of push, along with the overlay lock, execution slot, and commit notification. Route push rejection and health refusal through the existing halt path and render an escaped recovery command for the captured commit, endpoint, and ref. Verify in `Test.GatedPublish` and `Test.Waves` the target and commit passed to push, commit/push order, slot behavior, no later publication, and the recovery output for both failure paths.
- [x] 2.3 Exercise a non-fast-forward conflict with local bare repositories and verify all remote refs remain intact and the unit's signed commit remains local. Update the README push and failure guidance and check that it uses the bounded recovery command.

## 3. Verify the change

- [x] 3.1 Run `openspec validate bind-overlay-push-to-upstream --strict` and check the two deltas against the current living requirements for a clean merge.
- [x] 3.2 Run `just check` to pass the repository's full `hk check` gate. Use `just coverage <pattern>` to reproduce focused test failures as needed.

## Workflow follow-up

- At archive, merge the overlay push and SSH session deltas into the living specs. Check the merged requirements and scenarios for obsolete overlay references to the origin-only policy and validate the affected specs.
