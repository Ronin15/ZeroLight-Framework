# Core Systems 2 Changelog

Branch: `core_systems2`

Range: `main..core_systems2`

Base: `a00acd2` (`Merge pull request #13 from Ronin15/core_systems`)

Tip: `9097d7b`. Slice 75 is closed and archived. The owner ran the
manual display check: NPCs revisited after travelling far away have
moved and acted. 73's per-agent think interval stays on Slice 73.
At `c10419e`, `zig build test -Doptimize=ReleaseFast --summary all`
passed (2165/2165) and the full
`zig build test -Dsanitize-thread=true --summary all` passed (2165/2165)
with no ThreadSanitizer report. The first ReleaseFast run at `a89bc38`
failed one flaky tuner `sample_count` assert; `c10419e` changed those
tests to walked-count proofs. `zig build gpu-smoke` exited 0 on Metal
with MSL shaders. Slices 75, 87, and 88 are archived. Slice 35's
`world_gate` items are closed.

## Summary

The second core-systems branch. Slice 87 made render collect follow the
visible chunks' drawable runs. Slice 88 passed `DataSystem`, the step
contracts, the pipeline, and the shared kernels against the cost model.
Rows at rest then left the step, and Slice 75's tier mechanics made
distance set a think cadence instead of stopping an agent. Measured
numbers are Debug unless labelled.

## Slice 35: World Gate

- `437c8a1`: the wide world-gate pair measures scattered terrain reads
  past L2. Slice 89's measurement closed the `world_gate` items; rows stay
  in store order. The rest of slice 35 is AI decision math, after 55 and
  52D.

## Slice 87: Render Collect By Visible Chunks

Collect walks each visible chunk's drawable run. Sparse rows live on the
chunk. The GPU tile fill stays inline. Vulkan `gpu-smoke` passed; other
machines are not a gate. Archived at `1a7de8d`. Detail:
`docs/roadmap/archive/slice-87.md`.

## Slice 88: DataSystem, Step Contracts, Pipeline, And Core Kernels

Storage, step contracts, the pipeline, and the shared kernels pass the
cost model. The `production-step` comparison is accepted. `verify`
passed. Archived. Detail: `docs/roadmap/archive/slice-88.md`.

## Slice 75: Far Simulation

- `42b209c`: rows at rest stay out of the step. Movement, tier policy,
  chunk derive, the world gate, and plane entry dispatch the advancing
  prefix. Collision fill stays on the colliding prefix.
- `564c9d8`: distance sets a think cadence and no longer stops an agent.
  Bands `cognition` / `locomotion` / `kinematic` / `lowest` at 16 / 32 /
  48 chunks and beyond, cadences 4 / 16 / 32 / 64. A null region assigns
  `lowest`. The spatial index covers every AI row. `dormant` is inert
  rows only.
- `db2c974`, `5d7e0b2`: the far-from-observer signal follows the stored
  tier; far path requests already cover every band inside the fixed
  budget.
- `eda72f2`, `a6aa780`, `88217e7`: think order splices changed keys;
  chunk derive and tier class stay in one lane kernel through the short
  tail.
- `ac3c40f`, `2e04541`: chunk derive and the pending drain reserve each
  destination run once on the main thread before the link. After that
  reserve, the link allocates nothing. OOM rolls dest reserves and chunk
  columns back. Growth is counted.
- `d57f0bb`, `f2bc357`: `think_pack_tuner` records the cognition span.
  Perception, memory, and affect each pack at `listed`. Hole classify and
  optional retie record the count that round walks.
- `fefa60e`: pack jobs collect moved sources into range-owned `stamp_src`
  windows. `writePackedStamps` writes `pack_stamp` from stamp-slot
  ranges. The serial/threaded stamp parity test passed ThreadSanitizer at
  its 65-row fixture.
- `a3bd2ba`: every-band pipeline tests. An agent in `cognition`,
  `locomotion`, `kinematic`, and `lowest` thinks, moves, and paths at its
  cadence. Results ignore the render visibility window and match worker
  count.
