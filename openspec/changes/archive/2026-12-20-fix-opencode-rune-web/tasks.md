# Tasks

## 1. Prepare and verify the overlay donor

- [x] 1.1 Confirm the highest non-live opencode ebuild in the configured overlay is still `2.5.1` and the package and cache paths are clean. Rename it to `opencode-2.5.1-r1.ebuild`. Apply the PV guard from [Q1](design.md#q1-select-the-ui-policy-by-upstream-version-in-the-overlay) to both metadata and compile. Review the diff for the rename, the two guards and an unchanged Manifest.
- [x] 1.2 Check effective Portage metadata for the donor and a temporary copy at the 2.6.0 boundary. Verify `+webui` only on the donor, no query of an undeclared flag on 2.6.0, and no temporary files left in the overlay. Confirm the headless invocation retains `--bun`, `--single`, `--skip-install` and `--skip-ripgrep` alongside `--skip-web-ui`.
- [x] 1.3 Run `just run smoke --type all opencode` against the revision. Verify the default UI build and passing `version` and `search` on native and prefix for every applicable lane. Also exercise 2.5.1 with `USE=-webui` in an isolated sandboxed build and confirm the compile passes `--skip-web-ui`.

## 2. Publish the donor

- [x] 2.1 Create the signed overlay revision commit `dev-util/opencode: 2.5.1-r1` with only the intended ebuild change. Verify its paths and signature and ensure the index is clear before running `gencache`.
- [x] 2.2 Run `just run gencache dev-util/opencode`. Verify the signed cache commit replaces the unrevised entry, keeps `+webui`, matches the revised ebuild's MD5 and touches no unrelated paths. Confirm the 2.5.1 distfiles and Manifest remain unchanged.
- [x] 2.3 Push the overlay revision and cache. Verify the worktree is clean and the branch matches its configured upstream before running `update`.

## 3. Verify inheritance and publication

- [x] 3.1 Run `just run outdated --refresh opencode` and record the latest eligible PV and planned removals. Check that its CLI still supports the headless flags and the exact Bun pin is available. Use a fresh update rather than the held 2.6.3 patch.
- [x] 3.2 Run `just run update opencode`. Verify the selected PV passes `version` and `search` on native and prefix for every applicable lane, the deps release passes download verification, and the signed overlay and any gated prune commits reach the remote. Record the run ID, version and commit IDs. Leave the repair open if the unit is held.
- [x] 3.3 Inspect the published ebuild and cache. Confirm effective `IUSE` omits `webui`, the compile uses the probed `bun-<exact> --bun` with `--single --skip-install --skip-ripgrep --skip-web-ui`, and `sys-apps/ripgrep` remains in `RDEPEND`. Verify there is no new companion distfile or sandbox exemption.
- [x] 3.4 Run `openspec validate fix-opencode-rune-web --type change --strict` and `just check` in the manager. Require both to pass and verify the manager diff contains only the change artifacts and verification record.

## Workflow follow-up

- At archive, sync the delta into `openspec/specs/bun-deps-assets/spec.md`. Review all web UI references for consistency with the version boundary and check that existing Bun pin, offline install and system ripgrep requirements remain intact.
- Record the repair outcome and run IDs in section 8 of the native-gate handoff. Leave Q2–Q4 open there. The later restoration and its smoke coverage have their own lifecycle.

## Verification

- On 2026-12-20, Portage `egencache` in a temporary repository declared `+webui` on 2.5.1-r1 and omitted it on 2.6.0 and 2.6.6. A shell trace with a recording Bun stub confirmed both later versions skipped the USE query and supplied `--skip-web-ui` even with `webui` requested.
- Donor smoke `20261220T152144-0800-2795072.8753` passed both eligible runs (native and RAP prefix, bun-bin ~amd64). Both installed Bun 1.4.4, built the UI with Vite, reported `opencode v2.5.1` and found `needle-file.txt` in the offline search.
- A separate native Portage compile with `-webui`, `network-sandbox` and Docker networking disabled traced `bun-1.4.4 --bun ./script/build.ts --single --skip-install --skip-ripgrep --skip-web-ui`. The resulting executable reported `opencode v2.5.1`.
- Verified signatures on overlay donor `b22d26e` and cache `85fc9f3` (gencache run `20261220T153148-0800-2804046.ee00`). The cache replaced the old entry and matched the revised ebuild MD5. The Manifest was unchanged and both 2.5.1 distfiles matched its SHA-512 records. The push left a clean branch at the upstream commit.
- Refresh `20261220T153320-0800-2805761.3ce8` selected 2.6.7 for ~amd64 and ~arm64 with removal of 2.5.1-r1. The [2.6.7 CLI](https://github.com/anomalyco/opencode/blob/v2.6.7/packages/cli/script/build.ts) supports all four build switches. The upstream and manager Bun pin is 1.4.4, available for both architectures under the 1.5.0 ceiling.
- Update `20261220T153414-0800-2807087.5205` completed with exit 0. Native and RAP prefix (~amd64, Bun 1.4.4) passed `version` and offline `search` on 2.6.7, then passed again for the prune. The manager verified a 577,193,088-byte download (HTTP 200) of the [published deps](https://github.com/0x6d6e647a/mndz-overlay-assets/releases/tag/opencode-2.6.7). Verified signatures on assets `b436335`, overlay `42bd8a3` and prune `fed0f5d`. Both clean worktrees matched their remote branch tips. The host did not exercise arm64.
- The published 2.6.7 ebuild matched the donor byte for byte. Its cache matched the ebuild MD5, omitted `webui` and retained `sys-apps/ripgrep`. Tracing the published compile function confirmed the exact headless invocation above without consulting USE. Only source and deps appear in the Manifest, with no added sandbox exemption.
- Strict change validation and `just check` passed. HK reused the unchanged release build, coverage, Stan and Weeder results. The manager worktree changes were limited to this OpenSpec change. Section 8 of the native-gate handoff records the resolution with Q2–Q4 still open.
