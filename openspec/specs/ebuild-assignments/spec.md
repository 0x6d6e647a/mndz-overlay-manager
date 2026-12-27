# ebuild-assignments Specification

## Purpose

Defines how the program reads variable assignments in ebuild text, which assignments it refuses, and which parts of an ebuild a rewrite may change.

## Requirements

### Requirement: Assignments are read in every quoting form

The program SHALL read a variable assignment in an ebuild as the shell delimits it: with double quotes, with single quotes or without quotes, on one line or on several, and with or without a comment after it. The comment SHALL NOT be part of the value. References to variables inside a value SHALL stay as written. A line inside another quoted value or inside a comment SHALL NOT count as an assignment.

#### Scenario: Forms with the same value

- **WHEN** ebuilds contain `KEYWORDS="~amd64"`, `KEYWORDS='~amd64'`, `KEYWORDS=~amd64` and `KEYWORDS="~amd64" # note`
- **THEN** the program reads the keywords `~amd64` from each of them

#### Scenario: Value on several lines

- **WHEN** an ebuild has `KEYWORDS="` on one line, `~amd64 ~arm64` on the next and `"` on the third
- **THEN** the program reads `~amd64` and `~arm64`

#### Scenario: Assignment in a comment

- **WHEN** an ebuild has the line `# SLOT="1"` above `SLOT="0"`
- **THEN** the program reads slot `0`

### Requirement: Unreadable overlay assignments fail the package

When the program needs an assignment in an overlay ebuild and cannot tell where its value ends, or its value is made of several joined parts, it SHALL fail that package with an error that names the file, the line and the variable. It SHALL NOT write that ebuild. Other selected packages SHALL continue.

#### Scenario: Value made of joined parts

- **WHEN** `update` has to set the keywords of an overlay ebuild that contains `KEYWORDS="~amd64"${EXTRA}`
- **THEN** the package fails with an error that names the ebuild, the line and `KEYWORDS`
- **AND** the ebuild is unchanged

#### Scenario: Quote that is never closed

- **WHEN** the `CRATES` assignment of an overlay ebuild has no closing quote
- **THEN** the package fails with an error that names the ebuild, the line and `CRATES`

### Requirement: Setting a value changes only that assignment

When the program sets a variable in an ebuild, it SHALL replace the value of that assignment and SHALL keep every other line, and a comment after the assignment, as they are. It MAY add a missing newline at the end of the file. Setting a variable to the value that it already has SHALL NOT change the ebuild apart from that newline.

#### Scenario: Single-quoted keywords above a dependency list

- **WHEN** an ebuild has `KEYWORDS='amd64'` above a `BDEPEND` that spans three lines, and the planned keywords are `~amd64`
- **THEN** the written ebuild has `KEYWORDS="~amd64"`
- **AND** all three `BDEPEND` lines are unchanged

#### Scenario: Slot on several lines

- **WHEN** the program sets the slot of an ebuild whose `SLOT` value spans several lines
- **THEN** the whole old value is replaced and the lines after it are unchanged

### Requirement: New lines go to a safe place

When the program adds an assignment to an ebuild, it SHALL place it outside of functions, conditional blocks and quoted values, and never between the lines of a wrapped command. When no such place exists, it SHALL fail the package with an error that names the ebuild and SHALL NOT write it.

#### Scenario: Inherit command on two lines

