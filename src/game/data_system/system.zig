// Copyright (c) 2026 Hammer Forged Games
// All rights reserved.
// Licensed under the MIT License - see LICENSE file for details

//! Persistent gameplay-data owner and ECS storage foundation: entity slots
//! (stable handles with generation-based reuse safety) plus dense SoA
//! component stores from the sibling data_system/ package modules. Structural
//! (create/destroy/component-set) commands are deferred through structural.zig;
//! movement/collision/agent/visual/faction component storage lives in their
//! own per-domain modules, mirroring pathfinding's system.zig + solve.zig split.

const std = @import("std");
const types = @import("types.zig");
const EntityId = types.EntityId;
const retiredSlotGeneration = types.retiredSlotGeneration;
const Component = types.Component;
const ComponentMask = types.ComponentMask;
const component_masks = types.component_masks;
const componentMask = types.componentMask;
const Facing = types.Facing;
const MovementBody = types.MovementBody;
const MovementBodyPtr = types.MovementBodyPtr;
const MovementBodySlice = types.MovementBodySlice;
const ConstMovementBodySlice = types.ConstMovementBodySlice;
const ScopeColumnsSlice = types.ScopeColumnsSlice;
const ConstScopeColumnsSlice = types.ConstScopeColumnsSlice;
const FacingData = types.FacingData;
const PrimitiveVisual = types.PrimitiveVisual;
const ConstPrimitiveVisualSlice = types.ConstPrimitiveVisualSlice;
const AssetReference = types.AssetReference;
const ConstAssetReferenceSlice = types.ConstAssetReferenceSlice;
const BodyLevelFaction = types.BodyLevelFaction;
const MovementSteeringDenseIndices = types.MovementSteeringDenseIndices;
const CollisionBounds = types.CollisionBounds;
const ConstCollisionBoundsSlice = types.ConstCollisionBoundsSlice;
const CollisionResponseMode = types.CollisionResponseMode;
const CollisionResponseMobility = types.CollisionResponseMobility;
const CollisionResponse = types.CollisionResponse;
const ConstCollisionResponseSlice = types.ConstCollisionResponseSlice;
const AiBehavior = types.AiBehavior;
const AiAgent = types.AiAgent;
const ConstAiAgentSlice = types.ConstAiAgentSlice;
const AiAgentSlice = types.AiAgentSlice;
const SteeringAgent = types.SteeringAgent;
const ConstSteeringAgentSlice = types.ConstSteeringAgentSlice;
const ConstWorldLevelSlice = types.ConstWorldLevelSlice;
const Faction = types.Faction;
const StructuralCommand = types.StructuralCommand;
const movement_range_alignment_items = types.movement_range_alignment_items;
const hot_soa_column_alignment = types.hot_soa_column_alignment;
const hotStoreCapacity = types.hotStoreCapacity;
const no_component_row = types.no_component_row;
const MovementBodyStore = @import("movement.zig").MovementBodyStore;
const validateMovementBody = @import("movement.zig").validateMovementBody;
const FacingStore = @import("visual.zig").FacingStore;
const PrimitiveVisualStore = @import("visual.zig").PrimitiveVisualStore;
const AssetReferenceStore = @import("visual.zig").AssetReferenceStore;
const validatePrimitiveVisual = @import("visual.zig").validatePrimitiveVisual;
const SpriteAssetId = @import("../../assets/manifest.zig").SpriteAssetId;
const collision = @import("collision.zig");
const CollisionBoundsStore = collision.CollisionBoundsStore;
const CollisionResponseStore = collision.CollisionResponseStore;
const validateCollisionBounds = collision.validateCollisionBounds;
const validateCollisionResponse = collision.validateCollisionResponse;
const agents = @import("agents.zig");
const AiAgentStore = agents.AiAgentStore;
const SteeringAgentStore = agents.SteeringAgentStore;
const validateAiAgent = agents.validateAiAgent;
const validateSteeringAgent = agents.validateSteeringAgent;
const max_ai_gain = types.max_ai_gain;
const max_steering_neighbor_samples = types.max_steering_neighbor_samples;
const faction_level = @import("faction_level.zig");
const FactionStore = faction_level.FactionStore;
const WorldLevelStore = faction_level.WorldLevelStore;
const perception = @import("perception.zig");
const PerceptionStore = perception.PerceptionStore;
const validateAiPerception = perception.validateAiPerception;
const AiPerception = types.AiPerception;
const max_ai_perception_vision_range = types.max_ai_perception_vision_range;
const ConstPerceptionSlice = types.ConstPerceptionSlice;
const PerceptionSlice = types.PerceptionSlice;
const memory = @import("memory.zig");
const AiMemoryStore = memory.AiMemoryStore;
const validateAiMemory = memory.validateAiMemory;
const AiMemory = types.AiMemory;
const ConstAiMemorySlice = types.ConstAiMemorySlice;
const AiMemorySlice = types.AiMemorySlice;
const affect = @import("affect.zig");
const AiAffectStore = affect.AiAffectStore;
const validateAiAffect = affect.validateAiAffect;
const AiAffect = types.AiAffect;
const ConstAiAffectSlice = types.ConstAiAffectSlice;
const AiAffectSlice = types.AiAffectSlice;
const DestructibleStore = @import("destructible.zig").DestructibleStore;
const Destructible = types.Destructible;
const ConstDestructibleSlice = types.ConstDestructibleSlice;
const structural = @import("structural.zig");
const StructuralPlanScratch = structural.StructuralPlanScratch;
const NullStructuralChangeSink = structural.NullStructuralChangeSink;
const NullStructuralCommitPreparer = structural.NullStructuralCommitPreparer;
const EntitySimulationMetadata = @import("../simulation_scope.zig").EntitySimulationMetadata;
const cognition_stagger_n = @import("../simulation_scope.zig").cognition_stagger_n;
const band_residue_n = @import("../simulation_scope.zig").band_residue_n;
const keep_stagger_phase = @import("../simulation_scope.zig").keep_stagger_phase;
const SimulationScopeStats = @import("../simulation_scope.zig").SimulationScopeStats;
const SimulationTier = @import("../simulation_scope.zig").SimulationTier;
const simd = @import("../../core/simd.zig");

/// Leaf index and slot of an entity's think key. `leaf == think_key_absent` is not in a tree.
pub const ThinkKeyPos = struct {
    leaf: u32 = think_key_absent,
    slot: u32 = 0,
};

pub const think_key_absent: u32 = std.math.maxInt(u32);

/// One movement range's displaced-row count, on its own cache line.
pub const ThinkMotionCount = struct {
    count: u32 align(64) = 0,
    _pad: [60]u8 = undefined,
};

