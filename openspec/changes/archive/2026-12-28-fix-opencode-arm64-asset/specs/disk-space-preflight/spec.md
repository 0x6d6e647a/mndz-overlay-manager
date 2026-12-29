# Spec Delta

## ADDED Requirements

### Requirement: Opencode's estimate covers its unpacked packages

The full-path temp estimate of `dev-util/opencode` SHALL use an expansion factor and a floor of its own, which cover its clone, its unpacked packages for both architectures, the program that the arm64 build check writes, and the finished archive. Other npm and Bun packages SHALL keep their factor and floor.

#### Scenario: Baseline from the Manifest

- **WHEN** opencode needs a full-path build and its Manifest records a deps archive of 376,274,560 bytes
- **THEN** the temp estimate is at least 3,200,000,000 bytes

#### Scenario: No baseline

- **WHEN** opencode needs a full-path build and no earlier archive size is known
- **THEN** the temp estimate is at least 3,200,000,000 bytes

#### Scenario: Another Bun package

- **WHEN** `dev-util/ralph-tui` needs a full-path build
- **THEN** its temp estimate uses the factor for npm and Bun packages
