# Design

## Context

See proposal.md for motivation. Current state:

- **Native smoke image.** `Smoke.Recipe` renders one Dockerfile from a pinned stage3. It has BuildKit cache ids `mndz-smoke-build-{binhost,distfiles,binpkgs}` and an sccache build stage. `Smoke.Image` keeps a JSON sidecar and rebuilds on identity, digest or sccache-version change.
- **Runs.** `Smoke.Container.performRun` creates one container per run with `SYS_ADMIN`, mounts the tree snapshot, the overlay, `mndz-smoke-binpkgs`, `mndz-smoke-distfiles` and the per-package compile cache. It then runs a setup script, the dependencies emerge, the package emerge, extra atoms, and checks as user `smoke`.
- **Checks.** Checks are Haskell values in `Smoke.Definitions` and use absolute paths (`/usr/bin/...`, `/opt/...`).
- **Gates.** `Update.Gate` schedules gates and calls the same run machinery with a unit snapshot and a fetch shim.

The prefix-specific evidence comes from the spike of 2026-12-02/03. Its patches, harness scripts and ccache results are kept in `spike/` inside this change.

**Upstream state.**
- `bootstrap-prefix.sh` has been broken for Linux RAP on every host since commit 39d92c2 (2026-11-08) and ef64407 (2026-11-15).
- The spike validated **ef64407**, whose script sha256 is `06875ba79bb124f27bc69210397d1b9b0163fe3903b71540a97f4c228b444163`, with patches 0001–0007. The patched script's sha256 is `79edfd0f…`.
- The current head, f27d934 (2026-12-01), only adds `--without-posix-acls` for hosts with acl 2.4.0. CentOS 7 ships acl 2.2.51. The 0001–0007 series applies to it unchanged.

**Spike measurements** (8 cores, plain CentOS gcc 4.8.5, patches 0001–0007):

| Run | Stage 1 | Stage 2 | Stage 3 | Total |
|---|---|---|---|---|
| No ccache, run 1 | 8m20s | 1h18m37s | 2h22m39s | 3h49m36s |
| No ccache, run 2 | 8m21s | 1h19m47s | 2h30m17s | 3h58m29s |
| devtoolset-11, no ccache | 4m42s | 54m45s | 2h28m44s | 3h28m15s |
| ccache cold | 10m24s | 1h23m09s | 2h34m51s | 4h08m28s |
| ccache warm (99.86% hits) | 6m05s | 1h16m40s | 1h37m50s | 3h00m39s |

- Every run produced the same prefix: 306 emerges, 256 packages, about 3.0 GB, glibc 2.43 and gcc 16.2.1 on a glibc 2.17 host. It passed the C++ hello-world check. The ccache size was 1.7 GB.
- The warm run's floor is gcc's own three-stage bootstrap, which ccache cannot cache: the stage-2 gcc takes about 70 minutes and the final gcc about 44 minutes.
- `vault.centos.org` started returning HTTP 403 for every `*.sqlite.bz2` around 2026-12-02 17:07Z. `archive.kernel.org/centos-vault/7.9.2009` serves byte-identical repodata.
- EPEL 7 is archived at `archive.fedoraproject.org/pub/archive/epel/7`.

## Goals / Non-Goals

**Goals:**
- One run pipeline, parameterised by smoke type, rather than a parallel prefix implementation.
- A reproducible prefix bootstrap: pinned and hashed script, local patch series, and an identity that only changes deliberately.
- Keep prefix image rebuilds rare and cheap: the bootstrap only on identity change, a cheap refresh layer for tree drift, and caches across bootstraps.
- Keep the smoke host faithful: the final image is a stock CentOS 7 plus the prefix and the tools the runs need.

**Non-Goals:**
- Splitting `Smoke.Container` into separate modules for each type beyond what the parameterisation needs.
- Sharing BuildKit caches between the native and prefix images.
- A general framework for host distributions other than CentOS 7.

