# Spec Delta

## MODIFIED Requirements

### Requirement: Run footer

When the command finishes, including early exits and handled interrupts, the program SHALL write a `run_end` event with the exit status, an `outcome` (`completed`, `early-exit`, or `interrupted`), the last phase entered, total wall time, CPU time and peak resident memory for the process and its waited-for children, runtime memory and garbage-collection totals when available, and the run's counters.

#### Scenario: Early exit is recorded

- **WHEN** `update` exits with status `1` because a package target is unknown
- **THEN** `run_end` records outcome `early-exit`, exit status `1`, and the phase it stopped in

#### Scenario: Closed terminal is recorded as an interrupt

- **WHEN** the terminal running `update` closes while packages are being applied
- **THEN** `run_end` records outcome `interrupted` and exit status `130`
