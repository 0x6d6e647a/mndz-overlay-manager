## 1. Renderer

- [x] 1.1 In `renderMulti`, compute per-group key width and bar-row action width from `ordered` (in terminal cells) before `fitRows`
- [x] 1.2 Add a per-group layout (aligned widths or unaligned) and pass it to `renderJob`
- [x] 1.3 In `renderJob`, clean key and action separately, pad with `cells`-based spaces, and keep the padded label out of `wrap`'s `cleanText`
- [x] 1.4 Implement the per-group fallback: use the unaligned layout when padding would make any single-line row wrap
- [x] 1.5 Confirm bar-bearing rows in an aligned group get equal bar widths

## 2. Tests (`test/Test/Progress.hs`)

- [x] 2.1 Equal-action running rows with different key lengths align action text and bars (colour off, exact columns)
- [x] 2.2 Different actions pad so bars share a column; a bar-less row is neither padded nor widening
- [x] 2.3 SKIPPED group aligns independently of RUNNING (no spinner offset)
- [x] 2.4 Widest row finishing narrows the next frame; folded rows keep full-group widths
- [x] 2.5 Narrow terminal falls back to the unaligned layout with no extra wraps
- [x] 2.6 Wide (`界`) and combining characters align by display cells
- [x] 2.7 Existing `testViewport` assertions still pass or are updated with justification

## 3. Docs and specs

- [x] 3.1 Update the panel samples in `README.md` (update progress example and smoke progress example) to the aligned layout
- [x] 3.2 Merge the `cli-activity` delta into `openspec/specs/cli-activity/spec.md` at archive and scrub delta residue
- [x] 3.3 `openspec validate align-progress-panel-columns --strict`

## 4. Gates

- [x] 4.1 `just build-release`, then `just check` (hk check) green, including coverage, hlint, stan and weeder
