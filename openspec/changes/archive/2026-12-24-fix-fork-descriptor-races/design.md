# Design

## Context

See proposal.md for the motivation. Facts that shape the approach:

- `flock` belongs to the open file, not to one descriptor. A forked child gets a copy of every descriptor, and the lock is freed only when the last copy is closed or when any copy unlocks.
- Lock files are opened with close-on-exec, so a child drops its copy when it execs. The window is the time between fork and exec, which grows when the host is busy.
- GHC's `writeFile` does not set close-on-exec. A child forked during the write can keep the file open for writing until the child exits, and Linux refuses to run such a file with `ETXTBSY`.
- Tasty runs tests in parallel in one process, and many of them start programs.
- `Test.Support.installStub` already writes stand-in programs through `install` for this reason. It leaves its source, `<name>.src`, next to the program.

### Evidence

Measured on the `coverage-dev` test binary, on 8 CPUs:

| Check | Result |
|-------|--------|
| A live forked child, then the parent closes the lock file | The lock is still held |
| Same, but the parent unlocks before it closes | The lock is free |
| `Gate` group, 100 runs in parallel | 10 fail, all on "cache advice at gate close respects stop presses" |
| `Gate` group, 100 runs with `-j1` | None fail |
| Full suite, 15 runs | 2 fail on that test, 1 on "ralph-tui: tui reads the drawn screen, not the exit status" |
| Failed program starts, traced over 17 runs of 6 groups | One `ETXTBSY`, on that test's `bin/ralph-tui`, and the test failed |
| Programs under the temp root that were run, traced over one full suite | 38 written by the test process, 31 written by a child |
| Full suite with the lock and script fixes, 20 runs one at a time | 1 fails: `posix_spawnp: failed (Bad address)` |
| Same, 20 runs two at a time | 6 fail: 2 on `Bad address`, 1 on the unlock alert, 4 on leftover processes (one run has two) |
| C program that starts 5,000 programs, with and without a thread that sets and unsets a variable | 1,042 fail with `EFAULT`, and none without the thread |
| The alert stand-in's order of steps, 200,000 runs with forced thread switches | 308 stops not counted, and none with the order swapped |
| The interrupt test while an unrelated `sleep 7313` runs | Fails 3 of 3, and passes 6 of 6 without it |
| Full suite with D5 to D7 as well, 40 runs two at a time | 2 fail: 1 on "Resize step", 1 on "A stop notice does not wait on a stalled panel" |
| "Resize step" with a 5 ms pause after the draw is reported | Fails 5 of 5, and passes 5 of 5 with D8 and the same pause |
| Run time of the stop notice test, which has a budget of about 0.35 s | 0.26 to 0.28 s with one suite, up to 0.40 s with two |
| `install -m 755 /dev/stdin <path>` with the script on a pipe | Writes the program, and replaces an existing one |

The 38 come from three places: `writeExecutable` in `test/Test/SmokeDefinitions.hs`, and `withSigningRepo` and `testSignOverlayCandidate` in `test/Test/Git.hs`.

## Goals / Non-Goals

**Goals:**

- A lock is free as soon as its holder releases it, whatever children exist.
- The test process never has a program open for writing that a test runs.
- The lock fix has a test that does not depend on timing.
- No test unsets an environment variable while another test runs.
- Two suites can run at once on one machine without affecting each other.

**Non-Goals:**

- Changing how locks are taken, shared, downgraded or waited for.
- Preventing children from inheriting other files.
- A lint or gate step that finds new uses of the unsafe patterns.

## Decisions

### D1. Unlock, then close, in one helper

`src/Update/FileLock.hs` closes a lock descriptor in three places: the release, a wait that ends with an exception, and a try that fails. All three call one helper that unlocks with `LOCK_UN` and then closes. The descriptor is closed even when the unlock fails, and that error is still raised.

The wait needs it because an interrupt can arrive just after the lock is granted. After a try that finds the lock busy, nothing is held and the unlock does nothing. Using the helper there too leaves one rule: a lock descriptor is never closed without unlocking.

The callers do not change, so the fix covers the package cache, cleanup, Gentoo tree and check cache locks.

Alternatives:

- Unlock only in the release. It fixes the observed failure but leaves the interrupted wait.
- Block forks while a lock is released. It needs a global lock around every process start.
- `fcntl` record locks, which children do not inherit. They belong to the process, so two holders in one process would no longer exclude each other.

### D2. Test the release with a duplicated descriptor

