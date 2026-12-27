# Spec Delta

## ADDED Requirements

### Requirement: Bun phases are the functions that the shell defines

When the program reads or rewrites `src_compile` or `src_test` of a compile-pin Bun package, it SHALL use the function that the shell defines under that name. Text in a comment, in quotes or in a here-document SHALL NOT count as a function. Comments inside the function SHALL stay as they are, and a `#` that does not start a comment SHALL NOT end the code of its line.

#### Scenario: Comment that names a phase

- **WHEN** the donor ebuild has the comment `# src_compile() { ... }` above the real `src_compile`, which runs `cd packages/cli` and `bun-1.3.14`, and the planned exact pin is `1.4.2`
- **THEN** after overlay rewrite the real `src_compile` invokes `bun-1.4.2`
- **AND** the compile working directory is `packages/cli`
- **AND** the comment is unchanged

#### Scenario: Hash sign inside a variable

- **WHEN** a line of `src_compile` is `local v=${PV#v} && bun-1.3.14 run build` and the planned exact pin is `1.4.2`
- **THEN** after overlay rewrite that line invokes `bun-1.4.2 run build`

## MODIFIED Requirements

### Requirement: Compile-pin ebuild invokes bun-exact after apply rewrite

When applying overlay ebuild changes for a planned PV of a compile-pin Bun package, the program SHALL rewrite the ebuild body so compile (and test, when present) invocations of a versioned `bun-<X.Y.Z>` command become `bun-<exact>`, where `<exact>` is the probed exact pin for that PV. The rewrite SHALL keep `BDEPEND` as `~dev-lang/bun-bin-<exact>` as already required. Comments SHALL be left unchanged. The program SHALL NOT invent a compile cwd or `build.ts` path.

#### Scenario: Pin bump rewrites compile invocation

- **WHEN** the donor opencode ebuild compiles with `bun-1.3.14` and the planned exact pin is `1.4.2`
- **THEN** after overlay rewrite `src_compile` invokes `bun-1.4.2`
- **AND** `BDEPEND` contains `~dev-lang/bun-bin-1.4.2`

#### Scenario: Test phase uses the same versioned bun

- **WHEN** the donor opencode ebuild has `src_test` that invokes `bun test` or `bun-<old> test` and the planned exact pin is `1.4.2`
- **THEN** after overlay rewrite `src_test` invokes `bun-1.4.2 test` (not unversioned `bun`)
