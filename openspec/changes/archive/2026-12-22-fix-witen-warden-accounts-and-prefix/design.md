# Design

## Context

See proposal.md (Why) for the failures. These constraints shape the design:

- **Template copy.** `update` copies the newest ebuild into the next PV and drops the revision, so whatever `-r1` contains reaches every later version.
- **Policy lookups.** Without a policy, `outdated` warns that the package is unconfigured, `update` warns and soft-skips, and `smoke` exits 1 with "no update policy" (`app/Main.hs`, `runSmokeCommand`), even when the package has a definition.
- **Update sources.** Every `PackagePolicy` needs an `UpdateSource`. Account packages have no upstream to name.
- **Smoke checks are static.** A check cannot exist in only one run type. It branches on `ccEprefix`, as `modesAre` does.
- **Smoke profile.** The image is an OpenRC stage3, so native runs build with `USE=-systemd`.
- **Upstream files.** 0.1.60, 0.1.74 and 0.1.78 ship the same file list. The log-access and confinement units and the cron files are identical in all three. `warden.service` and the AppArmor profile change between versions.

Spike results (2026-12-22) that the decisions rely on:

- **Upgrade.** Replacing the self-made accounts with `acct-*` packages kept IDs, home, modes, files and a running process. The comment and group list were reset.
- **Prefix refusal.** With both refusals present, `REQUIRED_USE` stops first, both in `emerge --pretend` and when `ebuild` is run directly.
- **AppArmor.** The profiles of 0.1.60 and 0.1.78 parse only when `sec-policy/apparmor-profiles` is installed. An unprivileged user can run `apparmor_parser -Q -K`, and it rejects a broken profile.

## Goals / Non-Goals

**Goals:**

- One rule for account packages, used by `outdated`, `update` and `smoke`.
- Every file the service unit calls or wants exists, or is absent because of a USE flag.
- A new upstream version that drops or renames an installed file fails its build.

**Non-Goals:**

- A new update technique or a new update source.
- A way to declare a check for one run type only.
- Preserving groups an operator added to `witen-warden` by hand. The eclass offers `ACCT_USER_WITEN_WARDEN_GROUPS_ADD` in `make.conf`.

## Decisions

### D1. Account packages are recognised by category

`Update.Hardcoded` gets `isAccountPackage :: PackageKey -> Bool`, true for `acct-user` and `acct-group`, using `splitPackageKey`. Three places use it:

- **`checkOne`** (`src/Update/Check.hs`) returns `SkippedUnsupported` before the policy lookup. That status already prints nothing, logs nothing and ends the progress row as `unsupported`.
- **`runUpdatePhases`** (`src/Update/Spine.hs`) drops these packages from `selected` before planning. A `PlanSoftSkip` would log a warning, because every soft skip does.
- **`runSmokeCommand`** (`app/Main.hs`) uses an `Unsupported` technique for them in place of the missing policy. `laneRuntimeFor` then gives no lane, as for the Anthropic key package.

The missing-definition check stays as it is, so an account package without a definition still stops `smoke`.

*Alternative:* an `Unsupported` policy per package, like the Anthropic key. Rejected in Q5: it needs an invented source, and `update` would log a warning for each package.

### D2. The account packages

Each is a version-0 ebuild with `ACCT_GROUP_ID=-1` or `ACCT_USER_ID=-1`. The user package:

```bash
ACCT_USER_ID=-1
ACCT_USER_HOME=/var/lib/witen
ACCT_USER_HOME_PERMS=0700
ACCT_USER_GROUPS=( witen-warden witen-plugins )
KEYWORDS="~amd64"
acct-user_add_deps
```

`KEYWORDS` is written out although the eclasses have a default, because the smoke planner reads it from the ebuild text and skips an ebuild without a host keyword. The value follows Warden's.

Dynamic IDs follow the eclass advice for overlays and match whatever an existing host already has. The categories exist in `::gentoo`, so the overlay needs no `profiles/categories`.

`witen-warden-bin` puts `acct-group/witen-warden` in `BDEPEND` as well as `RDEPEND`, because `fowners` in `src_install` needs the group at build time.

### D3. Refusing a prefix

