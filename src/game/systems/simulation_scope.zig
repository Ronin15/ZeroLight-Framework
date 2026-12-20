// Copyright (c) 2026 Hammer Forged Games
// All rights reserved.
// Licensed under the MIT License - see LICENSE file for details

//! Decides which entities enter each fixed-step stage:
//!   movement: `tier.allowsMovement()`, no chunk filter.
//!   collision: the colliding prefix (`tier.allowsCollision()`), no chunk filter.
//!   spatial index: every AI row.
//!   AI, perception observers, memory, affect, decide: the think set, the due
//!     bands by cadence, in cell order (`mergeThinkSet`). `always_active` rows
//!     think every step. `dormant` is inert and is not a band.
//!
//! The gathers run early and read the chunk columns the prior step's `deriveChunks` wrote;
//! `deriveChunks` runs after every position writer, so the same step's tier policy sees
//! settled positions.
//!
//! Each pass threads: a range writes its window of one item-sized buffer and its padded
//! tally, and the main thread compacts or streams the windows in range order.

const std = @import("std");
const runtime_perf_log = @import("../../app/runtime_perf_log.zig");
const simd = @import("../../core/simd.zig");
const math = @import("../../core/math.zig");
const pdqSort = @import("../../core/sort.zig").pdq;
const logging = @import("../../core/logging.zig");
const banded_sort = @import("banded_sort.zig");
const think_tree = @import("think_tree.zig");
const ThinkGroup = think_tree.ThinkGroup;
const no_component_row = @import("../data_system/types.zig").no_component_row;
const AdaptiveWorkTuner = @import("../../app/thread_system.zig").AdaptiveWorkTuner;
const BatchStats = @import("../../app/thread_system.zig").BatchStats;
const Dispatch = @import("../../app/thread_system.zig").Dispatch;
const JobFn = @import("../../app/thread_system.zig").JobFn;
const RoundDispatch = @import("../../app/thread_system.zig").RoundDispatch;
const ParallelRange = @import("../../app/thread_system.zig").ParallelRange;
const ThreadSystem = @import("../../app/thread_system.zig").ThreadSystem;
const WorkerId = @import("../../app/thread_system.zig").WorkerId;
const maxRangeCount = @import("../../app/thread_system.zig").maxRangeCount;
const rangeCount = @import("../../app/thread_system.zig").rangeCount;
const PaddedSlot = @import("../../app/thread_system.zig").PaddedSlot;
const SlotList = @import("../../app/thread_system.zig").SlotList;
const setSlotCount = @import("../../app/thread_system.zig").setSlotCount;

const thread_shared_record_alignment = @import("../../app/thread_system.zig").thread_shared_record_alignment;
const DataSystem = @import("../data_system.zig").DataSystem;
const ThinkKeyPos = @import("../data_system/system.zig").ThinkKeyPos;
const PrimitiveVisual = @import("../data_system.zig").PrimitiveVisual;
const EntityId = @import("../data_system.zig").EntityId;
const ConstAiAgentSlice = @import("../data_system.zig").ConstAiAgentSlice;
const ConstMovementBodySlice = @import("../data_system.zig").ConstMovementBodySlice;
const ConstScopeColumnsSlice = @import("../data_system.zig").ConstScopeColumnsSlice;
const ScopeColumnsSlice = @import("../data_system.zig").ScopeColumnsSlice;
const MovementBodyStore = @import("../data_system/movement.zig").MovementBodyStore;
const drawableKey = @import("../data_system/movement.zig").drawableKey;
const HotI32Slice = @import("../data_system.zig").HotI32Slice;
const movement_range_alignment_items = @import("../data_system.zig").movement_range_alignment_items;
const SimulationTier = @import("../simulation_scope.zig").SimulationTier;
const ActiveRegion = @import("../simulation_scope.zig").ActiveRegion;
const cognition_stagger_n = @import("../simulation_scope.zig").cognition_stagger_n;
const band_residue_n = @import("../simulation_scope.zig").band_residue_n;
const think_group_count = @import("../simulation_scope.zig").think_group_count;
const thinksThisStep = @import("../simulation_scope.zig").thinksThisStep;

const cognition_halo_chunks = @import("../simulation_scope.zig").cognition_halo_chunks;
const locomotion_halo_chunks = @import("../simulation_scope.zig").locomotion_halo_chunks;
const kinematic_halo_chunks = @import("../simulation_scope.zig").kinematic_halo_chunks;
const level_distance_chunks = @import("../simulation_scope.zig").level_distance_chunks;
const tierForChunkDistance = @import("../simulation_scope.zig").tierForChunkDistance;
const StructuralCommand = @import("../data_system.zig").StructuralCommand;
const RangeOutputStream = @import("../simulation.zig").RangeOutputStream;
const SpatialIndexView = @import("spatial_index.zig").SpatialIndexView;

/// Cache-line range alignment for the scope passes, matching the other hot stages
/// so worker ranges land on aligned SoA boundaries.
pub const scope_range_alignment_items: usize = movement_range_alignment_items;

/// Think place, sort, and pack write 1-byte columns. A range of this many items
/// spans one cache line of those columns. Other scope stages stay on
/// `scope_range_alignment_items`.
const think_column_alignment: usize = 64;

const ThinkEditKind = enum(u8) { delete, insert };

const ThinkEdit = struct {
    key: u128,
    entity: u32,
    group: u16,
    kind: ThinkEditKind,
    publish: bool = false,
    leaf: u32 = think_tree.node_absent,
    slot: u32 = 0,
};

const PlaceNote = struct {
    entity: u32,
    old_key: u128 = 0,
    new_key: u128 = 0,
    has_old: bool = false,
    has_new: bool = false,
};

const PlaceItem = struct {
    entity: EntityId,
    ai_row: u32,
};

const PlaceCount = struct { n: u32 = 0 };

/// One tree range's private node cursors. The record is one cache line.
const RangeNodes = struct {
    leaf_cursor: u32 align(64) = 0,
    branch_cursor: u32 = 0,
    freed_leaves: u32 = 0,
    freed_branches: u32 = 0,
    touched: u32 = 0,
    leaf_begin: u32 = 0,
    leaf_span: u32 = 0,
    branch_begin: u32 = 0,
    branch_span: u32 = 0,
    touched_begin: u32 = 0,
    touched_span: u32 = 0,
    freed_leaf_begin: u32 = 0,
    freed_branch_begin: u32 = 0,
    record_begin: u32 = 0,
    record_span: u32 = 0,
    record_cursor: u32 = 0,
};

const key_pos_line: usize = 64 / @sizeOf(struct { leaf: u32 = 0, slot: u32 = 0 });
// One edit can touch two leaves, and a publish delete is its own record.
const key_pos_records_per_edit: usize = 2 * @as(usize, think_tree.leaf_width) + 1;

const KeyPosSpan = struct {
    src: u32 = 0,
    len: u32 = 0,
    window: u32 = 0,
    entity_lo: u32 = 0,
    entity_hi: u32 = 0,
};

/// Per-step threading knobs for the scope passes. Mirrors the other systems:
/// null `items_per_range` + `adaptive` lets each pass train its own tuner; an
/// explicit `items_per_range` pins the range size and opts out of the tuner.
pub const ScopeConfig = struct {
    items_per_range: ?usize = null,
    batches_per_participant: ?f64 = null,
    max_worker_threads: ?usize = null,
    adaptive: bool = true,
};

/// The batch of a scope gather or compaction, kept only with `runtime_perf_log.enabled`
/// (bench output).
const ScopeBatchPerf = if (runtime_perf_log.enabled) struct { batch: BatchStats = .{} } else struct {};

fn scopeBatchPerf(batch: BatchStats) ScopeBatchPerf {
    return if (comptime runtime_perf_log.enabled) .{ .batch = batch } else .{};
}

/// Threaded gather result for the movement/collision passes: `indices` is null on
/// the full-active fast path (downstream uses the full SoA range), otherwise the
/// merged dense-index list.
pub const ScopeGatherResult = struct {
    indices: ?[]const u32,
    perf: ScopeBatchPerf = .{},
};

/// The AI population list. The spatial index consumes it. The think set is the
/// due groups, not this list. A null region assigns `lowest`; cadence still applies.
pub const AiPopulationGatherResult = struct {
    population: []const u32,
    perf: ScopeBatchPerf = .{},
};

