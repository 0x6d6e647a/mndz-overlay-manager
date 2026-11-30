# Storytold git pin fixtures

Each lock is reduced to all of its git package rows, retaining the original lock version, package versions, and source selectors. All literal git name, repository and revision triples match their public tag lock after removing terminal `.git` from repository URLs.

- pdfcraft-0.22.0: generated ebuild from run 20261126T000925-0800-2015352.11e6. [Public tag lock](https://raw.githubusercontent.com/storytold/pdfcraft/v0.22.0/Cargo.lock), SHA-256 `89d1e94212cc1bde1f22129bbfc84ad87ba985504b1cd8fd61cd4a1fefc2bd8d`.
- pdfcraft-0.21.1: overlay commit c364bf5b3cc983e7c54979df800fcf20f65d42d2. [Public tag lock](https://raw.githubusercontent.com/storytold/pdfcraft/v0.21.1/Cargo.lock), SHA-256 `f34e2a320e59f5ebd1b51c3b7527f3226a271c8a4266d53748c9d3b99ff56eae`.
- deckcraft-0.19.1: complete new-file hunk from held patch for run 20261126T000925-0800-2015352.11e6. [Public tag lock](https://raw.githubusercontent.com/storytold/deckcraft/v0.19.1/Cargo.lock), SHA-256 `8a02ff83683b75a56161b3b1320efb501cb09b9109e4004a0bf822bf6ad2c930`.
- effectcraft-0.25.1: complete new-file hunk from held patch for run 20261124T231924-0800-1156816.1b78. [Public tag lock](https://raw.githubusercontent.com/storytold/effectcraft/v0.25.1/Cargo.lock), SHA-256 `e87c3244fdf3d750c17292c50c5843ae2a7a284ba439cfa3af1c89d0b04b3eac`.

Vendored-layout golden files:

- cadcraft-0.20.1: overlay commit 6d0d541c7efc0e9281ea1f9a9b8ce916f98ba4b3, unchanged.
- `<pn>-<pv>.vendored.ebuild`: the expected Cargo rewrite of the committed `<pn>-<pv>.ebuild` for a Storytold craft app. It differs only by the removed `GIT_CRATES` block, the removed `SRC_URI+=" ${CARGO_CRATE_URIS}"` line, and `mndz-cargo_git_sources` in place of `mndz-cargo_rewrite_patch_git_pins`. The files were derived by that text edit, not by the manager.
- pdfcraft-0.22.0.full.lock: the complete public tag lock, unreduced (SHA-256 `89d1e94212cc1bde1f22129bbfc84ad87ba985504b1cd8fd61cd4a1fefc2bd8d`, as above), from the wiki evidence `bugs/storytold/evidence/pdfcraft-0.22.0.Cargo.lock`. It records 18 git sources and three `[[patch.unused]]` egui packages.