pub const DataSystem = struct {
    allocator: std.mem.Allocator,
    slots: std.ArrayList(EntitySlot) = .empty,
    first_free_slot: ?u32 = null,
    free_slot_count: usize = 0,
    // Live entity count per simulation tier, maintained incrementally on
    // create/destroy/metadata-change so the per-fixed-step scope stats are O(1)
    // instead of scanning every slot. Indexed by @backingInt(SimulationTier).
    tier_counts: [std.meta.tags(SimulationTier).len]usize = @splat(0),
    /// Stamp of movement-row collision allowance. Zero is a packed epoch, not an
    /// unpacked marker. It moves when a tier crosses `allowsCollision`, and when a
    /// movement row is removed, because `swapRemove` can retarget that index.
    collision_allow_epoch: u64 = 0,
    /// Entities recorded with the epoch bump, generation included. Trigger refresh
    /// drains it. Step scratch: it starts empty and is not saved.
    collision_allow_records: std.ArrayList(EntityId) = .empty,
    movement_bodies: MovementBodyStore = .{},
    facings: FacingStore = .{},
    primitive_visuals: PrimitiveVisualStore = .{},
    asset_refs: AssetReferenceStore = .{},
    collision_bounds: CollisionBoundsStore = .{},
    collision_responses: CollisionResponseStore = .{},
    ai_agents: AiAgentStore = .{},
    steering_agents: SteeringAgentStore = .{},
    world_levels: WorldLevelStore = .{},
    factions: FactionStore = .{},
    ai_perceptions: PerceptionStore = .{},
    ai_memories: AiMemoryStore = .{},
    ai_affects: AiAffectStore = .{},
    destructibles: DestructibleStore = .{},
    /// Entities whose think key changed since the last order. One append per epoch.
    think_key_dirty: std.ArrayList(EntityId) = .empty,
    /// `think_key_epoch` when `think_key_dirty` already holds that entity. Indexed by slot.
    think_key_stamp: std.ArrayList(u32) = .empty,
    /// Bumped when the dirty and motion lists are drained, so stamps read empty.
    think_key_epoch: u32 = 1,
    /// Inverse index from entity slot to the think-key leaf. Indexed by slot.
    think_key_pos: std.ArrayList(ThinkKeyPos) = .empty,
    /// Bumped by `clearRetainingCapacity`. The next order drops its trees.
    clear_epoch: u32 = 0,
    /// Displaced entity ids since the last order, in range order.
    think_motion_rows: std.ArrayList(EntityId) = .empty,
    /// Per-range displaced counts for the integrate compact. One slot a range.
    think_motion_counts: std.ArrayList(ThinkMotionCount) = .empty,

    pub fn init(allocator: std.mem.Allocator) DataSystem {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *DataSystem) void {
        self.destructibles.deinit(self.allocator);
        self.ai_affects.deinit(self.allocator);
        self.ai_memories.deinit(self.allocator);
        self.ai_perceptions.deinit(self.allocator);
        self.factions.deinit(self.allocator);
        self.world_levels.deinit(self.allocator);
        self.steering_agents.deinit(self.allocator);
        self.ai_agents.deinit(self.allocator);
        self.collision_responses.deinit(self.allocator);
        self.collision_bounds.deinit(self.allocator);
        self.asset_refs.deinit(self.allocator);
        self.primitive_visuals.deinit(self.allocator);
        self.facings.deinit(self.allocator);
        self.movement_bodies.deinit(self.allocator);
        self.collision_allow_records.deinit(self.allocator);
        self.think_motion_counts.deinit(self.allocator);
        self.think_motion_rows.deinit(self.allocator);
        self.think_key_pos.deinit(self.allocator);
        self.think_key_stamp.deinit(self.allocator);
        self.think_key_dirty.deinit(self.allocator);
        self.slots.deinit(self.allocator);
        self.* = init(self.allocator);
    }

    /// Slot-indexed think-key stamp and inverse index. New slots read as absent. Grow-only.
    /// The dirty list holds at most one id per slot, so the same count covers it.
    pub fn reserveThinkKeySlots(self: *DataSystem, count: usize) !void {
        try self.think_key_stamp.ensureTotalCapacity(self.allocator, count);
        try self.think_key_pos.ensureTotalCapacity(self.allocator, count);
        try self.think_key_dirty.ensureTotalCapacity(self.allocator, count);
        if (self.think_key_stamp.items.len < count) {
            const old = self.think_key_stamp.items.len;
            self.think_key_stamp.items.len = count;
            @memset(self.think_key_stamp.items[old..], 0);
        }
        if (self.think_key_pos.items.len < count) {
            const old = self.think_key_pos.items.len;
            self.think_key_pos.items.len = count;
            @memset(self.think_key_pos.items[old..], .{});
        }
        std.debug.assert(self.think_key_stamp.capacity >= count);
        std.debug.assert(self.think_key_pos.capacity >= count);
        std.debug.assert(self.think_key_dirty.capacity >= count);
    }

    /// Displaced-row windows for `bodies` movement rows. Grow-only.
    pub fn reserveThinkMotion(self: *DataSystem, bodies: usize) !void {
        try self.think_motion_rows.ensureTotalCapacity(self.allocator, bodies);
        try self.think_motion_counts.ensureTotalCapacity(self.allocator, bodies);
        std.debug.assert(self.think_motion_rows.capacity >= bodies);
        std.debug.assert(self.think_motion_counts.capacity >= bodies);
    }

    fn ensureThinkKeyNote(self: *DataSystem) !void {
        try self.reserveThinkKeySlots(self.slots.items.len);
        try self.think_key_dirty.ensureTotalCapacity(self.allocator, self.think_key_dirty.items.len + 1);
    }

    fn noteThinkKey(self: *DataSystem, id: EntityId) void {
        const index: usize = @intCast(id.index);
        std.debug.assert(index < self.think_key_stamp.items.len);
        if (self.think_key_stamp.items[index] == self.think_key_epoch) return;
        self.think_key_stamp.items[index] = self.think_key_epoch;
        self.think_key_dirty.appendAssumeCapacity(id);
    }

    pub fn bumpThinkKeyEpoch(self: *DataSystem) void {
        self.think_key_epoch +%= 1;
        if (self.think_key_epoch == 0) {
            @memset(self.think_key_stamp.items, 0);
            self.think_key_epoch = 1;
        }
    }

    /// O(1): each population-sized store's committed row count.
    pub fn populationRowCounts(self: *const DataSystem) types.PopulationRowCounts {
        return .{
            .movement_bodies = self.movement_bodies.len(),
            .steering_agents = self.steering_agents.len(),
            .ai_agents = self.ai_agents.len(),
            .collision_bounds = self.collision_bounds.len(),
            .ai_perceptions = self.ai_perceptions.len(),
            .ai_memories = self.ai_memories.len(),
            .ai_affects = self.ai_affects.len(),
        };
    }

    pub fn createEntity(self: *DataSystem) !EntityId {
        if (self.first_free_slot) |index| {
            const generation = self.slots.items[@intCast(index)].generation;
            self.unlinkFreeSlot(index, null);
            if (generation == std.math.maxInt(u32)) return error.OutOfMemory;
            self.slots.items[@intCast(index)].alive = true;
            // Scope metadata (tier/chunk/stagger) is born with the movement body
            // as a dense column row, not on the slot. tier_counts is maintained at
            // movement-body add/remove.
            // Reused slots keep their incremented generation so stale IDs cannot
            // address the new entity.
            return EntityId.init(index, generation) catch unreachable;
        }

        // `u32` slot indices: exhausting them fails at this growth seam as `OutOfMemory`.
        if (self.slots.items.len >= std.math.maxInt(u32)) return error.OutOfMemory;
        const index: u32 = @intCast(self.slots.items.len);
        try self.slots.append(self.allocator, .{ .generation = 1, .alive = true });
        return EntityId.init(index, 1) catch unreachable;
    }

    /// Unlinks one free-list node. `previous == null` means `index` is the head.
    pub fn unlinkFreeSlot(self: *DataSystem, index: u32, previous: ?u32) void {
        const next = self.slots.items[@intCast(index)].next_free;
        if (previous) |previous_index| {
            self.slots.items[@intCast(previous_index)].next_free = next;
        } else {
            self.first_free_slot = next;
        }
        self.slots.items[@intCast(index)].next_free = null;
        std.debug.assert(self.free_slot_count > 0);
        self.free_slot_count -= 1;
    }

    pub fn destroyEntity(self: *DataSystem, id: EntityId) error{OutOfMemory}!bool {
        const slot = self.resolveSlot(id) orelse return false;
        const index = id.index;

        // Component stores stay dense. Removing an entity may swap the tail row
        // into this entity's dense index and patch that moved entity's slot.
        if (slot.movement_body_index) |dense_index| try self.removeMovementBodyAt(@intCast(dense_index));
        if (slot.facing_index) |dense_index| self.removeFacingAt(@intCast(dense_index));
        if (slot.primitive_visual_index) |dense_index| self.removePrimitiveVisualAt(@intCast(dense_index));
        if (slot.asset_ref_index) |dense_index| self.removeAssetReferenceAt(@intCast(dense_index));
        if (slot.collision_bounds_index) |dense_index| self.removeCollisionBoundsAt(@intCast(dense_index));
        if (slot.collision_response_index) |dense_index| try self.removeCollisionResponseAt(@intCast(dense_index));
        if (slot.ai_agent_index) |dense_index| try self.removeAiAgentAt(@intCast(dense_index));
        if (slot.steering_agent_index) |dense_index| try self.removeSteeringAgentAt(@intCast(dense_index));
        if (slot.world_level_index) |dense_index| self.removeWorldLevelAt(@intCast(dense_index));
        if (slot.faction_index) |dense_index| self.removeFactionAt(@intCast(dense_index));
        if (slot.ai_perception_index) |dense_index| self.removeAiPerceptionAt(@intCast(dense_index));
        if (slot.ai_memory_index) |dense_index| self.removeAiMemoryAt(@intCast(dense_index));
        if (slot.ai_affect_index) |dense_index| self.removeAiAffectAt(@intCast(dense_index));
        if (slot.destructible_index) |dense_index| self.removeDestructibleAt(@intCast(dense_index));

        // tier_counts is decremented in removeMovementBodyAt (called above) since
        // the tier now lives on the dense movement-body scope row, not the slot.
        const retired_slot = &self.slots.items[@intCast(index)];
        retired_slot.generation = retiredSlotGeneration(retired_slot.generation);
        retired_slot.alive = false;
        retired_slot.next_free = self.first_free_slot;
        retired_slot.component_mask = 0;
        retired_slot.movement_body_index = null;
        retired_slot.facing_index = null;
        retired_slot.primitive_visual_index = null;
        retired_slot.asset_ref_index = null;
        retired_slot.collision_bounds_index = null;
        retired_slot.collision_response_index = null;
        retired_slot.ai_agent_index = null;
        retired_slot.steering_agent_index = null;
        retired_slot.world_level_index = null;
        retired_slot.faction_index = null;
        retired_slot.ai_perception_index = null;
        retired_slot.ai_memory_index = null;
        retired_slot.ai_affect_index = null;
        retired_slot.destructible_index = null;
        self.first_free_slot = index;
        self.free_slot_count += 1;
        return true;
    }

    /// `errdefer` cleanup of an entity this call created. `OutOfMemory` leaves it
    /// alive; the caller's error stands.
    pub fn destroyCreatedEntity(self: *DataSystem, id: EntityId) void {
        const destroyed = self.destroyEntity(id) catch |err| {
            std.debug.assert(err == error.OutOfMemory);
            return;
        };
        _ = destroyed;
    }

    pub fn isAlive(self: *const DataSystem, id: EntityId) bool {
        return self.resolveSlotConst(id) != null;
    }

    pub fn componentMaskFor(self: *const DataSystem, id: EntityId) ComponentMask {
        const slot = self.resolveSlotConst(id) orelse return 0;
        return slot.component_mask;
    }

    pub fn hasComponents(self: *const DataSystem, id: EntityId, mask: ComponentMask) bool {
        const slot = self.resolveSlotConst(id) orelse return false;
        return slot.hasComponents(mask);
    }

    /// Writes the full scope metadata for an entity into its dense scope row, keeping the
    /// row's stagger phase when `metadata.stagger_phase` is `keep_stagger_phase`. A named
    /// phase settles the row and does not change arrival counts, so a later
    /// `commitStaggerPhase` leaves it. The level comes from the entity's `world_level` row
    /// when it has one, and a supplied level must match it; without one, a `null` level
    /// keeps the row's.
    /// Requires a movement body; returns error.InvalidEntity otherwise, and
    /// error.InvalidStaggerPhase for any other phase not below `band_residue_n`.
    pub fn setSimulationMetadata(self: *DataSystem, id: EntityId, metadata: EntitySimulationMetadata) !void {
        try metadata.validate();
        const slot = self.resolveSlot(id) orelse return error.InvalidEntity;
        const di: usize = slot.movement_body_index orelse return error.InvalidEntity;
        const stored = self.movement_bodies.scopeMetadataAt(di);
        var resolved = metadata;
        const names_phase = resolved.stagger_phase != keep_stagger_phase;
        if (!names_phase) resolved.stagger_phase = stored.stagger_phase;
        std.debug.assert(resolved.stagger_phase < band_residue_n);
        if (slot.world_level_index) |world_level_index| {
            const world_level = self.world_levels.get(@intCast(world_level_index));
            if (metadata.level) |level| std.debug.assert(level == world_level);
            resolved.level = world_level;
        } else if (resolved.level == null) resolved.level = stored.level;
        // The record lands before the tier, so a failed append leaves the row.
        try self.noteCollisionAllow(id, stored.tier, metadata.tier);
        self.tier_counts[@backingInt(stored.tier)] -= 1;
        self.tier_counts[@backingInt(metadata.tier)] += 1;
        const old_level = stored.level orelse 0;
        const new_level = resolved.level orelse old_level;
        const key_changed = old_level != new_level or stored.chunk.x != metadata.chunk.x or stored.chunk.y != metadata.chunk.y;
        const think_changed = slot.ai_agent_index != null and (stored.tier != metadata.tier or stored.stagger_phase != resolved.stagger_phase or stored.always_active != resolved.always_active or old_level != new_level);
        if (think_changed) try self.ensureThinkKeyNote();
        // Tier lands before the retarget so a retry does not apply it twice. The chunk and level
        // land after the row is linked, so a failed retarget keeps the old key.
        if (key_changed) {
            var staged = resolved;
            staged.chunk = stored.chunk;
            staged.level = stored.level;
            self.movement_bodies.setScopeMetadata(di, staged);
            if (names_phase) self.movement_bodies.markStaggerSettled(di);
            if (think_changed) self.noteThinkKey(id);
            try self.movement_bodies.retargetDrawable(self.allocator, di, new_level, metadata.chunk.x, metadata.chunk.y);
        }
        self.movement_bodies.setScopeMetadata(di, resolved);
        if (names_phase) self.movement_bodies.markStaggerSettled(di);
        if (think_changed) self.noteThinkKey(id);
        try self.movement_bodies.reserveDrawableNeighborLevels(self.allocator, di);
        self.snapInterpolationIfStill(di, metadata.tier);
        try self.noteMovementParticipation(id);
        const row = self.movementBodyDenseIndex(id) orelse return error.InvalidEntity;
        self.mirrorLinkedScope(row);
        self.movement_bodies.clearPendingRow(row);
    }

    /// Installs the spatial index's cell grid. The same scalars are a no-op.
    pub fn setStaggerCellGrid(self: *DataSystem, cell_size: f32, cells_x: u32, cells_y: u32) void {
        self.movement_bodies.setStaggerCellGrid(cell_size, cells_x, cells_y);
    }

    /// Installs world `world_id`'s cell grid. Id 0 is `setStaggerCellGrid`. Any other id keeps
    /// its own grid and arrival maps. The same scalars are a no-op. Different scalars assert
    /// when that id already has arrivals or level origins.
    pub fn setStaggerWorldGrid(self: *DataSystem, world_id: u32, cell_size: f32, cells_x: u32, cells_y: u32) !void {
        try self.movement_bodies.setStaggerWorldGrid(self.allocator, world_id, cell_size, cells_x, cells_y);
    }

    /// Destroys `world_id`'s holders in reverse commit order, then frees that id's arrival map,
    /// level origins, and holder list. Other ids' rows and maps stay. `error.OutOfMemory` returns
    /// before the first destroy and leaves this id's rows and maps unchanged.
    pub fn releaseStaggerWorld(self: *DataSystem, world_id: u32) error{OutOfMemory}!void {
        const holders = self.movement_bodies.staggerHolderCount(world_id);
        if (holders != 0) {
            const need = self.collision_allow_records.items.len + holders * 3;
            try self.collision_allow_records.ensureTotalCapacity(self.allocator, need);
            const entities = self.movement_bodies.sliceConst().entities;
            while (self.movement_bodies.lastStaggerHolder(world_id)) |row| {
                const before = self.movement_bodies.staggerHolderCount(world_id);
                // `row` is a live movement index below the sliced length.
                const entity = entities[@intCast(row)];
                // Three allow records per holder were reserved above, so the removal cannot allocate.
                const removed = self.destroyEntity(entity) catch unreachable; // lint:allow catch-unreachable: collision-allow records were reserved for every holder
                std.debug.assert(removed);
                std.debug.assert(self.movement_bodies.staggerHolderCount(world_id) == before - 1);
            }
        }
        self.movement_bodies.releaseStaggerWorld(self.allocator, world_id);
    }

    /// Settles `id`'s stagger phase from its cell's AI arrival residue. Returns immediately
    /// when `id` has no movement row, the phase is already settled, no cell grid is
    /// installed, or the row has no AI. A row with no AI stays unsettled and takes no residue.
    /// A new cell reserves its level origin and arrival key before either put; `OutOfMemory`
    /// leaves the row unsettled and inserts neither key.
    pub fn commitStaggerPhase(self: *DataSystem, id: EntityId) !void {
        try self.commitStaggerPhaseMode(id, false);
    }

    /// `commitStaggerPhase` for a structural commit whose preflight reserved one arrival
    /// key and one level origin per AI create. The put does not allocate.
    pub fn commitReservedStaggerPhase(self: *DataSystem, id: EntityId) !void {
        try self.commitStaggerPhaseMode(id, true);
    }

    /// `commitStaggerPhase` against world `world_id`'s grid. Id 0 is that function. Any other
    /// id reserves its own slots. A missing grid settles nothing.
    pub fn commitStaggerPhaseForWorld(self: *DataSystem, id: EntityId, world_id: u32) !void {
        if (world_id == 0) return self.commitStaggerPhase(id);
        const slot = self.resolveSlot(id) orelse return;
        const index: usize = slot.movement_body_index orelse return;
        const level = self.worldLevelConst(id) orelse 0;
        const has_ai = slot.ai_agent_index != null;
        const before = self.movement_bodies.scopeMetadataAt(index).stagger_phase;
        if (has_ai and self.movement_bodies.staggerCommitOpen(index)) try self.ensureThinkKeyNote();
        try self.movement_bodies.commitStagger(self.allocator, world_id, index, level, has_ai, false);
        if (has_ai and self.movement_bodies.scopeMetadataAt(index).stagger_phase != before) self.noteThinkKey(id);
        self.mirrorLinkedScope(index);
    }

    fn commitStaggerPhaseMode(self: *DataSystem, id: EntityId, assume_capacity: bool) !void {
        const slot = self.resolveSlot(id) orelse return;
        const index: usize = slot.movement_body_index orelse return;
        if (!self.movement_bodies.staggerCommitOpen(index)) return;
        const level = self.worldLevelConst(id) orelse 0;
        const has_ai = slot.ai_agent_index != null;
        const before = self.movement_bodies.scopeMetadataAt(index).stagger_phase;
        if (has_ai) try self.ensureThinkKeyNote();
        try self.movement_bodies.commitStagger(self.allocator, 0, index, level, has_ai, assume_capacity);
        if (has_ai and self.movement_bodies.scopeMetadataAt(index).stagger_phase != before) self.noteThinkKey(id);
        self.mirrorLinkedScope(index);
    }

    /// Changes an entity's simulation tier while preserving chunk, stagger_phase,
    /// and always_active. Processors must not call this inside worker ranges; use
    /// a .set_simulation_tier structural command for deferred tier changes.
    pub fn setSimulationTier(self: *DataSystem, id: EntityId, tier: SimulationTier) !void {
        const slot = self.resolveSlot(id) orelse return error.InvalidEntity;
        const di: usize = slot.movement_body_index orelse return error.InvalidEntity;
        const old_tier = self.movement_bodies.tierAt(di);
        const think_changed = slot.ai_agent_index != null and old_tier != tier;
        if (think_changed) try self.ensureThinkKeyNote();
        // The record lands before the tier, so a failed append leaves the row.
        try self.noteCollisionAllow(id, old_tier, tier);
        self.tier_counts[@backingInt(old_tier)] -= 1;
        self.tier_counts[@backingInt(tier)] += 1;
        self.movement_bodies.setTier(di, tier);
        if (think_changed) self.noteThinkKey(id);
        // chunk, stagger_phase, and always_active are intentionally preserved.
        self.snapInterpolationIfStill(di, tier);
        try self.noteMovementParticipation(id);
        const row = self.movementBodyDenseIndex(id) orelse return error.InvalidEntity;
        self.mirrorLinkedScope(row);
    }

    // A tier that crosses `allowsCollision` stamps the epoch. The entity is recorded
    // before the bump; a failed append leaves the epoch and the tier alone.
    fn noteCollisionAllow(self: *DataSystem, id: EntityId, old_tier: SimulationTier, new_tier: SimulationTier) error{OutOfMemory}!void {
        if (old_tier.allowsCollision() == new_tier.allowsCollision()) return;
        try self.collision_allow_records.append(self.allocator, id);
        self.collision_allow_epoch +%= 1;
    }

    /// When an entity enters a non-moving tier, snap previous to position so render
    /// interpolation does not oscillate, and zero its velocity.
    fn snapInterpolationIfStill(self: *DataSystem, di: usize, tier: SimulationTier) void {
        if (tier.allowsMovement()) return;
        self.movement_bodies.snapPreviousToPosition(di);
        self.movement_bodies.zeroVelocity(di);
    }

    /// Mutable dense scope columns (chunk_x/y written in-pass by the movement processor).
    pub fn scopeColumnsSlice(self: *DataSystem) ScopeColumnsSlice {
        return self.movement_bodies.scopeSlice();
    }

    /// Const dense scope columns for the movement gather and tier policy scans.
    pub fn scopeColumnsSliceConst(self: *const DataSystem) ConstScopeColumnsSlice {
        return self.movement_bodies.scopeSliceConst();
    }

    /// Live count of entities at a given tier (O(1), incrementally maintained).
    /// The scope system uses this for fast-path gather decisions: when no entity
    /// is below a stage's required tier, the stage runs full-active with no scan.
    pub fn tierCount(self: *const DataSystem, tier: SimulationTier) usize {
        return self.tier_counts[@backingInt(tier)];
    }

    /// Current full-active scope counters. Tier histograms come from the
    /// incrementally-maintained `tier_counts` (O(1), no per-step slot scan); stage
    /// counts come free from dense slice lengths. The collision stage reads only the
    /// dynamic bounds rows (static obstacles live in the static colliders), the same set
    /// the scoped gather filters. `total_entities` is the count of entities carrying a
    /// simulation tier (i.e. those with a movement body), not the full live-entity set.
    pub fn simulationScopeStatsFullActive(self: *const DataSystem) SimulationScopeStats {
        var total_entities: usize = 0;
        for (self.tier_counts) |count| total_entities += count;
        return .{
            .total_entities = total_entities,
            .dormant_entities = self.tier_counts[@backingInt(SimulationTier.dormant)],
            .kinematic_entities = self.tier_counts[@backingInt(SimulationTier.kinematic)],
            .locomotion_entities = self.tier_counts[@backingInt(SimulationTier.locomotion)],
            .cognition_entities = self.tier_counts[@backingInt(SimulationTier.cognition)],
            .lowest_entities = self.tier_counts[@backingInt(SimulationTier.lowest)],
            .movement_stage_entities = self.movement_bodies.advancing,
            .collision_stage_entities = self.collision_bounds.colliding,
            .collision_response_stage_entities = self.collision_responses.len(),
            .ai_stage_entities = self.ai_agents.len(),
            .steering_stage_entities = self.steering_agents.len(),
        };
    }

    pub fn isStaticNavigationObstacle(self: *const DataSystem, id: EntityId) bool {
        const obstacle_mask = component_masks.movement_body | component_masks.collision_bounds | component_masks.collision_response;
        if (!self.hasComponents(id, obstacle_mask)) return false;
        const response = self.collisionResponseConst(id) orelse return false;
        return response.mobility == .static;
    }

    /// The columns `staticObstacleAt` reads, sliced once. O(1).
    pub fn staticObstacleColumns(self: *const DataSystem) types.StaticObstacleColumns {
        const movement = self.movementBodySliceConst();
        const bounds = self.collisionBoundsSliceConst();
        return .{
            .position_x = movement.position_x,
            .position_y = movement.position_y,
            .offset_x = bounds.offset_x,
            .offset_y = bounds.offset_y,
            .size_x = bounds.size_x,
            .size_y = bounds.size_y,
            .mobilities = self.collisionResponseSliceConst().mobilities,
            .levels = self.worldLevelSliceConst().levels,
        };
    }

    /// The static navigation obstacle at entity slot `index` (below `slots.items.len`), under
    /// the slot's live id:
    /// a live slot with a movement body, collision bounds, and a static collision response,
    /// read through `columns` (`staticObstacleColumns`); null otherwise. Its rect is
    /// `math.aabbFromOffsetSize` of its position, offset and size, and its level
    /// `worldLevelConst`'s or 0. One slot read and one row read per store, no slice built;
    /// safe on workers while the stores are unchanged.
    pub fn staticObstacleAt(self: *const DataSystem, index: usize, columns: types.StaticObstacleColumns) ?types.StaticObstacle {
        const slot = &self.slots.items[index];
        if (!slot.alive) return null;
        const body = slot.movement_body_index orelse return null;
        const bounds = slot.collision_bounds_index orelse return null;
        const response = slot.collision_response_index orelse return null;
        if (columns.mobilities[response] != .static) return null;
        return .{
            // Entity slots stay below maxInt(u32), the invalid index.
            .entity = .{ .index = @intCast(index), .generation = slot.generation },
            .level = if (slot.world_level_index) |level| columns.levels[level] else 0,
            .x = columns.position_x[body],
            .y = columns.position_y[body],
            .offset_x = columns.offset_x[bounds],
            .offset_y = columns.offset_y[bounds],
            .size_x = columns.size_x[bounds],
            .size_y = columns.size_y[bounds],
        };
    }

    /// `staticObstacleAt` of `id`'s slot when `id` is live (its slot's generation); null for
    /// a stale or invalid id. O(1); safe on workers while the stores are unchanged.
    pub fn staticObstacle(self: *const DataSystem, id: EntityId, columns: types.StaticObstacleColumns) ?types.StaticObstacle {
        _ = self.resolveSlotConst(id) orelse return null;
        return self.staticObstacleAt(id.index, columns);
    }

    pub fn clearRetainingCapacity(self: *DataSystem) void {
        // Reset invalidates all existing IDs while keeping allocated component
        // columns warm for the next state/session.
        self.destructibles.clearRetainingCapacity();
        self.ai_affects.clearRetainingCapacity();
        self.ai_memories.clearRetainingCapacity();
        self.ai_perceptions.clearRetainingCapacity();
        self.factions.clearRetainingCapacity();
        self.world_levels.clearRetainingCapacity();
        self.steering_agents.clearRetainingCapacity();
        self.ai_agents.clearRetainingCapacity();
        self.asset_refs.clearRetainingCapacity();
        self.collision_bounds.clearRetainingCapacity();
        self.collision_responses.clearRetainingCapacity();
        self.primitive_visuals.clearRetainingCapacity();
        self.facings.clearRetainingCapacity();
        self.movement_bodies.clearRetainingCapacity();
        self.collision_allow_records.clearRetainingCapacity();
        self.think_key_dirty.clearRetainingCapacity();
        self.think_motion_rows.clearRetainingCapacity();
        self.clear_epoch +%= 1;
        self.bumpThinkKeyEpoch();

        self.first_free_slot = null;
        self.free_slot_count = self.slots.items.len;
        self.tier_counts = @splat(0);
        for (self.slots.items, 0..) |*slot, index| {
            slot.generation = retiredSlotGeneration(slot.generation);
            slot.alive = false;
            slot.next_free = self.first_free_slot;
            slot.component_mask = 0;
            slot.movement_body_index = null;
            slot.facing_index = null;
            slot.primitive_visual_index = null;
            slot.asset_ref_index = null;
            slot.collision_bounds_index = null;
            slot.collision_response_index = null;
            slot.ai_agent_index = null;
            slot.steering_agent_index = null;
            slot.world_level_index = null;
            slot.faction_index = null;
            slot.ai_perception_index = null;
            slot.ai_memory_index = null;
            slot.ai_affect_index = null;
            slot.destructible_index = null;
            self.first_free_slot = @intCast(index);
        }
    }

    pub fn reset(self: *DataSystem) void {
        self.clearRetainingCapacity();
    }

    pub fn setMovementBody(self: *DataSystem, id: EntityId, body: MovementBody) !void {
        try self.setMovementBodyMode(id, body, false);
    }

    /// `setMovementBody` when the commit's drawable slots are already reserved.
    pub fn setMovementBodyReserved(self: *DataSystem, id: EntityId, body: MovementBody) !void {
        try self.setMovementBodyMode(id, body, true);
    }

    fn setMovementBodyMode(self: *DataSystem, id: EntityId, body: MovementBody, reserved: bool) !void {
        try validateMovementBody(body);
        // Public set* calls are upserts: existing component rows are overwritten,
        // while missing rows are appended and registered in the entity slot.
        const slot = self.resolveSlot(id) orelse return error.InvalidEntity;
        if (slot.movement_body_index) |index| {
            const stored = self.movement_bodies.get(@intCast(index));
            const position_changed = slot.ai_agent_index != null and (stored.position.x != body.position.x or stored.position.y != body.position.y or stored.previous_position.x != body.previous_position.x or stored.previous_position.y != body.previous_position.y);
            if (position_changed) try self.ensureThinkKeyNote();
            self.movement_bodies.set(@intCast(index), body);
            // A failed create leaves the row without its world-level mirror. This upsert is the retry.
            // The flag follows a successful sync, same as the create path.
            if (slot.world_level_index) |world_level_index| {
                const level = self.world_levels.get(@intCast(world_level_index));
                try self.syncScopeLevelFromWorldLevel(id, level, reserved);
                self.movement_bodies.setHasWorldLevel(index, true);
            }
            if (position_changed) self.noteThinkKey(id);
            try self.noteMovementParticipation(id);
            self.noteRestingPosition(id);
            return;
        }

        // Removal records this id and, when the row is not the tail, the id swapRemove
        // moves. Reserved before the append so that cleanup cannot allocate.
        if (slot.ai_agent_index != null) try self.ensureThinkKeyNote();
        try self.collision_allow_records.ensureTotalCapacity(self.allocator, self.collision_allow_records.items.len + 2);
        const dense_index = try self.movement_bodies.append(self.allocator, id, body);
        slot.movement_body_index = dense_index;
        slot.addComponent(.movement_body);
        // The new scope row defaults to .cognition (see MovementBodyStore.append).
        self.tier_counts[@backingInt(SimulationTier.cognition)] += 1;
        // A primitive-visual row may already exist for this entity (e.g. movement
        // body re-added after being destroyed while the visual persisted) — sync
        // the new row's flag so render collect doesn't skip it.
        if (slot.primitive_visual_index != null) {
            try self.linkMovementVisual(dense_index, reserved);
            // Before the level sync, so a failed sync cannot leave a linked row of defaults.
            self.mirrorDrawableAppearance(id);
        }
        // Bounds and AI rows may already exist: the new row mirrors them for the world gate.
        if (slot.collision_bounds_index) |bounds_index| {
            self.movement_bodies.setCollisionBounds(dense_index, self.collision_bounds.get(@intCast(bounds_index)));
        }
        if (slot.ai_agent_index) |ai_index| {
            self.movement_bodies.setHasAiAgent(dense_index, true);
            self.movement_bodies.setAiRow(dense_index, ai_index);
            self.ai_agents.setMovementRow(ai_index, dense_index);
            self.mirrorLinkedScope(dense_index);
        }
        if (slot.collision_bounds_index) |bounds_index| {
            self.movement_bodies.setBoundsRow(dense_index, bounds_index);
            self.collision_bounds.setMovementRow(bounds_index, dense_index);
            self.collision_bounds.setTier(bounds_index, self.movement_bodies.tierAt(dense_index));
        }
        // A world-level row may already exist (setWorldLevel called first) —
        // sync it onto the new scope row.
        if (slot.world_level_index) |world_level_index| {
            const level = self.world_levels.get(@intCast(world_level_index));
            try self.syncScopeLevelFromWorldLevel(id, level, reserved);
            self.movement_bodies.setHasWorldLevel(dense_index, true);
        }
        try self.noteMovementParticipation(id);
        self.noteRestingPosition(id);
        if (slot.ai_agent_index != null) self.noteThinkKey(id);
    }

    fn linkMovementVisual(self: *DataSystem, movement_index: u32, reserved: bool) !void {
        const index: usize = movement_index;
        if (reserved) {
            self.movement_bodies.linkReservedVisual(index);
        } else {
            try self.movement_bodies.setHasPrimitiveVisual(self.allocator, index, true);
        }
    }

    pub fn movementBodyPtr(self: *DataSystem, id: EntityId) ?MovementBodyPtr {
        const slot = self.resolveSlot(id) orelse return null;
        const dense_index = slot.movement_body_index orelse return null;
        return self.movement_bodies.ptrAt(@intCast(dense_index));
    }

    pub fn movementBodyConst(self: *const DataSystem, id: EntityId) ?MovementBody {
        const slot = self.resolveSlotConst(id) orelse return null;
        const dense_index = slot.movement_body_index orelse return null;
        return self.movement_bodies.get(@intCast(dense_index));
    }

    pub fn movementBodyDenseIndex(self: *const DataSystem, id: EntityId) ?usize {
        const slot = self.resolveSlotConst(id) orelse return null;
        const dense_index = slot.movement_body_index orelse return null;
        return @intCast(dense_index);
    }

    /// `id`'s movement row from a stored `hint`: the hint while `entities[hint]` still names
    /// `id` (index and generation), else one slot resolve; null with no movement body.
    /// `entities` is the movement store's entity column the caller sliced once.
    pub fn movementBodyDenseIndexHinted(self: *const DataSystem, entities: []const EntityId, id: EntityId, hint: usize) ?usize {
        if (hint < entities.len and entities[hint].eql(id)) return hint;
        return self.movementBodyDenseIndex(id);
    }

    pub fn bodyLevelFaction(self: *const DataSystem, id: EntityId) ?BodyLevelFaction {
        const slot = self.resolveSlotConst(id) orelse return null;
        const movement_body = slot.movement_body_index orelse return null;
        return .{
            .movement_body = @intCast(movement_body),
            .level = if (slot.world_level_index) |index| self.world_levels.get(@intCast(index)) else null,
            .faction = if (slot.faction_index) |index| self.factions.factionAt(@intCast(index)) else null,
        };
    }

    pub fn movementBodySlice(self: *DataSystem) MovementBodySlice {
        return self.movement_bodies.slice();
    }

    pub fn movementBodySliceConst(self: *const DataSystem) ConstMovementBodySlice {
        return self.movement_bodies.sliceConst();
    }

    pub fn setFacing(self: *DataSystem, id: EntityId, facing: FacingData) !void {
        const slot = self.resolveSlot(id) orelse return error.InvalidEntity;
        if (slot.facing_index) |index| {
            self.facings.setDirection(@intCast(index), facing.direction);
        } else {
            const dense_index = try self.facings.append(self.allocator, id, facing);
            slot.facing_index = dense_index;
            slot.addComponent(.facing);
        }
        self.mirrorDrawableAppearance(id);
    }

    pub fn facingConst(self: *const DataSystem, id: EntityId) ?FacingData {
        const slot = self.resolveSlotConst(id) orelse return null;
        const dense_index = slot.facing_index orelse return null;
        return .{ .direction = self.facings.directionAt(@intCast(dense_index)) };
    }

    pub fn setPrimitiveVisual(self: *DataSystem, id: EntityId, visual: PrimitiveVisual) !void {
        try self.setPrimitiveVisualMode(id, visual, false);
    }

    /// `setPrimitiveVisual` when the commit's drawable slots are already reserved.
    pub fn setPrimitiveVisualReserved(self: *DataSystem, id: EntityId, visual: PrimitiveVisual) !void {
        try self.setPrimitiveVisualMode(id, visual, true);
    }

    fn setPrimitiveVisualMode(self: *DataSystem, id: EntityId, visual: PrimitiveVisual, reserved: bool) !void {
        try validatePrimitiveVisual(visual);
        const slot = self.resolveSlot(id) orelse return error.InvalidEntity;
        if (slot.primitive_visual_index) |index| {
            self.primitive_visuals.set(@intCast(index), visual);
            if (slot.movement_body_index) |movement_index| {
                try self.linkMovementVisual(movement_index, reserved);
            }
            self.mirrorDrawableAppearance(id);
            return;
        }

        const dense_index = try self.primitive_visuals.append(self.allocator, id, visual);
        slot.primitive_visual_index = dense_index;
        slot.addComponent(.primitive_visual);
        if (slot.movement_body_index) |movement_index| {
            try self.linkMovementVisual(movement_index, reserved);
        }
        self.mirrorDrawableAppearance(id);
    }

    pub fn primitiveVisualConst(self: *const DataSystem, id: EntityId) ?PrimitiveVisual {
        const slot = self.resolveSlotConst(id) orelse return null;
        const dense_index = slot.primitive_visual_index orelse return null;
        return self.primitive_visuals.get(@intCast(dense_index));
    }

    /// One slot resolve → dense movement + steering-agent indices for steering select.
    /// Null if the entity is missing either component (or is not alive).
    pub fn movementSteeringDenseIndices(self: *const DataSystem, id: EntityId) ?MovementSteeringDenseIndices {
        const slot = self.resolveSlotConst(id) orelse return null;
        const movement = slot.movement_body_index orelse return null;
        const steering = slot.steering_agent_index orelse return null;
        return .{
            .movement = @intCast(movement),
            .steering = @intCast(steering),
        };
    }

    pub fn setAssetReference(self: *DataSystem, id: EntityId, asset_ref: AssetReference) !void {
        const slot = self.resolveSlot(id) orelse return error.InvalidEntity;

        if (slot.asset_ref_index) |index| {
            self.asset_refs.set(@intCast(index), asset_ref);
        } else {
            const dense_index = try self.asset_refs.append(self.allocator, id, asset_ref);
            slot.asset_ref_index = dense_index;
            slot.addComponent(.asset_reference);
        }
        self.mirrorDrawableAppearance(id);
    }

    // One write of every appearance column. A facing change rewrites visual and asset too.
    fn mirrorDrawableAppearance(self: *DataSystem, id: EntityId) void {
        const slot = self.resolveSlot(id) orelse return;
        const movement_index = slot.movement_body_index orelse return;
        const visual_index = slot.primitive_visual_index orelse return;
        const visual = self.primitive_visuals.get(@intCast(visual_index));
        const asset = if (slot.asset_ref_index) |index| self.asset_refs.get(@intCast(index)) else null;
        const direction = if (slot.facing_index) |index| self.facings.directionAt(@intCast(index)) else Facing.down;
        self.movement_bodies.writeDrawableAppearance(@intCast(movement_index), .{
            .size_x = visual.size.x,
            .size_y = visual.size.y,
            .color_r = visual.color.r,
            .color_g = visual.color.g,
            .color_b = visual.color.b,
            .color_a = visual.color.a,
            .depth_value = @backingInt(visual.depth),
            .has_asset = asset != null,
            .sprite = if (asset) |row| row.sprite else @as(SpriteAssetId, @fromBackingInt(0)),
            .atlas_entry_id = if (asset) |row| row.atlas_entry_id else AssetReference.no_atlas_entry,
            .has_facing = slot.facing_index != null,
            .direction = direction,
            .marker_color_r = visual.marker_color.r,
            .marker_color_g = visual.marker_color.g,
            .marker_color_b = visual.marker_color.b,
            .marker_color_a = visual.marker_color.a,
            .marker_depth_value = @backingInt(visual.marker_depth_band),
            .marker_length = visual.marker_length,
            .marker_depth = visual.marker_depth,
            .marker_margin = visual.marker_margin,
        });
    }

    pub fn assetReferenceSliceConst(self: *const DataSystem) ConstAssetReferenceSlice {
        return self.asset_refs.sliceConst();
    }

    pub fn setCollisionBounds(self: *DataSystem, id: EntityId, bounds: CollisionBounds) !void {
        try validateCollisionBounds(bounds);
        const slot = self.resolveSlot(id) orelse return error.InvalidEntity;
        if (slot.collision_bounds_index) |index| {
            self.collision_bounds.set(@intCast(index), bounds);
            if (slot.movement_body_index) |movement_index| self.movement_bodies.setCollisionBounds(movement_index, bounds);
            return;
        }

        const dense_index = try self.collision_bounds.append(self.allocator, id, bounds);
        slot.collision_bounds_index = dense_index;
        slot.addComponent(.collision_bounds);
        if (slot.movement_body_index) |movement_index| {
            self.movement_bodies.setCollisionBounds(movement_index, bounds);
            self.movement_bodies.setBoundsRow(movement_index, dense_index);
            self.collision_bounds.setMovementRow(dense_index, movement_index);
            self.collision_bounds.setTier(dense_index, self.movement_bodies.tierAt(movement_index));
        }
        // In-place size writes do not change membership. Append can complete a static obstacle.
        self.syncDynamicBounds(id);
    }

    pub fn collisionBoundsConst(self: *const DataSystem, id: EntityId) ?CollisionBounds {
        const slot = self.resolveSlotConst(id) orelse return null;
        const dense_index = slot.collision_bounds_index orelse return null;
        return self.collision_bounds.get(@intCast(dense_index));
    }

    pub fn collisionBoundsSliceConst(self: *const DataSystem) ConstCollisionBoundsSlice {
        return self.collision_bounds.sliceConst();
    }

    pub fn setCollisionResponse(self: *DataSystem, id: EntityId, response: CollisionResponse) !void {
        try validateCollisionResponse(response);
        const slot = self.resolveSlot(id) orelse return error.InvalidEntity;
        if (slot.collision_response_index) |index| {
            self.collision_responses.set(@intCast(index), response);
            try self.noteMovementParticipation(id);
            return;
        }

        const dense_index = try self.collision_responses.append(self.allocator, id, response);
        slot.collision_response_index = dense_index;
        slot.addComponent(.collision_response);
        try self.noteMovementParticipation(id);
    }

    pub fn collisionResponseConst(self: *const DataSystem, id: EntityId) ?CollisionResponse {
        const slot = self.resolveSlotConst(id) orelse return null;
        const dense_index = slot.collision_response_index orelse return null;
        return self.collision_responses.get(@intCast(dense_index));
    }

    pub fn collisionResponseSliceConst(self: *const DataSystem) ConstCollisionResponseSlice {
        return self.collision_responses.sliceConst();
    }

    pub fn setAiAgent(self: *DataSystem, id: EntityId, agent: AiAgent) !void {
        try validateAiAgent(agent);
        const slot = self.resolveSlot(id) orelse return error.InvalidEntity;
        if (slot.ai_agent_index) |index| {
            self.ai_agents.set(@intCast(index), agent);
            return;
        }

        try self.ensureThinkKeyNote();
        const dense_index = try self.ai_agents.append(self.allocator, id, agent);
        slot.ai_agent_index = dense_index;
        slot.addComponent(.ai_agent);
        if (slot.movement_body_index) |movement_index| {
            self.movement_bodies.setHasAiAgent(movement_index, true);
            self.movement_bodies.setAiRow(movement_index, dense_index);
            self.ai_agents.setMovementRow(dense_index, movement_index);
            self.mirrorLinkedScope(movement_index);
        }
        if (slot.faction_index) |faction_index| {
            self.ai_agents.setFactionColumn(dense_index, self.factions.factionAt(faction_index));
        }
        if (slot.ai_perception_index) |perception_index| self.ai_agents.setPerceptionRow(dense_index, perception_index);
        if (slot.ai_memory_index) |memory_index| self.ai_agents.setMemoryRow(dense_index, memory_index);
        if (slot.ai_affect_index) |affect_index| self.ai_agents.setAffectRow(dense_index, affect_index);
        self.noteThinkKey(id);
        try self.noteMovementParticipation(id);
    }

    pub fn aiAgentSliceConst(self: *const DataSystem) ConstAiAgentSlice {
        return self.ai_agents.sliceConst();
    }

    /// Mutable hot-column view for arbitration's per-step sticky-selection
    /// write-back (active_behavior, commitment_remaining, last_score).
    pub fn aiAgentSlice(self: *DataSystem) AiAgentSlice {
        return self.ai_agents.slice();
    }

    pub fn setSteeringAgent(self: *DataSystem, id: EntityId, agent: SteeringAgent) !void {
        try validateSteeringAgent(agent);
        const slot = self.resolveSlot(id) orelse return error.InvalidEntity;
        if (slot.steering_agent_index) |index| {
            self.steering_agents.set(@intCast(index), agent);
            return;
        }

        const dense_index = try self.steering_agents.append(self.allocator, id, agent);
        slot.steering_agent_index = dense_index;
        slot.addComponent(.steering_agent);
        try self.noteMovementParticipation(id);
    }

    pub fn steeringAgentDenseIndex(self: *const DataSystem, id: EntityId) ?usize {
        const slot = self.resolveSlotConst(id) orelse return null;
        const dense_index = slot.steering_agent_index orelse return null;
        return @intCast(dense_index);
    }

    pub fn steeringAgentSliceConst(self: *const DataSystem) ConstSteeringAgentSlice {
        return self.steering_agents.sliceConst();
    }

    pub fn setWorldLevel(self: *DataSystem, id: EntityId, level: u16) !void {
        try self.setWorldLevelMode(id, level, false);
    }

    /// `setWorldLevel` when the commit's drawable slots are already reserved.
    pub fn setWorldLevelReserved(self: *DataSystem, id: EntityId, level: u16) !void {
        try self.setWorldLevelMode(id, level, true);
    }

    fn setWorldLevelMode(self: *DataSystem, id: EntityId, level: u16, reserved: bool) !void {
        const slot = self.resolveSlot(id) orelse return error.InvalidEntity;
        if (slot.world_level_index) |index| {
            self.world_levels.set(@intCast(index), level);
        } else {
            const dense_index = try self.world_levels.append(self.allocator, id, level);
            slot.world_level_index = dense_index;
            slot.addComponent(.world_level);
        }
        try self.syncScopeLevelFromWorldLevel(id, level, reserved);
        if (slot.movement_body_index) |movement_index| {
            self.movement_bodies.setHasWorldLevel(@intCast(movement_index), true);
        }
    }

    pub fn worldLevelConst(self: *const DataSystem, id: EntityId) ?u16 {
        const slot = self.resolveSlotConst(id) orelse return null;
        const dense_index = slot.world_level_index orelse return null;
        return self.world_levels.get(@intCast(dense_index));
    }

    pub fn worldLevelSliceConst(self: *const DataSystem) ConstWorldLevelSlice {
        return self.world_levels.sliceConst();
    }

    pub fn setFaction(self: *DataSystem, id: EntityId, entity_faction: Faction) !void {
        const slot = self.resolveSlot(id) orelse return error.InvalidEntity;
        const previous = if (slot.faction_index) |index| self.factions.factionAt(@intCast(index)) else null;
        const think_changed = slot.ai_agent_index != null and if (previous) |faction| faction != entity_faction else true;
        if (think_changed) try self.ensureThinkKeyNote();
        if (slot.faction_index) |index| {
            self.factions.setFaction(@intCast(index), entity_faction);
        } else {
            const dense_index = try self.factions.append(self.allocator, id, entity_faction);
            slot.faction_index = dense_index;
            slot.addComponent(.faction);
        }
        if (slot.ai_agent_index) |ai_index| self.ai_agents.setFactionColumn(ai_index, entity_faction);
        if (think_changed) self.noteThinkKey(id);
    }

    pub fn factionConst(self: *const DataSystem, id: EntityId) ?Faction {
        const slot = self.resolveSlotConst(id) orelse return null;
        const dense_index = slot.faction_index orelse return null;
        return self.factions.factionAt(@intCast(dense_index));
    }

    pub fn setAiPerception(self: *DataSystem, id: EntityId, perception_value: AiPerception) !void {
        try validateAiPerception(perception_value);
        const slot = self.resolveSlot(id) orelse return error.InvalidEntity;
        if (slot.ai_perception_index) |index| {
            // Upsert on an existing row is a retune: PerceptionStore.set only
            // touches the cold tunables and preserves live hot sensing state.
            self.ai_perceptions.set(@intCast(index), perception_value);
            return;
        }

        const dense_index = try self.ai_perceptions.append(self.allocator, id, perception_value);
        slot.ai_perception_index = dense_index;
        slot.addComponent(.ai_perception);
        self.attachOptionalAiRow(slot, .perception, dense_index);
    }

    pub fn aiPerceptionSliceConst(self: *const DataSystem) ConstPerceptionSlice {
        return self.ai_perceptions.sliceConst();
    }

    /// Dense `PerceptionStore` row index for `id`, or `null` when the entity
    /// carries no `AiPerception` component. Mirrors `movementBodyDenseIndex`;
    /// `PerceptionSystem`'s gather uses this to distinguish scoped AI agents
    /// that sense from those that do not.
    pub fn aiPerceptionDenseIndex(self: *const DataSystem, id: EntityId) ?usize {
        const slot = self.resolveSlotConst(id) orelse return null;
        const dense_index = slot.ai_perception_index orelse return null;
        return @intCast(dense_index);
    }

    /// Mutable hot-column view for PerceptionSystem's per-step sensed-state writes.
    pub fn perceptionSlice(self: *DataSystem) PerceptionSlice {
        return self.ai_perceptions.slice();
    }

    pub fn setAiMemory(self: *DataSystem, id: EntityId, memory_value: AiMemory) !void {
        try validateAiMemory(memory_value);
        const slot = self.resolveSlot(id) orelse return error.InvalidEntity;
        if (slot.ai_memory_index) |index| {
            self.ai_memories.set(@intCast(index), memory_value);
            return;
        }

        const dense_index = try self.ai_memories.append(self.allocator, id, memory_value);
        slot.ai_memory_index = dense_index;
        slot.addComponent(.ai_memory);
        self.attachOptionalAiRow(slot, .memory, dense_index);
    }

    pub fn aiMemorySliceConst(self: *const DataSystem) ConstAiMemorySlice {
        return self.ai_memories.sliceConst();
    }

    /// Dense `AiMemoryStore` row index for `id`, or `null` when the entity
    /// carries no `AiMemory` component. Mirrors `aiPerceptionDenseIndex`.
    pub fn aiMemoryDenseIndex(self: *const DataSystem, id: EntityId) ?usize {
        const slot = self.resolveSlotConst(id) orelse return null;
        const dense_index = slot.ai_memory_index orelse return null;
        return @intCast(dense_index);
    }

    /// Mutable hot-column view for `AiMemorySystem`'s per-step refresh/decay writes.
    pub fn aiMemorySlice(self: *DataSystem) AiMemorySlice {
        return self.ai_memories.slice();
    }

    pub fn setAiAffect(self: *DataSystem, id: EntityId, affect_value: AiAffect) !void {
        try validateAiAffect(affect_value);
        const slot = self.resolveSlot(id) orelse return error.InvalidEntity;
        if (slot.ai_affect_index) |index| {
            // Upsert on an existing row is a retune: AiAffectStore.set only
            // touches the cold tunables and preserves live hot appraisal state.
            self.ai_affects.set(@intCast(index), affect_value);
            return;
        }

        const dense_index = try self.ai_affects.append(self.allocator, id, affect_value);
        slot.ai_affect_index = dense_index;
        slot.addComponent(.ai_affect);
        self.attachOptionalAiRow(slot, .affect, dense_index);
    }

    pub fn aiAffectSliceConst(self: *const DataSystem) ConstAiAffectSlice {
        return self.ai_affects.sliceConst();
    }

    /// Dense `AiAffectStore` row index for `id`, or `null` when the entity
    /// carries no `AiAffect` component. Mirrors `aiMemoryDenseIndex`.
    pub fn aiAffectDenseIndex(self: *const DataSystem, id: EntityId) ?usize {
        const slot = self.resolveSlotConst(id) orelse return null;
        const dense_index = slot.ai_affect_index orelse return null;
        return @intCast(dense_index);
    }

    /// Mutable hot-column view for `AffectSystem`'s per-step appraisal writes.
    pub fn aiAffectSlice(self: *DataSystem) AiAffectSlice {
        return self.ai_affects.slice();
    }

    pub fn setDestructible(self: *DataSystem, id: EntityId, value: Destructible) !void {
        const slot = self.resolveSlot(id) orelse return error.InvalidEntity;
        if (slot.destructible_index) |index| {
            self.destructibles.set(@intCast(index), value);
            return;
        }

        const dense_index = try self.destructibles.append(self.allocator, id, value);
        slot.destructible_index = dense_index;
        slot.addComponent(.destructible);
    }

    pub fn destructibleConst(self: *const DataSystem, id: EntityId) ?Destructible {
        const slot = self.resolveSlotConst(id) orelse return null;
        const dense_index = slot.destructible_index orelse return null;
        return self.destructibles.get(@intCast(dense_index));
    }

    pub fn destructibleSliceConst(self: *const DataSystem) ConstDestructibleSlice {
        return self.destructibles.sliceConst();
    }

    // Rewrites only the scope row's level; the rest of the row is as stored.
    fn syncScopeLevelFromWorldLevel(self: *DataSystem, id: EntityId, level: u16, reserved: bool) !void {
        const slot = self.resolveSlotConst(id) orelse return;
        const di: usize = slot.movement_body_index orelse return;
        var metadata = self.movement_bodies.scopeMetadataAt(di);
        if (metadata.level == level) return;
        const think_changed = slot.ai_agent_index != null;
        if (think_changed) try self.ensureThinkKeyNote();
        // Level lands after the row is linked, so a failed retarget keeps the old level and a retry moves it.
        if (reserved) {
            self.movement_bodies.retargetReservedDrawable(di, level, metadata.chunk.x, metadata.chunk.y);
        } else {
            try self.movement_bodies.retargetDrawable(self.allocator, di, level, metadata.chunk.x, metadata.chunk.y);
        }
        metadata.level = level;
        self.movement_bodies.setScopeMetadata(di, metadata);
        if (think_changed) self.noteThinkKey(id);
        self.snapInterpolationIfStill(di, metadata.tier);
        self.mirrorLinkedScope(di);
    }

    pub const applyStructuralCommands = structural.applyStructuralCommands;

    pub const applyStructuralCommandsWithChangeSink = structural.applyStructuralCommandsWithChangeSink;

    pub const applyStructuralCommandsPrepared = structural.applyStructuralCommandsPrepared;

    pub const projectStructuralPrefix = structural.projectStructuralPrefix;

    pub const commitStructuralPrefix = structural.commitStructuralPrefix;

    const preflightStructuralCommands = structural.preflightStructuralCommands;

    pub const validateStructuralCommands = structural.validateStructuralCommands;

    fn resolveSlot(self: *DataSystem, id: EntityId) ?*EntitySlot {
        // Resolution checks both liveness and generation. Slot index alone is
        // never enough because free-list reuse is intentional.
        if (!id.isValid()) return null;
        const index: usize = @intCast(id.index);
        if (index >= self.slots.items.len) return null;

        const slot = &self.slots.items[index];
        if (!slot.alive) return null;
        if (!id.matches(id.index, slot.generation)) return null;
        return slot;
    }

    pub fn resolveSlotConst(self: *const DataSystem, id: EntityId) ?*const EntitySlot {
        if (!id.isValid()) return null;
        const index: usize = @intCast(id.index);
        if (index >= self.slots.items.len) return null;

        const slot = &self.slots.items[index];
        if (!slot.alive) return null;
        if (!id.matches(id.index, slot.generation)) return null;
        return slot;
    }

    fn removeMovementBodyAt(self: *DataSystem, index: usize) error{OutOfMemory}!void {
        // The scope tier row leaves with the movement body, so drop its tier count
        // before the swap overwrites it. The moved tail row keeps its own tier.
        // A later row may land on this index; stored trigger pairs re-read it.
        // Every id whose row index changes is recorded before the bump and the
        // removal; a failed reserve leaves the epoch, the list, and the row.
        const bodies = &self.movement_bodies;
        const entities = bodies.sliceConst().entities;
        const removed = entities[index];
        const last = entities.len - 1;
        const in_prefix = index < bodies.advancing;
        const boundary: usize = if (in_prefix) bodies.advancing - 1 else index;
        const partner_moves = in_prefix and index != boundary;
        const suffix_at: usize = if (in_prefix) boundary else index;
        const tail_moves = suffix_at != last;
        const record_count: usize = 1 + @as(usize, @intFromBool(partner_moves)) + @as(usize, @intFromBool(tail_moves));
        try self.collision_allow_records.ensureTotalCapacity(self.allocator, self.collision_allow_records.items.len + record_count);
        self.collision_allow_records.appendAssumeCapacity(removed);
        if (partner_moves) self.collision_allow_records.appendAssumeCapacity(entities[boundary]);
        if (tail_moves) self.collision_allow_records.appendAssumeCapacity(entities[last]);
        self.collision_allow_epoch +%= 1;
        self.tier_counts[@backingInt(bodies.tierAt(index))] -= 1;
        const bounds_index = self.slots.items[@intCast(removed.index)].collision_bounds_index;
        bodies.unlinkDrawable(index);
        const removed_ai = bodies.aiRowAt(index);
        const removed_bounds = bodies.boundsRowAt(index);
        const removal = bodies.removeAt(index);
        if (removed_ai != no_component_row) self.ai_agents.setMovementRow(removed_ai, no_component_row);
        if (removed_bounds != no_component_row) self.collision_bounds.setMovementRow(removed_bounds, no_component_row);
        if (removal.at_index) |entity| self.retieMovementRow(entity, index);
        if (removal.also) |also| self.retieMovementRow(also.entity, also.index);
        // Losing the movement body ends a static obstacle. The bounds row stays.
        if (bounds_index) |dense| self.collision_bounds.addDynamic(dense);
    }

    fn retieMovementRow(self: *DataSystem, entity: EntityId, index: usize) void {
        self.slots.items[@intCast(entity.index)].movement_body_index = @intCast(index);
        self.movement_bodies.retieDrawableMovementIndex(index);
        const ai = self.movement_bodies.aiRowAt(index);
        if (ai != no_component_row) self.ai_agents.setMovementRow(ai, @intCast(index));
        const bounds = self.movement_bodies.boundsRowAt(index);
        if (bounds != no_component_row) self.collision_bounds.setMovementRow(bounds, @intCast(index));
    }

    /// `id`'s movement row while that row still stores `id`.
    fn movementRowForEntity(self: *const DataSystem, id: EntityId) ?usize {
        const slot = self.resolveSlotConst(id) orelse return null;
        const index: usize = slot.movement_body_index orelse return null;
        if (index >= self.movement_bodies.len()) return null;
        if (!self.movement_bodies.entityAt(index).eql(id)) return null;
        return index;
    }

    fn movementRowAdvances(self: *const DataSystem, id: EntityId, row: usize) bool {
        const movement = self.movement_bodies.sliceConst();
        if (movement.velocity_x[row] != 0 or movement.velocity_y[row] != 0) return true;
        if (self.movement_bodies.aiRowAt(row) != no_component_row) return true;
        const slot = self.resolveSlotConst(id).?;
        if (slot.steering_agent_index != null) return true;
        if (slot.collision_response_index) |response| {
            if (self.collision_responses.get(@intCast(response)).mobility == .dynamic) return true;
        }
        return false;
    }

    /// Swaps `id` across `advancing` when its side is wrong, then refreshes dynamic bounds.
    /// The allow-record ensure runs before the swap. A failure leaves the rows where they were.
    fn noteMovementParticipation(self: *DataSystem, id: EntityId) error{OutOfMemory}!void {
        const row = self.movementRowForEntity(id) orelse return;
        const advances = self.movementRowAdvances(id, row);
        const in_prefix = row < self.movement_bodies.advancing;
        if (advances != in_prefix) {
            const partner: usize = if (advances) self.movement_bodies.advancing else self.movement_bodies.advancing - 1;
            if (partner != row) {
                const entities = self.movement_bodies.sliceConst().entities;
                const other = entities[partner];
                try self.collision_allow_records.ensureTotalCapacity(self.allocator, self.collision_allow_records.items.len + 2);
                self.collision_allow_records.appendAssumeCapacity(id);
                self.collision_allow_records.appendAssumeCapacity(other);
                self.collision_allow_epoch +%= 1;
                self.movement_bodies.exchangeRows(row, partner);
                if (advances) self.movement_bodies.advancing += 1 else self.movement_bodies.advancing -= 1;
                if (advances) self.movement_bodies.clearPendingRow(partner);
                self.retieMovementRow(id, partner);
                self.retieMovementRow(other, row);
            } else {
                if (advances) {
                    self.movement_bodies.advancing += 1;
                    self.movement_bodies.clearPendingRow(row);
                } else {
                    self.movement_bodies.advancing -= 1;
                }
            }
        }
        self.syncDynamicBounds(id);
    }

    /// A position write that leaves the row at rest marks its chunk pending.
    fn noteRestingPosition(self: *DataSystem, id: EntityId) void {
        const row = self.movementRowForEntity(id) orelse return;
        if (row >= self.movement_bodies.advancing) self.movement_bodies.pushPendingRow(row);
    }

    fn removeFacingAt(self: *DataSystem, index: usize) void {
        const moved = self.facings.removeAt(index);
        if (moved) |entity| self.slots.items[@intCast(entity.index)].facing_index = @intCast(index);
    }

    fn removePrimitiveVisualAt(self: *DataSystem, index: usize) void {
        const moved = self.primitive_visuals.removeAt(index);
        if (moved) |entity| self.slots.items[@intCast(entity.index)].primitive_visual_index = @intCast(index);
    }

    fn removeAssetReferenceAt(self: *DataSystem, index: usize) void {
        const moved = self.asset_refs.removeAt(index);
        if (moved) |entity| self.slots.items[@intCast(entity.index)].asset_ref_index = @intCast(index);
    }

    fn removeCollisionBoundsAt(self: *DataSystem, index: usize) void {
        const removed_movement = self.collision_bounds.movementRowAt(index);
        if (removed_movement != no_component_row) self.movement_bodies.setBoundsRow(removed_movement, no_component_row);
        const moved = self.collision_bounds.removeAt(index);
        if (moved) |entity| {
            self.slots.items[@intCast(entity.index)].collision_bounds_index = @intCast(index);
            const tail_movement = self.collision_bounds.movementRowAt(index);
            if (tail_movement != no_component_row) self.movement_bodies.setBoundsRow(tail_movement, @intCast(index));
        }
    }

    fn removeCollisionResponseAt(self: *DataSystem, index: usize) error{OutOfMemory}!void {
        const removed = self.collision_responses.sliceConst().entities[index];
        const moved = self.collision_responses.removeAt(index);
        if (moved) |entity| self.slots.items[@intCast(entity.index)].collision_response_index = @intCast(index);
        // Bounds may already have been swap-removed (destroy drops bounds first). Only a row
        // that still belongs to this entity is refreshed.
        const slot = &self.slots.items[@intCast(removed.index)];
        const bounds_index = slot.collision_bounds_index orelse return;
        if (@as(usize, bounds_index) >= self.collision_bounds.len()) return;
        const bounds_entity = self.collision_bounds.sliceConst().entities[bounds_index];
        if (!bounds_entity.eql(removed)) return;
        if (self.movementRowForEntity(removed)) |_| {
            try self.noteMovementParticipation(removed);
        } else {
            self.collision_bounds.addDynamic(bounds_index);
        }
    }

    fn syncDynamicBounds(self: *DataSystem, id: EntityId) void {
        const slot = self.resolveSlot(id) orelse return;
        const bounds_index = slot.collision_bounds_index orelse return;
        if (self.boundsRowIsDynamic(id)) {
            self.collision_bounds.addDynamic(bounds_index);
        } else {
            self.collision_bounds.removeDynamic(bounds_index);
        }
    }

    /// A static obstacle or a row at rest is not dynamic. A bounds row with no movement
    /// row stays dynamic. Any other bounds row is dynamic.
    fn boundsRowIsDynamic(self: *const DataSystem, id: EntityId) bool {
        if (self.isStaticNavigationObstacle(id)) return false;
        const row = self.movementRowForEntity(id) orelse return true;
        return row < self.movement_bodies.advancing;
    }

    fn removeAiAgentAt(self: *DataSystem, index: usize) error{OutOfMemory}!void {
        const removed = self.ai_agents.sliceConst().entities[index];
        try self.ensureThinkKeyNote();
        const removed_movement = self.ai_agents.movementRowAt(index);
        if (removed_movement != no_component_row) self.movement_bodies.setAiRow(removed_movement, no_component_row);
        const moved = self.ai_agents.removeAt(index);
        if (moved) |entity| {
            self.slots.items[@intCast(entity.index)].ai_agent_index = @intCast(index);
            const tail_movement = self.ai_agents.movementRowAt(index);
            if (tail_movement != no_component_row) self.movement_bodies.setAiRow(tail_movement, @intCast(index));
        }
        self.noteThinkKey(removed);
        if (self.movementRowForEntity(removed)) |_| try self.noteMovementParticipation(removed);
    }

    fn removeSteeringAgentAt(self: *DataSystem, index: usize) error{OutOfMemory}!void {
        const removed = self.steering_agents.sliceConst().entities[index];
        const moved = self.steering_agents.removeAt(index);
        if (moved) |entity| self.slots.items[@intCast(entity.index)].steering_agent_index = @intCast(index);
        if (self.movementRowForEntity(removed)) |_| try self.noteMovementParticipation(removed);
    }

    fn removeWorldLevelAt(self: *DataSystem, index: usize) void {
        const moved = self.world_levels.removeAt(index);
        if (moved) |entity| self.slots.items[@intCast(entity.index)].world_level_index = @intCast(index);
    }

    fn removeFactionAt(self: *DataSystem, index: usize) void {
        const moved = self.factions.removeAt(index);
        if (moved) |entity| self.slots.items[@intCast(entity.index)].faction_index = @intCast(index);
    }

    fn removeAiPerceptionAt(self: *DataSystem, index: usize) void {
        self.detachOptionalAiRow(self.ai_perceptions.entityAt(index), .perception);
        const moved = self.ai_perceptions.removeAt(index);
        if (moved) |entity| {
            self.slots.items[@intCast(entity.index)].ai_perception_index = @intCast(index);
            self.retieOptionalAiRow(entity, .perception, @intCast(index));
        }
    }

    fn removeAiMemoryAt(self: *DataSystem, index: usize) void {
        self.detachOptionalAiRow(self.ai_memories.entityAt(index), .memory);
        const moved = self.ai_memories.removeAt(index);
        if (moved) |entity| {
            self.slots.items[@intCast(entity.index)].ai_memory_index = @intCast(index);
            self.retieOptionalAiRow(entity, .memory, @intCast(index));
        }
    }

    fn removeAiAffectAt(self: *DataSystem, index: usize) void {
        self.detachOptionalAiRow(self.ai_affects.entityAt(index), .affect);
        const moved = self.ai_affects.removeAt(index);
        if (moved) |entity| {
            self.slots.items[@intCast(entity.index)].ai_affect_index = @intCast(index);
            self.retieOptionalAiRow(entity, .affect, @intCast(index));
        }
    }

    const OptionalAiColumn = enum { perception, memory, affect };

    fn attachOptionalAiRow(self: *DataSystem, slot: *EntitySlot, column: OptionalAiColumn, dense_index: u32) void {
        if (slot.ai_agent_index) |ai_index| {
            switch (column) {
                .perception => self.ai_agents.setPerceptionRow(ai_index, dense_index),
                .memory => self.ai_agents.setMemoryRow(ai_index, dense_index),
                .affect => self.ai_agents.setAffectRow(ai_index, dense_index),
            }
            if (slot.movement_body_index) |movement_index| self.mirrorLinkedScope(movement_index);
        }
    }

    fn detachOptionalAiRow(self: *DataSystem, entity: EntityId, column: OptionalAiColumn) void {
        const slot = &self.slots.items[@intCast(entity.index)];
        const ai_index = slot.ai_agent_index orelse return;
        // Destroy drops the AI row first. The slot still names that index, which now holds
        // the swapped tail or is past the store.
        if (ai_index >= self.ai_agents.len()) return;
        if (!self.ai_agents.sliceConst().entities[ai_index].eql(entity)) return;
        switch (column) {
            .perception => self.ai_agents.setPerceptionRow(ai_index, no_component_row),
            .memory => self.ai_agents.setMemoryRow(ai_index, no_component_row),
            .affect => self.ai_agents.setAffectRow(ai_index, no_component_row),
        }
    }

    fn retieOptionalAiRow(self: *DataSystem, entity: EntityId, column: OptionalAiColumn, dense_index: u32) void {
        const slot = &self.slots.items[@intCast(entity.index)];
        const ai_index = slot.ai_agent_index orelse return;
        switch (column) {
            .perception => self.ai_agents.setPerceptionRow(ai_index, dense_index),
            .memory => self.ai_agents.setMemoryRow(ai_index, dense_index),
            .affect => self.ai_agents.setAffectRow(ai_index, dense_index),
        }
    }

    /// Copies the movement row's scope and motion onto its AI row, and its tier onto its bounds row.
    fn mirrorLinkedScope(self: *DataSystem, movement_index: usize) void {
        const metadata = self.movement_bodies.scopeMetadataAt(movement_index);
        const body = self.movement_bodies.get(movement_index);
        const ai_row = self.movement_bodies.aiRowAt(movement_index);
        if (ai_row != no_component_row) {
            self.ai_agents.writeMirroredScope(
                ai_row,
                metadata.level orelse 0,
                metadata.chunk.x,
                metadata.chunk.y,
                metadata.tier,
                metadata.stagger_phase,
                metadata.always_active,
                body.previous_position.x,
                body.previous_position.y,
                body.velocity.x,
                body.velocity.y,
            );
        }
        const bounds_row = self.movement_bodies.boundsRowAt(movement_index);
        if (bounds_row != no_component_row) self.collision_bounds.setTier(bounds_row, metadata.tier);
    }

    pub const PackedColumn = enum { perception, memory, affect };

    /// Points `index`'s entity slot and AI row at the packed optional-component row.
    pub fn retiePackedRow(self: *DataSystem, column: PackedColumn, index: u32) void {
        const entity = switch (column) {
            .perception => self.ai_perceptions.entityAt(index),
            .memory => self.ai_memories.entityAt(index),
            .affect => self.ai_affects.entityAt(index),
        };
        const slot = &self.slots.items[@intCast(entity.index)];
        switch (column) {
            .perception => {
                slot.ai_perception_index = index;
                if (slot.ai_agent_index) |ai| self.ai_agents.setPerceptionRow(ai, index);
            },
            .memory => {
                slot.ai_memory_index = index;
                if (slot.ai_agent_index) |ai| self.ai_agents.setMemoryRow(ai, index);
            },
            .affect => {
                slot.ai_affect_index = index;
                if (slot.ai_agent_index) |ai| self.ai_agents.setAffectRow(ai, index);
            },
        }
    }

    /// Points each listed row's entity slot and AI component column at that row.
    /// Scalar: each write addresses another row's slot or back-pointer.
    pub fn retiePackedIndices(self: *DataSystem, column: PackedColumn, indices: []const u32) void {
        const entities = switch (column) {
            .perception => self.ai_perceptions.sliceConst().entities,
            .memory => self.ai_memories.sliceConst().entities,
            .affect => self.ai_affects.sliceConst().entities,
        };
        const ai_rows = self.ai_agents.rows.slice();
        const ai_column = switch (column) {
            .perception => ai_rows.items(.perception_row),
            .memory => ai_rows.items(.memory_row),
            .affect => ai_rows.items(.affect_row),
        };
        for (indices) |index| {
            const entity = entities[index];
            const slot = &self.slots.items[@intCast(entity.index)];
            switch (column) {
                .perception => slot.ai_perception_index = index,
                .memory => slot.ai_memory_index = index,
                .affect => slot.ai_affect_index = index,
            }
            if (slot.ai_agent_index) |ai| ai_column[ai] = index;
        }
    }

    /// Points each listed AI row's entity slot and movement `ai_row` at that row.
    /// Scalar: each write addresses another row's slot or back-pointer.
    pub fn retieAiIndices(self: *DataSystem, indices: []const u32) void {
        const rows = self.ai_agents.sliceConst();
        const movement_ai = self.movement_bodies.aiRowColumn();
        for (indices) |index| {
            const row: usize = index;
            const entity = rows.entities[row];
            self.slots.items[@intCast(entity.index)].ai_agent_index = index;
            const movement = rows.movement_row[row];
            if (movement != no_component_row) movement_ai[movement] = index;
        }
    }

    fn removeDestructibleAt(self: *DataSystem, index: usize) void {
        const moved = self.destructibles.removeAt(index);
        if (moved) |entity| self.slots.items[@intCast(entity.index)].destructible_index = @intCast(index);
    }
};

