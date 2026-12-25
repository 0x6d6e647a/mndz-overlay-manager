# Spec Delta

## MODIFIED Requirements

### Requirement: Publication failure records release outcomes

A `publish` hold SHALL record the planned tags and asset basenames, identify the failed stage and tag, and distinguish completed, failed, and unattempted release cycles. It SHALL report observed cleanup and mark uncertain remote results as uncertain. Cleanup of a release SHALL record separately whether the release was deleted and whether its git tag was deleted, kept, or left in an unconfirmed state. Recording the outcome SHALL use observations from the current attempt.

#### Scenario: Crates release survives a failed secondary upload

- **WHEN** the crates release completes and the rusty_v8 upload fails with unconfirmed cleanup
- **THEN** the hold records the crates release as completed and the rusty_v8 release as failed at upload with an uncertain remote outcome

#### Scenario: Assets commit succeeds before assets push fails

- **WHEN** a signed assets commit succeeds and the assets push for that release fails
- **THEN** the hold identifies the completed commit stage and failed push stage for that tag
- **AND** release upload for that tag was unattempted

#### Scenario: Capture of publication failure fails

- **WHEN** the held entry cannot be written completely after an assets publication failure
- **THEN** the overlay changes remain in place, no overlay commit is made, and the error names the changed paths and capture failure

#### Scenario: Tag deletion is not confirmed

- **WHEN** cleanup deletes the release and the request that deletes its tag fails
- **THEN** the hold records the release as deleted and the tag as unconfirmed, and marks the remote outcome as uncertain

#### Scenario: A wrong leftover tag stops publication

- **WHEN** publishing stops because a leftover tag names another commit
- **THEN** the hold records release creation as the failed stage, and the remote outcome as not uncertain
