# Design

## Context

See `proposal.md` for the motivation. This describes `src/Update/UpstreamFile.hs` as of `ba497af`.

`fetchFileAtTag` looks for a file in the results of the run (`ufResults`), then in the store on disk, then asks GitHub. After a download it calls `writeStoredFile` first and `remember` second. `remember` keeps the first result for a file and records only that one.

The wrong metrics come from this order of steps:

```
reader A                          reader B
no result yet                     no result yet
request the file
write it to the store
                                  find it in the store
                                  remember it, count it as reused
remember: too late, no event
```

This was reproduced with a copy of the built library, 80 reads of 20 files per round, on a busy machine with 4 capabilities:

| Design | Rounds with wrong metrics | Rounds with a repeated request |
|---|---|---|
| Today | 12 of 1844 | 1367 |
| `remember` before `writeStoredFile` | 0 of 1709 | 1582 |
| One reader for each file | 0 of 1787 | 0 |

A model of every interleaving of two and of three readers, with good, missing, failed and refused answers, gave the same picture.

Recorded runs show no trace of the bug: 25 runs with these counters have no repeated event, and all 555 stored files have their `fetched` event.

## Goals / Non-Goals

**Goals:**

- One request, one event and one result for each file of a run, whatever the timing.
- No reader waits forever, also after an interrupt.
- Tests that fail on the old code every time.

**Non-Goals:**

- Exact metrics when one reader is cancelled while another one of the same file goes on. An interrupt cancels all of them.
- A general helper for this pattern. There is one user.

## Decisions

### D1: One lock for each file

`ufResults` holds an `MVar` for each file, empty of a result until the file was read:

```haskell
ufResults :: IORef (Map FileKey (MVar (Maybe UpstreamFile)))
```

`fetchFileAtTag` gets or creates the `MVar` of its file and does the whole read inside `modifyMVar`:

```haskell
  fresh <- newMVar Nothing
  result <- atomicModifyIORef' (ufResults files) $ \results ->
    let mine = Map.findWithDefault fresh key results in (Map.insert key mine results, mine)
  modifyMVar result $ \case
    Just file -> keep file
    Nothing -> do
      kept <- join <$> traverse (readStoredFile (ufStore files)) stored
      case kept of
        Just bytes -> mBump metrics reusedCounter 1 >> keep (body bytes)
        Nothing -> do
          fetched <- request ref (fromMaybe tag commit)
          case fetched of
            -- Nothing was requested, so there is nothing to record or to
            -- remember. The message stays as it is, because reports leave it out.
            Left (GitHubErrAborted err) -> pure (Nothing, FileFailed err)
            Left (GitHubErrHttp e) | gheStatus e == 404 -> record commit "missing" [] >> keep FileMissing
            Left err -> do
              let reason = formatGitHubGetError err
              record commit "failed" ["reason" .= reason]
              keep (FileFailed reason)
            Right received -> do
              let bytes = LBS.toStrict received
              for_ stored $ \file -> writeStoredFile (ufStore files) file bytes
              record commit "fetched" []
              mBump metrics fetchedCounter 1
              keep (body bytes)
  where
    keep file = pure (Just file, nameTag file)
```

`remember` goes away, and the module gets a few lines shorter. A prototype of this passed the existing tests of the module, except "Tag Moves After The Listing", which it could not run.

The lock belongs to one file, so readers of different files go on in parallel, as `go-tree-lanes` requires for `go.mod`. A reader never reads a second file while it holds a lock, and it already has its work slot when it starts to wait, so readers cannot block each other in a circle.

Alternatives:

- **Call `remember` before `writeStoredFile`.** About four lines, and the test would pass. But both readers still send a request, a failure can win over a good answer that was already downloaded, another command that stores the file in between still causes the wrong count, and an interrupt between the two steps leaves a file that is recorded as fetched but not stored.
- **Only loosen the test.** Leaves the bug for the first change that reads files in parallel.
- **One lock for all files.** Would make unrelated files wait for each other.

### D2: Store, then record, then remember

The order inside the lock stays: write the file to the store, then the event and the counter, then the result. `upstream-files` says that a file is stored as soon as it was fetched. The order no longer matters to other readers, because they wait for the lock.

### D3: What a waiting reader gets

| The first reader | The waiting reader |
|---|---|
| gets a file, a 404 or a failure | uses that result, with its own tag in the text of a failure |
| is refused by the GitHub latch | asks the latch itself and is refused too, without a request |
| is cancelled | reads the file itself |

Sharing a failure is not new: a failure already counts for the whole run. A waiting reader waits through the retries of the first one, at most as long as its own retries would take, and a failing host gets fewer requests. `modifyMVar` puts the old value back when the first reader is cancelled. With a rejected token, 16 simultaneous reads of 9 files sent up to 16 requests before and at most 9 with the prototype.

### D4: Tests that do not depend on luck

- **A second reader waits.** The fake GitHub holds the first request until the second reader has either sent its own request or is blocked on an `MVar`, which `GHC.Conc.threadStatus` tells. The test expects one request, one event and the same result twice. Today's code sent two requests in 200 of 200 rounds, the prototype one.
- **The asking reader is cancelled.** With the first request held, and the second reader started and waited for as above, the first reader is cancelled. The second one has to return the file within a time limit, and a third read must not send a request. Today's code passes this too. It protects the new lock: a lock that a cancelled reader does not release would hang here.
- **"Two Readers At Once"** stays as the test with many readers and also expects 20 requests.

`fakeGitHub` in `test/Test/HttpFake.hs` collects its URLs with `modifyIORef'`, which can lose one when two requests arrive together. It has to use `atomicModifyIORef'` before a test counts simultaneous requests.

A `Metrics` whose `mEvent` checks that the file is not stored yet would also fail on today's code every time. It checks the order of two steps, not what a run does, and would reject D2.

### D5: No spec text

The requirements already demand this behavior (see `proposal.md`). A sentence about concurrent readers would describe threads, not something an operator can see. The change therefore sets `skip_specs: true`.

## Risks / Trade-offs

- [A reader hangs while it holds the lock, and others wait for it] → The wait for an answer to start is limited (30 s by default in http-client), and so is the number of attempts. A download that stalls halfway has no limit, today as well. The others would run into the same slow host.
- [A later change reads a second file while it holds the lock of the first, and two readers block each other] → A comment at `ufResults` says that this is not allowed.
- [`threadStatus` could also report a reader as blocked for another reason] → Up to its request, the second reader needs no other lock that someone holds, because the first reader is held inside the fake client. On the old code the second reader reaches its own request, which the test counts.
- [One reader is cancelled after it stored the file and before it recorded it, while another goes on] → The file counts as reused. A real interrupt cancels every reader, so this is accepted.