## Decisions

### D1. A `SmokeType` threaded through planning, runs and reporting
Add `data SmokeType = Native | Prefix`.
- `Smoke.Plan` stays type-agnostic. `Smoke.Run` expands each `PlannedItem` into one run per selected type, ordered native then prefix.
- The type selects the image ref, binpkg volume, compile cache volume, exec user, environment wrapper and path resolver.
- `resultLine` inserts the `[native]`/`[prefix]` label.

*Alternative:* a separate `Smoke.Prefix.*` run pipeline. Rejected, because it would duplicate snapshot, overlay, fetch shim and lane logic that must stay identical (Q1, Q10, Q11 in the decision record).

**Standalone `smoke` vs `update` ordering.** In standalone `smoke`, the prefix run of an ebuild and lane runs even when its native run failed, because the operator wants both results ("a failed run does not stop the command"). In a gate, a prefix run starts only after its native run passed (Q8 A). This is a deliberate asymmetry, recorded here because the decision record only settled the gate.

### D2. Prefix image = bootstrap image + refresh image, two tags, one sidecar
The bootstrap takes hours, and BuildKit's cache can be pruned by anyone. So the bootstrap result is its own tagged image, `mndz-overlay-manager/smoke-prefix-bootstrap:local`, and the refresh recipe builds `FROM` it into `mndz-overlay-manager/smoke-prefix:local`. One sidecar, `smoke/prefix-image.json`, records both: ids, identities, times, the toolchain key and the stale-pin state.

**Rebuild triggers:**
- *Bootstrap:* missing image, bootstrap identity change, or `--reset-prefix-image` (Q4.2 A).
- *Refresh:* a bootstrap rebuild, `smoke-image-refresh-interval` passing (Q4.1 A), refresh generator change, or overlay sccache version change.
- A failed refresh keeps both previous images and suggests the reset.

**Bootstrap identity:**
- the prefix generator id;
- the centos:7 digest;
- the pinned commit and script sha256;
- the hash of the patch series;
- the static ccache pin.

It does not include the managed tree commit. The tree is bound in for stage 3, so a bootstrap uses whatever tree commit is current at that moment. That is acceptable because the refresh layer re-syncs anyway. The prefix owner's uid is folded into the generator id (`…-bootstrap-1:uid=<uid>`), because the owner is created with it.

*Implementation finding (tree):* `bootstrap-prefix.sh` skips its snapshot download only when `${PORTDIR}/.unpacked` exists, but stage 3 then always runs `emerge --sync` (it skips the sync only for a tree *without* `.unpacked` whose `metadata/timestamp` is under a day old). Without an extra patch, the bootstrap driver therefore copies the bound managed tree (without `.git`) into `${EPREFIX}/var/db/repos/gentoo` with `.unpacked`, runs the bootstrap with `STOP_BOOTSTRAP_AFTER=stage2`, removes `.unpacked` and writes a fresh `metadata/timestamp`, and resumes for stage 3 (the stages resume from their `.stageN-finished` markers). Afterwards the copy is dropped, `repos.conf` points at `/var/db/repos/gentoo` (bound by the refresh build and mounted in runs), and `make.profile` is set explicitly to the `kernel-3.2+` profile there.

*Implementation finding (build log):* BuildKit clips each step's log at 2 MiB, which a bootstrap exceeds within minutes. The bootstrap and refresh drivers append the full output to a log file inside the step and pass on only progress lines (`* `, `!!! `, `>>> Emerging`) and their own `mndz:` stage markers; a failure prints the last 150 lines of the log. The program polls the build log for the stage markers as progress.

