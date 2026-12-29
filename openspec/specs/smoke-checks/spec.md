# smoke-checks Specification

## Purpose

Define the per-package checks `smoke` runs after an install: which packages must have them, the minimum every package gets, how a check executes, and how its result is decided.

## Requirements

### Requirement: Every policy package has a smoke definition

The program SHALL carry a smoke definition for every package that has a hardcoded update policy, including `Unsupported` packages. A definition SHALL contain at least one check.

#### Scenario: Policy package without a program

- **WHEN** the operator runs `smoke craft-fonts`
- **THEN** the run performs at least one check (for example that the font files are installed)

#### Scenario: Definition without a policy

- **WHEN** a definition exists for a package that has no update policy
- **THEN** that package is an account package (category `acct-user` or `acct-group`)

### Requirement: A selected package without a definition hard-fails

When any selected package has no smoke definition, `smoke` SHALL exit with status `1` before tree, image, or container work, naming every such package.

#### Scenario: Unconfigured overlay package

- **WHEN** the overlay contains `dev-util/newpkg`, which has no update policy and no smoke definition, and the operator runs `smoke`
- **THEN** the program exits with status `1` naming `dev-util/newpkg`
- **AND** no container is created

#### Scenario: Excluding it lets the rest run

- **WHEN** the operator runs `smoke --exclude dev-util/newpkg`
- **THEN** the remaining packages are tested

### Requirement: Floor check

Every definition SHALL include a check that runs an installed program of the package with its version or help option and passes only when the program runs and produces the expected output. For a package that installs no program, the floor check SHALL instead assert that the package's installed files exist.

#### Scenario: Version floor

- **WHEN** `dev-util/crush-0.101.0` is installed and its floor check runs `crush --version`
- **THEN** the check passes when the command exits `0` and its output contains `0.101.0`

#### Scenario: Program cannot start

- **WHEN** the installed program fails to start because a shared library is missing
- **THEN** the floor check fails

### Requirement: Version expectations use the installed version

A check that asserts a version SHALL compare against the PV of the ebuild under test, not a fixed string, so the same definition applies to every version on disk.

#### Scenario: Two versions, one definition

- **WHEN** `dev-util/beads` versions `1.0.4` and `1.3.4` are tested
- **THEN** the version check expects `1.0.4` in the first run and `1.3.4` in the second

### Requirement: Definitions carry the smoke their package's spec describes

When a package's capability spec states smoke commands and their expected results, the package's definition SHALL include checks that run those commands and assert those results, using the installed version where the spec names a seed version.

#### Scenario: Accepted non-zero exit

- **WHEN** `qlot --version` prints a line containing the installed version and exits with status `255`
- **THEN** the qlot version check passes

#### Scenario: Functional check

- **WHEN** `dev-util/cargo-outdated` is tested
- **THEN** a check runs `cargo outdated` in a throwaway crate that depends on `libc = "0.1"` and passes only when the report lists `libc`

#### Scenario: Start without arguments

- **WHEN** `dev-util/autolith` is tested after installation
- **THEN** checks assert the candidate version, healthy active and recovery cores, required runtime data and manifest inputs, and a clean packaged Git tree
- **AND** a non-root trailing-slash clone obtains the packaged commit
- **AND** from 0.72.0, forcing active execution to fail with fresh user state exits with the injected status, prints the pristine-session advice, and does not start recovery
- **AND** explicitly requesting recovery with fresh user state reaches pristine committed source and returns the candidate version
- **AND** positive offline checks exercise the relocated helper and verify Gentoo bootstrap guidance

#### Scenario: Earlier version keeps automatic recovery

- **WHEN** `dev-util/autolith` below 0.72.0 is tested and forcing active execution to fail with fresh user state exits successfully after recovery reaches pristine committed source and returns the candidate version
- **THEN** the forced-failure check passes
- **AND** the same outcome from 0.72.0 fails that check

#### Scenario: Failure and recovery are reported independently

- **WHEN** `dev-util/autolith` is tested and the forced active failure unexpectedly starts recovery, while explicit recovery still reaches pristine committed source
- **THEN** only the forced-failure check fails and the explicit-recovery check passes

### Requirement: Checks are named and independent

Each check SHALL have a name unique within its definition and SHALL consist of one or more commands run in order, each with an expectation on its exit status and output. When a command's expectation is not met, the check SHALL fail and its remaining commands SHALL NOT run. Later checks of the same run SHALL still run.

#### Scenario: Second check runs after the first fails

- **WHEN** a definition has checks `version` and `help` and `version` fails
- **THEN** `help` still runs
- **AND** the run's result names only `version` as failed when `help` passes

