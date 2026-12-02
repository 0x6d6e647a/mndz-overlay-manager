# Design

## Context

`just check` invokes system HK. The explicit check and pre-commit hooks share the quality steps, while the fix hook runs preflight and Ormolu only. See the proposal for the migration rationale.

## Goals / Non-Goals

**Goals**

- Use the schema supplied by the same executable that runs the quality gates.
- Preserve command selection, step order, and index behavior across the migration.

**Non-Goals**

- Exact binary version management and result caching.

## Decisions

- Amend `hk:/Config.pkl` and document HK 2.15.0 as the minimum. A versioned package import would keep Pkl evaluation on an independent version. The bundled module follows the installed runner and resolves locally.
- Rely on HK's pre-commit staging default and retain the explicit Git stash and fix settings. Keep `stage = false` for standalone formatting. An explicit pre-commit staging value would duplicate the upstream default.
- Compare hook plans using equivalent file selections before and after the change. Exercise a partially staged Haskell file in a scratch checkout to verify actual index and worktree effects.

## Risks / Trade-offs

- A system HK upgrade can change parsing or hook defaults. Use configuration validation and the hook checks below to catch incompatibilities when adopting a new version.
- Contributors on older HK versions need an upgrade. Document the requirement with the existing setup instructions.

## Migration Plan

Update the schema import and contributor prerequisites together. Validate the bundled schema with a cold cache, compare hook plans, verify staging behavior in isolation, and run `just check`. If rollback is needed, revert the import and prerequisite documentation together.
