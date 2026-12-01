# Design

## Context

Both panels (`withMultiProgressRaw`, `withStepProgressRaw`) redraw every 80 ms through `drawPanel`, which calls `pioDrawFrame` (`drawFrame`) and, on pause, clear and teardown, `pioClearLines` (`clearLines`). Both live in `src/CLI/Progress.hs` and are the only writers of panel bytes. Frame layout is already pure: `planDraw` computes cursor-up distance, content lines and clear-extra, and existing tests cover it. Only the byte emission is impure and untested.

Observed: stderr is unbuffered, so `hPutStr` degrades to `hPutChars`, one `write(2)` per character. There is no cursor hiding and no synchronized update. See proposal.md - Why.

Existing teardown already routes every handover through `clearPanel` -> `clearLines`: `pausePanel` (GPG and SSH prompts), loop `cleanup`, and the host `finally` (`reapPanel`). SIGTERM is mapped to `UserInterrupt` in `termAsInterrupt`, so signal exits take the same `finally` path.

## Goals / Non-Goals

**Goals:**
- One `write(2)` per redraw and per clear.
- Cursor hidden while a panel draws; shown on every clear, pause and teardown, including exception paths.
- Frames presented atomically where the terminal supports synchronized updates.
- Keep `planDraw` and the `PanelIO` seam unchanged so existing tests and failure-injection tests keep working.

**Non-Goals:**
- No change to `PanelIO`'s shape beyond what the byte path needs; no new `exposed-modules`.
- No change to rendering, layout, cadence, or log holding.
- No signal-handler work; existing unwinding is relied on.

## Decisions

**D1. Single write by encoding to bytes, not by changing buffering (Q2 B).** Build the frame as a `String`, encode with `Data.Text.Encoding.encodeUtf8 . T.pack`, and emit with `Data.ByteString.hPut` (which uses `hPutBuf`, one write on an unbuffered handle). Alternatives: temporary `BlockBuffering` around the panel (delays any other stderr write during the panel, risks leaking the mode if restore is missed) and global block buffering (reorders all diagnostics, risks loss on abnormal exit). Trade-off: output is always UTF-8 regardless of locale; the spinner already uses Braille glyphs, so a non-UTF-8 locale was already unreliable.

**D2. Pure byte builders.** Introduce pure functions that return the full byte sequence for a draw and for a clear (for example `frameBytes :: DrawPlan -> String` and `clearBytes :: Int -> String`), exported in the existing "for tests" block alongside `planDraw`. `drawFrame` and `clearLines` become thin wrappers that encode and `hPut` once, then `hFlush`. This makes single-write structure, markers and cursor sequences assertable without a TTY.

**D3. Synchronized update around every frame (Q1 C).** Frame bytes are `ESC[?2026h` ... `ESC[?2026l`. The clear sequence is wrapped the same way. tmux 3.8 and Ghostty support it; others ignore unknown private modes. Alternative of omitting it (Q1 B) was passed over because it is cheap once the frame is a single buffer.

**D4. Stateless cursor lifecycle (Q3 C).** Each draw frame starts with `ESC[?25l` inside the synchronized block. `clearLines` ends with `ESC[?25h` and emits it unconditionally, even when the owned height is 0, because a prior frame may have hidden the cursor and then shrunk to empty. The panel `finally` paths (loop `cleanup` and the host `finally` after `reapPanel`) additionally ensure the show sequence once, so a cancelled panel worker that never reached `cleanup` still restores the cursor. Alternatives: explicit hide-at-start and show-at-end in panel state (extra state, pause/resume must toggle by hand) and no redundant restore (a cancelled worker could leave the cursor hidden). Cost: about 6 extra bytes per frame and a possible brief visible cursor between a clear and the next draw.

**D5. Empty-frame path.** `drawFrame` with no content lines already delegates to `clearLines`; it keeps doing so, and therefore shows the cursor.

## Risks / Trade-offs

- [Cursor left hidden after abnormal exit] -> restore in `clearLines` (unconditional), in the panel `finally`, and in the host `finally`; SIGKILL cannot be handled and is out of scope.
- [Cancelled panel worker skips its own cleanup] -> host `finally` after `reapPanel` writes the show sequence once, under the draw lock with a bounded attempt, ignoring write failure since chrome is best-effort.
- [Locale not UTF-8] -> output is UTF-8 by design; `withoutColor`/width logic already assumes wide glyph handling.
- [Test environments capture stderr in a file] -> tests inject `PanelIO` or a handle to a temp file; assert on bytes returned by the pure builders and, for the single-write claim, on one `hPut` call via the builders' output being one string.
- [tmux/terminal visually unchanged] -> manual check in Ghostty under tmux with a focused pane, recorded in tasks; the automated proof is structural (one write, markers, cursor sequences).
