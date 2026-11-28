## ADDED Requirements

### Requirement: README documents count config keys

`README.md` SHALL document the optional config keys `jobs`, `net-jobs`, `make-jobs` and `xz-threads` in its config keys table (positive integers, same meaning as the options), and SHALL state the precedence of command-line option over config key over derived default and that a key for a count that does not apply to the running command is ignored. The global options table SHALL point to the config keys.

#### Scenario: Keys and precedence documented

- **WHEN** an operator reads the README configuration section
- **THEN** it lists the four keys with their option equivalents
- **AND** it states that the option overrides the key and that inapplicable keys are ignored
