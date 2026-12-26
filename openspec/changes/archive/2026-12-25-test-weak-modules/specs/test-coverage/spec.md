# Spec Delta

## MODIFIED Requirements

### Requirement: Suite exercises required product surfaces

The test suite SHALL exercise product code (not local reimplementations) under Unit and/or Integration isolation as defined by this capability, using fakes or injectable runners so the coverage gate does not require live network, interactive pinentry, or host package-manager binaries for success. Coverage SHALL include at least:

1. **Pure and CLI** — option resolution, work-command parse edges (including `github-token` and `--force`), preflight pure helpers, version-tag and SSH-identity pure helpers, config load error messaging and path selection, overlay validation failures, GitHub token resolution edges (envelope vs plaintext vs env, env warnings, decrypt when live `api.github.com` work is required, skip-decrypt when this run will not call GitHub), `github.com` origin owner/repo parse, `mndz1.` envelope detect/round-trip with a test wrapping password, GitHub HTTP error formatting (status, JSON message, rate-limit headers), rate-limit/401 classification, and technique/ecosystem/package-key pure helpers; logging bootstrap construction for controlled verbosity and color.
2. **Ecosystem builders** — pure helpers and builder entry points for npm, bun, cargo, Sbcl, Uv, and Pdm (and Go vendor as product exposes them) with at least one successful path over fakes and one controlled failure path per ecosystem; equal treatment across those ecosystems. For Uv and Pdm: the exact command lines and the files in the finished tarball on success, and the failure of each external step.
3. **Check and plan** — product Check and Deps.Plan pipelines for DepsAndAssets ecosystems Go, Npm, Bun, and Cargo, and Deps.Plan pipelines for Uv and Pdm at the repository root and in a lock subdirectory, with injectable fetchers/plan ops; at least one multi-package or multi-phase workflow under Integration; GitHub health skip on valid check-cache hits; command abort on fake rate-limit/401 including completed `outdated` stdout then exit `1`.
4. **Materialize and apply** — materialize/deps-and-assets apply paths for npm, bun, and cargo (and Go where residual gaps exist), including a reuse path when the product defines one; the full path for Uv and Pdm, including a plan that lacks the Python slot or the git tag; multi-package apply orchestration under Integration with jobs=1 and jobs greater than 1; content-fix check paths for Go, Npm, Bun, and Cargo on controlled temporary trees.
5. **Process adapters and HTTP** — production process adapters for ecosystem builders, for the Portage tools container (`ebuild … manifest`, `egencache`), and for managed Gentoo tree sync (`git` clone and fetch, `gpg` verify and key refresh, binhost `Packages` header, registry digest) via injectable command and HTTP fakes; GitHub, npm registry, and go.mod-at-tag HTTP client paths with fake HTTP responses, including `github-token` setter probe paths (assets repo GET, empty origin `POST /releases` 422 vs 403, extra owned-repo names that MUST NOT fail the probe), GitMv `/releases/latest` 403 that MUST NOT fall back to `/tags`, Statuspage `summary.json` and `GET /rate_limit` health fakes (remaining 0, 401, component outage, Statuspage fetch failure), and the `api.github.com` latch, without live GitHub or live Statuspage.
6. **Agent edges** — SSH agent session lifecycle and GPG readiness process edges via injectable fakes without requiring an interactive TTY or pinentry UI for the coverage gate.
7. **Smoke** — run planning from controlled temporary trees (lanes served, distinct ceilings, no-lane and keyword-skip cases), runtime floor readers for each DepsAndAssets ecosystem, the smoke image recipe and build decision, the tree snapshot and smoke container process adapters (create, exec, network attach and detach, removal, leftover sweep), and the check interpreter (expectations, timeouts, network declaration, result lines), all via injectable command fakes without a Docker daemon; and a check that the smoke definitions cover exactly the packages with a hardcoded update policy.

#### Scenario: Coverage entrypoint runs required surface categories

- **WHEN** the coverage entrypoint completes successfully
- **THEN** Unit and Integration suites have executed product paths spanning pure/CLI, ecosystem builders, check/plan, materialize/apply, process/HTTP adapters, agent edges, and smoke as listed above

#### Scenario: Smoke tests need no Docker daemon

- **WHEN** the smoke tests run in the quality gate on a host without Docker
- **THEN** they pass using injected command fakes

#### Scenario: No live network for the coverage gate

- **WHEN** coverage-oriented suite tests for builders, plan/check, materialize, HTTP clients, token probe, GitHub health, and agents run in the quality gate
- **THEN** they complete without calling public registries, live GitHub APIs, live Statuspage, the Gentoo git mirror, Gentoo keyservers or binhost, or interactive pinentry for success

## ADDED Requirements

### Requirement: The suite does not depend on free disk space

The result of the test suite SHALL NOT depend on how much space is free on the temp filesystem, as long as the files that the tests write fit. A test of a free-space refusal SHALL use an injected measurement.

#### Scenario: Small temp filesystem

- **WHEN** the suite runs with less space free on the temp filesystem than any deps builder needs
- **THEN** every test passes that passes with plenty of free space

#### Scenario: Builder refuses for lack of space

- **WHEN** a test gives a deps builder an injected measurement below what the build still needs after the clone
- **THEN** the builder fails with the free-space error and runs no later step, however much space the host has

### Requirement: Stand-ins for tool output are captured from the tool

A committed fixture that stands for the output of uv or pdm, or for a response of the PyPI API, SHALL be captured from that source. It MAY be trimmed. Its directory SHALL state the version of the tool or the address of the response, the command, and what was trimmed.

#### Scenario: Contributor needs a new lock form

- **WHEN** a contributor adds a test for a form of `uv.lock` that no fixture has
- **THEN** the fixture notes tell them which uv version and command produced the existing files, so that they can capture the new one the same way
