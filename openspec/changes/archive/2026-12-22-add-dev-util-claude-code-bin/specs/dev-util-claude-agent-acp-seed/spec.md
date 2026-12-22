# Spec Delta

## MODIFIED Requirements

### Requirement: Installed command name

`src_install` SHALL install `/usr/bin/claude-agent-acp` via an offline global npm install from the deps cache into `${ED}/usr`. This package's installed image SHALL NOT contain `/usr/bin/claude` or `/opt/bin/claude`.

When `bundled-claude` and `external-claude` are both disabled, that install SHALL pass `--omit=optional`, SHALL replace the npm bin with a wrapper that, when `CLAUDE_CODE_EXECUTABLE` is unset, exports it as `${EPREFIX}/usr/bin/claude` if that file is executable at run time and as `${EPREFIX}/opt/bin/claude` otherwise, and then executes the adapter entrypoint. The ebuild SHALL declare `RDEPEND` `!bundled-claude? ( !external-claude? ( || ( dev-util/claude-code-bin dev-util/claude-code ) ) )` with unversioned atoms.

When `bundled-claude` is enabled, that install SHALL NOT pass `--omit=optional`, SHALL leave the npm bin in place, and SHALL NOT declare a dependency on `dev-util/claude-code-bin` or `dev-util/claude-code`.

When `external-claude` is enabled, that install SHALL pass `--omit=optional`, SHALL leave the npm bin in place, SHALL NOT install a wrapper, SHALL NOT export `CLAUDE_CODE_EXECUTABLE`, and SHALL NOT declare a dependency on `dev-util/claude-code-bin` or `dev-util/claude-code`. The installed image SHALL NOT contain the nested Claude CLI.

#### Scenario: Bin name

- **WHEN** the package is emerged
- **THEN** `/usr/bin/claude-agent-acp` exists
- **AND** this package's installed image does not contain `/usr/bin/claude`

#### Scenario: Default install prefers the overlay Claude Code

- **WHEN** the package is emerged natively with `bundled-claude` and `external-claude` both disabled, and neither Claude Code package is installed
- **THEN** Portage installs `dev-util/claude-code-bin` to satisfy the dependency
- **AND** `/usr/bin/claude-agent-acp` is a wrapper that defaults `CLAUDE_CODE_EXECUTABLE` to `/usr/bin/claude`
- **AND** this package's installed image does not contain `/usr/bin/claude`

#### Scenario: Default install uses gentoo Claude Code

- **WHEN** only `dev-util/claude-code` is installed, so `/usr/bin/claude` does not exist
- **THEN** the dependency is satisfied without installing `dev-util/claude-code-bin`
- **AND** the wrapper defaults `CLAUDE_CODE_EXECUTABLE` to `/opt/bin/claude`

#### Scenario: Operator choice wins

- **WHEN** the wrapper runs with `CLAUDE_CODE_EXECUTABLE` already set
- **THEN** it leaves the variable unchanged

#### Scenario: Flag on keeps the npm bin

- **WHEN** the package is emerged with `bundled-claude` enabled
- **THEN** `/usr/bin/claude-agent-acp` is the npm-installed bin
- **AND** the ebuild does not depend on `dev-util/claude-code-bin` or `dev-util/claude-code`

#### Scenario: External flag keeps the npm bin and drops the harness

- **WHEN** the package is emerged with `external-claude` enabled and `bundled-claude` disabled
- **THEN** `/usr/bin/claude-agent-acp` is the npm-installed bin
- **AND** that bin does not export `CLAUDE_CODE_EXECUTABLE`
- **AND** the installed image does not contain the nested Claude CLI
- **AND** the ebuild does not depend on `dev-util/claude-code-bin` or `dev-util/claude-code`

### Requirement: claude-agent-acp wrapper follows the installed prefix

When the package installs its wrapper, every absolute path the wrapper uses, including the adapter entrypoint and both `CLAUDE_CODE_EXECUTABLE` candidates, SHALL be under the `EPREFIX` the package was built for. The wrapper SHALL NOT depend on `EPREFIX` being set at run time. Paths the ebuild passes to Portage helpers that take image-relative paths, such as `dostrip -x` and `QA_PREBUILT`, SHALL stay relative to `${ED}`.

#### Scenario: Gentoo Prefix install

- **WHEN** the package is installed in a prefix at `/home/prefix/gentoo` with both harness flags disabled and `claude-agent-acp --version` runs with `EPREFIX` unset
- **THEN** the wrapper runs `/home/prefix/gentoo/usr/lib64/node_modules/@agentclientprotocol/claude-agent-acp/dist/index.js` (or the `lib` directory npm used)
- **AND** the command prints the package version

#### Scenario: Prefix executable default

- **WHEN** that wrapper runs with `CLAUDE_CODE_EXECUTABLE` unset and `/home/prefix/gentoo/usr/bin/claude` is executable
- **THEN** the adapter sees `CLAUDE_CODE_EXECUTABLE=/home/prefix/gentoo/usr/bin/claude`

#### Scenario: Prefix fallback

- **WHEN** that wrapper runs with `CLAUDE_CODE_EXECUTABLE` unset and `/home/prefix/gentoo/usr/bin/claude` is not executable
- **THEN** the adapter sees `CLAUDE_CODE_EXECUTABLE=/home/prefix/gentoo/opt/bin/claude`

#### Scenario: Bundled CLI stays unstripped in a prefix

- **WHEN** the package is installed in a prefix with `bundled-claude` enabled
- **THEN** the nested Claude CLI keeps its symbol table
