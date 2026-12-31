# Contributor and agent entry point. `just` with no recipe lists these recipes.
#
# Requires just 1.55 or newer. Flavors and Cabal flags live in scripts/with-flavor.
# Short build, test, and run recipes use the dev flavor. Release recipes are explicit.

# List recipes. Does not launch the manager.
default:
    @just --list

# Run the manager from the dev flavor. Arguments are the manager's own argv.
[positional-arguments]
run *args:
    #!/usr/bin/env bash
    set -euo pipefail
    if [[ "${1-}" == -- ]]; then shift; fi
    exec ./scripts/with-flavor dev -- run mndz-overlay-manager -- "$@"

# Build every component in the dev flavor.
build:
    ./scripts/with-flavor dev -- build all

# Remove one flavor's build outputs (default dev) or all of dist/ and coverage/.
[positional-arguments]
clean flavor="dev":
    #!/usr/bin/env bash
    set -euo pipefail
    case "$1" in
        dev|release|coverage-dev|coverage-release) set -- "dist/$1" ;;
        all) set -- dist coverage ;;
        *) printf 'Unsupported cleanup selector %q. Expected dev, release, coverage-dev, coverage-release, or all.\n' "$1" >&2; exit 1 ;;
    esac
    rm -rf -- "$@"

# Uninstrumented tests in the dev flavor. Optional tasty pattern.
[positional-arguments]
test *pattern:
    #!/usr/bin/env bash
    set -euo pipefail
    pattern="{{ pattern }}"
    if [[ -z "${pattern}" ]]; then
        exec ./scripts/with-flavor dev -- test all
    else
        exec ./scripts/with-flavor dev -- test all --test-option=-p --test-option="${pattern}"
    fi

# Property tests with a new random seed and many cases. Optional number of cases.
[positional-arguments]
properties cases="100000":
    #!/usr/bin/env bash
    set -euo pipefail
    if [[ $# -ne 1 || ! "$1" =~ ^[1-9][0-9]*$ ]]; then
        printf 'Unsupported number of cases %q. Expected a whole number above zero.\n' "$*" >&2
        exit 1
    fi
    seed="$(od -An -N4 -tu4 /dev/urandom | tr -d ' ')"
    printf 'Seed %s, %s cases for each property. To repeat this run:\n' "${seed}" "$1"
    printf '  TASTY_TIMEOUT=30m TASTY_QUICKCHECK_REPLAY=%s TASTY_QUICKCHECK_TESTS=%s just test Properties\n' "${seed}" "$1"
    exec ./scripts/with-flavor dev -- test all --test-show-details=direct \
        --test-option=-p --test-option=/Properties/ --test-option=--timeout=30m \
        --test-option="--quickcheck-replay=${seed}" --test-option="--quickcheck-tests=$1"

# Run the manager from the release flavor. Arguments are the manager's own argv.
[positional-arguments]
run-release *args:
    #!/usr/bin/env bash
    set -euo pipefail
    if [[ "${1-}" == -- ]]; then shift; fi
    exec ./scripts/with-flavor release -- run mndz-overlay-manager -- "$@"

# Build every component in the release flavor and collect its HIE.
build-release:
    ./scripts/with-flavor release -- build all

# Uninstrumented tests in the release flavor. Optional tasty pattern.
[positional-arguments]
test-release *pattern:
    #!/usr/bin/env bash
    set -euo pipefail
    pattern="{{ pattern }}"
    if [[ -z "${pattern}" ]]; then
        exec ./scripts/with-flavor release -- test all
    else
        exec ./scripts/with-flavor release -- test all --test-option=-p --test-option="${pattern}"
    fi

# Debug coverage flavor. No pattern writes the gate reports and checks the floors; a pattern reruns one test.
[positional-arguments]
coverage *pattern:
    #!/usr/bin/env bash
    set -euo pipefail
    pattern="{{ pattern }}"
    if [[ -z "${pattern}" ]]; then
        exec ./scripts/coverage
    else
        exec ./scripts/with-flavor coverage-dev -- test all --test-show-details=direct --test-option=-p --test-option="${pattern}"
    fi

# Optimized coverage reports. Not part of the quality gate, and checks no floors.
coverage-release:
    COVERAGE_FLAVOR=coverage-release ./scripts/coverage

# Full quality gate. Does not install missing tools.
check:
    hk check

# Format Haskell sources with ormolu. Does not stage files.
format:
    hk fix -S tools-preflight -S ormolu

# Hlint only.
hlint:
    hk check -S hlint --all

# Stan on release-flavor library HIE. Builds that flavor first.
stan: build-release
    hk check -S stan --all

# Weeder and the limit on test-only code, on release-flavor HIE. Builds that flavor first.
weeder: build-release
    hk check -S weeder -S test-only-code --all

# Install project-local quality tools, then git hooks. Does not build the manager.
init: init-tools init-hooks

init-tools:
    ./scripts/install-dev-tools

init-hooks:
    hk install
