# Runtime verification on amd64

## Dependency audit

The overlay ebuilds and expanded dependency fields in its md5-cache agree on the runtime packages. All 22 Cargo, eight go-module and two python-single-r1 cache entries include the corresponding runtime dependency. No absence exception applies.

| Example | Dependency evidence | Expected installation |
| --- | --- | --- |
| badger | Go build dependency, including the go-module floor | Exact Go ceiling |
| node-gyp | Node.js 22.22.2 or later with npm | Exact Node.js ceiling |
| biodiff | Cargo expands to a choice of rust-bin or rust from 1.74.1 | One eligible provider at the union ceiling |
| autolith | SBCL with source enabled | Exact SBCL ceiling |
| opencode | `~dev-lang/bun-bin-1.4.4` | 1.4.4 with any revision within the cap |
| ralph-tui | `>=dev-lang/bun-bin-1.3.6:0` | Exact Bun ceiling |
| codex-as-mcp and cmake-language-server | Explicit Python 3.13 dependency and single-target metadata | Slot 3.13 |

## Snapshot

Managed Gentoo commit `4892fc328f2b528fc80f44905b2d714f990af1bf`. Node.js has a live 99999999 ebuild with a conditional release keyword assignment. Rust has an older 1.92.0_p1-r1 ebuild that the numeric PV parser treats as raw text. Neither is a lane tip.

| Runtime | Plain | Tilde |
| --- | --- | --- |
| Node.js | 26.13.1-r1 | 26.15.0 |
| Go | 1.27.4 | 1.27.5 |
| rust and rust-bin | 1.99.1 | 1.100.0 |
| SBCL | 2.6.9 | 2.6.11 |
| bun-bin (overlay) | unavailable | 1.4.5 |

## Live runs

Times below are elapsed seconds from `runtime.log`, rounded to two decimals. Multiple resolver times are listed in execution order. The overlay and definition accepts are separate from these generated exceptions.

- `20261211T230236-0800-1802703.267a` ran the native spot checks. Badger passed with Go 1.27.4 plain and 1.27.5 tilde. The tilde probes took 7.95 and 3.42 seconds. Only `=dev-lang/go-1.27.5 ~amd64` was added.
- `20261211T230958-0800-1847982.3fdc` reran biodiff after correcting the raw Rust version ordering. Both lanes passed. The installed plain provider was rust-bin 1.99.1 (10.83 seconds for the dependency plan). Tilde installed rust-bin 1.100.0 (4.16, 2.07 and 3.02 seconds). Only `=dev-lang/rust-bin-1.100.0 ~amd64` was added.
- `20261211T230257-0800-1804698.ad11` reran node-gyp after excluding the live ebuild. Native plain verified 26.13.1-r1 and passed configure, producing binding.Makefile and config.gypi. Prefix plain tried to compile 26.13.1-r1 and failed in the C++ headers during dependencies. Neither plain run generated keyword exceptions.
- In the native spot checks, both Autolith runs passed. The installed plain SBCL was 2.6.9. Tilde installed 2.6.11 after probes of 7.40 and 3.88 seconds. Only `=dev-lisp/sbcl-2.6.11 ~amd64` was added. That command had planned biodiff before the Rust ordering correction, so use the separate biodiff run above for Cargo.
- In the same native spot checks, Pdm and Uv found stable Python 3.13 in 0.44 and 0.53 seconds respectively. Neither generated accepts or ran keyword discovery. cmake-language-server passed with Python 3.13.18_p1 and 3.14.10_p1 co-installed. For codex-as-mcp, Portage recorded installation of 3.13.18_p1, then failed compiling dev-util/codex-0.163.0 because V8 could not find GLib via pkg-config. The run stopped at dependencies before the installed query or package build.
- The Bun runs in that command generated no additional accepts. Opencode passed with bun-bin 1.4.4 under the 1.4.5 cap (3.33 and 1.53 seconds). Ralph TUI verified bun-bin 1.4.5 (4.56 and 1.97 seconds) and built. Its offline version check failed because cli.js could not find React and tried to download it.
- In the node-gyp rerun, both tilde probes requested only simdjson 5.4.1, nghttp2 1.71.0, nghttp3 1.19.0 and ngtcp2 1.26.0 in addition to the exact Node.js 26.15.0 accept, all with `~amd64`. The captured keyword sections are in `test/fixtures/smoke-runtime/`. Native discovery and confirmation took 10.44 and 5.75 seconds. Prefix took 1.16 and 0.88 seconds. Native verified 26.15.0 and passed configure with Makefile, addon.target.mk, binding.Makefile and config.gypi.
- Prefix tilde also verified 26.15.0. Configure returned `gyp info ok` and produced the same four files. The all-types command exited 1 with three passes and the plain-prefix dependency failure. The failure was a compile error at the expected revision. Neither tilde run fell back.

## Repository checks

Strict OpenSpec validation and `just check` passed, including 1,463 tests in the full coverage run. The known live failures remain enforced.