const EntitySlot = struct {
    // Per-entity slot metadata stays cold compared with component columns. Hot
    // systems query masks once, then iterate dense component slices directly.
    generation: u32 = 1,
    alive: bool = false,
    next_free: ?u32 = null,
    component_mask: ComponentMask = 0,
    movement_body_index: ?u32 = null,
    facing_index: ?u32 = null,
    primitive_visual_index: ?u32 = null,
    asset_ref_index: ?u32 = null,
    collision_bounds_index: ?u32 = null,
    collision_response_index: ?u32 = null,
    ai_agent_index: ?u32 = null,
    steering_agent_index: ?u32 = null,
    world_level_index: ?u32 = null,
    faction_index: ?u32 = null,
    ai_perception_index: ?u32 = null,
    ai_memory_index: ?u32 = null,
    ai_affect_index: ?u32 = null,
    destructible_index: ?u32 = null,

    fn addComponent(self: *EntitySlot, component: Component) void {
        self.component_mask |= componentMask(component);
    }

    fn hasComponents(self: EntitySlot, mask: ComponentMask) bool {
        return (self.component_mask & mask) == mask;
    }
};

fn expectMovementBodyColumnsAligned(slice: ConstMovementBodySlice) !void {
    try std.testing.expectEqual(slice.entities.len, slice.position_x.len);
    try std.testing.expectEqual(slice.entities.len, slice.position_y.len);
    try std.testing.expectEqual(slice.entities.len, slice.position_z.len);
    try std.testing.expectEqual(slice.entities.len, slice.previous_x.len);
    try std.testing.expectEqual(slice.entities.len, slice.previous_y.len);
    try std.testing.expectEqual(slice.entities.len, slice.velocity_x.len);
    try std.testing.expectEqual(slice.entities.len, slice.velocity_y.len);
    try std.testing.expectEqual(slice.entities.len, slice.speed.len);
    try std.testing.expectEqual(slice.entities.len, slice.has_primitive_visual.len);
    try std.testing.expectEqual(slice.entities.len, slice.bounds_offset_x.len);
    try std.testing.expectEqual(slice.entities.len, slice.bounds_offset_y.len);
    try std.testing.expectEqual(slice.entities.len, slice.bounds_size_x.len);
    try std.testing.expectEqual(slice.entities.len, slice.bounds_size_y.len);
    try std.testing.expectEqual(slice.entities.len, slice.has_collision_bounds.len);
    try std.testing.expectEqual(slice.entities.len, slice.has_ai_agent.len);
    try std.testing.expectEqual(slice.entities.len, slice.has_world_level.len);
}

fn expectPrimitiveVisualColumnsAligned(slice: ConstPrimitiveVisualSlice) !void {
    try std.testing.expectEqual(slice.entities.len, slice.size_x.len);
    try std.testing.expectEqual(slice.entities.len, slice.size_y.len);
    try std.testing.expectEqual(slice.entities.len, slice.color_r.len);
    try std.testing.expectEqual(slice.entities.len, slice.color_g.len);
    try std.testing.expectEqual(slice.entities.len, slice.color_b.len);
    try std.testing.expectEqual(slice.entities.len, slice.color_a.len);
    try std.testing.expectEqual(slice.entities.len, slice.depth_values.len);
    try std.testing.expectEqual(slice.entities.len, slice.marker_color_r.len);
    try std.testing.expectEqual(slice.entities.len, slice.marker_color_g.len);
    try std.testing.expectEqual(slice.entities.len, slice.marker_color_b.len);
    try std.testing.expectEqual(slice.entities.len, slice.marker_color_a.len);
    try std.testing.expectEqual(slice.entities.len, slice.marker_depth_values.len);
    try std.testing.expectEqual(slice.entities.len, slice.marker_lengths.len);
    try std.testing.expectEqual(slice.entities.len, slice.marker_depths.len);
    try std.testing.expectEqual(slice.entities.len, slice.marker_margins.len);
}

fn expectCollisionBoundsColumnsAligned(slice: ConstCollisionBoundsSlice) !void {
    try std.testing.expectEqual(slice.entities.len, slice.offset_x.len);
    try std.testing.expectEqual(slice.entities.len, slice.offset_y.len);
    try std.testing.expectEqual(slice.entities.len, slice.size_x.len);
    try std.testing.expectEqual(slice.entities.len, slice.size_y.len);
}

fn expectCollisionResponseColumnsAligned(slice: ConstCollisionResponseSlice) !void {
    try std.testing.expectEqual(slice.entities.len, slice.modes.len);
    try std.testing.expectEqual(slice.entities.len, slice.mobilities.len);
    try std.testing.expectEqual(slice.entities.len, slice.restitution.len);
}

fn expectAiAgentColumnsAligned(slice: ConstAiAgentSlice) !void {
    try std.testing.expectEqual(slice.entities.len, slice.behaviors.len);
    try std.testing.expectEqual(slice.entities.len, slice.wander_amplitudes.len);
    try std.testing.expectEqual(slice.entities.len, slice.gain_wanders.len);
    try std.testing.expectEqual(slice.entities.len, slice.gain_pursues.len);
    try std.testing.expectEqual(slice.entities.len, slice.gain_flees.len);
    try std.testing.expectEqual(slice.entities.len, slice.gain_investigates.len);
    try std.testing.expectEqual(slice.entities.len, slice.gain_coheres.len);
    try std.testing.expectEqual(slice.entities.len, slice.commitment_max_steps.len);
    try std.testing.expectEqual(slice.entities.len, slice.sticky_bonus.len);
    try std.testing.expectEqual(slice.entities.len, slice.commitment_remaining.len);
    try std.testing.expectEqual(slice.entities.len, slice.last_score.len);
}

fn expectSteeringAgentColumnsAligned(slice: ConstSteeringAgentSlice) !void {
    try std.testing.expectEqual(slice.entities.len, slice.agent_radii.len);
    try std.testing.expectEqual(slice.entities.len, slice.waypoint_tolerances.len);
    try std.testing.expectEqual(slice.entities.len, slice.avoidance_radii.len);
    try std.testing.expectEqual(slice.entities.len, slice.avoidance_weights.len);
    try std.testing.expectEqual(slice.entities.len, slice.max_neighbor_samples.len);
    try std.testing.expectEqual(slice.entities.len, slice.stuck_step_thresholds.len);
    try std.testing.expectEqual(slice.entities.len, slice.replan_cooldown_steps.len);
    try std.testing.expectEqual(slice.entities.len, slice.unavailable_backoff_steps.len);
}

fn expectWorldLevelColumnsAligned(slice: ConstWorldLevelSlice) !void {
    try std.testing.expectEqual(slice.entities.len, slice.levels.len);
}

const data_test_support = @import("test_support.zig");

fn collisionBoundsDenseIndex(data: *const DataSystem, id: EntityId) ?usize {
    return data_test_support.rowOf(data, id, "collision_bounds_index");
}

fn collisionResponseDenseIndex(data: *const DataSystem, id: EntityId) ?usize {
    return data_test_support.rowOf(data, id, "collision_response_index");
}

fn steeringAgent(data: *const DataSystem, id: EntityId) ?SteeringAgent {
    return data.steering_agents.get(data_test_support.rowOf(data, id, "steering_agent_index") orelse return null);
}

fn destructibleDenseIndex(data: *const DataSystem, id: EntityId) ?usize {
    return data_test_support.rowOf(data, id, "destructible_index");
}

/// Per-tier counts from an O(rows) scan of the dense scope tier column: the parity
/// baseline for the incrementally maintained `DataSystem.tier_counts`.
fn scanLiveTierCounts(data: *const DataSystem) [std.meta.tags(SimulationTier).len]usize {
    var counts: [std.meta.tags(SimulationTier).len]usize = @splat(0);
    for (data.movement_bodies.scopeSliceConst().tier) |tier| {
        counts[@backingInt(tier)] += 1;
    }
    return counts;
}

test "world level round-trips through set get ptr and dense slice" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const first = try data.createEntity();
    const second = try data.createEntity();
    const third = try data.createEntity();

    try data.setWorldLevel(first, 0);
    try data.setWorldLevel(second, 7);
    try data.setWorldLevel(third, 42);
    try data.setWorldLevel(first, 3);

    try std.testing.expectEqual(@as(?u16, 3), data.worldLevelConst(first));
    try std.testing.expectEqual(@as(?u16, 7), data.worldLevelConst(second));
    try std.testing.expectEqual(@as(?u16, 42), data.worldLevelConst(third));
    try std.testing.expect(data.hasComponents(first, component_masks.world_level));
    try std.testing.expect(data.hasComponents(second, component_masks.world_level));
    try std.testing.expect(!data.hasComponents(third, component_masks.movement_body));

    try data.setWorldLevel(second, 11);
    try std.testing.expectEqual(@as(?u16, 11), data.worldLevelConst(second));

    const slice = data.worldLevelSliceConst();
    try expectWorldLevelColumnsAligned(slice);
    try std.testing.expectEqual(@as(usize, 3), slice.entities.len);
    try std.testing.expectEqual(@as(u16, 3), slice.levels[0]);
    try std.testing.expectEqual(@as(u16, 11), slice.levels[1]);
    try std.testing.expectEqual(@as(u16, 42), slice.levels[2]);
}

test "world level via EntityTemplate defaults surface level and mask queries" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const commands = [_]StructuralCommand{
        .{ .create_entity = .{
            .movement_body = testBody(1),
            .world_level = 0,
        } },
        .{ .create_entity = .{
            .movement_body = testBody(2),
            .world_level = 9,
        } },
        .{ .set_world_level = .{ .entity = .invalid, .level = 1 } },
    };
    const stats = try data.applyStructuralCommands(commands[0..2]);
    try std.testing.expectEqual(@as(usize, 2), stats.created);
    try std.testing.expectEqual(@as(usize, 4), stats.components_set);

    const surface = data.movementBodySliceConst().entities[0];
    const deep = data.movementBodySliceConst().entities[1];
    try std.testing.expect(data.hasComponents(surface, component_masks.world_level | component_masks.movement_body));
    try std.testing.expectEqual(@as(u16, 0), data.worldLevelConst(surface).?);
    try std.testing.expectEqual(@as(u16, 9), data.worldLevelConst(deep).?);
}

