# Design

## Context

See [the proposal](proposal.md) for the failure in the installed overlay package. The ebuild builds the `hk` binary with the Cargo eclass and an overlay-provided crates archive. Upstream's build script embeds the Pkl sources when both `Config.pkl` and `Builtins.pkl` are present.

## Goals / Non-Goals

**Goals**

- Match upstream release behavior using declared, version-matched inputs and an offline Portage build.
- Catch missing generated files at build time and check module resolution with the built executable.

**Non-Goals**

- Changing the HK executable's runtime dependencies or the manager's hook schema imports.

## Decisions

- Prefer the published HK 2.15.0 crate. Upstream generates `Builtins.pkl` and `builtins_meta.json` before publishing. Inspect the archive and verify its lockfile and binary build against the existing vendored crates before adopting it. If the crate is missing the generated inputs or is unsuitable for the build, retain the GitHub tag archive and run upstream's `scripts/gen_builtins.py` during source preparation using declared Python and Pkl CLI build dependencies. Invoke the generator directly so Portage supplies its tools.
- Require embedding on every build with `HK_REQUIRE_EMBEDDED_PKL=1`. A default-on USE flag was considered. Its disabled variant would reject the same `hk:/` imports that upstream emits by default.
- Add an ebuild test that validates a fixture using both public module entry points and references a builtin. Run the just-built binary with isolated, empty HK and Pkl caches and offline mode. Retain the compile guard for builds where the test phase is disabled. Independently verify the manager's real config with the installed revision.

## Risks / Trade-offs

- **Crate contents and lockfile compatibility are unverified.** Check both before switching the source. If the fallback generator is needed, verify it runs with the network sandbox enabled and produces both inputs.
- **The wrong executable or a warm cache can mask a regression.** Select the just-built executable explicitly in the package test and verify the installed package revision before the manager integration check.
- **The package lives in a sibling repository.** Perform packaging work in the overlay's own workspace and bring the resulting revision into the manager's verification environment.

## Migration Plan

Publish the tested overlay revision through the overlay's normal workflow, upgrade the installed HK package, and run offline validation followed by `just check` in the manager. Treat a rollback to the original 2.15.0 ebuild as restoring the known failure for `hk:/` imports.
