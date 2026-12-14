# Spec Delta

## MODIFIED Requirements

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
- **THEN** its action text does not widen the action column of the rows that have bars
- **AND** any spacing after its action text separates it from a visible elapsed-time value

#### Scenario: Wide characters

- **WHEN** a package name contains double-width or combining characters
- **THEN** columns align by displayed terminal width, not character count

### Requirement: Elapsed time for update operations

With indicators enabled, executing and waiting update apply rows and materialize image actions SHALL show monotonic elapsed time in hours, minutes and seconds from 30 seconds onward on single-line rows when their state group's elapsed-time column fits. A change of action or wait reason SHALL restart the timer. Resizing, redrawing and detail updates within a single build SHALL preserve elapsed time.

#### Scenario: Long wait in a narrow panel
- **WHEN** a wait reaches 30 seconds, the panel narrows, then widens after a minute
- **THEN** the row first shows `00:00:30`, drops elapsed time before sacrificing action or bar space and restores the current duration on growth
- **AND** the subsequent execution begins without the previous duration

## ADDED Requirements

### Requirement: Aligned elapsed-time columns

RUNNING and WAITING SHALL align elapsed time independently. Each frame, the timer column SHALL start two terminal cells after the widest single-line row in its group whose timer has reached 30 seconds, including rows folded by viewport height. The entire column SHALL be hidden if any participating duration cannot fit there. Timers SHALL consume only spare space after the other fields are laid out.

#### Scenario: Running rows with mixed step progress
- **WHEN** a running image row with a step fraction and a running package row without a bar both show elapsed time
- **THEN** both timers start in the same terminal column with at least two spaces before each timer
- **AND** waiting rows align their timers independently

#### Scenario: Rows ineligible for the timer column
- **WHEN** a row's timer is under 30 seconds or its action wraps
- **THEN** the row ends without a timer or padding for the timer column
- **AND** it does not affect the timer column's position

#### Scenario: Height-only folding
- **WHEN** a shorter viewport folds the widest participating row without changing terminal width
- **THEN** the remaining visible timers keep their column

#### Scenario: A duration exceeds the space at the shared column
- **WHEN** the terminal is too narrow for the longest duration to fit at the shared column, even though a shorter row could show its timer on its own
- **THEN** the entire group's elapsed-time column is hidden and its other fields keep their layout
- **AND** widening the terminal restores the aligned timers at their current values