- `70bc1ae`: think-order scratch is reserved at the population seam and
  sized for keyed removals. `reserveAiRows` holds `think_keys` to
  `count * 3`.
- `c10419e`: think-span tuner tests prove walked counts
  (`last_request.item_count` and `learned_item_count`). Those fields
  stay stored when `AdaptiveWorkTuner.record` drops a 0 ns batch.
- Wrap (Debug, `apple_m1`; counters are the proof; several tuned cases
  printed `settled=no`, so those times are not judged):
  - `far-sim` tuned: think-set sums over 64 steps equal the agent count
    at 1024, 4096, and 10000. Extent items at population 4096 keep that
    4096 sum, index 4096, movement 4097, and collision 1.
  - `production-step` level-count and level-side at population 4096:
    every row advances. Movement items stay 4097, index items stay 3584,
    dormant stays 0, and the five tier counts sum to 4101. L1 settled at
    3.86 ms, tiers `1373/2728/0/0/0`. L8 tiers `343/1198/512/0/2048`.
    L32 tiers `100/289/128/0/3584`. Side 512 tiers `1029/512/512/0/2048`.
    Side 2048 tiers `103/409/858/0/2731`. L8/L32 and sides 512/2048
    stayed `settled=no` at `--warmup 116`.
  - Near-observer A/B against `3d829a4`: `ai` 4096 tuned 1.86 ms vs
    1.77 ms and `steering` 1024 tuned 649.4 µs vs 655.9 µs, both within
    noise. Crowd `production-step` `101024008004096` 4.88 vs 4.87 ms,
    within noise, both `settled=no`. Spread `production-step`
    `1024008004096` 1.77 vs 2.42 ms, both `settled=no`, not judged.
    Base tiers `343/1198/512/2048` thinking=84; tree tiers
    `343/1198/512/0/2048` thinking=175: the 2048 far rows stay advancing
    on `lowest`.
  - `zig build verify --summary all` passed (32/32) at `70bc1ae` with
    Python 3.12 and Pillow. Default `/usr/bin/python3` is 3.9.6 and fails
    `zip(..., strict=True)` in `tools/pack_atlas.py`.
  - The owner ran the manual display check: NPCs revisited after
    travelling far away have moved and acted.
- Branch-end at `c10419e`: `zig build test -Doptimize=ReleaseFast
  --summary all` passed (2165/2165). The post-commit re-run was cached
  from the identical tree. The first ReleaseFast run at
  `a89bc38` failed `"packed think span tuners record the span and each
  listed column"` on a `sample_count` assert. Full
  `zig build test -Dsanitize-thread=true --summary all` passed
  (2165/2165) with no ThreadSanitizer report. `zig build gpu-smoke`
  exited 0: driver metal, MSL shaders, sprite and tilemap submitted,
  store A/B frames, wrapped toroidal word, transfer growth 96 -> 192
  bytes, OOM-swept upload left the store unchanged then drew.

Closed and archived. The owner ran the visual check. 73's per-agent
think interval stays on Slice 73. Detail:
`docs/roadmap/archive/slice-75.md`.

## Other Changes

- `819f015`: Grok Build rules, agents, skills, and hooks move onto
  `.cursor/`.
- Workflow commits on this branch keep the specialist pipeline, the
  design-then-implement order, and the cost-model send-back.

## Commit List

