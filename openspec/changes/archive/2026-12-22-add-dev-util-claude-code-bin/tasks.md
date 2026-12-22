# Tasks

## 1. Release channels: policy, plan and outdated

- [x] 1.1 Add `ReleaseChannel` (label, `UpdateSource`) and an ordered `policyChannels` field to `PackagePolicy` in `src/Update/Types.hs`, empty for every existing entry. Verify `just coverage 'Hardcoded'` passes unchanged.
- [x] 1.2 Add a pure channel planner, given the channel targets and the local versions:
  - serving by rank, clamped to the oldest;
  - targets present at any revision;
  - ahead channels;
  - the planned set;
  - channel lines in policy order;
  - removal lines, excluding `FROM` versions and versions overlay atom closure keeps.

  Verify `just coverage 'Release channels plan'` covers every `release-channels` scenario: two versions, one version serving both, channels coinciding, a `latest` rollback, both behind, up to date, and `stable` catching up.
- [x] 1.3 Route channel packages in `checkOne` (`src/Update/Check.hs`) to a channel check. It fetches every channel through the `Fetcher`, treats any failed channel as a package `FetchError`, prints labelled `Outdated` lines, and logs the ahead warning per ahead channel. Verify with fake fetchers: `just coverage 'channel outdated'` covers the both-behind lines, the `2.1.354 -> 2.1.355 (latest)` single line, and one feed returning 503.
- [x] 1.4 Add a `ChannelsPayload` (label to remote PV) to `src/Update/CheckCache.hs`. Store it only when every channel fetch succeeded, and make the fingerprint's source identifier list every channel's label and source in order. Verify `just coverage 'CheckCache'`:
  - a stored entry is reused within the TTL;
  - a changed channel URL is a miss;
  - a fetch failure stores nothing.
- [x] 1.5 Update README's `outdated` section:
  - channel packages print one labelled line per channel gap and `PV -> removed` lines;
  - the sentence "GitMv packages do not print `-> removed` lines" now applies to GitMv packages without channels;
  - the check-cache paragraph says channel packages store one version per channel.

  Verify the documented lines match the `release-channels` scenarios word for word.

## 2. Release channels: apply

- [x] 2.1 Change `pruneExtras` to take the planned version list instead of a `RuntimeLanePlan`, and move it with the prune unit from `src/Update/Apply/Materialize.hs` into `src/Update/Apply/Prune.hs` (`runPruneUnit`). DepsAndAssets callers pass `glpUniquePVs plan`. Verify the existing DepsAndAssets prune tests pass (`just coverage 'prune'`).
- [x] 2.2 Add a channel driver to `src/Update/Apply/GitMv.hs`. Each channel line becomes one unit that:
  - writes `<pn>-TO.ebuild` with the newest local body;
  - retires `FROM` when `FROM` is outside the planned set and no later unit starts from it;
  - runs the dirty check on the `release-channels` involved paths, the md5-cache gate, and the atom-closure guard for the retired version;
  - runs `finishGitMvManifest`, the gate for `TO`, and the signed commit `category/package: TO`, with a labelled `SuccessLine`.

  Verify `just coverage 'Claude channels'`, with tests modelled on `testKiroCliGitMv`, covering:
  - a `latest` bump deletes `2.1.354` and adds `2.1.355` in one commit;
  - old `latest` becoming `stable` is kept;
  - both channels leaving one version (add-keep, then retire);
  - a `-r1` body reaching both new versions;
  - a dirty template hard-failing without writing;
  - the second unit's dirty check passing after the first unit commits.
- [x] 2.3 After every channel unit of a package succeeds, send leftover versions to the shared prune unit (`GatePrune`, `pruneCommitMessage`). Skip it when any channel unit failed or was held. Verify `just coverage 'Claude channels prune'`:
  - catch-up deletes `2.1.352` in a `dev-util/claude-code-bin: prune obsolete ebuilds` commit after gating `2.1.356`;
  - a failed `latest` gate runs no prune.
