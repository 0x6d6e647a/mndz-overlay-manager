# Design

## Context

See `proposal.md` for the reason. The current state that matters here:

- `bunInstallCache` in `src/Update/Bun/Cache.hs` runs a plain `bun install` for `InstallTree`, so Bun picks the packages of the building machine and of every workspace folder. `BunCache` (ralph-tui) already passes `--os linux --cpu '*'`.
- `guardOpencodeCompileLayout` in `src/Update/Apply/Materialize.hs` reads the compile folder from the donor ebuild's `cd` and checks it in the clone. It runs after the archive is packed.
- The materialize image has the newest `bun-bin`, 1.5.0 on 2026-12-28. The ebuild builds with the exact version that opencode pins, 1.4.4 for 2.6.7.
- The temp estimate for npm and Bun is four times the previous archive plus 256 MiB.

Measured on 2026-12-28 with opencode 2.6.7:

| Packages | Archive | amd64 build | arm64 build, emulated |
|----------|---------|-------------|-----------------------|
| amd64, whole repository (published) | 577,193,088 bytes | works | fails |
| both, whole repository | about 889 MB | works | works |
| both, root and `packages/cli` | 376,274,560 bytes | works | works |

- On amd64, opencode's CLI tests give the same result with the published and the smaller package set: 506 pass, and the same 13 fail in a container without network.
- Installing with Bun 1.5.0 and building with 1.4.4 gives byte-identical programs to using 1.4.4 for both.
- The arm64 program printed its version and completions, found a file through `rg`, listed its models and drew its start screen under emulation. That was the program built from the whole repository's packages. Of the smaller set, only the version was run.

## Goals / Non-Goals

**Goals:**

- One place decides the compile folder: the ebuild.
- The check needs no emulation and no second image.
- The check cannot outlive its purpose unnoticed.

**Non-Goals:**

- A general list of architectures per archive. opencode is the only `InstallTree` package.
- Deriving the check's build options from the ebuild.

## Decisions

### D1. Install for two CPUs, not for all

`InstallTree` installs with `--os linux --cpu x64 --cpu arm64`. opencode's build script knows only these two CPUs on Linux.

*Alternative:* `--cpu '*'` as for `BunCache`. It adds packages for arm, ppc64 and s390x that no build can use, 283 MB unpacked.

### D2. Limit the install to the compile folder

The install also gets `--filter ./ --filter ./<compile folder>`. The folder comes from `parseSrcCompileCd` of the donor ebuild, so the ebuild and the archive cannot name different folders. Bun follows dependencies into other workspace folders by itself. The root is included because the build script uses packages of the root and because peer dependencies then resolve as in a full install. Upstream's own Nix package limits its install in the same way, so upstream notices when this stops working.

The existing guard moves in front of the install and hands over the folder. Its errors stay the same, and a missing folder is now reported before the download.

*Alternative:* a fixed `packages/cli` in the manager. It would break silently when upstream moves the CLI again, as it did from `packages/opencode`.

### D3. Build the arm64 program in the materialize container

After the install, the manager runs opencode's build script in the compile folder:

```text
OPENCODE_TARGET=linux-arm64 OPENCODE_VERSION=<PV> OPENCODE_CHANNEL=prod
OPENCODE_DISABLE_MODELS_FETCH=1 NODE_OPTIONS=--max-old-space-size=4096
BUN_INSTALL_CACHE_DIR=<unit work>/bun-cache
bun --bun ./script/build.ts --skip-install --skip-ripgrep --skip-web-ui --outdir=<unit work>/arm64-check
```

It then requires an executable for AArch64 under the output folder, by its ELF header. This also catches an upstream script that ignores `OPENCODE_TARGET` or renames it. The output folder is deleted before packing. The packing step only takes `node_modules` folders, and a comparison of 56,887 entries showed that the build changes none of them.

Bun downloads its own arm64 program, about 77 MB, from the npm registry into the unit's cache folder. It is used for this check only and is never published.

The build is part of the `bun install` progress step with its own status text, so the step totals stay as they are.

*Alternatives:*

- Compare the names of the amd64 and arm64 packages. `@napi-rs/lzma-linux-x64-gnu` has no arm64 partner, yet the build works, so this would need a list of exceptions.
- Build in the smoke container with the pinned Bun. That is closer to the ebuild, but it needs Bun's arm64 program there without network, and it finds the fault only after packing.
- Emulate arm64. The build alone took more than six minutes, and that is the job of the arm64 smoke tests.

### D4. Remove the check when arm64 smoke tests exist

`Smoke.Type` gets a function that says for each smoke type whether it tests arm64 on an amd64 host. It names every type, so a new type without an answer is a compiler warning, and the release build fails on warnings. A test fails when any type answers yes while the check exists, and its message names what to remove: the check, this function, the test, and the two requirements.

If arm64 smoke tests are built without a new smoke type, the test cannot see them. The requirement in `update-smoke-gate` stands next to "Gates cover every smoke type", which such a change has to edit.

*Alternative:* the check switches itself off. That leaves dead code behind.

### D5. A space class of its own

At its peak the unit needs 2,614 MiB for the clone, the packages and Bun's arm64 program, plus 359 MiB for the archive. The output of the arm64 build (262 MiB) is gone by then. Four times 376,274,560 bytes plus the margin is 1,691 MiB, about 1.3 GiB too low.

`src/Update/DiskSpace.hs` gets a class for `InstallTree` packages with factor 9 and a floor of 3 GiB, chosen per package like the class for the craft apps' git crates. The estimate for the next version is then about 3.4 GiB. The check after the clone uses the same class.

For the first rebuild the previous archive still has 577 MB, so the estimate is about 5.1 GiB. That is more than needed, once.

## Risks / Trade-offs

- **The image moves to a Bun that opencode refuses.** Its build script accepts only versions compatible with its pin (`^1.4.4`). If the image has Bun 2 while opencode still pins 1.x, the check fails although the package is fine. → The error includes the script's message, which names both versions. This blocks updates of opencode until upstream moves or the check is changed.
- **A package that the build needs is in neither the root nor the compile folder.** → The gate builds the ebuild on amd64 without network, and the check builds arm64. Both fail before anything is published.
- **The web UI returns.** Its bundle needs packages of other folders. → The gate fails for an ebuild that enables it by default. The change that restores the flag has to extend the filter.
- **The npm registry fails while Bun downloads its arm64 program.** → The unit fails like any failed install, and the next run tries again.
- **The arm64 program builds but does not run.** → Out of reach until arm64 smoke tests exist. The first publication is tested by hand under emulation.

## Migration Plan

1. Land the manager change and pass `just check`.
2. The operator runs `rebuild` for opencode. It publishes 2.6.7 as `-r2` with a new release. If upstream has released a newer version by then, `update` publishes that instead.
3. Test the published archive in an emulated arm64 container.

To go back, revert the manager change and run `rebuild` again. The release `opencode-2.6.7-r1` stays available.
