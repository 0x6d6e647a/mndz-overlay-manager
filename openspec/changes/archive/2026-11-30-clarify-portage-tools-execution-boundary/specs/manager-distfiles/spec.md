# Spec Delta

## MODIFIED Requirements

### Requirement: eclean refuses system Portage DISTDIR

The `eclean` command SHALL refuse to delete when the effective distfiles path is the system Portage DISTDIR. System DISTDIR SHALL include at least `/var/cache/distfiles` after path canonicalization and, when discoverable, the live Portage `DISTDIR` setting. The live setting comes from an optional host `portageq` probe; when it is unavailable, the guard SHALL use the canonical path alone, without error. On refuse, the program SHALL log an error, SHALL NOT delete, and SHALL exit with status `1`.

#### Scenario: eclean refuses /var/cache/distfiles

- **WHEN** the user runs `eclean` with `--distfiles-path /var/cache/distfiles` (or equivalent canonical path)
- **THEN** the program logs an error, does not delete the directory, and exits with status `1`

#### Scenario: update may still use system path

- **WHEN** the user sets `distfiles-path` to `/var/cache/distfiles` and runs `update`
- **THEN** the program does not refuse solely because the path is the system DISTDIR (preflight usability still applies)

#### Scenario: Host without portageq

- **WHEN** the user runs `eclean` on a host without `portageq`
- **THEN** the guard compares the path to the canonical system DISTDIR only and `eclean` does not fail because `portageq` is missing
