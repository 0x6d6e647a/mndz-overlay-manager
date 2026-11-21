## MODIFIED Requirements

### Requirement: Managed Portage workloads use the command jobs count

Before handing control to the workload in any manager-started container that runs Portage, the manager SHALL set `MAKEOPTS="-jN -l(N+1)"` in the container's `/etc/portage/make.conf`, where N is the resolved make-job count for update and smoke. For a Portage tools session of a command without a make-job option, retain its existing container startup default. The assignment SHALL supersede the inherited value while preserving unrelated configuration. Changing the command's jobs count SHALL NOT by itself require rebuilding the image.

#### Scenario: Reused image gets the current jobs limit

- **WHEN** smoke, a materialize session, or an update Portage tools session starts with `--make-jobs 4` from an image containing `MAKEOPTS="-j8 -l9"`
- **THEN** the workload sees `MAKEOPTS="-j4 -l5"` in `/etc/portage/make.conf`
- **AND** the source image still contains `MAKEOPTS="-j8 -l9"`

#### Scenario: Jobs flag is omitted

- **WHEN** a standalone smoke container starts on a 16-processor host with both counts omitted
- **THEN** the workload sees `MAKEOPTS="-j16 -l17"`

#### Scenario: Operator-supplied materialize image is used

- **WHEN** the manager starts a Portage workload from a usable `MNDZ_MATERIALIZE_IMAGE` tag
- **THEN** it applies the same runtime override in the container filesystem
