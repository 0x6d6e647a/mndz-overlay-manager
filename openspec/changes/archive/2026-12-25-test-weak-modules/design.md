# Design

## Context

See proposal.md for the motivation. All numbers are from 7cbf302. Facts that shape the approach:

- `buildUvDepsTarball` and `buildPdmDepsTarball` take a record of operations. `mkUvDepsOps` and `mkPdmDepsOps` build that record from one `CommandRunner`, so a fake runner sees every external command.
- One package uses each builder: `dev-util/codex-as-mcp` (uv) and `dev-util/cmake-language-server` (pdm).
- A scratch run drove the real pdm builder with fake git, pdm and wget and real `tar`, on the real lock of `cmake-language-server`. The archive had the same files with the same bytes as the published one, and the run took 0.6 s.
- All 32 `name==version` lines that `uv pip freeze` prints for the installed `codex-as-mcp` match a lock entry by name and version.
- In both current archives, every packed file that can be compared matches its lock. Four Rust sdists of `codex-as-mcp` cannot be compared, because `cargo vendor` rewrote them, and its 33 backend sdists have no recorded hash.

### Summary for later sessions

| Topic | Result |
|-------|--------|
| Coverage at the start | Expressions 79635 of 95734 (83.18%), alternatives 6076 of 8480 (71.65%) |
| Coverage at the end | Expressions 82503 of 95410 (86.47%), alternatives 6433 of 8439 (76.22%) |
| Exempt modules at the end | `Update.Manifest.Dist` 100.00%, `Smoke.Ceilings` 98.09%, `Update.Gate.Staging` 96.90%, `Update.Pdm.Deps` 93.73%, `Update.Uv.Deps` 93.42%, `Update.GitHubToken` 88.62%, `Update.SshAgent` 66.37% |
| Final floors | Expressions 86.0, alternatives 76.0, 60.0 per module |
| Exceptions left | `Process.Hangup`: 76 of its 78 missed expressions run only in a child process, whose coverage is lost |
| uv bug 1, unverified sdists | Fixed for locked and for backend sdists (D4) |
| uv bug 2, git dependencies | Refused with a clear error, and the git code is deleted (D3) |
| New bugs | Twelve more faults, listed below. Number 14 is outside the two builders and is not fixed |
| Best candidates for property tests | Listed under "For the property test session" |

### Faults

"Silent" means that packing reports success with a wrong result.

| # | Fault | Effect | Handled |
|---|-------|--------|---------|
| 1 | uv sdists are never checked against a hash, locked or backend | Silent | D4 |
| 2 | uv git dependencies fail in three ways: the freeze line is not understood, the parser reads a `rev` key that uv does not write, and `git clone --branch` does not take a commit | Fails | D3 |
| 3 | uv directory dependencies give an unclear error, and an archive dependency or a local index makes the whole lock unreadable | Fails | D2, D3 |
| 4 | When a lock holds a name at two versions, the first entry is packed | Silent, wrong version | D3 |
| 5 | A project with a dynamic version has no `version` in its lock entry, which the parser rejects | Fails | D2 |
| 6 | pdm drops a distribution that it selected itself, when the only edges to it in the lock are for Windows or macOS. The lock does not record the project's own dependencies as edges | Silent, missing file | D5 |
| 7 | A locked file that PyPI yanked is reported as "pypi has no file" | Fails | D5 |
| 8 | A pre-release can be chosen as a build backend | Silent | D5 |
| 9 | Version limits and markers on a pdm build backend are ignored | The offline build fails later | Known gap |
| 10 | A pdm backend that has only an sdist is refused, although the spec allowed it. A dotted name does not match the lock | Fails | Spec narrowed, D1 |
| 11 | uv workspace and editable dependencies appear only as `-e file://…`, and the builder skips those lines | Silent | D3 |
| 12 | After a failure, uv keeps downloading backends and pdm keeps unpacking sdists | Wasted work | D6 |
| 13 | Two post-releases of one pdm build backend, such as `1.0.post1` and `1.0.post2`, compare as equal, so the older one can be packed | Silent, old version | D5 |
| 14 | `Smoke.Ceilings` promises an error that names the runtime when an ebuild cannot be read. That holds for the overlay (`bun-bin`), but for the Gentoo tree `discoverRuntimeMetasInDir` lets the exception escape | Fails | Not fixed, found while testing `Smoke.Ceilings` |

### Requirements and their tests before this change

