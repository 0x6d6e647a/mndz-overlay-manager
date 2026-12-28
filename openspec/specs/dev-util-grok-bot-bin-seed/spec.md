# dev-util-grok-bot-bin-seed Specification

## Purpose

Seeded overlay package truth for `dev-util/grok-bot-bin`: the prebuilt Grok Bot desktop agent, its commit-pinned Linux `.deb` sources, install layout, and USE flags.

## Requirements

### Requirement: Grok Bot package identity

The overlay SHALL ship `dev-util/grok-bot-bin` as a prebuilt package. The introduced live ebuild SHALL be `grok-bot-bin-0.61.0.ebuild` with `GROK_BOT_COMMIT` set to `47a9d1df3a7d37aaa53d206ab2d1f9159a336223`. `KEYWORDS` SHALL be `-* ~amd64 ~arm64`. `LICENSE` SHALL be `all-rights-reserved`. The homepage SHALL be `https://x.ai/bot`.

#### Scenario: Introduced ebuild is 0.61.0 for both arches

- **WHEN** the introduced `dev-util/grok-bot-bin` ebuild is inspected
- **THEN** its filename PV is `0.61.0`
- **AND** `KEYWORDS` includes `~amd64` and `~arm64`
- **AND** `LICENSE` is `all-rights-reserved`
- **AND** `GROK_BOT_COMMIT` is `47a9d1df3a7d37aaa53d206ab2d1f9159a336223`

### Requirement: Commit-pinned deb SRC_URI

`SRC_URI` SHALL download the upstream `.deb` from `https://downloads.cursor.com/grokbot/stable/${GROK_BOT_COMMIT}/linux/x64/grok-bot_${PV}_amd64.deb` for amd64 and `https://downloads.cursor.com/grokbot/stable/${GROK_BOT_COMMIT}/linux/arm64/grok-bot_${PV}_arm64.deb` for arm64. The ebuild SHALL contain one `GROK_BOT_COMMIT` assignment. A later `GitMvAndManifest` bump SHALL change the filename PV and that assignment, and SHALL preserve this URL shape.

#### Scenario: Both arches use the commit and PV

- **WHEN** the ebuild `SRC_URI` is inspected
- **THEN** the amd64 URI contains `/linux/x64/grok-bot_${PV}_amd64.deb` under `${GROK_BOT_COMMIT}`
- **AND** the arm64 URI contains `/linux/arm64/grok-bot_${PV}_arm64.deb` under the same `${GROK_BOT_COMMIT}`

### Requirement: Install layout

`src_install` SHALL install the upstream tree at `/opt/grok-bot`, SHALL install a `/usr/bin/grok-bot` command that starts `/opt/grok-bot/grok-bot`, and SHALL install the upstream desktop file and hicolor icons. The desktop file SHALL execute `grok-bot` and SHALL handle `x-scheme-handler/grokbot` and `x-scheme-handler/sand`. The package SHALL NOT install `/usr/bin/sand`, SHALL NOT install an apt source or signing key, and SHALL NOT run the Debian maintainer scripts.

#### Scenario: Commands and schemes

- **WHEN** the package is installed
- **THEN** `/usr/bin/grok-bot` starts `/opt/grok-bot/grok-bot`
- **AND** the installed desktop file names `grok-bot` and both `grokbot` and `sand` schemes
- **AND** `/usr/bin/sand` is absent

### Requirement: USE flags and runtime dependencies

`IUSE` SHALL be `apparmor libnotify pulseaudio suid wayland`, with none on by default. The ebuild SHALL unconditionally RDEPEND on GTK 3, NSS, ALSA, GBM, libxkbcommon, Cups, libsecret and `>=sys-libs/glibc-2.34`. `pulseaudio` SHALL add libpulse. `libnotify` SHALL add libnotify. `apparmor` SHALL install the upstream AppArmor profile, whose attachment path is `/opt/grok-bot/grok-bot`, and SHALL NOT install that profile when the flag is off. Cups SHALL be an unconditional dependency because the executable links `libcups`.

