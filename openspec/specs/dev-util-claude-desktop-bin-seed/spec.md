# dev-util-claude-desktop-bin-seed Specification

## Purpose

Seeded overlay package truth for `dev-util/claude-desktop-bin`: the prebuilt Claude Desktop app from Anthropic's apt repository, its USE flags, its Cowork parts, and its native and Gentoo Prefix install layouts.

## Requirements

### Requirement: Claude Desktop package identity

The overlay SHALL ship `dev-util/claude-desktop-bin` as a prebuilt package with `KEYWORDS="-* ~amd64 ~arm64"`, `LICENSE="all-rights-reserved"`, `SLOT="0"`, and homepage `https://claude.com/download`. The introduced ebuild SHALL be `claude-desktop-bin-20.3155.1.ebuild`, one release behind the newest one in Anthropic's index.

#### Scenario: Introduced ebuild

- **WHEN** the introduced `dev-util/claude-desktop-bin` directory is inspected
- **THEN** its only ebuild is `claude-desktop-bin-20.3155.1.ebuild`
- **AND** `KEYWORDS` is `-* ~amd64 ~arm64` and `LICENSE` is `all-rights-reserved`

### Requirement: Apt pool downloads

`SRC_URI` SHALL fetch `claude-desktop_${PV}_amd64.deb` for amd64 and `claude-desktop_${PV}_arm64.deb` for arm64 from `https://downloads.claude.ai/claude-desktop/apt/stable/pool/main/c/claude-desktop/`. The version SHALL appear only as `${PV}`.

#### Scenario: One download per architecture

- **WHEN** the ebuild's `SRC_URI` is inspected
- **THEN** `claude-desktop_${PV}_amd64.deb` is under `amd64?` and `claude-desktop_${PV}_arm64.deb` is under `arm64?`
- **AND** the Manifest has one `DIST` line for each file

### Requirement: Install layout

The package SHALL install the upstream app tree at `/opt/claude-desktop`, the command `/usr/bin/claude-desktop`, the desktop entry `com.anthropic.Claude.desktop`, the hicolor icons, and the upstream MIME types. It SHALL NOT install the bundled `virtiofsd`, an apt source or a signing key, and SHALL NOT run the Debian maintainer scripts.

#### Scenario: Sign-in link is registered

- **WHEN** the package is installed and the desktop database is queried for `x-scheme-handler/claude`
- **THEN** it names `com.anthropic.Claude.desktop`

#### Scenario: Nothing from the Debian packaging

- **WHEN** the package is installed
- **THEN** it owns no file under `/etc/apt` or `/usr/share/keyrings`
- **AND** `/opt/claude-desktop/resources/virtiofsd` is absent

### Requirement: Desktop entry names the prefix command

Natively, the desktop entry SHALL be the upstream file. In a Gentoo Prefix, every `Exec` line SHALL start with `${EPREFIX}/usr/bin/claude-desktop`, so that a host desktop or browser whose `PATH` lacks the prefix can start the app and return a sign-in link to it.

#### Scenario: Host browser returns a sign-in link

- **WHEN** the package is installed in a Gentoo Prefix at `/home/prefix/gentoo`
- **THEN** each `Exec` line of the installed desktop entry starts with `/home/prefix/gentoo/usr/bin/claude-desktop`

#### Scenario: Native entry

- **WHEN** the package is installed natively
- **THEN** the installed desktop entry is identical to the one in the `.deb`

### Requirement: Unconditional runtime dependencies

`RDEPEND` SHALL list every package whose library the app links, and SHALL include `app-crypt/libsecret`, `sys-apps/xdg-desktop-portal`, `x11-misc/xdg-utils` and `>=sys-libs/glibc-2.34`. Libraries that the app only loads when present SHALL be behind a USE flag.

#### Scenario: Linked libraries resolve

- **WHEN** the package is installed with every optional flag off
- **THEN** the dynamic loader finds every library that `/opt/claude-desktop/claude-desktop` links

### Requirement: Optional integrations

`IUSE` SHALL be `apparmor +command-sandbox cowork gnome libnotify pulseaudio suid wayland`. `RDEPEND` SHALL contain `command-sandbox? ( net-misc/socat sys-apps/bubblewrap )`, `gnome? ( dev-libs/gjs )`, `libnotify? ( x11-libs/libnotify )`, `pulseaudio? ( media-libs/libpulse )` and `x11-libs/gtk+:3[X,wayland?]`.

#### Scenario: Profile decides the desktop flags

- **WHEN** the package is emerged on a desktop profile that sets `libnotify`, `pulseaudio` and `wayland`
- **THEN** all three are enabled without a `package.use` entry

#### Scenario: Profile without the desktop flags