test "setWorldLevel syncs simulation scope metadata level when movement body exists" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const entity = try data.createEntity();
    try data.setMovementBody(entity, .{});
    try data.setSimulationMetadata(entity, .{
        .tier = .locomotion,
        .chunk = .{ .x = 2, .y = -1 },
        .level = 0,
        .stagger_phase = 2,
    });
    try data.setWorldLevel(entity, 5);

    try std.testing.expectEqual(@as(u16, 5), data.worldLevelConst(entity).?);
    try std.testing.expectEqual(EntitySimulationMetadata{
        .tier = .locomotion,
        .chunk = .{ .x = 2, .y = -1 },
        .level = 5,
        .stagger_phase = 2,
    }, data_test_support.simulationMetadata(&data, entity).?);
    try std.testing.expectEqual(@as(u16, 5), data.scopeColumnsSliceConst().level[0]);

    try data.setWorldLevel(entity, 5);
    try std.testing.expectEqual(EntitySimulationMetadata{
        .tier = .locomotion,
        .chunk = .{ .x = 2, .y = -1 },
        .level = 5,
        .stagger_phase = 2,
    }, data_test_support.simulationMetadata(&data, entity).?);

    try data.setWorldLevel(entity, 8);
    try std.testing.expectEqual(@as(u16, 8), data.scopeColumnsSliceConst().level[0]);
}

test "setMovementBody syncs scope metadata level when world level already exists" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const entity = try data.createEntity();
    try data.setWorldLevel(entity, 7);
    try std.testing.expectEqual(@as(u16, 7), data.worldLevelConst(entity).?);

    try data.setMovementBody(entity, .{});

    try std.testing.expectEqual(@as(u16, 7), data.worldLevelConst(entity).?);
    try std.testing.expectEqual(@as(u16, 7), data.scopeColumnsSliceConst().level[0]);
}

test "a hinted movement row is kept only while its row still names the entity" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();
    const first = try data.createEntity();
    try data.setMovementBody(first, .{});
    const second = try data.createEntity();
    try data.setMovementBody(second, .{});
    const bodiless = try data.createEntity();
    try std.testing.expectEqual(@as(?usize, 1), data.movementBodyDenseIndexHinted(data.movementBodySliceConst().entities, second, 1));
    // A stale hint: the destroy swaps `second` onto row 0, and row 1 is past the column end.
    try std.testing.expect(try data.destroyEntity(first));
    const entities = data.movementBodySliceConst().entities;
    try std.testing.expectEqual(@as(?usize, 0), data.movementBodyDenseIndexHinted(entities, second, 1));
    // A hint naming another entity's row, and a destroyed id on its old row, resolve.
    const third = try data.createEntity();
    try data.setMovementBody(third, .{});
    const grown = data.movementBodySliceConst().entities;
    try std.testing.expectEqual(@as(?usize, 1), data.movementBodyDenseIndexHinted(grown, third, 0));
    try std.testing.expectEqual(@as(?usize, null), data.movementBodyDenseIndexHinted(grown, first, 0));
    try std.testing.expectEqual(@as(?usize, null), data.movementBodyDenseIndexHinted(grown, bodiless, 0));
}

test "entity generations reject stale ids after removal and reuse" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const first = try data.createEntity();
    try std.testing.expect(data.isAlive(first));
    try std.testing.expect(try data.destroyEntity(first));
    try std.testing.expect(!data.isAlive(first));

    const reused = try data.createEntity();
    try std.testing.expectEqual(first.index, reused.index);
    try std.testing.expect(reused.generation != first.generation);
    try std.testing.expect(data.isAlive(reused));
    try std.testing.expect(!(try data.destroyEntity(first)));
}

test "createEntity fails as OutOfMemory when entity generations would wrap a free slot" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
        .fail_index = std.math.maxInt(usize),
        .resize_fail_index = std.math.maxInt(usize),
    });
    var data = DataSystem.init(failing.allocator());
    defer data.deinit();

    const index0 = try data.createEntity();
    const index1 = try data.createEntity();
    try std.testing.expectEqual(@as(u32, 0), index0.index);
    try std.testing.expectEqual(@as(u32, 1), index1.index);
    try std.testing.expectEqual(@as(u32, 1), index0.generation);
    try std.testing.expectEqual(@as(u32, 1), index1.generation);

    try std.testing.expect(try data.destroyEntity(index0));
    try std.testing.expectEqual(@as(u32, 2), data.slots.items[0].generation);
    try std.testing.expect(!data.slots.items[0].alive);

    data.slots.items[1].generation = std.math.maxInt(u32);
    const max_id = try EntityId.init(1, std.math.maxInt(u32));
    const original = try EntityId.init(1, 1);
    try std.testing.expect(data.isAlive(max_id));
    try std.testing.expect(!data.isAlive(original));

    try std.testing.expect(try data.destroyEntity(max_id));
    try std.testing.expectEqual(std.math.maxInt(u32), data.slots.items[1].generation);
    try std.testing.expectEqual(@as(?u32, 1), data.first_free_slot);
    try std.testing.expectEqual(@as(?u32, 0), data.slots.items[1].next_free);
    try std.testing.expectEqual(@as(?u32, null), data.slots.items[0].next_free);
    try std.testing.expectEqual(@as(usize, 2), data.free_slot_count);

    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;

    try std.testing.expectError(error.OutOfMemory, data.createEntity());
    try std.testing.expect(!failing.has_induced_failure);
    try std.testing.expectEqual(@as(usize, 2), data.slots.items.len);
    try std.testing.expect(!data.slots.items[1].alive);
    try std.testing.expectEqual(std.math.maxInt(u32), data.slots.items[1].generation);
    try std.testing.expectEqual(@as(?u32, null), data.slots.items[1].next_free);
    try std.testing.expectEqual(@as(?u32, 0), data.first_free_slot);
    try std.testing.expectEqual(@as(usize, 1), data.free_slot_count);
    try std.testing.expect(!data.isAlive(original));
    try std.testing.expect(!data.isAlive(max_id));

    const next = try data.createEntity();
    try std.testing.expectEqual(@as(u32, 0), next.index);
    try std.testing.expectEqual(@as(u32, 2), next.generation);
    try std.testing.expect(data.isAlive(next));
    try std.testing.expect(!failing.has_induced_failure);
    try std.testing.expect(!data.slots.items[1].alive);
    try std.testing.expectEqual(std.math.maxInt(u32), data.slots.items[1].generation);
    try std.testing.expect(!data.isAlive(original));
}

test "createEntity fails as OutOfMemory when entity generations would wrap inside a structural batch" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const birth = try data.createEntity();
    data.slots.items[birth.index].generation = std.math.maxInt(u32);
    const exhausted = try EntityId.init(birth.index, std.math.maxInt(u32));
    try std.testing.expect(data.isAlive(exhausted));
    try std.testing.expect(!data.isAlive(birth));

    const free_before = data.free_slot_count;
    const len_before = data.slots.items.len;
    const destroy_and_create = [_]StructuralCommand{
        .{ .destroy_entity = exhausted },
        .{ .create_entity = .{} },
    };
    try std.testing.expectError(error.OutOfMemory, data.applyStructuralCommands(&destroy_and_create));
    try std.testing.expect(data.isAlive(exhausted));
    try std.testing.expectEqual(free_before, data.free_slot_count);
    try std.testing.expectEqual(len_before, data.slots.items.len);

    try std.testing.expect(try data.destroyEntity(exhausted));
    const create_only = [_]StructuralCommand{
        .{ .create_entity = .{} },
    };
    try std.testing.expectError(error.OutOfMemory, data.applyStructuralCommands(&create_only));
    try std.testing.expectEqual(@as(usize, 0), data.free_slot_count);
    try std.testing.expectEqual(len_before, data.slots.items.len);
    try std.testing.expect(!data.isAlive(exhausted));

    const created = try data.applyStructuralCommands(&create_only);
    try std.testing.expectEqual(@as(usize, 1), created.created);
    try std.testing.expectEqual(len_before + 1, data.slots.items.len);
    try std.testing.expect(!data.slots.items[exhausted.index].alive);
    try std.testing.expectEqual(std.math.maxInt(u32), data.slots.items[exhausted.index].generation);
    try std.testing.expect(data.slots.items[1].alive);
    try std.testing.expect(exhausted.index != 1);
    try std.testing.expect(!data.isAlive(birth));
    try std.testing.expect(!data.isAlive(exhausted));

    var warm = DataSystem.init(std.testing.allocator);
    defer warm.deinit();
    const warm_entity = try warm.createEntity();
    try std.testing.expect(warm_entity.generation < std.math.maxInt(u32));
    const warm_len = warm.slots.items.len;
    var scratch = StructuralPlanScratch.init(std.testing.allocator);
    defer scratch.deinit();
    var preparer = NullStructuralCommitPreparer{};
    var sink = NullStructuralChangeSink{};
    const warm_commands = [_]StructuralCommand{
        .{ .destroy_entity = warm_entity },
        .{ .create_entity = .{} },
    };
    _ = try warm.applyStructuralCommandsPrepared(&warm_commands, &scratch, &preparer, &sink);
    try std.testing.expectEqual(warm_len, warm.slots.items.len);
    try std.testing.expect(scratch.reuse_generations.capacity >= warm_commands.len);
    const stack_ptr = scratch.reuse_generations.items.ptr;
    const stack_capacity = scratch.reuse_generations.capacity;

    const reused = try EntityId.init(warm_entity.index, 2);
    try std.testing.expect(warm.isAlive(reused));
    try scratch.projected_entities.ensureTotalCapacity(scratch.allocator, 1);

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    const scratch_allocator = scratch.allocator;
    scratch.allocator = failing.allocator();
    defer scratch.allocator = scratch_allocator;

    const warm_again = [_]StructuralCommand{
        .{ .destroy_entity = reused },
        .{ .create_entity = .{} },
    };
    _ = try warm.applyStructuralCommandsPrepared(&warm_again, &scratch, &preparer, &sink);
    try std.testing.expect(!failing.has_induced_failure);
    try std.testing.expectEqual(warm_len, warm.slots.items.len);
    try std.testing.expectEqual(stack_ptr, scratch.reuse_generations.items.ptr);
    try std.testing.expectEqual(stack_capacity, scratch.reuse_generations.capacity);

    _ = try warm.preflightStructuralCommands(&create_only, &scratch);
    try std.testing.expect(!failing.has_induced_failure);
    try std.testing.expectEqual(warm_len, warm.slots.items.len);
    try std.testing.expectEqual(stack_ptr, scratch.reuse_generations.items.ptr);
}

test "createEntity fails as OutOfMemory when a wrapped free slot is not the free-list head" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const slot_a = try data.createEntity();
    const slot_b = try data.createEntity();
    data.slots.items[slot_b.index].generation = std.math.maxInt(u32);
    const exhausted = try EntityId.init(slot_b.index, std.math.maxInt(u32));
    try std.testing.expect(data.isAlive(exhausted));

    try std.testing.expect(try data.destroyEntity(exhausted));
    try std.testing.expect(try data.destroyEntity(slot_a));
    try std.testing.expectEqual(@as(?u32, slot_a.index), data.first_free_slot);
    try std.testing.expectEqual(@as(?u32, slot_b.index), data.slots.items[slot_a.index].next_free);
    const len_before = data.slots.items.len;

    const creates = [_]StructuralCommand{
        .{ .create_entity = .{} },
        .{ .create_entity = .{} },
    };
    try std.testing.expectError(error.OutOfMemory, data.applyStructuralCommands(&creates));
    try std.testing.expectEqual(@as(?u32, slot_a.index), data.first_free_slot);
    try std.testing.expect(!data.isAlive(slot_a));
    try std.testing.expect(!data.isAlive(exhausted));
    try std.testing.expectEqual(@as(usize, 1), data.free_slot_count);
    try std.testing.expect(!data.slots.items[slot_a.index].alive);
    try std.testing.expect(!data.slots.items[slot_b.index].alive);
    try std.testing.expectEqual(std.math.maxInt(u32), data.slots.items[slot_b.index].generation);
    try std.testing.expectEqual(@as(?u32, null), data.slots.items[slot_a.index].next_free);
    try std.testing.expectEqual(@as(?u32, null), data.slots.items[slot_b.index].next_free);
    try std.testing.expectEqual(len_before, data.slots.items.len);
}

test "entity simulation metadata defaults and rejects stale ids" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    // Scope metadata lives on the dense movement-body scope row, so an entity
    // must have a movement body to carry it. Bodiless entities report null.
    const entity = try data.createEntity();
    try std.testing.expect(data_test_support.simulationMetadata(&data, entity) == null);
    try data.setMovementBody(entity, .{});
    try std.testing.expectEqual(EntitySimulationMetadata{ .level = 0, .stagger_phase = 0 }, data_test_support.simulationMetadata(&data, entity).?);
    try data.setSimulationMetadata(entity, .{
        .tier = .locomotion,
        .chunk = .{ .x = 4, .y = -2 },
        .level = 3,
    });
    try std.testing.expectEqual(EntitySimulationMetadata{
        .tier = .locomotion,
        .chunk = .{ .x = 4, .y = -2 },
        .level = 3,
        .stagger_phase = 0,
    }, data_test_support.simulationMetadata(&data, entity).?);
    // The scope columns view exposes the same level the metadata round-tripped.
    try std.testing.expectEqual(@as(u16, 3), data.scopeColumnsSliceConst().level[0]);

    try std.testing.expect(try data.destroyEntity(entity));
    try std.testing.expect(data_test_support.simulationMetadata(&data, entity) == null);
    try std.testing.expectError(error.InvalidEntity, data.setSimulationMetadata(entity, .{}));

    const reused = try data.createEntity();
    try std.testing.expectEqual(entity.index, reused.index);
    try data.setMovementBody(reused, .{});
    try std.testing.expectEqual(EntitySimulationMetadata{ .level = 0, .stagger_phase = 0 }, data_test_support.simulationMetadata(&data, reused).?);
}

test "a simulation metadata write keeps the row's stagger phase and level unless it names them" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    // No grid is installed, so row 1 keeps the unsettled append placeholder, not a cell residue.
    try data.setMovementBody(try data.createEntity(), .{});
    const entity = try data.createEntity();
    try data.setMovementBody(entity, .{});
    const appended_phase = data_test_support.simulationMetadata(&data, entity).?.stagger_phase;
    try std.testing.expectEqual(@as(u8, 1 % cognition_stagger_n), appended_phase);

    try data.setSimulationMetadata(entity, .{ .tier = .locomotion, .chunk = .{ .x = 3, .y = 1 }, .level = 2 });
    const kept = data_test_support.simulationMetadata(&data, entity).?;
    try std.testing.expectEqual(appended_phase, kept.stagger_phase);
    try std.testing.expectEqual(SimulationTier.locomotion, kept.tier);
    try std.testing.expectEqual(@as(u16, 2), kept.level);

    try data.setSimulationMetadata(entity, .{ .tier = .cognition, .stagger_phase = 3 });
    try std.testing.expectEqual(@as(u8, 3), data_test_support.simulationMetadata(&data, entity).?.stagger_phase);
    try std.testing.expectEqual(@as(?u16, 2), data_test_support.simulationMetadata(&data, entity).?.level);
    try data.setSimulationMetadata(entity, .{ .tier = .cognition });
    try std.testing.expectEqual(@as(u8, 3), data_test_support.simulationMetadata(&data, entity).?.stagger_phase);
    try std.testing.expectEqual(@as(?u16, 2), data_test_support.simulationMetadata(&data, entity).?.level);

    try data.setSimulationMetadata(entity, .{ .stagger_phase = band_residue_n - 1 });
    try std.testing.expectEqual(@as(u8, band_residue_n - 1), data_test_support.simulationMetadata(&data, entity).?.stagger_phase);
    try std.testing.expectError(error.InvalidStaggerPhase, data.setSimulationMetadata(entity, .{ .stagger_phase = band_residue_n }));
    try std.testing.expectEqual(@as(u8, band_residue_n - 1), data_test_support.simulationMetadata(&data, entity).?.stagger_phase);
}

fn createStaggerBody(data: *DataSystem, x: f32, y: f32, level: u16, ai: bool) !EntityId {
    const commands = [_]StructuralCommand{
        .{ .create_entity = .{
            .movement_body = .{
                .position = .{ .x = x, .y = y },
                .previous_position = .{ .x = x, .y = y },
            },
            .world_level = level,
            .ai_agent = if (ai) @as(?AiAgent, .{}) else null,
        } },
    };
    const Created = struct {
        entity: EntityId = EntityId.invalid,
        pub fn record(self: *@This(), change: types.StructuralChange) void {
            switch (change) {
                .entity_created => |entity| self.entity = entity,
                else => {},
            }
        }
    };
    var created: Created = .{};
    _ = try data.applyStructuralCommandsWithChangeSink(&commands, &created);
    return created.entity;
}

test "stagger phases in one cell stay spread when the spawn period shares a factor with cognition_stagger_n" {
    const n: usize = cognition_stagger_n;
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();
    data.setStaggerCellGrid(32, 8, 8);

    var cell0: [cognition_stagger_n]EntityId = undefined;
    var cell0_count: usize = 0;
    for (0..n * n) |i| {
        // One inert at the same cell, between two AI arrivals, must not skip a residue.
        if (i == n) _ = try createStaggerBody(&data, 0, 0, 0, false);
        const x = @as(f32, @floatFromInt(i % n)) * 32;
        const entity = try createStaggerBody(&data, x, 0, 0, true);
        if (i % n == 0) {
            cell0[cell0_count] = entity;
            cell0_count += 1;
        }
    }
    try std.testing.expectEqual(n, cell0_count);
    for (cell0, 0..) |entity, phase| {
        try std.testing.expectEqual(@as(u8, @intCast(phase)), data_test_support.simulationMetadata(&data, entity).?.stagger_phase);
    }

    var levels = DataSystem.init(std.testing.allocator);
    defer levels.deinit();
    levels.setStaggerCellGrid(32, 8, 8);
    const level_period = 2 * n;
    var level0: [cognition_stagger_n]EntityId = undefined;
    var level0_count: usize = 0;
    for (0..32) |i| {
        const entity = try createStaggerBody(&levels, 0, 0, @intCast(i % level_period), true);
        if (i % level_period == 0) {
            level0[level0_count] = entity;
            level0_count += 1;
        }
    }
    try std.testing.expectEqual(n, level0_count);
    for (level0, 0..) |entity, phase| {
        try std.testing.expectEqual(@as(u8, @intCast(phase)), data_test_support.simulationMetadata(&levels, entity).?.stagger_phase);
    }

    const phase1 = cell0[1];
    try std.testing.expect(try data.destroyEntity(cell0[0]));
    try std.testing.expectEqual(@as(u8, 1), data_test_support.simulationMetadata(&data, phase1).?.stagger_phase);
    const next = try createStaggerBody(&data, 0, 0, 0, true);
    // Residues advance; a destroy does not recycle the freed phase. Four holders
    // already took 0..3, so the next arrival in that cell is 4.
    try std.testing.expectEqual(@as(u8, 4), data_test_support.simulationMetadata(&data, next).?.stagger_phase);
    try std.testing.expectEqual(@as(u8, 1), data_test_support.simulationMetadata(&data, phase1).?.stagger_phase);

    try data.setSimulationMetadata(phase1, .{});
    try std.testing.expectEqual(@as(u8, 1), data_test_support.simulationMetadata(&data, phase1).?.stagger_phase);
    try data.setSimulationMetadata(phase1, .{ .stagger_phase = 3 });
    try data.commitStaggerPhase(phase1);
    try std.testing.expectEqual(@as(u8, 3), data_test_support.simulationMetadata(&data, phase1).?.stagger_phase);
    try data.setSimulationMetadata(phase1, .{});
    try std.testing.expectEqual(@as(u8, 3), data_test_support.simulationMetadata(&data, phase1).?.stagger_phase);

    var singles = DataSystem.init(std.testing.allocator);
    defer singles.deinit();
    singles.setStaggerCellGrid(32, 8, 8);
    for (0..2 * cognition_stagger_n) |i| {
        const x = @as(f32, @floatFromInt(i)) * 32;
        const entity = try createStaggerBody(&singles, x, 0, 0, true);
        try std.testing.expectEqual(@as(u8, @intCast(i % band_residue_n)), data_test_support.simulationMetadata(&singles, entity).?.stagger_phase);
    }
}

fn staggerAiCreate(x: f32, y: f32) StructuralCommand {
    return .{ .create_entity = .{
        .movement_body = .{
            .position = .{ .x = x, .y = y },
            .previous_position = .{ .x = x, .y = y },
        },
        .world_level = 0,
        .ai_agent = .{},
    } };
}

test "a stagger batch of two new cells leaves no entity or map entry when the second key cannot allocate" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
        .fail_index = std.math.maxInt(usize),
        .resize_fail_index = std.math.maxInt(usize),
    });
    var data = DataSystem.init(failing.allocator());
    defer data.deinit();

    // Warm every store the batch touches while the grid is off, so the stagger maps
    // stay empty. The armed allocation is then the arrival table, after the level-origin table.
    var scratch = structural.StructuralPlanScratch.init(failing.allocator());
    defer scratch.deinit();
    var preparer = structural.NullStructuralCommitPreparer{};
    var sink = structural.NullStructuralChangeSink{};
    const batch = [_]StructuralCommand{
        staggerAiCreate(0, 0),
        staggerAiCreate(32, 0),
    };
    _ = try data.applyStructuralCommandsPrepared(&batch, &scratch, &preparer, &sink);
    const created = data.movementBodySliceConst().entities;
    const first = created[0];
    const second = created[1];
    try std.testing.expect(try data.destroyEntity(first));
    try std.testing.expect(try data.destroyEntity(second));
    data.collision_allow_records.clearRetainingCapacity();
    const allow_need = batch.len * 5;
    if (data.collision_allow_records.capacity < allow_need) {
        try data.collision_allow_records.ensureTotalCapacity(failing.allocator(), allow_need);
    }

    data.setStaggerCellGrid(32, 8, 8);
    failing.fail_index = failing.alloc_index + 1;
    try std.testing.expectError(error.OutOfMemory, data.applyStructuralCommandsPrepared(&batch, &scratch, &preparer, &sink));
    try std.testing.expectEqual(@as(usize, 0), data.movement_bodies.len());
    try std.testing.expect(!data.isAlive(first));
    try std.testing.expect(!data.isAlive(second));
    try std.testing.expectEqual(@as(u32, 0), data.movement_bodies.level_origins.count());
    try std.testing.expectEqual(@as(u32, 0), data.movement_bodies.arrivals.count());
    try std.testing.expect(data.movement_bodies.level_origins.capacity() > 0);
    try std.testing.expectEqual(@as(u32, 0), data.movement_bodies.arrivals.capacity());
}

test "a second stagger arrival in a cell that already has a residue allocates nothing" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
        .fail_index = std.math.maxInt(usize),
        .resize_fail_index = std.math.maxInt(usize),
    });
    var data = DataSystem.init(failing.allocator());
    defer data.deinit();

    const first = try createStaggerBody(&data, 0, 0, 0, true);
    const second = try createStaggerBody(&data, 0, 0, 0, true);
    data.setStaggerCellGrid(32, 8, 8);
    try data.commitStaggerPhase(first);
    try std.testing.expectEqual(@as(u8, 0), data_test_support.simulationMetadata(&data, first).?.stagger_phase);

    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try data.commitStaggerPhase(second);
    try std.testing.expectEqual(@as(u8, 1), data_test_support.simulationMetadata(&data, second).?.stagger_phase);
    try std.testing.expect(!failing.has_induced_failure);
}

test "a stagger cell drops its arrival key when its last holder is destroyed" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();
    data.setStaggerCellGrid(32, 8, 8);

    const phase0 = try createStaggerBody(&data, 0, 0, 0, true);
    const phase1 = try createStaggerBody(&data, 0, 0, 0, true);
    try std.testing.expectEqual(@as(u8, 0), data_test_support.simulationMetadata(&data, phase0).?.stagger_phase);
    try std.testing.expectEqual(@as(u8, 1), data_test_support.simulationMetadata(&data, phase1).?.stagger_phase);
    try std.testing.expectEqual(@as(u32, 1), data.movement_bodies.arrivals.count());

    try std.testing.expect(try data.destroyEntity(phase0));
    try std.testing.expectEqual(@as(u32, 1), data.movement_bodies.arrivals.count());
    try std.testing.expectEqual(@as(u8, 1), data_test_support.simulationMetadata(&data, phase1).?.stagger_phase);
    const phase2 = try createStaggerBody(&data, 0, 0, 0, true);
    try std.testing.expectEqual(@as(u8, 2), data_test_support.simulationMetadata(&data, phase2).?.stagger_phase);

    try std.testing.expect(try data.destroyEntity(phase1));
    try std.testing.expect(try data.destroyEntity(phase2));
    try std.testing.expectEqual(@as(u32, 0), data.movement_bodies.arrivals.count());
    try std.testing.expectEqual(@as(u32, 1), data.movement_bodies.level_origins.get(0).?);

    const again = try createStaggerBody(&data, 0, 0, 0, true);
    try std.testing.expectEqual(@as(u8, 1), data_test_support.simulationMetadata(&data, again).?.stagger_phase);
    try std.testing.expectEqual(@as(u32, 2), data.movement_bodies.level_origins.get(0).?);
}

test "a second stagger world keeps its own cell grid and releases without touching world 0" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();
    data.setStaggerCellGrid(32, 8, 8);
    try data.setStaggerWorldGrid(1, 16, 4, 4);

    const world0 = try createStaggerBody(&data, 0, 0, 0, true);
    try std.testing.expectEqual(@as(u32, 1), data.movement_bodies.arrivals.count());
    const phase0 = data_test_support.simulationMetadata(&data, world0).?.stagger_phase;

    const direct = try data.createEntity();
    try data.setMovementBody(direct, .{
        .position = .{ .x = 49, .y = 0 },
        .previous_position = .{ .x = 49, .y = 0 },
    });
    try data.setAiAgent(direct, .{});
    try data.commitStaggerPhaseForWorld(direct, 1);
    try std.testing.expectEqual(@as(u8, 0), data_test_support.simulationMetadata(&data, direct).?.stagger_phase);
    const world1 = data.movement_bodies.other_worlds.getPtr(1).?;
    try std.testing.expect(world1.arrivals.get(@as(u128, 3) << 32) != null);
    try std.testing.expectEqual(@as(u32, 1), data.movement_bodies.arrivals.count());

    try data.releaseStaggerWorld(1);
    try std.testing.expect(!data.isAlive(direct));
    try std.testing.expect(data.movement_bodies.other_worlds.getPtr(1) == null);
    try std.testing.expectEqual(@as(u32, 1), data.movement_bodies.arrivals.count());
    try std.testing.expectEqual(phase0, data_test_support.simulationMetadata(&data, world0).?.stagger_phase);
    try data.setStaggerWorldGrid(1, 8, 2, 2);
}

test "releasing one stagger world destroys only that world's holders" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
        .fail_index = std.math.maxInt(usize),
        .resize_fail_index = std.math.maxInt(usize),
    });
    var data = DataSystem.init(failing.allocator());
    defer data.deinit();
    data.setStaggerCellGrid(32, 8, 8);
    try data.setStaggerWorldGrid(1, 16, 4, 4);

    const world0 = try createStaggerBody(&data, 0, 0, 0, true);
    try std.testing.expectEqual(@as(u8, 0), data_test_support.simulationMetadata(&data, world0).?.stagger_phase);
    try std.testing.expectEqual(@as(u32, 1), data.movement_bodies.arrivals.count());
    try std.testing.expectEqual(@as(usize, 1), data.movement_bodies.arrival_holder_rows.items.len);

    const inert = try createStaggerBody(&data, 0, 0, 0, false);
    try std.testing.expect(data.isAlive(inert));
    try std.testing.expectEqual(@as(usize, 1), data.movement_bodies.arrival_holder_rows.items.len);

    const first = try data.createEntity();
    try data.setMovementBody(first, .{
        .position = .{ .x = 49, .y = 0 },
        .previous_position = .{ .x = 49, .y = 0 },
    });
    try data.setAiAgent(first, .{});
    try data.commitStaggerPhaseForWorld(first, 1);
    try std.testing.expectEqual(@as(u8, 0), data_test_support.simulationMetadata(&data, first).?.stagger_phase);
    const world1 = data.movement_bodies.other_worlds.getPtr(1).?;
    try std.testing.expect(world1.arrivals.get(@as(u128, 3) << 32) != null);

    const second = try data.createEntity();
    try data.setMovementBody(second, .{
        .position = .{ .x = 0, .y = 0 },
        .previous_position = .{ .x = 0, .y = 0 },
    });
    try data.setAiAgent(second, .{});
    try data.commitStaggerPhaseForWorld(second, 1);
    try std.testing.expectEqual(@as(u8, 1), data_test_support.simulationMetadata(&data, second).?.stagger_phase);
    try std.testing.expect(world1.arrivals.get(@as(u128, 0)) != null);
    try std.testing.expectEqual(@as(u32, 2), world1.arrivals.count());
    try std.testing.expectEqual(@as(u32, 2), world1.level_origins.get(0).?);
    try std.testing.expectEqual(@as(usize, 2), world1.arrival_holder_rows.items.len);

    // Two world-1 holders, then world 0's holder. Each destroy reserves three allow ids.
    const allow_need = data.collision_allow_records.items.len + 3 * 3;
    if (data.collision_allow_records.capacity < allow_need) {
        try data.collision_allow_records.ensureTotalCapacity(failing.allocator(), allow_need);
    }
    failing.allocations = 0;
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;

    try data.releaseStaggerWorld(1);
    try std.testing.expect(!data.isAlive(first));
    try std.testing.expect(!data.isAlive(second));
    try std.testing.expect(data.isAlive(world0));
    try std.testing.expect(data.isAlive(inert));
    try std.testing.expectEqual(@as(u8, 0), data_test_support.simulationMetadata(&data, world0).?.stagger_phase);
    try std.testing.expectEqual(@as(u32, 1), data.movement_bodies.arrivals.count());
    try std.testing.expect(data.movement_bodies.other_worlds.getPtr(1) == null);
    try std.testing.expectEqual(@as(usize, 1), data.movement_bodies.arrival_holder_rows.items.len);

    try data.releaseStaggerWorld(0);
    try std.testing.expectEqual(@as(usize, 0), failing.allocations);
    try std.testing.expect(!failing.has_induced_failure);
    try std.testing.expect(!data.isAlive(world0));
    try std.testing.expect(data.isAlive(inert));
    try std.testing.expectEqual(@as(u32, 0), data.movement_bodies.arrivals.count());
    try std.testing.expectEqual(@as(u32, 0), data.movement_bodies.level_origins.count());
    try std.testing.expectEqual(@as(usize, 0), data.movement_bodies.arrival_holder_rows.items.len);
    try std.testing.expectEqual(@as(u32, 0), data.movement_bodies.other_worlds.count());
}

