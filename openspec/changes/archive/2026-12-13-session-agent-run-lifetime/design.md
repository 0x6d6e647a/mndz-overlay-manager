# Design

## Context

See `proposal.md` (Why) for the re-prompts and orphaned agents. Current state of the code:

- **GPG session agent** (`src/Update/GpgAgent.hs`):
  - `prepareSigningSession` writes the session home skeleton and `gpg-agent.conf` (`default-cache-ttl 28800`, `max-cache-ttl 28800`), then spawns a supervisor.
  - The supervisor is a re-exec of the program, selected by `MNDZ_OVERLAY_MANAGER_GPG_SUPERVISOR`. It sets `PR_SET_PDEATHSIG=SIGTERM`, prints `ready`, and runs `gpgconf --homedir <home> --kill gpg-agent` when signalled.
  - The agent itself is autostarted by the first `gpg` call in the home, so nothing but the supervisor ties the agent to the run.
  - The supervisor runs in the program's session and process group.
- **Owned SSH agent** (`src/Update/SshAgent.hs`): `startOwnedAgent` runs `ssh-agent -s` and parses its output (`runSshAgent`, `parseAgentEnv`). It then spawns a copy of the same supervisor (`MNDZ_OVERLAY_MANAGER_SSH_SUPERVISOR=<agent pid>`), which kills that pid. The supervisor is in the program's process group too.
- **Signals**:
  - `termAsInterrupt` (`src/Update/Spine.hs`) turns SIGTERM into `UserInterrupt` for the main thread around `runMutate`, which covers the start-of-run unlock and all package work.
  - SIGHUP has no handler, so the process dies without holding units or running teardown.
  - `classifyRunEnd` already maps `UserInterrupt` to exit 130 with outcome `interrupted`.
- **Panel** (`src/CLI/Progress.hs`): frames go to `stderr` through `putOneWrite`, and nothing catches a failed write.

Spikes run on 2026-12-13 (GnuPG 2.5.24, OpenSSH 10.6p2; the release binary served as the supervisor) established the facts these decisions rest on. Their results are recorded under "Spike results".

## Goals / Non-Goals

**Goals:**
- One GPG unlock per run, however long the run is.
- No session agent outlives the run with a secret loaded, in every kill case measured: parent killed, process group SIGHUP, process group SIGKILL, and program plus supervisor SIGKILL.
- Closing the terminal stops `update` the way Ctrl-C and SIGTERM do, without losing the held-entry error output.
- An operator who walked away notices a mid-run prompt.

**Non-Goals:**
- A shared supervisor module for GPG and SSH. The two copies stay separate, as before; each changes in place.
- Making the poll intervals inside gpg-agent (4s) or ssh-agent (10s) faster.
- Signal handling outside `update`'s mutate phase (see the wiki handoff `signal-interrupt-other-commands-handoff`).

## Decisions

### D1. GPG agent runs as `gpg-agent --daemon -- <supervisor>`, in its own session (drill Q1 C)

`gaoStartSupervisor` now starts the agent too. It spawns `gpg-agent --homedir <home> --daemon -- <exe>`, with the supervisor variable set, `new_session = True`, and a stdout pipe:

```
program --spawn(setsid)--> gpg-agent --fork--> agent (setsid, polls kill(sup,0) every 4s)
                             |
                             +-- exec --> supervisor (PDEATHSIG=SIGTERM on program)
                                            |
                                            +-- on SIGTERM: gpgconf --kill (0.1s)
```

- **Two independent paths end the agent:**
  - When the program dies, the supervisor gets SIGTERM and kills the agent in about 0.1s.
  - When the supervisor dies and is reaped, the agent sees it gone within 4s.
- **Why its own session:** the supervisor no longer receives the terminal's SIGHUP or a SIGKILL sent to the program's process group, so it survives to run the fast path.
- **Ordering:** the agent starts after the skeleton is written and before `gaoBuildSessionHome`, so every later `gpg` call in the home connects to this agent and none autostarts one. The spike confirmed that clients reach the explicit agent (`GETINFO pid` matches) and that loopback unlock works with the production conf.
- **Unchanged:** the ready protocol (`ready` on stdout), teardown (`gpgconf --kill`, reap, remove home), and `PR_SET_PDEATHSIG` with the parent recheck.