- **WHEN** the profile sets none of those three flags
- **THEN** Portage does not rebuild `x11-libs/gtk+` for Wayland and does not pull in `x11-libs/libnotify` or `media-libs/libpulse` for this package

#### Scenario: App starts without libnotify

- **WHEN** the package is installed with `USE=-libnotify` and `x11-libs/libnotify` is absent
- **THEN** the app starts and its own notifications still reach the desktop's notification service

### Requirement: GNOME search provider follows its flag

With `gnome`, the package SHALL install the upstream search provider and its D-Bus service. The service SHALL start `${EPREFIX}/usr/bin/gjs` with the script under `${EPREFIX}/opt/claude-desktop`. With `gnome` disabled, neither file SHALL be installed.

#### Scenario: Provider starts from the installed path

- **WHEN** the package is installed with `USE=gnome` and the search provider's D-Bus name is called
- **THEN** the service starts and answers

#### Scenario: Upstream changes the service command

- **WHEN** the service in the `.deb` no longer has the command that the ebuild rewrites
- **THEN** the build fails instead of installing a service that cannot start

### Requirement: Sandbox helper

`/opt/claude-desktop/chrome-sandbox` SHALL be mode `0755` unless `suid` is enabled, in which case it SHALL be mode `4755`. The `claude-desktop` command SHALL NOT pass `--no-sandbox`.

#### Scenario: Default install

- **WHEN** the package is installed with `USE=-suid`
- **THEN** `/opt/claude-desktop/chrome-sandbox` is mode `0755`

#### Scenario: Host without user namespaces

- **WHEN** the package is installed with `USE=suid` on a host where unprivileged user namespaces are off
- **THEN** `/opt/claude-desktop/chrome-sandbox` is mode `4755` and the app starts with its sandbox

### Requirement: AppArmor profile is flag-gated

With `apparmor`, the package SHALL install `/etc/apparmor.d/claude-desktop`, attached to `${EPREFIX}/opt/claude-desktop/claude-desktop`, which allows user namespaces and does not otherwise confine the app. A native install SHALL then depend on `>=sec-policy/apparmor-profiles-4.1.1` and `sys-apps/apparmor`; in a Gentoo Prefix, the flag SHALL add no dependency. With the flag off, the profile SHALL NOT be installed.

#### Scenario: Kernel that restricts user namespaces

- **WHEN** AppArmor restricts unprivileged user namespaces and the profile is loaded
- **THEN** the app starts with its sandbox

#### Scenario: AppArmor too old for the profile

- **WHEN** a native operator's keywords accept only `sec-policy/apparmor-profiles` below `4.1.1`
- **THEN** Portage refuses `USE=apparmor` and names the versions that would satisfy it

#### Scenario: Gentoo Prefix

- **WHEN** the package is emerged with `USE=apparmor` in a Gentoo Prefix
- **THEN** the install succeeds without `sec-policy/apparmor-profiles` and `sys-apps/apparmor`
- **AND** the profile is at `${EPREFIX}/etc/apparmor.d/claude-desktop`

### Requirement: Cowork parts

With `cowork`, `RDEPEND` SHALL contain `app-emulation/virtiofsd` and `app-emulation/qemu[seccomp,slirp]` with the softmmu target of the architecture. The package SHALL link qemu's own raw firmware images at `/usr/share/OVMF/OVMF_CODE_4M.fd` and `OVMF_VARS_4M.fd` on amd64, and at `/usr/share/AAVMF/AAVMF_CODE.fd` and `AAVMF_VARS.fd` on arm64. With the flag off, it SHALL install none of these links.

#### Scenario: Firmware is a raw image

- **WHEN** the package is installed with `USE=cowork` on amd64 and qemu opens `/usr/share/OVMF/OVMF_CODE_4M.fd` as a raw flash image
- **THEN** the firmware boots

#### Scenario: Both architectures offer the flag

- **WHEN** the ebuild's `cowork` dependencies are inspected
- **THEN** amd64 requires `qemu_softmmu_targets_x86_64` and arm64 requires `qemu_softmmu_targets_aarch64`

### Requirement: Cowork uses the prefix's parts in a prefix

In a Gentoo Prefix with `cowork`, the installed app SHALL look for qemu, the firmware and virtiofsd under `${EPREFIX}`, not at the host paths that upstream builds in. The app tree SHALL otherwise be upstream's, apart from the loader and the removed `virtiofsd`. Native installs and prefix installs without `cowork` SHALL keep upstream's app archive unchanged.

#### Scenario: Host has no qemu

- **WHEN** the package is installed with `USE=cowork` in a Gentoo Prefix whose host has no qemu, OVMF or virtiofsd
- **THEN** the app finds all three under `${EPREFIX}`

#### Scenario: Native archive

