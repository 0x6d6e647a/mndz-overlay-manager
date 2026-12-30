# Design

## Context

See proposal.md for the reasons. What the code does today:

- `DepsAndAssets` packages get lanes from the runtime package's `KEYWORDS`. `collapsePlannedEbuildsFor` (`src/Update/Go/Lanes.hs`) and `src/Update/Uv/Python.hs` turn the lane targets into versions with `peKeywords`. No other dependency is read. `policyLaneArches` is a hand-written limit on 18 packages.
- `GitMvAndManifest` packages keep whatever `KEYWORDS` the renamed ebuild has. A package at the newest version is never looked at again.
- `parseConsumerNeeds` (`src/Update/AtomClosure.hs`) reads dependencies from ebuild text, only for overlay packages, and treats every USE group as needed.
- `agreeVersions` (`src/Update/Http.hs`) makes differing feeds an error. `newestCommonVersion` waits without saying so.
- The managed Gentoo tree and the overlay both have `metadata/md5-cache`. An entry has the final `KEYWORDS`, `SLOT`, `IUSE`, `SRC_URI` and dependencies, with everything that eclasses add.

The rule was tried on the whole overlay on 2026-12-28 with a throwaway script and the managed tree's cache files. It found the same 22 packages and the same `filmcraft` flag as a separate `pkgcheck` scan, in 0.6 seconds and 452 file reads.

## Goals / Non-Goals

**Goals:**

- One function decides the architectures, whichever planner chose the version.
- No list of packages or architectures that somebody has to correct when Gentoo changes.

**Non-Goals:**

- Replacing the two planners or merging them.
- Reading Gentoo profiles. A flag or package that only a profile forbids is not seen.
- Solving dependencies of dependencies. Gentoo already requires them to exist.

## Decisions

### D1. One pure function in its own module

It takes a version's starting set, its cache entry, and a lookup from a package name to that package's versions. It returns the architectures that stay, the missing packages for each one that does not, and the flag rules. Everything else in this design feeds it or uses its result.

### D2. The rule runs on lane targets, before they become ebuilds

Lane targets of dropped architectures are removed first, and the remaining ones are collapsed as before. A version that was planned only for a dropped architecture disappears by itself. Applied after the collapse, the rule would leave an ebuild without architectures.

Every plan goes through one shared step, whether it is new or from the check cache. The stored plan keeps the lanes as they were, so a change in another overlay package shows up without a new kind of cache entry. The callers are in `Check.hs`, `Apply/Plan.hs`, `Apply/Rebuild.hs` and `Apply/Materialize.hs`.

### D3. Dependencies come from the cache entry, not from the ebuild text

The text misses what eclasses add, such as the Rust and Python packages. A version that does not exist yet uses the entry of the ebuild it is made from, because the manager copies that ebuild's dependencies. The runtime packages need no exception: the lanes already check the new version's higher requirement.

*Alternatives:*
- `pkgcheck`: it would become a requirement on the host, and it rewrites cache files in the repository that it scans. That happened to four files during exploration.
- Portage's own tools: they depend on the host's configuration.

### D4. Each package's versions are read once per run

The lookup reads `KEYWORDS` and `SLOT` from the cache files of the managed tree and the overlay, and keeps them for the run. Packages are checked in parallel and share it.

### D5. Versions with suffixes

`comparePV` cannot compare versions such as `6.0_p29`. That matters: Gentoo's only `app-arch/unzip` has such a version, and without it 16 architectures would be dropped by mistake. A dependency without a version therefore compares nothing. One with a version uses a new comparison that follows the Package Manager Specification. The existing one stays as it is, because it decides which versions are planned.

The matcher builds on `atomParts` and `dependTokens`, and adds slots and `=…*`.

### D6. Flag rules are a marked block

A comment line and one `REQUIRED_USE+=` below it, like the `# Dependent crate licenses` block. The manager replaces or removes only this block. Rules such as `arm64? ( !bundled-claude )`, whose reason is not a dependency, stay hand-written.

The `test` flag gets no exception. No package needs one today.

### D7. A renamed package can get a revision

The policy's list replaces the ebuild's `KEYWORDS` as the starting set. A package at the newest version becomes work when its architectures or flag rules differ. The unit renames the ebuild to the next revision and then follows the same path as a version update. `dev-util/claude-code-bin` does this for each channel's version.

`policyLaneArches` holds the list for both kinds of package and gets a name without "lane".

### D8. An architecture change is its own kind of output line

`OutdatedLine` and `SuccessLine` get one more form, as removals did, and both print through one function. Whether a version needs *only* new architectures comes from the existing content checks, run once with the keywords it has and once with the planned ones.

### D9. A fetch also reports what each architecture has

Feed URLs get their architecture in the policy. The fetch returns the common version and, when they differ, each architecture's newest. That is enough for the warning. Such a result is not stored, because the gaps last minutes: in 95 past versions of five packages, the longest was 9.5.

### D10. `claude-agent-acp` is edited by hand first

Its offline files hold the Claude CLI only for amd64, and the removal of that CLI names `linux-x64`. If the manager added `~arm64` before the ebuild refuses `bundled-claude` there, the flag would be offered and fail. So the hand-made revision has the flag rule, the removal for every architecture and the new `KEYWORDS` together.

### D11. A new revision downloads its source archive again when it is not cached

Before publishing, the manager reads from the source archive which commit it was made from. Portage downloads a file for the Manifest only when the Manifest does not record it yet. So for a new revision of a published version, the archive is missing unless an earlier run left it in the distfiles, and the version fails. The first real run of this change showed that. The manager now takes the record out before Portage runs, and compares the new record with it afterwards. Skipping the check for a recorded archive would also work, but then nothing would notice when GitHub serves other bytes than the ones published.

### D12. Gas Town's version gates are fetched, not cloned

A new revision reuses the published assets, so no build container is opened for it. The manager still cloned Gas Town there to read its Dolt and Beads gates, and failed. It now fetches the four files in the way it reads `go.mod`: by commit, and kept for later runs. Opening a container only for this clone was the other choice, but it costs more, and a run without any full build prepares no container at all.

## Risks / Trade-offs

- [The first full run takes many hours] → The last smoke tests of the 22 packages add up to about 50 hours of container time, run side by side. The operator chooses when, can select packages, and can leave a craft app until its next version, which comes about every six days.
- [Users build unchanged packages again] → Accepted. Since November, four revisions changed only architectures.
- [Gentoo drops something on amd64] → The new ebuild lacks the host's architecture, and the smoke gate refuses it. The overlay stays as it is, and the line in `outdated` names the package.
- [A profile forbids a flag or package on an architecture] → Not seen. A `pkgcheck` scan of a clone, part of the tasks, shows whether the overlay has such a case.
- [An architecture other than amd64 is untested] → As before. The rule says that the dependencies exist, not that the package works.
- [A lagging vendor feed holds a new version back for long] → The warning names both versions in every run.
