# Tasks

## 1. Apt package index source

- [x] 1.1 Add `AptIndex { aptPackage, aptIndexUrls }` to `UpdateSource` in `src/Update/Types.hs`, and handle it wherever the compiler reports a missing case. Add its identifier `apt:<package>:<url>,<url>` to `updateSourceId` in `src/Update/CheckCache.hs`. Verify `just coverage 'CheckCache'` covers the identifier, a miss when either URL changes, and reuse within the TTL.
- [x] 1.2 Add a pure index parser and newest-common-version function in `src/Update/Http.hs`. Verify `just coverage 'Apt index'` covers the `update-source` scenarios:
  - both indexes list the newest version;
  - one architecture is behind;
  - a backport is the last entry;
  - another package has a higher version;
  - a `Version` that is not a numeric PV is skipped;
  - continuation lines that look like fields are ignored.
- [x] 1.3 Add `fetchAptIndexWithHttp` on top of `getUrlBody`, and dispatch to it in `src/Update/Check.hs`. Verify `just coverage 'Fetch Apt index'` with a fake HTTP client covers:
  - two good indexes;
  - one index returning 503 (the error names its URL);
  - an HTML body with status 200 (the error names its URL);
  - no version in common.
- [x] 1.4 Update README's `outdated` section: what an apt index source reads, and that the newest version listed for every architecture is used. Verify the text matches the "Apt package index version" requirement.

## 2. Policy and smoke definition

A test requires policies and smoke definitions to match, so 2.1 to 2.4 land together.

- [x] 2.1 Register `dev-util/claude-desktop-bin` in `src/Update/Hardcoded.hs`: `GitMvAndManifest`, the `AptIndex` source with the two index URLs, no channels, an empty allowlist. Verify `just coverage 'Hardcoded Claude Desktop'`, including the bare name `claude-desktop-bin`. Verify `just coverage 'Claude Desktop GitMv'`, modelled on the Kiro IDE test, shows a bump that keeps the ebuild body and retires the old ebuild.
- [x] 2.2 Add the definition to `src/Smoke/Definitions.hs` with its `package.use` lines, its extra atoms (design decision 8), and the checks `version`, `loads` and `fonts`. Verify `just coverage 'claude-desktop-bin'` with fake outcomes:
  - a wrong version, a missing library, and a host loader in a prefix each fail;
  - `fonts` fails on `Fontconfig error` and when the missing-display message is absent.
- [x] 2.3 Add the networked `window` check. It waits for the window by polling the app's log, stops early when the app exits, and never passes `--no-sandbox`. Verify with fake commands that each missing step fails and is named: window, login page, link, and (native only) the managed setting.
- [x] 2.4 Add the offline `cowork` check: firmware boot with `accel=tcg`, the virtiofsd socket, and a `strace -ff` of the app's start. Verify with fake commands that each missing part fails and is named, and that a prefix run fails when the trace finds a part outside `EPREFIX`.
- [x] 2.5 Add the networked `signed-index` check (design decision 9). Verify with fake commands that these fail and are named: a wrong fingerprint, an index that does not match `Release`, a `.deb` that does not match its index, and one that does not match the Manifest.
- [x] 2.6 Extend the test that lists the networked checks by exactly `window` and `signed-index`. Verify it passes, together with "shell snippets resolve absolute paths through EPREFIX" and "definitions cover exactly the hardcoded policies".

## 3. Manager gate

- [x] 3.1 Run `openspec validate add-dev-util-claude-desktop-bin --type change --strict`. Verify the only findings are the two length warnings on requirements that were already over 500 characters ("Hardcoded source overrides", "Overlay test USE and RESTRICT convention").
- [x] 3.2 Run `just check` and verify it exits `0`.

## 4. Seed version

- [x] 4.1 Re-read both indexes. If `20.3155.2` is no longer the newest common version, take the second-newest as the seed, and update the PVs in this change's proposal, specs, design and tasks before writing the ebuild. Verify both `.deb` URLs of the seed and of the newest version return HTTP 200.

## 5. Overlay: package seed (procedure steps 1–2)

All overlay work is in `/home/mndz/repos/com.github/0x6d6e647a/mndz-overlay`. Stage nothing before `gencache`, which commits the md5-cache itself.

