# Spec Delta

## MODIFIED Requirements

### Requirement: Keywords match the allowlist

Each craft app ebuild SHALL set `KEYWORDS` to `-*` plus the tilde form of the architectures that `ebuild-architectures` leaves of `amd64`, `x86`, `arm`, `arm64`, `ppc64`, `loong`, `riscv`, `sparc` and `s390`. It SHALL NOT keyword `ppc` or `mips`.

#### Scenario: Keyword string

- **WHEN** Gentoo has every default dependency on all of these except `s390` and `sparc`
- **THEN** `KEYWORDS` is `-* ~amd64 ~arm ~arm64 ~loong ~ppc64 ~riscv ~x86`
