# Schedule package steps and separate tool parallelism

## Why

Lowering package concurrency to fit staging space currently slows every build and pack. A single global smoke lane also prevents independent packages from using spare capacity, while a gate and a pack can overlap even at one job.

## What Changes

- **BREAKING**: Cut over immediately to command-specific `--jobs`, `--make-jobs`, and `--xz-threads`. Reject explicitly inapplicable flags. Document the new defaults and script examples.
- Schedule ready update steps against one shared slot count from planning through the final push. Charge active shared image builds once. Allow independent gates and standalone smoke packages to overlap while preserving version and lane order within a package.
- Retain startup disk preflight and reserve additional staging demand per device during mutation. Give known prerequisites priority when space is tight and diagnose unrecoverable stalls.
- Expose resolved settings, waits and smoke storage observations. Verify defaults with successful end-to-end updates.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `cli-concurrency`, `cli-help`: flag applicability, resolution and shared execution limits.
- `smoke-command`, `update-smoke-gate`, `ensure-materialize-image`: cross-package execution and shared setup.
- `portage-build-parallelism`, `md5-cache`: runtime build workers and cache generator jobs.
- `hermetic-asset-materialize`, `go-vendor-assets`, `npm-deps-assets`, `bun-deps-assets`, `cargo-crates-assets`, `sbcl-deps-assets`: propagate the compression setting to packers.
- `disk-space-preflight`, `cli-activity`, `run-metrics`: account for retained files and explain scheduling decisions.
- `project-docs`: describe the immediate cutover and resource limits.

## Impact

Changes the CLI parser and runtime configuration, update apply and push dispatch, smoke sessions, container setup, disk admission, metrics, tests and operator documentation. Existing scripts using parallelism flags pick up the new behavior immediately.

## Non-goals

No parallel versions or lanes of one package, second compressor, CPU quota enforcement, automatic eviction, runtime smoke disk guarantee, or change to signature, publication, dependency or archive integrity rules.
