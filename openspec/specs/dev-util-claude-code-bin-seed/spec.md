# dev-util-claude-code-bin-seed Specification

## Purpose

Seeded overlay package truth for `dev-util/claude-code-bin`: the prebuilt Claude Code CLI, its signed CDN downloads, its USE flags, and its native and Gentoo Prefix install layouts.

## Requirements

### Requirement: Claude Code package identity

The overlay SHALL ship `dev-util/claude-code-bin` as a prebuilt package with `KEYWORDS="-* ~amd64 ~arm64"`, `LICENSE="all-rights-reserved"`, `SLOT="0"`, and homepage `https://claude.com/product/claude-code`. The seed SHALL be two ebuilds with identical bodies, `claude-code-bin-2.1.354.ebuild` and `claude-code-bin-2.1.351.ebuild`, one release behind the `latest` and `stable` channels respectively.

#### Scenario: Seed ebuilds

- **WHEN** the seeded `dev-util/claude-code-bin` directory is inspected
- **THEN** it holds `claude-code-bin-2.1.354.ebuild` and `claude-code-bin-2.1.351.ebuild` with identical bodies
- **AND** `KEYWORDS` is `-* ~amd64 ~arm64` and `LICENSE` is `all-rights-reserved`

### Requirement: CDN downloads follow arch and libc

`SRC_URI` SHALL fetch `claude.zst` from `https://downloads.claude.ai/claude-code-releases/${PV}/<platform>/`. The platform is `linux-x64` (amd64, `elibc_glibc`), `linux-x64-musl` (amd64, `elibc_musl`), `linux-arm64` (arm64, `elibc_glibc`) or `linux-arm64-musl` (arm64, `elibc_musl`). Each SHALL be renamed to `claude-code-${PV}-<platform>.zst`. The ebuild SHALL NOT fetch GitHub release assets, the npm package, or an uncompressed binary.

#### Scenario: glibc amd64 download

- **WHEN** the ebuild's `SRC_URI` is inspected
- **THEN** under `amd64? ( elibc_glibc? ( ... ) )` it fetches `https://downloads.claude.ai/claude-code-releases/${PV}/linux-x64/claude.zst -> claude-code-${PV}-linux-x64.zst`

#### Scenario: Two channel ebuilds share one Manifest

- **WHEN** `claude-code-bin-2.1.354.ebuild` and `claude-code-bin-2.1.351.ebuild` are both in the package directory
- **THEN** the Manifest has a distinct `DIST` line for each version's four `claude-code-<PV>-<platform>.zst` files

### Requirement: Signed checksums verify the download

With `verify-sig`, the ebuild SHALL also fetch `manifest.zst.json` and `manifest.zst.json.sig` for `${PV}`, renamed with `claude-code-${PV}-` in front. Unpacking SHALL verify that signature with `/usr/share/openpgp-keys/anthropic-claude-code.asc` and SHALL require the manifest's `version` to equal `${PV}`. It SHALL then require the selected `.zst` file's SHA-256 to equal that platform's `checksum` in the manifest.

#### Scenario: Tampered download

- **WHEN** the selected `claude-code-${PV}-linux-x64.zst` does not hash to the signed manifest's `linux-x64` checksum
- **THEN** unpacking fails and nothing is installed

#### Scenario: Manifest for another version

- **WHEN** the signed manifest's `version` is not `${PV}`
- **THEN** unpacking fails

#### Scenario: Flag off

- **WHEN** the package is emerged with `verify-sig` disabled
- **THEN** the signature and manifest files are not fetched and only Portage's Manifest checks the download

### Requirement: Verification build dependencies

The `verify-sig` build dependencies SHALL include `sec-keys/openpgp-keys-anthropic-claude-code` and `app-misc/jq`. Neither SHALL be a build dependency when `verify-sig` is disabled.

#### Scenario: Build dependencies follow the flag

- **WHEN** the ebuild's `BDEPEND` is inspected
- **THEN** `sec-keys/openpgp-keys-anthropic-claude-code` and `app-misc/jq` appear only under `verify-sig?`

### Requirement: x86-64-v2 CPU baseline on amd64

`REQUIRED_USE` SHALL contain `amd64? ( cpu_flags_x86_popcnt cpu_flags_x86_sse3 cpu_flags_x86_ssse3 cpu_flags_x86_sse4_1 cpu_flags_x86_sse4_2 )`. The ebuild SHALL NOT require `cpu_flags_x86_avx` or `cpu_flags_x86_avx2`.

#### Scenario: CPU without AVX2

- **WHEN** an amd64 profile sets the five x86-64-v2 flags and not `cpu_flags_x86_avx2`
- **THEN** Portage accepts the package's `REQUIRED_USE`

### Requirement: Optional runtime integrations

