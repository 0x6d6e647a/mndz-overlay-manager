# Spec Delta

## ADDED Requirements

### Requirement: Contributor documentation of test temp isolation

`CONTRIBUTING.md` SHALL document in its Tests section that a test run uses its own temporary directory as the process temp root, that the directory is removed when the run ends, and that a test run therefore leaves no run roots in the contributor's real temp root.

#### Scenario: CONTRIBUTING states where a test run keeps its temp files

- **WHEN** a contributor reads the Tests section of `CONTRIBUTING.md`
- **THEN** the section states that the suite sets `TMPDIR` to a directory of its own for the run
- **AND** the section states that the directory is removed when the run ends

#### Scenario: CONTRIBUTING sets the expectation for a killed run

- **WHEN** a contributor reads the Tests section of `CONTRIBUTING.md` to understand leftover files after a test process was killed without cleanup
- **THEN** the section states that such a run can leave behind its own single directory and nothing else
