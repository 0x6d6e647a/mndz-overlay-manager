# SSH agent session delta

## ADDED Requirements

### Requirement: Overlay offer checks use the resolved push URL

For overlay publication, the GitHub SSH offer query and its pre-prompt checks SHALL apply to the resolved upstream push URL. A resolved GitHub web URL SHALL skip the SSH offer query for that endpoint.

#### Scenario: Overlay tracks a non-origin SSH remote

- **WHEN** the resolved overlay push URL is `git@github.com:org/overlay.git` and `origin` points elsewhere
- **THEN** the overlay offer check uses the resolved URL and queries host `github.com` as user `git` before any passphrase prompt

#### Scenario: Resolved overlay endpoint uses HTTPS

- **WHEN** the resolved overlay push URL uses HTTPS and the overlay's `origin` uses SSH
- **THEN** the overlay does not run an SSH offer query

## MODIFIED Requirements

### Requirement: SSH github push queries offered identities before unlock

When `update` will `git push` assets over SSH to host `github.com`, and git's SSH command is not overridden, the program SHALL run `ssh -G` for the identity files that connection will offer. The query SHALL NOT open a connection. It SHALL pass the URL's user when the URL names one, and SHALL finish before a passphrase prompt and before an `ssh-agent` starts. An `update` that will not push SHALL NOT run it.

#### Scenario: SCP-style URL queries as user git

- **WHEN** an assets push will run and the push URL is `git@github.com:alice/overlay-assets.git`
- **THEN** the program runs `ssh -G` for host `github.com` as user `git`
- **AND** it does not open a connection to `github.com`

#### Scenario: URL without a user omits the SSH user

- **WHEN** an assets push will run and the push URL is `ssh://github.com/alice/overlay-assets.git`
- **THEN** the program runs `ssh -G` for host `github.com` without an SSH user argument

#### Scenario: Update without an assets push does not query

- **WHEN** the operator runs `update` without publishing assets
- **THEN** the program does not run `ssh -G` for the assets worktree
