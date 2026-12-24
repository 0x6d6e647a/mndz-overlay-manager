# Design

## Context

See proposal.md for the motivation. The C files hold eight functions:

| File | Functions | Used by |
|------|-----------|---------|
| `cbits/ioprio.c` | get and set nice, get and set I/O priority, thread id | `Process.Priority.Apply`, at startup |
| `cbits/rusage.c` | `getrusage`, page size | `Metrics.Recorder`, twice per run; `Metrics.Sampler`, once |
| `cbits/terminal.c` | terminal size of standard error | `CLI.Progress`, on every panel redraw |

No earlier design weighed C against Haskell for these files. The recorded reasons are that the `unix` package has no `getrusage`, that a variadic function should not be called through a plain import, and that -1 is a valid nice value, so the result and the error code must be told apart. The one recorded comparison, for `src/Update/DiskSpace/StatVfs.hsc`, chose `.hsc` over C.

### Evidence

A scratch copy with all three C files replaced, and with the `prctl` and `ioctl` bindings converted, was built and compared with the original:

| Measure | C | Haskell |
|---------|---|---------|
| Clean release build of the library, two runs each | 85.7 s, 86.8 s | 85.7 s, 84.5 s |
| Peak memory of that build | 1173 MB, 1171 MB | 1174 MB, 1118 MB |
| `--help` | 3 ms, 4.9 M instructions | the same |
| Time per call | 10 to 241 ns | as fast or faster for every call |

- Its 294 priority, metrics, progress, GPG, SSH and hangup tests passed, and so did ormolu, hlint, Stan, weeder and `scripts/test-progress-terminal`. The full `just check` was not run on it.
- Each new call returned the same values and the same errors as its C version.
- `FileLock.hs` with header constants compiles and passes hlint and ormolu. The I/O priority encoding built from header constants gives the same numbers as the current one. Neither has run under the test suite.

Facts about the bindings, from the same spikes with GHC 9.10.3:

| Fact | Consequence |
|------|-------------|
| `capi "header.h value NAME"` is a safe call by default, about 600 instructions per use | Every constant import says `unsafe` |
| `capi` rejects a wrong number of arguments, an unknown name and an unknown constant | Those mistakes fail every build; a plain `ccall` import accepts them |
| `capi` accepts an integer of the wrong width | Tests check the values |
| A `value` import takes a name, not an expression such as `offsetof(…)` | Struct layouts need `.hsc` |
| ormolu cannot parse `.hsc`, and hlint on the generated Haskell reports the generator's own code | `.hsc` modules stay small |

## Goals / Non-Goals

**Goals:**

- The same behavior, errors and recorded values as before, apart from the ppc64le terminal lookup.
- One rule for choosing a binding, with no exception left in the code to copy.

**Non-Goals:**

- Moving every binding into one module.
- Changing when priorities are applied, when metrics are sampled, or how the panel is drawn.
- Rewriting `StatVfs.hsc` or the plain `wcwidth` import, which already follow the rule.

## Decisions

### D1. Choose the binding by what is on the C side

| C side | Binding | Here |
|--------|---------|------|
| Function with fixed arguments | `ccall` | `getpagesize`, `gettid`, `getpriority`, `setpriority`, `getrusage`, `flock` |
| Variadic function | `capi` | `syscall` for `ioprio_get` and `ioprio_set`, `prctl`, `ioctl` |
| Constant | `capi` with `value` | see the list below |
| Struct | `.hsc`, bindings only | `struct rusage`, `struct winsize` |

Constants that move to header imports:

- `src/Process/Priority/Apply.hs`: `SYS_ioprio_get`, `SYS_ioprio_set`, `PRIO_PROCESS`, `IOPRIO_WHO_PROCESS`, `IOPRIO_CLASS_SHIFT`, `IOPRIO_CLASS_RT`, `IOPRIO_CLASS_BE` and `IOPRIO_CLASS_IDLE`.
- `src/Update/GpgAgent.hs`: `PR_SET_PDEATHSIG` and `TIOCGDEV`.
- `src/Update/SshAgent.hs`: `PR_SET_PDEATHSIG`.
- `src/Update/FileLock.hs`: `LOCK_SH`, `LOCK_EX`, `LOCK_NB` and `LOCK_UN`.

`RUSAGE_SELF`, `RUSAGE_CHILDREN` and `TIOCGWINSZ` are used only inside the two `.hsc` modules, which take them from the headers with `#{const NAME}`.

