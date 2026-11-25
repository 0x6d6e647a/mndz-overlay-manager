# Tasks

## 1. Shared Waves fixture

- [x] 1.1 Extend the node-gyp bootstrap setup in `test/Test/Waves.hs` with a genuine full-path npm package B, a reuse-path staging holder A, and an independent package. Verify with an ample-space focused run that A's updated md5-cache dependency registers the wait through the real gate scheduler, A retains staging in the run workspace, and B starts only after final ensure. Assert that all packages complete successfully.
- [x] 1.2 Wire the constrained probe to the gate registration and bootstrap handshake. Verify that preflight passes with ample space and node-gyp's start request sees the scenario's configured budget only after A has staged and registered its wait. Bound each run with a timeout and use explicit synchronization throughout.

## 2. Stall and recovery

- [x] 2.1 Exercise the stall with insufficient space and no eligible releaser. Verify that node-gyp and B settle as failures, the independent package completes, and the diagnostic identifies node-gyp, the image, B, and A in order. Check the filesystem and reported free, outstanding, additional, and retained bytes, including A's measured bytes, using assertions tolerant of incidental wording.
- [x] 2.2 Exercise recovery with an active unit that can release enough space. Verify that node-gyp encounters the shortage and yields its slot, resumes after that unit cleans up, and finishes before final ensure releases B. Verify the successful package outcomes.
- [x] 2.3 Run the three cases with `just test <pattern>`, then run `just check`. Use `just coverage <pattern>` to diagnose any failure in the coverage-dev test step. If a fixture requires a production seam, stop and document the observed blocker and required seam.