#### Scenario: Setup command fails

- **WHEN** a check's first command creates a throwaway project and exits non-zero
- **THEN** the check fails and its later commands do not run

### Requirement: Checks run as a non-root user

Check commands SHALL run in the container as a non-root user that has a user database entry and a writable home directory. Check commands SHALL NOT hold `SYS_ADMIN` or run as root. Check commands SHALL run with the environment a login shell of that user gets from `/etc/profile`.

#### Scenario: Program writes its config

- **WHEN** a checked program creates a file under its home directory
- **THEN** the write succeeds and the file is owned by the non-root user

#### Scenario: Variable from env.d

- **WHEN** the package under test sets a variable through `/etc/env.d` (for example `SBCL_HOME`)
- **THEN** check commands see that variable

### Requirement: Check groups per definition

A definition MAY name groups the check user joins for that package's runs. `smoke` SHALL add the check user to exactly those groups, as root, after the package and any extra atoms are installed and before the first check. The membership SHALL exist only in that run's container. A failure to join SHALL fail the run at stage `check groups` and SHALL run no check.

#### Scenario: Configuration readable by a package group

- **WHEN** the `witen-warden-bin` definition names group `witen-warden` and the installed configuration is readable by root and that group only
- **THEN** `warden validate` run as the check user can read the configuration
- **AND** no other package's run adds the check user to `witen-warden`

#### Scenario: Group does not exist

- **WHEN** a definition names a group the installed packages did not create
- **THEN** the run fails at stage `check groups` with its log and no check runs

### Requirement: Check commands time out

Each check command SHALL be stopped when it runs longer than its limit, which is 60 seconds unless the check sets another. A stopped command SHALL fail its check with a reason stating the limit.

#### Scenario: Program waits for input

- **WHEN** a check command blocks reading standard input for longer than 60 seconds
- **THEN** the command is stopped and the check fails stating the 60 second limit
- **AND** the next check runs

### Requirement: Checks declare network use

A check SHALL run without network unless it declares that it needs it (see `smoke-environment`). A check that needs an external service SHALL declare network.

#### Scenario: Registry lookup

- **WHEN** the `cargo outdated` functional check queries the crates.io index
- **THEN** that check declares network and no other check of the definition gains network access because of it

### Requirement: Checks leave no state outside the container

Check commands SHALL create their working files only inside the container. A check SHALL NOT read or modify the operator's home directory, the overlay, or any host path.

#### Scenario: Throwaway project

- **WHEN** a check creates a project directory to exercise a tool
- **THEN** that directory exists only inside the run's container and is gone when the container is removed

### Requirement: Extra atoms, keywords, and USE per definition

A definition MAY name Gentoo atoms to install after the package under test for use by its checks, MAY name Gentoo atoms whose testing keywords are accepted for its runs, and MAY name `package.use` lines (an atom and its flags) for its runs. `smoke` SHALL install, accept, and set exactly those, plus the language setting of a languages-off run (see `smoke-environment`). A failure to install an extra atom SHALL fail the run at stage `check`, naming the atom.

#### Scenario: Helper tool for a check

- **WHEN** a definition names `dev-vcs/git` as an extra atom
- **THEN** `git` is installed after the package under test and before the first check

#### Scenario: Dependency needs a USE flag the profile lacks

- **WHEN** a craft app's default `USE=X` requires `x11-libs/libxkbcommon[X]` and its definition names `x11-libs/libxkbcommon X`
- **THEN** the run's container has that line in `/etc/portage/package.use` and the dependencies step resolves

### Requirement: A run passes only when everything passes

A run SHALL pass only when the dependencies step and the package step succeed and every check passes. Checks SHALL NOT run when either emerge step failed.

#### Scenario: Build fails

- **WHEN** the package step fails
- **THEN** no check command is run and the result is `fail: build`

#### Scenario: One check fails

- **WHEN** both emerge steps succeed and one of three checks fails
- **THEN** the run's result is `fail: check` naming that check

### Requirement: HK smoke validates bundled Pkl modules offline

The `dev-util/hk` definition SHALL include a check, independent of the version floor check, that validates a configuration amending `hk:/Config.pkl` and importing and using a builtin from `hk:/Builtins.pkl`. The check SHALL start from empty HK and Pkl caches, enable offline mode, and require `hk validate` to exit successfully and report the configuration valid.

#### Scenario: Build with embedded modules

- **WHEN** `dev-util/hk` is tested and its built-in Pkl modules are embedded
- **THEN** the embedded-module check passes without fetching any module

#### Scenario: Build without embedded modules

