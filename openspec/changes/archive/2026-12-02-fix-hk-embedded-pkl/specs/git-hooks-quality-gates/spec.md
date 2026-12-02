# Spec Delta

## ADDED Requirements

### Requirement: Overlay HK provides offline Pkl modules

Every supported build of `dev-util/hk` from the mndz overlay SHALL resolve `hk:/Config.pkl` and `hk:/Builtins.pkl` offline with empty HK and Pkl caches.

#### Scenario: Overlay package validates both bundled module entry points

- **WHEN** a contributor runs the overlay-packaged `hk validate` on a configuration that amends `hk:/Config.pkl` and imports and uses a builtin from `hk:/Builtins.pkl`, with empty caches and no network access
- **THEN** validation succeeds