**Alternatives considered:**
- *Own session only.* Orphans the agent when program and supervisor are both SIGKILLed (`pkill -9`).
- *Daemon mode only.* Every group kill waits for the 4s poll, about 3.8s.
- *Status quo.* Orphans the agent in 3 of 4 cases.

### D2. Both cache lifetimes are 2147483647 (drill Q2 A, Q3 A)

`gpgAgentConfText` sets `default-cache-ttl` and `max-cache-ttl` to `2147483647`. gpg-agent keeps timer seconds in an `int` (`cache.c`), and larger values break:
- `default-cache-ttl` of 2^32 or more never caches.
- `max-cache-ttl` = `ULONG_MAX` expires immediately.
- Other values above `INT_MAX` truncate.

The 8-hour limit was chosen in `gpg-session-agent` as the bound on an orphaned agent. D1 now provides that bound, so it is no longer needed. The value is a code constant; no config key or flag exists for it.

**Alternatives considered:**
- *7 days or 1 year.* Arbitrary, and still a ceiling a run could reach.
- *A config key.* Nothing needs a different value, and wrong values silently break caching.

### D3. Owned SSH agent runs as `ssh-agent -- <supervisor>`, in its own session (drill Q6.1 A, Q6.2 A, Q6.3 A)

`saoRunAgent` and `saoStartSupervisor` merge into one op: spawn `ssh-agent -- <exe>`, with the supervisor variable set, `new_session = True`, and a stdout pipe. The tree:

- The ssh-agent parent execs the supervisor with `SSH_AUTH_SOCK` and `SSH_AGENT_PID` set.
- The agent child calls `setsid` and exits once its parent, the supervisor, is gone. It checks after each poll wakeup: at most 10s, about 0.2s when a client connects.
- The supervisor reads both variables, then prints `ready <pid> <sock>`.
- The program sets both variables in its own environment, as before, then runs `ssh-add` with no `-t`.

The supervisor variable becomes a marker; it no longer carries the pid. `runSshAgent` and `parseAgentEnv` are deleted, along with their tests, so weeder does not flag them. The default socket location is kept, and the reuse path is untouched.

**Alternatives considered:**
- *`-a <sock>` under the run root.* New path-length and cleanup rules for no gain.
- *A key lifetime (`ssh-add -t`).* SSH readiness is checked once per run, so expiry would break later pushes.

### D4. Supervisor start failure

The program does not wait for the 60s ready timeout to clean up. If either supervisor exits, times out, or sends an unexpected line before `ready`, the program terminates and reaps it:

| Agent | After the supervisor is reaped | Also | Secret at risk |
|---|---|---|---|
| GPG | Agent exits on its next poll (4s or less) | The failure path runs `gpgconf --kill` and removes the session home, as today | None: no passphrase is entered yet |
| SSH | Agent exits within 10s | The pid and socket are unknown here, so there is nothing to kill directly | None: no key is loaded yet, because `ssh-add` only runs after `ready` |

The existing scenario "Supervisor failure blocks the prompt" still holds: the prompt never opens.

### D5. SIGHUP in `termAsInterrupt` (drill Q7, Q7.1 A to Q7.4 A)

`termAsInterrupt` gains a SIGHUP handler beside the SIGTERM one, with the same scope: `runMutate`, which covers the start-of-run unlock and all package work.

- **nohup check:** before installing, it reads bit 0 of `SigIgn` in `/proc/self/status`. If SIGHUP is ignored, it installs nothing, which keeps `nohup` working. GHC's `installHandler` reports `Default` even under `nohup`, so the `/proc` read is required.
- **What the handler does, in this order:**
  1. Run the caller's hangup hook (D6).
  2. Open the log target and `dup2` it onto fds 1 and 2. The target is `hangup.log` in the metrics run directory, opened for append, or `/dev/null` when the run is not recorded.
  3. `dup2` `/dev/null` onto fd 0.
  4. `throwTo` the main thread `UserInterrupt`.

  Redirecting before throwing means cleanup output (the held-entry errors, `docker rm -f`, `gpgconf`) lands in the log, including output from child processes started after the hangup.
- **Fires once:** later SIGHUPs do nothing, so a SIGHUP+SIGCONT pair or a repeated hangup cannot cut cleanup short. This differs from a second Ctrl-C, which still aborts cleanup. When `termAsInterrupt` exits after a hangup has fired, it sets SIGHUP to ignored instead of restoring the previous handler, so the teardown that runs after mutate (GPG agent, run metrics) cannot be cut short either. Without a hangup it restores the previous handler, as for SIGTERM.
- **The log path:** a new `UpdateSpineDeps` field `usdHangupLog :: Maybe FilePath`, wired in `app/Main.hs` from the metrics run directory.
- **Exit status:** the existing `UserInterrupt` path is reused, so exit 130, `run_end` outcome `interrupted`, and held reason `interrupted` need no new code paths (Q7.4 A).

