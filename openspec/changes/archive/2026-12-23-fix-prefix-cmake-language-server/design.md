# Design

## Context

See proposal.md for motivation. These facts come from scratch runs on 2026-12-22:

- With only the pdm lookup fixed, the prefix build fails next at `/usr/bin/python3.13 -m venv`. With every path fixed, prefix and native smoke pass.
- Prefix smoke runs Portage without its sandbox, so `addpredict` does nothing there.
- pdm runs the virtualenv's interpreter on its own source tree. pdm is installed for 3.14 and the virtualenv uses 3.13, so each build writes 23 `cpython-313.pyc` files under `python3.14/site-packages`.
- In a prefix the image path is too long for a shebang. pip and pdm then write a `#!/bin/sh` launcher that `exec`s the interpreter. It works after the path rewrite.
- `rewritePythonBinPath` already rewrites the version in `${BROOT}/usr/bin/python3.13` and `${EPREFIX}/usr/bin/python3.13`.

## Goals / Non-Goals

**Goals:**
- One ebuild that works natively and in a prefix, and survives the updater's slot rewrite.
- No writes to the live Python tree, and a clear failure if they come back.

**Non-Goals:**
- Supporting `BROOT` different from `EPREFIX` as a tested setup. The roles are written correctly, but smoke cannot tell them apart.

## Decisions

### D1. Literal paths by role

| Path | Root |
|---|---|
| python-exec `pdm` script, Python that runs the rewrite helper | `${BROOT}` |
| `python3.13 -m venv` in `src_install` and `src_test` | `${EPREFIX}` |
| destination passed to `pdm_rewrite_venv_paths` | `${EPREFIX}${dest}` |

The virtualenv links to its interpreter, so that path is a runtime path. The `dosym` targets are already relative.

*Alternative:* `${PYTHON}` from the eclass. It is a `BROOT` path, which is the wrong role for the virtualenv link.

### D2. Run pdm from a private copy

A helper replaces `pdm_predict_host_bytecode`:

1. Pick one python-exec `pdm` script: `${EPYTHON}`'s when it exists, otherwise the first match. Die when there is none.
2. Read its interpreter from the shebang, and find the site-packages directory that holds `pdm`.
3. Copy `pdm`, `packaging` and `dep_logic`, plus the `.dist-info` directories of `packaging` and `dep_logic`, into `${T}`.
4. Run the guard (D3).

A small wrapper runs that same script with `PYTHONPATH` set to the copy, for the `pdm` calls only. Running the chosen script directly means the copy and the running pdm always match. pip and pytest do not see the copy.

The `.dist-info` directories matter: pdm finds these two modules through their metadata. A copy without them passed smoke but still wrote all 23 files. With them it wrote none, natively and in a prefix.

*Alternatives:*
- Require pdm for the virtualenv's slot. It also writes nothing, but default flags then stop `emerge` with about 68 USE changes in a prefix.
- Accept the files. After `dep-logic` is removed, its leftovers still import as an empty module.
- Delete the files after the sync. A build phase would then delete from the live system.

### D3. Guard the lookup

With the wrapper's environment, the pdm interpreter prints where `pdm` is imported from and where the metadata of `packaging` and `dep_logic` points. The build dies unless all three are inside the copy. This checks the lookup in every build, including users' builds. The smoke check in D4 checks the result.

### D4. Smoke checks

`version` stays first, followed by:

- `format`: `cmake-format -` with `PROJECT( x )` on standard input.
- `session`: `cmake-language-server` with a fixed exchange as `cmdStdin`. A pure helper builds the `Content-Length` frames, so no script or client is needed. It opens two documents, because `cmake-format` fails on the incomplete `add_exec` line. Both sit directly in `/tmp`: the server runs `cmake-format` in the document's directory, so that directory must exist. In scratch runs it took about 1.5 seconds and exited `0`.
- `no-stray-bytecode`: a shell script over `"${EPREFIX}"/usr/lib/python3.*` that prints each `.pyc` whose `cpython-` tag differs from the directory's version. It takes the version from the directory name, so slot changes do not affect it.

### D5. Seed spec states rules

Requirements refer to the package version and the chosen slot. `0.1.11` appears only in examples and in its locked package list. Five requirements are renamed to match. The capability keeps its name. Its Purpose cannot change through a delta, so a task edits it in the living spec.

## Risks / Trade-offs

- [A pdm update changes how it finds its modules] → The guard stops the build, and `no-stray-bytecode` catches causes the guard does not know.
- [pdm starts to run another module under the virtualenv's Python] → The guard misses this. Smoke catches it at the next run, and the native sandbox should fail the merge now that `addpredict` is gone.
- [The updater copies the ebuild to a new slot] → The rewrite test covers both prefixed forms.
- [`no-stray-bytecode` finds files that another package ships] → A task checks it on both images before the overlay is pushed.

## Migration Plan

The manager and overlay changes can land in either order. New checks should run against `-r1`, because 0.1.11 never reaches them in a prefix. To roll back, revert the overlay commit.
