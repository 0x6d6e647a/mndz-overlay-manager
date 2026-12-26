# Spec Delta

## ADDED Requirements

### Requirement: Property tests are repeatable in the gate

Property tests SHALL run with a fixed seed and 1,000 cases each unless the run states others, so that two runs on the same sources test the same inputs. A property that checks how often a form occurs MAY run more cases until the answer is certain. A failing property SHALL print a reduced input and the value that repeats the failure. An explicit seed or number of cases on the command line or in the environment SHALL win over the default.

#### Scenario: Gate runs twice

- **WHEN** the coverage gate runs twice on unchanged sources
- **THEN** every property tests the same inputs in both runs
- **AND** the property tests add no difference to the coverage counts

#### Scenario: Explicit seed

- **WHEN** a contributor passes another seed on the command line
- **THEN** the properties run with that seed

### Requirement: Property tests cannot pass without the cases they are for

A property whose inputs could miss the forms that it exists to test SHALL state how often each of those forms has to occur, and SHALL fail when they occur too rarely.

#### Scenario: Generator stops producing a form

- **WHEN** a change to a generator makes it produce only double-quoted assignments
- **THEN** the property for assignment forms fails and names the missing form

### Requirement: Faults found by a property get an example test

A fault that a property or a comparison with a reference finds SHALL also get an example test with a small input, so that it stays covered when the generators or the seed change.

#### Scenario: Fault is fixed

- **WHEN** a contributor fixes a fault that a random run found
- **THEN** the same change adds an example test that fails without the fix

### Requirement: Reference answers are stored

Tests that compare the program with another implementation SHALL read that implementation's answers from committed fixtures. The suite SHALL NOT run it. The fixture directory SHALL state the tool, its version and the command that produced each table. Where the program differs on purpose, the test SHALL name the difference.

#### Scenario: Host without the reference tools

- **WHEN** the suite runs on a host without Python and Portage and without a network
- **THEN** the comparisons with their stored answers still run and pass

#### Scenario: Intended difference

- **WHEN** the stored answers say that Portage orders `1.0` before `1.0.0`
- **THEN** the test states that the program treats them as equal on purpose