- **WHEN** `dev-util/hk` is tested and the installed `hk` reports its version but was built without its Pkl modules
- **THEN** the version check passes
- **AND** only the embedded-module check fails

### Requirement: Opencode smoke finds files with the system ripgrep

The `dev-util/opencode` definition SHALL include a check, independent of the version floor check, that creates a file in a directory outside any Git repository and searches that directory for it through the installed `opencode`. The check SHALL pass only when the command exits `0` and its result lists the file. The check SHALL run without network, credentials, or a model provider, and SHALL leave no opencode server running.

#### Scenario: System ripgrep is found

- **WHEN** `dev-util/opencode` is tested with `rg` on `PATH`
- **THEN** the search check passes and its result lists the created file

#### Scenario: Ripgrep is missing

- **WHEN** the installed `opencode` has no embedded ripgrep and `rg` is not on `PATH`
- **THEN** the version check passes
- **AND** only the search check fails

### Requirement: cargo-llvm-cov smoke uses bundled LLVM tools

The `dev-util/cargo-llvm-cov` definition SHALL include an offline check, independent of its version and coverage checks, that measures a new crate with a simulated compiler that bundles its own `llvm-cov` and `llvm-profdata`. The check SHALL run with `LLVM_COV` and `LLVM_PROFDATA` unset, and SHALL pass only when the measurement exits `0` and ran both bundled tools.

#### Scenario: Bundled tools are used

- **WHEN** the installed `cargo llvm-cov` measures the crate with the simulated compiler
- **THEN** the check passes in native and prefix runs

#### Scenario: Bundled tools are ignored

- **WHEN** the installed wrapper selects the matching Gentoo LLVM slot although the selected compiler bundles its own tools
- **THEN** the bundled-tools check fails even though the measurement succeeds
- **AND** the version and coverage checks are unaffected

### Requirement: node-gyp smoke configures an addon with the wrapper defaults

The `dev-build/node-gyp` definition SHALL include an offline check, independent of its version check, that runs the installed `node-gyp configure` on a minimal addon with `npm_config_nodedir`, `npm_config_python` and `PYTHON` unset. The check SHALL pass only when the command exits `0` and generates the addon's build configuration.

#### Scenario: Defaults resolve

- **WHEN** `dev-build/node-gyp` is tested and the wrapper's nodedir and python defaults name the installed Node headers and Python
- **THEN** the configure check passes in native and prefix runs

#### Scenario: Unprefixed defaults

- **WHEN** a prefix install's wrapper defaults nodedir to a host `/usr` that has no Node headers
- **THEN** the configure check fails
- **AND** the version check is unaffected

#### Scenario: No network

- **WHEN** the configure check runs
- **THEN** it does not attach the network and does not download Node headers

### Requirement: grok-bot-bin smoke proves the binary loads

The `dev-util/grok-bot-bin` definition SHALL include an offline `loads` check, independent of its `layout` check. It SHALL run the installed `/opt/grok-bot/grok-bot` directly, not the `grok-bot` command, with the dynamic loader in trace mode. It SHALL pass only when that exits `0` and its output reports no missing library and no missing symbol version.

#### Scenario: Binary uses a loader that can load it

- **WHEN** `dev-util/grok-bot-bin` is tested and the binary's interpreter resolves every library and symbol version it needs
- **THEN** the `loads` check passes in native and prefix runs

#### Scenario: Host loader in a prefix

- **WHEN** a prefix install's `/opt/grok-bot/grok-bot` still names the host's loader, whose glibc is too old and which cannot see the prefix's libraries
- **THEN** the `loads` check fails, reporting `not found`
- **AND** the `layout` check is unaffected

#### Scenario: The command is a wrapper

- **WHEN** the installed `/usr/bin/grok-bot` is a shell wrapper
- **THEN** the `loads` check still traces `/opt/grok-bot/grok-bot` itself, not the shell

### Requirement: kiro-ide-bin smoke proves Kiro reads the installed policy

The `dev-util/kiro-ide-bin` definition SHALL install strace as an extra atom and SHALL include an offline `policy` check, independent of its `version` check. The check SHALL trace `kiro --list-extensions` and SHALL pass only when the command exits `0` and the trace shows `${EPREFIX}/etc/kiro/policy.json` opened successfully. In a prefix run, the trace SHALL also show no access to the host's `/etc/kiro` other than `managed-settings.json`.

#### Scenario: Installed policy is read

- **WHEN** `dev-util/kiro-ide-bin` is tested and `kiro --list-extensions` opens the policy file the package installed
- **THEN** the `policy` check passes in native and prefix runs

#### Scenario: Prefix install reads the host path