test "releasing a stagger world reties the dense tail holder's row" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();
    data.setStaggerCellGrid(32, 8, 8);
    try data.setStaggerWorldGrid(1, 16, 4, 4);

    const world1 = try data.createEntity();
    try data.setMovementBody(world1, .{
        .position = .{ .x = 49, .y = 0 },
        .previous_position = .{ .x = 49, .y = 0 },
    });
    try data.setAiAgent(world1, .{});
    try data.commitStaggerPhaseForWorld(world1, 1);

    const world0 = try createStaggerBody(&data, 0, 0, 0, true);

    try data.releaseStaggerWorld(1);
    try std.testing.expect(data.isAlive(world0));
    try std.testing.expect(data.movement_bodies.other_worlds.getPtr(1) == null);
    try std.testing.expectEqualSlices(u32, &.{0}, data.movement_bodies.arrival_holder_rows.items);

    try data.releaseStaggerWorld(0);
    try std.testing.expect(!data.isAlive(world0));
}

test "a stagger world release returns OutOfMemory before the first destroy" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
        .fail_index = std.math.maxInt(usize),
        .resize_fail_index = std.math.maxInt(usize),
    });
    var data = DataSystem.init(failing.allocator());
    defer data.deinit();
    data.setStaggerCellGrid(32, 8, 8);
    try data.setStaggerWorldGrid(1, 16, 4, 4);

    const world0 = try createStaggerBody(&data, 0, 0, 0, true);
    const direct = try data.createEntity();
    try data.setMovementBody(direct, .{
        .position = .{ .x = 49, .y = 0 },
        .previous_position = .{ .x = 49, .y = 0 },
    });
    try data.setAiAgent(direct, .{});
    try data.commitStaggerPhaseForWorld(direct, 1);

    data.collision_allow_records.clearAndFree(failing.allocator());
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try std.testing.expectError(error.OutOfMemory, data.releaseStaggerWorld(1));
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expect(data.isAlive(world0));
    try std.testing.expect(data.isAlive(direct));
    try std.testing.expectEqual(@as(u8, 0), data_test_support.simulationMetadata(&data, world0).?.stagger_phase);
    try std.testing.expectEqual(@as(u32, 1), data.movement_bodies.arrivals.count());
    try std.testing.expectEqual(@as(usize, 1), data.movement_bodies.arrival_holder_rows.items.len);
    const world1 = data.movement_bodies.other_worlds.getPtr(1).?;
    try std.testing.expectEqual(@as(u32, 1), world1.arrivals.count());
    try std.testing.expect(world1.arrivals.get(@as(u128, 3) << 32) != null);
    try std.testing.expectEqual(@as(u32, 1), world1.level_origins.count());
    try std.testing.expectEqual(@as(usize, 1), world1.arrival_holder_rows.items.len);
    try std.testing.expectEqual(@as(usize, 0), data.collision_allow_records.items.len);
    try std.testing.expectEqual(@as(usize, 0), data.collision_allow_records.capacity);
}

test "a stagger holder reserve failure leaves the row unsettled and inserts no arrival key" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
        .fail_index = std.math.maxInt(usize),
        .resize_fail_index = std.math.maxInt(usize),
    });
    var data = DataSystem.init(failing.allocator());
    defer data.deinit();

    const entity = try createStaggerBody(&data, 0, 0, 0, true);
    data.setStaggerCellGrid(32, 8, 8);
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try std.testing.expectError(error.OutOfMemory, data.commitStaggerPhase(entity));
    try std.testing.expect(data.isAlive(entity));
    try std.testing.expect(!data.movement_bodies.rows.slice().items(.stagger_settled)[0]);
    try std.testing.expectEqual(@as(u32, 0), data.movement_bodies.arrivals.count());
    try std.testing.expectEqual(@as(u32, 0), data.movement_bodies.level_origins.count());
    try std.testing.expectEqual(@as(usize, 0), data.movement_bodies.arrival_holder_rows.items.len);
}

test "a structural set that first completes an unsettled AI arrival takes the cell residue" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();
    data.setStaggerCellGrid(32, 8, 8);

    const early = try data.createEntity();
    const later = try data.createEntity();
    const bodies = [_]StructuralCommand{
        .{ .set_movement_body = .{ .entity = early, .body = .{
            .position = .{ .x = 0, .y = 0 },
            .previous_position = .{ .x = 0, .y = 0 },
        } } },
        .{ .set_movement_body = .{ .entity = later, .body = .{
            .position = .{ .x = 0, .y = 0 },
            .previous_position = .{ .x = 0, .y = 0 },
        } } },
    };
    _ = try data.applyStructuralCommands(&bodies);
    try std.testing.expectEqual(@as(u32, 0), data.movement_bodies.arrivals.count());
    try std.testing.expect(!data.movement_bodies.rows.slice().items(.stagger_settled)[1]);
    try std.testing.expectEqual(@as(u8, 1), data_test_support.simulationMetadata(&data, later).?.stagger_phase);

    const add_ai = [_]StructuralCommand{
        .{ .set_ai_agent = .{ .entity = later, .agent = .{} } },
    };
    _ = try data.applyStructuralCommands(&add_ai);
    try std.testing.expectEqual(@as(u8, 0), data_test_support.simulationMetadata(&data, later).?.stagger_phase);
    try std.testing.expectEqual(@as(u32, 1), data.movement_bodies.arrivals.count());

    const ai_first = try data.createEntity();
    try data.setAiAgent(ai_first, .{});
    const add_body = [_]StructuralCommand{
        .{ .set_movement_body = .{ .entity = ai_first, .body = .{
            .position = .{ .x = 0, .y = 0 },
            .previous_position = .{ .x = 0, .y = 0 },
        } } },
    };
    _ = try data.applyStructuralCommands(&add_body);
    try std.testing.expectEqual(@as(u8, 1), data_test_support.simulationMetadata(&data, ai_first).?.stagger_phase);
    try std.testing.expectEqual(@as(u32, 1), data.movement_bodies.arrivals.count());
}

test "a reserved stagger batch of two new cells puts both phases without allocating" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
        .fail_index = std.math.maxInt(usize),
        .resize_fail_index = std.math.maxInt(usize),
    });
    var data = DataSystem.init(failing.allocator());
    defer data.deinit();

    var scratch = structural.StructuralPlanScratch.init(failing.allocator());
    defer scratch.deinit();
    var preparer = structural.NullStructuralCommitPreparer{};
    var sink = structural.NullStructuralChangeSink{};
    const batch = [_]StructuralCommand{
        staggerAiCreate(0, 0),
        staggerAiCreate(32, 0),
    };
    _ = try data.applyStructuralCommandsPrepared(&batch, &scratch, &preparer, &sink);
    const warmed = data.movementBodySliceConst().entities;
    const first = warmed[0];
    const second = warmed[1];
    try std.testing.expect(try data.destroyEntity(first));
    try std.testing.expect(try data.destroyEntity(second));
    data.collision_allow_records.clearRetainingCapacity();
    const allow_need = batch.len * 5;
    if (data.collision_allow_records.capacity < allow_need) {
        try data.collision_allow_records.ensureTotalCapacity(failing.allocator(), allow_need);
    }

    data.setStaggerCellGrid(32, 8, 8);
    try data.movement_bodies.ensureStaggerMapCapacity(failing.allocator(), batch.len);
    failing.allocations = 0;
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    _ = try data.applyStructuralCommandsPrepared(&batch, &scratch, &preparer, &sink);
    const created = data.movementBodySliceConst().entities;
    try std.testing.expectEqual(@as(u8, 0), data_test_support.simulationMetadata(&data, created[0]).?.stagger_phase);
    try std.testing.expectEqual(@as(u8, 1), data_test_support.simulationMetadata(&data, created[1]).?.stagger_phase);
    try std.testing.expectEqual(@as(usize, 0), failing.allocations);
    try std.testing.expect(!failing.has_induced_failure);
}

test "a reserved drawable batch of two visual creates links both runs without allocating" {
    const visual: PrimitiveVisual = .{
        .size = .{ .x = 16, .y = 16 },
        .color = .{ .r = 0.25, .g = 0.5, .b = 0.75, .a = 1 },
        .marker_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
    };
    const creates = [_]StructuralCommand{
        .{ .create_entity = .{ .movement_body = .{}, .primitive_visual = visual } },
        .{ .create_entity = .{ .movement_body = .{}, .primitive_visual = visual } },
    };
    const Arm = struct {
        failing: *std.testing.FailingAllocator,
        pub fn prepare(self: *@This(), _: usize) !void {
            self.failing.allocations = 0;
            self.failing.fail_index = self.failing.alloc_index;
            self.failing.resize_fail_index = self.failing.resize_index;
        }
    };

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
        .fail_index = std.math.maxInt(usize),
        .resize_fail_index = std.math.maxInt(usize),
    });
    {
        var data = DataSystem.init(failing.allocator());
        defer data.deinit();
        var scratch = structural.StructuralPlanScratch.init(failing.allocator());
        defer scratch.deinit();
        var arm = Arm{ .failing = &failing };
        var sink = structural.NullStructuralChangeSink{};
        _ = try data.applyStructuralCommandsPrepared(&creates, &scratch, &arm, &sink);
        try std.testing.expectEqual(@as(usize, 0), failing.allocations);
        try std.testing.expect(!failing.has_induced_failure);
        const bodies = data.movementBodySliceConst();
        try std.testing.expectEqual(@as(usize, 2), bodies.entities.len);
        try std.testing.expect(data.isAlive(bodies.entities[0]));
        try std.testing.expect(data.isAlive(bodies.entities[1]));
        try std.testing.expect(bodies.has_primitive_visual[0]);
        try std.testing.expect(bodies.has_primitive_visual[1]);
        const levels = data.scopeColumnsSliceConst().level;
        try std.testing.expectEqual(@as(u16, 0), levels[0]);
        try std.testing.expectEqual(@as(u16, 0), levels[1]);
        const run_index = data.movement_bodies.drawableRunIndex(0, 0, 0).?;
        try std.testing.expectEqual(@as(usize, 2), data.movement_bodies.drawableRunLength(run_index));
        const drawn = data.movement_bodies.drawableRunSlice(run_index);
        try std.testing.expect(drawn.entity[0].eql(bodies.entities[0]));
        try std.testing.expect(drawn.entity[1].eql(bodies.entities[1]));
    }

    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    {
        var data = DataSystem.init(failing.allocator());
        defer data.deinit();
        const entity = try data.createEntity();
        try data.setMovementBody(entity, .{});
        try data.setPrimitiveVisual(entity, visual);
        try data.setWorldLevel(entity, 0);
        var scratch = structural.StructuralPlanScratch.init(failing.allocator());
        defer scratch.deinit();
        var arm = Arm{ .failing = &failing };
        var sink = structural.NullStructuralChangeSink{};
        const move = [_]StructuralCommand{
            .{ .set_world_level = .{ .entity = entity, .level = 4 } },
        };
        _ = try data.applyStructuralCommandsPrepared(&move, &scratch, &arm, &sink);
        try std.testing.expectEqual(@as(usize, 0), failing.allocations);
        try std.testing.expect(!failing.has_induced_failure);
        try std.testing.expectEqual(@as(?u16, 4), data.worldLevelConst(entity));
        try std.testing.expectEqual(@as(u16, 4), data.scopeColumnsSliceConst().level[0]);
        const run_index = data.movement_bodies.drawableRunIndex(4, 0, 0).?;
        try std.testing.expectEqual(@as(usize, 1), data.movement_bodies.drawableRunLength(run_index));
        try std.testing.expect(data.movement_bodies.drawableRunSlice(run_index).entity[0].eql(entity));
    }

    var failures: usize = 0;
    var fail_index: usize = 0;
    while (fail_index < 64) : (fail_index += 1) {
        var data = DataSystem.init(std.testing.allocator);
        defer data.deinit();
        const entity = try data.createEntity();
        try data.setPrimitiveVisual(entity, visual);
        try data.setMovementBody(entity, .{});
        try data.setWorldLevel(entity, 0);
        const mask = data.componentMaskFor(entity);
        const row = data.movementBodyDenseIndex(entity).?;
        const scope_level = data.scopeColumnsSliceConst().level[row];
        const level0 = data.movement_bodies.drawableRunIndex(0, 0, 0).?;
        try std.testing.expect(data.movement_bodies.drawableRunIndex(1, 0, 0) != null);
        try std.testing.expectEqual(@as(usize, 1), data.movementBodySliceConst().entities.len);
        try std.testing.expect(data.movement_bodies.drawableRunSlice(level0).entity[0].eql(entity));

        const original = data.allocator;
        var loop_failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        data.allocator = loop_failing.allocator();
        defer data.allocator = original;
        var scratch = structural.StructuralPlanScratch.init(loop_failing.allocator());
        defer scratch.deinit();
        var preparer = structural.NullStructuralCommitPreparer{};
        var sink = structural.NullStructuralChangeSink{};
        if (data.applyStructuralCommandsPrepared(&creates, &scratch, &preparer, &sink)) |_| {
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            failures += 1;
            try std.testing.expect(data.isAlive(entity));
            try std.testing.expectEqual(mask, data.componentMaskFor(entity));
            try std.testing.expectEqual(scope_level, data.scopeColumnsSliceConst().level[row]);
            try std.testing.expectEqual(level0, data.movement_bodies.drawableRunIndex(0, 0, 0).?);
            try std.testing.expect(data.movement_bodies.drawableRunSlice(level0).entity[0].eql(entity));
            try std.testing.expect(data.movement_bodies.drawableRunIndex(1, 0, 0) != null);
            try std.testing.expectEqual(@as(usize, 1), data.movementBodySliceConst().entities.len);
        }
    }
    if (failures == 0) return error.TestUnexpectedResult;
}

test "a level-1 place keeps the drawable spare" {
    const visual = testVisual();
    {
        var data = DataSystem.init(std.testing.allocator);
        defer data.deinit();
        const anchor = try data.createEntity();
        try data.setMovementBody(anchor, .{});
        try data.setPrimitiveVisual(anchor, visual);
        const placer = try data.createEntity();
        try data.setMovementBody(placer, .{});
        try data.setWorldLevel(placer, 1);
        const placer_row = data.movementBodyDenseIndex(placer).?;
        try std.testing.expectEqual(@as(u16, 1), data.scopeColumnsSliceConst().level[placer_row]);
        try std.testing.expect(!data.movementBodySliceConst().has_primitive_visual[placer_row]);
        try std.testing.expectEqual(@as(u32, 1), data.movement_bodies.drawableReservedExtra(1, 0, 0));

        var scratch = StructuralPlanScratch.init(std.testing.allocator);
        defer scratch.deinit();
        var preparer = structural.NullStructuralCommitPreparer{};
        var sink = structural.NullStructuralChangeSink{};
        const place = [_]StructuralCommand{
            .{ .set_primitive_visual = .{ .entity = placer, .visual = visual } },
        };
        _ = try data.applyStructuralCommandsPrepared(&place, &scratch, &preparer, &sink);
        try std.testing.expectEqual(@as(u32, 1), data.movement_bodies.drawableReservedExtra(1, 0, 0));
        const run_index = data.movement_bodies.drawableRunIndex(1, 0, 0).?;
        try std.testing.expectEqual(@as(usize, 1), data.movement_bodies.drawableRunLength(run_index));
        try std.testing.expect(data.movement_bodies.drawableRunSlice(run_index).entity[0].eql(placer));
    }
    {
        var data = DataSystem.init(std.testing.allocator);
        defer data.deinit();
        const level0 = try data.createEntity();
        try data.setMovementBody(level0, .{});
        const level1 = try data.createEntity();
        try data.setMovementBody(level1, .{});
        try data.setWorldLevel(level1, 1);
        const level1_row = data.movementBodyDenseIndex(level1).?;
        try std.testing.expectEqual(@as(u16, 1), data.scopeColumnsSliceConst().level[level1_row]);
        try std.testing.expect(!data.movementBodySliceConst().has_primitive_visual[level1_row]);
        try std.testing.expectEqual(@as(u32, 0), data.movement_bodies.drawableReservedExtra(1, 0, 0));

        var scratch = StructuralPlanScratch.init(std.testing.allocator);
        defer scratch.deinit();
        var preparer = structural.NullStructuralCommitPreparer{};
        var sink = structural.NullStructuralChangeSink{};
        const places = [_]StructuralCommand{
            .{ .set_primitive_visual = .{ .entity = level0, .visual = visual } },
            .{ .set_primitive_visual = .{ .entity = level1, .visual = visual } },
        };
        _ = try data.applyStructuralCommandsPrepared(&places, &scratch, &preparer, &sink);
        try std.testing.expectEqual(@as(u32, 1), data.movement_bodies.drawableReservedExtra(1, 0, 0));
        const run_index = data.movement_bodies.drawableRunIndex(1, 0, 0).?;
        try std.testing.expectEqual(@as(usize, 1), data.movement_bodies.drawableRunLength(run_index));
        try std.testing.expect(data.movement_bodies.drawableRunSlice(run_index).entity[0].eql(level1));
    }
}

test "neighbor drawable reserves leave when the rows leave the chunk and are destroyed" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();
    const visual = testVisual();
    var entities: [3]EntityId = undefined;
    for (&entities) |*entity| {
        entity.* = try data.createEntity();
        try data.setMovementBody(entity.*, .{});
        try data.setPrimitiveVisual(entity.*, visual);
    }
    // A new row is level 0, chunk (0, 0). Each visual holds the empty level-1 run.
    try std.testing.expect(data.movement_bodies.drawableRunIndex(1, 0, 0) != null);

    for (entities) |entity| {
        try data.setSimulationMetadata(entity, .{ .chunk = .{ .x = 1, .y = 0 } });
    }
    try std.testing.expect(data.movement_bodies.drawableRunIndex(1, 0, 0) == null);
    for (entities) |entity| try std.testing.expect(try data.destroyEntity(entity));
    try std.testing.expect(data.movement_bodies.drawableRunIndex(1, 0, 0) == null);
}

test "a neighbor drawable retarget does not consume another row's slot" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();
    const visual = testVisual();
    const row_b = try data.createEntity();
    try data.setMovementBody(row_b, .{});
    try data.setPrimitiveVisual(row_b, visual);
    const row_a = try data.createEntity();
    try data.setMovementBody(row_a, .{});
    try data.setPrimitiveVisual(row_a, visual);
    try data.setSimulationMetadata(row_a, .{ .chunk = .{ .x = 3, .y = 0 } });
    try data.setWorldLevel(row_a, 0);

    const held = data.movement_bodies.drawableReservedExtra(1, 0, 0);
    const held_run = data.movement_bodies.drawableRunIndex(1, 0, 0).?;
    try std.testing.expectEqual(@as(u32, 1), held);

    // Level change in A's chunk spends A's own neighbor slot and does not allocate.
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
        .fail_index = 0,
        .resize_fail_index = 0,
    });
    const original = data.allocator;
    data.allocator = failing.allocator();
    try data.setWorldLevel(row_a, 1);
    try std.testing.expectEqual(@as(usize, 0), failing.allocations);
    try std.testing.expect(!failing.has_induced_failure);
    data.allocator = original;
    try std.testing.expectEqual(held, data.movement_bodies.drawableReservedExtra(1, 0, 0));
    try std.testing.expectEqual(held_run, data.movement_bodies.drawableRunIndex(1, 0, 0).?);

    // Retarget onto the key B holds. B's slot stays; A does not spend it.
    try data.setSimulationMetadata(row_a, .{ .chunk = .{ .x = 0, .y = 0 } });
    try std.testing.expectEqual(held, data.movement_bodies.drawableReservedExtra(1, 0, 0));
    try std.testing.expectEqual(held_run, data.movement_bodies.drawableRunIndex(1, 0, 0).?);
    const run = data.movement_bodies.drawableRunSlice(held_run);
    const row_a_index = data.movementBodyDenseIndex(row_a).?;
    var found = false;
    for (run.movement_index) |movement_index| found = found or movement_index == row_a_index;
    try std.testing.expect(found);
    try std.testing.expectEqual(@as(u16, 0), data.scopeColumnsSliceConst().level[data.movementBodyDenseIndex(row_b).?]);
}

test "a structural level change twice does not spend another row's neighbor hold" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();
    const visual = testVisual();
    const row_b = try data.createEntity();
    try data.setMovementBody(row_b, .{});
    try data.setPrimitiveVisual(row_b, visual);
    const held = data.movement_bodies.drawableReservedExtra(1, 0, 0);
    const held_run = data.movement_bodies.drawableRunIndex(1, 0, 0).?;
    try std.testing.expectEqual(@as(u32, 1), held);

    const row_a = try data.createEntity();
    try data.setMovementBody(row_a, .{});
    try data.setPrimitiveVisual(row_a, visual);
    try std.testing.expectEqual(@as(u32, 2), data.movement_bodies.drawableReservedExtra(1, 0, 0));

    const batch = [_]StructuralCommand{
        .{ .set_world_level = .{ .entity = row_a, .level = 4 } },
        .{ .set_world_level = .{ .entity = row_a, .level = 1 } },
    };
    _ = try data.applyStructuralCommands(&batch);

    try std.testing.expectEqual(held, data.movement_bodies.drawableReservedExtra(1, 0, 0));
    try std.testing.expectEqual(held_run, data.movement_bodies.drawableRunIndex(1, 0, 0).?);
    try std.testing.expectEqual(@as(u32, 0), data.movement_bodies.drawablePendingExtra(1, 0, 0));
    try std.testing.expectEqual(@as(u16, 0), data.scopeColumnsSliceConst().level[data.movementBodyDenseIndex(row_b).?]);
    try std.testing.expectEqual(@as(u16, 1), data.scopeColumnsSliceConst().level[data.movementBodyDenseIndex(row_a).?]);
}

test "a simulation metadata write takes the level from the entity's world level row" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const entity = try data.createEntity();
    try data.setMovementBody(entity, .{});
    try data.setWorldLevel(entity, 5);
    try std.testing.expectEqual(@as(?u16, 5), data_test_support.simulationMetadata(&data, entity).?.level);

    // An omitted level reads the world-level row, never the field default.
    try data.setSimulationMetadata(entity, .{ .tier = .locomotion, .chunk = .{ .x = 2, .y = 7 } });
    try std.testing.expectEqual(@as(?u16, 5), data_test_support.simulationMetadata(&data, entity).?.level);
    try std.testing.expectEqual(@as(u16, 5), data.scopeColumnsSliceConst().level[0]);
    try data.setSimulationMetadata(entity, .{ .tier = .cognition, .level = 5 });
    try std.testing.expectEqual(@as(?u16, 5), data_test_support.simulationMetadata(&data, entity).?.level);

    // A later world-level move carries onto the row, and the next write keeps it.
    try data.setWorldLevel(entity, 0);
    try data.setSimulationMetadata(entity, .{ .tier = .kinematic });
    try std.testing.expectEqual(@as(?u16, 0), data_test_support.simulationMetadata(&data, entity).?.level);
}

test "entity simulation metadata resets with retained capacity" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const entity = try data.createEntity();
    try data.setMovementBody(entity, .{});
    try data.setSimulationMetadata(entity, .{
        .tier = .dormant,
        .chunk = .{ .x = 9, .y = 3 },
    });
    data.clearRetainingCapacity();

    const reused = try data.createEntity();
    try std.testing.expectEqual(entity.index, reused.index);
    try data.setMovementBody(reused, .{});
    try std.testing.expectEqual(EntitySimulationMetadata{ .level = 0, .stagger_phase = 0 }, data_test_support.simulationMetadata(&data, reused).?);
}

test "createEntity fails past its u32 slot cap as OutOfMemory" {
    // Every request fails but none may reach the allocator: the cap check, not a failed
    // grow, must return the error.
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0, .resize_fail_index = 0 });
    var data = DataSystem.init(failing.allocator());
    defer data.deinit();
    // The slot count set to the cap over no storage, then restored, so the check runs
    // without 2^32 real slots.
    data.slots.items.len = std.math.maxInt(u32);
    defer data.slots.items.len = 0;
    try std.testing.expectError(error.OutOfMemory, data.createEntity());
    try std.testing.expect(!failing.has_induced_failure);
}

test "full active scope stats count tiers and current stage slices" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const mover = try data.createEntity();
    const thinker = try data.createEntity();
    const dormant = try data.createEntity();
    try data.setMovementBody(mover, .{});
    try data.setCollisionBounds(mover, .{ .size = .{ .x = 8, .y = 8 } });
    try data.setCollisionResponse(mover, .{});
    try data.setMovementBody(thinker, .{});
    try data.setAiAgent(thinker, .{});
    try data.setSteeringAgent(thinker, .{});
    try data.setMovementBody(dormant, .{});
    try data.setSimulationMetadata(mover, .{ .tier = .locomotion });
    try data.setSimulationMetadata(dormant, .{ .tier = .dormant });
    // A static obstacle: its bounds row is not in the collision stage's dynamic set.
    const wall = try data.createEntity();
    try data.setMovementBody(wall, .{});
    try data.setCollisionBounds(wall, .{ .size = .{ .x = 8, .y = 8 } });
    try data.setCollisionResponse(wall, .{ .mobility = .static });
    try data.setSimulationMetadata(wall, .{ .tier = .dormant });

    const stats = data.simulationScopeStatsFullActive();
    try std.testing.expectEqual(@as(usize, 4), stats.total_entities);
    try std.testing.expectEqual(@as(usize, 2), stats.dormant_entities);
    try std.testing.expectEqual(@as(usize, 1), stats.locomotion_entities);
    try std.testing.expectEqual(@as(usize, 1), stats.cognition_entities);
    try std.testing.expectEqual(@as(usize, 2), stats.movement_stage_entities);
    try std.testing.expectEqual(@as(usize, 2), data.collisionBoundsSliceConst().entities.len);
    try std.testing.expectEqual(@as(usize, 1), stats.collision_stage_entities);
    try std.testing.expectEqual(data.collisionResponseSliceConst().entities.len, stats.collision_response_stage_entities);
    try std.testing.expectEqual(data.aiAgentSliceConst().entities.len, stats.ai_stage_entities);
    try std.testing.expectEqual(data.steeringAgentSliceConst().entities.len, stats.steering_stage_entities);
}

test "entity free slot count tracks destroy reuse and reset" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const first = try data.createEntity();
    const second = try data.createEntity();
    try std.testing.expectEqual(@as(usize, 0), data.free_slot_count);

    try std.testing.expect(try data.destroyEntity(first));
    try std.testing.expect(try data.destroyEntity(second));
    try std.testing.expectEqual(@as(usize, 2), data.free_slot_count);

    _ = try data.createEntity();
    try std.testing.expectEqual(@as(usize, 1), data.free_slot_count);

    data.clearRetainingCapacity();
    try std.testing.expectEqual(data.slots.items.len, data.free_slot_count);
}

test "prefix removal leaves suffix rows in the suffix" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();
    const walker = try data.createEntity();
    try data.setMovementBody(walker, .{ .velocity = .{ .x = 1, .y = 0 } });
    try data.setCollisionResponse(walker, .{ .mobility = .dynamic });
    const left = try data.createEntity();
    try data.setMovementBody(left, .{});
    try data.setCollisionResponse(left, .{ .mobility = .static });
    const right = try data.createEntity();
    try data.setMovementBody(right, .{});
    try data.setCollisionResponse(right, .{ .mobility = .static });
    try data.setSimulationTier(left, .locomotion);
    try data.setSimulationTier(right, .locomotion);
    try std.testing.expectEqual(@as(usize, 1), data.movement_bodies.advancing);
    try std.testing.expectEqual(@as(usize, 0), data.movementBodyDenseIndex(walker).?);
    try std.testing.expectEqual(@as(usize, 1), data.movementBodyDenseIndex(left).?);
    try std.testing.expectEqual(@as(usize, 2), data.movementBodyDenseIndex(right).?);
    try std.testing.expect(try data.destroyEntity(walker));
    try std.testing.expectEqual(@as(usize, 0), data.movement_bodies.advancing);
    try std.testing.expectEqual(@as(usize, 2), data.movementBodySliceConst().entities.len);
    try std.testing.expectEqual(@as(usize, 0), data.movementBodyDenseIndex(right).?);
    try std.testing.expectEqual(@as(usize, 1), data.movementBodyDenseIndex(left).?);
}

test "movement body store is row aligned and compact after removal" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const first = try data.createEntity();
    const second = try data.createEntity();
    const third = try data.createEntity();
    try data.setMovementBody(first, testBody(1));
    try data.setMovementBody(second, testBody(2));
    try data.setMovementBody(third, testBody(3));

    try std.testing.expect(try data.destroyEntity(second));

    const slice = data.movementBodySliceConst();
    try expectMovementBodyColumnsAligned(slice);
    try std.testing.expectEqual(@as(usize, 2), slice.entities.len);
    try std.testing.expect(data.movementBodyConst(first) != null);
    try std.testing.expect(data.movementBodyConst(third) != null);
    try std.testing.expect(data.movementBodyConst(second) == null);

    for (slice.entities, 0..) |entity, index| {
        const expected = if (entity.matches(first.index, first.generation)) @as(f32, 1) else @as(f32, 3);
        try std.testing.expectEqual(expected, slice.position_x[index]);
        try std.testing.expectEqual(expected + 10, slice.position_y[index]);
        try std.testing.expectEqual(@as(i32, @intFromFloat(expected)) - 2, slice.position_z[index]);
        try std.testing.expectEqual(expected + 20, slice.previous_x[index]);
        try std.testing.expectEqual(expected + 30, slice.previous_y[index]);
        try std.testing.expectEqual(expected + 40, slice.velocity_x[index]);
        try std.testing.expectEqual(expected + 50, slice.velocity_y[index]);
        try std.testing.expectEqual(expected + 60, slice.speed[index]);
    }
}