#### Scenario: Default flags

- **WHEN** the ebuild `IUSE` is inspected
- **THEN** no flag is enabled by default

#### Scenario: Profile decides the desktop flags

- **WHEN** the package is emerged on a desktop profile that sets `libnotify`, `pulseaudio` and `wayland`
- **THEN** all three are enabled without a `package.use` entry

#### Scenario: AppArmor profile is flag-gated

- **WHEN** the package is installed with `USE=-apparmor`
- **THEN** the upstream AppArmor profile is not installed
- **AND** enabling `apparmor` installs that profile for `/opt/grok-bot/grok-bot`

#### Scenario: AppArmor attachment in a prefix

- **WHEN** the package is installed with `USE=apparmor` in a Gentoo Prefix at `/home/prefix/gentoo`
- **THEN** the installed profile attaches to `/home/prefix/gentoo/opt/grok-bot/grok-bot`
- **AND** a native install's profile attaches to `/opt/grok-bot/grok-bot`

### Requirement: Sandbox helper

The installed `/usr/bin/grok-bot` SHALL NOT pass `--no-sandbox`. `chrome-sandbox` SHALL remain mode `0755` unless `suid` is enabled, in which case `src_install` SHALL set it to mode `4755`.

#### Scenario: Default install leaves the helper non-setuid

- **WHEN** the package is installed with `USE=-suid`
- **THEN** `/opt/grok-bot/chrome-sandbox` is mode `0755`
- **AND** the `grok-bot` launcher does not pass `--no-sandbox`

#### Scenario: suid sets the helper setuid

- **WHEN** the package is installed with `USE=suid`
- **THEN** `/opt/grok-bot/chrome-sandbox` is mode `4755`

#### Scenario: Host without user namespaces

- **WHEN** the package is installed natively with `USE=suid` on a host where unprivileged user namespaces are off
- **THEN** the app starts with its sandbox

### Requirement: Prebuilt package has no test phase

The ebuild SHALL NOT define `src_test` and SHALL NOT add `test` to `IUSE`. `RESTRICT` SHALL include `bindist`, `mirror`, and `strip`. `QA_PREBUILT` SHALL cover the installed `/opt/grok-bot` tree with a pattern that Portage expands without error.

#### Scenario: No test USE

- **WHEN** the ebuild is inspected
- **THEN** it has no `src_test`
- **AND** `IUSE` does not include `test`
- **AND** `RESTRICT` includes `bindist`, `mirror`, and `strip`

#### Scenario: QA_PREBUILT expands cleanly

- **WHEN** the package is built
- **THEN** the build log has no `No such file or directory` error for a `QA_PREBUILT` pattern

### Requirement: Command link follows the install root

Natively, `/usr/bin/grok-bot` SHALL be a relative symlink to `/opt/grok-bot/grok-bot`. In a Gentoo Prefix, it SHALL be a shell wrapper that puts `${EPREFIX}/etc/fonts` first in `FONTCONFIG_PATH`, keeps any value already set after it, and `exec`s `${EPREFIX}/opt/grok-bot/grok-bot` with its arguments. The wrapper SHALL NOT pass `--no-sandbox`.

#### Scenario: Native link

- **WHEN** the package is installed without `USE=prefix`
- **THEN** `/usr/bin/grok-bot` is a symlink with a relative target that resolves to `/opt/grok-bot/grok-bot`

#### Scenario: Prefix wrapper

- **WHEN** the package is installed in a Gentoo Prefix at `/home/prefix/gentoo`
- **THEN** `/home/prefix/gentoo/usr/bin/grok-bot` starts `/home/prefix/gentoo/opt/grok-bot/grok-bot` with `FONTCONFIG_PATH` beginning with `/home/prefix/gentoo/etc/fonts`
- **AND** a `FONTCONFIG_PATH` set by the caller follows that entry

### Requirement: Prefix binaries use the prefix loader

