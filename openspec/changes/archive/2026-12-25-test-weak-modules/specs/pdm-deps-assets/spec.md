# Spec Delta

## MODIFIED Requirements

### Requirement: Build backends for packed sdists and the project

The tarball SHALL contain one artifact for each direct `build-system.requires` entry of a packed sdist and for the project `build-system.requires` entry `pdm-backend`. It SHALL be the locked artifact when the lock names that distribution, and otherwise a pure wheel from the package index. A wheel chosen for that entry SHALL stop the walk. The ebuild SHALL leave build isolation on and SHALL NOT depend on those backends as Gentoo packages.

#### Scenario: Project backend is packed

- **WHEN** the project `build-system.requires` names `pdm-backend`
- **THEN** the deps tarball contains a `pdm-backend` artifact
- **AND** the ebuild does not depend on `dev-python/pdm-backend`

#### Scenario: Sdist backend is packed

- **WHEN** a packed sdist declares `build-system.requires` of `setuptools`
- **THEN** the deps tarball contains a `setuptools` artifact
- **AND** the install does not disable build isolation

### Requirement: Non-Linux-only distributions are omitted

The packer SHALL pack every distribution that `pdm sync -G dev` selects on Linux at the chosen slot, except the project itself, and SHALL omit a distribution that it does not select. A distribution that is needed only through Windows or macOS platform markers is therefore omitted. One that the project also needs directly SHALL be kept, even when every edge to it that the lock records is a Windows or macOS platform marker.

#### Scenario: Windows-only distribution omitted

- **WHEN** a distribution is required only by a Windows platform marker
- **THEN** the deps tarball does not contain that distribution

#### Scenario: Direct dependency with Windows-only edges in the lock

- **WHEN** the project requires `colorish` directly, and the only lock entry that depends on it does so for Windows
- **THEN** the deps tarball contains `colorish`

## ADDED Requirements

### Requirement: Choice of an unlocked build backend

For a build backend that the lock does not name, the program SHALL choose the pure wheel of the newest final release that supports the chosen slot and has a pure wheel that is not yanked. The file SHALL match the hash that the package index records for it. When no release qualifies, packing SHALL fail with an error that names the backend.

#### Scenario: Pre-release is newer than every final release

- **WHEN** the package index offers a backend at `2.0.0rc1` and `1.9.0`, both with a pure wheel
- **THEN** the deps tarball contains the wheel of `1.9.0`

#### Scenario: Backend has no pure wheel

- **WHEN** no final release of a backend that the lock does not name has a pure wheel
- **THEN** packing fails with an error that names the backend

#### Scenario: Newest release was yanked

- **WHEN** the newest final release of an unlocked build backend is yanked
- **THEN** the wheel of the newest final release that is not yanked is packed

### Requirement: Python distribution names are compared in normalized form

Packing SHALL treat two distribution names as equal when they differ only in case or in the use of `-`, `_` and `.`.

#### Scenario: Backend name is spelled with a dot

- **WHEN** a packed sdist requires `dotty.name` and the lock names `dotty-name`
- **THEN** the locked `dotty-name` artifact is packed

### Requirement: Yanked locked files still pack

A file that the lock names SHALL be packed even when the package index marks it as yanked, as long as its hash matches.

#### Scenario: Locked release was yanked

- **WHEN** the lock names `pytest` `8.1.0` and the package index marks its files as yanked
- **THEN** packing downloads the locked file, verifies its hash and packs it

### Requirement: A failed Pdm packing step ends packing

When a step of Pdm packing fails, the program SHALL fail the package with that step's error. It SHALL NOT run a later step, and it SHALL NOT report a deps tarball.

#### Scenario: Package index has no such file

- **WHEN** the package index does not list a file that the lock names
- **THEN** packing fails with an error that names the file
- **AND** no later file is downloaded

#### Scenario: One sdist cannot be unpacked

- **WHEN** two packed sdists have to be read for their build requirements and the first one cannot be unpacked
- **THEN** packing fails with that error, and the second one is not unpacked
