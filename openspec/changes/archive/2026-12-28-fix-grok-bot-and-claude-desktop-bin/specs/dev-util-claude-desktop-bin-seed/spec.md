# Spec Delta

## MODIFIED Requirements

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
