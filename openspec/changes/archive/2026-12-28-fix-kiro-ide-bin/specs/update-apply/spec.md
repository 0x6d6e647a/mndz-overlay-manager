# Spec Delta

## MODIFIED Requirements

### Requirement: Kiro IDE GitMv preserves the ebuild body

A `GitMvAndManifest` apply for `dev-util/kiro-ide-bin` SHALL rename the newest ebuild to the remote PV and SHALL NOT rewrite the ebuild body. The `SRC_URI` filename templates, `IUSE`, the policy file, and the `/opt/kiro` install layout SHALL be unchanged aside from `${PV}` expansion at build time.

#### Scenario: Bump from 1.4.5 keeps the tarball templates

- **WHEN** apply bumps `kiro-ide-bin` from `1.4.5` to `1.4.10`
- **THEN** the new ebuild is `kiro-ide-bin-1.4.10.ebuild`
- **AND** `kiro-ide-bin-1.4.5.ebuild` is not left as a second live ebuild
- **AND** the body still contains `kiro-ide-${PV}-stable-linux-x64.tar.gz` and `kiro-ide-${PV}-stable-linux-arm64.tar.gz`
- **AND** `IUSE` still enables `command-sandbox` by default and lists `microsoft-auth`
- **AND** the body still installs `/opt/kiro` and `/etc/kiro/policy.json`