pub const SimulationScopeSystem = struct {
    allocator: std.mem.Allocator,
    /// Step counter incremented at the top of each fixed step. Drives stagger.
    step_count: u32,
    /// Warmed collision dense-index list. The colliding prefix replaced the gather.
    collision_indices: IndexList = .empty,
    /// Warmed AI agent dense-index list: every AI row. The spatial index consumes this.
    /// The threaded gather writes per-range windows into it, then compacts them in place.
    ai_population_indices: IndexList = .empty,
    /// Warmed think set: the due groups this step (always-active, plus each due
    /// residue), in cell-major order. Perception observers, memory,
    /// affect, and AI decide consume this. Steering scopes transitively off the navigation
    /// intents AI emits for these agents, so there is no separate steering gather.
    /// `mergeThinkSet` writes it. `reserveAiRows` holds its capacity.
    ai_cognition_indices: IndexList = .empty,
    /// Warmed scratch for the per-step auto wake/sleep tier commands this system
    /// produces (per-range windows on the threaded path). Owned here beside the other
    /// scratch, streamed into the frame's structural-command stream.
    scope_tier_commands: CommandList = .empty,
    /// Per-range windows of drawable rows whose chunk changed in `deriveChunks`.
    chunk_changes: ChunkChangeList = .empty,
    /// Per-run visual-change counts for the dest-reserve pass. Length is the reserved slot count.
    dest_run_counts: std.ArrayList(u32) = .empty,
    /// First-touch dest run indices for the dest-reserve pass.
    dest_touched: std.ArrayList(u32) = .empty,
    dest_scratch_grows: u64 = 0,
    dest_scratch_grow_logged: bool = false,
    /// Per-range tallies (count + diagnostics) for the threaded passes, one padded
    /// record per range. Each worker writes only its own record; the main thread reads
    /// them after the batch. The three passes run sequentially, so they share it.
    range_tallies: SlotList(GatherTally) = .empty,
    /// One adaptive tuner per independently-timed threaded pass.
    chunk_derive_tuner: AdaptiveWorkTuner = AdaptiveWorkTuner.init(.{}),
    collision_gather_tuner: AdaptiveWorkTuner = AdaptiveWorkTuner.init(.{}),
    ai_gather_tuner: AdaptiveWorkTuner = AdaptiveWorkTuner.init(.{}),
    tier_policy_tuner: AdaptiveWorkTuner = AdaptiveWorkTuner.init(.{}),
    // Place, the tree splice, and the dense key_pos stream are different jobs.
    think_order_place_tuner: AdaptiveWorkTuner = AdaptiveWorkTuner.init(.{}),
    think_order_tuner: AdaptiveWorkTuner = AdaptiveWorkTuner.init(.{}),
    think_key_pos_tuner: AdaptiveWorkTuner = AdaptiveWorkTuner.init(.{}),
    think_pack_tuner: AdaptiveWorkTuner = AdaptiveWorkTuner.init(.{}),
    // Each optional pack is its own pass at `listed`.
    perception_pack_tuner: AdaptiveWorkTuner = AdaptiveWorkTuner.init(.{}),
    memory_pack_tuner: AdaptiveWorkTuner = AdaptiveWorkTuner.init(.{}),
    affect_pack_tuner: AdaptiveWorkTuner = AdaptiveWorkTuner.init(.{}),
    // Hole classify and optional retie each record one sample per walked list.
    think_pack_retie_tuner: AdaptiveWorkTuner = AdaptiveWorkTuner.init(.{}),
    think_pack_hole_tuner: AdaptiveWorkTuner = AdaptiveWorkTuner.init(.{}),
    optional_retie_tuner: AdaptiveWorkTuner = AdaptiveWorkTuner.init(.{}),
    // Stamp place, stamp sort, and the stamp-column write are different jobs.
    stamp_src_place_tuner: AdaptiveWorkTuner = AdaptiveWorkTuner.init(.{}),
    stamp_src_sort_tuner: AdaptiveWorkTuner = AdaptiveWorkTuner.init(.{}),
    think_pack_stamp_tuner: AdaptiveWorkTuner = AdaptiveWorkTuner.init(.{}),
    /// Edit scratch. Length is the edits of one order, not the AI row count.
    think_keys: std.ArrayList(ThinkEdit) = .empty,
    think_notes: std.ArrayList(PlaceNote) = .empty,
    think_place: std.ArrayList(PlaceItem) = .empty,
    place_counts: SlotList(PlaceCount) = .empty,
    groups: [think_group_count]ThinkGroup = @splat(.{}),
    leaves: std.ArrayList(think_tree.ThinkLeaf) = .empty,
    branches: std.ArrayList(think_tree.ThinkBranch) = .empty,
    leaf_free: std.ArrayList(u32) = .empty,
    branch_free: std.ArrayList(u32) = .empty,
    leaf_assign: std.ArrayList(u32) = .empty,
    branch_assign: std.ArrayList(u32) = .empty,
    touched_leaves: std.ArrayList(u32) = .empty,
    freed_leaves: std.ArrayList(u32) = .empty,
    freed_branches: std.ArrayList(u32) = .empty,
    range_nodes: std.ArrayList(RangeNodes) = .empty,
    key_pos_order: std.ArrayList(u32) = .empty,
    key_pos_windows: std.ArrayList(u32) = .empty,
    key_pos_spans: std.ArrayList(KeyPosSpan) = .empty,
    key_pos_records: std.ArrayList(ThinkEdit) = .empty,
    line_stamp: std.ArrayList(u32) = .empty,
    line_count: std.ArrayList(u32) = .empty,
    line_owner: std.ArrayList(u32) = .empty,
    line_ids: std.ArrayList(u32) = .empty,
    line_epoch: u32 = 1,
    seen_stamp: std.ArrayList(u32) = .empty,
    seen_epoch: u32 = 1,
    edit_scratch: std.ArrayList(ThinkEdit) = .empty,
    /// `DataSystem.clear_epoch` last applied to the trees.
    synced_clear: u32 = 0,
    touch_epoch: u32 = 1,
    pack_stamp: std.ArrayList(u32) = .empty,
    pack_stamp_id: u32 = 1,
    pack_holes: IndexList = .empty,
    pack_outside: IndexList = .empty,
    /// Moved dense indexes. Order regions are aligned per band; the pack retie list
    /// appends outside indexes after the moved destinations.
    move_dest: IndexList = .empty,
    move_source: IndexList = .empty,
    /// In-prefix moved sources collected in pack-range windows, then compacted and
    /// band-sorted so each stamp range writes only its `pack_stamp` slots.
    stamp_src: IndexList = .empty,
    stamp_src_staging: std.ArrayList(u32) = .empty,
    stamp_src_offsets: SlotList(banded_sort.BandOffsets) = .empty,
    perception_pack: IndexList = .empty,
    memory_pack: IndexList = .empty,
    affect_pack: IndexList = .empty,
    band_moves: SlotList(BandMoveSlot) = .empty,
    pack_range_counts: SlotList(PackWindowCounts) = .empty,
    // Exclusive end of each think-key group from the last `orderThinkPhases`. Group 0 starts at 0.
    group_end: [think_group_count]u32 = @splat(0),
    think_scratch_grow_logged: bool = false,
    /// Think-set scratch grows. Not on `perf`: `advanceStep` and `gatherAiPopulations`
    /// replace that value with `.{}` every step.
    think_scratch_grows: u64 = 0,
    /// AI rows the last `reserveAiRows` covered. Assigned only after every ensure succeeds.
    ai_rows_reserved: usize = 0,
    /// Rows the last `reservePackRows` covered. Assigned only after its ensure succeeds.
    pack_rows_reserved: usize = 0,
    perf: Perf = .{},

    /// Kept only with `runtime_perf_log.enabled`. `stagger_skips` is the not-due run
    /// length this step (a bodiless row counts). `chunk_filtered_entities` stays 0:
    /// the index is the whole AI population.
    pub const Perf = if (runtime_perf_log.enabled) struct {
        stagger_skips: usize = 0,
        chunk_filtered_entities: usize = 0,
    } else struct {};

    pub fn init(allocator: std.mem.Allocator) SimulationScopeSystem {
        return .{
            .allocator = allocator,
            .step_count = 0,
            .chunk_derive_tuner = AdaptiveWorkTuner.init(.{}),
            .collision_gather_tuner = AdaptiveWorkTuner.init(.{}),
            .ai_gather_tuner = AdaptiveWorkTuner.init(.{}),
            .tier_policy_tuner = AdaptiveWorkTuner.init(.{}),
            .think_order_place_tuner = AdaptiveWorkTuner.init(.{}),
            .think_order_tuner = AdaptiveWorkTuner.init(.{}),
            .think_key_pos_tuner = AdaptiveWorkTuner.init(.{}),
            .think_pack_tuner = AdaptiveWorkTuner.init(.{}),
            .perception_pack_tuner = AdaptiveWorkTuner.init(.{}),
            .memory_pack_tuner = AdaptiveWorkTuner.init(.{}),
            .affect_pack_tuner = AdaptiveWorkTuner.init(.{}),
            .think_pack_retie_tuner = AdaptiveWorkTuner.init(.{}),
            .think_pack_hole_tuner = AdaptiveWorkTuner.init(.{}),
            .optional_retie_tuner = AdaptiveWorkTuner.init(.{}),
            .stamp_src_place_tuner = AdaptiveWorkTuner.init(.{}),
            .stamp_src_sort_tuner = AdaptiveWorkTuner.init(.{}),
            .think_pack_stamp_tuner = AdaptiveWorkTuner.init(.{}),
        };
    }

    pub fn deinit(self: *SimulationScopeSystem) void {
        self.pack_range_counts.deinit(self.allocator);
        self.band_moves.deinit(self.allocator);
        self.affect_pack.deinit(self.allocator);
        self.memory_pack.deinit(self.allocator);
        self.perception_pack.deinit(self.allocator);
        self.stamp_src_offsets.deinit(self.allocator);
        self.stamp_src_staging.deinit(self.allocator);
        self.stamp_src.deinit(self.allocator);
        self.move_source.deinit(self.allocator);
        self.move_dest.deinit(self.allocator);
        self.pack_outside.deinit(self.allocator);
        self.pack_holes.deinit(self.allocator);
        self.pack_stamp.deinit(self.allocator);
        self.edit_scratch.deinit(self.allocator);
        self.seen_stamp.deinit(self.allocator);
        self.line_ids.deinit(self.allocator);
        self.line_owner.deinit(self.allocator);
        self.line_count.deinit(self.allocator);
        self.line_stamp.deinit(self.allocator);
        self.key_pos_records.deinit(self.allocator);
        self.key_pos_spans.deinit(self.allocator);
        self.key_pos_windows.deinit(self.allocator);
        self.key_pos_order.deinit(self.allocator);
        self.range_nodes.deinit(self.allocator);
        self.freed_branches.deinit(self.allocator);
        self.freed_leaves.deinit(self.allocator);
        self.touched_leaves.deinit(self.allocator);
        self.branch_assign.deinit(self.allocator);
        self.leaf_assign.deinit(self.allocator);
        self.branch_free.deinit(self.allocator);
        self.leaf_free.deinit(self.allocator);
        self.branches.deinit(self.allocator);
        self.leaves.deinit(self.allocator);
        self.place_counts.deinit(self.allocator);
        self.think_place.deinit(self.allocator);
        self.think_notes.deinit(self.allocator);
        self.think_keys.deinit(self.allocator);
        self.range_tallies.deinit(self.allocator);
        self.scope_tier_commands.deinit(self.allocator);
        self.chunk_changes.deinit(self.allocator);
        self.dest_run_counts.deinit(self.allocator);
        self.dest_touched.deinit(self.allocator);
        self.ai_cognition_indices.deinit(self.allocator);
        self.ai_population_indices.deinit(self.allocator);
        self.collision_indices.deinit(self.allocator);
    }

    /// Movement-row scratch only: collision indices, tier commands, chunk-change
    /// windows, and the shared range tallies, for `capacity` movement bodies.
    /// Grow-only; the pipeline's population seam re-runs it.
    pub fn reserve(self: *SimulationScopeSystem, capacity: usize) !void {
        try self.collision_indices.ensureTotalCapacity(self.allocator, capacity);
        try self.scope_tier_commands.ensureTotalCapacity(self.allocator, capacity);
        try self.chunk_changes.ensureTotalCapacity(self.allocator, capacity);
        try self.range_tallies.ensureTotalCapacityPrecise(self.allocator, maxRangeCount(capacity, scope_range_alignment_items));
    }

    /// AI-row count: the scope AI lists, pack buffers, and think-order splice scratch
    /// at that same count. `think_keys` covers the collect bound: two edits per AI row
    /// plus tree occupancy, and occupancy stays at or under this AI high-water
    /// (`count * 3`). Optional stores longer than AI rows are `reservePackRows`.
    /// Grow-only. A count at or under `ai_rows_reserved` returns before ensuring.
    /// `ai_rows_reserved` is assigned only after every ensure succeeds.
    pub fn reserveAiRows(self: *SimulationScopeSystem, count: usize) !void {
        if (count <= self.ai_rows_reserved) return;
        try self.ai_population_indices.ensureTotalCapacity(self.allocator, count);
        try self.ai_cognition_indices.ensureTotalCapacity(self.allocator, count);
        try self.think_keys.ensureTotalCapacity(self.allocator, thinkKeysCollectBound(count));
        try self.think_notes.ensureTotalCapacity(self.allocator, count);
        try self.think_place.ensureTotalCapacity(self.allocator, count);
        try self.leaves.ensureTotalCapacity(self.allocator, count);
        try self.branches.ensureTotalCapacity(self.allocator, count);
        try self.ensurePackBuffers(count);
        try self.reserveThinkSplice(count);
        self.ai_rows_reserved = count;
        std.debug.assert(self.think_keys.capacity >= thinkKeysCollectBound(self.ai_rows_reserved));
        std.debug.assert(self.leaves.capacity >= self.ai_rows_reserved);
        std.debug.assert(self.branches.capacity >= self.ai_rows_reserved);
        std.debug.assert(self.ai_population_indices.capacity >= self.ai_rows_reserved);
        std.debug.assert(self.ai_cognition_indices.capacity >= self.ai_rows_reserved);
        std.debug.assert(self.pack_stamp.capacity >= self.ai_rows_reserved);
        std.debug.assert(self.move_dest.capacity >= moveIndexSlots(self.ai_rows_reserved));
        std.debug.assert(self.stamp_src.capacity >= self.ai_rows_reserved);
        std.debug.assert(self.stamp_src_staging.capacity >= self.ai_rows_reserved);
        std.debug.assert(self.stamp_src_offsets.capacity >= maxRangeCount(self.ai_rows_reserved, think_column_alignment));
    }

    /// Slot- and body-indexed think-order scratch: seen stamps and line tables.
    /// `think_place` is reserved to `bodies + slots` as a ceiling only; `collectThinkIds`
    /// sizes the place list from AI rows. Grow-only. The pipeline's population seam
    /// re-runs it when slots or bodies grow.
    pub fn reserveThinkOrder(self: *SimulationScopeSystem, slots: usize, bodies: usize) !void {
        try self.seen_stamp.ensureTotalCapacity(self.allocator, slots);
        if (self.seen_stamp.items.len < slots) {
            const old = self.seen_stamp.items.len;
            self.seen_stamp.items.len = slots;
            @memset(self.seen_stamp.items[old..], 0);
        }
        const lines = (slots + key_pos_line - 1) / key_pos_line;
        try self.line_stamp.ensureTotalCapacity(self.allocator, lines);
        try self.line_count.ensureTotalCapacity(self.allocator, lines);
        try self.line_owner.ensureTotalCapacity(self.allocator, lines);
        if (self.line_stamp.items.len < lines) {
            const old = self.line_stamp.items.len;
            self.line_stamp.items.len = lines;
            self.line_count.items.len = lines;
            self.line_owner.items.len = lines;
            @memset(self.line_stamp.items[old..], 0);
        }
        const place_bound = bodies + slots;
        try self.think_place.ensureTotalCapacity(self.allocator, place_bound);
        std.debug.assert(self.seen_stamp.capacity >= slots);
        std.debug.assert(self.think_place.capacity >= place_bound);
    }

    /// Drawable dest-count scratch for `run_slots` live runs and `bodies` movers.
    /// A step can open one new run per mover, so the bound is `run_slots + 2 * bodies`.
    pub fn reserveDestRuns(self: *SimulationScopeSystem, run_slots: usize, bodies: usize) !void {
        try self.reserveDestScratch(run_slots + bodies, bodies);
    }

    // Splice grants, place-range counts, and dense key-pos records for `ai_rows`.
    fn reserveThinkSplice(self: *SimulationScopeSystem, ai_rows: usize) !void {
        const edits = ai_rows * 2;
        const spine = minFanoutSpine(ai_rows + edits);
        if (edits > 0 and spine > std.math.maxInt(usize) / edits) return error.OutOfMemory;
        const branches_needed = edits * spine;
        try self.place_counts.ensureTotalCapacityPrecise(self.allocator, maxRangeCount(@max(ai_rows, 1), think_column_alignment));
        try self.think_notes.ensureTotalCapacity(self.allocator, ai_rows);
        try self.edit_scratch.ensureTotalCapacity(self.allocator, edits);
        try self.leaf_free.ensureTotalCapacity(self.allocator, edits * 2);
        try self.branch_free.ensureTotalCapacity(self.allocator, branches_needed * 2);
        try self.leaf_assign.ensureTotalCapacity(self.allocator, edits);
        try self.branch_assign.ensureTotalCapacity(self.allocator, branches_needed);
        try self.touched_leaves.ensureTotalCapacity(self.allocator, edits * 2);
        try self.freed_leaves.ensureTotalCapacity(self.allocator, edits);
        try self.freed_branches.ensureTotalCapacity(self.allocator, branches_needed);
        try self.range_nodes.ensureTotalCapacity(self.allocator, maxRangeCount(@max(edits, 1), think_column_alignment));
        try self.leaves.ensureTotalCapacity(self.allocator, ai_rows + edits);
        try self.branches.ensureTotalCapacity(self.allocator, ai_rows + branches_needed);
        const records = edits * key_pos_records_per_edit;
        try self.key_pos_records.ensureTotalCapacity(self.allocator, records);
        try self.key_pos_order.ensureTotalCapacity(self.allocator, records);
        try self.key_pos_windows.ensureTotalCapacity(self.allocator, records);
        try self.key_pos_spans.ensureTotalCapacity(self.allocator, maxRangeCount(@max(records, 1), key_pos_line));
        try self.line_ids.ensureTotalCapacity(self.allocator, records);
    }

    /// Pack buffers for `count` rows (`pack_stamp`, `pack_holes`, `pack_outside`, and the
    /// move scratch). Grow-only. A count at or under `pack_rows_reserved` returns before
    /// ensuring. `pack_rows_reserved` is assigned only after the ensure succeeds.
    pub fn reservePackRows(self: *SimulationScopeSystem, count: usize) !void {
        if (count <= self.pack_rows_reserved) return;
        try self.ensurePackBuffers(count);
        self.pack_rows_reserved = count;
        std.debug.assert(self.pack_stamp.capacity >= self.pack_rows_reserved);
        std.debug.assert(self.pack_holes.capacity >= self.pack_rows_reserved);
        std.debug.assert(self.pack_outside.capacity >= self.pack_rows_reserved);
        std.debug.assert(self.move_source.capacity >= self.pack_rows_reserved);
        std.debug.assert(self.perception_pack.capacity >= self.pack_rows_reserved);
        std.debug.assert(self.memory_pack.capacity >= self.pack_rows_reserved);
        std.debug.assert(self.affect_pack.capacity >= self.pack_rows_reserved);
        std.debug.assert(self.move_dest.capacity >= moveIndexSlots(self.pack_rows_reserved));
        std.debug.assert(self.pack_range_counts.capacity >= maxRangeCount(self.pack_rows_reserved, think_column_alignment));
        std.debug.assert(self.stamp_src.capacity >= self.pack_rows_reserved);
        std.debug.assert(self.stamp_src_staging.capacity >= self.pack_rows_reserved);
        std.debug.assert(self.stamp_src_offsets.capacity >= maxRangeCount(self.pack_rows_reserved, think_column_alignment));
    }

    // Pack buffers only. Halo, cognition, think keys, and `think_offsets` stay put. No grow note.
    fn ensurePackBuffers(self: *SimulationScopeSystem, count: usize) !void {
        try self.pack_stamp.ensureTotalCapacity(self.allocator, count);
        try self.pack_holes.ensureTotalCapacity(self.allocator, count);
        try self.pack_outside.ensureTotalCapacity(self.allocator, count);
        try self.ensureMoveScratch(count);
    }

    /// Increment the step counter. Call once at the top of each fixed step.
    pub fn advanceStep(self: *SimulationScopeSystem) void {
        self.step_count += 1;
        self.perf = .{};
    }

    /// Current stagger slot: entities whose stagger_phase matches this value run AI/steering.
    pub fn staggerStep(self: *const SimulationScopeSystem) u8 {
        return @intCast(self.step_count % cognition_stagger_n);
    }

    /// Current fixed-step counter (already advanced for this step). Feeds
    /// src/core/rng.zig calls so per-entity noise resamples every step instead
    /// of being keyed only by a static seed.
    pub fn currentStep(self: *const SimulationScopeSystem) u32 {
        return self.step_count;
    }

    // ---- Chunk derivation -----------------------------------------------------

    /// Grid scalars for mapping a world position to a chunk coordinate. Mirrors
    /// `WorldSystem.chunkCoordForWorldPos` (clamp to bounds, then cell/chunk
    /// division); scope takes the grid as plain scalars rather than importing world.
    pub const ChunkGrid = struct {
        tile_size: f32,
        chunk_size_tiles: u16,
        width: u16,
        height: u16,
    };

    /// Recomputes chunk coordinates for the advancing prefix. At-rest rows whose
    /// chunk is pending are written on this thread first, one row at a time.
    /// Worker ranges own disjoint chunk writes of the prefix. `chunk_changes` is
    /// reserved before the batch; the main thread retargets drawable runs from it
    /// after the join.
    pub fn deriveChunks(
        self: *SimulationScopeSystem,
        data: *DataSystem,
        thread_system: *ThreadSystem,
        grid: ChunkGrid,
        config: ScopeConfig,
    ) !BatchStats {
        try drainPendingChunks(self, data, grid);
        const move = data.movementBodySliceConst();
        const n = move.advancing;
        if (n == 0) return .{};
        const scope = data.scopeColumnsSlice();
        const derive = Dispatch.init(thread_system, &self.chunk_derive_tuner, .{
            .items_per_range = config.items_per_range,
            .batches_per_participant = config.batches_per_participant,
            .max_worker_threads = config.max_worker_threads,
            .adaptive = config.adaptive,
        });
        const selection = derive.select(n, scope_range_alignment_items);
        try self.prepareRangeWindows(ChunkChange, &self.chunk_changes, n, selection.range_count);
        var context = DeriveChunksContext{
            .position_x = move.position_x,
            .position_y = move.position_y,
            .has_visual = move.has_primitive_visual,
            .chunk_x = scope.chunk_x,
            .chunk_y = scope.chunk_y,
            .grid = grid,
            .changes = self.chunk_changes.items,
            .items_per_range = selection.items_per_range,
            .tallies = self.range_tallies.items,
        };
        const batch = derive.run(selection, n, scope_range_alignment_items, &context, deriveChunkJob);
        const tallies = self.range_tallies.items;
        const changes = self.chunk_changes.items;
        const items_per_range = selection.items_per_range;
        const range_count = selection.range_count;
        const bodies = &data.movement_bodies;
        // Every destination is reserved before any unlink. A failed reserve rolls back the
        // destinations this pass reserved and writes the old chunks back. Standing neighbor
        // reserves stay. The link pass then allocates nothing.
        // Each change is a hash lookup and an append, not a dense float loop.
        self.reserveDestScratch(bodies.runs.items.len, n) catch |err| {
            restoreChunkColumns(scope.chunk_x, scope.chunk_y, changes, tallies, items_per_range, range_count);
            return err;
        };
        self.dest_touched.clearRetainingCapacity();
        for (tallies[0..range_count], 0..) |*slot, range_index| {
            const src = range_index * items_per_range;
            for (changes[src..][0..slot.value.count]) |change| {
                const row: usize = change.movement_index;
                self.countDrawableDest(data, scope.level[row], scope.chunk_x[row], scope.chunk_y[row]) catch |err| {
                    self.releaseCountedDrawableRuns(bodies);
                    restoreChunkColumns(scope.chunk_x, scope.chunk_y, changes, tallies, items_per_range, range_count);
                    return err;
                };
            }
        }
        var reserved: usize = 0;
        for (self.dest_touched.items) |run_index| {
            const dest = bodies.drawableRunDest(run_index);
            _ = bodies.reserveDrawableSlots(data.allocator, dest.level, dest.chunk_x, dest.chunk_y, self.dest_run_counts.items[run_index]) catch |err| {
                rollbackDrawableDestinations(self, bodies, reserved);
                restoreChunkColumns(scope.chunk_x, scope.chunk_y, changes, tallies, items_per_range, range_count);
                return err;
            };
            reserved += 1;
        }
        self.clearDestCounts();
        for (tallies[0..range_count], 0..) |*slot, range_index| {
            const src = range_index * items_per_range;
            for (changes[src..][0..slot.value.count]) |change| {
                const row: usize = change.movement_index;
                bodies.relinkReservedDrawable(row, scope.level[row], scope.chunk_x[row], scope.chunk_y[row]);
            }
        }
        bodies.bumpPoseEpoch();
        return batch;
    }

    fn reserveDestScratch(self: *SimulationScopeSystem, run_slots: usize, change_bound: usize) !void {
        const need = run_slots + change_bound;
        const counts_before = self.dest_run_counts.capacity;
        const touched_before = self.dest_touched.capacity;
        self.dest_run_counts.ensureTotalCapacity(self.allocator, need) catch |err| {
            if (self.dest_run_counts.capacity > counts_before) self.noteDestScratchGrow(need);
            return err;
        };
        self.dest_touched.ensureTotalCapacity(self.allocator, need) catch |err| {
            if (self.dest_run_counts.capacity > counts_before or self.dest_touched.capacity > touched_before) {
                self.noteDestScratchGrow(need);
            }
            return err;
        };
        const old_len = self.dest_run_counts.items.len;
        if (need > old_len) {
            self.dest_run_counts.items.len = need;
            @memset(self.dest_run_counts.items[old_len..need], 0);
        }
        if (self.dest_run_counts.capacity > counts_before or self.dest_touched.capacity > touched_before) {
            self.noteDestScratchGrow(need);
        }
    }

    fn noteDestScratchGrow(self: *SimulationScopeSystem, count: usize) void {
        self.dest_scratch_grows += 1;
        if (self.dest_scratch_grow_logged) return;
        self.dest_scratch_grow_logged = true;
        if (comptime logging.enabled(.warn)) logging.game.warn("drawable dest scratch grew to {d} slots", .{count});
    }

    fn countDrawableDest(self: *SimulationScopeSystem, data: *DataSystem, level: u16, chunk_x: i32, chunk_y: i32) !void {
        const bodies = &data.movement_bodies;
        const run_index = try bodies.runForKey(data.allocator, drawableKey(level, chunk_x, chunk_y));
        std.debug.assert(run_index < self.dest_run_counts.items.len);
        if (self.dest_run_counts.items[run_index] == 0) self.dest_touched.appendAssumeCapacity(run_index);
        self.dest_run_counts.items[run_index] += 1;
    }

    fn clearDestCounts(self: *SimulationScopeSystem) void {
        for (self.dest_touched.items) |run_index| {
            if (run_index < self.dest_run_counts.items.len) self.dest_run_counts.items[run_index] = 0;
        }
        self.dest_touched.clearRetainingCapacity();
    }

    fn releaseCountedDrawableRuns(self: *SimulationScopeSystem, bodies: *MovementBodyStore) void {
        for (self.dest_touched.items) |run_index| bodies.releaseEmptyDrawableRun(run_index);
        self.clearDestCounts();
    }

    // ---- Collision gather (threaded compaction) ------------------------------

    /// The colliding prefix of `dynamic_ids`, or null when that prefix is the whole list.
    /// Statics are not in the list. Does not dispatch.
    pub fn gatherCollisionBoundsIndices(
        self: *SimulationScopeSystem,
        data: *const DataSystem,
        thread_system: *ThreadSystem,
        config: ScopeConfig,
    ) !ScopeGatherResult {
        _ = self;
        _ = thread_system;
        _ = config;
        const ids = data.collision_bounds.dynamic_ids.items;
        const colliding = data.collision_bounds.colliding;
        if (colliding == ids.len) return .{ .indices = null };
        return .{ .indices = ids[0..colliding] };
    }

    // ---- Think-set phase order ------------------------------------------------

    /// The spatial-index cell grid the think key's chunk and local cell come from.
    pub const ThinkCellGrid = struct {
        cell_size: f32,
        cells_x: u32,
        cells_y: u32,
        cells_per_chunk: u32,
    };

    /// Splices think keys that moved. A row whose key did not change is not written.
    /// An empty motion list and dirty list records nothing. Grows scratch on this thread
    /// before either dispatch; workers do not allocate.
    pub fn orderThinkPhases(
        self: *SimulationScopeSystem,
        data: *DataSystem,
        _: ?ActiveRegion,
        grid: ThinkCellGrid,
        thread_system: *ThreadSystem,
        config: ScopeConfig,
    ) !void {
        if (data.clear_epoch != self.synced_clear) {
            self.resetThinkTrees(data);
            self.synced_clear = data.clear_epoch;
        }
        const n = data.ai_agents.len();
        if (n == 0 and data.think_motion_rows.items.len == 0 and data.think_key_dirty.items.len == 0) {
            self.clearThinkRuns();
            self.publishRunBounds();
            return;
        }
        try data.reserveThinkKeySlots(data.slots.items.len);
        self.think_keys.clearRetainingCapacity();
        try self.collectThinkIds(data);
        const place_count = self.think_place.items.len;
        if (place_count != 0) try self.dispatchThinkPlace(data, grid, thread_system, config, place_count);
        const edits = self.think_keys.items.len;
        if (edits != 0) try self.dispatchThinkSplice(data, thread_system, config, edits, n);
        data.think_motion_rows.clearRetainingCapacity();
        data.think_key_dirty.clearRetainingCapacity();
        data.bumpThinkKeyEpoch();
        self.publishRunBounds();
    }

    /// Packs `ai_cognition_indices` into one span of the same entities, in that order.
    /// Paired perception and memory rows land at `0 .. paired - 1` in both stores; a
    /// one-component row follows that prefix on its own column. Affect stays in cognition order.
    pub fn packThinkSpan(
        self: *SimulationScopeSystem,
        data: *DataSystem,
        thread_system: *ThreadSystem,
        config: ScopeConfig,
    ) !void {
        const n = self.ai_cognition_indices.items.len;
        if (n == 0) return;
        const grew = try data.ai_agents.ensureOrderImage(data.allocator, n);
        // Listed rows are a subset of the store. The image is reserved with the store.
        const perception_grew = try data.ai_perceptions.ensurePackImage(data.allocator, data.ai_perceptions.len());
        const memory_grew = try data.ai_memories.ensurePackImage(data.allocator, data.ai_memories.len());
        const affect_grew = try data.ai_affects.ensurePackImage(data.allocator, data.ai_affects.len());
        try self.ensureThinkScratch(data.ai_agents.len());
        if (grew or perception_grew or memory_grew or affect_grew) self.noteThinkScratchGrow(n);
        // AI image, scatter, and apply are the rounds of this sample.
        var rounds = RoundDispatch.beginAligned(Dispatch.init(thread_system, &self.think_pack_tuner, .{
            .items_per_range = config.items_per_range,
            .batches_per_participant = config.batches_per_participant,
            .max_worker_threads = config.max_worker_threads,
            .adaptive = config.adaptive,
        }), n, think_column_alignment);
        const items_per_range = rounds.selection.?.items_per_range;
        const pack_ranges = rounds.selection.?.range_count;
        self.growStamp(data.ai_agents.len());
        _ = self.bumpStamp();
        self.prepareAiPackWindows(n, pack_ranges);
        const movement = data.movementBodySliceConst();
        var copy_job = ThinkPackJob{
            .agents = &data.ai_agents,
            .perm = self.ai_cognition_indices.items,
            .items_per_range = items_per_range,
            .prefix = @intCast(n),
            .move_dest = self.move_dest.items,
            .move_source = self.move_source.items,
            .stamp_src = self.stamp_src.items,
            .perception = self.perception_pack.items,
            .memory = self.memory_pack.items,
            .affect = self.affect_pack.items,
            .counts = self.pack_range_counts.items,
            .previous_x = movement.previous_x,
            .previous_y = movement.previous_y,
            .velocity_x = movement.velocity_x,
            .velocity_y = movement.velocity_y,
        };
        var copy = ThinkCopy{ .rounds = &rounds, .items_per_range = items_per_range };
        const copy_ranges = copy.dispatch(n, &copy_job, thinkPackJob);
        std.debug.assert(copy_ranges == pack_ranges);
        var side = ThinkPackSide{
            .thread_system = thread_system,
            .config = config,
        };
        try self.installThinkSpan(data, n, &copy, &side, copy_ranges);
    }

    fn clearThinkRuns(self: *SimulationScopeSystem) void {
        self.group_end = @splat(0);
        if (comptime runtime_perf_log.enabled) self.perf.chunk_filtered_entities = 0;
    }

    // AI length only: the edit scratch and the pack buffers. One note when either grows.
    fn ensureThinkScratch(self: *SimulationScopeSystem, count: usize) !void {
        const before = self.think_keys.capacity;
        const move_before = self.move_dest.capacity;
        try self.think_keys.ensureTotalCapacity(self.allocator, count);
        try self.ensurePackBuffers(count);
        if (self.think_keys.capacity > before or self.move_dest.capacity > move_before) self.noteThinkScratchGrow(count);
    }

    // `count` rows, one aligned region per band, and the outside indexes appended onto the retie list.
    fn moveIndexSlots(count: usize) usize {
        return count + banded_sort.band_count * think_column_alignment + count;
    }

    fn ensureMoveScratch(self: *SimulationScopeSystem, count: usize) !void {
        try self.move_dest.ensureTotalCapacity(self.allocator, moveIndexSlots(count));
        try self.move_source.ensureTotalCapacity(self.allocator, count);
        try self.stamp_src.ensureTotalCapacity(self.allocator, count);
        try self.stamp_src_staging.ensureTotalCapacity(self.allocator, count);
        try self.stamp_src_offsets.ensureTotalCapacityPrecise(self.allocator, maxRangeCount(count, think_column_alignment));
        try self.perception_pack.ensureTotalCapacity(self.allocator, count);
        try self.memory_pack.ensureTotalCapacity(self.allocator, count);
        try self.affect_pack.ensureTotalCapacity(self.allocator, count);
        try self.band_moves.ensureTotalCapacityPrecise(self.allocator, banded_sort.band_count);
        try self.pack_range_counts.ensureTotalCapacityPrecise(self.allocator, maxRangeCount(count, think_column_alignment));
    }

    fn noteThinkScratchGrow(self: *SimulationScopeSystem, count: usize) void {
        self.think_scratch_grows += 1;
        if (self.think_scratch_grow_logged) return;
        self.think_scratch_grow_logged = true;
        if (comptime logging.enabled(.warn)) logging.game.warn("think-set scratch grew to {d} rows", .{count});
    }

    fn publishRunBounds(self: *SimulationScopeSystem) void {
        var sum: u32 = 0;
        for (self.groups, 0..) |group, index| {
            sum += group.count;
            self.group_end[index] = sum;
        }
        if (comptime runtime_perf_log.enabled) self.perf.chunk_filtered_entities = 0;
    }

    fn resetThinkTrees(self: *SimulationScopeSystem, data: *DataSystem) void {
        self.groups = @splat(.{});
        self.leaves.clearRetainingCapacity();
        self.branches.clearRetainingCapacity();
        self.leaf_free.clearRetainingCapacity();
        self.branch_free.clearRetainingCapacity();
        @memset(data.think_key_pos.items, .{});
        self.bumpTouchEpoch();
    }

    fn bumpTouchEpoch(self: *SimulationScopeSystem) void {
        self.touch_epoch +%= 1;
        if (self.touch_epoch != 0) return;
        for (self.leaves.items) |*leaf| {
            if (leaf.live) leaf.touch = 0;
        }
        self.touch_epoch = 1;
    }

    fn liveAiRow(data: *const DataSystem, id: EntityId) ?u32 {
        const slot = data.resolveSlotConst(id) orelse return null;
        return slot.ai_agent_index;
    }

    // Two edits per AI row plus occupancy at the AI high-water. Collect still adds the
    // live occupancy term so the `ai_rows_reserved == 0` destroy path stays covered.
    fn thinkKeysCollectBound(ai_rows: usize) usize {
        return ai_rows * 3;
    }

    fn collectThinkIds(self: *SimulationScopeSystem, data: *DataSystem) !void {
        const motion = data.think_motion_rows.items;
        const dirty = data.think_key_dirty.items;
        // Motion holds every displaced body; only AI rows enter the place list.
        // A live AI row appends at most one place and later at most two key edits.
        // A keyed dead id appends one removal, bounded by current tree occupancy.
        const ai_rows = data.ai_agents.len();
        const place_bound = @max(ai_rows, self.ai_rows_reserved);
        const place_before = self.think_place.capacity;
        try self.think_place.ensureTotalCapacity(self.allocator, place_bound);
        if (self.think_place.capacity > place_before) self.noteThinkScratchGrow(place_bound);
        self.think_place.clearRetainingCapacity();
        var keyed_removals: usize = 0;
        for (self.groups) |group| keyed_removals += group.count;
        const key_bound = place_bound * 2 + keyed_removals;
        const key_before = self.think_keys.capacity;
        try self.think_keys.ensureTotalCapacity(self.allocator, key_bound);
        if (self.think_keys.capacity > key_before) self.noteThinkScratchGrow(key_bound);
        try self.bumpSeenEpoch(data.slots.items.len);
        for (motion) |id| self.considerLiveId(data, id);
        for (dirty) |id| self.considerLiveId(data, id);
        for (motion) |id| self.considerDeadId(data, id);
        for (dirty) |id| self.considerDeadId(data, id);
    }

    fn bumpSeenEpoch(self: *SimulationScopeSystem, slots: usize) !void {
        const before = self.seen_stamp.capacity;
        try self.seen_stamp.ensureTotalCapacity(self.allocator, slots);
        if (self.seen_stamp.capacity > before) self.noteThinkScratchGrow(slots);
        if (self.seen_stamp.items.len < slots) {
            const old = self.seen_stamp.items.len;
            self.seen_stamp.items.len = slots;
            @memset(self.seen_stamp.items[old..], 0);
        }
        self.seen_epoch +%= 1;
        if (self.seen_epoch == 0) {
            @memset(self.seen_stamp.items, 0);
            self.seen_epoch = 1;
        }
    }

    fn takeSeen(self: *SimulationScopeSystem, index: usize) bool {
        std.debug.assert(index < self.seen_stamp.items.len);
        if (self.seen_stamp.items[index] == self.seen_epoch) return false;
        self.seen_stamp.items[index] = self.seen_epoch;
        return true;
    }

    fn considerLiveId(self: *SimulationScopeSystem, data: *const DataSystem, id: EntityId) void {
        const ai = liveAiRow(data, id) orelse return;
        if (!self.takeSeen(@intCast(id.index))) return;
        self.think_place.appendAssumeCapacity(.{ .entity = id, .ai_row = ai });
    }

    fn considerDeadId(self: *SimulationScopeSystem, data: *const DataSystem, id: EntityId) void {
        if (liveAiRow(data, id) != null) return;
        if (!self.takeSeen(@intCast(id.index))) return;
        self.appendRemoval(data, id);
    }

    fn appendRemoval(self: *SimulationScopeSystem, data: *const DataSystem, id: EntityId) void {
        const index: usize = @intCast(id.index);
        const positions = data.think_key_pos.items;
        if (index >= positions.len or positions[index].leaf == think_tree.node_absent) return;
        const pos = positions[index];
        if (pos.leaf >= self.leaves.items.len or !self.leaves.items[pos.leaf].live) return;
        if (pos.slot >= self.leaves.items[pos.leaf].len) return;
        const key = self.leaves.items[pos.leaf].keys[pos.slot];
        if (think_tree.entityOf(key) != id.index) return;
        self.appendEdit(key, id.index, .delete, true);
    }

    fn appendEdit(self: *SimulationScopeSystem, key: u128, entity: u32, kind: ThinkEditKind, publish: bool) void {
        self.think_keys.appendAssumeCapacity(.{
            .key = key,
            .entity = entity,
            .group = think_tree.groupOf(key),
            .kind = kind,
            .publish = publish,
        });
    }

    fn dispatchThinkPlace(
        self: *SimulationScopeSystem,
        data: *DataSystem,
        grid: ThinkCellGrid,
        thread_system: *ThreadSystem,
        config: ScopeConfig,
        place_count: usize,
    ) !void {
        const selection = thread_system.selectBatchProfile(&self.think_order_place_tuner, .{
            .item_count = place_count,
            .items_per_range = config.items_per_range,
            .batches_per_participant = config.batches_per_participant,
            .max_worker_threads = config.max_worker_threads,
            .range_alignment_items = think_column_alignment,
            .adaptive = config.adaptive,
        });
        const before = self.think_notes.capacity;
        try self.think_notes.ensureTotalCapacity(self.allocator, place_count);
        try self.place_counts.ensureTotalCapacityPrecise(self.allocator, selection.range_count);
        if (self.think_notes.capacity > before) self.noteThinkScratchGrow(place_count);
        self.think_notes.items.len = place_count;
        setSlotCount(PlaceCount, &self.place_counts, selection.range_count);
        const agents = data.aiAgentSliceConst();
        const movement = data.movementBodySliceConst();
        const scope = data.scopeColumnsSliceConst();
        var place_job = ThinkPlaceJob{
            .items = self.think_place.items,
            .notes = self.think_notes.items,
            .counts = self.place_counts.items,
            .positions = data.think_key_pos.items,
            .leaves = self.leaves.items,
            .agents = agents,
            .movement = movement,
            .scope = scope,
            .grid = grid,
            .items_per_range = selection.items_per_range,
            .range_count = selection.range_count,
        };
        _ = thread_system.parallelForWithOptions(place_count, &place_job, thinkPlaceJob, .{
            .max_worker_threads = selection.worker_threads,
            .range_alignment_items = think_column_alignment,
            .adaptive_tuner = selection.active_tuner,
            .selected_profile = selection.profile,
        });
        var dst: usize = 0;
        for (self.place_counts.items, 0..) |*slot, range_index| {
            const count: usize = slot.value.n;
            const src = range_index * selection.items_per_range;
            if (dst != src and count != 0) @memmove(self.think_notes.items[dst..][0..count], self.think_notes.items[src..][0..count]);
            dst += count;
        }
        self.think_notes.items.len = dst;
        const note_bound = self.think_keys.items.len + dst * 2;
        const key_before = self.think_keys.capacity;
        try self.think_keys.ensureTotalCapacity(self.allocator, note_bound);
        if (self.think_keys.capacity > key_before) self.noteThinkScratchGrow(note_bound);
        for (self.think_notes.items[0..dst]) |note| {
            if (note.has_old) self.appendEdit(note.old_key, note.entity, .delete, !note.has_new);
            if (note.has_new) self.appendEdit(note.new_key, note.entity, .insert, true);
        }
    }

    fn dispatchThinkSplice(
        self: *SimulationScopeSystem,
        data: *DataSystem,
        thread_system: *ThreadSystem,
        config: ScopeConfig,
        edits: usize,
        ai_len: usize,
    ) !void {
        var starts: [think_group_count + 1]u32 = undefined;
        try self.orderEditsByGroup(&starts);
        var distinct: usize = 0;
        for (self.think_keys.items) |edit| {
            if (edit.publish) distinct += 1;
        }
        const dense = distinct * 2 > ai_len;
        var rounds = RoundDispatch.beginAligned(Dispatch.init(thread_system, &self.think_order_tuner, .{
            .items_per_range = config.items_per_range,
            .batches_per_participant = config.batches_per_participant,
            .max_worker_threads = config.max_worker_threads,
            .adaptive = config.adaptive,
        }), edits, think_column_alignment);
        const selection = rounds.selection.?;
        try self.grantSpliceNodes(edits, selection.range_count, selection.items_per_range, &starts, dense);
        self.bumpTouchEpoch();
        var splice = ThinkSpliceJob{
            .edits = self.think_keys.items,
            .starts = &starts,
            .groups = &self.groups,
            .leaves = self.leaves.items,
            .branches = self.branches.items,
            .positions = data.think_key_pos.items,
            .ranges = self.range_nodes.items,
            .leaf_assign = self.leaf_assign.items,
            .branch_assign = self.branch_assign.items,
            .touched = self.touched_leaves.items,
            .freed_leaves = self.freed_leaves.items,
            .freed_branches = self.freed_branches.items,
            .records = if (dense) self.key_pos_records.items else &.{},
            .range_count = selection.range_count,
            .touch_epoch = self.touch_epoch,
            .dense = dense,
        };
        var dispatched: usize = 0;
        rounds.run(edits, &splice, &dispatched, thinkSpliceJob);
        _ = rounds.finish(edits);
        self.reclaimSpliceNodes(selection.range_count);
        if (dense) {
            const recorded = self.compactKeyPosRecords(selection.range_count);
            if (recorded != 0) try self.dispatchKeyPos(data, thread_system, config, self.key_pos_records.items[0..recorded]);
        }
    }

    fn orderEditsByGroup(self: *SimulationScopeSystem, starts: *[think_group_count + 1]u32) !void {
        var counts: [think_group_count]u32 = @splat(0);
        var deletes: [think_group_count]u32 = @splat(0);
        for (self.think_keys.items) |edit| {
            counts[edit.group] += 1;
            if (edit.kind == .delete) deletes[edit.group] += 1;
        }
        var delete_at: [think_group_count]u32 = undefined;
        var insert_at: [think_group_count]u32 = undefined;
        starts[0] = 0;
        for (0..think_group_count) |group| {
            starts[group + 1] = starts[group] + counts[group];
            delete_at[group] = starts[group];
            insert_at[group] = starts[group] + deletes[group];
        }
        const n = self.think_keys.items.len;
        const before = self.edit_scratch.capacity;
        try self.edit_scratch.ensureTotalCapacity(self.allocator, n);
        if (self.edit_scratch.capacity > before) self.noteThinkScratchGrow(n);
        self.edit_scratch.items.len = n;
        for (self.think_keys.items) |edit| {
            const at: usize = if (edit.kind == .delete) blk: {
                const slot = delete_at[edit.group];
                delete_at[edit.group] = slot + 1;
                break :blk slot;
            } else blk: {
                const slot = insert_at[edit.group];
                insert_at[edit.group] = slot + 1;
                break :blk slot;
            };
            self.edit_scratch.items[at] = edit;
        }
        @memcpy(self.think_keys.items, self.edit_scratch.items[0..n]);
    }

    fn grantSpliceNodes(
        self: *SimulationScopeSystem,
        edits: usize,
        range_count: usize,
        items_per_range: usize,
        starts: *const [think_group_count + 1]u32,
        dense: bool,
    ) !void {
        var max_keys: usize = 0;
        for (self.groups) |group| max_keys = @max(max_keys, group.count);
        const spine = minFanoutSpine(max_keys + edits);
        if (edits > 0 and spine > std.math.maxInt(usize) / edits) return error.OutOfMemory;
        const branches_needed = edits * spine;
        if (branches_needed > std.math.maxInt(u32)) return error.OutOfMemory;
        try self.leaf_free.ensureTotalCapacity(self.allocator, self.leaf_free.items.len + edits * 2);
        try self.branch_free.ensureTotalCapacity(self.allocator, self.branch_free.items.len + branches_needed * 2);
        try self.fillNodeIds(&self.leaf_assign, &self.leaf_free, &self.leaves, edits);
        try self.fillBranchIds(branches_needed);
        const touched_needed = edits * 2;
        try self.ensureU32(&self.touched_leaves, touched_needed);
        try self.ensureU32(&self.freed_leaves, edits);
        try self.ensureU32(&self.freed_branches, branches_needed);
        const before = self.range_nodes.capacity;
        try self.range_nodes.ensureTotalCapacity(self.allocator, range_count);
        if (self.range_nodes.capacity > before) self.noteThinkScratchGrow(range_count);
        self.range_nodes.items.len = range_count;
        var leaf_base: u32 = 0;
        var branch_base: u32 = 0;
        var touched_base: u32 = 0;
        var freed_leaf_base: u32 = 0;
        var freed_branch_base: u32 = 0;
        var record_base: usize = 0;
        for (self.range_nodes.items, 0..) |*nodes, range_index| {
            const range_start = range_index * items_per_range;
            const range_end = @min(range_start + items_per_range, edits);
            const owned = ownedEdits(starts, range_start, range_end);
            const record_span: usize = if (dense) @as(usize, owned) * key_pos_records_per_edit else 0;
            if (record_base > std.math.maxInt(u32) or record_span > std.math.maxInt(u32) - record_base) return error.OutOfMemory;
            const branch_span: usize = @as(usize, owned) * spine;
            nodes.* = .{
                .leaf_begin = leaf_base,
                .leaf_span = owned,
                .branch_begin = branch_base,
                .branch_span = @intCast(branch_span),
                .touched_begin = touched_base,
                .touched_span = owned * 2,
                .freed_leaf_begin = freed_leaf_base,
                .freed_branch_begin = freed_branch_base,
                .record_begin = @intCast(record_base),
                .record_span = @intCast(record_span),
            };
            leaf_base += owned;
            branch_base += @intCast(branch_span);
            touched_base += owned * 2;
            freed_leaf_base += owned;
            freed_branch_base += @intCast(branch_span);
            record_base += record_span;
        }
        std.debug.assert(leaf_base == edits);
        std.debug.assert(branch_base == branches_needed);
        if (dense) {
            const record_before = self.key_pos_records.capacity;
            try self.key_pos_records.ensureTotalCapacity(self.allocator, record_base);
            if (self.key_pos_records.capacity > record_before) self.noteThinkScratchGrow(record_base);
            self.key_pos_records.items.len = record_base;
        }
    }

    fn compactKeyPosRecords(self: *SimulationScopeSystem, range_count: usize) usize {
        var dst: usize = 0;
        for (self.range_nodes.items[0..range_count]) |nodes| {
            const count: usize = nodes.record_cursor;
            const src: usize = nodes.record_begin;
            if (dst != src and count != 0) {
                @memmove(self.key_pos_records.items[dst..][0..count], self.key_pos_records.items[src..][0..count]);
            }
            dst += count;
        }
        return dst;
    }

    fn fillNodeIds(
        self: *SimulationScopeSystem,
        assign: *std.ArrayList(u32),
        free_list: *std.ArrayList(u32),
        pool: *std.ArrayList(think_tree.ThinkLeaf),
        need: usize,
    ) !void {
        const before = assign.capacity;
        try assign.ensureTotalCapacity(self.allocator, need);
        if (assign.capacity > before) self.noteThinkScratchGrow(need);
        assign.items.len = need;
        var cursor: usize = 0;
        while (cursor < need and free_list.items.len > 0) {
            const last = free_list.items.len - 1;
            assign.items[cursor] = free_list.items[last];
            free_list.items.len = last;
            cursor += 1;
        }
        const fresh = need - cursor;
        const pool_before = pool.capacity;
        try pool.ensureTotalCapacity(self.allocator, pool.items.len + fresh);
        if (pool.capacity > pool_before) self.noteThinkScratchGrow(pool.items.len + fresh);
        const tail: u32 = @intCast(pool.items.len);
        pool.items.len += fresh;
        for (0..fresh) |index| {
            const id = tail + @as(u32, @intCast(index));
            pool.items[id] = .{};
            assign.items[cursor + index] = id;
        }
    }

    fn fillBranchIds(self: *SimulationScopeSystem, need: usize) !void {
        const before = self.branch_assign.capacity;
        try self.branch_assign.ensureTotalCapacity(self.allocator, need);
        if (self.branch_assign.capacity > before) self.noteThinkScratchGrow(need);
        self.branch_assign.items.len = need;
        var cursor: usize = 0;
        while (cursor < need and self.branch_free.items.len > 0) {
            const last = self.branch_free.items.len - 1;
            self.branch_assign.items[cursor] = self.branch_free.items[last];
            self.branch_free.items.len = last;
            cursor += 1;
        }
        const fresh = need - cursor;
        const pool_before = self.branches.capacity;
        try self.branches.ensureTotalCapacity(self.allocator, self.branches.items.len + fresh);
        if (self.branches.capacity > pool_before) self.noteThinkScratchGrow(self.branches.items.len + fresh);
        const tail: u32 = @intCast(self.branches.items.len);
        self.branches.items.len += fresh;
        for (0..fresh) |index| {
            const id = tail + @as(u32, @intCast(index));
            self.branches.items[id] = .{};
            self.branch_assign.items[cursor + index] = id;
        }
    }

    fn ensureU32(self: *SimulationScopeSystem, list: *std.ArrayList(u32), need: usize) !void {
        const before = list.capacity;
        try list.ensureTotalCapacity(self.allocator, need);
        if (list.capacity > before) self.noteThinkScratchGrow(need);
        list.items.len = need;
    }

    fn reclaimSpliceNodes(self: *SimulationScopeSystem, range_count: usize) void {
        for (self.range_nodes.items[0..range_count]) |nodes| {
            var index: u32 = nodes.leaf_cursor;
            while (index < nodes.leaf_span) : (index += 1) {
                self.leaf_free.appendAssumeCapacity(self.leaf_assign.items[nodes.leaf_begin + index]);
            }
            index = nodes.branch_cursor;
            while (index < nodes.branch_span) : (index += 1) {
                self.branch_free.appendAssumeCapacity(self.branch_assign.items[nodes.branch_begin + index]);
            }
            index = 0;
            while (index < nodes.freed_leaves) : (index += 1) {
                self.leaf_free.appendAssumeCapacity(self.freed_leaves.items[nodes.freed_leaf_begin + index]);
            }
            index = 0;
            while (index < nodes.freed_branches) : (index += 1) {
                self.branch_free.appendAssumeCapacity(self.freed_branches.items[nodes.freed_branch_begin + index]);
            }
        }
    }

    fn dispatchKeyPos(
        self: *SimulationScopeSystem,
        data: *DataSystem,
        thread_system: *ThreadSystem,
        config: ScopeConfig,
        records: []ThinkEdit,
    ) !void {
        const count = records.len;
        var rounds = RoundDispatch.beginAligned(Dispatch.init(thread_system, &self.think_key_pos_tuner, .{
            .items_per_range = config.items_per_range,
            .batches_per_participant = config.batches_per_participant,
            .max_worker_threads = config.max_worker_threads,
            .adaptive = config.adaptive,
        }), count, key_pos_line);
        const selection = rounds.selection.?;
        try self.bucketKeyPos(records, data.think_key_pos.items.len, selection.range_count, selection.items_per_range);
        var job = ThinkKeyPosJob{
            .order = self.key_pos_order.items,
            .edits = records,
            .windows = self.key_pos_windows.items,
            .spans = self.key_pos_spans.items,
            .positions = data.think_key_pos.items,
            .range_count = selection.range_count,
        };
        var dispatched: usize = 0;
        rounds.run(count, &job, &dispatched, thinkKeyPosJob);
        _ = rounds.finish(count);
    }

    // Each cache line of `key_pos` goes to one range. The range sorts its own window.
    fn bucketKeyPos(
        self: *SimulationScopeSystem,
        records: []const ThinkEdit,
        positions: usize,
        range_count: usize,
        items_per_range: usize,
    ) !void {
        std.debug.assert(items_per_range > 0);
        try self.ensureLineTable(positions);
        self.line_epoch +%= 1;
        if (self.line_epoch == 0) {
            @memset(self.line_stamp.items, 0);
            self.line_epoch = 1;
        }
        const epoch = self.line_epoch;
        const stamp = self.line_stamp.items;
        const counts = self.line_count.items;
        self.line_ids.clearRetainingCapacity();
        const id_before = self.line_ids.capacity;
        try self.line_ids.ensureTotalCapacity(self.allocator, records.len);
        if (self.line_ids.capacity > id_before) self.noteThinkScratchGrow(records.len);
        for (records) |record| {
            const line = keyPosLine(record.entity);
            std.debug.assert(line < stamp.len);
            if (stamp[line] != epoch) {
                stamp[line] = epoch;
                counts[line] = 0;
                self.line_ids.appendAssumeCapacity(line);
            }
            counts[line] += 1;
        }
        const span_before = self.key_pos_spans.capacity;
        try self.key_pos_spans.ensureTotalCapacity(self.allocator, range_count);
        if (self.key_pos_spans.capacity > span_before) self.noteThinkScratchGrow(range_count);
        self.key_pos_spans.items.len = range_count;
        for (self.key_pos_spans.items) |*span| span.* = .{};
        const width: u32 = @intCast(key_pos_line);
        var range_index: usize = 0;
        var filled: usize = 0;
        const owners = self.line_owner.items;
        for (self.line_ids.items) |line| {
            if (range_index + 1 < range_count and filled >= items_per_range) {
                range_index += 1;
                filled = 0;
            }
            const span = &self.key_pos_spans.items[range_index];
            const lo = line * width;
            const hi = if (lo > std.math.maxInt(u32) - width) std.math.maxInt(u32) else lo + width;
            if (span.len == 0 or lo < span.entity_lo) span.entity_lo = lo;
            if (span.len == 0 or hi > span.entity_hi) span.entity_hi = hi;
            owners[line] = @intCast(range_index);
            span.len += counts[line];
            filled += counts[line];
        }
        var cursor: u32 = 0;
        for (self.key_pos_spans.items) |*span| {
            span.src = cursor;
            span.window = cursor;
            cursor += span.len;
        }
        try self.ensureU32(&self.key_pos_order, records.len);
        try self.ensureU32(&self.key_pos_windows, records.len);
        const place = self.key_pos_windows.items;
        for (self.key_pos_spans.items, 0..) |span, index| place[index] = span.src;
        for (records, 0..) |record, index| {
            const line = keyPosLine(record.entity);
            const owner: usize = owners[line];
            const at = place[owner];
            place[owner] = at + 1;
            self.key_pos_order.items[at] = @intCast(index);
        }
        std.debug.assert(cursor == records.len);
    }

    fn ensureLineTable(self: *SimulationScopeSystem, positions: usize) !void {
        const lines = (positions + key_pos_line - 1) / key_pos_line;
        const before = self.line_stamp.capacity;
        try self.line_stamp.ensureTotalCapacity(self.allocator, lines);
        try self.line_count.ensureTotalCapacity(self.allocator, lines);
        try self.line_owner.ensureTotalCapacity(self.allocator, lines);
        if (self.line_stamp.capacity > before) self.noteThinkScratchGrow(lines);
        if (self.line_stamp.items.len < lines) {
            const old = self.line_stamp.items.len;
            self.line_stamp.items.len = lines;
            self.line_count.items.len = lines;
            self.line_owner.items.len = lines;
            @memset(self.line_stamp.items[old..], 0);
        }
    }

    fn groupRun(self: *const SimulationScopeSystem, group: usize) ThinkRun {
        const head: u32 = if (group == 0) 0 else self.group_end[group - 1];
        return .{ .head = head, .end = self.group_end[group] };
    }

    fn installThinkSpan(self: *SimulationScopeSystem, data: *DataSystem, n: usize, copy: *ThinkCopy, side: *ThinkPackSide, copy_ranges: usize) !void {
        const items_per_range = copy.items_per_range;
        const counts = self.pack_range_counts.items[0..copy_ranges];
        compactCounted(&self.move_dest, counts, items_per_range, .moves);
        compactCounted(&self.move_source, counts, items_per_range, .moves);
        compactCounted(&self.stamp_src, counts, items_per_range, .stamp_src);
        compactPairedPrefix(&self.perception_pack, counts, items_per_range, .perception, .perception_only, &self.pack_holes);
        compactPairedPrefix(&self.memory_pack, counts, items_per_range, .memory, .memory_only, &self.pack_holes);
        compactCounted(&self.affect_pack, counts, items_per_range, .affect);
        const moves = self.move_dest.items.len;
        if (moves != 0) {
            try self.writePackedStamps(side, n);
            self.filterHoles(side, moves, @intCast(n));
            std.debug.assert(self.pack_holes.items.len == self.pack_outside.items.len);
            if (self.pack_holes.items.len > 0) {
                var scatter = ThinkScatterJob{
                    .agents = &data.ai_agents,
                    .dest_index = self.pack_outside.items,
                    .src_index = self.pack_holes.items,
                    .items_per_range = items_per_range,
                };
                _ = copy.dispatch(self.pack_holes.items.len, &scatter, thinkScatterJob);
            }
        }
        var apply = ThinkApplyJob{
            .agents = &data.ai_agents,
            .items_per_range = items_per_range,
        };
        _ = copy.dispatch(n, &apply, thinkApplyJob);
        _ = copy.rounds.finish(n);
        if (moves != 0) {
            self.appendRetieOutside();
            self.dispatchAiRetie(data, side.thread_system, side.config, &self.think_pack_retie_tuner);
        }
        try self.packOptionalColumn(data, .perception, side, &self.perception_pack_tuner);
        try self.packOptionalColumn(data, .memory, side, &self.memory_pack_tuner);
        try self.packOptionalColumn(data, .affect, side, &self.affect_pack_tuner);
    }

    fn setIndexLen(list: *IndexList, len: usize) void {
        std.debug.assert(list.capacity >= len);
        list.items.len = len;
    }

    fn setPackRangeCount(self: *SimulationScopeSystem, ranges: usize) void {
        std.debug.assert(self.pack_range_counts.capacity >= ranges);
        setSlotCount(PackWindowCounts, &self.pack_range_counts, ranges);
    }

    fn prepareAiPackWindows(self: *SimulationScopeSystem, n: usize, ranges: usize) void {
        self.setPackRangeCount(ranges);
        setIndexLen(&self.move_dest, n);
        setIndexLen(&self.move_source, n);
        setIndexLen(&self.stamp_src, n);
        setIndexLen(&self.perception_pack, n);
        setIndexLen(&self.memory_pack, n);
        setIndexLen(&self.affect_pack, n);
    }

    fn prepareMoveWindows(self: *SimulationScopeSystem, n: usize, ranges: usize) void {
        self.setPackRangeCount(ranges);
        setIndexLen(&self.move_dest, n);
        setIndexLen(&self.move_source, n);
        setIndexLen(&self.stamp_src, n);
    }

    fn prepareHoleWindows(self: *SimulationScopeSystem, n: usize, ranges: usize) void {
        self.setPackRangeCount(ranges);
        setIndexLen(&self.pack_holes, n);
        setIndexLen(&self.pack_outside, n);
    }

    fn dispatchAiRetie(self: *SimulationScopeSystem, data: *DataSystem, thread_system: *ThreadSystem, config: ScopeConfig, tuner: *AdaptiveWorkTuner) void {
        const indices = self.move_dest.items;
        if (indices.len == 0) return;
        const selection = thread_system.selectBatchProfile(tuner, .{
            .item_count = indices.len,
            .items_per_range = config.items_per_range,
            .batches_per_participant = config.batches_per_participant,
            .max_worker_threads = config.max_worker_threads,
            .range_alignment_items = think_column_alignment,
            .adaptive = config.adaptive,
        });
        var job = AiRetieJob{
            .data = data,
            .indices = indices,
            .items_per_range = selection.items_per_range,
            .range_count = selection.range_count,
        };
        _ = thread_system.parallelForWithOptions(indices.len, &job, aiRetieJob, .{
            .max_worker_threads = selection.worker_threads,
            .range_alignment_items = think_column_alignment,
            .adaptive_tuner = selection.active_tuner,
            .selected_profile = selection.profile,
        });
    }

    fn beginHoleRounds(self: *SimulationScopeSystem, side: *ThinkPackSide, moves: usize) RoundDispatch {
        return RoundDispatch.beginAligned(Dispatch.init(side.thread_system, &self.think_pack_hole_tuner, .{
            .items_per_range = side.config.items_per_range,
            .batches_per_participant = side.config.batches_per_participant,
            .max_worker_threads = side.config.max_worker_threads,
            .adaptive = side.config.adaptive,
        }), moves, think_column_alignment);
    }

    fn filterHoles(self: *SimulationScopeSystem, side: *ThinkPackSide, moves: usize, prefix: u32) void {
        var hole = self.beginHoleRounds(side, moves);
        const items_per_range = hole.selection.?.items_per_range;
        const ranges = rangeCount(moves, items_per_range);
        self.prepareHoleWindows(moves, ranges);
        var job = ThinkHoleJob{
            .dest = self.move_dest.items,
            .source = self.move_source.items,
            .stamp = self.pack_stamp.items,
            .stamp_id = self.pack_stamp_id,
            .prefix = prefix,
            .holes = self.pack_holes.items,
            .outside = self.pack_outside.items,
            .counts = self.pack_range_counts.items,
            .items_per_range = items_per_range,
        };
        var actual: usize = 0;
        hole.run(moves, &job, &actual, thinkHoleJob);
        std.debug.assert(actual == ranges);
        const counts = self.pack_range_counts.items[0..actual];
        compactCounted(&self.pack_holes, counts, items_per_range, .moves);
        compactCounted(&self.pack_outside, counts, items_per_range, .perception);
        _ = hole.finish(moves);
    }

    fn writePackedStamps(self: *SimulationScopeSystem, side: *ThinkPackSide, prefix: usize) !void {
        if (self.stamp_src.items.len == 0) return;
        if (self.stamp_src.items.len > 1) {
            const segments = [_][]const u32{self.stamp_src.items};
            const starts = [_]usize{0};
            _ = try StampSrcSort.sortSegments(
                self.allocator,
                Dispatch.init(side.thread_system, &self.stamp_src_place_tuner, .{
                    .items_per_range = side.config.items_per_range,
                    .batches_per_participant = side.config.batches_per_participant,
                    .max_worker_threads = side.config.max_worker_threads,
                    .adaptive = side.config.adaptive,
                }),
                Dispatch.init(side.thread_system, &self.stamp_src_sort_tuner, .{
                    .items_per_range = side.config.items_per_range,
                    .batches_per_participant = side.config.batches_per_participant,
                    .max_worker_threads = side.config.max_worker_threads,
                    .adaptive = side.config.adaptive,
                }),
                &segments,
                &starts,
                think_column_alignment,
                &self.stamp_src_staging,
                &self.stamp_src_offsets,
                self.stamp_src.items,
            );
        }
        std.debug.assert(prefix <= self.pack_stamp.items.len);
        var rounds = RoundDispatch.beginAligned(Dispatch.init(side.thread_system, &self.think_pack_stamp_tuner, .{
            .items_per_range = side.config.items_per_range,
            .batches_per_participant = side.config.batches_per_participant,
            .max_worker_threads = side.config.max_worker_threads,
            .adaptive = side.config.adaptive,
        }), prefix, think_column_alignment);
        const items_per_range = rounds.selection.?.items_per_range;
        var job = StampWriteJob{
            .stamp_src = self.stamp_src.items,
            .stamp = self.pack_stamp.items,
            .stamp_id = self.pack_stamp_id,
            .prefix = @intCast(prefix),
            .items_per_range = items_per_range,
            .range_count = rangeCount(prefix, items_per_range),
        };
        var actual: usize = 0;
        rounds.run(prefix, &job, &actual, stampWriteJob);
        std.debug.assert(actual == job.range_count);
        _ = rounds.finish(prefix);
    }

    fn appendRetieOutside(self: *SimulationScopeSystem) void {
        const outside = self.pack_outside.items.len;
        if (outside == 0) return;
        std.debug.assert(self.move_dest.capacity >= self.move_dest.items.len + outside);
        self.move_dest.appendSliceAssumeCapacity(self.pack_outside.items);
    }

    fn dispatchOptionalRetie(self: *SimulationScopeSystem, data: *DataSystem, column: DataSystem.PackedColumn, side: *ThinkPackSide, indices: []const u32) void {
        if (indices.len == 0) return;
        var retie = RoundDispatch.beginAligned(Dispatch.init(side.thread_system, &self.optional_retie_tuner, .{
            .items_per_range = side.config.items_per_range,
            .batches_per_participant = side.config.batches_per_participant,
            .max_worker_threads = side.config.max_worker_threads,
            .adaptive = side.config.adaptive,
        }), indices.len, think_column_alignment);
        const items_per_range = retie.selection.?.items_per_range;
        var job = OptionalRetieJob{
            .data = data,
            .column = column,
            .indices = indices,
            .items_per_range = items_per_range,
            .range_count = rangeCount(indices.len, items_per_range),
        };
        var actual: usize = 0;
        retie.run(indices.len, &job, &actual, optionalRetieJob);
        std.debug.assert(actual == job.range_count);
        _ = retie.finish(indices.len);
    }

    fn growStamp(self: *SimulationScopeSystem, len: usize) void {
        if (self.pack_stamp.items.len >= len) return;
        const old = self.pack_stamp.items.len;
        self.pack_stamp.items.len = len;
        @memset(self.pack_stamp.items[old..], 0);
    }

    fn bumpStamp(self: *SimulationScopeSystem) u32 {
        self.pack_stamp_id +%= 1;
        if (self.pack_stamp_id == 0) {
            @memset(self.pack_stamp.items, 0);
            self.pack_stamp_id = 1;
        }
        return self.pack_stamp_id;
    }

    fn packOptionalColumn(self: *SimulationScopeSystem, data: *DataSystem, column: DataSystem.PackedColumn, side: *ThinkPackSide, tuner: *AdaptiveWorkTuner) !void {
        const listed = switch (column) {
            .perception => self.perception_pack.items.len,
            .memory => self.memory_pack.items.len,
            .affect => self.affect_pack.items.len,
        };
        if (listed == 0) return;
        const store_len: usize = switch (column) {
            .perception => data.ai_perceptions.len(),
            .memory => data.ai_memories.len(),
            .affect => data.ai_affects.len(),
        };
        const pack_count = @max(store_len, listed);
        const stamp_before = self.pack_stamp.capacity;
        const move_before = self.move_dest.capacity;
        try self.ensurePackBuffers(pack_count);
        if (self.pack_stamp.capacity > stamp_before or self.move_dest.capacity > move_before) self.noteThinkScratchGrow(pack_count);
        self.growStamp(store_len);
        _ = self.bumpStamp();
        const perm = switch (column) {
            .perception => self.perception_pack.items,
            .memory => self.memory_pack.items,
            .affect => self.affect_pack.items,
        };
        var rounds = RoundDispatch.beginAligned(Dispatch.init(side.thread_system, tuner, .{
            .items_per_range = side.config.items_per_range,
            .batches_per_participant = side.config.batches_per_participant,
            .max_worker_threads = side.config.max_worker_threads,
            .adaptive = side.config.adaptive,
        }), listed, think_column_alignment);
        const items_per_range = rounds.selection.?.items_per_range;
        const ranges = rangeCount(listed, items_per_range);
        self.prepareMoveWindows(listed, ranges);
        var copy = ThinkCopy{ .rounds = &rounds, .items_per_range = items_per_range };
        var image = OptionalPackJob{
            .data = data,
            .column = column,
            .mode = .to_image,
            .perm = perm,
            .items_per_range = items_per_range,
            .prefix = @intCast(listed),
            .move_dest = self.move_dest.items,
            .move_source = self.move_source.items,
            .stamp_src = self.stamp_src.items,
            .counts = self.pack_range_counts.items,
        };
        const actual = copy.dispatch(listed, &image, optionalPackJob);
        std.debug.assert(actual == ranges);
        const counts = self.pack_range_counts.items[0..actual];
        compactCounted(&self.move_dest, counts, items_per_range, .moves);
        compactCounted(&self.move_source, counts, items_per_range, .moves);
        compactCounted(&self.stamp_src, counts, items_per_range, .stamp_src);
        const move_count = self.move_dest.items.len;
        if (move_count != 0) {
            try self.writePackedStamps(side, listed);
            self.filterHoles(side, move_count, @intCast(listed));
            std.debug.assert(self.pack_holes.items.len == self.pack_outside.items.len);
            if (self.pack_holes.items.len > 0) {
                var scatter = OptionalPackJob{
                    .data = data,
                    .column = column,
                    .mode = .scatter,
                    .holes = self.pack_holes.items,
                    .outside = self.pack_outside.items,
                    .items_per_range = items_per_range,
                };
                _ = copy.dispatch(self.pack_holes.items.len, &scatter, optionalPackJob);
            }
        }
        var apply = OptionalPackJob{
            .data = data,
            .column = column,
            .mode = .from_image,
            .items_per_range = items_per_range,
        };
        _ = copy.dispatch(listed, &apply, optionalPackJob);
        _ = rounds.finish(listed);
        // Destinations, then outside. Not one list: together they can exceed the span.
        if (move_count != 0) {
            self.dispatchOptionalRetie(data, column, side, self.move_dest.items);
            self.dispatchOptionalRetie(data, column, side, self.pack_outside.items);
        }
    }

    // ---- AI population gather and think set (threaded compactions) -----------

    /// Copies every think-key group `orderThinkPhases` published. The rows are already
    /// in that order, so the list is every AI row.
    pub fn gatherAiPopulations(
        self: *SimulationScopeSystem,
        data: *const DataSystem,
        cognition_region: ?ActiveRegion,
        thread_system: *ThreadSystem,
        config: ScopeConfig,
    ) !AiPopulationGatherResult {
        _ = cognition_region;
        const n = data.ai_agents.len();
        self.perf = .{};
        if (n == 0) {
            self.ai_population_indices.clearRetainingCapacity();
            return .{ .population = self.ai_population_indices.items };
        }

        const selection = thread_system.selectBatchProfile(&self.ai_gather_tuner, .{
            .item_count = n,
            .items_per_range = config.items_per_range,
            .batches_per_participant = config.batches_per_participant,
            .max_worker_threads = config.max_worker_threads,
            .range_alignment_items = scope_range_alignment_items,
            .adaptive = config.adaptive,
        });
        try self.prepareRangeWindows(u32, &self.ai_population_indices, n, selection.range_count);
        var context = AiGatherContext{
            .item_count = n,
            .out = self.ai_population_indices.items,
            .items_per_range = selection.items_per_range,
            .tallies = self.range_tallies.items,
        };
        const batch = thread_system.parallelForWithOptions(n, &context, aiGatherJob, .{
            .max_worker_threads = selection.worker_threads,
            .range_alignment_items = scope_range_alignment_items,
            .adaptive_tuner = selection.active_tuner,
            .selected_profile = selection.profile,
        });
        _ = compactIndexWindows(&self.ai_population_indices, self.range_tallies.items, selection.items_per_range);
        return .{ .population = self.ai_population_indices.items, .perf = scopeBatchPerf(batch) };
    }

    /// The step's think set: the always-active group plus each due residue of each
    /// thinking tier, merged by cell prefix into `ai_cognition_indices`. One run that
    /// still has a head is copied with no cell-prefix load. A bodiless row is not
    /// emitted. Does not allocate. The list follows `reserveAiRows`.
    pub fn mergeThinkSet(
        self: *SimulationScopeSystem,
        data: *const DataSystem,
        step: u32,
    ) []const u32 {
        // Always-active, plus at most 16 + 4 + 2 + 1 due residues.
        var runs: [24]LeafCursor = undefined;
        var due: std.bit_set.IntegerBitSet(321) = .empty;
        var run_count: usize = 1;
        runs[0] = leafCursor(self.groups[0]);
        due.set(0);
        for (thinking_tiers) |tier| {
            const band: usize = @intCast(@backingInt(tier));
            var residue: u8 = 0;
            while (residue < band_residue_n) : (residue += 1) {
                if (!thinksThisStep(tier, false, residue, step)) continue;
                const group = 1 + band * @as(usize, band_residue_n) + residue;
                runs[run_count] = leafCursor(self.groups[group]);
                due.set(group);
                run_count += 1;
            }
        }
        const movement_row = data.aiAgentSliceConst().movement_row;
        const slots = data.slots.items;
        const leaves = self.leaves.items;
        const out = self.ai_cognition_indices.allocatedSlice();
        for (runs[0..run_count]) |*run| settleCursor(run, leaves, slots, movement_row);
        // One live run is copied. Two or more keep the cell-prefix compare: the next head
        // depends on the last compare, and at most 24 heads are scanned.
        var cursor: usize = 0;
        while (true) {
            var live: usize = 0;
            var best: usize = 0;
            for (runs[0..run_count], 0..) |*run, index| {
                if (run.leaf == think_tree.node_absent) continue;
                if (live == 0 or run.prefix < runs[best].prefix) best = index;
                live += 1;
            }
            if (live == 0) break;
            if (live == 1) {
                cursor = copyThinkRun(out, cursor, &runs[best], leaves, slots, movement_row);
                break;
            }
            std.debug.assert(cursor < out.len);
            out[cursor] = runs[best].ai;
            cursor += 1;
            advanceLeaf(&runs[best], leaves);
            settleCursor(&runs[best], leaves, slots, movement_row);
        }
        self.ai_cognition_indices.items.len = cursor;
        if (comptime runtime_perf_log.enabled) {
            var skips: usize = 0;
            for (0..think_group_count) |group| {
                if (due.isSet(group)) continue;
                const run = self.groupRun(group);
                skips += run.end - run.head;
            }
            self.perf.stagger_skips = skips;
        }
        return self.ai_cognition_indices.items;
    }

    // ---- Simulation-LOD tier policy (threaded variable-output producer) -------

    /// Runs the per-step tier policy and writes the resulting set_simulation_tier
    /// commands into the frame's structural-command stream. Threads the dense scan
    /// into per-range windows of `scope_tier_commands`, then streams each window in
    /// range order via the append protocol so it coexists with any other
    /// structural-command producer. No-op (no stream touch) when nothing changes.
    /// Returns the pass batch.
    pub fn queueTierChanges(
        self: *SimulationScopeSystem,
        data: *const DataSystem,
        visible_region: ?ActiveRegion,
        stream: *RangeOutputStream(StructuralCommand),
        thread_system: *ThreadSystem,
        config: ScopeConfig,
    ) !BatchStats {
        const scope = data.scopeColumnsSliceConst();
        const n = scope.advancing;
        if (n == 0) return .{};

        const selection = thread_system.selectBatchProfile(&self.tier_policy_tuner, .{
            .item_count = n,
            .items_per_range = config.items_per_range,
            .batches_per_participant = config.batches_per_participant,
            .max_worker_threads = config.max_worker_threads,
            .range_alignment_items = scope_range_alignment_items,
            .adaptive = config.adaptive,
        });
        try self.prepareRangeWindows(StructuralCommand, &self.scope_tier_commands, n, selection.range_count);
        var context = TierPolicyContext{
            .scope = scope,
            .region = visible_region,
            .out = self.scope_tier_commands.items,
            .items_per_range = selection.items_per_range,
            .tallies = self.range_tallies.items,
        };
        const batch = thread_system.parallelForWithOptions(n, &context, tierPolicyJob, .{
            .max_worker_threads = selection.worker_threads,
            .range_alignment_items = scope_range_alignment_items,
            .adaptive_tuner = selection.active_tuner,
            .selected_profile = selection.profile,
        });

        const tallies = self.range_tallies.items;
        var total: usize = 0;
        for (tallies) |*slot| total += slot.value.count;
        // No tier crossed a band this step → leave the stream untouched so other
        // structural producers' append protocol is unaffected.
        if (total == 0) return batch;

        const windows = self.scope_tier_commands.items;
        const range_base = try stream.appendRangeCounts(tallies.len);
        for (tallies, 0..) |*slot, range_index| {
            stream.addCount(range_base + range_index, slot.value.count);
        }
        try stream.prefixAppendedRanges(range_base);
        for (tallies, 0..) |*slot, range_index| {
            var writer = stream.rangeWriter(range_base + range_index);
            const window_start = range_index * selection.items_per_range;
            for (windows[window_start..][0..slot.value.count]) |command| writer.write(command);
            writer.finish();
        }
        stream.finishWrite();
        return batch;
    }

    // ---- Shared threading helpers --------------------------------------------

    /// Sizes `out` to `item_count` window slots (range r owns `[r * items_per_range,
    /// ...)`) and resets `range_count` tallies. Main thread, before dispatch. Movement
    /// windows and `range_tallies` follow `reserve`. The AI index lists follow
    /// `reserveAiRows`. Both are required.
    fn prepareRangeWindows(
        self: *SimulationScopeSystem,
        comptime T: type,
        out: *std.array_list.Aligned(T, .fromByteUnits(thread_shared_record_alignment)),
        item_count: usize,
        range_count: usize,
    ) !void {
        try out.ensureTotalCapacity(self.allocator, item_count);
        out.items.len = item_count;
        try self.range_tallies.ensureTotalCapacity(self.allocator, range_count);
        setSlotCount(GatherTally, &self.range_tallies, range_count);
    }
};