test "removeMovementBodyAt reties a non-tail row that shares the drawable run" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const visual: PrimitiveVisual = .{
        .size = .{ .x = 1, .y = 1 },
        .color = .{ .r = 1, .g = 1, .b = 1, .a = 1 },
        .marker_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
    };
    const first = try data.createEntity();
    const second = try data.createEntity();
    const third = try data.createEntity();
    try data.setMovementBody(first, .{});
    try data.setMovementBody(second, .{});
    try data.setMovementBody(third, .{});
    try data.setPrimitiveVisual(first, visual);
    try data.setPrimitiveVisual(second, visual);
    try data.setPrimitiveVisual(third, visual);

    // `second` is not the tail. The tail `third` shares its drawable run, so removal
    // swap-removes that tail into `second`'s row and must retie the run entry.
    try std.testing.expect(try data.destroyEntity(second));

    const run_index = data.movement_bodies.drawableRunIndex(0, 0, 0).?;
    const run = data.movement_bodies.drawableRunSlice(run_index);
    try std.testing.expectEqual(@as(usize, 2), run.entity.len);
    const movement = data.movementBodySliceConst();
    for (run.entity, run.movement_index) |entity, movement_index| {
        try std.testing.expect(movement_index < movement.entities.len);
        try std.testing.expect(movement.entities[movement_index].eql(entity));
    }
    try std.testing.expect(data.movementBodyConst(first) != null);
    try std.testing.expect(data.movementBodyConst(third) != null);
    try std.testing.expect(data.movementBodyConst(second) == null);
}

test "movement body ingress rejects invalid payloads without mutating existing rows" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const entity = try data.createEntity();
    try data.setMovementBody(entity, testBody(1));

    var bad = testBody(99);
    bad.position.x = std.math.nan(f32);
    try std.testing.expectError(error.InvalidMovementBody, data.setMovementBody(entity, bad));
    try std.testing.expectEqual(@as(f32, 1), data.movementBodyConst(entity).?.position.x);

    bad = testBody(99);
    bad.previous_position.y = std.math.inf(f32);
    try std.testing.expectError(error.InvalidMovementBody, data.setMovementBody(entity, bad));
    try std.testing.expectEqual(@as(f32, 1), data.movementBodyConst(entity).?.position.x);

    bad = testBody(99);
    bad.velocity.x = -std.math.inf(f32);
    try std.testing.expectError(error.InvalidMovementBody, data.setMovementBody(entity, bad));
    try std.testing.expectEqual(@as(f32, 1), data.movementBodyConst(entity).?.position.x);

    bad = testBody(99);
    bad.speed = -0.1;
    try std.testing.expectError(error.InvalidMovementBody, data.setMovementBody(entity, bad));
    try std.testing.expectEqual(@as(f32, 1), data.movementBodyConst(entity).?.position.x);
}

test "component masks track entity membership for system queries" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const entity = try data.createEntity();
    try std.testing.expectEqual(@as(ComponentMask, 0), data.componentMaskFor(entity));
    try std.testing.expect(!data.hasComponents(entity, component_masks.movement_body));

    try data.setMovementBody(entity, testBody(1));
    try data.setFacing(entity, .{ .direction = .right });
    try std.testing.expect(data.hasComponents(entity, component_masks.movement_body | component_masks.facing));
    try std.testing.expect(!data.hasComponents(entity, component_masks.movement_body | component_masks.facing | component_masks.primitive_visual));
    try std.testing.expect(!data.hasComponents(entity, component_masks.collision_bounds));
    try std.testing.expect(!data.hasComponents(entity, component_masks.collision_response));

    try data.setPrimitiveVisual(entity, testVisual());
    try data.setCollisionBounds(entity, testBounds(2));
    try data.setCollisionResponse(entity, testResponse(.solid, .dynamic, 0));
    try data.setAiAgent(entity, .{ .active_behavior = .wander });
    try data.setSteeringAgent(entity, testSteeringAgent(1));
    try std.testing.expect(data.hasComponents(entity, component_masks.movement_body | component_masks.facing | component_masks.primitive_visual));
    try std.testing.expect(data.hasComponents(entity, component_masks.collision_bounds));
    try std.testing.expect(data.hasComponents(entity, component_masks.collision_response));
    try std.testing.expect(data.hasComponents(entity, component_masks.ai_agent));
    try std.testing.expect(data.hasComponents(entity, component_masks.steering_agent));
    try std.testing.expectEqual(
        component_masks.movement_body | component_masks.facing | component_masks.primitive_visual | component_masks.collision_bounds | component_masks.collision_response | component_masks.ai_agent | component_masks.steering_agent,
        data.componentMaskFor(entity),
    );

    try std.testing.expect(try data.destroyEntity(entity));
    try std.testing.expectEqual(@as(ComponentMask, 0), data.componentMaskFor(entity));
    try std.testing.expect(!data.hasComponents(entity, component_masks.movement_body));
}

test "bodyLevelFaction matches movementBodyDenseIndex, worldLevelConst, and factionConst" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const bare = try data.createEntity();
    try data.setMovementBody(bare, testBody(1));
    const tagged = try data.createEntity();
    try data.setMovementBody(tagged, testBody(2));
    try data.setWorldLevel(tagged, 3);
    try data.setFaction(tagged, .hostile);
    const bodiless = try data.createEntity();
    try data.setWorldLevel(bodiless, 1);
    try data.setFaction(bodiless, .ally);
    const stale = try data.createEntity();
    try data.setMovementBody(stale, testBody(3));
    try std.testing.expect(try data.destroyEntity(stale));

    for ([_]EntityId{ bare, tagged }) |entity| {
        const found = data.bodyLevelFaction(entity).?;
        try std.testing.expectEqual(data.movementBodyDenseIndex(entity).?, found.movement_body);
        try std.testing.expectEqual(data.worldLevelConst(entity), found.level);
        try std.testing.expectEqual(data.factionConst(entity), found.faction);
    }
    try std.testing.expect(data.bodyLevelFaction(bare).?.level == null);
    try std.testing.expect(data.bodyLevelFaction(bare).?.faction == null);
    try std.testing.expectEqual(@as(?u16, 3), data.bodyLevelFaction(tagged).?.level);
    try std.testing.expect(data.bodyLevelFaction(bodiless) == null);
    try std.testing.expect(data.bodyLevelFaction(stale) == null);
    try std.testing.expect(data.bodyLevelFaction(EntityId.invalid) == null);
}

test "a static obstacle resolves only for a live slot with body, bounds, and a static response, by index and by id" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();
    const bounds = CollisionBounds{ .offset = .{ .x = -2, .y = 3 }, .size = .{ .x = 5, .y = 7 } };
    const static_response = CollisionResponse{ .mobility = .static };

    const surface = try data.createEntity();
    try data.setMovementBody(surface, testBody(1));
    try data.setCollisionBounds(surface, bounds);
    try data.setCollisionResponse(surface, static_response);
    const leveled = try data.createEntity();
    try data.setWorldLevel(leveled, 4);
    try data.setMovementBody(leveled, testBody(2));
    try data.setCollisionBounds(leveled, bounds);
    try data.setCollisionResponse(leveled, static_response);
    const dynamic = try data.createEntity();
    try data.setMovementBody(dynamic, testBody(3));
    try data.setCollisionBounds(dynamic, bounds);
    try data.setCollisionResponse(dynamic, .{});
    const boundless = try data.createEntity();
    try data.setMovementBody(boundless, testBody(4));
    try data.setCollisionResponse(boundless, static_response);
    const bodiless = try data.createEntity();
    try data.setCollisionBounds(bodiless, bounds);
    try data.setCollisionResponse(bodiless, static_response);
    const responseless = try data.createEntity();
    try data.setMovementBody(responseless, testBody(5));
    try data.setCollisionBounds(responseless, bounds);
    const destroyed = try data.createEntity();
    try data.setMovementBody(destroyed, testBody(6));
    try data.setCollisionBounds(destroyed, bounds);
    try data.setCollisionResponse(destroyed, static_response);
    try std.testing.expect(try data.destroyEntity(destroyed));

    const columns = data.staticObstacleColumns();
    for ([_]EntityId{ surface, leveled }) |entity| {
        const found = data.staticObstacleAt(entity.index, columns).?;
        try std.testing.expect(found.entity.eql(entity));
        try std.testing.expectEqual(data.worldLevelConst(entity) orelse 0, found.level);
        try std.testing.expect(data.isStaticNavigationObstacle(entity));
        try std.testing.expectEqual(found, data.staticObstacle(entity, columns).?);
    }
    try std.testing.expectEqual(@as(u16, 0), data.staticObstacleAt(surface.index, columns).?.level);
    try std.testing.expectEqual(@as(u16, 4), data.staticObstacleAt(leveled.index, columns).?.level);
    for ([_]EntityId{ dynamic, boundless, bodiless, responseless, destroyed }) |entity| {
        try std.testing.expect(!data.isStaticNavigationObstacle(entity));
        try std.testing.expect(data.staticObstacleAt(entity.index, columns) == null);
        try std.testing.expect(data.staticObstacle(entity, columns) == null);
    }
    try std.testing.expect(data.staticObstacle(EntityId.invalid, columns) == null);
    // A reused slot resolves under its new id.
    const reused = try data.createEntity();
    try std.testing.expectEqual(destroyed.index, reused.index);
    try data.setMovementBody(reused, testBody(7));
    try data.setCollisionBounds(reused, bounds);
    try data.setCollisionResponse(reused, static_response);
    const refreshed = data.staticObstacleColumns();
    try std.testing.expect(data.staticObstacleAt(destroyed.index, refreshed).?.entity.eql(reused));
    // The destroyed id stays stale on the reused slot.
    try std.testing.expect(data.staticObstacle(destroyed, refreshed) == null);
    try std.testing.expect(data.staticObstacle(reused, refreshed).?.entity.eql(reused));
}

test "movementSteeringDenseIndices resolves both rows from one slot lookup" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const entity = try data.createEntity();
    try data.setMovementBody(entity, testBody(1));
    try std.testing.expect(data.movementSteeringDenseIndices(entity) == null);

    try data.setSteeringAgent(entity, .{});
    const indices = data.movementSteeringDenseIndices(entity).?;
    try std.testing.expectEqual(@as(usize, 0), indices.movement);
    try std.testing.expectEqual(@as(usize, 0), indices.steering);
    try std.testing.expectEqual(data.movementBodyDenseIndex(entity).?, indices.movement);
    try std.testing.expectEqual(data.steeringAgentDenseIndex(entity).?, indices.steering);
    try std.testing.expect(data.movementSteeringDenseIndices(EntityId.invalid) == null);
}

// Expects `id`'s movement row to mirror its collision bounds (zero without) and AI membership.
fn expectBoundsAndAiMirrored(data: *const DataSystem, id: EntityId) !void {
    const row = data.movementBodyDenseIndex(id).?;
    const movement = data.movementBodySliceConst();
    const bounds = data.collisionBoundsConst(id) orelse CollisionBounds{ .size = .{} };
    try std.testing.expectEqual(data.collisionBoundsConst(id) != null, movement.has_collision_bounds[row]);
    try std.testing.expectEqual(bounds.offset.x, movement.bounds_offset_x[row]);
    try std.testing.expectEqual(bounds.offset.y, movement.bounds_offset_y[row]);
    try std.testing.expectEqual(bounds.size.x, movement.bounds_size_x[row]);
    try std.testing.expectEqual(bounds.size.y, movement.bounds_size_y[row]);
    try std.testing.expectEqual(data.hasComponents(id, component_masks.ai_agent), movement.has_ai_agent[row]);
    try std.testing.expectEqual(data.worldLevelConst(id) != null, movement.has_world_level[row]);
}

test "movement rows mirror collision bounds and AI membership through bounds set, movement append, AI append, and destroy" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    // Bounds and AI before the body: the movement append syncs both.
    const early = try data.createEntity();
    try data.setCollisionBounds(early, .{ .offset = .{ .x = 2, .y = 3 }, .size = .{ .x = 10, .y = 12 } });
    try data.setAiAgent(early, .{});
    try data.setWorldLevel(early, 3);
    try data.setMovementBody(early, testBody(1));
    try expectBoundsAndAiMirrored(&data, early);

    // Body first: the bounds append, the bounds rewrite, and the AI append each write the row.
    const late = try data.createEntity();
    try data.setMovementBody(late, testBody(2));
    try expectBoundsAndAiMirrored(&data, late);
    try data.setWorldLevel(late, 1);
    try expectBoundsAndAiMirrored(&data, late);
    try data.setCollisionBounds(late, .{ .size = .{ .x = 4, .y = 5 } });
    try expectBoundsAndAiMirrored(&data, late);
    try data.setCollisionBounds(late, .{ .offset = .{ .x = -1, .y = 1 }, .size = .{ .x = 6, .y = 7 } });
    try expectBoundsAndAiMirrored(&data, late);
    try data.setAiAgent(late, .{});
    try expectBoundsAndAiMirrored(&data, late);

    // A plain body stays unbounded and non-AI.
    const plain = try data.createEntity();
    try data.setMovementBody(plain, testBody(3));
    try expectBoundsAndAiMirrored(&data, plain);

    // Destroying the first row swaps the tail row in with its mirrored columns.
    try std.testing.expect(try data.destroyEntity(early));
    try expectBoundsAndAiMirrored(&data, late);
    try expectBoundsAndAiMirrored(&data, plain);
    try std.testing.expect(try data.destroyEntity(late));
    try expectBoundsAndAiMirrored(&data, plain);
    try expectMovementBodyColumnsAligned(data.movementBodySliceConst());
}

test "setMovementBody syncs has_primitive_visual when the visual row already exists" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    // Primitive visual set before movement body — the reverse of the usual
    // template order. setMovementBody must still pick up the existing visual
    // row rather than leaving the new movement row's has_primitive_visual false.
    const entity = try data.createEntity();
    try data.setPrimitiveVisual(entity, .{
        .size = .{ .x = 16, .y = 16 },
        .color = .{ .r = 1, .g = 1, .b = 1, .a = 1 },
        .marker_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
    });
    try data.setMovementBody(entity, testBody(1));

    try std.testing.expect(data.movementBodySliceConst().has_primitive_visual[0]);
    const run_index = data.movement_bodies.drawableRunIndex(0, 0, 0).?;
    try std.testing.expectEqual(@as(f32, 16), data.movement_bodies.drawableRunSlice(run_index).size_x[0]);
}

test "setMovementBody keeps the level-0 run size and color when the level-2 retarget reserve fails" {
    const color_r: f32 = 0.25;
    const color_g: f32 = 0.5;
    const color_b: f32 = 0.75;
    const color_a: f32 = 1;
    const visual: PrimitiveVisual = .{
        .size = .{ .x = 16, .y = 16 },
        .color = .{ .r = color_r, .g = color_g, .b = color_b, .a = color_a },
        .marker_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
    };

    // `placeDrawable` reserves level 1 with the level-0 link, then the mirror writes this
    // size and color. The next allocation is the level-2 retarget reserve. An earlier
    // failure still has the row defaults, so it is not this case.
    var fail_index: usize = 0;
    while (fail_index < 64) : (fail_index += 1) {
        var data = DataSystem.init(std.testing.allocator);
        defer data.deinit();
        const entity = try data.createEntity();
        try data.setPrimitiveVisual(entity, visual);
        try data.setWorldLevel(entity, 2);

        const original = data.allocator;
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        data.allocator = failing.allocator();
        defer data.allocator = original;

        if (data.setMovementBody(entity, .{})) |_| {
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }

        const run_index = data.movement_bodies.drawableRunIndex(0, 0, 0) orelse continue;
        const run = data.movement_bodies.drawableRunSlice(run_index);
        const mirrored = run.entity.len == 1 and run.entity[0].eql(entity) and
            run.size_x[0] == 16 and run.size_y[0] == 16 and
            run.color_r[0] == color_r and run.color_g[0] == color_g and
            run.color_b[0] == color_b and run.color_a[0] == color_a;
        if (!mirrored) continue;

        try std.testing.expect(data.movement_bodies.drawableRunIndex(2, 0, 0) == null);
        try std.testing.expectEqual(@as(u16, 0), data.scopeColumnsSliceConst().level[0]);
        try std.testing.expectEqual(@as(u16, 2), data.worldLevelConst(entity).?);
        return;
    }
    return error.TestUnexpectedResult;
}

test "movement rows mirror world level after a retried setMovementBody" {
    const color_r: f32 = 0.25;
    const color_g: f32 = 0.5;
    const color_b: f32 = 0.75;
    const color_a: f32 = 1;
    const visual: PrimitiveVisual = .{
        .size = .{ .x = 16, .y = 16 },
        .color = .{ .r = color_r, .g = color_g, .b = color_b, .a = color_a },
        .marker_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
    };

    // `placeDrawable` links level 0 and the mirror writes this size and color. The next
    // allocation is the level-3 retarget. An earlier failure has no mirrored run.
    var fail_index: usize = 0;
    while (fail_index < 64) : (fail_index += 1) {
        var data = DataSystem.init(std.testing.allocator);
        defer data.deinit();
        const entity = try data.createEntity();
        try data.setPrimitiveVisual(entity, visual);
        try data.setWorldLevel(entity, 3);

        const original = data.allocator;
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        data.allocator = failing.allocator();
        defer data.allocator = original;

        if (data.setMovementBody(entity, .{})) |_| {
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }

        const run_index = data.movement_bodies.drawableRunIndex(0, 0, 0) orelse continue;
        const run = data.movement_bodies.drawableRunSlice(run_index);
        const mirrored = run.entity.len == 1 and run.entity[0].eql(entity) and
            run.size_x[0] == 16 and run.size_y[0] == 16 and
            run.color_r[0] == color_r and run.color_g[0] == color_g and
            run.color_b[0] == color_b and run.color_a[0] == color_a;
        if (!mirrored) continue;
        if (data.movement_bodies.drawableRunIndex(3, 0, 0) != null) continue;

        try std.testing.expectEqual(@as(?u16, 3), data.worldLevelConst(entity));
        try std.testing.expect(!data.movementBodySliceConst().has_world_level[0]);
        try std.testing.expectEqual(@as(u16, 0), data.scopeColumnsSliceConst().level[0]);

        data.allocator = original;
        try data.setMovementBody(entity, .{});
        try std.testing.expect(data.movementBodySliceConst().has_world_level[0]);
        try std.testing.expectEqual(@as(u16, 3), data.scopeColumnsSliceConst().level[0]);
        try std.testing.expectEqual(@as(?u16, 3), data.worldLevelConst(entity));
        return;
    }
    return error.TestUnexpectedResult;
}

test "movement body columns can be loaded directly through simd helpers" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    for (0..simd.lane_count + 1) |index| {
        const entity = try data.createEntity();
        try data.setMovementBody(entity, testBody(@floatFromInt(index + 1)));
    }

    const slice = data.movementBodySliceConst();
    try expectMovementBodyColumnsAligned(slice);
    try std.testing.expectEqual(@as(usize, simd.lane_count), simd.vectorizedEnd(slice.entities.len));

    try std.testing.expectEqual([_]f32{ 1, 2, 3, 4 }, simd.toFloatArray(simd.loadFloat4(slice.position_x[0..])));
    try std.testing.expectEqual([_]f32{ 11, 12, 13, 14 }, simd.toFloatArray(simd.loadFloat4(slice.position_y[0..])));
    try std.testing.expectEqual([_]f32{ 41, 42, 43, 44 }, simd.toFloatArray(simd.loadFloat4(slice.velocity_x[0..])));
    try std.testing.expectEqual([_]f32{ 61, 62, 63, 64 }, simd.toFloatArray(simd.loadFloat4(slice.speed[0..])));
}

test "movement hot store rounds capacity for cache-line range splitting" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    for (0..movement_range_alignment_items * 3 + 1) |index| {
        const entity = try data.createEntity();
        try data.setMovementBody(entity, testBody(@floatFromInt(index + 1)));
    }

    const slice = data.movementBodySliceConst();
    try expectMovementBodyColumnsAligned(slice);
    try std.testing.expectEqual(@as(usize, 16), movement_range_alignment_items);
    try std.testing.expectEqual(@as(usize, 0), (movement_range_alignment_items * @sizeOf(f32)) % hot_soa_column_alignment);
    try std.testing.expectEqual(@as(usize, movement_range_alignment_items * 3 + 1), slice.entities.len);
    try std.testing.expectEqual(@as(usize, movement_range_alignment_items * 4), hotStoreCapacity(slice.entities.len));
}

test "destroying an entity removes every attached data row" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const entity = try data.createEntity();
    try data.setMovementBody(entity, testBody(1));
    try data.setFacing(entity, .{ .direction = .right });
    try data.setPrimitiveVisual(entity, testVisual());
    try data.setAssetReference(entity, .{ .sprite = .demo_tile });
    try data.setCollisionBounds(entity, testBounds(1));
    try data.setCollisionResponse(entity, testResponse(.bounce, .dynamic, 0.75));
    try data.setSteeringAgent(entity, testSteeringAgent(1));

    try std.testing.expect(try data.destroyEntity(entity));
    try std.testing.expectEqual(@as(usize, 0), data.movementBodySliceConst().entities.len);
    try std.testing.expectEqual(@as(usize, 0), data.facings.len());
    try std.testing.expectEqual(@as(usize, 0), data.primitive_visuals.sliceConst().entities.len);
    try std.testing.expectEqual(@as(usize, 0), data.assetReferenceSliceConst().entities.len);
    try std.testing.expectEqual(@as(usize, 0), data.collisionBoundsSliceConst().entities.len);
    try std.testing.expectEqual(@as(usize, 0), data.collisionResponseSliceConst().entities.len);
    try std.testing.expectEqual(@as(usize, 0), data.steeringAgentSliceConst().entities.len);
}

test "primitive visual store is columnar and compact after removal" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const first = try data.createEntity();
    const second = try data.createEntity();
    const third = try data.createEntity();
    try data.setPrimitiveVisual(first, testVisualWithSize(16));
    try data.setPrimitiveVisual(second, testVisualWithSize(24));
    try data.setPrimitiveVisual(third, testVisualWithSize(32));

    try std.testing.expect(try data.destroyEntity(second));

    const slice = data.primitive_visuals.sliceConst();
    try expectPrimitiveVisualColumnsAligned(slice);
    try std.testing.expectEqual(@as(usize, 2), slice.entities.len);
    for (slice.entities, 0..) |entity, index| {
        const expected = if (entity.matches(first.index, first.generation)) @as(f32, 16) else @as(f32, 32);
        try std.testing.expectEqual(expected, slice.size_x[index]);
        try std.testing.expectEqual(expected, slice.size_y[index]);
    }
}

test "primitive visual ingress rejects invalid payloads without mutating existing rows" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const entity = try data.createEntity();
    try data.setPrimitiveVisual(entity, testVisualWithSize(8));

    var bad = testVisualWithSize(99);
    bad.size.x = 0;
    try std.testing.expectError(error.InvalidPrimitiveVisual, data.setPrimitiveVisual(entity, bad));
    try std.testing.expectEqual(@as(f32, 8), data.primitiveVisualConst(entity).?.size.x);

    bad = testVisualWithSize(99);
    bad.size.y = std.math.inf(f32);
    try std.testing.expectError(error.InvalidPrimitiveVisual, data.setPrimitiveVisual(entity, bad));
    try std.testing.expectEqual(@as(f32, 8), data.primitiveVisualConst(entity).?.size.x);

    bad = testVisualWithSize(99);
    bad.color.g = std.math.nan(f32);
    try std.testing.expectError(error.InvalidPrimitiveVisual, data.setPrimitiveVisual(entity, bad));
    try std.testing.expectEqual(@as(f32, 8), data.primitiveVisualConst(entity).?.size.x);

    bad = testVisualWithSize(99);
    bad.marker_length = -0.1;
    try std.testing.expectError(error.InvalidPrimitiveVisual, data.setPrimitiveVisual(entity, bad));
    try std.testing.expectEqual(@as(f32, 8), data.primitiveVisualConst(entity).?.size.x);

    bad = testVisualWithSize(99);
    bad.marker_depth = std.math.inf(f32);
    try std.testing.expectError(error.InvalidPrimitiveVisual, data.setPrimitiveVisual(entity, bad));
    try std.testing.expectEqual(@as(f32, 8), data.primitiveVisualConst(entity).?.size.x);

    bad = testVisualWithSize(99);
    bad.marker_margin = std.math.nan(f32);
    try std.testing.expectError(error.InvalidPrimitiveVisual, data.setPrimitiveVisual(entity, bad));
    try std.testing.expectEqual(@as(f32, 8), data.primitiveVisualConst(entity).?.size.x);
}

test "reset invalidates old ids while keeping system reusable" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const entity = try data.createEntity();
    try data.setMovementBody(entity, testBody(1));
    try data.setAssetReference(entity, .{ .sprite = .demo_tile });

    data.reset();
    try std.testing.expect(!data.isAlive(entity));
    try std.testing.expectEqual(@as(usize, 0), data.movementBodySliceConst().entities.len);
    try std.testing.expectEqual(@as(usize, 0), data.assetReferenceSliceConst().entities.len);

    const reused = try data.createEntity();
    try std.testing.expect(data.isAlive(reused));
    try std.testing.expect(reused.generation != entity.generation);
}

test "asset references store stable sprite ids and optional atlas entries" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const entity = try data.createEntity();
    try data.setAssetReference(entity, .{ .sprite = .grim_characters, .atlas_entry_id = 8 });
    const asset_ref = data_test_support.assetReference(&data, entity).?;
    try std.testing.expectEqual(SpriteAssetId.grim_characters, asset_ref.sprite);
    try std.testing.expectEqual(@as(u16, 8), asset_ref.atlas_entry_id);

    const slice = data.assetReferenceSliceConst();
    try std.testing.expectEqual(@as(usize, 1), slice.entities.len);
    try std.testing.expectEqual(SpriteAssetId.grim_characters, slice.sprite_ids[0]);
    try std.testing.expectEqual(@as(u16, 8), slice.atlas_entry_ids[0]);
}

test "collision bounds store is columnar compact and rejects invalid bounds" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const first = try data.createEntity();
    const second = try data.createEntity();
    const third = try data.createEntity();
    try data.setCollisionBounds(first, testBounds(1));
    try data.setCollisionBounds(second, testBounds(2));
    try data.setCollisionBounds(third, testBounds(3));
    try data.setCollisionBounds(first, .{ .offset = .{ .x = 4, .y = 5 }, .size = .{ .x = 6, .y = 7 } });

    try std.testing.expectEqual(@as(f32, 4), data.collisionBoundsConst(first).?.offset.x);
    try std.testing.expectEqual(@as(f32, 6), data.collisionBoundsConst(first).?.size.x);
    try std.testing.expectError(error.InvalidCollisionBounds, data.setCollisionBounds(first, .{ .size = .{ .x = 0, .y = 1 } }));
    try std.testing.expectError(error.InvalidCollisionBounds, data.setCollisionBounds(first, .{ .size = .{ .x = -1, .y = 1 } }));
    try std.testing.expectError(error.InvalidCollisionBounds, data.setCollisionBounds(first, .{ .offset = .{ .x = std.math.inf(f32), .y = 0 }, .size = .{ .x = 1, .y = 1 } }));
    try std.testing.expectError(error.InvalidCollisionBounds, data.setCollisionBounds(first, .{ .offset = .{ .x = -std.math.inf(f32), .y = 0 }, .size = .{ .x = 1, .y = 1 } }));
    try std.testing.expectError(error.InvalidCollisionBounds, data.setCollisionBounds(first, .{ .offset = .{ .x = std.math.nan(f32), .y = 0 }, .size = .{ .x = 1, .y = 1 } }));
    try std.testing.expectError(error.InvalidCollisionBounds, data.setCollisionBounds(first, .{ .size = .{ .x = std.math.inf(f32), .y = 1 } }));
    try std.testing.expectError(error.InvalidCollisionBounds, data.setCollisionBounds(first, .{ .size = .{ .x = std.math.nan(f32), .y = 1 } }));

    try std.testing.expect(try data.destroyEntity(second));
    const slice = data.collisionBoundsSliceConst();
    try expectCollisionBoundsColumnsAligned(slice);
    try std.testing.expectEqual(@as(usize, 2), slice.entities.len);
    try std.testing.expect(data.collisionBoundsConst(first) != null);
    try std.testing.expect(data.collisionBoundsConst(third) != null);
    try std.testing.expect(data.collisionBoundsConst(second) == null);
    try std.testing.expect(collisionBoundsDenseIndex(&data, first) != null);
    try std.testing.expect(collisionBoundsDenseIndex(&data, third) != null);
    try std.testing.expectEqual(@as(?usize, null), collisionBoundsDenseIndex(&data, second));
    try std.testing.expectEqual(first.index, slice.entities[collisionBoundsDenseIndex(&data, first).?].index);
    try std.testing.expectEqual(third.index, slice.entities[collisionBoundsDenseIndex(&data, third).?].index);
}

test "collision response store is columnar compact and rejects invalid response data" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const first = try data.createEntity();
    const second = try data.createEntity();
    const third = try data.createEntity();
    try data.setCollisionResponse(first, testResponse(.solid, .dynamic, 0));
    try data.setCollisionResponse(second, testResponse(.bounce, .dynamic, 0.5));
    try data.setCollisionResponse(third, testResponse(.trigger, .static, 1));
    try data.setCollisionResponse(first, testResponse(.bounce, .dynamic, 0.75));

    const first_response = data.collisionResponseConst(first).?;
    try std.testing.expectEqual(CollisionResponseMode.bounce, first_response.mode);
    try std.testing.expectEqual(CollisionResponseMobility.dynamic, first_response.mobility);
    try std.testing.expectEqual(@as(f32, 0.75), first_response.restitution);
    try std.testing.expectError(error.InvalidCollisionResponse, data.setCollisionResponse(first, testResponse(.bounce, .dynamic, -0.01)));
    try std.testing.expectError(error.InvalidCollisionResponse, data.setCollisionResponse(first, testResponse(.bounce, .dynamic, std.math.inf(f32))));
    try std.testing.expectError(error.InvalidCollisionResponse, data.setCollisionResponse(first, testResponse(.bounce, .dynamic, std.math.nan(f32))));

    try std.testing.expect(try data.destroyEntity(second));
    const slice = data.collisionResponseSliceConst();
    try expectCollisionResponseColumnsAligned(slice);
    try std.testing.expectEqual(@as(usize, 2), slice.entities.len);
    try std.testing.expect(data.collisionResponseConst(first) != null);
    try std.testing.expect(data.collisionResponseConst(third) != null);
    try std.testing.expect(data.collisionResponseConst(second) == null);
    try std.testing.expect(collisionResponseDenseIndex(&data, first) != null);
    try std.testing.expect(collisionResponseDenseIndex(&data, third) != null);
    try std.testing.expectEqual(@as(?usize, null), collisionResponseDenseIndex(&data, second));
    try std.testing.expectEqual(first.index, slice.entities[collisionResponseDenseIndex(&data, first).?].index);
    try std.testing.expectEqual(third.index, slice.entities[collisionResponseDenseIndex(&data, third).?].index);
}