Spike: after a hangup, a GHC `stderr` write raises `hPutChar: hardware fault (Input/output error)`. A `dup2` onto fd 2 makes later writes succeed, even after one write has already failed.

**Alternatives considered:**
- *Handle SIGHUP process-wide.* Handed off; it needs per-command cleanup work.
- *Ignore SIGHUP like `nohup`.* The run would continue with no terminal, and its prompts could never be answered.
- *Close fds 1 and 2 instead of redirecting.* Loses the held-entry errors.

### D6. Panel detaches after a hangup

`UpdateSpineDeps` gains `usdOnHangup :: IO ()`, which `app/Main.hs` wires to a new panel `detach` action. After `detach`, the panel draws no frames and writes no control sequences, not even the teardown's cursor-show.

A panel write that fails because the terminal is gone also detaches the panel: EIO (`HardwareFault`, what a write to a hung-up terminal raises) or EPIPE (`ResourceVanished`). This covers a frame that is mid-write when the terminal goes away, and any write that fails before the redirect. Other write failures keep their existing handling, so teardown still tries to show the cursor after them, as the cli-activity requirement "Cursor hidden while panel is live" requires (decided during apply: detaching on every `IOException` would have dropped that cursor restore). Deferred log messages still flush, through the redirected `stderr`.

The co-log `stderr` action built in `src/Logging/Bootstrap.hs` also catches `IOException` for each message and drops that line. At most the lines written between the hangup and the redirect are lost, and the failure never reaches the thread doing the work. The direct `hPutStrLn stderr` calls in `Update/SshAgent.hs` (`note`) and `Update/Apply.hs` get the same guard.

**Alternative considered:** a global "terminal gone" flag read by every writer. That is a hidden global, when the panel is already the single drawing owner.

### D7. Mid-run unlock alert (drill Q8, Q8.1 A, Q8.2 A, Q8.3 B)

`unlockCold` gains an `alert` flag:
- `readySigningKey`, used at signed commits, passes `True`.
- `unlockMany`, used by `prepareSigningSession` at the start of the run, passes `False`.

When the flag is set and the cache is cold, `withAsync` runs `gaoAlertLoop` around the interactive warm. The loop is cancelled as soon as the warm returns or fails. Each round:

1. **Bell:** write `\a` to the controlling tty that pinentry uses.
2. **Notification:** run `notify-send --app-name=mndz-overlay-manager --urgency=normal`:
   - with `--print-id` on the first round, keeping the printed id;
   - with `--replace-id=<id>` on later rounds.
   - The text: "GPG passphrase needed" plus the terminal path, so the operator knows which window.
   - Each call has a 10s timeout.
3. **Wait** `gaoAlertInterval` (300s in production; tests pass milliseconds).

Every failure is ignored: `notify-send` missing, no session bus, a timeout, or a failed tty write. The loop runs in its own thread, so it never delays the prompt.

**Notes:**
- Normal urgency lets the notification expire on its own, and the next round brings it back. No notification lingers after the prompt is answered.
- `ghLock` is still held for the whole prompt, so other committers queue behind it, as before.

**Alternatives considered:**
- *Critical urgency.* The notification would persist after the answer, because `notify-send` 0.8 cannot close it.
- *A single alert.* Q8.3 chose repeats.

### D8. README section (drill Q5 B, Q5.1 A)

One section, "Signing and SSH session agents", covering:
- one GPG prompt per run;
- agent lifetime and cleanup in every kill case;
- closing the terminal (held units, `hangup.log`, exit 130);
- `nohup`;
- the repeating mid-run alert.

The sentence at `README.md:310` ("prompted once") moves into the section and becomes true.

### D9. Verification against a real secret (drill Q4 C)

Unit tests:
- The conf text contains both `2147483647` lines. This replaces the `28800` asserts at `test/Test/Gpg.hs:964-965`.
- The SSH ready line parses `ready <pid> <sock>`, and a malformed line is a start failure.
- The alert loop, with a fake interval, rings repeatedly, uses `--replace-id` after the first round, and stops after the warm.
- `unlockMany` never alerts.
- Hangup handling: with SIGHUP ignored nothing is installed. A delivered SIGHUP redirects fds 1 and 2 to the log, detaches the panel, and throws `UserInterrupt` once.