const IndexMergeResult = struct {
    any_excluded: bool = false,
    perf: GatherPerf = .{},
};

// ---- Per-range windows and tallies ------------------------------------------

/// Cache-line-aligned output lists: with a 16-item range alignment, every range's
/// window starts on a cache-line boundary for u32 rows, so concurrent range writes
/// never share a line.
const IndexList = std.array_list.Aligned(u32, .fromByteUnits(thread_shared_record_alignment));
const CommandList = std.array_list.Aligned(StructuralCommand, .fromByteUnits(thread_shared_record_alignment));

/// One range's output count and perf counts, written once by the range's job.
const GatherTally = struct {
    count: usize = 0,
    // Movement/collision null decision: set when any scanned row was excluded.
    any_excluded: bool = false,
    perf: GatherPerf = .{},
};

// Kept only with `runtime_perf_log.enabled`. No range writes these. The live stagger and
// out-of-halo counts are run lengths on `Perf`.
const GatherPerf = if (runtime_perf_log.enabled) struct {
    chunk_filtered: usize = 0,
    stagger_skips: usize = 0,
} else struct {};

const GatherTallySlot = PaddedSlot(GatherTally);

/// Compacts the per-range windows of `list` (range r's `count` records at
/// `r * items_per_range`) into one contiguous prefix in range order and sums the
/// tallies. The destination never passes the source (each window starts at or after
/// the running total), so a forward copy is safe, and a step where no range excluded
/// anything copies nothing.
fn compactIndexWindows(list: *IndexList, tallies: []const GatherTallySlot, items_per_range: usize) IndexMergeResult {
    var result: IndexMergeResult = .{};
    var dst: usize = 0;
    for (tallies, 0..) |*slot, range_index| {
        const tally = slot.value;
        if (tally.any_excluded) result.any_excluded = true;
        if (comptime runtime_perf_log.enabled) {
            result.perf.chunk_filtered += tally.perf.chunk_filtered;
            result.perf.stagger_skips += tally.perf.stagger_skips;
        }
        const src = range_index * items_per_range;
        std.debug.assert(dst <= src);
        if (dst != src and tally.count != 0) {
            @memmove(list.items[dst..][0..tally.count], list.items[src..][0..tally.count]);
        }
        dst += tally.count;
    }
    list.items.len = dst;
    return result;
}

// ---- Job contexts and functions ---------------------------------------------

const ChunkChange = struct {
    movement_index: u32,
    old_chunk_x: i32,
    old_chunk_y: i32,
};

const ChunkChangeList = std.array_list.Aligned(ChunkChange, .fromByteUnits(thread_shared_record_alignment));

const DeriveChunksContext = struct {
    position_x: []const f32,
    position_y: []const f32,
    has_visual: []const bool,
    chunk_x: HotI32Slice,
    chunk_y: HotI32Slice,
    grid: SimulationScopeSystem.ChunkGrid,
    changes: []ChunkChange,
    items_per_range: usize,
    tallies: []GatherTallySlot,
};

fn deriveChunkJob(context: *anyopaque, range: ParallelRange, _: WorkerId) void {
    const job: *DeriveChunksContext = @ptrCast(@alignCast(context));
    // Worker ranges own disjoint rows; the chunk columns share the movement-body
    // store length, so a range can never write past them.
    std.debug.assert(range.end <= job.chunk_x.len);
    std.debug.assert(range.end <= job.chunk_y.len);
    const grid = job.grid;
    const chunk_size: i32 = @intCast(@max(grid.chunk_size_tiles, 1));
    const chunk_div = simd.splatInt4(chunk_size);

    var i = range.start;
    while (i < range.end) {
        const count = @min(simd.lane_count, range.end - i);
        // worldPosToCell4 (floor + clamp, matching math.worldPosToCell), then
        // truncating cell/chunk divide. The short tail is this same kernel.
        const px = simd.loadFloat4Lanes(job.position_x[i..], count);
        const py = simd.loadFloat4Lanes(job.position_y[i..], count);
        const tx = simd.worldPosToCell4(px, grid.tile_size, grid.width);
        const ty = simd.worldPosToCell4(py, grid.tile_size, grid.height);
        const cx = simd.divInt4(tx, chunk_div);
        const cy = simd.divInt4(ty, chunk_div);
        const old_x = simd.loadInt4Lanes(job.chunk_x[i..], count);
        const old_y = simd.loadInt4Lanes(job.chunk_y[i..], count);
        const next_x = simd.toIntArray(cx);
        const next_y = simd.toIntArray(cy);
        // The compact reads the column chunk before the lane store.
        var changed = simd.lanesBelow(count) & ~simd.maskBits(simd.equalInt4(old_x, cx) & simd.equalInt4(old_y, cy));
        while (changed != 0) {
            const lane: usize = @ctz(changed);
            changed &= changed - 1;
            recordChunkChange(job, range, i + lane, next_x[lane], next_y[lane]);
        }
        simd.storeInt4Lanes(job.chunk_x[i..], cx, count);
        simd.storeInt4Lanes(job.chunk_y[i..], cy, count);
        i += count;
    }
}

fn chunkCoordFor(grid: SimulationScopeSystem.ChunkGrid, x: f32, y: f32) struct { x: i32, y: i32 } {
    const chunk_size: u32 = @max(grid.chunk_size_tiles, 1);
    const tx = math.worldPosToCell(x, grid.tile_size, grid.width);
    const ty = math.worldPosToCell(y, grid.tile_size, grid.height);
    return .{
        .x = @intCast(tx / chunk_size),
        .y = @intCast(ty / chunk_size),
    };
}

fn drainPendingChunks(self: *SimulationScopeSystem, data: *DataSystem, grid: SimulationScopeSystem.ChunkGrid) !void {
    const pending = data.movement_bodies.pending_chunk_rows.items;
    if (pending.len == 0) return;
    try self.chunk_changes.ensureTotalCapacity(self.allocator, pending.len);
    self.chunk_changes.items.len = pending.len;
    const move = data.movementBodySlice();
    const scope = data.scopeColumnsSlice();
    const bodies = &data.movement_bodies;
    try self.reserveDestScratch(bodies.runs.items.len, pending.len);
    var written: usize = 0;
    for (pending) |row_u| {
        const row: usize = row_u;
        const chunk = chunkCoordFor(grid, move.position_x[row], move.position_y[row]);
        const old_x = scope.chunk_x[row];
        const old_y = scope.chunk_y[row];
        self.chunk_changes.items[written] = .{
            .movement_index = row_u,
            .old_chunk_x = old_x,
            .old_chunk_y = old_y,
        };
        written += 1;
        scope.chunk_x[row] = chunk.x;
        scope.chunk_y[row] = chunk.y;
    }
    self.dest_touched.clearRetainingCapacity();
    for (self.chunk_changes.items[0..written]) |change| {
        const row: usize = change.movement_index;
        if (!move.has_primitive_visual[row]) continue;
        if (change.old_chunk_x == scope.chunk_x[row] and change.old_chunk_y == scope.chunk_y[row]) continue;
        self.countDrawableDest(data, scope.level[row], scope.chunk_x[row], scope.chunk_y[row]) catch |err| {
            self.releaseCountedDrawableRuns(bodies);
            restorePendingChunks(scope, self.chunk_changes.items[0..written]);
            return err;
        };
    }
    var reserved: usize = 0;
    for (self.dest_touched.items) |run_index| {
        const dest = bodies.drawableRunDest(run_index);
        _ = bodies.reserveDrawableSlots(data.allocator, dest.level, dest.chunk_x, dest.chunk_y, self.dest_run_counts.items[run_index]) catch |err| {
            rollbackDrawableDestinations(self, bodies, reserved);
            restorePendingChunks(scope, self.chunk_changes.items[0..written]);
            return err;
        };
        reserved += 1;
    }
    self.clearDestCounts();
    for (self.chunk_changes.items[0..written]) |change| {
        const row: usize = change.movement_index;
        if (!move.has_primitive_visual[row]) continue;
        if (change.old_chunk_x == scope.chunk_x[row] and change.old_chunk_y == scope.chunk_y[row]) continue;
        bodies.relinkReservedDrawable(row, scope.level[row], scope.chunk_x[row], scope.chunk_y[row]);
    }
    bodies.clearPending();
}

fn restorePendingChunks(scope: ScopeColumnsSlice, written: []const ChunkChange) void {
    for (written) |change| {
        scope.chunk_x[change.movement_index] = change.old_chunk_x;
        scope.chunk_y[change.movement_index] = change.old_chunk_y;
    }
}

fn rollbackDrawableDestinations(self: *SimulationScopeSystem, bodies: *MovementBodyStore, reserved: usize) void {
    for (self.dest_touched.items[0..reserved]) |run_index| {
        const dest = bodies.drawableRunDest(run_index);
        bodies.unreserveDrawableSlots(dest.level, dest.chunk_x, dest.chunk_y, self.dest_run_counts.items[run_index], false);
    }
    self.releaseCountedDrawableRuns(bodies);
}

fn restoreChunkColumns(
    chunk_x: []i32,
    chunk_y: []i32,
    changes: []const ChunkChange,
    tallies: []const GatherTallySlot,
    items_per_range: usize,
    range_count: usize,
) void {
    for (tallies[0..range_count], 0..) |*slot, range_index| {
        const src = range_index * items_per_range;
        for (changes[src..][0..slot.value.count]) |change| {
            chunk_x[change.movement_index] = change.old_chunk_x;
            chunk_y[change.movement_index] = change.old_chunk_y;
        }
    }
}

fn recordChunkChange(job: *DeriveChunksContext, range: ParallelRange, index: usize, chunk_x: i32, chunk_y: i32) void {
    const old_x = job.chunk_x[index];
    const old_y = job.chunk_y[index];
    job.chunk_x[index] = chunk_x;
    job.chunk_y[index] = chunk_y;
    if (!job.has_visual[index] or (old_x == chunk_x and old_y == chunk_y)) return;
    const tally = &job.tallies[range.index].value;
    job.changes[range.index * job.items_per_range + tally.count] = .{
        .movement_index = @intCast(index),
        .old_chunk_x = old_x,
        .old_chunk_y = old_y,
    };
    tally.count += 1;
}

/// Writes a set_simulation_tier command into `out` for each non-pinned entity of
/// `[start, end)` whose band differs from its current one. A null region writes
/// `lowest` and does not measure distance. Distance and class stay in one lane
/// kernel through the short tail. Returns the count.
fn scanTierPolicy(
    scope: ConstScopeColumnsSlice,
    region: ?ActiveRegion,
    start: usize,
    end: usize,
    out: []StructuralCommand,
) usize {
    const active = region orelse {
        std.debug.assert(out.len >= end - start);
        var count: usize = 0;
        var row = start;
        while (row < end) : (row += 1) {
            if (scope.always_active[row] or scope.tier[row] == .lowest) continue;
            out[count] = .{ .set_simulation_tier = .{ .entity = scope.entities[row], .tier = .lowest } };
            count += 1;
        }
        return count;
    };
    return scanTierDistance(scope, active, start, end, out);
}

fn scanTierDistance(
    scope: ConstScopeColumnsSlice,
    region: ActiveRegion,
    start: usize,
    end: usize,
    out: []StructuralCommand,
) usize {
    std.debug.assert(out.len >= end - start);
    var written: usize = 0;
    const min_x = simd.splatInt4(region.min.x);
    const min_y = simd.splatInt4(region.min.y);
    const max_x = simd.splatInt4(region.max_exclusive.x - 1);
    const max_y = simd.splatInt4(region.max_exclusive.y - 1);
    const region_level = simd.splatInt4(@intCast(region.level));
    const penalty_per = simd.splatInt4(@intCast(level_distance_chunks));
    const zero = simd.splatInt4(0);
    const cog = simd.splatInt4(@intCast(cognition_halo_chunks));
    const loco = simd.splatInt4(@intCast(locomotion_halo_chunks));
    const kin = simd.splatInt4(@intCast(kinematic_halo_chunks));
    // Backing values: cognition 3, locomotion 2, kinematic 1, lowest 4.
    const class_cognition = simd.splatInt4(@intCast(@backingInt(SimulationTier.cognition)));
    const class_locomotion = simd.splatInt4(@intCast(@backingInt(SimulationTier.locomotion)));
    const class_kinematic = simd.splatInt4(@intCast(@backingInt(SimulationTier.kinematic)));
    const class_lowest = simd.splatInt4(@intCast(@backingInt(SimulationTier.lowest)));

    var i = start;
    while (i < end) {
        const count = @min(simd.lane_count, end - i);
        const cx = simd.loadInt4Lanes(scope.chunk_x[i..], count);
        const cy = simd.loadInt4Lanes(scope.chunk_y[i..], count);
        // Inactive level lanes stay 0. The compact walks only lanesBelow(count).
        var level_lanes = [_]i32{ 0, 0, 0, 0 };
        for (0..count) |lane| level_lanes[lane] = @intCast(scope.level[i + lane]);
        const lv = simd.int4(level_lanes[0], level_lanes[1], level_lanes[2], level_lanes[3]);
        // Chebyshev chunk distance, then the per-level penalty. The short tail is this kernel.
        const dx = simd.maxInt4(simd.maxInt4(simd.subInt4(min_x, cx), simd.subInt4(cx, max_x)), zero);
        const dy = simd.maxInt4(simd.maxInt4(simd.subInt4(min_y, cy), simd.subInt4(cy, max_y)), zero);
        const chebyshev = simd.maxInt4(dx, dy);
        const level_delta = simd.subInt4(lv, region_level);
        const level_abs = simd.maxInt4(level_delta, simd.subInt4(zero, level_delta));
        const distance = simd.maxInt4(chebyshev, simd.mulInt4(level_abs, penalty_per));
        const class = simd.selectInt4(
            simd.greaterThanInt4(distance, kin),
            class_lowest,
            simd.selectInt4(
                simd.greaterThanInt4(distance, loco),
                class_kinematic,
                simd.selectInt4(simd.greaterThanInt4(distance, cog), class_locomotion, class_cognition),
            ),
        );
        const classes = simd.toIntArray(class);
        var live = simd.lanesBelow(count);
        while (live != 0) {
            const lane: usize = @ctz(live);
            live &= live - 1;
            const row = i + lane;
            if (scope.always_active[row]) continue;
            const correct: SimulationTier = @fromBackingInt(@as(u3, @intCast(classes[lane])));
            if (scope.tier[row] != correct) {
                out[written] = .{ .set_simulation_tier = .{ .entity = scope.entities[row], .tier = correct } };
                written += 1;
            }
        }
        i += count;
    }
    return written;
}

const BandMoveSlot = struct {
    cursor: usize = 0,
    count: u32 = 0,
};

const PackWindowCounts = struct {
    moves: u32 = 0,
    stamp_src: u32 = 0,
    perception: u32 = 0,
    memory: u32 = 0,
    affect: u32 = 0,
    perception_only: u32 = 0,
    memory_only: u32 = 0,
};

const PackWindowCountSlot = PaddedSlot(PackWindowCounts);

const CountField = enum { moves, stamp_src, perception, memory, affect, perception_only, memory_only };

fn countField(counts: PackWindowCounts, field: CountField) usize {
    return switch (field) {
        .moves => counts.moves,
        .stamp_src => counts.stamp_src,
        .perception => counts.perception,
        .memory => counts.memory,
        .affect => counts.affect,
        .perception_only => counts.perception_only,
        .memory_only => counts.memory_only,
    };
}

fn compactCounted(list: *IndexList, slots: []const PackWindowCountSlot, items_per_range: usize, field: CountField) void {
    var dst: usize = 0;
    for (slots, 0..) |*slot, range_index| {
        const count = countField(slot.value, field);
        const src = range_index * items_per_range;
        std.debug.assert(dst <= src);
        if (dst != src and count != 0) @memmove(list.items[dst..][0..count], list.items[src..][0..count]);
        dst += count;
    }
    list.items.len = dst;
}

// Each range's one-component run is `range_start + paired`, length `only`. Those runs
// are copied out, the paired front is compacted, and the runs are appended.
fn compactPairedPrefix(
    list: *IndexList,
    slots: []const PackWindowCountSlot,
    items_per_range: usize,
    paired_field: CountField,
    only_field: CountField,
    holes: *IndexList,
) void {
    var only_total: usize = 0;
    for (slots) |*slot| only_total += countField(slot.value, only_field);
    std.debug.assert(holes.capacity >= only_total);
    holes.items.len = only_total;
    var hole_dst: usize = 0;
    for (slots, 0..) |*slot, range_index| {
        const paired = countField(slot.value, paired_field);
        const only = countField(slot.value, only_field);
        if (only == 0) continue;
        const src = range_index * items_per_range + paired;
        @memcpy(holes.items[hole_dst..][0..only], list.items[src..][0..only]);
        hole_dst += only;
    }
    compactCounted(list, slots, items_per_range, paired_field);
    const paired_total = list.items.len;
    std.debug.assert(list.capacity >= paired_total + only_total);
    list.items.len = paired_total + only_total;
    if (only_total != 0) @memcpy(list.items[paired_total..][0..only_total], holes.items[0..only_total]);
}

const ThinkPackSide = struct {
    thread_system: *ThreadSystem,
    config: ScopeConfig,
};

const AiRetieJob = struct {
    data: *DataSystem,
    indices: []const u32,
    items_per_range: usize,
    range_count: usize,
};

fn aiRetieJob(context: *anyopaque, range: ParallelRange, _: WorkerId) void {
    const job: *AiRetieJob = @ptrCast(@alignCast(context));
    assertRangeWindow(range, job.items_per_range, job.range_count, job.indices.len);
    job.data.retieAiIndices(job.indices[range.start..range.end]);
}

const StampSrcSort = banded_sort.BandedSort(u32, stampSrcKey);

fn stampSrcKey(source: u32) u32 {
    return source;
}

fn stampSourceBefore(range_start: u32, source: u32) bool {
    return source < range_start;
}

const StampWriteJob = struct {
    stamp_src: []const u32,
    stamp: []u32,
    stamp_id: u32,
    prefix: u32,
    items_per_range: usize,
    range_count: usize,
};

fn stampWriteJob(context: *anyopaque, range: ParallelRange, _: WorkerId) void {
    const job: *StampWriteJob = @ptrCast(@alignCast(context));
    std.debug.assert(range.index < job.range_count);
    std.debug.assert(range.start == range.index * job.items_per_range);
    std.debug.assert(range.start <= range.end);
    std.debug.assert(range.end <= job.prefix);
    std.debug.assert(job.prefix <= job.stamp.len);
    const range_start: u32 = @intCast(range.start);
    const range_end: u32 = @intCast(range.end);
    var i = std.sort.partitionPoint(u32, job.stamp_src, range_start, stampSourceBefore);
    while (i < job.stamp_src.len and job.stamp_src[i] < range_end) : (i += 1) {
        const source = job.stamp_src[i];
        std.debug.assert(source >= range_start);
        job.stamp[source] = job.stamp_id;
    }
}

const ThinkHoleJob = struct {
    dest: []const u32,
    source: []const u32,
    stamp: []const u32,
    stamp_id: u32,
    prefix: u32,
    holes: []u32,
    outside: []u32,
    counts: []PackWindowCountSlot,
    items_per_range: usize,
};

fn thinkHoleJob(context: *anyopaque, range: ParallelRange, _: WorkerId) void {
    const job: *ThinkHoleJob = @ptrCast(@alignCast(context));
    assertRangeWindow(range, job.items_per_range, job.counts.len, job.dest.len);
    std.debug.assert(range.end <= job.source.len and range.end <= job.holes.len and range.end <= job.outside.len);
    var holes: u32 = 0;
    var outside: u32 = 0;
    const base = range.start;
    for (range.start..range.end) |i| {
        const dest = job.dest[i];
        const source = job.source[i];
        if (source >= job.prefix) {
            job.outside[base + outside] = source;
            outside += 1;
        }
        std.debug.assert(dest < job.stamp.len);
        // `moves` is the hole count and `perception` the outside count.
        if (job.stamp[dest] != job.stamp_id) {
            job.holes[base + holes] = dest;
            holes += 1;
        }
    }
    job.counts[range.index].value = .{ .moves = holes, .perception = outside };
}

const OptionalRetieJob = struct {
    data: *DataSystem,
    column: DataSystem.PackedColumn,
    indices: []const u32,
    items_per_range: usize,
    range_count: usize,
};

fn optionalRetieJob(context: *anyopaque, range: ParallelRange, _: WorkerId) void {
    const job: *OptionalRetieJob = @ptrCast(@alignCast(context));
    assertRangeWindow(range, job.items_per_range, job.range_count, job.indices.len);
    job.data.retiePackedIndices(job.column, job.indices[range.start..range.end]);
}

const ThinkRun = struct { head: u32, end: u32 };

const thinking_tiers = blk: {
    var count: usize = 0;
    for (std.meta.tags(SimulationTier)) |tier| {
        if (tier.allowsCognition()) count += 1;
    }
    var tiers: [count]SimulationTier = undefined;
    var index: usize = 0;
    for (std.meta.tags(SimulationTier)) |tier| {
        if (!tier.allowsCognition()) continue;
        tiers[index] = tier;
        index += 1;
    }
    break :blk tiers;
};

const chunk_key_mask: u32 = 0x0fff_ffff;

const LeafCursor = struct {
    leaf: u32 = think_tree.node_absent,
    slot: u8 = 0,
    ai: u32 = 0,
    prefix: u128 = 0,
};

fn leafCursor(group: ThinkGroup) LeafCursor {
    if (group.count == 0 or group.head == think_tree.node_absent) return .{};
    return .{ .leaf = group.head };
}

fn leafKey(leaves: []const think_tree.ThinkLeaf, cursor: LeafCursor) u128 {
    return leaves[cursor.leaf].keys[cursor.slot];
}

fn advanceLeaf(cursor: *LeafCursor, leaves: []const think_tree.ThinkLeaf) void {
    const node = &leaves[cursor.leaf];
    if (cursor.slot + 1 < node.len) {
        cursor.slot += 1;
        return;
    }
    cursor.leaf = node.next;
    cursor.slot = 0;
}

fn aiRowOf(slots: anytype, key: u128) ?u32 {
    const index: usize = think_tree.entityOf(key);
    if (index >= slots.len or !slots[index].alive) return null;
    return slots[index].ai_agent_index;
}

fn settleCursor(cursor: *LeafCursor, leaves: []const think_tree.ThinkLeaf, slots: anytype, movement_row: []const u32) void {
    while (cursor.leaf != think_tree.node_absent) {
        const key = leafKey(leaves, cursor.*);
        const ai = aiRowOf(slots, key) orelse {
            advanceLeaf(cursor, leaves);
            continue;
        };
        if (movement_row[ai] == no_component_row) {
            advanceLeaf(cursor, leaves);
            continue;
        }
        cursor.ai = ai;
        cursor.prefix = thinkCellPrefix(key);
        return;
    }
}

