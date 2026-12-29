# dev-util-kiro-ide-bin-seed Specification

## Purpose

Seeded overlay package truth for `dev-util/kiro-ide-bin`: the prebuilt Kiro IDE, its stable Linux tarballs, and the `/opt/kiro` install.

## Requirements

### Requirement: Kiro IDE package identity

The overlay SHALL ship `dev-util/kiro-ide-bin` as a prebuilt package. The seed ebuild SHALL be `kiro-ide-bin-1.4.5.ebuild`. `KEYWORDS` SHALL be `-* ~amd64 ~arm64`. `LICENSE` SHALL be `all-rights-reserved`. The homepage SHALL be `https://kiro.dev/`. `EAPI` SHALL be `8` and `SLOT` SHALL be `0`.

#### Scenario: Seed ebuild is 1.4.5 for both arches

- **WHEN** the seed `dev-util/kiro-ide-bin` ebuild is inspected
- **THEN** its filename is `kiro-ide-bin-1.4.5.ebuild`
- **AND** `KEYWORDS` is `-* ~amd64 ~arm64`
- **AND** `LICENSE` is `all-rights-reserved`
- **AND** the homepage is `https://kiro.dev/`
- **AND** `EAPI` is `8` and `SLOT` is `0`

### Requirement: Stable tarballs for amd64 and arm64

`SRC_URI` SHALL use `https://prod.download.desktop.kiro.dev/releases/stable/` with `${PV}` in the path. amd64 SHALL select `linux-x64/signed/${PV}/tar/kiro-ide-${PV}-stable-linux-x64.tar.gz`. arm64 SHALL select `linux-arm64/signed/${PV}/tar/kiro-ide-${PV}-stable-linux-arm64.tar.gz`. The ebuild SHALL NOT name a musl archive, a `.deb`, a `.rpm`, an AppImage, or a dmg.

#### Scenario: Both arches use the signed stable tar.gz

- **WHEN** the ebuild `SRC_URI` is inspected
- **THEN** the amd64 URI is `https://prod.download.desktop.kiro.dev/releases/stable/linux-x64/signed/${PV}/tar/kiro-ide-${PV}-stable-linux-x64.tar.gz`
- **AND** the arm64 URI is `https://prod.download.desktop.kiro.dev/releases/stable/linux-arm64/signed/${PV}/tar/kiro-ide-${PV}-stable-linux-arm64.tar.gz`
- **AND** the ebuild text does not name a musl archive, `.deb`, `.rpm`, AppImage, or dmg

### Requirement: App directory and command

The package SHALL install the unpacked `Kiro/` tree at `/opt/kiro` and SHALL install a `/usr/bin/kiro` command that starts `/opt/kiro/bin/kiro`. It SHALL NOT provide `/usr/bin/kiro-cli`.

#### Scenario: The editor command is upstream's wrapper

- **WHEN** the package is installed
- **THEN** `/opt/kiro` contains the unpacked `Kiro/` tree
- **AND** `/usr/bin/kiro` starts `/opt/kiro/bin/kiro`
- **AND** the package does not provide `/usr/bin/kiro-cli`

### Requirement: Version command prints PV

An installed `/usr/bin/kiro --version` SHALL exit 0, and its first line SHALL equal the package PV.

#### Scenario: Smoke matches the installed PV

- **WHEN** `/usr/bin/kiro --version` runs for an installed package
- **THEN** the process exits 0
- **AND** the first line of output equals that package's PV

### Requirement: Desktop entry, icon, and completions

The package SHALL install a desktop entry with `Icon=kiro` and no mime type, the bundled icon as `/usr/share/pixmaps/kiro.png`, the upstream bash completion, and the upstream zsh completion `_kiro`. `RDEPEND` SHALL NOT include `app-shells/bash-completion` or a zsh atom, because Kiro runs without either shell's completions. No desktop entry SHALL pass `--no-sandbox`.

#### Scenario: Launcher and completions are installed