"Helper" means that the test checks a function or constant that the builder does not use, or uses only in part.

| uv requirement | Test |
|----------------|------|
| Ecosystem | Lock at the root; none for a lock subdirectory or the materialize dispatch |
| Missing lock; real tag; slot rewrite; planner files in the work directory; Windows-only entries are parsed | Yes |
| Parser | Yes, but the git and path fixtures are not what uv writes |
| Linux closure; frozen sync | Helper |
| Sdists and cargo vendor; backend sdists | Helper; none for the walk or for real vendoring |
| Distfile name | None |
| Offline emerge | Smoke runs only |

| pdm requirement | Test |
|-----------------|------|
| Ecosystem | Lock at the root; none for a lock subdirectory or the materialize dispatch |
| Missing lock; parser; planning without pdm; real tag; slot rewrite | Yes |
| No lock refresh; default and dev groups; one artifact; backends; hashes | Helper |
| Non-Linux-only omitted | Yes, but it asserts fault 6 |
| Distfile name | None |
| Offline sync | Smoke runs only |

### Dependence on free space

The suite was run twice with an identical setup, except for the size of the temp filesystem. With 12 GB, all 1934 tests pass. With 600 MB, 101 fail: 35 Unit tests and 66 others. Seven places read real free space: the Go, Bun, Cargo, Sbcl, uv and pdm builders after the clone, and the admission check in `Update.Apply.Materialize`. The npm builder has no such check.

## Goals / Non-Goals

**Goals:**

- Every requirement of the two builder specs has a test that fails when the builder breaks it. Offline installation stays with the smoke runs.
- The tests see the same command lines and files that a real run would.
- Neither builder can report success after a wrong or unverified file.

**Non-Goals:**

- A percentage for its own sake. A branch that only repeats an error message needs no test of its own.
- Restructuring the builders beyond what the fixes need.
- A general PEP 440 or PEP 508 implementation.

## Decisions

### D1. One name normalization, in `Update.Uv.Pack`

Four modules each have a copy that maps `_` to `-` and lowers case. One exported `normalizeName` replaces them. It follows the Python packaging rule: every run of `-`, `_` and `.` becomes one `-`, in lower case. `requirementName` already lives there, and the pdm modules already import it. `sdistRequires` in `Update.Pdm.Pack` is keyed by the normalized name, because the walk looks it up that way.

Alternative: a new module for Python names. It would hold one function and extend `exposed-modules`.

### D2. The uv lock model follows what uv writes

- The version is optional for an entry from a local source, and still required for one from a package index.
- The URL and the hash of a file are both optional while parsing. Packing requires them for the files that it selects.
- Sources are package index, git, directory, archive path, direct URL and editable. A source of any other form, such as the `virtual` project itself, still parses. The `rev` key is gone, because uv puts the commit into the URL.

The lock is parsed during planning, where nobody knows yet what will be selected. A form that only matters when it is selected must therefore not make the whole package unplannable.

### D3. The freeze output decides what is packed, and refusals come first

`freezeNames` becomes a parser that returns one entry per line: a name and version, a name with a direct reference, or an editable path. Packing then has two steps, both before the first download:

1. Refuse every direct reference and every editable path, and every pinned entry whose lock entry has no download URL (a local index). One error lists them all, for example `uv dependencies from outside a package index cannot be packed: tool comes from git (https://…), file:///work/libs/member is an editable install`. The kind comes from the lock entry, or from the line itself when there is none.
2. Look up the rest by normalized name and version.

`packGit`, `namesOf`, `isGit`, `isPath`, `isEditable`, `namesWithSdist` and the `git/` entry of the archive go away. The project itself never appears in the output, because the sync passes `--no-install-project`.

Alternatives: refusing during planning needs a second uv command there, and it would stop planning for older versions that can still be packed. Refusing any lock that contains such an entry would also refuse one that is never installed.

### D4. Hashes are checked right after the download, by shared code

`verifyFileHash` moves from `Update.Pdm.Pack` to `Update.Assets.Hash`, next to `hashFile`. It takes the path of the file and the recorded hash, and its error names the file. The uv builder calls it after `wget` and before it unpacks anything, because `cargo vendor` and the repack change the file afterwards. A backend file that is already staged was verified when it was staged.

For backends, the lookup script prints the URL on one line and `digests.sha256` on the next, from the same response. The lookup fails when either is missing.

