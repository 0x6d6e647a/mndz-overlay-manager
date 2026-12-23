# Spec Delta

## MODIFIED Requirements

### Requirement: Prefix checks run as a separate user

Checks of a prefix run SHALL run as a check user other than the prefix owner. The definition's check groups SHALL be created on the container's host system when the prefix did not create them, and the check user SHALL join them.

#### Scenario: Check group in prefix

- **WHEN** a definition's check groups name a group that does not exist on the container's host system and the prefix run reaches its checks
- **THEN** the check user is a member of a group with that name
