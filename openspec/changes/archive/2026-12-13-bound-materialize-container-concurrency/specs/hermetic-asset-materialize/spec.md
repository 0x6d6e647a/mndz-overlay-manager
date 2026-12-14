# Spec Delta

## ADDED Requirements

### Requirement: Compression continues within the materialization job

During update, a prepared DepsAndAssets unit SHALL retain its job and existing container through compression. It SHALL start packing immediately if the compressor is free and no earlier request remains. Otherwise the job SHALL wait for the exclusive compressor in FIFO request order. Failed or cancelled requests SHALL release their place and any compression grant during cleanup.

#### Scenario: Ordinary work already queued

- **WHEN** a unit becomes ready to compress with one job, an idle compressor and another package waiting for execution
- **THEN** compression proceeds in the same container before the other package starts

#### Scenario: Provider arrives behind an earlier waiter

- **WHEN** A compresses, B requests compression and then provider C requests compression
- **THEN** B compresses after A and before C regardless of provider priority

#### Scenario: Cancellation and failure

- **WHEN** B cancels while queued ahead of C and A's compression fails
- **THEN** C is next if the update continues and neither A nor B blocks subsequent compression