The test takes an exclusive lock on a file in its own temporary directory, finds the lock's descriptor by its path under `/proc/self/fd`, and duplicates it. It then releases the lock and expects a non-blocking exclusive try to succeed while the duplicate is still open. A duplicate shares the lock exactly as a forked child's copy does, so the test fails every time without the fix.

It goes next to the existing lock test in `test/Test/CheckCache.hs`. The interrupted wait has no test, because an interrupt cannot be placed at that moment reliably.

Alternatives: a real forked child that never execs, which needs C code; or only repeating the `Gate` group, which guards nothing later.

### D3. One helper that writes a program through a child

`Test.Support` gains a base helper that takes a path and the whole script, and pipes the script to `install -m 755 /dev/stdin <path>`. Only the child ever has the program open for writing, and it has exited before the helper returns. No `.src` file is left, which matters because one signer lies in a Git work tree and some checks list directories.

- `installStub` keeps its interface and is built on the base helper.
- `writeExecutable` in `SmokeDefinitions.hs` is replaced by it. Tests that set another mode afterwards still do.
- Both signer programs in `Git.hs` use it, including the second write that replaces the failing signer.
- `stub` in `Priority.hs` is replaced by `installStub`.

Retrying on `ETXTBSY` was rejected: the program is usually started by `git` or `sh`, not by the test. Opening the file with close-on-exec was rejected too, because it shortens the window without closing it.

### D4. Remove the retry in the GPG session cleanup

`killSessionAgentWith` in `src/Update/GpgAgent.hs` runs `gpgconf` once and ignores a failure, as it already does for every other error. In real use it runs the `gpgconf` found on `PATH`. The tests that pass a stand-in write it with `installStub`.

### D5. Run the tests that change the environment first

Four tests change environment variables of the test process: two in `Config.hs`, one in `Assets.hs` and one in `CLI.hs`. When a program starts, the kernel counts the environment list and then copies it. If `unsetenv` shrinks the list in between, the start fails with `EFAULT`.

Each of the three modules exports these tests as `environmentTests`. `test/Main.hs` puts them in a group `Environment` inside `Unit`, so they still count for that coverage report. The group runs them one at a time, because two of them use `GITHUB_TOKEN`. Every other group waits for it with tasty's `after`, whether its tests pass or fail. A `-p` pattern that leaves the group out also removes the wait. The added wait does not change the suite's run time measurably.

`inOrderTestGroup` needs tasty 1.5.4, so the lower bound in the cabal file is raised to it. `sequentialTestGroup` works with older versions but is deprecated.

Alternatives:

- Run these tests in a child process with its own environment. The probes for the terminal and for priority do that, but it needs an entry point per test.
- Pass a lookup function to the code under test. It changes product code, and no test would cover the real lookup.

### D6. Let the alert stand-in count its stop first

In `test/Test/Gpg.hs`, the stand-in loop reports that it runs, and only then installs the handler that counts its stop. The unlock can end in between. The handler now covers the whole loop, including the report.

### D7. Search for a command that only this run uses

Three tests in `test/Test/Metrics.hs` start a long `sleep` and look for it with `pgrep -f`, and one removes it with `pkill -f`. The time to sleep now has the test process's ID as its fraction, for example `sleep 7313.48211`. The pattern is anchored at the end, so an ID cannot match a longer one.

### D8. Report a frame once the panel has finished its draw

`drawPanel` in `src/CLI/Progress.hs` reads the terminal size again after it draws. If the size changed, it forgets the rows above the viewport. That is right for a resize during a draw. `testResize` in `test/Test/Progress.hs` reported each frame from inside the draw, so the test could change the size before the second read. It now reports the frame from the delay that follows the draw, for the step panel and the multi panel.

### D9. Give the stop notice test 1 second

The notice waits 200 ms for the draw lock and then writes without it. The test only has to tell that from waiting for the stalled draw, which it ends after the measurement. A limit of 2 seconds or more would never be reached, because the panel tests stop as hung after 2 seconds. The wait of 200 ms does not change.

## Risks / Trade-offs

- [The race is random, so a passing run proves little] → The lock has the test from D2. For the scripts, one traced suite run must show no program written by the test process.
- [`install` must read `/dev/stdin`] → The tests already need coreutils' `install`, and the installed version (9.12) was checked with a pipe.
- [Each script now starts a process] → About 40 short starts in a suite of 1,778 tests.
- [New tests can bring back the unsafe pattern] → Accepted. The comments on the script helper and on the helpers that change the environment say when to use them.
