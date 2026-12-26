# Captured tool output

Real output of uv 0.13.9, pdm 2.29.8 and the PyPI JSON API, captured on 2026-12-25 and trimmed. Do not edit these files by hand: a hand-written `uv.lock` once hid a parser bug, because it used a key that uv never writes. To change one, capture it again and update this file.

Local paths were replaced with `/work`. Nothing else was reworded.

| File | Source | Trimmed |
|------|--------|---------|
| `uv/codex-as-mcp.uv.lock` | `codex-as-mcp` 2026.6.29.1, as committed upstream | Kept 5 of 65 packages and at most 2 wheels each. `rpds-py` is a Rust sdist, and `colorama` is needed only on Windows |
| `uv/index.uv.lock` | `uv lock` on a small project, against a package index on 127.0.0.1 | No. `forked` is locked at two versions |
| `uv/index.freeze` | `uv pip freeze` after a frozen sync of that project on Python 3.13 | No |
| `uv/sources.uv.lock` | The same, with a git, a directory, an archive and a workspace dependency | No |
| `uv/sources.freeze` | `uv pip freeze` after a frozen sync of that project | No |
| `uv/dynamic.uv.lock` | `uv lock` on the `index` project with `dynamic = ["version"]` | No. The project entry has no `version` |
| `uv/local.uv.lock` | `uv lock` on a small project with a dependency from a local index (`format = "flat"`) and one from a wheel URL on 127.0.0.1 | No |
| `uv/local.freeze` | `uv pip freeze` after a frozen sync of that project | No |
| `uv/backend-dry-run.log` | Standard error of `uv pip install --dry-run --no-binary :all: --no-progress -v` for `hatchling`, with `--no-index --find-links` because it ran offline | Lines about local uv configuration |
| `uv/backend-dry-run-flit-core.log` | The same for `flit_core>=3.3` | The same |
| `uv/backend-dry-run-setuptools.log` | The same for `setuptools` and `wheel` | The same |
| `uv/cargo-vendor.stdout` | The source configuration that `cargo vendor` printed for `rpds-py` 0.27.0, taken from the published `codex-as-mcp` deps archive | No |
| `pdm/cmake-language-server.pdm.lock` | `cmake-language-server` 0.1.11, as committed upstream (lock 4.4.1) | Kept the packed packages and `colorama`, and at most 2 wheels each |
| `pdm/cmake-language-server.dry-run` | `pdm sync -G dev --dry-run` for that lock on Python 3.13 | No |
| `pdm/windows-marker.pdm.lock` | `pdm lock` on a small project that needs `colorish` directly, while `clicky` needs it only on Windows (lock 4.6.0) | No |
| `pdm/windows-marker.dry-run` | `pdm sync -G dev --dry-run` for that project | No |
| `pdm/nothing-to-do.dry-run` | The same command after a sync | No |
| `pypi/pytest-8.1.0.json` | `https://pypi.org/pypi/pytest/8.1.0/json`. Both files are yanked | Only `urls`, and only the fields the program reads or a test needs |
| `pypi/coverage-7.4.4.json` | `https://pypi.org/pypi/coverage/7.4.4/json` | The same, for the sdist and a few wheels |
| `pypi/pdm-backend.json` | `https://pypi.org/pypi/pdm-backend/json` | The same, for 7 of 40 releases: `0.0.0`, the pre-release `2.0.0a4`, `2.0.3` (yanked, no wheel), `2.4.0` (yanked), `2.4.9`, `2.4.10` and `2.5.0` |
