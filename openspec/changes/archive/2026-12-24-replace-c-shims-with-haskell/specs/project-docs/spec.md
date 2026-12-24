# Spec Delta

## ADDED Requirements

### Requirement: CONTRIBUTING documents how Haskell calls C

`CONTRIBUTING.md` SHALL say which kind of binding to use for a C function with fixed arguments, a function with variable arguments, a constant, and a struct. It SHALL say that a constant defined in a C header is taken from that header and not typed in.

#### Scenario: Contributor binds a variadic function

- **WHEN** a contributor needs to call `ioctl` and reads the rule
- **THEN** it names the kind of binding to use for the call and for its request constant

#### Scenario: Contributor needs a struct field

- **WHEN** a contributor needs a value that a C function writes into a struct and reads the rule
- **THEN** it tells them to read the layout from the header in a small bindings-only module

### Requirement: CONTRIBUTING restricts C sources

`CONTRIBUTING.md` SHALL say that the repository has no C sources and that adding one needs a recorded design decision. It SHALL say that a directory added for C sources must also become an input of the reused quality results.

#### Scenario: Contributor considers a C helper

- **WHEN** a contributor plans to add a C file and reads the rule
- **THEN** it tells them to record why a Haskell binding is not enough before adding the file
