# Spec Delta

## ADDED Requirements

### Requirement: README documents the prefix smoke type

`README.md` SHALL document:
- `--type native|prefix|all` and the `[native]`/`[prefix]` result labels;
- what the prefix type checks: a RAP Gentoo Prefix on CentOS 7;
- the prefix image tag, its bootstrap and refresh layers, and that the first build takes hours;
- `--reset-prefix-image`, prefix-unsupported skips, and the supported architectures;
- the volumes `mndz-smoke-prefix-binpkgs` and `mndz-smoke-prefix-compile-cache`;
- the stale bootstrap pin warning.

#### Scenario: Operator sees the stale-pin warning

- **WHEN** an operator reads `README.md` after seeing the stale bootstrap pin warning
- **THEN** it explains that the warning does not fail commands and that bumping the pin is a contributor change

#### Scenario: Operator reads prefix image cost

- **WHEN** an operator reads the prefix section of `README.md`
- **THEN** it states that the first prefix image build takes several hours and when the bootstrap is rebuilt

### Requirement: README documents the smoke image refresh interval

`README.md` SHALL document the config key `smoke-image-refresh-interval`, its default of seven days, and that it refreshes both the native smoke image and the prefix image's refresh layer without re-running the prefix bootstrap.

#### Scenario: Operator finds the refresh key

- **WHEN** an operator reads `README.md` configuration documentation
- **THEN** it lists `smoke-image-refresh-interval` with its default and what it refreshes

### Requirement: CONTRIBUTING documents prefix bootstrap bumps

`CONTRIBUTING.md` SHALL document how the pinned `bootstrap-prefix.sh` is bumped:
- each bump is its own OpenSpec change;
- `scripts/bump-prefix-bootstrap` fetches and pins the script and checks the local patches;
- the bump reviews upstream's diff against each patch's stated cause;
- one validation bootstrap and its verification must pass;
- where the patches and pins live.

#### Scenario: Contributor bumps the pin

- **WHEN** a contributor reads `CONTRIBUTING.md` to bump the prefix bootstrap
- **THEN** it names `scripts/bump-prefix-bootstrap`, the patch check, and the validation run

## MODIFIED Requirements

### Requirement: README runtime table matches host requirements

`README.md` runtime requirements SHALL state: `list` needs neither Portage, GPG, nor Docker; `outdated` needs `git` and `gpg` (for the tree) but not Portage or Docker; `update` and `gencache` need `git`, `gpg`, and `docker` but not host `ebuild`, `egencache`, or `portageq`; the first `update` or `gencache` on a host with no image builds a base-only image; and `smoke` needs `git`, `gpg`, and Docker Engine 28.0 or newer with the containerd image store, builds its own images on first use, and needs a supported host architecture for the prefix type.

#### Scenario: Operator reads outdated requirements

- **WHEN** an operator reads the README runtime requirements for `outdated`
- **THEN** it lists `git` and `gpg` and does not list Portage or Docker

#### Scenario: Operator reads smoke requirements

- **WHEN** an operator reads the README runtime requirements for `smoke`
- **THEN** it lists `git`, `gpg`, and `docker`, the minimum Docker Engine version, and the containerd image store
- **AND** it states the prefix type's architecture requirement

### Requirement: README documents gated publishing

`README.md` SHALL document, in its `update` section:

- that each update is smoke-tested in both the native and prefix types before any publish or commit, and that there is no opt-out;
- that a prefix run starts only after the matching native run passes;
- the per-unit order from build to overlay push;
- that unpublished distfiles are served to the gate by a fetch shim;
- the prerequisites, Docker 28 or newer, the containerd image store, and a supported architecture for prefix, which apply whenever work exists;
- `--no-compile-cache`.

#### Scenario: Operator reads why update takes longer

- **WHEN** an operator reads the `update` section of `README.md`
- **THEN** it explains that each update runs a native and a prefix smoke run per lane ceiling before publishing
