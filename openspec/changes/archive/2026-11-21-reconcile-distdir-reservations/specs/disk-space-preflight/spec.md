## MODIFIED Requirements

### Requirement: Device reservations survive slot release

Update SHALL retain the existing top-N preflight using package slots, per-package peak over sequential PVs, and combined same-device demand. During mutation, admission SHALL atomically reserve estimated additional demand on every affected device. Reconcile free space and outstanding demand as files are created, copied, retained and removed. A copy or fetch that has finished SHALL stop counting as outstanding demand, because live free space already reflects its bytes. Yielding an execution slot SHALL NOT release retained staging capacity.

#### Scenario: Retained staging

- **WHEN** a staged package yields its slot and another package would exceed available device capacity
- **THEN** the second package waits without holding an execution slot

#### Scenario: Completed DISTDIR copy is not counted twice during an atom wait

- **WHEN** package A has copied 60 bytes of staged distfiles into the manager distfiles path, free space there has dropped from 140 to 80 bytes, A then waits for an atom provider B, and B needs 50 bytes on that device
- **THEN** B is admitted, because the 60 copied bytes are no longer outstanding demand

#### Scenario: Failed or cancelled copy releases its reservation

- **WHEN** copying a unit's staged distfiles into the manager distfiles path fails part way or the unit is cancelled during the copy
- **THEN** the copy reservation ends, files already written stay visible through live free space, and the unit's retained staging is still counted

#### Scenario: Split devices reconcile the distfiles device

- **WHEN** the temp root and the manager distfiles path are on different devices and another package's demand lands on the distfiles device
- **THEN** a finished copy stops counting on the distfiles device and the temp device's retained staging is unchanged

#### Scenario: A request above live free space still waits

- **WHEN** a request exceeds the live free space on its device after finished copies stop counting
- **THEN** the request waits or fails under the existing disk-limited forward-progress rules

## ADDED Requirements

### Requirement: Manifest fetch need for DepsAndAssets units

The disk-space gate SHALL include, for each planned `DepsAndAssets` unit, the bytes its `ebuild … manifest` run will fetch into the manager distfiles path other than the unit's own assets. The estimate SHALL use the expanded `SRC_URI` in the md5-cache entry of the newest local PV, mapped to the target PV, with sizes from the package Manifest. A name already present under the path SHALL count as zero.

#### Scenario: Cargo git crates are counted

- **WHEN** a Cargo package's md5-cache `SRC_URI` lists its source tarball and three git-crate tarballs, and the Manifest records their sizes
- **THEN** the unit's manager distfiles need includes all four files and excludes the assets-repository crates tarball

#### Scenario: Names are mapped to the target PV

- **WHEN** the newest local PV is `0.18.1`, the target PV is `0.19.0`, and the listed source tarball is `wordcraft-0.18.1.tar.gz`
- **THEN** the estimate counts `wordcraft-0.19.0.tar.gz` using the recorded size of the old file

#### Scenario: Present distfile counts as zero

- **WHEN** a listed distfile already exists under the manager distfiles path under its mapped name
- **THEN** that file adds zero bytes to the unit's manager distfiles need

#### Scenario: USE-conditional URLs are counted

- **WHEN** a listed URL sits inside a USE-conditional group
- **THEN** its file is counted, because the manifest run fetches it regardless of USE

#### Scenario: Multiple PVs use the largest

- **WHEN** a package materializes several PVs sequentially
- **THEN** its manifest fetch need is the largest single-PV estimate, not the sum

### Requirement: Manifest fetch estimate falls back with a warning

When the md5-cache entry or the Manifest sizes needed for the manifest fetch estimate are unavailable, the estimate SHALL fall back, in order, to the largest non-asset `DIST` size in the Manifest and then to the documented distfile fetch floor. The gate SHALL report which units used a fallback as warnings and SHALL NOT fail solely for that reason.

#### Scenario: New package without a Manifest

- **WHEN** a `DepsAndAssets` package has no local ebuild and no Manifest
- **THEN** its manifest fetch need uses the distfile fetch floor and the gate reports a warning naming that package

#### Scenario: Sizes missing for a listed name

- **WHEN** the md5-cache lists a distfile that the Manifest has no `DIST` line for
- **THEN** the estimate uses the fallback for that file and the gate reports a warning

### Requirement: Manifest fetch reservation lifetime

Update SHALL reserve a unit's estimated manifest fetch, without the safety margin, on the manager distfiles device from unit start until its `ebuild … manifest` run ends, including while the package waits for an atom provider. When the run ends, successfully or not, the reservation SHALL end and later admissions SHALL rely on live free space. The command-level gate SHALL still add the safety margin.

#### Scenario: Reservation persists through an atom wait

- **WHEN** a reuse package has reserved its manifest fetch and waits for an atom provider before its manifest run
- **THEN** the reservation stays outstanding, because the bytes have not been written yet

#### Scenario: Reservation ends when the manifest run fails

- **WHEN** an `ebuild … manifest` run fails after fetching some distfiles
- **THEN** the unit's fetch reservation ends and a later admission sees the fetched bytes through live free space

#### Scenario: GitMv reservation ends after its manifest run

- **WHEN** a GitMv unit that reserved its planned fetch at unit start finishes its `ebuild … manifest` run
- **THEN** that reservation ends without waiting for the smoke gate

#### Scenario: Gate adds the margin and admission does not

- **WHEN** a unit's manifest fetch estimate is 30 MiB
- **THEN** the command-level gate counts 30 MiB plus the 256 MiB margin, and mutation-time admission reserves 30 MiB
