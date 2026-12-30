# Spec Delta

## MODIFIED Requirements

### Requirement: Metadata and KEYWORDS

`DESCRIPTION` SHALL summarize a Cargo subcommand that displays when dependencies are out of date. `HOMEPAGE` SHALL be `https://github.com/kbknapp/cargo-outdated`. `LICENSE` SHALL include `MIT`. `metadata.xml` SHALL declare GitHub remote-id `kbknapp/cargo-outdated`, crates.io remote-id `cargo-outdated`, and a description for every local USE flag. `KEYWORDS` SHALL follow `ebuild-architectures`, in tilde form and without a `-*` token.

#### Scenario: Keywords and upstream identity

- **WHEN** the seed ebuild and `metadata.xml` are inspected
- **THEN** `KEYWORDS` does not include `~s390` while `app-crypt/libsecret` does not name it
- **AND** `metadata.xml` names GitHub `kbknapp/cargo-outdated` and crates.io `cargo-outdated`
- **AND** `metadata.xml` describes each `system-*` flag and `libsecret`