Only `TIOCGDEV` is wrong today: it is `0x80045432` on amd64 and arm64 but `0x40045432` on ppc64le. The others are the same on every Linux architecture. They move so that the rule has no exceptions, because C spread through this code by copying the nearest example.

Calls that return at once are `unsafe`. `flock` stays `ccall interruptible`, because it can block for a long time.

### D2. Two `.hsc` modules next to the code that uses them

```haskell
-- Metrics.Rusage
data RusageWho = RusageSelf | RusageChildren
data Rusage = Rusage {ruUserMicros, ruSystemMicros, ruMaxRssKiB :: Int64}
getRusage :: RusageWho -> IO (Maybe Rusage)

-- CLI.TerminalSize
windowSize :: Fd -> IO (Maybe (Int, Int)) -- rows, columns
```

- `getRusage` returns `Nothing` when the call fails, and the footer then records `null`, as before.
- `windowSize` returns `Nothing` when the descriptor is not a terminal or reports zero rows or columns, as before. It takes a descriptor so that a test can pass its own terminal. `CLI.Progress` passes standard error.
- Both modules join `exposed-modules`, because the test suite imports them (D4).

Alternatives:

- One module for every C call would put more code out of reach of hlint and ormolu, and would tie metrics, priority and signing together.
- The `terminal-size` package uses the same two techniques. It would add a dependency to save about 30 lines.
- Offsets typed into a `.hs` file would be linted, but that is what `StatVfs.hsc` replaced.

### D3. Read the error code in Haskell

`getPriority` clears `errno`, calls `getpriority`, and reads `errno` only when the result is -1. The other calls read `errno` after a failure. This is safe with green threads, because GHC's runtime saves `errno` for each Haskell thread.

`decodeIoprio` and `encodeIoprio` keep their types. `decodeIoprio` compares with the imported class numbers in guards, since a pattern cannot match an imported constant.

### D4. Test values, not just presence

- **CPU time.** Read `getProcessTimes` before and after `getRusage`. Each `getRusage` value must lie between the two, within one clock tick. This is checked for user and system time, for the process and for its children, after the test has used some CPU time and waited for a child. In a spike with busy threads, tens of thousands of comparisons never missed by more than one tick.
- **Peak memory.** The value must be at least half of `VmHWM` in `/proc/self/status`. An equality check would fail at random: the kernel's two counters differed by up to 1.1 MB, and a process keeps the peak of the program it replaced at `exec`, so a parent of 400 MB raises the value to 400 MB. The bound still catches a wrong unit or an empty field.
- **Terminal size.** Open a pseudo-terminal, set it to 41 rows and 133 columns with `stty`, and expect `(41, 133)`. A new pseudo-terminal, which has no size, and `/dev/null` both give `Nothing`.
- **I/O priority encoding.** The round-trip test cannot notice two swapped classes, so add the expected numbers: real-time 4 is 8196, best-effort 4 is 16388, idle is 24576.

The existing tests already make the real priority calls, find a pseudo-terminal through `TIOCGDEV`, stop agents through `prctl`, and contend for real file locks.

### D5. Remove `cbits/` everywhere, and write the rule down

`c-sources`, the `cbits/` entry and comment in `.config/hk.pkl`, and both mentions in `CONTRIBUTING.md` go. The rule from D1 becomes a short section of `CONTRIBUTING.md`, with the statement that the repository has no C sources.

Leaving `cbits/` out of the gate inputs has one trap. If someone adds a C file there again, editing it would not rerun the gate. The rule therefore says to add the directory to the inputs. A gate step that rejects tracked C files was considered and left out: a C file also needs a `c-sources` entry in the `.cabal` file, which is easy to see in review.

## Risks / Trade-offs

- [A binding declares an integer of the wrong width, which no compiler check reports] → D4 checks the values, and the signatures follow the ones in the measured spike.
- [About 80 lines in `.hsc` files are not linted or formatted] → They hold bindings only. Stan and weeder still cover them.
- [Kernel headers too old to have `linux/ioprio.h`] → The build stops and names the missing header. The file comes from the same package as the headers glibc needs.
- [GHC does not rebuild a module when a system header changes] → The constants are part of the kernel's stable interface, so their values do not change for a given architecture.
- [ppc64le stays untested] → The constant comes from that platform's own header, which removes the known fault but does not prove the lookup works there.

## Migration Plan

1. Replace one C file at a time. Each step removes its file from `c-sources` and leaves a tree that builds and passes its tests.
2. Convert the remaining constants.
3. Remove `cbits/` from the gate inputs and the documents, and add the rule.

To roll back, revert the commit. No stored data or configuration depends on it.
