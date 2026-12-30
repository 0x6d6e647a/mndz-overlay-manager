# Spec Delta

## MODIFIED Requirements

### Requirement: Metadata and KEYWORDS

`metadata.xml` SHALL declare GitHub remote-id `taiki-e/cargo-llvm-cov` and a crates.io remote-id `cargo-llvm-cov`. `KEYWORDS` SHALL follow `ebuild-architectures`, in tilde form and without a `-*` token.

#### Scenario: Metadata identity

- **WHEN** `metadata.xml` and the ebuild are inspected
- **THEN** `metadata.xml` declares remote-id type `github` with value `taiki-e/cargo-llvm-cov`
- **AND** `metadata.xml` declares remote-id type `crates` with value `cargo-llvm-cov`
- **AND** `KEYWORDS` does not include `~s390` while `llvm-core/llvm` does not name it
