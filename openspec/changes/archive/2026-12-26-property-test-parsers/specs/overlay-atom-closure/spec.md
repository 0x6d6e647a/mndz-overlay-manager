# Spec Delta

## ADDED Requirements

### Requirement: Variables of the same ebuild are expanded

When a `DEPEND`-family value refers to a variable that the same ebuild assigns above it, the program SHALL replace the reference with the value that the variable has at that point. This applies to `${NAME}` and to `$NAME`. A reference to a variable that the ebuild does not assign SHALL be ignored, because an eclass supplies it. When the assignment of a variable that is referred to cannot be read, the program SHALL fail as for any dependency text that it cannot parse.

#### Scenario: Shared dependency variable

- **WHEN** an ebuild has `COMMON_DEPEND="dev-util/usage"` and `RDEPEND="${COMMON_DEPEND}"`, and `dev-util/usage` is an overlay package
- **THEN** `dev-util/usage` is an overlay-internal atom of that ebuild
- **AND** its last ebuild is not pruned while that ebuild remains

#### Scenario: Variable from an eclass

- **WHEN** an ebuild has `RDEPEND="${PYTHON_DEPS} dev-util/usage"` and does not assign `PYTHON_DEPS`
- **THEN** `dev-util/usage` is an overlay-internal atom of that ebuild and the reference is ignored
