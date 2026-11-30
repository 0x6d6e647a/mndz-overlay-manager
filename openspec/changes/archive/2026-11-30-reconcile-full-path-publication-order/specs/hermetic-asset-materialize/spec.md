# Spec Delta

## MODIFIED Requirements

### Requirement: Host keeps publish and Manifest

After a successful full-path container materialize, the host CLI SHALL prepare the overlay ebuild and orchestrate `ebuild … manifest` and md5-cache through the Portage tools container specified by `portage-tools-container`. After the gate passes as specified by `update-smoke-gate`, the host CLI SHALL write the checksum sidecars, sign the assets commit, push the assets worktree, and upload the release as specified by `assets-publish`. The materialize session SHALL NOT run those steps. Neither container SHALL receive the GitHub token, GPG agent, or SSH agent solely to perform those steps.

#### Scenario: Token stays on the host

- **WHEN** full-path materialize finishes and assets publish begins
- **THEN** release create/upload runs in the host CLI using the host-resolved token
