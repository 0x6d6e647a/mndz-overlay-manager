# Spec Delta

## MODIFIED Requirements

### Requirement: Metadata and KEYWORDS

`DESCRIPTION` SHALL summarize a Cargo subcommand that checks and applies updates to installed executables. `HOMEPAGE` SHALL be `https://github.com/nabijaczleweli/cargo-update`. `metadata.xml` SHALL declare GitHub remote-id `nabijaczleweli/cargo-update` and crates.io remote-id `cargo-update`. `KEYWORDS` SHALL follow `ebuild-architectures`, in tilde form and without a `-*` token.

#### Scenario: Keywords and upstream identity

- **WHEN** the seed ebuild and `metadata.xml` are inspected
- **THEN** `KEYWORDS` does not include `~loong`, `~mips` or `~s390` while `app-text/ronn-ng` names none of them
- **AND** `metadata.xml` names GitHub `nabijaczleweli/cargo-update` and crates.io `cargo-update`
