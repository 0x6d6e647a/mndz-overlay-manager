## ADDED Requirements

### Requirement: A hung test fails the run with its name

The test suite SHALL bound every test with a per-test timeout of 60 seconds by default, in every flavor and however the suite is started, including the coverage entrypoint. A test that exceeds its timeout SHALL fail, SHALL be named in the output, and SHALL make the run exit with a non-zero status. The Overall, Unit, and Integration runs SHALL all be bounded alike.

#### Scenario: A test that never finishes

- **WHEN** a test blocks forever during the coverage run
- **THEN** the run reports that test as timed out by name, the other tests still run, and the coverage entrypoint exits with a non-zero status instead of waiting indefinitely

#### Scenario: A healthy suite is unaffected

- **WHEN** every test completes within the timeout
- **THEN** the timeout produces no failure and the coverage entrypoint outcome depends only on test results and report production

### Requirement: The per-test timeout can be overridden

The per-test timeout SHALL be overridable for a single run without editing the repository, by the suite's timeout command-line option or its environment variable. An explicit value SHALL take precedence over the default.

#### Scenario: A shorter timeout from the command line

- **WHEN** a contributor runs the suite with a timeout shorter than a test's duration
- **THEN** that test fails as timed out and is named, regardless of the default

#### Scenario: A longer timeout from the environment

- **WHEN** a contributor sets the timeout environment variable to a value longer than the default and runs a test that exceeds the default but not that value
- **THEN** the test passes

### Requirement: Contributor documentation names the test timeout

Contributor documentation SHALL state the default per-test timeout, SHALL state how to override it for one run, and SHALL state that a timed-out test is rerun like any other failing gate test, with a single-pattern rerun on the debug coverage flavor.

#### Scenario: Docs describe the timeout

- **WHEN** a contributor or agent reads the documented recovery for a failing coverage gate
- **THEN** the documentation names the default timeout, how to override it, and that a timeout failure names the test to rerun
