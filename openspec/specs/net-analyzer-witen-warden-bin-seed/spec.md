# net-analyzer-witen-warden-bin-seed Specification

## Purpose

Seeded overlay package truth for `net-analyzer/witen-warden-bin`: the prebuilt Witen Warden firewall agent, its version-templated Linux distfiles, its account packages, its install layout, and its refusal to install in a prefix.

## Requirements

### Requirement: Version-templated distfiles

`SRC_URI` SHALL download both of the following for the ebuild PV:

- `https://www.witenlabs.com/api/releases/warden/artifacts/witen-warden-${PV}-linux-amd64-glibc.tar.gz`
- `https://www.witenlabs.com/api/releases/warden/artifacts/witen-warden_${PV}-1_amd64.deb`

The Debian artifact revision in that URL SHALL stay `-1`. A later `GitMvAndManifest` bump SHALL change only the filename PV and SHALL preserve both URL shapes.

#### Scenario: Both artifacts follow PV

- **WHEN** the ebuild `SRC_URI` is inspected
- **THEN** it contains `witen-warden-${PV}-linux-amd64-glibc.tar.gz`
- **AND** it contains `witen-warden_${PV}-1_amd64.deb`

### Requirement: Install layout

`src_install` SHALL install the upstream binary at `/usr/bin/warden`. It SHALL install the systemd unit `witen-warden.service` and the helper scripts `prepare-state`, `prepare-log-access`, `prepare-confinement`, `prepare-ssh-facts`, and `smoke-journal` under `/usr/libexec/witen-warden/`. It SHALL install an OpenRC init script and conf.d whose command path is `/usr/bin/warden`. It SHALL install `/etc/witen/warden.toml`, the logrotate policy, and the upstream man pages. When `bash-completion` is enabled, it SHALL install the upstream bash completion file at `/usr/share/bash-completion/completions/warden`. When `bash-completion` is disabled, that file SHALL NOT be installed. The package SHALL NOT run the portable `install.sh` and SHALL NOT run Debian maintainer scripts. Installing or upgrading the package SHALL NOT enable the service and SHALL NOT start or restart it.

#### Scenario: Command and service names

- **WHEN** the package is installed
- **THEN** `/usr/bin/warden` exists and is executable
- **AND** the OpenRC init script and conf.d name `/usr/bin/warden` as the command
- **AND** the systemd unit's `ExecStart` names `/usr/bin/warden`
- **AND** user and group `witen-warden` exist
- **AND** the `witen-warden` service is not enabled and is not running solely because the package was installed or upgraded

#### Scenario: Every helper the unit calls is installed

- **WHEN** the package is installed and the `ExecStartPre` lines of `witen-warden.service` are inspected
- **THEN** each `/usr/libexec/witen-warden/` program they name exists and is executable

#### Scenario: Configuration is installed once

- **WHEN** the package is installed and `/etc/witen/warden.toml` was absent
- **THEN** `/etc/witen/warden.toml` is installed from the upstream default
- **AND** its mode is `0640` and its group is `witen-warden`

#### Scenario: Bash completion is installed when enabled

- **WHEN** the package is installed with `bash-completion` enabled
- **THEN** `/usr/share/bash-completion/completions/warden` is installed
- **AND** the systemd unit, the OpenRC init script, and the logrotate policy are still installed

#### Scenario: Bash completion is omitted when disabled

- **WHEN** the package is installed with `bash-completion` disabled
- **THEN** `/usr/share/bash-completion/completions/warden` is not installed
- **AND** the systemd unit, the OpenRC init script, and the logrotate policy are still installed

### Requirement: Dependencies and USE flags

The ebuild SHALL RDEPEND on nftables, ca-certificates, acl, `virtual/logger`, `acct-group/witen-warden`, and `acct-user/witen-warden`. `IUSE` SHALL include `iptables`, disabled by default, and enabling it SHALL add an iptables dependency. `IUSE` SHALL include `bash-completion`, disabled by default, and enabling it SHALL add a dependency on `app-shells/bash-completion`. With `bash-completion` disabled, `app-shells/bash-completion` SHALL NOT be a dependency. `IUSE` SHALL NOT include `test`.

#### Scenario: Default dependencies

- **WHEN** the ebuild is inspected with default USE
- **THEN** nftables, ca-certificates, acl, `virtual/logger`, `acct-group/witen-warden`, and `acct-user/witen-warden` are dependencies
- **AND** `iptables` is not enabled by default
- **AND** `bash-completion` is not enabled by default
- **AND** `IUSE` does not include `test`

#### Scenario: bash-completion enabled adds its dependency

- **WHEN** the ebuild is inspected with `bash-completion` enabled
- **THEN** `app-shells/bash-completion` is a dependency

#### Scenario: bash-completion disabled omits its dependency

- **WHEN** the ebuild is inspected with `bash-completion` disabled
- **THEN** `app-shells/bash-completion` is not a dependency

### Requirement: Prebuilt package has no test phase

The ebuild SHALL NOT define `src_test`. `RESTRICT` SHALL include `bindist`, `mirror`, and `strip`. `QA_PREBUILT` SHALL cover `/usr/bin/warden`.

#### Scenario: No test USE

- **WHEN** the ebuild is inspected
- **THEN** it has no `src_test`
- **AND** `RESTRICT` includes `bindist`, `mirror`, and `strip`
- **AND** `QA_PREBUILT` covers `/usr/bin/warden`

### Requirement: Safe version smoke

With the package installed and `witen-warden` not started, `warden --version` SHALL print `warden` followed by the installed PV, and `warden version --json` SHALL report that same version. `warden validate` against the installed config SHALL report `config`, `config_schema`, `actuator`, and `firewall_nft` as ok. The overall validate status MAY be failed while the daemon is stopped. The admin socket, the nftables hook, and the live source check are not required to pass in that state.

