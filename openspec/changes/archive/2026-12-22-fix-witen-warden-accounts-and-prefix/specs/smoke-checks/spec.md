# Spec Delta

## MODIFIED Requirements

### Requirement: Every policy package has a smoke definition

The program SHALL carry a smoke definition for every package that has a hardcoded update policy, including `Unsupported` packages. A definition SHALL contain at least one check.

#### Scenario: Policy package without a program

- **WHEN** the operator runs `smoke craft-fonts`
- **THEN** the run performs at least one check (for example that the font files are installed)

#### Scenario: Definition without a policy

- **WHEN** a definition exists for a package that has no update policy
- **THEN** that package is an account package (category `acct-user` or `acct-group`)

## ADDED Requirements

### Requirement: Account packages are smoked without a policy

`smoke` SHALL test a selected package in category `acct-user` or `acct-group` that has a smoke definition although it has no update policy, as a package without a runtime lane. An account package without a definition SHALL hard-fail like any other package.

#### Scenario: Account package selected

- **WHEN** the operator runs `smoke acct-user/witen-warden`
- **THEN** the package is installed and its checks run

#### Scenario: New account package without a definition

- **WHEN** the overlay contains `acct-user/newuser` without a smoke definition and the operator runs `smoke`
- **THEN** the program exits with status `1` naming `acct-user/newuser`
- **AND** no container is created

### Requirement: Group package smoke proves the group

The definitions of `acct-group/witen-warden` and `acct-group/witen-plugins` SHALL each include an offline `account` check. In a native run it SHALL pass only when the group exists. In a prefix run, where no accounts are created, it SHALL pass only when the package's `sysusers.d` file is installed under `EPREFIX` and declares the group.

#### Scenario: Native run

- **WHEN** `acct-group/witen-plugins` is tested in a native run
- **THEN** `account` passes only if the group database holds `witen-plugins`

#### Scenario: Prefix run

- **WHEN** `acct-group/witen-plugins` is tested in a prefix run
- **THEN** `account` passes when `${EPREFIX}/usr/lib/sysusers.d/acct-group-witen-plugins.conf` declares group `witen-plugins`

### Requirement: User package smoke proves the account natively

In a native run, the `acct-user/witen-warden` definition's offline `account` check SHALL pass only when user `witen-warden` has primary group `witen-warden`, membership in `witen-plugins`, home `/var/lib/witen`, and shell `/sbin/nologin`, and the home has mode `0700` and belongs to that user.

#### Scenario: Correct account

- **WHEN** `acct-user/witen-warden` is tested in a native run
- **THEN** `account` passes

#### Scenario: Home readable by others

- **WHEN** the installed home has mode `0755`
- **THEN** `account` fails

### Requirement: User package smoke checks the declaration in a prefix

In a prefix run, the `acct-user/witen-warden` definition's `account` check SHALL pass only when the package's `sysusers.d` file is installed under `EPREFIX` and declares the user with its home, its shell, and its membership in `witen-plugins`.

#### Scenario: Prefix run

- **WHEN** `acct-user/witen-warden` is tested in a prefix run
- **THEN** `account` passes without a `witen-warden` user on the container's system

### Requirement: witen-warden-bin smoke is native only

The `net-analyzer/witen-warden-bin` definition SHALL declare the package unsupported in prefix, with a reason that says it is a root firewall service that runs the host's `/usr/sbin/nft`.

#### Scenario: Gated update

- **WHEN** `update` gates a new `witen-warden-bin` version whose native run passes
- **THEN** the gate passes and logs `skip: prefix unsupported:` with the reason

### Requirement: witen-warden-bin smoke parses the AppArmor profile

The `net-analyzer/witen-warden-bin` definition SHALL enable the package's `apparmor` flag for its runs and SHALL include an offline `apparmor-profile` check that passes only when `apparmor_parser` parses `/etc/apparmor.d/usr.bin.warden` without loading it into the kernel.

#### Scenario: Valid profile

- **WHEN** the installed profile parses
- **THEN** `apparmor-profile` passes as the non-root check user

#### Scenario: Broken profile

- **WHEN** a new version ships a profile that names an unknown capability
- **THEN** `apparmor-profile` fails and `update` does not publish that version