fn ownedEdits(starts: *const [think_group_count + 1]u32, range_start: usize, range_end: usize) u32 {
    var group = std.sort.partitionPoint(u32, starts[0..think_group_count], range_start, groupStartBefore);
    var count: u32 = 0;
    while (group < think_group_count and starts[group] < range_end) : (group += 1) {
        count += starts[group + 1] - starts[group];
    }
    return count;
}

fn groupStartBefore(range_start: usize, group_start: u32) bool {
    return group_start < range_start;
}

fn keyPosLine(entity: u32) u32 {
    return entity / @as(u32, @intCast(key_pos_line));
}

fn editOrderLess(edits: []const ThinkEdit, lhs: u32, rhs: u32) bool {
    if (edits[lhs].entity != edits[rhs].entity) return edits[lhs].entity < edits[rhs].entity;
    return edits[lhs].kind == .delete and edits[rhs].kind == .insert;
}

const ThinkKeyPosJob = struct {
    order: []const u32,
    edits: []const ThinkEdit,
    windows: []u32,
    spans: []const KeyPosSpan,
    positions: []ThinkKeyPos,
    range_count: usize,
};

fn thinkKeyPosJob(context: *anyopaque, range: ParallelRange, _: WorkerId) void {
    const job: *ThinkKeyPosJob = @ptrCast(@alignCast(context));
    std.debug.assert(range.index < job.range_count);
    std.debug.assert(range.end <= job.order.len);
    const span = job.spans[range.index];
    if (span.len == 0) return;
    const window = job.windows[span.window..][0..span.len];
    @memcpy(window, job.order[span.src..][0..span.len]);
    pdqSort(u32, window, job.edits, editOrderLess);
    for (window) |edit_index| {
        const edit = job.edits[edit_index];
        std.debug.assert(edit.entity >= span.entity_lo and edit.entity < span.entity_hi);
        std.debug.assert(edit.entity < job.positions.len);
        job.positions[edit.entity] = if (edit.kind == .delete)
            .{}
        else
            .{ .leaf = edit.leaf, .slot = edit.slot };
    }
}

fn packThinkKey(always_active: bool, tier: SimulationTier, phase: u8, level: u16, chunk_x: u32, chunk_y: u32, local_x: u32, local_y: u32, faction: u32, entity: u32) u128 {
    const aa: u128 = if (always_active) 0 else 1;
    const band: u128 = if (always_active) 0 else @as(u128, @intCast(@backingInt(tier)));
    const residue: u128 = if (always_active) 0 else phase;
    if (!always_active) std.debug.assert(phase < band_residue_n);
    std.debug.assert(local_x < 64 and local_y < 64);
    std.debug.assert(faction < 4);
    // Below the group bits the order matches the spatial index key: level, chunk_y,
    // chunk_x, faction, local_y, local_x, entity.
    return (aa << 127) | (band << 124) | (residue << 118) |
        (@as(u128, level) << 102) | (@as(u128, chunk_y & chunk_key_mask) << 74) | (@as(u128, chunk_x & chunk_key_mask) << 46) |
        (@as(u128, faction) << 44) | (@as(u128, local_y) << 38) | (@as(u128, local_x) << 32) | entity;
}

// One live run. Walks the group's remaining leaves. No cell-prefix load.
fn copyThinkRun(
    out: []u32,
    cursor: usize,
    run: *LeafCursor,
    leaves: []const think_tree.ThinkLeaf,
    slots: anytype,
    movement_row: []const u32,
) usize {
    var dst = cursor;
    while (run.leaf != think_tree.node_absent) {
        const ai = aiRowOf(slots, leafKey(leaves, run.*)) orelse {
            advanceLeaf(run, leaves);
            continue;
        };
        if (movement_row[ai] == no_component_row) {
            advanceLeaf(run, leaves);
            continue;
        }
        std.debug.assert(dst < out.len);
        out[dst] = ai;
        dst += 1;
        advanceLeaf(run, leaves);
    }
    return dst;
}

// Bits 0..117: entity through level. Not the group bits. Entity breaks a cell tie
// in the index's slot order.
const think_cell_prefix_mask: u128 = (@as(u128, 1) << 118) - 1;

fn thinkCellPrefix(key: u128) u128 {
    return key & think_cell_prefix_mask;
}

fn cellParts(grid: SimulationScopeSystem.ThinkCellGrid, x: f32, y: f32) struct { chunk_x: u32, chunk_y: u32, local_x: u32, local_y: u32 } {
    const cx = math.worldPosToCell(x, grid.cell_size, grid.cells_x);
    const cy = math.worldPosToCell(y, grid.cell_size, grid.cells_y);
    const per = if (grid.cells_per_chunk == 0) 1 else grid.cells_per_chunk;
    return .{ .chunk_x = cx / per, .chunk_y = cy / per, .local_x = cx % per, .local_y = cy % per };
}

fn thinkKeyAt(agents: ConstAiAgentSlice, movement: ConstMovementBodySlice, scope: ConstScopeColumnsSlice, grid: SimulationScopeSystem.ThinkCellGrid, row: usize) u128 {
    const linked = agents.movement_row[row];
    const tier = if (linked == no_component_row) agents.tier[row] else scope.tier[linked];
    const always_active = if (linked == no_component_row) agents.always_active[row] else scope.always_active[linked];
    const phase = if (linked == no_component_row) agents.stagger_phase[row] else scope.stagger_phase[linked];
    const level = if (linked == no_component_row) agents.level[row] else scope.level[linked];
    const previous_x = if (linked == no_component_row) agents.previous_x[row] else movement.previous_x[linked];
    const previous_y = if (linked == no_component_row) agents.previous_y[row] else movement.previous_y[linked];
    const cell = cellParts(grid, previous_x, previous_y);
    return packThinkKey(always_active, tier, phase, level, cell.chunk_x, cell.chunk_y, cell.local_x, cell.local_y, @intCast(@backingInt(agents.faction[row])), agents.entities[row].index);
}

const ThinkPlaceJob = struct {
    items: []const PlaceItem,
    notes: []PlaceNote,
    counts: []PaddedSlot(PlaceCount),
    positions: []const ThinkKeyPos,
    leaves: []const think_tree.ThinkLeaf,
    agents: ConstAiAgentSlice,
    movement: ConstMovementBodySlice,
    scope: ConstScopeColumnsSlice,
    grid: SimulationScopeSystem.ThinkCellGrid,
    items_per_range: usize,
    range_count: usize,
};

fn thinkPlaceJob(context: *anyopaque, range: ParallelRange, _: WorkerId) void {
    const job: *ThinkPlaceJob = @ptrCast(@alignCast(context));
    std.debug.assert(range.index < job.range_count);
    std.debug.assert(range.start == range.index * job.items_per_range);
    std.debug.assert(range.start <= range.end and range.end <= job.items.len and range.end <= job.notes.len);
    var count: u32 = 0;
    for (range.start..range.end) |index| {
        const item = job.items[index];
        const entity: usize = @intCast(item.entity.index);
        std.debug.assert(entity < job.positions.len);
        const new_key = thinkKeyAt(job.agents, job.movement, job.scope, job.grid, item.ai_row);
        const pos = job.positions[entity];
        if (pos.leaf == think_tree.node_absent) {
            job.notes[range.start + count] = .{ .entity = item.entity.index, .new_key = new_key, .has_new = true };
            count += 1;
            continue;
        }
        std.debug.assert(pos.leaf < job.leaves.len and pos.slot < job.leaves[pos.leaf].len);
        const old_key = job.leaves[pos.leaf].keys[pos.slot];
        std.debug.assert(think_tree.entityOf(old_key) == item.entity.index);
        if (old_key == new_key) continue;
        job.notes[range.start + count] = .{
            .entity = item.entity.index,
            .old_key = old_key,
            .new_key = new_key,
            .has_old = true,
            .has_new = true,
        };
        count += 1;
    }
    job.counts[range.index].value = .{ .n = count };
}

const ThinkSpliceJob = struct {
    edits: []ThinkEdit,
    starts: *const [think_group_count + 1]u32,
    groups: *[think_group_count]ThinkGroup,
    leaves: []think_tree.ThinkLeaf,
    branches: []think_tree.ThinkBranch,
    positions: []ThinkKeyPos,
    ranges: []RangeNodes,
    leaf_assign: []const u32,
    branch_assign: []const u32,
    touched: []u32,
    freed_leaves: []u32,
    freed_branches: []u32,
    records: []ThinkEdit,
    range_count: usize,
    touch_epoch: u32,
    dense: bool,
};

fn thinkSpliceJob(context: *anyopaque, range: ParallelRange, _: WorkerId) void {
    const job: *ThinkSpliceJob = @ptrCast(@alignCast(context));
    std.debug.assert(range.index < job.range_count);
    std.debug.assert(range.end <= job.edits.len);
    const nodes = &job.ranges[range.index];
    var pools = think_tree.TreePools{ .leaves = job.leaves, .branches = job.branches };
    var grant = think_tree.NodeGrant{
        .leaf_ids = job.leaf_assign[nodes.leaf_begin..][0..nodes.leaf_span],
        .branch_ids = job.branch_assign[nodes.branch_begin..][0..nodes.branch_span],
        .leaf_cursor = &nodes.leaf_cursor,
        .branch_cursor = &nodes.branch_cursor,
        .freed_leaves = job.freed_leaves[nodes.freed_leaf_begin..][0..nodes.leaf_span],
        .freed_leaf_count = &nodes.freed_leaves,
        .freed_branches = job.freed_branches[nodes.freed_branch_begin..][0..nodes.branch_span],
        .freed_branch_count = &nodes.freed_branches,
        .touched = job.touched[nodes.touched_begin..][0..nodes.touched_span],
        .touched_count = &nodes.touched,
        .touch_epoch = job.touch_epoch,
    };
    var group = std.sort.partitionPoint(u32, job.starts[0..think_group_count], range.start, groupStartBefore);
    while (group < think_group_count and job.starts[group] < range.end) : (group += 1) {
        const start: usize = job.starts[group];
        const end: usize = job.starts[group + 1];
        if (start == end) continue;
        nodes.touched = 0;
        for (job.edits[start..end]) |*edit| {
            if (edit.kind == .delete) {
                think_tree.deleteKey(&pools, &job.groups[group], edit.key, &grant);
                if (!job.dense and edit.publish) job.positions[edit.entity] = .{};
            } else {
                think_tree.insertKey(&pools, &job.groups[group], edit.key, &grant);
            }
        }
        recordTouched(job, nodes, start, end);
    }
}

fn pushKeyPos(job: *ThinkSpliceJob, nodes: *RangeNodes, record: ThinkEdit) void {
    std.debug.assert(nodes.record_cursor < nodes.record_span);
    const index = @as(usize, nodes.record_begin) + nodes.record_cursor;
    job.records[index] = record;
    nodes.record_cursor += 1;
}

fn minFanoutSpine(keys: usize) usize {
    // Branch nodes one insert can allocate on a min-fanout right spine, including a new root.
    if (keys <= think_tree.leaf_min) return 1;
    var levels: usize = 2;
    var reach: usize = think_tree.leaf_min * 2;
    while (reach < keys) {
        levels += 1;
        const fanout: usize = think_tree.branch_min;
        if (reach > std.math.maxInt(usize) / fanout) break;
        reach *= fanout;
    }
    return levels;
}

fn recordTouched(job: *ThinkSpliceJob, nodes: *RangeNodes, start: usize, end: usize) void {
    if (job.dense) {
        for (job.edits[start..end]) |edit| {
            if (edit.kind != .delete or !edit.publish) continue;
            pushKeyPos(job, nodes, .{
                .key = edit.key,
                .entity = edit.entity,
                .group = edit.group,
                .kind = .delete,
                .publish = true,
            });
        }
    }
    var index: u32 = 0;
    while (index < nodes.touched) : (index += 1) {
        const leaf_id = job.touched[nodes.touched_begin + index];
        const leaf = &job.leaves[leaf_id];
        if (!leaf.live) continue;
        var slot: usize = 0;
        while (slot < leaf.len) : (slot += 1) {
            const key = leaf.keys[slot];
            const entity = think_tree.entityOf(key);
            std.debug.assert(entity < job.positions.len);
            if (!job.dense) {
                job.positions[entity] = .{ .leaf = leaf_id, .slot = @intCast(slot) };
                continue;
            }
            pushKeyPos(job, nodes, .{
                .key = key,
                .entity = entity,
                .group = think_tree.groupOf(key),
                .kind = .insert,
                .publish = true,
                .leaf = leaf_id,
                .slot = @intCast(slot),
            });
        }
    }
}

const ThinkPackJob = struct {
    agents: *@import("../data_system/agents.zig").AiAgentStore,
    perm: []u32,
    items_per_range: usize,
    prefix: u32,
    move_dest: []u32,
    move_source: []u32,
    stamp_src: []u32,
    perception: []u32,
    memory: []u32,
    affect: []u32,
    counts: []PackWindowCountSlot,
    previous_x: []const f32 = &.{},
    previous_y: []const f32 = &.{},
    velocity_x: []const f32 = &.{},
    velocity_y: []const f32 = &.{},
};

fn thinkPackJob(context: *anyopaque, range: ParallelRange, _: WorkerId) void {
    const job: *ThinkPackJob = @ptrCast(@alignCast(context));
    assertRangeWindow(range, job.items_per_range, job.counts.len, job.perm.len);
    std.debug.assert(range.end <= job.move_dest.len and range.end <= job.move_source.len);
    std.debug.assert(range.end <= job.stamp_src.len);
    std.debug.assert(range.end <= job.perception.len and range.end <= job.memory.len and range.end <= job.affect.len);
    job.agents.writeOrderImage(range.start, range.end, job.perm);
    const image = job.agents.order_image.slice();
    const perception_row = image.items(.perception_row);
    const memory_row = image.items(.memory_row);
    const affect_row = image.items(.affect_row);
    const image_previous_x = image.items(.previous_x);
    const image_previous_y = image.items(.previous_y);
    const image_velocity_x = image.items(.velocity_x);
    const image_velocity_y = image.items(.velocity_y);
    const image_movement = image.items(.movement_row);
    std.debug.assert(range.end <= perception_row.len and range.end <= memory_row.len and range.end <= affect_row.len);
    const base = range.start;
    var moves: u32 = 0;
    var stamp_n: u32 = 0;
    var paired: u32 = 0;
    var perception_only: u32 = 0;
    var memory_only: u32 = 0;
    var affect: u32 = 0;
    // The write slot is the running count.
    for (range.start..range.end) |k| {
        const at: u32 = @intCast(k);
        const source = job.perm[k];
        if (source != at) {
            job.move_dest[base + moves] = at;
            job.move_source[base + moves] = source;
            moves += 1;
            if (source < job.prefix) {
                job.stamp_src[base + stamp_n] = source;
                stamp_n += 1;
            }
        }
        const perception = perception_row[k];
        const memory = memory_row[k];
        const affect_id = affect_row[k];
        const has_perception = perception != no_component_row;
        const has_memory = memory != no_component_row;
        if (has_perception and has_memory) {
            paired += 1;
        } else if (has_perception) {
            perception_only += 1;
        } else if (has_memory) {
            memory_only += 1;
        }
        if (affect_id != no_component_row) {
            job.affect[base + affect] = affect_id;
            affect += 1;
        }
        const linked = image_movement[k];
        if (linked != no_component_row) {
            image_previous_x[k] = job.previous_x[linked];
            image_previous_y[k] = job.previous_y[linked];
            image_velocity_x[k] = job.velocity_x[linked];
            image_velocity_y[k] = job.velocity_y[linked];
        }
    }
    // Paired rows, then this range's one-component rows. Both runs are cognition order.
    const span: u32 = @intCast(range.end - range.start);
    std.debug.assert(paired + perception_only <= span);
    std.debug.assert(paired + memory_only <= span);
    var paired_at: u32 = 0;
    var perception_only_at: u32 = 0;
    var memory_only_at: u32 = 0;
    for (range.start..range.end) |k| {
        const perception = perception_row[k];
        const memory = memory_row[k];
        const has_perception = perception != no_component_row;
        const has_memory = memory != no_component_row;
        if (has_perception and has_memory) {
            job.perception[base + paired_at] = perception;
            job.memory[base + paired_at] = memory;
            paired_at += 1;
        } else if (has_perception) {
            job.perception[base + paired + perception_only_at] = perception;
            perception_only_at += 1;
        } else if (has_memory) {
            job.memory[base + paired + memory_only_at] = memory;
            memory_only_at += 1;
        }
        job.perm[k] = @intCast(k);
    }
    job.counts[range.index].value = .{
        .moves = moves,
        .stamp_src = stamp_n,
        .perception = paired,
        .memory = paired,
        .affect = affect,
        .perception_only = perception_only,
        .memory_only = memory_only,
    };
}

const ThinkScatterJob = struct {
    agents: *@import("../data_system/agents.zig").AiAgentStore,
    dest_index: []const u32,
    src_index: []const u32,
    items_per_range: usize,
};

fn thinkScatterJob(context: *anyopaque, range: ParallelRange, _: WorkerId) void {
    const job: *ThinkScatterJob = @ptrCast(@alignCast(context));
    std.debug.assert(range.start == range.index * job.items_per_range);
    std.debug.assert(range.start <= range.end and range.end <= job.dest_index.len and range.end <= job.src_index.len);
    job.agents.scatterRows(range.start, range.end, job.dest_index, job.src_index, u32Index, u32Index);
}

const ThinkApplyJob = struct {
    agents: *@import("../data_system/agents.zig").AiAgentStore,
    items_per_range: usize,
};

fn thinkApplyJob(context: *anyopaque, range: ParallelRange, _: WorkerId) void {
    const job: *ThinkApplyJob = @ptrCast(@alignCast(context));
    std.debug.assert(range.start == range.index * job.items_per_range);
    std.debug.assert(range.end <= job.agents.len());
    job.agents.copyOrderToRows(range.start, range.end);
}

const OptionalPackMode = enum { to_image, scatter, from_image };

const OptionalPackJob = struct {
    data: *DataSystem,
    column: DataSystem.PackedColumn,
    mode: OptionalPackMode,
    perm: []const u32 = &.{},
    holes: []const u32 = &.{},
    outside: []const u32 = &.{},
    items_per_range: usize,
    prefix: u32 = 0,
    move_dest: []u32 = &.{},
    move_source: []u32 = &.{},
    stamp_src: []u32 = &.{},
    counts: []PackWindowCountSlot = &.{},
};

fn optionalPackJob(context: *anyopaque, range: ParallelRange, _: WorkerId) void {
    const job: *OptionalPackJob = @ptrCast(@alignCast(context));
    std.debug.assert(range.start == range.index * job.items_per_range);
    std.debug.assert(range.start <= range.end);
    switch (job.mode) {
        .to_image => {
            assertRangeWindow(range, job.items_per_range, job.counts.len, job.perm.len);
            std.debug.assert(range.end <= job.move_dest.len and range.end <= job.move_source.len);
            std.debug.assert(range.end <= job.stamp_src.len);
            switch (job.column) {
                .perception => job.data.ai_perceptions.copyToPack(range.start, range.end, job.perm),
                .memory => job.data.ai_memories.copyToPack(range.start, range.end, job.perm),
                .affect => job.data.ai_affects.copyToPack(range.start, range.end, job.perm),
            }
            const base = range.start;
            var moves: u32 = 0;
            var stamp_n: u32 = 0;
            for (range.start..range.end) |k| {
                const at: u32 = @intCast(k);
                const source = job.perm[k];
                if (source != at) {
                    job.move_dest[base + moves] = at;
                    job.move_source[base + moves] = source;
                    moves += 1;
                    if (source < job.prefix) {
                        job.stamp_src[base + stamp_n] = source;
                        stamp_n += 1;
                    }
                }
            }
            job.counts[range.index].value = .{ .moves = moves, .stamp_src = stamp_n };
        },
        .scatter => {
            std.debug.assert(range.end <= job.holes.len and range.end <= job.outside.len);
            switch (job.column) {
                .perception => job.data.ai_perceptions.scatterRows(range.start, range.end, job.outside, job.holes, u32Index, u32Index),
                .memory => job.data.ai_memories.scatterRows(range.start, range.end, job.outside, job.holes, u32Index, u32Index),
                .affect => job.data.ai_affects.scatterRows(range.start, range.end, job.outside, job.holes, u32Index, u32Index),
            }
        },
        .from_image => switch (job.column) {
            .perception => job.data.ai_perceptions.copyPackToRows(range.start, range.end),
            .memory => job.data.ai_memories.copyPackToRows(range.start, range.end),
            .affect => job.data.ai_affects.copyPackToRows(range.start, range.end),
        },
    }
}

const u32Index = @import("../data_system/types.zig").u32Index;

const ThinkCopy = struct {
    rounds: *RoundDispatch,
    items_per_range: usize,

    fn dispatch(self: *ThinkCopy, item_count: usize, context: *anyopaque, job_fn: JobFn) usize {
        if (item_count == 0) return 0;
        var dispatched: usize = 0;
        self.rounds.run(item_count, context, &dispatched, job_fn);
        return dispatched;
    }
};

/// Asserts the reserve-before-dispatch invariant shared by every window job: the
/// range index is within the dispatched tally count, the range is the window the
/// main-thread compaction expects, and it stays inside the output buffer.
fn assertRangeWindow(range: ParallelRange, items_per_range: usize, tally_count: usize, out_len: usize) void {
    std.debug.assert(range.index < tally_count);
    std.debug.assert(range.start <= range.end);
    std.debug.assert(range.start == range.index * items_per_range);
    std.debug.assert(range.end <= out_len);
}

const AiGatherContext = struct {
    item_count: usize,
    /// Item-count output; range r writes only its own `[range.start, range.end)` window.
    out: []u32,
    items_per_range: usize,
    tallies: []GatherTallySlot,
};

fn aiGatherJob(context: *anyopaque, range: ParallelRange, _: WorkerId) void {
    const job: *AiGatherContext = @ptrCast(@alignCast(context));
    assertRangeWindow(range, job.items_per_range, job.tallies.len, job.out.len);
    std.debug.assert(range.end <= job.item_count);
    const window = job.out[range.start..range.end];
    var tally: GatherTally = .{};
    for (range.start..range.end) |i| {
        window[tally.count] = @intCast(i);
        tally.count += 1;
    }
    job.tallies[range.index].value = tally;
}

const TierPolicyContext = struct {
    scope: ConstScopeColumnsSlice,
    region: ?ActiveRegion,
    /// Item-count output; range r writes only its own `[range.start, range.end)` window.
    out: []StructuralCommand,
    items_per_range: usize,
    tallies: []GatherTallySlot,
};

fn tierPolicyJob(context: *anyopaque, range: ParallelRange, _: WorkerId) void {
    const job: *TierPolicyContext = @ptrCast(@alignCast(context));
    assertRangeWindow(range, job.items_per_range, job.tallies.len, job.out.len);
    const count = scanTierPolicy(job.scope, job.region, range.start, range.end, job.out[range.start..range.end]);
    job.tallies[range.index].value = .{ .count = count };
}

// ---- Tests ------------------------------------------------------------------

const SpatialIndexSystem = @import("spatial_index.zig").SpatialIndexSystem;
const testHaloIndex = @import("spatial_index_test_support.zig").testHaloIndex;

// A thread system with no workers: every pass runs its production path inline as one
// range and records no tuner sample.
fn inlineThreads() !ThreadSystem {
    return ThreadSystem.init(std.testing.allocator, std.testing.io, .{ .max_worker_threads = 0 });
}

fn testThinkGrid() SimulationScopeSystem.ThinkCellGrid {
    return .{ .cell_size = 32, .cells_x = 4096, .cells_y = 4096, .cells_per_chunk = 8 };
}

// Drop growCapacity slack so a later collect uses the logical think_keys reserve.
fn dropThinkKeysRounding(sys: *SimulationScopeSystem, allocator: std.mem.Allocator, ai_rows: usize) !void {
    const limit = SimulationScopeSystem.thinkKeysCollectBound(ai_rows);
    sys.think_keys.clearRetainingCapacity();
    if (sys.think_keys.capacity < limit) return;
    sys.think_keys.deinit(allocator);
    sys.think_keys = .empty;
    try sys.think_keys.ensureTotalCapacityPrecise(allocator, limit);
}

fn fillThreadedGatherFixture(data: *DataSystem, population: usize) !void {
    for (0..population) |index| {
        const e = try data.createEntity();
        try data.setMovementBody(e, .{ .position = .{ .x = @floatFromInt(index), .y = 0 }, .previous_position = .{ .x = @floatFromInt(index), .y = 0 } });
        try data.setCollisionBounds(e, .{ .size = .{ .x = 8, .y = 8 } });
        try data.setAiAgent(e, .{ .active_behavior = if (index % 2 == 0) .pursue else .wander });
        try data.setWorldLevel(e, @intCast(index % 5));
        try data.setSimulationMetadata(e, .{ .tier = @fromBackingInt(@intCast(index % 4)), .chunk = .{ .x = @intCast(index % 20), .y = 0 }, .level = @intCast(index % 5), .stagger_phase = 0 });
    }
}

fn gatherAiInline(sys: *SimulationScopeSystem, data: *DataSystem, region: ?ActiveRegion) !AiPopulationGatherResult {
    var threads = try inlineThreads();
    defer threads.deinit();
    try sys.orderThinkPhases(data, region, testThinkGrid(), &threads, .{});
    return sys.gatherAiPopulations(data, region, &threads, .{});
}

fn gatherCollisionInline(sys: *SimulationScopeSystem, data: *const DataSystem) !?[]const u32 {
    var threads = try inlineThreads();
    defer threads.deinit();
    return (try sys.gatherCollisionBoundsIndices(data, &threads, .{})).indices;
}

fn queueTierChangesInline(sys: *SimulationScopeSystem, data: *const DataSystem, visible_region: ?ActiveRegion, stream: *RangeOutputStream(StructuralCommand)) !void {
    var threads = try inlineThreads();
    defer threads.deinit();
    _ = try sys.queueTierChanges(data, visible_region, stream, &threads, .{});
}

// The ordered system's think set at `stagger_step`.
fn testThinkSet(sys: *SimulationScopeSystem, data: *const DataSystem, stagger_step: u8, apply_stagger: bool) ![]const u32 {
    try sys.reserveAiRows(data.ai_agents.len());
    _ = apply_stagger;
    return sys.mergeThinkSet(data, stagger_step);
}

const IndexGeometry = @import("spatial_index.zig").IndexGeometry;
const cellGrid = @import("spatial_index.zig").cellGrid;
const buildInline = @import("spatial_index_test_support.zig").buildInline;

// Tile 32, chunk 8, cell 32: eight cells per chunk, the grid `orderThinkPhases` tests use.
fn thinkIndexGeometry() IndexGeometry {
    // `cells_x` 4096 matches `testThinkGrid`: 512 chunks of 8 cells.
    return .{
        .tile_size = 32,
        .chunk_size_tiles = 8,
        .chunks_x = 512,
        .chunks_y = 512,
        .level_count = 2,
    };
}

fn thinkOrderGrid() SimulationScopeSystem.ThinkCellGrid {
    const geometry = thinkIndexGeometry();
    const grid = cellGrid(geometry, 32);
    const per_chunk: u32 = if (geometry.chunks_x == 0) 1 else @max(grid.cells_x / geometry.chunks_x, 1);
    return .{
        .cell_size = grid.cell_size,
        .cells_x = grid.cells_x,
        .cells_y = grid.cells_y,
        .cells_per_chunk = per_chunk,
    };
}

fn thinkHaloIndex(data: *const DataSystem, halo: ?[]const u32) !SpatialIndexSystem {
    var system = SpatialIndexSystem.init(std.testing.allocator);
    errdefer system.deinit();
    _ = try buildInline(&system, data, .{ .entities = data.aiAgentSliceConst().entities, .rows = halo }, thinkIndexGeometry(), .{});
    return system;
}

fn appendPhaseWalk(view: SpatialIndexView, data: *const DataSystem, step: u32, out: *std.ArrayList(u32), allocator: std.mem.Allocator) !void {
    out.clearRetainingCapacity();
    const agents = data.aiAgentSliceConst();
    var span = view.cellMajorSpan(0, view.entryCount());
    while (span.next(&view)) |run| {
        for (view.population_row[run.start..run.end]) |ai_index| {
            const row: usize = ai_index;
            if (agents.movement_row[row] == no_component_row) continue;
            if (!thinksThisStep(agents.tier[row], agents.always_active[row], agents.stagger_phase[row], step)) continue;
            try out.append(allocator, ai_index);
        }
    }
}

const CellPrefixOrder = struct {
    agents: ConstAiAgentSlice,
    movement: ConstMovementBodySlice,
    scope: ConstScopeColumnsSlice,
    grid: SimulationScopeSystem.ThinkCellGrid,

    fn lessThan(self: CellPrefixOrder, lhs: u32, rhs: u32) bool {
        const left = thinkCellPrefix(thinkKeyAt(self.agents, self.movement, self.scope, self.grid, lhs));
        const right = thinkCellPrefix(thinkKeyAt(self.agents, self.movement, self.scope, self.grid, rhs));
        return left < right;
    }
};

fn expectMergedThinkSet(sys: *SimulationScopeSystem, data: *const DataSystem, halo: []const u32, stagger_step: u8, apply_stagger: bool) !void {
    _ = apply_stagger;
    // `reserveAiRows` can move `ai_population_indices`, which is where `halo` often points.
    const halo_rows = try std.testing.allocator.dupe(u32, halo);
    defer std.testing.allocator.free(halo_rows);
    try sys.reserveAiRows(data.ai_agents.len());
    var index = try thinkHaloIndex(data, halo_rows);
    defer index.deinit();
    var expected: std.ArrayList(u32) = .empty;
    defer expected.deinit(std.testing.allocator);
    try appendPhaseWalk(index.view(), data, stagger_step, &expected, std.testing.allocator);
    // The walk is the due set. Its order is the cell prefix.
    const order = CellPrefixOrder{
        .agents = data.aiAgentSliceConst(),
        .movement = data.movementBodySliceConst(),
        .scope = data.scopeColumnsSliceConst(),
        .grid = testThinkGrid(),
    };
    std.mem.sort(u32, expected.items, order, CellPrefixOrder.lessThan);
    try std.testing.expectEqualSlices(u32, expected.items, sys.mergeThinkSet(data, stagger_step));
}

const data_test_support = @import("../data_system/test_support.zig");

test "SimulationScopeSystem AI gather filters halo and stagger" {
    const allocator = std.testing.allocator;
    var data = DataSystem.init(allocator);
    defer data.deinit();

    // Inside halo, phase 0
    const inside = try data.createEntity();
    try data.setMovementBody(inside, .{});
    try data.setAiAgent(inside, .{});
    try data.setSimulationMetadata(inside, .{
        .tier = .cognition,
        .chunk = .{ .x = 1, .y = 1 },
        .stagger_phase = 0,
    });

    // Outside halo, phase 0
    const outside_ent = try data.createEntity();
    try data.setMovementBody(outside_ent, .{});
    try data.setAiAgent(outside_ent, .{});
    try data.setSimulationMetadata(outside_ent, .{
        .tier = .cognition,
        .chunk = .{ .x = 20, .y = 20 },
        .stagger_phase = 0,
    });

    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();

    const region = try ActiveRegion.init(.{ .x = 0, .y = 0 }, .{ .x = 5, .y = 5 });
    const pops = try gatherAiInline(&sys, &data, region);
    const cognition = try testThinkSet(&sys, &data, 0, true);

    try std.testing.expectEqual(@as(usize, 2), pops.population.len);
    try std.testing.expectEqual(@as(usize, 2), cognition.len);
    var saw_inside = false;
    var saw_outside = false;
    const agents = data.aiAgentSliceConst();
    for (cognition) |row| {
        if (agents.entities[row].eql(inside)) saw_inside = true;
        if (agents.entities[row].eql(outside_ent)) saw_outside = true;
    }
    try std.testing.expect(saw_inside and saw_outside);
}

test "SimulationScopeSystem AI stagger skips wrong phase" {
    const allocator = std.testing.allocator;
    var data = DataSystem.init(allocator);
    defer data.deinit();

    const e = try data.createEntity();
    try data.setMovementBody(e, .{});
    try data.setAiAgent(e, .{});
    try data.setSimulationMetadata(e, .{
        .tier = .cognition,
        .chunk = .{ .x = 1, .y = 1 },
        .stagger_phase = 0,
    });

    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();

    const region = try ActiveRegion.init(.{ .x = 0, .y = 0 }, .{ .x = 5, .y = 5 });
    const pops = try gatherAiInline(&sys, &data, region);
    const cognition = try testThinkSet(&sys, &data, 1, true);
    try std.testing.expectEqual(@as(usize, 1), pops.population.len);
    try std.testing.expectEqual(@as(usize, 0), cognition.len);
}

test "SimulationScopeSystem always_active bypasses halo and stagger" {
    const allocator = std.testing.allocator;
    var data = DataSystem.init(allocator);
    defer data.deinit();

    const boss = try data.createEntity();
    try data.setMovementBody(boss, .{});
    try data.setAiAgent(boss, .{});
    try data.setSimulationMetadata(boss, .{
        .tier = .cognition,
        .chunk = .{ .x = 99, .y = 99 },
        .stagger_phase = 3,
        .always_active = true,
    });

    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();

    const region = try ActiveRegion.init(.{ .x = 0, .y = 0 }, .{ .x = 5, .y = 5 });
    const pops = try gatherAiInline(&sys, &data, region);
    const cognition = try testThinkSet(&sys, &data, 0, true);
    try std.testing.expectEqual(@as(usize, 1), pops.population.len);
    try std.testing.expectEqual(@as(usize, 1), cognition.len);
}

test "AI halo includes off-phase agents; cognition excludes them" {
    const allocator = std.testing.allocator;
    var data = DataSystem.init(allocator);
    defer data.deinit();

    const phase0 = try data.createEntity();
    try data.setMovementBody(phase0, .{});
    try data.setAiAgent(phase0, .{});
    try data.setSimulationMetadata(phase0, .{
        .tier = .cognition,
        .chunk = .{ .x = 1, .y = 1 },
        .stagger_phase = 0,
    });

    const phase1 = try data.createEntity();
    try data.setMovementBody(phase1, .{});
    try data.setAiAgent(phase1, .{});
    try data.setSimulationMetadata(phase1, .{
        .tier = .cognition,
        .chunk = .{ .x = 1, .y = 1 },
        .stagger_phase = 1,
    });

    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();

    const region = try ActiveRegion.init(.{ .x = 0, .y = 0 }, .{ .x = 5, .y = 5 });
    const pops = try gatherAiInline(&sys, &data, region);
    const cognition = try testThinkSet(&sys, &data, 0, true);
    try std.testing.expectEqual(@as(usize, 2), pops.population.len);
    try std.testing.expectEqual(@as(usize, 1), cognition.len);
    try std.testing.expectEqual(@as(u32, 0), cognition[0]);
}

test "null cognition region assigns lowest and cadence still applies" {
    const allocator = std.testing.allocator;
    var data = DataSystem.init(allocator);
    defer data.deinit();

    const phase0 = try data.createEntity();
    try data.setMovementBody(phase0, .{});
    try data.setAiAgent(phase0, .{});
    try data.setSimulationMetadata(phase0, .{
        .tier = .cognition,
        .chunk = .{ .x = 1, .y = 1 },
        .stagger_phase = 0,
    });

    const phase1 = try data.createEntity();
    try data.setMovementBody(phase1, .{});
    try data.setAiAgent(phase1, .{});
    try data.setSimulationMetadata(phase1, .{
        .tier = .cognition,
        .chunk = .{ .x = 99, .y = 99 },
        .stagger_phase = 1,
    });

    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    var stream = RangeOutputStream(StructuralCommand).init(allocator);
    defer stream.deinit();
    try queueTierChangesInline(&sys, &data, null, &stream);
    const commands = stream.mergedItems();
    try std.testing.expectEqual(@as(usize, 2), commands.len);
    for (commands) |command| try std.testing.expectEqual(SimulationTier.lowest, command.set_simulation_tier.tier);
    try data.setSimulationTier(phase0, .lowest);
    try data.setSimulationTier(phase1, .lowest);

    const pops = try gatherAiInline(&sys, &data, null);
    const due = try testThinkSet(&sys, &data, 0, true);
    try std.testing.expectEqual(@as(usize, 2), pops.population.len);
    try std.testing.expectEqual(@as(usize, 1), due.len);
    try std.testing.expect(data.aiAgentSliceConst().entities[due[0]].eql(phase0));
    try std.testing.expectEqual(@as(usize, 0), (try testThinkSet(&sys, &data, 4, true)).len);
}

test "think budget is one stagger slot of an in-halo four-phase set" {
    const allocator = std.testing.allocator;
    var data = DataSystem.init(allocator);
    defer data.deinit();

    for (0..4) |phase| {
        const e = try data.createEntity();
        try data.setMovementBody(e, .{});
        try data.setAiAgent(e, .{});
        try data.setSimulationMetadata(e, .{
            .tier = .cognition,
            .chunk = .{ .x = 0, .y = 0 },
            .stagger_phase = @intCast(phase),
        });
    }

    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();

    const region = try ActiveRegion.init(.{ .x = 0, .y = 0 }, .{ .x = 1, .y = 1 });
    const pops = try gatherAiInline(&sys, &data, region);
    const cognition = try testThinkSet(&sys, &data, 2, true);
    try std.testing.expectEqual(@as(usize, 4), pops.population.len);
    try std.testing.expectEqual(@as(usize, 1), cognition.len);
    try std.testing.expectEqual(@as(u32, 2), cognition[0]);
}

