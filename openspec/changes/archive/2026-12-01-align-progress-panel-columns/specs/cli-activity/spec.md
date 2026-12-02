## ADDED Requirements

### Requirement: Aligned columns within a state group

Within each state group of a multi-row panel, rows SHALL align the package or smoke-item column so the action or reason text starts at one column. Rows in the group that show a step bar SHALL also align the action column so their bars and fractions start at one column. Rows without a bar SHALL carry no trailing padding. Groups SHALL align independently of each other.

#### Scenario: Running rows with the same action

- **WHEN** several RUNNING rows show the same action and step bar but their package names differ in length
- **THEN** each row's action starts at the same column and the bars line up
- **AND** the SKIPPED rows below align their own keys without regard to the RUNNING rows' spinner prefix

#### Scenario: Running rows with different actions

- **WHEN** two RUNNING rows with step bars show different actions
- **THEN** the shorter action is padded so both step bars start at the same column

#### Scenario: Row without a bar in a group

- **WHEN** a RUNNING row has no step bar while other RUNNING rows do
- **THEN** its action text is not padded and does not widen the action column of the rows that have bars

#### Scenario: Wide characters

- **WHEN** a package name contains double-width or combining characters
- **THEN** columns align by displayed terminal width, not character count

### Requirement: Column widths follow the current group

Column widths SHALL be the widest value among the rows currently in the group, including rows the viewport folds. They SHALL be recomputed for every frame and SHALL NOT remember a wider value from an earlier frame.

#### Scenario: Widest row finishes

- **WHEN** the widest RUNNING row completes
- **THEN** the next frame aligns the remaining RUNNING rows to the new widest value

#### Scenario: Folded rows keep the layout

- **WHEN** a short viewport folds some SKIPPED rows into the hidden-count footer
- **THEN** the visible SKIPPED rows keep the widths computed from the whole group

### Requirement: Alignment yields to single-line fit

A group SHALL use aligned columns only when no row of that group that fits on one line without alignment would wrap because of it. Otherwise the group SHALL use unaligned rows. Alignment SHALL NOT shorten bars below, or wrap text sooner than, the unaligned layout.

#### Scenario: Terminal too narrow for padded keys

- **WHEN** padding the widest key would force a row onto continuation lines that would otherwise fit on one line
- **THEN** that group renders with single-space separation and the usual bar shortening

#### Scenario: Terminal wide enough

- **WHEN** the padded rows all fit on one line
- **THEN** the group renders aligned and its bars have the same width
