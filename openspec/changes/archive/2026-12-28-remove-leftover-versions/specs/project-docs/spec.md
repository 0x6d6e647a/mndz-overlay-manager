# Spec Delta

## ADDED Requirements

### Requirement: README documents leftover versions

`README.md` SHALL state which versions of a package without release channels stay in the overlay, that `update` removes the others as its last step after smoke testing the versions that stay, and that a run which selects only another package leaves them. It SHALL show the `PV -> removed` line that `outdated` and `update` print, and SHALL say that removing an ebuild uninstalls nothing.

#### Scenario: Operator sees a removal line

- **WHEN** `outdated` prints `dev-lang/bun-bin 1.3.14 -> removed` and the operator reads the `outdated` and `update` sections of `README.md`
- **THEN** the text explains why the version is listed, when `update` removes it, and what keeps a version in the overlay