test "tier policy assigns all four LOD tiers by distance band" {
    const allocator = std.testing.allocator;
    var data = DataSystem.init(allocator);
    defer data.deinit();

    // Visible region covers chunks [0,4)x[0,4); last in-region cell is 3. Each
    // entity is placed one chunk past a band edge (distance = halo + 1) so it lands
    // squarely in the next band, band-relative so it tracks the live halo constants.
    // Each starts at a tier that differs from its band, so each emits one command;
    // creation order == emit order.
    const loco_x = 4 + @as(i32, cognition_halo_chunks); // dist cognition_halo+1 → locomotion
    const kine_x = 4 + @as(i32, locomotion_halo_chunks); // dist locomotion_halo+1 → kinematic
    const dorm_x = 4 + @as(i32, kinematic_halo_chunks); // dist kinematic_halo+1 → lowest
    const to_cog = try makeScoped(&data, .locomotion, .{ .x = 3, .y = 3 }, false); // dist 0 → cognition
    const to_loco = try makeScoped(&data, .cognition, .{ .x = loco_x, .y = 0 }, false);
    const to_kine = try makeScoped(&data, .cognition, .{ .x = kine_x, .y = 0 }, false);
    const to_dorm = try makeScoped(&data, .cognition, .{ .x = dorm_x, .y = 0 }, false);
    const unchanged = try makeScoped(&data, .cognition, .{ .x = 2, .y = 2 }, false); // dist 0, already cognition → no change
    const pinned = try makeScoped(&data, .cognition, .{ .x = dorm_x, .y = 0 }, true); // always_active far → pinned, skipped
    try keepTierPolicyRow(&data, to_cog);
    try keepTierPolicyRow(&data, to_loco);
    try keepTierPolicyRow(&data, to_kine);
    try keepTierPolicyRow(&data, to_dorm);
    try keepTierPolicyRow(&data, unchanged);
    try keepTierPolicyRow(&data, pinned);

    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    var stream = RangeOutputStream(StructuralCommand).init(allocator);
    defer stream.deinit();

    const visible = try ActiveRegion.init(.{ .x = 0, .y = 0 }, .{ .x = 4, .y = 4 });
    try queueTierChangesInline(&sys, &data, visible, &stream);
    const out = stream.mergedItems();

    try std.testing.expectEqual(@as(usize, 4), out.len);
    const expected = [_]struct { e: @TypeOf(to_cog), t: SimulationTier }{
        .{ .e = to_cog, .t = .cognition },
        .{ .e = to_loco, .t = .locomotion },
        .{ .e = to_kine, .t = .kinematic },
        .{ .e = to_dorm, .t = .lowest },
    };
    for (expected, 0..) |exp, i| {
        try std.testing.expectEqual(exp.e, out[i].set_simulation_tier.entity);
        try std.testing.expectEqual(exp.t, out[i].set_simulation_tier.tier);
    }
}

test "tier policy demotes off-level entities by the cube distance" {
    const allocator = std.testing.allocator;
    var data = DataSystem.init(allocator);
    defer data.deinit();

    // Two entities at the same near chunk (distance 0 in xy). The region is anchored
    // at level 0, so the on-level one stays cognition (no command) and the one a
    // couple of levels away is pushed past the cognition band → demoted.
    const on_level = try data.createEntity();
    try data.setMovementBody(on_level, .{});
    try data.setSimulationMetadata(on_level, .{ .tier = .cognition, .chunk = .{ .x = 1, .y = 1 }, .level = 0 });
    try keepTierPolicyRow(&data, on_level);
    const off_level = try data.createEntity();
    try data.setMovementBody(off_level, .{});
    try data.setSimulationMetadata(off_level, .{ .tier = .cognition, .chunk = .{ .x = 1, .y = 1 }, .level = 2 });
    try keepTierPolicyRow(&data, off_level);

    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    var stream = RangeOutputStream(StructuralCommand).init(allocator);
    defer stream.deinit();

    var visible = try ActiveRegion.init(.{ .x = 0, .y = 0 }, .{ .x = 4, .y = 4 });
    visible.level = 0;
    try queueTierChangesInline(&sys, &data, visible, &stream);
    const out = stream.mergedItems();

    // Only the off-level entity emits a command, and it leaves cognition.
    try std.testing.expectEqual(@as(usize, 1), out.len);
    try std.testing.expectEqual(off_level, out[0].set_simulation_tier.entity);
    try std.testing.expect(out[0].set_simulation_tier.tier != .cognition);
}

test "tier policy assigns lowest without a visible region" {
    const allocator = std.testing.allocator;
    var data = DataSystem.init(allocator);
    defer data.deinit();

    const e = try data.createEntity();
    try data.setMovementBody(e, .{});
    try data.setSimulationMetadata(e, .{ .tier = .cognition, .chunk = .{ .x = 99, .y = 99 } });
    try keepTierPolicyRow(&data, e);

    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    var stream = RangeOutputStream(StructuralCommand).init(allocator);
    defer stream.deinit();

    try queueTierChangesInline(&sys, &data, null, &stream);
    const out = stream.mergedItems();
    try std.testing.expectEqual(@as(usize, 1), out.len);
    try std.testing.expectEqual(e, out[0].set_simulation_tier.entity);
    try std.testing.expectEqual(SimulationTier.lowest, out[0].set_simulation_tier.tier);
}

test "deriveChunks recomputes every row's chunk from its settled position" {
    const allocator = std.testing.allocator;
    const WorldSystem = @import("../world/system.zig").WorldSystem;

    var threads = try ThreadSystem.init(allocator, std.testing.io, .{ .max_worker_threads = 0 });
    defer threads.deinit();

    var data = DataSystem.init(allocator);
    defer data.deinit();
    const advancing = try data.createEntity();
    try data.setMovementBody(advancing, .{ .position = .{ .x = 300, .y = 100 }, .velocity = .{ .x = 1, .y = 0 } });
    try data.setPrimitiveVisual(advancing, testDrawableVisual());
    const settled = try data.createEntity();
    try data.setMovementBody(settled, .{ .position = .{ .x = 500, .y = 200 }, .previous_position = .{ .x = 500, .y = 200 } });
    try data.setPrimitiveVisual(settled, testDrawableVisual());
    try data.setSimulationMetadata(settled, .{ .tier = .cognition, .chunk = .{ .x = 9, .y = 4 } });
    const pending = try data.createEntity();
    try data.setMovementBody(pending, .{ .position = .{ .x = 700, .y = 260 }, .previous_position = .{ .x = 700, .y = 260 } });
    try data.setPrimitiveVisual(pending, testDrawableVisual());

    const tile_size: f32 = 32;
    const chunk_size: u16 = 8;
    const dims: u16 = 64;

    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    _ = try sys.deriveChunks(&data, &threads, .{
        .tile_size = tile_size,
        .chunk_size_tiles = chunk_size,
        .width = dims,
        .height = dims,
    }, .{});

    var world = WorldSystem{ .allocator = allocator, .width = dims, .height = dims, .tile_size = tile_size, .chunk_size_tiles = chunk_size };
    defer world.deinit();
    const advancing_body = data.movementBodyConst(advancing).?;
    const advancing_chunk = world.chunkCoordForWorldPos(advancing_body.position.x, advancing_body.position.y);
    const advancing_meta = data_test_support.simulationMetadata(&data, advancing).?;
    try std.testing.expectEqual(advancing_chunk.x, advancing_meta.chunk.x);
    try std.testing.expectEqual(advancing_chunk.y, advancing_meta.chunk.y);
    const settled_meta = data_test_support.simulationMetadata(&data, settled).?;
    try std.testing.expectEqual(@as(i32, 9), settled_meta.chunk.x);
    try std.testing.expectEqual(@as(i32, 4), settled_meta.chunk.y);
    const pending_body = data.movementBodyConst(pending).?;
    const pending_chunk = world.chunkCoordForWorldPos(pending_body.position.x, pending_body.position.y);
    const pending_meta = data_test_support.simulationMetadata(&data, pending).?;
    try std.testing.expectEqual(pending_chunk.x, pending_meta.chunk.x);
    try std.testing.expectEqual(pending_chunk.y, pending_meta.chunk.y);
    try std.testing.expectEqual(@as(usize, 0), data.movement_bodies.pending_chunk_rows.items.len);
    try std.testing.expectEqual(@as(usize, 1), data.movement_bodies.advancing);
    const movement = data.movementBodySliceConst();
    try std.testing.expectEqual(@as(usize, 3), movement.entities.len);
    for (0..movement.entities.len) |index| try expectDrawableAtSettledChunk(&data, index);
}

test "threaded deriveChunks matches serial across the range block and tail" {
    const allocator = std.testing.allocator;

    var threads = try ThreadSystem.init(allocator, std.testing.io, .{ .max_worker_threads = 2, .items_per_range = scope_range_alignment_items });
    defer threads.deinit();

    const grid = SimulationScopeSystem.ChunkGrid{ .tile_size = 32, .chunk_size_tiles = 8, .width = 256, .height = 256 };
    const count = scope_range_alignment_items * 8 + 3; // multi-range block + the last range's short tail

    var threaded_data = DataSystem.init(allocator);
    defer threaded_data.deinit();
    var serial_data = DataSystem.init(allocator);
    defer serial_data.deinit();
    for (0..count) |i| {
        const fi: f32 = @floatFromInt(i);
        const te = try threaded_data.createEntity();
        try threaded_data.setMovementBody(te, .{ .position = .{ .x = fi * 3.5, .y = fi * 1.25 }, .velocity = .{ .x = 1, .y = 0 } });
        try threaded_data.setPrimitiveVisual(te, testDrawableVisual());
        const se = try serial_data.createEntity();
        try serial_data.setMovementBody(se, .{ .position = .{ .x = fi * 3.5, .y = fi * 1.25 }, .velocity = .{ .x = 1, .y = 0 } });
        try serial_data.setPrimitiveVisual(se, testDrawableVisual());
    }

    var threaded_sys = SimulationScopeSystem.init(allocator);
    defer threaded_sys.deinit();
    var serial_sys = SimulationScopeSystem.init(allocator);
    defer serial_sys.deinit();

    _ = try threaded_sys.deriveChunks(&threaded_data, &threads, grid, .{
        .items_per_range = scope_range_alignment_items,
        .max_worker_threads = 2,
        .adaptive = false,
    });
    var inline_threads = try inlineThreads();
    defer inline_threads.deinit();
    _ = try serial_sys.deriveChunks(&serial_data, &inline_threads, grid, .{});

    const ts = threaded_data.scopeColumnsSliceConst();
    const ss = serial_data.scopeColumnsSliceConst();
    for (0..count) |i| {
        try std.testing.expectEqual(ss.chunk_x[i], ts.chunk_x[i]);
        try std.testing.expectEqual(ss.chunk_y[i], ts.chunk_y[i]);
        try expectDrawableAtSettledChunk(&threaded_data, i);
        try expectDrawableAtSettledChunk(&serial_data, i);
    }
}

fn testDrawableVisual() PrimitiveVisual {
    return .{
        .size = .{ .x = 1, .y = 1 },
        .color = .{ .r = 1, .g = 1, .b = 1, .a = 1 },
        .marker_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
    };
}

fn expectDrawableAtSettledChunk(data: *DataSystem, index: usize) !void {
    const movement = data.movementBodySliceConst();
    const scope = data.scopeColumnsSliceConst();
    const run_index = data.movement_bodies.drawableRunIndex(scope.level[index], scope.chunk_x[index], scope.chunk_y[index]);
    try std.testing.expect(run_index != null);
    const run = data.movement_bodies.drawableRunSlice(run_index.?);
    var found = false;
    for (run.entity, run.movement_index) |entity, movement_index| {
        if (movement_index != index) continue;
        try std.testing.expect(entity.eql(movement.entities[index]));
        found = true;
    }
    try std.testing.expect(found);
}

test "deriveChunks restores chunk columns when the second relocate runs out of memory" {
    const allocator = std.testing.allocator;
    const grid = SimulationScopeSystem.ChunkGrid{ .tile_size = 32, .chunk_size_tiles = 8, .width = 64, .height = 64 };

    var counted = try visualChunkMovers(allocator);
    defer counted.data.deinit();
    var count_threads = try inlineThreads();
    defer count_threads.deinit();
    var count_sys = SimulationScopeSystem.init(allocator);
    defer count_sys.deinit();
    try count_sys.reserve(2);
    var counter = std.testing.FailingAllocator.init(allocator, .{});
    counted.data.allocator = counter.allocator();
    _ = try count_sys.deriveChunks(&counted.data, &count_threads, grid, .{});
    counted.data.allocator = allocator;
    const total = counter.allocations;
    try std.testing.expect(total >= 2);

    var data = try visualChunkMovers(allocator);
    defer data.data.deinit();
    var threads = try inlineThreads();
    defer threads.deinit();
    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    try sys.reserve(2);
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = total - 1 });
    data.data.allocator = failing.allocator();
    try std.testing.expectError(error.OutOfMemory, sys.deriveChunks(&data.data, &threads, grid, .{}));
    data.data.allocator = allocator;

    const scope = data.data.scopeColumnsSliceConst();
    try std.testing.expectEqual(@as(i32, 0), scope.chunk_x[0]);
    try std.testing.expectEqual(@as(i32, 0), scope.chunk_y[0]);
    try std.testing.expectEqual(@as(i32, 0), scope.chunk_x[1]);
    try std.testing.expectEqual(@as(i32, 0), scope.chunk_y[1]);
    try expectRunHolds(&data.data, 0, 0, 0, data.a);
    try expectRunHolds(&data.data, 0, 0, 0, data.b);
    try std.testing.expect(data.data.movement_bodies.drawableRunIndex(0, 1, 0) == null);
    try std.testing.expect(data.data.movement_bodies.drawableRunIndex(0, 2, 0) == null);

    _ = try sys.deriveChunks(&data.data, &threads, grid, .{});
    try expectDrawableAtSettledChunk(&data.data, 0);
    try expectDrawableAtSettledChunk(&data.data, 1);
    try std.testing.expect(data.data.movement_bodies.drawableRunIndex(0, 0, 0) == null);
}

test "deriveChunks reserves one drawable dest run for three movers" {
    const allocator = std.testing.allocator;
    const grid = SimulationScopeSystem.ChunkGrid{ .tile_size = 32, .chunk_size_tiles = 8, .width = 64, .height = 64 };

    var data = try visualAdvancingMovers(allocator, 3);
    defer data.deinit();
    var threads = try inlineThreads();
    defer threads.deinit();
    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    try sys.reserve(3);

    _ = try sys.deriveChunks(&data, &threads, grid, .{});
    const dest = data.movement_bodies.drawableRunIndex(0, 1, 0).?;
    try std.testing.expectEqual(@as(usize, 3), data.movement_bodies.drawableRunLength(dest));
    try std.testing.expectEqual(@as(u32, 0), data.movement_bodies.drawableReservedExtra(0, 1, 0));
    try std.testing.expect(data.movement_bodies.runs.items[dest].rows.capacity >= 3);
    try std.testing.expect(data.movement_bodies.runs.items[dest].rows.capacity > 3);
    if (data.movement_bodies.drawableRunIndex(0, 0, 0)) |source| {
        try std.testing.expectEqual(@as(usize, 0), data.movement_bodies.drawableRunLength(source));
    }
    const capacity = data.movement_bodies.runs.items[dest].rows.capacity;

    _ = try sys.deriveChunks(&data, &threads, grid, .{});
    try std.testing.expectEqual(capacity, data.movement_bodies.runs.items[dest].rows.capacity);
}

test "deriveChunks link allocates nothing after dest reserve" {
    const allocator = std.testing.allocator;
    const grid = SimulationScopeSystem.ChunkGrid{ .tile_size = 32, .chunk_size_tiles = 8, .width = 64, .height = 64 };

    var data = try visualAdvancingMover(allocator);
    defer data.deinit();
    var threads = try inlineThreads();
    defer threads.deinit();
    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    try sys.reserve(1);
    try warmDrawableDest(&data, 0, 1, 0, 1);

    var failing = std.testing.FailingAllocator.init(allocator, .{
        .fail_index = 0,
        .resize_fail_index = 0,
    });
    data.allocator = failing.allocator();
    _ = try sys.deriveChunks(&data, &threads, grid, .{});
    data.allocator = allocator;
    try std.testing.expectEqual(@as(usize, 0), failing.allocations);
    try expectDrawableAtSettledChunk(&data, 0);
}

test "deriveChunks link allocates nothing for three movers into one dest" {
    const allocator = std.testing.allocator;
    const grid = SimulationScopeSystem.ChunkGrid{ .tile_size = 32, .chunk_size_tiles = 8, .width = 64, .height = 64 };

    var data = try visualAdvancingMovers(allocator, 3);
    defer data.deinit();
    var threads = try inlineThreads();
    defer threads.deinit();
    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    try sys.reserve(3);
    try warmDrawableDest(&data, 0, 1, 0, 3);

    var failing = std.testing.FailingAllocator.init(allocator, .{
        .fail_index = 0,
        .resize_fail_index = 0,
    });
    data.allocator = failing.allocator();
    _ = try sys.deriveChunks(&data, &threads, grid, .{});
    data.allocator = allocator;
    try std.testing.expectEqual(@as(usize, 0), failing.allocations);
    for (0..3) |index| try expectDrawableAtSettledChunk(&data, index);
}

test "deriveChunks drain settles two at-rest visuals" {
    const allocator = std.testing.allocator;
    const grid = SimulationScopeSystem.ChunkGrid{ .tile_size = 32, .chunk_size_tiles = 8, .width = 64, .height = 64 };

    var data = try visualRestingMovers(allocator);
    defer data.deinit();
    var threads = try inlineThreads();
    defer threads.deinit();
    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    try sys.reserve(2);

    _ = try sys.deriveChunks(&data, &threads, grid, .{});
    try std.testing.expectEqual(@as(usize, 0), data.movement_bodies.pending_chunk_rows.items.len);
    try expectDrawableAtSettledChunk(&data, 0);
    try expectDrawableAtSettledChunk(&data, 1);
}

test "deriveChunks drain link allocates nothing after dest reserve" {
    const allocator = std.testing.allocator;
    const grid = SimulationScopeSystem.ChunkGrid{ .tile_size = 32, .chunk_size_tiles = 8, .width = 64, .height = 64 };

    var data = try visualRestingMovers(allocator);
    defer data.deinit();
    var threads = try inlineThreads();
    defer threads.deinit();
    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    try sys.reserve(2);
    try warmDrawableDest(&data, 0, 1, 0, 1);
    try warmDrawableDest(&data, 0, 2, 0, 1);

    var failing = std.testing.FailingAllocator.init(allocator, .{
        .fail_index = 0,
        .resize_fail_index = 0,
    });
    data.allocator = failing.allocator();
    _ = try sys.deriveChunks(&data, &threads, grid, .{});
    data.allocator = allocator;
    try std.testing.expectEqual(@as(usize, 0), failing.allocations);
    try expectDrawableAtSettledChunk(&data, 0);
    try expectDrawableAtSettledChunk(&data, 1);
}

test "deriveChunks drain dest OOM restores chunks and pending" {
    const allocator = std.testing.allocator;
    const grid = SimulationScopeSystem.ChunkGrid{ .tile_size = 32, .chunk_size_tiles = 8, .width = 64, .height = 64 };

    var counted = try visualRestingMovers(allocator);
    defer counted.deinit();
    var count_threads = try inlineThreads();
    defer count_threads.deinit();
    var count_sys = SimulationScopeSystem.init(allocator);
    defer count_sys.deinit();
    try count_sys.reserve(2);
    var counter = std.testing.FailingAllocator.init(allocator, .{});
    counted.allocator = counter.allocator();
    _ = try count_sys.deriveChunks(&counted, &count_threads, grid, .{});
    counted.allocator = allocator;
    const total = counter.allocations;
    try std.testing.expect(total >= 1);

    var data = try visualRestingMovers(allocator);
    defer data.deinit();
    var threads = try inlineThreads();
    defer threads.deinit();
    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    try sys.reserve(2);
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = total - 1 });
    data.allocator = failing.allocator();
    try std.testing.expectError(error.OutOfMemory, sys.deriveChunks(&data, &threads, grid, .{}));
    data.allocator = allocator;

    const scope = data.scopeColumnsSliceConst();
    try std.testing.expectEqual(@as(i32, 0), scope.chunk_x[0]);
    try std.testing.expectEqual(@as(i32, 0), scope.chunk_y[0]);
    try std.testing.expectEqual(@as(i32, 0), scope.chunk_x[1]);
    try std.testing.expectEqual(@as(i32, 0), scope.chunk_y[1]);
    const a = data.movement_bodies.entityAt(0);
    const b = data.movement_bodies.entityAt(1);
    try expectRunHolds(&data, 0, 0, 0, a);
    try expectRunHolds(&data, 0, 0, 0, b);
    try std.testing.expect(data.movement_bodies.drawableRunIndex(0, 1, 0) == null);
    try std.testing.expect(data.movement_bodies.drawableRunIndex(0, 2, 0) == null);
    try std.testing.expectEqual(@as(usize, 2), data.movement_bodies.pending_chunk_rows.items.len);

    _ = try sys.deriveChunks(&data, &threads, grid, .{});
    try expectDrawableAtSettledChunk(&data, 0);
    try expectDrawableAtSettledChunk(&data, 1);
}

test "deriveChunks cold dest grow fails a second grow of that run" {
    const allocator = std.testing.allocator;
    const grid = SimulationScopeSystem.ChunkGrid{ .tile_size = 32, .chunk_size_tiles = 8, .width = 64, .height = 64 };

    // One geometric grow of a cold dest already holds more than three rows, so
    // the proof uses one more visual than that retained capacity.
    var probe: MovementBodyStore = .{};
    defer probe.deinit(allocator);
    _ = try probe.reserveDrawableSlots(allocator, 0, 1, 0, 1);
    const mover_count = probe.runs.items[probe.drawableRunIndex(0, 1, 0).?].rows.capacity + 1;

    var counted = try visualAdvancingMovers(allocator, mover_count);
    defer counted.deinit();
    var count_threads = try inlineThreads();
    defer count_threads.deinit();
    var count_sys = SimulationScopeSystem.init(allocator);
    defer count_sys.deinit();
    try count_sys.reserve(mover_count);
    var counter = std.testing.FailingAllocator.init(allocator, .{});
    counted.allocator = counter.allocator();
    _ = try count_sys.deriveChunks(&counted, &count_threads, grid, .{});
    counted.allocator = allocator;
    const total = counter.allocations;
    try std.testing.expect(total >= 1);

    var data = try visualAdvancingMovers(allocator, mover_count);
    defer data.deinit();
    try std.testing.expect(data.movement_bodies.drawableRunIndex(0, 1, 0) == null);
    var threads = try inlineThreads();
    defer threads.deinit();
    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    try sys.reserve(mover_count);
    // First dest-row grow succeeds; a second grow of that same run fails.
    var failing = std.testing.FailingAllocator.init(allocator, .{
        .fail_index = total,
    });
    data.allocator = failing.allocator();
    const derived = sys.deriveChunks(&data, &threads, grid, .{});
    data.allocator = allocator;
    _ = try derived;
    const dest = data.movement_bodies.drawableRunIndex(0, 1, 0).?;
    try std.testing.expectEqual(mover_count, data.movement_bodies.drawableRunLength(dest));
    for (0..mover_count) |index| try expectDrawableAtSettledChunk(&data, index);
}

test "deriveChunks dest scratch allocates nothing after warmup" {
    const allocator = std.testing.allocator;
    const grid = SimulationScopeSystem.ChunkGrid{ .tile_size = 32, .chunk_size_tiles = 8, .width = 64, .height = 64 };

    var data = try visualAdvancingMovers(allocator, 2);
    defer data.deinit();
    var threads = try inlineThreads();
    defer threads.deinit();
    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    try sys.reserve(2);
    _ = try sys.deriveChunks(&data, &threads, grid, .{});
    data.movementBodyPtr(data.movement_bodies.entityAt(0)).?.position_x.* = 600;
    data.movementBodyPtr(data.movement_bodies.entityAt(1)).?.position_x.* = 600;

    const original_sys_allocator = sys.allocator;
    var failing = std.testing.FailingAllocator.init(allocator, .{
        .fail_index = 0,
        .resize_fail_index = 0,
    });
    sys.allocator = failing.allocator();
    const derived = sys.deriveChunks(&data, &threads, grid, .{});
    sys.allocator = original_sys_allocator;
    _ = try derived;
    try std.testing.expectEqual(@as(usize, 0), failing.allocations);
    try expectDrawableAtSettledChunk(&data, 0);
    try expectDrawableAtSettledChunk(&data, 1);
}

test "deriveChunks advancing dest OOM restores chunks and source run" {
    const allocator = std.testing.allocator;
    const grid = SimulationScopeSystem.ChunkGrid{ .tile_size = 32, .chunk_size_tiles = 8, .width = 64, .height = 64 };

    var counted = try visualAdvancingMovers(allocator, 2);
    defer counted.deinit();
    var count_threads = try inlineThreads();
    defer count_threads.deinit();
    var count_sys = SimulationScopeSystem.init(allocator);
    defer count_sys.deinit();
    try count_sys.reserve(2);
    var counter = std.testing.FailingAllocator.init(allocator, .{});
    counted.allocator = counter.allocator();
    _ = try count_sys.deriveChunks(&counted, &count_threads, grid, .{});
    counted.allocator = allocator;
    const total = counter.allocations;
    try std.testing.expect(total >= 1);

    var data = try visualAdvancingMovers(allocator, 2);
    defer data.deinit();
    var threads = try inlineThreads();
    defer threads.deinit();
    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    try sys.reserve(2);
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = total - 1 });
    data.allocator = failing.allocator();
    try std.testing.expectError(error.OutOfMemory, sys.deriveChunks(&data, &threads, grid, .{}));
    data.allocator = allocator;

    const scope = data.scopeColumnsSliceConst();
    try std.testing.expectEqual(@as(i32, 0), scope.chunk_x[0]);
    try std.testing.expectEqual(@as(i32, 0), scope.chunk_y[0]);
    try std.testing.expectEqual(@as(i32, 0), scope.chunk_x[1]);
    try std.testing.expectEqual(@as(i32, 0), scope.chunk_y[1]);
    const a = data.movement_bodies.entityAt(0);
    const b = data.movement_bodies.entityAt(1);
    try expectRunHolds(&data, 0, 0, 0, a);
    try expectRunHolds(&data, 0, 0, 0, b);
    try std.testing.expect(data.movement_bodies.drawableRunIndex(0, 1, 0) == null);

    _ = try sys.deriveChunks(&data, &threads, grid, .{});
    try expectDrawableAtSettledChunk(&data, 0);
    try expectDrawableAtSettledChunk(&data, 1);
}

const VisualChunkMover = struct {
    data: DataSystem,
    a: EntityId,
    b: EntityId,
};

fn visualChunkMovers(allocator: std.mem.Allocator) !VisualChunkMover {
    var data = DataSystem.init(allocator);
    errdefer data.deinit();
    const a = try data.createEntity();
    const b = try data.createEntity();
    try data.setMovementBody(a, .{ .position = .{ .x = 8, .y = 8 } });
    try data.setMovementBody(b, .{ .position = .{ .x = 8, .y = 8 } });
    try data.setPrimitiveVisual(a, testDrawableVisual());
    try data.setPrimitiveVisual(b, testDrawableVisual());
    data.movementBodyPtr(a).?.position_x.* = 300;
    data.movementBodyPtr(b).?.position_x.* = 600;
    return .{ .data = data, .a = a, .b = b };
}

fn visualAdvancingMover(allocator: std.mem.Allocator) !DataSystem {
    return visualAdvancingMovers(allocator, 1);
}

fn visualAdvancingMovers(allocator: std.mem.Allocator, count: usize) !DataSystem {
    var data = DataSystem.init(allocator);
    errdefer data.deinit();
    for (0..count) |_| {
        const entity = try data.createEntity();
        try data.setMovementBody(entity, .{ .position = .{ .x = 8, .y = 8 }, .velocity = .{ .x = 1, .y = 0 } });
        try data.setPrimitiveVisual(entity, testDrawableVisual());
        data.movementBodyPtr(entity).?.position_x.* = 300;
    }
    return data;
}

fn visualRestingMovers(allocator: std.mem.Allocator) !DataSystem {
    var data = DataSystem.init(allocator);
    errdefer data.deinit();
    const a = try data.createEntity();
    const b = try data.createEntity();
    try data.setMovementBody(a, .{ .position = .{ .x = 8, .y = 8 } });
    try data.setMovementBody(b, .{ .position = .{ .x = 8, .y = 8 } });
    try data.setPrimitiveVisual(a, testDrawableVisual());
    try data.setPrimitiveVisual(b, testDrawableVisual());
    data.movementBodyPtr(a).?.position_x.* = 300;
    data.movementBodyPtr(b).?.position_x.* = 600;
    return data;
}

fn warmDrawableDest(data: *DataSystem, level: u16, chunk_x: i32, chunk_y: i32, count: u32) !void {
    _ = try data.movement_bodies.reserveDrawableSlots(data.allocator, level, chunk_x, chunk_y, count);
    // Keep the empty run so a later count reuses its retained capacity.
    data.movement_bodies.unreserveDrawableSlots(level, chunk_x, chunk_y, count, false);
}

fn expectRunHolds(data: *DataSystem, level: u16, chunk_x: i32, chunk_y: i32, entity: EntityId) !void {
    const run_index = data.movement_bodies.drawableRunIndex(level, chunk_x, chunk_y);
    try std.testing.expect(run_index != null);
    const run = data.movement_bodies.drawableRunSlice(run_index.?);
    var found = false;
    for (run.entity) |row_entity| if (row_entity.eql(entity)) {
        found = true;
    };
    try std.testing.expect(found);
}

test "threaded deriveChunks walks its own tuner at the item count" {
    const allocator = std.testing.allocator;

    var threads = try ThreadSystem.init(allocator, std.testing.io, .{ .max_worker_threads = 2 });
    defer threads.deinit();

    var data = DataSystem.init(allocator);
    defer data.deinit();
    const count = scope_range_alignment_items * 8;
    for (0..count) |i| {
        const fi: f32 = @floatFromInt(i);
        const entity = try data.createEntity();
        try data.setMovementBody(entity, .{ .position = .{ .x = fi * 3.5, .y = fi * 1.25 }, .velocity = .{ .x = 1, .y = 0 } });
    }

    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    const stats = try sys.deriveChunks(&data, &threads, .{ .tile_size = 32, .chunk_size_tiles = 8, .width = 256, .height = 256 }, .{});
    try std.testing.expectEqual(count, stats.item_count);
    try expectTunerWalked(&sys.chunk_derive_tuner, count);
}

test "scoped collision excludes kinematic and dormant bodies from contacts" {
    const allocator = std.testing.allocator;
    const collision = @import("collision.zig");
    const CollisionContact = @import("../simulation.zig").CollisionContact;

    var threads = try ThreadSystem.init(allocator, std.testing.io, .{ .max_worker_threads = 0 });
    defer threads.deinit();

    var data = DataSystem.init(allocator);
    defer data.deinit();
    // Three overlapping bodies at the same spot; the kinematic one must not
    // appear in any contact once scoped out.
    const positions = [_]f32{ 100, 104, 108 };
    var ents: [3]EntityId = undefined;
    for (positions, 0..) |px, i| {
        const e = try data.createEntity();
        try data.setMovementBody(e, .{ .position = .{ .x = px, .y = 100 } });
        try data.setCollisionBounds(e, .{ .size = .{ .x = 16, .y = 16 } });
        try data.setCollisionResponse(e, .{});
        ents[i] = e;
    }
    const kinematic_ent = ents[1];
    try data.setSimulationTier(kinematic_ent, .kinematic);

    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    const indices = try gatherCollisionInline(&sys, &data);
    try std.testing.expect(indices != null); // a kinematic entity is present
    try std.testing.expectEqual(@as(usize, 2), indices.?.len);

    var contacts = RangeOutputStream(CollisionContact).init(allocator);
    defer contacts.deinit();
    var cs = collision.CollisionSystem.init(allocator);
    defer cs.deinit();
    _ = try cs.update(&data, &contacts, &threads, .{ .scope_dense_indices = indices });

    for (contacts.mergedItems()) |contact| {
        try std.testing.expect(contact.a.index != kinematic_ent.index);
        try std.testing.expect(contact.b.index != kinematic_ent.index);
    }
}

test "collision gather skips a locomotion static and keeps a locomotion dynamic" {
    const allocator = std.testing.allocator;
    var data = DataSystem.init(allocator);
    defer data.deinit();

    const kinematic = try data.createEntity();
    try data.setMovementBody(kinematic, .{ .position = .{ .x = 1, .y = 1 } });
    try data.setCollisionBounds(kinematic, .{ .size = .{ .x = 8, .y = 8 } });
    try data.setCollisionResponse(kinematic, .{});
    try data.setSimulationTier(kinematic, .kinematic);

    const static_body = try data.createEntity();
    try data.setMovementBody(static_body, .{ .position = .{ .x = 40, .y = 40 } });
    try data.setCollisionBounds(static_body, .{ .size = .{ .x = 8, .y = 8 } });
    try data.setCollisionResponse(static_body, .{ .mobility = .static });

    const dynamic = try data.createEntity();
    try data.setMovementBody(dynamic, .{ .position = .{ .x = 80, .y = 80 } });
    try data.setCollisionBounds(dynamic, .{ .size = .{ .x = 8, .y = 8 } });
    try data.setCollisionResponse(dynamic, .{});

    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    const indices = try gatherCollisionInline(&sys, &data);
    const list = indices orelse return error.ExpectedScopedGather;
    try std.testing.expectEqual(@as(usize, 1), list.len);
    const dynamic_bounds = data.resolveSlotConst(dynamic).?.collision_bounds_index.?;
    try std.testing.expectEqual(dynamic_bounds, list[0]);
    const static_bounds = data.resolveSlotConst(static_body).?.collision_bounds_index.?;
    try std.testing.expect(list[0] != static_bounds);

    var plain = DataSystem.init(allocator);
    defer plain.deinit();
    for (0..2) |_| {
        const body = try plain.createEntity();
        try plain.setMovementBody(body, .{});
        try plain.setCollisionBounds(body, .{ .size = .{ .x = 8, .y = 8 } });
    }
    const plain_gather = try gatherCollisionInline(&sys, &plain);
    try std.testing.expect(plain_gather == null);
    try std.testing.expectEqual(@as(usize, 0), plain.collision_bounds.dynamic_ids.items.len);
}

test "collision gather skips an at-rest row" {
    const allocator = std.testing.allocator;
    const collision = @import("collision.zig");
    const CollisionContact = @import("../simulation.zig").CollisionContact;

    var data = DataSystem.init(allocator);
    defer data.deinit();
    const a = try data.createEntity();
    const b = try data.createEntity();
    const resting = try data.createEntity();
    for ([_]EntityId{ a, b, resting }) |entity| {
        try data.setMovementBody(entity, .{ .position = .{ .x = 100, .y = 100 }, .previous_position = .{ .x = 100, .y = 100 } });
        try data.setCollisionBounds(entity, .{ .size = .{ .x = 16, .y = 16 } });
    }
    try data.setCollisionResponse(a, .{});
    try data.setCollisionResponse(b, .{});

    try std.testing.expectEqual(@as(usize, 2), data.collision_bounds.dynamic_ids.items.len);
    const resting_bounds = data.resolveSlotConst(resting).?.collision_bounds_index.?;
    for (data.collision_bounds.dynamic_ids.items) |bounds_index| {
        try std.testing.expect(bounds_index != resting_bounds);
    }

    var threads = try ThreadSystem.init(allocator, std.testing.io, .{ .max_worker_threads = 0 });
    defer threads.deinit();
    var contacts = RangeOutputStream(CollisionContact).init(allocator);
    defer contacts.deinit();
    var cs = collision.CollisionSystem.init(allocator);
    defer cs.deinit();
    _ = try cs.update(&data, &contacts, &threads, .{});
    var named_both = false;
    for (contacts.mergedItems()) |contact| {
        try std.testing.expect(contact.a.index != resting.index);
        try std.testing.expect(contact.b.index != resting.index);
        const names_a = contact.a.index == a.index or contact.b.index == a.index;
        const names_b = contact.a.index == b.index or contact.b.index == b.index;
        if (names_a and names_b) named_both = true;
    }
    try std.testing.expect(named_both);

    try data.setSimulationTier(a, .kinematic);
    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    const indices = try gatherCollisionInline(&sys, &data);
    try std.testing.expect(indices != null);
    try std.testing.expectEqual(@as(usize, 1), indices.?.len);
    try std.testing.expect(indices.?[0] != resting_bounds);
}