- **WHEN** the package is installed
- **THEN** a desktop entry names `Icon=kiro` and claims no mime type
- **AND** a KDE or GTK desktop finds the icon `kiro`
- **AND** the bash completion and `/usr/share/zsh/site-functions/_kiro` are installed
- **AND** `RDEPEND` includes neither `app-shells/bash-completion` nor a zsh atom
- **AND** no desktop entry contains `--no-sandbox`

### Requirement: Managed update policy file

The package SHALL install `/etc/kiro/policy.json` as a JSON object whose `UpdateMode` value is `none`, and Kiro SHALL read that installed file. It SHALL NOT write `~/.kiro`, SHALL NOT write `sandbox.json`, SHALL NOT edit `product.json` or any file `product.json` lists in its checksums, and SHALL NOT install `/etc/kiro/managed-settings.json`.

#### Scenario: UpdateMode none is the only managed policy

- **WHEN** the package is installed
- **THEN** `/etc/kiro/policy.json` parses as a JSON object whose `UpdateMode` is `none`
- **AND** the package does not write `~/.kiro` or `sandbox.json`
- **AND** the package does not edit `product.json`
- **AND** the package does not install `/etc/kiro/managed-settings.json`

#### Scenario: Prefix install reads the prefix policy

- **WHEN** the package is installed in a Gentoo Prefix at `/home/prefix/gentoo` and `kiro --list-extensions` runs
- **THEN** Kiro opens `/home/prefix/gentoo/etc/kiro/policy.json`
- **AND** Kiro accesses nothing under the host's `/etc/kiro` other than `managed-settings.json`, which the package does not install

#### Scenario: No checksummed file is edited

- **WHEN** the installed tree is compared with the upstream tarball
- **THEN** every file that `product.json` lists in its checksums is unchanged

### Requirement: USE flags and defaults

`IUSE` SHALL include `command-sandbox` enabled by default, and `apparmor`, `libnotify`, `microsoft-auth`, `pulseaudio`, `suid` and `wayland` without a default. `IUSE` SHALL NOT include `test`, `egl`, `kerberos`, `alsa`, `cups`, or a musl flag. `libnotify` SHALL add `x11-libs/libnotify`, and `pulseaudio` SHALL add `media-libs/libpulse`; neither atom SHALL be an unconditional dependency.

#### Scenario: Default flags are command-sandbox on and microsoft-auth off

- **WHEN** the ebuild `IUSE` is inspected
- **THEN** it contains `+command-sandbox`
- **AND** it contains `apparmor`, `libnotify`, `microsoft-auth`, `pulseaudio`, `suid` and `wayland` without a default-on marker
- **AND** it does not contain `test`, `egl`, `kerberos`, `alsa`, `cups`, or a musl flag

#### Scenario: Profile decides the desktop flags

- **WHEN** the package is emerged on a desktop profile that sets `libnotify`, `pulseaudio` and `wayland`
- **THEN** all three are enabled without a `package.use` entry

#### Scenario: Kiro starts without the optional libraries

- **WHEN** the package is installed with `USE="-libnotify -pulseaudio"` on a system that has neither library
- **THEN** Kiro opens its main window

### Requirement: Command sandbox dependencies

When `command-sandbox` is enabled, `RDEPEND` SHALL include `sys-apps/bubblewrap` and `net-misc/socat`. When it is disabled, `RDEPEND` SHALL NOT include those atoms.

#### Scenario: Default USE pulls bubblewrap and socat

- **WHEN** the ebuild is emerged with default USE
- **THEN** `RDEPEND` includes `sys-apps/bubblewrap` and `net-misc/socat`

#### Scenario: Disabling the flag drops both atoms

- **WHEN** the ebuild is emerged with `USE=-command-sandbox`
- **THEN** `RDEPEND` does not include `sys-apps/bubblewrap` or `net-misc/socat`

### Requirement: Microsoft authentication extension

