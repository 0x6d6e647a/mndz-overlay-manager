# Proposal

## Why

Pdfcraft 0.22.0, deckcraft 0.19.1, and effectcraft 0.25.1 lock some crates at multiple git commits. The generated Gentoo `GIT_CRATES` map has one checkout per crate name, so these updates incur materialize and smoke work before Cargo reports the conflict.

## What Changes

- Preflight the selected source lock for `CargoGitTag` work in `update` before admitting it to container-backed work.
- Validate the literal `GIT_CRATES` entries after generation and package-specific filtering, and validate the ebuild body carried forward on asset reuse before writing it.
- Exempt the two verified Windows-only pdfcraft `winprint` pairs. Report every conflicting name and its revisions, with any exempt pair annotated.
- Report each selected rejection as a package hard failure. Operators can omit those packages with the existing `--exclude` flag.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `cargo-crates-assets` adds early lock validation and literal checkout conflict validation to `CargoGitTag` updates.

## Impact

The update spine, Cargo lock reader and builder, ebuild editing and reuse path, regression tests, and README operator guidance are affected. The three package targets use normal PV selection. Rejection is a per-package failure with no published assets or held entry.

## Non-goals

Generic multi-revision packaging (T3), Windows-only stripping for craft apps, upstream reporting (T1), persistent suppression, and overlay edits.