test "structural commands apply entity creation and component changes in order" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const existing = try data.createEntity();
    const commands = [_]StructuralCommand{
        .{ .create_entity = .{
            .movement_body = testBody(10),
            .facing = .{ .direction = .left },
            .primitive_visual = testVisualWithSize(20),
            .collision_bounds = testBounds(6),
            .collision_response = testResponse(.solid, .dynamic, 0),
            .ai_agent = .{ .active_behavior = .wander, .wander_amplitude = 42.0, .gain_pursue = 0.1 },
            .steering_agent = testSteeringAgent(1),
        } },
        .{ .set_movement_body = .{ .entity = existing, .body = testBody(3) } },
        .{ .set_facing = .{ .entity = existing, .facing = .{ .direction = .right } } },
        .{ .set_collision_bounds = .{ .entity = existing, .bounds = testBounds(8) } },
        .{ .set_collision_response = .{ .entity = existing, .response = testResponse(.bounce, .dynamic, 0.8) } },
        // First component-set for `existing`, so this is an append (not a retune):
        // the given active_behavior takes effect immediately.
        .{ .set_ai_agent = .{ .entity = existing, .agent = .{ .active_behavior = .pursue, .wander_amplitude = 0, .gain_pursue = 0.75 } } },
        .{ .set_steering_agent = .{ .entity = existing, .agent = testSteeringAgent(2) } },
        .{ .set_faction = .{ .entity = existing, .faction = .hostile } },
    };

    const stats = try data.applyStructuralCommands(&commands);

    try std.testing.expectEqual(@as(usize, 1), stats.created);
    try std.testing.expectEqual(@as(usize, 0), stats.destroyed);
    try std.testing.expectEqual(@as(usize, 14), stats.components_set);
    try std.testing.expectEqual(@as(usize, 0), stats.stale_skipped);
    try std.testing.expectEqual(@as(usize, 2), data.movementBodySliceConst().entities.len);
    try std.testing.expectEqual(@as(f32, 3), data.movementBodyConst(existing).?.position.x);
    try std.testing.expectEqual(Facing.right, data.facingConst(existing).?.direction);
    try std.testing.expectEqual(@as(?Faction, .hostile), data.factionConst(existing));
    try std.testing.expectEqual(@as(f32, 8), data.collisionBoundsConst(existing).?.size.x);
    try std.testing.expectEqual(CollisionResponseMode.bounce, data.collisionResponseConst(existing).?.mode);
    const ai_slice = data.aiAgentSliceConst();
    try expectAiAgentColumnsAligned(ai_slice);
    try std.testing.expectEqual(@as(usize, 2), ai_slice.entities.len);
    const existing_ai = data_test_support.aiAgent(&data, existing).?;
    try std.testing.expectEqual(AiBehavior.pursue, existing_ai.active_behavior);
    try std.testing.expectEqual(@as(f32, 0.75), existing_ai.gain_pursue);
    try std.testing.expectEqual(@as(f32, 14), steeringAgent(&data, existing).?.agent_radius);
    // created one also has ai from template
    try std.testing.expect(data_test_support.aiAgent(&data, data.movementBodySliceConst().entities[0]) != null or data_test_support.aiAgent(&data, data.movementBodySliceConst().entities[1]) != null);
}

test "structural commands skip stale entities and preserve deterministic command order" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const entity = try data.createEntity();
    try data.setMovementBody(entity, testBody(1));
    const stale = entity;
    try std.testing.expect(try data.destroyEntity(entity));
    const replacement = try data.createEntity();

    const commands = [_]StructuralCommand{
        .{ .set_movement_body = .{ .entity = stale, .body = testBody(99) } },
        .{ .set_faction = .{ .entity = stale, .faction = .hostile } },
        .{ .set_movement_body = .{ .entity = replacement, .body = testBody(4) } },
        .{ .set_movement_body = .{ .entity = replacement, .body = testBody(5) } },
        .{ .destroy_entity = stale },
    };

    const stats = try data.applyStructuralCommands(&commands);

    try std.testing.expectEqual(@as(usize, 0), stats.created);
    try std.testing.expectEqual(@as(usize, 0), stats.destroyed);
    try std.testing.expectEqual(@as(usize, 2), stats.components_set);
    try std.testing.expectEqual(@as(usize, 3), stats.stale_skipped);
    try std.testing.expectEqual(@as(f32, 5), data.movementBodyConst(replacement).?.position.x);
    try std.testing.expectEqual(@as(?Faction, null), data.factionConst(stale));
}

test "ai agent component stores dense columns, supports template create and set/get, rejects invalid, compacts on destroy" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const first = try data.createEntity();
    const second = try data.createEntity();
    const third = try data.createEntity();
    try data.setAiAgent(first, .{ .active_behavior = .wander, .wander_amplitude = 12.5, .gain_pursue = 0 });
    try data.setAiAgent(second, .{ .active_behavior = .pursue, .wander_amplitude = 0, .gain_pursue = 0.9 });
    try data.setAiAgent(third, .{ .active_behavior = .wander, .wander_amplitude = 99, .gain_pursue = 0.1 });
    // Retune of an existing row: only cold fields (wander_amplitude, gains)
    // change. active_behavior is hot and stays whatever the first append set.
    try data.setAiAgent(first, .{ .active_behavior = .pursue, .wander_amplitude = 7, .gain_pursue = 0.3 });

    const first_agent = data_test_support.aiAgent(&data, first).?;
    try std.testing.expectEqual(AiBehavior.wander, first_agent.active_behavior);
    try std.testing.expectEqual(@as(f32, 7), first_agent.wander_amplitude);
    try std.testing.expectEqual(@as(f32, 0.3), first_agent.gain_pursue);
    try std.testing.expectError(error.InvalidAiAgent, data.setAiAgent(first, .{ .wander_amplitude = -0.1 }));
    try std.testing.expectError(error.InvalidAiAgent, data.setAiAgent(first, .{ .gain_pursue = std.math.inf(f32) }));
    try std.testing.expectError(error.InvalidAiAgent, data.setAiAgent(first, .{ .wander_amplitude = std.math.nan(f32) }));
    try std.testing.expectError(error.InvalidAiAgent, data.setAiAgent(first, .{ .wander_amplitude = std.math.floatMax(f32) }));
    try std.testing.expectError(error.InvalidAiAgent, data.setAiAgent(first, .{ .gain_pursue = max_ai_gain + 1.0 }));
    try std.testing.expectError(error.InvalidAiAgent, data.setAiAgent(first, .{ .sticky_bonus = -0.1 }));
    try std.testing.expectError(error.InvalidAiAgent, data.setAiAgent(first, .{ .sticky_bonus = std.math.nan(f32) }));

    try std.testing.expect(try data.destroyEntity(second));
    const slice = data.aiAgentSliceConst();
    try expectAiAgentColumnsAligned(slice);
    try std.testing.expectEqual(@as(usize, 2), slice.entities.len);
    try std.testing.expect(data_test_support.aiAgent(&data, first) != null);
    try std.testing.expect(data_test_support.aiAgent(&data, third) != null);
    try std.testing.expect(data_test_support.aiAgent(&data, second) == null);
}

test "steering agent component stores dense columns, supports set/get, rejects invalid, compacts on destroy" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const first = try data.createEntity();
    const second = try data.createEntity();
    const third = try data.createEntity();
    try data.setSteeringAgent(first, testSteeringAgent(1));
    try data.setSteeringAgent(second, testSteeringAgent(2));
    try data.setSteeringAgent(third, testSteeringAgent(3));
    try data.setSteeringAgent(first, .{
        .agent_radius = 9,
        .waypoint_tolerance = 3,
        .avoidance_radius = 42,
        .avoidance_weight = 2.5,
        .max_neighbor_samples = 7,
        .stuck_step_threshold = 5,
        .replan_cooldown_steps = 11,
        .unavailable_backoff_steps = 23,
    });

    const first_agent = steeringAgent(&data, first).?;
    try std.testing.expectEqual(@as(f32, 9), first_agent.agent_radius);
    try std.testing.expectEqual(@as(f32, 3), first_agent.waypoint_tolerance);
    try std.testing.expectEqual(@as(f32, 42), first_agent.avoidance_radius);
    try std.testing.expectEqual(@as(f32, 2.5), first_agent.avoidance_weight);
    try std.testing.expectEqual(@as(u16, 7), first_agent.max_neighbor_samples);
    try std.testing.expectEqual(@as(u16, 5), first_agent.stuck_step_threshold);
    try std.testing.expectEqual(@as(u16, 11), first_agent.replan_cooldown_steps);
    try std.testing.expectEqual(@as(u16, 23), first_agent.unavailable_backoff_steps);
    try std.testing.expectError(error.InvalidSteeringAgent, data.setSteeringAgent(first, .{ .agent_radius = 0 }));
    try std.testing.expectError(error.InvalidSteeringAgent, data.setSteeringAgent(first, .{ .avoidance_weight = -0.1 }));
    try std.testing.expectError(error.InvalidSteeringAgent, data.setSteeringAgent(first, .{ .waypoint_tolerance = std.math.inf(f32) }));
    try std.testing.expectError(error.InvalidSteeringAgent, data.setSteeringAgent(first, .{ .avoidance_radius = std.math.nan(f32) }));
    try std.testing.expectError(error.InvalidSteeringAgent, data.setSteeringAgent(first, .{ .max_neighbor_samples = max_steering_neighbor_samples + 1 }));
    try std.testing.expectError(error.InvalidSteeringAgent, data.setSteeringAgent(first, .{ .stuck_step_threshold = types.max_steering_cooldown_steps + 1 }));

    try std.testing.expect(try data.destroyEntity(second));
    const slice = data.steeringAgentSliceConst();
    try expectSteeringAgentColumnsAligned(slice);
    try std.testing.expectEqual(@as(usize, 2), slice.entities.len);
    try std.testing.expect(steeringAgent(&data, first) != null);
    try std.testing.expect(steeringAgent(&data, third) != null);
    try std.testing.expect(steeringAgent(&data, second) == null);
    try std.testing.expect(data.steeringAgentDenseIndex(first) != null);
    try std.testing.expect(data.steeringAgentDenseIndex(third) != null);
    try std.testing.expectEqual(@as(?usize, null), data.steeringAgentDenseIndex(second));
    try std.testing.expectEqual(first.index, slice.entities[data.steeringAgentDenseIndex(first).?].index);
    try std.testing.expectEqual(third.index, slice.entities[data.steeringAgentDenseIndex(third).?].index);
}

test "ai agent via EntityTemplate in structural create and mask queries" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const commands = [_]StructuralCommand{
        .{ .create_entity = .{
            .movement_body = testBody(1),
            .ai_agent = .{ .active_behavior = .wander, .wander_amplitude = 55, .gain_pursue = 0 },
            .steering_agent = testSteeringAgent(1),
        } },
    };
    _ = try data.applyStructuralCommands(&commands);

    const entity = data.movementBodySliceConst().entities[0];
    try std.testing.expect(data.hasComponents(entity, component_masks.ai_agent | component_masks.steering_agent | component_masks.movement_body));
    try std.testing.expect(!data.hasComponents(entity, component_masks.collision_response));
    const agent = data_test_support.aiAgent(&data, entity).?;
    try std.testing.expectEqual(AiBehavior.wander, agent.active_behavior);
    try std.testing.expectEqual(@as(f32, 55), agent.wander_amplitude);
    try std.testing.expectEqual(@as(f32, 13), steeringAgent(&data, entity).?.agent_radius);
}

test "structural commands set stable asset references" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const commands = [_]StructuralCommand{
        .{ .create_entity = .{
            .movement_body = testBody(1),
            .asset_reference = .{ .sprite = .grim_characters, .atlas_entry_id = 9 },
        } },
    };

    _ = try data.applyStructuralCommands(&commands);
    const entity = data.assetReferenceSliceConst().entities[0];
    const asset_ref = data_test_support.assetReference(&data, entity).?;
    try std.testing.expectEqual(SpriteAssetId.grim_characters, asset_ref.sprite);
    try std.testing.expectEqual(@as(u16, 9), asset_ref.atlas_entry_id);
}

test "structural commands prevalidate fallible data before mutating" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const existing = try data.createEntity();
    try data.setMovementBody(existing, testBody(1));

    const commands = [_]StructuralCommand{
        .{ .set_movement_body = .{ .entity = existing, .body = testBody(99) } },
        .{ .create_entity = .{
            .movement_body = testBody(2),
            .collision_bounds = .{ .size = .{ .x = 0, .y = 12 } },
        } },
    };

    try std.testing.expectError(error.InvalidCollisionBounds, data.applyStructuralCommands(&commands));
    try std.testing.expectEqual(@as(f32, 1), data.movementBodyConst(existing).?.position.x);
    try std.testing.expectEqual(@as(usize, 1), data.movementBodySliceConst().entities.len);
}

test "structural commands prevalidate ai agents before mutating" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const existing = try data.createEntity();
    try data.setMovementBody(existing, testBody(1));

    const commands = [_]StructuralCommand{
        .{ .set_movement_body = .{ .entity = existing, .body = testBody(99) } },
        .{ .create_entity = .{
            .movement_body = testBody(2),
            .ai_agent = .{ .active_behavior = .wander, .wander_amplitude = std.math.floatMax(f32), .gain_pursue = 0 },
        } },
    };

    try std.testing.expectError(error.InvalidAiAgent, data.applyStructuralCommands(&commands));
    try std.testing.expectEqual(@as(f32, 1), data.movementBodyConst(existing).?.position.x);
    try std.testing.expectEqual(@as(usize, 1), data.movementBodySliceConst().entities.len);
}

test "validateAiAgent rejects a create template outside the gain bounds and a later read sees only an accepted payload" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const existing = try data.createEntity();
    try data.setMovementBody(existing, testBody(1));

    try std.testing.expectError(error.InvalidAiAgent, data.setAiAgent(existing, .{ .last_score = std.math.nan(f32) }));
    try std.testing.expectError(error.InvalidAiAgent, data.setAiAgent(existing, .{ .commitment_remaining = 601 }));
    try std.testing.expectError(error.InvalidAiAgent, data.setAiAgent(existing, .{ .sticky_bonus = max_ai_gain + 1.0 }));
    try std.testing.expect(data_test_support.aiAgent(&data, existing) == null);
    try std.testing.expectEqual(@as(usize, 0), data.aiAgentSliceConst().entities.len);

    try data.setAiAgent(existing, .{
        .last_score = max_ai_gain,
        .commitment_remaining = 600,
        .sticky_bonus = max_ai_gain,
    });
    const accepted = data_test_support.aiAgent(&data, existing).?;
    try std.testing.expectEqual(max_ai_gain, accepted.last_score);
    try std.testing.expectEqual(@as(u16, 600), accepted.commitment_remaining);
    try std.testing.expectEqual(max_ai_gain, accepted.sticky_bonus);

    try std.testing.expectError(error.InvalidAiAgent, data.setAiAgent(existing, .{ .sticky_bonus = max_ai_gain + 1.0 }));
    const kept = data_test_support.aiAgent(&data, existing).?;
    try std.testing.expectEqual(max_ai_gain, kept.last_score);
    try std.testing.expectEqual(@as(u16, 600), kept.commitment_remaining);
    try std.testing.expectEqual(max_ai_gain, kept.sticky_bonus);

    const outside = [_]AiAgent{
        .{ .last_score = std.math.nan(f32) },
        .{ .commitment_remaining = 601 },
        .{ .sticky_bonus = max_ai_gain + 1.0 },
    };
    for (outside) |agent| {
        const commands = [_]StructuralCommand{
            .{ .set_movement_body = .{ .entity = existing, .body = testBody(99) } },
            .{ .create_entity = .{
                .movement_body = testBody(2),
                .ai_agent = agent,
            } },
        };
        try std.testing.expectError(error.InvalidAiAgent, data.applyStructuralCommands(&commands));
        try std.testing.expectEqual(@as(f32, 1), data.movementBodyConst(existing).?.position.x);
        try std.testing.expectEqual(@as(usize, 1), data.movementBodySliceConst().entities.len);
        try std.testing.expectEqual(@as(usize, 1), data.aiAgentSliceConst().entities.len);
    }

    const created_commands = [_]StructuralCommand{
        .{ .create_entity = .{
            .movement_body = testBody(2),
            .ai_agent = .{
                .last_score = max_ai_gain,
                .commitment_remaining = 600,
                .sticky_bonus = max_ai_gain,
            },
        } },
    };
    _ = try data.applyStructuralCommands(&created_commands);
    const movement = data.movementBodySliceConst().entities;
    const created = if (movement[0].eql(existing)) movement[1] else movement[0];
    const created_agent = data_test_support.aiAgent(&data, created).?;
    try std.testing.expectEqual(max_ai_gain, created_agent.last_score);
    try std.testing.expectEqual(@as(u16, 600), created_agent.commitment_remaining);
    try std.testing.expectEqual(max_ai_gain, created_agent.sticky_bonus);
}

test "structural commands prevalidate steering agents before mutating" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const existing = try data.createEntity();
    try data.setMovementBody(existing, testBody(1));

    const commands = [_]StructuralCommand{
        .{ .set_movement_body = .{ .entity = existing, .body = testBody(99) } },
        .{ .create_entity = .{
            .movement_body = testBody(2),
            .steering_agent = .{ .agent_radius = std.math.inf(f32) },
        } },
    };

    try std.testing.expectError(error.InvalidSteeringAgent, data.applyStructuralCommands(&commands));
    try std.testing.expectEqual(@as(f32, 1), data.movementBodyConst(existing).?.position.x);
    try std.testing.expectEqual(@as(usize, 1), data.movementBodySliceConst().entities.len);
}

test "structural commands prevalidate movement and primitive visuals before mutating" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const existing = try data.createEntity();
    try data.setMovementBody(existing, testBody(1));
    try data.setPrimitiveVisual(existing, testVisualWithSize(8));

    var invalid_body = testBody(2);
    invalid_body.speed = std.math.nan(f32);
    const movement_commands = [_]StructuralCommand{
        .{ .set_movement_body = .{ .entity = existing, .body = testBody(99) } },
        .{ .create_entity = .{ .movement_body = invalid_body } },
    };
    try std.testing.expectError(error.InvalidMovementBody, data.applyStructuralCommands(&movement_commands));
    try std.testing.expectEqual(@as(f32, 1), data.movementBodyConst(existing).?.position.x);
    try std.testing.expectEqual(@as(usize, 1), data.movementBodySliceConst().entities.len);

    var invalid_visual = testVisualWithSize(16);
    invalid_visual.marker_margin = -1;
    const visual_commands = [_]StructuralCommand{
        .{ .set_primitive_visual = .{ .entity = existing, .visual = testVisualWithSize(99) } },
        .{ .create_entity = .{ .primitive_visual = invalid_visual } },
    };
    try std.testing.expectError(error.InvalidPrimitiveVisual, data.applyStructuralCommands(&visual_commands));
    try std.testing.expectEqual(@as(f32, 8), data.primitiveVisualConst(existing).?.size.x);
    try std.testing.expectEqual(@as(usize, 1), data.primitive_visuals.sliceConst().entities.len);
}

test "structural commands reserve capacity before mutating" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const existing = try data.createEntity();
    try data.setMovementBody(existing, testBody(1));

    var commands: std.ArrayList(StructuralCommand) = .empty;
    defer commands.deinit(std.testing.allocator);
    try commands.append(std.testing.allocator, .{ .set_movement_body = .{ .entity = existing, .body = testBody(99) } });
    for (0..64) |index| {
        try commands.append(std.testing.allocator, .{ .create_entity = .{
            .movement_body = testBody(@floatFromInt(index + 2)),
            .primitive_visual = testVisual(),
            .collision_bounds = testBounds(1),
        } });
    }

    const original_allocator = data.allocator;
    var failing_allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    data.allocator = failing_allocator.allocator();
    defer data.allocator = original_allocator;

    var scratch = StructuralPlanScratch.init(std.testing.allocator);
    defer scratch.deinit();
    try std.testing.expectError(error.OutOfMemory, data.preflightStructuralCommands(commands.items, &scratch));
    try std.testing.expectEqual(@as(f32, 1), data.movementBodyConst(existing).?.position.x);
    try std.testing.expectEqual(@as(usize, 1), data.movementBodySliceConst().entities.len);
    try std.testing.expectEqual(@as(usize, 0), data.primitive_visuals.sliceConst().entities.len);
    try std.testing.expectEqual(@as(usize, 0), data.collisionBoundsSliceConst().entities.len);
}

test "structural command preflight follows destroy then create slot reuse" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const entity = try data.createEntity();
    try data.setMovementBody(entity, testBody(1));

    const commands = [_]StructuralCommand{
        .{ .destroy_entity = entity },
        .{ .create_entity = .{
            .movement_body = testBody(2),
        } },
    };

    var scratch = StructuralPlanScratch.init(std.testing.allocator);
    defer scratch.deinit();
    _ = try data.preflightStructuralCommands(&commands, &scratch);

    const original_allocator = data.allocator;
    var failing_allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    data.allocator = failing_allocator.allocator();
    defer data.allocator = original_allocator;

    var sink = NullStructuralChangeSink{};
    var preparer = NullStructuralCommitPreparer{};
    const stats = try data.applyStructuralCommandsPrepared(&commands, &scratch, &preparer, &sink);
    try std.testing.expectEqual(@as(usize, 1), stats.destroyed);
    try std.testing.expectEqual(@as(usize, 1), stats.created);
    try std.testing.expectEqual(@as(usize, 1), data.movementBodySliceConst().entities.len);
    try std.testing.expect(data.movementBodyConst(entity) == null);
}

test "structural command preflight counts duplicate component sets once" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const target = try data.createEntity();
    const seed = try data.createEntity();
    try data.setPrimitiveVisual(seed, testVisualWithSize(8));
    try std.testing.expect(try data.destroyEntity(seed));

    const commands = [_]StructuralCommand{
        .{ .set_primitive_visual = .{ .entity = target, .visual = testVisualWithSize(16) } },
        .{ .set_primitive_visual = .{ .entity = target, .visual = testVisualWithSize(32) } },
    };

    var scratch = StructuralPlanScratch.init(std.testing.allocator);
    defer scratch.deinit();
    _ = try data.preflightStructuralCommands(&commands, &scratch);

    const original_allocator = data.allocator;
    var failing_allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    data.allocator = failing_allocator.allocator();
    defer data.allocator = original_allocator;

    var sink = NullStructuralChangeSink{};
    var preparer = NullStructuralCommitPreparer{};
    const stats = try data.applyStructuralCommandsPrepared(&commands, &scratch, &preparer, &sink);
    try std.testing.expectEqual(@as(usize, 2), stats.components_set);
    try std.testing.expectEqual(@as(usize, 1), data.primitive_visuals.sliceConst().entities.len);
    try std.testing.expectEqual(@as(f32, 32), data.primitiveVisualConst(target).?.size.x);
}

test "structural command plan counts only projected live structural events" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const destroyed = try data.createEntity();
    try data.setMovementBody(destroyed, testBody(1));

    const commands = [_]StructuralCommand{
        .{ .destroy_entity = destroyed },
        .{ .set_movement_body = .{ .entity = destroyed, .body = testBody(2) } },
        .{ .set_facing = .{ .entity = EntityId.invalid, .facing = .{ .direction = .left } } },
        .{ .create_entity = .{
            .movement_body = testBody(3),
            .facing = .{ .direction = .right },
        } },
    };

    var scratch = StructuralPlanScratch.init(std.testing.allocator);
    defer scratch.deinit();
    const plan = try data.preflightStructuralCommands(&commands, &scratch);
    try std.testing.expectEqual(@as(usize, 4), plan.structural_event_count);

    const stats = try data.applyStructuralCommands(&commands);
    try std.testing.expectEqual(@as(usize, 1), stats.destroyed);
    try std.testing.expectEqual(@as(usize, 2), stats.stale_skipped);
    try std.testing.expectEqual(@as(usize, 1), stats.created);
    try std.testing.expectEqual(@as(usize, 2), stats.components_set);
}

test "structural command preflight returns before projection for empty command batches" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    for (0..8) |_| {
        const entity = try data.createEntity();
        try std.testing.expect(try data.destroyEntity(entity));
    }

    var scratch = StructuralPlanScratch.init(std.testing.allocator);
    defer scratch.deinit();

    const original_allocator = data.allocator;
    var failing_allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    data.allocator = failing_allocator.allocator();
    defer data.allocator = original_allocator;

    const plan = try data.preflightStructuralCommands(&.{}, &scratch);
    try std.testing.expectEqual(@as(usize, 0), plan.structural_event_count);
    try std.testing.expectEqual(@as(usize, 0), scratch.projected_entities.count());
}

test "movement body slice access performs no allocations" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();
    const entity = try data.createEntity();
    try data.setMovementBody(entity, testBody(1));

    const original_allocator = data.allocator;
    var failing_allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    data.allocator = failing_allocator.allocator();
    defer data.allocator = original_allocator;

    const slice = data.movementBodySlice();
    try std.testing.expectEqual(@as(usize, 1), slice.entities.len);
    slice.position_x[0] += 1;
    try std.testing.expectEqual(@as(f32, 2), data.movementBodyConst(entity).?.position.x);
}

test "data system excludes runtime services and transient frame state" {
    try std.testing.expect(!@hasField(DataSystem, "renderer"));
    try std.testing.expect(!@hasField(DataSystem, "texture_id"));
    try std.testing.expect(!@hasField(DataSystem, "texture_lease"));
    try std.testing.expect(!@hasField(DataSystem, "input"));
    try std.testing.expect(!@hasField(DataSystem, "thread_system"));
    try std.testing.expect(!@hasField(DataSystem, "scratch"));
}

test "incremental tier counts track create, destroy, metadata change, and reset" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const e0 = try data.createEntity();
    const e1 = try data.createEntity();
    const e2 = try data.createEntity();
    // Tier lives on the dense movement-body scope row, so each tiered entity needs
    // a movement body.
    try data.setMovementBody(e0, .{});
    try data.setMovementBody(e1, .{});
    try data.setMovementBody(e2, .{});
    try data.setSimulationMetadata(e1, .{ .tier = .dormant });
    try data.setSimulationMetadata(e2, .{ .tier = .kinematic });
    _ = try data.destroyEntity(e0); // was cognition (default)
    const e3 = try data.createEntity(); // reuses e0's slot at cognition
    try data.setMovementBody(e3, .{});
    try data.setSimulationMetadata(e3, .{ .tier = .locomotion });

    // The incrementally-maintained counters must equal a fresh live scan, and the
    // public scope stats must agree cell-for-cell.
    try std.testing.expectEqual(scanLiveTierCounts(&data), data.tier_counts);
    const stats = data.simulationScopeStatsFullActive();
    const scan = scanLiveTierCounts(&data);
    try std.testing.expectEqual(scan[@backingInt(SimulationTier.dormant)], stats.dormant_entities);
    try std.testing.expectEqual(scan[@backingInt(SimulationTier.kinematic)], stats.kinematic_entities);
    try std.testing.expectEqual(scan[@backingInt(SimulationTier.locomotion)], stats.locomotion_entities);
    try std.testing.expectEqual(scan[@backingInt(SimulationTier.cognition)], stats.cognition_entities);
    try std.testing.expectEqual(scan[@backingInt(SimulationTier.lowest)], stats.lowest_entities);
    try std.testing.expectEqual(@as(usize, 3), stats.total_entities);

    data.clearRetainingCapacity();
    try std.testing.expectEqual(@as([std.meta.tags(SimulationTier).len]usize, @splat(0)), data.tier_counts);
    try std.testing.expectEqual(@as(usize, 0), data.simulationScopeStatsFullActive().total_entities);
}

test "set_simulation_tier preserves chunk and stagger_phase" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const entity = try data.createEntity();
    try data.setMovementBody(entity, .{});
    const orig = data_test_support.simulationMetadata(&data, entity).?;
    const orig_chunk = orig.chunk;
    const orig_phase = orig.stagger_phase;

    try data.setSimulationTier(entity, .locomotion);
    const updated = data_test_support.simulationMetadata(&data, entity).?;

    try std.testing.expectEqual(SimulationTier.locomotion, updated.tier);
    try std.testing.expectEqual(orig_chunk, updated.chunk);
    try std.testing.expectEqual(orig_phase, updated.stagger_phase);
    try std.testing.expectEqual(scanLiveTierCounts(&data), data.tier_counts);
}

test "structural command set_simulation_tier commits and skips stale entities" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const alive = try data.createEntity();
    try data.setMovementBody(alive, .{});
    const dead = try data.createEntity();
    _ = try data.destroyEntity(dead);
    // Live entity with no movement body — tier has no row to land on. Must skip
    // like a stale ID, not abort the batch (would drop the trailing command).
    const bodiless = try data.createEntity();

    var commands = [_]StructuralCommand{
        .{ .set_simulation_tier = .{ .entity = dead, .tier = .dormant } },
        .{ .set_simulation_tier = .{ .entity = bodiless, .tier = .dormant } },
        .{ .set_simulation_tier = .{ .entity = alive, .tier = .dormant } },
    };
    var sink = NullStructuralChangeSink{};
    const stats = try data.applyStructuralCommandsWithChangeSink(&commands, &sink);

    try std.testing.expectEqual(@as(usize, 0), stats.created);
    try std.testing.expectEqual(@as(usize, 2), stats.stale_skipped);
    // The command after the skipped ones still applied — no partial commit.
    try std.testing.expectEqual(SimulationTier.dormant, data_test_support.simulationMetadata(&data, alive).?.tier);
    try std.testing.expectEqual(@as(?EntitySimulationMetadata, null), data_test_support.simulationMetadata(&data, bodiless));
    try std.testing.expectEqual(scanLiveTierCounts(&data), data.tier_counts);
}

