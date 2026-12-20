# Proposal

## Why

Run `20261217T113850-0800-3794094.6109` held `dev-util/autolith-0.77.3` during native SBCL ~amd64 preparation because five of the donor ebuild's seven exact-text edits no longer match upstream. Even after those edits succeed, the package would omit client and daemon sources and its validator would reject the new recovery inputs.

## What Changes

- Revise the highest overlay donor to `autolith-0.76.0-r1.ebuild`. Replace the inline Python substitutions with an overlay helper that checks Lisp forms, reports incompatible sites by name and supports a read-only check.
- Relocate the active image before it dispatches to either client or daemon. Preserve recovery, the recorded install root and build-time source path translation.
- Include the new runtime sources in the tracked install set before building either core. Validate both recovery layouts across retained releases and review the dependency license inventory.
- Exercise the held 0.77.3 source and deps on native and prefix. Publish the newest eligible version through the existing gated `update autolith` workflow.

## Non-goals

- Changes to manager code, CLI, smoke definitions, SBCL lane selection, dependency materialization or apply rewrite fields.
- Changing the installation layout, weakening image compatibility checks, pinning publication to 0.77.3 or resuming the held patch.
- Filing the upstream relocation request, changing the GitHub source policy or addressing unrelated package failures.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

None. The existing `dev-util-autolith-seed`, `smoke-checks` and `update-apply` requirements already cover the package behavior. This repair follows the October Autolith changes with `skip_specs: true`.

## Impact

- **mndz-overlay** carries the revised donor, a helper under `dev-util/autolith/files/`, the shared `validate-install.lisp` and matching package metadata. The retained `0.71.1-r3` must continue to build and validate.
- **mndz-overlay-manager** holds the planning and verification record. Its existing `DepsAndAssets Sbcl` path carries the donor body into future bumps.
- **mndz-overlay-assets** receives the dependencies of the version selected by the updater once its gates pass.
