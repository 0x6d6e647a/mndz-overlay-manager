# dev-util-kiro-cli-bin-seed Specification

## Purpose

Seeded overlay package truth for `dev-util/kiro-cli-bin`: the prebuilt Kiro CLI, its libc-selected headless archives, and the `/usr/bin` install.

## Requirements

### Requirement: Kiro CLI package identity

The overlay SHALL ship `dev-util/kiro-cli-bin` as a prebuilt package. The seed ebuild SHALL be `kiro-cli-bin-2.31.1.ebuild`. `KEYWORDS` SHALL be `-* ~amd64 ~arm64`. `LICENSE` SHALL be `all-rights-reserved`. The homepage SHALL be `https://kiro.dev/cli`.

#### Scenario: Seed ebuild is 2.31.1 for both arches

- **WHEN** the seed `dev-util/kiro-cli-bin` ebuild is inspected
- **THEN** its filename is `kiro-cli-bin-2.31.1.ebuild`
- **AND** `KEYWORDS` is `-* ~amd64 ~arm64`
- **AND** `LICENSE` is `all-rights-reserved`
- **AND** the homepage is `https://kiro.dev/cli`

### Requirement: Headless archives follow the profile libc

`SRC_URI` SHALL use `https://desktop-release.q.us-east-1.amazonaws.com/${PV}/`. `elibc_glibc` SHALL select `kirocli-x86_64-linux.tar.gz` on amd64 and `kirocli-aarch64-linux.tar.gz` on arm64. `elibc_musl` SHALL select `kirocli-x86_64-linux-musl.tar.gz` on amd64 and `kirocli-aarch64-linux-musl.tar.gz` on arm64. The ebuild SHALL NOT list those expand flags in `IUSE`. It SHALL NOT name `kiro-cli.deb`, `kiro-cli.appimage`, or `prod.download.desktop.kiro.dev`.

#### Scenario: glibc amd64 uses the gnu headless archive

- **WHEN** the ebuild `SRC_URI` is inspected
- **THEN** the `elibc_glibc` amd64 URI ends in `${PV}/kirocli-x86_64-linux.tar.gz` on `desktop-release.q.us-east-1.amazonaws.com`
- **AND** the `elibc_glibc` arm64 URI ends in `${PV}/kirocli-aarch64-linux.tar.gz` on that host

#### Scenario: musl arm64 uses the musl headless archive

- **WHEN** the ebuild `SRC_URI` is inspected
- **THEN** the `elibc_musl` amd64 URI ends in `${PV}/kirocli-x86_64-linux-musl.tar.gz`
- **AND** the `elibc_musl` arm64 URI ends in `${PV}/kirocli-aarch64-linux-musl.tar.gz`

#### Scenario: IDE and full CLI packages are absent

- **WHEN** the ebuild is inspected
- **THEN** `IUSE` does not contain `elibc_glibc` or `elibc_musl`
- **AND** the ebuild text does not contain `kiro-cli.deb`, `kiro-cli.appimage`, or `prod.download.desktop.kiro.dev`

### Requirement: One CLI binary and no legacy names

`src_install` SHALL install `kiro-cli` at `/usr/bin` and SHALL NOT install `kiro-cli-chat`, `kiro-cli-term`, `q`, or `qchat`. The package SHALL NOT run upstream `install.sh` and SHALL NOT install a wrapper. On glibc, the package SHALL also install kiro-cli's embedded runtime under `/usr/lib/kiro-cli` (see "Runtime is installed with the package").

#### Scenario: Installed command is kiro-cli

- **WHEN** the package is installed
- **THEN** `/usr/bin/kiro-cli` exists
- **AND** this package does not provide `/usr/bin/kiro-cli-chat`, `/usr/bin/kiro-cli-term`, `/usr/bin/q`, or `/usr/bin/qchat`

#### Scenario: Ebuild does not wrap or run install.sh

- **WHEN** the ebuild is inspected
- **THEN** it does not run `install.sh`
- **AND** it does not install a wrapper

### Requirement: glibc floor only on the gnu build

When `elibc_glibc` is set, `RDEPEND` SHALL include `>=sys-libs/glibc-2.34`. When `elibc_musl` is set, `RDEPEND` SHALL NOT include `sys-libs/glibc` and SHALL NOT include `sys-libs/musl`.

#### Scenario: Musl adds no libc atom

- **WHEN** the ebuild `RDEPEND` is inspected
- **THEN** `>=sys-libs/glibc-2.34` appears only under `elibc_glibc`
- **AND** `sys-libs/musl` is absent

### Requirement: Autoupdate is an elog, not a home write

`pkg_postinst` SHALL elog `kiro-cli settings app.disableAutoupdates true`. The ebuild SHALL NOT write `~/.kiro/settings/cli.json` and SHALL NOT assign `KIRO_HOME`. A native install SHALL NOT assign `KIRO_NO_AUTO_UPDATE`; a Gentoo Prefix install sets it as "Prefix install turns off auto-update" requires.

#### Scenario: Postinst names the setting and does not export it

- **WHEN** the ebuild is inspected
- **THEN** `pkg_postinst` includes `kiro-cli settings app.disableAutoupdates true`
- **AND** the ebuild does not assign `KIRO_HOME`
- **AND** a native install provides no env.d file that assigns `KIRO_NO_AUTO_UPDATE`

### Requirement: Prebuilt package has no test phase

The ebuild SHALL NOT define `src_test` and SHALL NOT add `test` to `IUSE`. `RESTRICT` SHALL include `bindist`, `mirror`, and `strip`. `QA_PREBUILT` SHALL cover `/usr/bin/kiro-cli` and the installed runtime under `/usr/lib/kiro-cli`.

#### Scenario: No test USE

