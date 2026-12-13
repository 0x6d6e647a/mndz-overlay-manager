# Spec Delta

## MODIFIED Requirements

### Requirement: Blocked packages cannot release capacity

When deciding whether a waiting request can ever be satisfied, update SHALL NOT count a package as able to release capacity while a prerequisite it needs cannot progress. Prerequisites are the shared materialize image, each image provider's work until that provider settles as specified by `ensure-materialize-image`, an overlay provider's signed commit that withholds a consumer, and bun-bin's signed commit when it is delayed until the image is ensured. A package held by none of these that is not itself waiting for space SHALL count as eligible.

#### Scenario: Dependency withheld until the image

- **WHEN** package A retains staging and waits at its gate for package B, B is held until the shared image is ensured, the final ensure waits for node-gyp to settle, and node-gyp needs more space than is free
- **THEN** update reports the stall for node-gyp instead of waiting, fails node-gyp, and continues independent packages
- **AND** when node-gyp's package directory and package cache match `HEAD`, the packages waiting for the image run with node-gyp's version at `HEAD` as specified by `ensure-materialize-image`

#### Scenario: Consumer withheld on a provider

- **WHEN** package A retains staging and waits for consumer C, C is withheld until provider P's signed commit, and P needs more space than is free
- **THEN** update reports the stall for P, fails P and its withheld consumers as for any provider failure, and continues independent packages

#### Scenario: Delayed bun-bin commit

- **WHEN** bun-bin has passed its gate and its signed commit is delayed until the image is ensured, the final ensure waits for qlot to settle, qlot needs more space than is free, and package A retains staging while it waits for a consumer withheld on bun-bin
- **THEN** update reports the stall for qlot instead of waiting

#### Scenario: Gate wait without a reservation

- **WHEN** a package has finished its file work and holds no space reservation, waits at its gate for a package that is waiting for space, and every other package that could release capacity is also waiting
- **THEN** update reports the stall instead of treating the gating package as able to release capacity

#### Scenario: Eligible package still releases capacity

- **WHEN** node-gyp needs more space than is free, package A retains staging and waits for package B, and B is queued to run and held by no prerequisite
- **THEN** node-gyp waits without holding an execution slot, and is admitted once B and A finish and their staging is released

#### Scenario: Prerequisite readiness wakes waiters

- **WHEN** a package waits for space while an image provider the image waits on settles
- **THEN** the waiter is re-evaluated, keeps waiting while the image build and the packages that depend on it can still release capacity, and is admitted after they release it

#### Scenario: Clean provider failure keeps the image pending

- **WHEN** node-gyp fails and is rolled back cleanly while package G waits for space and the final image still has to be ensured
- **THEN** node-gyp no longer holds the image back
- **AND** the image and the packages waiting for it still count as prerequisites that can progress, instead of being treated as failed
