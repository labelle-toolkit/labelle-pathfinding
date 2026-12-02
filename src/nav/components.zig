// Pathfinder ECS components
//
// These component types are owned by the pathfinder library and re-exported
// by the game's component files.

/// A navigation graph node. The entity's Position determines the node's
/// world coordinates; `node_id` is assigned at runtime by the pathfinder.
pub const MovementNode = struct {
    pub const save_policy: @import("labelle-core").SavePolicy = .saveable;
    pub const skip_fields = .{"node_id"};
    pub const entity_ref_fields = .{};

    node_id: u32 = 0,
};

/// Marker: this MovementNode is a stair connection point.
/// When present, the pathfinder connects this node horizontally (same Y axis)
/// to other stair nodes, enabling cross-axis navigation.
pub const MovementStair = struct {
    pub const save_policy: @import("labelle-core").SavePolicy = .marker;

    _marker: u8 = 0,
};

/// An authored edge from this MovementNode to the node at its world
/// position + (`dx`, `dy`), for connections the axis auto-connect can't
/// express: a diagonal flight of steps, a ramp. The pathfinder resolves the
/// target when it builds the graph (the nearest node within
/// `controller.LINK_TOLERANCE` px) and logs a warning when there is none.
/// The link is two-way, costs its straight-line length, and is walked as a
/// straight leg.
///
/// Read only when the graph builds, which happens whenever the set of
/// MovementNodes changes: author it with the node, not afterwards.
pub const MovementLink = struct {
    pub const save_policy: @import("labelle-core").SavePolicy = .saveable;

    dx: f32 = 0,
    dy: f32 = 0,
};

/// Tracks the nearest navigation graph node for this entity.
/// Auto-assigned by the pathfinder during init to entities that have this component.
pub const ClosestMovementNode = struct {
    pub const save_policy: @import("labelle-core").SavePolicy = .transient;

    /// Input identity captured by preparation. Revision zero is unpublished;
    /// entity generation zero remains valid for ECSs whose first generation is 0.
    pub const Stamp = struct {
        world_revision: u64 = 0,
        entity_id: u64 = 0,
        entity_generation: u64 = 0,
        position_revision: u64 = 0,
        position_slot: u32 = @import("std").math.maxInt(u32),
        graph_revision: u64 = 0,

        pub fn valid(self: Stamp) bool {
            return self.world_revision != 0 and self.position_revision != 0 and self.graph_revision != 0;
        }

        pub fn eql(a: Stamp, b: Stamp) bool {
            return a.world_revision == b.world_revision and a.entity_id == b.entity_id and a.entity_generation == b.entity_generation and
                a.position_revision == b.position_revision and a.position_slot == b.position_slot and a.graph_revision == b.graph_revision;
        }
    };
    pub const Status = enum { pending, ready, off_graph };
    pub const Invalidation = enum { none, position, ancestor, parent, graph, world };
    /// Conservative nearest-node certificate, created only by full preparation.
    /// It stays centred at the original sample even across repeated reuse.
    pub const ReuseRegion = struct {
        x: f32 = 0,
        y: f32 = 0,
        radius: f64 = 0,
        min_y: f64 = 0,
        max_y: f64 = 0,
    };
    pub const Resolution = struct { node_entity: u64, node_id: u32, distance: f32, reuse: ReuseRegion = .{} };

    node_entity: u64 = 0,
    node_id: u32 = 0,
    distance: f32 = 0.0,
    reuse: ReuseRegion = .{},
    status: Status = .pending,
    stamp: Stamp = .{},
    invalidation: Invalidation = .none,
    /// Identifies the retained node data even after an off-graph publication.
    last_ready_stamp: Stamp = .{},

    /// Retain the last resolution for debugging; never use it while pending.
    pub fn invalidate(self: *ClosestMovementNode, reason: Invalidation) void {
        self.status = .pending;
        self.invalidation = reason;
    }

    pub fn current(self: ClosestMovementNode, inputs: Stamp) bool {
        return self.status != .pending and inputs.valid() and self.stamp.eql(inputs);
    }

    pub fn ready(self: ClosestMovementNode, inputs: Stamp) bool {
        return self.status == .ready and self.current(inputs);
    }

    /// Publication barrier primitive. The caller must validate node identity,
    /// liveness and graph registration before supplying a non-null resolution.
    /// Reject obsolete results without overwriting a newer published record.
    pub fn publish(self: *ClosestMovementNode, snapshot: Stamp, current_inputs: Stamp, resolution: ?Resolution) bool {
        if (!snapshot.valid() or !snapshot.eql(current_inputs)) return false;
        if (resolution) |r| {
            if (!@import("std").math.isFinite(r.distance) or r.distance < 0) return false;
            self.node_entity = r.node_entity;
            self.node_id = r.node_id;
            self.distance = r.distance;
            self.reuse = r.reuse;
            self.last_ready_stamp = snapshot;
        }
        self.stamp = snapshot;
        self.status = if (resolution != null) .ready else .off_graph;
        self.invalidation = .none;
        return true;
    }
};