- **WHEN** an ebuild without `KEYWORDS` has `inherit cargo \` on one line and `xdg` on the next
- **THEN** the new `KEYWORDS` line comes after both lines

#### Scenario: Inherit inside a condition

- **WHEN** the last `inherit` of an ebuild is inside an `if` block
- **THEN** the new line is not placed inside that block

### Requirement: A runtime rewrite changes only that package's dependencies

When the program aligns the dependency on a runtime package, it SHALL change only atoms of exactly that package, and only in dependency variables or in variables that they refer to. It SHALL keep USE flags that the atom has beyond the required ones. Comments, messages and other packages SHALL stay as they are, and so SHALL commands that no other capability names. A dependency SHALL count as aligned only when such an atom matches, not when the text appears elsewhere.

#### Scenario: Package whose name starts the same

- **WHEN** `BDEPEND` contains `dev-lang/go-bootstrap` and `>=dev-lang/go-1.25:=`, and the required version is `1.26.5`
- **THEN** the second atom becomes `>=dev-lang/go-1.26.5:=` and `dev-lang/go-bootstrap` is unchanged

#### Scenario: Message that names the package

- **WHEN** an autolith ebuild has a message with `dev-lisp/sbcl-${floor}[source]` and its dependency on `dev-lisp/sbcl` is raised
- **THEN** the message is unchanged

#### Scenario: Extra USE flag

- **WHEN** an ebuild has `>=net-libs/nodejs-20[npm,ssl]` and the required version is `22.1.0`
- **THEN** the atom becomes `>=net-libs/nodejs-22.1.0[npm,ssl]`
- **AND** a second `update` finds nothing to change

### Requirement: Runtime atoms that cannot be aligned are refused

When a dependency variable has a blocker on the runtime package, an upper bound such as `<dev-lang/go-1.27`, or an atom that matches a version pattern such as `=dev-lang/go-1.25*`, the program SHALL fail the package with an error that names the ebuild, the line and the atom. An upper bound SHALL be refused even when the required version satisfies it. It SHALL NOT write that ebuild.

#### Scenario: Blocker on an old version

- **WHEN** `BDEPEND` contains `!<dev-lang/go-1.2` and the required version is `1.26.5`
- **THEN** the package fails with an error that names `!<dev-lang/go-1.2`
- **AND** the ebuild does not contain `!>=dev-lang/go-1.26.5:=`

#### Scenario: Upper bound

- **WHEN** `BDEPEND` contains `>=dev-lang/go-1.24:= <dev-lang/go-1.27` and the required version is `1.28.0`
- **THEN** the package fails with an error that names the line and `<dev-lang/go-1.27`
- **AND** the ebuild is unchanged

### Requirement: An added dependency takes effect

When no dependency variable has an atom of the required runtime package, the program SHALL add one to `BDEPEND` so that the final value of `BDEPEND` contains it together with everything that was there before.

#### Scenario: Ebuild with other build dependencies

- **WHEN** an ebuild has `BDEPEND="app-arch/zstd"`, no atom of `dev-lang/go`, and the required version is `1.26.5`
- **THEN** the final value of `BDEPEND` contains both `app-arch/zstd` and `>=dev-lang/go-1.26.5:=`

#### Scenario: Ebuild without build dependencies

- **WHEN** an ebuild has no `BDEPEND` and the required version is `1.26.5`
- **THEN** the written ebuild has a `BDEPEND` with `>=dev-lang/go-1.26.5:=`

### Requirement: Python slots are read from the array

The program SHALL read the Python slots of an ebuild from the elements of `PYTHON_COMPAT`, on one line or on several. A comment inside or after the array SHALL NOT count as an element. A slot that appears only elsewhere in the ebuild SHALL NOT count as named by `PYTHON_COMPAT`.

#### Scenario: Array on several lines

- **WHEN** an ebuild has `PYTHON_COMPAT=(` on one line, `python3_13` on the next and `)` on the third
- **THEN** `smoke` plans the run with Python slot `3.13`

#### Scenario: Slot only in a comment

- **WHEN** an ebuild has `PYTHON_COMPAT=( python3_12 ) # python3_13 is next` and the chosen slot is `3.13`
- **THEN** `update` finds that the ebuild needs work

### Requirement: Setting the Python slot changes only the array

When the program sets `PYTHON_COMPAT` to one slot, it SHALL change only the elements of the array. Comments and messages that name a Python slot SHALL stay as they are. When the array is missing, or has an element that is neither a single CPython slot nor a free-threaded one, the program SHALL fail the package with an error that names the ebuild and what it cannot set. It SHALL NOT write that ebuild.

#### Scenario: Comment and message that name a slot

- **WHEN** an ebuild has `PYTHON_COMPAT=( python3_12 )`, the comment `# python3_12 fails with foo` and the message `die "python3_12 failed"`, and the chosen slot is `3.14`
- **THEN** the written ebuild has `PYTHON_COMPAT=( python3_14 )`
- **AND** the comment and the message are unchanged

#### Scenario: Range of slots

- **WHEN** an ebuild has `PYTHON_COMPAT=( python3_{12..14} )` and the chosen slot is `3.14`
- **THEN** the package fails with an error that names the ebuild and `python3_{12..14}`
- **AND** the ebuild is unchanged
