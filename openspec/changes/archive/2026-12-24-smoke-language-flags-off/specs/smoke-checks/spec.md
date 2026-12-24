# Spec Delta

## MODIFIED Requirements

### Requirement: Extra atoms, keywords, and USE per definition

A definition MAY name Gentoo atoms to install after the package under test for use by its checks, MAY name Gentoo atoms whose testing keywords are accepted for its runs, and MAY name `package.use` lines (an atom and its flags) for its runs. `smoke` SHALL install, accept, and set exactly those, plus the language setting of a languages-off run (see `smoke-environment`). A failure to install an extra atom SHALL fail the run at stage `check`, naming the atom.

#### Scenario: Helper tool for a check

- **WHEN** a definition names `dev-vcs/git` as an extra atom
- **THEN** `git` is installed after the package under test and before the first check

#### Scenario: Dependency needs a USE flag the profile lacks

- **WHEN** a craft app's default `USE=X` requires `x11-libs/libxkbcommon[X]` and its definition names `x11-libs/libxkbcommon X`
- **THEN** the run's container has that line in `/etc/portage/package.use` and the dependencies step resolves
