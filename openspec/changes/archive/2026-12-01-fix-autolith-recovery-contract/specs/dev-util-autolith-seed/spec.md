# Spec Delta

## ADDED Requirements

### Requirement: Operator smoke acceptance covers failure and explicit recovery

The operator SHALL verify the published candidate under an unprivileged account, with successful candidate version output, healthy active and recovery probes, a clone of packaged provenance, and positive session-start evidence for the relocated helper and default tool registry. Acceptance SHALL include a forced active failure that surfaces its status with pristine-session advice, and an explicit recovery that boots pristine committed source.

#### Scenario: smoke commands

- **WHEN** the candidate is emerged
- **THEN** `autolith --version` exits successfully and reports the installed PV
- **AND** both packaged core probes report valid records
- **AND** an offline exercise builds the default tool registry and resolves the packaged search worker under the share directory

#### Scenario: Active failure does not recover automatically

- **WHEN** an unprivileged user forces the installed active path to fail with fresh user state
- **THEN** the launcher exits with the injected status and prints the advice to run `autolith --pristine`
- **AND** no recovery checkout is created

#### Scenario: Explicit pristine recovery

- **WHEN** an unprivileged user requests recovery with fresh user state
- **THEN** recovery clones the packaged commit and boots pristine committed source
- **AND** exactly one recovery checkout exists, at the packaged commit, with a clean working tree
- **AND** a version request reports the installed PV and exits successfully

## REMOVED Requirements

### Requirement: Operator smoke acceptance

**Reason**: Upstream Autolith 0.72.0 no longer recovers automatically from a fatal active failure, so acceptance of "forced active failure followed by a successful pristine recovery" cannot be observed as one flow.

**Migration**: Use "Operator smoke acceptance covers failure and explicit recovery", which keeps the version, probe, provenance, and session-start acceptance and splits failure and recovery into separate scenarios.
