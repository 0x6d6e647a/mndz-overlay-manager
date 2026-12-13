# Proposal

## Why

Long `update` runs ask for the GPG passphrase again partway through. The session agent's cache expires 8 hours after unlock (`max-cache-ttl 28800`), and runs of 8.6, 16.4 and 19.8 hours each prompted again at the first signed commit after every 8-hour mark. Those prompts then waited 20 to 82 minutes for an operator who had walked away, and every signed commit queued behind them.

The same investigation found that both session agents can outlive the run with the secret still loaded. Three ways of ending the process leave the GPG agent with the passphrase cached and the SSH agent with the key loaded:
- closing the terminal (SIGHUP to the process group);
- SIGKILL of the whole process group;
- `pkill -9 mndz-overlay-manager`, which also matches the supervisor.

The existing scenarios "Killed parent does not leave the agent" and "Killed process does not leave the owned agent" therefore do not hold. Closing the terminal also kills `update` before it holds the units in flight.

## What Changes

- The GPG session agent keeps an unlocked passphrase for the whole run: both cache limits become 2147483647 seconds, the largest value gpg-agent handles. The value is fixed, not configurable.
- The GPG session agent ends with the run however the process ends. The program starts the agent explicitly, watching its supervisor (`gpg-agent --daemon -- <supervisor>`), and the supervisor runs in its own session. Killing the program, closing its terminal, killing its process group, or killing it together with the supervisor all stop the agent within seconds.
- The owned SSH agent works the same way: `ssh-agent -- <supervisor>`, with the supervisor in its own session. The supervisor reports the agent's pid and socket on its ready line instead of the program parsing `ssh-agent -s` output. The key is still added with no lifetime limit.
- `update` treats a terminal hangup like SIGTERM while it applies packages: units in flight are held with reason `interrupted`, the session agents stop, the exit status is 130, and run metrics record outcome `interrupted`. A run started under `nohup` keeps running. After a hangup, terminal output goes to `hangup.log` in the run's metrics directory, and the activity panel stops drawing.
- A GPG passphrase prompt that opens after package work has started alerts the operator: a terminal bell, plus a desktop notification when one can be shown. The alert repeats every 5 minutes until the prompt is answered, and each notification replaces the previous one. The prompt at the start of the run does not alert.
- The README gets one section on the GPG and SSH session agents: one prompt per run, lifetime, cleanup, `nohup`, and mid-run alerts.

## Non-goals

- Interrupt, termination or hangup handling for commands and phases other than `update`'s package work (`gencache`, `smoke`, `outdated`, `eclean`, `update`'s plan phase). That is handed off in the wiki (`handoffs/signal-interrupt-other-commands-handoff.typ`).
- A config key or flag for the cache lifetime.
- Changes to the desktop GPG or SSH agents, or to the SSH path that reuses an agent which already holds the configured key.
- Alerts for the prompts at the start of a run, and unattended unlock without a terminal.
- Moving commit points, or changing which units sign and when.

## Capabilities

### New Capabilities

- `signal-handling`: how the program responds to a terminal hangup: which work it stops, how `nohup` is respected, and where output goes after the terminal is gone.

### Modified Capabilities

- `gpg-sign-readiness`: the passphrase stays cached for the whole run; the session agent ends with the process in every kill case; prompts after package work has started alert the operator.
- `ssh-agent-session`: the owned agent ends with the process in every kill case; the key has no lifetime limit.
- `held-units`: a terminal hangup during package work holds units like an interrupt, unless hangups are ignored.
- `run-metrics`: a run stopped by a hangup writes `run_end` with outcome `interrupted`.
- `cli-activity`: the activity panel stops drawing after a terminal hangup.
- `project-docs`: `README.md` documents the session agents.

## Impact

- `src/Update/GpgAgent.hs`: session `gpg-agent.conf` values, the supervisor spawn (through `gpg-agent --daemon`, in its own session), and the mid-run alert around unlock.
- `src/Update/SshAgent.hs`: agent start in command mode, the supervisor's ready line carrying the pid and socket, and the supervisor in its own session. `ssh-agent -s` output parsing goes away.
- `src/Update/Spine.hs`: `termAsInterrupt` also handles SIGHUP, unless SIGHUP was ignored at startup, and redirects output after a hangup.
- `src/CLI/Progress.hs`: the panel stops after a hangup and tolerates a failed terminal write.
- Metrics run directory: a new `hangup.log` file when a run is stopped by a hangup.
- Tests: `test/Test/Gpg.hs` and the SSH agent tests (supervisor and agent kill behavior with a real secret), plus hangup handling.
- `README.md`: a new session-agent section.
- Runtime: `notify-send` (libnotify) is used when present and is not required. No new required host tools.
