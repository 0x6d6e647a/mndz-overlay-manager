# Spec Delta

## ADDED Requirements

### Requirement: Build-time SBCL paths follow the build root

While building, the ebuild SHALL take the Gentoo `USE=source` SBCL sources behind the synthetic source root, and any `SBCL_HOME` default it sets, from the build root (`BROOT`) of the SBCL that runs the build, not from a literal `/usr`. An `SBCL_HOME` already set in the build environment SHALL be kept.

#### Scenario: Gentoo Prefix build

- **WHEN** the package is built in a prefix at `/home/prefix/gentoo` against SBCL with `USE=source`
- **THEN** the build finds the SBCL sources under `/home/prefix/gentoo/usr/lib64/sbcl/src` (or the libdir in use)
- **AND** it does not fail with `Gentoo SBCL sources missing at /usr/lib64/sbcl/src`

#### Scenario: Native build

- **WHEN** the package is built with an empty `BROOT`
- **THEN** the build uses `/usr/$(get_libdir)/sbcl/src`

#### Scenario: Every retained version

- **WHEN** more than one autolith version stays in the overlay
- **THEN** each retained version satisfies this requirement