In a Gentoo Prefix, every ELF executable under `/opt/grok-bot` that names an interpreter, except `chrome-sandbox`, SHALL name the same interpreter as the prefix's `bash`. `chrome-sandbox` SHALL keep upstream's interpreter. Native installs SHALL keep upstream's interpreters. patchelf SHALL be a build dependency only with `USE=prefix`.

#### Scenario: Binary loads in a prefix on an older host

- **WHEN** the package is installed in a Gentoo Prefix whose host glibc is older than the binary requires
- **THEN** `/opt/grok-bot/grok-bot` and `/opt/grok-bot/chrome_crashpad_handler` name the prefix's loader
- **AND** the loader resolves every library and symbol version the binary needs

#### Scenario: Sandbox helper and native installs are untouched

- **WHEN** the package is installed natively, or in a prefix
- **THEN** `chrome-sandbox` names upstream's interpreter
- **AND** a native install's executables name upstream's interpreters
- **AND** `dev-util/patchelf` is a build dependency only with `USE=prefix`

### Requirement: Wayland flag requires a GTK with Wayland support

`RDEPEND` SHALL contain `x11-libs/gtk+:3[X,wayland?]`. The app opens its dialogs through GTK, and in a Wayland session a GTK without Wayland support cannot show them.

#### Scenario: Message box in a Wayland session

- **WHEN** the package is installed with `USE=wayland` and the app shows a message box in a session that has no X server
- **THEN** the dialog appears and the app keeps running

#### Scenario: Flag off

- **WHEN** the package is installed with `USE=-wayland`
- **THEN** Portage does not rebuild `x11-libs/gtk+` for Wayland on account of this package

### Requirement: Dependencies cover the linked libraries

`RDEPEND` SHALL list the packages whose libraries the app links, and SHALL NOT list a package whose libraries it neither links nor loads itself.

#### Scenario: Linked libraries resolve

- **WHEN** the package is installed with every optional flag off
- **THEN** the dynamic loader finds every library that `/opt/grok-bot/grok-bot` links

#### Scenario: Unused libraries

- **WHEN** the ebuild's `RDEPEND` is inspected
- **THEN** it does not contain `dev-libs/wayland`, `sys-apps/util-linux`, `x11-libs/libdrm`, `x11-libs/libXScrnSaver` or `x11-libs/libXtst`

### Requirement: AppArmor packages are native dependencies

With `apparmor`, a native install SHALL depend on `>=sec-policy/apparmor-profiles-4.1.1` and `sys-apps/apparmor`. In a Gentoo Prefix, `apparmor` SHALL add no dependency: the host loads the profiles, and `sec-policy/apparmor-profiles` cannot be installed in a prefix.

#### Scenario: Gentoo Prefix

- **WHEN** the package is emerged with `USE=apparmor` in a Gentoo Prefix
- **THEN** the install succeeds without `sec-policy/apparmor-profiles` and `sys-apps/apparmor`
- **AND** the profile is at `${EPREFIX}/etc/apparmor.d/grok-bot`

#### Scenario: AppArmor too old for the profile

- **WHEN** a native operator's keywords accept only `sec-policy/apparmor-profiles` below `4.1.1`
- **THEN** Portage refuses `USE=apparmor` and names the versions that would satisfy it

### Requirement: Desktop entry starts the prefix's command

In a Gentoo Prefix, every `Exec` line of the installed desktop file SHALL start `${EPREFIX}/usr/bin/grok-bot` by its full path. The build SHALL fail when the upstream file has an `Exec` line that does not become such a command.

#### Scenario: Link opened from the host's browser

- **WHEN** the host's desktop opens a `grokbot://` link with the installed entry, and its `PATH` does not have the prefix
- **THEN** the prefix's `grok-bot` starts with the link

#### Scenario: Upstream changes the command

- **WHEN** a new release's desktop file starts a command other than `grok-bot`
- **THEN** the prefix build fails and prints the line
