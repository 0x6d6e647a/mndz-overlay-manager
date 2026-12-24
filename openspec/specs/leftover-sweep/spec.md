# leftover-sweep Specification

## Purpose

Remove the Docker containers and Gentoo tree snapshots that dead commands left behind, without touching those of commands that are still running.

## Requirements

### Requirement: Docker items record their owner

Every container the program creates for its own use, and every tree snapshot image, SHALL carry labels with the product, the run id, and the process id and process start time of the command that created it. When the start time cannot be read, its label SHALL be left out.

#### Scenario: Labels on a smoke container

- **WHEN** `smoke` creates a run container
- **THEN** the container's labels identify the run id, the process id and the process start time of that `smoke` command

#### Scenario: Labels on shared containers and snapshots

- **WHEN** `update` creates its Portage tools container, a sandbox probe, a compile-cache helper and a tree snapshot
- **THEN** each carries the same owner labels as that update's package containers

### Requirement: Live owners are recognised by process identity

A sweep SHALL treat an owner as alive when a process with the recorded process id exists, has not exited, and has the recorded start time. The path, name and version of its executable SHALL NOT matter. When the process exists but its start time cannot be read, the owner SHALL count as alive.

#### Scenario: Copied binary

- **WHEN** `update` runs from one build of the program and `smoke` starts from a copy of the binary at another path
- **THEN** `smoke` removes none of the update's containers or its tree snapshot
- **AND** the update's gates continue

#### Scenario: Binary rebuilt during a run

- **WHEN** the executable of a running `update` is replaced by a new build and a second command starts from the new build
- **THEN** the second command removes nothing that belongs to the update

#### Scenario: Reused process id

- **WHEN** a command was killed, and an unrelated process now has its process id
- **THEN** the next sweep removes the killed command's containers

#### Scenario: Exited but not yet reaped

- **WHEN** the owning process has exited and remains only as a zombie
- **THEN** its owner counts as gone

### Requirement: Items without a start time are kept while their process id exists

A sweep SHALL keep an item that records a process id but no start time while any process has that id, and SHALL remove it otherwise. An item that carries the product label but no usable process id SHALL be removed.

#### Scenario: Container of an older build still running

- **WHEN** an `update` from a build that records no start time is running and a newer build starts `smoke`
- **THEN** the update's containers are kept

#### Scenario: Leftover of an older build

- **WHEN** a container records only a process id and no process has that id
- **THEN** the sweep removes it

### Requirement: Sweeps never fail the command

A sweep SHALL be best effort. A failure to list, inspect or remove an item SHALL NOT change the command's result, and SHALL NOT stop the sweep from handling the remaining items. An item whose labels cannot be read SHALL be left in place.

#### Scenario: One removal fails

- **WHEN** Docker refuses to remove the first of two leftover containers
- **THEN** the second is still removed and the command continues

#### Scenario: Docker cannot list containers

- **WHEN** listing containers fails during the sweep
- **THEN** nothing is removed and the command continues to its next step

### Requirement: Each removal is logged

For each container or tree snapshot a sweep removes, the program SHALL log one warning naming the item, the run it belonged to when recorded, and why its owner counts as gone. It SHALL NOT log a line for items it keeps.

#### Scenario: Leftover container removed

- **WHEN** a sweep removes a container of run `20261222T214533-0800-1613192.b01c` whose process no longer exists
- **THEN** one warning names the container, that run id, and process id `1613192` as not running

#### Scenario: Another command is running

- **WHEN** a sweep keeps the containers of a live command and finds no leftovers
- **THEN** the sweep logs nothing
