# Spec Delta

## ADDED Requirements

### Requirement: README documents ebuild architectures

`README.md` SHALL state that an ebuild names only architectures on which its default dependencies exist, that the manager refuses a USE flag on an architecture where it cannot work, and that a change to either is published as a new revision. It SHALL show the line that `outdated` and `update` print for it and explain its parts. It SHALL also show the warning for a version that waits for an architecture, and say that it is not an error.

#### Scenario: Operator sees a dropped architecture

- **WHEN** `outdated` prints `app-office/gridcraft 0.20.0 -> 0.20.0-r1 (drops s390, sparc: no media-libs/vulkan-loader)` and the operator reads the `outdated` section of `README.md`
- **THEN** the text explains why the architectures go, and what brings them back
