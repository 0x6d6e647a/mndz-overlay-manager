# Proposal

## Why

The HK, Stan, and Weeder configs use different naming conventions at the repository root. Grouping them under `.config/` gives contributors one place to find them and preserves HK's automatic project config discovery.

## What Changes

- Move the three files to `.config/hk.pkl`, `.config/stan.toml`, and `.config/weeder.toml`.
- Configure the HK analyzer steps to pass the new paths explicitly.
- Update contributor and agent guidance and the Stan config path in the documentation spec.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `project-docs` will identify the relocated Stan baseline where it describes contributor documentation.

## Impact

`just check`, direct `hk check`, and installed Git hooks continue to discover the shared HK configuration. Direct Stan and Weeder invocations that use the repository baseline need the updated config paths.

## Non-goals

Changing tool versions, analyzer baselines, quality gate behavior, application behavior, or the location of other repository files is outside scope.
