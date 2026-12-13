# Tasks

## 1. GPG session agent lives exactly as long as the run

- [x] 1.1 In `gpgAgentConfText` (`src/Update/GpgAgent.hs`), set `default-cache-ttl` and `max-cache-ttl` to `2147483647`, with a comment naming the `int` timer ceiling. Update the `28800` asserts at `test/Test/Gpg.hs:964-965`. Verify with `just coverage Gpg`.
- [x] 1.2 Make the production `gaoStartSupervisor` (`spawnGpgSessionSupervisorIn`) spawn `gpg-agent --homedir <home> --daemon -- <exe>`, with the supervisor variable set, `new_session = True`, and the existing stdout `ready` handshake. Keep the supervisor's lifecycle span and keep it free of GNU time. On any failure before `ready`, terminate and reap, then run `gpgconf --kill`, as the existing failure path does (design D1, D4). Verify that "Supervisor signal kills the session agent" and "Supervisor start failure skips warm-up" pass with `just coverage Supervisor`.
- [x] 1.3 Add a real-agent test in `test/Test/Gpg.hs`, verified with `just coverage <test name>`. It must:
  - start the session through the production op;
  - assert the supervisor's session id differs from the test process's;
  - generate a passphrase-protected key, unlock it via loopback, and assert `KEYINFO` reports it cached;
  - SIGKILL and reap the supervisor;
  - assert the agent pid from `GETINFO pid` is gone within 6s (design D9).
- [x] 1.4 Add the README section "Signing and SSH session agents". Cover one GPG prompt per run, the key staying unlocked for the whole run, and the GPG agent stopping with the run in every kill case. Move the "prompted once" sentence near `README.md:310` into it. Verify the section meets the "Operator checks how often to expect a prompt" scenario in `specs/project-docs/spec.md`, except the alert sentence, which lands in 4.3.

## 2. Owned SSH agent lives exactly as long as the run

- [x] 2.1 Replace `saoRunAgent` and `saoStartSupervisor` with one start op. It spawns `ssh-agent -- <exe>` with the SSH supervisor marker set and `new_session = True`. The supervisor reads `SSH_AGENT_PID` and `SSH_AUTH_SOCK` from its environment and prints `ready <pid> <sock>`. `startOwnedAgent` sets both variables, then runs `ssh-add` with no `-t`. A malformed or missing ready line is a start failure that terminates and reaps the supervisor before any prompt. Keep the supervisor's lifecycle span (design D3, D4). Verify with `just coverage Ssh`.
- [x] 2.2 Delete `runSshAgent` and `parseAgentEnv`, with their tests. Rework `testSshSupervisorKill` and the scripted `startOwnedAgent` tests for the new op and ready line, including a malformed-ready-line case. Verify `just coverage Ssh` passes and no weeder finding names the removed functions (`just check` weeder step).
- [x] 2.3 Add a real-agent test in `test/Test/Ssh.hs`, verified with `just coverage <test name>`. It must:
  - start through the production op;
  - assert the supervisor runs in its own session;
  - load a passphrase-protected key through `SSH_ASKPASS` with `SSH_ASKPASS_REQUIRE=force`, and assert `ssh-add -l` lists it;
  - SIGKILL and reap the supervisor, then poke the socket with `ssh-add -l`;
  - assert the agent pid is gone within 1s (design D9).
- [x] 2.4 Extend the README session-agent section: the owned SSH agent keeps the key for the run and stops with it in every kill case, and a reused agent is left alone. Verify it reads correctly against `specs/ssh-agent-session/spec.md`.

## 3. Terminal hangup stops `update` like SIGTERM