- [x] 2.4 Make `update` plan channel packages from a valid `ChannelsPayload` without refetching, and treat a package as needing work when it has any channel line or removal line. Verify a test where the fake fetcher fails if called within the TTL, and a test that selects the package by bare name `claude-code-bin`.
- [x] 2.5 Update README's `update` and gated-publishing sections: a channel package gets one gated, signed unit per channel line, plus a gated prune unit for leftovers. Verify against the `release-channels` unit and prune scenarios.

## 3. Unsupported packages are not fetched

- [x] 3.1 Make `checkOne` return a new `UpdateStatus` constructor, `SkippedUnsupported`, for `Unsupported` techniques before any fetch. The progress row finishes as "unsupported", with no stdout line and no warning. Verify `just coverage 'Unsupported not fetched'`: a craft-fonts fixture whose fake fetcher fails the test if called yields empty stdout, no warning, and exit status `0`.
- [x] 3.2 Update README's `outdated` warning list to say that `Unsupported` packages are skipped silently, and that `update` soft-skips them with their reason. Verify the craft-fonts example no longer implies a fetch warning.

## 4. Policies and smoke definitions

- [x] 4.1 Register two policies in `src/Update/Hardcoded.hs`:
  - `dev-util/claude-code-bin`: `GitMvAndManifest`, channels `latest` and `stable` with the two CDN `Http` sources and no fallbacks, `policySource` set to the `latest` source, and an empty allowlist.
  - `sec-keys/openpgp-keys-anthropic-claude-code`: `Unsupported` with the unversioned-key reason and the `Http` key URL.

  Verify `just coverage 'Hardcoded Claude Code'` and `just coverage 'Hardcoded Anthropic key'`, including that the bare names resolve to the same keys with no PV argument.
- [x] 4.2 Add the `dev-util/claude-code-bin` definition to `src/Smoke/Definitions.hs`:
  - `package.use`: `verify-sig` plus the five x86-64-v2 flags;
  - checks: `version`, `doctor`, `update-guard`, `loads` (branching on `ccEprefix`), `search`, and a networked `key-current` that uses `wget`, `portageq best_version`, `portageq get_repo_path` and SHA-512.

  Change the test "only cargo-outdated declares network" so it allows exactly cargo-outdated's check and `key-current`. Verify `just coverage 'claude-code-bin'`, with expectation tests on fake outcomes:
  - the doctor phrases are required;
  - a `Search:` line naming `bundled` fails;
  - `loads` fails on a host loader in a prefix and on a native `/usr/libexec/claude-code-bin`;
  - a `key-current` mismatch names `sec-keys/openpgp-keys-anthropic-claude-code`.

  Also verify that "shell snippets resolve absolute paths through EPREFIX" passes.
- [x] 4.3 Add the `sec-keys/openpgp-keys-anthropic-claude-code` definition: extra atom `app-crypt/gnupg` and an offline `fingerprint` check. Verify a test where a second primary key or a different fingerprint fails, and that "definitions cover exactly the hardcoded policies" passes.
- [x] 4.4 Change the `dev-util/claude-agent-acp` definition:
  - replace the `dev-util/claude-code` AVX lines with the x86-64-v2 `package.use` for `dev-util/claude-code-bin`;
  - add extra atom `dev-debug/strace`;
  - add `acp-session`, a FIFO handshake in the shape of `kiroV3AcpWorkload` under `strace -f -e trace=execve`;
  - add `acp-fallback`, the same workload inside `unshare --user --map-root-user --mount`, with a tmpfs on `${EPREFIX}/opt`, `${EPREFIX}/usr/bin/claude` bound at `${EPREFIX}/opt/bin/claude`, and an empty non-executable file bound over `${EPREFIX}/usr/bin/claude`.

  Verify `just coverage 'claude-agent-acp'`:
  - results without the expected `execve` path fail;
  - `acp-fallback` fails when the trace executes `${EPREFIX}/usr/bin/claude`.

