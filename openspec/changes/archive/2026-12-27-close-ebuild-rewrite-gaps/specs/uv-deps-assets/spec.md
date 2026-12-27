# Spec Delta

## MODIFIED Requirements

### Requirement: Source archive records the real tag

When rewriting a Uv ebuild, the upstream source archive URL SHALL use `archive/refs/tags/<tag>.tar.gz`, where `<tag>` is the git tag that parsed to that PV. The program SHALL find that URL in `SRC_URI`. The same text in a comment SHALL stay as it is and SHALL NOT count as the URL. The assets deps URL SHALL stay parameterized with `${PV}`. The program SHALL NOT replace `<tag>` with a `v${PV}` or `${PV}` spelling that is not that tag.

#### Scenario: Unprefixed tag

- **WHEN** the tag that parsed to PV `2026.2.2.1` is `2026.2.2.1`
- **THEN** the archive URL contains `refs/tags/2026.2.2.1.tar.gz`
- **AND** the assets deps URL contains `codex-as-mcp-${PV}`

#### Scenario: Prefixed tag

- **WHEN** the tag that parsed to PV `2026.6.29.1` is `v2026.6.29.1`
- **THEN** the archive URL contains `refs/tags/v2026.6.29.1.tar.gz`

#### Scenario: Old URL in a comment

- **WHEN** a comment above `SRC_URI` contains `refs/tags/v2026.2.2.1.tar.gz`, `SRC_URI` contains the same URL, and the tag that parsed to PV `2026.6.29.1` is `v2026.6.29.1`
- **THEN** the URL in `SRC_URI` contains `refs/tags/v2026.6.29.1.tar.gz`
- **AND** the comment is unchanged

### Requirement: Rewrite sets the Python slot atom

When rewriting a Uv ebuild, the program SHALL set the Python dependency to `dev-lang/python:<slot>` and `PYTHON_COMPAT` to that slot alone, where `<slot>` is the slot runtime-lanes chose for that PV. The program SHALL rewrite each `/usr/bin/python<major>.<minor>` interpreter path outside of comments to `/usr/bin/python<slot>`. Donor `IUSE` and `src_test` SHALL be preserved. The remainder of `src_install` SHALL be preserved. A free-threaded token such as `python3_13t` SHALL stay.

#### Scenario: Slot atom follows the chosen slot

- **WHEN** apply writes a Uv PV whose chosen slot is `3.14`
- **THEN** the ebuild depends on `dev-lang/python:3.14`
- **AND** `PYTHON_COMPAT` names `python3_14` only
- **AND** donor `IUSE` and `src_test` remain

#### Scenario: Venv interpreter follows the chosen slot

- **WHEN** apply writes a Uv PV whose chosen slot is `3.13` and the donor creates the venv with `/usr/bin/python3.14`
- **THEN** the ebuild depends on `dev-lang/python:3.13`
- **AND** `PYTHON_COMPAT` names `python3_13` only
- **AND** the venv interpreter path is `/usr/bin/python3.13`
- **AND** donor `IUSE` and `src_test` remain

#### Scenario: Interpreter path in a comment

- **WHEN** the donor has the comment `# /usr/bin/python3.13 has no pip` and a command that runs `/usr/bin/python3.13`, and the chosen slot is `3.14`
- **THEN** the command runs `/usr/bin/python3.14`
- **AND** the comment is unchanged
