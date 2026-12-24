# Spec Delta

## ADDED Requirements

### Requirement: README documents languages-off runs

`README.md` SHALL state, in the `smoke` section, which ebuilds get a run with languages off, that it is the native tilde run or an added native run, and how the run is labeled. The gate description SHALL mention the run. The craft app description SHALL state that a catalog named by a build script is kept when its flag is off.

#### Scenario: Operator sees the label

- **WHEN** an operator looks up `(languages off)` from a failed gate in `README.md`
- **THEN** the `smoke` section explains what that run builds and why it exists
