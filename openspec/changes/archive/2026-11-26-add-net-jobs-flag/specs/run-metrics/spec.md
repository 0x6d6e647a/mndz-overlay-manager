## MODIFIED Requirements

### Requirement: Run header records host, invocation, and time tool

The `run_start` event SHALL include the run id, the command, the local start time in ISO 8601 extended form with offset, the host CPU count, kernel release, machine architecture and total memory, the resolved `--jobs` when it applies to the command, the resolved `--net-jobs` when it applies to the command, each with whether it was set explicitly or defaulted, `--refresh` when applicable, package targets and excludes as given, the `/usr/bin/time` version, and the number of runtime capabilities.

#### Scenario: Invocation is reproducible from the header

- **WHEN** the operator runs `update --jobs 4 --refresh dev-util/foo`
- **THEN** the header records command `update`, jobs `4`, refresh `true`, and targets `["dev-util/foo"]`

#### Scenario: Outdated header records net jobs only

- **WHEN** the operator runs `outdated --net-jobs 3`
- **THEN** the header records net jobs `3` as explicit
- **AND** the header records no jobs value

#### Scenario: Update header records both limits

- **WHEN** the operator runs `update --jobs 2` on a host with eight processors
- **THEN** the header records jobs `2` as explicit and net jobs `8` as default

### Requirement: Shared scheduler waits are spans

Execution, nested work, pack, disk admission and gate dependency waits SHALL emit slot.wait spans with kind and capacity, ending on acquisition or termination of the wait. Use jobs for execution slots, net for package check and plan slots, pack for compression, disk with device and byte demand for admission, and gate-dependency with the dependency package for gate waits.

#### Scenario: Pack slot contention is visible

- **WHEN** two units are ready to pack at the same time during `update`
- **THEN** one unit has a `slot.wait` span with kind `pack` whose duration covers the other unit's compression

#### Scenario: Gate slot wait is visible

- **WHEN** two units reach their gates at the same time during `--jobs 1 update`
- **THEN** one unit has a `slot.wait` span with kind `jobs` whose duration covers the other unit's gated runs

#### Scenario: Dependency wait is visible

- **WHEN** `codex-acp` waits at its gate for `dev-util/codex`
- **THEN** `codex-acp` has a `slot.wait` span with kind `gate-dependency` that names `dev-util/codex`

#### Scenario: Check slot wait is visible

- **WHEN** more packages than the net jobs limit are checked by `--net-jobs 2 outdated` with a cold check cache
- **THEN** a waiting package has a `slot.wait` span with kind `net` and capacity `2`
- **AND** no check wait carries kind `jobs`

#### Scenario: Plan slot wait is separate from execution slots

- **WHEN** `update` plans more packages than the net jobs limit and later gates more units than the jobs limit
- **THEN** plan waits carry kind `net` with the net jobs capacity and gate waits carry kind `jobs` with the jobs capacity
