# Reference answers

What other implementations answer for the inputs in the first columns. The tests compare the program with these tables, so the suite needs none of the tools. `generate.py` writes every table. Do not edit one by hand.

Written on 2026-12-28 with Python 3.14.10.

| Table | Reference | Question | Command for one row |
|-------|-----------|----------|---------------------|
| `requires-python.tsv` | `packaging` 26.3 | Does the specifier contain the version? `invalid` when the specifier is refused | `SpecifierSet(specifier).contains(version, prereleases=True)` |
| `versions.tsv`, `suffixes.tsv` | Portage 3.0.83 | How does Portage order the two versions? | `portage.versions.vercmp(left, right)` |
| `pyproject.tsv` | `tomllib` of Python 3.14.10 | What does `build-system.requires` hold? `null` without the table, `"error"` for a broken document or a table without a list of strings | `tomllib.loads(document)` |
| `assignments.tsv` | bash 5.3.20 | Which value does the variable have in the end? | `eval "$text"; printf %s "${!variable}"` |
| `atoms.tsv` | Portage 3.0.83 | Which packages does the dependency string name, with every USE flag on? Does the atom match the version? | `portage.dep.use_reduce(text, matchall=True, flat=True)` and `portage.dep.match_from_list(text, ["a/b-version"])` |
| `provides.tsv` | Portage 3.0.83 | Does the version with this slot match the atom? | `portage.dep.match_from_list(atom, ["a/b-version:slot"])` |
| `cfg.tsv` | rustc 1.99.1 | On which targets does the condition hold? | `RUSTC_BOOTSTRAP=1 rustc -Zunpretty=expanded --crate-type=lib --target <target> -` |
| `engines.tsv` | `semver` 7.8.6 of npm 11.21.3, on Node 26.15.1 | What is the lowest version in the range? | `semver.minVersion(range)` |

Every file is UTF-8 with one row per line and a tab between the columns. The first line names the columns. Columns that can hold line breaks or quotes are JSON strings.

The targets of `cfg.tsv` are `x86_64-unknown-linux-gnu`, `x86_64-apple-darwin`, `x86_64-unknown-freebsd`, `x86_64-pc-windows-msvc` and `wasm32-unknown-unknown`.

In `assignments.tsv`, `PV` holds the text `${PV}`, so that a reference to it stays as written, like in the program.

## Refresh

```bash
python3 test/fixtures/references/generate.py
git diff --stat test/fixtures/references
```

The script needs `packaging`, Portage's Python modules, bash, rustc, npm and node on the host. It uses no network and always writes the same rows for the same versions. After a refresh, update the versions and the date above. To add a row, add its input to the script and run it.

Where the program differs from a reference on purpose, the test names the rows and the reason.
