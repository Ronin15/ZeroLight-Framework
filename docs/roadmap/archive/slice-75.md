## Slice 75: Far Simulation

> [Roadmap index](../../framework-implementation-slices.md) · Depends on: [Slice 64G](../slices/slice-64g.md); its core-branch items after [Slice 88](slice-88.md) (branch order) · Track: [Emergent AI](../tracks/emergent-ai.md)

**Status: landed.** Inert rows, tier mechanics, the dest-run reserve,
the think-pack tuners, the `pack_stamp` windows, the every-band tests,
`zig build verify`, the wrap benches, and the owner's manual display
check have landed. 73's per-agent think interval stays on
[Slice 73](../slices/slice-73.md). Its core-branch items (owner
2026-10-16; index, merged order 9b) are the inert-rows item and the tier
mechanics: fidelity bands, every agent thinking at its band's cadence,
whole-population index coverage, movement near full rate, and `dormant` for
inert rows only. They need nothing from 73; 73's per-agent interval later
takes the band as one input (Architecture notes).

Goal: fidelity falls with distance from the observer (the camera focus, or
a player when a game has one), and nothing that exists stops advancing.
Far-off AI thinks on slower ticks instead of being skipped; movement stays
near full rate; `dormant` holds only inert things (items at rest), which
still change slowly (decay outdoors); only unimportant ambient spawns may be
recycled far from the observer, never important population. Scope derives
from the observer (`docs/architecture.md` § Target Model). This slice covers
the observer's world; 74 applies the lowest band to worlds the observer is
not in.

### Current foundation

Scope comes from the observer's fixed-step view. Distance sets a band and a
think cadence. Agents are never `dormant`.

- Tiers (`src/game/simulation_scope.zig`): `SimulationTier` `dormant`
  (inert rows only), `kinematic` (moves, no collision), `locomotion` (moves
  and collides), `cognition` (same collision as locomotion, cadence 4),
  `lowest` (moves, no collision, cadence 64). `allowsCognition` is true for
  every tier except `dormant`. Think cadences are 4 / 16 / 32 / 64.
- Bands: `tierForChunkDistance` over `cognition_halo_chunks` (16),
  `locomotion_halo_chunks` (32), and `kinematic_halo_chunks` (48) chunks
  past the view; past that halo the band is `lowest`.
  `ActiveRegion.lodDistance` adds `level_distance_chunks` (16) per level
  away from the view's level.
- Tier policy (`scanTierPolicy` in `src/game/systems/simulation_scope.zig`,
  stage `tier_policy`) assigns `cognition`, `locomotion`, `kinematic`, or
  `lowest` through `set_simulation_tier` commands at the commit seam.
  Distance does not write `dormant`. A null region assigns `lowest`.
- The think set is the due groups of the whole AI population
  (`mergeThinkSet`, then `packThinkSpan`). The spatial index is every AI
  row. `always_active` thinks every step. Cadence is a pure function of
  band, `stagger_phase`, and the step (`thinksThisStep`). 73's per-agent
  think interval is not in this tree.
- Source: `simViewRegion` (`src/game/simulation_pipeline.zig`) reads
  `sim_view` = `GameDemoState.simViewRect()`, the camera as of the previous
  step's end (`updateCamera` runs after `pipeline.update`), anchored at
  `player.current_level`. Render visibility never feeds it.
- A world with no chunks yields no region and assigns `lowest`; cadence
  still applies.
- One observer, one view, one world (74).
- Movement integrates the advancing prefix
  (`src/game/systems/movement.zig:219`). The tier policy scans that same
  prefix (`queueTierChanges`, `src/game/systems/simulation_scope.zig:1819`).