- **WHEN** a prefix install's Kiro opens `/etc/kiro/policy.json` instead of the file under `EPREFIX`
- **THEN** the `policy` check fails
- **AND** the `version` check is unaffected

#### Scenario: Policy file missing

- **WHEN** the trace shows the policy path under `EPREFIX` but the open fails
- **THEN** the `policy` check fails

#### Scenario: Host managed settings path in a prefix

- **WHEN** a prefix run's trace opens the policy file under `EPREFIX` and also tries the host's `/etc/kiro/managed-settings.json`, which Kiro hardcodes and the package does not install
- **THEN** the `policy` check passes
- **AND** an access to any other path under the host's `/etc/kiro` fails the check

### Requirement: Electron smokes start without a fontconfig error

The `dev-util/grok-bot-bin`, `dev-util/kiro-ide-bin` and `dev-util/claude-desktop-bin` definitions SHALL each include an offline `fonts` check that starts the installed command's GUI without a display (`grok-bot --version`, `kiro --verbose`, `claude-desktop --v=0`). The check SHALL pass only when the output reports the missing display, which shows that startup got past font setup, and contains no `Fontconfig error`. It SHALL NOT expect a particular exit status.

#### Scenario: Fontconfig finds a configuration

- **WHEN** a package is tested and its GUI reaches the display check after loading a fontconfig configuration
- **THEN** the `fonts` check passes in native and prefix runs, whatever the exit status

#### Scenario: Prefix without the wrapper

- **WHEN** a prefix install starts Electron without `FONTCONFIG_PATH` on a host that has no `/etc/fonts`
- **THEN** the output contains `Fontconfig error` and the `fonts` check fails
- **AND** the package's other checks are unaffected

#### Scenario: Startup stops before font setup

- **WHEN** the GUI exits before reporting the missing display
- **THEN** the `fonts` check fails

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

### Requirement: Account packages are smoked without a policy

`smoke` SHALL test a selected package in category `acct-user` or `acct-group` that has a smoke definition although it has no update policy, as a package without a runtime lane. An account package without a definition SHALL hard-fail like any other package.

#### Scenario: Account package selected

- **WHEN** the operator runs `smoke acct-user/witen-warden`
- **THEN** the package is installed and its checks run

#### Scenario: New account package without a definition

- **WHEN** the overlay contains `acct-user/newuser` without a smoke definition and the operator runs `smoke`
- **THEN** the program exits with status `1` naming `acct-user/newuser`
- **AND** no container is created

### Requirement: Group package smoke proves the group

The definitions of `acct-group/witen-warden` and `acct-group/witen-plugins` SHALL each include an offline `account` check. In a native run it SHALL pass only when the group exists. In a prefix run, where no accounts are created, it SHALL pass only when the package's `sysusers.d` file is installed under `EPREFIX` and declares the group.

#### Scenario: Native run

- **WHEN** `acct-group/witen-plugins` is tested in a native run
- **THEN** `account` passes only if the group database holds `witen-plugins`

#### Scenario: Prefix run

- **WHEN** `acct-group/witen-plugins` is tested in a prefix run
- **THEN** `account` passes when `${EPREFIX}/usr/lib/sysusers.d/acct-group-witen-plugins.conf` declares group `witen-plugins`

### Requirement: User package smoke proves the account natively

In a native run, the `acct-user/witen-warden` definition's offline `account` check SHALL pass only when user `witen-warden` has primary group `witen-warden`, membership in `witen-plugins`, home `/var/lib/witen`, and shell `/sbin/nologin`, and the home has mode `0700` and belongs to that user.

#### Scenario: Correct account

- **WHEN** `acct-user/witen-warden` is tested in a native run
- **THEN** `account` passes

#### Scenario: Home readable by others

- **WHEN** the installed home has mode `0755`
- **THEN** `account` fails

### Requirement: User package smoke checks the declaration in a prefix

In a prefix run, the `acct-user/witen-warden` definition's `account` check SHALL pass only when the package's `sysusers.d` file is installed under `EPREFIX` and declares the user with its home, its shell, and its membership in `witen-plugins`.

#### Scenario: Prefix run

- **WHEN** `acct-user/witen-warden` is tested in a prefix run
- **THEN** `account` passes without a `witen-warden` user on the container's system

### Requirement: witen-warden-bin smoke is native only

The `net-analyzer/witen-warden-bin` definition SHALL declare the package unsupported in prefix, with a reason that says it is a root firewall service that runs the host's `/usr/sbin/nft`.

#### Scenario: Gated update

- **WHEN** `update` gates a new `witen-warden-bin` version whose native run passes
- **THEN** the gate passes and logs `skip: prefix unsupported:` with the reason

