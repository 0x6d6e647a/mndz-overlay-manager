# Design

## Context

`Update.Spine` opens the publishing SSH session and runs sync preflight for runs with work. `app/Main.hs` wires both repositories to the origin-specific push URL lookup and the shared sync helper. `commitAndPushOverlay` already joins the push under the overlay lock and hands off the commit notification while that push is in flight. See [proposal.md](proposal.md) for the problem and scope.

## Goals / Non-Goals

**Goals**

- Carry the checked overlay target through preflight, commit and push, and error handling.
- Keep the current run-level SSH session and the publication lock, execution slot, and commit notification behavior.

**Non-Goals**

- Change the assets path's remote selection, sync behavior, or Git commands.
- Add a publication destination option or alter Git configuration on disk.

## Decisions

### Resolve a run-scoped overlay target

Resolve the fully qualified local branch and its configured upstream remote and branch ref before the SSH bracket. Use Git's effective URL resolution for fetch and for the full list of push URLs. Require exactly one push URL and an exact match with the effective fetch URL, and refuse upstream mirror mode. Keep the existing GitHub URL classification and SSH offer checks. Pass the resolved overlay URL to those checks, leaving the assets URL lookup on its existing path.

The configured tracking relationship determines the target even when the remote is named `upstream` or the remote branch has a different name. The alternatives considered were restricting publication to `origin`, allowing split transport with an additional destination check, selecting one URL from a multi-URL remote, and overriding mirror mode. The chosen rules keep the checked target unambiguous and give operators actionable preflight errors.

### Compare against the freshly fetched destination ref

Fetch the exact upstream branch ref after SSH and token readiness, with the existing Git Operations check immediately before the fetch. Compare the intended local branch with the fetched commit from that invocation. Reuse the existing divergence classification and diagnostics where practical. The current broad remote fetch plus comparison with `@{u}` can depend on the worktree's remote-tracking ref mapping, so a successful fetch of unrelated refs cannot satisfy the overlay check.

### Push the captured commit to one destination

Pass the resolved target to the overlay publication callback and capture the full signed commit ID in the existing commit critical section. Use that ID as the explicit source and the resolved branch as the fully qualified destination. Use the captured ID in the recovery diagnostic too. A branch-ref source remains movable after commit or before recovery.

Make the command independent of implicit remote selection, configured refspecs, force, tag following, and recursive submodule publication. Account for Git's URL rewriting at invocation time. Simply feeding an expanded URL back to Git can apply another rewrite. Verify that fetch, push, and the rendered recovery command address the validated endpoint with normal Git configuration; use a controlled invocation or refuse if the binding cannot be preserved. Escape command arguments for recovery output. Apply Git Operations health immediately before push and route a refusal through the same halt path with the target and commit available.

## Risks / Trade-offs

- URL equality rejects split transport and different spellings of equivalent URLs. Explain the rule in the preflight diagnostic and README.
- The upstream can advance after preflight. Let the non-forced push refuse updates that no longer fast-forward, keep the signed commit, and halt publishing.
- Local bare repositories exercise Git ref behavior. Inject transport and health checks to cover the production GitHub restrictions and readiness ordering independently.

## Migration Plan

Configure the overlay branch to track a branch on a non-mirror remote with one effective push URL that matches its effective fetch URL. Update README guidance for preflight refusals and use of the explicit recovery command. Existing repositories can keep their remote and tracking configuration when it meets these requirements.