`IUSE` SHALL contain `alsa`, `+command-sandbox`, `+system-ripgrep`, `system-certs` and `tmux`. `RDEPEND` SHALL contain `alsa? ( media-libs/alsa-lib )`, `command-sandbox? ( sys-apps/bubblewrap net-misc/socat )`, `system-ripgrep? ( sys-apps/ripgrep[pcre] )`, `system-certs? ( app-misc/ca-certificates )` and `tmux? ( app-misc/tmux )`.

#### Scenario: Default flags

- **WHEN** the package is emerged with default USE
- **THEN** bubblewrap, socat and ripgrep with `pcre` are installed as runtime dependencies
- **AND** alsa-lib, ca-certificates and tmux are not pulled in by this package

### Requirement: Gentoo's Claude Code is blocked

`RDEPEND` SHALL contain the blocker `!dev-util/claude-code`.

#### Scenario: Both installed

- **WHEN** `dev-util/claude-code` is installed and the operator emerges `dev-util/claude-code-bin`
- **THEN** Portage resolves the blocker by uninstalling `dev-util/claude-code`

### Requirement: Native install with a managed-settings drop-in

Without USE `prefix`, the package SHALL install the binary as `/usr/bin/claude` and the file `/etc/claude-code/managed-settings.d/50-claude-code-bin.json`. That file SHALL hold an `env` object with `DISABLE_UPDATES` and `DISABLE_INSTALLATION_CHECKS` set to `1`, plus `USE_BUILTIN_RIPGREP` set to `0` with `system-ripgrep` and `CLAUDE_CODE_CERT_STORE` set to `system` with `system-certs`. It SHALL NOT install `/etc/claude-code/managed-settings.json` or anything under `/opt`.

#### Scenario: Self-update refused

- **WHEN** a user runs `claude update` after a native install
- **THEN** Claude reports that updates are disabled by the administrator and writes nothing under `~/.local`

#### Scenario: Default settings

- **WHEN** the drop-in of a default-USE install is inspected
- **THEN** its `env` sets `DISABLE_UPDATES=1`, `DISABLE_INSTALLATION_CHECKS=1` and `USE_BUILTIN_RIPGREP=0`
- **AND** it does not set `CLAUDE_CODE_CERT_STORE`

### Requirement: Prefix install uses a wrapper

With USE `prefix`, the binary SHALL be `${EPREFIX}/usr/libexec/claude-code-bin/claude`, set to the prefix's loader with `mndz-prefix-loader`. `${EPREFIX}/usr/bin/claude` SHALL be a shell script that exports the variables the native drop-in sets and then runs that binary with every argument. Under `system-certs` it SHALL also export `SSL_CERT_FILE=${EPREFIX}/etc/ssl/certs/ca-certificates.crt`. A prefix install SHALL NOT install a managed-settings file or an env.d file.

#### Scenario: Started from outside a login shell

- **WHEN** an editor started from the host desktop runs `/home/prefix/gentoo/usr/bin/claude update`
- **THEN** Claude reports that updates are disabled and writes nothing under `~/.local`

#### Scenario: Binary uses the prefix loader

- **WHEN** a prefix install's `${EPREFIX}/usr/libexec/claude-code-bin/claude` is inspected
- **THEN** its interpreter is under `${EPREFIX}`

### Requirement: Prebuilt package has no test phase

The ebuild SHALL NOT define `src_test` and SHALL NOT add `test` to `IUSE`. `RESTRICT` SHALL include `bindist`, `mirror` and `strip`. `QA_PREBUILT` SHALL cover `/usr/bin/claude` and `/usr/libexec/claude-code-bin/claude`.

#### Scenario: Not stripped

- **WHEN** the package is installed
- **THEN** the installed binary is byte-identical to the decompressed download, or differs only in its interpreter in a prefix

### Requirement: Shadowing user install is reported

`pkg_postinst` SHALL elog that a `~/.local/bin/claude` left by Anthropic's own installer takes precedence wherever `~/.local/bin` comes first on `PATH`, and that it and `~/.local/share/claude` can be removed.

#### Scenario: Post-install message

- **WHEN** the package is merged
- **THEN** the log names `~/.local/bin/claude` and `~/.local/share/claude`

### Requirement: Package metadata

`metadata.xml` SHALL describe the local flags `command-sandbox`, `system-ripgrep`, `system-certs` and `tmux`, SHALL set `bugs-to` to `https://github.com/anthropics/claude-code/issues`, and SHALL set the GitHub remote id `anthropics/claude-code`.

#### Scenario: Local flags described

- **WHEN** `metadata.xml` is inspected
- **THEN** each of `command-sandbox`, `system-ripgrep`, `system-certs` and `tmux` has a `<flag>` description
