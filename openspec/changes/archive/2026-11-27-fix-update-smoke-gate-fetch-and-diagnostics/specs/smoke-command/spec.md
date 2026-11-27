# Smoke command delta

## ADDED Requirements

### Requirement: Logged failure diagnostics

A failed smoke process or check SHALL log its failure reason and the relevant stage log path. When the stage output identifies the cause, the reason SHALL include a concise diagnostic. A failed distfile fetch SHALL name the full failing URL when available. A failed check SHALL identify the failed expectation or timeout and keep the full command output in its check log.

#### Scenario: Final distfile fetch fails

- **WHEN** a mirror attempt returns 404 and a later fetch for the same distfile fails at its published URL
- **THEN** the failure reason names the final failed URL when present in the output

#### Scenario: Portage reports a compile failure

- **WHEN** an emerge fails in its compile phase and Portage reports the phase and reason
- **THEN** the failure reason includes the Portage diagnostic and any available specific cause, such as the name of a missing pkg-config package

#### Scenario: Check failure prints a traceback

- **WHEN** a failed check reports an exception followed by a long traceback
- **THEN** the logged reason includes a short diagnostic identifying the exception and the check log path
- **AND** the check log contains the full command output
