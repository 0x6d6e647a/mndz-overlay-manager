# Design

## Context

The held ebuild is byte-identical to the 0.76.0 donor. The SHA-512 of the 0.77.3 archive fetched from its `SRC_URI` matches the held Manifest. The active entry and saver, both active builder edits and the recovery builder edit miss. Both edits in `recovery/runtime.lisp` still match.

The August 25 relocation change addressed references to Portage's deleted work tree. The October 17 and October 27 repairs followed changes to the active saver and recovery loader. The December 14 fix also made the embedded active record name the installed share. Those constraints still apply. Upstream now clears the active image's temporary directory and uses the configured root for search, but the pinned `sbcl-generations` still checks the root before application startup.

## Goals / Non-Goals

**Goals**

- Tolerate formatting, docstring and unrelated dispatch changes. Reject an ambiguous edit before changing any source.
- Keep the build tree, staged tree and live share consistent across both active save paths and pristine recovery.
- Exercise old and new input sets through the same installed validator.

**Non-Goals**

- A general Common Lisp reader, a version table for every release, or a fork of vendored `sbcl-generations`.
- Changing system SBCL selection, adding a public daemon wrapper or adopting Nix provenance.

## Decisions

### Q1 C. Match forms in their enclosing context

Use a small, non-evaluating Python helper in `FILESDIR`. Locate source spans while respecting strings, escapes, comments, quoting and reader syntax present in the supported trees. Reject unsupported syntax that makes a target ambiguous. Preserve surrounding text. Require one intended site per operation, verify its enclosing form and order, and reject duplicate hooks. Plan all edits across the four files and verify the resulting structure in memory before writing.

| Source | Placement and invariant |
|---|---|
| `src/startup/active-image.lisp` | In `active-image--toplevel`, relocate immediately after setting `AUTOLITH_SOURCE_ROOT`, before both `main` and `daemon-main`. Stash the dump root in `active-image--prepare-saver` after any docstring and declarations. Preserve upstream cleanup and verify that both fork and fresh-process savers use the callback. |
| `recovery/runtime.lisp` | Relocate after resolving the root and before creating the recovery context. Leave `--probe` free of relocation side effects. Stash immediately before the save whose toplevel is `recovery-main`. |
| `script/build-active.lisp` | Load the existing Gentoo helper and install its compile hook after dependency setup and before loading the build sandbox. Install the record wrapper after the single runtime system load (`:autolith` or `:autolith/clients`) and before either save path. |
| `script/build-recovery.lisp` | In the child's `load-recovery-source`, install the compile hook before loading Serapeum. Wrap the runtime file load with the translated source namestring. Leave the parent's dependency setup intact. |

Keep the strict active runtime policy. The OS-version-independent policy still checks the root, and the launcher reserves its v3 records for Nix. Preserve the existing build and staging translations, the live `${EPREFIX}/usr/share/autolith` record, `BROOT` SBCL paths, ASDF output reset, Quicklisp home and writable XDG index. Keep the separate `--from-source` initialization.

Refreshing snippets would repeat the October repairs. Range-specific patches require release tracking even for harmless edits. Structural checks cost more initially and still require review when startup semantics change. The unfiled wiki draft at `bugs/autolith/relocatable-images.md` asks upstream for a supported install root and relocation hooks. Retire corresponding edits only after a released implementation passes the same tests.

### Q2 A. Keep diagnostics and validation in the overlay

Run the helper in `src_prepare` before the fabricated Git commit. Check-only mode runs the same analysis without writing. Include the failing operation, source path, expected context and observed count or mismatch in the diagnostic. Surface “Autolith relocation patch needs updating” in the Portage failure summary. A manager preflight would have to cover both fresh materialization and asset reuse. Smoke-only classification would report the same problem later.

Select the tracked payload before either core builds. When the builder loads `:autolith/clients`, include `client/` and check the TUI and ACP system components alongside the main system. When the TUI depends on `autolith/client`, also validate its shared components, introduced in 0.77.6. The runtime enumerator skips absent directories, so a manifest alone cannot establish completeness. Retain both daemon files in the private share when required by recovery. Keep the existing Git index export to stage exactly the committed files.

Both recovery layouts identify themselves as version 2. Check common inputs and provenance, then require the layout expected by the packaged recovery builder. Cross-check the declared inputs against the actual keys and files. Reject missing, mixed or partial layouts even if an expected key and its file are both absent.

| Verified sources | Required layout-specific inputs |
|---|---|
| 0.71.1 and 0.76.0 | `:trace-context-source-blob` for `script/trace-context.lisp` |
| 0.77.3 | `:daemon-launcher-blob` for `bin/autolithd` and `:daemon-entry-blob` for `bin/autolithd.lisp` |

Keep the active manifest version-independent and run the actual core probe against both staged and installed roots.

### Q3 A. Separate regression evidence from publication

Use the held 0.77.3 distfiles for a local reproduction in both smoke images. Standalone smoke uses an empty package DISTDIR and cannot fetch the unpublished deps asset. Follow the December 14 rehearsal with read-only local distfiles for the package step, covering prefix as well as native. Keep the public URLs and the normal gate unchanged.

Publish through `DepsAndAssets Sbcl` using the refreshed lane plan. During investigation 0.77.6 already shared the 2.6.10 floor of 0.77.3. The observed amd64 ceilings were 2.6.9 plain and 2.6.11 tilde. Test 0.77.3 on tilde in both environments and retain plain coverage through 0.71.1-r3. Record the actual versions selected at apply time.

## Risks / Trade-offs

- **A unique match moves into the wrong branch.** Check parent forms and ordering, exercise negative fixtures and verify real startup beyond the identity probe.
- **Shared validation breaks a retained version.** Run the older layouts and failure cases alongside the new pair. Preserve the pre-0.72 automatic recovery expectation.
- **A newer tag changes again.** Check the selected source and require its own update gate. A successful 0.77.3 rehearsal proves only that regression.

## Migration Plan

1. Prepare one signed overlay donor revision, `dev-util/autolith: 0.76.0-r1`, with its helper, validator and metadata. Keep the stable ebuild unchanged.
2. Verify retained versions and the temporary 0.77.3 candidate. Remove the temporary candidate before the real update.
3. Push the verified donor and refresh the plan. For 0.77.6, push a signed follow-up covering the changed license inventory and shared client system. Run the targeted update and confirm standalone smoke against published assets.
4. Before publication, revert the donor revision if necessary and preserve the held evidence. After publication, repair any affected published ebuild with a new revision.
