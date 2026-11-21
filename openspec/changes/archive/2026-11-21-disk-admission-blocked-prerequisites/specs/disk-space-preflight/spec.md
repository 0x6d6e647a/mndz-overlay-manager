# Spec Delta

## ADDED Requirements

### Requirement: Blocked packages cannot release capacity

When deciding whether a waiting request can ever be satisfied, update SHALL NOT count a package as able to release capacity while a prerequisite it needs cannot progress. Prerequisites are the shared materialize image, the file work that image waits on, an overlay provider's signed commit that withholds a consumer, and bun-bin's signed commit when it is delayed until the image is ensured. A package held by none of these that is not itself waiting for space SHALL count as eligible.

#### Scenario: Dependency withheld until the image

- **WHEN** package A retains staging and waits at its gate for package B, B is held until the shared image is ensured, the final ensure waits for node-gyp's file work, and node-gyp needs more space than is free
- **THEN** update reports the stall for node-gyp instead of waiting, fails node-gyp and the packages waiting for the image, and continues independent packages

#### Scenario: Consumer withheld on a provider

- **WHEN** package A retains staging and waits for consumer C, C is withheld until provider P's signed commit, and P needs more space than is free
- **THEN** update reports the stall for P, fails P and its withheld consumers as for any provider failure, and continues independent packages

#### Scenario: Delayed bun-bin commit

- **WHEN** bun-bin has finished its file work and its signed commit is delayed until the image is ensured, the final ensure waits for qlot's file work, qlot needs more space than is free, and package A retains staging while it waits for a consumer withheld on bun-bin
- **THEN** update reports the stall for qlot instead of waiting

#### Scenario: Gate wait without a reservation

- **WHEN** a package has finished its file work and holds no space reservation, waits at its gate for a package that is waiting for space, and every other package that could release capacity is also waiting
- **THEN** update reports the stall instead of treating the gating package as able to release capacity

#### Scenario: Eligible package still releases capacity

- **WHEN** node-gyp needs more space than is free, package A retains staging and waits for package B, and B is queued to run and held by no prerequisite
- **THEN** node-gyp waits without holding an execution slot, and is admitted once B and A finish and their staging is released

#### Scenario: Prerequisite readiness wakes waiters

- **WHEN** a package waits for space while the file work the image waits on finishes
- **THEN** the waiter is re-evaluated, keeps waiting while the image build and the packages that depend on it can still release capacity, and is admitted after they release it

### Requirement: Stall report names the prerequisite chain

A disk admission stall report SHALL name the requesting package, the chain of prerequisites and dependents that leaves no release path in order from the requester, the filesystem, free bytes, outstanding bytes, additional bytes needed, and retained bytes in total and for each package that holds any.

#### Scenario: Chain through the image

- **WHEN** update reports the stall for node-gyp because package A, which retains 40 bytes, waits for package B and B is held until the image is ensured
- **THEN** the report names node-gyp, the materialize image, B and A in that order, and lists A's 40 retained bytes beside the total

#### Scenario: Direct dependent

- **WHEN** update reports a stall for package B because package A, which retains staging, waits for B
- **THEN** the report names B as needed by A and lists A's retained bytes