- Measured at the wrap (Debug, `apple_m1`; counters are the proof; several
  tuned cases printed `settled=no`, so those times are not judged):
  - `far-sim` tuned: think-set sums over 64 steps equal the agent count at
    1024, 4096, and 10000 (steps 16, 64, and 156–157). Extent items at
    population 4096 keep that 4096 sum, index 4096, movement 4097, and
    collision 1. Example live summary at warmup 132: `far-sim 4096`
    `think_sum=4096 lowest=4096 think_step=64-64 index=4096 movement=4097
    collision=1`.
  - `production-step` level-count and level-side at population 4096:
    every row advances. Movement items stay 4097, index items stay 3584,
    dormant stays 0, and the five tier counts sum to 4101. L1
    `1024001004096` settled at 3.86 ms, tiers `1373/2728/0/0/0`. L8
    `1024008004096` tiers `343/1198/512/0/2048`. L32 `1024032004096`
    tiers `100/289/128/0/3584`. Side 512 `512008004096` tiers
    `1029/512/512/0/2048`. Side 2048 `2048008004096` tiers
    `103/409/858/0/2731`. L8/L32 and sides 512/2048 stayed `settled=no`
    at `--warmup 116`.
  - Near-observer A/B against `3d829a4`: `ai` 4096 tuned 1.86 ms vs 1.77 ms
    and `steering` 1024 tuned 649.4 µs vs 655.9 µs, both within noise.
    Crowd `production-step` `101024008004096` 4.88 vs 4.87 ms, within
    noise, both `settled=no`. Spread `production-step` `1024008004096`
    1.77 vs 2.42 ms, both `settled=no`, not judged. Base tiers
    `343/1198/512/2048` thinking=84; tree tiers `343/1198/512/0/2048`
    thinking=175: the 2048 far rows stay advancing on `lowest`.
- Pre-change baseline, `production-step` tuned (Debug, `5d5a089`): half the
  rows were dormant at the base config, 87% at L 32, and 68% at side 2048.
  The step got cheaper as rows froze.

### Architecture notes

- Owner direction (2026-10-08), fixed: far AI thinks on slower ticks;
  movement stays near full rate; `dormant` only for inert things, which still
  change slowly; only unimportant ambient spawns are recycled, far from the
  observer; worlds the observer is not in still step; nothing is evicted from
  the simulation (`.cursor/rules/engine-design.mdc` § Target scale).
- Tiers set fidelity, never whether an entity advances
  (`.cursor/rules/simulation.mdc` § Scope and tiers).
- Cadences are pure functions of deterministic state (band, entity,
  `StepIndex`), never wall clock, render cadence, or measured cost
  (`.cursor/rules/simulation.mdc` § Determinism). Per-step work budgets are
  fixed counts with deterministic deferral
  (`.cursor/rules/budgets-capacities.mdc`).
- Scope derives from the observer's fixed-step view and defines a lowest
  band that 74 applies to worlds the observer is not in, instead of the
  full-active fallback. The Scope-and-tiers rule names a single `sim_view`
  and is updated in the same change.
- Far agents path over the whole-world chunked nav within the fixed per-step
  request budget (`.cursor/rules/pathfinding.mdc`; needs 64G).
- 62 owns the important/ambient population classes and the recycling
  itself; 75 provides the deterministic far-from-observer signal it uses.
- 75 owns spatial-index coverage of the whole population: every agent thinks,
  so every agent is indexed for perception and steering queries, in every
  band.
- Think work follows population divided by each band's cadence. The index
  and movement follow the agents, every step. None of that grows with world
  extent (`.cursor/rules/engine-design.mdc` § Cost model). Serial and threaded
  paths have parity (`.cursor/rules/threading.mdc`).
- Think-set membership is the rows that can think this step. It does not
  scan the indexed population to drop the ones that are not due. The index
  still covers every AI row (`.cursor/rules/engine-design.mdc` § Cost model).
