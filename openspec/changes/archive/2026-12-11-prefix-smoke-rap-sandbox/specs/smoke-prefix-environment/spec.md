# Spec Delta

## RENAMED Requirements

- FROM: `### Requirement: Prefix sandboxes are on during emerges`
- TO: `### Requirement: Prefix sandboxes during emerges`

## MODIFIED Requirements

### Requirement: Prefix sandboxes during emerges

Both emerge steps of a prefix run SHALL execute with `network-sandbox`, `ipc-sandbox`, and `pid-sandbox` in effect, and with Portage's `sandbox` feature turned off, as in a stock RAP Gentoo Prefix. The run's Portage configuration SHALL turn `sandbox` off explicitly, so it stays off whatever the prefix image's own configuration sets. `userpriv` and `usersandbox` do not apply to an unprivileged prefix owner and SHALL NOT be required. `smoke` SHALL NOT disable a required sandbox for any package.

#### Scenario: Build phase has no network in prefix

- **WHEN** the `src_compile` phase of a prefix run tries to open a connection to the internet
- **THEN** the connection fails

#### Scenario: No sandbox preload in prefix

- **WHEN** a host program, such as the host's `/usr/bin/env` reached through a `#!/usr/bin/env` line, runs during a prefix emerge
- **THEN** it prints no `ld.so` warning about `libsandbox.so` from `LD_PRELOAD`

#### Scenario: Strict stderr check in a Gentoo dependency

- **WHEN** a prefix run of `dev-util/cargo-update` needs `gnome-base/librsvg` from the Gentoo tree, whose configure fails on any stderr from its rustc query
- **THEN** librsvg configures and builds without an overlay copy or a patch