### Requirement: witen-warden-bin smoke parses the AppArmor profile

The `net-analyzer/witen-warden-bin` definition SHALL enable the package's `apparmor` flag for its runs and SHALL include an offline `apparmor-profile` check that passes only when `apparmor_parser` parses `/etc/apparmor.d/usr.bin.warden` without loading it into the kernel.

#### Scenario: Valid profile

- **WHEN** the installed profile parses
- **THEN** `apparmor-profile` passes as the non-root check user

#### Scenario: Broken profile

- **WHEN** a new version ships a profile that names an unknown capability
- **THEN** `apparmor-profile` fails and `update` does not publish that version

### Requirement: cmake-language-server smoke formats a file

The `dev-util/cmake-language-server` definition SHALL include an offline `format` check, independent of its version check, that sends `PROJECT( x )` to the installed `cmake-format` on standard input. It SHALL pass only when the command exits `0` and prints `project(x)`.

#### Scenario: Formatter works

- **WHEN** the package is tested with default USE
- **THEN** the `format` check passes in native and prefix runs

#### Scenario: Formatter cannot start

- **WHEN** the `cmake-format` launcher names an interpreter that does not exist
- **THEN** the `format` check fails
- **AND** the `version` check is unaffected

### Requirement: cmake-language-server smoke runs a server session

The definition SHALL include an offline `session` check that sends the installed `cmake-language-server` one fixed exchange on standard input: initialize, complete `add_exec`, format `PROJECT( x )`, shut down and exit. It SHALL pass only when the server exits `0`, offers `add_executable`, and returns `project(x)`.

#### Scenario: Server uses cmake and cmake-format

- **WHEN** the package is tested with default USE
- **THEN** the `session` check passes in native and prefix runs

#### Scenario: Server finds no formatter

- **WHEN** `cmake-format` is not on `PATH` when the server starts
- **THEN** the `session` check fails

#### Scenario: Server cannot use cmake

- **WHEN** the server cannot read CMake's command list
- **THEN** the reply does not offer `add_executable` and the `session` check fails

### Requirement: cmake-language-server smoke finds stray bytecode

The definition SHALL include an offline `no-stray-bytecode` check. It SHALL fail, naming the files, when a `/usr/lib/python<version>` directory of the tested root holds bytecode for a different Python version. It SHALL also fail when it finds no such directory. The check SHALL NOT name a particular Python version.

#### Scenario: Build leaves the live tree alone

- **WHEN** the package was built and no bytecode for another version is present
- **THEN** the check passes

#### Scenario: Build wrote bytecode for the virtualenv's Python

- **WHEN** a prefix build left `python3.14/site-packages/packaging/__pycache__/version.cpython-313.pyc`
- **THEN** the check fails and its output names that file

#### Scenario: Nothing to search

- **WHEN** the tested root has no `/usr/lib/python<version>` directory
- **THEN** the check fails

### Requirement: ralph-tui smoke proves the installed files are used

The `dev-util/ralph-tui` definition SHALL keep its `version` check and SHALL add two offline checks. `skills` SHALL run `ralph-tui skills list` and pass only when it exits `0` and lists `ralph-tui-prd`. `info` SHALL run `ralph-tui info` and pass only when it exits `0` and prints the installed PV.

#### Scenario: Complete install

- **WHEN** a native or prefix run tests `dev-util/ralph-tui` with its skills and `package.json` installed
- **THEN** `version`, `skills` and `info` pass without network

#### Scenario: Only the program file is installed

- **WHEN** the runtime modules resolve but the bundled skills and `package.json` are missing
- **THEN** `version` passes
- **AND** `skills` and `info` fail

### Requirement: ralph-tui smoke draws the interface

The `dev-util/ralph-tui` definition SHALL include an offline `tui` check that starts the interface in a pseudo-terminal with the bundled `dracula` theme and a throwaway home directory. It SHALL pass only when the start screen is drawn and no theme error is printed. The check stops the program itself, so the program's exit status SHALL NOT decide the result.

#### Scenario: Interface starts

- **WHEN** a native or prefix run tests `dev-util/ralph-tui` with its UI library and themes installed
- **THEN** the `tui` check passes

#### Scenario: UI library cannot load

- **WHEN** the installed `libopentui.so` is not a loadable library
- **THEN** `version` passes and `tui` fails

#### Scenario: Themes are missing

- **WHEN** the bundled themes are not installed
- **THEN** the `tui` check fails

### Requirement: autolith smoke activates lodes