When `microsoft-auth` is disabled, the install SHALL omit `/opt/kiro/resources/app/extensions/microsoft-authentication`. When it is enabled, that directory SHALL be installed and `RDEPEND` SHALL include `net-libs/webkit-gtk:4.1`, `net-libs/libsoup:3.0`, `net-misc/curl`, `dev-libs/openssl`, and `sys-apps/util-linux`.

#### Scenario: Default install omits the extension

- **WHEN** the package is installed with default USE
- **THEN** `/opt/kiro/resources/app/extensions/microsoft-authentication` is absent
- **AND** `RDEPEND` does not include `net-libs/webkit-gtk`

#### Scenario: Enabling the flag keeps the extension and its libraries

- **WHEN** the package is installed with `USE=microsoft-auth`
- **THEN** `/opt/kiro/resources/app/extensions/microsoft-authentication` is present
- **AND** `RDEPEND` includes `net-libs/webkit-gtk:4.1`, `net-libs/libsoup:3.0`, `net-misc/curl`, `dev-libs/openssl`, and `sys-apps/util-linux`
- **AND** Portage finds a package for each of them

### Requirement: Sandbox helper

`/opt/kiro/chrome-sandbox` SHALL have mode `0755` unless `suid` is enabled, in which case the package SHALL install it with mode `4755`. A mode in upstream's archive SHALL NOT change this.

#### Scenario: Default install leaves the helper non-setuid

- **WHEN** the package is installed with `USE=-suid`
- **THEN** `/opt/kiro/chrome-sandbox` exists with mode `0755`

#### Scenario: suid sets the helper setuid

- **WHEN** the package is installed with `USE=suid`
- **THEN** `/opt/kiro/chrome-sandbox` has mode `4755`

#### Scenario: Host without user namespaces

- **WHEN** the package is installed natively with `USE=suid` on a host where unprivileged user namespaces are off
- **THEN** the app starts with its sandbox

### Requirement: Postinst explains policy and the command sandbox

`pkg_postinst` SHALL elog that `UpdateMode` is `none`, and that the command sandbox stays off until the user enables it and is Unavailable without bubblewrap. It SHALL NOT ask the operator to change the mode of `chrome-sandbox`.

#### Scenario: Elog names the two operator facts

- **WHEN** the ebuild `pkg_postinst` is inspected
- **THEN** it elogs that `UpdateMode` is `none`
- **AND** it elogs that the command sandbox stays off until the user enables it and is Unavailable without bubblewrap
- **AND** it does not mention the mode of `chrome-sandbox`

### Requirement: Prebuilt package has no test phase

The ebuild SHALL NOT define `src_test` and SHALL NOT add `test` to `IUSE`. `RESTRICT` SHALL include `bindist`, `mirror`, and `strip`. `QA_PREBUILT` SHALL cover `/opt/kiro`.

#### Scenario: No test USE

- **WHEN** the ebuild is inspected
- **THEN** it has no `src_test`
- **AND** `IUSE` does not include `test`
- **AND** `RESTRICT` includes `bindist`, `mirror`, and `strip`
- **AND** `QA_PREBUILT` covers `/opt/kiro`

### Requirement: glibc floor and libsecret stay unconditional

`RDEPEND` SHALL include `>=sys-libs/glibc-2.34` and `app-crypt/libsecret` with no USE condition on either atom. It SHALL NOT include `sys-libs/musl`.

#### Scenario: Both atoms survive microsoft-auth off

- **WHEN** the ebuild `RDEPEND` is inspected
- **THEN** `>=sys-libs/glibc-2.34` and `app-crypt/libsecret` are not behind a USE flag
- **AND** `sys-libs/musl` is absent

### Requirement: Upstream metadata points at the IDE

`metadata.xml` SHALL set `bugs-to` to `https://github.com/kirodotdev/Kiro/issues` and a website remote id of `https://kiro.dev/`. It SHALL NOT set a GitHub remote id.

#### Scenario: Issue tracker without a source remote

