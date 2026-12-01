# Tasks

## 1. Pure frame and clear byte builders

- [x] 1.1 In `src/CLI/Progress.hs`, add pure builders for a draw frame and a clear sequence (frame: `ESC[?2026h`, `ESC[?25l`, existing `\r` / cursor-up / EL body from `planDraw`, `ESC[?2026l`; clear: sync-wrapped existing clear plus `ESC[?25h`, emitted even when the owned height is 0). Export them next to `planDraw` in the "for tests" block (no new exposed module). Verify `just build-release` compiles.
- [x] 1.2 Add unit tests in `test/Test/Progress.hs` for the builders: frame begins with sync-begin then hide, ends with sync-end, contains no show sequence; clear ends with show; clear with height 0 still shows; the frame body is byte-identical to the previous layout for the `planDraw` cases already covered (first, grow, same, shrink, empty). Verify with `just coverage Progress`.

## 2. Single-write emission

- [x] 2.1 Change `drawFrame` and `clearLines` to encode the builder output as UTF-8 and emit it with one `ByteString.hPut`, then `hFlush`; keep `planDraw` and the `PanelIO` signatures unchanged. Verify existing Progress tests still pass.
- [x] 2.2 Add a test that writes a multi-row frame to a temp-file handle opened with `NoBuffering` and asserts the file contains exactly the builder bytes; also run the throwaway `strace -e trace=write` check against a built binary or a small harness and confirm one write per frame (record the observed count in the task note).
  - Note: `strace -f -e trace=write` on the release test binary (`-p UTF-8`) showed one `write(2)` per call: a 62-byte frame and two 50-byte clears were 3 calls and 3 writes.

## 3. Cursor restore on teardown paths

- [x] 3.1 Ensure the panel `finally` in both hosts (`withMultiProgressRaw`, `withStepProgressRaw`) shows the cursor once after `reapPanel`, under the draw lock, ignoring write failure. Verify with a failure-injection test in `test/Test/Progress.hs` that a panel whose `pioDrawFrame` throws or whose worker is cancelled still ends with the show sequence written, and that the host still returns the body's result.
- [x] 3.2 Add a test that pause (`pauseActivePanel`) emits the show sequence and the next draw after resume hides it again. Verify the test passes.

## 4. Spec, docs and gates

- [x] 4.1 Merge the `cli-activity` delta into `openspec/specs/cli-activity/spec.md` (SoT scrub: no delta residue wording) and run `openspec validate progress-panel-flicker --strict`.
- [x] 4.2 Check README and CONTRIBUTING against the `project-docs` capability; update only if they describe terminal output or indicator behavior. Verify by grep that no stale statement remains.
- [x] 4.3 Run `just check` (includes `hk check`: build-release, hlint, stan, weeder, coverage) and confirm green; the gate must pass before marking tasks complete.
- [x] 4.4 Manual check in Ghostty under tmux with the pane focused: run `update` with indicators on across several concurrent packages and confirm no visible flicker or jumping cursor; also confirm the cursor is visible during a GPG or SSH prompt and after Ctrl-C.

## Workflow follow-up

- Archive the change after review and `just check` are green.