*Implementation finding (build caches):* `--reset-prefix-image` builds the bootstrap with `--no-cache`, since otherwise BuildKit reuses the cached bootstrap layers. A cache mount with `uid=` is keyed on a scratch layer that `--no-cache` rebuilds, so on a reset such a mount starts empty: the ccache and binpkg caches would be lost exactly when they matter. This was verified with a marker file on Docker's BuildKit v0.34. The bootstrap's cache mounts therefore omit `uid=`, and the root driver runs `chown -R` on them for the owner before the bootstrap starts.

*Alternatives:* a single image tag that relies on BuildKit layer caching. Rejected: a `docker builder prune` would silently cost about 4 hours. A max-age bootstrap trigger was rejected in Q4.2.

### D3. Base, mirrors and host toolchain
- **Base:** `centos:7`, pinned by digest per architecture. CentOS 7 is frozen, so there is no base freshness check; a new digest only arrives through a generator change. The platform manifest digests (amd64, arm64v8, ppc64le) are taken from Docker Hub's `centos:7` manifest list and embedded in `data/prefix/centos7.digests`, so ensure needs no registry request.
- **Repositories:** yum repos are rewritten to several `baseurl=` entries per repo: archive.kernel.org, vault.centos.org, and one further vault mirror (Q17 A). EPEL 7 is archived in the same way. `gpgcheck` stays on, with the CentOS/EPEL keys shipped in the image. The spike used `gpgcheck=0`; the implementation must verify that the archived repodata validates with the keys. If it doesn't, record why in this design.
- **Host compiler:** plain `gcc gcc-c++` (Q5 A), the bootstrap's designed old-host path. It builds gcc 5.5 in stage 1.

### D4. Pinned script and patches as embedded data
- The pin is stored in a small data file under `data/prefix/`: commit, sha256, and the upstream raw URL template. Patches go in `data/prefix/patches/NNNN-*.patch`. Both are embedded at compile time and added to the build context.
- **Initial pin:** ef64407 with patches 0001–0007, plus the new 0008 (D6). That is the combination the spike validated. Moving to f27d934 is the first bump, done through the bump process (D10). The bump also gives it its first real run.
- Each patch keeps a header that states its root cause. The bump review (Q15.6 A) depends on these headers.

**Patch series (copied from the spike to `spike/patches/`):**

| # | Fixes | Root cause |
|---|---|---|
| 0001 | stage-2 libdir symlinks | the stage split left stage 2 without `lib64` links |
| 0002 | stage-2 ldwrapper uses the real stage-2 `ld` | the stage-1 wrapper only searches stage 1's EPREFIX |
| 0003 + 0006 | stage-2 gcc `--with-sysroot=/usr/.. --with-build-sysroot=/` | stage 2 has no libc headers. `/` breaks the g++ include dir, because gcc strips a regex-matched sysroot |
| 0004 | host `ld.so` link in STAGE2_ROOT | the eclass prefixifies the dynamic linker |
| 0005 | carry `99host` env.d into stage 3 | the host PATH was lost after the split |
| 0007 | `dev-build/make` early in stage 3 | the host make can't load libperl's preloaded `libcrypt.so.2` |
| 0008 (new) | `buildpkg`/`usepkg` only in stage 3's final `@system` and `@world` passes | Q6.2 A, widened from `@world` alone after 8.1 (see D6). Narrows upstream's hook at about line 2385, which enables `buildpkg` for all of stage 3 when `STOP_BOOTSTRAP_AFTER=stage3` |