The `dev-util/autolith` definition SHALL include an offline `lodes` check, run with fresh user state. From 0.79.0 it SHALL pass only when the installed Autolith activates every lode packaged under its share and one lode written by the check. It SHALL judge each lode by its reported status, not by the exit status of the session that activated it. Below 0.79.0 the check SHALL pass without activating anything.

#### Scenario: Every lode activates

- **WHEN** 0.79.0 is tested and each packaged lode and the check's own lode become active
- **THEN** the `lodes` check passes in native and prefix runs

#### Scenario: One lode fails

- **WHEN** one packaged lode fails to activate and the session still exits `0`
- **THEN** only the `lodes` check fails, and its output names the lode and the error

#### Scenario: Packaged lodes are missing

- **WHEN** a version from 0.79.0 is installed without any packaged lode
- **THEN** the `lodes` check fails

#### Scenario: Version without packaged lodes

- **WHEN** `dev-util/autolith-0.71.1-r3` is tested
- **THEN** the `lodes` check passes

### Requirement: claude-desktop-bin smoke proves the binary and its loader

The `dev-util/claude-desktop-bin` definition SHALL include an offline `version` check, whose first line is the bare PV, and an offline `loads` check that runs `${EPREFIX}/opt/claude-desktop/claude-desktop` with the dynamic loader in trace mode. `loads` SHALL pass only when no library is missing and, in a prefix run, the loader is under `${EPREFIX}`.

#### Scenario: Native and prefix runs

- **WHEN** a native or prefix run tests `dev-util/claude-desktop-bin`
- **THEN** `version` and `loads` pass

#### Scenario: New release links another library

- **WHEN** a bumped release links a library that no dependency installs
- **THEN** `loads` fails and names the library

#### Scenario: Host loader in a prefix

- **WHEN** a prefix install's binary still names the host's loader
- **THEN** `loads` fails

### Requirement: claude-desktop-bin smoke opens a window and takes the sign-in link

The definition SHALL include a `window` check that declares network and starts the installed command on a virtual display, without an account. It SHALL pass only when the app shows its main window at the login page, and a `claude://` link opened through the installed menu entry reaches the running app. On a failure, it SHALL name the step that was not reached.

#### Scenario: App opens and takes the link

- **WHEN** a native or prefix run tests `dev-util/claude-desktop-bin`
- **THEN** the main window appears at the login page, the running app reports the link, and `window` passes

#### Scenario: Link starts a separate app

- **WHEN** the link does not reach the running app
- **THEN** `window` fails and names the link step

#### Scenario: App exits at startup

- **WHEN** the app exits before its window is shown
- **THEN** `window` fails without waiting for its full time limit

### Requirement: claude-desktop-bin smoke proves the managed settings are read

In a native run, the `window` check SHALL also pass only when the app reports that it read `disableAutoUpdates` from the installed managed-settings file. In a prefix run, it SHALL NOT expect the setting.

#### Scenario: Upstream moves the settings file

- **WHEN** a new release no longer reads `/etc/claude-desktop/managed-settings.json`
- **THEN** a native run's `window` check fails and names the setting

#### Scenario: Prefix run

- **WHEN** a prefix run tests the package, which installs no managed-settings file there
- **THEN** `window` does not look for the setting

### Requirement: claude-desktop-bin smoke proves the Cowork parts

The definition SHALL set USE `cowork` and include an offline `cowork` check. It SHALL pass only when qemu boots the firmware at the path the app opens, using software emulation, when virtiofsd opens its socket, and when a trace of the app's start shows it finding qemu, the firmware and virtiofsd. In a prefix run, all three SHALL be under `${EPREFIX}`. The check SHALL NOT need `/dev/kvm`, `/dev/vhost-vsock`, an account or a VM image.

#### Scenario: Parts work without devices

- **WHEN** a native or prefix run tests the package in a container that has no KVM or vsock device
- **THEN** the firmware boots, virtiofsd listens, the app finds all three parts, and `cowork` passes

#### Scenario: Firmware format changes

- **WHEN** a qemu update ships the firmware in a format that does not open as a raw image
- **THEN** `cowork` fails and names the firmware

#### Scenario: Prefix app looks on the host

- **WHEN** a prefix install's app looks for virtiofsd at `/usr/libexec/virtiofsd` and not under `${EPREFIX}`
- **THEN** `cowork` fails

### Requirement: claude-desktop-bin smoke proves the signed release

The definition SHALL include a `signed-index` check that declares network. It SHALL pass only when Anthropic's `Release` file is signed by the key that `sec-keys/openpgp-keys-anthropic-claude-code` installs, both architectures' indexes match `Release`, and each architecture's `.deb` of the tested version matches both its index and its Manifest record. The arm64 `.deb` SHALL be downloaded by the check when the run did not install it.

