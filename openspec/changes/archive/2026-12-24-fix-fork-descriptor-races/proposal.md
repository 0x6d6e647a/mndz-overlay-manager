# Proposal

## Why

`just check` fails at random on tests that have nothing to do with the edit being checked. In 15 runs of the full test suite, 3 failed. Both causes are the same kind of race: the program closes a file while a child process that has just been forked still holds it open.

- **Compile cache lock.** Releasing a lock only closes the file, so the child keeps the lock until it starts its own program. The next run of the package then finds the cache busy and logs `waiting for the compile cache of dev-util/hk, in use by another command`, although nothing uses it. The same can happen in a real `smoke` or `update`, where the wait lasts milliseconds.
- **Scripts written by tests.** A test writes a fake program and runs it. If another test forked during the write, running it fails with "Text file busy".

Checking the fixes for these two with repeated runs showed five more random failures, all in the tests themselves:

- **Environment.** Some tests unset an environment variable while another test starts a program, and the start fails with "Bad address". This hit 1 of 20 runs of the suite on its own.
- **Unlock alert.** A stand-in in the GPG tests reports that it runs before it can count being stopped, so the test sometimes misses the stop.
- **Leftover processes.** Three tests in the metrics group search the whole machine for a fixed `sleep` command, so two suites running at once disturb each other.
- **Panel resize.** A test changes the terminal size before the progress panel has finished its draw, which the panel rightly treats as a resize during the draw.
- **Stop notice.** A test allows 300 ms for a notice that takes 200 ms by design. That is too little when two suites share the CPU.

Two other changes are waiting, and both need a gate that can be trusted.

## What Changes

- **Locks.** Every lock is released explicitly before its file is closed, so it is free at once. This covers the locks for package compile caches, compile cache cleanup, the managed Gentoo tree, and the check cache.
- **Test scripts.** All tests that write a program and run it use one shared helper that writes the file in a child process. The duplicate helper in the priority tests is removed.
- **GPG session cleanup.** The retry on "Text file busy" when stopping the session's `gpg-agent` is removed. It runs the installed `gpgconf`, so only tests with a freshly written stand-in could need it, and they already use the shared helper.
- **Environment tests.** Tests that change environment variables run first, one at a time. All other tests start after them.
- **Unlock alert test.** The stand-in can count its stop before it reports that it runs.
- **Leftover process tests.** Each run searches for a `sleep` command that no other run uses.
- **Panel resize test.** The test changes the size only after the panel has finished its draw.
- **Stop notice test.** The limit is 1 second, which still catches a notice that waits for a stalled panel.

## Non-goals

- Changing when a run or reset waits for a cache that is in use, or the text of that message.
- Recording lock waits in the metrics.
- Checking automatically that new tests use the helper, or that tests which change the environment are in the group that runs first.
- Closing inherited files in the programs the manager starts. Nothing besides the locks is known to depend on it.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `smoke-compile-cache`: a scenario states that a command's next run of a package logs no wait when nothing holds the package's cache.

## Impact

- **Product code:** `src/Update/FileLock.hs` and `src/Update/GpgAgent.hs`.
- **Tests:** `test/Main.hs`, and `Support.hs`, `CheckCache.hs`, `SmokeDefinitions.hs`, `Git.hs`, `Priority.hs`, `Config.hs`, `Assets.hs`, `CLI.hs`, `Gpg.hs`, `Metrics.hs` and `Progress.hs` in `test/Test/`. The test suite needs tasty 1.5.4, the version already in use.
- **Behavior:** false wait messages disappear, for the compile cache and for the Gentoo tree. Cleanup no longer skips a removed package because of a lock that was just released.
- **Docs:** none. `README.md` already describes the wait message for a cache that is in use.
- **Order:** this change is applied before `fail-gate-on-warnings` and `fix-autolith-lode-packaging`. Both edit some of the same test files.