### D5. ccache during the bootstrap, with no residue
- **Builder stage** (`FROM centos:7`): install `glibc-static` and build ccache 3.7.12 from the pinned tarball (sha256 `a02f4e8360dc6618bc494ca35b0ae21cea080f804a4898eab1ad3fcd108eb400`) with `--with-bundled-zlib LDFLAGS=-static`, then assert that the binary is static. It must be static: libperl's `LD_PRELOAD` in stage 3 breaks any host-linked binary (Q19.3 A). The final image gets none of this, so `glibc-static` stays out of it.
- **Bootstrap `RUN`:** in one `RUN`, with the BuildKit cache mount `mndz-smoke-prefix-build-ccache` at `/ccache` (Q19.7 B):
  1. Bind the builder's binary from the builder stage.
  2. Move `/usr/bin/{gcc,g++,c++}` aside and install wrapper scripts that `exec` ccache on the real binaries (Q19.5 D; the bootstrap resets PATH to `/usr/bin:/bin`).
  3. Create the masquerade dirs `${EPREFIX}/usr/lib/ccache/bin` and the stage-2 equivalent, linking to the bound binary.
  4. Run the bootstrap as the prefix owner with `FEATURES=ccache CCACHE_DIR=/ccache CCACHE_COMPILERCHECK=content CCACHE_MAXSIZE=4G CCACHE_UMASK=002`.
  5. On exit, success or failure, restore the real compilers and delete the masquerade dirs (Q19.6 B).
  6. Assert that `rpm -V gcc gcc-c++` is clean.
- **`compiler_check=content` (Q19.4 A):** the spike showed that each stage's compilers rebuild bit-identically, giving 99.86% hits. `mtime` would miss on every stage-2/3 compile.
- **Cache cap:** 4 GiB is more than twice the measured 1.7 GB.

### D6. Binary packages per prefix toolchain
- **Key:** `glibc-<ver>-gcc<major>`, read from the prefix's `var/db/pkg` once its toolchain exists.
- **BuildKit cache:** `mndz-smoke-prefix-build-binpkgs` holds one subdirectory per key.
- **Bootstrap (patch 0008):** after stage 3 installs the final toolchain and before its final `@system` pass, the script computes the key, points `PKGDIR` at that subdirectory, and enables `FEATURES=buildpkg` with `--usepkg` for the `@system` and `@world` passes, so packages come only from the local store and never from a binhost.
  - *Implementation finding:* the first from-scratch bootstrap (8.1) showed that on a fresh prefix, the `--deep --update --changed-use @system` pass builds every package (185, all with the final gcc against the final glibc), and the `--deep --changed-use @world` pass after it emerges nothing. Limited to `@world` as first planned, 0008 stored nothing and a reset reused nothing, so it now covers both passes (user decision, 2026-12-03).
- **Refresh and runs:** the refresh layer uses the same mount. Runs mount the volume `mndz-smoke-prefix-binpkgs` and point `PKGDIR` at its `<key>` subdirectory, which the run's setup creates (a Docker volume subpath must already exist) and prunes around.
- **Durable copy (finding from 8.1, user decision 2026-12-04):**
  - *Problem:* Docker's default builder GC policy evicts BuildKit cache mounts within hours. It keeps 6.5 GiB of build cache in all, and only 488 MiB of cache mounts left idle for 48 hours, while the bootstrap image alone is about 4.4 GB. Both the bootstrap ccache (1.7 GB) and the binpkg store were evicted between two builds about 20 minutes apart. Without a durable copy, every bootstrap runs cold and reuses nothing. An eviction racing a build most likely also explains a one-off `Read-only file system` error on `PKGDIR` in the sccache step.
  - *Host copy:* `<cache>/smoke/prefix/caches/{ccache,binpkgs}` is passed to the bootstrap and refresh builds as the read-only `caches` build context. Each driver seeds the cache mounts from it with `cp -an` before chowning them to the owner.
  - *Export:* after each bootstrap (also after a failed one) and each refresh, a small export recipe copies the mounts into a stage, keyed by a nonce so the copy is never cached. `--output type=local` writes it to a staging directory, and each part (`ccache` only after a bootstrap) replaces the durable copy only when it is non-empty.
  - *Failure:* an export that fails or comes back empty warns and keeps the previous copy.
  - *Refill (finding from 8.2):* a refresh with an unchanged tree is served entirely from BuildKit's layer cache, so its seeding never runs. After an eviction, the export would then copy back an empty mount and warn every time. The export recipe therefore binds `caches` too, and refills a mount from the durable copy only when that mount is entirely empty. A live mount is copied as is, so keys the refresh pruned stay pruned.