```bash
# Warden is a root firewall service and runs the host's /usr/sbin/nft.
REQUIRED_USE="!prefix"

pkg_pretend() {
	use prefix && die "Warden is a root firewall service and runs /usr/sbin/nft; it does not work in a Gentoo Prefix"
}
```

`REQUIRED_USE` refuses at dependency calculation, before anything is installed. Its message names only the flag, so the reason is in the comment beside it and in `pkg_pretend`. In the spike `pkg_pretend` was never reached. It is a backstop only.

`mndz-prefix-loader` is not used, because no prefix build exists. In the manager, `wardenDef` is wrapped in `prefixUnsupported` with the same reason.

### D4. Which files follow which flag

| Files | Installed when |
|-------|----------------|
| `prepare-confinement`, `prepare-ssh-facts` | always: `witen-warden.service` calls both |
| `witen-warden-log-access.{service,path,timer}` | always |
| `log-access-cron`, `/etc/cron.d/witen-warden-log-access` | `USE=-systemd` |
| `/etc/apparmor.d/usr.bin.warden`, `witen-warden-confinement.{service,path,timer}` | `USE=apparmor` |

- **systemd units are not behind `systemd`.** This follows Gentoo practice: small unit files are installed for everyone.
- **The cron job is.** The script exits at once when the OpenRC service is not running, but cron would still start it 720 times a day on a systemd host. `btrfsmaintenance` makes the same split.
- **The flag decides, not the running init system.** Detection at install time goes wrong in chroots and binary packages.
- **With `USE=-apparmor`,** `witen-warden.service` still has `Wants=` for the confinement units. systemd ignores a missing wanted unit, and `prepare-confinement` leaves hosts without a profile alone.

`doexe`, `doins` and `systemd_dounit` die on a missing file, so a renamed upstream file fails the build instead of being left out.

### D5. Smoke definitions

- **`wardenDef`** gains `apparmor-profile`, which runs `apparmor_parser -Q -K /etc/apparmor.d/usr.bin.warden` and expects exit 0, and the `package.use` line `net-analyzer/witen-warden-bin apparmor`. `-Q` skips the kernel load and `-K` the cache, so it needs no privilege.
- **Account packages** get one check, `account`, that branches on `ccEprefix`:
  - *Native group:* `getent group <name>`.
  - *Native user:* `getent passwd`, `id -gn`, `id -Gn`, and `stat -c '%a %U:%G' /var/lib/witen`, compared with the expected values.
  - *Prefix:* the content of `${EPREFIX}/usr/lib/sysusers.d/<category>-<name>.conf`.

Expected values are written in the definition, not read from the installed `sysusers.d` file. Reading them there would let a typo in the ebuild confirm itself.

## Risks / Trade-offs

- **[A policy forgotten for a real package in `acct-*`]** → The categories hold only eclass-built accounts, and each new one still needs a definition.
- **[Operator-added groups disappear on upgrade]** → Release note in the commit message and an `elog` that names `ACCT_USER_WITEN_WARDEN_GROUPS_ADD` on upgrade from an older revision.
- **[Downgrade below `-r1` followed by `--depclean`]** → Removing `acct-user/witen-warden` locks the account and leaves its data. Roll back by reinstalling the older ebuild and keeping the account packages.
- **[`USE=systemd` on a machine that boots OpenRC]** → No cron job there. Log access is still repaired at each service start.
- **[The confinement timer may restart Warden, at most hourly]** → Only with `USE=apparmor`, and only when the running daemon is unconfined.
- **[Smoke never runs the systemd units]** → Smoke has no systemd. They are checked once on the operator's systemd host before `update` copies the ebuild.
- **[Smoke gets slower]** → `apparmor` pulls in two more packages per native run, normally from the binary-package volume.

## Migration Plan

1. Land the manager change first. Without it, `smoke` refuses the account packages.
2. Commit the overlay packages and the revision, regenerate the cache, smoke them, then push.
3. Check the revision on the operator's systemd host.
4. Run `update witen-warden-bin`. The held 0.1.74 entry is not resumed.

**Rollback:** revert the overlay commits. Hosts that already upgraded keep working accounts.
