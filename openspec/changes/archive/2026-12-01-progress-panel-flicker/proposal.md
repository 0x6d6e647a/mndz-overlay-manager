# Proposal

## Why

When the manager runs in a Ghostty window with the tmux pane focused, the multi-progress panel visibly flickers. Two causes in the in-place redraw were confirmed:

- stderr is unbuffered, so GHC's `hPutStr` writes one character per `write(2)`. A frame of a few hundred characters reaches the pty as hundreds of tiny writes, 12.5 times a second, so tmux and the outer terminal can render a half-drawn frame. A throwaway `strace` run showed 150 characters producing 150 writes.
- The real cursor is never hidden. Every redraw moves it to the panel top, down each row and back, so in a focused pane (where tmux forwards the cursor and Ghostty draws it solid) it visibly jumps across the panel.

## What Changes

- Each panel frame (multi-progress and sequential step bar) is delivered to stderr as a single write, built as UTF-8 bytes, without changing the handle's buffering mode.
- Each frame is bracketed by synchronized-update markers so terminals that support them present the frame atomically; terminals that do not ignore them.
- The cursor is hidden at the start of every frame and shown again whenever the panel clears (phase end, pause for interactive UI, teardown), with an additional unconditional restore on the exception teardown path so an abnormal exit cannot leave it hidden.
- A delta to `cli-activity` records the observable contract: atomic frame delivery, cursor hidden while a panel is live and visible whenever the panel is cleared.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `cli-activity`: adds a requirement for flicker-free panel frames (single-write frames, synchronized update, cursor visibility lifecycle across redraw, pause, clear and teardown).

## Non-goals

- No change to frame content, layout, spinner cadence (80 ms), colours, or what the panel shows.
- No change to indicator enablement (TTY and `--no-progress` gating), stdout cleanliness, or log holding.
- No global stderr buffering change and no change to any non-panel stderr writer.
- No handling of SIGKILL or terminal-gone SIGHUP, which cannot restore the cursor; SIGINT and SIGTERM already unwind through the panel teardown.
- No new dependencies (`bytestring` and `text` are already in the cabal file) and no change to `exposed-modules`.

## Impact

- Code: `drawFrame` and `clearLines` in `src/CLI/Progress.hs`, shared by the multi-progress panel and the step-bar panel; the panel `finally` teardown path.
- Spec: `openspec/specs/cli-activity/spec.md` via a delta.
- Tests: new coverage for frame bytes (single write, sync markers, hide at frame start, show at clear) since no test currently exercises `drawFrame` or `clearLines` directly.
- Docs: README and CONTRIBUTING need no change unless they describe terminal output; to be confirmed against `project-docs` during implementation.
