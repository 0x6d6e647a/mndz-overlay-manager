# Spec Delta

## ADDED Requirements

### Requirement: Long random property runs

`just properties` SHALL run only the property tests, on the dev flavor, with a new random seed for each run and many more cases than the gate. It SHALL accept the number of cases as an argument and SHALL print the seed before the tests start. The recipe SHALL NOT be part of the quality gate.

#### Scenario: Default run

- **WHEN** a contributor runs `just properties` twice
- **THEN** the two runs print different seeds and test different inputs

#### Scenario: Chosen number of cases

- **WHEN** a contributor runs `just properties 5000`
- **THEN** each property runs 5,000 cases

#### Scenario: Repeating a failure

- **WHEN** a long run fails
- **THEN** its output has the values needed to run the same failing case again with `just test`