Alternative: replace the script with `wget` and the JSON parser of the pdm builder. That is a good cleanup, but it changes a spec requirement about the script, so it is left alone.

### D5. pdm: the dry run is the authority

- `platformOnlyNames` and its helpers are deleted. pdm has already applied the markers for the interpreter that `pdm use` selected.
- `parseVersionFiles` keeps yanked files. It is only used for files that the lock names. `parseProjectOffers` still drops them.
- Only a final release can be chosen as a backend: digits and dots, with an optional `.postN`. `finalVersion` replaces `verKey` as the sort key. It has no value for any other version, and it orders post-releases by their number. When only pre-releases exist, packing fails and names the backend.

### D6. A small helper stops at the first failure

`fetchSets`, `requirementSets` and `growRequires` run `mapM` and then look for a failure. They change to a traversal in `ExceptT`, from `transformers`, which the package already uses. The other loops already stop.

### D7. Free space is read through the operations

Each of the six operations records with a check gets a field that reads free bytes, and `checkPostCloneForClass` takes that reader as an argument. The `mk…Ops` functions fill it with `getFreeBytes`, so their signatures stay the same and tests override one field. `ApplyEnv` gets the same field for the admission check. `Update.Spine` fills it from the disk probe that it already gets for the run, so one injected probe controls both checks. `withFullPathMaterializeSession` copies it into the operations that it rebuilds for the container, so that a test can also control that path.

The test support module offers one reader that always reports plenty of space. A record literal with a missing field fails the release build, so no fake can be forgotten.

Alternatives: injecting it only into uv and pdm leaves the suite dependent on a roomy temp filesystem. A huge sparse file in the fake clone could test the refusal, but not the opposite.

### D8. Helpers and fields that production does not use are deleted

These go, with their tests: `acceptFrozenSync`, `packRunsUvLock`, `windowsOnlyNames`, `nameKeptDespiteWindowsMarker`, `parseSelectingSdists`, `spCargoVendor` and the matching argument of `packSdists`. Deleting them leaves the dependency edges of the uv lock (`UvEdge`, `upDependencies`, `upDevDependencies`) and `ppDependencies` of the pdm lock unread, so those go too. `parseUvLockFile` and `parsePdmLockFile` are also only used by tests and go for the same reason.

The requirements that these tests stood for are tested on the builder: the exact `uv sync` command line, a command log without `uv lock`, and the files in the archive.

### D9. Builder tests fake the tools and run real `tar`

New modules `Test.UvBuilder` and `Test.PdmBuilder`, in the Unit group next to the other builder tests. `Test.Uv` and `Test.Pdm` keep the pure tests.

- One fake runner answers git, uv, pdm, python, wget and cargo from a table, and records every command. A command that is not in the table fails the test.
- `tar` and `xz` run for real, so a test can list and read the finished archive. The crate packing tests already do this.
- Sdists are made during the test, so their hashes are not those of the captured lock. A helper puts the hash of the generated file into the captured lock and changes nothing else.
- Operations are faked directly only for failures that a runner cannot cause, such as a pack step that reports success without writing a file.
- `productionProbeUvSync` takes the runner as an argument, and `Update.Deps.Plan` passes the timed production runner.

Every success test compares the full command log, the archive members and the progress order. Every failure test checks the error, that the log ends at the failed step, and that no archive path is returned.

| Case | uv | pdm |
|------|----|-----|
| Success | Real lock, offline backends in two rounds, lock subdirectory | Real lock with the `coverage` sdist, lock subdirectory |
| Each external step fails | clone, sync, freeze, sdist download, unpack, `cargo vendor`, repack, `uv venv`, dry run, URL lookup, backend download, pack | clone, `pdm use`, dry run, PyPI download, file download, unpack, pack |
| Bad data | hash mismatch for a locked and a backend sdist, no hash in the lookup, no sdist for a selected package, several top-level `pyproject.toml` files | hash mismatch, unreadable JSON, file missing from PyPI, no project name, "nothing to do" output |
| Selection | forked name, installed version not in the lock, each refused kind, an unselected git entry | direct dependency with Windows-only edges, yanked locked file, yanked backend, pre-release backend, dotted name |
| Closure | Rust sdist with and without `vendor/`, no `[build-system]` table, backend already present, eight rounds and a ninth | an sdist that adds build requirements, backend in the lock, the round limit |
| Limits | too little free space after the clone | too little free space after the clone, the guard on pdm arguments |