- `437c8a1` The wide world-gate pair measures scattered terrain reads past L2.
- `6902aa9` Collect walks each visible chunk's drawable run.
- `ae428ea` Off-view collect time stays flat as the unseen rows grow.
- `c649ae0` The implementer writes the plan's steps, not a second copy of its lines.
- `b57a007` A unit moves as the plan's steps, from design through review.
- `efe4b94` The implementer writes the first step before opening the later ones.
- `a4e832a` The Zig specialist writes the plan's code.
- `fb80826` The spawn prompt is the task, and a finished slice unit is committed.
- `c6c066c` Sparse rows live on the chunk, and collect follows the visible rows.
- `387f81b` Slice 87 resumes at the submit bench, not a rewrite of the landed code.
- `105a459` The render-prep bench reserves after the window is set.
- `f1f0ff9` Slice 87 records the GPU decision and the prep bench numbers.
- `5011383` The GPU tile fill stays inline because the copy is shorter than a worker dispatch.
- `abb1b8a` The notes say slice 87's collect items are landed and slice 88 is next.
- `c4bab87` Slice 87 records the verify failure and the Vulkan gpu-smoke.
- `f8c4ea9` A level change uses the drawable run reserved with the visual.
- `32f3f3a` Slice 87 records that verify passes.
- `b2a0c33` Slice 87 records the backend and subsystem review findings.
- `4a5951c` Slice 87's review findings are checklist items.
- `4604608` The draw list merges two ordered streams instead of sorting them.
- `145617a` Sprite prep streams lanes of sprites into the vertex columns.
- `c5deefa` Collect reads appearance from the drawable run.
- `e041b56` tooling updates
- `185f2df` The GPU plan walks the chunks the edit recorded.
- `19b77cb` An unchanged view patches the edited sparse chunk into the window.
- `4e890de` Collect emits an in-window dormant row and ignores simulation tier.
- `fbf4d7f` tooling updated, more trimming unecessary
- `d52bc00` Dense layer order sorts a depth key with the layer id.
- `87fab8e` An out-of-window player is emitted from its drawable slot.
- `f9c6f1c` Slice 87's docs match the landed collect and upload paths.
- `085e662` tooling update
- `68a4c20` roadmap updates
- `3538054`  text fix that ws taking an extremly long time on my mac.
- `c38da75` releaseSafe crash fix
- `a561a2b` grok agent effort tweaks
- `4892ca2` still trying to debloat this workflow
- `cf846fb` Stagger phases spread by cell and level, and the arrival record leaves with its holder.
- `27181b5` Agent steps stay on the named lines, and the library rules name the shared code.
- `dd40a1b` tooling agent reasoning update
- `ac43cee` Think phases are contiguous runs, and the pack streams one column at a time.
- `fb36d03` A MultiArrayList copy streams its columns, and each High names its source.
- `c0410c9` Plane entry gathers movement rows from the collision-bounds columns.
- `7515d17` Affect's gather runs on workers and streams its columns.
- `1ae9b7f` Memory visibility streams the co-ordered prefix of both stores.
- `4a3c396` The DataSystem cost-model audit is six open slice items.
- `94e02c3` The 60-second summary is an info line, and a repeated warn keeps a count.
- `d821bfc` idiom-lint rejects a log that skips the scoped logger.
- `fe598d1` The think-scratch count survives the step clear.
- `8c39cc3` A structural commit reserves its drawable runs before mutation.
- `4ab301d` A neighbor drawable hold belongs to the row that reserved it.
- `eec3740` Every slice item is designed, then implemented.
- `025589a` A new slice item from a review goes to design.
- `fed0fd5` A new slice item goes to design, then implementation.
- `c997322` Wrap the design-route lines.
- `89b9a8d` A design cost order includes the next smaller change.
- `744974f` A projection clear releases the map instead of walking its old capacity.
- `cd02b85` A short-path plan states every cost-model order for the change.
- `d301d85` A free slot at max generation is not reused.
- `8766dde` Releasing one stagger world destroys only that world's holders.
- `961c9b7` validateAiAgent bounds score, commitment, and sticky bonus.
- `4c4e229` Record Slice 88's landed storage items.
- `1b10ba3` Think images grow with the store reserve, not on the step.
- `70eaf5c` An over-share structural commit defers the rest and the step succeeds.
- `9bf93b0` Name the commit-share deferral as landed in the suggested order.
- `0e908d5` Record the step-contract audit's reserve finding.
- `be51501` Record the production-step tuned case unsettled at four times pre-measure.
- `c5d3de5` The production-step settle rerun does not authorize a tuner removal.
- `ec08bca` Run the production-step comparison after Slice 88's other items.
- `78d21bc` Navigation, movement, and path-request reserves follow the rows that write them.
- `ca2655f` Record the pipeline audit's two findings.
- `918e592` Think-order and think-pack retie only the rows whose index changed.
- `6f94c4f` Subset stores follow the rows they hold, and pack scratch follows the optional-store max.
- `3a8a9a0` Retarget the neighbor-index cites to the live reserve calls.
- `f9fdf32` Record the kernels audit's six findings.
- `21fc084` Perception facing's short tail is the same lane kernel as the full batches.
- `552d756` A cost-model miss is reworked in this branch before a plan closes.
- `6cb1879` Index key fill's short tail is the same lane kernel as the full batches.
- `d65064e` A cost-model miss is sent back and reworked, never passed on.
- `017b5f4` Send the run-bounds scan back. It still walks every AI row on main.
- `6276198` Sprite lanes take sin and cos from one lane primitive, tail included.
- `f202dcd` Run bounds come from nine searches of the sorted think keys.
- `6fc043d` Judge a shape against target scale, and bench that shape.
- `0962a94` A lane form lands with the production caller that uses it.
- `1b9a8fb` Revert "A lane form lands with the production caller that uses it."
- `503e6f8` Revert "Judge a shape against target scale, and bench that shape."
- `f70f5a2` Scan radii ceil through math.ceilToI32.
- `33d2a22` Contact loudness uses math.clamp.
- `58416a6` A repeated zero-size swapchain warns once.
- `ddd600a` Stagger phases spread by cell residue.
- `a22a0ff` The think set merges the phase runs it reads.
- `bf2a512` The player's plane entry uses the collision box.
- `065a97f` The affect gather's pipeline step matches serial and threaded.
- `7c31800` AI memory reads perception along the shared think prefix.
- `9f73d27` The neighbor index and per-AI scratch follow the rows they hold.
- `4bd2a05` The AI-memory bench reserves the population it runs.
- `5019440` The think-set bench measures two live runs.
- `e8e5133` The docs match the landed think set and the row reserves.
- `1f632cd` The verify fixtures follow the landed reserves.
- `e761374` Verify passed for Slice 88.
- `dc86850` The production-step gate was run and did not settle.
- `a19b4ad` Slice 88's production-step comparison is the judgment.
- `ee7c38a` Record the accepted production-step comparison on Slice 88.
- `42b209c` Rows at rest stay out of the step.
- `3d829a4` Slice 75 records that the inert-row items have landed.
- `564c9d8` Distance sets a think cadence and no longer stops an agent.
- `5bc97c0` The tier docs match the cost model.
- `9c01ba4` The dig world edit records a bench-only stage timer.
- `db2c974` The far-from-observer signal follows the stored tier.
- `5d7e0b2` Far path requests already cover every band inside the fixed budget.
- `37350b8` Slice 75 records its persistent scope state for later save work.
- `1e66cfe` Slice 75 files the scope audit.
- `eda72f2` Think order splices changed keys and leaves the rest in place.
- `a6aa780` Chunk derive keeps one lane kernel through its short tail.
- `88217e7` Tier class stays in one lane kernel through its short tail.
- `a4b6c0a` cleanup
- `819f015` Move Grok Build rules, agents, skills, and hooks onto .cursor/.
- `ac3c40f` Chunk derive reserves each destination run once before the link.
- `2e04541` Tighten dest-reserve proofs to the batched derive allocation count.
- `1a7de8d` Archive Slice 87 now that collect acceptance is met.
- `d57f0bb` Think-pack tuners record each pack at the count that round walks.
- `f2bc357` Think-pack tuner proof records the first hole and retie begin.
- `fefa60e` Think pack writes pack_stamp from range-owned stamp windows.
- `a3bd2ba` Every-band pipeline tests prove far agents still think, move, and path.
- `70bc1ae` Think-order scratch is reserved at the population seam and sized for keyed removals.
- `a89bc38` Slice 75 records the landed far-simulation work and leaves 73's think interval open.
- `c10419e` Think-span tuner tests prove walked counts without a 0 ns sample.
- `9097d7b` Branch-end gates record the ReleaseFast, ThreadSanitizer, and gpu-smoke passes.