test "entering a non-moving tier snaps interpolation history to position" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const entity = try data.createEntity();
    try data.setMovementBody(entity, .{ .position = .{ .x = 100, .y = 200 } });
    const di = data.movementBodyDenseIndex(entity).?;
    // Diverge previous from position, as a mid-flight integration would leave it.
    var slice = data.movementBodySlice();
    slice.previous_x[di] = 10;
    slice.previous_y[di] = 20;

    // Non-moving tier snaps previous = position so render interpolation is static.
    try data.setSimulationTier(entity, .dormant);
    const after_dormant = data.movementBodySliceConst();
    try std.testing.expectEqual(@as(f32, 100), after_dormant.previous_x[di]);
    try std.testing.expectEqual(@as(f32, 200), after_dormant.previous_y[di]);

    // A moving tier leaves the history untouched (movement will resync it).
    slice = data.movementBodySlice();
    slice.previous_x[di] = 10;
    try data.setSimulationTier(entity, .cognition);
    try std.testing.expectEqual(@as(f32, 10), data.movementBodySliceConst().previous_x[di]);
}

test "a movement body append then a failed set leaves the entity not alive" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();
    const entity = try data.createEntity();
    try data.setMovementBody(entity, .{ .position = .{ .x = 1, .y = 1 } });
    try std.testing.expect(data.isAlive(entity));
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0, .resize_fail_index = 0 });
    data.allocator = failing.allocator();
    try std.testing.expectError(error.OutOfMemory, data.setWorldLevel(entity, 3));
    data.destroyCreatedEntity(entity);
    try std.testing.expect(!data.isAlive(entity));
    try std.testing.expectEqual(@as(?usize, null), data.movementBodyDenseIndex(entity));
    try std.testing.expectEqual(@as(usize, 0), failing.allocations);
}

test "setSimulationMetadata to dormant parks a prefix row" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const entity = try data.createEntity();
    try data.setMovementBody(entity, .{
        .position = .{ .x = 12, .y = 34 },
        .velocity = .{ .x = 5, .y = -3 },
    });
    try std.testing.expectEqual(@as(usize, 1), data.movement_bodies.advancing);
    try std.testing.expect(data.aiAgentSliceConst().entities.len == 0);
    try std.testing.expect(data.steeringAgentSliceConst().entities.len == 0);
    try std.testing.expect(data.collisionResponseSliceConst().entities.len == 0);

    try data.setSimulationMetadata(entity, .{ .tier = .dormant });
    try std.testing.expectEqual(@as(usize, 0), data.movement_bodies.advancing);
    const body = data.movementBodyConst(entity).?;
    try std.testing.expectEqual(@as(f32, 12), body.position.x);
    try std.testing.expectEqual(@as(f32, 34), body.position.y);
}

test "removing a non-boundary prefix row with three allow slots allocates nothing" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();
    const prefix = try data.createEntity();
    const boundary = try data.createEntity();
    const suffix = try data.createEntity();
    try data.setMovementBody(prefix, .{ .position = .{ .x = 1, .y = 0 }, .velocity = .{ .x = 1, .y = 0 } });
    try data.setMovementBody(boundary, .{ .position = .{ .x = 2, .y = 0 }, .velocity = .{ .x = 1, .y = 0 } });
    try data.setMovementBody(suffix, .{ .position = .{ .x = 3, .y = 0 } });
    try std.testing.expectEqual(@as(usize, 2), data.movement_bodies.advancing);
    try std.testing.expectEqual(@as(usize, 0), data.movementBodyDenseIndex(prefix).?);
    try std.testing.expect(data.movementBodyDenseIndex(suffix).? >= data.movement_bodies.advancing);

    data.collision_allow_records.clearAndFree(std.testing.allocator);
    try data.collision_allow_records.ensureTotalCapacityPrecise(std.testing.allocator, 3);
    try std.testing.expectEqual(@as(usize, 3), data.collision_allow_records.capacity - data.collision_allow_records.items.len);

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0, .resize_fail_index = 0 });
    data.allocator = failing.allocator();
    try std.testing.expect(try data.destroyEntity(prefix));
    try std.testing.expectEqual(@as(usize, 0), failing.allocations);
    try std.testing.expect(!failing.has_induced_failure);
    try std.testing.expect(!data.isAlive(prefix));
    try std.testing.expect(data.isAlive(boundary));
    try std.testing.expect(data.isAlive(suffix));
    try std.testing.expectEqual(@as(usize, 3), data.collision_allow_records.items.len);
}

test "a failed create with five allow slots leaves no live entity" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();
    const prefix = try data.createEntity();
    const boundary = try data.createEntity();
    const suffix = try data.createEntity();
    try data.setMovementBody(prefix, .{ .velocity = .{ .x = 1, .y = 0 } });
    try data.setMovementBody(boundary, .{ .velocity = .{ .x = 1, .y = 0 } });
    try data.setMovementBody(suffix, .{});
    try std.testing.expectEqual(@as(usize, 2), data.movement_bodies.advancing);

    data.collision_allow_records.clearAndFree(std.testing.allocator);
    try data.collision_allow_records.ensureTotalCapacityPrecise(std.testing.allocator, 5);
    try std.testing.expectEqual(@as(usize, 5), data.collision_allow_records.capacity - data.collision_allow_records.items.len);
    try data.slots.ensureTotalCapacity(std.testing.allocator, data.slots.items.len + 1);
    try data.movement_bodies.ensureCapacity(std.testing.allocator, data.movement_bodies.len() + 1);

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0, .resize_fail_index = 0 });
    data.allocator = failing.allocator();
    const created = try data.createEntity();
    try data.setMovementBody(created, .{ .velocity = .{ .x = 4, .y = 0 } });
    try std.testing.expect(data.movementBodyDenseIndex(created).? < data.movement_bodies.advancing);
    try std.testing.expectError(error.OutOfMemory, data.setWorldLevel(created, 1));
    data.destroyCreatedEntity(created);
    try std.testing.expect(!data.isAlive(created));
    try std.testing.expectEqual(@as(?usize, null), data.movementBodyDenseIndex(created));
    try std.testing.expectEqual(@as(usize, 0), failing.allocations);
    try std.testing.expect(data.isAlive(prefix));
    try std.testing.expect(data.isAlive(boundary));
    try std.testing.expect(data.isAlive(suffix));
}

test "destroying a non-tail movement row allocates nothing once two allow records are reserved" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();
    const first = try data.createEntity();
    const second = try data.createEntity();
    try data.setMovementBody(first, .{ .position = .{ .x = 1, .y = 0 } });
    try data.setMovementBody(second, .{ .position = .{ .x = 2, .y = 0 } });
    try std.testing.expectEqual(@as(usize, 0), data.movementBodyDenseIndex(first).?);
    try std.testing.expectEqual(@as(usize, 1), data.movementBodyDenseIndex(second).?);
    try data.collision_allow_records.ensureTotalCapacity(std.testing.allocator, data.collision_allow_records.items.len + 2);
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0, .resize_fail_index = 0 });
    data.allocator = failing.allocator();
    try std.testing.expect(try data.destroyEntity(first));
    try std.testing.expectEqual(@as(usize, 0), failing.allocations);
    try std.testing.expect(!data.isAlive(first));
    try std.testing.expect(data.isAlive(second));
    try std.testing.expectEqual(@as(usize, 0), data.movementBodyDenseIndex(second).?);
    try std.testing.expectEqual(@as(usize, 2), data.collision_allow_records.items.len);
}

test "faction round-trips through set get ptr and dense slice" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const first = try data.createEntity();
    const second = try data.createEntity();
    const third = try data.createEntity();

    try data.setFaction(first, .neutral);
    try data.setFaction(second, .ally);
    try data.setFaction(third, .hostile);
    try data.setFaction(first, .player);

    try std.testing.expectEqual(@as(?Faction, .player), data.factionConst(first));
    try std.testing.expectEqual(@as(?Faction, .ally), data.factionConst(second));
    try std.testing.expectEqual(@as(?Faction, .hostile), data.factionConst(third));
    try std.testing.expect(data.hasComponents(first, component_masks.faction));
    try std.testing.expect(data.hasComponents(second, component_masks.faction));
    try std.testing.expect(!data.hasComponents(third, component_masks.movement_body));

    try data.setFaction(second, .hostile);
    try std.testing.expectEqual(@as(?Faction, .hostile), data.factionConst(second));

    const rows = data.factions.rows.slice();
    try std.testing.expectEqual(@as(usize, 3), rows.len);
    try std.testing.expectEqual(Faction.player, rows.items(.faction)[0]);
    try std.testing.expectEqual(Faction.hostile, rows.items(.faction)[1]);
    try std.testing.expectEqual(Faction.hostile, rows.items(.faction)[2]);
}

test "faction via EntityTemplate in structural create and mask queries" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const commands = [_]StructuralCommand{
        .{ .create_entity = .{
            .movement_body = testBody(1),
            .faction = .hostile,
        } },
    };
    _ = try data.applyStructuralCommands(&commands);

    const entity = data.movementBodySliceConst().entities[0];
    try std.testing.expect(data.hasComponents(entity, component_masks.faction | component_masks.movement_body));
    try std.testing.expectEqual(@as(?Faction, .hostile), data.factionConst(entity));
}

test "faction store is columnar and compact after removal" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const first = try data.createEntity();
    const second = try data.createEntity();
    const third = try data.createEntity();
    try data.setFaction(first, .player);
    try data.setFaction(second, .ally);
    try data.setFaction(third, .hostile);

    try std.testing.expect(try data.destroyEntity(second));

    const rows = data.factions.rows.slice();
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    for (rows.items(.entity), rows.items(.faction)) |entity, faction| {
        const expected: Faction = if (entity.matches(first.index, first.generation)) .player else .hostile;
        try std.testing.expectEqual(expected, faction);
    }

    // The swap-remove moved `third` into `second`'s old dense slot; resolving
    // it back through its EntitySlot proves removeFactionAt fixed up the
    // slot's faction_index rather than just leaving the dense columns paired.
    try std.testing.expectEqual(@as(?Faction, .hostile), data.factionConst(third));
}

test "faction survives entity destruction and reuse with generational correctness" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const original = try data.createEntity();
    try data.setFaction(original, .hostile);
    try std.testing.expect(try data.destroyEntity(original));

    // Stale ID no longer resolves once the slot's generation advances.
    try std.testing.expectEqual(@as(?Faction, null), data.factionConst(original));

    const reused = try data.createEntity();
    try std.testing.expectEqual(original.index, reused.index);
    try std.testing.expect(reused.generation != original.generation);
    try std.testing.expectEqual(@as(?Faction, null), data.factionConst(reused));

    try data.setFaction(reused, .ally);
    try std.testing.expectEqual(@as(?Faction, .ally), data.factionConst(reused));
    try std.testing.expectEqual(@as(?Faction, null), data.factionConst(original));
}

test "ai perception round-trips through set/get and rejects invalid tunables" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const first = try data.createEntity();
    const second = try data.createEntity();
    try data.setAiPerception(first, .{ .vision_range = 150, .fov_half_angle_radians = 0.4 });
    try data.setAiPerception(second, .{ .vision_range = 300, .fov_half_angle_radians = 0.9 });

    const first_perception = data_test_support.aiPerception(&data, first).?;
    try std.testing.expectEqual(@as(f32, 150), first_perception.vision_range);
    try std.testing.expectEqual(@as(f32, 0.4), first_perception.fov_half_angle_radians);
    try std.testing.expect(!first_perception.target_visible);
    try std.testing.expectEqual(EntityId.invalid, first_perception.nearest_threat);
    try std.testing.expectEqual(std.math.inf(f32), first_perception.nearest_threat_dist);
    try std.testing.expect(data.hasComponents(first, component_masks.ai_perception));

    try std.testing.expectError(error.InvalidAiPerception, data.setAiPerception(first, .{ .vision_range = 0 }));
    try std.testing.expectError(error.InvalidAiPerception, data.setAiPerception(first, .{ .vision_range = max_ai_perception_vision_range + 1 }));
    try std.testing.expectError(error.InvalidAiPerception, data.setAiPerception(first, .{ .fov_half_angle_radians = std.math.nan(f32) }));
    try std.testing.expectError(error.InvalidAiPerception, data.setAiPerception(first, .{ .fov_half_angle_radians = (std.math.pi / 2.0) + 0.1 }));
}

test "ai perception retune through setAiPerception preserves hot sensing state" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const entity = try data.createEntity();
    const threat = try data.createEntity();
    try data.setAiPerception(entity, .{ .vision_range = 200, .fov_half_angle_radians = 0.5 });

    // PerceptionSystem-style write of live hot sensing state through the
    // mutable slice, ahead of a later stat retune.
    const live = data.perceptionSlice();
    const dense_index = live.entities.len - 1;
    live.target_visible[dense_index] = true;
    live.last_seen_x[dense_index] = 10;
    live.last_seen_y[dense_index] = 20;
    live.nearest_threat[dense_index] = threat;
    live.nearest_threat_dist[dense_index] = 33.0;
    live.facing_x[dense_index] = 0;
    live.facing_y[dense_index] = 1;

    // A retune (same entity, new cold tunables) must not wipe the hot state above.
    try data.setAiPerception(entity, .{ .vision_range = 400, .fov_half_angle_radians = 1.0 });

    const after = data_test_support.aiPerception(&data, entity).?;
    try std.testing.expectEqual(@as(f32, 400), after.vision_range);
    try std.testing.expectEqual(@as(f32, 1.0), after.fov_half_angle_radians);
    try std.testing.expectApproxEqAbs(@cos(@as(f32, 1.0)), after.cos_half_fov, 1e-6);
    try std.testing.expect(after.target_visible);
    try std.testing.expectEqual(@as(f32, 10), after.last_seen_x);
    try std.testing.expectEqual(@as(f32, 20), after.last_seen_y);
    try std.testing.expectEqual(threat, after.nearest_threat);
    try std.testing.expectEqual(@as(f32, 33.0), after.nearest_threat_dist);
    try std.testing.expectEqual(@as(f32, 0), after.facing_x);
    try std.testing.expectEqual(@as(f32, 1), after.facing_y);
}

test "ai perception via EntityTemplate in structural create and mask queries" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const commands = [_]StructuralCommand{
        .{ .create_entity = .{
            .movement_body = testBody(1),
            .ai_perception = .{ .vision_range = 320, .fov_half_angle_radians = 0.6 },
        } },
    };
    _ = try data.applyStructuralCommands(&commands);

    const entity = data.movementBodySliceConst().entities[0];
    try std.testing.expect(data.hasComponents(entity, component_masks.ai_perception | component_masks.movement_body));
    try std.testing.expectEqual(@as(f32, 320), data_test_support.aiPerception(&data, entity).?.vision_range);
}

test "structural command commit sets ai_perception without allocating after preflight reserves capacity" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const commands = [_]StructuralCommand{
        .{ .create_entity = .{
            .movement_body = testBody(1),
            .ai_perception = .{ .vision_range = 128, .fov_half_angle_radians = 0.3 },
        } },
    };

    var scratch = StructuralPlanScratch.init(std.testing.allocator);
    defer scratch.deinit();
    _ = try data.preflightStructuralCommands(&commands, &scratch);

    const original_allocator = data.allocator;
    var failing_allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    data.allocator = failing_allocator.allocator();
    defer data.allocator = original_allocator;

    var sink = NullStructuralChangeSink{};
    var preparer = NullStructuralCommitPreparer{};
    const stats = try data.applyStructuralCommandsPrepared(&commands, &scratch, &preparer, &sink);
    try std.testing.expectEqual(@as(usize, 1), stats.created);
    try std.testing.expectEqual(@as(usize, 2), stats.components_set);
    const entity = data.movementBodySliceConst().entities[0];
    try std.testing.expectEqual(@as(f32, 128), data_test_support.aiPerception(&data, entity).?.vision_range);
}

test "ai perception store is columnar and compact after removal" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const first = try data.createEntity();
    const second = try data.createEntity();
    const third = try data.createEntity();
    try data.setAiPerception(first, .{ .vision_range = 100 });
    try data.setAiPerception(second, .{ .vision_range = 200 });
    try data.setAiPerception(third, .{ .vision_range = 300 });

    try std.testing.expect(try data.destroyEntity(second));

    const slice = data.aiPerceptionSliceConst();
    try std.testing.expectEqual(slice.entities.len, slice.vision_range.len);
    try std.testing.expectEqual(@as(usize, 2), slice.entities.len);

    // The swap-remove moved `third` into `second`'s old dense slot; resolving
    // it back through its EntitySlot proves removeAiPerceptionAt fixed up the
    // slot's ai_perception_index rather than just leaving the dense columns paired.
    try std.testing.expectEqual(@as(f32, 300), data_test_support.aiPerception(&data, third).?.vision_range);
}

test "ai perception survives entity destruction and reuse with generational correctness" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const original = try data.createEntity();
    try data.setAiPerception(original, .{ .vision_range = 111 });
    try std.testing.expect(try data.destroyEntity(original));

    try std.testing.expectEqual(@as(?AiPerception, null), data_test_support.aiPerception(&data, original));

    const reused = try data.createEntity();
    try std.testing.expectEqual(original.index, reused.index);
    try std.testing.expect(reused.generation != original.generation);
    try std.testing.expectEqual(@as(?AiPerception, null), data_test_support.aiPerception(&data, reused));

    try data.setAiPerception(reused, .{ .vision_range = 222 });
    try std.testing.expectEqual(@as(f32, 222), data_test_support.aiPerception(&data, reused).?.vision_range);
    try std.testing.expectEqual(@as(?AiPerception, null), data_test_support.aiPerception(&data, original));
}

test "ai memory round-trips through set/get and rejects invalid fields" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const first = try data.createEntity();
    const target = try data.createEntity();
    try data.setAiMemory(first, .{ .last_known_target = target, .last_known_x = 5, .last_known_y = 9, .staleness = 12, .familiarity = 0.4 });

    const stored = data_test_support.aiMemory(&data, first).?;
    try std.testing.expectEqual(target, stored.last_known_target);
    try std.testing.expectEqual(@as(f32, 5), stored.last_known_x);
    try std.testing.expectEqual(@as(f32, 9), stored.last_known_y);
    try std.testing.expectEqual(@as(f32, 12), stored.staleness);
    try std.testing.expectEqual(@as(f32, 0.4), stored.familiarity);
    try std.testing.expect(data.hasComponents(first, component_masks.ai_memory));

    try std.testing.expectError(error.InvalidAiMemory, data.setAiMemory(first, .{ .staleness = -1 }));
    try std.testing.expectError(error.InvalidAiMemory, data.setAiMemory(first, .{ .familiarity = 2 }));
    try std.testing.expectError(error.InvalidAiMemory, data.setAiMemory(first, .{ .ring_next_slot = 4 }));
}

test "ai memory store is columnar and compact after removal" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const first = try data.createEntity();
    const second = try data.createEntity();
    const third = try data.createEntity();
    try data.setAiMemory(first, .{ .staleness = 100 });
    try data.setAiMemory(second, .{ .staleness = 200 });
    try data.setAiMemory(third, .{ .staleness = 300 });

    try std.testing.expect(try data.destroyEntity(second));

    const slice = data.aiMemorySliceConst();
    try std.testing.expectEqual(slice.entities.len, slice.staleness.len);
    try std.testing.expectEqual(@as(usize, 2), slice.entities.len);

    // The swap-remove moved `third` into `second`'s old dense slot; resolving
    // it back through its EntitySlot proves removeAiMemoryAt fixed up the
    // slot's ai_memory_index rather than just leaving the dense columns paired.
    try std.testing.expectEqual(@as(f32, 300), data_test_support.aiMemory(&data, third).?.staleness);
}

test "ai memory survives entity destruction and reuse with generational correctness" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const original = try data.createEntity();
    try data.setAiMemory(original, .{ .staleness = 111 });
    try std.testing.expect(try data.destroyEntity(original));

    try std.testing.expectEqual(@as(?AiMemory, null), data_test_support.aiMemory(&data, original));

    const reused = try data.createEntity();
    try std.testing.expectEqual(original.index, reused.index);
    try std.testing.expect(reused.generation != original.generation);
    try std.testing.expectEqual(@as(?AiMemory, null), data_test_support.aiMemory(&data, reused));

    try data.setAiMemory(reused, .{ .staleness = 222 });
    try std.testing.expectEqual(@as(f32, 222), data_test_support.aiMemory(&data, reused).?.staleness);
    try std.testing.expectEqual(@as(?AiMemory, null), data_test_support.aiMemory(&data, original));
}

test "destructible round-trips through set/get and clears on destroy" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const first = try data.createEntity();
    try data.setDestructible(first, .{ .hit_points = 3, .destroy_on_interact = false });
    try std.testing.expect(data.hasComponents(first, component_masks.destructible));
    try std.testing.expectEqual(@as(u8, 3), data.destructibleConst(first).?.hit_points);
    try std.testing.expect(!data.destructibleConst(first).?.destroy_on_interact);

    try data.setDestructible(first, .{ .hit_points = 1 });
    try std.testing.expectEqual(@as(u8, 1), data.destructibleConst(first).?.hit_points);
    try std.testing.expect(data.destructibleConst(first).?.destroy_on_interact);

    try std.testing.expect(try data.destroyEntity(first));
    try std.testing.expectEqual(@as(?Destructible, null), data.destructibleConst(first));
}

test "destructible store is columnar and compact after removal" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const first = try data.createEntity();
    const second = try data.createEntity();
    const third = try data.createEntity();
    try data.setDestructible(first, .{ .hit_points = 1 });
    try data.setDestructible(second, .{ .hit_points = 2 });
    try data.setDestructible(third, .{ .hit_points = 3 });

    try std.testing.expect(try data.destroyEntity(second));

    const slice = data.destructibleSliceConst();
    try std.testing.expectEqual(slice.entities.len, slice.hit_points.len);
    try std.testing.expectEqual(@as(usize, 2), slice.entities.len);

    // The swap-remove moved `third` into `second`'s old dense slot; resolving
    // it back through its EntitySlot proves removeDestructibleAt fixed up the
    // slot's destructible_index rather than just leaving the dense columns paired.
    try std.testing.expectEqual(@as(u8, 3), data.destructibleConst(third).?.hit_points);
    try std.testing.expectEqual(@as(?usize, null), destructibleDenseIndex(&data, second));
    try std.testing.expect(destructibleDenseIndex(&data, third) != null);
}

test "ai affect round-trips through set/get, retunes cold-only, and rejects invalid fields" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const first = try data.createEntity();
    try data.setAiAffect(first, .{ .baseline_fear = 0.2, .decay_rate_fear = 0.1, .threshold_fear = 0.5 });

    const stored = data_test_support.aiAffect(&data, first).?;
    try std.testing.expectEqual(@as(f32, 0.2), stored.baseline_fear);
    try std.testing.expectEqual(@as(f32, 0.1), stored.decay_rate_fear);
    try std.testing.expectEqual(@as(f32, 0.5), stored.threshold_fear);
    try std.testing.expect(data.hasComponents(first, component_masks.ai_affect));

    // A retune upsert only overwrites cold tunables, mirroring aiPerception's set().
    var live = data.aiAffectSlice();
    const dense = data.aiAffectDenseIndex(first).?;
    live.fear[dense] = 0.9;
    try data.setAiAffect(first, .{ .baseline_fear = 0.7 });
    try std.testing.expectEqual(@as(f32, 0.7), data_test_support.aiAffect(&data, first).?.baseline_fear);
    try std.testing.expectEqual(@as(f32, 0.9), data_test_support.aiAffect(&data, first).?.fear);

    try std.testing.expectError(error.InvalidAiAffect, data.setAiAffect(first, .{ .baseline_fear = -1 }));
    try std.testing.expectError(error.InvalidAiAffect, data.setAiAffect(first, .{ .decay_rate_fear = 0 }));
    try std.testing.expectError(error.InvalidAiAffect, data.setAiAffect(first, .{ .threshold_fear = 2 }));
}

test "ai affect store is columnar and compact after removal" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const first = try data.createEntity();
    const second = try data.createEntity();
    const third = try data.createEntity();
    try data.setAiAffect(first, .{ .baseline_fear = 0.1 });
    try data.setAiAffect(second, .{ .baseline_fear = 0.2 });
    try data.setAiAffect(third, .{ .baseline_fear = 0.3 });

    try std.testing.expect(try data.destroyEntity(second));

    const slice = data.aiAffectSliceConst();
    try std.testing.expectEqual(slice.entities.len, slice.baseline_fear.len);
    try std.testing.expectEqual(@as(usize, 2), slice.entities.len);

    // The swap-remove moved `third` into `second`'s old dense slot; resolving
    // it back through its EntitySlot proves removeAiAffectAt fixed up the
    // slot's ai_affect_index rather than just leaving the dense columns paired.
    try std.testing.expectEqual(@as(f32, 0.3), data_test_support.aiAffect(&data, third).?.baseline_fear);
}

test "ai affect survives entity destruction and reuse with generational correctness" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();

    const original = try data.createEntity();
    try data.setAiAffect(original, .{ .baseline_fear = 0.4 });
    try std.testing.expect(try data.destroyEntity(original));

    try std.testing.expectEqual(@as(?AiAffect, null), data_test_support.aiAffect(&data, original));

    const reused = try data.createEntity();
    try std.testing.expectEqual(original.index, reused.index);
    try std.testing.expect(reused.generation != original.generation);
    try std.testing.expectEqual(@as(?AiAffect, null), data_test_support.aiAffect(&data, reused));

    try data.setAiAffect(reused, .{ .baseline_fear = 0.6 });
    try std.testing.expectEqual(@as(f32, 0.6), data_test_support.aiAffect(&data, reused).?.baseline_fear);
    try std.testing.expectEqual(@as(?AiAffect, null), data_test_support.aiAffect(&data, original));
}

test "swap-remove of the first of two movement-plus-ai rows leaves the survivor ai_row at 0" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();
    const first = try data.createEntity();
    const survivor = try data.createEntity();
    try data.setMovementBody(first, .{ .position = .{ .x = 1, .y = 1 } });
    try data.setAiAgent(first, .{});
    try data.setMovementBody(survivor, .{ .position = .{ .x = 2, .y = 2 } });
    try data.setAiAgent(survivor, .{});
    const survivor_movement = data.movementBodyDenseIndex(survivor).?;
    try std.testing.expectEqual(@as(u32, 1), data.movement_bodies.aiRowAt(survivor_movement));
    try std.testing.expect(try data.destroyEntity(first));
    try std.testing.expectEqual(@as(u32, 0), data.movement_bodies.aiRowAt(data.movementBodyDenseIndex(survivor).?));
}

test "setMovementBody then setCollisionBounds then setSimulationTier dormant leaves the bounds tier dormant" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();
    const entity = try data.createEntity();
    try data.setMovementBody(entity, .{ .position = .{ .x = 1, .y = 1 } });
    try data.setCollisionBounds(entity, .{ .size = .{ .x = 4, .y = 4 } });
    try data.setSimulationTier(entity, .dormant);
    try std.testing.expectEqual(SimulationTier.dormant, data.collisionBoundsSliceConst().tier[0]);
}

fn testBody(base: f32) MovementBody {
    return .{
        .position = .{ .x = base, .y = base + 10 },
        .previous_position = .{ .x = base + 20, .y = base + 30 },
        .position_z = @as(i32, @intFromFloat(base)) - 2,
        .velocity = .{ .x = base + 40, .y = base + 50 },
        .speed = base + 60,
    };
}

test "think order notes the key when a metadata retarget fails" {
    var data = DataSystem.init(std.testing.allocator);
    defer data.deinit();
    const id = try data.createEntity();
    try data.setMovementBody(id, .{ .position = .{ .x = 0, .y = 0 }, .previous_position = .{ .x = 0, .y = 0 } });
    try data.setAiAgent(id, .{});
    try data.setPrimitiveVisual(id, testVisual());
    try data.setSimulationMetadata(id, .{ .tier = .cognition, .chunk = .{ .x = 0, .y = 0 }, .stagger_phase = 0 });
    data.think_key_dirty.clearRetainingCapacity();
    data.bumpThinkKeyEpoch();
    const next = EntitySimulationMetadata{
        .tier = .locomotion,
        .chunk = .{ .x = 4, .y = 4 },
        .stagger_phase = 0,
    };
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const saved = data.allocator;
    data.allocator = failing.allocator();
    try std.testing.expectError(error.OutOfMemory, data.setSimulationMetadata(id, next));
    data.allocator = saved;
    try data.setSimulationMetadata(id, next);
    try std.testing.expectEqual(@as(usize, 1), data.think_key_dirty.items.len);
    try std.testing.expect(data.think_key_dirty.items[0].eql(id));
}

fn testVisual() PrimitiveVisual {
    return testVisualWithSize(32);
}

fn testVisualWithSize(size: f32) PrimitiveVisual {
    return .{
        .size = .{ .x = size, .y = size },
        .color = .{ .r = 1, .g = 1, .b = 1, .a = 1 },
        .marker_color = .{ .r = 0, .g = 0, .b = 0, .a = 1 },
        .marker_length = 12,
        .marker_depth = 6,
        .marker_margin = 4,
    };
}

fn testSteeringAgent(base: f32) SteeringAgent {
    return .{
        .agent_radius = base + 12,
        .waypoint_tolerance = base + 4,
        .avoidance_radius = base + 48,
        .avoidance_weight = base + 1,
        .max_neighbor_samples = @intFromFloat(base + 8),
        .stuck_step_threshold = @intFromFloat(base + 12),
        .replan_cooldown_steps = @intFromFloat(base + 16),
        .unavailable_backoff_steps = @intFromFloat(base + 32),
    };
}

fn testBounds(base: f32) CollisionBounds {
    return .{
        .offset = .{ .x = base, .y = base + 1 },
        .size = .{ .x = base, .y = base + 2 },
    };
}

fn testResponse(mode: CollisionResponseMode, mobility: CollisionResponseMobility, restitution: f32) CollisionResponse {
    return .{
        .mode = mode,
        .mobility = mobility,
        .restitution = restitution,
    };
}
