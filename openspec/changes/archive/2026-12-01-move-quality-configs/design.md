# Design

## Context

The just recipes delegate check, analyzer, and hook installation commands to HK. HK passes a config path to Weeder, while Stan currently discovers its root-level config.

## Goals / Non-Goals

- Preserve project config discovery for direct HK commands, just recipes, and installed Git hooks.
- Preserve the committed analyzer policies and release HIE inputs.
- Keep other tooling and application configuration outside this migration.

## Decisions

Place all three files under `.config/`. HK discovers `.config/hk.pkl` through its standard lookup. The visible `config/` layout and the root-level `.hk.pkl` layout would each require supplying `HK_FILE` to direct HK commands and Git hooks as well as to the just recipes.

Use `--config-file=.config/stan.toml` for Stan and `--config=.config/weeder.toml` for Weeder. Both paths are relative to the repository root, like the existing HIE paths.

## Risks / Trade-offs

- An old root-level `hk.pkl` takes precedence over the relocated file → remove the old path and verify HK discovery with no `HK_FILE` override.
- Direct analyzer commands can miss the project baseline after the move → document the explicit flags and keep the existing just recipes as the standard entrypoints.

## Migration Plan

Land the three moves, analyzer command updates, and documentation together. Verify HK discovers the config and run the full quality gate. To roll back, revert the moves and path changes together.
