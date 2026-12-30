# Spec Delta

## MODIFIED Requirements

### Requirement: KEYWORDS and bubblewrap

`KEYWORDS` SHALL follow `ebuild-architectures`, in tilde form and without a `-*` token. The ebuild SHALL runtime-depend on `sys-apps/bubblewrap` without a condition, so an architecture without that package SHALL NOT be listed.

#### Scenario: Keyword set

- **WHEN** the sbcl lanes cover `amd64`, `ppc`, `ppc64`, `riscv`, `sparc`, `x86` and `x64-macos`, and `sys-apps/bubblewrap` names neither `sparc` nor `x64-macos`
- **THEN** `KEYWORDS` is `~amd64 ~ppc ~ppc64 ~riscv ~x86`
- **AND** bubblewrap is in `RDEPEND`
