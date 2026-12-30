# Proposal

## Why

When two readers of one run want the same upstream file at the same time, both can request it, and the metrics can count a downloaded file as reused and write no `upstream_file` event for it. The test "Two Readers At Once" fails now and then because of this (13 of 1227 repeated runs).

No current command reads the same file twice at once: each GitHub repository belongs to one package, and a package handles its versions one after another. The bug would reach real runs as soon as two packages share a repository or versions are checked in parallel. Until then it costs failed gate runs.

## What Changes

- One reader at a time reads a given upstream file. Other readers of that file wait and use its result. Readers of different files do not wait for each other.
- A file that several readers want at once is requested once, recorded once and has one result.
- "Two Readers At Once" also checks the number of requests. Two new tests cover a second reader that waits and an asking reader that is cancelled.
- The fake GitHub of the tests counts requests correctly when they arrive at the same time.

Results, messages, exit statuses, stored files and the format of the metrics stay the same.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

None. The code does not keep requirements that already exist:

- `run-metrics`: each requested upstream file is written once as an event, and a file that a run uses several times counts once.
- `upstream-files`: a fetched file is read from the store when the same run needs it again, instead of being requested.

`go-tree-lanes` ("go.mod cache does not serialize unrelated fetches") also stays true, because only readers of the same file wait.

## Impact

- **Code:** `src/Update/UpstreamFile.hs`, inside `fetchFileAtTag`. Its exports do not change.
- **Tests:** `test/Test/UpstreamFile.hs` and `test/Test/HttpFake.hs`.
- **Documentation:** none. `README.md` already describes one event for each requested file.
- **Order of work:** `set-ebuild-architectures` also edits `test/Test/UpstreamFile.hs`, so it has to be committed first.

## Non-goals

- The caches in front of the file reader (`withGoModCache`, the Bun memo and the Cargo memos). They are a separate follow-up.
- Checking versions of a package in parallel.
- Sharing a download between two commands that run at the same time.
- Changing which results a run remembers. A failure still counts for the whole run.
