# Verification

## Original packages

The original overlay snapshot and the snapshot with the exact held 0.70.0 patch both installed using the cached release and dependency tarballs. The checks ran with fresh XDG state as UID 1000 in network namespaces using the installed wrappers' original Git configuration. Both builds used SBCL 2.6.9.

| Assertion | Original 0.67.47 | Held 0.70.0 |
| --- | --- | --- |
| Installed version | Exit 1 after missing `VERSION` and recovery clone status 128 | Same |
| Active probe | Exit 1, source mismatch | Same |
| Active manifest input coverage | 336 records, missing `VERSION` | 350 records, missing `VERSION` and `sbcl-minimum.version` |
| ASDF metadata | Exit 1, missing `VERSION` | Same |
| Runtime data | Missing onboarding | Same |
| Git parity | Dirty porcelain with untracked paths enabled | Same |
| Trailing-slash clone | Exit 128, dubious ownership at `/usr/share/autolith//.git` | Same |
| Bootstrap stub | Missing, exit 127 | Same |
| Recovery probe | Version 2, exit 0 | Same |
| Invalid recovery core | Exit 1 | Same |

A scratch copy of the existing 0.67.47 installation answered the active probe after restoring `VERSION`. The offline registry exercise loaded the default registry and indexed one file through the packaged search worker. Pointing the worker at a root without the private helper failed with the helper's exact missing path and exit 1.

Build and assertion logs are under `/tmp/autolith-baselines.nONzAH` in `0.67.47-build.log`, `0.70.0-build.log`, the two `*-verified-assert.log` files, `active-restored-version.log`, and `registry-control.log`.

## Manager gates

`openspec validate fix-autolith-install-set --strict` passed. The full `just check` passed with the installed GHCup toolchain and the normal Git, GPG, and cache access. The existing Sbcl ebuild rewrite test passed with the revised donor constructs and checked that the new floor and parameterized assets preserve the template body. See `final-just-check.log` in the same log directory.

## Revision staging and wrapper

The first plain-lane build reached `src_install` and Git rejected the Portage-owned compile checkout. The corrected ebuild uses command-scoped trust for the build and staging trees. The direct SBCL 2.6.9 install then validated both manifests and packaged HEAD.

The revised package passed runtime data and ASDF metadata checks as UID 1000, reported clean Git porcelain with untracked paths enabled, and cloned the root-owned trailing-slash source at packaged HEAD. The tracked bootstrap stub printed re-emerge guidance with exit 1. The runtime environment resolved the Gentoo installation kind and left telemetry unset when the caller had it unset. A healthy post-install probe produced no warning. The invalid-core hook control printed the warning and re-emerge guidance.

Portage rejected each independently injected install-stage fault with exit 1.

| Fault | Diagnostic |
| --- | --- |
| Missing active input | `Missing or unreadable active manifest input: VERSION` |
| Missing onboarding | `Missing or unreadable onboarding resource: docs/onboarding-sources.org` |
| Mismatched recovery commit | `Recovery manifest provenance differs from packaged HEAD` |

The initial corrected installation still rejected the active probe as UID 1000, even though the recorded hashes, source path set, and runtime properties matched. A syscall trace showed the saved UIOP temporary-directory cache causing an access failure under Portage's private build tree before Git could run. Clearing that cache before dumping both cores produced a healthy installed active probe at packaged HEAD and `autolith version 0.67.47`.

See `revision-install-retry.log`, `revision-static.log`, `postinst-control.log`, `portage-fault-summary.log`, `direct-active-diagnosis.log`, `revision-core-rebuild.log`, and `revision-active-forced.log` in the verification log directory above.

The non-root forced-recovery check injected exit 86 into normal active execution. Recovery reported the same status, started clean committed source at `ef9a38f9e4756fa5507e2af0ed774ccc87134760`, printed `autolith version 0.67.47`, and exited 0. The check confirmed clean porcelain and the exact packaged HEAD in the recovered checkout. See `revision-active-forced.log`.