Real-agent tests (the test binary already dispatches both supervisors in `test/Main.hs`):

| Step | GPG | SSH |
|---|---|---|
| Start | Production start op | Production start op |
| Own-session check | `getsid(supervisor) /= getsid(test)` | Same |
| Load a real secret | Passphrase-protected key, loopback unlock, `KEYINFO` shows cached | Passphrase-protected key via `SSH_ASKPASS` with `SSH_ASKPASS_REQUIRE=force`, `ssh-add -l` lists it |
| Kill | SIGKILL the supervisor and reap it | SIGKILL the supervisor and reap it |
| Assert | Agent pid (from `GETINFO pid`) gone within 6s | Poke with `ssh-add -l`, agent pid gone within 1s |

## Spike results

**TTL (scratch home, loopback unlock):**
- 28800, 172800, 31536000 and 2147483647 all cache and expire correctly, with no agent CPU while idle.
- 2^32 as `default-cache-ttl` never caches; `ULONG_MAX` as `max-cache-ttl` expires immediately.
- `KEYINFO` resets the idle timer.

**Agent exit time per kill case** (seconds until the agent with the secret is gone; ORPHAN = still running with the secret after 30s):

| GPG variant | kill parent | SIGHUP group | SIGKILL group | SIGKILL program + supervisor |
|---|---|---|---|---|
| before this change | 0.1 | ORPHAN | ORPHAN | ORPHAN |
| own session only | 0.1 | 0.1 | 0.1 | ORPHAN |
| `--daemon --` only | 0.1 | 3.8 | 3.8 | 3.8 |
| both (D1) | 0.1 | 0.1 | 0.1 | 3.8 |

| SSH variant | kill parent | SIGHUP group | SIGKILL group | SIGKILL program + supervisor |
|---|---|---|---|---|
| before this change | 0.0 | ORPHAN | ORPHAN | ORPHAN |
| own session only | 0 | 0 | 0 | ORPHAN |
| `ssh-agent --` only | 0.1 | 10.0 | 10.0 | 10.0 |
| both (D3) | 0.1 | 0.1 | 0.1 | 10.0 (0.2 when a client connects) |

**Other observations:**
- With GPG, killing only the supervisor while the program lives leaves it a zombie. The agent keeps serving until the program reaps it at teardown, then exits about 4s later.
- An explicit start against a home whose agent is already running exits 2 with empty stdout.
- Signals: SIGINT runs `finally` (exit 130). SIGTERM (143) and SIGHUP (129) with no handler skip cleanup.

## Risks / Trade-offs

- **[Unsupervised replacement agent]** If the explicit GPG agent dies mid-run (crash, OOM, an outside `gpgconf --kill`), the next `gpg` call autostarts an unsupervised agent with the unbounded cache.
  → Mitigations: teardown and the supervisor's fast path both use `gpgconf --homedir <home> --kill`, which stops whichever agent serves the session socket, and teardown removes the home. Only "agent died first, then program and supervisor SIGKILLed together" leaves it running. `no-autostart` would close that gap but turn an agent crash into failed commits; not taken.
- **[Upstream poll intervals]** The 15s bound in the specs depends on gpg-agent's 4s and ssh-agent's 10s poll.
  → The D9 tests would catch a slower upstream; the bound leaves margin over both.
- **[Hangup during a prompt]** pinentry reads fail with EIO and the unlock fails.
  → The run is already stopping: units are held and the agents torn down.
- **[Foreground children get SIGHUP too]** `docker`, `git` and others in the terminal's process group die with the terminal, just as they already get SIGINT on Ctrl-C.
  → Existing interrupt cleanup (`finally docker rm -f`, holds) runs after the redirect.
- **[Linux-only `/proc` read]** The program is already Linux-only (`prctl`, `TIOCGDEV`).
  → If `/proc/self/status` cannot be read, treat SIGHUP as not ignored and install the handler.
- **[Notification noise]** Alerts every 5 minutes during a long absence.
  → Each one replaces the last, so at most one is visible; they stop the moment the prompt is answered.

## Migration Plan

- **Deploy:** nothing to migrate: no config, flags or stored state change. Runs started before the upgrade keep their old agents until they end.
- **Rollback:** revert the commit.
