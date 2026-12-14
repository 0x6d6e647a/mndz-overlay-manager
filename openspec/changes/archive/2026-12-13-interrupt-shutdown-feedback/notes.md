# Implementation Notes

## Manual check (task 6.3)

Run by the operator on 2026-12-13 with the release binary, in a throwaway terminal, on an `update` with at least two packages needing work. All four cases behaved as expected:

- One Ctrl-C during gating: the stop notice was printed and the panel switched to its stopping state. Rows were held, the exit status was 130, and `run_end` had `shutdown` `complete`.
- Two quick Ctrl-Cs: units were held, the overlay matched `HEAD`, and `shutdown` was `skipped-cleanup`.
- Three Ctrl-Cs: the program exited within a second, `run_end` had `shutdown` `abandoned`, and the next run's dirty preflight named any package left dirty.
- One `kill -TERM` from another terminal: same result as one Ctrl-C.

## Gates

`just check` was green before the manual check: build, ormolu, coverage tests (1532), hlint, stan and weeder. No weeder roots or stan excludes were added.
