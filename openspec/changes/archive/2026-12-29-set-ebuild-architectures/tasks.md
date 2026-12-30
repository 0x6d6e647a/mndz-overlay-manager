# Tasks

The overlay is `../mndz-overlay`. Groups 1 to 4 change only the manager. Never run `pkgcheck` in the overlay itself, because it rewrites cache files there. Use a clone in a temporary folder.

## 1. The rule

- [x] 1.1 Check the starting point. Verify that `remove-leftover-versions` is archived, that `openspec list` shows no other change with work in progress, and that both worktrees are clean.
- [x] 1.2 Read cache entries of the managed Gentoo tree and the overlay, once per package and run (design D3, D4). Verify with tests for a missing entry, a stale entry, a live version and an entry with an eclass dependency.
- [x] 1.3 Match a dependency against a package's versions (design D5). Verify with tests for every operator, slots, `=…*`, versions with `_p`, `_rc` and a letter, and a property test that the new comparison agrees with `comparePV` on plain numbers.
- [x] 1.4 Add the rule of design D1. Verify with tests for every scenario of "Default dependencies of an architecture", "Dependencies come from the metadata cache" and "A flag that cannot work on an architecture is refused" that needs no ebuild to be written.
- [x] 1.5 Compare the rule with the real overlay, without writing anything. Verify that it gives the same packages and architectures as a `pkgcheck scan -c VisibilityCheck` of a clone, and explain each difference. On 2026-12-28 both gave 22 packages, and one flag in `filmcraft`.

## 2. Planning and writing

- [x] 2.1 Apply the rule to lane targets in every plan (design D2). Verify with tests for every scenario of "Lanes only where the package can be installed", for a plan from the check cache, for Uv and Pdm, and for "No architecture left is an error".
- [x] 2.2 Give every `GitMvAndManifest` policy its architectures, and `claude-agent-acp` arm64 (design D7). Verify with a test that no such policy has an empty list, and with tests for every scenario of "Listed architectures of renamed packages".
- [x] 2.3 Write and remove the block of flag rules (design D6). Verify with tests for its three scenarios, and that writing the same rules twice changes nothing.
- [x] 2.4 Publish an architecture change as the next revision for `DepsAndAssets`, renamed and channel packages, `rebuild` included. Verify with tests for every scenario of "An architecture change is a new revision" and "Every ebuild gets its architectures from one rule", and that a held revision resumes like any other.
- [x] 2.5 Download the source archive of a new revision when it is recorded but not cached (design D11). Verify with tests for both scenarios of "The archive of a new revision is downloaded and compared", with a stand-in that downloads only unrecorded files, as Portage does.
- [x] 2.6 Read Gas Town's version gates without a clone when its assets are reused (design D12). Verify with tests for both scenarios of "Gates are read without a build container", with a clone that always fails.

## 3. Output and feeds

- [x] 3.1 Print the line of design D8 in `outdated` and `update`. Verify with tests for every scenario of "An architecture change prints one line" and "The line names each change and its reason", with exact text.
- [x] 3.2 Return each architecture's version from the feeds, log the warning, and do not store the result (design D9). Verify with tests for every new scenario of `update-source` and `check-cache`, and that a package that waits is not also reported as being at the latest version.
- [x] 3.3 Take Grok Bot's commit from the feeds that report the planned version. Verify with tests for every scenario of "Grok Bot GitMv rewrites the commit pin".

## 4. Documentation and gate

- [x] 4.1 Update `README.md`: the `outdated` and `update` sections, and the paragraph about apt repositories. Verify against the `project-docs` delta, and that no sentence still says that differing feeds are an error.
- [x] 4.2 Run `just check`. Verify that it passes with no new coverage exception, disabled warning, or stan or weeder change.

## 5. claude-agent-acp on arm64

- [x] 5.1 Make the next revision by hand (design D10): `KEYWORDS="-* ~amd64 ~arm64"`, `arm64? ( !bundled-claude )`, and removal of the nested CLI for every architecture. Verify that:
  - `just run smoke dev-util/claude-agent-acp` passes for both smoke types;
  - in an emulated `linux/arm64` Node container without network, the install steps of the ebuild work, `--version` prints the version, and no `claude-agent-sdk-linux-*` package is left;
  - `outdated` prints nothing for the package.
- [x] 5.2 After the operator approves, commit and push the revision with its Manifest and cache entry. Verify that the overlay is level with its upstream.

## 6. First real run

- [x] 6.1 Run `just run outdated`. Verify that every package from 1.5 is listed, either with an architecture line that matches 1.5 or with a new version, and that no other package has an architecture line.
- [x] 6.2 After the operator approves the updates and their pushes, ask them to run `just run update dev-util/cmake-language-server dev-util/codex-as-mcp` on their TTY. Verify that the printed lines match 6.1, that each commit has one new revision or version, and that its `KEYWORDS` match 1.5.
  - `cmake-language-server` 0.1.11-r2 is published.
  - Left out by the operator on 2026-12-29: `codex-as-mcp`. Its smoke test installs `dev-util/codex` 0.163.0, which does not build because its ebuild does not list GLib. Fixing `codex` is out of scope. `outdated` keeps showing the architecture line of `codex-as-mcp` until then.
- [x] 6.3 Tell the operator how long the remaining packages may take, and let them choose the time and the packages. A craft app may wait for its next version. Verify afterwards that `just run outdated` prints architecture lines only for the packages they left out, and record those here.
  - 24 packages are published. `outdated` prints an architecture line only for `codex-as-mcp` (see 6.2).
  - Left out by the operator on 2026-12-29: `autolith`. The smoke test of 0.82.2 fails because `files/validate-install.lisp` in the overlay still requires `script/windows-stat.lisp`, which upstream no longer ships. That is a packaging fix of its own. `outdated` shows `autolith` as a new version, not as an architecture line, and 0.81.3 keeps `~sparc` and `~x64-macos` until a newer version is published.
- [x] 6.4 Run `pkgcheck scan -c VisibilityCheck` on a fresh clone. Verify that it names only packages that were left out in 6.3, or a difference that 1.5 explained.

## 7. Final check

- [x] 7.1 Run `just check` and `openspec validate set-ebuild-architectures --strict` on the finished tree. Verify that both pass.

## Workflow follow-up

- Sync the deltas into the living specs and archive this change (`/mndz-openspec-finish`).
- Not planned here: `arm64` for `codex-acp`, which has to wait for `codex`, and arm64 smoke tests, which are the operator's own later change.
