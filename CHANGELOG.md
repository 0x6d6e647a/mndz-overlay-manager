# Revision history for mndz-overlay-manager

## 0.1.0.0 -- YYYY-mm-dd

* Disk reservations end as the distfiles copy and the manifest fetch end. A package waiting for an atom provider no longer counts a finished copy against free space. The free-space gate now counts the upstream distfiles a DepsAndAssets package's `ebuild … manifest` run fetches, so a nearly full manager distfiles device can refuse a run it previously admitted. A fallback estimate prints a warning.
* Update defaults to two package slots (one on a single CPU). Smoke defaults to one. Outdated checks and egencache workers default to the host CPU count. Set build workers for update and smoke with `--make-jobs` and update compression threads with `--xz-threads`. Each tool count defaults to host CPUs divided by slots, rounded down to at least one. For example, `--jobs 1 --make-jobs 4 smoke` runs serial packages with four build workers. Inapplicable parallelism flags fail at startup.
* First version. Released on an unsuspecting world.