#### Scenario: Version matches the installed PV

- **WHEN** any version of `witen-warden-bin` is installed and the service is stopped
- **THEN** `warden --version` prints `warden` and that ebuild's PV
- **AND** `warden version --json` reports the same version
- **AND** `warden validate` reports `config`, `config_schema`, `actuator`, and `firewall_nft` as ok

### Requirement: Warden is a prebuilt amd64 package

The overlay SHALL ship `net-analyzer/witen-warden-bin` as a prebuilt package. `KEYWORDS` SHALL be `-* ~amd64`. `LICENSE` SHALL be `all-rights-reserved`. The homepage SHALL be `https://www.witenlabs.com`.

#### Scenario: Live ebuild identity

- **WHEN** the newest `net-analyzer/witen-warden-bin` ebuild is inspected
- **THEN** `KEYWORDS` is `-* ~amd64`
- **AND** `LICENSE` is `all-rights-reserved`
- **AND** the homepage is `https://www.witenlabs.com`

### Requirement: AppArmor and cron dependencies follow USE

`IUSE` SHALL include `apparmor`, disabled by default, and `systemd`. Enabling `apparmor` SHALL add dependencies on `sys-apps/apparmor` and `sec-policy/apparmor-profiles`. Disabling `systemd` SHALL add a dependency on `virtual/cron`.

#### Scenario: AppArmor dependencies

- **WHEN** the ebuild is inspected with `apparmor` enabled
- **THEN** `sys-apps/apparmor` and `sec-policy/apparmor-profiles` are dependencies
- **AND** with `apparmor` disabled neither is a dependency

#### Scenario: cron dependency

- **WHEN** the ebuild is inspected with `systemd` disabled
- **THEN** `virtual/cron` is a dependency
- **AND** with `systemd` enabled it is not

### Requirement: Warden account packages

The overlay SHALL ship `acct-group/witen-warden`, `acct-group/witen-plugins`, and `acct-user/witen-warden`, built on Gentoo's `acct-group` and `acct-user` eclasses, without a fixed user or group ID. The user SHALL have primary group `witen-warden`, supplementary group `witen-plugins`, home `/var/lib/witen` with mode `0700`, and shell `/sbin/nologin`.

#### Scenario: Fresh install

- **WHEN** `net-analyzer/witen-warden-bin` is installed on a system without Warden accounts
- **THEN** user `witen-warden` exists with primary group `witen-warden`, membership in `witen-plugins`, home `/var/lib/witen` and shell `/sbin/nologin`
- **AND** `/var/lib/witen` has mode `0700` and belongs to `witen-warden:witen-warden`

#### Scenario: Accounts from an earlier revision

- **WHEN** an earlier ebuild created user and group `witen-warden` and the package is upgraded
- **THEN** their numeric IDs, the home directory and the files in it are unchanged

### Requirement: Warden ebuild creates no accounts

The `net-analyzer/witen-warden-bin` ebuild SHALL NOT create or change users or groups itself. `acct-group/witen-warden` SHALL be installed before `src_install` gives the configuration file to that group.

#### Scenario: No account commands

- **WHEN** the ebuild is inspected
- **THEN** it does not call `groupadd`, `useradd`, `groupmod`, or `usermod`

### Requirement: Warden refuses a prefix

`net-analyzer/witen-warden-bin` SHALL NOT be installable in a Gentoo Prefix. `REQUIRED_USE` SHALL contain `!prefix`, and `pkg_pretend` SHALL fail in a prefix with a message that gives the reason. The ebuild SHALL state that reason in a comment next to `REQUIRED_USE`.

#### Scenario: Pretend in a prefix

- **WHEN** a prefix user runs `emerge --pretend net-analyzer/witen-warden-bin`
- **THEN** emerge exits non-zero and names the unsatisfied constraint `!prefix`

#### Scenario: Native install

- **WHEN** the package is installed on a system that is not a prefix
- **THEN** neither refusal applies

### Requirement: Log access repair on systemd

The package SHALL install upstream's `witen-warden-log-access` service, path, and timer units whatever the USE flags are.

#### Scenario: Units the service wants

- **WHEN** the package is installed and `witen-warden.service` is started under systemd
- **THEN** `witen-warden-log-access.timer` and `witen-warden-log-access.path` are found and active

### Requirement: Log access repair on OpenRC

With `systemd` disabled, the package SHALL install upstream's cron script as `/usr/libexec/witen-warden/log-access-cron` and its schedule as `/etc/cron.d/witen-warden-log-access`. With `systemd` enabled, it SHALL install neither.

#### Scenario: OpenRC profile

- **WHEN** the package is installed with `systemd` disabled
- **THEN** `/etc/cron.d/witen-warden-log-access` runs `/usr/libexec/witen-warden/log-access-cron`, which exists and is executable

#### Scenario: systemd profile

- **WHEN** the package is installed with `systemd` enabled
- **THEN** neither file is installed

### Requirement: AppArmor confinement is optional

With `apparmor` enabled, the package SHALL install upstream's profile as `/etc/apparmor.d/usr.bin.warden` and upstream's `witen-warden-confinement` service, path, and timer units. With `apparmor` disabled, it SHALL install none of them.

#### Scenario: Flag enabled

- **WHEN** the package is installed with `apparmor` enabled
- **THEN** the profile and the three confinement units are installed
- **AND** `apparmor_parser` parses the profile without error

#### Scenario: Flag disabled

- **WHEN** the package is installed with `apparmor` disabled
- **THEN** neither the profile nor any confinement unit is installed
- **AND** `prepare-confinement` is still installed, because `witen-warden.service` calls it
