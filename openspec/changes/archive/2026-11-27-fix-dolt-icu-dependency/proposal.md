# Proposal

## Why

Dolt fails to compile in a clean update gate because its Go regex binding needs ICU headers and the ebuild leaves ICU undeclared. The installed executable also links versioned ICU shared libraries.

## What Changes

- Publish Dolt 2.7.3-r1 with ICU declared for build and runtime.
- Configure a test Dolt identity in the Gastown smoke container so town setup can run.
- Verify the revision with standalone Dolt and Gastown smoke, then run a targeted Dolt update and verify that the selected newer version carries the dependency.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

None. The existing revision and Go donor rules cover this ebuild repair. The change declares `skip_specs: true`.

## Impact

The change affects the separate mndz overlay's Dolt ebuild and generated package metadata. Gastown receives ICU through its existing Dolt dependency. The manager continues to select upstream versions for the `dolt` package target.

## Non-goals

- Changing the regex backend or enabling additional upstream tests.
- Changing Beads or Gastown ebuilds, or changing how the update gate fetches dependency assets.
