# Design

## Context

See proposal.md for the motivation. How it works now:

- **Cargo walk.** `probePolicyTagFloor` in `Update.Cargo.Msrv` walks local crates from the policy package. `classifyTargetKey` turns each `[target]` table into active, watched, ignored or `TIncomplete reason`. `followOne` and `followWorkspace` record the incomplete reason before they look at whether the dependency has a path. Planning and the source harvest of a full build (`harvestCloneFloor`) use the same walk.
- **Requirement readers.** `planWith` takes a function that returns `Either PlanError (Maybe Text)` for a version. `Right Nothing` means unreadable, and the reason is lost there. For Npm and Bun the fetchers return one `Left Text` for a failed download and for an unreadable value. Npm tells an omitted `engines.node` apart by the error's text prefix.
- **Walks.** Three functions try versions from newest to oldest: `buildCandidates` (Go, Npm, Bun, Cargo, Sbcl) and `planPythonTags` (Uv, Pdm) in `Update.Deps.Plan`, and `buildVersionCandidatesWithProgress` in `Update.Go.Plan`, which only tests call. All three collect versions without a full release and hand them to `withUpstreamTags`.
- **Reporting.** `withUpstreamTags` stores what it learned in the plan (`glpUpstreamTags`, GitHub sources only) and calls a hook. `Update.TagReport` collects the hook calls of a run, then logs and records them once. A cached plan feeds the same hook.
- **Callers.** `outdated`, the plan phase of `update`, the re-plan before a package is applied, the hypothetical Bun plan, and `rebuild` all go through these planners. `rebuild` passes only overlay versions and explains each one that gets no lane.

## Goals / Non-Goals

**Goals:**

- Keep the reason from the reader to the message, the check cache and the metrics.
- Put the skip-or-fail rule in the planners, so every caller follows it.
- Reuse the path that versions without a release already take.

**Non-Goals:**

- One walk instead of three.
- Changing lane selection, ceilings, or which versions are candidates.
- A new way to read any requirement file.

## Decisions

### D1. An undecidable target table counts only when a followed dependency has a local path

`followOne` checks `dsPath` before it records a `TIncomplete` reason. `followWorkspace` first resolves the dependency in the workspace document and records the reason only when the merged entry has a path. If the workspace document cannot be found, the version stays incomplete, as it is for active tables. Optional dependencies that are not enabled are already dropped before this point. `[patch]` paths are followed on their own, so a registry crate that is patched to a local path is still walked.

A crates.io crate behind such a table cannot be missed: the walk never reads registry crates, and a full build takes their `rust-version` from the extracted crates and compares it with the lane ceiling.

The reasons are reworded for the operator, for example `cannot evaluate cfg(target_vendor = "unknown") in tui/Cargo.toml`.

`cargoFloorPolicyVersion` goes from `"3"` to `"4"`, because the rule that produced a cached Cargo plan has changed.

*Alternatives:* adding `target_pointer_width` to the known conditions fixes only this case. Three-valued logic for `all` and `any` also fixes it, but a new condition on its own would still block a version. It would help only a mixed condition on a table with a local crate. In the last full run, 35 of 377 target tables held a local crate and none of them had an unknown condition.

### D2. Readers return a requirement or a reason

A new module `Update.Requirement` holds:

```haskell
data Requirement a = Readable a | Unreadable Text

data UnreadableVersion = UnreadableVersion
  { urVersion :: EbuildVersion,
    urReason :: Text
  }
```

Readers return `Either <error> (Requirement a)`. `Left` stays what it is: a failure that fails the plan.

| Ecosystem | Unreadable | Still a failure |
|---|---|---|
| Go | no `go.mod` at the tag, or no parseable `go` line | failed download |
| Cargo | `TagFloorIncomplete`; the first reason is used | `TagFloorFailed` (malformed TOML, escaping path, and so on) |
| Sbcl | no `sbcl.version`, or its text is not a version | failed download |
| Uv, Pdm | `requires-python` missing or not recognized | missing or malformed lock, failed download |
| Npm | `engines.node` present but not parseable | failed download, malformed JSON, omitted `engines.node` without a donor atom |
| Bun | no `package.json` at the tag, or no parseable minimum in it | failed download |

