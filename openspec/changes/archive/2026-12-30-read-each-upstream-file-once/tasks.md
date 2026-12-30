# Tasks

## 1. Before the work

- [x] 1.1 Confirm that `set-ebuild-architectures` is committed and that no other session or `update` is building in `dist/`. Verify that `git status --short` shows nothing but this change's folder, and that `git diff ba497af -- src/Update/UpstreamFile.hs` is empty. If the file has changed, check the design against it first.

## 2. Tests that show the problem (D4)

- [x] 2.1 Make `fakeGitHub` in `test/Test/HttpFake.hs` collect its URLs with `atomicModifyIORef'`. Verify that the existing tests that use it still pass.
- [x] 2.2 Add the test of a second reader that waits, and let "Two Readers At Once" also expect 20 requests. Verify that the new test fails on the unchanged reader in 20 of 20 runs, with two requests instead of one.
- [x] 2.3 Add the test of an asking reader that is cancelled while another one waits, with a time limit. Verify that it passes on the unchanged reader.

## 3. One reader for each file (D1, D2, D3)

- [x] 3.1 Change `ufResults` and `fetchFileAtTag` as in D1 and remove `remember`. Update the comments: what `ufResults` holds, and that a reader must not read a second file while it holds a lock. Verify that `just test UpstreamFile` passes, with the tests of group 2.
- [x] 3.2 Break the lock on purpose, so that a cancelled reader does not release it, and verify that the test from 2.3 fails. Undo it.
- [x] 3.3 Run the `UpstreamFile` tests at least 500 times with the built test program, a few at a time and on a busy machine. Verify that none fails.

## 4. Quality gate

- [x] 4.1 Run `openspec validate read-each-upstream-file-once --strict` and `just check`. Verify that both pass, without a new exception for stan, weeder, coverage or compiler warnings.

## Workflow follow-up

- Archive the change. It has no specs to merge.
- Look at the caches in front of the file reader in a separate session (`withGoModCache` and the Bun and Cargo memos).