- [x] 5.1 Add `dev-util/claude-desktop-bin/claude-desktop-bin-20.3155.1.ebuild` (or the 4.1 version) with its downloads, dependencies, USE flags and native layout, per `dev-util-claude-desktop-bin-seed` and the design. Verify `bash -n` accepts it and a native build installs the files that the "Install layout" requirement lists and none that it forbids.
- [x] 5.2 Add the prefix parts: the loader, the wrapper, the desktop entry's `Exec` paths, and the guarded Cowork path replacement. Verify in the prefix image that:
  - every `Exec` line starts with `${EPREFIX}/usr/bin/claude-desktop`;
  - the archive keeps its size and each old path is gone;
  - the build dies and names the path when a string is missing or appears twice.
- [x] 5.3 Add the flag-gated files: Cowork's firmware links, the AppArmor profile, the GNOME search provider, and the `suid` mode. Verify a build with every flag on installs all of them, a build with every flag off installs none, and `apparmor_parser -Q` accepts the profile.
- [x] 5.4 Add `/etc/claude-desktop/managed-settings.json` (native only), the `cowork` message in `pkg_postinst`, and `metadata.xml` with the flag descriptions. Verify that `jq` reads the setting as `true`, a prefix build installs no such file, and `pkgcheck scan` reports nothing that the overlay's other prebuilt packages do not.
- [x] 5.5 Generate the Manifest from the package directory with `DISTDIR="${HOME}/.cache/mndz/overlay-manager/distfiles"` and a `PORTAGE_REPOSITORIES` that puts `mndz` at the worktree. This is all of procedure step 2, since the package has no assets to materialize. Verify the Manifest has two `DIST` lines and that each SHA-256 matches the signed index.
- [x] 5.6 Ask the operator to run `just run gencache dev-util/claude-desktop-bin` on their TTY. Then make one signed local commit, `dev-util/claude-desktop-bin: 20.3155.1` (or the 4.1 version), with the ebuild, `files/`, `metadata.xml`, Manifest and md5-cache, and the gencache commit folded in. Do not push. Verify `git log -1 --format='%G? %s'` prints `G` and that subject.

## 6. Seed smoke and sign-in test (procedure steps 3–4)

Until 7.2 is done, do not run `update` for any other package: it would push the seed.

- [x] 6.1 Run `just run smoke dev-util/claude-desktop-bin`. Verify the seed reports `pass` for `[native]` and `[prefix]`, with all six checks. The first run also builds qemu, about 10 minutes for each type.
- [x] 6.2 Ask the operator to emerge the seed with `cowork` on their machine and report on:
  - signing in through the browser;
  - still being signed in after quitting and restarting the app;
  - no update notice while the newer version is in Anthropic's index;
  - one Cowork chat, with access to `/dev/kvm` and `/dev/vhost-vsock`.

  The first three must pass before group 7. A Cowork failure blocks only when the package causes it; otherwise record the result in design.md.

## 7. Detect and publish the update (procedure steps 5–8)

- [x] 7.1 Step 5: run `just run outdated dev-util/claude-desktop-bin` and `just run outdated claude-desktop-bin`. Verify both print `dev-util/claude-desktop-bin 20.3155.1 -> <newest>` and exit `0`, and that `just run outdated claude-desktop-bin-20.3155.1` exits `1` before package work.
- [x] 7.2 Step 6: ask the operator to run `just run update dev-util/claude-desktop-bin` on their TTY. Do not start it unattended. Verify:
  - one signed commit `dev-util/claude-desktop-bin: <newest>`, gated native and prefix;
  - the seed ebuild is gone, the body is unchanged, and the Manifest and md5-cache match;
  - the push includes the seed commit, and no assets release was published.
- [x] 7.3 Steps 7–8: check in the smoke logs of the 7.2 `update` run that the newest version passed all six checks in both types. A second `just run smoke` on the published tree is not needed: `update` tested the exact files it committed, nothing landed in the overlay after it, and the package has no assets of ours, so the gate downloaded the `.deb` from Anthropic as a user would. Then ask the operator to upgrade their install. Verify `claude-desktop --version` prints the newest version and the app is still signed in. Steps 9–10 do not apply: the package is prebuilt and exempt from `IUSE=test`.

## Workflow follow-up

- After group 7 is green, sync the deltas into the living specs and archive this change (`/mndz-openspec-finish`). At sync, extend the Purpose of `sec-keys-openpgp-keys-anthropic-claude-code-seed`: the key also signs Claude Desktop's apt repository. The seed requirement keeps naming the PV that `update` retired, as the other seeds do.
- Two separate changes are owed after this one: `dev-util/grok-bot-bin`'s USE flags and AppArmor dependency, and a general scheme for ebuilds per release channel and architecture.