- **Pruning:** keep the current key and the most recently used other key (to survive one rollback). Prune at refresh time for the cache, and at run start for the volume.

This recorded assumption fills in Q6.3 A's "with pruning".

### D7. Refresh layer
`FROM smoke-prefix-bootstrap`. It binds the managed tree at `/var/db/repos/gentoo` and points the prefix's `repos.conf` at it. As the prefix owner it runs:
- `emerge --oneshot sys-apps/portage`;
- `emerge -uDN @world`;
- `emerge -n dev-util/ccache sys-process/time`.

A further stage builds sccache inside the prefix from overlay `HEAD` plus the tree, like the native image does (Q13 A), and copies it to `$EPREFIX/opt/mndz-compile/bin/` with the rustc wrapper. The image keeps no tree and no overlay.

### D8. Prefix runs
- **User:** the prefix owner is created with the operator's uid, the same mapping as `checkUidFor` uses for the native check user. Volumes and logs then stay readable for the operator. The check user is a second unprivileged user.
- **Run script:** the setup script runs as root to write `$EPREFIX/etc/portage` configuration and prepare the volumes. Both emerges run as the owner through a prefix-env wrapper, the equivalent of `startprefix` without an interactive shell.
- **Sandboxes:** required FEATURES are `sandbox network-sandbox ipc-sandbox pid-sandbox`. `userpriv` and `usersandbox` are not applicable (Q7 A). The probe runs as the owner in the prefix image.
  - *Implementation finding:* a non-root user in a `SYS_ADMIN` container has no effective capabilities, so Portage's `unshare(CLONE_NEWNET|…)` fails with `EPERM` and Portage silently runs without its namespace sandboxes (it never adds `CLONE_NEWUSER`). Both emerge steps and the probe therefore run as the owner inside a child user namespace that maps the owner to itself (`unshare --user --map-current-user --keep-caps`, from the prefix's util-linux, which the refresh layer installs). Portage then holds `CAP_SYS_ADMIN` only inside that namespace, files keep the owner's uid, and the container's capabilities are unchanged. The bootstrap's own `make.conf` sets `FEATURES="-usersandbox -sandbox"` for RAP, so a run's `make.conf` fragment turns the sandboxes back on, and the refresh layer installs `sys-apps/sandbox`.
- **Check path resolution:** add an `EPREFIX` field to `CheckCtx`, plus a resolver.
  - In prefix runs, an absolute path in `filesExist`, in `argv[0]`, or in a `shell` snippet's command position is prefixed with `$EPREFIX`, and checks run with the prefix's `PATH`.
  - `shell` snippets get `EPREFIX` exported, so complex scripts can use it explicitly.
  - Definitions that embed absolute paths inside shell text must be audited; see the tasks.