## 5. Manager gate

- [x] 5.1 Run `openspec validate add-dev-util-claude-code-bin --type change` and verify it reports the change valid. Run it with `--strict` and verify the only findings are the length warnings on MODIFIED blocks that were already over 500 characters (`check-cache`, `outdated-command`, `overlay-test-use`, `dev-util-claude-agent-acp-seed`, and two in `update-apply`).
- [x] 5.2 Run `just check` and verify it exits `0`.

## 6. Overlay: key package seed

All overlay work is in `/home/mndz/repos/com.github/0x6d6e647a/mndz-overlay`. Stage nothing before `gencache`, which commits md5-cache itself. Fold its commit into the package commit while it is unpushed.

- [x] 6.1 Add `sec-keys/openpgp-keys-anthropic-claude-code/openpgp-keys-anthropic-claude-code-20260401.ebuild` and `metadata.xml` per `sec-keys-openpgp-keys-anthropic-claude-code-seed`:
  - `inherit sec-keys`;
  - `SEC_KEYS_VALIDPGPKEYS=( '31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE:anthropic-claude-code:manual' )`;
  - `SRC_URI="https://downloads.claude.ai/keys/claude-code.asc -> anthropic-claude-code-${PV}.asc"`;
  - `KEYWORDS="~amd64 ~arm64"`.

  Generate the Manifest from the package directory with `DISTDIR="${HOME}/.cache/mndz/overlay-manager/distfiles"`, a `PORTAGE_REPOSITORIES` that puts `mndz` at the worktree, and `ebuild openpgp-keys-anthropic-claude-code-20260401.ebuild manifest`. Verify the Manifest has one `DIST` line and that `gpg --show-keys` on the distfile prints the pinned fingerprint.
- [x] 6.2 Ask the operator to run `just run gencache sec-keys/openpgp-keys-anthropic-claude-code` on their TTY. Then make one signed local commit, `sec-keys/openpgp-keys-anthropic-claude-code: 20260401`, holding the ebuild, `metadata.xml`, Manifest and md5-cache, with the gencache commit folded in. Do not push. If pinentry cannot complete, leave the commit for the operator. Verify that `git log -1 --format='%G? %s'` prints `G` and that subject.

## 7. Overlay: claude-code-bin seeds

- [x] 7.1 Re-read `https://downloads.claude.ai/claude-code-releases/latest` and `/stable`. If either moved past `2.1.355` or `2.1.352`, choose for that channel the newest earlier version with a published `manifest.zst.json`, and update the seed PVs in this change's specs, design and tasks before writing ebuilds. Verify that both chosen versions return HTTP 200 for `manifest.zst.json`, its `.sig`, and the four `claude.zst` platforms.
- [x] 7.2 Add `dev-util/claude-code-bin/claude-code-bin-2.1.354.ebuild` and an identical `claude-code-bin-2.1.351.ebuild` (or the 7.1 versions), plus `metadata.xml`, per `dev-util-claude-code-bin-seed` and the design:
  - inherits: `mndz-prefix-loader`, `unpacker` and `verify-sig`;
  - the four renamed `.zst` URIs, plus the `verify-sig?` manifest and signature URIs;
  - `src_unpack` with signature, version and SHA-256 checks;
  - the drop-in, or the prefix wrapper with the binary in `libexec`;
  - the USE dependencies, the x86-64-v2 `REQUIRED_USE`, the blocker, `RESTRICT`, `QA_PREBUILT`, and the `pkg_postinst` elog.

  Generate the Manifest as in 6.1. Verify it has twelve `DIST` lines (four `.zst` files and two verification files for each version) and that `bash -n` accepts both ebuilds.
- [x] 7.3 Ask the operator to run `just run gencache dev-util/claude-code-bin` on their TTY. Then make one signed local commit, `dev-util/claude-code-bin: 2.1.354, 2.1.351` (or the 7.1 versions), holding both ebuilds, `metadata.xml`, Manifest and md5-cache. Do not push. Verify the signature and that the package directory is clean.