The probe is tested for its order, the first success, a missing interpreter, a failed clone and a missing project directory.

### D10. Fixtures are captured, and their notes stay with them

The files under this change's `fixtures/` move to `test/fixtures/` with their README. `rev2Doc` and the other hand-written uv and pdm locks in the tests are replaced wherever a captured file has the same form. A hand-written document stays only for input that no tool writes, such as a broken lock.

The notes list what was trimmed. Capturing the uv files again needs no internet access: a package index on 127.0.0.1 is enough.

### D11. The other five modules

| Module | Tests |
|--------|-------|
| `Update.GitHubToken` | First store and `--force` on a real config file: envelope, mode 0600, comments kept. Classic token, failed probe, passwords that differ, failed wrap: the file stays as it was. HTTP 403 and an unexpected status |
| `Smoke.Ceilings` | Rust with both providers, Node.js, Sbcl, neither Rust provider, and a read error that is not a missing directory |
| `Update.Manifest.Dist` | Duplicate records that agree and that conflict, the exact size, a bad size, a SHA512 that is not hexadecimal |
| `Update.Gate.Staging` | Copy when linking fails, a failed copy, two files with one name, a directory that cannot be created |
| `Update.SshAgent` | The runner-backed operations and the key resolution that uses them: git's ssh command, `ssh -G`, `ssh-keygen`, `ssh-add -l`, `kill`, each with success, failure and unreadable output |

Linking fails for certain when the source does not exist, so the staging test passes a copy function that writes the file itself. The tests reach private functions through the exported ones, and nothing is exported for a test alone.

### D12. Order of work

The free-space readers and the shared helpers come first, because every builder test uses them. Then uv, pdm, the plan and materialize paths, and the small modules. Each group lands its own tests. The floors change last, in one step, with the values that the gate suggests.

### D13. Each builder is broken on purpose

Each edit below must make at least one test fail. It is reverted before the next one.

| Builder | Edits |
|---------|-------|
| uv | skip the hash check; look up by name only; skip `-e` lines; keep downloading after a failed backend |
| pdm | skip the hash check; drop Windows-only names again; allow pre-releases; drop yanked locked files |

## Risks / Trade-offs

- [uv prints a version that is spelled differently in the lock, and packing refuses a good package] → All 32 pins of the real package match. Such a failure is loud and names both sides.
- [The fakes drift from the real tools] → The answers come from captured output with a recorded version, and the smoke gate still installs every archive before it is published.
- [The lookup script itself only runs against a fake in the suite] → Task 3.5 runs it once against a captured PyPI response.
- [PyPI has no SHA-256 for some old file] → Packing fails and names the file. pdm packing already relies on the same field.
- [Deleting the pdm filter packs a file that is not needed] → pdm would have installed that file, so the offline install needs it.
- [The change is large] → The user chose one change. The task groups can be reviewed on their own.
- [Coverage lands just above a floor] → The gate suggests a value at least 0.1 points below the measurement, and the measured noise is 0.035 points at most.

## Known gaps

Not fixed here, and not affecting either package today:

- An ebuild in the Gentoo tree that cannot be read ends a runtime lookup with an exception (fault 14). `Update.Runtime.Ceilings` could read those files as it reads the overlay's.
- pdm ignores version limits and markers on build backends. A requirement such as `setuptools<81` packs the newest version, and the offline build then fails in the smoke run.
- pdm refuses a backend that has only an sdist.
- `classifyPyprojectBuild` does not recognize `[ build-system ]` with spaces, or an inline table. It agreed with Python's TOML parser on all 92 packed sdists.
- A pdm lock with static URLs has `url` instead of `file`, and the parser rejects it.
- A Rust sdist that has its `Cargo.toml` only in a subdirectory is not vendored. The only packed one is `setuptools_rust`, where those are examples.
- The backend lookup of the uv builder could use the JSON parser of the pdm builder (D4).

## For the property test session

In order of value:

1. `classifyPyprojectBuild`, compared with the TOML parser on generated documents.
2. The freeze parser: every line gives exactly one entry, and none is dropped silently.
3. `parsePdmDryRun` and `stripRich`, on output with and without styling.
4. `parseRequiresPython` with `slotSatisfies`, and the version order of `finalVersion`.
5. `normalizeName` and `requirementName`: applying them twice changes nothing.
6. The `Update.Manifest.Dist` parsers with `removeDistRecords`, and `parseSshDashG`.
