# Spec Delta

## MODIFIED Requirements

### Requirement: engines.bun requirement probe

For each candidate PV used in bun runtime-lane planning or BDEPEND alignment, the program SHALL obtain a Bun **minimum** and, when the package is compile-pin, an **exact pin**, from the package’s root `package.json` at the corresponding GitHub tag (or equivalent fetch).

Minimum (all Bun packages): (1) if `engines.bun` is present and parseable, use that requirement; (2) else if `packageManager` matches `bun@X.Y.Z` (optional leading `v`; optional build metadata after `X.Y.Z` ignored), use `X.Y.Z`; (3) else the candidate is unreadable as specified by `runtime-lanes`: it is skipped with a warning when it is not in the overlay, and it hard-fails planning when it is. A tag without `package.json` (HTTP 404) is unreadable too. When a version is being built or its ebuild written, a missing minimum SHALL hard-fail that version. For `engines.bun`, parse minimum forms: bare `X.Y.Z`, optional leading `v`, or `>=X.Y.Z`. Complex ranges (`^`, `||`, `<`, `*`) SHALL be unparseable. When both `engines.bun` and `packageManager` are present and `engines.bun` is parseable, `engines.bun` SHALL win as the **minimum**.

Exact pin (compile-pin packages only): if `packageManager` matches `bun@X.Y.Z` (same parsing as above), that `X.Y.Z` is the exact pin even when `engines.bun` supplied a different minimum; else if `engines.bun` is a **bare** `X.Y.Z` (no range operator), that value is the exact pin; else hard-fail that compile-pin candidate. Runtime-lane ceilings and the materialize-image Bun gate SHALL continue to use the **minimum**, not the exact pin.

#### Scenario: ralph-tui style engines

- **WHEN** `package.json` has `"engines": { "bun": ">=1.3.6" }`
- **THEN** the required bun **minimum** used for ceilings, image gate, and floor BDEPEND is `1.3.6`

#### Scenario: packageManager fallback for opencode

- **WHEN** `package.json` omits parseable `engines.bun` and has `"packageManager": "bun@1.3.14"`
- **THEN** the required bun minimum is `1.3.14`
- **AND** for compile-pin opencode the exact pin is `1.3.14`

#### Scenario: engines.bun wins over packageManager

- **WHEN** `package.json` has `"engines": { "bun": ">=1.2.0" }` and `"packageManager": "bun@1.3.14"`
- **THEN** the required bun **minimum** is `1.2.0`
- **AND** for a compile-pin package the exact pin is `1.3.14`

#### Scenario: Missing both hard-fails plan

- **WHEN** planning reads a version that is in the overlay, and its `package.json` omits parseable `engines.bun` and omits a parseable `packageManager` `bun@X.Y.Z`
- **THEN** package planning hard-fails

#### Scenario: Newer version without a Bun requirement

- **WHEN** the newest version is not in the overlay, and its `package.json` has neither a parseable `engines.bun` nor a parseable `packageManager` `bun@X.Y.Z`
- **THEN** planning goes on to older versions and a warning names that version
