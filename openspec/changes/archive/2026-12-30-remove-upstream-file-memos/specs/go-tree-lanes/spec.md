# Spec Delta

## REMOVED Requirements

### Requirement: go.mod cache does not serialize unrelated fetches

**Reason**: There is no separate go.mod cache any more. A `go.mod` is read like every other upstream file.

**Migration**: None for the operator. `upstream-files` makes both promises for every upstream file, in "A slow upstream file does not hold up others" and "A fetched upstream file is not requested twice in a run".
