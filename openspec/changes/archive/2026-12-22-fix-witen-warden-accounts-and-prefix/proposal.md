# Proposal

## Why

`update` holds `net-analyzer/witen-warden-bin`: the overlay is on 0.1.60, 0.1.74 is held and upstream is at 0.1.78. The native gate passes, but the prefix gate dies in `pkg_setup` with `failed to create group witen-warden`, because the ebuild calls `groupadd` and `useradd` itself.

Spikes on 2026-12-22 showed that repairing the build would not give a useful prefix package:

- **The daemon does not fit a prefix.** It runs the hardcoded `/usr/sbin/nft`, so it needs a host nftables and root or `CAP_NET_ADMIN`. With prefix iptables it refuses to start: "resolved binary is outside trusted system paths".
- **The CLI alone is of little use.** Thirteen commands, among them `stats`, `ban` and `tui`, refuse without a running daemon.

The same work showed native gaps. The unit calls two helpers that the ebuild does not install, so each start logs two status 203 failures. Nothing restores Warden's read access after a log rotation.

## What Changes

- **New overlay packages** `acct-group/witen-warden`, `acct-group/witen-plugins` and `acct-user/witen-warden`, with dynamic IDs. The user has home `/var/lib/witen`, mode 0700, and is a member of `witen-plugins`, the group the shipped configuration expects for web plugins.
- **`net-analyzer/witen-warden-bin-0.1.60-r1`:**
  - **Accounts** come from the `acct-*` packages. `pkg_setup` is removed.
  - **Prefix** is refused by `REQUIRED_USE="!prefix"`, with a `pkg_pretend` that states the reason as a backstop.
  - **Helpers** `prepare-confinement` and `prepare-ssh-facts` are installed.
  - **Log access** is repaired while Warden runs: the `witen-warden-log-access` systemd units always, and upstream's cron job with `USE=-systemd`.
  - **AppArmor** is a new `apparmor` USE flag, off by default. It installs upstream's profile and the confinement units.
- **Manager:**
  - Packages in `acct-user` and `acct-group` need no update policy. `outdated` and `update` skip them silently. Each one still needs a smoke definition.
  - `witen-warden-bin` is declared unsupported in prefix, with a reason. Its native runs enable `apparmor` and parse the installed profile.
  - The three account packages get smoke definitions: the real account natively, the `sysusers.d` file in a prefix.
- **Rollout:** smoke the new revision and the account packages, push, then run `update witen-warden-bin`, which copies the fixed ebuild to the latest version.

## Non-goals

- Running Warden, or only its CLI, in a prefix.
- Repairing an unmodified 0.1.74 held entry. It holds the old ebuild and is not resumed.
- Enforcing the AppArmor profile, which upstream ships in complain mode, or enabling AppArmor in a kernel.
- Upstream's SELinux module, which the Debian and portable artifacts do not contain.
- Upstream's cron fallbacks for systems without `/etc/cron.d`.
- Enabling, starting or restarting the service on install or upgrade.
- Changes to update planning, template selection, or package targets. No version is given on the command line.

## Capabilities

### New Capabilities

None. The account packages exist only for Warden, so its seed spec covers them.

### Modified Capabilities

- `net-analyzer-witen-warden-bin-seed`: drops the version pins. Adds the account packages, the prefix refusal, the helpers, the log access repair and the `apparmor` flag.
- `smoke-checks`: account packages need a definition without having a policy. Adds the checks of the account packages and Warden's profile check.
- `smoke-prefix-environment`: the check-group scenario no longer uses `witen-warden`, which has no prefix run.
- `outdated-command`: account packages are skipped silently instead of being reported as unconfigured.
- `update-command`: account packages are left out without a warning.

## Impact

- **Manager code:** `src/Update/Hardcoded.hs`, `src/Update/Check.hs`, `src/Update/Spine.hs`, `src/Smoke/Definitions.hs`, `app/Main.hs`, and their tests.
- **Docs:** the README sections on `outdated`, `update` and `smoke`. CONTRIBUTING and AGENTS do not change.
- **Overlay** (`mndz-overlay`, separate repo, GPG-signed commits): two new categories, three new packages, one revision, and their Manifest and md5-cache entries.
- **Existing installs:** the upgrade keeps the user's and group's IDs, home and files. It resets the comment and group list, so groups an operator added to `witen-warden` by hand are removed.
- **Dependencies:** `virtual/cron` with `USE=-systemd`. `sys-apps/apparmor` and `sec-policy/apparmor-profiles` with `USE=apparmor`.
- **First declared prefix-unsupported package.** The mechanism already exists in `smoke` and in the gate.