For Npm the fetcher returns a value with three cases (minimum, omitted, unreadable). This replaces `isNpmEnginesOmitted`, which matched the error text. The readers in `Update.Apply.Materialize` that run while a version is built turn `Unreadable` back into an error for that version.

`VersionCandidate` and `UvCandidate` keep their optional requirement. An unreadable version stays in the candidate list, and lane selection ignores it as before.

*Alternative:* a special `PlanError` for unreadable requirements. Rejected, because every walk would have to catch one kind of error and pass on the others.

### D3. The walks decide between skipping and failing

When a reader returns `Unreadable`, the walk checks whether the version is one of the package's local versions:

- **Not local:** remember it with its reason and go on.
- **Local:** stop with `PlanProbeFailed`. The message is `cannot read what <version> in the overlay needs: <reason>`.

A failed plan already leaves the package untouched and is never cached, so nothing else is needed to protect the ebuild. A local version that the walk does not reach is not read and does not fail.

`rebuild` plans overlay versions only and must fail just the unreadable one. `DepsPlanOps` gets a field that says whether an unreadable local version fails the plan. It is on by default, and `planLanes` in `Update.Apply.Rebuild` turns it off, next to where it already replaces `dpoListVersions`. `toGoPlanOps` copies the field.

*Alternative:* let each caller check the finished plan. Besides `rebuild` there are seven call sites, and one that forgot would remove an ebuild. It would also hide the real reason behind "no candidate satisfies any runtime ceiling" when no other version fits.

### D4. Skipped versions travel like versions without a release

- The walks return both kinds of skipped version. The function that finishes a plan (`withUpstreamTags`, renamed to match) stores the unreadable ones in a new plan field, `glpUnreadable :: Maybe [UnreadableVersion]`, for every source, and calls a new hook, `ppOnUnreadable`, also when planning then fails.
- `glpUpstreamTags` cannot carry them, because Npm sources have none.
- `DepsPlanOps` gets `dpoOnUnreadable`, next to `dpoOnUpstreamTags`. Where a caller silences the tag hook today (the re-plan before applying, and `rebuild`), it silences this one too.
- In the check cache the field is `unreadable_versions`, a list of `pv` and `reason`. `Nothing` means that the entry has no such field, and `cachedDepsPlanUsable` treats it as a miss for every ecosystem. The file's schema version stays 1.

### D5. One report for a run

`Update.TagReport` becomes `Update.PlanReport`, since it no longer reports only tags. Its notes also collect unreadable versions, and the one call in `app/Main.hs` and the one in `Update.Spine` report both kinds.

For each package, versions are merged over all its plans, with a live plan winning over a cached one. Then:

- the newest is logged as a warning: `<package>: skipped <version>: <reason>`, or `<package>: skipped <version> and <n> more: <reason>`
- each other one is logged as info: `<package>: skipped <version>: <reason>`
- every one becomes an `unreadable_version` event, and the counter `unreadable_versions` gets the total

An overlay version that failed its plan is not in this list. The package's failure already names it.

*Alternative:* a second reporting module. Rejected, because both commands would need a second collector and a second call for the same kind of message.

## Risks / Trade-offs

- **A package fails that planned before.** This happens when planning reaches an overlay version that is unreadable. → In the last full run, mise 2026.12.17 was the only version dropped, and it is not in the overlay. The error names the version and the reason.
- **A warning repeats on every run** when upstream never fixes a version and it sits between two lanes. → Accepted: it goes away once newer versions fill the lanes.
- **Npm and Bun packages now move to an older version instead of failing.** → The warning names the newer one, and an unreadable version in the overlay still fails.
- **Only the first Cargo reason is shown.** A version with several problems shows the next one after the first is fixed. → This keeps the line short.

## Migration Plan

Nothing to migrate. Deps entries without the new field are planned once more. An older build ignores the field and treats new Cargo entries as misses, because their policy version is unknown to it. Rolling back means reverting the commit.
