# Tasks

## 1. Replace the donor's exact-text edits in mndz-overlay

- [x] 1.1 Revise `dev-util/autolith/autolith-0.76.0.ebuild` to `0.76.0-r1` and replace the inline substitutions with a non-evaluating Python helper in `files/`. Verify that check-only mode leaves fresh 0.71.1, 0.76.0 and 0.77.3 trees byte-identical and that normal mode makes the edits specified in Q1 exactly once.
- [x] 1.2 Exercise whitespace, docstring, comment and quoted-form variations. Confirm unchanged behavior for harmless differences. For missing, duplicate, misplaced, malformed or already patched targets, confirm a nonzero exit naming the operation and file, no partial edits, and a clear relocation failure in the ebuild summary.
- [x] 1.3 Inspect the patched forms on both builder layouts. Verify relocation precedes client and daemon dispatch, both active savers retain the preparation callback, recovery probes skip relocation and only the recovery child wraps the runtime load.

## 2. Package and validate the runtime inputs

- [x] 2.1 Include the client tree and private daemon files when required before fabricating Git provenance. Compare the tracked and staged file lists against both builders and the runtime ASDF components. Verify the old layout still works without the new files.
- [x] 2.2 Update shared `files/validate-install.lisp` for both recovery v2 layouts and client systems. Check that complete layouts pass and that missing trace data on older versions, either missing daemon input on 0.77.3, mixed layouts, missing client sources, wrong HEAD and a failed active probe each produce a specific failure.
- [x] 2.3 Compare the shipped dependency inventory with the ebuild's license mapping, including `clockfree` and `autolith-protocol`. Verify each required token exists. Regenerate package metadata and confirm the donor revision changes the cache entry while existing Manifest DIST digests remain unchanged.

## 3. Verify the donor and held release

- [x] 3.1 Run `just run smoke --type all autolith` against 0.71.1-r3 and 0.76.0-r1. Record the run ID, lane ceilings and passing native and prefix checks, including the distinct recovery expectations.
- [x] 3.2 Prepare a disposable 0.77.3 candidate from the revised donor. Verify the source fetched from `SRC_URI` and the held deps archive against both DIST entries in `20261217T113850-0800-3794094.6109/dev-util/autolith-0.77.3/overlay.patch`. Confirm the candidate uses the new helper and the original public URLs.
- [x] 3.3 Reproduce the tilde run in each smoke image with the two local distfiles supplied through `PORTAGE_RO_DISTDIRS` for the package step. Record successful `src_install` validation and unprivileged `installed-check inputs` on both. Require all installed checks, including both core probes, registry search, forced exit 86 with pristine advice, and explicit recovery at the packaged commit.
- [x] 3.4 Verify active probe roots under native and prefix shares. Exercise client and daemon startup off the build tree, check that recovery and source startup use writable user cache paths and confirm no runtime lookup uses Portage work or temp paths. Remove the temporary candidate and verify only the intended donor changes remain.

## 4. Publish and record the result

- [x] 4.1 Sign the overlay commit `dev-util/autolith: 0.76.0-r1`. Verify the signature and path list, push it and confirm the branch matches its upstream.
- [x] 4.2 Run `just run outdated --refresh autolith`. Record the selected versions and proposed pruning. Check the selected source with the helper and verify the dependency license mapping before publication.
- [x] 4.3 Run `just run update autolith`. Verify the generated ebuild carries the helper, both gate types pass, the assets release and checksums exist, signed overlay commits reach the remote and no Autolith unit is held.
- [x] 4.4 Run `just run smoke --type all autolith` against the published overlay. Record run IDs, versions, validation outcomes and commit IDs here, distinguishing the held-release rehearsal from publication.
- [x] 4.5 Run `openspec validate fix-autolith-relocatable-images --type change --strict` and `just check` in the manager. Verify both pass and the manager diff is confined to this change.

## Workflow follow-up

- Archive after verification. The change declares `skip_specs: true`, so there are no living spec deltas to sync.

## Verification record

### Donor and fixtures

- Fresh 0.71.1, 0.76.0 and 0.77.3 trees retained the same file names and SHA-256 hashes under `--check`. Applying the helper changed only the four planned files. A second application failed without writing. Inspection confirmed both active callbacks, relocation before dispatch, the recovery probe guard and the child-only runtime wrapper.
- Variants covered comments, nested block comments, quoted forms, character literals, escaped strings, declarations, case and whitespace. All 15 incompatible mutations per release failed in both modes without partial edits. A broken Serapeum load in a local `src_prepare` harness reported the operation, path and expected count, then “Autolith relocation patch needs updating”.
- Git index exports matched all 603, 620 and 647 tracked paths respectively. Builder inputs and ASDF components resolved in each export. SBCL fixture checks accepted both v2 layouts and rejected missing keys, missing files, both missing together, mixed layouts, absent TUI and ACP components, wrong HEAD and a failed probe.
- The 130 Qlot projects in 0.76.0 grew to 132 in 0.77.3. Both additions use COLL-Attribution. The inventory includes 429 vendored crates and the FSFAP token for asdf-flv. All license tokens resolved. Package-scoped egencache replaced the 0.76.0 entry with 0.76.0-r1. The four existing DIST records stayed unchanged.

### Held 0.77.3 rehearsal

