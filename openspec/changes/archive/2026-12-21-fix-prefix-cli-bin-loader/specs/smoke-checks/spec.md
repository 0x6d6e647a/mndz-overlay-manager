# Spec Delta

## ADDED Requirements

### Requirement: deno-bin smoke runs code and builds completions

The `dev-lang/deno-bin` definition SHALL keep its `version` check and SHALL add an offline `eval` check that runs `deno eval` on a script printing `Deno.version.deno`, passing only when it exits `0` and prints the installed PV. Its runs SHALL enable `bash-completion` for `dev-lang/deno-bin`, so the build runs the binary.

#### Scenario: Patched binary runs real code

- **WHEN** `dev-lang/deno-bin` is tested and `deno` names a loader that can load it
- **THEN** the `eval` check passes in native and prefix runs

#### Scenario: Build-time run fails in a prefix

- **WHEN** a prefix build runs `deno completions` while `deno` still names the host's loader
- **THEN** the run fails before its checks, at the build stage

### Requirement: deno-bin smoke proves the update guards

The `dev-lang/deno-bin` definition SHALL include an offline `update-check` check that passes only when `DENO_NO_UPDATE_CHECK` is `1` in the check's environment, in native and prefix runs. It SHALL also include an offline `upgrade-guard` check that passes only when `${EPREFIX}/usr/bin/deno` has mode `555` in a prefix run and `755` in a native run.

#### Scenario: Native run

- **WHEN** a native run tests `dev-lang/deno-bin`
- **THEN** `update-check` passes when the env.d setting is installed
- **AND** `upgrade-guard` passes only when `/usr/bin/deno` has mode `755`

#### Scenario: Prefix binary left writable

- **WHEN** a prefix run finds `${EPREFIX}/usr/bin/deno` with mode `755`
- **THEN** the `upgrade-guard` check fails
- **AND** `version` and `eval` are unaffected

### Requirement: kiro-cli-bin smoke proves the runtime loads

The `dev-util/kiro-cli-bin` definition SHALL include an offline `runtime-loads` check that runs the installed runtime's `node` under `${EPREFIX}/usr/lib/kiro-cli` with the dynamic loader in trace mode. It SHALL pass only when exactly one runtime directory exists and the trace exits `0` reporting no missing library or symbol version.

#### Scenario: Patched runtime in a prefix

- **WHEN** a prefix install's runtime `node` names the prefix's loader
- **THEN** the `runtime-loads` check passes

#### Scenario: Host loader in a prefix

- **WHEN** a prefix install's runtime `node` still names the host's loader
- **THEN** the `runtime-loads` check fails, reporting `not found`
- **AND** the `version` check is unaffected

#### Scenario: No installed runtime

- **WHEN** no runtime directory exists under `${EPREFIX}/usr/lib/kiro-cli`
- **THEN** the `runtime-loads` check fails

### Requirement: kiro-cli-bin smoke proves V3 starts from the installed runtime

The `dev-util/kiro-cli-bin` definition SHALL include an offline `v3-acp` check, with a limit above 60 seconds, that sends `initialize` and `session/new` to `kiro-cli acp --agent-engine v3` with a placeholder API key and passes only when both get a result, whatever kiro-cli's exit status. A following `no-home` check SHALL pass only when the run left no `~/.local/share/kiro-cli/runtime` or `~/.local/share/kiro-cli/node`.

#### Scenario: V3 session in native and prefix runs

- **WHEN** `dev-util/kiro-cli-bin` is tested and its installed runtime can start the V3 engine
- **THEN** `v3-acp` receives a result for `session/new` and passes
- **AND** `no-home` passes

#### Scenario: Runtime unusable

- **WHEN** the V3 engine's `node` cannot start
- **THEN** `v3-acp` fails

#### Scenario: kiro-cli ignores the installed runtime

- **WHEN** kiro-cli extracts its runtime into the user's home during `v3-acp`
- **THEN** `no-home` fails

### Requirement: kiro-cli-bin smoke proves the prefix guards

The `dev-util/kiro-cli-bin` definition SHALL include an offline `auto-update` check that passes only when `KIRO_NO_AUTO_UPDATE` is `1` in a prefix run and unset in a native run. It SHALL also include an offline `runtime-lock` check that passes only when `${EPREFIX}/usr/lib/kiro-cli` and its runtime directory both have mode `555` in a prefix run and `755` in a native run.

#### Scenario: Prefix guards in place

- **WHEN** a prefix run tests a package that installs the env.d setting and locks its runtime
- **THEN** `auto-update` and `runtime-lock` pass

#### Scenario: Native install sets the variable

- **WHEN** a native run finds `KIRO_NO_AUTO_UPDATE` set by the package
- **THEN** the `auto-update` check fails

#### Scenario: Runtime left unlocked in a prefix

- **WHEN** a prefix run finds `${EPREFIX}/usr/lib/kiro-cli` writable by its owner
- **THEN** the `runtime-lock` check fails
- **AND** `v3-acp` is unaffected
