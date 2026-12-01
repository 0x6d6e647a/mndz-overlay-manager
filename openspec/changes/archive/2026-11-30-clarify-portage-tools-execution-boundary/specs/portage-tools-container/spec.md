# Spec Delta

## ADDED Requirements

### Requirement: Host orchestrates and the tools container executes

The host program SHALL manage worktrees, launch tool commands, sign commits, push, hold the GitHub token and upload releases. Every `ebuild … manifest` and `egencache` it launches SHALL execute in the Portage tools container against the bind-mounted overlay, managed tree and manager distfiles. Full-path language materialize SHALL execute in its own materialize container, and smoke in its own environment.

#### Scenario: GitMv Manifest and cache

- **WHEN** `update` renames a GitMv ebuild
- **THEN** the host performs the rename and git operations, and `ebuild … manifest` and package `egencache` run in the tools container

#### Scenario: Reuse path still uses Portage tools

- **WHEN** a DepsAndAssets unit takes the reuse path and needs a Manifest and package cache
- **THEN** no materialize container starts for that unit
- **AND** `ebuild … manifest` and `egencache` run in the tools container

#### Scenario: Full-path materialize separates the containers

- **WHEN** a full-path unit finishes language materialize
- **THEN** the pack ran in the materialize container and its Manifest and package cache run in the tools container

#### Scenario: Prune regenerates cache in the tools container

- **WHEN** `update` prunes ebuilds and regenerates the package Manifest and cache
- **THEN** those tool invocations run in the tools container

#### Scenario: Standalone gencache

- **WHEN** the operator runs `gencache`
- **THEN** every `egencache` invocation runs in the tools container and the host performs the signed commit

#### Scenario: Container receives no credentials

- **WHEN** a tool request carries `GITHUB_TOKEN`, `GH_TOKEN`, `GNUPGHOME`, `SSH_AUTH_SOCK`, `SSH_AGENT_PID`, or another `SSH_`-prefixed variable
- **THEN** none of them reach the tools container command
