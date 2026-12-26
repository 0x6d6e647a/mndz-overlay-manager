# Spec Delta

## ADDED Requirements

### Requirement: A specifier is compared with the slot's Python version

The program SHALL decide whether a slot satisfies `requires-python` with the version of an ebuild in that slot, not with `major.minor` alone. For a plain lane that is the newest version in the slot with a bare keyword on the lane's arch, and for a tilde lane the newest version with a tilde or bare keyword on it. The result SHALL be the one that PEP 440 gives for that version. A Gentoo patch level or revision such as `_p1` or `-r1` SHALL be ignored.

#### Scenario: One patch release is excluded

- **WHEN** `requires-python` is `>=3.9,!=3.13.4` and the stable version in slot `3.13` is `3.13.18_p1`
- **THEN** slot `3.13` satisfies it

#### Scenario: Upper bound names only the minor version

- **WHEN** `requires-python` is `<=3.13` and the stable version in slot `3.13` is `3.13.18_p1`
- **THEN** slot `3.13` does not satisfy it and slot `3.12` does

#### Scenario: Compatible release with two components

- **WHEN** `requires-python` is `~=3.10`
- **THEN** every slot from `3.10` on satisfies it, and a slot `4.0` does not

#### Scenario: Stable and testing versions differ

- **WHEN** slot `3.14` has `3.14.10_p1` with a bare `amd64` keyword and `3.14.11` with `~amd64`, and `requires-python` is `>=3.14.11`
- **THEN** slot `3.14` satisfies it for the amd64 tilde lane and not for the amd64 plain lane

### Requirement: Slots without an arch use their own keyword tier

Where a rule asks whether a bare-keyworded slot satisfies `requires-python` without naming an arch, the newest version in the slot with a bare keyword on any arch SHALL decide. Where it asks about a slot that is only tilde-keyworded, the newest keyworded version SHALL decide. A slot whose stable version does not satisfy the specifier but whose newest keyworded version does SHALL be treated as a tilde-only slot for that candidate.

#### Scenario: Only the testing version of a stable slot fits

- **WHEN** `requires-python` is `>=3.14.11`, slot `3.14` has `3.14.10_p1` stable and `3.14.11` testing, and no other slot satisfies it
- **THEN** a Pdm candidate records slot `3.14`
- **AND** the plain lanes have no target from that candidate

### Requirement: Python pre-releases are not slots

A `dev-lang/python` ebuild of an alpha, beta, pre-release or release-candidate version SHALL NOT contribute a slot, a keyword or a version to the Python slots.

#### Scenario: Newest slot has only alphas

- **WHEN** `dev-lang/python` has `3.16.0_alpha3` and `3.15.3`, both with `~amd64`
- **THEN** the amd64 tilde ceiling slot is `3.15`

### Requirement: Unreadable Gentoo runtime ebuilds are skipped with a warning

When an assignment that ceiling discovery needs from an ebuild in the managed Gentoo tree cannot be read, the program SHALL leave that ebuild out. A run that reads it SHALL log one warning that names the file, the line and the variable. The warning SHALL NOT change the exit status. An unreadable ebuild of a runtime package in the overlay SHALL fail the packages that need that runtime.

#### Scenario: Gentoo ebuild with joined parts

- **WHEN** one `dev-lang/python` ebuild in the Gentoo tree has `KEYWORDS="~amd64"${EXTRA}` and the others are readable
- **THEN** `outdated` logs one warning that names that file, its line and `KEYWORDS`
- **AND** the ceilings come from the other ebuilds

#### Scenario: Overlay runtime ebuild

- **WHEN** the `KEYWORDS` of a `dev-lang/bun-bin` ebuild in the overlay cannot be read
- **THEN** planning fails for the packages that use Bun, with an error that names the file

## MODIFIED Requirements

### Requirement: Uv probe is a frozen sync on allowed slots

Planning SHALL probe a Uv candidate with `uv sync --frozen` on slots its `requires-python` specifier allows. Order SHALL be newest satisfying bare-keyworded slot first, then newest satisfying tilde-only slot. The probe SHALL stop at the first success and SHALL record that one slot. An unreadable specifier SHALL NOT be probed. The program SHALL NOT run `uv lock`.

#### Scenario: Newest bare success stops the probe

- **WHEN** `requires-python` is `>=3.11`, slots `3.14` and `3.13` have bare keywords, and frozen sync succeeds on `3.14`
- **THEN** the recorded success is slot `3.14`
- **AND** slot `3.13` is not probed

#### Scenario: Bare failure continues to the next bare slot

- **WHEN** frozen sync fails on slot `3.14` and succeeds on slot `3.13`
- **THEN** the recorded success is slot `3.13`
- **AND** a newer tilde-only slot is not probed

#### Scenario: Tilde-only slot after every bare slot fails

- **WHEN** no satisfying bare slot syncs and frozen sync succeeds on tilde-only slot `3.15`
- **THEN** the recorded success is slot `3.15`

#### Scenario: Floor above the plain ceiling

- **WHEN** a candidate requires `>=3.15` and the amd64 plain ceiling slot is `3.14`
- **THEN** that candidate is not selected for the amd64 plain lane

#### Scenario: Upper bound excludes the slot

- **WHEN** a candidate requires `>=3.8,<3.14` and the only inventoried slots are `3.14` and `3.15`
- **THEN** that candidate is not selected for any lane