- **Check groups:** groups are created on the host system (`groupadd`) when the prefix has none, then the check user joins them. A prefix `acct-group` package does not create system groups.
- **Prefix-unsupported:** a new `SmokeDef` field, `sdPrefix :: PrefixSupport`, either `PrefixSupported` or `PrefixUnsupported Text`. The default is supported (Q3 B). The first set of declarations comes from the first full `smoke --type prefix` run, as a task, each with a reason. That run found no package to declare: its package defects went to a follow-up handoff instead (see task 8.3's measurements below).

### D9. Compile cache per type
- The volume is chosen by type. Cleanup enumerates both volumes and applies one budget across them, LRU across both, so the default `24GiB` stays the operator's total. This is a recorded assumption: Q6 A said "per flavor" but didn't decide the budget.
- The per-package lock covers (type, package), because the two caches are separate. Runs of one package are sequential anyway.

### D10. Stale-pin check and bump harness
- **Stale-pin check.**
  - It reuses `Update.GitHub`'s client and resilience: one `GET /repos/gentoo/prefix/commits?path=scripts/bootstrap-prefix.sh&per_page=1`.
  - It sends the token only when the command already has it, so only during `update` (Q15.3 A).
  - Its interval is `materialize-base-check-interval` (Q15.2 A). The pin is stale when that newest commit differs from the pin and its commit date is 14 days old or more (Q15.4 B).
  - The result is stored in the sidecar, and the warning repeats every ensure while the stored result says stale (Q16 A).
- **`scripts/bump-prefix-bootstrap [commit]`.** This is the productized spike harness. It:
  - fetches the script and pins commit and sha256;
  - reports, for each patch, whether it applies, is already merged (reverse-applies), or conflicts;
  - runs a validation bootstrap in a throwaway container, with the caches on (Q19.1 B);
  - runs the `verify.sh` checks;
  - prints timings.

  Each bump is an OpenSpec change (Q15.5 B), and the agent reviews upstream's diff against each patch's header (Q15.6 A). The patches stay local (Q18 B).

### D11. Architecture support
- **Rule (Q12 A):** an architecture is supported when the managed tree has a `kernel-3.2+` RAP prefix profile for it and an official `centos:7` image exists for it (amd64, arm64v8 and ppc64le exist today). The image check uses the digests embedded from the registry's manifest list (D3); the profile check reads the managed tree.
- **Validated:** only amd64 has a validated bootstrap. A bootstrap failure on another architecture shows up as an ordinary prefix image build failure.
- **Unsupported:** `--type prefix`, `--type all` and `update` fail with an error naming the architecture.

### Measured: from-scratch builds on amd64 (task 8.1, 2026-12-03)

Docker BuildKit v0.34, 8 cores, managed tree of 2026-12-03, pin ef64407 plus 0001–0008.

| Run | Stages 1–2 | Stage 3 (of which final `@system`) | Total |
|-----|-----------|-----------------------------------|-------|
| Recipe built directly, 0008 on `@world` only | 1h42m | 2h40m | 4h22m |
| `smoke --type prefix --reset-prefix-image` (`--no-cache`), 0008 on both final passes | 1h41m | 2h40m (1h39m) | 4h21m |

- Both runs started on a cold ccache. The second one is cold because dropping `uid=` gave its cache mount a new key. The next reset is the first one with a warm ccache and a filled binpkg store.
- The bootstrap start warning now estimates "about 4 to 5 hours on 8 cores".
- Verified in the final `smoke-prefix:local`:
  - `rpm -V gcc gcc-c++` was clean and `glibc-static` was absent.
  - The C++ hello world printed glibc 2.43, with interpreter `/home/prefix/gentoo/lib64/ld-linux-x86-64.so.2`, and also ran as `nobody`.
  - `sccache 0.20.1` was present under `$EPREFIX/opt/mndz-compile/bin`, `/usr/bin/time` was linked to the prefix's GNU time, and the toolchain record was `glibc-2.43-gcc16`.
- *8.2 (refresh only, 2026-12-04):* with the sidecar's refresh time aged past the interval, ensure rebuilt only the refresh image (new id, refresh time updated). The bootstrap id and log were untouched. With an unchanged tree, every refresh step was a BuildKit cache hit, so it took 1m45s including the deno-bin run.
- *Implementation finding (measured checks):* the prefix check user has the operator's uid + 1, so GNU time could not write its file in the bind-mounted metrics directory, which belongs to the operator. A measured prefix check now execs as root with the check user's workdir, and time runs the command through `runuser -u smoke --`. The environment difference does not matter, because prefix checks go through `mndz-prefix-env` (`env -i`). Native runs are unchanged.
- After the second run, the store held 194 packages (278 MB) under `glibc-2.43-gcc16`: the 185 from the `@system` pass, plus 9 from the refresh layer. Neither glibc nor anything else from an earlier stage's toolchain was stored.
- Built into the image build, and passing on both runs: `rpm -V gcc gcc-c++` was clean, `glibc-static` was absent, no ccache masquerade links remained, and the `kernel-3.2+` profile was set.
- *Implementation finding (refresh prune):* the first real refresh failed silently after its last emerge. Its binpkg-prune pipeline (`ls | sed | grep -vx current | …`) runs under `set -euo pipefail`, and `grep -v` exits 1 when it selects nothing, which happens whenever only the current key exists. The prune line is now one shared helper that wraps the grep in `{ grep … || true; }`. A test executes it under `pipefail`, both with only the current key and with older keys.
- *Implementation finding (GNU time):* the first prefix run failed in container setup, because run metrics wrap every `docker exec` in `/usr/bin/time`, which CentOS 7 lacks. The refresh image's final stage now links `/usr/bin/time` to the prefix's GNU time and asserts that it is GNU Time. The next run failed the same way as the check user: `useradd -m` leaves `/home/prefix` at 0700, so no other user could reach anything under EPREFIX. The final stage now sets 0755 on the home and asserts GNU time as `nobody`. The refresh generator id moved to `-refresh-3`, so existing prefix images get both fixes at their next ensure.

### Measured: whole inventory, both types (task 8.3, 2026-12-04)

Run `20261203T185608-0800-4140240.e529`, 9h18m. Native: 80 of 86 runs passed; the 6 failures are the known codex, codex-acp, codex-as-mcp and ralph-tui ~amd64 breakage. Prefix: 11 of 86 runs passed, and the 75 failures had four causes.

- *Implementation finding (shared distfiles, 40 runs):* native Portage writes the volume's metadata files (`.layout.conf.*`, `.mirror-cache.json`) as uid/gid 250. The prefix setup's `chmod 1777` made the volume sticky, so the prefix owner could not rename over them (`EPERM`). Without the sticky bit, prefix Portage, which treats its owner as privileged, copies the replaced file's owner (250), which is unmapped in its sandbox's user namespace (`EINVAL`). The setup now makes the volume `0777` and chowns those top-level dotfiles to the prefix owner. With `--jobs` greater than 1, a concurrent native run can still recreate one as uid 250 between a prefix run's setup and its fetch.
- *Implementation finding (USE flags, 32 runs):* native installs most dependencies from Gentoo's binary packages, which carry flags the plain prefix profile lacks, and never pulls their build dependencies. The prefix builds from source, so the 13 craft apps and grok-bot-bin need `app-text/xmlto text` (for `xdg-utils`), and cargo-outdated, cargo-update, grok-bot-bin and kiro-ide-bin need the GTK stack's flags (`gcr:0 gtk`, `cairo X`, `libglvnd X`, `freetype harfbuzz`). These are added to the definitions' `package.use` lines (user decision, 2026-12-04). Native's binary packages already match them, so native runs are unchanged.
- *Package defects (3 runs):* deno-bin and kiro-cli-bin run their upstream binaries through the host's loader and glibc 2.17 (`GLIBC_2.27` and `GLIBC_2.34` not found). ralph-tui's `dosym /usr/bin/cli.js` points outside EPREFIX. These are overlay defects, not declarations: by user decision (2026-12-04) they are left for a follow-up and recorded in the wiki handoff `handoffs/package-failure-prefix-smoke-handoff.md`, not declared `PrefixUnsupported`.
- The 72 runs stopped by the first two causes never reached a build, so their prefix result is still unknown until the rerun.

Second run, prefix only (`20261204T115212-0800-1750828.b47a`, 27h46m): 52 of 86 passed. Neither of the first run's two harness causes recurred. The 34 failures:

- *Implementation finding (locale, 2 runs):* Gentoo's base profile sets `LC_MESSAGES` and the prefix's `LANG` to `C.UTF-8`, but the RAP bootstrap compiles no locales. Every phase warned that `setlocale` failed, and Ruby fell back to ASCII, so `dev-ruby/rdoc` failed in kpeg (cargo-update). The refresh image's final stage now compiles `C.UTF-8` with the prefix's `localedef` and asserts its charmap as another user. The refresh generator id moved to `-refresh-4`. Verified by rerunning cargo-update: no locale warnings, and rdoc built in both lanes, which then stopped at librsvg (next item).
- *Sandbox preload (4 runs, user decision 2026-12-06):* the `sandbox` feature's `LD_PRELOAD=libsandbox.so` resolves only through the prefix loader. Binaries run through the host loader, such as rust-bin's rustc, which targets glibc 2.17, print an `ld.so` warning on stderr, and librsvg's meson `query-rustc.py` treats that as fatal. The sandbox stays on as specified, and the runs (cargo-outdated, cargo-update, grok-bot-bin, kiro-ide-bin) are recorded in the handoff.
- *Recorded in the handoff (28 runs):* overlay ebuilds with unprefixed paths (4 craft apps, autolith, cmake-language-server, cargo-llvm-cov), wrappers that strip EPREFIX (node-gyp, claude-agent-acp), `groupadd` in `pkg_setup` (witen-warden-bin), the first run's three package defects, nodejs 26 failing to compile in prefix (4 ~amd64 lanes), and the known-broken codex family, which also lacks `protoc` in prefix.

## Risks / Trade-offs

- [Each first prefix image takes 3–4 hours, and is a few minutes slower on a cold ccache] → Warn before starting it, with an estimate, and stream progress (stage markers) through the existing image-build progress. It happens rarely (D2), and later bootstraps take about 3 hours warm.
- [`update` on a fresh host blocks on the bootstrap] → Q9 A accepts this. The README says to run `smoke --type prefix` once in advance.
- [Upstream archive mirrors disappear] → Several mirrors per repo (D3). A failure names every mirror tried.
- [`compiler_check=content` hashes only the driver, so a changed `cc1` with an identical `gcc` could give stale objects] → Each bump's validation run would surface it (Q19.1 B). `--reset-prefix-image` does not clear the cache. The README says how to drop it: delete `prefix/caches/` and prune the cache mounts.
- [Path resolution in checks misses an absolute path embedded in shell text] → Audit the definitions (a task), and the first full prefix run shows any misses as check failures, not false passes.
- [Prefix runs roughly double gate time] → Native-first ordering stops early on broken units. Prefix binpkgs and the compile cache absorb repeated dependencies.
- [Patch 0008 is new and has never run] → It is validated by the change's own end-to-end bootstrap task before the first pin is recorded as validated.
- [glibc-static leaking into the final image] → The multi-stage build and the `rpm -V` and `rpm -q glibc-static` assertions.

## Migration Plan

- **No data migration.** Existing native volumes and the sidecar keep working. The new key's default makes the native image rebuild once its build time is older than seven days.
- **Output format change:** scripts parsing result lines must accept the `[native]`/`[prefix]` label (release note in the README).
- **First use:** after upgrading, the first `smoke` (default `--type all`) or `update` with work bootstraps the prefix image. Operators can do it ahead of time with `smoke --type prefix <pkg>`.
- **Rollback:** an older binary ignores `prefix-image.json` and the prefix volumes. Remove them by hand with `docker volume rm` and `docker image rm`.

## Open Questions

Resolved during implementation (2026-12-03):

- Archived CentOS 7 and EPEL 7 packages install with `gpgcheck=1` (the CentOS key from the base image, the EPEL key embedded); the archives do not sign repository metadata, so `repo_gpgcheck=0`. Verified by building the host and ccache stages.
- The third vault mirror is `mirror.nsc.liu.se/centos-store` (reachable for x86_64, and with `altarch` for arm64 and ppc64le). EPEL 7 uses `archive.fedoraproject.org` and `dl.fedoraproject.org`.