- Needs from 64G: whole-world chunked nav. 75 needs nothing from 73.
  73's per-agent think interval later takes 75's distance bands as one
  input (55's idle coasting is another).
- Provides: the far-from-observer signal 62's ambient recycling uses; the
  lowest band 74 applies to worlds the observer is not in.
- Persistent scope state is the hashed movement-row fields and the
  stagger-arrival history in the checklist. This item adds no column, no
  hasher, and no tag. 49 writes the lists, 64B walks the hashed fields, and
  46's v1 saves them. `was_far` stays with 62.

### Checklist

- [x] Fidelity bands from the observer, including a lowest band for 74; the
      § Scope and tiers rule in `.cursor/rules/simulation.mdc` updated in the
      same change. Landed: `cognition` / `locomotion` / `kinematic` / `lowest`
      at 16 / 32 / 48 chunks and beyond, think cadences 4 / 16 / 32 / 64.
      A null region assigns `lowest`.
- [x] Every agent thinks at its band's cadence; no agent is excluded from
      cognition by distance. The think set is the due groups of the whole
      AI population.
- [x] The spatial index covers the whole population in every band.
- [x] Movement and terrain gating near full rate in every band; collision
      fidelity per band set by the design pass. Movement stays on `advancing`.
      Cognition and locomotion collide every step. Kinematic and `lowest`
      stay past `dynamic_ids[0..colliding)`.
- [x] `dormant` reserved for inert rows, which still advance (57 schedules
      item decay); agents are never dormant. Distance does not write
      `dormant`.
- [x] Rows at rest cost no per-step movement or tier-scan work
      (`movement.zig:219`, `systems/simulation_scope.zig:1819`). Failure scenario: items
      and resource nodes at rest raise every step's cost (measured above).
      Pass: `production-step` flat in inert rows. Collision's share is
      the item below; render collect's is [87](slice-87.md).
      Landed: an at-rest row is the suffix past `advancing`. Movement, tier
      policy, chunk derive, the world gate, and plane entry dispatch that
      prefix. Measured (Debug, `x86_64_v2`, tuned, `settled=no`, so the step
      times are not the verdict): inert 0, 1, and 4 at spread P 4,096 keep
      movement, tier policy, chunk derive, world gate, and plane entry at
      4097 `items/call` while rows go 4101, 8197, 20485.
      `scope_movement_stage_entities=4097`.
- [x] Collision's share of rows at rest (moved from 86). Failure: an inert
      row in a collision tier is gathered, sorted, and swept every step.
      Measured (`production-step` tuned, Debug, `5d5a089`, spread P 4,096):
      0, 1, 4 inert rows per agent give collision main 0.63 / 1.37 / 3.76 ms
      and collision bodies 1,541 / 3,077 / 7,685. Pass: `production-step`
      collision cost flat in inert rows. It runs in the inert-row step after
      slice 88. Landed: an at-rest bounds row leaves `dynamic_ids`. On the
      same three items, collision fill stays at 1537 `items/call`. The tuned
      cases printed `settled=no`, so collision main is not the verdict.
- [x] Bench-only (`--details`) timers for the untimed stages, so the
      `production-step` census attributes the 2–20% `untimed` share before
      this slice's policy change (`.cursor/rules/threading.mdc`). Landed
      (`f59cf3b`) for scope gather, cognition order, collision scope, plane
      traversal, tier policy, and action react (`BenchTiming`,
      `src/app/runtime_perf_log.zig:331-338`; census
      `benchmarks/production_step.zig:668-689`). Landed:
      `pipeline_dig_world_edit` on `stageDigWorldEdit`, census via the
      `BenchTiming` tags, not in `Timing`.
- [x] A deterministic far-from-observer signal for 62's ambient
      recycling. `farFromObserver(tier, was_far)` follows the stored tier;
      `kinematic` holds the caller's bit; nothing is stored.
- [x] Far path requests over the whole-world nav within the fixed request
      budget. Every band, including `lowest`, already emits one request.
      A zero admission budget leaves them `.pending`. The solve ceiling
      stays `default_max_solves_per_frame` (512).
- [x] New persistent scope state classified for 49/64B; included in 46's
      v1. No column, hasher, or tag added. 49 writes the lists, 64B walks
      the hashed fields, and 46's v1 saves them. Those slices are not done
      here. There is no live checksum tag to bump.
      Hashed, on the movement row: `tier`, `level`, `stagger_phase`,
      `stagger_settled`, `always_active`. Hashed with them: the
      stagger-arrival history (`arrivals.next`, `level_origins`,
      `arrivals.live`, `arrival_holds`, `arrival_holder_rows`). World 0
      uses the store fields; any other id uses the same fields on
      `other_worlds`. Map entries are hashed and saved in ascending key
      order. `arrival_holder_rows` stays list order.
      `arrival_holds.holder_slot` stays the index into that list.
      Excluded, rebuilt: `chunk_x` and `chunk_y`; `cell_size`, `cells_x`,
      and `cells_y` (and the same three on `OtherStaggerWorld`); the
      `AiAgentRow` copies of `level`, `chunk_x`, `chunk_y`, `tier`,
      `stagger_phase`, and `always_active`; `CollisionBoundsRow.tier`;
      `DataSystem.tier_counts`. `was_far` is not a column. 62's caller
      keeps that bit.
- [x] The whole of `systems/simulation_scope.zig` and `simulation_scope.zig`
      checked against the cost model and the rules (owner 2026-10-16), not only
      the items above. Each finding is an item below. `simulation_scope.zig`
      had none.
- [x] Think order is a B+ tree per think group. `orderThinkPhases` does not
      column-write a key that did not change. The due-span pack stays the
      think-work copy. The motion record is an `EntityId` resolved at the next order.
- [x] `deriveChunkJob` is one lane kernel, including a short tail, and stores
      `chunk_x` and `chunk_y` from lanes. The visual change list stays a
      scalar compact. `chunkCoordFor` stays the scalar for the pending drain.
      Serial and threaded chunk columns match, including a short tail.
- [x] `scanTierDistance` keeps distance and tier class in one lane kernel,
      including a short tail. The command compact stays scalar. Serial and
      threaded tier commands match, including a short tail.
- [x] Chunk derive grows a destination run inside the change loop.
      Failure: `reserveDrawableDestination` called `ensureTotalCapacity`
      once per visual chunk change, and `drainPendingChunks` did the same
      per pending row (`memory-performance.md` § Hot paths). Pass: one
      geometric reserve per destination run on the main thread before any
      per-row link. After that reserve, a `FailingAllocator` proves the
      link allocates nothing. OOM still rolls the new reserves and the
      chunk columns back. Growth is counted. Drawable runs stay off
      workers. Landed (`ac3c40f`, `2e04541`): `deriveChunks` and
      `drainPendingChunks` count visual dest runs, one
      `reserveDrawableSlots` per touched run
      (`systems/simulation_scope.zig:593`, `:2052`), then
      `relinkReservedDrawable`. `drawable_run_grows` and
      `dest_scratch_grows` count growth. The dest-reserve proofs include
      `"deriveChunks link allocates nothing after dest reserve"` and the
      drain and OOM restores.
- [x] Think-pack tuners record the cognition span for work that is not that
      span. Failure: `think_pack_tuner` samples included optional-column
      rounds, and the hole and retie tuners were begun and finished at the
      span while they walked a shorter list or another store
      (`threading.md` § Building a stage). Pass: `think_pack_tuner` records
      one sample whose rounds are only that span's AI image, scatter, and
      apply. Perception, memory, and affect each use their own tuner at
      `listed`. Hole classify and optional retie begin, run, and finish at
      the index count that round walks. Landed (`d57f0bb`, `f2bc357`):
      `think_pack_tuner` begins and finishes at `n`
      (`systems/simulation_scope.zig:745`, `:1412`). Perception, memory, and
      affect pack at `listed` (`:1417-1419`, `:1632`). Hole classify begins
      at `moves` (`:1481`). Optional retie begins at `indices.len`
      (`:1572`). `"packed think span tuners walk the span and each listed
      column"` (`systems/simulation_scope.zig:5851`) holds those walked
      counts. `"threaded deriveChunks walks its own tuner at the item
      count"` (`:3977`) holds the derive tuner's walked count.
- [x] Think pack writes `pack_stamp` outside the range window. Failure:
      `thinkPackJob` and `optionalPackJob` stored a moved source's stamp in
      a scattered `u32` column, so neighboring ranges shared cache lines
      (`threading.md` § Writes, capacity, and determinism). Pass: each
      range's stamp stores land in a contiguous window that range owns,
      bucketed by destination in range order before the write. The threaded
      pack parity test stays clean under ThreadSanitizer at its small
      fixture. Landed (`fefa60e`): pack jobs collect in-prefix moved
      sources into range-owned `stamp_src` windows
      (`systems/simulation_scope.zig:2788`, `:2920`). After compact,
      `writePackedStamps` band-sorts those sources and `stampWriteJob`
      writes `pack_stamp[source]` from stamp-slot ranges (`:2328-2332`).
      `"threaded think pack stamp writes match serial"` passed
      ThreadSanitizer at its 65-row fixture (3/3).
- [x] `thinkPlaceJob`'s per-batch column slice is gone with that loop, and the
      place job does not call `.items` inside a batch loop.
- [x] Tests: an agent in every band advances (thinks, moves, paths) at its
      cadence; the far signal is deterministic; results are identical across
      render cadence and worker count; serial equals threaded. Landed
      (`a3bd2ba`): `"an agent in every band thinks moves and paths at its
      cadence"` (`simulation_pipeline.zig:3521`) covers `cognition`,
      `locomotion`, `kinematic`, and `lowest` over 64 steps.
      `"every band results ignore the render visibility window and match
      worker count"` (`:3586`) matches serial, a rewritten render window,
      and two workers. `"farFromObserver follows tierForChunkDistance and
      holds the kinematic band"` (`simulation_scope.zig:318`) is the far
      signal.
- [x] Bench `far-sim`: per-step cost at three or more populations and world
      sizes with most agents far from the observer. Debug, `x86_64_v2`.
      Think-set sums over 64 steps equal the agent count at 1024, 4096, and
      10000 (steps 16, 64, and 156–157). Extent items at population 4096
      keep that 4096 sum and the index count. Collision items stay 1.
      Several runs printed `settled=no`; the counters are the proof.
- [x] Docs: `docs/architecture.md` tier model; `docs/simulation-tiers-and-pipeline.md`
      scope, bands, and cadences. The tier sections cite the scope rule.
      Think work follows the due rows. The index and movement follow the agents.

### Acceptance checks

- [x] No entity stops advancing because of distance from the observer
      (tests over every band). The every-band tests above keep each agent
      on the advancing prefix, thinking and pathing on its cadence, and
      never `dormant`.
- [x] `far-sim` matches the cost model: think rows follow population divided
      by cadence, the index and movement follow the agent count, and neither
      grows with world extent. `production-step`, `ai`, and `steering` show
      no near-observer regression beyond run-to-run spread. Wrap counters
      match the `far-sim` shape (above). `ai` 4096 and `steering` 1024
      tuned A/B against `3d829a4` are within noise. Crowd
      `production-step` `101024008004096` 4.88 vs 4.87 ms is within noise;
      both sides printed `settled=no`, so those times are not judged.
      Spread `production-step` `1024008004096` 1.77 vs 2.42 ms, both
      `settled=no`, not judged. Tree tiers `343/1198/512/0/2048`
      thinking=175 keep the 2048 far rows advancing on `lowest`.
- [x] `production-step` meets its pass shape on the level-count and
      level-side axes with every row advancing at its tier. Wrap counters
      at population 4096 keep movement 4097, index 3584, dormant 0, and
      five tier counts summing to 4101. L1 settled at 3.86 ms, tiers
      `1373/2728/0/0/0`. L8 tiers `343/1198/512/0/2048`. L32 tiers
      `100/289/128/0/3584`. Side 512 tiers `1029/512/512/0/2048`. Side
      2048 tiers `103/409/858/0/2731`. L8/L32 and sides 512/2048 stayed
      `settled=no` at `--warmup 116`; those times are not judged.
- [x] Manual (display, Debug): NPCs revisited after travelling far away have
      moved and acted. The owner ran it.
- [x] `zig build verify` passes. Wrap run at `70bc1ae`: `zig build verify
      --summary all` passed (32/32) with Python 3.12 and Pillow. Default
      `/usr/bin/python3` is 3.9.6 and fails `zip(..., strict=True)` in
      `tools/pack_atlas.py`. Branch-end at `c10419e`: ReleaseFast
      2165/2165, full ThreadSanitizer 2165/2165, Metal `gpu-smoke` passed.