/// Per-entity walk speed in px/s, read by BOTH the graph walker and
/// `moveTo` direct walks. Attach it from game prefabs (worker.jsonc,
/// bandit.jsonc); entities without it walk at the plugin default
/// (`controller.DEFAULT_SPEED`).
///
/// Saveable on purpose: saved entities rehydrate their components from
/// the save file (not from prefab respawn), so a `.transient` policy
/// would silently reset every loaded entity to the default speed.
pub const MovementSpeed = struct {
    pub const save_policy: @import("labelle-core").SavePolicy = .saveable;

    speed: f32 = 200.0,
};

/// The persisted walk order — one per walking entity. Attached by
/// `Controller.navigate` / `Controller.moveTo`, removed when the walk
/// settles (arrival, failure, cancel, entity death).
///
/// Saveable so a mid-walk save resumes on load: `Controller.advance`
/// sweeps entities that carry `Navigating` but aren't tracked by the
/// live pathfinder (the tracker state is `.transient`) and re-issues
/// the walk from the entity's loaded position. Targets are world-space
/// positions, not entity refs, so no `entity_ref_fields` remapping is
/// needed across save/load.
pub const Navigating = struct {
    pub const save_policy: @import("labelle-core").SavePolicy = .saveable;

    target_x: f32 = 0,
    target_y: f32 = 0,
    mode: Mode = .graph,

    pub const Mode = enum {
        /// Route through the movement-node graph (Floyd-Warshall).
        graph,
        /// Straight-line walk to the target — off-graph moves (ship
        /// boundary hops, wander steps). No routing, just kinematics.
        direct,
        /// Route through the weighted navigation grid.
        grid,
    };
};

pub const NavGrid = struct {
    pub const save_policy: @import("labelle-core").SavePolicy = .saveable;
    cell: f32 = 16,
    origin_x: f32 = 0,
    origin_y: f32 = 0,
    cols: u32 = 0,
    rows: u32 = 0,
    default_cost: u8 = 10,
    agent_radius: f32 = 0,
};

pub const NavObstacle = struct {
    pub const save_policy: @import("labelle-core").SavePolicy = .saveable;
    width: f32 = 0,
    height: f32 = 0,
    offset_x: f32 = 0,
    offset_y: f32 = 0,
};

pub const NavCost = struct {
    pub const save_policy: @import("labelle-core").SavePolicy = .saveable;
    width: f32 = 0,
    height: f32 = 0,
    offset_x: f32 = 0,
    offset_y: f32 = 0,
    cost: u8 = 10,
};

// (v4.0.0) The `MovementTargetWith` / `NavigationIntentWith` component
// factories are gone: the request-packet pattern they served moved into
// the plugin as `Navigating` + the `navigate`/`moveTo` commands, and the
// game-specific `action` payload they carried was dropped — arrival
// context lives in the caller's own state machine, announced via the
// `pathfinder__arrived` event.