test "tier policy skips an at-rest row" {
    const allocator = std.testing.allocator;
    var data = DataSystem.init(allocator);
    defer data.deinit();

    const far: i32 = 4 + kinematic_halo_chunks;
    const advancing = try data.createEntity();
    try data.setMovementBody(advancing, .{ .position = .{ .x = 10, .y = 20 }, .previous_position = .{ .x = 10, .y = 20 } });
    try data.setCollisionResponse(advancing, .{});
    try data.setSimulationMetadata(advancing, .{ .tier = .cognition, .chunk = .{ .x = far, .y = 0 }, .always_active = false });
    const resting = try data.createEntity();
    try data.setMovementBody(resting, .{ .position = .{ .x = 30, .y = 40 }, .previous_position = .{ .x = 30, .y = 40 } });
    try data.setCollisionBounds(resting, .{ .size = .{ .x = 8, .y = 8 } });
    try data.setSimulationMetadata(resting, .{ .tier = .cognition, .chunk = .{ .x = far + 8, .y = 0 }, .always_active = false });
    try std.testing.expectEqual(@as(usize, 1), data.movement_bodies.advancing);

    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    var stream = RangeOutputStream(StructuralCommand).init(allocator);
    defer stream.deinit();
    const visible = try ActiveRegion.init(.{ .x = 0, .y = 0 }, .{ .x = 4, .y = 4 });
    try queueTierChangesInline(&sys, &data, visible, &stream);
    const inline_out = stream.mergedItems();
    try std.testing.expectEqual(@as(usize, 1), inline_out.len);
    try std.testing.expectEqual(advancing, inline_out[0].set_simulation_tier.entity);
    const inline_tier = inline_out[0].set_simulation_tier.tier;

    stream.clearRetainingCapacity();
    var threads = try ThreadSystem.init(allocator, std.testing.io, .{ .max_worker_threads = 2 });
    defer threads.deinit();
    _ = try sys.queueTierChanges(&data, visible, &stream, &threads, .{
        .items_per_range = scope_range_alignment_items,
        .max_worker_threads = 2,
        .adaptive = false,
    });
    const threaded_out = stream.mergedItems();
    try std.testing.expectEqual(@as(usize, 1), threaded_out.len);
    try std.testing.expectEqual(advancing, threaded_out[0].set_simulation_tier.entity);
    try std.testing.expectEqual(inline_tier, threaded_out[0].set_simulation_tier.tier);
    try std.testing.expectEqual(SimulationTier.cognition, data_test_support.simulationMetadata(&data, resting).?.tier);
    const body = data.movementBodyConst(resting).?;
    try std.testing.expectEqual(@as(f32, 30), body.position.x);
    try std.testing.expectEqual(@as(f32, 40), body.position.y);
}

fn keepTierPolicyRow(data: *DataSystem, id: EntityId) !void {
    try data.setCollisionResponse(id, .{});
}

/// Test helper: a live entity with a movement body and the given scope metadata.
fn makeScoped(data: *DataSystem, tier: SimulationTier, chunk: anytype, always_active: bool) !EntityId {
    const e = try data.createEntity();
    try data.setMovementBody(e, .{});
    try data.setSimulationMetadata(e, .{
        .tier = tier,
        .chunk = .{ .x = chunk.x, .y = chunk.y },
        .always_active = always_active,
    });
    return e;
}

test "scoped AI emits navigation intents for due-phase agents" {
    const allocator = std.testing.allocator;
    const ai = @import("ai.zig");
    const SimulationFrame = @import("../simulation.zig").SimulationFrame;

    var data = DataSystem.init(allocator);
    defer data.deinit();

    // The population is every AI row. The think set is the due phases.
    const selected = try data.createEntity();
    try data.setMovementBody(selected, .{ .position = .{ .x = 100, .y = 100 }, .speed = 40 });
    try data.setAiAgent(selected, .{ .active_behavior = .wander });
    try data.setSimulationMetadata(selected, .{ .tier = .cognition, .chunk = .{ .x = 1, .y = 1 }, .stagger_phase = 0 });

    const out_of_halo = try data.createEntity();
    try data.setMovementBody(out_of_halo, .{ .position = .{ .x = 200, .y = 100 }, .speed = 40 });
    try data.setAiAgent(out_of_halo, .{ .active_behavior = .wander });
    try data.setSimulationMetadata(out_of_halo, .{ .tier = .cognition, .chunk = .{ .x = 30, .y = 30 }, .stagger_phase = 0 });

    const wrong_phase = try data.createEntity();
    try data.setMovementBody(wrong_phase, .{ .position = .{ .x = 120, .y = 120 }, .speed = 40 });
    try data.setAiAgent(wrong_phase, .{ .active_behavior = .wander });
    try data.setSimulationMetadata(wrong_phase, .{ .tier = .cognition, .chunk = .{ .x = 1, .y = 1 }, .stagger_phase = 1 });

    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    const region = try ActiveRegion.init(.{ .x = 0, .y = 0 }, .{ .x = 5, .y = 5 });
    const pops = try gatherAiInline(&sys, &data, region);
    var spatial_sys = try testHaloIndex(&data, pops.population);
    defer spatial_sys.deinit();
    const cognition = try testThinkSet(&sys, &data, sys.staggerStep(), true);

    try std.testing.expectEqual(@as(usize, 3), pops.population.len);
    try std.testing.expectEqual(@as(usize, 2), cognition.len);
    try std.testing.expect(thinkRowsContain(&data, cognition, selected));
    try std.testing.expect(thinkRowsContain(&data, cognition, out_of_halo));
    try std.testing.expect(!thinkRowsContain(&data, cognition, wrong_phase));

    var frame = SimulationFrame.init(allocator);
    defer frame.deinit();
    try frame.reserveStreams(2, 0, 4, 0, 0, 0);
    frame.beginStep();

    const ai_slice = data.aiAgentSliceConst();
    const movement_slice = data.movementBodySliceConst();

    var ai_sys = ai.AiSystem.init(allocator);
    defer ai_sys.deinit();
    var threads = try inlineThreads();
    defer threads.deinit();
    _ = try ai_sys.update(ai_slice, movement_slice, spatial_sys.view(), &data, &frame, &threads, 0.016, .{
        .scope_dense_indices = cognition,
    });

    // Both due agents emit. The off-phase agent does not. Steering inherits this
    // set and has no separate gather.
    const intents = frame.navigation_intents.mergedItems();
    try std.testing.expectEqual(@as(usize, 2), intents.len);
    var saw_selected = false;
    var saw_far = false;
    for (intents) |intent| {
        try std.testing.expect(intent.entity.index != wrong_phase.index);
        if (intent.entity.index == selected.index) saw_selected = true;
        if (intent.entity.index == out_of_halo.index) saw_far = true;
    }
    try std.testing.expect(saw_selected);
    try std.testing.expect(saw_far);
}

test "queueTierChanges appends its range alongside another structural producer" {
    const allocator = std.testing.allocator;

    var data = DataSystem.init(allocator);
    defer data.deinit();
    // One far cognition entity → the policy emits one tier command (sleeps to dormant).
    // Placed past the kinematic halo (band-relative) so it lands in the dormant band.
    const far: i32 = 5 + @as(i32, kinematic_halo_chunks);
    const demoted = try makeScoped(&data, .cognition, .{ .x = far, .y = far }, false);
    try keepTierPolicyRow(&data, demoted);
    // One always_active entity used only as a marker for a prior producer's range.
    const marker = try makeScoped(&data, .cognition, .{ .x = 1, .y = 1 }, true);
    try keepTierPolicyRow(&data, marker);

    var stream = RangeOutputStream(StructuralCommand).init(allocator);
    defer stream.deinit();

    // Prior producer claims a range first (exclusive prepare path, as the state's
    // own producers use), then the scope system appends its range to coexist.
    try stream.prepareRangeCounts(1);
    stream.addCount(0, 1);
    try stream.prefix();
    var writer = stream.rangeWriter(0);
    writer.write(.{ .destroy_entity = marker });
    writer.finish();
    stream.finishWrite();

    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    const region = try ActiveRegion.init(.{ .x = 0, .y = 0 }, .{ .x = 5, .y = 5 });
    try queueTierChangesInline(&sys, &data, region, &stream);

    // Both producers' commands survive in the merged stream.
    const merged = stream.mergedItems();
    try std.testing.expectEqual(@as(usize, 2), merged.len);
    try std.testing.expectEqual(marker.index, merged[0].destroy_entity.index);
    try std.testing.expectEqual(demoted.index, merged[1].set_simulation_tier.entity.index);
    try std.testing.expectEqual(SimulationTier.lowest, merged[1].set_simulation_tier.tier);
}

test "queueTierChanges writes its range as the sole producer on a fresh stream" {
    const allocator = std.testing.allocator;

    var data = DataSystem.init(allocator);
    defer data.deinit();
    // Far cognition entity sleeps to dormant; near one stays cognition (no command).
    const far: i32 = 4 + @as(i32, kinematic_halo_chunks);
    const sleeper = try makeScoped(&data, .cognition, .{ .x = far, .y = far }, false);
    try keepTierPolicyRow(&data, sleeper);
    try keepTierPolicyRow(&data, try makeScoped(&data, .cognition, .{ .x = 1, .y = 1 }, false));

    // Fresh stream, no prior producer — exercises the prefix_ready=false fallback
    // path that the live pipeline actually hits (queueTierChanges runs first).
    var stream = RangeOutputStream(StructuralCommand).init(allocator);
    defer stream.deinit();

    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    const visible = try ActiveRegion.init(.{ .x = 0, .y = 0 }, .{ .x = 4, .y = 4 });
    try queueTierChangesInline(&sys, &data, visible, &stream);

    const merged = stream.mergedItems();
    try std.testing.expectEqual(@as(usize, 1), merged.len);
    try std.testing.expectEqual(sleeper.index, merged[0].set_simulation_tier.entity.index);
    try std.testing.expectEqual(SimulationTier.lowest, merged[0].set_simulation_tier.tier);

    // Idempotent: applying the command then re-running yields no new command.
    try data.setSimulationTier(sleeper, .lowest);
    var stream2 = RangeOutputStream(StructuralCommand).init(allocator);
    defer stream2.deinit();
    try queueTierChangesInline(&sys, &data, visible, &stream2);
    try std.testing.expectEqual(@as(usize, 0), stream2.mergedItems().len);
}

// ---- Threaded == serial parity ----------------------------------------------

fn fillRealWorkerPopulation(data: *DataSystem, count: usize) !void {
    for (0..count) |index| {
        const e = try data.createEntity();
        try data.setMovementBody(e, .{ .position = .{ .x = @floatFromInt(index), .y = 0 } });
        try data.setCollisionBounds(e, .{ .size = .{ .x = 8, .y = 8 } });
        try data.setAiAgent(e, .{ .active_behavior = if (index % 2 == 0) .pursue else .wander });
        try data.setSimulationMetadata(e, .{ .tier = @fromBackingInt(@intCast(index % 4)), .chunk = .{ .x = @intCast(index % 20), .y = 0 }, .level = @intCast(index % 5), .stagger_phase = @intCast(index % cognition_stagger_n) });
    }
}

/// Builds a mixed-tier population spread over x-chunks and levels for the parity
/// checks: a dormant/kinematic mix so the gathers actually scan, and off-level
/// entities so the cube tier policy produces real demotions.
fn fillParityPopulation(data: *DataSystem, count: usize) !void {
    for (0..count) |index| {
        const e = try data.createEntity();
        const chunk_x: i32 = @intCast(index % 20);
        const x: f32 = @floatFromInt(index);
        try data.setMovementBody(e, .{ .position = .{ .x = x, .y = 0 }, .previous_position = .{ .x = x, .y = 0 } });
        try data.setCollisionBounds(e, .{ .size = .{ .x = 8, .y = 8 } });
        try data.setAiAgent(e, .{ .active_behavior = if (index % 2 == 0) .pursue else .wander });
        // Levels 0–4 fan the cube distance across the bands (level 4 reaches lowest).
        const level: u16 = @intCast(index % 5);
        try data.setWorldLevel(e, level);
        const region = ActiveRegion{ .min = .{ .x = 0, .y = 0 }, .max_exclusive = .{ .x = 2, .y = 8 }, .level = 0 };
        const tier = tierForChunkDistance(region.lodDistance(.{ .x = chunk_x, .y = 0 }, level));
        try data.setSimulationMetadata(e, .{ .tier = tier, .chunk = .{ .x = chunk_x, .y = 0 }, .level = level, .stagger_phase = @intCast(index % cognition_stagger_n) });
    }
}

test "threaded ai gather and think set match serial" {
    const allocator = std.testing.allocator;

    var serial_data = DataSystem.init(allocator);
    defer serial_data.deinit();
    var threaded_data = DataSystem.init(allocator);
    defer threaded_data.deinit();
    const count = scope_range_alignment_items * 6;
    try fillParityPopulation(&serial_data, count);
    try fillParityPopulation(&threaded_data, count);

    var threads = try ThreadSystem.init(allocator, std.testing.io, .{ .max_worker_threads = 2 });
    defer threads.deinit();
    const fixed = ScopeConfig{ .items_per_range = scope_range_alignment_items, .max_worker_threads = 2, .adaptive = false };

    var serial_sys = SimulationScopeSystem.init(allocator);
    defer serial_sys.deinit();
    var threaded_sys = SimulationScopeSystem.init(allocator);
    defer threaded_sys.deinit();

    const region = try ActiveRegion.init(.{ .x = 0, .y = 0 }, .{ .x = 5, .y = 5 });
    const serial = try gatherAiInline(&serial_sys, &serial_data, region);
    try threaded_sys.orderThinkPhases(&threaded_data, region, testThinkGrid(), &threads, fixed);
    const threaded = try threaded_sys.gatherAiPopulations(&threaded_data, region, &threads, fixed);
    try std.testing.expectEqualSlices(u32, serial.population, threaded.population);

    const halo_rows = try allocator.dupe(u32, serial.population);
    defer allocator.free(halo_rows);
    try expectMergedThinkSet(&serial_sys, &serial_data, halo_rows, 0, true);
    try std.testing.expect(serial_sys.ai_cognition_indices.items.len > 0);
    try expectMergedThinkSet(&threaded_sys, &threaded_data, halo_rows, 0, true);
}

test "threaded tier policy matches serial" {
    const allocator = std.testing.allocator;

    var data = DataSystem.init(allocator);
    defer data.deinit();
    // All entities start cognition so the cube policy emits a command for every
    // entity that should sit in a farther band — a dense, non-trivial output.
    // The extra 3 is the last range's short tail, and the inline path's too.
    const population = scope_range_alignment_items * 6 + 3;
    for (0..population) |index| {
        const e = try data.createEntity();
        try data.setMovementBody(e, .{});
        try data.setCollisionResponse(e, .{});
        const level: u16 = if (index % 6 == 0) 2 else 0;
        try data.setSimulationMetadata(e, .{ .tier = .cognition, .chunk = .{ .x = @intCast(index % 20), .y = 0 }, .level = level });
    }

    var threads = try ThreadSystem.init(allocator, std.testing.io, .{ .max_worker_threads = 2 });
    defer threads.deinit();

    var visible = try ActiveRegion.init(.{ .x = 0, .y = 0 }, .{ .x = 2, .y = 8 });
    visible.level = 0;

    var serial_sys = SimulationScopeSystem.init(allocator);
    defer serial_sys.deinit();
    var serial_stream = RangeOutputStream(StructuralCommand).init(allocator);
    defer serial_stream.deinit();
    try queueTierChangesInline(&serial_sys, &data, visible, &serial_stream);

    var threaded_sys = SimulationScopeSystem.init(allocator);
    defer threaded_sys.deinit();
    var threaded_stream = RangeOutputStream(StructuralCommand).init(allocator);
    defer threaded_stream.deinit();
    _ = try threaded_sys.queueTierChanges(&data, visible, &threaded_stream, &threads, .{ .items_per_range = scope_range_alignment_items, .max_worker_threads = 2, .adaptive = false });

    const serial = serial_stream.mergedItems();
    const threaded = threaded_stream.mergedItems();
    try std.testing.expect(serial.len > 0);
    try std.testing.expectEqual(serial.len, threaded.len);
    for (serial, threaded) |s, t| {
        try std.testing.expectEqual(s.set_simulation_tier.entity.index, t.set_simulation_tier.entity.index);
        try std.testing.expectEqual(s.set_simulation_tier.tier, t.set_simulation_tier.tier);
    }
}

test "real worker threads match serial across every scope pass" {
    const allocator = std.testing.allocator;

    var data = DataSystem.init(allocator);
    defer data.deinit();
    var think_data = DataSystem.init(allocator);
    defer think_data.deinit();
    // Rotate the starting tier across all four values: a dormant/kinematic mix so
    // the movement/collision gathers leave the fast path and fan ranges across
    // workers, while the rotation rarely equals the cube-correct tier so the policy
    // emits a dense command stream too.
    const worker_count = scope_range_alignment_items * 8;
    try fillRealWorkerPopulation(&data, worker_count);
    try fillRealWorkerPopulation(&think_data, worker_count);

    var threads = try ThreadSystem.init(allocator, std.testing.io, .{ .max_worker_threads = 2, .items_per_range = scope_range_alignment_items });
    defer threads.deinit();

    const region = try ActiveRegion.init(.{ .x = 0, .y = 0 }, .{ .x = 2, .y = 8 });
    const fixed = ScopeConfig{ .items_per_range = scope_range_alignment_items, .max_worker_threads = 2, .adaptive = false };

    var serial_sys = SimulationScopeSystem.init(allocator);
    defer serial_sys.deinit();
    var threaded_sys = SimulationScopeSystem.init(allocator);
    defer threaded_sys.deinit();

    // Collision gather.
    const col_serial = (try gatherCollisionInline(&serial_sys, &data)).?;
    const col_threaded = (try threaded_sys.gatherCollisionBoundsIndices(&data, &threads, fixed)).indices.?;
    try std.testing.expectEqualSlices(u32, col_serial, col_threaded);

    // AI gather, then the think set over its index.
    const ai_serial = try gatherAiInline(&serial_sys, &data, region);
    try threaded_sys.orderThinkPhases(&think_data, region, testThinkGrid(), &threads, fixed);
    const ai_threaded = try threaded_sys.gatherAiPopulations(&think_data, region, &threads, fixed);
    try std.testing.expectEqualSlices(u32, ai_serial.population, ai_threaded.population);
    const halo_rows = try allocator.dupe(u32, ai_serial.population);
    defer allocator.free(halo_rows);
    try expectMergedThinkSet(&serial_sys, &data, halo_rows, 0, true);
    try expectMergedThinkSet(&threaded_sys, &think_data, halo_rows, 0, true);

    // Tier policy (variable-output producer, dense output).
    var visible = region;
    visible.level = 0;
    var serial_stream = RangeOutputStream(StructuralCommand).init(allocator);
    defer serial_stream.deinit();
    try queueTierChangesInline(&serial_sys, &data, visible, &serial_stream);
    var threaded_stream = RangeOutputStream(StructuralCommand).init(allocator);
    defer threaded_stream.deinit();
    _ = try threaded_sys.queueTierChanges(&data, visible, &threaded_stream, &threads, fixed);
    const tier_serial = serial_stream.mergedItems();
    const tier_threaded = threaded_stream.mergedItems();
    try std.testing.expect(tier_serial.len > 0);
    try std.testing.expectEqual(tier_serial.len, tier_threaded.len);
    for (tier_serial, tier_threaded) |s, t| {
        try std.testing.expectEqual(s.set_simulation_tier.entity.index, t.set_simulation_tier.entity.index);
        try std.testing.expectEqual(s.set_simulation_tier.tier, t.set_simulation_tier.tier);
    }
}

test "warmed scope threaded gathers and tier policy do not allocate (FailingAllocator)" {
    const allocator = std.testing.allocator;

    var data = DataSystem.init(allocator);
    defer data.deinit();
    // Rotating starting tiers (not cube-correct for the region below) so every
    // gather leaves its full-active fast path and the tier policy actually emits
    // commands, exercising the per-range scratch buffers, the merged index lists,
    // and the structural-command stream. Mirrors the population this file's
    // "real worker threads match serial across every scope pass" test uses.
    const population = scope_range_alignment_items * 2;
    for (0..population) |index| {
        const e = try data.createEntity();
        try data.setMovementBody(e, .{ .position = .{ .x = @floatFromInt(index), .y = 0 } });
        try data.setCollisionBounds(e, .{ .size = .{ .x = 8, .y = 8 } });
        try data.setAiAgent(e, .{ .active_behavior = if (index % 2 == 0) .pursue else .wander });
        try data.setSimulationMetadata(e, .{
            .tier = @fromBackingInt(@intCast(index % 4)),
            .chunk = .{ .x = @intCast(index % 20), .y = 0 },
            .level = @intCast(index % 5),
            // Fixed at 0 (not `index % cognition_stagger_n`): that modulus shares a
            // factor with the tier rotation above, so every cognition-tier entity
            // would land on the same non-zero stagger phase and the AI gather would
            // always come back empty. A constant phase keeps the halo/tier filtering
            // real while guaranteeing some cognition agents match stagger_step 0.
            .stagger_phase = 0,
        });
    }

    var threads = try ThreadSystem.init(allocator, std.testing.io, .{ .max_worker_threads = 0 });
    defer threads.deinit();

    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();

    var stream = RangeOutputStream(StructuralCommand).init(allocator);
    defer stream.deinit();

    const ai_region = try ActiveRegion.init(.{ .x = 0, .y = 0 }, .{ .x = 5, .y = 5 });
    var visible_region = try ActiveRegion.init(.{ .x = 0, .y = 0 }, .{ .x = 2, .y = 8 });
    visible_region.level = 0;

    // Warm-up pass with the real allocator: sizes the per-range gather/command
    // scratch, the merged index lists, and the structural-command stream to this
    // step's shape (data does not change afterward, so re-running is identical).
    const warm_collision = try sys.gatherCollisionBoundsIndices(&data, &threads, .{});
    try std.testing.expect(warm_collision.indices != null);
    try sys.reserveAiRows(data.ai_agents.len());
    try sys.orderThinkPhases(&data, ai_region, testThinkGrid(), &threads, .{});
    const warm_ai = try sys.gatherAiPopulations(&data, ai_region, &threads, .{});
    try std.testing.expect(warm_ai.population.len > 0);
    var warm_think: std.ArrayList(u32) = .empty;
    defer warm_think.deinit(allocator);
    try warm_think.appendSlice(allocator, sys.mergeThinkSet(&data, 0));
    try std.testing.expect(warm_think.items.len > 0);
    _ = try sys.queueTierChanges(&data, visible_region, &stream, &threads, .{});
    try std.testing.expect(stream.mergedItems().len > 0);

    // Reset the stream's write state (retains capacity) so the failing-allocator
    // pass re-appends its range the same way queueTierChanges does every step.
    stream.clearRetainingCapacity();

    const original_sys_allocator = sys.allocator;
    const original_thread_allocator = threads.allocator;
    const original_stream_allocator = stream.allocator;
    var failing_allocator = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    sys.allocator = failing_allocator.allocator();
    threads.allocator = failing_allocator.allocator();
    stream.allocator = failing_allocator.allocator();
    defer {
        sys.allocator = original_sys_allocator;
        threads.allocator = original_thread_allocator;
        stream.allocator = original_stream_allocator;
    }

    const collision = try sys.gatherCollisionBoundsIndices(&data, &threads, .{});
    try std.testing.expectEqualSlices(u32, warm_collision.indices.?, collision.indices.?);
    const ai_result = try sys.gatherAiPopulations(&data, ai_region, &threads, .{});
    try std.testing.expectEqualSlices(u32, warm_ai.population, ai_result.population);
    try std.testing.expectEqualSlices(u32, warm_think.items, sys.mergeThinkSet(&data, 0));
    _ = try sys.queueTierChanges(&data, visible_region, &stream, &threads, .{});
    try std.testing.expect(stream.mergedItems().len > 0);
}

test "after reserve, threaded gathers and tier policy at 32- then 16-item ranges allocate nothing and match serial" {
    // Movement windows and `range_tallies` follow `reserve`. The AI index lists
    // follow `reserveAiRows`. Both run before the failing allocator, with no warm pass.
    const allocator = std.testing.allocator;

    // Each scope system owns think trees through `think_key_pos` on its DataSystem,
    // so the serial and threaded runs use separate stores with the same fixture.
    var serial_data = DataSystem.init(allocator);
    defer serial_data.deinit();
    var data = DataSystem.init(allocator);
    defer data.deinit();
    // Rotating starting tiers (as in the real-worker parity test) so every gather leaves
    // its full-active fast path and the tier policy emits a dense command stream. Not a
    // range multiple, so the last range is a short tail.
    const population = scope_range_alignment_items * 8 + 3;
    try fillThreadedGatherFixture(&serial_data, population);
    try fillThreadedGatherFixture(&data, population);

    var threads = try ThreadSystem.init(allocator, std.testing.io, .{ .max_worker_threads = 2 });
    defer threads.deinit();

    const ai_region = try ActiveRegion.init(.{ .x = 0, .y = 0 }, .{ .x = 5, .y = 5 });
    var visible_region = try ActiveRegion.init(.{ .x = 0, .y = 0 }, .{ .x = 2, .y = 8 });
    visible_region.level = 0;

    // Inline reference.
    var serial_sys = SimulationScopeSystem.init(allocator);
    defer serial_sys.deinit();
    const col_serial = (try gatherCollisionInline(&serial_sys, &serial_data)).?;
    const ai_serial = try gatherAiInline(&serial_sys, &serial_data, ai_region);
    // `expectMergedThinkSet` reserves AI rows and can move `ai_population_indices`.
    const halo_serial = try allocator.dupe(u32, ai_serial.population);
    defer allocator.free(halo_serial);
    try serial_sys.reserveAiRows(serial_data.ai_agents.len());
    const think_serial = try allocator.dupe(u32, serial_sys.mergeThinkSet(&serial_data, 0));
    defer allocator.free(think_serial);
    var serial_stream = RangeOutputStream(StructuralCommand).init(allocator);
    defer serial_stream.deinit();
    try queueTierChangesInline(&serial_sys, &serial_data, visible_region, &serial_stream);
    const tier_serial = serial_stream.mergedItems();
    try std.testing.expect(tier_serial.len > 0);

    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    try sys.reserve(population);
    try sys.reserveAiRows(population);
    try sys.reserveThinkOrder(data.slots.items.len, population);
    try sys.orderThinkPhases(&data, ai_region, testThinkGrid(), &threads, .{});
    var stream = RangeOutputStream(StructuralCommand).init(allocator);
    defer stream.deinit();
    try stream.reserve(maxRangeCount(population, scope_range_alignment_items), population);

    const original_sys_allocator = sys.allocator;
    const original_thread_allocator = threads.allocator;
    const original_stream_allocator = stream.allocator;
    var failing_allocator = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0, .resize_fail_index = 0 });
    sys.allocator = failing_allocator.allocator();
    threads.allocator = failing_allocator.allocator();
    stream.allocator = failing_allocator.allocator();
    defer {
        sys.allocator = original_sys_allocator;
        threads.allocator = original_thread_allocator;
        stream.allocator = original_stream_allocator;
    }

    for ([_]usize{ 32, 16 }) |items_per_range| {
        const config = ScopeConfig{ .items_per_range = items_per_range, .max_worker_threads = 2, .adaptive = false };
        const collision = try sys.gatherCollisionBoundsIndices(&data, &threads, config);
        try std.testing.expectEqualSlices(u32, col_serial, collision.indices.?);

        const ai_result = try sys.gatherAiPopulations(&data, ai_region, &threads, config);
        try std.testing.expectEqualSlices(u32, halo_serial, ai_result.population);
        try std.testing.expectEqualSlices(u32, think_serial, sys.mergeThinkSet(&data, 0));

        stream.clearRetainingCapacity();
        _ = try sys.queueTierChanges(&data, visible_region, &stream, &threads, config);
        const tier_threaded = stream.mergedItems();
        try std.testing.expectEqual(tier_serial.len, tier_threaded.len);
        for (tier_serial, tier_threaded) |want, got| {
            try std.testing.expectEqual(want.set_simulation_tier.entity.index, got.set_simulation_tier.entity.index);
            try std.testing.expectEqual(want.set_simulation_tier.tier, got.set_simulation_tier.tier);
        }
    }
    try std.testing.expectEqual(@as(usize, 0), failing_allocator.allocations);
}

test "scope reserve makes the first single-range threaded gathers and tier policy allocation-free" {
    const allocator = std.testing.allocator;

    var data = DataSystem.init(allocator);
    defer data.deinit();
    // Same rotating-tier shape as the warmed proof above, so every pass leaves its
    // full-active fast path, at a population that is not a range multiple.
    const population: usize = 40;
    for (0..population) |index| {
        const e = try data.createEntity();
        try data.setMovementBody(e, .{ .position = .{ .x = @floatFromInt(index), .y = 0 } });
        try data.setCollisionBounds(e, .{ .size = .{ .x = 8, .y = 8 } });
        try data.setAiAgent(e, .{ .active_behavior = .wander });
        try data.setSimulationMetadata(e, .{
            .tier = @fromBackingInt(@intCast(index % 4)),
            .chunk = .{ .x = @intCast(index % 20), .y = 0 },
            .level = @intCast(index % 5),
            .stagger_phase = 0,
        });
    }

    // 0 workers: the whole population runs as one inline range (slot 0).
    var threads = try ThreadSystem.init(allocator, std.testing.io, .{ .max_worker_threads = 0 });
    defer threads.deinit();
    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    try sys.reserve(population);
    try sys.reserveAiRows(population);
    var stream = RangeOutputStream(StructuralCommand).init(allocator);
    defer stream.deinit();
    try stream.reserve(1, population);

    const ai_region = try ActiveRegion.init(.{ .x = 0, .y = 0 }, .{ .x = 5, .y = 5 });
    var visible_region = try ActiveRegion.init(.{ .x = 0, .y = 0 }, .{ .x = 2, .y = 8 });
    visible_region.level = 0;
    try sys.orderThinkPhases(&data, ai_region, testThinkGrid(), &threads, .{});

    const original_sys_allocator = sys.allocator;
    const original_thread_allocator = threads.allocator;
    const original_stream_allocator = stream.allocator;
    var failing_allocator = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0, .resize_fail_index = 0 });
    sys.allocator = failing_allocator.allocator();
    threads.allocator = failing_allocator.allocator();
    stream.allocator = failing_allocator.allocator();
    defer {
        sys.allocator = original_sys_allocator;
        threads.allocator = original_thread_allocator;
        stream.allocator = original_stream_allocator;
    }

    const collision = try sys.gatherCollisionBoundsIndices(&data, &threads, .{});
    try std.testing.expect(collision.indices != null);
    const ai_result = try sys.gatherAiPopulations(&data, ai_region, &threads, .{});
    try std.testing.expect(ai_result.population.len > 0);
    try std.testing.expect(sys.mergeThinkSet(&data, 0).len > 0);
    _ = try sys.queueTierChanges(&data, visible_region, &stream, &threads, .{});
    try std.testing.expect(stream.mergedItems().len > 0);
    try std.testing.expectEqual(@as(usize, 0), failing_allocator.allocations);
}

// `count` cognition-tier AI agents over 3 x 2 chunks of the test grid on two levels, of every
// faction, at every stagger phase, some `always_active`.
fn fillCognitionPopulation(data: *DataSystem, count: usize) !void {
    const chunk_world: f32 = 512;
    var prng = std.Random.DefaultPrng.init(0xc0_9417);
    const random = prng.random();
    for (0..count) |index| {
        const e = try data.createEntity();
        const position = math.Vec2{ .x = random.float(f32) * 3 * chunk_world, .y = random.float(f32) * 2 * chunk_world };
        try data.setMovementBody(e, .{ .position = position, .previous_position = position });
        try data.setAiAgent(e, .{ .active_behavior = .wander });
        try data.setFaction(e, @fromBackingInt(@intCast(index % 4)));
        try data.setWorldLevel(e, @intCast(index / 3 % 2));
        try data.setSimulationMetadata(e, .{ .tier = .cognition, .stagger_phase = @intCast(index % cognition_stagger_n), .always_active = index % 13 == 0 });
    }
}

// `count` cognition-tier AI agents in one chunk of the test grid on one level, of every
// faction, at every stagger phase, some `always_active`.
fn fillDenseCognitionPopulation(data: *DataSystem, count: usize) !void {
    const chunk_world: f32 = 512;
    var prng = std.Random.DefaultPrng.init(0xd3_95e1);
    const random = prng.random();
    for (0..count) |index| {
        const e = try data.createEntity();
        const position = math.Vec2{ .x = random.float(f32) * chunk_world, .y = random.float(f32) * chunk_world };
        try data.setMovementBody(e, .{ .position = position, .previous_position = position });
        try data.setAiAgent(e, .{ .active_behavior = .wander });
        try data.setFaction(e, @fromBackingInt(@intCast(index % 4)));
        try data.setSimulationMetadata(e, .{ .tier = .cognition, .stagger_phase = @intCast(index % cognition_stagger_n), .always_active = index % 13 == 0 });
    }
}

test "the think set reads the phases the index was built with" {
    const allocator = std.testing.allocator;
    var data = DataSystem.init(allocator);
    defer data.deinit();
    try fillDenseCognitionPopulation(&data, 40);
    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    const halo = (try gatherAiInline(&sys, &data, null)).population;
    try std.testing.expectEqual(data.ai_agents.len(), halo.len);
    try sys.reserveAiRows(data.ai_agents.len());
    const ordered = try allocator.dupe(u32, sys.mergeThinkSet(&data, 1));
    defer allocator.free(ordered);
    // A later metadata write does not change the phases the order already packed.
    for (data.aiAgentSliceConst().entities) |entity| try data.setSimulationMetadata(entity, .{ .tier = .cognition, .stagger_phase = 1 });
    try std.testing.expect(ordered.len < 40 and ordered.len > 0);
    try std.testing.expectEqualSlices(u32, ordered, sys.mergeThinkSet(&data, 1));
}

const Faction = @import("../faction.zig").Faction;

const ThinkMergeHold = struct {
    data: DataSystem,
    sys: SimulationScopeSystem,
    threads: ThreadSystem,

    fn deinit(self: *ThinkMergeHold) void {
        self.threads.deinit();
        self.sys.deinit();
        self.data.deinit();
    }
};

fn thinkMergeHold(allocator: std.mem.Allocator, region: ?ActiveRegion) !ThinkMergeHold {
    var data = DataSystem.init(allocator);
    errdefer data.deinit();
    const Spec = struct {
        x: ?f32,
        faction: ?Faction,
        phase: u8,
        always_active: bool,
    };
    const specs = [_]Spec{
        .{ .x = 0, .faction = .ally, .phase = 0, .always_active = false },
        .{ .x = 0, .faction = .hostile, .phase = 1, .always_active = false },
        .{ .x = 0, .faction = .ally, .phase = 2, .always_active = true },
        .{ .x = 32, .faction = .ally, .phase = 0, .always_active = false },
        .{ .x = null, .faction = null, .phase = 0, .always_active = false },
        .{ .x = 0, .faction = .ally, .phase = 0, .always_active = false },
        .{ .x = 256, .faction = .ally, .phase = 0, .always_active = false },
        .{ .x = 0, .faction = .hostile, .phase = 0, .always_active = false },
    };
    const grid = thinkOrderGrid();
    for (specs) |spec| {
        const entity = try data.createEntity();
        if (spec.x) |x| {
            const position = math.Vec2{ .x = x, .y = 0 };
            try data.setMovementBody(entity, .{ .position = position, .previous_position = position });
        }
        try data.setAiAgent(entity, .{});
        if (spec.faction) |faction| try data.setFaction(entity, faction);
        if (spec.x) |x| {
            const cell = math.worldPosToCell(x, grid.cell_size, grid.cells_x);
            const chunk_x: i32 = @intCast(cell / grid.cells_per_chunk);
            try data.setSimulationMetadata(entity, .{
                .tier = .cognition,
                .chunk = .{ .x = chunk_x, .y = 0 },
                .stagger_phase = spec.phase,
                .always_active = spec.always_active,
            });
        }
    }
    const agents = data.aiAgentSliceConst();
    try std.testing.expectEqual(@as(u32, 0), agents.entities[0].index);
    try std.testing.expectEqual(@as(u32, 1), agents.entities[1].index);
    try std.testing.expectEqual(@as(usize, 1), data.movementBodyDenseIndex(agents.entities[1]).?);

    var sys = SimulationScopeSystem.init(allocator);
    errdefer sys.deinit();
    try sys.reserveAiRows(data.ai_agents.len());
    var threads = try inlineThreads();
    errdefer threads.deinit();
    try sys.orderThinkPhases(&data, region, grid, &threads, .{});
    return .{ .data = data, .sys = sys, .threads = threads };
}

fn entityOrder(agents: ConstAiAgentSlice, rows: []const u32, out: []u32) void {
    for (rows, out) |row, *entity| entity.* = agents.entities[row].index;
}

fn absentEntity(agents: ConstAiAgentSlice, rows: []const u32, entity_index: u32) bool {
    for (rows) |row| if (agents.entities[row].index == entity_index) return false;
    return true;
}

test "the think set merge matches the index cell-major phase set" {
    const allocator = std.testing.allocator;
    const region = try ActiveRegion.init(.{ .x = 0, .y = 0 }, .{ .x = 1, .y = 1 });
    var held = try thinkMergeHold(allocator, region);
    defer held.deinit();
    _ = (try held.sys.gatherAiPopulations(&held.data, region, &held.threads, .{})).population;
    const step0 = held.sys.mergeThinkSet(&held.data, 0);
    try std.testing.expectEqualSlices(u32, &.{ 0, 2, 5, 3, 7, 6 }, step0);
    try std.testing.expect(absentEntity(held.data.aiAgentSliceConst(), step0, 1));
    try std.testing.expect(absentEntity(held.data.aiAgentSliceConst(), step0, 4));

    const agents_before = held.data.aiAgentSliceConst();
    var entities: [6]EntityId = undefined;
    for (step0, 0..) |ai_row, rank| entities[rank] = agents_before.entities[ai_row];
    try held.sys.packThinkSpan(&held.data, &held.threads, .{});
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2, 3, 4, 5 }, held.sys.ai_cognition_indices.items);
    const agents = held.data.aiAgentSliceConst();
    for (held.sys.ai_cognition_indices.items, entities) |ai_row, entity| {
        try std.testing.expect(agents.entities[ai_row].eql(entity));
    }

    var open_held = try thinkMergeHold(allocator, null);
    defer open_held.deinit();
    _ = try open_held.sys.gatherAiPopulations(&open_held.data, null, &open_held.threads, .{});
    const open = open_held.sys.mergeThinkSet(&open_held.data, 0);
    try std.testing.expectEqualSlices(u32, &.{ 0, 2, 5, 3, 7, 6 }, open);
    try std.testing.expect(absentEntity(open_held.data.aiAgentSliceConst(), open, 4));
}