#### Scenario: Release is genuine

- **WHEN** the published files are signed and the Manifest records the same downloads
- **THEN** `signed-index` passes and has verified both architectures

#### Scenario: Release signed by another key

- **WHEN** `Release` carries a valid signature by a key other than `31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE`
- **THEN** `signed-index` fails and names the expected fingerprint

#### Scenario: Manifest recorded a different file

- **WHEN** the Manifest's SHA-512 for the arm64 `.deb` differs from the file that the signed index describes
- **THEN** `signed-index` fails and names that file

### Requirement: grok-bot-bin smoke opens a window and takes a link

The `dev-util/grok-bot-bin` definition SHALL include an offline `window` check that starts the installed command on a virtual display, without an account. It SHALL pass only when the app shows its main window, and a `grokbot://` link opened through the installed menu entry reaches the running app. On a failure, it SHALL name the step that was not reached.

#### Scenario: App opens and takes the link

- **WHEN** a native or prefix run tests `dev-util/grok-bot-bin`
- **THEN** the main window appears, the running app reports the link, and `window` passes

#### Scenario: Link starts a separate app

- **WHEN** the link does not reach the running app
- **THEN** `window` fails and names the link step

#### Scenario: App exits at startup

- **WHEN** the app exits before its window is shown
- **THEN** `window` fails without waiting for its full time limit

### Requirement: kiro-ide-bin smoke opens a window and takes a link

The `dev-util/kiro-ide-bin` definition SHALL include an offline `window` check that starts the installed command on a virtual display, without an account. It SHALL pass only when the app reports that its main window is ready, and a `kiro://` link opened through the installed menu entry reaches the running app. On a failure, it SHALL name the step that was not reached.

#### Scenario: App opens and takes the link

- **WHEN** a native or prefix run tests `dev-util/kiro-ide-bin`
- **THEN** the main window becomes ready, the running app reports the link, and `window` passes

#### Scenario: App exits at startup

- **WHEN** the app exits before its window is ready
- **THEN** `window` fails without waiting for its full time limit

### Requirement: Desktop app smokes open links through the menu entry

The `window` checks of `dev-util/grok-bot-bin`, `dev-util/claude-desktop-bin` and `dev-util/kiro-ide-bin` SHALL open their link with a desktop launcher that finds the app through the installed menu entries, natively and in a prefix. They SHALL NOT hand the link to the app's command. The link step SHALL pass only when the running app reports that it received the link; a report of a second start alone SHALL NOT pass it.

#### Scenario: Entry carries the link

- **WHEN** the installed entry for the scheme starts the app's command with the link
- **THEN** the running app reports the link and the link step passes

#### Scenario: Entry drops the link

- **WHEN** the installed entry for the scheme starts the app's command without the link, for example with a placeholder that only carries files
- **THEN** `window` fails and names the link step

#### Scenario: No entry is registered

- **WHEN** no installed entry handles the scheme, or the package did not refresh the desktop's list of link handlers
- **THEN** `window` fails, names the link step, and shows the launcher's message

### Requirement: Desktop app smokes open a lost link again

An app can lose a link that arrives while its page loads. When a running app does not report the link, the link step SHALL open it again, up to three times in all. It SHALL NOT open the link again after the app has exited.

#### Scenario: App loses an early link

- **WHEN** the app loses the first link because its page is still loading, and reports the next one
- **THEN** the link step passes

#### Scenario: App exits after the link

- **WHEN** the app exits after the first link without reporting it
- **THEN** `window` fails, names the link step, and does not start the app again

### Requirement: Desktop app smokes start with the setuid sandbox

The `dev-util/grok-bot-bin`, `dev-util/claude-desktop-bin` and `dev-util/kiro-ide-bin` definitions SHALL enable the package's `suid` flag and include a `setuid-sandbox` check. A native run SHALL start the installed command with its user-namespace sandbox turned off, and SHALL pass only when the app shows its main window while a process of its installed `chrome-sandbox` runs. `claude-desktop-bin`'s check SHALL declare network, which its window needs; the other two SHALL be offline.

#### Scenario: Helper works

- **WHEN** a native run tests one of these packages and the installed helper is setuid root
- **THEN** the window appears, the helper is running, and `setuid-sandbox` passes

#### Scenario: Helper cannot be run

- **WHEN** the app cannot execute its helper, or the helper is not setuid root
- **THEN** the app exits and `setuid-sandbox` fails, showing the app's own message

#### Scenario: App ignores the setting

- **WHEN** a new release starts its sandbox through user namespaces anyway
- **THEN** `setuid-sandbox` fails and names the helper

