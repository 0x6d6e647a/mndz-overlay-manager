# Tasks

## 1. Owner identity (D1)

- [x] 1.1 Add `src/Process/Owner.hs` to `exposed-modules` (the executable and tests use it) with the owner identity, the current process's identity, a pure parser for `/proc/<pid>/stat`, and the liveness verdict of the D1 table. Verify with a new `test/Test/Owner.hs`: the parser handles a command name containing spaces and `)`; every row of the table is covered.
- [x] 1.2 Test the check against real processes, not a stub. Verify that a `sleep` child started from a copy at another path is alive with its real start time, gone with a different start time, gone once it has exited but is not reaped, and gone after it is reaped; and that the same child without a recorded start time is alive while its pid exists.
- [x] 1.3 Add the label function with the new `mndz.overlay-manager.start` label and use it in all seven places: materialize, tools, smoke, sandbox probe, compile-cache helper, the snapshot's `tar` container and imported image, and the container that reads the prefix toolchain key. Replace the pid strings in their configs with the owner identity. Verify by extending each argv test to expect all four labels, plus a test that the start label is left out when the start time is unknown; `grep -rn 'materializePidLabelKey' src app` shows only the label function and the sweeps.

## 2. Sweeps (D2, D3)

- [x] 2.1 Rewrite the container sweep to decide from one `docker ps -a` listing with labels, ignore the sweeping process's own items, and return each item's result and cause. Verify in `test/Test/Ecosystems.hs`: a live owner is kept, a gone owner is removed, an item without a pid label is removed, one failed removal does not stop the next, a failed listing removes nothing, and no own item is examined.
- [x] 2.2 Do the same for the snapshot sweep with one `image inspect` per image that reads all labels. Verify in `test/Test/SmokeContainer.hs` with the same cases, plus an image whose inspect fails being left in place.
- [x] 2.3 Log one warning per removal and record a `sweep` event per examined item, wired through the three sweep call sites in `app/Main.hs`. Delete `isLiveOverlayManagerPid`. Verify with recorder tests: a removal gives one warning and one event with the D3 fields; a kept item gives an event and no log line; a failed removal has a redacted `reason`; `schema` is 3.
- [x] 2.4 Add the incident as a regression test: a fake Docker holds containers and a snapshot labelled with a live process running from another path, and both sweeps run. Verify that no `rm` or `rmi` is issued.
- [x] 2.5 Update `README.md`: overlapping commands are safe, how leftovers are recognised, the removal warning, the `sweep` event, and the note about older binaries. Verify against the `project-docs` scenario "Operator runs smoke during an update".

## 3. Removal and results (D4, D5)

- [x] 3.1 Add confirmed removal: `docker rm -f`, then on an error poll the listing every second up to a 60-second deadline, with the clock and delay passed in. Use it for smoke and materialize containers. Verify with a fake clock: success needs no listing; "already in progress" followed by absence succeeds; still listed at 60 seconds is unconfirmed; failed listings are unconfirmed; a name that only matches as a pattern is not taken for the container.
- [x] 3.2 Give `Teardown` a warning action, and make `withPackageContainer` return the body's result, warn on an unconfirmed removal, and set the latch only for `update` and `rebuild`. A unit refused by the latch says its container was not started and names the unconfirmed one. Verify by updating `testRemovalFailure` in `test/Test/Metrics.hs`: the first result stays a pass, the next container is refused with the new message, and the live-container count drops only after confirmation; add cases for a failing body and for standalone `smoke`, which continues.
- [x] 3.3 Check that shutdown still works. Verify with a test in `test/Test/Shutdown.hs` that a second press ends a removal that is being confirmed, and that the existing interrupt tests pass.

## 4. Container stage and hold reason (D6, D7)

- [x] 4.1 Add `FailContainer` and use it for failures before the session body (in `app/Main.hs`) and for the setup script. Verify in `test/Test/SmokeContainer.hs` that a failed create, a failed start and a failed setup script each render `fail: container`, and that a dependency failure in a running container stays `dependencies`.
- [x] 4.2 Inspect the container once when a run ends in failure, and reclassify it when it is not running. Verify with a fake Docker that stops the container during dependencies, build, network detach and checks: each gives `fail: container` with a reason naming the interrupted step and its log; a build failure in a running container stays `fail: build`.
- [x] 4.3 Add `HeldContainer`, choose it in `src/Update/Gate/Session.hs` when the failing stage is `container`, keep the `smoke gate failed:` prefix in `src/Update/Apply/Publish.hs`, and set the `held.json` versions to 5 and 6. Verify in `test/Test/Gate.hs`, `test/Test/GatedPublish.hs` and `test/Test/Held.hs`: a stopped container and a refused start hold as `container`, a build failure and unready prerequisites hold as `gate`, a prune entry has version 6, and a stopped container is not retried.
- [x] 4.4 Add a gate test of the whole incident in `test/Test/Waves.hs`: one unit's container is removed from outside during its prefix build, and its removal reports "already in progress" and then completes. Verify that the unit holds as `container`, and that a second unit still starts its container and passes.
- [x] 4.5 Update `README.md`: the `container` stage and hold reason, the `held.json` versions, and the 60-second wait and its effect. Verify against the `project-docs` scenario "Operator reads a container failure", and that no README list of stages or hold reasons omits `container`.

## 5. Integration

- [x] 5.1 Run `openspec validate fix-concurrent-run-sweep` and `just check`. Both pass, with no change to the stan or weeder configuration. The length warning on `One result line per run on stdout` is known: that requirement was already over the limit.
- [x] 5.2 Repeat the incident with real Docker. With the operator's agreement that no other manager command is running, start `smoke` for one small package, then start `smoke` for another from a copy of the binary at a different path. Verify that the first run finishes normally, and that the copy's `run.jsonl` has `sweep` events with result `kept` and no `docker rm` for the first run's containers.
- [x] 5.3 In the same setup, remove a running smoke container with `docker rm -f`. Verify that the run ends with `fail: container` naming the interrupted step.

## Workflow follow-up

- Archive the change, which merges the deltas and creates `openspec/specs/leftover-sweep/`.
- Rebuild `dist/release` and delete binaries copied before the change.
