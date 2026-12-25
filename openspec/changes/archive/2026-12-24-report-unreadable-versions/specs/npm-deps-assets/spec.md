# Spec Delta

## MODIFIED Requirements

### Requirement: engines.node requirement probe

For each candidate PV used in npm runtime-lane planning or BDEPEND alignment, the program SHALL obtain the package’s `engines.node` requirement from npm registry metadata and/or the packed package’s `package.json`. When that field is present, the program SHALL parse a **minimum** Node version from:

1. a bare version `X.Y.Z`, optional leading `v`, or a `>=X.Y.Z` range
2. a caret range `^X.Y.Z` (minimum `X.Y.Z`; caret upper bound is not encoded in the Portage atom)
3. a disjunction of such clauses joined by `||` (the **lowest** lower-bound among clauses)

When registry metadata and the packed `package.json` both omit `engines` or omit `engines.node`, the program SHALL use the minimum version from the donor ebuild’s existing `>=net-libs/nodejs-<version>[npm]` atom as that PV’s node requirement. The donor SHALL be the highest local non-live ebuild the apply rewrite copies. A candidate with this donor-derived requirement SHALL remain eligible for lane selection when the requirement is less than or equal to the lane ceiling. The program SHALL hard-fail planning for that candidate when the donor ebuild has no `net-libs/nodejs` atom.

Unparseable forms (`*`, `<`, hyphen ranges, empty, or other combinators the parser does not support) SHALL make that candidate unreadable as specified by `runtime-lanes`: it is skipped with a warning when it is not in the overlay, and it hard-fails planning when it is. Both messages SHALL show the value that could not be parsed. When an ebuild is being written for a version, an unparseable value SHALL hard-fail that version. A present but unparseable `engines.node` SHALL NOT fall back to the donor atom.

#### Scenario: openspec style engines

- **WHEN** registry metadata has `"engines": { "node": ">=20.19.0" }`
- **THEN** the required node version used for ceilings and BDEPEND is `20.19.0`

#### Scenario: caret range is a minimum

- **WHEN** a candidate’s `engines.node` is `^22.22.2`
- **THEN** the required node version used for ceilings and BDEPEND is `22.22.2`

#### Scenario: node-gyp style disjunction

- **WHEN** a candidate’s `engines.node` is `^22.22.2 || ^24.15.0 || >=26.0.0`
- **THEN** the required node version used for ceilings and BDEPEND is `22.22.2`

#### Scenario: Complex engines hard-fails plan

- **WHEN** planning reads a version that is in the overlay, and its `engines.node` is a complex range the parser does not support (`*`, `<`, hyphen ranges)
- **THEN** package planning hard-fails rather than silently skipping or inventing a requirement

#### Scenario: star still hard-fails plan

- **WHEN** planning reads a version that is in the overlay, and its `engines.node` is `*`
- **THEN** package planning hard-fails rather than silently skipping or inventing a requirement

#### Scenario: Newer version with a complex range

- **WHEN** the newest version is not in the overlay and its `engines.node` is `*`
- **THEN** planning goes on to older versions
- **AND** a warning names that version and shows `*`

#### Scenario: absent engines uses the donor atom

- **WHEN** registry metadata for a candidate omits `engines.node` and the donor ebuild contains `>=net-libs/nodejs-22[npm]`
- **THEN** the required node version used for ceilings and BDEPEND is `22`
- **AND** the candidate remains eligible on nodejs lanes whose ceiling is at least `22`

#### Scenario: absent engines without a donor atom hard-fails

- **WHEN** registry metadata for a candidate omits `engines.node` and the donor ebuild has no `net-libs/nodejs` atom
- **THEN** package planning hard-fails for that candidate
- **AND** the error identifies the missing donor atom

#### Scenario: present engines replaces the donor atom

- **WHEN** registry metadata has `"engines": { "node": ">=20.19.0" }` and the donor ebuild contains `>=net-libs/nodejs-22[npm]`
- **THEN** the required node version used for ceilings and BDEPEND is `20.19.0`