### Requirement: Setuid sandbox check in a prefix

In a prefix run, `setuid-sandbox` SHALL NOT start the app, because the helper belongs to the prefix's owner and not to root. It SHALL pass only when the installed `chrome-sandbox` has mode `4755`.

#### Scenario: Prefix run

- **WHEN** a prefix run tests a package whose definition has `setuid-sandbox`
- **THEN** `setuid-sandbox` passes when the helper's mode is `4755`, without starting the app

### Requirement: Desktop app smokes check the AppArmor profile

The `dev-util/grok-bot-bin`, `dev-util/claude-desktop-bin` and `dev-util/kiro-ide-bin` definitions SHALL enable the package's `apparmor` flag and include an offline `apparmor-profile` check. It SHALL pass only when the installed profile attaches to the app's installed executable under `${EPREFIX}`. In a native run, `apparmor_parser` SHALL also accept the profile without loading it into the kernel.

#### Scenario: Valid profile

- **WHEN** a native run tests one of these packages and the installed profile parses
- **THEN** `apparmor-profile` passes as the non-root check user

#### Scenario: Broken profile

- **WHEN** a new version ships a profile with a rule that `apparmor_parser` does not know
- **THEN** a native run's `apparmor-profile` fails and `update` does not publish that version

#### Scenario: Profile names another path

- **WHEN** the installed profile attaches to a path where the package installs no executable
- **THEN** `apparmor-profile` fails in native and prefix runs and names that path

### Requirement: Prebuilt packages are smoked for their install layout

Every package whose name ends in `-bin` SHALL get an offline `layout` check, without its definition asking for it. The check SHALL read Portage's record of the files that the tested version installed. It SHALL pass only when every ELF file is directly in `${EPREFIX}/usr/bin`, or in one folder of the package under `${EPREFIX}/usr/lib`, `${EPREFIX}/usr/libexec` or `${EPREFIX}/opt`. A package with a folder under `/opt` SHALL have no ELF file elsewhere.

#### Scenario: Packages that follow the rule

- **WHEN** a run tests `dev-lang/deno-bin`, `dev-util/kiro-cli-bin`, `net-analyzer/witen-warden-bin` or `dev-util/kiro-ide-bin` in its recorded layout
- **THEN** `layout` passes

#### Scenario: Program in another place

- **WHEN** a new version installs its program in `${EPREFIX}/usr/share/<name>`
- **THEN** `layout` fails and names the program
- **AND** the `version` check is unaffected

#### Scenario: App split between /opt and /usr

- **WHEN** a package installs a folder under `${EPREFIX}/opt` and another ELF file in `${EPREFIX}/usr/bin`
- **THEN** `layout` fails and names the file in `/usr/bin`

#### Scenario: New prebuilt package

- **WHEN** a package `dev-util/foo-bin` gets a smoke definition that does not mention the layout
- **THEN** its runs include the `layout` check

#### Scenario: No record

- **WHEN** the tested version's record of installed files cannot be read
- **THEN** `layout` fails instead of passing with nothing checked

### Requirement: The layout check rejects a needless or misnamed /opt folder

The `layout` check SHALL fail when the package's folder under `${EPREFIX}/opt` holds a single file, has a name with a character that the layout rule does not allow, or has no command of the same name in `${EPREFIX}/usr/bin`.

#### Scenario: Lone program under /opt

- **WHEN** a package installs one program as `${EPREFIX}/opt/foo/foo` or `${EPREFIX}/opt/bin/foo`, with no other file there
- **THEN** `layout` fails and says that a single program belongs in `/usr/bin`

#### Scenario: Folder not named after the command

- **WHEN** a package installs an app in `${EPREFIX}/opt/foo-desktop-bin` whose only command is `foo`
- **THEN** `layout` fails and names the folder

### Requirement: The layout check follows every command

The `layout` check SHALL fail when the package installs no command in `${EPREFIX}/usr/bin`, when a command is a link that does not lead to a file that can be executed, or when a command is a script that does not name the folder that holds the package's ELF files.

#### Scenario: Broken link

- **WHEN** a new version renames the app's program and `${EPREFIX}/usr/bin/<name>` still links to the old name
- **THEN** `layout` fails and names the command

#### Scenario: Script starts something else

- **WHEN** a prefix install's `${EPREFIX}/usr/bin/claude` is a script that does not name `${EPREFIX}/usr/libexec/claude-code-bin`
- **THEN** `layout` fails and names the script

#### Scenario: Second name for a program

- **WHEN** `dev-lang/bun-bin` installs `bunx` as a link to `bun-1.5.0` in the same folder
- **THEN** `layout` passes
