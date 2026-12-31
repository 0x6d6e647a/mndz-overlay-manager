# mndz-overlay-manager

Haskell CLI for managing a Gentoo overlay: list ebuilds, check for outdated packages, apply updates with Manifest regeneration and GPG-signed commits, rebuild published versions with new assets, maintain Portage `metadata/md5-cache`, and reclaim the manager’s private distfiles cache.

## Prerequisites

### Build requirements

This project targets **GHC 9.10.x** and needs a matching **cabal-install**. The recommended way to install both is [GHCup](https://www.haskell.org/ghcup/): install GHCup, then select (or install) a 9.10 series GHC and Cabal so `ghc --version` reports 9.10.x before you build.

The documented build and run commands use [just](https://just.systems/) **1.55 or newer** (a system install; the repo does not install it).

### Runtime requirements

| When | Tools on `PATH` |
|------|------------------|
| `outdated` | `git`, `gpg` (to sync and verify the [managed Gentoo tree](#managed-gentoo-tree)); no Portage and no Docker |
| `update`, `rebuild` (always) | `git`, `gpg`, `docker` (`ebuild … manifest` and `egencache` run in the [Portage tools container](#portage-tools-container)); no host `ebuild`, `egencache`, or `portageq` |
| `update` when any package **needs work**, and every `rebuild` | **Docker Engine 28.0 or newer with the containerd image store** and a host architecture the prefix type supports for the [smoke gate](#gated-publishing) (both smoke images are built on first use; the prefix image takes several hours), an SSH key named by `ssh-identity` for the overlay push, and overlay (and, for DepsAndAssets, assets) branches in sync with their upstreams |
| `gencache` | `git`, `gpg`, `docker` (`egencache` runs in the Portage tools container); no host `egencache` |
| `update` of packages that **need work** and use **full-path** DepsAndAssets materialize (new vendor/deps/crates tarballs), and every `rebuild` | a usable product Gentoo materialize image with the needed toolchains (host CPU architecture). The image provides `go`, `node`/`npm`, overlay `node-gyp` (`dev-build/node-gyp::mndz`), `bun`, `sbcl`, overlay `qlot` (`dev-lisp/qlot::mndz`), `cargo`, `pycargoebuild`, Python, uv, pdm, and Rust, plus `tar`, `xz`, `git`, and fetchers. Full-path Pdm packing runs in that image, which provides Python and pdm. Host `go` / `npm` / `bun` / `sbcl` / `pycargoebuild` / `xz` are **not** required for that path. |
| `update` that only **reuses** existing GitHub release assets | no toolchains in the image and no host language toolchains (download + verify stay on the host) |
| `smoke` | `git`, `gpg`, `docker`; **Docker Engine 28.0 or newer with the containerd image store** (image mounts need both). `smoke` builds its own images on first use: the native [smoke image](#smoke) in minutes, the [prefix image](#prefix-smoke-image) in several hours. The prefix type (selected by default) needs a supported host architecture: amd64, arm64, or ppc64le (only amd64 is validated). No host Portage. |
| `outdated`, `update`, `rebuild`, `gencache`, `smoke`, `eclean` (unless `--no-metrics`) | GNU time at `/usr/bin/time` (`sys-process/time`) for [run metrics](#run-metrics) |
| Container workloads when a [process priority](#process-priority) change applies | `nice` (nice above 0) and `ionice` (explicit I/O class) **inside** the container image; the bundled images have both, and an `MNDZ_MATERIALIZE_IMAGE` that lacks one fails session setup naming the tool |

`list` only needs a readable overlay and a valid config; it does not require Portage, GPG, or Docker. `outdated` also needs `git` and `gpg` for the managed Gentoo tree (plus GNU `/usr/bin/time` unless `--no-metrics`), and does not require Portage or Docker. No command runs `portageq` or reads the host's Gentoo tree or `repos.conf`. Help (`--help`) does not load configuration and needs no overlay.

Git operations (GPG-signed overlay/assets commits, SSH `git push`), the GitHub token, the managed Gentoo tree sync, and the assets worktree stay on the **host**. `ebuild … manifest` and `egencache` run in the [Portage tools container](#portage-tools-container) (from the materialize image family) against the bind-mounted overlay, which that container can write. No container receives `GITHUB_TOKEN`, `GNUPGHOME`, `SSH_AUTH_SOCK`, or any other `SSH_` variable.

### Portage tools container

`update`, `rebuild` and `gencache` run every Portage `ebuild … manifest` and `egencache` in one **Portage tools container** per run (`mndz-tools-<run-id>`), started on the first such call and removed when the command exits. It runs as your uid and gid, binds the [managed Gentoo tree](#managed-gentoo-tree) read-only at `/var/db/repos/gentoo`, and binds the overlay and the manager distfiles directory at their host paths, so `Manifest`, md5-cache files, and fetched distfiles are owned by you. Its repository configuration puts `gentoo` at that tree and `mndz` at the overlay; host `repos.conf` and profile are not used. A tool that exits non-zero fails the unit exactly as a host run would; a container that cannot start fails every unit that needs it, naming the container failure.

The container uses the image `image.json` records as current, or `MNDZ_MATERIALIZE_IMAGE` when set. On a host with no recorded image, the first `update`, `rebuild` or `gencache` that needs a Portage tool first builds a **base-only** materialize image (stage3 and base packages, no toolchains; this takes minutes) and records it with no toolchain floors. Later full-path work builds on it as usual.

`update` and `rebuild` make sure that this image exists before they change anything in the overlay. When Docker no longer has the image that `image.json` names, for example after `docker system prune -a`, they first build it again with the toolchains that `image.json` lists. That can mean two builds in one run: when a package needs a newer toolchain than `image.json` lists, the image for it is built afterwards as usual. When the first build fails, for example because the network is down, the run stops with `could not build the image for the Portage tools: <reason>` and exit status `1`. No overlay file has changed then, and nothing was committed, pushed or published, so you can repeat the command once the cause is fixed.

### Materialize image (full-path `update`)

When `update` has classified **full-path** DepsAndAssets work, it **ensures** the default Gentoo materialize image (`mndz-overlay-manager/materialize:local`): it reuses the current image when recorded floors still satisfy this prepare, otherwise it generates a Dockerfile from an official Gentoo `stage3` glibc OpenRC flavor for the host CPU architecture and `docker build`s it (after a free-space check on probed Docker/containerd storage). A host architecture with no such official flavor hard-fails ensure; host `go` / `npm` / `bun` / `sbcl` / `pycargoebuild` are not used instead. GitMv and reuse-path work may proceed while that ensure runs. There is no in-repo Dockerfile to `docker build`; a manual image build is **not** a prerequisite of `update`.

When a full-path `dev-build/node-gyp` update is required for the final image, the manager can use a compatible current image to prepare that package. On a cold run it first builds `mndz-overlay-manager/materialize-node-gyp:local` with Node and npm. The final build waits until node-gyp has committed or failed, then other full-path packages can start. Each build uses one package slot.

The image has **no Gentoo tree of its own**. Every Portage `RUN` of the generated recipe bind-mounts the [managed Gentoo tree](#managed-gentoo-tree) read-only at `/var/db/repos/gentoo` (passed as the `gentoo` build context, with `.git` excluded by a `.dockerignore`), so ensure chooses atoms from and builds against the same commit the run planned with; the recipe never runs `emerge-webrsync`. The base step upgrades Portage, then runs `emerge --update --deep --newuse @world` before any toolchain. `FROM` pins the stage3 tag by digest (`gentoo/stage3:<tag>@sha256:…`). When ensure runs and `materialize-base-check-interval` (default 3d) has passed since the last check, it asks the Docker Hub registry for the tag's current digest (a `HEAD` request, no pull): a different digest rebuilds the image, the same digest only resets the timer, and a failed request keeps the image, warns, and leaves the check due. `MNDZ_MATERIALIZE_IMAGE` skips that check. A tree sync alone never triggers a build, but every build re-runs all Portage layers when the tree changed since the last build (mostly reinstalling binary packages from the caches below). `image.json` also records the tree commit, the stage3 digest, and the last base check.

The generated image installs language toolchains via Portage: it prefers a Gentoo `-bin` package when one can meet the floor, accepts testing KEYWORDS per atom (`~arch`, `::gentoo` or `::mndz`) when the floor is not stable-visible, does not set whole-image `ACCEPT_KEYWORDS` to `~arch`, and reuses locally built binpkgs across image rebuilds. A rebuild keeps every toolchain that `image.json` lists, also when no package of the run needs it. Of the overlay tools among them (`bun-bin`, `qlot` and `node-gyp`), it installs and records the newest overlay version that has a stable or testing keyword for the host architecture.

Bun inside the image comes from overlay `dev-lang/bun-bin::mndz` (overlay bind-mounted read-only at build). When that image will emerge overlay bun-bin, `update` regenerates bun-bin’s Manifest and package cache and runs bun-bin’s smoke gate **before** `docker build`, so Portage can verify distfiles and the image never emerges a bun-bin that is then held; bun-bin’s GPG-signed overlay commit happens after that ensure attempt when ensure ran. When the image installs SBCL, qlot comes from overlay `dev-lisp/qlot::mndz` (same overlay bind) rather than a live Quicklisp installer fetch; if qlot needs GitMv work, Manifest and package cache are regenerated **before** that `docker build`, and qlot’s signed overlay commit is **not** delayed for ensure. Autolith is not withheld on qlot. When bun or node is installed, `node-gyp` comes from overlay `dev-build/node-gyp::mndz` (same overlay bind). Full-path sessions set `npm_config_nodedir=/usr`, `npm_config_python=/usr/bin/python3`, and `PYTHON=/usr/bin/python3` (they do not set `npm_config_offline`) so lifecycle `node-gyp rebuild` uses image Node headers. If node-gyp needs overlay file work, Manifest and package cache are regenerated **before** that `docker build`; node-gyp’s signed overlay commit is **not** delayed for ensure. opencode and ralph-tui are not withheld on node-gyp.

The final image waits for each of these image providers that this run updates to **settle**: bun-bin when its gate passes or it fails, qlot and node-gyp when they commit or fail.

A rebuild also installs the overlay tools that only the old image has. The image waits for such a tool only when a rebuild is expected, which `update` decides before its first change: the recorded image is gone or cannot be reused for this run, or the run updates a tool that one of its packages needs. For example, `update` has work for bun-bin and Autolith, and the image contains bun-bin, which Autolith does not need. If Autolith needs a newer SBCL than the image has, the build waits for bun-bin and installs its new version. If the image can be reused, Autolith starts without waiting, and a failure of bun-bin does not affect it.

A provider that fails and leaves its package directory and package cache matching `HEAD` (held and rolled back, or failed before writing anything) does not hold the image back: ensure uses the provider’s newest version at `HEAD`, logs one warning naming the provider, the version that failed and the version used, and the packages waiting for the image run on their own evidence. The failed provider’s planned version and the floors of consumers withheld on it no longer count. A failed provider that leaves changes in the overlay stops the image build; each package waiting for the image then fails without starting, with a message naming the provider and the paths to restore. Image metadata lives under the XDG cache:

- `$XDG_CACHE_HOME/mndz/overlay-manager/materialize/` when `XDG_CACHE_HOME` is set and non-empty (`image.json` plus the last generated `Dockerfile`)
- otherwise `~/.cache/mndz/overlay-manager/materialize/`

Image Portage DISTDIR (`/var/cache/distfiles`), PKGDIR (`/var/cache/binpkgs`), and binhost fetch caches (`/var/cache/binhost`) live in Docker BuildKit, not as XDG binpkg trees under that overlay-manager cache path (except `image.json` and the last generated Dockerfile). A successful default-tag `docker build` runs Gentoo `eclean-pkg --deep` and `eclean-dist --deep` after toolchain install so those caches keep the exact installed versions. `docker builder prune` wipes them; ensure does not run it. Cache sizes appear in the ensure build log. Moving a warm cache to another machine means copying `image.json` together with the docker image, not copying a host directory of binpkgs.

Both generated images set the baked Portage `MAKEOPTS` default before the first emerge. If `nproc` reports N processors inside the Docker build, the image retains `-jN -l(N+1)` for direct launches.

Override with `MNDZ_MATERIALIZE_IMAGE` to an **existing** tag: the CLI inspects/satisfies that tag only and does not `docker build` or `docker rmi` it. The image must match the **host CPU architecture** (no qemu/foreign-arch materialize). While run metrics record, the image must also provide GNU time at `/usr/bin/time`; a full-path unit whose image lacks it hard-fails with an error naming the image and `--no-metrics`.

The operator-supplied image must let root update `/etc/portage/make.conf` inside the workload container. Smoke, materialize, and Portage tools containers set `MAKEOPTS="-jN -l(N+1)"` from the resolved make-worker count at startup, including when reusing an image. For update and smoke the default is the detected CPU count divided by package slots, rounded down to at least one. Changing it leaves the image eligible for reuse.

The generated image installs `sys-process/time` so run metrics can measure commands inside the container. The recipe leaves Portage's `sandbox`, `usersandbox`, `userpriv`, `network-sandbox`, `ipc-sandbox`, and `pid-sandbox` features on; inside `docker build` Portage logs that it is unable to unshare the namespaces and continues. Images from an older recipe generator are rebuilt once on the next ensure.

Full-path materialize sessions also bind the managed tree read-only at `/var/db/repos/gentoo` (for example, `pycargoebuild` reads `metadata/license-mapping.conf` from it). While a **full-path** unit is running, `update` keeps one named Docker container for that unit (`mndz-mat-<run-id>-<category>-<package>-<pv>`, slashes replaced so the name is Docker-legal). `docker ps`, `docker stats`, and `docker exec` can target it **while the unit runs**. The container is removed when that unit ends (`--rm` / `docker rm`). Do not drop `--rm` or keep failed containers for debugging; a hard-fail retains the host unit `work/` directory (see temp workspace below) as the investigation artifact.

## Build and run

Short recipes use the dev build (unoptimized, with debug info).

```bash
just build
just run --help
```

Use `just run COMMAND --help` for subcommand help. Arguments after `just run` are the manager's own arguments, globals before the work command (`just run --net-jobs 4 outdated crush`).

## Configuration

Default config path (XDG):

- `$XDG_CONFIG_HOME/mndz/overlay-manager.toml` when `XDG_CONFIG_HOME` is set
- otherwise `~/.config/mndz/overlay-manager.toml`

Override with `--config FILE.toml`. Work subcommands always load the config file; `--overlay-path` overrides only the overlay root after load.

### Keys

| Key | Required | Purpose |
|-----|----------|---------|
| `overlay-path` | yes | Root of the Gentoo overlay (must be a git work tree for `update` and `gencache`) |
| `assets-path` | no | Git work tree for vendor/deps asset sidecars (required when `update` will publish assets) |
| `github-token` | no | Encrypted (`mndz1.`) GitHub token envelope for authenticated fetch / release publish. A plaintext value hard-fails every command that loads config until you run `github-token --force`. |
| `distfiles-path` | no | Private Portage `DISTDIR` for `ebuild … manifest` during `update` (default: XDG cache path below) |
| `check-cache-ttl` | no | How long successful outdated-check / plan results are reused (human duration, default **5m**). Single unit: `s` / `m` / `h` / `d` (for example `30s`, `5m`, `1h`). **`0` or `0s` disables** the check cache (never read, never write) |
| `ssh-identity` | no | One private-key path for the `git push` and sync fetch of the overlay and the assets repository by `update` and `rebuild`. A leading `~` is allowed. Required for `rebuild` and whenever `update` has work, because they then push the overlay |
| `gentoo-tree-max-age` | no | How long a [managed Gentoo tree](#managed-gentoo-tree) sync check stays fresh before `outdated`, `update`, `rebuild`, or `gencache` syncs again (same duration syntax as `check-cache-ttl`, default **6h**; `0s` syncs on every run) |
| `materialize-base-check-interval` | no | How often ensure asks the registry whether the pinned `gentoo/stage3` digest moved (same duration syntax, default **3d**) |
| `smoke-image-refresh-interval` | no | Longest time a smoke image is used before it is refreshed against the current managed tree (same duration syntax, default **7d**). It rebuilds the native [smoke image](#smoke) and re-runs the prefix image's refresh layer (`emerge -uDN @world` and the sccache build), never the prefix bootstrap. The materialize image does not use it. An invalid value is a configuration error |
| `smoke-compile-cache-max-size` | no | Combined [smoke compile cache](#smoke-compile-cache) budget. Defaults to `"auto"`. Accepts a quoted byte count with an optional `KiB`, `MiB`, or `GiB` suffix (for example `"512MiB"`). An invalid or negative value is a configuration error |
| `nice` | no | Absolute [process priority](#process-priority) nice value, an integer from **0** to **19** (same as `--nice`). Out of range is a configuration error naming the key |
| `ionice-class` | no | I/O scheduling class, `"idle"` or `"best-effort"` (same as `--ionice-class`). `"idle"` together with `ionice-level` is a configuration error |
| `ionice-level` | no | Best-effort I/O level, an integer from **0** to **7** (same as `--ionice-level`); alone it selects best-effort |
| `jobs` | no | Package execution slots, a positive integer (same as `--jobs`). Zero, negative or non-integer is a configuration error naming the key |
| `net-jobs` | no | Concurrent package checks and planning, a positive integer (same as `--net-jobs`) |
| `make-jobs` | no | Build workers for update, rebuild and smoke, a positive integer (same as `--make-jobs`) |
| `xz-threads` | no | Compression threads for update and rebuild, a positive integer (same as `--xz-threads`) |

**Count keys.** The four count keys set the same values as their options. Each count comes from its command-line option when given, otherwise from its config key, otherwise from the command default, chosen per count: `--jobs 2` does not discard a configured `xz-threads`. The omitted `make-jobs` and `xz-threads` still default to host CPUs divided by the resolved jobs value, so `jobs = 1` in the config makes them default to the host CPU count. A key for a count the running command does not use (for example `xz-threads` for `outdated` or `smoke`) is ignored, so one config file serves every command; only an explicit option for such a count is a usage error. An invalid key value fails every command that loads the config.

**Token resolution order** (first non-empty wins): environment `GITHUB_TOKEN`, then `GH_TOKEN`, then the decrypted `github-token` envelope in the config. Using an environment token logs a warning (and an extra warning when that value is not a fine-grained PAT `github_pat_`). `outdated` and `update` use that token for live `api.github.com` version fetch when a token is available. If the winning source is the encrypted config envelope, they prompt for the wrap password on a controlling TTY when this run will call `api.github.com`. `outdated` does not prompt when every `api.github.com` read for the run is a valid check-cache hit, including when a cached plan still needs work. `update` still prompts when it will look up or publish an assets release. A cache miss or `--refresh` of a GitHub-source package also prompts. Unattended `outdated` / `update` **must** set `GITHUB_TOKEN` or `GH_TOKEN` rather than relying on TTY decrypt; without a controlling TTY the command exits `1` and does not fall back to unauthenticated fetch. Live unauthenticated fetch is still allowed when no token is configured, is limited to **60 requests per hour** per IP, and logs a warning. The program never logs the raw token, wrap password, or ciphertext.

**Upstream files and the API quota.** `outdated`, `update` and `rebuild` read the files that state a version's runtime requirement (`go.mod`, `Cargo.toml`, `pyproject.toml`, `uv.lock` and similar), and the files with the version gates of `dev-util/gastown`. With a token they read them from `api.github.com`, without one from `raw.githubusercontent.com`. They never switch to the other host after a failure. A run that uses only cached plans does not ask for the token, so a file that it still needs and that is not [stored](#stored-upstream-files) comes from `raw.githubusercontent.com`. With a token GitHub allows 5,000 API calls per hour. A first run over the whole overlay makes about 650, and later runs make about 100 to 160, because fetched files are kept. When the quota runs out, the command ends with exit `1` and an error that gives the reset time. A run after that time continues with the files that are still missing.

When `outdated`, `update` or `rebuild` will call `api.github.com`, they first check GitHub Statuspage (**API Requests**; **Git Operations** immediately before each assets or overlay `git push` and before the overlay and assets sync fetch, even when the run makes no `api.github.com` call) and `GET /rate_limit`. Remaining `0`, HTTP 401, a required component `partial_outage`/`major_outage`, or a `/rate_limit` fetch failure **hard-fails** the command with exit `1`. Rate-limit exhaustion and rejected tokens during package work also exit `1` (not per-package warnings). `gencache` does not use this GitHub health gate.

**Retries.** When a download or another read request gets a 5xx response, no response, or a broken connection, the program sends it again: at most 6 attempts, with waits of 0.5, 1, 2, 4 and 8 seconds between them, and no new attempt later than 60 seconds after the first one started. This applies to every host. HTTP 403, 404 and 429, like every other response below 500, are not retried. Downloads made by `git` or `aria2c` follow those programs' own rules.

A package whose upstream files could not be fetched is reported with the URL that failed and the tag of the version, and is left unchanged. The files fetched so far are [kept](#stored-upstream-files), so running the command again requests only those that are still missing. When a host still failed on the last attempt, `outdated`, `update` and `rebuild` end with one warning for it:

```text
raw.githubusercontent.com failed 34 times (last: HTTP 503); 5 packages failed because of it. This is a problem at that host or the connection to it; try again later.
```

The cause is then that host or your connection to it, not the packages. Run the command again later. The packages that failed make the command exit with status `1`; the warning itself does not change the status.

The persisted token **must** be a fine-grained PAT (`github_pat_`) limited to the assets GitHub repository with **Contents: write** (Metadata: read comes with that grant). GitHub always includes read-only access to public repositories on a fine-grained PAT, so `github-token` still accepts a PAT when you own other public repositories. **Only select repositories** is operator guidance; the setter does not fail the probe because other owned repositories exist. Store it with `github-token` (see below); do not put a live PAT in the TOML.

Work commands **hard-fail** (error-level log, exit `1`) when the config file is not exactly mode `0600` (owner read/write only), or when its mode cannot be read. Run `chmod 600` on that file (XDG default or `--config` path) before the next work command. Help-only paths do not load the file and do not emit this error.

### Manager distfiles (private DISTDIR)

By default, `update` runs Portage `ebuild … manifest` (in the [Portage tools container](#portage-tools-container), with this directory bound at the same path) with `DISTDIR` set to a **private, operator-owned cache** so fetches do not land in sticky system `/var/cache/distfiles` (where root/`portage` ownership and the sticky bit commonly cause `EPERM` rename failures mid-apply).

Default path (XDG cache):

- `$XDG_CACHE_HOME/mndz/overlay-manager/distfiles` when `XDG_CACHE_HOME` is set and non-empty
- otherwise `~/.cache/mndz/overlay-manager/distfiles`

Override with config key `distfiles-path` or global `--distfiles-path DIR` (CLI wins over config over the default). You *may* point this at the system Portage DISTDIR if you accept sticky/ownership risk; `eclean` will refuse that path.

### Example

```toml
overlay-path = "/path/to/mndz-overlay"
assets-path = "/path/to/mndz-overlay-assets"
# github-token = "mndz1...."  # set with: mndz-overlay-manager github-token
# distfiles-path = "/path/to/private-distfiles"  # optional; default is XDG cache
# check-cache-ttl = "5m"  # optional; default 5m; use "0s" to disable
# gentoo-tree-max-age = "6h"  # optional; default 6h
# materialize-base-check-interval = "3d"  # optional; default 3d
# smoke-compile-cache-max-size = "auto"  # default, or "24GiB" for the previous policy
# smoke-image-refresh-interval = "7d"  # optional; default 7d
# nice = 10  # optional; absolute nice 0-19, never raises an inherited lower priority
# ionice-class = "idle"  # optional; "idle" or "best-effort"
# ionice-level = 7  # optional; best-effort level 0-7 (not with "idle")
# jobs = 2  # optional; positive integer, same as --jobs (also net-jobs, make-jobs, xz-threads)
ssh-identity = "~/.ssh/keys/shanty_github_id"
```

`ssh-identity` names the one private key used for overlay and assets publication. A leading `~` is expanded to your home directory. Any other relative path is rejected. `list`, `outdated`, `gencache`, and an `update` with no work accept a config that omits the key. For an SSH assets push, when OpenSSH will offer only configured identity files, `ssh-identity` must be one of those files, and a mismatch fails before the passphrase prompt.

A reachable agent that already has the key is reused and does not prompt. Otherwise the run prompts once for that key and does not leave it in the desktop agent.

### Check cache (outdated / update)

`outdated` and `update` share an on-disk **check cache** of successful latest-version fetches, release-channel versions, and DepsAndAssets runtime-lane plans so a common inspect-then-apply workflow does not repeat upstream discovery within the TTL. A package with release channels stores one remote version per channel, and only when every channel's feed was read; a change to any channel's label, source, or order is a miss. A version that [waits for an architecture](#outdated) is not stored.

Default location (XDG cache):

- `$XDG_CACHE_HOME/mndz/overlay-manager/check-cache/` when `XDG_CACHE_HOME` is set and non-empty
- otherwise `~/.cache/mndz/overlay-manager/check-cache/`

One JSON file per overlay is named `<friendly>-<hash12>.json` (sanitized overlay directory basename plus a short hash of the absolute overlay path). Entries are invalidated when the package’s local non-live versions, update source, or ebuild/Manifest content change. A plan also keeps the upstream tag commits it saw; a GitHub plan stored without them is a miss. It also keeps the versions whose requirement could not be read, so a cached plan gives the same warning; a plan stored without that list is a miss. DepsAndAssets Bun plans also fingerprint overlay `dev-lang/bun-bin` (a missing field is a miss). Every DepsAndAssets plan records the managed Gentoo tree commit it was planned against, so a tree sync to a new commit makes those plans miss once (latest-version entries are unaffected). Use `--refresh` on either command to ignore existing entries for reads and force live network work (fresh entries are still written when caching is enabled). `--refresh` also syncs the managed Gentoo tree. `rebuild` neither reads nor writes these plans. `--refresh` and `check-cache-ttl` do not affect the [stored upstream files](#stored-upstream-files).

### Stored upstream files

The [files that state a version's runtime requirement](#configuration) are kept on disk after they are fetched, so each one is requested once. Every overlay shares them:

- `$XDG_CACHE_HOME/mndz/overlay-manager/upstream-files/<owner>/<repo>/<commit>/` when `XDG_CACHE_HOME` is set and non-empty
- otherwise `~/.cache/mndz/overlay-manager/upstream-files/<owner>/<repo>/<commit>/`

A file is stored under the commit of its tag, and the content at a commit never changes. `--refresh` therefore still uses stored files, and `check-cache-ttl = "0s"` does not turn them off. That cannot hide a new version, because `--refresh` lists the upstream tags again, and a new or moved tag has another commit. A file that upstream does not have is not stored and is looked up again in the next run.

The program never removes these files, and neither does `eclean`. They grow by roughly 100 MB a year. You can delete the directory at any time; the next run then fetches the files again and needs about as many API calls as a first run.

Each stored file begins with a checksum of its content. A damaged file is fetched again. When the directory cannot be read or written, for example because the filesystem is full, the run logs one warning with the directory and the cause. It then fetches what it needs and works as usual, but the next run has to fetch those files again.

### Managed Gentoo tree

The manager keeps its **own** Gentoo ebuild tree and never reads the host's (`/var/db/repos/gentoo`, `repos.conf`, or `portageq`). Lane ceilings, materialize image atoms and builds, materialize sessions, and Portage tool runs all read this one tree:

- `$XDG_CACHE_HOME/mndz/overlay-manager/gentoo` when `XDG_CACHE_HOME` is set and non-empty
- otherwise `~/.cache/mndz/overlay-manager/gentoo`

It is a shallow clone of the `stable` branch of the Gentoo git mirror (`https://github.com/gentoo-mirror/gentoo.git`), made and updated with host `git` (about 700 MB plus about 100 MB of `.git`; the first clone needs 1 GiB free on the cache filesystem). Every commit is verified with host `gpg` before checkout: the signature must be valid and made by the Gentoo repository-mirror key (primary fingerprint `EF9538C9E8E64311A52CDEDFA13D0EF1914E7A72`, built into the program). Verification uses an isolated keyring at `…/overlay-manager/gentoo-keyring/`, never your GnuPG home or agent. The key is fetched by Web Key Directory or from `keys.gentoo.org`, and refreshed from `keys.gentoo.org` on every sync. A commit that fails verification hard-fails the command and leaves the tree where it was.

A sync does not move to the mirror tip. It reads the `TIMESTAMP` of the host-architecture Gentoo binhost index and checks out the newest mirror metadata commit at least one hour older than that, so image builds resolve versions the binhost already carries. The tree therefore lags the tip by up to about a day.

`outdated`, `update`, `rebuild`, `gencache`, and `smoke` sync when the tree is missing, when the last successful sync check is older than `gentoo-tree-max-age` (default 6h), or on `--refresh` (`smoke` and `rebuild` have no `--refresh`). A check that finds no newer commit still counts as a successful check. `list`, `eclean`, and help never touch the tree. A run that reads the tree holds it until it exits, except `smoke`, which releases it as soon as its tree snapshot exists; a sync waits for those runs (and logs that it is waiting), and other runs wait for a sync to finish. The tree identity is its commit id.

When the binhost index or the mirror cannot be reached, or the binhost index appears stalled (no eligible commit within seven days), the command keeps the existing tree and logs a warning. On a host with no tree yet, a clone failure exits `1`; when only the binhost index is unavailable, the first clone uses the verified mirror tip and warns that image builds may compile from source. `eclean` does not delete the tree.

## Commands

Global options apply **before** the subcommand (for example `mndz-overlay-manager --net-jobs 4 outdated`). Help-only paths do not require a config file. `--jobs`, `--net-jobs`, `--make-jobs` and `--xz-threads` also have [same-named config keys](#configuration) that the options override.

### Global options

| Option | Purpose |
|--------|---------|
| `--config` / `-c FILE.toml` | Config path (overrides the XDG default) |
| `--overlay-path DIR` | Use this overlay root instead of `overlay-path` from config |
| `--distfiles-path DIR` | Use this directory as the manager private Portage DISTDIR (overrides `distfiles-path` / XDG default) |
| `--make-jobs N` | Build workers for update, rebuild and smoke. Defaults to host CPUs divided by slots, rounded down to at least one. |
| `--xz-threads N` | Compression threads for update and rebuild. Same default calculation as make workers. |
| `--jobs N` | Concurrent package execution slots for update, rebuild and smoke, or egencache workers for gencache. Defaults to host CPUs for gencache, up to two CPUs for update and rebuild, and one slot for smoke. Not accepted by outdated |
| `--net-jobs N` | Concurrent package checks for outdated and concurrent package planning for update and rebuild, independent of `--jobs`. Defaults to host CPUs for all three. Not accepted by other commands |
| `-v` / `--verbose` | Increase log verbosity from warn (repeatable: `-v` → info, `-vv` → debug) |
| `--log-level LEVEL` | Set log level (`error` \| `warn` \| `info` \| `debug`); overrides `-v` when set |
| `--no-progress` | Disable interactive activity indicators (useful for CI or plain logs) |
| `--no-color` | Disable ANSI colors in logs and indicators (also honors non-empty `NO_COLOR`) |
| `--no-metrics` | Do not record [run metrics](#run-metrics) for this invocation (logs a warning; also skips the GNU time requirement) |
| `--nice N` | Run at absolute nice value N (0–19); replaces config `nice` (see [process priority](#process-priority)) |
| `--ionice-class CLASS` | Run in I/O class `idle` or `best-effort`; best-effort without a level takes the level the kernel derives from the nice value |
| `--ionice-level N` | Run at best-effort I/O level N (0–7); implies `--ionice-class best-effort`. Not allowed with `--ionice-class idle` |

Interactive progress appears on stderr. The aggregate counts finished packages, including skips and failures. A running row shows the current action before its step counter. The step counter advances after a step succeeds. Waiting rows name the provider or prerequisite. Skips and failures stay visible until the panel clears, and the header adds an outcome summary.

```text
Updating packages 1/3 [###-------]
0 succeeded 0 skipped 1 failed | 2/2 jobs | 0/1 pack
⠹ RUNNING  materialize image  building image: installing packages [######----] 4/6
⠹ RUNNING  dev-util/probe     building                            [##--------] 2/9
WAITING  dev-util/consumer  waiting on dev-util/probe
FAILED dev-util/failure long diagnostic with wide 界 and combining é characters that wraps across multiple lines
  on a narrow display
```

In this example from the terminal probe, both execution slots are in use and the compression slot is free. Before the first failure or skip, utilization appears on the phase line when space permits. Two smoke tests also show `2/2 jobs | 0/1 pack` while other packages wait for execution. If one package compresses and another waits to compress, the header shows `2/2 jobs | 1/1 pack`. Only the compressor owner shows RUNNING. The other row shows WAITING with `waiting to compress tarball` or `waiting to pack crates`. The counts include work folded out of view.

During `update`, the `smoke prerequisites` row shows the current setup operation. For example, with two jobs configured, a node-gyp bootstrap image build and a Gentoo tree snapshot fill both slots. The header shows `2/2 jobs | 0/1 pack` even if the terminal folds one of the rows. While WAITING, the row names the operation and the blocker, such as the compile-cache lock or an execution slot. The row disappears when setup finishes. Shared setup leaves package totals unchanged.

During update apply, WAITING rows show the current blocker, such as disk space, a provider, a repository lock or an execution slot. They hide the spinner and step counter. Resuming the same operation restores its progress. A new operation such as pruning starts with fresh counters. After 30 seconds on the same action or wait, single-line rows show elapsed time as `00:00:30` when space permits. RUNNING and WAITING each have their own timer column, two terminal cells after the widest eligible row in that state, including rows folded out of view. Narrowing the terminal hides a state's entire timer column if any of its durations cannot fit. Widening it restores the current elapsed values.

The materialize image uses one job slot and contributes no package outcome. A full build shows `4/6` after inspection, base checking, toolchain resolution and recipe preparation. Building and recording the image complete the last two steps. Warm reuse ends at `2/2`. Override inspection and a compatible bootstrap image need only one step, so the fraction is omitted. Empty requirements skip preparation. When the image for the [Portage tools](#portage-tools-container) is missing, the same row shows its build before the packages start.

When Docker advertises structured progress, the build can show a short description such as `installing packages`. Detail changes leave the timer and fraction alone. With no usable detail the spinner continues on `building image`. The manager never retries a build to obtain progress. Redirecting stderr or using `--no-progress` disables the panel and live Docker detail.

When `update` prepares several consumers after their provider finishes, one RUNNING row names the provider and the consumers remain WAITING. If preparation needs the materialize image, the image row temporarily takes its place. Both use the same job slot and leave the package count unchanged.

In `update`, the package column names the exact ebuild version (`category/package-version`) while the row's current step or wait belongs to that one version: materialize, its waits for disk space, an execution slot, or a gate dependency, the smoke gate, and publication. Package-wide work, such as planning, fetching, or pruning, shows the package alone. A prune gate's row names the retained version each of its runs tests. The version is only a label: each package keeps one row and counts once. A gated smoke run's action reads `<type> smoke testing`, then `: <stage>` once the run reports one, then the run's lane label when it has one, for example `prefix smoke testing: dependencies (dev-lang/rust|rust-bin amd64)`. Gate failure diagnostics still name the full atom.

Within each state group the package column is padded to the group's widest package, and at least two spaces separate the state, package, and action or reason columns, so action or reason text starts at one column. Rows that show a step bar also pad the action, so the bars and counters line up; a bar and its counter keep single spaces. Groups align independently. Widths follow the rows currently in the group and are recomputed every frame, so they narrow when the widest row finishes. When the padding or the two-space gaps would make a row wrap that otherwise fits on one line, that group falls back to single-space separation.

After a resize the panel redraws the rows it can safely identify. Terminals differ in how they wrap existing lines. An earlier header or fragment can remain above the live panel when removing it could erase preceding output. The panel leaves scrollback intact.

When space runs short, the panel wraps long descriptions and folds rows, starting with skips. The footer counts hidden items by state. A very small viewport abbreviates these counts as `r=` (running), `w=` (waiting), `f=` (failed), and `s=` (skipped). After the panel clears, package reasons appear in the diagnostic logs on stderr. Smoke skip reasons appear in the stdout result lines and smoke failure reasons in the stderr diagnostics.

### Process priority

`--nice`, `--ionice-class` and `--ionice-level` (or the config keys `nice`, `ionice-class` and `ionice-level`) lower the CPU and I/O scheduling priority of a whole run. Values are **absolute targets**, not increments: `--nice 10` from a shell at nice 5 runs at nice 10, not 15. A command-line `--nice` replaces the config `nice`; any command-line I/O option replaces the whole config I/O setting (`--ionice-level 4` over `ionice-class = "idle"` runs best-effort at level 4). Out-of-range values, `realtime`, and idle with a level are usage errors.

The manager **never raises** the priority it inherited. When the inherited value is already lower than a target (for example `--nice 10` from a shell at nice 15, or `--ionice-level 4` under `ionice -c 3`), it keeps the inherited value, logs one warning per setting naming both values, and continues. So `--nice 0` leaves an inherited nice value alone, which also overrides a config `nice` back to the inherited value. An unset setting keeps the inherited value. Each command applies the effective priority to every manager thread right after it loads its config and before it starts any process, so `git`, `gpg`, the GPG and SSH session supervisors, and every other child inherit it; a failure to apply it exits `1` before any workload. With run metrics on, a `priority` event records the requested and effective values and whether each floor applied.

**Containers follow the manager.** Container processes descend from the Docker daemon, not from the manager, so each workload command in a smoke, materialize or Portage tools container is started through a small `sh` prelude that applies the manager's effective nice and I/O priority and then `exec`s the command (outside GNU time, which still measures the command itself). This includes priority the manager only inherited: `nice -n 19 ionice -c 3 mndz-overlay-manager update` runs those workloads at nice 19 in the idle class with no options. When a container already starts at a lower priority (for example a niced Docker daemon), the command keeps it and writes one line to its standard error naming the kept and requested values. Container setup commands run by the manager are not reniced. At nice 0 with no explicit I/O class, commands run unchanged and images need no priority tools; otherwise session setup checks for `nice` and `ionice` in the image and fails naming a missing one. Negative nice values and the realtime class are never propagated into containers. Docker image builds are not affected and their recipes do not change.

**I/O scheduler.** I/O priority only has an effect when the disk's I/O scheduler honours it (`bfq`). Under the `none` and `kyber` schedulers, the usual NVMe defaults, it is applied but ignored. Check `/sys/block/<dev>/queue/scheduler`.

### Overlapping commands and leftovers

Commands can run at the same time, for example `smoke` while an `update` is working. A command never removes the containers or Gentoo tree snapshots of another command that is still running.

**Leftovers.** A command that was killed can leave containers and tree snapshots behind. `update`, `rebuild` and `smoke` remove such leftovers when they start using Docker. Every container and snapshot is labelled with the run id, process id and process start time of the command that created it (`docker inspect` shows them as `mndz.overlay-manager.run`, `.pid` and `.start`). It is a leftover when that process no longer exists, has exited, or has another start time, which means that its id now belongs to a different program. The path and version of the binary do not matter, so a copied or rebuilt binary is safe. An item without a recorded start time is kept as long as any process has its process id.

Each removal is logged as one warning, for example:

```text
removed leftover container mndz-smoke-… of run 20261222T214533-0800-1613192.b01c: process 1613192 is not running
```

Kept items are not logged; the [`sweep` metrics event](#run-metrics) records both. A failed sweep never fails the command.

**Older binaries.** A binary built before start times were recorded compares program paths instead, so it can still remove the containers of a newer one that is running. Rebuild or delete old copies before you run commands at the same time.

**Slow or stuck removals.** When Docker reports an error for the removal of a smoke or materialize container, the manager waits up to 60 seconds for the container to disappear from Docker's list. If it does, the removal counts as done. Otherwise a warning names the container, and `update` and `rebuild` start no further smoke or materialize container in that run, so that they never have more of them than `--jobs` allows: containers that already run go on, and a unit that still needs one fails with a message naming the stuck container. `smoke` logs the warning and goes on with its next run. A failed removal never changes the result of a run or a unit that has finished. Remove a stuck container with `docker rm -f <name>`, or restart Docker, before the next `update`.

### `list`

Inventory every ebuild in the configured overlay. Prints one package atom per line in the form `category/package-version` to standard output. Useful for scripting or a quick check that the overlay path and discovery look right. There are no subcommand-local flags; empty inventory is an error.

When the directory of a package [cannot be read](#outdated), `list` still prints every other ebuild, logs an error for that package and exits `1`.

```bash
just run list
just run --overlay-path /path/to/overlay list
```

### `outdated`

Compare discovered packages to their configured update sources and report packages that have a newer upstream version (or a runtime-lane gap for DepsAndAssets packages). Outdated lines go to standard output; warnings and errors go to the log on stderr. Packages whose update technique is `Unsupported` (`media-fonts/craft-fonts`, `sec-keys/openpgp-keys-anthropic-claude-code`) are skipped silently: their source is not fetched, nothing is printed, no warning is logged, and their progress row ends as `unsupported`. `update` soft-skips them with their policy reason and leaves their ebuilds in place. Account packages (category `acct-user` or `acct-group`) need no update source and are skipped the same way.

**Exit status.** `outdated` exits with status `0` when every selected package was checked, whether or not updates are available. It exits with status `1` when a selected package failed, and logs an error for each one:

| What happened | Logged as | Status |
|---------------|-----------|--------|
| Updates or removals are available | lines on standard output | `0` |
| A package is ahead of upstream, waits for an architecture, has no update source, has a skipped version or a moved tag | warning | `0` |
| A package failed: a download failed, an ebuild cannot be read, or the manager cannot tell which old versions are needed | error | `1` |
| The command cannot run: missing config, invalid overlay, empty inventory, unknown or ambiguous target, GitHub outage, rate limit or rejected token | error | `1` |

A failed package does not stop the others. Their lines are printed all the same, so a script that gets status `1` can still use what is on standard output.

Authenticated live fetch uses `GITHUB_TOKEN`, then `GH_TOKEN`, then a decrypted config `github-token`. `outdated` does not prompt when every `api.github.com` read is a valid check-cache hit, including when a cached plan still needs work. Unattended `outdated` without a controlling TTY must set `GITHUB_TOKEN` or `GH_TOKEN` when a config envelope would otherwise need decrypt. GitHub rate-limit exhaustion and rejected tokens exit `1` after emitting any completed outdated lines.

For each DepsAndAssets package, after the version-gap lines, `outdated` prints one `PV -> removed` line per non-live version that `update` of that package alone would delete. The line has no lane label and no assets marker. Several revisions of one PV are one line, with the revision stripped. A version is left off that list when another on-disk ebuild still requires it, including a compile pin that an on-disk ebuild still names. A keep-set read or parse failure reports an error for that package and does not guess a removal; gap lines and a refuse line are still printed when the displayed plan has them.

A GitMv package without release channels keeps its newest non-live version and every version that another overlay ebuild requires, for example through a compile pin such as `~dev-lang/bun-bin-1.4.4`. Nothing needs the other versions, and `outdated` prints one `PV -> removed` line for each, after the version line if there is one:

```text
dev-lang/bun-bin 1.5.0 -> 1.5.1
dev-lang/bun-bin 1.3.14 -> removed
```

An ebuild that accepts any newer version, such as `>=dev-lang/bun-bin-1.3.6`, keeps no old version in the overlay. `outdated` judges by the ebuilds that are in the overlay now, so it does not list a version that a later `update` of another package will set free. When the ebuilds that may require a version cannot be read, the package reports an error and prints no `-> removed` line. The next `update` that selects the package [removes the listed versions](#update). Removing an ebuild uninstalls nothing: an installed copy stays on the system, but cannot be reinstalled from the overlay.

A package whose upstream publishes only an **apt repository** (`dev-util/claude-desktop-bin`) is checked against the repository's plain `Packages` index of each architecture. The version is the newest one that every index lists for the package, whatever the order of the entries. Entries of other packages, and versions that are not plain numbers separated by dots, are ignored. When an index cannot be read, has no usable entry for the package, or the indexes have no version in common, the package reports a fetch error and prints no line. `outdated` does not check the repository's signature; the package's [`smoke`](#smoke) checks do, before `update` publishes anything.

**Versions that wait for an architecture.** Some upstreams publish each architecture in an index or feed of its own: `dev-util/claude-desktop-bin`, `dev-util/grok-bot-bin` and `dev-util/kiro-ide-bin`. The manager uses the newest version that every architecture has. While one of them is behind, `outdated` and `update` log a warning:

```text
dev-util/grok-bot-bin: using 1.16.0 until every architecture has a newer version (amd64 1.17.0, arm64 1.16.0)
```

This is not an error, and it does not change the exit status. The package can still move to the version that the line names. The answer is not kept in the [check cache](#check-cache-outdated--update), so a later run sees at once that the last architecture has followed. When a feed cannot be read, the package reports a fetch error.

A GitMv package whose policy names **release channels** (`dev-util/claude-code-bin` follows `latest`, then `stable`) is checked against every channel's feed. Local versions rank newest first: the newest serves `latest` and the next serves `stable`, and a single version serves both. `outdated` prints one labelled line per channel whose version is not on disk, in policy order, then one `PV -> removed` line per local version no channel needs:

```text
dev-util/claude-code-bin 2.1.354 -> 2.1.355 (latest)
dev-util/claude-code-bin 2.1.345 -> 2.1.352 (stable)
```

When `stable` catches up with `latest` (the package holds `2.1.356` and `2.1.352`, and both feeds report `2.1.356`), the only line is `dev-util/claude-code-bin 2.1.352 -> removed`. When both channels move to the same new version, only the first channel gets the line, and the old `stable` version is a removal. A version that another on-disk overlay ebuild still requires is kept and not listed. A channel whose feed reports an older version than the one serving it is ahead: it logs a warning such as `dev-util/claude-code-bin: latest channel is ahead of upstream (2.1.356 > 2.1.355)` and gets no line, and its version is kept. If any channel's feed fails, the package reports a fetch error and prints no line.

Bun packages whose runtime ceiling comes from overlay `dev-lang/bun-bin` are previewed against the plan untargeted `update` would apply when a newer bun-bin would change that plan. When `dev-lang/bun-bin` is in the check set and its upstream latest is strictly newer than the on-disk bun-bin PV (GitMv-outdated), the consumer’s lines are that hypothetical plan: one gap line per lane, including `[assets reusable]` when that plan’s PV qualifies, then any `PV -> removed` lines. Those lines are not described as blocked on bun-bin, and there is no `category/package:` refuse line. When that hypothetical plan has no version gap and would delete nothing, the consumer prints nothing; bun-bin still prints its own unlabeled `LOCAL -> REMOTE` line when bun-bin itself is GitMv-outdated. When bun-bin is left out of the check and the plan would change, `outdated` prints those same hypothetical lines and exactly one `category/package:` line with the same refuse text `update` uses (`update dev-lang/bun-bin` or untargeted `update`). That report still exits successfully (`0`). `update` of only the consumer still exits `1`. If bun-bin’s upstream latest cannot be fetched, the consumer check fail-closes (error naming bun-bin) instead of omitting the package as current. When bun-bin is in the check set but is not itself GitMv-outdated, the consumer follows the on-disk plan.

**Architectures of an ebuild.** An ebuild names an architecture in `KEYWORDS` only when everything that it needs with its default USE flags exists there, in the managed Gentoo tree or in the overlay. A package with runtime lanes starts from the architectures of its lanes, and a GitMv package from a list in the manager. When only the architectures of a version change, `update` publishes the change as the next revision of that version, and `outdated` prints one line for it, however many lanes the version has:

```text
app-office/gridcraft 0.20.0 -> 0.20.0-r1 (drops s390, sparc: no media-libs/vulkan-loader, sys-apps/xdg-desktop-portal)
```

The part in parentheses names each change:

| Text | Meaning |
|------|---------|
| `drops s390: no media-libs/vulkan-loader` | The ebuild needs this package, and no version that it accepts exists on `s390`. Several packages can be missing. |
| `drops s390` | No lane of the package, or its list in the manager, has `s390` any more. |
| `adds arm64` | Everything that the ebuild needs exists on `arm64`. |
| `refuses nvenc on arm, riscv` | The USE flag `nvenc` needs a package that is missing there. |
| `requires gui on arm` | The flag is on by default, and turning it off needs a package that is missing there. |
| `frees nvenc on riscv` | The flag works there now. |

You do not have to do anything to bring an architecture back: when Gentoo or the overlay gets the missing package there, the next run prints `adds`. These answers are worked out in every run and never come from the check cache.

A flag that is off by default does not cost the package an architecture. The ebuild refuses the flag there instead, in lines that `update` writes and removes by itself:

```bash
# Flags without their dependencies on an architecture
REQUIRED_USE+=" arm? ( !nvenc ) riscv? ( !nvenc )"
```

Do not edit them. A rule for another reason belongs in another `REQUIRED_USE` line of the ebuild, which `update` leaves alone.

When the package also gets a new version, that version has the change, and only the usual lines are printed. A version that stays only because another ebuild requires it keeps its `KEYWORDS`. When no architecture is left, or a GitMv package has no download for an architecture on its list, the package fails with the reason and its ebuilds stay as they are.

**Upstream tags without a release.** For DepsAndAssets packages from GitHub, a tag newer than every local version is offered only when it has a published GitHub release that is neither a draft nor a prerelease. Upstreams push the tag before the release is built, and some move the tag again until then. Such a version is skipped, the next lower one is considered, and a message says so:

```text
dev-util/opencode: skipped 2.6.8: tag v2.6.8 has no full GitHub release
```

While the tag's commit is at most 24 hours old, this is an info message, which only `-v` shows. After 24 hours, or when the commit's date is unknown, it is a warning. It also stays an info message when the tag's commit is older than that of your newest version: some repositories have an old tag that only looks newer, such as badger's `v20.07.0` from 2020. If you know of a newer tag that `outdated` does not list, run `outdated -v PACKAGE`.

**Versions whose requirement cannot be read.** For DepsAndAssets packages, a version is chosen by the runtime it needs, which a file in its source states: `go.mod`, `Cargo.toml`, `package.json`, `sbcl.version`, a Python lock or `pyproject.toml`, or npm's `engines.node`. When a new version has no such file, or the file states nothing that can be read, that version is skipped and the older ones are still offered. One warning names the newest skipped version, the reason, and how many more were skipped:

```text
dev-util/codex: skipped 0.180.0 and 26 more: cannot evaluate cfg(target_vendor = "unknown") in tui/Cargo.toml
```

`outdated -v PACKAGE` lists every skipped version with its own reason. The warning does not change the exit status, and it comes back on each run until newer versions fill every lane.

**Which Python version decides.** `requires-python` is compared by the rules of PEP 440 with the version of a `dev-lang/python` ebuild in the managed Gentoo tree, without its `_p` level and revision. In each slot, a plain lane uses the newest version that is stable on its arch, and a tilde lane the newest version with any keyword on it. With `3.14.10_p1` stable and `3.14.11` testing, `>=3.14.11` gets slot `3.14` in the tilde lane and nothing in the plain lane. `<=3.13` does not admit `3.13.18`, so it gets slot `3.12`. Alphas, betas and release candidates of Python are left out. `===` and versions with an epoch or a local part count as a requirement that cannot be read.

**Gentoo ebuilds that cannot be read.** When a runtime ebuild in the managed Gentoo tree cannot be opened, is not valid UTF-8, or has a `SLOT` or `KEYWORDS` that cannot be read, that ebuild is left out, and each run that reads it logs one warning. The other versions still count, and the exit status does not change:

```text
skipped a Gentoo ebuild: dev-lang/python-3.12.16.ebuild:31: cannot read KEYWORDS: text after the closing quote
skipped a Gentoo ebuild: dev-lang/go-1.27.0.ebuild: withBinaryFile: permission denied (Permission denied)
```

When the directory of a runtime package cannot be listed, the packages that need that runtime fail with `cannot list directory` and the path, and the other packages go on.

You cannot repair a file of the Gentoo tree, but you can repair one in your overlay: an overlay `dev-lang/bun-bin` ebuild that cannot be read fails the packages that need Bun.

When planning reads such a version that is already in the overlay, the package fails instead, and `update` changes nothing in it:

```text
dev-util/beads: runtime-lane plan failed: cannot read what 1.4.2 in the overlay needs: tag v1.4.2 has no go.mod
```

Without the requirement, the manager cannot tell whether the version still belongs in the overlay, and skipping it would remove an ebuild that works. A failed download is not a skipped version: it always fails the package.

**Overlay files that cannot be read.** When `outdated`, `update` or `rebuild` cannot open a file of your overlay, or an ebuild or `Manifest` is not valid UTF-8, only the packages that need that file fail. The error names the file, every other selected package is still checked or updated, and the command exits with status `1`:

```text
dev-util/opencode: /path/to/overlay/dev-util/opencode/opencode-2.7.0.ebuild: withBinaryFile: permission denied (Permission denied)
```

Usually the package of the file is the only one that needs it. An unreadable `dev-lang/bun-bin` ebuild also fails the packages that need Bun, and an old version of a package is not removed while an ebuild that may still require it cannot be read. Repair the permissions or the content of the file, or restore it with `git checkout`, and run the command again.

The same goes for the directory of a package that cannot be listed or entered, or that is a broken link. Such a package keeps its name: you can select it or leave it out with `--exclude`, and it is never treated as removed from the overlay.

```text
dev-util/opencode: /path/to/overlay/dev-util/opencode: directory: permission denied (cannot enter the directory)
```

`list` prints the other ebuilds, logs an error for that package and exits `1`. `gencache` and `smoke` exit `1` before any work when such a package is among the selected ones. `gencache` also exits `1` without a commit when it cannot read an ebuild of a selected package.

A **category directory** that cannot be read, such as `sec-keys`, stops every command that reads the overlay, whichever packages you select. Without the names in it, the manager would take its packages for removed and propose wrong changes to others:

```text
cannot read the overlay: /path/to/overlay/sec-keys: directory: permission denied (cannot enter the directory)
```

**Moved upstream tags.** An ebuild that downloads a GitHub tag archive has a line `# Upstream commit: <commit>` above `SRC_URI`. When the tag now points to another commit, or no longer exists, `outdated` logs a warning with the version, the tag and the commits:

```text
dev-util/opencode: upstream tag v2.6.7 of 2.6.7 moved from commit adc7011… to e78283a…; run `rebuild dev-util/opencode` to accept the new source
```

The published version then no longer installs from a fresh download, because GitHub serves another archive than the Manifest records. Look at what changed upstream, then run [`rebuild`](#rebuild) for the package. Neither message changes the exit status, and an ebuild without the commit line is not checked. Results from the check cache give the same messages.

**Targets:** zero or more package arguments as `category/package` or an unambiguous package name (same form as `update` / `gencache`). With no arguments, every discovered package is checked. With one or more targets, only the selected packages are checked.

**Flags:** `--refresh` forces live check/plan work (ignores the check cache for reads) and a managed Gentoo tree sync. It still uses [upstream files stored by commit](#stored-upstream-files). `--exclude 'PACKAGE ...'` accepts a whitespace-separated list of package tokens in that same form. Quote multiple tokens as one shell argument. An unquoted second word is a positional target. Replace `--exclude a,b` with `--exclude 'a b'` or `--exclude a --exclude b`. Those tokens are subtracted from the positional targets, or from the whole inventory when none are given. A non-empty removal logs one warning. An empty selection is an error.

```bash
# All discovered packages
just run outdated
just run -v --net-jobs 4 outdated

# One or more packages
just run outdated dev-util/crush
just run outdated crush dolt
just run outdated caddy-analyzer

# Force live network checks and a Gentoo tree sync
just run outdated --refresh

# Skip one package
just run outdated --exclude 'dev-util/codex dev-util/crush'
```

### `update`

Apply updates for packages that need work: rename or rewrite ebuilds, regenerate Manifests with Portage `ebuild`, regenerate package-scoped Portage `egencache` md5-cache, and create GPG-signed git commits in the overlay (ebuild/Manifest and `metadata/md5-cache/` paths together). Each unit is [smoke-tested before it is published or committed](#gated-publishing), and each commit is [pushed](#overlay-push-and-sync-requirements). For packages under the **DepsAndAssets** technique (Go vendor, npm/Bun deps, Cargo crates, Sbcl/Autolith deps, Uv deps, or Pdm deps), it may also materialize cache/vendor/crates/deps tarballs and publish checksums/releases under `assets-path` (requires a resolvable GitHub token). **Full-path** materialize runs in the Gentoo Docker image; reuse downloads and verifies an existing assets release on the host and needs no toolchains in the image and no host `go`/`npm`/`bun`/`sbcl`/`pycargoebuild`. Every Manifest and md5-cache, on the full-path, reuse, GitMv and prune paths alike, is generated in the [Portage tools container](#portage-tools-container), not on the host. During a full-path unit a named `mndz-mat-…` container is visible to `docker ps` / `docker stats` and is removed when that unit finishes.

A GitMv package with **release channels** (`dev-util/claude-code-bin`) gets one unit per channel line that [`outdated`](#outdated) prints, in policy order (`latest`, then `stable`). Each unit writes `<pn>-TO.ebuild` with the body of the newest local ebuild (by PV, then revision), so a `-r1` fix reaches every new version, and passes its own gate before its own signed commit `category/package: TO`. A unit deletes the ebuilds of the version it moves away from in the same commit, unless another channel still needs that version or a later unit of the same run starts from it. A version that no channel needs and no unit deleted (as when `stable` catches up with `latest`) is removed afterwards by the same gated prune unit DepsAndAssets packages use, in its own `category/package: prune obsolete ebuilds` commit. When a channel unit fails or is held, later channel units and the prune do not run. A unit's dirty check covers the ebuild it copies, the new ebuild, every ebuild it deletes, and the package `Manifest`; a previous unit's commit in the same run does not make it dirty. The channels' versions come from the check cache when `outdated` stored them within the TTL.

**Architectures:** a version whose [architectures or refused USE flags](#outdated) change, and nothing else, is published as its next revision under the same rules as every other unit: it is smoke-tested, committed and pushed, and the revision before it goes in the same commit. After the push, `update` prints the line that `outdated` printed for it. A dependency on another overlay package counts with the architectures that this package had when the run started, so a package that needs it can follow in the next run.

**Versions that nothing needs:** as the last step of a run, after every selected package has finished, `update` removes the versions of GitMv packages without release channels that [`outdated`](#outdated) lists as `-> removed`. It decides again from the ebuilds committed at that point, so a version whose last pin moved in this run goes in the same run. It first smoke-tests the versions that stay, then removes the others in one signed commit `category/package: prune obsolete ebuilds`. Such a version is reason enough for a run to do work. Only selected packages are cleaned up: `update dev-util/opencode` can move the last pin away from an old `dev-lang/bun-bin`, but leaves `dev-lang/bun-bin` as it is until a run selects it. No other package waits for a removal. A removal that fails or is [held](#held-units) keeps the versions, and `update` exits `1` naming the package; the commits made before it stay. A run that is stopping, or whose publishing has halted, starts no removal, and neither does a package whose own check or update failed; a later run removes the versions.

For every version that `update` removed and pushed, of any package, it prints one `PV -> removed` line after the package's version lines:

```text
dev-util/opencode 2.6.7 -> removed
dev-lang/bun-bin 1.4.4 -> removed
```

**Targets:** zero or more package arguments as `category/package` or an unambiguous package name. With no arguments, every inventory package is planned; packages that need work are mutated and others soft-skipped. Explicit targets that do not need work are soft-skipped. A package that is newer than upstream is soft-skipped with a warning such as `dev-lang/bun-bin: local version is ahead of upstream (1.5.0 > 1.4.4)`. Account packages (category `acct-user` or `acct-group`) are left out without a warning, also when named as targets.

**Flags:** `--refresh` forces live latest fetch / deps plan (ignores the check cache for reads) and a managed Gentoo tree sync. It still uses [upstream files stored by commit](#stored-upstream-files). After a successful apply, the package’s cache entry is rewritten with the post-apply fingerprint when caching is enabled. `--exclude 'PACKAGE ...'` accepts a whitespace-separated list of package tokens (`category/package` or an unambiguous package name), subtracted from the positional targets, or from the whole inventory when none are given. A non-empty removal logs one warning. An empty selection is an error. `update` does not pull an excluded package back into the selection. `--exclude dev-lang/bun-bin` leaves bun-bin an unselected ceiling provider and does not add bun-bin back. A dirty ensure-emerge atom is still checked when the materialize recipe will emerge it.

`update` logs the same messages as [`outdated`](#outdated) for upstream tags without a full release, for versions whose requirement cannot be read, and for moved or missing tags. It writes the `# Upstream commit:` line into every ebuild that downloads a GitHub tag archive, and checks that the archive in the Manifest was made from that commit. A cached archive from another commit is downloaded again. For a new revision of a published version, the archive must also be the file that the Manifest records; if GitHub now serves other bytes, the version fails and the message names the `rebuild` command. If the tag moves during the run, the version fails before its smoke gate. A newer version of a package with a moved tag is applied as usual. A new revision of the version whose tag moved is refused, because it would publish the new source without your approval: the version fails before any write, and the message names the [`rebuild`](#rebuild) command.

`update` reads and sets variables in ebuilds in every form that the shell allows: with double quotes, with single quotes or without quotes, on one line or on several, and with a comment after the value. It changes only the value that it sets. Everything else in the ebuild stays as it is, including the comment. When it cannot tell where a value that it needs ends, or the value is joined from several parts such as `"~amd64"${EXTRA}`, the package fails, its ebuild is not written, and the other packages go on:

```text
dev-util/ralph-tui-1.0.0.ebuild:2: cannot read KEYWORDS: text after the closing quote
```

Write such a value as one quoted text to repair it. A dependency variable (`DEPEND`, `RDEPEND`, `BDEPEND`, `PDEPEND` or `IDEPEND`) that cannot be read stops the commits of every package, because the check of the whole overlay before each commit needs it.

When `update` aligns the runtime that a package needs, such as `>=dev-lang/go-1.26.5:=`, it changes only the atoms of exactly that package in dependency variables, and in variables that those refer to. It keeps further USE flags. It refuses a blocker, an upper bound and a version pattern on the runtime, because it cannot tell what they should become. An upper bound is refused even when the new version satisfies it:

```text
dev-util/crush-0.99.0.ebuild:12: cannot align !<dev-lang/go-1.2 in BDEPEND: it blocks the package
dev-util/crush-0.99.0.ebuild:12: cannot align <dev-lang/go-1.27 in BDEPEND: it is an upper bound
```

When `update` moves a Python package to another slot, it changes the `dev-lang/python` atoms, the elements of `PYTHON_COMPAT`, and the `/usr/bin/python3.13` paths in commands. Comments stay, so check whether one still fits. Each element of `PYTHON_COMPAT` must name one slot, such as `python3_13`. A free-threaded one, such as `python3_13t`, stays. With anything else, or without the array, the package fails and its ebuild is not written:

```text
dev-util/codex-as-mcp-2026.6.29.1.ebuild: cannot set PYTHON_COMPAT: python3_{12..14} is not a single slot
dev-util/codex-as-mcp-2026.6.29.1.ebuild: cannot set PYTHON_COMPAT: the ebuild has no array that names a slot
```

Storytold craft apps (the `storytold` Cargo GitTag packages such as `app-text/pdfcraft`) do not use `GIT_CRATES`. Full-path materialize vendors every git package in the app's `Cargo.lock` into its crates tarball, one directory per locked revision under `cargo_home/git/`, plus a `cargo_home/git/sources.toml` of Cargo source replacements. The written ebuild calls `mndz-cargo_git_sources` from `src_prepare`. Because each revision is vendored separately, a lock that pins one crate name at several revisions works. A vendor failure hard-fails the unit with a message that begins `cargo git vendor failed:` and names the git URL and reference, or the duplicate package, its version and both sources. `harfbuzz-subset-sys` compiles files from the root of its repository, so it keeps its repository path (`cargo_home/git/harfbuzz-<commit8>/rust/harfbuzz-subset-sys`) and the tarball also has that repository's `src/` and `COPYING`. A commit without one of those paths fails with the same `cargo git vendor failed:` prefix, the git source and the missing path. So does any vendored package whose build script has a string literal beginning with `../` that the tarball lacks; that message names the package, its git source and the path. After packing, an offline locked `cargo metadata` checks the vendored set, and a failure there begins `cargo offline resolve of vendored git sources failed:` and carries Cargo's error. Reusing a craft app's crates release that was packed before vendored git sources hard-fails before any mutation; remove that release so the full path can republish it.

A craft app whose tag has a `craft-i18n.rev` also gets the translations and proofing data of that `storytold/craft-i18n` commit. Full-path materialize packs the app's own catalogs, the shared `common.tsv` of the same locales, `language-data/`, `ATTRIBUTION.md` and the license files under `cargo_home/craft-i18n/` in the crates tarball. The written ebuild lists the catalogs as Gentoo language tags in `CRAFT_LANGS`, before `inherit`, and calls `mndz-cargo_language_data` after `mndz-cargo_git_sources`. `mndz-cargo.eclass` turns the list into `l10n_*` USE flags that are on by default, so a user's `L10N` selects the compiled-in languages. A catalog whose flag is off stays when a `build.rs` in the app's source names it by a fixed path (`locales/<locale>/`), because the build reads it whatever `L10N` selects; the build output then says `Keeping the <locale> catalog: its language is off, but a build script reads it.` An app that compiles its translations from its own source, such as cadcraft 0.22.1, has the same languages whatever its flags are. The manager writes both on every rewrite and removes them when a version has no `craft-i18n.rev`; do not edit them by hand. A pin that is not a full commit, a failed fetch, a commit with no catalog for the app or no `language-data/`, or a locale with no tag in the managed tree's `profiles/desc/l10n.desc` hard-fails the unit with a message that begins `craft language data failed:`. Reusing a pinned version's crates release that has no catalogs for the app hard-fails before any mutation with `assets release <release> has no language data:`; remove that release so the full path can republish it. A committed ebuild without `CRAFT_LANGS` is not work for `outdated` or `update` by itself.

Other Cargo packages that use `GIT_CRATES`, such as `dev-util/codex`, fail when `GIT_CRATES` would need multiple checkouts for one crate name. The diagnostic lists the package, target PV, and conflicting revisions. Lock conflicts fail before container work, and generated or reused ebuilds are also checked before they can be written. Each selection of an affected release reports the failure again.

A uv package, such as `dev-util/codex-as-mcp`, gets its Python dependencies as sdists, each checked against the SHA-256 in `uv.lock`, or in PyPI's answer for a build backend. That works only for dependencies from a package index. A dependency that would be installed from git, a local directory or archive, a direct URL, an editable or workspace path, or a local index has no such download, so the unit fails before the first download with a message that begins `uv dependencies from outside a package index cannot be packed:` and names every such dependency and where it comes from. A lock may still contain one that is not installed on Linux.

```bash
# All packages that need work
just run update

# One or more packages
just run update dev-util/crush
just run update crush dolt
just run update net-analyzer/caddy-analyzer

# Common operator flags
just run --jobs 2 -v update
just run --jobs 1 --make-jobs 1 --xz-threads 1 update
just run --no-progress update category/package
just run update --refresh

# Skip one package. bun-bin stays out of the selection.
just run update --exclude dev-util/codex
just run update --exclude dev-lang/bun-bin
```

`update` runs a **plan phase** first (using the check cache when enabled, same needs-work rules as `outdated` / apply; planning runs up to `--net-jobs` packages at once, while `--jobs` bounds the package execution slots used after planning), then the overlay **dirty preflight** (see below). Then conditional assets/token checks for packages that need work, reuse vs full classification, materialize-image checks when any unit is full path, the free-space gate, then concurrent mutate/apply. Spine tools (`git`, `gpg`, `docker`), layout / manager-distfiles probes, and the managed Gentoo tree sync run before plan. When at least one package that needs work will attempt `DepsAndAssets`, it also checks that `assets-path` is a git work tree, that `origin` parses as `github.com/{owner}/{repo}` (SSH or HTTPS), and that a GitHub token can be resolved. GitHub Releases and assets `SRC_URI` use that origin `{owner}/{repo}` (not a hardcoded GitHub owner or repository name). Overlay commits are signed; ensure the overlay (and assets) repos have `user.signingkey` configured for GPG.

**Dirty preflight.** After planning and before it changes anything or builds an image, `update` looks for uncommitted changes (edited, staged, untracked or deleted files) in these directories of the overlay, and exits `1` naming them when it finds any:

- **Each selected package**, unless its planning failed. A package that failed is not touched in this run, so its uncommitted changes stay as they are and do not stop the others. For example, a damaged ebuild that you are still editing fails only its own package.
- **The overlay tools of the materialize image**, when the run needs the image: `dev-lang/bun-bin`, `dev-lisp/qlot` and `dev-build/node-gyp`. This covers the tools that this run needs and those that the existing image already contains, because a rebuild installs both again.
- **`dev-lang/bun-bin`**, when a selected package that uses Bun needs work, even if the run needs no image. The versions and architectures of such a package are chosen from the `dev-lang/bun-bin` ebuilds on disk, and an uncommitted edit would lead to a commit that does not fit the committed ebuilds.

So `update dev-util/opencode` can stop because of `dev-lang/bun-bin`, which you did not select. Commit the change or restore the directory to git `HEAD`, then run the command again. Other files, such as a `README.md` at the root of the overlay, do not stop the run.

An overlay file or package directory that [cannot be read](#outdated) fails only the packages that need it. The others are updated, and `update` exits `1` naming the failed ones. When the run needs the materialize image, or has to build the missing image for the Portage tools again, an ebuild of one of its overlay tools that cannot be read ends the whole run before any change instead, because the image cannot be built without it.

The `--jobs` limit covers package work and shared smoke setup, even with `--no-progress` and `--no-metrics`. Setup uses one slot at a time to [remove leftover containers](#overlapping-commands-and-leftovers), remove leftover snapshots, prepare each smoke image, create the Gentoo tree snapshot, probe each sandbox and maintain the compile cache when enabled. Each operation queues separately with priority for work that unblocks other steps. Waiting for the cache lock, a slot or setup to finish uses no job. Snapshot creation releases its slot before testing, so a gate can use the snapshot with `--jobs 1`.

If the winning token is the encrypted config envelope, `update` prompts once on a controlling TTY for the wrap password when this run will call `api.github.com` (live latest fetch, `/rate_limit` health, or assets-repository release lookup/create/upload) and keeps the decrypted token for that run. A cached lane plan that still needs work still prompts, because that apply looks up or publishes an assets release. GitMv-only updates with a full check-cache hit and no assets GitHub access do not decrypt. Unattended `update` must set `GITHUB_TOKEN` or `GH_TOKEN`. GitHub rate-limit exhaustion and rejected tokens abort plan/mutate with exit `1`.

Untargeted `update` plans Bun consumers against the selected bun-bin **remote** when bun-bin needs work (hypothetical overlay ceilings), and applies those consumers after bun-bin’s signed overlay commit **without** rediscovering ceilings from disk in the same run. Independent packages (mise, beads, grok-build-bin, …) may overlap bun-bin under `--jobs`; a withheld consumer does not occupy a job slot while waiting. When ensure ran, bun-bin’s signed overlay commit is created after that ensure attempt and its smoke gate have both finished (a failed ensure does not skip the commit; a failed gate does); GitMv-only bun-bin commits right after its gate. Withheld consumers become eligible at that commit. Its push occupies one slot until completion, so consumer preparation can overlap the push when another slot is free. The next overlay commit waits for the push result. `update ralph-tui` while bun-bin is unselected **does not** pull bun-bin into the selection: if a newer bun-bin would change ralph’s plan (or bun-bin’s latest cannot be fetched), ralph hard-fails naming `dev-lang/bun-bin` with recovery `update bun-bin` or untargeted `update`.

After each signed overlay commit, retained overlay ebuilds’ dependencies on other overlay packages remain satisfiable (no consumer ebuild naming a provider PV the tree no longer has). DepsAndAssets prune of a provider will not drop a PV that a remaining consumer ebuild still requires. GitMv will not rename away the only PV that still satisfies a remaining consumer pin, except that overlay `dev-lang/bun-bin` **compile pins** (`~dev-lang/bun-bin-<PV>` from packages such as opencode; `=` also still add-keeps) are **added-and-kept**: latest is added as `SLOT="0"` (`/usr/bin/bun`) and the pin PV stays as `SLOT="${PV}"` (`/usr/bin/bun-<PV>` only). Other GitMv packages (for example usage exact pins required by hk) still hard-fail instead of copying the old ebuild aside. `update PACKAGE` of a consumer whose to-be-written ebuild is unsatisfied, while that overlay provider is unselected, hard-fails the consumer and names the provider; it does not pull the provider into the selection. This is distinct from overlay wait-edges: Bun consumers still wait on bun-bin for runtime-lane ceilings; Cargo packages such as hk and mise are not withheld on `dev-util/usage` as a runtime-lane wait-edge (they may still wait at overlay write if a usage atom would otherwise be unsatisfiable).

Before signing, `update` checks all retained non-live ebuilds against the exact candidate tree. An unsatisfied dependency is reported with the consumer path, the atom, and whether the problem was already present in HEAD. Repair inherited violations before attempting unrelated updates. A DepsAndAssets provider gets one prune attempt per run, as part of its own work. If a committed consumer still needs an extra version at that point, the version stays until a later eligible update can prune it.

#### Free space, `TMPDIR`, and concurrent materialize

Heavy `DepsAndAssets` work (clone, language package download, tarball pack) and reuse downloads write under a **product temporary workspace** on the effective temp root — **`TMPDIR` when set and usable**, otherwise the system default (often `/tmp`, which may be a small tmpfs). Free-space checks still measure that root’s filesystem (not a separate device for the workspace subdirectory). Manager distfile fetches for `ebuild … manifest` write under the effective manager distfiles path (XDG cache by default), not under the temp workspace.

Layout (one run root per `update` process that opens heavy temp work). Run ids are ISO 8601 **basic** local time with numeric offset, pid, and a short hex suffix — for example `20260810T154207-0700-4242.a8f3` (no `:`, so POSIX `PATH` walks stay valid):

```text
$TMPDIR/mndz/overlay-manager/<run-id>/
  <category>/<package>/<pv>-full|reuse/
    out/    # staged distfiles / downloaded assets
    work/   # clones, language caches, pack stages
```

Lifecycle:

- A unit that **succeeds** or **soft-skips** is deleted immediately (so concurrent `--jobs` reclaim space as packages finish).
- A unit that **hard-fails** is **retained**; the error message includes the absolute unit path for investigation. A `pycargoebuild` hard-fail leaves `pycargoebuild.log` in that retained unit directory and names that path in the error. A crate staging hard-fail leaves `crate-staging.log` in that retained unit directory and names it in the error. A git vendor hard-fail leaves `git-vendor.log`, with the output of every `cargo vendor` run, in that retained unit directory and names it in the error; a successful vendor step leaves no log.
- If the whole run has **no hard-fail**, the run root is removed and empty `mndz/overlay-manager` / `mndz` brand directories under the temp root are pruned.
- Residuals after a hard-fail or process crash may be removed manually (for example `rm -rf "$TMPDIR/mndz/overlay-manager/<run-id>"`).

After planning which packages **need work**, and after classifying each heavy unit as **reuse** or **full path**, `update` estimates free-space need only for those heavy units—not a full-path estimate for every inventory package on bare `update`. Estimates use prior overlay **Manifest `DIST` sizes** and/or GitHub release asset **`size`**: reuse uses near-exact asset size (or Manifest/floor when size is missing); full path multiplies baseline by ecosystem expansion factors; both add a fixed **256 MiB** safety margin. Under `--jobs N` it requires free space for both the largest single unit and the sum of the up to **N** largest unit needs on each hard-check filesystem (temp and manager distfiles; merged when they share one device). Multiple sequential PVs within one package contribute the **largest single-PV** need to concurrent sum, not the sum of all PVs. `DepsAndAssets` units also count the upstream distfiles their `ebuild … manifest` run fetches into the manager distfiles path beside their own assets (for a Cargo package, the source tarball and git-crate tarballs). That figure comes from the expanded `SRC_URI` in the metadata cache of the package's newest local version, with sizes from its Manifest, and adds one safety margin per unit; when the cache or a size is missing it falls back to the largest non-asset `DIST` size, then to a fixed floor, and the run prints a warning naming the package. A manager distfiles device that is nearly full can therefore refuse a run it previously admitted; free space there or set `distfiles-path` to a roomier disk. Distfiles already present under the manager path do not add reservation. Prune-only work and plan/classify hard-fails do not contribute units.

If free space is insufficient for the planned needs-work units, `update` **hard-fails early** with the path, free vs need, and remediation hints (free space, set `TMPDIR` to roomier disk storage such as `$HOME/local/tmp`, or lower `--jobs`). That is intended to prevent mid-materialize `no space left on device` when the planned concurrent work already cannot fit.

During `update`, `--jobs N` also limits the combined number of live materialize and smoke containers. With two jobs you can have one of each, or two of either kind, plus the shared Portage tools container. Image builders use execution slots and are excluded from the live container count. If removal fails, the update blocks new package containers because the old one may still be running.

A prepared unit keeps its job and container through compression and cleanup. It takes the single compressor immediately when available. Otherwise requests run in arrival order, including providers. Each additional archive takes a new turn. With one job, queued packages wait until that job is released. Dependency, disk, image, repository lock and execution waits use no job.

During mutation, disk reservations follow the current PV across execution-slot waits. Admission rechecks live free space on the temp and manager distfiles devices, including the effect of retained workspaces and cached distfiles. A package's reservation for copying built distfiles into the manager distfiles path ends when the copy ends, whether it finished, failed or was cancelled, and its reservation for the manifest fetch ends when `ebuild … manifest` ends; later admissions then rely on live free space, so a package waiting for a dependency does not count bytes it has already written. A package waiting for disk capacity yields its execution slot so other packages can finish and free staging space.

The staging estimate excludes runtime smoke snapshots, writable container layers, and shared smoke caches. Run metrics record available space on those container filesystems when the smoke run ends. These readings describe space at the time of sampling, while builds can consume more space earlier.

When `update` will `docker build` the materialize image, it also checks free space where Docker keeps image layers and the BuildKit cache: the **Docker data-root**, or, when Docker uses a system **containerd** (not the engine-bundled one), containerd's data root, which then holds both. Those directories are discovered from live Docker/containerd configuration rather than a hardcoded `/var/lib/docker`. Insufficient space names the probed path(s), the role (**image layers** versus **build cache**), and free versus need. The overlay tree bind-mounted into the build is not part of that image-storage check.

```bash
# Prefer a disk-backed temp root when /tmp is a small tmpfs
TMPDIR=$HOME/local/tmp just run update

# Or reduce concurrent materialize pressure
just run --jobs 1 update
```

If md5-cache is **missing**, hard-fail recovery is `gencache category/package`. If `_md5_` **mismatches**, use `gencache --force category/package`, then retry `update`.

#### Gated publishing

Every unit that needs work is **smoke-tested in both smoke types, native and prefix, before anything about it is published or committed**. This includes prune-only work. There is no option to skip this gate or to leave out a type. For a GitMv or DepsAndAssets PV unit the order is:

1. build and seed all full-path distfiles, obtain existing release assets for reuse, or rename for GitMv;
2. write the ebuild as needed, run `ebuild … manifest` in the Portage tools container, compare the managed distfile SHA512 records with the local inputs, and run package `egencache` there;
3. **smoke gate**: the runs [`smoke`](#smoke) would plan for the unit's new PV alone, one per distinct lane ceiling it serves, with the package's smoke checks: for each ceiling a native run, then a prefix run that starts only after the native run passed (a failed native run fails the gate without a prefix run, and a package declared prefix-unsupported passes the prefix part with its skip recorded). An ebuild with language flags also has a native run [with languages off](#smoke), and a gate that fails there names the `(languages off)` run;
4. assets sidecars, assets commit, push, and GitHub release (full path only);
5. download of each published asset at the exact URL in the ebuild, compared with the Manifest's size and hashes (full path only);
6. signed overlay commit;
7. overlay `git push`.

**Arm64 build of opencode:** the smoke gate runs on the host's architecture only, but one `dev-util/opencode` archive serves amd64 and arm64. So before step 1 packs that archive, `update` builds opencode's arm64 program from the same packages inside the materialize container, on any host. It does not run the program and throws it away; the check shows that the program builds on arm64, not that it works there. Each new version downloads Bun's arm64 program for this, about 77 MB. During the check the row reads `building for arm64`. If it fails, the unit fails with `arm64 build failed:` and the last lines of the build's output, which name a missing package or a refused Bun version, and nothing is packed or published. A failed download fails the unit in the same way; run `update` again. A reused release is not checked.

A [release-channel](#update) unit follows the GitMv order: it writes its new ebuild, gates that version, and commits it before the next channel unit starts.

After the PV or channel units succeed, a prune that removes ebuilds regenerates Manifest and package cache, then gates the exact deletion candidate before a separate signed commit and push. It publishes no assets. The prune gate tests every retained non-live version, including versions kept for another package's exact dependency, using the same host keywords and lane rules as `smoke`. Keyword skips are reported; a prune fails if no retained version can run or a planned run fails. Multiple retained versions and distinct lane ceilings can require several sequential smoke runs and substantially increase the time for a prune, including a prune-only update.

A missing or mismatched runtime, unresolved probe or failed installed-package query fails the smoke gate at `dependencies`. The unit is held before publication. See the run’s `runtime.log` for evidence.

Expect each `update` that does work to take noticeably longer: a native and a prefix smoke run per lane ceiling per PV unit, plus one more native run for an ebuild with language flags and one ceiling. Prefix runs are slower because nothing comes from a binhost; the prefix binary-package volume and compile cache absorb repeated dependencies. Independent gates can run concurrently up to the package slot count. A unit waiting for a slot or for another selected package its new ebuild depends on (`DEPEND`/`BDEPEND`/`RDEPEND`/`IDEPEND`/`PDEPEND`), holds no `--jobs` slot. That dependency wait ends when the dependency commits, fails, or is held, and the gate then tests against whatever `HEAD` holds. Dependency cycles fail every unit in the cycle. A gate that fails (including a full container disk, or a PV not keyworded for the host) is not retried in the same run.

Each gated run mounts a read-only candidate tree built from the committed overlay and the unit's exact ebuild, Manifest, and cache changes, including deletions. Distfiles the unit built but has not yet published are served to the gate by a **fetch shim**: Portage still computes the exact `SRC_URI` an end user would, and its `FETCHCOMMAND`/`RESUMECOMMAND` call a small script that copies the staged file for a URL under a release tag the unit will publish and fails with the full URL if that file is missing. Portage’s stock fetch and resume commands handle published dependency assets and other URLs. Portage verifies every file against the Manifest as usual. Reuse-path units stage nothing and fetch their published release. A local Manifest mismatch names the distfile and stops the unit before the gate and any assets publication.

If another commit lands after a unit passes smoke, `update` rechecks closure against the latest candidate before signing. The passed gate stays valid unless the latest candidate differs from the smoked one on a path the gate could observe: the unit's own package directory and md5-cache entries, every overlay package its dependencies reach (transitively, through every retained non-live ebuild), and every path outside a package directory (`eclass/`, `profiles/`, `licenses/`, `metadata/` other than the per-package cache, and root files). A concurrent commit that touches only other packages does not invalidate the gate, so units that finish together do not reject each other.

A unit whose gate went stale is gated **once more**, automatically, against the latest candidate. That one re-gate covers both checks: the one before assets are published and the one before signing. A unit whose assets are already published is re-gated against its published release instead of its staged distfiles. While it runs, the unit's row reads `smoke testing again: candidate changed`. A re-gate that fails is final and holds the unit as `gate`. A unit that is stale again after its re-gate is [held](#held-units) as `stale-gate`, naming the first changed path and any assets already published, instead of starting a third smoke run. A closure violation in the latest candidate rejects the unit whether or not its gate is stale; the manager then restores owned paths whose prepared contents are still intact, reports any conflicting paths it leaves in place, and lists any assets the unit already published.

Whenever a package needs work, including prune-only work, `update` checks before any change that it has **Docker Engine 28.0 or newer with the containerd image store** and a host architecture the [prefix type](#prefix-smoke-image) supports (amd64, arm64, or ppc64le), and exits `1` naming what is missing. It then builds or reuses the native [smoke image](#smoke) and the [prefix image](#prefix-smoke-image), takes one Gentoo tree snapshot, and runs the sandbox probe of each type; this overlaps the first units' build work. On a host with no prefix image yet, the first `update` with work waits for the prefix bootstrap (several hours) before its first gate, so run `smoke --type prefix` once ahead of time. When nothing needs work, `update` checks none of this and builds neither image. If any of it fails, no further unit starts and units already in progress fail at their gate. Gated runs use the [smoke compile cache](#smoke-compile-cache); `update --no-compile-cache` runs them without it. Gate logs are under `smoke/logs/<run-id>/` like `smoke`'s, and a held entry records prefix runs with the lane `[prefix] …`.

```bash
# Gate without the per-package compile cache
just run update --no-compile-cache hk
```

#### Overlay push and sync requirements

`update` resolves the current overlay branch's configured upstream before SSH setup. For example, local `main` tracking `upstream/stable` uses the `upstream` remote and `refs/heads/stable`. The remote must have mirror mode disabled and exactly one effective push URL, identical to its effective fetch URL after Git's URL rewrites. The endpoint must be a GitHub SSH or web URL. The overlay fetch and push share the assets push's `ssh-identity` and session SSH agent, so **`ssh-identity` is needed whenever there is work**, including GitMv-only runs.

If preflight refuses the target, check out a branch if HEAD is detached. Set or repair tracking with `git branch --set-upstream-to=<remote>/<branch>`. Inspect the effective URLs with `git remote get-url <remote>` and `git remote get-url --push --all <remote>`. Fix split or duplicate entries in the remote's `url` and `pushurl` settings or the applicable `url.*.insteadOf` and `url.*.pushInsteadOf` rules. Use the canonical GitHub repository URL if the endpoint is unsupported or cannot be bound. Disable `remote.<remote>.mirror` or choose a non-mirror upstream.

Before any mutation, `update` fetches the resolved destination branch and compares its fresh commit with the local branch. A missing or unfetchable destination fails even if a cached tracking ref matches. Restore the destination branch or configure a reachable upstream. Ahead, behind, or diverged branches also fail with exit `1` and a diagnostic naming the commits involved. Reconcile the branches or publish outstanding local commits to the intended upstream before rerunning `update`. When assets publication requires the assets worktree, its upstream sync check also runs.

After each unit's signed commit, `update` pushes that commit ID to the checked endpoint and fully qualified branch ref. Pushes run in commit order, with one destination ref per push and no force, tag following, or recursive submodule pushes.

If the push is rejected or GitHub Git Operations refuses it, the signed commit stays local and the run exits `1`. All further publishing stops. Units already in progress run their gate and are then held. Once the cause is resolved, use the exact shell-escaped recovery command in the error. Its command-line Git URL settings bind it to the checked endpoint, and its refspec names the kept commit and the destination branch. If the upstream advanced, inspect and reconcile the histories before choosing how to publish the local work.

#### Signing and SSH session agents

Signed commits use a private GnuPG home for the run with its own `gpg-agent`; the passphrase is never cached in the desktop agent. When the run will sign, the operator is prompted once before that signed work, including before the image build; a commit that overlaps the build does not prompt again. The GPG passphrase prompt appears as soon as that unlock starts and does not time out while the operator is away. The key then stays unlocked for the rest of the run, however long it lasts, so the GPG passphrase is asked for once per run.

If a signed commit after package work has started does find the key locked (for example because the session agent was killed), the prompt that opens alerts the operator: a terminal bell, plus a desktop notification ("GPG passphrase needed", naming the terminal) when `notify-send` can show one. Both repeat every 5 minutes until the prompt is answered or fails, and each notification replaces the previous one. The prompt at the start of the run never alerts.

The session `gpg-agent` stops with the run. A normal exit, Ctrl-C, or SIGTERM stops it during cleanup. If the process ends without cleanup (a [third stop press](#stopping-update), SIGKILL, a SIGKILL to its whole process group, or a kill that also takes its helper process, as `pkill -9 mndz-overlay-manager` does), the agent exits on its own within 15 seconds, so no agent is left holding the passphrase.

Pushes use the `ssh-identity` key. An agent on `SSH_AUTH_SOCK` that already holds that key is reused and left alone: the run adds nothing to it and does not stop it. Otherwise the run starts its own `ssh-agent` and adds the key once, with no lifetime limit, so a push late in a long run does not prompt again. That agent stops with the run in the same cases as the GPG agent: during cleanup, or on its own within 15 seconds when the process is killed without cleanup.

**Closing the terminal.** Closing the terminal while `update` applies packages is a [stop press](#stopping-update), counted once however many hangups arrive. The terminal is gone by then, so the activity panel stops drawing, and everything the run and its child processes write afterwards, including the stop notices and the error naming each held entry, goes to `hangup.log` in the run's [metrics directory](#run-metrics). Under `--no-metrics` that output is discarded. A run started under `nohup` ignores the hangup: closing its terminal does not stop it, and it finishes as if the terminal were still open.

#### Stopping `update`

While `update` applies packages, Ctrl-C, SIGTERM and a terminal hangup are stop presses, and the three share one count. Each press goes further:

1. **First press:** the run stops. Package work is cancelled and its smoke and materialize containers are removed, each unit with uncommitted overlay changes is [held](#held-units) with reason `interrupted`, the session agents stop, `run.jsonl` ends with outcome `interrupted`, and the command exits with status 130.
2. **Second press:** the cleanup that has not finished is skipped: removing containers and images, and waiting for those removals. Units in flight are still held, and the command still exits with status 130. The next run [removes the containers and images left behind](#overlapping-commands-and-leftovers).
3. **Third press:** the program quits at once with status 130, even while a shutdown step is stuck. Units not yet held keep their uncommitted overlay changes. The next `update` that selects such a package names it, leaves its files as they are and exits `1`: at the [dirty preflight](#update), or because planning of the package fails. Only this press can leave overlay changes in place.

Each press prints one line on standard error right away, saying what the run is doing and what another press does:

```text
Stopping: holding units in progress. Press Ctrl-C again to skip container cleanup, a third time to quit at once.
Skipping cleanup; still holding units. Press Ctrl-C again to quit at once and leave overlay changes in place.
Quitting without finishing holds. Overlay changes may be left in place; the next update's dirty preflight names them.
```

The lines stay in the scrollback after the activity panel clears. For SIGTERM and a hangup they name the signal instead of Ctrl-C.

While the activity panel is up, it shows the stop as well. Its header says the run is stopping and what another press does. Rows that were running show `STOPPING`, then `HOLDING` while their unit is held, and then stay as `FAILED` rows with reason `held: interrupted`. Rows that had not started show `not started`. Per-unit messages naming the held entries are logged once the panel clears.

If stopping takes more than 10 seconds, the run reports the shutdown step it has waited on longest, and for how long:

```text
Waiting on removing smoke container mndz-smoke-r1-hk for 12s.
```

With the panel up, this line is part of its header. Without a panel (for example after a hangup, or with the panel off), it is printed on standard error each time the step changes, and at least every 10 seconds while it does not. Possible steps are container and image removals, holding a unit, closing the gate session, and stopping the session agents.

Before and after package work (planning, and the `smoke`, `gencache` and `outdated` commands) a single Ctrl-C stops the command.

#### Held units

A unit is **held** when it changed overlay files without committing and its gate fails, post-gate assets publication fails, its published assets fail verification, the run is interrupted (Ctrl-C, SIGTERM, or its terminal closes; see [Stopping `update`](#stopping-update)), publishing halted, it is in a dependency cycle, or its passed gate went stale again after its one re-gate. Holding saves the unit's work first and only then rolls its overlay paths back to `HEAD` (other packages' files are untouched). If saving fails, the changed overlay paths stay in place and the error names them and the capture failure. A held unit does not get the "may be left dirty" warning. Failures before the gate (rename, `ebuild … manifest`, `egencache`) are not held and keep that warning.

Entries are written to `${XDG_CACHE_HOME:-$HOME/.cache}/mndz/overlay-manager/held/<run-id>/<category>/<pn>-<pv>/` and contain:

- `overlay.patch`: the unit's overlay changes against `HEAD` (`git diff --binary -M`, including renames, deletions, and md5-cache entries);
- `distfiles/`: every distfile the unit built for publishing;
- `logs/`: copies of its gated runs' logs. For a `stale-gate` hold, the first gate's logs sit next to the re-gate's under names ending in `.first-gate`;
- `held.json`: schema version, package, PV, technique, path (full or reuse), each gated run's lane and outcome, the reason (`gate`, `container`, `publish`, `verify`, `interrupted`, `halted`, `cycle`, or `stale-gate`), the base `HEAD`, run id, and time. Version 2 added `releases` with each planned tag, asset basenames, cycle status, completed stages, failed stage, and any observed release cleanup or remote uncertainty. Version 3 (version 4 for a prune entry) admits the `stale-gate` reason; a re-gated unit records the re-gate's outcomes in `runs` and the first gate's in `first_gate_runs`. Version 5 (version 6 for a prune entry) admits the `container` reason. Version 7 adds `tag` to a release's `cleanup`: `deleted`, `kept`, or `unconfirmed`. Prune entries stay at version 6.

A `container` hold means that the container of a gated run failed or was stopped, not that the package failed: it could not be created or started, its setup failed, another program removed it, or it was not started because [an earlier container's removal could not be confirmed](#overlapping-commands-and-leftovers). The gate is not retried in the same command. Run the package's `update` again; the entry's `detail` says what happened to the container. A `gate` hold covers every other gate failure: a run that failed while its container was running, or a gate that could not begin.

A `publish` hold restores the overlay paths after a successful capture. Sidecars, a local assets commit, a pushed assets commit, or an earlier completed release can remain. The program first tries to recover on its own:

- **Creating the release fails** with a 5xx response, no response, or a broken connection: it looks the release up by its tag, and uses it if it has the requested name and no assets. It never sends the creation request twice.
- **An upload fails:** it asks GitHub whether the asset arrived complete, comparing size and SHA-256. If not, it deletes an incomplete asset and uploads the file one more time, unless GitHub refused the upload with a 4xx response. GitHub has 5 minutes to answer each upload once the file is sent.
- **The upload fails for good:** it deletes the release, and the release's git tag if this attempt created it.

Then run `update` for that package again; the assets repository needs no repair first. Checksums that are already committed are reused when the new tarball is identical, and the release names the commit that holds them. Two errors need work first:

- **The release may still exist:** its deletion was not confirmed. Check the assets repository, and delete the release if it is there. A later run that finds such a release fails and names it.
- **The tag already exists on another commit:** the program does not move or delete a tag it did not create. Delete it from the assets repository, then run `update` again:

  ```bash
  git -C /path/to/assets push origin --delete dolt-2.9.1
  ```

The logged error names the entry. To inspect or re-apply a held unit by hand:

```bash
entry=~/.cache/mndz/overlay-manager/held/<run-id>/dev-util/hk-2.13.0
jq . "$entry/held.json"
cd /path/to/overlay
git apply --check "$entry/overlay.patch" && git apply "$entry/overlay.patch"
# If HEAD moved since, check out the recorded base_head or try: git apply --3way
```

Held entries are **never removed** by the program, and `eclean` leaves them alone; delete an entry directory yourself when you no longer need it.

### `rebuild`

Publish versions that are already in the overlay again, with newly built dependency assets and the upstream source as it is now. Use it when:

- `outdated` or `update` warns that the [upstream tag of a version moved](#outdated), and you have looked at the change and want the new source;
- the published assets of a version have to be built again.

```bash
# Accept the new source of a moved tag
just run rebuild dev-util/opencode

# Several packages, without the per-package compile cache in the smoke gate
just run rebuild --no-compile-cache opencode ralph-tui
```

**Targets:** one or more packages as `category/package` or an unambiguous package name. There is no default selection, no `--exclude`, and no version argument. Every package must use the **DepsAndAssets** technique and have a non-live version in the overlay; otherwise the command names each package that does not, with the reason, and exits `1` without rebuilding any.

**Versions:** `rebuild` compares the recorded commits with the live upstream tags. When tags of the package's versions have moved or are gone, it takes only those versions; otherwise it takes every non-live version. It does not add a newer upstream version (that is `update`) and does not remove another version. A rebuilt version also gets the [architectures](#outdated) that it can have now.

**Running `rebuild` accepts the new source.** There is no prompt. Before the build, a warning shows the recorded commit, the new commit, and a GitHub URL that compares them:

```text
dev-util/opencode: upstream tag v2.6.7 of 2.6.7 moved from commit adc7011… to e78283a…; compare them at https://github.com/anomalyco/opencode/compare/adc7011…...e78283a…
```

Each version gets the next ebuild revision, for example `opencode-2.6.7-r1.ebuild` in place of `opencode-2.6.7.ebuild`. The new ebuild records the new commit, and its `ASSETS_REV="-r1"` line selects assets that are published as their own release, `opencode-2.6.7-r1`. The assets are always built, never reused, and existing releases stay as they are. The version's upstream files are downloaded again and their Manifest records replaced; the records of other versions stay in force. Later `update` runs keep the `ASSETS_REV` line for fixes to that version and drop it for the next version.

A version fails, and the package's other versions go on, when:

- its tag moved and has no full GitHub release yet, or its tag no longer exists;
- no runtime lane takes it, for example because the new source needs a newer Go than Gentoo has; the message names the requirement.

When a release with a new name such as `opencode-2.6.7-r1` already exists, the whole package fails before anything changes, and the message names that release.

Everything else works as for [`update`](#update): requirements, free-space checks, the [smoke gate](#gated-publishing), signing, [pushing](#overlay-push-and-sync-requirements), [held units](#held-units), [stopping](#stopping-update), and the count options.

### `gencache`

Generate or repair Portage **md5-dict** cache under `metadata/md5-cache/` via `egencache` in the [Portage tools container](#portage-tools-container) (eclass checksums come from the managed Gentoo tree), then create **one** GPG-signed overlay commit of changed cache paths (message `metadata: regenerate md5-cache`). No empty commit when nothing changes.

**Targets:** zero or more package arguments as `category/package` or an unambiguous package name. With no arguments, every package that has at least one ebuild is selected. `--exclude 'PACKAGE ...'` accepts a whitespace-separated list of package tokens in that same form, subtracted from the positional targets, or from the whole inventory when none are given. A non-empty removal logs one warning. An empty selection is an error. `--force` regenerates only the packages that remain.

When an ebuild or the directory of a selected package [cannot be read](#outdated), `gencache` exits `1` with an error that names the package and the path, and creates no commit.

**Strict-strict policy:** without `--force`, missing cache is generated (bootstrap), matching packages are skipped, and `_md5_` mismatches hard-fail. With `--force`, every selected package is regenerated.

```bash
# Full-tree bootstrap / bulk regenerate
just run gencache

# One package
just run gencache dev-util/crush

# Overwrite mismatched or force-refresh after eclass bumps
just run gencache --force
just run gencache --force crush

# Skip one package
just run gencache --exclude dev-util/crush --exclude dev-util/codex
```

### `smoke`

Install every on-disk (non-live) version of each selected package in a fresh Docker container, with Portage's sandboxes on, and run the package's checks. Each run is done in every selected **smoke type**: `native`, a current Gentoo stage3, and `prefix`, a RAP Gentoo Prefix on CentOS 7 (host glibc 2.17), which catches ebuilds that hardcode `/usr` paths or break on an old enterprise host. `--type native|prefix|all` selects them (default `all`); only the images of the selected types are built or used. The worktree is tested as it is, including uncommitted changes; nothing in the overlay is written and nothing is committed or published. No GitHub token, GPG key, or SSH agent is needed.

**Targets:** zero or more package arguments as `category/package` or an unambiguous package name; with none, every discovered package. `--exclude 'PACKAGE ...'` works as for `outdated`. Every selected package must have a smoke definition in the program (all packages with an update policy do, and each account package in `acct-user` or `acct-group` needs one although it has no policy); a package without one hard-fails the command before any Docker work, naming it, and `--exclude` skips it.

```bash
# Every package
just run smoke

# One or more packages
just run smoke crush deno-bin craft-fonts

# Skip one package
just run smoke --exclude dev-util/codex

# Empty crush's compile cache before testing it
just run smoke --reset-compile-cache crush

# Test without any compile cache
just run smoke --no-compile-cache crush

# Only the native type (no prefix image is built)
just run smoke --type native crush

# Only the prefix type, bootstrapping a fresh prefix first (hours)
just run smoke --type prefix --reset-prefix-image crush
```

**Compile cache flags.** `--no-compile-cache` runs every run of the command without the [compile cache](#smoke-compile-cache): no cache volume is mounted, ccache and sccache are off, and Go, configure, and Zig results stay in Portage's per-build directories. `--reset-compile-cache` clears each selected package for both types before the first run, even with `--type prefix`, `--type native` or `--no-compile-cache`. The reset leaves other packages alone. An unknown or ambiguous target fails the command before anything is deleted.

**Runs.** Packages outside runtime lanes (GitMv, Unsupported, Uv, Pdm, and account packages) get one run per ebuild. A lane-gated DepsAndAssets ebuild (Go, Npm, Bun, Cargo, SBCL) is installed with its runtime (for example `dev-lang/go`) capped at each lane ceiling it serves on the host architecture, read from the managed tree (or the overlay, for Bun) and the ebuild's own runtime floor. Ceilings include the numeric Gentoo revision. Equal ceilings collapse to one plain run (omitting the revision means `-r0`), while `26.14.0` and `26.14.0-r1` require separate runs. A compiler pin within the cap determines the expected installation. For example, under a 1.4.5 cap, opencode’s `~dev-lang/bun-bin-1.4.4` accepts 1.4.4-r1, while `=dev-lang/bun-bin-1.4.4` requires revision zero. A minimum dependency alone still requires the ceiling. An ebuild not keyworded for the host is skipped. Every planned run, skip, and planning failure is repeated once per selected type: for each version and lane the native run comes first and the prefix run after it, and a failed native run does not prevent the prefix run. Versions, lanes, and types of one package run sequentially. Independent packages can overlap up to `--jobs N`. Use `--jobs 1 --make-jobs 4 smoke` for serial packages with four make workers and one emerge job per container.

**Languages-off runs.** An ebuild with `l10n_*` language flags, such as a craft app with `CRAFT_LANGS`, is also built with all of them off, because a build can pass with every language and fail for a user who limits `L10N`. The run is native and carries the label `(languages off)`. When the ebuild has a plain and a tilde run, the native tilde run is that run, so no run is added. When it has one run, a second native run with the same ceiling is added after the first, before the prefix run. All other runs, and every prefix run, keep the flags' defaults (all languages on), and `--type prefix` has no languages-off run. An ebuild counts when a line outside comments assigns a non-empty `CRAFT_LANGS` or contains `l10n_`; there is no package list and no option to skip the run.

**Runtime checks.** Plain lanes add no testing keywords. Tilde lanes allow the exact runtime, masking later revisions and versions. Cargo masks both providers and prefers rust-bin at the union maximum. Only a confirmed provider incompatibility or absence permits source Rust at that maximum. Uv and Pdm use stable Python when available in the declared slot. A testing-only slot receives a slot exception. Tilde and testing-only slot runs spend extra time on pretend resolution and confirmation. Only exact host keyword changes required by the runtime, pin or slot are applied. An unrelated testing dependency still fails.

After installing dependencies, smoke checks the installed database in the same native or prefix root before building. This proves installation, not which executable each build invoked. Each run’s `runtime.log` records the target, accepts, probe output and timings, and queried versions. For example, finding only Node.js 26.13.1-r1 when the tilde lane expects 26.15.0 fails at `dependencies` and skips the build.

**Install layout.** Every package named `-bin` is also checked for its install layout, natively and in the prefix. The `layout` check reads Portage's record of the files that the tested version installed. It fails, and names the files, when they do not follow the [rule for prebuilt packages](CONTRIBUTING.md#adding-a-prebuilt-package). There is no package list and no option to skip it.

**Progress.** The smoke counter counts finished plan items, including every lane, planned skip, and planned failure. Each concurrent item has its own row with its atom, lane when present, `(languages off)` when it applies, and current stage.

```text
Smoke items 1/4 [##--------]
⠋ RUNNING  dev-lang/deno-bin-2.9.8 [native]                   installing dependencies
⠋ RUNNING  dev-util/beads-1.3.4 [native] (dev-lang/go amd64)  building
```

**Output.** Each run prints one line to stdout with the atom, the type label `[native]` or `[prefix]`, the lane when it has one, and `(languages off)` for a [languages-off run](#smoke), for example `dev-util/beads-1.3.4 [native] (dev-lang/go ~amd64): pass`, `media-gfx/cadcraft-0.22.1 [native] (dev-lang/rust|rust-bin ~amd64) (languages off): fail: build`, `…: skip: <reason>`, or `…: fail: <stage>`, where the stage is `plan`, `container`, `dependencies`, `build`, or `check` followed by the failed check names. `container` means that the run's container could not be created or started, failed its setup, or stopped before the run finished, whatever step was running; the logged reason names that step and its log file. The other stages mean that the step failed while the container was running. A failed run does not stop the command. The summary logs the counts, the log directory, and every package tested with uncommitted changes. The exit status is `1` when any run failed and `0` otherwise (skips do not fail).

**Environment.** Each run uses a new container (`mndz-smoke-<run-id>-…`) from the **smoke image** `mndz-overlay-manager/smoke:local`, which is separate from the materialize image and holds only a stage3, an updated `@world`, GNU time, and ccache, plus the [Rust compile cache](#smoke-compile-cache) tool: an sccache binary at `/opt/mndz-compile/bin/sccache` and its wrapper `/opt/mndz-compile/bin/mndz-rustc-wrapper`. A separate build stage emerges `>=dev-util/sccache-0.20.0` with the overlay's committed `HEAD` (exported with `git archive`, so uncommitted edits are never used) as a read-only repository next to the managed tree, taking the higher version of the two; only the binary is copied into the image, so the image has no Rust toolchain, no overlay, and no Portage entry for sccache. Packages the binhost lacks are compiled once into a BuildKit cache used only by smoke image builds, and later image builds install them from there. `MNDZ_MATERIALIZE_IMAGE` does not affect it. Its sidecar and last recipe live in `…/overlay-manager/smoke/` under the XDG cache; the sidecar also records the `dev-util/sccache` version at overlay `HEAD` (or that there was none). It is rebuilt when the recipe generator changes, the image is gone, the stage3 digest moved, the `dev-util/sccache` version at overlay `HEAD` changed, or its build time is older than `smoke-image-refresh-interval` (default 7d, which brings the image up to the current managed tree); other overlay commits and a moved managed tree alone do not rebuild it. The base check uses the same `materialize-base-check-interval` as the materialize image. A rebuild is gated on Docker storage free space and removes the previous smoke image. If sccache cannot be built, or the overlay's `HEAD` cannot be read, the image build fails with an error naming the sccache build, and `smoke` (or `update`) exits `1` before any run. Keep `dev-util/sccache` in the overlay until `::gentoo` ships 0.20.0 or later.

- Containers get `--cap-add SYS_ADMIN` and nothing more (not privileged, default seccomp), so Portage's network, IPC, and PID sandboxes stay on. Before the first run, a probe container checks that those namespaces can be created; when they cannot (for example under an AppArmor profile that denies them), `smoke` exits `1`.
- At start, the managed tree is copied (without `.git`) into a per-command image `mndz-overlay-manager/smoke-tree:<run-id>` (about 670 MB of Docker storage), mounted read-only at `/var/db/repos/gentoo` in every container, and deleted when the command ends. Snapshots left by a killed command are deleted by the next `smoke`.
- The overlay is bound read-only at `/var/db/repos/mndz`. Every `::mndz` package is accepted as `~arch`; Gentoo packages stay stable except for explicit definition accepts and the per-run exceptions below. USE flags follow the profile, plus any `package.use` lines a definition names (for example `x11-libs/libxkbcommon X` for the craft apps). A languages-off run adds `<category>/<package> L10N: -*` for the package under test; the flags of its dependencies stay the same. All licenses are accepted.
- Dependencies install first, from the Gentoo binhost or the Docker volume `mndz-smoke-binpkgs`, with their distfiles in the volume `mndz-smoke-distfiles`. Overlay packages are always built from source and never stored as binary packages. The package under test is then built from source with an empty container-local `DISTDIR`, so a dead download URL fails the run. The manager never prunes the two volumes; remove them by hand (`docker volume rm mndz-smoke-binpkgs mndz-smoke-distfiles`) to reclaim space.
- The container is detached from the network after the installs. Checks run as an unprivileged `smoke` user (your uid) with the environment from `/etc/profile`. A definition may add that user to a package's group for its own runs (`witen-warden-bin` joins `witen-warden` to read its configuration). Each command has a 60-second limit unless the check sets another; a check that needs the network is attached for that check only.

**Prefix runs.** A prefix run follows the same steps in a container from the [prefix image](#prefix-smoke-image) (named `…-prefix`), with the same privileges (`SYS_ADMIN` only, default seccomp), the same tree snapshot at `/var/db/repos/gentoo`, the read-only overlay at `/var/db/repos/mndz` (configured as the prefix's repositories), the same keyword, license, USE, and runtime-cap settings under the prefix's `etc/portage`, and the same network rules. The differences:

- Both emerges run as the unprivileged prefix owner (your uid), never as root, through the prefix's login environment. Portage's `sandbox` is off, as in a stock RAP prefix, because its `LD_PRELOAD` breaks host programs such as `/usr/bin/env`; `network-sandbox`, `ipc-sandbox`, and `pid-sandbox` are on (`userpriv` and `usersandbox` do not apply to an unprivileged owner); the owner runs Portage in a child user namespace mapping it to itself, so Portage can create its namespaces while files stay the owner's. A probe as the owner in the prefix image checks this before the first prefix run, and a failure exits `1` naming the prefix type.
- Dependency binary packages go to the volume `mndz-smoke-prefix-binpkgs`, one directory per prefix toolchain (for example `glibc-2.43-gcc16/`); a run keeps its toolchain's directory and the most recently used other one. Prefix runs never use `mndz-smoke-binpkgs`, and native runs never use the prefix volume. Distfiles are shared with native runs in `mndz-smoke-distfiles`.
- The prefix's ccache and sccache use the [smoke compile cache](#smoke-compile-cache) in `mndz-smoke-compile-cache`. The separate `mndz-smoke-prefix-compile-cache` volume is retired.
- With or without caching, prefix builds apply the profile's `-O2 -pipe` once for C and C++. This corrects a duplicate pair from the bootstrap. A `-DMNDZ_SMOKE_PREFIX=1` marker in `CPPFLAGS` and `CGO_CPPFLAGS` keeps Go results that compile C distinct from native results, including when the Go eclass sets the flags.
- Checks run as a separate `smoke` user (your uid + 1) in the prefix's environment, so `crush --version` runs the prefix's `crush`. Absolute paths a definition names, for files or as the program, resolve under the prefix's `EPREFIX` (`/usr/share/craft-fonts/fonts` is checked as `$EPREFIX/usr/share/craft-fonts/fonts`), and shell snippets get `EPREFIX` exported. A definition's check groups are created on the container's system when missing, because a prefix cannot create system groups.
- A smoke definition can declare its package unsupported in prefix with a reason; its prefix runs then create no container and print `skip: prefix unsupported: <reason>`. `witen-warden-bin` is declared so: it is a root firewall service that runs the host's `/usr/sbin/nft`. A declaration without a reason makes `smoke` and `update` exit `1` before any work.

#### Prefix smoke image

Prefix runs start from `mndz-overlay-manager/smoke-prefix:local`: the official `centos:7` image for the host architecture (pinned by digest) holding a RAP Gentoo Prefix with its own glibc and toolchain under `/home/prefix/gentoo`, on the `default/linux/<arch>/23.0/…/prefix/kernel-3.2+` profile, owned by an unprivileged `prefix` user with your uid. `MNDZ_MATERIALIZE_IMAGE` does not affect it, and `outdated` and `gencache` never build it. CentOS 7 and EPEL 7 packages come from several archive mirrors per repository (archive.kernel.org, vault.centos.org, and a vault mirror), with package signatures checked, so one mirror refusing does not fail the build.

It is built in two layers, recorded in `…/overlay-manager/smoke/prefix-image.json` with the last recipes, their build contexts, and build logs in `…/overlay-manager/smoke/prefix/`:

- **Bootstrap** (`mndz-overlay-manager/smoke-prefix-bootstrap:local`). Runs Gentoo's `bootstrap-prefix.sh` from a pinned upstream commit, checked against its pinned sha256, with the program's local patch series applied (a hash mismatch or a patch that does not apply fails the build before the script runs). The bootstrap uses the managed tree, not a downloaded snapshot. **The first bootstrap takes several hours** (about 4 to 5 hours on 8 cores; a warning says so when it starts, and progress logs its stages). Every stage compiles through ccache, and stage 3 stores its final packages as binary packages, so a later bootstrap reuses much of that work. That ccache is a static binary built in a separate stage; the host compilers are wrapped only while the bootstrap runs and restored afterwards, and the build checks that `rpm -V gcc gcc-c++` is clean and that nothing of the bootstrap ccache is left in the image. The bootstrap is rebuilt only when no bootstrap is recorded or its image is gone, when its identity changes (pinned commit, script hash, patch series, `centos:7` digest, recipe generator, your uid), or with `--reset-prefix-image`. A moved managed tree never rebuilds it.
- **Refresh** (`mndz-overlay-manager/smoke-prefix:local`, built `FROM` the bootstrap). Runs `emerge --update --deep --newuse @world` inside the prefix against the managed tree, installs ccache and GNU time into the prefix, and adds an sccache binary built inside the prefix from the overlay's committed `HEAD` and the tree (`/home/prefix/gentoo/opt/mndz-compile/bin/sccache` and its `mndz-rustc-wrapper`). It is rebuilt after a bootstrap, when `smoke-image-refresh-interval` (default 7d) has passed since the last refresh, when its recipe generator changes, or when the `dev-util/sccache` version at overlay `HEAD` changes; it never re-runs the bootstrap. When a refresh fails, the previous prefix image is kept and the error suggests `smoke --type prefix --reset-prefix-image`; a failed refresh never starts a bootstrap by itself.

Binary packages built for the prefix are stored per prefix toolchain, keyed by its glibc version and gcc major version (`glibc-2.43-gcc16`), and reused only by a prefix with the same key. During a bootstrap only stage 3's final `@system` and `@world` passes, which run with the final toolchain, write and reuse them. Old keys are pruned, keeping the current one and the most recently used other one. Docker's build-cache garbage collector evicts BuildKit cache mounts within hours on a default install, so the bootstrap's ccache and these binary packages are kept in `…/overlay-manager/smoke/prefix/caches/` (`ccache/` and `binpkgs/`, a few GB). Every bootstrap and refresh seeds its cache mounts from there, without overwriting what the mounts still hold, and copies them back afterwards (a bootstrap does so even when it fails, so a retry starts warm). When the build step was cached and its mount was evicted, the copy-back first refills the mount from `caches/`. An export that fails or comes back empty logs a warning and keeps the previous copy. A replaced bootstrap or prefix image is removed when no container uses it; the native smoke image and the materialize image are never touched.

**Architectures.** The prefix type needs an official `centos:7` image for the host architecture and a `kernel-3.2+` RAP prefix profile for it in the managed tree: amd64, arm64, and ppc64le qualify, and only amd64 has a validated bootstrap. On any other host, `--type prefix`, `--type all` (the default), and `update` with work exit `1` naming the architecture; use `--type native` there.

**Stale bootstrap pin.** At most every `materialize-base-check-interval` (default 3d), ensuring the prefix image asks GitHub's commits API for the newest upstream commit touching `bootstrap-prefix.sh` (`smoke` without a token, `update` with its token). When that commit differs from the pin and has been quiet for 14 days, every `smoke` or `update` that ensures the prefix image logs a warning naming the pinned and the newer commit, without asking GitHub again until the next check is due. The warning never changes the exit status: bumping the pin (with its patch review and a validation bootstrap) is a contributor change, described in `CONTRIBUTING.md`. A failed check logs a warning and is retried on the next command.

To reclaim space, remove the images (`docker image rm mndz-overlay-manager/smoke-prefix:local mndz-overlay-manager/smoke-prefix-bootstrap:local`), `prefix-image.json`, and the `prefix/caches/` directory. `--reset-prefix-image` keeps the compile cache and binary packages. To bootstrap from a cold cache, delete `prefix/caches/` and run `docker builder prune --filter type=exec.cachemount`. That prune drops every BuildKit cache mount, including the native smoke image's, so the next image builds are slower.

#### Smoke compile cache

Both smoke types and `update` gates use one Docker volume, `mndz-smoke-compile-cache`. Each `<category>/<package>/` directory holds four parts. Dependencies built from source use the cache of the package under test.

| Part | Contents |
|---|---|
| `shared/` | Go and Rust results for both types in `go/` and `sccache/` |
| `native/` | Native ccache, configure and Zig results |
| `prefix/` | Prefix ccache, configure and Zig results, plus private Go and Rust results during fallback |
| `meta/` | Cleanup records for last use, preparation and eviction, accessible only to root in the container |

**Upgrading to layout 2.** The first cache-enabled command empties the old unversioned volume and records version `2` in `.layout`. Every package starts cold once. **Do not run older builds against a converted volume.** An unknown version causes a warning and disables the cache without changing the volume. `--no-compile-cache` skips conversion. Once you have verified the new layout, you can remove the unused prefix volume with `docker volume rm mndz-smoke-prefix-compile-cache`.

**Prefix sharing.** The host kernel and the filesystem backing Docker's volume must support idmapped mounts so the prefix owner can read and write native Portage's results. If the bind fails, the command warns once with the cause and uses private Go and Rust results for prefix runs. Builds may take longer but still pass or fail by the same checks.

Each build sees only its own type's private files and the applicable Go and Rust stores under `/var/cache/mndz-compile`. The paths inside the container are the same for both types.

- `ccache/`: C and C++ compiles (ccache, through Portage's `FEATURES=ccache`). ccache reads its settings only from `/etc/mndz-ccache.conf` in the container and its environment, never from a file in the cache. Each type’s ccache for a package is limited to 1 GiB or the budget, whichever is smaller.
- `go/`: Go's build cache, with builds using `-trimpath` so results survive version and revision bumps.
- `autoconf/<category>/<package>/<plain|tilde|none>/<ABI>`: `econf` configure results per built package, lane, and ABI, without environment, library, or install program results. When a run fails in a configure phase that used this cache, its error says so; rerun with `--no-compile-cache` to rule the cache out.
- `zig/`: Zig's global cache for packages built with Portage's Zig support.
- `sccache/`: Rust compiles (`rustc` through sccache, in the `src_compile` and `src_install` phases). A rebuild of the same version with the same Rust version reuses its results, and so does a version or revision bump for crates whose sources, flags, and dependencies did not change; the package's own workspace crates, whose version changed, are compiled again. Plain and tilde lanes with different Rust versions keep separate entries. Per package it is limited to 4 GiB or the budget, whichever is smaller; sccache drops its least recently used entries beyond that. C that Rust build scripts compile goes through ccache only. `dev-util/sccache` itself always builds without the Rust cache, so a broken sccache in the smoke image cannot fail the smoke run of its own fix.

**One run per package cache.** Native and prefix runs hold the same host lock, `…/overlay-manager/smoke/compile-cache.d/<category>/<package>.lock`, for the whole run. A run or reset that encounters a busy cache logs `waiting for the compile cache of dev-util/hk, in use by another command` and waits for its release. A reset waits outside cleanup without occupying a job slot, then checks the volume again and clears the package before its first run. Other commands can clean and run other packages meanwhile. Cleanup defers removal of busy packages outside the overlay. Runs with `--no-compile-cache` take no package lock, though an explicit reset still does.

**Remapped paths in Rust output.** To reuse results across bumps, Rust compiles with the cache on remap the Portage build directory to `/build` and the package source directory to `/build/src`. Path strings that `rustc` embeds in smoke-built files (panic locations, debug info) therefore start with `/build/` instead of `/var/tmp/portage/`. Smoke discards these binaries, and builds outside `smoke` are unaffected.

**Go trim workaround (fragile).** Go deletes build cache entries unused for five days whenever it runs, which would empty the Go cache between infrequent `smoke` commands. Before each build phase, smoke writes the current time to `go/trim.txt`, which makes Go skip that trimming. `trim.txt` is an undocumented internal of the `go` command, not a supported interface, and a Go release may stop honoring it (Go's developers declined to support it, and Go 1.28 work makes trimming more aggressive). The first run with each Go version in a command checks inside the container that trimming is still suppressed, and the test suite runs the same check against the development machine's `go`. When the check fails, `smoke` logs a warning that Go cache trimming is not suppressed for that Go version. Builds still succeed and results are still correct; only Go cache reuse between commands is lost.

**Budget.** By default, `smoke-compile-cache-max-size = "auto"` targets the larger of half the Docker volume filesystem and 110% of recent demand. Demand sums apparent bytes for packages in the overlay used within 14 days across both smoke types, including their last size if evicted for budget. Requested resets drop that history. Automatic sizing reserves the larger of 24 GiB and 10% of capacity. Set `smoke-compile-cache-max-size = "24GiB"` to retain the previous size policy. Any explicit size uses a 2 GiB reserve.

Both modes cap the budget at the combined apparent cache size before cleanup plus available space minus the reserve, with a minimum of zero. On a 100 GiB filesystem, the following examples use GiB throughout.

| Cached | Available | Recent demand | Automatic budget | Limiting factor |
|---:|---:|---:|---:|---|
| 20 | 60 | 30 | 50 | Half the filesystem |
| 40 | 54 | 60 | 66 | Demand plus 10% |
| 30 | 20 | 30 | 26 | Free space (an explicit `"48GiB"` allows 48) |

The reserve is a startup target. Compression can make apparent sizes larger than the space reclaimed. Protected caches can leave the total over budget and builds can grow it further. Image checks come first and cleanup never repeats during a command.

**Cleanup.** Before the first cache-enabled run, `smoke` and gated `update` serialize cleanup under `…/overlay-manager/smoke/compile-cache.lock`. A network-free helper applies resets, removes packages outside the overlay and expires caches idle for more than 30 days. It then evicts eligible caches oldest first until the volume fits the budget or no candidates remain. Even a single-type command can evict a whole package last used by the other type. Kept caches lose Go and Zig entries and private prefix sccache files unchanged for 30 days. The shared Rust store relies on its size limit and package expiry. Inspection or cleanup failure logs a warning and disables caching for the command.

Budget eviction protects every package with planned runs and every update package needing work, even if later held or skipped. Use or preparation within 24 hours protects against both age and budget cleanup. Preparation writes `.prepared` without refreshing `.last-used`. Budget eviction leaves a root-owned `.removed` marker with the original last use, removal time and size. It counts as zero stored bytes. The first actual run of either type for that package consumes it, counting a re-creation if evicted within 14 days. Reset, inventory removal and idle expiry also clear the marker.

Cleanup logs one summary of actual removals by reason, bytes removed and kept, and the budget and newest last use for budget evictions. If still over budget it explains recent use, preparation, command protection or packages in use by another command. Each successful cleanup warns if an explicit setting exceeds the automatic budget, even if the 2 GiB reserve reduces the effective limit.

**Budget advice.** After the `smoke` summary or when the `update` gate closes, the command warns if raw 14-day demand exceeds the effective budget and either cleanup evicted at least 1 GiB used in the last seven days or a run re-created a recently evicted cache. The warning includes the budget, demand, recent bytes removed, newest last use when known and actual re-creation count. It can appear after failed builds and with `--no-progress` or `--no-metrics`. Interrupted commands skip it.

The warning recommends `"auto"` if it covers 110% of demand. Otherwise it rounds that target up to 4 GiB and caps it at the automatic free-space ceiling rounded down to 4 GiB. For example, 76 GiB of demand and an 81 GiB ceiling can lead to `"80GiB"`. If no increase fits, free space on the volume filesystem or move Docker data. A shared stamp in `…/overlay-manager/smoke/compile-cache-advice` suppresses repeat advice for 24 hours unless the suggested size rises by at least 25%. Automatic recommendations use their computed size for this comparison.

After each run that used the cache, `smoke` logs one line with that run's atom and lane, its ccache hits and misses, its Rust cache hits and misses (`rust <hits>/<misses>`, over every package the run compiled), the Go cache entries it added, and the Go trim check result when the run checked; the stdout result line is unchanged. The same numbers go into [run metrics](#run-metrics).

`--type prefix --reset-compile-cache crush` clears the shared results, both private parts and the cleanup history for `crush`. Adding `--no-compile-cache` still clears the package and runs without caching. To remove all package caches manually, use `docker volume rm mndz-smoke-compile-cache`. The next cache-enabled command recreates the volume.

**Logs.** Each emerge step and each check writes its full output under `…/overlay-manager/smoke/logs/<run-id>/<category>-<package>-<pvr>[-plain|-tilde][-languages-off]-<native|prefix>/`, for passing runs too; a failed run’s error names its log file and includes the selected failure reason, such as a failing fetch URL or a check condition. Update gate failures also include that reason in the held entry. Each `smoke` keeps the log directories of the ten most recent earlier commands and deletes older ones. `eclean` does not touch them.

### md5-cache bootstrap and recovery

1. In the overlay, ensure `metadata/layout.conf` contains `cache-formats = md5-dict` (and commit that change if you added it). The manager does **not** edit `layout.conf` for you.
2. Run `gencache` once for the full tree to populate `metadata/md5-cache/` and create a signed commit.
3. Day-to-day version bumps use `update`, which regenerates package cache and co-commits it with ebuild/Manifest changes.
4. When `update` reports missing cache, run `gencache category/package`. When it reports `_md5_` mismatch (or after major Gentoo eclass changes), run `gencache --force category/package` (or full-tree `--force`).

### `github-token`

Interactively store an encrypted GitHub token in the overlay-manager TOML. Prompts on a controlling TTY (no echo) for a **fine-grained PAT** (`github_pat_` only) scoped to the assets repository with Contents: write, probes GitHub, then prompts twice for a wrapping password. Writes a `mndz1.` ciphertext envelope into `github-token` (file mode stays `0600`). Secrets are not accepted as CLI flags.

Requires `assets-path` whose `origin` is a `github.com/{owner}/{repo}` URL. Does not validate the overlay. An existing `github-token` key (plaintext or envelope) is refused unless `--force` is given; use `--force` to migrate a leftover plaintext PAT or to rotate.

```bash
# First store
just run github-token

# Replace plaintext or rotate the wrapped PAT
just run github-token --force
```

**Damaged envelope.** `outdated`, `update`, and `rebuild` check the envelope when they need the token from the config. If it is cut off, contains invalid characters, or has encryption settings that the program does not write, they exit `1` with an error that gives the reason, before they ask for the wrap password. Other damage looks the same as a wrong wrap password, so the error after the prompt names both causes. Commands that do not need the token from the config still work, for example `list`, or any command when `GITHUB_TOKEN` or `GH_TOKEN` is set.

To repair it, run `github-token --force` and store the PAT again. GitHub shows a PAT only once, so create a new one if you no longer have it.

Create the PAT on GitHub: **Fine-grained**, resource owner matching the assets repo, **Only select repositories** (that one assets repo), **Contents: write**. GitHub always grants read-only access to public repositories, so `github-token` does **not** fail the probe when you own other public repositories. **Only select repositories** plus Contents: write on the assets origin is operator guidance rather than an extra-repository API check.

### `eclean`

Delete the **manager private distfiles cache** used by `update` for Portage `ebuild … manifest` fetches (default under XDG cache `mndz/overlay-manager/distfiles`). This is **not** Gentoo `app-portage/eclean` and does **not** clean system Portage distfiles under `/var/cache/distfiles`. If the effective path is the system Portage DISTDIR (for example after `--distfiles-path /var/cache/distfiles`), the command refuses, logs an error, and exits `1`. A missing cache directory is a successful no-op. `eclean` leaves `mndz-smoke-compile-cache` and its contents untouched. [Held entries](#held-units) and [stored upstream files](#stored-upstream-files) are never touched, even when `distfiles-path` points at a directory that contains them.

```bash
# Clean the default (or config) manager distfiles cache
just run eclean

# Clean an explicit manager cache path
just run --distfiles-path /path/to/private-distfiles eclean
```

## Run metrics

`outdated`, `update`, `rebuild`, `gencache`, `smoke`, and `eclean` record each run by default, so you can see where a run spent its time and compare runs across builds. `list` and `github-token` never record.

Each run writes one directory:

- `$XDG_STATE_HOME/mndz/overlay-manager/metrics/<run-id>-<command>/` when `XDG_STATE_HOME` is set and non-empty
- otherwise `~/.local/state/mndz/overlay-manager/metrics/<run-id>-<command>/`

The run id is the same one used for the temp workspace run root and the materialize container names. The directory holds `run.jsonl`: one JSON object per line, starting with a `run_start` header (build identity, host, invocation) and ending with a `run_end` footer (outcome and reason, resource use, counters such as check-cache hits). Between them are timed spans for phases, package steps, subprocesses, HTTP requests, and slot waits, plus machine `sample` lines every 5 seconds, one `priority` event with the requested and effective [process priority](#process-priority), and one `counts` event after the config loads with each applicable count's resolved value and its source (`cli`, `config` or `default`). Each [stop press](#stopping-update) during `update`'s package work is an `interrupt` event with the signal (`INT`, `TERM` or `HUP`) and the press count. A `run_end` with outcome `interrupted` carries `shutdown`: `complete` when every stopping step ran, `skipped-cleanup` when a second press skipped cleanup, or `abandoned` when a third press quit at once. An abandoned run still writes its `run_end` before it exits, and may leave out the resource and runtime totals. Each error and warning is a `log` event. The `run_start` header (`schema` 4) carries no counts, because the config is not loaded when it is written. Subprocesses are measured with GNU time. Command arguments are recorded with the GitHub token and other known secrets replaced by `<redacted>`; environment variables are never recorded. A `time/` subdirectory holds per-process GNU time files only while they are being read (a file that cannot be parsed is kept there).

**Why a run failed.** `run_end` carries `outcome` and, when the run failed, `reason`:

| `outcome` | Meaning |
|-----------|---------|
| `completed` | exit status `0` |
| `early-exit` | non-zero exit before the command's own work began: a refusal such as an unknown target, an overlay out of sync with its upstream, a signing key that cannot be unlocked, or a smoke image that cannot be built |
| `failed` | non-zero exit after it began: `update` or `rebuild` started its package units, `smoke` its first item, `gencache` its first package, `eclean` its removals, or `outdated` its package checks |
| `crashed` | an uncaught exception |
| `interrupted` | stopped by the operator |

`reason` is present for `early-exit`, `failed` and `crashed`. It holds the refusal text shown on stderr, how many packages or smoke runs failed and their names, or the exception's text. Each failed package's own reason is on its `package` span, and a failed smoke run's `stage` and `reason` are on its `smoke.run` span. The `packages.failed` counter leaves out a failure of the whole run.

Each error and warning the manager logs is also a `log` event with `level` (`error` or `warning`) and `message`. It is timed when the message was logged, even if the activity panel showed it later or the verbosity setting hid it. Informational and debug messages are not recorded. To see why a run failed:

```bash
grep -E '"ev":"(log|run_end)"' run.jsonl
```

Each [message about an upstream tag](#outdated) from `outdated`, `update` or `rebuild` is one `upstream_tag` event, whatever the verbosity, with `package`, `version`, `tag`, `reason`, `level` (`info` or `warning`) and `from_cache` (true when the check cache supplied it):

| `reason` | Meaning | More fields |
|----------|---------|-------------|
| `no-release` | a newer version was skipped because its tag has no full GitHub release | `commit_date` when known |
| `moved` | the tag of a local version points to another commit | `recorded_commit`, `current_commit` |
| `missing` | the tag of a local version no longer exists | `recorded_commit` |

The `run_end` counters `upstream_tags.no_release` and `upstream_tags.changed` give the number of skipped versions and of moved or missing tags; both are `0` when nothing was found.

Each version that `outdated` or `update` skipped because its [requirement could not be read](#outdated) is one `unreadable_version` event, whatever the verbosity, with `package`, `version`, `reason` and `from_cache`. The `run_end` counter `unreadable_versions` gives their number, `0` when there were none.

Each [upstream file](#stored-upstream-files) that `outdated`, `update` or `rebuild` requested over the network is one `upstream_file` event, however many attempts it took:

| Field | Meaning |
|-------|---------|
| `repository`, `tag`, `path` | the file and the version it was read for |
| `host` | `api.github.com` or `raw.githubusercontent.com` |
| `commit` | the tag's commit; absent when the file was requested by tag, and then it is not stored |
| `result` | `fetched`, `missing` (upstream has no such file) or `failed` |
| `reason` | the error, only when the result is `failed` |

The `run_end` counters `upstream_files.fetched` and `upstream_files.reused` give the number of files fetched over the network and read from disk. Both are `0` when every plan came from the check cache. To see which files made a run send many requests:

```bash
grep '"ev":"upstream_file"' run.jsonl
```

Each container or tree snapshot that a command examines for [leftovers](#overlapping-commands-and-leftovers), except its own, is one `sweep` event with `kind` (`container` or `snapshot`), `name`, `owner_run` and `owner_pid` when recorded, `result` and `cause`:

| `result` | `cause` |
|----------|---------|
| `kept` | `alive`: its command is running; `unverified`: a process has its id, but the start time cannot be compared |
| `removed`, or `failed` with a `reason` | `owner-gone`: its process no longer runs; `pid-reused`: its id belongs to another program; `no-owner`: it records no process id |

In a `reason` and in a `log` message, known secrets are replaced by `<redacted>`, terminal colour codes are removed, and a text longer than 4,096 characters is cut there and ends with the number of characters left out. Line breaks are kept.

These outcome meanings hold from `schema` 3 on. In runs with `schema` 2 or lower, `completed` can also mean a non-zero exit, so check `exit_status` there. Those runs have no `reason` and no `log` events.

In update and rebuild logs from `schema` 2 on, `sample` includes `package_containers_live` and `package_containers_peak`. The peak includes overlaps between samples. A successful start adds one and confirmed removal subtracts one. Shared tools and image builders are excluded.

For `slot.wait` spans with `kind` set to `pack` and `capacity` set to `1`, start attributes include `admission` (`immediate` or `contended`). Subtract the start `t_ns` from the end `t_ns` for elapsed nanoseconds. A contended materialization identifies its `container` at the start. End attributes can include `wait_start_memory_bytes` and `wait_end_memory_bytes` from cgroup v2 `memory.current`, for example `1024` and `2048`. These readings describe only the two boundaries. The container event reports lifetime `memory_peak_bytes` separately. Cancellation ends the wait with `fail` and `cancelled` set to `true`. Missing readings are unavailable, distinct from zero. Older schema 2 records may omit all these additions.

Only runs with `schema` 3 or lower can have `slot.wait` spans with `kind` set to `work`. They end with `schema` 4, because the limit on planning work that they measured is gone.

`smoke` measures each emerge step and check command in its containers like a materialize container command (an `.outer` result for the host `docker exec` and an `.inner` result for the command, under one span per container), records one span per run named by its atom and lane, and writes a `container` resource event before each container is removed.

With the compile cache enabled, both `smoke` and gated `update` write the following events. Sizes are apparent bytes for caches and filesystem bytes for capacity, availability and reserves. `--no-compile-cache` omits all three events. `--no-metrics` also skips the post-run size measurement.

- `compile-cache.cleanup` records `size_before`, `size_after`, `budget`, `budget_mode` (`auto` or `size`), `max_size` (null for auto), `auto_budget`, `budget_bound` (`half-filesystem`, `recent-use`, `size` or `free-space`), `fs_size`, `fs_available`, `free_reserve`, `recent_use_14d` and `suggested_max_size` (null without a numeric override suggestion). It reports `packages_removed`, `removed` and `removed_detail` with `cache`, `reason`, `bytes` and `last_used_age_s` (null if unknown). Only budget removals contribute to `removed_for_budget_bytes` and `newest_removed_age_s`. Every cache label is `category/package`. `kept_for_command` lists protected live caches. `recreated` lists selected recent markers that a run might consume.
- Each `compile-cache` event records the run span and atom, ccache hits and misses, `rust_hits`, `rust_misses` (both zero without Rust), `rust_not_cached` counts by reason, Go entries added, and the trim check result and Go version when checked. `shared` is true for native and successfully shared prefix runs and false for prefix runs using private Go and Rust results. `cache_bytes` gives the post-run size of the stores mounted for that run or null with `cache_bytes_error` if unavailable. `recreated` is true only for the first run to use a recently evicted cache.
- `compile-cache.advice` records the actual `recreated` count, `recommendation` (`auto`, a size, `free-space` or null) and `outcome` (`logged`, `repeated` or `not-due`) at normal completion. The separate oversized override warning does not count as budget advice.

Runs are kept; the manager never prunes the metrics directory. Delete old run directories by hand when you no longer need them.

**GNU time is required.** Before loading configuration, a recording command checks that `/usr/bin/time` is GNU time and that the metrics directory can be created. If either fails, it exits with status 1 and the error names `/usr/bin/time` (or the directory) and `--no-metrics`. Install `sys-process/time`, or opt out:

```bash
just run --no-metrics outdated
```

`--no-metrics` logs a warning that metrics are disabled and changes nothing else about the run. On `list` and `github-token` it is accepted with a warning that it has no effect. There is no config key for metrics.

If writing metrics fails partway through a run (for example, a full disk), the manager logs one warning, stops recording, and the command continues with the same result.

## Development

Contributing, quality gates, and developer bootstrap: **[CONTRIBUTING.md](CONTRIBUTING.md)**.  
AI coding agents: **[AGENTS.md](AGENTS.md)**.

## License

See [LICENSE](LICENSE) (AGPL-3.0-or-later).