- **WHEN** `metadata.xml` is inspected
- **THEN** `bugs-to` is `https://github.com/kirodotdev/Kiro/issues`
- **AND** the website remote id is `https://kiro.dev/`
- **AND** no `remote-id` has type `github`

### Requirement: Policy path rewrite is guarded

Every build SHALL fail before install unless the hardcoded path `/etc/kiro/policy.json` appears exactly once in `resources/app/out/mainImpl.js`, exactly once in `resources/app/out/vs/code/node/cliProcessMain.js`, and in no other file of the tree. In a Gentoo Prefix, the build SHALL rewrite both occurrences to `${EPREFIX}/etc/kiro/policy.json`, and SHALL fail if an unprefixed occurrence remains.

#### Scenario: Upstream layout matches

- **WHEN** each of the two files contains the path once and no other file contains it
- **THEN** a native build installs both files unchanged
- **AND** a prefix build installs both files naming the policy file under `EPREFIX`

#### Scenario: Upstream moves the path

- **WHEN** an upstream release builds the policy path differently, so that a file has no copy of the literal or more than one, or a third file contains it
- **THEN** both native and prefix builds fail before install, naming the mismatch
- **AND** the release is not installed with a policy file Kiro does not read

### Requirement: Command link follows the install root

Natively, `/usr/bin/kiro` SHALL be a relative symlink to `/opt/kiro/bin/kiro`. In a Gentoo Prefix, it SHALL be a shell wrapper that puts `${EPREFIX}/etc/fonts` first in `FONTCONFIG_PATH`, keeps any value already set after it, and `exec`s `${EPREFIX}/opt/kiro/bin/kiro` with its arguments. The wrapper SHALL NOT pass `--no-sandbox`.

#### Scenario: Native link

- **WHEN** the package is installed without `USE=prefix`
- **THEN** `/usr/bin/kiro` is a symlink with a relative target that resolves to `/opt/kiro/bin/kiro`

#### Scenario: Prefix wrapper

- **WHEN** the package is installed in a Gentoo Prefix at `/home/prefix/gentoo`
- **THEN** `/home/prefix/gentoo/usr/bin/kiro` starts `/home/prefix/gentoo/opt/kiro/bin/kiro` with `FONTCONFIG_PATH` beginning with `/home/prefix/gentoo/etc/fonts`
- **AND** a `FONTCONFIG_PATH` set by the caller follows that entry

### Requirement: Desktop entry runs the installed command

The desktop entry's `Exec` line SHALL run `/usr/bin/kiro` under the installed `EPREFIX`, with `%F`. It SHALL NOT pass an option that Kiro's command reports as unknown.

#### Scenario: Native and prefix entries

- **WHEN** the package is installed natively
- **THEN** the desktop entry has `Exec=/usr/bin/kiro %F`
- **AND** in a Gentoo Prefix at `/home/prefix/gentoo` it has `Exec=/home/prefix/gentoo/usr/bin/kiro %F`

### Requirement: Link handler entry

The package SHALL install `kiro-url-handler.desktop`, the name under which Kiro looks for a handler before it writes its own. It SHALL be hidden from menus, SHALL be the package's only entry with the mime type `x-scheme-handler/kiro`, and its `Exec` line SHALL run `/usr/bin/kiro` under the installed `EPREFIX` with `--open-url %U`. Installing and removing the package SHALL refresh the desktop's list of handlers.

#### Scenario: Sign-in returns to the app

- **WHEN** a browser opens a `kiro://` link while Kiro runs, on a GNOME-style or KDE desktop
- **THEN** the running Kiro receives the link

#### Scenario: Kiro does not register itself

- **WHEN** Kiro starts after a native or prefix install and the user has no handler of their own
- **THEN** it finds the installed entry and writes no handler to the home directory

#### Scenario: Prefix entry

- **WHEN** the package is installed in a Gentoo Prefix at `/home/prefix/gentoo`
- **THEN** the entry has `Exec=/home/prefix/gentoo/usr/bin/kiro --open-url %U`

### Requirement: Old program path keeps working

