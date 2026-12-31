# Spec Delta

## ADDED Requirements

### Requirement: Image tool ebuilds matter only when an image is needed

`update` SHALL read the overlay ebuilds of the tools that the materialize image installs (`dev-lang/bun-bin`, `dev-lisp/qlot`, `dev-build/node-gyp`) for that image only when a unit of the run needs it. When a unit needs it and one of these ebuilds cannot be read, the command SHALL end with exit status `1` before any overlay change, with an error that names the path.

#### Scenario: No unit needs the image

- **WHEN** a `dev-build/node-gyp` ebuild has no read permission, and the only package that needs work is `dev-lang/deno-bin`, which needs no image
- **THEN** `dev-lang/deno-bin` is committed and pushed
- **AND** `dev-build/node-gyp` fails if it is selected

#### Scenario: A unit needs the image

- **WHEN** a `dev-build/node-gyp` ebuild has no read permission and `dev-util/opencode` needs the image
- **THEN** the command exits with status `1`, names the ebuild, and changes nothing in the overlay
