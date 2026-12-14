# Design

## Context

See proposal.md for the observed backlog. In CLI.Jobs, withPackPool currently moves a running job to PackQueue and asks awaitGrant for both resources. Only Running counts toward capacity. The generic priority queue can therefore replace a prepared unit with another job before compression starts. Update.Apply.Materialize keeps the Docker session open around materializeDistfiles, including Update.Pack.XzTar. A second session would add startup and state transfer without solving the scheduling issue.

## Goals / Non-Goals

**Goals**

Make the job lifetime cover the live package session, keep the single compressor available to its oldest requester and make both grants observable independently. Enforce the bound without depending on metrics.

**Non-Goals**

Leave gate prerequisites, disk admission, provider priority for new jobs, stop escalation, standalone smoke and the independent pack semaphore outside update unchanged. Keep one DepsAndAssets session per full-path unit and preserve xz settings.

## Decisions

### Separate compressor ownership from job admission

Represent a compression waiter as a job holder with a FIFO ticket and the existing crates indicator. In the same scheduler transaction, claim a free compressor if no older request exists, otherwise register a waiter. Claiming compression changes only the pack count. Never require a free job for an existing holder, even when every job is occupied. Keep the existing ordinary admission path for callers without a job. Preserve package exclusion and the normal priority and age rules for job admission.

On release let only the oldest remaining ticket acquire the compressor, including when a new request races that handoff. Each subsequent archive requests a fresh turn. Mask registration and cleanup, allow interruption while blocked and during the command, and remove a cancelled ticket or release ownership in a finalizer. Return the holder to ordinary execution for follow-up and teardown. A priority boost in the general queue would still release the job and let another container start.

### Keep the combined limit tied to jobs

Audit both session brackets in Update.Process.Docker and Smoke.Container. Start only under a job, allow at most one live package container per job and complete teardown before yielding or reusing it. Keep ordinary slot-releasing waits outside live sessions. If removal fails and a container may still run, preserve its capacity reservation or stop further package admission through existing failure handling. Never infer a free slot solely from a failed removal attempt. Respect explicit shutdown cleanup bypass without starting new work. This avoids a second independently blocking admission queue.

### Derive progress from one snapshot

Count executing, packing and compression-waiting jobs once each. Count only the pack owner toward pack. Render waiters through AwaitPack or AwaitCrates, retaining the version, elapsed wait and resumable counters. Preserve folding and stop/hold precedence. Replace the obsolete README example of a large pack queue behind two active smoke jobs.

### Extend recorded updates additively

Use existing schema 2 samples with package_containers_live and package_containers_peak. Track successful starts and confirmed exits/removals in one per-run counter shared across both session types. Update the high-water mark on transitions so short sessions are visible. Balance partial startup failures and avoid double decrement. Omit tools and builder sessions.

Retain slot.wait kind pack, capacity 1 and elapsed time. Attach immediate or contended admission from the scheduler decision, independent of elapsed time. Associate the current materialize session with its pack requests and read cgroup v2 memory.current via Metrics.Container at contention entry and exit, including interruption when possible. Record container identity and optional wait_start_memory_bytes and wait_end_memory_bytes on the span. Missing fields mean unavailable. Keep memory.peak separate. Perform reads outside scheduler transactions, skip them with metrics disabled, and isolate telemetry errors from command results. Boundary samples avoid continuous polling and cannot establish memory use throughout a wait.

## Risks / Trade-offs

- [Reduced overlap] → A waiting job delays unrelated work. Compare queue times, occupancy and elapsed time on similar workloads without assuming a speedup.
- [Deadlock or stranded ticket] → Exercise full-capacity handoff, single-job execution, cancellation at the head and failed compression using controlled barriers.
- [Misleading utilization] → Test folded and visible rows against the same grant snapshot and verify peak counts across short overlaps.

## Migration Plan

Ship scheduler, presentation, metrics and documentation together. Existing runs and settings require no conversion. Readers should tolerate absent fields in older logs. Roll back together for subsequent runs if admission or cleanup regresses.