The installed offline registry check built the default tool registry and indexed the single `.txt` file through its packaged worker. It exited 0 with the ten-minute bound. A cold run exceeded the original five-minute bound, which is why the manager allows up to ten minutes for forced recovery and registry checks. See `revision-registry.log`.

## Manager smoke lanes

Both SBCL lanes reported a pass in the manager smoke command against the disposable revised overlay. The passing results came from separate invocations while iterating on the ebuild. Each lane passed all ten installed checks. The logs show the exact installed version, active probe, recovery probe, injected active exit 86, clean recovered checkout, and successful worker request.

| Lane | SBCL | Packaged HEAD | Run ID |
| --- | --- | --- | --- |
| Plain `amd64` | 2.6.9 | `ef9a38f9e4756fa5507e2af0ed774ccc87134760` | `20261127T004944-0800-2938782.d72b` |
| Tilde `~amd64` | 2.6.10 | `ed19824134370514145da55c368186552c7759fd` | `20261127T002909-0800-2885668.faf3` |

The per-lane logs are under `~/.cache/mndz/overlay-manager/smoke/logs/<run-id>/`. The final manager quality gate passed all 1,202 coverage tests and both HIE-based analyzers. Strict OpenSpec validation passed.

The revision is available as `/tmp/autolith-baselines.nONzAH/autolith-0.67.47-r1.patch`. It replaces the original ebuild with the same-PV revision and adds the package files. Operator emerge, manual clone, metadata generation, signed overlay commit, and the subsequent gated update are pending.

## Operator acceptance

The operator reported a successful emerge of `dev-util/autolith-0.67.47-r1`. The manual non-root trailing-slash clone succeeded using the installed wrapper environment and matched packaged HEAD `ed19824134370514145da55c368186552c7759fd`.

The automated `just run gencache autolith` attempt stopped because the overlay signing key was locked and the session had no controlling TTY for interactive GPG unlock.
Metadata regeneration produced the revision cache and removed the obsolete cache before the signing failure. The new cache checksum matches the revised ebuild.

Git verified the signature on operator commit `c569c50` and confirmed its scope is the Autolith revision, four package files, and the package cache rename. Publication authorization is pending.

## Gated update attempt

The subsequent update selected 0.71.1. The plain SBCL lane held the candidate after the registry check called the removed private function `AUTOLITH::SEARCH-WORKER-FILE-COUNT`. The failure was an undefined function, and the candidate reached the registry check after building and installing. Its log is in run `20261127T100359-0800-3109716.2eb5`, and the candidate was retained in the held directory for that run.

The registry helper now sends the same `:files` worker request used by `search.files` on both releases and requires the response to include the fixture file `example.txt`. The installed 0.67.47-r1 and the retained 0.71.1 sources with rebuilt native libraries both passed the targeted check in network-isolated namespaces. The 0.67.47-r1 missing-helper control still failed at the expected helper path. See `/tmp/autolith-registry-fix.Gc6S9Y/{previous,candidate,missing-helper}.log`. The manager's `just check` passed. The full gated update remains pending.

## Successful update

The operator's fresh `just run update autolith` selected 0.71.1. Run `20261127T105301-0800-3144229.3004` passed all ten installed checks in both SBCL lanes. The searches returned the fixture file, and forced recovery observed status 86, booted the clean packaged commit, and printed `autolith version 0.71.1` with exit 0. The plain lane recovered at `9d817eced53b581e7719c606012e1d5e9c37e82e` and the tilde lane at `e2754382fa30a5fe91a3c56e5f0db5e2f595aa75`.

Both lane logs precede the update commit. The assets repository recorded 0.71.1 in `447fe3d`. Git verified the signatures on overlay update `d1294b6` and prune `c364bf5`. The clean overlay branch matches `origin/master` at the prune commit, with 0.71.1 and its metadata in place of 0.67.47-r1.
