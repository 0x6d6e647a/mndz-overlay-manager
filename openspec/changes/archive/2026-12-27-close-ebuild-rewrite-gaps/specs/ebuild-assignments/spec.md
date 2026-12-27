# Spec Delta

## ADDED Requirements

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

## MODIFIED Requirements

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
