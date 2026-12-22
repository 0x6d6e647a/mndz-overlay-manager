# Spec Delta

## ADDED Requirements

### Requirement: claude-code-bin smoke runs with verification and the CPU baseline

The `dev-util/claude-code-bin` definition SHALL set `package.use` for `dev-util/claude-code-bin` to `verify-sig` plus `cpu_flags_x86_popcnt`, `cpu_flags_x86_sse3`, `cpu_flags_x86_ssse3`, `cpu_flags_x86_sse4_1` and `cpu_flags_x86_sse4_2`, so every run verifies the signed checksums of the exact downloads it installs. Other USE flags SHALL stay at their defaults.

#### Scenario: Tampered download in a gate

- **WHEN** an `update` gate for `dev-util/claude-code-bin` installs a download whose hash differs from the signed manifest
- **THEN** the run fails at stage `build`

### Requirement: claude-code-bin smoke proves the update guards

The definition SHALL include offline checks: `version`, whose first line is `{PV} (Claude Code)`; `doctor`, where `claude doctor` exits `0` and reports `Auto-updates: disabled (set by env: DISABLE_UPDATES)` and `No installation issues found.`; and `update-guard`, where `claude update` exits `0`, reports that updates are disabled by the administrator, and leaves no `~/.local/bin/claude` or `~/.local/share/claude`.

#### Scenario: Native and prefix runs

- **WHEN** a native or prefix run tests `dev-util/claude-code-bin`
- **THEN** `version`, `doctor` and `update-guard` pass

#### Scenario: Prefix wrapper missing a variable

- **WHEN** a prefix install's wrapper does not export `DISABLE_UPDATES`
- **THEN** `doctor` and `update-guard` fail
- **AND** `version` is unaffected

### Requirement: claude-code-bin smoke proves the binary and its loader

The definition SHALL include an offline `loads` check that runs the installed binary with the dynamic loader in trace mode and passes only when it exits `0` with no missing library. In a native run, the binary is `/usr/bin/claude` and `/usr/libexec/claude-code-bin` SHALL NOT exist. In a prefix run, the binary is `${EPREFIX}/usr/libexec/claude-code-bin/claude`, its loader SHALL be under `${EPREFIX}`, and `${EPREFIX}/usr/bin/claude` SHALL NOT be an ELF file.

#### Scenario: Host loader in a prefix

- **WHEN** a prefix install's binary still names the host's loader
- **THEN** `loads` fails

#### Scenario: Native layout

- **WHEN** a native run finds the wrapper layout under `/usr/libexec/claude-code-bin`
- **THEN** `loads` fails

### Requirement: claude-code-bin smoke proves the system ripgrep

The definition SHALL include an offline `search` check that passes only when the `Search:` line of `claude doctor` names `${EPREFIX}/usr/bin/rg` and not `bundled`.

#### Scenario: Bundled search in use

- **WHEN** the installed settings do not turn the bundled ripgrep off
- **THEN** `doctor` reports `Search:` with `bundled` and `search` fails

### Requirement: claude-code-bin smoke proves the key is current

The definition SHALL include a `key-current` check that declares network, downloads `https://downloads.claude.ai/keys/claude-code.asc`, and passes only when its size and SHA-512 equal the Manifest `DIST` record of the installed `sec-keys/openpgp-keys-anthropic-claude-code` version. On a mismatch it SHALL fail and name that package as the one to bump.

#### Scenario: Anthropic changes the key file

- **WHEN** the published key file differs from the key package's Manifest record
- **THEN** `key-current` fails naming `sec-keys/openpgp-keys-anthropic-claude-code`
- **AND** the other checks are unaffected

#### Scenario: Key unchanged

- **WHEN** the published key file matches the Manifest record
- **THEN** `key-current` passes

### Requirement: Anthropic key package smoke proves the fingerprint

The `sec-keys/openpgp-keys-anthropic-claude-code` definition SHALL install `app-crypt/gnupg` as an extra atom and SHALL include an offline `fingerprint` check that passes only when `${EPREFIX}/usr/share/openpgp-keys/anthropic-claude-code.asc` holds exactly one primary key, `31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE`.

#### Scenario: Installed key

- **WHEN** the key package is tested in a native or prefix run
- **THEN** `fingerprint` passes

### Requirement: claude-agent-acp smoke proves the CLI it drives

The `dev-util/claude-agent-acp` definition SHALL set the x86-64-v2 `package.use` flags for `dev-util/claude-code-bin`, SHALL install `dev-debug/strace` as an extra atom, and SHALL include an offline `acp-session` check. That check sends `initialize` and `session/new` with a placeholder API key and passes only when both get a result and the trace shows `${EPREFIX}/usr/bin/claude` was executed.

#### Scenario: Default provider

- **WHEN** `dev-util/claude-agent-acp` is tested with `dev-util/claude-code-bin` installed
- **THEN** `acp-session` gets both results and the trace executes `${EPREFIX}/usr/bin/claude`

#### Scenario: Adapter uses its bundled CLI

- **WHEN** the adapter starts a CLI other than `${EPREFIX}/usr/bin/claude`
- **THEN** `acp-session` fails even if both results arrive

### Requirement: claude-agent-acp smoke proves the fallback provider

The definition SHALL include an offline `acp-fallback` check that repeats the session inside a user and mount namespace. In it, `${EPREFIX}/usr/bin/claude` is not executable and the installed `${EPREFIX}/usr/bin/claude` is mounted at `${EPREFIX}/opt/bin/claude`. The check passes only when both results arrive, the trace executes `${EPREFIX}/opt/bin/claude`, and the trace never executes `${EPREFIX}/usr/bin/claude`.

#### Scenario: Wrapper falls back

- **WHEN** the wrapper finds `${EPREFIX}/usr/bin/claude` not executable
- **THEN** it starts `${EPREFIX}/opt/bin/claude` and `acp-fallback` passes

#### Scenario: Unprivileged check user

- **WHEN** `acp-fallback` runs
- **THEN** it creates the namespace as the non-root check user, without root or `SYS_ADMIN` in the container's initial namespace
