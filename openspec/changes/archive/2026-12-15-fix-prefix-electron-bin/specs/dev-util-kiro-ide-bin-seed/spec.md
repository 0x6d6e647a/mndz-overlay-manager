# Spec Delta

## MODIFIED Requirements

### Requirement: FHS tree and command symlink

The package SHALL install the unpacked `Kiro/` tree at `/usr/share/kiro` and SHALL install a `/usr/bin/kiro` command that starts `/usr/share/kiro/bin/kiro`. It SHALL NOT install under `/opt` and SHALL NOT provide `/usr/bin/kiro-cli`.

#### Scenario: The editor command is the share-tree wrapper

- **WHEN** the package is installed
- **THEN** `/usr/share/kiro` contains the unpacked `Kiro/` tree
- **AND** `/usr/bin/kiro` starts `/usr/share/kiro/bin/kiro`
- **AND** the package does not install under `/opt` and does not provide `/usr/bin/kiro-cli`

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

## ADDED Requirements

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

Natively, `/usr/bin/kiro` SHALL be a relative symlink to `/usr/share/kiro/bin/kiro`. In a Gentoo Prefix, it SHALL be a shell wrapper that puts `${EPREFIX}/etc/fonts` first in `FONTCONFIG_PATH`, keeps any value already set after it, and `exec`s `${EPREFIX}/usr/share/kiro/bin/kiro` with its arguments. The wrapper SHALL NOT pass `--no-sandbox`.

#### Scenario: Native link

- **WHEN** the package is installed without `USE=prefix`
- **THEN** `/usr/bin/kiro` is a symlink with a relative target that resolves to `/usr/share/kiro/bin/kiro`

#### Scenario: Prefix wrapper

- **WHEN** the package is installed in a Gentoo Prefix at `/home/prefix/gentoo`
- **THEN** `/home/prefix/gentoo/usr/bin/kiro` starts `/home/prefix/gentoo/usr/share/kiro/bin/kiro` with `FONTCONFIG_PATH` beginning with `/home/prefix/gentoo/etc/fonts`
- **AND** a `FONTCONFIG_PATH` set by the caller follows that entry

### Requirement: Desktop entry runs the installed command

The desktop entry's `Exec` line SHALL run `/usr/bin/kiro` under the installed `EPREFIX`, with `--ozone-platform-hint=auto %F`.

#### Scenario: Native and prefix entries

- **WHEN** the package is installed natively
- **THEN** the desktop entry has `Exec=/usr/bin/kiro --ozone-platform-hint=auto %F`
- **AND** in a Gentoo Prefix at `/home/prefix/gentoo` it has `Exec=/home/prefix/gentoo/usr/bin/kiro --ozone-platform-hint=auto %F`

### Requirement: Prefix binaries use the prefix loader

In a Gentoo Prefix, every ELF executable under `/usr/share/kiro` that names an interpreter, except `chrome-sandbox`, SHALL name the same interpreter as the prefix's `bash`. `chrome-sandbox` SHALL keep upstream's interpreter. Native installs SHALL keep upstream's interpreters. patchelf SHALL be a build dependency only with `USE=prefix`.

#### Scenario: Version command in a prefix on an older host

- **WHEN** the package is installed in a Gentoo Prefix whose host glibc is older than the binary requires
- **THEN** `/usr/share/kiro/kiro` and `/usr/share/kiro/chrome_crashpad_handler` name the prefix's loader
- **AND** `kiro --version` exits `0` with the package PV as its first line

#### Scenario: Sandbox helper and native installs are untouched

- **WHEN** the package is installed natively, or in a prefix
- **THEN** `/usr/share/kiro/chrome-sandbox` names upstream's interpreter and keeps mode `0755`
- **AND** a native install's executables name upstream's interpreters
- **AND** `dev-util/patchelf` is a build dependency only with `USE=prefix`
