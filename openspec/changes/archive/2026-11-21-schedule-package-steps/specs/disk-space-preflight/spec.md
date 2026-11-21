## ADDED Requirements

### Requirement: Device reservations survive slot release

Update SHALL retain the existing top-N preflight using package slots, per-package peak over sequential PVs, and combined same-device demand. During mutation, admission SHALL atomically reserve estimated additional demand on every affected device. Reconcile free space and outstanding demand as files are created, copied, retained and removed. Yielding an execution slot SHALL NOT release retained staging capacity.

#### Scenario: Retained staging

- **WHEN** a staged package yields its slot and another package would exceed available device capacity
- **THEN** the second package waits without holding an execution slot

### Requirement: Disk-limited forward progress

When space is constrained, admit known prerequisites first. If no running or eligible work can release sufficient capacity, update SHALL fail affected work, identify the waiting package, prerequisite where applicable, filesystem, retained bytes and additional bytes needed, and continue independent work. It SHALL NOT automatically evict staging.

#### Scenario: Wait for an eligible release

- **WHEN** A needs B and A retains the only staging capacity, but C is publishing and its cleanup will free enough space
- **THEN** B waits for cleanup; if no such release is possible the manager reports the stall instead of waiting indefinitely