test "after reserve, the think set merge allocates nothing" {
    const allocator = std.testing.allocator;
    const region = try ActiveRegion.init(.{ .x = 0, .y = 0 }, .{ .x = 1, .y = 1 });
    var held = try thinkMergeHold(allocator, region);
    defer held.deinit();
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0, .resize_fail_index = 0 });
    const saved = held.sys.allocator;
    held.sys.allocator = failing.allocator();
    defer held.sys.allocator = saved;
    const step0 = held.sys.mergeThinkSet(&held.data, 0);
    try std.testing.expectEqual(@as(usize, 0), failing.allocations);
    try std.testing.expectEqualSlices(u32, &.{ 0, 2, 5, 3, 7, 6 }, step0);
    try std.testing.expect(absentEntity(held.data.aiAgentSliceConst(), step0, 1));
    try std.testing.expect(absentEntity(held.data.aiAgentSliceConst(), step0, 4));
}

fn phaseRunIsCellMajor(sys: *const SimulationScopeSystem, begin: u32, end: u32) !void {
    if (end <= begin) return;
    var previous: ?u128 = null;
    var seen: u32 = 0;
    var index: u32 = 0;
    for (sys.groups) |group| {
        var leaf = group.head;
        var slot: u32 = 0;
        while (leaf != think_tree.node_absent) {
            const node = &sys.leaves.items[leaf];
            while (slot < node.len) : (slot += 1) {
                if (index >= begin and index < end) {
                    const key = node.keys[slot];
                    if (previous) |prior| try std.testing.expect(prior <= key);
                    previous = key;
                    seen += 1;
                }
                index += 1;
            }
            leaf = node.next;
            slot = 0;
        }
    }
    try std.testing.expectEqual(end - begin, seen);
}

test "think set phase runs are contiguous and cell-major" {
    const allocator = std.testing.allocator;
    var data = DataSystem.init(allocator);
    defer data.deinit();
    data.setStaggerCellGrid(32, 8, 8);
    var spawned: [4]EntityId = undefined;
    for (&spawned) |*entity| {
        entity.* = try data.createEntity();
        try data.setMovementBody(entity.*, .{ .position = .{ .x = 0, .y = 0 }, .previous_position = .{ .x = 0, .y = 0 } });
        try data.setAiAgent(entity.*, .{});
        try data.commitStaggerPhase(entity.*);
    }
    var phases = [_]bool{ false, false, false, false };
    for (spawned) |entity| {
        const phase = data.movement_bodies.scopeMetadataAt(data.movementBodyDenseIndex(entity).?).stagger_phase;
        try std.testing.expect(phase < 4);
        phases[phase] = true;
    }
    for (phases) |present| try std.testing.expect(present);

    const outside = try data.createEntity();
    try data.setMovementBody(outside, .{ .position = .{ .x = 0, .y = 0 }, .previous_position = .{ .x = 0, .y = 0 } });
    try data.setAiAgent(outside, .{});
    try data.setSimulationMetadata(outside, .{ .tier = .cognition, .chunk = .{ .x = 30, .y = 30 }, .stagger_phase = 2 });
    const boss = try data.createEntity();
    try data.setMovementBody(boss, .{ .position = .{ .x = 64, .y = 64 }, .previous_position = .{ .x = 64, .y = 64 } });
    try data.setAiAgent(boss, .{});
    try data.setSimulationMetadata(boss, .{ .tier = .cognition, .chunk = .{ .x = 40, .y = 40 }, .stagger_phase = 1, .always_active = true });

    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    var threads = try inlineThreads();
    defer threads.deinit();
    const region = try ActiveRegion.init(.{ .x = 0, .y = 0 }, .{ .x = 5, .y = 5 });
    try sys.orderThinkPhases(&data, region, testThinkGrid(), &threads, .{});

    const agents = data.aiAgentSliceConst();
    var row: u32 = 0;
    var aa_count: usize = 0;
    while (row < agents.entities.len) : (row += 1) {
        if (!agents.always_active[row]) continue;
        aa_count += 1;
    }
    try std.testing.expectEqual(sys.group_end[0], @as(u32, @intCast(aa_count)));
    const cognition_band: usize = @intCast(@backingInt(SimulationTier.cognition));
    for (0..4) |phase| {
        const phase_id: u8 = @intCast(phase);
        const group = 1 + cognition_band * @as(usize, band_residue_n) + phase;
        const start = sys.group_end[group - 1];
        const end = sys.group_end[group];
        var phase_count: usize = 0;
        row = 0;
        while (row < agents.entities.len) : (row += 1) {
            if (agents.always_active[row] or agents.tier[row] != .cognition or agents.stagger_phase[row] != phase_id) continue;
            phase_count += 1;
        }
        try std.testing.expectEqual(@as(u32, @intCast(phase_count)), end - start);
        try phaseRunIsCellMajor(&sys, start, end);
    }
    try phaseRunIsCellMajor(&sys, 0, sys.group_end[0]);

    const population = (try sys.gatherAiPopulations(&data, region, &threads, .{})).population;
    try std.testing.expectEqual(agents.entities.len, population.len);
    for (population, 0..) |index, item| try std.testing.expectEqual(@as(u32, @intCast(item)), index);
    var saw_outside = false;
    for (population) |index| {
        if (agents.entities[index].eql(outside)) saw_outside = true;
    }
    try std.testing.expect(saw_outside);
}

test "think order phase runs bound empty and split groups" {
    const allocator = std.testing.allocator;
    var threads = try inlineThreads();
    defer threads.deinit();

    var empty = DataSystem.init(allocator);
    defer empty.deinit();
    var empty_sys = SimulationScopeSystem.init(allocator);
    defer empty_sys.deinit();
    try empty_sys.orderThinkPhases(&empty, null, testThinkGrid(), &threads, .{});
    _ = try empty_sys.gatherAiPopulations(&empty, null, &threads, .{});
    try std.testing.expectEqual(@as(u32, 0), empty_sys.group_end[0]);
    try std.testing.expectEqual(@as(u32, 0), empty_sys.group_end[think_group_count - 1]);

    const Spec = struct {
        tier: SimulationTier,
        always_active: bool,
        phase: u8,
        chunk_x: i32,
        chunk_y: i32,
        previous_x: f32,
        previous_y: f32,
        at: usize,
    };
    // Created out of leaf order. `at` is the leaf position, not the store row.
    const specs = [_]Spec{
        .{ .tier = .cognition, .always_active = false, .phase = 3, .chunk_x = 3, .chunk_y = 3, .previous_x = 0, .previous_y = 0, .at = 6 },
        .{ .tier = .locomotion, .always_active = true, .phase = 0, .chunk_x = 1, .chunk_y = 1, .previous_x = 0, .previous_y = 0, .at = 0 },
        .{ .tier = .cognition, .always_active = false, .phase = 2, .chunk_x = 30, .chunk_y = 30, .previous_x = 0, .previous_y = 0, .at = 4 },
        .{ .tier = .cognition, .always_active = false, .phase = 0, .chunk_x = 0, .chunk_y = 0, .previous_x = 0, .previous_y = 0, .at = 3 },
        .{ .tier = .cognition, .always_active = true, .phase = 0, .chunk_x = 40, .chunk_y = 40, .previous_x = 320, .previous_y = 320, .at = 2 },
        .{ .tier = .cognition, .always_active = false, .phase = 2, .chunk_x = 2, .chunk_y = 2, .previous_x = 0, .previous_y = 0, .at = 5 },
        .{ .tier = .cognition, .always_active = true, .phase = 0, .chunk_x = 1, .chunk_y = 1, .previous_x = 0, .previous_y = 0, .at = 1 },
    };
    var data = DataSystem.init(allocator);
    defer data.deinit();
    var created: [specs.len]EntityId = undefined;
    var ids: [specs.len]EntityId = undefined;
    for (specs, 0..) |spec, created_index| {
        const id = try data.createEntity();
        try data.setMovementBody(id, .{
            .position = .{ .x = spec.previous_x, .y = spec.previous_y },
            .previous_position = .{ .x = spec.previous_x, .y = spec.previous_y },
        });
        try data.setAiAgent(id, .{});
        try data.setSimulationMetadata(id, .{
            .tier = spec.tier,
            .chunk = .{ .x = spec.chunk_x, .y = spec.chunk_y },
            .stagger_phase = spec.phase,
            .always_active = spec.always_active,
        });
        created[created_index] = id;
        ids[spec.at] = id;
    }
    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    const region = try ActiveRegion.init(.{ .x = 0, .y = 0 }, .{ .x = 5, .y = 5 });
    try sys.orderThinkPhases(&data, region, testThinkGrid(), &threads, .{});
    const agents = data.aiAgentSliceConst();
    try std.testing.expectEqual(ids.len, agents.entities.len);
    for (created, 0..) |id, row| try std.testing.expect(agents.entities[row].eql(id));
    var leaf_entities: [specs.len]u32 = undefined;
    var leaf_count: usize = 0;
    for (sys.groups) |group| {
        var leaf = group.head;
        var slot: usize = 0;
        while (leaf != think_tree.node_absent) {
            const node = &sys.leaves.items[leaf];
            while (slot < node.len) : (slot += 1) {
                leaf_entities[leaf_count] = think_tree.entityOf(node.keys[slot]);
                leaf_count += 1;
            }
            leaf = node.next;
            slot = 0;
        }
    }
    try std.testing.expectEqual(ids.len, leaf_count);
    for (ids, leaf_entities) |id, entity| try std.testing.expectEqual(id.index, entity);
    try std.testing.expectEqual(@as(u32, 3), sys.group_end[0]);
    const cognition_band: usize = @intCast(@backingInt(SimulationTier.cognition));
    const phase0 = 1 + cognition_band * @as(usize, band_residue_n);
    try std.testing.expectEqual(@as(u32, 3), sys.group_end[phase0 - 1]);
    try std.testing.expectEqual(@as(u32, 4), sys.group_end[phase0]);
    try std.testing.expectEqual(@as(u32, 4), sys.group_end[phase0 + 1]);
    try std.testing.expectEqual(@as(u32, 6), sys.group_end[phase0 + 2]);
    try std.testing.expectEqual(@as(u32, 7), sys.group_end[phase0 + 3]);
    try phaseRunIsCellMajor(&sys, 0, sys.group_end[0]);
    try phaseRunIsCellMajor(&sys, sys.group_end[phase0 - 1], sys.group_end[phase0 + 3]);
    const population = (try sys.gatherAiPopulations(&data, region, &threads, .{})).population;
    try std.testing.expectEqual(@as(usize, 7), population.len);
    for (population, 0..) |index, item| try std.testing.expectEqual(@as(u32, @intCast(item)), index);
}

test "think order leaves an unchanged key unpermuted" {
    const allocator = std.testing.allocator;
    var data = DataSystem.init(allocator);
    defer data.deinit();
    var entities: [4]EntityId = undefined;
    const gains = [_]f32{ 1, 2, 3, 4 };
    for (gains, 0..) |gain, index| {
        const entity = try data.createEntity();
        const x: f32 = @floatFromInt(index * 64);
        try data.setMovementBody(entity, .{
            .position = .{ .x = x, .y = 0 },
            .previous_position = .{ .x = x, .y = 0 },
        });
        try data.setAiAgent(entity, .{ .gain_wander = gain });
        try data.setSimulationMetadata(entity, .{ .tier = .cognition, .stagger_phase = 0 });
        entities[index] = entity;
    }
    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    var threads = try inlineThreads();
    defer threads.deinit();
    try sys.orderThinkPhases(&data, null, testThinkGrid(), &threads, .{});
    var rows: [4]u32 = undefined;
    const agents = data.aiAgentSliceConst();
    for (entities, 0..) |entity, index| {
        rows[index] = data.slots.items[entity.index].ai_agent_index.?;
        try std.testing.expectEqual(gains[index], agents.gain_wanders[rows[index]]);
    }
    data.think_motion_rows.clearRetainingCapacity();
    data.think_key_dirty.clearRetainingCapacity();
    try sys.orderThinkPhases(&data, null, testThinkGrid(), &threads, .{});
    for (entities, 0..) |entity, index| {
        const row = data.slots.items[entity.index].ai_agent_index.?;
        try std.testing.expectEqual(rows[index], row);
        try std.testing.expectEqual(gains[index], data.aiAgentSliceConst().gain_wanders[row]);
    }
    var body = data.movementBodyConst(entities[3]).?;
    body.position = .{ .x = 0, .y = 0 };
    body.previous_position = .{ .x = 0, .y = 0 };
    try data.setMovementBody(entities[3], body);
    try sys.orderThinkPhases(&data, null, testThinkGrid(), &threads, .{});
    for (entities, 0..) |entity, index| {
        const row = data.slots.items[entity.index].ai_agent_index.?;
        try std.testing.expectEqual(rows[index], row);
        try std.testing.expectEqual(gains[index], data.aiAgentSliceConst().gain_wanders[row]);
    }
    try sys.reserveAiRows(data.ai_agents.len());
    const due = sys.mergeThinkSet(&data, 0);
    try std.testing.expectEqualSlices(u32, &.{ rows[0], rows[3], rows[1], rows[2] }, due);
    const cognition_band: usize = @intCast(@backingInt(SimulationTier.cognition));
    const phase0 = 1 + cognition_band * @as(usize, band_residue_n);
    try std.testing.expectEqual(@as(u32, 0), sys.group_end[phase0 - 1]);
    try std.testing.expectEqual(@as(u32, 4), sys.group_end[phase0]);
}

fn thinkLeafOf(sys: *const SimulationScopeSystem, entity_index: u32) ?ThinkKeyPos {
    for (sys.groups) |group| {
        var leaf = group.head;
        var slot: usize = 0;
        while (leaf != think_tree.node_absent) {
            const node = &sys.leaves.items[leaf];
            while (slot < node.len) : (slot += 1) {
                if (think_tree.entityOf(node.keys[slot]) == entity_index) {
                    return .{ .leaf = leaf, .slot = @intCast(slot) };
                }
            }
            leaf = node.next;
            slot = 0;
        }
    }
    return null;
}

fn thinkKeyCount(sys: *const SimulationScopeSystem, entity_index: u32) usize {
    var count: usize = 0;
    for (sys.groups) |group| {
        var leaf = group.head;
        var slot: usize = 0;
        while (leaf != think_tree.node_absent) {
            const node = &sys.leaves.items[leaf];
            while (slot < node.len) : (slot += 1) {
                if (think_tree.entityOf(node.keys[slot]) == entity_index) count += 1;
            }
            leaf = node.next;
            slot = 0;
        }
    }
    return count;
}

test "think order deletes a displaced entity that was destroyed" {
    const allocator = std.testing.allocator;
    var data = DataSystem.init(allocator);
    defer data.deinit();
    const id = try data.createEntity();
    try data.setMovementBody(id, .{
        .position = .{ .x = 0, .y = 0 },
        .previous_position = .{ .x = 0, .y = 0 },
        .velocity = .{ .x = 32, .y = 0 },
    });
    try data.setAiAgent(id, .{});
    try data.setSimulationMetadata(id, .{ .tier = .cognition, .stagger_phase = 0 });
    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    var threads = try inlineThreads();
    defer threads.deinit();
    try sys.orderThinkPhases(&data, null, testThinkGrid(), &threads, .{});
    var movement = @import("movement.zig").MovementSystem.init();
    _ = try movement.update(&data, &threads, 1, .{});
    try std.testing.expect(data.think_motion_rows.items[0].eql(id));
    try std.testing.expect(try data.destroyEntity(id));
    try std.testing.expect(data.think_motion_rows.items[0].eql(id));
    try sys.orderThinkPhases(&data, null, testThinkGrid(), &threads, .{});
    try std.testing.expect(thinkLeafOf(&sys, id.index) == null);
    try sys.reserveAiRows(1);
    try std.testing.expectEqual(@as(usize, 0), sys.mergeThinkSet(&data, 0).len);
}

test "think order removes every destroyed keyed id at the collect key bound" {
    const allocator = std.testing.allocator;
    var data = DataSystem.init(allocator);
    defer data.deinit();
    const keyed_count = 3;
    var ids: [keyed_count]EntityId = undefined;
    for (&ids) |*id| {
        id.* = try data.createEntity();
        try data.setMovementBody(id.*, .{
            .position = .{ .x = 0, .y = 0 },
            .previous_position = .{ .x = 0, .y = 0 },
            .velocity = .{ .x = 32, .y = 0 },
        });
        try data.setAiAgent(id.*, .{});
        try data.setSimulationMetadata(id.*, .{ .tier = .cognition, .stagger_phase = 0 });
    }
    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    var threads = try inlineThreads();
    defer threads.deinit();
    try sys.orderThinkPhases(&data, null, testThinkGrid(), &threads, .{});
    var movement = @import("movement.zig").MovementSystem.init();
    _ = try movement.update(&data, &threads, 1, .{});
    try std.testing.expectEqual(@as(usize, keyed_count), data.think_motion_rows.items.len);
    for (ids) |id| try std.testing.expect(try data.destroyEntity(id));
    try std.testing.expectEqual(@as(usize, 0), data.ai_agents.len());
    try std.testing.expectEqual(@as(usize, 0), sys.ai_rows_reserved);
    var keyed_removals: usize = 0;
    for (sys.groups) |group| keyed_removals += group.count;
    try std.testing.expectEqual(@as(usize, keyed_count), keyed_removals);
    // Drop leftover insert capacity. A live-AI-only bound is 0 here and cannot
    // hold the keyed removals; the collect bound is live places plus occupancy.
    sys.think_keys.deinit(allocator);
    sys.think_keys = .empty;
    const live_places: usize = 0;
    const key_bound = live_places * 2 + keyed_removals;
    try std.testing.expectEqual(keyed_count, key_bound);
    try sys.orderThinkPhases(&data, null, testThinkGrid(), &threads, .{});
    try std.testing.expect(sys.think_keys.capacity >= key_bound);
    for (ids) |id| try std.testing.expect(thinkLeafOf(&sys, id.index) == null);
    try sys.reserveAiRows(1);
    try std.testing.expectEqual(@as(usize, 0), sys.mergeThinkSet(&data, 0).len);
}

test "reserveAiRows covers collect think_keys occupancy without capacity rounding" {
    const allocator = std.testing.allocator;
    var data = DataSystem.init(allocator);
    defer data.deinit();
    // After the first reserve, drop slack to 3 * first. A later reserve of `second`
    // that still ensures only 2 * second fits in that slack and leaves collect short.
    const first: usize = 8;
    const second: usize = 12;
    for (0..first) |_| {
        const entity = try data.createEntity();
        try data.setMovementBody(entity, .{
            .position = .{ .x = 8, .y = 8 },
            .previous_position = .{ .x = 8, .y = 8 },
        });
        try data.setAiAgent(entity, .{});
        try data.setSimulationMetadata(entity, .{ .tier = .cognition, .always_active = true });
    }
    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    try data.reserveThinkKeySlots(data.slots.items.len);
    try data.reserveThinkMotion(data.movement_bodies.len());
    try sys.reserveThinkOrder(data.slots.items.len, first);
    try sys.reserveAiRows(first);
    try std.testing.expectEqual(first, sys.ai_rows_reserved);
    try dropThinkKeysRounding(&sys, allocator, sys.ai_rows_reserved);
    var threads = try inlineThreads();
    defer threads.deinit();
    try sys.orderThinkPhases(&data, null, testThinkGrid(), &threads, .{});
    var keyed: usize = 0;
    for (sys.groups) |group| keyed += group.count;
    try std.testing.expectEqual(first, keyed);

    for (0..second - first) |_| {
        const entity = try data.createEntity();
        try data.setMovementBody(entity, .{
            .position = .{ .x = 16, .y = 16 },
            .previous_position = .{ .x = 16, .y = 16 },
        });
        try data.setAiAgent(entity, .{});
        try data.setSimulationMetadata(entity, .{ .tier = .cognition, .always_active = true });
    }
    try data.reserveThinkKeySlots(data.slots.items.len);
    try data.reserveThinkMotion(data.movement_bodies.len());
    try sys.reserveThinkOrder(data.slots.items.len, second);
    try sys.reserveAiRows(second);
    try std.testing.expectEqual(second, sys.ai_rows_reserved);
    try dropThinkKeysRounding(&sys, allocator, sys.ai_rows_reserved);

    const place_bound = @max(data.ai_agents.len(), sys.ai_rows_reserved);
    var occupancy: usize = 0;
    for (sys.groups) |group| occupancy += group.count;
    const collect_bound = place_bound * 2 + occupancy;
    try std.testing.expectEqual(first, occupancy);
    try std.testing.expectEqual(second * 2 + first, collect_bound);
    try std.testing.expect(collect_bound > first * 2);
    try std.testing.expect(collect_bound <= SimulationScopeSystem.thinkKeysCollectBound(sys.ai_rows_reserved));

    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0, .resize_fail_index = 0 });
    const failing_allocator = failing.allocator();
    const saved_data = data.allocator;
    const saved_sys = sys.allocator;
    const saved_threads = threads.allocator;
    data.allocator = failing_allocator;
    sys.allocator = failing_allocator;
    threads.allocator = failing_allocator;
    defer {
        data.allocator = saved_data;
        sys.allocator = saved_sys;
        threads.allocator = saved_threads;
    }
    try sys.orderThinkPhases(&data, null, testThinkGrid(), &threads, .{});
    try std.testing.expectEqual(@as(usize, 0), failing.allocations);
    var keyed_after: usize = 0;
    for (sys.groups) |group| keyed_after += group.count;
    try std.testing.expectEqual(second, keyed_after);
}

test "think order splices a displaced id after its movement row moves" {
    const allocator = std.testing.allocator;
    var data = DataSystem.init(allocator);
    defer data.deinit();
    const lower = try data.createEntity();
    try data.setMovementBody(lower, .{
        .position = .{ .x = 0, .y = 0 },
        .previous_position = .{ .x = 0, .y = 0 },
    });
    try data.setAiAgent(lower, .{});
    try data.setSimulationMetadata(lower, .{ .tier = .cognition, .stagger_phase = 0 });
    const mover = try data.createEntity();
    try data.setMovementBody(mover, .{
        .position = .{ .x = 0, .y = 0 },
        .previous_position = .{ .x = 0, .y = 0 },
    });
    try data.setAiAgent(mover, .{});
    try data.setSimulationMetadata(mover, .{ .tier = .cognition, .stagger_phase = 0 });
    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    var threads = try inlineThreads();
    defer threads.deinit();
    try sys.orderThinkPhases(&data, null, testThinkGrid(), &threads, .{});
    const row = data.movementBodyDenseIndex(mover).?;
    var slice = data.movementBodySlice();
    slice.position_x[row] = 64;
    var movement = @import("movement.zig").MovementSystem.init();
    _ = try movement.update(&data, &threads, 1, .{});
    try std.testing.expect(data.think_motion_rows.items[0].eql(mover));
    const before = data.movementBodyDenseIndex(mover).?;
    try std.testing.expect(try data.destroyEntity(lower));
    try std.testing.expect(data.movementBodyDenseIndex(mover).? != before);
    try sys.orderThinkPhases(&data, null, testThinkGrid(), &threads, .{});
    const found = thinkLeafOf(&sys, mover.index).?;
    const agents = data.aiAgentSliceConst();
    const movement_bodies = data.movementBodySliceConst();
    const scope = data.scopeColumnsSliceConst();
    const ai: usize = data.slots.items[mover.index].ai_agent_index.?;
    const expect = thinkKeyAt(agents, movement_bodies, scope, testThinkGrid(), ai);
    try std.testing.expectEqual(expect, sys.leaves.items[found.leaf].keys[found.slot]);
    try std.testing.expect(thinkLeafOf(&sys, lower.index) == null);
}

test "think order inserts a displaced body that gains AI once" {
    const allocator = std.testing.allocator;
    var data = DataSystem.init(allocator);
    defer data.deinit();
    const id = try data.createEntity();
    try data.setMovementBody(id, .{
        .position = .{ .x = 8, .y = 8 },
        .previous_position = .{ .x = 8, .y = 8 },
        .velocity = .{ .x = 4, .y = 0 },
    });
    var threads = try inlineThreads();
    defer threads.deinit();
    var movement = @import("movement.zig").MovementSystem.init();
    _ = try movement.update(&data, &threads, 1, .{});
    try std.testing.expect(data.think_motion_rows.items[0].eql(id));
    try data.setAiAgent(id, .{});
    try data.setSimulationMetadata(id, .{ .tier = .cognition, .stagger_phase = 0 });
    var notes: usize = 0;
    for (data.think_key_dirty.items) |dirty| {
        if (dirty.eql(id)) notes += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), notes);
    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    try sys.orderThinkPhases(&data, null, testThinkGrid(), &threads, .{});
    try std.testing.expectEqual(@as(usize, 1), thinkKeyCount(&sys, id.index));
}

test "think order updates key_pos after the touch epoch wraps" {
    const allocator = std.testing.allocator;
    var data = DataSystem.init(allocator);
    defer data.deinit();
    var entities: [2]EntityId = undefined;
    for (&entities, 0..) |*entity, index| {
        entity.* = try data.createEntity();
        const x: f32 = @floatFromInt(index * 64);
        try data.setMovementBody(entity.*, .{
            .position = .{ .x = x, .y = 0 },
            .previous_position = .{ .x = x, .y = 0 },
        });
        try data.setAiAgent(entity.*, .{});
        try data.setSimulationMetadata(entity.*, .{ .tier = .cognition, .stagger_phase = 0 });
    }
    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    var threads = try inlineThreads();
    defer threads.deinit();
    try sys.orderThinkPhases(&data, null, testThinkGrid(), &threads, .{});
    sys.touch_epoch = std.math.maxInt(u32);
    for (sys.leaves.items) |*leaf| {
        if (leaf.live) leaf.touch = 1;
    }
    var body = data.movementBodyConst(entities[1]).?;
    body.position = .{ .x = 192, .y = 0 };
    body.previous_position = .{ .x = 192, .y = 0 };
    try data.setMovementBody(entities[1], body);
    try sys.orderThinkPhases(&data, null, testThinkGrid(), &threads, .{});
    const found = thinkLeafOf(&sys, entities[1].index).?;
    const pos = data.think_key_pos.items[entities[1].index];
    try std.testing.expectEqual(found.leaf, pos.leaf);
    try std.testing.expectEqual(found.slot, pos.slot);
}

test "think order keeps a split leaf's key order" {
    const allocator = std.testing.allocator;
    var data = DataSystem.init(allocator);
    defer data.deinit();
    const count = 70;
    for (0..count) |_| {
        const entity = try data.createEntity();
        try data.setMovementBody(entity, .{
            .position = .{ .x = 0, .y = 0 },
            .previous_position = .{ .x = 0, .y = 0 },
        });
        try data.setAiAgent(entity, .{});
        try data.setSimulationMetadata(entity, .{ .tier = .cognition, .stagger_phase = 0 });
    }
    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    var threads = try inlineThreads();
    defer threads.deinit();
    try sys.orderThinkPhases(&data, null, testThinkGrid(), &threads, .{});
    var seen: usize = 0;
    var previous: u128 = 0;
    for (sys.groups) |group| {
        var leaf = group.head;
        var slot: usize = 0;
        while (leaf != think_tree.node_absent) {
            const node = &sys.leaves.items[leaf];
            while (slot < node.len) : (slot += 1) {
                const key = node.keys[slot];
                if (seen != 0) try std.testing.expect(previous <= key);
                try std.testing.expectEqual(@as(u32, @intCast(seen)), think_tree.entityOf(key));
                previous = key;
                seen += 1;
            }
            leaf = node.next;
            slot = 0;
        }
    }
    try std.testing.expectEqual(count, seen);
    try std.testing.expectEqual(@as(u32, @intCast(count)), sys.group_end[think_group_count - 1]);
}

test "think scratch growth warns once" {
    const allocator = std.testing.allocator;
    var data = DataSystem.init(allocator);
    defer data.deinit();
    const entity = try data.createEntity();
    try data.setMovementBody(entity, .{ .position = .{ .x = 8, .y = 8 }, .previous_position = .{ .x = 8, .y = 8 } });
    try data.setAiAgent(entity, .{});
    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    var threads = try inlineThreads();
    defer threads.deinit();

    try sys.orderThinkPhases(&data, null, testThinkGrid(), &threads, .{});
    const grows = sys.think_scratch_grows;
    try std.testing.expect(grows >= 1);
    try std.testing.expect(sys.think_scratch_grow_logged);
    sys.advanceStep();
    _ = try sys.gatherAiPopulations(&data, null, &threads, .{});
    try std.testing.expectEqual(grows, sys.think_scratch_grows);

    try sys.orderThinkPhases(&data, null, testThinkGrid(), &threads, .{});
    try std.testing.expectEqual(grows, sys.think_scratch_grows);
    try std.testing.expect(sys.think_scratch_grow_logged);
}

test "a packed think span keeps the think set's entity order" {
    const allocator = std.testing.allocator;
    var data = DataSystem.init(allocator);
    defer data.deinit();
    try fillDenseCognitionPopulation(&data, 12);
    const boss = try data.createEntity();
    try data.setMovementBody(boss, .{ .position = .{ .x = 10, .y = 10 }, .previous_position = .{ .x = 10, .y = 10 } });
    try data.setAiAgent(boss, .{});
    try data.setSimulationMetadata(boss, .{ .tier = .cognition, .always_active = true, .stagger_phase = 2 });
    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    var threads = try inlineThreads();
    defer threads.deinit();
    try sys.orderThinkPhases(&data, null, testThinkGrid(), &threads, .{});
    const halo = (try sys.gatherAiPopulations(&data, null, &threads, .{})).population;
    try expectMergedThinkSet(&sys, &data, halo, 0, true);
    const before = sys.ai_cognition_indices.items;
    var entities: std.ArrayList(EntityId) = .empty;
    defer entities.deinit(allocator);
    const agents_before = data.aiAgentSliceConst();
    try entities.ensureTotalCapacity(allocator, before.len);
    for (before) |ai_row| entities.appendAssumeCapacity(agents_before.entities[ai_row]);
    try sys.packThinkSpan(&data, &threads, .{});
    const span = sys.ai_cognition_indices.items;
    try std.testing.expectEqual(entities.items.len, span.len);
    const agents = data.aiAgentSliceConst();
    for (span, entities.items, 0..) |ai_row, entity, k| {
        try std.testing.expectEqual(@as(u32, @intCast(k)), ai_row);
        try std.testing.expect(agents.entities[ai_row].eql(entity));
    }
}

test "optional pack keeps listed rows when the component store outgrows the ai scratch" {
    const allocator = std.testing.allocator;
    var data = DataSystem.init(allocator);
    defer data.deinit();
    const thinker_count = 2;
    var thinkers: [thinker_count]EntityId = undefined;
    for (&thinkers) |*entity| {
        entity.* = try data.createEntity();
        try data.setMovementBody(entity.*, .{ .position = .{ .x = 8, .y = 8 }, .previous_position = .{ .x = 8, .y = 8 } });
        try data.setAiAgent(entity.*, .{});
        try data.setAiPerception(entity.*, .{});
        try data.setSimulationMetadata(entity.*, .{ .tier = .cognition, .stagger_phase = 0 });
    }
    // Perception rows with no AI row, past the scratch grown from the AI count.
    for (0..200) |_| {
        const extra = try data.createEntity();
        try data.setAiPerception(extra, .{});
    }
    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    var threads = try inlineThreads();
    defer threads.deinit();
    try sys.orderThinkPhases(&data, null, testThinkGrid(), &threads, .{});
    try std.testing.expect(data.ai_perceptions.len() > sys.pack_outside.capacity);
    const halo = (try sys.gatherAiPopulations(&data, null, &threads, .{})).population;
    try expectMergedThinkSet(&sys, &data, halo, 0, true);
    const before = sys.ai_cognition_indices.items;
    var expected: std.ArrayList(EntityId) = .empty;
    defer expected.deinit(allocator);
    const agents_before = data.aiAgentSliceConst();
    const perception_before = data.aiPerceptionSliceConst();
    for (before) |ai_row| {
        const perception_row = agents_before.perception_row[ai_row];
        if (perception_row == no_component_row) continue;
        try expected.append(allocator, perception_before.entities[perception_row]);
    }
    try std.testing.expectEqual(@as(usize, thinker_count), expected.items.len);
    const think_keys = sys.think_keys.capacity;
    const pack_stamp = sys.pack_stamp.capacity;
    try sys.packThinkSpan(&data, &threads, .{});
    try std.testing.expectEqual(think_keys, sys.think_keys.capacity);
    try std.testing.expect(sys.pack_stamp.capacity > pack_stamp);
    const packed_rows = data.aiPerceptionSliceConst();
    for (expected.items, 0..) |entity, k| try std.testing.expect(packed_rows.entities[k].eql(entity));
}

// Select stores the walked count even when `record` drops a 0 ns batch, so the
// request is the proof that this tuner ran at `item_count`.
fn expectTunerWalked(tuner: *const AdaptiveWorkTuner, item_count: usize) !void {
    try std.testing.expect(tuner.last_request != null);
    try std.testing.expectEqual(item_count, tuner.last_request.?.item_count);
    try std.testing.expectEqual(item_count, tuner.learned_item_count);
}

fn expectTiedAiRows(data: *const DataSystem) !void {
    const agents = data.aiAgentSliceConst();
    for (agents.entities, agents.movement_row, 0..) |entity, movement, row| {
        try std.testing.expectEqual(@as(?u32, @intCast(row)), data.slots.items[entity.index].ai_agent_index);
        if (movement != no_component_row) {
            try std.testing.expectEqual(@as(u32, @intCast(row)), data.movement_bodies.aiRowAt(movement));
        }
    }
}

fn expectPerceptionRowsTied(data: *const DataSystem) !void {
    const agents = data.aiAgentSliceConst();
    for (data.aiPerceptionSliceConst().entities, 0..) |entity, row| {
        const ai = data.slots.items[entity.index].ai_agent_index orelse continue;
        try std.testing.expectEqual(@as(u32, @intCast(row)), agents.perception_row[ai]);
    }
}

test "threaded think order retie matches serial" {
    const allocator = std.testing.allocator;
    var serial_data = DataSystem.init(allocator);
    defer serial_data.deinit();
    var threaded_data = DataSystem.init(allocator);
    defer threaded_data.deinit();
    try fillCognitionPopulation(&serial_data, 24);
    try fillCognitionPopulation(&threaded_data, 24);
    var inline_threads = try inlineThreads();
    defer inline_threads.deinit();
    var workers = try ThreadSystem.init(allocator, std.testing.io, .{ .max_worker_threads = 2 });
    defer workers.deinit();
    var serial_sys = SimulationScopeSystem.init(allocator);
    defer serial_sys.deinit();
    var threaded_sys = SimulationScopeSystem.init(allocator);
    defer threaded_sys.deinit();
    const fixed = ScopeConfig{ .items_per_range = scope_range_alignment_items, .max_worker_threads = 2, .adaptive = false };
    try serial_sys.orderThinkPhases(&serial_data, null, testThinkGrid(), &inline_threads, .{});
    try threaded_sys.orderThinkPhases(&threaded_data, null, testThinkGrid(), &workers, fixed);
    try std.testing.expectEqualSlices(EntityId, serial_data.aiAgentSliceConst().entities, threaded_data.aiAgentSliceConst().entities);
    try expectTiedAiRows(&serial_data);
    try expectTiedAiRows(&threaded_data);
    const serial_halo = (try serial_sys.gatherAiPopulations(&serial_data, null, &inline_threads, .{})).population;
    const threaded_halo = (try threaded_sys.gatherAiPopulations(&threaded_data, null, &workers, fixed)).population;
    try expectMergedThinkSet(&serial_sys, &serial_data, serial_halo, 0, true);
    try expectMergedThinkSet(&threaded_sys, &threaded_data, threaded_halo, 0, true);
    try std.testing.expectEqual(serial_sys.ai_cognition_indices.items.len, threaded_sys.ai_cognition_indices.items.len);
    try serial_sys.packThinkSpan(&serial_data, &inline_threads, .{});
    try threaded_sys.packThinkSpan(&threaded_data, &workers, fixed);
    try std.testing.expectEqualSlices(EntityId, serial_data.aiAgentSliceConst().entities, threaded_data.aiAgentSliceConst().entities);
    try expectTiedAiRows(&serial_data);
    try expectTiedAiRows(&threaded_data);
    for (serial_sys.ai_cognition_indices.items, 0..) |index, k| try std.testing.expectEqual(@as(u32, @intCast(k)), index);
    for (threaded_sys.ai_cognition_indices.items, 0..) |index, k| try std.testing.expectEqual(@as(u32, @intCast(k)), index);
}