- **WHEN** the package is installed natively with `USE=cowork`
- **THEN** `/opt/claude-desktop/resources/app.asar` is byte-identical to upstream's

### Requirement: Changed Cowork paths stop the build

A prefix build with `cowork` SHALL fail, naming the path, when the app archive does not contain each path it redirects exactly once. It SHALL NOT install an app whose Cowork paths were only partly redirected.

#### Scenario: Upstream renames a path

- **WHEN** a new release no longer contains `"/usr/libexec/virtiofsd"`, or contains it twice
- **THEN** the prefix build fails with a message that names the path
- **AND** a prefix build of the same release with `USE=-cowork` succeeds

### Requirement: Command link follows the install root

Natively, `/usr/bin/claude-desktop` SHALL be a relative symlink to `/opt/claude-desktop/claude-desktop`. In a Gentoo Prefix, it SHALL be a shell wrapper that puts `${EPREFIX}/etc/fonts` first in `FONTCONFIG_PATH`, keeps any value already set after it, and `exec`s `${EPREFIX}/opt/claude-desktop/claude-desktop` with its arguments.

#### Scenario: Native link

- **WHEN** the package is installed without `USE=prefix`
- **THEN** `/usr/bin/claude-desktop` is a symlink with a relative target that resolves to `/opt/claude-desktop/claude-desktop`

#### Scenario: Prefix wrapper

- **WHEN** the package is installed in a Gentoo Prefix at `/home/prefix/gentoo`
- **THEN** `/home/prefix/gentoo/usr/bin/claude-desktop` starts `/home/prefix/gentoo/opt/claude-desktop/claude-desktop` with `FONTCONFIG_PATH` beginning with `/home/prefix/gentoo/etc/fonts`

### Requirement: Prefix binaries use the prefix loader

In a Gentoo Prefix, every ELF executable under `/opt/claude-desktop` that names an interpreter, except `chrome-sandbox`, SHALL name the same interpreter as the prefix's `bash`. Native installs SHALL keep upstream's interpreters.

#### Scenario: Prefix on an older host

- **WHEN** the package is installed in a Gentoo Prefix whose host glibc is older than `2.34`
- **THEN** the app starts and loads its libraries from the prefix

#### Scenario: Sandbox helper and native installs are untouched

- **WHEN** the package is installed natively, or in a prefix
- **THEN** `chrome-sandbox` names upstream's interpreter
- **AND** a native install's executables name upstream's interpreters

### Requirement: Update notice is off in native installs

Without USE `prefix`, the package SHALL install `/etc/claude-desktop/managed-settings.json` holding only `disableAutoUpdates` set to `true`. It SHALL be covered by Portage's configuration protection. A prefix install SHALL NOT install a managed-settings file, because the app reads it only from the host's `/etc`.

#### Scenario: Newer release in Anthropic's repository

- **WHEN** a signed-in user runs a native install while Anthropic's index lists a newer version
- **THEN** the app shows no update notice

#### Scenario: Administrator edits the file

- **WHEN** an administrator has changed `/etc/claude-desktop/managed-settings.json` and the package is upgraded
- **THEN** Portage keeps the administrator's file

#### Scenario: Prefix install

- **WHEN** the package is installed in a Gentoo Prefix
- **THEN** it installs no `managed-settings.json`

### Requirement: Prebuilt package has no test phase

The ebuild SHALL NOT define `src_test` and SHALL NOT add `test` to `IUSE`. `RESTRICT` SHALL include `bindist`, `mirror` and `strip`. `QA_PREBUILT` SHALL cover the installed `/opt/claude-desktop` tree.

#### Scenario: No test USE

- **WHEN** the ebuild is inspected
- **THEN** it has no `src_test`
- **AND** `IUSE` does not include `test`
- **AND** `RESTRICT` includes `bindist`, `mirror` and `strip`

### Requirement: Cowork device access is reported

With `cowork`, `pkg_postinst` SHALL elog that Cowork needs read and write access to `/dev/kvm` and `/dev/vhost-vsock`, and that membership in the `kvm` group gives it. Without `cowork`, it SHALL NOT print that message.

#### Scenario: Post-install message

- **WHEN** the package is merged with `USE=cowork`
- **THEN** the log names `/dev/kvm`, `/dev/vhost-vsock` and the `kvm` group

### Requirement: Package metadata

`metadata.xml` SHALL describe the local flags `command-sandbox` and `cowork`, and what `apparmor`, `gnome` and `suid` change in this package. It SHALL say that native installs turn the update notice off through `/etc/claude-desktop/managed-settings.json`.

#### Scenario: Flags described

- **WHEN** `metadata.xml` is inspected
- **THEN** each of `apparmor`, `command-sandbox`, `cowork`, `gnome` and `suid` has a `<flag>` description
