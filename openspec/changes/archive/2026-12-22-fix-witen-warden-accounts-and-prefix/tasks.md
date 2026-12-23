# Tasks

## 1. Manager: account packages need no policy

- [x] 1.1 Add `isAccountPackage` to `src/Update/Hardcoded.hs` (design D1). Cover it in `test/Test/Policy.hs`: true for `acct-user/x` and `acct-group/x`, false for `sec-keys/x` and `dev-util/acct-user`. Verify with `just coverage Policy`.
- [x] 1.2 Make `checkOne` in `src/Update/Check.hs` return `SkippedUnsupported` for account packages. Cover it in `test/Test/CheckPlan.hs` with `testUnsupportedNotFetched` for `acct-user/witen-warden`: no fetch, no line, no warning, row ends as `unsupported`. Keep a test that an unmapped `dev-util` package still warns. Verify with `just coverage CheckPlan`.
- [x] 1.3 Drop account packages from the selection at the start of `runUpdatePhases` in `src/Update/Spine.hs`. Test that a mixed selection plans only the other packages, and that a selection of only account packages succeeds with no outcome and no log line. Verify by running those tests with `just coverage <pattern>`.
- [x] 1.4 Let `runSmokeCommand` in `app/Main.hs` plan account packages without a policy, with an `Unsupported` technique. Put the choice in a function the test suite can reach, and test that an account package gets one laneless run and that an unmapped `dev-util` package is still refused. Verify by running those tests with `just coverage <pattern>`.
- [x] 1.5 Update the README sections on `outdated`, `update` and `smoke`: account packages are skipped silently by the first two and tested by `smoke`. Verify that the text matches the `outdated-command`, `update-command` and `smoke-checks` deltas.

## 2. Manager: smoke definitions

- [x] 2.1 In `src/Smoke/Definitions.hs`, extend `wardenDef` (design D5): `prefixUnsupported` with the reason, the `apparmor-profile` check, and the `apparmor` USE line. Extend `testWarden` and the USE assertions in `test/Test/SmokeDefinitions.hs`: a parser failure fails `apparmor-profile`, no check declares network, and the definition is prefix-unsupported with a reason naming `/usr/sbin/nft`. Verify with `just coverage SmokeDefinitions`.
- [x] 2.2 Add definitions for `acct-group/witen-warden`, `acct-group/witen-plugins` and `acct-user/witen-warden` with the `account` check. Test both run types:
  - native: fails on a wrong primary group, a missing `witen-plugins`, a wrong home, a wrong shell, mode `755`, and a missing group;
  - prefix: passes on the `sysusers.d` content, and fails when the file is missing or lacks the group, the home or the shell.
  - Verify with `just coverage SmokeDefinitions`.
- [x] 2.3 Change the test "definitions cover exactly the hardcoded policies" so that the definitions are the policy packages plus exactly these three account packages. Verify that it fails when a fourth definition without a policy is added.
- [x] 2.4 Update the README smoke section: use a neutral example for check groups in a prefix, and name `witen-warden-bin` as a prefix-unsupported package. Then run `openspec validate fix-witen-warden-accounts-and-prefix --strict` and `just check`. Verify that both pass.

## 3. Overlay: account packages and witen-warden-bin-0.1.60-r1

Groups 3 to 5 run in the sibling `mndz-overlay` repository unless a task names the manager.

- [x] 3.1 Add `acct-group/witen-warden`, `acct-group/witen-plugins` and `acct-user/witen-warden`, version 0, each with `metadata.xml` (design D2). Verify with `bash -n`, and with `ebuild … install` in a throwaway container from the native smoke image that `/usr/lib/sysusers.d/` holds the expected file for each.
- [x] 3.2 Rename `witen-warden-bin-0.1.60.ebuild` to `-0.1.60-r1.ebuild` and apply design D2 to D4: remove `pkg_setup`, add the account dependencies, `REQUIRED_USE` with its comment, `pkg_pretend`, the two helpers, the log-access units, the cron files, the `apparmor` flag, and the upgrade `elog`. Verify that only `-r1` exists, and that `grep -nE 'groupadd|useradd|mndz-prefix-loader'` finds nothing in it.
- [x] 3.3 Regenerate Manifest and md5-cache on the operator's TTY, with nothing staged: `just run gencache witen-warden-bin acct-user/witen-warden acct-group/witen-warden acct-group/witen-plugins`. Verify that only these packages and their cache entries change and that Warden's `DIST` lines are unchanged.
- [x] 3.4 In throwaway native containers, run in parallel, build `-r1` with each combination of `USE` `systemd` and `apparmor`. Verify that the image of each holds exactly the files design D4 lists for it, and that every `/usr/libexec/witen-warden/` program named in `ExecStartPre` is present and executable.
- [x] 3.5 In a throwaway native container, install 0.1.60, add a file to `/var/lib/witen`, then upgrade to `-r1`. Verify that the IDs, home, file and its ownership are unchanged, that the user is in `witen-plugins`, and that the `elog` appears.
- [x] 3.6 In a throwaway native container with `USE=-systemd`, run `log-access-cron` against a log that was rotated to mode `0640`. Verify that it does nothing while the service is reported stopped, and that `witen-warden` can read the log after a run with the service reported started (`rc-service` replaced by a stub).
- [x] 3.7 In a throwaway prefix container, run `emerge --pretend net-analyzer/witen-warden-bin`. Verify that it exits non-zero naming `!prefix`.
- [x] 3.8 Commit the packages, signed, after the operator confirms: the account packages first, then `net-analyzer/witen-warden-bin: 0.1.60-r1`, whose message says that groups added by hand are reset. Verify each with `git log --show-signature -1`.

## 4. Smoke, push, and check on a systemd host

- [x] 4.1 After the operator confirms, run `just run smoke --type all witen-warden-bin acct-user/witen-warden acct-group/witen-warden acct-group/witen-plugins` from the manager. Verify that all native runs pass, the three account packages pass in the prefix, and Warden's prefix line ends with `skip: prefix unsupported:` and the reason.
- [x] 4.2 Push the overlay after the operator confirms. Verify that `HEAD` matches `origin/master`.
- [x] 4.3 Ask the operator to upgrade their systemd host to `-r1` and restart `witen-warden`. Verify from its status and journal that:
  - no helper fails with status 203;
  - `witen-warden-log-access.timer` and `.path` are active;
  - the user keeps its IDs;
  - `/etc/cron.d/witen-warden-log-access` does not exist.

## 5. Publish and hand off

- [x] 5.1 Run `just run update witen-warden-bin` on the operator's TTY after they confirm. Do not resume the held 0.1.74 entry. Verify that the new ebuild is a rename of the `-r1` body, that its native gate passes including `apparmor-profile`, that the prefix skip is logged, and that it is published.
- [x] 5.2 Run `just run outdated` and verify that it names neither `witen-warden-bin` nor any `acct-*` package.
- [x] 5.3 Mark §4.5 of the wiki handoff `package-failure-prefix-smoke-handoff.md` resolved, with the run ids from 4.1 and 5.1 and the reason prefix support was declined. Verify that the section names both runs.

## Workflow follow-up

- At archive, sync the deltas into the living specs, and edit the Purpose of `net-analyzer-witen-warden-bin-seed` by hand: it still names the 0.1.19-r1 install layout. Rerun `openspec validate --specs --strict` and `just check`.
- The operator can discard the held 0.1.74 entry once a newer version is published.