## 8. Overlay: claude-agent-acp revision

- [x] 8.1 Rename the newest `dev-util/claude-agent-acp` ebuild with plain `mv` to its next revision.
  - Change `RDEPEND` to `!bundled-claude? ( !external-claude? ( || ( dev-util/claude-code-bin dev-util/claude-code ) ) )`.
  - Change `files/claude-agent-acp` to export `CLAUDE_CODE_EXECUTABLE` as `/usr/bin/claude` when `[ -x /usr/bin/claude ]`, otherwise `/opt/bin/claude`, only when the variable is unset, so `hprefixify` prefixes both paths.

  Verify `sh -n files/claude-agent-acp` passes and that the Manifest's `DIST` lines are unchanged.
- [x] 8.2 Ask the operator to run `just run gencache dev-util/claude-agent-acp` on their TTY. Then make one signed local commit, `dev-util/claude-agent-acp: <PV>-r<N>`, with the rename, the wrapper and the cache. Do not push. Verify the signature.

## 9. Procedure steps 3–8 and host switch

- [x] 9.1 Steps 3–4: run `just run smoke sec-keys/openpgp-keys-anthropic-claude-code dev-util/claude-code-bin dev-util/claude-agent-acp`. Verify:
  - every ebuild reports `pass` for `[native]` and `[prefix]`, including both claude-code-bin seeds;
  - claude-code-bin's build log shows the signature and checksum verification;
  - `acp-session` and `acp-fallback` both pass.
- [x] 9.2 Step 5: run `just run outdated dev-util/claude-code-bin` and `just run outdated claude-code-bin`. Verify:
  - both print `dev-util/claude-code-bin 2.1.354 -> <latest> (latest)` and `dev-util/claude-code-bin 2.1.351 -> <stable> (stable)`, and exit `0`;
  - `just run outdated claude-code-bin-2.1.354` exits `1` before package work;
  - `just run outdated sec-keys/openpgp-keys-anthropic-claude-code media-fonts/craft-fonts` prints nothing and logs no warning.
- [x] 9.3 Step 6: ask the operator to run `just run update dev-util/claude-code-bin` on their TTY. Do not start it unattended. Verify:
  - there are two signed commits, `dev-util/claude-code-bin: <latest>` and `dev-util/claude-code-bin: <stable>`, each gated native then prefix;
  - the seed ebuilds are retired, and Manifest and md5-cache match;
  - the push includes the seed commits from groups 6–8;
  - no assets release is published.
- [x] 9.4 Steps 7–8: run `just run smoke dev-util/claude-code-bin dev-util/claude-agent-acp` on the published tree. Verify both new claude-code-bin ebuilds and claude-agent-acp pass in both types. Steps 9–10 do not apply: the package is prebuilt and exempt from `IUSE=test`.
- [x] 9.5 After 9.3 has pushed, ask the operator to run `sudo emerge -av dev-util/claude-code-bin dev-util/claude-agent-acp`. Verify:
  - Portage removes `::gentoo`'s `dev-util/claude-code` through the blocker;
  - `claude --version` reports the `latest` version;
  - `claude doctor` shows `Auto-updates: disabled (set by env: DISABLE_UPDATES)`;
  - a `claude-agent-acp` session runs `/usr/bin/claude`.

## Workflow follow-up

- After group 9 is green, sync the deltas into the living specs and archive this change (`/mndz-openspec-finish`). At sync, rewrite the `dev-util-claude-agent-acp-seed` Purpose, which still says the default harness is `::gentoo`'s `dev-util/claude-code`. The claude-code-bin seed requirement keeps naming the seed PVs that `update` retired, as kiro-cli-bin's does.
- Possible follow-up changes, not planned: provider variants in the smoke engine (testing `::gentoo`'s `dev-util/claude-code` as a real second provider), and smoke runs with `system-certs` enabled.
