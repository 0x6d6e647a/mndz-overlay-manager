# Spec Delta

## MODIFIED Requirements

### Requirement: Source archive records the real tag

When rewriting a Pdm ebuild, the upstream source archive URL SHALL use `archive/refs/tags/<tag>.tar.gz`, where `<tag>` is the git tag that parsed to that PV. The program SHALL find that URL in `SRC_URI`. The same text in a comment SHALL stay as it is and SHALL NOT count as the URL. The assets deps URL SHALL stay parameterized with `${PV}`. The program SHALL NOT replace `<tag>` with a spelling that is not that tag.

#### Scenario: Prefixed tag

- **WHEN** the tag that parsed to PV `0.1.11` is `v0.1.11`
- **THEN** the archive URL contains `refs/tags/v0.1.11.tar.gz`
- **AND** the assets deps URL contains `${PV}`

#### Scenario: Old URL in a comment

- **WHEN** a comment above `SRC_URI` contains `refs/tags/v0.1.10.tar.gz`, `SRC_URI` contains the same URL, and the tag that parsed to PV `0.1.11` is `v0.1.11`
- **THEN** the URL in `SRC_URI` contains `refs/tags/v0.1.11.tar.gz`
- **AND** the comment is unchanged

### Requirement: Rewrite sets the Python slot atom

When rewriting a Pdm ebuild, the program SHALL set the Python dependency to `dev-lang/python:<slot>` and `PYTHON_COMPAT` to that slot alone, where `<slot>` is the slot runtime-lanes chose for that PV. The program SHALL rewrite each `/usr/bin/python<major>.<minor>` interpreter path outside of comments to `/usr/bin/python<slot>`. Donor `IUSE`, `src_test`, and the remainder of `src_install` SHALL be preserved.

#### Scenario: Slot atom follows the chosen slot

- **WHEN** apply writes a Pdm PV whose chosen slot is `3.13` and the donor names `/usr/bin/python3.12`
- **THEN** the ebuild depends on `dev-lang/python:3.13`
- **AND** `PYTHON_COMPAT` names `python3_13` only
- **AND** the venv interpreter path is `/usr/bin/python3.13`
- **AND** donor `IUSE` and `src_test` remain

#### Scenario: Interpreter path in a comment

- **WHEN** the donor has the comment `# /usr/bin/python3.13 has no pip` and a command that runs `/usr/bin/python3.13`, and the chosen slot is `3.14`
- **THEN** the command runs `/usr/bin/python3.14`
- **AND** the comment is unchanged