test "threaded think pack stamp writes match serial" {
    const allocator = std.testing.allocator;
    var serial_data = DataSystem.init(allocator);
    defer serial_data.deinit();
    var threaded_data = DataSystem.init(allocator);
    defer threaded_data.deinit();
    const span: usize = think_column_alignment + 1;
    for (0..span) |_| {
        const serial_entity = try serial_data.createEntity();
        try serial_data.setAiAgent(serial_entity, .{});
        const threaded_entity = try threaded_data.createEntity();
        try threaded_data.setAiAgent(threaded_entity, .{});
    }
    var serial_sys = SimulationScopeSystem.init(allocator);
    defer serial_sys.deinit();
    var threaded_sys = SimulationScopeSystem.init(allocator);
    defer threaded_sys.deinit();
    try serial_sys.ai_cognition_indices.ensureTotalCapacity(allocator, span);
    try threaded_sys.ai_cognition_indices.ensureTotalCapacity(allocator, span);
    serial_sys.ai_cognition_indices.items.len = span;
    threaded_sys.ai_cognition_indices.items.len = span;
    for (serial_sys.ai_cognition_indices.items, threaded_sys.ai_cognition_indices.items, 0..) |*serial_row, *threaded_row, k| {
        serial_row.* = @intCast(k);
        threaded_row.* = @intCast(k);
    }
    serial_sys.ai_cognition_indices.items[0] = @intCast(span - 1);
    serial_sys.ai_cognition_indices.items[span - 1] = 0;
    threaded_sys.ai_cognition_indices.items[0] = @intCast(span - 1);
    threaded_sys.ai_cognition_indices.items[span - 1] = 0;
    var inline_threads = try inlineThreads();
    defer inline_threads.deinit();
    var workers = try ThreadSystem.init(allocator, std.testing.io, .{ .max_worker_threads = 2 });
    defer workers.deinit();
    try serial_sys.packThinkSpan(&serial_data, &inline_threads, .{ .max_worker_threads = 0 });
    try threaded_sys.packThinkSpan(&threaded_data, &workers, .{
        .items_per_range = think_column_alignment,
        .max_worker_threads = 2,
        .adaptive = false,
    });
    try std.testing.expectEqual(@as(usize, 65), serial_sys.ai_cognition_indices.items.len);
    try std.testing.expectEqual(@as(usize, 65), threaded_sys.ai_cognition_indices.items.len);
    for (serial_sys.ai_cognition_indices.items, 0..) |index, k| try std.testing.expectEqual(@as(u32, @intCast(k)), index);
    for (threaded_sys.ai_cognition_indices.items, 0..) |index, k| try std.testing.expectEqual(@as(u32, @intCast(k)), index);
    try std.testing.expectEqualSlices(EntityId, serial_data.aiAgentSliceConst().entities, threaded_data.aiAgentSliceConst().entities);
    try std.testing.expectEqualSlices(u32, serial_sys.pack_stamp.items[0..65], threaded_sys.pack_stamp.items[0..65]);
    const moved = [_]u32{ 0, 64 };
    for (moved) |source| {
        try std.testing.expectEqual(serial_sys.pack_stamp_id, serial_sys.pack_stamp.items[source]);
        try std.testing.expectEqual(threaded_sys.pack_stamp_id, threaded_sys.pack_stamp.items[source]);
    }
    try std.testing.expect(serial_sys.pack_stamp.items[1] != serial_sys.pack_stamp_id);
    try std.testing.expect(threaded_sys.pack_stamp.items[1] != threaded_sys.pack_stamp_id);
    // Compacted pack-range windows hold `{64, 0}`; the stamp write sorts them.
    try std.testing.expectEqualSlices(u32, &.{ 0, 64 }, serial_sys.stamp_src.items);
    try std.testing.expectEqualSlices(u32, &.{ 0, 64 }, threaded_sys.stamp_src.items);
}

test "packed think span and optional pack keep an undisplaced row" {
    const allocator = std.testing.allocator;
    var data = DataSystem.init(allocator);
    defer data.deinit();
    const phase: u8 = 0;
    var thinkers: [2]EntityId = undefined;
    for (&thinkers) |*entity| {
        entity.* = try data.createEntity();
        try data.setMovementBody(entity.*, .{ .position = .{ .x = 8, .y = 8 }, .previous_position = .{ .x = 8, .y = 8 } });
        try data.setAiAgent(entity.*, .{});
        try data.setAiPerception(entity.*, .{});
        try data.setSimulationMetadata(entity.*, .{ .tier = .cognition, .chunk = .{ .x = 1, .y = 1 }, .stagger_phase = phase });
    }
    for (0..200) |_| {
        const extra = try data.createEntity();
        try data.setAiPerception(extra, .{});
    }
    const outside = try data.createEntity();
    try data.setMovementBody(outside, .{ .position = .{ .x = 8, .y = 8 }, .previous_position = .{ .x = 8, .y = 8 } });
    try data.setAiAgent(outside, .{});
    // Not due this step, so the think span leaves this AI row in place.
    try data.setSimulationMetadata(outside, .{ .tier = .cognition, .chunk = .{ .x = 30, .y = 30 }, .stagger_phase = 1 });
    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    var threads = try inlineThreads();
    defer threads.deinit();
    const region = try ActiveRegion.init(.{ .x = 0, .y = 0 }, .{ .x = 5, .y = 5 });
    try sys.orderThinkPhases(&data, region, testThinkGrid(), &threads, .{});
    const halo = (try sys.gatherAiPopulations(&data, region, &threads, .{})).population;
    try expectMergedThinkSet(&sys, &data, halo, 0, true);
    const before = sys.ai_cognition_indices.items;
    const agents_before = data.aiAgentSliceConst();
    var outside_row: usize = 0;
    var found = false;
    for (agents_before.entities, 0..) |entity, row| {
        if (!entity.eql(outside)) continue;
        outside_row = row;
        found = true;
    }
    try std.testing.expect(found);
    try std.testing.expect(outside_row >= before.len);
    const perception_before = data.aiPerceptionSliceConst();
    const last = perception_before.entities.len - 1;
    const last_entity = perception_before.entities[last];
    const last_perception = data.slots.items[last_entity.index].ai_perception_index;
    try sys.packThinkSpan(&data, &threads, .{});
    try std.testing.expect(data.aiAgentSliceConst().entities[outside_row].eql(outside));
    try std.testing.expectEqual(@as(?u32, @intCast(outside_row)), data.slots.items[outside.index].ai_agent_index);
    const perception_after = data.aiPerceptionSliceConst();
    try std.testing.expect(perception_after.entities[last].eql(last_entity));
    try std.testing.expectEqual(last_perception, data.slots.items[last_entity.index].ai_perception_index);
    for (perception_after.entities, 0..) |entity, row| {
        try std.testing.expectEqual(@as(?u32, @intCast(row)), data.slots.items[entity.index].ai_perception_index);
    }
    try expectPerceptionRowsTied(&data);
}

test "optional pack reties listed rows that sit past the prefix" {
    const allocator = std.testing.allocator;
    var data = DataSystem.init(allocator);
    defer data.deinit();
    const count = 2;
    const phase: u8 = 0;
    // Not due this step, created first, so their perception rows occupy the prefix.
    for (0..count) |_| {
        const entity = try data.createEntity();
        try data.setMovementBody(entity, .{ .position = .{ .x = 8, .y = 8 }, .previous_position = .{ .x = 8, .y = 8 } });
        try data.setAiAgent(entity, .{});
        try data.setAiPerception(entity, .{});
        try data.setSimulationMetadata(entity, .{ .tier = .cognition, .chunk = .{ .x = 30, .y = 30 }, .stagger_phase = 1 });
    }
    for (0..count) |_| {
        const entity = try data.createEntity();
        try data.setMovementBody(entity, .{ .position = .{ .x = 8, .y = 8 }, .previous_position = .{ .x = 8, .y = 8 } });
        try data.setAiAgent(entity, .{});
        try data.setAiPerception(entity, .{});
        try data.setSimulationMetadata(entity, .{ .tier = .cognition, .chunk = .{ .x = 1, .y = 1 }, .stagger_phase = phase });
    }
    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    var threads = try inlineThreads();
    defer threads.deinit();
    const region = try ActiveRegion.init(.{ .x = 0, .y = 0 }, .{ .x = 5, .y = 5 });
    try sys.orderThinkPhases(&data, region, testThinkGrid(), &threads, .{});
    const halo = (try sys.gatherAiPopulations(&data, region, &threads, .{})).population;
    try expectMergedThinkSet(&sys, &data, halo, 0, true);
    const before = sys.ai_cognition_indices.items;
    const span = before.len;
    try std.testing.expect(span > 0);
    const agents_before = data.aiAgentSliceConst();
    for (before) |ai_row| {
        const perception_row = agents_before.perception_row[ai_row];
        try std.testing.expect(perception_row != no_component_row);
        try std.testing.expect(@as(usize, perception_row) >= span);
    }
    for (data.aiPerceptionSliceConst().entities[0..span]) |entity| {
        try std.testing.expect(data.slots.items[entity.index].ai_agent_index != null);
    }
    try sys.packThinkSpan(&data, &threads, .{});
    try expectPerceptionRowsTied(&data);
}

test "packed think span keeps paired indices ahead of a one-component row from an earlier range" {
    const allocator = std.testing.allocator;
    var data = DataSystem.init(allocator);
    defer data.deinit();
    const span: usize = think_column_alignment + 1;
    for (0..span) |index| {
        const entity = try data.createEntity();
        try data.setAiAgent(entity, .{});
        if (index == 0 or index == span - 1) {
            try data.setAiPerception(entity, .{});
            try data.setAiMemory(entity, .{});
        } else if (index == 1) {
            try data.setAiMemory(entity, .{});
        }
    }
    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    try sys.ai_cognition_indices.ensureTotalCapacity(allocator, span);
    sys.ai_cognition_indices.items.len = span;
    for (sys.ai_cognition_indices.items, 0..) |*row, k| row.* = @intCast(k);
    var threads = try ThreadSystem.init(allocator, std.testing.io, .{ .max_worker_threads = 1 });
    defer threads.deinit();
    try sys.packThinkSpan(&data, &threads, .{
        .items_per_range = think_column_alignment,
        .max_worker_threads = 1,
        .adaptive = false,
    });
    try std.testing.expectEqual(@as(usize, 65), sys.ai_cognition_indices.items.len);
    for (sys.ai_cognition_indices.items, 0..) |index, k| try std.testing.expectEqual(@as(u32, @intCast(k)), index);
    const agents = data.aiAgentSliceConst();
    try std.testing.expectEqual(@as(u32, 0), agents.perception_row[0]);
    try std.testing.expectEqual(@as(u32, 0), agents.memory_row[0]);
    try std.testing.expectEqual(no_component_row, agents.perception_row[1]);
    try std.testing.expectEqual(@as(u32, 2), agents.memory_row[1]);
    for (agents.perception_row[2..think_column_alignment], agents.memory_row[2..think_column_alignment]) |perception, memory| {
        try std.testing.expectEqual(no_component_row, perception);
        try std.testing.expectEqual(no_component_row, memory);
    }
    try std.testing.expectEqual(@as(u32, 1), agents.perception_row[think_column_alignment]);
    try std.testing.expectEqual(@as(u32, 1), agents.memory_row[think_column_alignment]);
}

test "packed think span tuners walk the span and each listed column" {
    const allocator = std.testing.allocator;
    var data = DataSystem.init(allocator);
    defer data.deinit();
    for (0..4) |_| {
        const extra = try data.createEntity();
        try data.setAiPerception(extra, .{});
    }
    for (0..4) |_| {
        const extra = try data.createEntity();
        try data.setAiAffect(extra, .{});
    }
    const n: usize = 8;
    var agents: [n]EntityId = undefined;
    for (&agents, 0..) |*entity, index| {
        entity.* = try data.createEntity();
        try data.setMovementBody(entity.*, .{ .position = .{ .x = 8, .y = 8 }, .previous_position = .{ .x = 8, .y = 8 } });
        try data.setAiAgent(entity.*, .{});
        if (index < 4) {
            try data.setAiPerception(entity.*, .{});
            try data.setAiMemory(entity.*, .{});
            try data.setAiAffect(entity.*, .{});
        }
    }
    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    try sys.ai_cognition_indices.ensureTotalCapacity(allocator, n);
    sys.ai_cognition_indices.items.len = n;
    const order = [_]u32{ 1, 2, 3, 0, 4, 5, 6, 7 };
    @memcpy(sys.ai_cognition_indices.items, &order);
    var threads = try ThreadSystem.init(allocator, std.testing.io, .{ .max_worker_threads = 2 });
    defer threads.deinit();
    try sys.packThinkSpan(&data, &threads, .{});
    try expectTunerWalked(&sys.think_pack_tuner, 8);
    try expectTunerWalked(&sys.perception_pack_tuner, 4);
    try expectTunerWalked(&sys.memory_pack_tuner, 4);
    try expectTunerWalked(&sys.affect_pack_tuner, 4);
    try expectTunerWalked(&sys.think_pack_hole_tuner, 4);
    try expectTunerWalked(&sys.optional_retie_tuner, 4);
    try expectTunerWalked(&sys.think_pack_retie_tuner, 4);
    const packed_agents = data.aiAgentSliceConst();
    for (order, 0..) |source, k| {
        try std.testing.expectEqual(@as(u32, @intCast(k)), sys.ai_cognition_indices.items[k]);
        try std.testing.expect(packed_agents.entities[k].eql(agents[source]));
    }
    try expectTiedAiRows(&data);
    try expectPerceptionRowsTied(&data);
    var packed_once: [n]EntityId = undefined;
    @memcpy(&packed_once, packed_agents.entities[0..n]);
    @memcpy(sys.ai_cognition_indices.items, &order);
    try sys.packThinkSpan(&data, &threads, .{});
    try expectTunerWalked(&sys.think_pack_hole_tuner, 4);
    try expectTunerWalked(&sys.optional_retie_tuner, 4);
    const packed_again = data.aiAgentSliceConst();
    for (order, 0..) |source, k| {
        try std.testing.expectEqual(@as(u32, @intCast(k)), sys.ai_cognition_indices.items[k]);
        try std.testing.expect(packed_again.entities[k].eql(packed_once[source]));
    }

    // AI-only rows: `packOptionalColumn` returns at `listed == 0`, so the hole
    // tuner is begun once. That first begin is `last_request` and `learned_item_count`.
    {
        var hole_data = DataSystem.init(allocator);
        defer hole_data.deinit();
        for (0..n) |_| {
            const entity = try hole_data.createEntity();
            try hole_data.setMovementBody(entity, .{ .position = .{ .x = 8, .y = 8 }, .previous_position = .{ .x = 8, .y = 8 } });
            try hole_data.setAiAgent(entity, .{});
        }
        var hole_sys = SimulationScopeSystem.init(allocator);
        defer hole_sys.deinit();
        try hole_sys.ai_cognition_indices.ensureTotalCapacity(allocator, n);
        hole_sys.ai_cognition_indices.items.len = n;
        @memcpy(hole_sys.ai_cognition_indices.items, &order);
        try hole_sys.packThinkSpan(&hole_data, &threads, .{});
        try expectTunerWalked(&hole_sys.think_pack_hole_tuner, 4);
        try std.testing.expect(hole_sys.optional_retie_tuner.last_request == null);
    }

    // One listed column whose sources sit in the prefix: dest retie runs once
    // and outside is empty, so the optional-retie tuner is begun once.
    {
        var retie_data = DataSystem.init(allocator);
        defer retie_data.deinit();
        for (0..n) |index| {
            const entity = try retie_data.createEntity();
            try retie_data.setMovementBody(entity, .{ .position = .{ .x = 8, .y = 8 }, .previous_position = .{ .x = 8, .y = 8 } });
            try retie_data.setAiAgent(entity, .{});
            if (index < 4) try retie_data.setAiPerception(entity, .{});
        }
        var retie_sys = SimulationScopeSystem.init(allocator);
        defer retie_sys.deinit();
        try retie_sys.ai_cognition_indices.ensureTotalCapacity(allocator, n);
        retie_sys.ai_cognition_indices.items.len = n;
        @memcpy(retie_sys.ai_cognition_indices.items, &order);
        try retie_sys.packThinkSpan(&retie_data, &threads, .{});
        try expectTunerWalked(&retie_sys.optional_retie_tuner, 4);
    }
}

test "threaded think order matches serial" {
    const allocator = std.testing.allocator;
    var serial_data = DataSystem.init(allocator);
    defer serial_data.deinit();
    var threaded_data = DataSystem.init(allocator);
    defer threaded_data.deinit();
    try fillCognitionPopulation(&serial_data, 24);
    try fillCognitionPopulation(&threaded_data, 24);
    var inline_threads = try inlineThreads();
    defer inline_threads.deinit();
    var workers = try ThreadSystem.init(allocator, std.testing.io, .{ .max_worker_threads = 2 });
    defer workers.deinit();
    var serial_sys = SimulationScopeSystem.init(allocator);
    defer serial_sys.deinit();
    var threaded_sys = SimulationScopeSystem.init(allocator);
    defer threaded_sys.deinit();
    const fixed = ScopeConfig{ .items_per_range = scope_range_alignment_items, .max_worker_threads = 2, .adaptive = false };
    try serial_sys.orderThinkPhases(&serial_data, null, testThinkGrid(), &inline_threads, .{});
    try threaded_sys.orderThinkPhases(&threaded_data, null, testThinkGrid(), &workers, fixed);
    try std.testing.expectEqualSlices(u32, &serial_sys.group_end, &threaded_sys.group_end);
    try std.testing.expectEqualSlices(EntityId, serial_data.aiAgentSliceConst().entities, threaded_data.aiAgentSliceConst().entities);
    const serial_halo = (try serial_sys.gatherAiPopulations(&serial_data, null, &inline_threads, .{})).population;
    const threaded_halo = (try threaded_sys.gatherAiPopulations(&threaded_data, null, &workers, fixed)).population;
    try expectMergedThinkSet(&serial_sys, &serial_data, serial_halo, 0, true);
    try expectMergedThinkSet(&threaded_sys, &threaded_data, threaded_halo, 0, true);
    const serial_think = serial_sys.ai_cognition_indices.items;
    const threaded_think = threaded_sys.ai_cognition_indices.items;
    try std.testing.expectEqual(serial_think.len, threaded_think.len);
    const think_len = serial_think.len;
    const serial_rows = serial_data.aiAgentSliceConst().entities;
    const threaded_rows = threaded_data.aiAgentSliceConst().entities;
    for (serial_think, threaded_think) |serial_row, threaded_row| {
        try std.testing.expect(serial_rows[serial_row].eql(threaded_rows[threaded_row]));
    }
    try serial_sys.packThinkSpan(&serial_data, &inline_threads, .{});
    try threaded_sys.packThinkSpan(&threaded_data, &workers, fixed);
    try std.testing.expectEqualSlices(EntityId, serial_data.aiAgentSliceConst().entities[0..think_len], threaded_data.aiAgentSliceConst().entities[0..think_len]);
}

test "threaded think order allocates nothing after reserve" {
    const allocator = std.testing.allocator;
    var data = DataSystem.init(allocator);
    defer data.deinit();
    const span: usize = think_column_alignment + 1;
    for (0..span) |_| {
        const entity = try data.createEntity();
        try data.setMovementBody(entity, .{ .position = .{ .x = 8, .y = 8 }, .previous_position = .{ .x = 8, .y = 8 } });
        try data.setAiAgent(entity, .{});
        try data.setSimulationMetadata(entity, .{ .tier = .cognition, .always_active = true });
    }
    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    try sys.reserve(span);
    try sys.reserveAiRows(span);
    const think_keys = sys.think_keys.capacity;
    const move_dest = sys.move_dest.capacity;
    const halo_indices = sys.ai_population_indices.capacity;
    var threads = try inlineThreads();
    defer threads.deinit();
    try sys.orderThinkPhases(&data, null, testThinkGrid(), &threads, .{});
    try std.testing.expectEqual(think_keys, sys.think_keys.capacity);
    try std.testing.expectEqual(move_dest, sys.move_dest.capacity);
    try std.testing.expectEqual(halo_indices, sys.ai_population_indices.capacity);
    const halo = (try sys.gatherAiPopulations(&data, null, &threads, .{})).population;
    try std.testing.expectEqual(think_keys, sys.think_keys.capacity);
    try std.testing.expectEqual(move_dest, sys.move_dest.capacity);
    try std.testing.expectEqual(halo_indices, sys.ai_population_indices.capacity);
    try expectMergedThinkSet(&sys, &data, halo, 0, true);
    try std.testing.expectEqual(span, sys.ai_cognition_indices.items.len);
    for (sys.ai_cognition_indices.items, 0..) |*row, k| row.* = @intCast(k);
    try sys.packThinkSpan(&data, &threads, .{});
    try std.testing.expectEqual(think_keys, sys.think_keys.capacity);
    try std.testing.expectEqual(move_dest, sys.move_dest.capacity);
    try std.testing.expectEqual(halo_indices, sys.ai_population_indices.capacity);

    sys.ai_cognition_indices.items[0] = @intCast(span - 1);
    sys.ai_cognition_indices.items[span - 1] = 0;
    const stamp_src = sys.stamp_src.capacity;
    const stamp_src_staging = sys.stamp_src_staging.capacity;
    const stamp_src_offsets = sys.stamp_src_offsets.capacity;

    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0, .resize_fail_index = 0 });
    const failing_allocator = failing.allocator();
    const saved_data = data.allocator;
    const saved_sys = sys.allocator;
    const saved_threads = threads.allocator;
    data.allocator = failing_allocator;
    sys.allocator = failing_allocator;
    threads.allocator = failing_allocator;
    defer {
        data.allocator = saved_data;
        sys.allocator = saved_sys;
        threads.allocator = saved_threads;
    }
    try sys.orderThinkPhases(&data, null, testThinkGrid(), &threads, .{});
    _ = try sys.gatherAiPopulations(&data, null, &threads, .{});
    _ = sys.mergeThinkSet(&data, 0);
    try std.testing.expectEqual(span, sys.ai_cognition_indices.items.len);
    sys.ai_cognition_indices.items[0] = @intCast(span - 1);
    sys.ai_cognition_indices.items[span - 1] = 0;
    try sys.packThinkSpan(&data, &threads, .{});
    try std.testing.expectEqual(stamp_src, sys.stamp_src.capacity);
    try std.testing.expectEqual(stamp_src_staging, sys.stamp_src_staging.capacity);
    try std.testing.expectEqual(stamp_src_offsets, sys.stamp_src_offsets.capacity);
    try std.testing.expectEqual(@as(usize, 0), failing.allocations);
}

test "collision gather filters on the bounds tier column" {
    const allocator = std.testing.allocator;
    var data = DataSystem.init(allocator);
    defer data.deinit();
    const first = try data.createEntity();
    try data.setMovementBody(first, .{ .position = .{ .x = 1, .y = 1 } });
    try data.setCollisionBounds(first, .{ .size = .{ .x = 4, .y = 4 } });
    try data.setCollisionResponse(first, .{});
    try data.setSimulationTier(first, .locomotion);
    const dropped = try data.createEntity();
    try data.setMovementBody(dropped, .{ .position = .{ .x = 8, .y = 8 } });
    try data.setCollisionBounds(dropped, .{ .size = .{ .x = 4, .y = 4 } });
    try data.setCollisionResponse(dropped, .{});
    try data.setSimulationTier(dropped, .kinematic);
    const second = try data.createEntity();
    try data.setMovementBody(second, .{ .position = .{ .x = 16, .y = 16 } });
    try data.setCollisionBounds(second, .{ .size = .{ .x = 4, .y = 4 } });
    try data.setCollisionResponse(second, .{});
    try data.setSimulationTier(second, .locomotion);
    const dropped_movement = data.movementBodyDenseIndex(dropped).?;
    var dropped_bounds: usize = 0;
    for (data.collisionBoundsSliceConst().entities, 0..) |bounds_entity, index| {
        if (bounds_entity.eql(dropped)) dropped_bounds = index;
    }
    // Movement-scope tier now allows collision; the bounds column stays kinematic.
    data.movement_bodies.setTier(dropped_movement, .locomotion);
    try std.testing.expect(data.collisionBoundsSliceConst().tier[dropped_bounds] != data.scopeColumnsSliceConst().tier[dropped_movement]);
    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    const list = (try gatherCollisionInline(&sys, &data)).?;
    const bounds = data.collisionBoundsSliceConst();
    try std.testing.expect(!bounds.tier[dropped_bounds].allowsCollision());
    var expect_ids: [2]u32 = undefined;
    var count: usize = 0;
    for (data.collision_bounds.dynamic_ids.items) |bounds_index| {
        if (!bounds.tier[bounds_index].allowsCollision()) continue;
        expect_ids[count] = bounds_index;
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqualSlices(u32, expect_ids[0..count], list);
    for (list) |bounds_index| try std.testing.expect(bounds_index != @as(u32, @intCast(dropped_bounds)));
}

fn thinkRowsContain(data: *const DataSystem, rows: []const u32, entity: EntityId) bool {
    const agents = data.aiAgentSliceConst();
    for (rows) |row| if (agents.entities[row].eql(entity)) return true;
    return false;
}

fn dynamicSlot(data: *const DataSystem, entity: EntityId) u32 {
    const bounds = data.collisionBoundsSliceConst();
    for (bounds.entities, 0..) |id, index| {
        if (!id.eql(entity)) continue;
        return data.collision_bounds.dynamic_pos.items[index];
    }
    unreachable;
}

test "tier policy assigns distance bands and never dormant" {
    const allocator = std.testing.allocator;
    var data = DataSystem.init(allocator);
    defer data.deinit();
    const loco_x = 4 + @as(i32, cognition_halo_chunks);
    const kine_x = 4 + @as(i32, locomotion_halo_chunks);
    const far_x = 4 + @as(i32, kinematic_halo_chunks);
    const to_cog = try makeScoped(&data, .locomotion, .{ .x = 0, .y = 0 }, false);
    const to_loco = try makeScoped(&data, .cognition, .{ .x = loco_x, .y = 0 }, false);
    const to_kine = try makeScoped(&data, .cognition, .{ .x = kine_x, .y = 0 }, false);
    const to_low = try makeScoped(&data, .cognition, .{ .x = far_x, .y = 0 }, false);
    const pinned = try makeScoped(&data, .cognition, .{ .x = far_x, .y = 0 }, true);
    try keepTierPolicyRow(&data, to_cog);
    try keepTierPolicyRow(&data, to_loco);
    try keepTierPolicyRow(&data, to_kine);
    try keepTierPolicyRow(&data, to_low);
    try keepTierPolicyRow(&data, pinned);

    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    var stream = RangeOutputStream(StructuralCommand).init(allocator);
    defer stream.deinit();
    const visible = try ActiveRegion.init(.{ .x = 0, .y = 0 }, .{ .x = 4, .y = 4 });
    try queueTierChangesInline(&sys, &data, visible, &stream);
    const out = stream.mergedItems();
    try std.testing.expectEqual(@as(usize, 4), out.len);
    const expected = [_]struct { e: EntityId, t: SimulationTier }{
        .{ .e = to_cog, .t = .cognition },
        .{ .e = to_loco, .t = .locomotion },
        .{ .e = to_kine, .t = .kinematic },
        .{ .e = to_low, .t = .lowest },
    };
    for (expected, out) |exp, command| {
        try std.testing.expectEqual(exp.e, command.set_simulation_tier.entity);
        try std.testing.expectEqual(exp.t, command.set_simulation_tier.tier);
        try std.testing.expect(command.set_simulation_tier.tier != .dormant);
    }
}

test "null cognition region assigns the lowest band" {
    const allocator = std.testing.allocator;
    var data = DataSystem.init(allocator);
    defer data.deinit();
    const moving = try makeScoped(&data, .cognition, .{ .x = 1, .y = 1 }, false);
    const pinned = try makeScoped(&data, .cognition, .{ .x = 1, .y = 1 }, true);
    try keepTierPolicyRow(&data, moving);
    try keepTierPolicyRow(&data, pinned);
    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    var stream = RangeOutputStream(StructuralCommand).init(allocator);
    defer stream.deinit();
    try queueTierChangesInline(&sys, &data, null, &stream);
    const out = stream.mergedItems();
    try std.testing.expectEqual(@as(usize, 1), out.len);
    try std.testing.expectEqual(moving, out[0].set_simulation_tier.entity);
    try std.testing.expectEqual(SimulationTier.lowest, out[0].set_simulation_tier.tier);
}

fn bandThinkFixture(data: *DataSystem, start: f32) ![4]EntityId {
    const bands = [_]SimulationTier{ .cognition, .locomotion, .kinematic, .lowest };
    var ids: [4]EntityId = undefined;
    for (bands, &ids) |tier, *id| {
        id.* = try data.createEntity();
        try data.setMovementBody(id.*, .{
            .position = .{ .x = start, .y = 0 },
            .previous_position = .{ .x = start, .y = 0 },
            .velocity = .{ .x = 4, .y = 0 },
        });
        try data.setAiAgent(id.*, .{});
        try data.setSimulationMetadata(id.*, .{ .tier = tier, .stagger_phase = 0 });
    }
    return ids;
}

fn orderedThink(sys: *SimulationScopeSystem, data: *DataSystem, step: u32) ![]const u32 {
    var threads = try inlineThreads();
    defer threads.deinit();
    try sys.reserveAiRows(data.ai_agents.len());
    try sys.orderThinkPhases(data, null, testThinkGrid(), &threads, .{});
    _ = try sys.gatherAiPopulations(data, null, &threads, .{});
    return sys.mergeThinkSet(data, step);
}

test "think set includes each band on its cadence" {
    const allocator = std.testing.allocator;
    var data = DataSystem.init(allocator);
    defer data.deinit();
    const start: f32 = 10;
    const ids = try bandThinkFixture(&data, start);
    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    const step0 = try orderedThink(&sys, &data, 0);
    for (ids) |id| try std.testing.expect(thinkRowsContain(&data, step0, id));
    const step1 = sys.mergeThinkSet(&data, 1);
    try std.testing.expectEqual(@as(usize, 0), step1.len);
    const step4 = sys.mergeThinkSet(&data, 4);
    try std.testing.expect(thinkRowsContain(&data, step4, ids[0]));
    try std.testing.expectEqual(@as(usize, 1), step4.len);
    const step16 = sys.mergeThinkSet(&data, 16);
    try std.testing.expect(thinkRowsContain(&data, step16, ids[0]));
    try std.testing.expect(thinkRowsContain(&data, step16, ids[1]));
    try std.testing.expectEqual(@as(usize, 2), step16.len);
    const step32 = sys.mergeThinkSet(&data, 32);
    try std.testing.expect(thinkRowsContain(&data, step32, ids[0]));
    try std.testing.expect(thinkRowsContain(&data, step32, ids[1]));
    try std.testing.expect(thinkRowsContain(&data, step32, ids[2]));
    try std.testing.expectEqual(@as(usize, 3), step32.len);
    const step64 = sys.mergeThinkSet(&data, 64);
    for (ids) |id| try std.testing.expect(thinkRowsContain(&data, step64, id));
    try std.testing.expectEqual(@as(usize, 4), step64.len);

    const pinned = try data.createEntity();
    try data.setMovementBody(pinned, .{
        .position = .{ .x = start, .y = 8 },
        .previous_position = .{ .x = start, .y = 8 },
        .velocity = .{ .x = 4, .y = 0 },
    });
    try data.setAiAgent(pinned, .{});
    try data.setSimulationMetadata(pinned, .{ .tier = .lowest, .stagger_phase = 0, .always_active = true });
    const pinned_step = try orderedThink(&sys, &data, 1);
    try std.testing.expect(thinkRowsContain(&data, pinned_step, pinned));
    for (ids) |id| try std.testing.expect(!thinkRowsContain(&data, pinned_step, id));

    for ([_]SimulationTier{ .cognition, .locomotion, .kinematic, .lowest }) |tier| {
        try data.setSimulationTier(ids[3], tier);
        const body = data.movementBodyConst(ids[3]).?;
        try std.testing.expectEqual(@as(f32, 4), body.velocity.x);
        try std.testing.expectEqual(@as(f32, 0), body.velocity.y);
    }
    var movement = @import("movement.zig").MovementSystem.init();
    var threads = try inlineThreads();
    defer threads.deinit();
    _ = try movement.update(&data, &threads, 0.5, .{});
    try std.testing.expectEqual(start + 2, data.movementBodyConst(ids[3]).?.position.x);
}

test "AI gather includes an agent in every band" {
    const allocator = std.testing.allocator;
    var data = DataSystem.init(allocator);
    defer data.deinit();
    const far_x = 4 + @as(i32, kinematic_halo_chunks);
    const specs = [_]struct { tier: SimulationTier, x: i32 }{
        .{ .tier = .cognition, .x = 0 },
        .{ .tier = .locomotion, .x = 4 + cognition_halo_chunks },
        .{ .tier = .kinematic, .x = 4 + locomotion_halo_chunks },
        .{ .tier = .lowest, .x = far_x },
    };
    var ids: [specs.len]EntityId = undefined;
    for (specs, &ids) |spec, *id| {
        id.* = try data.createEntity();
        const x: f32 = @floatFromInt(spec.x * 256);
        try data.setMovementBody(id.*, .{ .position = .{ .x = x, .y = 0 }, .previous_position = .{ .x = x, .y = 0 } });
        try data.setAiAgent(id.*, .{});
        try data.setSimulationMetadata(id.*, .{ .tier = spec.tier, .chunk = .{ .x = spec.x, .y = 0 }, .stagger_phase = 0 });
    }
    var sys = SimulationScopeSystem.init(allocator);
    defer sys.deinit();
    const population = (try gatherAiInline(&sys, &data, null)).population;
    try std.testing.expectEqual(data.ai_agents.len(), population.len);
    var index = try thinkHaloIndex(&data, population);
    defer index.deinit();
    const view = index.view();
    try std.testing.expectEqual(ids.len, view.entryCount());
    for (ids) |id| {
        var found = false;
        for (0..view.entryCount()) |entry| {
            if (view.entityAt(@intCast(entry)).eql(id)) found = true;
        }
        try std.testing.expect(found);
    }
}

test "colliding prefix excludes kinematic, dormant, and lowest" {
    const allocator = std.testing.allocator;
    var data = DataSystem.init(allocator);
    defer data.deinit();
    const tiers = [_]SimulationTier{ .dormant, .kinematic, .lowest, .cognition, .locomotion };
    var ids: [tiers.len]EntityId = undefined;
    for (tiers, &ids, 0..) |tier, *id, index| {
        id.* = try data.createEntity();
        const x: f32 = @floatFromInt(index * 16);
        try data.setMovementBody(id.*, .{ .position = .{ .x = x, .y = 0 }, .previous_position = .{ .x = x, .y = 0 }, .velocity = .{ .x = 1, .y = 0 } });
        try data.setCollisionBounds(id.*, .{ .size = .{ .x = 8, .y = 8 } });
        try data.setCollisionResponse(id.*, .{ .mobility = .dynamic });
        try data.setSimulationTier(id.*, tier);
    }
    const colliding = data.collision_bounds.colliding;
    for (ids[0..3]) |id| try std.testing.expect(dynamicSlot(&data, id) >= colliding);
    for (ids[3..]) |id| try std.testing.expect(dynamicSlot(&data, id) < colliding);
    const before = data.collision_bounds.colliding;
    try data.setSimulationTier(ids[3], .kinematic);
    try std.testing.expectEqual(before - 1, data.collision_bounds.colliding);
    try data.setSimulationTier(ids[3], .locomotion);
    try std.testing.expectEqual(before, data.collision_bounds.colliding);
}

test "threaded ai gather band cadence matches serial" {
    const allocator = std.testing.allocator;
    var serial_data = DataSystem.init(allocator);
    defer serial_data.deinit();
    var threaded_data = DataSystem.init(allocator);
    defer threaded_data.deinit();
    _ = try bandThinkFixture(&serial_data, 10);
    _ = try bandThinkFixture(&threaded_data, 10);
    var serial = SimulationScopeSystem.init(allocator);
    defer serial.deinit();
    var threaded = SimulationScopeSystem.init(allocator);
    defer threaded.deinit();
    var inline_threads = try inlineThreads();
    defer inline_threads.deinit();
    var workers = try ThreadSystem.init(allocator, std.testing.io, .{ .max_worker_threads = 2 });
    defer workers.deinit();
    const fixed = ScopeConfig{ .items_per_range = scope_range_alignment_items, .max_worker_threads = 2, .adaptive = false };
    try serial.reserveAiRows(serial_data.ai_agents.len());
    try threaded.reserveAiRows(threaded_data.ai_agents.len());
    try serial.orderThinkPhases(&serial_data, null, testThinkGrid(), &inline_threads, .{});
    try threaded.orderThinkPhases(&threaded_data, null, testThinkGrid(), &workers, fixed);
    const serial_population = (try serial.gatherAiPopulations(&serial_data, null, &inline_threads, .{})).population;
    const threaded_population = (try threaded.gatherAiPopulations(&threaded_data, null, &workers, fixed)).population;
    try std.testing.expectEqualSlices(u32, serial_population, threaded_population);
    for ([_]u32{ 0, 1, 4, 16, 32, 64 }) |step| {
        const serial_think = try allocator.dupe(u32, serial.mergeThinkSet(&serial_data, step));
        defer allocator.free(serial_think);
        const threaded_think = threaded.mergeThinkSet(&threaded_data, step);
        try std.testing.expectEqualSlices(u32, serial_think, threaded_think);
    }
}