- [x] 3.1 Add a reader for "SIGHUP ignored at startup" (bit 0 of `SigIgn` in `/proc/self/status`; unreadable means not ignored). Verify with unit tests over sample `status` text: ignored, not ignored, and field missing.
- [x] 3.2 Add `usdHangupLog :: Maybe FilePath` and `usdOnHangup :: IO ()` to `UpdateSpineDeps`. Wire them in `app/Main.hs`: the log is `hangup.log` in the metrics run directory, or `Nothing` with `--no-metrics`; the hook is the panel `detach` from 3.4. Update every test construction of the deps. Verify the suite compiles and passes with `just coverage Spine`.
- [x] 3.3 Extend `termAsInterrupt` with a SIGHUP handler. Skip it when 3.1 reports SIGHUP ignored. It fires once, in this order:
  1. run the hook;
  2. `dup2` the log (or `/dev/null`) onto fds 1 and 2;
  3. `dup2` `/dev/null` onto fd 0;
  4. `throwTo` the main thread `UserInterrupt`.

  Restore the previous handler on exit, like SIGTERM, unless a hangup fired; then leave SIGHUP ignored (design D5).

  Verify with a re-exec probe dispatched from `test/Main.hs`, like the existing probes. The probe runs `termAsInterrupt` over a wait that writes a line in `finally`, and the test sends it SIGHUP twice. Assert:
  - the `finally` line is in the log;
  - the probe ends through `UserInterrupt`;
  - the second SIGHUP did not cut cleanup short;
  - with SIGHUP ignored at spawn, the probe keeps running.
- [x] 3.4 Add a panel `detach` action in `src/CLI/Progress.hs`. After it, the panel writes no frames and no control sequences, not even at teardown. Make a panel write that fails because the terminal is gone (EIO or EPIPE) detach the panel; other write failures keep today's cursor-restore handling (design D6). Verify with a `PanelIO` test: a writer that throws an EIO `IOException` detaches the panel, no further writes reach it, and teardown does not throw.
- [x] 3.5 Guard the co-log `stderr` action in `src/Logging/Bootstrap.hs` and the direct `hPutStrLn stderr` calls in `Update/SshAgent.hs` and `Update/Apply.hs` against `IOException`, dropping the line. Verify with a test that logs to a handle whose writes fail and asserts no exception escapes.
- [x] 3.6 Extend the README session-agent section with what closing the terminal does: held units, the agents stopping, `hangup.log` in the run directory, and exit 130. Also state that `nohup` keeps the run going. Verify against the "Operator checks what closing the terminal does" scenario in `specs/project-docs/spec.md`.

## 4. Mid-run unlock alert

- [x] 4.1 Add an `alert` argument to `unlockCold`: `readySigningKey` passes `True`, `unlockMany` passes `False`. Add `gaoAlertLoop` and `gaoAlertInterval` to `GpgAgentOps`, and run the loop under `withAsync` around the interactive warm only when the alert is on and the cache is cold. Verify with fake-op tests:
  - a cold `readySigningKey` starts the loop and cancels it when the warm returns or fails;
  - a warm cache does not start it;
  - `prepareSigningSession` never starts it.
- [x] 4.2 Implement the production alert loop (design D7):
  - each round writes `\a` to the controlling tty;
  - each round calls `notify-send --app-name=mndz-overlay-manager --urgency=normal`, with `--print-id` on the first call and `--replace-id=<id>` after it;
  - the message names the terminal path, and each call has a 10s timeout;
  - every failure is ignored.

  Verify with a test that puts a stub `notify-send` on `PATH` to record its arguments and uses a millisecond interval:
  - the first call prints an id and later calls replace it;
  - with no `notify-send` on `PATH`, the loop neither throws nor stops ringing.
- [x] 4.3 Extend the README session-agent section with the mid-run alert: bell plus desktop notification, every 5 minutes, and never for the start-of-run prompt. Verify the section now fully meets both scenarios in `specs/project-docs/spec.md`.

## 5. Integration and gates

- [x] 5.1 Check the delta specs for change-delta wording ("in this change", "as today", "at the time of this change") with `grep -rn`. Verify the grep is empty and `openspec validate session-agent-run-lifetime --strict` reports the change valid.
- [x] 5.2 Verify `just check` is green (release build, ormolu, hlint, stan, weeder, coverage tests).
- [x] 5.3 Manual check of a terminal hangup. Run the release binary in a throwaway terminal on an `update` with at least one package needing work. Close the window mid-apply, and confirm:
  - the run's `hangup.log` holds the held-entry error;
  - `run.jsonl` ends with `run_end` outcome `interrupted`, status 130;
  - the package matches `HEAD`;
  - no `gpg-agent` for the run's session home and no owned `ssh-agent` remain after 15s.

  Repeat under `nohup` and confirm the run completes.

## Workflow follow-up

- After review, finish the change with `/mndz-openspec-finish`, which syncs the delta specs (including the new `signal-handling` capability) into `openspec/specs/` and archives the change.
- Close the wiki handoff note `signal-interrupt-other-commands-handoff` only when its own change lands; this change does not resolve it.
