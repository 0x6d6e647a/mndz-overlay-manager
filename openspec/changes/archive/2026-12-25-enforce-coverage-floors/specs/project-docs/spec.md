# Spec Delta

## ADDED Requirements

### Requirement: CONTRIBUTING documents the coverage floors

`CONTRIBUTING.md` SHALL name the coverage floor file and state what it holds, which checks the coverage step makes, and what each failure asks for. It SHALL state that floors are raised by hand, that raising a floor or removing an entry needs no special decision, and that lowering a floor, adding an entry, or relaxing a check does. It SHALL state that a pattern run and the optimized coverage command do not check the floors.

#### Scenario: Contributor meets a coverage failure

- **WHEN** a contributor's `just check` fails on a coverage check and they read the failure table in `CONTRIBUTING.md`
- **THEN** it tells them to add tests, names `just coverage` as the way to reproduce the failure, and names the HTML report

#### Scenario: Two changes raise the same floor

- **WHEN** two open changes both raise the same floor and the second one meets a merge conflict
- **THEN** the documentation tells the contributor to keep the higher value and rerun `just coverage`

### Requirement: AGENTS protects the coverage floors

`AGENTS.md` SHALL tell agents to meet the coverage floors with tests. It SHALL forbid lowering a floor, adding an exception, an excluded module or an unscored module, or relaxing a coverage check, unless the user explicitly decides to. It SHALL allow raising a floor and removing an entry when the gate asks for it. It SHALL point to `CONTRIBUTING.md` for the details and SHALL NOT repeat the floor values.

#### Scenario: Agent falls below a floor

- **WHEN** an agent's change fails the coverage step on a floor and the agent consults `AGENTS.md`
- **THEN** it is told to add tests, and not to edit the floor file in the loosening direction without the user's decision

#### Scenario: Agent is asked to raise a floor

- **WHEN** the coverage step fails because coverage outgrew a floor
- **THEN** `AGENTS.md` lets the agent set the suggested value in the same change
