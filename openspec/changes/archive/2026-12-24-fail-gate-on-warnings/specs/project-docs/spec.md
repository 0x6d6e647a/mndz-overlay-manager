# Spec Delta

## ADDED Requirements

### Requirement: CONTRIBUTING documents the compiler warning policy

`CONTRIBUTING.md` SHALL state which build flavors fail on compiler warnings and which only print them, which warnings are enabled, and that the C code generated for bindings is covered. It SHALL say that a warning is fixed and not suppressed, and that lint rejects per-file compiler options. It SHALL say that changing the enabled warnings needs a clean release build, because modules that are already built are not checked again.

#### Scenario: Contributor meets a warning failure

- **WHEN** a contributor's `just check` fails on a compiler warning and they read the failure table in `CONTRIBUTING.md`
- **THEN** it tells them to fix the code, and names `just build-release` as the way to reproduce the failure

#### Scenario: Contributor enables another warning

- **WHEN** a contributor adds a warning flag and reads the policy
- **THEN** it tells them to run `just clean release` before trusting the next release build

### Requirement: AGENTS tells agents to fix compiler warnings

`AGENTS.md` SHALL tell agents to fix compiler warnings in the code. It SHALL forbid turning a warning off, with a pragma or with a build option, unless the user explicitly decides to. It SHALL point to `CONTRIBUTING.md` for the policy and SHALL NOT repeat the list of enabled warnings.

#### Scenario: Agent hits a warning in the gate

- **WHEN** an agent's change fails the build step on a compiler warning and the agent consults `AGENTS.md`
- **THEN** it is told to fix the code and not to suppress the warning
