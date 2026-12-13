# Spec Delta

## MODIFIED Requirements

### Requirement: Comparison counters

The `run_end` counters SHALL include check-cache hits and misses, GitHub API calls and the last observed rate-limit remaining, whether the materialize image was built, reused, not needed, or failed, package counts (selected, needing work, applied, skipped, failed), and total bytes of packed assets. The image counter SHALL record failed when units needed the final image and it was not ensured, either because ensure failed or because an image provider left changes in the overlay.

#### Scenario: Cold and warm runs differ in counters

- **WHEN** `outdated --refresh` runs and then `outdated` runs within the check-cache TTL
- **THEN** the first run's counters show cache misses and the second run's show cache hits

#### Scenario: Image prerequisite failure is counted

- **WHEN** `update` has full-path units waiting for the final image and a failed image provider left changes in the overlay, so the image is not built
- **THEN** the `run_end` image counter is `failed`, not `not-needed`
