# Spec Delta

## ADDED Requirements

### Requirement: CONTRIBUTING documents the limit on test-only code

`CONTRIBUTING.md` SHALL state the limit on library code that only tests reach, what forms a group, how length is counted, and what the check cannot see. It SHALL explain the three ways out of a failure and when each one fits. It SHALL state that raising the limit or exempting code needs an explicit decision, and that calling the code from the program only to pass the check is not a fix.

#### Scenario: Contributor meets a test-only code failure

- **WHEN** a contributor's `just check` fails on test-only code and they read the failure table in `CONTRIBUTING.md`
- **THEN** it tells them to move the tests to the real code or to delete the group, and names `just weeder` as the way to reproduce the failure

#### Scenario: Contributor writes a test helper

- **WHEN** a contributor needs a helper of 30 lines that only tests use
- **THEN** the documentation tells them to put it under `test/` and not under `src/`

### Requirement: AGENTS protects the limit on test-only code

`AGENTS.md` SHALL tell agents to resolve a test-only code failure by testing the real code, by deleting the unused code, or by moving a test helper to `test/`. It SHALL forbid raising the limit, exempting code, or calling the code from the program only to pass, unless the user explicitly decides to. It SHALL point to `CONTRIBUTING.md` for the details and SHALL NOT repeat the limit.

#### Scenario: Agent fails the check

- **WHEN** an agent's change fails the test-only code step and the agent consults `AGENTS.md`
- **THEN** it is told to change the tests or delete the code, and not to change the check