- **WHEN** the ebuild is inspected
- **THEN** it has no `src_test`
- **AND** `IUSE` does not include `test`
- **AND** `RESTRICT` includes `bindist`, `mirror`, and `strip`
- **AND** `QA_PREBUILT` names `/usr/bin/kiro-cli` and `/usr/lib/kiro-cli`
- **AND** `QA_PREBUILT` does not name `kiro-cli-chat` or `kiro-cli-term`

### Requirement: Upstream metadata points at the CLI

`metadata.xml` SHALL set `bugs-to` to `https://github.com/kirodotdev/Kiro/issues` and a website remote id of `https://kiro.dev/cli`. It SHALL NOT set a GitHub remote id.

#### Scenario: Issue tracker without a source remote

- **WHEN** `metadata.xml` is inspected
- **THEN** `bugs-to` is `https://github.com/kirodotdev/Kiro/issues`
- **AND** the website remote id is `https://kiro.dev/cli`
- **AND** no `remote-id` has type `github`

### Requirement: Runtime is installed with the package

On glibc, the package SHALL install kiro-cli's embedded runtime, as kiro-cli itself extracts it, at `/usr/lib/kiro-cli/<PV>-<hash>/` with its completion marker, and SHALL fail the build when that marker is missing. kiro-cli SHALL then use the installed runtime and SHALL NOT extract one into the user's home. A musl install SHALL NOT install the runtime.

#### Scenario: V3 uses the installed runtime

- **WHEN** the package is installed on glibc and a user starts `kiro-cli acp --agent-engine v3`
- **THEN** the session starts with the runtime under `/usr/lib/kiro-cli`
- **AND** `~/.local/share/kiro-cli/runtime` and `~/.local/share/kiro-cli/node` are not created

#### Scenario: Extraction fails during the build

- **WHEN** the runtime extraction in the build writes no completed runtime directory
- **THEN** the build fails instead of installing a package without a runtime

#### Scenario: musl keeps the single binary

- **WHEN** the package is installed with `elibc_musl`
- **THEN** it installs `/usr/bin/kiro-cli` only

### Requirement: Prefix executables use the prefix loader

In a Gentoo Prefix, `/usr/bin/kiro-cli` and every ELF executable under `/usr/lib/kiro-cli` that names an interpreter SHALL name the same interpreter as the prefix's `bash`, and the build SHALL run kiro-cli only after its own interpreter is set. Native installs SHALL keep upstream's interpreters. patchelf SHALL be a build dependency only with `USE=prefix`.

#### Scenario: V3 in a prefix on an older host

- **WHEN** the package is installed in a Gentoo Prefix whose host glibc is older than kiro-cli requires, and kiro-cli runs from a prefix login shell
- **THEN** `kiro-cli --version` exits `0` and the runtime's `node` loads every library it needs
- **AND** `kiro-cli acp --agent-engine v3` creates a session

#### Scenario: Native install is untouched

- **WHEN** the package is installed natively
- **THEN** `/usr/bin/kiro-cli` and the runtime's executables name upstream's interpreters
- **AND** `dev-util/patchelf` is a build dependency only with `USE=prefix`

### Requirement: Prefix runtime is locked against rewrites

In a Gentoo Prefix, `/usr/lib/kiro-cli` and every directory beneath it SHALL be mode `0555` once the package is merged, so kiro-cli cannot replace, prune, or rename the installed runtime. Merging, upgrading, reinstalling, and unmerging the package SHALL still succeed and leave no stray runtime directory. Native installs SHALL keep normal modes.

#### Scenario: Hand-run extraction cannot replace the runtime

- **WHEN** the prefix owner runs `kiro-cli _ extract-runtime` after the package is merged
- **THEN** it fails with a permission error
- **AND** the runtime's `node` still names the prefix's loader and V3 still starts

#### Scenario: Upgrade and unmerge stay clean

- **WHEN** the package is upgraded to a new PV, reinstalled, or unmerged in a prefix
- **THEN** the merge succeeds, the previous `<PV>-<hash>` directory is removed, and after an upgrade or reinstall the tree is locked again
- **AND** an unmerge removes `/usr/lib/kiro-cli`

### Requirement: Prefix install turns off auto-update

In a Gentoo Prefix, the package SHALL set `KIRO_NO_AUTO_UPDATE=1` for prefix login shells through an env.d file, so kiro-cli does not replace the Portage-installed binary with an upstream build that names the host loader. Native installs SHALL NOT set it.

#### Scenario: Prefix login shell has the setting

- **WHEN** the package is installed in a prefix and a prefix login shell starts
- **THEN** `KIRO_NO_AUTO_UPDATE` is `1` in that shell's environment

#### Scenario: Native login shell does not

- **WHEN** the package is installed natively and a login shell starts
- **THEN** `KIRO_NO_AUTO_UPDATE` is not set by this package

### Requirement: Postinst notes name the limits

`pkg_postinst` SHALL elog that an older `~/.local/share/kiro-cli/runtime` can be deleted. In a Gentoo Prefix it SHALL also elog that kiro-cli must start from a prefix login shell for V3, that `kiro-cli update` and `kiro-cli _ extract-runtime` break the install until it is re-emerged. With `elibc_musl` it SHALL elog that interactive chat and V3 do not work and name `chat --no-interactive` and `acp --agent-engine v2`.

#### Scenario: Prefix notes

- **WHEN** the package is merged in a Gentoo Prefix
- **THEN** the merge log names the prefix login shell, `kiro-cli update`, and `extract-runtime`

#### Scenario: musl notes

- **WHEN** the package is merged with `elibc_musl`
- **THEN** the merge log names `chat --no-interactive` and `acp --agent-engine v2`
- **AND** a glibc merge does not print the musl note