- The disposable overlay used a byte-identical copy of the revised donor and retained the public source and assets URLs. The fresh SRC_URI archive (3,916,092 bytes) and the held dependencies (71,302,324 bytes) matched both BLAKE2B and SHA-512 from run `20261217T113850-0800-3794094.6109`. The held patch was left intact.
- In native and prefix smoke images with SBCL 2.6.11, the package step used an empty DISTDIR and the two verified files via `PORTAGE_RO_DISTDIRS=/held`. Both first builds passed all 11 installed checks. File tracing still found ASDF querying Portage's deleted XDG cache on active entry. Recomputing UIOP's `*user-cache*` before resetting output translations removed the stale lookup.
- Both offline rebuilds passed `src_install` and all 11 checks as unprivileged users (native UID 1000, prefix UID 1001) with networking detached. Both `inputs` checks and explicit recovery confirmed packaged HEAD `cfd7c42627c58a480b058cec975dad3a4afd35fb`. Forced failure returned 86 with pristine advice and no automatic checkout. Both probes, version, runtime data, Git parity, clone, bootstrap refusal, registry and search worker passed. Portage reported pre-stripped fff libraries and a prefix libz soname notice. Prefix ldd resolved libz.so.1 in the prefix.
- Active probes named `/usr/share/autolith/` and `/home/prefix/gentoo/usr/share/autolith/`. On both systems, unprivileged file traces of active, private daemon, source and recovery startup found writable per-user Quicklisp cache directories and no lookups in Portage work or temp paths. Each `autolith client -- cat` verified the supervised server and received its endpoint from outside the build tree. The two rehearsal containers, disposable overlay and its distfile copies were removed. The real overlay retained only the donor, helper, validator and md5-cache changes.

### Retained releases

- `just run smoke --type all autolith` run `20261219T124944-0800-2337621.ad69` passed all four runs with no failures or skips. Both native and prefix passed staged validation and all 11 installed checks per release.
- Plain amd64 used SBCL 2.6.9 for 0.71.1-r3. Forced status 86 recovered automatically at packaged HEAD `2665fac111e89e62e5db4ef34a50f30f95a67db8`.
- Tilde amd64 used SBCL 2.6.11 for 0.76.0-r1. Both donor builds started after the cache fix. Forced status 86 remained visible with pristine advice. Explicit recovery checked out packaged HEAD `1e7230802775db3ce0bbd8826fde6236944383fa`.

### Publication status

- The signed overlay donor commit [be697a1](https://github.com/0x6d6e647a/mndz-overlay/commit/be697a154164d3540ca2ad5e62aed48c769b6c2e) passed `git verify-commit` and changed only the donor revision, relocation helper, shared validator and package cache. After the push, master and origin/master matched at that commit.
- Manager strict change validation and `just check` passed. HK reused unchanged build, coverage, Stan and Weeder results. The manager working tree changes were confined to this OpenSpec change.
- `just run outdated --refresh autolith` run `20261219T141613-0800-2422741.a690` selected 0.77.6 on tilde amd64, ppc, ppc64, riscv, sparc, x64-macos and x86. It keeps 0.71.1-r3 on plain amd64 and proposes removing the 0.76.0 donor. The selected source has SBCL floor 2.6.10 and passed the relocation check. The four changed Git pins (clinedi, cl-termdown, autolith-protocol and new komissar) ship COLL-Attribution in LICENSE.lisp. Clinedi still lists ISC in its ASDF metadata. Both license tokens already exist.
- Approved [follow-up 6e0ca3a](https://github.com/0x6d6e647a/mndz-overlay/commit/6e0ca3a9d845de9c8cff8853159d526269661de8) updated inventory comments and the generated digest, and checks the new shared ASDF system when the TUI depends on it. All 659 tracked paths matched the staged 0.77.6 export. Four release fixtures passed and the validator rejected both a missing shared component and the absence of the entire shared tree. Signature verification and the push succeeded.
- Update attempt `20261219T142058-0800-2438138.23a8` stopped during GPG unlock before package work.
- Operator update `20261219T142304-0800-2440430.d942` exited 0. The 0.77.6 native and prefix gates passed, followed by all four prune gates for 0.71.1-r3 and 0.77.6. No Autolith unit was held. The generated 0.77.6 ebuild matched the corrected donor byte for byte and uses the verified relocation helper.
- Verified the signatures of [0.77.6](https://github.com/0x6d6e647a/mndz-overlay/commit/445fa9af30a1ea64b5ee53b5d442fcb7245cc7ec), [prune](https://github.com/0x6d6e647a/mndz-overlay/commit/41d738037b93c4cf258bfe766cc961945250e73b) and [assets](https://github.com/0x6d6e647a/mndz-overlay-assets/commit/97d9bf16270973e8b6809022915a2b0e732d15ad). Public remote heads matched overlay master `41d7380` and assets main `97d9bf1`. The [release archive](https://github.com/0x6d6e647a/mndz-overlay-assets/releases/tag/autolith-0.77.6) matched the cached bytes and all three published checksum files (BLAKE3, SHA-256 and SHA-512). Both distfiles passed the Manifest size, BLAKE2B and SHA-512 checks. The dependency archive contained 133 inventoried Qlot projects and 429 vendored crates.

### Published overlay smoke

- Standalone `just run smoke --type all autolith` run `20261219T152434-0800-2515501.fa36` exited 0 at overlay `41d7380`. All four builds passed staged validation and all 44 installed checks passed, including both core probes, Git parity, clone, registry and search worker.
- Native and prefix 0.71.1-r3 passed automatic and explicit recovery at packaged HEAD `2665fac111e89e62e5db4ef34a50f30f95a67db8`. Both 0.77.6 installations preserved forced exit 86 with pristine advice and passed explicit recovery at `1b6c90eb6fb31b0fded15be0e768760fb3a138d9`. The 0.77.6 active probes named `/usr/share/autolith/` and `/home/prefix/gentoo/usr/share/autolith/`, respectively.
