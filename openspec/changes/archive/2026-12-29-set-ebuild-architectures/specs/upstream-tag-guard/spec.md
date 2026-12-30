# Spec Delta

## ADDED Requirements

### Requirement: The archive of a new revision is downloaded and compared

An archive that is not cached SHALL be downloaded for the commit check, also when the Manifest already records it. Except in `rebuild`, it SHALL be the recorded file: when its size or hash differs, the version SHALL fail before its smoke gate, and the message SHALL name the command `rebuild <category/package>`.

#### Scenario: New revision without a cached archive

- **WHEN** `update` publishes `foo-1.2.0-r1`, the Manifest records `foo-1.2.0.tar.gz`, and the manager distfiles are empty
- **THEN** the archive is downloaded and checked, and its Manifest record stays the same

#### Scenario: Other bytes from the same commit

- **WHEN** the archive downloaded for `foo-1.2.0-r1` was made from the planned commit but has another hash than the Manifest records
- **THEN** that version fails before its smoke gate, and the message names `rebuild`