The package SHALL install `/usr/share/kiro/kiro` as a relative symlink to `/opt/kiro/kiro`, and nothing else under `/usr/share/kiro`. Link handlers that Kiro wrote to home directories name that path. The package SHALL NOT read or change files in home directories.

#### Scenario: Handler written before the move

- **WHEN** a home directory has a handler that runs `"/usr/share/kiro/kiro" --open-url %U`, and a `kiro://` link is opened while Kiro runs
- **THEN** the running Kiro receives the link

#### Scenario: Upgrade from the old layout

- **WHEN** Portage upgrades from a version that installed the app at `/usr/share/kiro`
- **THEN** the upgrade reports no file collision
- **AND** `/usr/share/kiro` holds only the symlink

### Requirement: Prefix binaries use the prefix loader

In a Gentoo Prefix, every ELF executable under `/opt/kiro` that names an interpreter, except `chrome-sandbox`, SHALL name the same interpreter as the prefix's `bash`. `chrome-sandbox` SHALL keep upstream's interpreter. Native installs SHALL keep upstream's interpreters. patchelf SHALL be a build dependency only with `USE=prefix`.

#### Scenario: Version command in a prefix on an older host

- **WHEN** the package is installed in a Gentoo Prefix whose host glibc is older than the binary requires
- **THEN** `/opt/kiro/kiro` and `/opt/kiro/chrome_crashpad_handler` name the prefix's loader
- **AND** `kiro --version` exits `0` with the package PV as its first line

#### Scenario: Sandbox helper and native installs are untouched

- **WHEN** the package is installed natively, or in a prefix
- **THEN** `/opt/kiro/chrome-sandbox` names upstream's interpreter
- **AND** a native install's executables name upstream's interpreters
- **AND** `dev-util/patchelf` is a build dependency only with `USE=prefix`

### Requirement: Wayland flag requires a GTK with Wayland support

`RDEPEND` SHALL contain `x11-libs/gtk+:3[X,wayland?]`. The app opens its dialogs through GTK, and in a Wayland session a GTK without Wayland support cannot show them.

#### Scenario: Message box in a Wayland session

- **WHEN** the package is installed with `USE=wayland` and Kiro shows a message box in a session that has no X server
- **THEN** the dialog appears and the app keeps running

#### Scenario: Flag off

- **WHEN** the package is installed with `USE=-wayland`
- **THEN** Portage does not rebuild `x11-libs/gtk+` for Wayland on account of this package

### Requirement: Desktop tools are a dependency

`RDEPEND` SHALL include `x11-misc/xdg-utils` with no USE condition. Kiro runs its commands to open the browser and to look up the handler of its links.

#### Scenario: Sign-in on a minimal system

- **WHEN** the package is installed on a system without `x11-misc/xdg-utils`
- **THEN** Portage installs it, and Kiro can open the browser

### Requirement: AppArmor profile is flag-gated

With `apparmor`, the package SHALL install the profile `/etc/apparmor.d/kiro`, which attaches to `${EPREFIX}/opt/kiro/kiro` and lets the app create user namespaces without confining it. A native install SHALL then depend on `>=sec-policy/apparmor-profiles-4.1.1` and `sys-apps/apparmor`. In a Gentoo Prefix, the flag SHALL add no dependency, because the host loads the profiles.

#### Scenario: Flag off

- **WHEN** the package is installed with `USE=-apparmor`
- **THEN** no AppArmor profile is installed

#### Scenario: Native profile

- **WHEN** the package is installed natively with `USE=apparmor`
- **THEN** the profile attaches to `/opt/kiro/kiro`

#### Scenario: Gentoo Prefix

- **WHEN** the package is emerged with `USE=apparmor` in a Gentoo Prefix at `/home/prefix/gentoo`
- **THEN** the install succeeds without `sec-policy/apparmor-profiles` and `sys-apps/apparmor`
- **AND** the profile attaches to `/home/prefix/gentoo/opt/kiro/kiro`
