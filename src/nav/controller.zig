// Plugin-exported Controller for the pathfinder.
//
// Per RFC-plugin-controllers §1/§2: the plugin's root module exports a
// `pub const Controller = struct { setup, deinit, ... }` so the assembler
// auto-wires `setup` on scene-load and `deinit` on scene-unload, and
// re-exports the API to game scripts as `pathfinder.Controller.*`.
//
// This supersedes the game-side `scripts/playing/01_pathfinder_bridge.zig`
// bridge that used to re-derive the library's mutator API in ~580 lines.
//
// State storage (RFC §6, primary pattern): the Controller owns a singleton
// ECS component `ControllerState` whose `state_ptr` field (a `usize`
// holding a type-erased pointer) references a heap-allocated `State`
// holding the graph, node→entity map, and pending-entities ring.
// `setup` creates the singleton entity + state; `deinit` frees both.
// Every public method looks up the singleton via the active world's
// ECS backend — no module-level `var`.
//
// Scope — what lives here vs. the caller (v4, the consolidation):
//   Plugin (here):   graph build, node registration, per-frame tick,
//                    BOTH walkers (graph + `moveTo` straight-line),
//                    arrival/failure settling announced as
//                    `pathfinder__*` game events, the persisted
//                    `Navigating` order + its load-rehydration, CMN
//                    maintenance, and the query surface (reachable /
//                    walkDistance / isNavigating / distance).
//   Game:            a thin pause-gated driver that calls `advance`
//                    (the plugin can't read the game's pause component
//                    across the module boundary), hooks subscribing to
//                    the settle events for domain reactions (FSM
//                    transitions), and "can't move right now" rules —
//                    a fight/stun marker site must `cancel` the walk
//                    (the walker is domain-blind by design).

const std = @import("std");
const engine_mod = @import("engine.zig");
const components = @import("components.zig");
const types = @import("types.zig");
const movement_path = @import("movement_path.zig");
const grid_mod = @import("grid.zig");
const grid_algo = @import("../grid_astar.zig");

const MovementNode = components.MovementNode;
const MovementStair = components.MovementStair;
const MovementLink = components.MovementLink;
const ClosestMovementNode = components.ClosestMovementNode;
const Navigating = components.Navigating;
const MovementSpeed = components.MovementSpeed;

const NodeId = types.NodeId;
const Position = types.Position;

const log = std.log.scoped(.pathfinder_controller);

/// Hardcoded Game ID width. The flying-platform game uses u64 entity
/// handles (`@intCast`ed from the zig-ecs backend's Entity). Keeping
/// this as a constant inside the plugin avoids plumbing the game type
/// through every signature — callers always pass `game: anytype` and
/// the Controller casts to/from u64 at the boundary.
const GameId = u64;

const Pf = engine_mod.PathfinderWith(GameId, struct {});

/// Initial capacity for the pending-navigation ring. NOT a hard cap —
/// the ring is a growable `ArrayList`, so a 1000-worker colony
/// with hundreds of simultaneous in-flight navigations grows past this
/// rather than deferring (the old fixed `[32]` array silently throttled
/// navigation to 32 concurrent paths, the rest bouncing on a "ring full"
/// deferral every tick). Sized to a typical mid-colony's
/// concurrent-navigation count so steady state never reallocs.
const PENDING_INITIAL_CAPACITY: usize = 64;
/// Walk speed for entities without a `MovementSpeed` component, px/s.
pub const DEFAULT_SPEED: f32 = 200.0;
/// Arrival radius for `moveTo` direct walks, px. Matches the game-side
/// walker this replaced (flying-platform's `03_worker_movement`
/// `arrival_radius`) so straight-line arrival feel is unchanged. The
/// graph walker keeps its own tighter `ARRIVAL_THRESHOLD` (2 px,
/// `engine.zig`) — waypoints need precision, destinations need feel.
pub const DIRECT_ARRIVAL_RADIUS: f32 = 5.0;
/// Cap on **vertical** edge length — the climb between two stair
/// nodes on adjacent floors (same-X axis, different Y).
const MAX_VERTICAL_DISTANCE: f32 = 200.0;
/// Cap on **horizontal** edge length — corridor walking between
/// nodes on a single floor (same-Y axis, different X).
///
/// Tuned to half a slot width (78 px against `SLOT_WIDTH = 156`) so
/// a node connects to:
/// * Its in-room siblings (53-px stride) — well under the cap.
/// * The leftmost / rightmost node of an immediately adjacent room
///   (~50 px gap across the room boundary) — also under.
/// And does NOT connect across:
/// * A skipped cell (≥206-px gap from one room's right edge to the
///   next room's left edge across one missing cell). Was `300.0`
///   previously, which silently bridged corridor segments over
///   construction-site cells — workers visibly walked "over"
///   in-progress rooms. See FP issue #360.
const MAX_HORIZONTAL_DISTANCE: f32 = 78.0;

/// How far (px) a `MovementLink` target may sit from an actual node and
/// still resolve to it — authored offsets are hand-measured from art.
pub const LINK_TOLERANCE: f32 = 4.0;
/// How close a node must be to a remembered waypoint to resume from it
/// after a rebuild (#60), px. Waypoints are node positions, so only a
/// node that moved or went away misses.
const RESUME_TOLERANCE: f32 = 1.0;

/// Maximum distance (px) between an entity's world position and a
/// movement node before `findNearestNodeInState` treats the entity
/// as off-graph (returns null). Without this, an entity placed
/// arbitrarily far from any walkable node would still snap to the
/// closest one and appear "on the graph" to `distance` /
/// `navigate` — so `pathfinder.Controller.distance` would say a
/// storage floating in mid-air 300 px from the nearest room is
/// reachable, and a navigate-to call would route through that
/// node and then visually walk the entity across empty space.
///
/// 100 px is about two-thirds of a room slot (`SLOT_WIDTH = 156`),
/// comfortably bigger than any observed in-room
/// "node-to-far-corner" distance — legitimate in-room entities
/// still snap. Anything farther is almost certainly a scene-layout
/// bug or an off-graph entity (ship, dangling item) that callers
/// should treat with off-graph helpers, not the snap-and-route
/// happy path.
pub const MAX_NODE_SNAP_DISTANCE: f32 = 100.0;

/// Linear (not squared) distance a cached entity position may drift
/// in the plane before `findNearestNodeForEntity` re-scans. The
/// squared value `CACHE_POS_THRESHOLD_SQ` below is what the hot-path
/// comparison uses — kept as a separate constant so the source of
/// truth stays in physical units.
///
/// 15 px ≈ half the minimum observed node spacing in the current
/// scene, which is a conservative upper bound on "close enough that
/// the cached node can't have been unseated by a sibling on the same
/// floor". Workers move at `DEFAULT_SPEED = 200 px/s` so a cache
/// entry lives for ≈ 75 ms of walking — multiple scheduler ticks'
/// worth of `distance()` calls coalesce into one real scan.
pub const CACHE_POS_THRESHOLD: f32 = 15.0;
const CACHE_POS_THRESHOLD_SQ: f32 = CACHE_POS_THRESHOLD * CACHE_POS_THRESHOLD;

/// Canonical Y-filter tolerance — the same 5-px slack
/// `findNearestNodeInState`'s "at or below" test uses. Kept as a
/// single source of truth so the scan predicate and the cache
/// validity check can't silently drift.
pub const Y_FILTER_EPS: f32 = 5.0;

/// Entry in `State.nearest_node_cache`. Stores both the entity
/// position the winner was resolved at (for in-plane drift check)
/// and the cached node's Y (for an exact re-application of the
/// Y-filter at lookup time — without it, the cache would go stale
/// silently when the entity drifts near a floor boundary). Exposed
/// as `pub` so the freshness-threshold test in
/// `tests/controller_cache_test.zig` can construct synthetic
/// entries — there's no in-tree production consumer outside this
/// file.
pub const CachedNearest = struct {
    node_id: NodeId,
    cached_x: f32,
    cached_y: f32,
    cached_node_y: f32,
};

/// One in-flight `moveTo` straight-line walk (see `State.direct_moves`).
pub const DirectMove = struct {
    target: Position,
    speed: f32,
};

/// Why a walk ended without arriving — the payload of the
/// `pathfinder__navigation_failed` event. Mirrors the reject/defer
/// `Reason`s a caller can also see synchronously from `navigate`, plus
/// the async-only `path_invalidated` (graph changed mid-walk, reroute
/// failed).
pub const FailReason = enum {
    path_invalidated,
    no_path,
    no_nearby_node,
    navigate_error,
};

pub const ArrivalDestination = union(enum) {
    graph: struct { node_entity: u64, x: f32, y: f32 },
    direct: struct { x: f32, y: f32 },
    grid: struct { col: u32, row: u32, x: f32, y: f32 },
};

/// Singleton ECS component attaching the Controller's runtime state to
/// a world entity. `state_ptr` is a `usize` holding a type-erased
/// pointer so the component doesn't pull game types into its shape;
/// the Controller owns the only cast.
///
/// Marked `.transient` — the state is rebuilt on every scene load by
/// `setup`, never persisted to save files.
pub const ControllerState = struct {
    pub const save_policy: @import("labelle-core").SavePolicy = .transient;

    state_ptr: usize = 0,
};

pub const PreparationStats = struct {
    discovered: usize = 0,
    domain_discovered: usize = 0,
    pending: usize = 0,
    selected: usize = 0,
    nearest_searches: usize = 0,
    reused_endpoints: usize = 0,
    worker_executed: bool = false,
    published: usize = 0,
    off_graph: usize = 0,
    discarded: usize = 0,
    graph_ready: bool = false,
};

const GraphInput = struct {
    position: Position,
    stair: bool,
    link: ?MovementLink,
};
const SearchNode = struct { id: NodeId, entity: u64, position: Position };
const EndpointSnapshot = struct {
    search: bool = true,
    entity: u64,
    stamp: ClosestMovementNode.Stamp,
    position: Position,
    resolution: ?ClosestMovementNode.Resolution = null,
};
// Identity only: never used for selection order. A fresh controller lifetime
// cannot accept publication metadata from an old world, even at the same address.
// Controller lifetimes are created/destroyed on the simulation thread. Future
// preparation workers consume snapshots; they must not construct controller state.
// Keep the full u64 identity range without requiring unsupported wasm32 atomics.
var next_preparation_world: u64 = 0;
fn newPreparationWorld() u64 {
    if (next_preparation_world == std.math.maxInt(u64)) @panic("preparation world identity exhausted");
    next_preparation_world += 1;
    return next_preparation_world;
}

/// Heap-allocated runtime state. Not exported directly — callers reach
/// it through the Controller's methods, which look up the singleton
/// `ControllerState` component and cast `state_ptr` back to `*State`.
pub const State = struct {
    pf: Pf,
    preparation_world: u64,
    preparation_enabled: bool = false,
    preparation_worker: bool = false,
    search_nodes: std.ArrayList(SearchNode) = .empty,
    search_epoch: u64 = 0,
    domain_revision: ?u64 = null,
    domain_graph_epoch: u64 = 0,
    domain_watches_ready: bool = false,
    graph_dependency_revision: ?u64 = null,
    preparation_in_flight: bool = false,
    preparation_stats: PreparationStats = .{},
    preparation_batch: @import("preparation_batch.zig").PreparationBatch = .{},
    preparation_snapshots: std.ArrayList(EndpointSnapshot) = .empty,
    graph_inputs: std.AutoHashMapUnmanaged(u32, GraphInput) = .empty,
    registered_entities: std.ArrayList(?u64) = .empty,
    allocator: std.mem.Allocator,
    /// Node-ID → entity lookup. Iteration order is deterministic
    /// (insertion order) so simulation replay is stable.
    node_entities: std.AutoArrayHashMapUnmanaged(u32, u64),
    /// Per-entity cache of `findNearestNode` results — #271's
    /// interim fix, upgraded in #271 to also cover moving entities.
    /// Populated lazily on first lookup via `findNearestNodeForEntity`;
    /// cleared on `rebuildGraph`. Turns the per-call O(N) scan over
    /// movement nodes into a constant-time lookup once the scheduler
    /// tick counts (W × S × distance queries) push past the low
    /// hundreds — see #271 for the scaling numbers.
    ///
    /// **Validity**: each entry stores the entity position at the
    /// time of cache population. A subsequent lookup returns the
    /// cached node iff the entity has moved less than
    /// `CACHE_POS_THRESHOLD` in-plane and less than `Y_FILTER_EPS`
    /// vertically. Beyond those bounds we re-scan (a floor change or
    /// enough lateral drift to potentially flip the nearest-node
    /// winner) and replace the entry. This keeps the cache correct
    /// for moving workers while still giving the scheduler cheap
    /// per-worker lookups across a tick's worth of `distance()`
    /// calls. Stationary entities (workstations, storage slots)
    /// trivially stay within the thresholds forever, so the original
    /// "lifetime cache for stationary targets" property is preserved.
    nearest_node_cache: std.AutoHashMap(u64, CachedNearest),
    /// Entities whose navigation the Controller tracks for arrival.
    /// Growable (not a fixed ring) so navigation throughput isn't capped
    /// — at 1000 workers hundreds can be in-flight at once. `addPending`
    /// appends, `removePending` / `processArrivals` swap-remove by index,
    /// `pendingEntities()` borrows `.items`.
    pending_entities: std.ArrayList(u64) = .empty,
    /// Persistent scratch for `pruneNearestNodeCache`'s two-pass
    /// dead-key collect. Cleared (not freed) each tick so the
    /// per-tick prune sweep is zero-alloc in steady state. Holds the
    /// `nearest_node_cache` keys whose entity no longer exists before
    /// they're removed from the map. See `pruneNearestNodeCache`.
    cache_prune_scratch: std.ArrayList(u64) = .empty,
    /// False until the first successful buildGraph. Stays false across
    /// the initial scene (e.g. `loading`) where no MovementNode
    /// entities exist; `advance` lazily builds once nodes appear.
    nodes_registered: bool = false,
    graph_rebuild_pending: bool = false,

    /// In-flight `moveTo` straight-line walks, keyed by entity. Kept
    /// OUT of the underlying pathfinder (these walks never touch the
    /// graph) and deliberately NOT cleared by `reset` — a graph
    /// rebuild doesn't invalidate a straight-line walk. Dead entities
    /// are pruned by the per-tick existence check in
    /// `advanceDirectMoves`.
    direct_moves: std.AutoArrayHashMapUnmanaged(u64, DirectMove) = .empty,
    grid: ?grid_mod.Grid = null,
    grid_dirty: std.AutoHashMapUnmanaged(u64, void) = .empty,
    grid_dirty_batch: std.AutoHashMapUnmanaged(u64, void) = .empty,
    grid_walks: std.AutoArrayHashMapUnmanaged(u64, grid_mod.Walk) = .empty,
    grid_epoch: u64 = 0,
    grid_rebuild_pending: bool = false,
    grid_config_invalid: bool = false,
    grid_flushing: bool = false,

    /// Where each graph walker was heading (its current waypoint) when
    /// a rebuild dropped its route, so the re-issue right after resumes
    /// that segment (#60). Filled by `snapshotSegments`, consumed and
    /// cleared by the next `rehydrateNavigating`; NOT cleared by `reset`,
    /// which runs in between, nor by a second rebuild before it.
    resume_at: std.AutoHashMapUnmanaged(u64, Position) = .empty,

    /// Last graph epoch at which the CMN sweep ran — drives the
    /// epoch-change invalidation of `ClosestMovementNode` components
    /// (moved in from the game-side dispatch in v4).
    last_cmn_epoch: u64 = 0,

    /// Monotonic counter incremented every time the graph is
    /// (re)built — i.e. whenever the set of registered nodes
    /// changes. Game-side scripts consume this to detect when
    /// cached node assignments (e.g. `ClosestMovementNode` on
    /// storages, items, workers) need re-resolution after newly-
    /// built ladders/stairs added nodes the cached value couldn't
    /// have known about. See `Controller.graphEpoch`.
    graph_epoch: u64 = 0,

    pub fn init(allocator: std.mem.Allocator) State {
        var pending: std.ArrayList(u64) = .empty;
        // Best-effort preallocation — a failure here just means the first
        // few appends grow it lazily, never a correctness issue.
        pending.ensureTotalCapacity(allocator, PENDING_INITIAL_CAPACITY) catch {};
        return .{
            .preparation_world = newPreparationWorld(),
            .pf = Pf.init(allocator, .{
                .max_vertical_distance = MAX_VERTICAL_DISTANCE,
                .max_horizontal_distance = MAX_HORIZONTAL_DISTANCE,
            }),
            .allocator = allocator,
            .node_entities = .empty,
            .nearest_node_cache = std.AutoHashMap(u64, CachedNearest).init(allocator),
            .pending_entities = pending,
        };
    }

    pub fn deinit(self: *State) void {
        if (self.grid) |*grid| grid.deinit(self.allocator);
        for (self.grid_walks.values()) |walk| self.allocator.free(walk.points);
        self.grid_walks.deinit(self.allocator);
        self.grid_dirty.deinit(self.allocator);
        self.grid_dirty_batch.deinit(self.allocator);
        self.preparation_batch.deinit(self.allocator);
        self.preparation_snapshots.deinit(self.allocator);
        self.search_nodes.deinit(self.allocator);
        self.graph_inputs.deinit(self.allocator);
        self.registered_entities.deinit(self.allocator);
        self.nearest_node_cache.deinit();
        self.node_entities.deinit(self.allocator);
        self.pending_entities.deinit(self.allocator);
        self.cache_prune_scratch.deinit(self.allocator);
        self.direct_moves.deinit(self.allocator);
        self.resume_at.deinit(self.allocator);
        self.pf.deinit();
    }

    fn cancelGrid(self: *State, id: u64) void {
        if (self.grid_walks.fetchSwapRemove(id)) |entry| self.allocator.free(entry.value.points);
    }

    fn reset(self: *State, allocator: std.mem.Allocator) void {
        self.graph_inputs.clearRetainingCapacity();
        self.registered_entities.clearRetainingCapacity();
        self.pf.deinit();
        self.node_entities.deinit(self.allocator);
        self.nearest_node_cache.deinit();
        self.pf = Pf.init(allocator, .{
            .max_vertical_distance = MAX_VERTICAL_DISTANCE,
            .max_horizontal_distance = MAX_HORIZONTAL_DISTANCE,
        });
        self.node_entities = .empty;
        self.nearest_node_cache = std.AutoHashMap(u64, CachedNearest).init(allocator);
        self.pending_entities.clearRetainingCapacity();
        self.cache_prune_scratch.clearRetainingCapacity();
        self.nodes_registered = false;
    }

    /// Returns `true` on success, `false` only on allocation failure
    /// (the ring grows, so it never "fills"). `navigate` checks the
    /// return value and surfaces a `.deferred` result — a silent drop
    /// would leave the entity moving in the underlying pathfinder
    /// without the Controller tracking it, and `processArrivals` would
    /// never fire the arrival signal.
    ///
    /// De-dupes against existing pending entries. `pf.navigate` already
    /// cancels any in-flight route for the same entity when re-entered,
    /// so the ring should hold each entity at most once. Without this
    /// check, scripts that replace a `NavigationIntent` (e.g. 07's
    /// `navigateToEntity`) would add a second entry for the same
    /// entity, and one of the two would leak forever (processArrivals
    /// only drops one per settle). The scan is O(pending) — acceptable
    /// because `navigate` removes the entity from the ring before
    /// re-adding, so this is a belt-and-suspenders pass over a list
    /// that's already deduped by construction.
    fn addPending(self: *State, entity_id: u64) bool {
        for (self.pending_entities.items) |existing| {
            if (existing == entity_id) return true;
        }
        self.pending_entities.append(self.allocator, entity_id) catch return false;
        return true;
    }

    fn removePending(self: *State, i: usize) void {
        _ = self.pending_entities.swapRemove(i);
    }

    pub fn isNavigating(self: *State, entity_id: u64) bool {
        return self.pf.isNavigating(entity_id);
    }
};

// ============================================================================
// Result type (RFC §2 — four-variant Result shape shared with WorkerController)
// ============================================================================

pub const Reason = enum {
    controller_not_setup,
    graph_not_built,
    /// A synchronous movement callback can retry once the graph tick returns.
    graph_tick_in_progress,
    grid_not_built,
    invalid_grid,
    no_position,
    no_nearby_node,
    no_path,
    navigate_error,
    /// Allocation failure growing the pending-navigation ring — the
    /// Controller couldn't track another in-flight navigation this
    /// tick. Transient under memory pressure; caller retries next
    /// frame. (The ring no longer has a fixed capacity, so this is
    /// OOM-only, not a "too many concurrent navigations" cap.)
    pending_alloc_failed,
};

pub const Result = union(enum) {
    /// Navigation was started and is now tracked by the Controller.
    accepted,
    /// Entity was already at the target node — nothing to do.
    redundant,
    /// Navigation couldn't start this tick but may succeed next tick
    /// (e.g. graph not yet built, no CMN resolved yet).
    deferred: Reason,
    /// Navigation cannot be resolved from this state.
    rejected: Reason,
};

pub const Controller = struct {
    /// Allocate the singleton State and attach `ControllerState` to a
    /// freshly-created entity. Called once by the assembler's generated
    /// `PluginControllers.setup` after scene load.
    ///
    /// Graph construction is deferred until `advance` sees MovementNode
    /// entities — the initial scene (e.g. `loading`) may have none.
    pub fn setup(game: anytype) !void {
        const allocator = game.allocator;

        // Allocate the fresh State up front so we can swap it into
        // either an existing singleton entity (scene reload path) or
        // a new one. Constructing it first also means the `errdefer`
        // cleanup covers the entity-reuse path.
        const st = try allocator.create(State);
        st.* = State.init(allocator);
        errdefer {
            st.deinit();
            allocator.destroy(st);
        }
        buildGrid(st, game) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                log.warn("Cannot initialize navigation grid: {s}", .{@errorName(err)});
                st.grid_config_invalid = true;
            },
        };

        // Idempotent: if a singleton entity already exists (scene
        // reload / re-entry), free its old State and attach the new
        // one to the SAME entity. Previously we removed the component
        // but left the entity itself alive, leaking one empty entity
        // per scene load.
        if (findStateEntity(game)) |existing_entity| {
            if (game.active_world.ecs_backend.getComponent(existing_entity, ControllerState)) |cs| {
                if (cs.state_ptr != 0) {
                    const old: *State = @ptrFromInt(cs.state_ptr);
                    old.deinit();
                    allocator.destroy(old);
                }
                cs.state_ptr = @intFromPtr(st);
            } else {
                game.active_world.ecs_backend.addComponent(existing_entity, ControllerState{
                    .state_ptr = @intFromPtr(st),
                });
            }
            log.info("Controller setup: reused singleton entity {d}", .{existing_entity});
            return;
        }

        const entity = game.createEntity();
        game.active_world.ecs_backend.addComponent(entity, ControllerState{
            .state_ptr = @intFromPtr(st),
        });

        log.info("Controller setup: singleton state on entity {d}", .{entity});
    }

    /// Free the singleton State and remove its component. Loop backends
    /// invoke this via `defer` at the end of the init scope; callback
    /// backends invoke it from the cleanup callback.
    pub fn deinit(game: anytype) void {
        const entity = findStateEntity(game) orelse return;
        if (game.active_world.ecs_backend.getComponent(entity, ControllerState)) |cs| {
            if (cs.state_ptr != 0) {
                const st: *State = @ptrFromInt(cs.state_ptr);
                st.deinit();
                game.allocator.destroy(st);
            }
        }
        if (game.active_world.ecs_backend.hasComponent(entity, ControllerState)) {
            game.active_world.ecs_backend.removeComponent(entity, ControllerState);
        }
        log.info("Controller deinit", .{});
    }

    // ------------------------------------------------------------------
    // Public API (re-exported to game scripts as `pathfinder.Controller.*`)
    // ------------------------------------------------------------------
    //
    // The surface splits cleanly into two halves — this is the
    // agent-facing contract other packs consume (the pathfinder is the
    // canonical published *query-pack* under the Packs model; see
    // labelle-engine#651 / FP RFC-packs.md):
    //
    //   QUERIES (read-only, no side effects) — safe to call from
    //   scoring/planning loops:
    //     * distance(a, b)          → `?f32`  path length, null = no path
    //     * reachable(a, b)         → `bool`  is there any path A→B?
    //     * reachableNode(e, node)  → `bool`  path from e to a node id?
    //     * reachablePosition(e, p) → `bool`  path from e to a world point?
    //     * nearestNode(pos)        → `?NodeId` (alias of findClosestNode)
    //     * findClosestNode(pos)    → `?NodeId`
    //     * nodeCount()             → `u32`
    //     * graphEpoch()            → `u64`
    //     * isNavigating(e)         → `bool`
    //
    //   COMMANDS (mutate state / start work):
    //     * navigate(e, target, src)
    //     * cancel(e)
    //     * removeNode(node)
    //     * rebuildGraph()
    //     * advance(dt)             (plugin tick — not called by games)
    //
    // Return-value contract for the reachability/distance queries:
    //   * `null` / `false` == "no path" when the graph is built but no
    //     route connects the two nodes, OR "pre-graph" when the graph
    //     has no nodes yet (setup pending / between scenes). Both cases
    //     collapse to the same negative answer on purpose — a caller
    //     asking "can I get there?" gets `false` either way and should
    //     retry once `graphEpoch()` advances if it needs to distinguish.
    //   * A positive answer (`Some`/`true`) always means a real route
    //     exists in the current graph.

    /// Request navigation for `entity` towards `target` (world position).
    ///
    /// Resolves the entity's "from" node via its ClosestMovementNode
    /// component (fast path) or a live search (fallback), finds the
    /// closest node to `target`, and starts a Floyd-Warshall routed
    /// navigation. Returns a `Result` describing the outcome.
    ///
    /// `src` is the caller's `@src()` — kept for parity with
    /// WorkerController.apply() and for future audit logging.
    pub fn navigate(
        game: anytype,
        entity: anytype,
        target: Position,
        src: std.lang.SourceLocation,
    ) Result {
        _ = src;
        if (findState(game)) |st| {
            if (st.pf.ticking) {
                cancel(game, entity);
                return .{ .deferred = .graph_tick_in_progress };
            }
            // Fresh orders can see nodes spawned before this frame's advance.
            // Rehydration already runs after advance's graph check.
            maybeRebuildGraph(game, st);
            // A fresh request replaces the old order even if there is
            // no graph. Rehydration keeps its saved order until nodes return.
            if (!st.nodes_registered) {
                cancel(game, entity);
                return .{ .deferred = .graph_not_built };
            }
        }
        return navigateWith(game, entity, target, .{});
    }

    /// How a re-issued order differs from a fresh `navigate` (#60).
    const Reissue = struct {
        /// Start from the node at this position (the waypoint the walker
        /// was heading to when a rebuild dropped its route) instead of
        /// the nearest node, so it carries on along the same segment.
        resume_at: ?Position = null,
        /// Walker and target on the same node: walk there instead of
        /// the #207 snap. A re-issue can find the walker partway down
        /// its last segment, which a snap would jump in one frame.
        walk_same_node: bool = false,
    };

    /// The node a re-issued order starts from (#60): the waypoint the
    /// walker was heading to, while a node still sits there, else the
    /// nearest node at or below the walker (a fresh `navigate`'s pick).
    fn reissueFromNode(st: *State, pos: Position, resume_at: ?Position) ?NodeId {
        if (resume_at) |at| if (st.pf.graph.nearestNodeWithin(at, RESUME_TOLERANCE)) |node| return node;
        return findNearestNodeInState(st, pos.x, pos.y);
    }

    /// Walker and target on the same node: walk there, or snap (#207)?
    /// Only a re-issue walks, and only from outside the arrival radius.
    fn walksToSameNode(reissue: Reissue, pos: Position, node_pos: Position) bool {
        return reissue.walk_same_node and !withinDirectArrival(pos, node_pos);
    }

    /// Start a graph route from `from_node` to `to_node` (the same node
    /// walks a one-waypoint route) and track it for arrival.
    fn startRoute(st: *State, entity_id: u64, from_node: NodeId, to_node: NodeId, speed: f32) Result {
        const maybe_path = st.pf.navigate(entity_id, from_node, to_node, speed) catch |err| {
            log.err("navigate failed: entity={d} from={d} to={d}: {}", .{ entity_id, from_node, to_node, err });
            return .{ .rejected = .navigate_error };
        };
        if (maybe_path == null) return .{ .rejected = .no_path };

        if (!st.addPending(entity_id)) {
            // Allocation failure growing the ring. Cancel the route we
            // just started so we don't leak the entity in the underlying
            // pathfinder (it'd keep moving without the Controller
            // tracking it for arrivals). Caller sees `.deferred` and
            // retries next frame once memory frees up.
            st.pf.cancel(entity_id);
            return .{ .deferred = .pending_alloc_failed };
        }
        return .accepted;
    }

    fn navigateWith(game: anytype, entity: anytype, target: Position, reissue: Reissue) Result {
        const st = findState(game) orelse return .{ .rejected = .controller_not_setup };
        if (!st.nodes_registered) return .{ .deferred = .graph_not_built };

        const entity_id: u64 = @intCast(entity);

        // Cancel any prior route for this entity up front. Without this,
        // callers that replace an in-flight intent (e.g.
        // `07_production_system.navigateToEntity` swapping one target for
        // another) leak the previous pending ring slot + underlying pf
        // route whenever the new call returns anything other than
        // `.accepted` — most visibly on `.redundant`, where the old
        // bridge's `processArrivals` safety net used to drain the
        // orphaned entry. Making `navigate` idempotent here keeps the
        // controller the single source of truth regardless of the
        // caller's discipline.
        //
        // The same idempotency covers the OTHER walk mode and the
        // persisted order (v4, codex review on #50): a retarget that
        // then fails (`.rejected`) must not leave a stale `moveTo`
        // walking to the old target, and must not leave the old
        // `Navigating` order behind — the rehydration sweep would
        // resurrect the replaced walk next tick. The pre-v4 dispatch
        // dropped rejected intents for the same reason.
        st.pf.cancel(entity_id);
        _ = st.direct_moves.swapRemove(entity_id);
        st.cancelGrid(entity_id);
        {
            const Entity = @TypeOf(game.*).EntityType;
            const e: Entity = @intCast(entity_id);
            const ecs = &game.active_world.ecs_backend;
            if (ecs.entityExists(e)) ecs.removeComponent(e, Navigating);
        }
        var i: usize = 0;
        while (i < st.pending_entities.items.len) {
            if (st.pending_entities.items[i] == entity_id) {
                st.removePending(i);
                break;
            }
            i += 1;
        }

        const pos = game.getPosition(entity);

        // Resolve `from` from the entity's LIVE position, not the cached
        // ClosestMovementNode. A stale CMN (e.g. the worker has moved
        // but NeedsClosestNode hasn't re-fired yet) points at a node
        // that Floyd-Warshall can't route from — the bridge hit this
        // as the "workstation between floors picks the wrong floor"
        // regression in #206. Using `findNearestNodeInState` with the
        // Y filter mirrors the bridge's successful behavior.
        //
        // A null result here means the entity is below every node the
        // Y filter considers — a persistent condition that won't
        // resolve without something else moving the entity. Treat as
        // `.rejected` so the dispatch drops the intent rather than
        // retrying forever. (to_node's null result is already
        // `.rejected` for the symmetric reason.)
        const from_node = reissueFromNode(st, .{ .x = pos.x, .y = pos.y }, reissue.resume_at) orelse {
            return .{ .rejected = .no_nearby_node };
        };

        const to_node = findNearestNodeInState(st, target.x, target.y) orelse {
            return .{ .rejected = .no_nearby_node };
        };

        // A re-issued order can find the walker partway down its last
        // segment, heading to this very node: walk the rest (#60) rather
        // than snap. It walks a one-waypoint route like any graph walk,
        // so a later rebuild re-validates it and the arrival settles it.
        const node_pos = st.pf.graph.getPosition(from_node);
        if (from_node == to_node and !walksToSameNode(reissue, .{ .x = pos.x, .y = pos.y }, node_pos)) {
            // Worker and target resolve to the same node. The worker
            // isn't necessarily AT that node's world position yet —
            // the CMN-per-Euclidean-closest snap means the starting
            // position can still be tens of pixels away (e.g. spawn
            // position at (50, 0) with CMN at node (73, 0)). Before
            // returning `.redundant`, physically snap the worker onto
            // the node so callers doing a proximity check against the
            // real target (workstation / storage / etc.) don't spin
            // in a "too far from target, re-navigate, same node,
            // redundant" loop forever — #207. Matches the pathfinder's
            // own waypoint snap at ARRIVAL_THRESHOLD.
            game.setPosition(entity, .{ .x = node_pos.x, .y = node_pos.y });
            // A redundant navigate IS an arrival — settle it so the
            // `pathfinder__arrived` event fires uniformly (subscribers
            // shouldn't care whether any walking was needed) and any
            // persisted `Navigating` from a prior order is cleared.
            settleArrival(game, st, entity_id, from_node, null);
            return .redundant;
        }

        const started = startRoute(st, entity_id, from_node, to_node, speedOf(game, entity));
        if (started != .accepted) return started;

        // Persist the order so a mid-walk save re-issues on load (the
        // live route above is transient state).
        game.active_world.ecs_backend.addComponent(entity, Navigating{
            .target_x = target.x,
            .target_y = target.y,
            .mode = .graph,
        });
        return .accepted;
    }

    /// Straight-line walk to a world position — the off-graph mover
    /// (ship-boundary hops, wander steps, anything the graph can't
    /// route). No routing: pure clamp-kinematics toward `target`,
    /// arrival at `DIRECT_ARRIVAL_RADIUS`, announced via
    /// `pathfinder__arrived` like any other walk. Speed comes from the
    /// entity's `MovementSpeed` (or the plugin default). Replaces the
    /// game-side raw `MovementTarget` writes from v3.
    pub fn moveTo(game: anytype, entity: anytype, target: Position) Result {
        const st = findState(game) orelse return .{ .rejected = .controller_not_setup };
        const entity_id: u64 = @intCast(entity);

        // One mover per entity, idempotently (mirrors `navigate`): a new
        // direct order replaces any graph walk AND any prior direct
        // order + persisted `Navigating` — without this, a `moveTo`
        // that settles `.redundant` (already within arrival radius)
        // would leave the previous direct walk running to the OLD
        // target (codex/CodeRabbit review on #50).
        st.pf.cancel(entity_id);
        _ = st.direct_moves.swapRemove(entity_id);
        st.cancelGrid(entity_id);
        {
            const Entity = @TypeOf(game.*).EntityType;
            const e: Entity = @intCast(entity_id);
            const ecs = &game.active_world.ecs_backend;
            if (ecs.entityExists(e)) ecs.removeComponent(e, Navigating);
        }
        var i: usize = 0;
        while (i < st.pending_entities.items.len) {
            if (st.pending_entities.items[i] == entity_id) {
                st.removePending(i);
                break;
            }
            i += 1;
        }

        if (withinDirectArrival(game.getPosition(entity), target)) {
            settleArrival(game, st, entity_id, null, target);
            return .redundant;
        }

        st.direct_moves.put(st.allocator, entity_id, .{
            .target = target,
            .speed = speedOf(game, entity),
        }) catch return .{ .deferred = .pending_alloc_failed };

        game.active_world.ecs_backend.addComponent(entity, Navigating{
            .target_x = target.x,
            .target_y = target.y,
            .mode = .direct,
        });
        return .accepted;
    }

    const GridTarget = union(enum) { point: Position, adjacent: u64 };

    /// Native component hook receivers forward the payload here. The hook
    /// may run before removal, so reads and routing wait until the flush.
    pub fn componentChanged(game: anytype, payload: anytype) void {
        const name = payload.component_name;
        const is_position = std.mem.eql(u8, name, @typeName(Position));
        if (!is_position and !std.mem.eql(u8, name, @typeName(components.NavObstacle)) and
            !std.mem.eql(u8, name, @typeName(components.NavCost))) return;
        if (is_position) {
            const ecs = &game.active_world.ecs_backend;
            const entity = payload.entity_id;
            if (!ecs.entityExists(entity) or
                (!ecs.hasComponent(entity, components.NavObstacle) and !ecs.hasComponent(entity, components.NavCost))) return;
        }
        refreshFootprint(game, payload.entity_id);
    }

    /// For mutations through raw ECS storage that bypass native hooks.
    pub fn refreshFootprint(game: anytype, entity: anytype) void {
        const st = findState(game) orelse return;
        if (st.grid == null or st.grid_rebuild_pending) return;
        st.grid_dirty.put(st.allocator, @intCast(entity), {}) catch {
            st.grid_rebuild_pending = true;
        };
    }

    pub fn rebuildGrid(game: anytype) void {
        const st = findState(game) orelse return;
        st.grid_rebuild_pending = true;
        _ = flushGrid(st, game);
    }

    fn buildGrid(st: *State, game: anytype) !void {
        const ecs = &game.active_world.ecs_backend;
        var configs = ecs.view(.{components.NavGrid}, .{});
        defer configs.deinit();
        const config = if (configs.next()) |entity| ecs.getComponent(entity, components.NavGrid).?.* else {
            if (st.grid) |*old| old.deinit(st.allocator);
            st.grid = null;
            return;
        };
        if (configs.next() != null) return error.MultipleNavigationGrids;
        var next = try grid_mod.Grid.init(st.allocator, config);
        errdefer next.deinit(st.allocator);
        inline for (.{ components.NavObstacle, components.NavCost }) |T| {
            var view = ecs.view(.{ T, Position }, .{});
            defer view.deinit();
            while (view.next()) |entity| {
                try next.footprints.put(st.allocator, @intCast(entity), next.footprint(ecs, entity));
            }
        }
        _ = next.stamp(next.all());
        next.search.labelRegions(next.scratch);
        if (st.grid) |*old| old.deinit(st.allocator);
        st.grid = next;
    }

    fn flushGrid(st: *State, game: anytype) bool {
        if (st.grid_flushing) return false;
        if (!st.grid_rebuild_pending and st.grid_dirty.count() == 0) return true;
        st.grid_flushing = true;
        defer st.grid_flushing = false;
        const Entity = @TypeOf(game.*).EntityType;
        const ecs = &game.active_world.ecs_backend;
        var bounds: ?grid_algo.Bounds = null;
        const rebuild = st.grid_rebuild_pending;
        st.grid_rebuild_pending = false;
        std.mem.swap(@TypeOf(st.grid_dirty), &st.grid_dirty, &st.grid_dirty_batch);
        defer st.grid_dirty_batch.clearRetainingCapacity();
        if (rebuild) {
            // Preserve old routes until replacing their grid succeeds.
            if (st.grid) |grid| bounds = grid.all();
            st.grid_config_invalid = invalid: {
                buildGrid(st, game) catch |err| switch (err) {
                    error.OutOfMemory => {
                        st.grid_rebuild_pending = true;
                        return false;
                    },
                    else => {
                        log.warn("Cannot rebuild navigation grid: {s}", .{@errorName(err)});
                        if (st.grid) |*old| old.deinit(st.allocator);
                        st.grid = null;
                        break :invalid true;
                    },
                };
                break :invalid false;
            };
            if (st.grid) |grid| {
                const current = grid.all();
                bounds = if (bounds) |old| old.merge(current) else current;
            }
            replanGrid(st, game, null, true);
        } else if (st.grid) |*grid| {
            var dirty = st.grid_dirty_batch.keyIterator();
            while (dirty.next()) |id| {
                const before = grid.footprints.get(id.*) orelse grid_mod.Footprint{};
                const after = grid.footprint(ecs, @as(Entity, @intCast(id.*)));
                if (std.meta.eql(before, after)) continue;
                if (after.obstacle != null or after.terrain != null) {
                    grid.footprints.put(st.allocator, id.*, after) catch {
                        st.grid_rebuild_pending = true;
                        return false;
                    };
                } else {
                    _ = grid.footprints.remove(id.*);
                }
                for ([_]?grid_algo.Bounds{ before.obstacle, before.terrain, after.obstacle, after.terrain }) |maybe| {
                    if (maybe) |b| bounds = if (bounds) |old| old.merge(b) else b;
                }
            }
            if (bounds) |b| {
                if (grid.stamp(b)) {
                    grid.search.labelRegions(grid.scratch);
                } else {
                    bounds = null;
                }
            }
            replanGrid(st, game, bounds, false);
        }
        if (bounds) |b| {
            st.grid_epoch +%= 1;
            emitGameEvent(game, "pathfinder__grid_changed", .{
                .epoch = st.grid_epoch,
                .min_col = b.min.col,
                .min_row = b.min.row,
                .max_col = b.max.col,
                .max_row = b.max.row,
            });
        }
        return true;
    }

    fn goalCells(grid: grid_mod.Grid, a: std.mem.Allocator, from: grid_algo.Cell, target: GridTarget, snap: bool) ![]grid_algo.Cell {
        switch (target) {
            .point => |point| {
                const requested = grid.at(point) orelse return a.alloc(grid_algo.Cell, 0);
                const goal = grid.goal(from, requested, snap) orelse return a.alloc(grid_algo.Cell, 0);
                return a.dupe(grid_algo.Cell, &.{goal});
            },
            .adjacent => |id| return grid.adjacent(a, from, id),
        }
    }

    fn planGrid(grid: grid_mod.Grid, a: std.mem.Allocator, from: Position, target: GridTarget, snap: bool) !?grid_mod.Walk {
        const start = grid.at(from) orelse return null;
        const trapped = !grid.search.free(start);
        const starts = gridStarts(grid, start);
        var best: ?grid_algo.GridAStar.Route = null;
        defer if (best) |r| a.free(r.cells);
        var best_score: f64 = std.math.inf(f64);
        for (starts) |candidate| {
            const entry = candidate orelse continue;
            const goals = try goalCells(grid, a, entry, target, snap);
            defer a.free(goals);
            const route = (try grid.search.searchPrepared(a, entry, goals)) orelse continue;
            const exit_cost = if (trapped) grid.walkSegment(from, grid.center(entry), null, start).cost else 0;
            const score = @as(f64, @floatFromInt(route.cost)) / 10 + exit_cost;
            if (score < best_score) {
                if (best) |old| a.free(old.cells);
                best = route;
                best_score = score;
            } else {
                a.free(route.cells);
            }
        }
        const route = best orelse return null;
        const origin = if (trapped) grid.center(route.cells[0]) else from;
        const waypoints = try grid.waypoints(a, route.cells, origin);
        const points = if (trapped) blk: {
            defer a.free(waypoints);
            break :blk try std.mem.concat(a, Position, &.{ &.{origin}, waypoints });
        } else waypoints;
        return .{
            .points = points,
            .goal = route.cells[route.cells.len - 1],
            .adjacent = if (target == .adjacent) target.adjacent else null,
            .escape_from = if (trapped) start else null,
        };
    }

    fn navigateGrid(game: anytype, st: *State, entity: anytype, target: GridTarget, snap: bool) Result {
        if (!flushGrid(st, game)) return .{ .deferred = .pending_alloc_failed };
        const grid = st.grid orelse {
            cancel(game, entity);
            return .{ .rejected = if (st.grid_config_invalid) .invalid_grid else .grid_not_built };
        };
        const id: u64 = @intCast(entity);
        const ecs = &game.active_world.ecs_backend;
        const position = if (ecs.entityExists(entity)) ecs.getComponent(entity, Position) else null;
        const from = (position orelse {
            cancel(game, entity);
            return .{ .rejected = .no_position };
        }).*;
        const walk = (planGrid(grid, st.allocator, from, target, snap) catch return .{ .deferred = .pending_alloc_failed }) orelse {
            cancel(game, entity);
            return .{ .rejected = .no_path };
        };
        // Reserve before replacing the existing order. Deferred requests
        // leave it intact; terminal results clear it.
        if (walk.points.len != 0 and !st.grid_walks.contains(id)) {
            st.grid_walks.ensureUnusedCapacity(st.allocator, 1) catch {
                st.allocator.free(walk.points);
                return .{ .deferred = .pending_alloc_failed };
            };
        }
        cancel(game, entity);
        if (walk.points.len == 0) {
            st.allocator.free(walk.points);
            settleGridArrival(game, st, id, grid, walk.goal);
            return .redundant;
        }
        st.grid_walks.putAssumeCapacity(id, walk);
        const goal = grid.center(walk.goal);
        ecs.addComponent(entity, Navigating{ .mode = .grid, .target_x = goal.x, .target_y = goal.y });
        return .accepted;
    }

    pub fn navigateTo(game: anytype, entity: anytype, target: Position) Result {
        const st = findState(game) orelse return .{ .rejected = .controller_not_setup };
        return navigateGrid(game, st, entity, .{ .point = target }, true);
    }

    pub fn navigateAdjacent(game: anytype, entity: anytype, target: anytype) Result {
        const st = findState(game) orelse return .{ .rejected = .controller_not_setup };
        return navigateGrid(game, st, entity, .{ .adjacent = @intCast(target) }, true);
    }

    fn queryGrid(game: anytype) ?*State {
        const st = findState(game) orelse return null;
        if (!flushGrid(st, game) or st.grid == null) return null;
        return st;
    }

    fn gridStart(grid: grid_mod.Grid, game: anytype, entity: anytype) ?grid_algo.Cell {
        const ecs = &game.active_world.ecs_backend;
        if (!ecs.entityExists(entity)) return null;
        const pos = ecs.getComponent(entity, Position) orelse return null;
        return grid.at(pos.*);
    }

    fn gridStarts(grid: grid_mod.Grid, cell: grid_algo.Cell) [4]?grid_algo.Cell {
        return if (grid.search.free(cell)) .{ cell, null, null, null } else grid.escapeNeighbors(cell);
    }

    pub fn gridReachable(game: anytype, entity: anytype, pos: Position) bool {
        const st = queryGrid(game) orelse return false;
        const grid = st.grid.?;
        const start = gridStart(grid, game, entity) orelse return false;
        const goal = grid.at(pos) orelse return false;
        for (gridStarts(grid, start)) |entry| {
            if (entry) |cell| if (grid.goal(cell, goal, false) != null) return true;
        }
        return false;
    }

    pub fn gridReachableAdjacent(game: anytype, entity: anytype, target: anytype) bool {
        const st = queryGrid(game) orelse return false;
        const grid = st.grid.?;
        const start = gridStart(grid, game, entity) orelse return false;
        for (gridStarts(grid, start)) |entry| {
            if (entry) |cell| if (grid.reachableAdjacent(cell, @intCast(target))) return true;
        }
        return false;
    }

    /// Cost is in tenths of one axial cell-entry cost.
    pub fn gridWalkCost(game: anytype, entity: anytype, pos: Position) ?u64 {
        const st = queryGrid(game) orelse return null;
        const grid = st.grid.?;
        const start = gridStart(grid, game, entity) orelse return null;
        const goal = grid.at(pos) orelse return null;
        var best: ?u64 = null;
        for (gridStarts(grid, start)) |entry| {
            const cell = entry orelse continue;
            if (grid.goal(cell, goal, false) == null) continue;
            const route = (grid.search.searchPrepared(st.allocator, cell, &.{goal}) catch return null) orelse continue;
            defer st.allocator.free(route.cells);
            const exit = if (grid.search.free(start)) 0 else grid.walkSegment(game.getPosition(entity), grid.center(cell), null, start).cost;
            const cost = route.cost + @as(u64, @intFromFloat(@round(exit * 10)));
            best = if (best) |old| @min(old, cost) else cost;
        }
        return best;
    }

    /// The answer to `nearestAdjacent`: which target, and what the walk to
    /// its edge costs, in the same unit as `gridWalkCost`.
    pub const NearestAdjacent = struct { target: u64, cost: u64 };

    /// Of `targets` (entities carrying a NavObstacle), the one whose edge is
    /// cheapest for `entity` to walk to, and that cost. The query collects
    /// edge cells from all targets and searches once from a free starting
    /// cell, or once per free escape neighbor (up to four) if the walker
    /// starts in a blocked cell. Each search initializes grid-sized buffers
    /// and stops at the first goal it reaches. Null when none can be reached,
    /// the list is empty, or memory ran out.
    ///
    /// Meant for choosing work ("which marked tree do I fell next?"); follow
    /// it with `navigateAdjacent(game, entity, result.target)`. When two
    /// targets share the cheapest edge cell, the earlier one in `targets`
    /// wins.
    pub fn nearestAdjacent(game: anytype, entity: anytype, targets: anytype) ?NearestAdjacent {
        const st = queryGrid(game) orelse return null;
        const grid = st.grid.?;
        const start = gridStart(grid, game, entity) orelse return null;
        const a = st.allocator;
        var best: ?NearestAdjacent = null;
        for (gridStarts(grid, start)) |entry| {
            const cell = entry orelse continue;
            // Every target's edge cells in one goal list; `owners` says whose
            // edge each goal is.
            var goals: std.ArrayList(grid_algo.Cell) = .empty;
            defer goals.deinit(a);
            var owners: std.ArrayList(u64) = .empty;
            defer owners.deinit(a);
            for (targets) |target| {
                const id: u64 = @intCast(target);
                const edge = grid.adjacent(a, cell, id) catch return null;
                defer a.free(edge);
                goals.appendSlice(a, edge) catch return null;
                owners.appendNTimes(a, id, edge.len) catch return null;
            }
            if (goals.items.len == 0) continue;
            const route = (grid.search.searchPrepared(a, cell, goals.items) catch return null) orelse continue;
            defer a.free(route.cells);
            const reached = route.cells[route.cells.len - 1];
            const owner = for (goals.items, owners.items) |goal, id| {
                if (goal.col == reached.col and goal.row == reached.row) break id;
            } else continue;
            const exit = if (grid.search.free(start)) 0 else grid.walkSegment(game.getPosition(entity), grid.center(cell), null, start).cost;
            const cost = route.cost + @as(u64, @intFromFloat(@round(exit * 10)));
            if (best == null or cost < best.?.cost) best = .{ .target = owner, .cost = cost };
        }
        return best;
    }

    pub fn isBlocked(game: anytype, pos: Position) bool {
        const st = queryGrid(game) orelse return true;
        const grid = st.grid.?;
        return !grid.search.free(grid.at(pos) orelse return true);
    }

    pub fn cellCost(game: anytype, pos: Position) ?u8 {
        const st = queryGrid(game) orelse return null;
        const grid = st.grid.?;
        const cell = grid.at(pos) orelse return null;
        if (!grid.search.free(cell)) return null;
        return grid.search.tiles[grid.search.index(cell)].cost;
    }

    pub fn gridEpoch(game: anytype) u64 {
        const st = findState(game) orelse return 0;
        _ = flushGrid(st, game);
        return st.grid_epoch;
    }

    /// Opt-in debug view. The caller chooses when to draw it.
    pub fn drawGridGizmos(game: anytype) void {
        const st = queryGrid(game) orelse return;
        const grid = st.grid.?;
        const category = @import("root.zig").GizmoCategories.GridNavigation;
        const size = grid.config.cell;
        for (grid.search.tiles, 0..) |tile, i| {
            const p = grid.center(grid.search.cell(@intCast(i)));
            const color: u32 = if (tile.blocked) 0xff5555ff else 0x99bbffff;
            game.drawGizmoRectCategory(category, p.x - size / 2, p.y - size / 2, size, size, color);
            if (!tile.blocked) {
                var buf: [40]u8 = undefined;
                const label = std.mem.print(&buf, "{d}:{d}", .{ tile.region, tile.cost }) catch unreachable;
                game.drawGizmoTextCategory(category, p.x, p.y, label, color);
            }
        }
        const Entity = @TypeOf(game.*).EntityType;
        for (st.grid_walks.keys(), st.grid_walks.values()) |id, walk| {
            const entity: Entity = @intCast(id);
            if (!game.ecs_backend.entityExists(entity)) continue;
            var from = game.getPosition(entity);
            for (walk.points[walk.next..]) |to| {
                game.drawGizmoLineCategory(category, from.x, from.y, to.x, to.y, 0x55ff55ff);
                from = to;
            }
        }
    }

    /// Cancel any active navigation for `entity`. Safe no-op if the
    /// entity wasn't navigating.
    ///
    /// Also drains the entity from the pending ring synchronously —
    /// otherwise a script calling `cancel` then `navigate` in the same
    /// tick (common with `07_production_system`'s `navigateToEntity`
    /// replacing an in-flight intent) would see the ring still holding
    /// the cancelled entry until the next `advance`'s
    /// `processArrivals`, eating a slot and re-adding a duplicate
    /// pending entry on the replacement `navigate`.
    pub fn cancel(game: anytype, entity: anytype) void {
        const st = findState(game) orelse return;
        const entity_id: u64 = @intCast(entity);
        st.pf.cancel(entity_id);
        _ = st.direct_moves.swapRemove(entity_id);
        st.cancelGrid(entity_id);
        // Drop the persisted order too — a cancelled walk must not
        // resurrect through the rehydration sweep next tick. No event:
        // the canceller knows what it did (cancel is a command, not a
        // surprise).
        {
            const Entity = @TypeOf(game.*).EntityType;
            const e: Entity = @intCast(entity_id);
            const ecs = &game.active_world.ecs_backend;
            if (ecs.entityExists(e)) ecs.removeComponent(e, Navigating);
        }
        // Swap-remove from the pending ring.
        var i: usize = 0;
        while (i < st.pending_entities.items.len) {
            if (st.pending_entities.items[i] == entity_id) {
                st.removePending(i);
                // Entity can appear only once (addPending de-dupes);
                // no need to keep scanning after a hit.
                return;
            }
            i += 1;
        }
    }

    /// Find the closest MovementNode BELOW (or at same Y as) the given
    /// position. Returns the node_id or `null` if no nodes are registered
    /// or none pass the Y filter.
    ///
    /// Y-filter rationale (from PR #206, preserved here): workers walk
    /// on top of their floor's nodes, so a node above the caller is on
    /// a higher floor and must not be picked as the CMN. Without the
    /// filter a workstation at Y=140 between floor-1 (Y=93) and floor-2
    /// (Y=186) picked the floor-2 node above it, which Floyd-Warshall
    /// couldn't reach via any stair chain.
    pub fn findClosestNode(game: anytype, position: Position) ?NodeId {
        const st = findState(game) orelse return null;
        return findNearestNodeInState(st, position.x, position.y);
    }

    /// Monotonic counter incremented every time the movement-node
    /// graph is (re)built. Game-side scripts compare this against
    /// a stored "last seen" value each tick — when it changes, the
    /// set of registered nodes has changed and any cached node
    /// assignments (`ClosestMovementNode`) should be re-resolved.
    ///
    /// Returns 0 when the pathfinder state isn't set up yet (pre-
    /// scene). Once the first build happens, the value becomes 1
    /// and increases monotonically from there.
    pub fn graphEpoch(game: anytype) u64 {
        const st = findState(game) orelse return 0;
        return st.graph_epoch;
    }

    /// Pure prepared matching: no world-position reads, nearest-node search,
    /// allocation, table rebuild, or fallback. All nonmatches return null.
    pub fn preparedDistance(game: anytype, from_entity: anytype, to_entity: anytype) ?f32 {
        const st = findState(game) orelse return null;
        if (!preparedGraphCurrent(game, st)) return null;
        const from = preparedEndpointNode(game, st, from_entity) orelse return null;
        const to = preparedEndpointNode(game, st, to_entity) orelse return null;
        return st.pf.preparedNodeDistance(from, to);
    }

    /// Reuse a validated origin across a destination scan; every lookup still
    /// rejects changes to the origin, world, graph, or destination.
    pub fn preparedDistancesFrom(game: anytype, entity: anytype) ?PreparedDistances(@TypeOf(game), @TypeOf(entity)) {
        const st = findState(game) orelse return null;
        if (!preparedGraphCurrent(game, st)) return null;
        const node = preparedEndpointNode(game, st, entity) orelse return null;
        const stamp = if (game.active_world.ecs_backend.hasComponent(entity, MovementNode)) null else game.active_world.ecs_backend.getComponent(entity, ClosestMovementNode).?.stamp;
        return .{ .game = game, .entity = entity, .node = node, .world = st.preparation_world, .epoch = st.graph_epoch, .stamp = stamp };
    }

    pub fn PreparedDistances(comptime GamePtr: type, comptime Entity: type) type {
        return struct {
            game: GamePtr,
            entity: Entity,
            node: NodeId,
            world: u64,
            epoch: u64,
            stamp: ?ClosestMovementNode.Stamp,
            pub fn to(self: *const @This(), target: anytype) ?f32 {
                const st = findState(self.game) orelse return null;
                if (st.preparation_world != self.world or st.graph_epoch != self.epoch or !preparedGraphCurrent(self.game, st)) return null;
                if (self.stamp) |stamp| {
                    const cmn = self.game.active_world.ecs_backend.getComponent(self.entity, ClosestMovementNode) orelse return null;
                    if (cmn.node_id != self.node or !cmn.ready(stamp) or self.game.positionRevisionAt(self.entity, stamp.position_slot) != stamp.position_revision) return null;
                    if (!registeredIdentity(st, self.node, cmn.node_entity)) return null;
                } else if (!registeredIdentity(st, self.node, @intCast(self.entity))) return null;
                const target_node = preparedEndpointNode(self.game, st, target) orelse return null;
                return st.pf.preparedNodeDistance(self.node, target_node);
            }
        };
    }

    /// Optional shared worker execution. Serial remains the default. A supported
    /// host may run one half on its persistent worker and one on the main thread;
    /// every result is joined before prepare returns and remains unpublished.
    pub fn setPreparationWorker(game: anytype, enabled: bool) void {
        if (findState(game)) |st| st.preparation_worker = enabled;
    }

    /// Publish a known placement (for example a ship's docking node). This
    /// command validates the actual world-space position; it never scans for
    /// another node and never attaches a CMN to a MovementNode.
    pub fn publishKnownEndpoint(game: anytype, entity: anytype, node_entity: anytype) !bool {
        const st = findState(game) orelse return false;
        if (!preparedGraphCurrent(game, st)) return false;
        const ecs = &game.active_world.ecs_backend;
        if (!ecs.entityExists(entity) or ecs.hasComponent(entity, MovementNode)) return false;
        const node = registeredNode(game, st, node_entity) orelse return false;
        const pos = game.getWorldPosition(entity);
        const anchor = st.pf.graph.getPosition(node);
        const dx = pos.x - anchor.x;
        const dy = pos.y - anchor.y;
        const distance_to_node = @sqrt(dx * dx + dy * dy);
        if (!std.math.isFinite(distance_to_node) or distance_to_node > MAX_NODE_SNAP_DISTANCE or anchor.y > pos.y + Y_FILTER_EPS) return false;
        return publishEndpointAt(game, st, entity, node, @intCast(node_entity), distance_to_node);
    }

    fn ensureSearchNodes(st: *State) !void {
        if (st.search_epoch != st.graph_epoch) {
            st.search_nodes.clearRetainingCapacity();
            try st.search_nodes.ensureTotalCapacity(st.allocator, st.pf.graph.totalSlots());
            for (0..st.pf.graph.totalSlots()) |i| {
                const id: NodeId = @intCast(i);
                if (st.pf.graph.isRemoved(id)) continue;
                st.search_nodes.appendAssumeCapacity(.{ .id = id, .entity = st.node_entities.get(id) orelse continue, .position = st.pf.graph.getPosition(id) });
            }
            st.search_epoch = st.graph_epoch;
        }
    }

    // Direct movers have no graph edge to own. Reuse a proven nearest-node
    // region, or resolve again at the new position before publishing.
    fn publishDirectEndpoint(game: anytype, st: *State, entity: anytype) !void {
        if (!preparedGraphCurrent(game, st)) return;
        const ecs = &game.active_world.ecs_backend;
        _ = try game.trackPositionRevision(entity);
        const stamp = endpointStamp(game, st, entity) orelse return;
        var cmn = if (ecs.getComponent(entity, ClosestMovementNode)) |old| old.* else ClosestMovementNode{};
        const pos = game.getWorldPosition(entity);
        var resolution = reusePreparedResolution(st, &cmn, stamp, pos);
        if (resolution == null) {
            try ensureSearchNodes(st);
            resolution = resolvePreparedNearest(st.search_nodes.items, pos);
        }
        if (!cmn.publish(stamp, stamp, resolution)) return;
        ecs.addComponent(entity, cmn);
        game.active_world.position_revisions.acknowledge(@intCast(entity), stamp.position_revision);
        if (resolution) |ready| publishAttachedEndpoints(game, entity, @as(@TypeOf(entity), @intCast(ready.node_entity)));
    }

    fn publishEndpointAt(game: anytype, st: *State, entity: anytype, node: NodeId, node_entity: u64, distance_to_node: f32) !bool {
        const ecs = &game.active_world.ecs_backend;
        _ = try game.trackPositionRevision(entity);
        const stamp = endpointStamp(game, st, entity) orelse return false;
        var cmn = if (ecs.getComponent(entity, ClosestMovementNode)) |old| old.* else ClosestMovementNode{};
        if (!cmn.publish(stamp, stamp, .{ .node_entity = node_entity, .node_id = node, .distance = distance_to_node })) return false;
        ecs.addComponent(entity, cmn);
        game.active_world.position_revisions.acknowledge(@intCast(entity), stamp.position_revision);
        return true;
    }

    /// A graph walker owns its current edge. Resolve only its two endpoints,
    /// never the whole graph. A point on a long authored edge is on-graph even
    /// beyond the off-route snap radius. External movement fails this geometric
    /// check and leaves the entity pending for ordinary preparation.
    fn publishWalkingEndpoint(game: anytype, st: *State, entity: anytype, path: *const movement_path.MovementPath) void {
        if (!st.preparation_enabled or !preparedGraphCurrent(game, st) or path.len == 0) return;
        const idx = @min(path.current_index, path.len - 1);
        const prev = if (idx > 0) idx - 1 else idx;
        const a = path.positions[prev];
        const b = path.positions[idx];
        const pos = game.getWorldPosition(entity);
        const dx = b.x - a.x;
        const dy = b.y - a.y;
        const length2 = dx * dx + dy * dy;
        const t = if (length2 > 0) ((pos.x - a.x) * dx + (pos.y - a.y) * dy) / length2 else 0;
        const px = a.x + std.math.clamp(t, 0, 1) * dx;
        const py = a.y + std.math.clamp(t, 0, 1) * dy;
        const on_edge = idx > 0 and @abs(pos.x - px) <= 0.05 and @abs(pos.y - py) <= 0.05;
        var best: ?NodeId = null;
        var best_distance: f32 = std.math.inf(f32);
        for ([_]u32{ prev, idx }) |i| {
            const nid = path.node_path[i];
            const node_entity = st.node_entities.get(nid) orelse continue;
            if (!registeredIdentity(st, nid, node_entity)) continue;
            const anchor = st.pf.graph.getPosition(nid);
            if (anchor.y > pos.y + Y_FILTER_EPS) continue;
            const node_distance = @sqrt((pos.x - anchor.x) * (pos.x - anchor.x) + (pos.y - anchor.y) * (pos.y - anchor.y));
            // On a graph leg the walker must be on its edge: off it, either
            // anchor can be the wrong part of the graph. Before the first
            // leg there is no edge yet, so the snap radius decides.
            if (!on_edge and (idx > 0 or node_distance > MAX_NODE_SNAP_DISTANCE)) continue;
            if (node_distance < best_distance or (node_distance == best_distance and nid < (best orelse std.math.maxInt(NodeId)))) {
                best = nid;
                best_distance = node_distance;
            }
        }
        if (best) |nid| {
            if (publishEndpointAt(game, st, entity, nid, st.node_entities.get(nid).?, best_distance) catch false)
                publishAttachedEndpoints(game, entity, @intCast(st.node_entities.get(nid).?));
        }
    }

    // Carried items follow the walker's known node while within the normal
    // placement radius. Only already tracked descendants participate; dropping
    // or moving them independently still invalidates through the shared API.
    fn publishAttachedEndpoints(game: anytype, parent: anytype, node_entity: @TypeOf(parent)) void {
        if (comptime @hasDecl(@TypeOf(game.*), "getChildren")) {
            for (game.getChildren(parent)) |child| {
                if (game.positionRevision(child) != null)
                    _ = publishKnownEndpoint(game, child, node_entity) catch false;
                publishAttachedEndpoints(game, child, node_entity);
            }
        }
    }

    /// Lifecycle gate, separate from matching: false means retry preparation
    /// before concluding that an active job/raid has no reachable candidates.
    /// Off-graph is a completed result, while pending/stale is not.
    pub fn endpointPreparationComplete(game: anytype, entity: anytype) bool {
        const st = findState(game) orelse return false;
        if (!preparedGraphCurrent(game, st)) return false;
        const ecs = &game.active_world.ecs_backend;
        if (!ecs.entityExists(entity)) return false;
        if (ecs.hasComponent(entity, MovementNode)) return preparedEndpointNode(game, st, entity) != null;
        const cmn = ecs.getComponent(entity, ClosestMovementNode) orelse return false;
        return preparedStampCurrent(game, st, entity, cmn);
    }

    fn preparedGraphCurrent(game: anytype, st: *State) bool {
        const revision = st.graph_dependency_revision orelse return false;
        return st.preparation_enabled and st.nodes_registered and
            revision == game.dependencyRevision() and !st.pf.graph.dirty and st.pf.fw != null;
    }

    fn registeredNode(game: anytype, st: *State, entity: anytype) ?NodeId {
        const ecs = &game.active_world.ecs_backend;
        if (!ecs.entityExists(entity)) return null;
        const node = ecs.getComponent(entity, MovementNode) orelse return null;
        if (st.node_entities.get(node.node_id) != @as(u64, @intCast(entity)) or st.pf.graph.isRemoved(node.node_id)) return null;
        return node.node_id;
    }

    fn preparedStampCurrent(game: anytype, st: *State, entity: anytype, cmn: *const ClosestMovementNode) bool {
        const stamp = cmn.stamp;
        return cmn.status != .pending and stamp.world_revision == st.preparation_world and
            stamp.entity_id == @as(u64, @intCast(entity)) and stamp.graph_revision == st.graph_epoch and
            stamp.position_revision != 0 and game.positionRevisionAt(entity, stamp.position_slot) == stamp.position_revision;
    }

    fn registeredIdentity(st: *State, node: NodeId, entity: u64) bool {
        const registered = if (node < st.registered_entities.items.len)
            st.registered_entities.items[node] orelse st.node_entities.get(node)
        else
            st.node_entities.get(node);
        return registered == entity and !st.pf.graph.isRemoved(node);
    }

    fn preparedEndpointNode(game: anytype, st: *State, entity: anytype) ?NodeId {
        const ecs = &game.active_world.ecs_backend;
        if (!ecs.entityExists(entity)) return null;
        if (ecs.getComponent(entity, MovementNode)) |node| {
            return if (registeredIdentity(st, node.node_id, @intCast(entity))) node.node_id else null;
        }
        const cmn = ecs.getComponent(entity, ClosestMovementNode) orelse return null;
        if (cmn.status != .ready or !preparedStampCurrent(game, st, entity, cmn)) return null;
        // The graph dependency token rejects node destruction/component changes.
        // Its immutable, generation-qualified registration needs no ECS reread.
        if (!registeredIdentity(st, cmn.node_id, cmn.node_entity)) return null;
        return cmn.node_id;
    }

    /// Graph path-length between two game entities, via each entity's
    /// nearest movement node. Returns `null` when the controller isn't
    /// set up, either entity has no nearby node (Y-filtered, see
    /// `findClosestNode`), or no path exists between them.
    ///
    /// Intended for sibling-plugin callers (e.g. `production.Controller`'s
    /// scheduler) that need a CMN-graph-aware distance instead of the
    /// raw Euclidean `getPosition` delta. Uses Floyd-Warshall's
    /// pre-computed cost after resolving world positions and validating the
    /// entity-keyed nearest-node cache. Only cache misses scan movement nodes.
    /// For multiple targets with an unchanged origin, use walkDistancesFrom
    /// to avoid repeating the origin's world-position and cache lookup.
    pub fn distance(game: anytype, from_entity: anytype, to_entity: anytype) ?f32 {
        const st = findState(game) orelse return null;
        // `getWorldPosition` (not `getPosition`) so parented
        // entities resolve to world-space coords and match the
        // graph's world-space movement nodes. The local-coords
        // path silently returned `null` for entities that lived
        // as children of workstations / rooms (e.g. a canteen's
        // FoodPacket Storage slots are children of the canteen
        // room) — `findNearestNodeForEntity` saw local coords
        // like `(27, 7)` against world-space nodes at `(229, 93)`
        // and rejected every candidate. Cursor flagged this on
        // PR #304; same pattern as `01_pathfinder_dispatch.zig`'s
        // explicit `getWorldPosition` use.
        const from_pos = game.getWorldPosition(from_entity);
        const to_pos = game.getWorldPosition(to_entity);

        // Both sides route through `findNearestNodeForEntity` — it's
        // now position-validated (#271), so moving workers can share
        // a cache without the "cached node drifts as the worker
        // walks across floors" failure mode the original interim
        // cache guarded against. See `State.nearest_node_cache` doc
        // for the validity contract.
        const from_id: u64 = @intCast(from_entity);
        const to_id: u64 = @intCast(to_entity);
        const from_node = findNearestNodeForEntity(st, from_id, from_pos.x, from_pos.y) orelse return null;
        const to_node = findNearestNodeForEntity(st, to_id, to_pos.x, to_pos.y) orelse return null;

        const d = st.pf.distance(from_node, to_node);
        if (d == types.INF) return null;
        return d;
    }

    /// QUERY. Is there any graph path between two game entities, via
    /// each entity's nearest movement node? First-class replacement for
    /// the `distance(a, b) != null` idiom callers used to sprinkle at
    /// every reachability check (FP `entityDistance`, the guard-system
    /// reachability filter — see FP `movement.md`).
    ///
    /// Same O(1) Floyd-Warshall matrix cost as `distance`; this
    /// single-sources the semantics through that one function so
    /// `reachable(a, b)` and `distance(a, b) != null` can never drift.
    ///
    /// Returns `false` when the controller isn't set up, the graph has
    /// no nodes yet (pre-graph), either entity has no nearby node
    /// (Y-filtered / beyond `MAX_NODE_SNAP_DISTANCE`), or no path
    /// connects them. See the query-contract note above for what
    /// `false` means.
    pub fn reachable(game: anytype, from_entity: anytype, to_entity: anytype) bool {
        return distance(game, from_entity, to_entity) != null;
    }

    /// QUERY. Is a specific `node_id` reachable from `entity`'s nearest
    /// movement node? The "filter reachable nodes, then score by
    /// Euclidean to a target" pattern (FP `14_guard_system`) iterates
    /// candidate nodes and keeps the reachable ones with this.
    ///
    /// Returns `false` pre-graph, when the controller isn't set up,
    /// when `entity` has no nearby node, when `node_id` is out of range
    /// or tombstoned, or when no path connects them.
    pub fn reachableNode(game: anytype, entity: anytype, node_id: NodeId) bool {
        const st = findState(game) orelse return false;
        const pos = game.getWorldPosition(entity);
        const entity_id: u64 = @intCast(entity);
        const from_node = findNearestNodeForEntity(st, entity_id, pos.x, pos.y) orelse return false;
        return nodesReachable(st, from_node, node_id);
    }

    /// QUERY. Is the movement node nearest to a world `position`
    /// reachable from `entity`? Convenience wrapper over `reachableNode`
    /// for callers holding a target `Position` rather than a node id.
    ///
    /// Returns `false` pre-graph, when the controller isn't set up, when
    /// either side has no nearby node, or when no path connects them.
    pub fn reachablePosition(game: anytype, entity: anytype, position: Position) bool {
        const st = findState(game) orelse return false;
        const to_node = findNearestNodeInState(st, position.x, position.y) orelse return false;
        const pos = game.getWorldPosition(entity);
        const entity_id: u64 = @intCast(entity);
        const from_node = findNearestNodeForEntity(st, entity_id, pos.x, pos.y) orelse return false;
        return nodesReachable(st, from_node, to_node);
    }

    /// QUERY. Alias of `findClosestNode` — the movement node nearest to
    /// (and at or below) `position`, or `null` if none qualifies. Named
    /// to match the query-surface vocabulary (`nearestNode`) other packs
    /// address the pathfinder with.
    pub fn nearestNode(game: anytype, position: Position) ?NodeId {
        return findClosestNode(game, position);
    }

    /// Resolve the world-space position to use as a `NavigationIntent`'s
    /// target for `target_entity`. Reads the entity's `ClosestMovementNode`
    /// cache (preferred — already on-graph); on a cache miss it resolves
    /// and caches the nearest graph node on demand (so destination entities
    /// that never navigate themselves still route to a reachable node —
    /// see the miss path below), falling back to the entity's own world
    /// position only when it is genuinely off-graph.
    ///
    /// Two pitfalls handled here that every call site has to get right
    /// (#310):
    ///   1. `cmn.node_entity != 0`. Prefab JSONC declares
    ///      `"ClosestMovementNode": {}`, leaving the field zero until the
    ///      pathfinder dispatch's `findClosestNode` populates it.
    ///      `getWorldPosition(0)` would resolve to whatever entity owns
    ///      ID 0 (the first scene entity — `background_sky` for
    ///      `flying-platform-labelle`'s `main`, at `(0, 768)`), routing
    ///      every fresh nav target toward the sky.
    ///   2. `getWorldPosition` (not `getPosition`) on both branches.
    ///      Storages / canteen seats / EOS slots are children of their
    ///      workstations or rooms, so `getPosition` returns local coords
    ///      that don't compare against world-space movement nodes. See
    ///      `movement.md` rule #4.
    ///
    /// Use this from any caller that builds a `NavigationIntent` for a
    /// world entity — currently `production`, `needs_machine`,
    /// `behavior_tree`, and `16_hunger_manager`.
    pub fn targetPosition(game: anytype, target_entity: anytype) Position {
        const Entity = @TypeOf(game.*).EntityType;
        const ecs = &game.active_world.ecs_backend;
        // Fast path: a populated CMN (set by a prior nav, or by the
        // lazy resolve below on an earlier call).
        if (ecs.getComponent(target_entity, components.ClosestMovementNode)) |cmn| {
            if (cmn.node_entity != 0 and legacyCmnUsable(game, target_entity, cmn.*)) {
                const node_entity: Entity = @intCast(cmn.node_entity);
                return game.getWorldPosition(node_entity);
            }
        }
        // No cached node — resolve the destination's nearest graph node
        // on demand and cache it. The CMN sweep (`sweepCmnOnEpochChange`)
        // only maintains CMNs for *navigating* entities (movers, via
        // `navigate`/`requestRepath`); a *destination* entity — a storage
        // or facility that is a nav target but never itself walks — would
        // otherwise keep the empty CMN a prefab declares (`"ClosestMovementNode": {}`)
        // and fall back to its raw, off-graph position (a storage at y=20
        // inside a room, not the y=93 walkway node), which the mover can
        // never reach ("no path to dest"). Lazy-resolving here means every
        // caller gets a reachable node with no game-side `requestRepath`.
        // Memoized: the per-frame arrival-check re-call hits the fast path
        // above after the first resolve, and the sweep re-invalidates on a
        // graph rebuild so a stale node can't survive a topology change.
        const st = findState(game) orelse return game.getWorldPosition(target_entity);
        const entity_id: u64 = @intCast(target_entity);
        const pos = game.getWorldPosition(target_entity);
        if (findNearestNodeForEntity(st, entity_id, pos.x, pos.y)) |nid| {
            const node_pos = st.pf.graph.getPosition(nid);
            const dx = node_pos.x - pos.x;
            const dy = node_pos.y - pos.y;
            const ne = st.node_entities.get(nid) orelse 0;
            if (!st.preparation_enabled) ecs.addComponent(target_entity, components.ClosestMovementNode{
                .node_entity = ne,
                .node_id = nid,
                .distance = @sqrt(dx * dx + dy * dy),
            });
            if (ne != 0) {
                const node_entity: Entity = @intCast(ne);
                return game.getWorldPosition(node_entity);
            }
            return node_pos;
        }
        // Truly off-graph (no node within snap distance) — raw fallback,
        // unchanged v4 behavior.
        return game.getWorldPosition(target_entity);
    }

    /// Get the Controller's live state pointer. Intended for the
    /// plugin-dispatch script that translates the game's request-packet
    /// components (NavigationIntent, NeedsClosestNode) into Controller
    /// mutations — those components are game-owned, so the translation
    /// layer can't live inside the plugin. A `null` return means the
    /// singleton is not attached (e.g. between scenes or pre-setup).
    ///
    /// All graph-query helpers (`nodePosition`, `isNavigating`,
    /// `isReachable`, `nodeEntity`, graph slot iteration) are available
    /// on the `State` via its `pf` field; the dispatch script uses
    /// them to build closest-node queries without re-scanning the ECS.
    pub fn getState(game: anytype) ?*State {
        return findState(game);
    }

    /// Is this entity currently walking — via the graph OR a `moveTo`
    /// straight-line order? (v4: direct moves count; "is it walking"
    /// is the question every caller actually asks.)
    pub fn isNavigating(game: anytype, entity: anytype) bool {
        const st = findState(game) orelse return false;
        const entity_id: u64 = @intCast(entity);
        if (st.isNavigating(entity_id) or st.direct_moves.contains(entity_id) or st.grid_walks.contains(entity_id)) return true;

        // A rebuild can drop a route before advance rehydrates its saved order.
        const Entity = @TypeOf(game.*).EntityType;
        const id: Entity = @intCast(entity_id);
        const ecs = &game.active_world.ecs_backend;
        if (!ecs.entityExists(id)) return false;
        const order = ecs.getComponent(id, Navigating) orelse return false;
        return order.mode == .graph;
    }

    /// Walk-cost between two entities with the game-proven "nearest X"
    /// selector semantics (movement.md, single-sourced here in v4 —
    /// this absorbs the `entityDistance` helper that was triplicated
    /// across production/needs_machine/hunger call sites):
    ///   - graph built → true path cost, `inf` when disconnected
    ///     (an unreachable candidate must lose every distance-min
    ///     comparison, never win via a Euclidean fallback)
    ///   - graph not yet built → Euclidean (startup grace so finders
    ///     don't deadlock before the first node registers)
    /// World positions on both branches (parented entities compare in
    /// world space, movement.md rule #4).
    pub fn walkDistance(game: anytype, from_entity: anytype, to_entity: anytype) f32 {
        const st = findState(game) orelse return euclideanBetween(game, from_entity, to_entity);
        if (st.node_entities.count() == 0) {
            return euclideanBetween(game, from_entity, to_entity);
        }
        return distance(game, from_entity, to_entity) orelse std.math.inf(f32);
    }

    /// Distances from one origin during a synchronous, read-only candidate scan.
    /// Resolves the origin lazily on the first candidate, then reuses its world
    /// position and validated nearest node. Uses the SAME nearest-node cache
    /// and fallback rules as walkDistance, not an unvalidated CMN component.
    ///
    /// Discard before moving/reparenting the origin (or its ancestors), changing
    /// the graph, switching worlds, or advancing the simulation. Targets are
    /// resolved live on each call. Do not retain this query across frames.
    pub fn walkDistancesFrom(game: anytype, from_entity: anytype) WalkDistances(@TypeOf(game), @TypeOf(from_entity)) {
        return .{ .game = game, .from_entity = from_entity };
    }

    pub fn WalkDistances(comptime Game: type, comptime Entity: type) type {
        return struct {
            game: Game,
            from_entity: Entity,
            origin: ?WalkOrigin = null,

            pub fn to(self: *@This(), target_entity: anytype) f32 {
                if (self.origin == null) {
                    self.origin = WalkOrigin.resolve(
                        findState(self.game),
                        @intCast(self.from_entity),
                        self.game.getWorldPosition(self.from_entity),
                    );
                }
                return self.origin.?.distanceTo(self.game, target_entity);
            }
        };
    }

    fn euclideanBetween(game: anytype, a: anytype, b: anytype) f32 {
        const pa = game.getWorldPosition(a);
        const pb = game.getWorldPosition(b);
        const dx = pa.x - pb.x;
        const dy = pa.y - pb.y;
        return @sqrt(dx * dx + dy * dy);
    }

    /// In preparation mode, invalidate and queue the endpoint while retaining
    /// its last published node for debugging. Legacy mode resolves immediately
    /// and removes the component if no node is in range.
    pub fn requestRepath(game: anytype, entity: anytype) void {
        const st = findState(game) orelse return;
        const entity_id: u64 = @intCast(entity);
        const ecs = &game.active_world.ecs_backend;
        if (st.preparation_enabled) {
            if (ecs.getComponent(entity, ClosestMovementNode)) |cmn| cmn.invalidate(.position);
            game.active_world.position_revisions.markPending(entity_id);
            return;
        }
        const pos = game.getWorldPosition(entity);
        if (findNearestNodeForEntity(st, entity_id, pos.x, pos.y)) |nid| {
            const node_pos = st.pf.graph.getPosition(nid);
            const dx = node_pos.x - pos.x;
            const dy = node_pos.y - pos.y;
            ecs.addComponent(entity, ClosestMovementNode{
                .node_entity = st.node_entities.get(nid) orelse 0,
                .node_id = nid,
                .distance = @sqrt(dx * dx + dy * dy),
            });
        } else {
            ecs.removeComponent(entity, ClosestMovementNode);
        }
    }

    /// Number of slots the underlying graph has allocated. Useful for
    /// the dispatch script to detect whether the graph has been built.
    pub fn nodeCount(game: anytype) u32 {
        const st = findState(game) orelse return 0;
        return @intCast(st.node_entities.count());
    }

    /// Return the slice of entity ids currently navigating on the
    /// pending ring. Read-only — callers must NOT mutate.
    ///
    /// Intended for the room-deconstruction drain pass (#320), which
    /// needs to enumerate every in-flight `MovementPath` to count
    /// references to a `Retiring` `NodeId`. The slice is borrowed from a
    /// growable `ArrayList`, so it is invalidated by ANY call
    /// that mutates the ring: `advance` (drains arrivals), `cancel`
    /// (swap-removes), or `navigate` (appends — which may reallocate the
    /// backing buffer and move it). Consume it within the same tick,
    /// before any such call; never cache it across one.
    pub fn pendingEntities(game: anytype) []const u64 {
        const st = findState(game) orelse return &.{};
        return st.pending_entities.items;
    }

    /// Look up the active `MovementPath` for `entity`, or `null` if
    /// the entity isn't currently navigating. Read-only — the path's
    /// slices are owned by the pathfinder and freed when the
    /// navigation settles.
    ///
    /// Intended for the drain pass: scanning
    /// `path.node_path[path.current_index..path.len]` for a
    /// `Retiring` `NodeId` is the per-tick reference-count probe.
    pub fn getMovementPath(game: anytype, entity: anytype) ?*const movement_path.MovementPath {
        const st = findState(game) orelse return null;
        const entity_id: u64 = @intCast(entity);
        return st.pf.getPath(entity_id);
    }

    /// Return whether `node_id` has been tombstoned in the graph.
    /// Stale-node lookups return `true` (an out-of-bounds id is by
    /// definition not live).
    ///
    /// Intended for the `no_path_through_destroyed_node` caretaker
    /// rule.
    pub fn isNodeRemoved(game: anytype, node_id: NodeId) bool {
        const st = findState(game) orelse return true;
        return st.pf.graph.isRemoved(node_id);
    }

    /// Tombstone `node_id` in the underlying graph. The next call to
    /// `advance` will run `maybeRebuildGraph`, which already detects
    /// the staleness and rebuilds; what this accessor adds is the
    /// *same-tick* visibility — `isNodeRemoved` reports `true`
    /// immediately after the call, so a caretaker rule running later
    /// in the same tick (e.g. `no_path_through_destroyed_node`) can
    /// observe path/node mismatches that would otherwise be erased
    /// by the next-frame rebuild's `pending_entities.clearRetainingCapacity()`.
    ///
    /// Intended for the drain pass; pairs with `destroyEntity` on
    /// the matching `MovementNode` entity.
    pub fn removeNode(game: anytype, node_id: NodeId) void {
        const st = findState(game) orelse return;
        st.pf.removeNode(node_id);
        emitGameEvent(game, "pathfinder__node_removed", .{ .node_id = node_id });
    }

    /// Opt in before advance. Graph-input validation and metadata are only
    /// maintained for consumers using prepared endpoints. No game matching API
    /// is changed by this opt-in. Existing worlds rebuild once on next advance.
    pub fn enableEndpointPreparation(game: anytype) void {
        const st = findState(game) orelse return;
        st.preparation_enabled = true;
    }

    /// Pending-only preparation for one fixed union of component types per
    /// world/controller. Shared membership changes trigger discovery; ordinary
    /// movement only enqueues already registered endpoints. Queries stay pure.
    pub fn prepareEndpointDomains(game: anytype, comptime domains: anytype, budget: usize) !PreparationStats {
        const st = findState(game) orelse return .{};
        if (st.preparation_in_flight) return error.PreparationInProgress;
        const tracker = &game.active_world.position_revisions;
        const ecs = &game.active_world.ecs_backend;
        if (!st.domain_watches_ready) {
            inline for (domains) |T| try tracker.watchMembership(game.allocator, T);
            try tracker.watchMembership(game.allocator, MovementNode);
            try tracker.watchMembership(game.allocator, ClosestMovementNode);
            st.domain_watches_ready = true;
        }
        var discovered: usize = 0;
        if (st.domain_revision == null or st.domain_revision.? != tracker.membership_revision) {
            // Commit the revision only after every registration succeeds. OOM
            // leaves the discovery pass retryable and publishes nothing.
            inline for (domains) |T| {
                var view = ecs.view(.{T}, .{});
                defer view.deinit();
                while (view.next()) |entity| {
                    discovered += 1;
                    if (!ecs.hasComponent(entity, MovementNode)) {
                        try tracker.watchChanges(game.allocator, @intCast(entity));
                        const current = if (ecs.getComponent(entity, ClosestMovementNode)) |cmn| preparedStampCurrent(game, st, entity, cmn) else false;
                        if (!current) tracker.markPending(@intCast(entity));
                    }
                }
            }
            st.domain_revision = tracker.membership_revision;
        }
        if (st.domain_graph_epoch != st.graph_epoch) {
            tracker.markAllPending();
            st.domain_graph_epoch = st.graph_epoch;
        }
        const Entity = @TypeOf(game.*).EntityType;
        var participants = struct {
            game: @TypeOf(game),
            pending: @TypeOf(tracker.pendingIterator()),
            pub fn next(self: *@This()) ?Entity {
                while (self.pending.next()) |id| {
                    const entity: Entity = @intCast(id);
                    const backend = &self.game.active_world.ecs_backend;
                    if (backend.entityExists(entity) and !backend.hasComponent(entity, MovementNode)) {
                        inline for (domains) |T| {
                            if (backend.hasComponent(entity, T)) return entity;
                        }
                    }
                    self.game.active_world.position_revisions.unwatchChanges(id);
                }
                return null;
            }
        }{ .game = game, .pending = tracker.pendingIterator() };
        var result = try prepareEndpointBatch(game, &participants, budget);
        result.domain_discovered = discovered;
        st.preparation_stats.domain_discovered = discovered;
        return result;
    }

    /// Joined snapshot + compute phase. Feed a union of game-owned domain views
    /// once per frame after movement. The caller owns/deinitializes the iterator
    /// before calling publishEndpointBatch. No CMN is written here.
    pub fn prepareEndpointBatch(game: anytype, participants: anytype, budget: usize) !PreparationStats {
        const st = findState(game) orelse return .{};
        if (st.preparation_in_flight) return error.PreparationInProgress;
        st.preparation_enabled = true;
        st.preparation_stats = .{};
        st.preparation_snapshots.clearRetainingCapacity();
        try st.preparation_batch.begin(st.allocator, budget);
        if (budget == 0 or !graphInputsCurrent(game, st)) return st.preparation_stats;
        if (!st.pf.prepareDistanceTable()) return st.preparation_stats;
        st.preparation_stats.graph_ready = true;
        try st.preparation_snapshots.ensureTotalCapacityPrecise(st.allocator, budget);
        const ecs = &game.active_world.ecs_backend;
        while (participants.next()) |entity| {
            st.preparation_stats.discovered += 1;
            if (!ecs.entityExists(entity) or ecs.hasComponent(entity, MovementNode)) continue;
            if (ecs.getComponent(entity, ClosestMovementNode)) |cmn| {
                if (preparedStampCurrent(game, st, entity, cmn)) {
                    game.active_world.position_revisions.acknowledge(@intCast(entity), cmn.stamp.position_revision);
                    continue;
                }
            }
            st.preparation_stats.pending += 1;
            st.preparation_batch.consider(@intCast(entity));
        }
        try ensureSearchNodes(st);
        const Entity = @TypeOf(game.*).EntityType;
        // Snapshot every selected entity before searching or publishing any.
        // OOM can register revision tokens, but cannot publish a partial batch.
        for (st.preparation_batch.selected.items) |id| {
            const entity: Entity = @intCast(id);
            _ = try game.trackPositionRevision(entity);
            const stamp = endpointStamp(game, st, entity) orelse continue;
            st.preparation_snapshots.appendAssumeCapacity(.{
                .entity = id,
                .stamp = stamp,
                .position = game.getWorldPosition(entity),
            });
        }
        for (st.preparation_snapshots.items) |*snapshot| {
            const entity: Entity = @intCast(snapshot.entity);
            if (ecs.getComponent(entity, ClosestMovementNode)) |cmn| {
                if (reusePreparedResolution(st, cmn, snapshot.stamp, snapshot.position)) |resolution| {
                    snapshot.resolution = resolution;
                    snapshot.search = false;
                    st.preparation_stats.reused_endpoints += 1;
                    continue;
                }
            }
            st.preparation_stats.nearest_searches += 1;
        }
        var job = SearchJob{ .nodes = st.search_nodes.items, .endpoints = st.preparation_snapshots.items };
        if (st.preparation_worker) {
            st.preparation_stats.worker_executed = game.active_world.snapshot_executor.run(&job, job.endpoints.len, SearchJob.run);
        } else SearchJob.run(&job, 0, job.endpoints.len);
        st.preparation_stats.selected = st.preparation_batch.selected.items.len;
        st.preparation_stats.discarded = st.preparation_stats.selected - st.preparation_snapshots.items.len;
        st.preparation_in_flight = true;
        return st.preparation_stats;
    }

    /// Abort before publication (for example when cancelling a frame). No CMNs
    /// were exposed and the continuation cursor does not consume a turn.
    pub fn cancelEndpointBatch(game: anytype) void {
        const st = findState(game) orelse return;
        st.preparation_in_flight = false;
        st.preparation_snapshots.clearRetainingCapacity();
        st.preparation_batch.selected.clearRetainingCapacity();
        st.preparation_batch.budget = 0;
        st.preparation_stats = .{};
    }

    /// Same-frame publication barrier. Validate world, entity, transform and
    /// graph inputs, then publish in the selected order. No asynchronous work
    /// exists in this implementation; no result is exposed during computation.
    pub fn publishEndpointBatch(game: anytype) PreparationStats {
        const st = findState(game) orelse return .{};
        if (!st.preparation_in_flight) return .{};
        defer {
            st.preparation_in_flight = false;
            st.preparation_snapshots.clearRetainingCapacity();
            st.preparation_batch.finish();
        }
        const graph_ready = graphInputsCurrent(game, st) and !st.pf.graph.dirty and st.pf.fw != null;
        st.preparation_stats.graph_ready = graph_ready;
        const Entity = @TypeOf(game.*).EntityType;
        const ecs = &game.active_world.ecs_backend;
        for (st.preparation_snapshots.items) |snapshot| {
            const entity: Entity = @intCast(snapshot.entity);
            if (graph_ready) {
                if (endpointStamp(game, st, entity)) |stamp| {
                    // A CMN already current for these inputs was published
                    // after this batch was staged (a known placement, a
                    // walker's anchor): it is newer than the staged result.
                    const newer = if (ecs.getComponent(entity, ClosestMovementNode)) |old| old.current(stamp) else false;
                    if (!newer and !ecs.hasComponent(entity, MovementNode)) {
                        var cmn = if (ecs.getComponent(entity, ClosestMovementNode)) |old| old.* else ClosestMovementNode{};
                        if (cmn.publish(snapshot.stamp, stamp, snapshot.resolution)) {
                            ecs.addComponent(entity, cmn);
                            game.active_world.position_revisions.acknowledge(snapshot.entity, stamp.position_revision);
                            st.preparation_stats.published += 1;
                            if (snapshot.resolution == null) st.preparation_stats.off_graph += 1;
                            continue;
                        }
                    }
                }
            }
            st.preparation_stats.discarded += 1;
        }
        return st.preparation_stats;
    }

    fn endpointStamp(game: anytype, st: *State, entity: anytype) ?ClosestMovementNode.Stamp {
        if (!game.active_world.ecs_backend.entityExists(entity)) return null;
        const revision = game.positionRevision(entity) orelse return null;
        return .{
            .world_revision = st.preparation_world,
            // The complete ECS handle, including generation, is the identity.
            .entity_id = @intCast(entity),
            .position_revision = revision,
            .position_slot = game.positionRevisionSlot(entity) orelse return null,
            .graph_revision = st.graph_epoch,
        };
    }

    /// Runs only in preparation/advance, never in a distance query. Compare
    /// actual ECS inputs, including ancestor movement and authored edge edits.
    fn graphInputsCurrent(game: anytype, st: *State) bool {
        if (!st.nodes_registered or st.graph_epoch == 0) return false;
        if (st.graph_dependency_revision == null or st.graph_dependency_revision.? != game.dependencyRevision()) return false;
        if (st.graph_inputs.count() != st.node_entities.count()) return false;
        const ecs = &game.active_world.ecs_backend;
        var view = ecs.view(.{MovementNode}, .{});
        defer view.deinit();
        var count: usize = 0;
        while (view.next()) |entity| {
            const node = ecs.getComponent(entity, MovementNode).?.node_id;
            if (st.node_entities.get(node) != @as(u64, @intCast(entity)) or st.pf.graph.isRemoved(node)) return false;
            const old = st.graph_inputs.get(node) orelse return false;
            const pos = game.getWorldPosition(entity);
            const link: ?MovementLink = if (ecs.getComponent(entity, MovementLink)) |value| value.* else null;
            if (!std.meta.eql(old.position, pos) or old.stair != ecs.hasComponent(entity, MovementStair) or !std.meta.eql(old.link, link)) return false;
            count += 1;
        }
        return count == st.node_entities.count();
    }

    /// Per-frame advancement of in-flight navigations.
    ///
    /// Not auto-called — a one-line plugin-shipped script at
    /// `libs/pathfinder/scripts/playing/01_advance.zig` invokes this so
    /// tick ordering stays visible in `scripts/playing/`. The plugin
    /// block runs after the game's own `scripts/playing/*` block, so
    /// game scripts have already emitted this tick's `navigate` /
    /// `cancel` calls before `advance` sweeps the pathfinder.
    ///
    /// Responsibilities kept inside the plugin:
    ///   - lazy graph construction the first time MovementNodes appear
    ///   - stale-graph rebuild after scene swaps
    ///   - ticking the underlying Floyd-Warshall pathfinder
    ///   - arrival detection (drains the pending ring, fires the
    ///     plugin's arrival side-effects — the game's dispatch script
    ///     observes via `isNavigating` and reacts accordingly)
    pub fn advance(game: anytype, dt: f32) void {
        const st = findState(game) orelse return;
        if (st.pf.ticking) return;

        maybeRebuildGraph(game, st);
        sweepCmnOnEpochChange(st, game);
        rehydrateNavigating(st, game);
        advanceNavigation(st, game, dt);
        advanceDirectMoves(st, game, dt);
        if (flushGrid(st, game)) advanceGrid(st, game, dt);
        processArrivals(game, st);
        pruneNearestNodeCache(game, st);
    }

    /// Drop `nearest_node_cache` entries for entities that no longer
    /// exist (#493). The cache is keyed by entity id and populated
    /// lazily by `findNearestNodeForEntity` for EVERY entity that ever
    /// flows through `distance()` — workers, storages, items, beds,
    /// seats. Those entities churn constantly (items consumed, bandits
    /// killed, rooms demolished, corpses composted), but until now the
    /// cache was only ever cleared wholesale on a graph rebuild
    /// (`reset`) or, per-entry, on an OOM fallback in
    /// `findNearestNodeForEntity`. A long-running colony with heavy
    /// item/bandit churn therefore accumulated a dead entry per
    /// destroyed entity forever — unbounded growth that a graph rebuild
    /// only intermittently reclaims.
    ///
    /// The Controller can't observe arbitrary game-side `destroyEntity`
    /// calls across the module boundary (there's no central despawn
    /// hook the plugin subscribes to — `processArrivals` already relies
    /// on the same `entityExists` probe to drain the pending ring on
    /// entity death). So we sweep here once per tick: cheap relative to
    /// the navigation tick it rides alongside, and it bounds the cache
    /// to the live entity set rather than the high-water mark of every
    /// entity that ever queried a distance.
    ///
    /// Two-pass (collect dead keys, then remove) because removing from
    /// an `AutoHashMap` while iterating its `keyIterator` is unsafe.
    /// The scratch list is the State's persistent `cache_prune_scratch`
    /// (cleared, not freed, each tick) so steady state is zero-alloc.
    fn pruneNearestNodeCache(game: anytype, st: *State) void {
        if (st.nearest_node_cache.count() == 0) return;
        const ecs = &game.active_world.ecs_backend;
        const Entity = @TypeOf(game.*).EntityType;
        const AliveProbe = struct {
            ecs_ptr: @TypeOf(ecs),
            pub fn alive(self: @This(), entity_id: u64) bool {
                const entity: Entity = @intCast(entity_id);
                return self.ecs_ptr.entityExists(entity);
            }
        };
        pruneNearestNodeCacheBy(st, AliveProbe{ .ecs_ptr = ecs });
    }

    /// Explicitly (re)build the graph from MovementNode + MovementStair
    /// entities currently in the active world. Call after the host
    /// app has torn down and recreated the movement-node set (e.g.
    /// save/load). Idempotent: silently no-ops if the graph is already
    /// up to date with the current entity set.
    pub fn rebuildGraph(game: anytype) void {
        const st = findState(game) orelse return;
        if (st.pf.ticking) {
            st.graph_rebuild_pending = true;
            return;
        }
        rebuildGraphInState(game, st);
    }

    fn rebuildGraphInState(game: anytype, st: *State) void {
        st.graph_rebuild_pending = false;
        snapshotSegments(st);
        st.reset(st.allocator);
        buildGraphIntoState(game, st);
    }

    /// Before a rebuild drops every live route, remember the waypoint
    /// each graph walker was heading to, so `rehydrateNavigating`
    /// resumes that segment (#60). Without it the re-issue resolves the
    /// nearest node at or below the walker: on a downward segment
    /// that's the destination (a snap, a jump), elsewhere it can be a
    /// node behind it or beside the segment (a walk back, or off it).
    /// An allocation failure only loses the hint: those walkers fall
    /// back to the nearest-node re-issue.
    ///
    /// Hints from an earlier rebuild are kept, not cleared: two rebuilds
    /// can land before the next `advance` (an explicit one, then a node
    /// count change), and the second sees no live routes, since the
    /// first dropped them. A live route overwrites its walker's hint.
    fn snapshotSegments(st: *State) void {
        for (st.pf.active.keys(), st.pf.active.values()) |id, entry| {
            const path = entry.path;
            if (path.current_index >= path.len) continue;
            st.resume_at.put(st.allocator, id, path.positions[path.current_index]) catch return;
        }
    }

    // ------------------------------------------------------------------
    // Graph construction
    // ------------------------------------------------------------------

    fn buildGraphIntoState(game: anytype, st: *State) void {
        const ecs = &game.active_world.ecs_backend;
        st.graph_dependency_revision = null;
        var watches_ok = st.preparation_enabled;
        if (st.preparation_enabled) {
            game.watchComponentDependency(MovementNode) catch {
                watches_ok = false;
            };
            game.watchComponentDependency(MovementStair) catch {
                watches_ok = false;
            };
            game.watchComponentDependency(MovementLink) catch {
                watches_ok = false;
            };
        }
        var view = ecs.view(.{MovementNode}, .{});
        defer view.deinit();

        while (view.next()) |entity| {
            if (st.preparation_enabled) game.watchPositionDependency(entity) catch {
                watches_ok = false;
            };
            // World position, not local: movement nodes declared
            // inside a room prefab (`Room.movement_nodes`) end up as
            // children of the room entity, so `getPosition` returns
            // room-local coordinates. Queries (`findNearestNodeInState`
            // via `processPendingRepath`) feed `getWorldPosition`
            // for the storage/worker, so storing the graph at world
            // keeps both sides in the same frame. Previously the
            // frame mismatch caused topmost-shelf slots to fail
            // their 60-px arrival check after pathing to a node
            // whose local-vs-world delta exceeded the slack. See
            // the second half of #424.
            const pos = game.getWorldPosition(entity);
            const is_stair = ecs.hasComponent(entity, MovementStair);
            const node_id = st.pf.addNode(.{ .x = pos.x, .y = pos.y }, is_stair) catch |err| {
                log.err("addNode failed at ({d},{d}): {}", .{ pos.x, pos.y, err });
                continue;
            };
            // Reflect the pathfinder's assigned node_id back onto the
            // component so gizmos and other readers see the same ID
            // as the library's log output. Preserved from PR #206.
            if (ecs.getComponent(entity, MovementNode)) |mn| {
                mn.node_id = node_id;
            }
            const entity_id: u64 = @intCast(entity);
            st.node_entities.put(st.allocator, node_id, entity_id) catch |err| {
                log.err("failed to track node {d}: {}", .{ node_id, err });
            };
            if (st.preparation_enabled) {
                const old_len = st.registered_entities.items.len;
                if (st.registered_entities.resize(st.allocator, @as(usize, node_id) + 1)) |_| {
                    @memset(st.registered_entities.items[old_len..], null);
                    st.registered_entities.items[node_id] = entity_id;
                } else |_| {
                    // Optional fast index: the canonical registration map remains
                    // usable. Allocation failure must not invalidate graph watches.
                }
                st.graph_inputs.put(st.allocator, node_id, .{
                    .position = pos,
                    .stair = is_stair,
                    .link = if (ecs.getComponent(entity, MovementLink)) |link| link.* else null,
                }) catch {}; // Missing metadata prevents publication; retry on advance.
            }
        }

        // Second pass, once every node is in: authored links. Adding them
        // after the auto-connect also keeps a later node's in-between
        // pruning from ever seeing them mid-build.
        // A link dropped for lack of memory leaves the dependency revision
        // unset, so the next `advance` rebuilds and retries it.
        if (!linkAuthoredEdges(game, st)) watches_ok = false;

        st.nodes_registered = st.node_entities.count() > 0;
        if (watches_ok) st.graph_dependency_revision = game.dependencyRevision();
        if (st.nodes_registered) {
            log.info("graph built: {d} nodes (Floyd-Warshall)", .{st.node_entities.count()});
        }
        // Bump the rebuild epoch so consumers know cached node
        // assignments went stale — see #424. Bumped even when no nodes
        // ended up registered, so a transition from "had nodes" → "all
        // nodes removed" still counts as a change observers can react
        // to. The event is the push twin of the `graphEpoch()` poll
        // (v4); the plugin's own CMN sweep keys off the same counter.
        st.graph_epoch += 1;
        emitGameEvent(game, "pathfinder__graph_rebuilt", .{ .epoch = st.graph_epoch });
    }

    /// False when a link failed for a transient reason (out of memory).
    /// Links whose target is missing or invalid are authoring errors: they
    /// are logged and do not count as a failure.
    fn linkAuthoredEdges(game: anytype, st: *State) bool {
        var complete = true;
        const ecs = &game.active_world.ecs_backend;
        var view = ecs.view(.{ MovementNode, MovementLink }, .{});
        defer view.deinit();

        while (view.next()) |entity| {
            const from = ecs.getComponent(entity, MovementNode).?.node_id;
            // `node_id` is only this build's if the first pass registered
            // this entity (addNode can fail).
            const entity_id: u64 = @intCast(entity);
            if (st.node_entities.get(from) != entity_id) continue;
            const link = ecs.getComponent(entity, MovementLink).?;
            const pos = game.getWorldPosition(entity);
            const target: Position = .{ .x = pos.x + link.dx, .y = pos.y + link.dy };
            const to = st.pf.graph.nearestNodeWithin(target, LINK_TOLERANCE) orelse {
                log.warn("MovementLink from ({d},{d}): no node within {d} px of ({d},{d})", .{ pos.x, pos.y, LINK_TOLERANCE, target.x, target.y });
                continue;
            };
            st.pf.addLink(from, to) catch |err| {
                log.err("addLink ({d},{d}) -> ({d},{d}) failed: {}", .{ pos.x, pos.y, target.x, target.y, err });
                if (err == error.OutOfMemory) complete = false;
            };
        }
        return complete;
    }

    fn countMovementNodes(game: anytype) u32 {
        var view = game.active_world.ecs_backend.view(.{MovementNode}, .{});
        defer view.deinit();
        var n: u32 = 0;
        while (view.next()) |_| n += 1;
        return n;
    }

    /// The graph no longer matches the world's MovementNode set.
    ///
    /// The live count catches additions and removals (v4: a newly built
    /// room or carcase spawning nodes used to need a game-side
    /// `PathfinderRebuild` marker). With an equal count, every tracked
    /// node must still be a MovementNode entity: that catches a swapped
    /// set, nodes removed and others added in the same frame, which the
    /// count alone, and the old first-node-exists probe, both missed
    /// (FP Trello 2myCi3yH). Equal count + every tracked node alive
    /// means the same set, since entity ids are unique.
    fn nodeSetChanged(game: anytype, st: *State) bool {
        const ecs = &game.active_world.ecs_backend;
        const Entity = @TypeOf(game.*).EntityType;
        const Probe = struct {
            ecs_ptr: @TypeOf(ecs),
            pub fn isNode(self: @This(), entity_id: u64) bool {
                const e: Entity = @intCast(entity_id);
                return self.ecs_ptr.entityExists(e) and self.ecs_ptr.hasComponent(e, MovementNode);
            }
        };
        return trackedNodesDiffer(st.node_entities.values(), countMovementNodes(game), Probe{ .ecs_ptr = ecs });
    }

    /// Rebuild the graph when the node set changed. Runs at the top of
    /// `advance`, and of every fresh `navigate`: nodes spawned earlier in
    /// the same frame (a section's catwalk, a new room) would otherwise
    /// be invisible until the next `advance`, and a `navigate` toward
    /// them came back `.rejected` / `no_nearby_node` (FP Trello
    /// 2myCi3yH; #1123 worked around it for the turbine repairer only).
    /// Bursts still rebuild once: the first caller after a change
    /// rebuilds, later ones find the set unchanged.
    ///
    /// Walkers whose routes the rebuild drops resume on the next
    /// `advance` (`snapshotSegments` + `rehydrateNavigating`), as after
    /// a rebuild there. The check visits the nodes on each fresh order.
    fn maybeRebuildGraph(game: anytype, st: *State) void {
        // The rc line's prepared queries also rebuild when the graph's
        // inputs (node positions, links) moved without the set changing.
        const inputs_changed = st.preparation_enabled and countMovementNodes(game) > 0 and !graphInputsCurrent(game, st);
        if (st.graph_rebuild_pending or nodeSetChanged(game, st) or inputs_changed) rebuildGraphInState(game, st);
    }

    // ------------------------------------------------------------------
    // Movement tick + arrivals
    // ------------------------------------------------------------------

    fn advanceNavigation(st: *State, game: anytype, dt: f32) void {
        var ctx = GameCtx(@TypeOf(game)){ .game = game, .st = st };
        st.pf.tick(&ctx, dt);
    }

    /// Walk every in-flight `moveTo` straight-line order: clamp-move
    /// toward the target, settle on arrival. Same kinematics as the
    /// game-side walker this absorbed (min(speed·dt, dist), no
    /// overshoot, `DIRECT_ARRIVAL_RADIUS` arrival).
    fn advanceDirectMoves(st: *State, game: anytype, dt: f32) void {
        if (st.direct_moves.count() == 0) return;
        const Entity = @TypeOf(game.*).EntityType;
        const ecs = &game.active_world.ecs_backend;

        // Settles are collected and processed after the iteration —
        // `settleArrival` mutates components and `fetchSwapRemove`
        // reorders the map, neither safe mid-iteration.
        var settled: std.ArrayList(u64) = .empty;
        defer settled.deinit(st.allocator);

        for (st.direct_moves.keys(), st.direct_moves.values()) |entity_id, dm| {
            const entity: Entity = @intCast(entity_id);
            if (!ecs.entityExists(entity)) {
                settled.append(st.allocator, entity_id) catch break;
                continue;
            }
            const pos = game.getPosition(entity);
            switch (directStep(pos, dm.target, dm.speed, dt)) {
                .arrived => settled.append(st.allocator, entity_id) catch break,
                .move => |next| {
                    game.setPosition(entity, next);
                    if (st.preparation_enabled) {
                        publishDirectEndpoint(game, st, entity) catch {};
                    }
                },
            }
        }

        for (settled.items) |entity_id| {
            _ = st.direct_moves.swapRemove(entity_id);
            const entity: Entity = @intCast(entity_id);
            if (ecs.entityExists(entity)) {
                settleArrival(game, st, entity_id, null, null);
            }
        }
    }

    /// Re-issue persisted walk orders the live tracker doesn't know
    /// about. The tracker state (`ControllerState`) is `.transient`
    /// while `Navigating` is `.saveable` — after a load, entities
    /// carry their orders but the pathfinder has no routes for them.
    /// A re-issue that no longer resolves (graph changed under the
    /// save) settles as a failure so the order can't dangle forever.
    fn rehydrateNavigating(st: *State, game: anytype) void {
        // The segment hints are for the re-issue right after a rebuild,
        // never a later one.
        defer st.resume_at.clearRetainingCapacity();
        const Entity = @TypeOf(game.*).EntityType;
        const ecs = &game.active_world.ecs_backend;

        var orphans: std.ArrayList(u64) = .empty;
        defer orphans.deinit(st.allocator);
        {
            var view = ecs.view(.{Navigating}, .{});
            defer view.deinit();
            while (view.next()) |entity| {
                const id: u64 = @intCast(entity);
                if (st.pf.isNavigating(id)) continue;
                if (st.direct_moves.contains(id)) continue;
                if (st.grid_walks.contains(id)) continue;
                orphans.append(st.allocator, id) catch break;
            }
        }

        for (orphans.items) |id| {
            const entity: Entity = @intCast(id);
            const nav = ecs.getComponent(entity, Navigating) orelse continue;
            const target = Position{ .x = nav.target_x, .y = nav.target_y };
            switch (nav.mode) {
                .grid => {
                    if (st.grid == null and !st.grid_rebuild_pending) {
                        settleFailed(game, id, .no_path);
                        continue;
                    }
                    switch (navigateGrid(game, st, entity, .{ .point = target }, false)) {
                        .accepted, .redundant, .deferred => {},
                        .rejected => settleFailed(game, id, .no_path),
                    }
                },
                .direct => {
                    if (!st.nodes_registered and st.grid == null) continue;
                    _ = moveTo(game, entity, target);
                },
                .graph => switch (navigateWith(game, entity, target, .{
                    .resume_at = st.resume_at.get(id),
                    .walk_same_node = true,
                })) {
                    .accepted, .redundant => {},
                    // Deferred is transient (graph mid-rebuild) — keep the
                    // order, retry next tick.
                    .deferred => {},
                    .rejected => |r| settleFailed(game, id, switch (r) {
                        .no_path => .no_path,
                        .no_nearby_node => .no_nearby_node,
                        else => .navigate_error,
                    }),
                },
            }
        }
    }

    fn replanGrid(st: *State, game: anytype, bounds: ?grid_algo.Bounds, all: bool) void {
        const Entity = @TypeOf(game.*).EntityType;
        const ecs = &game.active_world.ecs_backend;
        var i: usize = 0;
        while (i < st.grid_walks.count()) {
            const id = st.grid_walks.keys()[i];
            const entity: Entity = @intCast(id);
            if (!ecs.entityExists(entity)) {
                st.cancelGrid(id);
                continue;
            }
            const walk = st.grid_walks.values()[i];
            const order = ecs.getComponent(entity, Navigating);
            const pos = ecs.getComponent(entity, Position);
            if (st.grid == null or order == null or pos == null) {
                st.cancelGrid(id);
                settleFailed(game, id, .path_invalidated);
                continue;
            }
            const grid = st.grid.?;
            var affected = all or (if (walk.adjacent) |target| st.grid_dirty_batch.contains(target) else false);
            if (!affected and bounds != null) {
                var from = pos.?.*;
                for (walk.points[walk.next..]) |to| {
                    if (grid.segment(from, to, bounds).dirty) {
                        affected = true;
                        break;
                    }
                    from = to;
                }
            }
            if (!affected) {
                i += 1;
                continue;
            }
            const target: GridTarget = if (walk.adjacent) |adjacent| .{ .adjacent = adjacent } else .{ .point = .{ .x = order.?.target_x, .y = order.?.target_y } };
            const next = planGrid(grid, st.allocator, pos.?.*, target, false) catch null;
            const replacement = next orelse {
                st.cancelGrid(id);
                settleFailed(game, id, .path_invalidated);
                continue;
            };
            st.allocator.free(walk.points);
            st.grid_walks.values()[i] = replacement;
            const goal = grid.center(replacement.goal);
            order.?.target_x = goal.x;
            order.?.target_y = goal.y;
            i += 1;
        }
    }

    fn advanceGrid(st: *State, game: anytype, dt: f32) void {
        if (!(dt > 0 and std.math.isFinite(dt))) return;
        const Entity = @TypeOf(game.*).EntityType;
        const ecs = &game.active_world.ecs_backend;
        var i: usize = 0;
        while (i < st.grid_walks.count()) {
            // A previous walk's position hook may have queued new footprints.
            if (!flushGrid(st, game)) return;
            if (i >= st.grid_walks.count()) return;
            const grid = st.grid orelse return;
            const id = st.grid_walks.keys()[i];
            const walk = &st.grid_walks.values()[i];
            const entity: Entity = @intCast(id);
            if (!ecs.entityExists(entity)) {
                st.cancelGrid(id);
                continue;
            }
            const pos = ecs.getComponent(entity, Position) orelse {
                st.cancelGrid(id);
                settleFailed(game, id, .path_invalidated);
                continue;
            };
            var from = pos.*;
            const speed = speedOf(game, entity);
            var budget = if (std.math.isFinite(speed)) @max(0, dt * speed) else 0;
            var invalid = false;
            while (walk.next < walk.points.len and budget > 0) {
                const to = walk.points[walk.next];
                if (!grid.walkSegment(from, to, null, if (walk.next == 0) walk.escape_from else null).valid) {
                    invalid = true;
                    break;
                }
                const length = types.distanceBetween(from, to);
                if (length <= budget) {
                    from = to;
                    budget -= length;
                    walk.next += 1;
                } else {
                    const t = budget / length;
                    from = .{ .x = from.x + (to.x - from.x) * t, .y = from.y + (to.y - from.y) * t };
                    break;
                }
            }
            if (invalid) {
                st.cancelGrid(id);
                settleFailed(game, id, .path_invalidated);
                continue;
            }
            const arrived = walk.next == walk.points.len;
            const goal = walk.goal;
            if (arrived) st.cancelGrid(id);
            if (!std.meta.eql(pos.*, from)) game.setPosition(entity, from);
            if (arrived) {
                // A synchronous position hook may have issued a new order.
                if (!isNavigating(game, entity)) settleGridArrival(game, st, id, grid, goal);
            }
            if (i < st.grid_walks.count() and st.grid_walks.keys()[i] == id) i += 1;
        }
        _ = flushGrid(st, game);
    }

    /// Epoch-change CMN invalidation (moved in from the game-side
    /// dispatch in v4): when the graph is rebuilt, every cached
    /// `ClosestMovementNode` may point at a node that no longer exists
    /// or is no longer optimal. Drop them all; arrivals and
    /// `requestRepath` re-resolve lazily.
    ///
    /// Preserve the last node for debugging after opting into preparation.
    /// Legacy-only consumers retain their existing destructive sweep behavior.
    fn sweepCmnOnEpochChange(st: *State, game: anytype) void {
        if (st.graph_epoch == st.last_cmn_epoch) return;
        const Entity = @TypeOf(game.*).EntityType;
        const ecs = &game.active_world.ecs_backend;

        if (st.preparation_enabled) {
            var view = ecs.view(.{ClosestMovementNode}, .{});
            defer view.deinit();
            while (view.next()) |entity| {
                const cmn = ecs.getComponent(entity, ClosestMovementNode) orelse continue;
                // A CMN already published against this graph (a domain pass
                // between an explicit rebuild and this advance) is current.
                if (cmn.status != .pending and cmn.stamp.world_revision == st.preparation_world and
                    cmn.stamp.graph_revision == st.graph_epoch) continue;
                cmn.invalidate(.graph);
            }
            st.last_cmn_epoch = st.graph_epoch;
            return;
        }
        var holders: std.ArrayList(u64) = .empty;
        defer holders.deinit(st.allocator);
        var collected_all = true;
        {
            var view = ecs.view(.{ClosestMovementNode}, .{});
            defer view.deinit();
            while (view.next()) |entity| {
                holders.append(st.allocator, @intCast(entity)) catch {
                    collected_all = false;
                    break;
                };
            }
        }
        for (holders.items) |id| ecs.removeComponent(@as(Entity, @intCast(id)), ClosestMovementNode);
        if (collected_all) st.last_cmn_epoch = st.graph_epoch;
    }

    /// A retained prepared/sweep-invalidated CMN is not the legacy navigation
    /// cache. Do not let targetPosition dereference its stale debugging node.
    fn legacyCmnUsable(game: anytype, entity: anytype, cmn: ClosestMovementNode) bool {
        if (!cmn.stamp.valid() and cmn.invalidation == .none) return true;
        if (comptime @hasDecl(@TypeOf(game.*), "positionRevision")) {
            const st = findState(game) orelse return false;
            const stamp = endpointStamp(game, st, entity) orelse return false;
            if (!cmn.ready(stamp) or st.pf.graph.isRemoved(cmn.node_id)) return false;
            if (st.node_entities.get(cmn.node_id) != cmn.node_entity) return false;
            const node: @TypeOf(game.*).EntityType = @intCast(cmn.node_entity);
            const ecs = &game.active_world.ecs_backend;
            if (!ecs.entityExists(node)) return false;
            const registration = ecs.getComponent(node, MovementNode) orelse return false;
            return registration.node_id == cmn.node_id;
        }
        return false;
    }

    /// Drain the pending ring of entities whose pathfinder navigation
    /// has settled (arrived, destroyed, or cancelled externally).
    /// Removes them from the ring so `isNavigating` returns false.
    /// Pure bookkeeping in v4 — the observable side effects (the
    /// `pathfinder__arrived`/`navigation_failed` events, CMN refresh,
    /// `Navigating` removal) fire from the tick's settle callbacks;
    /// destroyed entities need none (their components die with them).
    fn processArrivals(game: anytype, st: *State) void {
        const ecs = &game.active_world.ecs_backend;
        const Entity = @TypeOf(game.*).EntityType;

        var i: usize = 0;
        while (i < st.pending_entities.items.len) {
            const entity_id = st.pending_entities.items[i];
            const entity: Entity = @intCast(entity_id);

            if (!ecs.entityExists(entity)) {
                st.pf.cancel(entity_id);
                st.removePending(i);
                continue;
            }

            if (!st.pf.isNavigating(entity_id)) {
                // pathfinder dropped the entity (arrived, graph
                // invalidated, or explicit cancel). Just drain the ring
                // — the dispatch script observes the state change.
                st.removePending(i);
            } else {
                i += 1;
            }
        }
    }

    // ------------------------------------------------------------------
    // Internals
    // ------------------------------------------------------------------

    fn findStateEntity(game: anytype) ?@TypeOf(game.*).EntityType {
        var view = game.active_world.ecs_backend.view(.{ControllerState}, .{});
        defer view.deinit();
        return view.next();
    }

    fn findState(game: anytype) ?*State {
        const entity = findStateEntity(game) orelse return null;
        const cs = game.active_world.ecs_backend.getComponent(entity, ControllerState) orelse return null;
        if (cs.state_ptr == 0) return null;
        return @ptrFromInt(cs.state_ptr);
    }
};

// ============================================================================
// Shared helpers
// ============================================================================

/// Pure core of `Controller.nodeSetChanged`: `tracked` (the graph's
/// node entities) differs from the world's set of `live_count` nodes, as
/// `probe.isNode(entity_id)` sees it. Equal counts with every tracked
/// node still a node means the same set (entity ids are unique). Public
/// for the unit tests.
pub fn trackedNodesDiffer(tracked: []const u64, live_count: u32, probe: anytype) bool {
    if (tracked.len != live_count) return true;
    for (tracked) |id| {
        if (!probe.isNode(id)) return true;
    }
    return false;
}

/// Prune `nearest_node_cache` entries whose entity is no longer alive,
/// as judged by `probe.alive(entity_id) bool` (#493). Two-pass: collect
/// the dead keys into the State's persistent `cache_prune_scratch` (an
/// `AutoHashMap`'s `keyIterator` is invalidated by `remove`), then drop
/// them. Steady-state zero-alloc — the scratch is cleared, not freed.
///
/// Extracted from `Controller.pruneNearestNodeCache` so the prune logic
/// is unit-testable against a synthetic `State` + predicate without a
/// live game/ECS backend (see `tests/controller_cache_test.zig`).
pub fn pruneNearestNodeCacheBy(st: *State, probe: anytype) void {
    st.cache_prune_scratch.clearRetainingCapacity();
    var it = st.nearest_node_cache.keyIterator();
    while (it.next()) |key_ptr| {
        if (!probe.alive(key_ptr.*)) {
            // OOM here just defers the prune to a later tick — the dead
            // entry stays one more frame, never a correctness issue (a
            // stale entry is only ever read after an `entityExists`-gated
            // lookup re-validates the entity in the caller's path).
            st.cache_prune_scratch.append(st.allocator, key_ptr.*) catch break;
        }
    }
    for (st.cache_prune_scratch.items) |dead_id| {
        _ = st.nearest_node_cache.remove(dead_id);
    }
}

/// Private resolved origin for a read-only scan. Both successful and failed
/// resolutions are reused only for the lifetime of that scan; no new persistent
/// cache or invalidation policy is introduced.
const WalkOrigin = union(enum) {
    euclidean: Position,
    graph: struct { state: *State, node: NodeId },
    off_graph,

    fn resolve(state: ?*State, entity_id: u64, position: Position) WalkOrigin {
        const st = state orelse return .{ .euclidean = position };
        if (st.node_entities.count() == 0) return .{ .euclidean = position };
        const node = findNearestNodeForEntity(st, entity_id, position.x, position.y) orelse return .off_graph;
        return .{ .graph = .{ .state = st, .node = node } };
    }

    fn distanceTo(self: WalkOrigin, game: anytype, entity: anytype) f32 {
        // Match distance's early return: an off-graph origin never resolves
        // the target, so it must not populate the target's cache either.
        if (self == .off_graph) return std.math.inf(f32);
        return self.distanceToPosition(@intCast(entity), game.getWorldPosition(entity));
    }

    fn distanceToPosition(self: WalkOrigin, entity_id: u64, position: Position) f32 {
        return switch (self) {
            .off_graph => std.math.inf(f32),
            .euclidean => |origin| blk: {
                const dx = origin.x - position.x;
                const dy = origin.y - position.y;
                break :blk @sqrt(dx * dx + dy * dy);
            },
            .graph => |origin| blk: {
                const target = findNearestNodeForEntity(origin.state, entity_id, position.x, position.y) orelse
                    break :blk std.math.inf(f32);
                const d = origin.state.pf.distance(origin.node, target);
                break :blk if (d == types.INF) std.math.inf(f32) else d;
            },
        };
    }
};

/// Entity-keyed wrapper over `findNearestNodeInState` that memoises
/// per-entity lookups across calls. Correct for both stationary and
/// moving entities — see `State.nearest_node_cache` for the
/// validity contract. On a cache miss (no entry OR entry exceeded
/// drift bounds) we rescan and overwrite so the cache acts as a
/// position-keyed memoizer rather than a one-shot initializer.
fn findNearestNodeForEntity(st: *State, entity_id: u64, x: f32, y: f32) ?NodeId {
    if (st.nearest_node_cache.get(entity_id)) |cached| {
        if (cachedNearestStillValid(cached, x, y)) return cached.node_id;
    }
    const nid = findNearestNodeInState(st, x, y) orelse return null;
    const node_pos = st.pf.graph.getPosition(nid);
    // On `put` OOM we drop the old entry explicitly so subsequent
    // calls either succeed (re-put with fresh data) or cache-miss
    // into a rescan, rather than keep validating against a stale
    // record we just decided was wrong.
    st.nearest_node_cache.put(entity_id, .{
        .node_id = nid,
        .cached_x = x,
        .cached_y = y,
        .cached_node_y = node_pos.y,
    }) catch {
        _ = st.nearest_node_cache.remove(entity_id);
    };
    return nid;
}

/// Is `cached` still the best answer for a query at (x, y)? Two
/// independent conditions must hold:
///
///   1. The cached node still passes the Y-filter applied by
///      `findNearestNodeInState` at the NEW entity Y — i.e.
///      `cached_node_y <= y + Y_FILTER_EPS`. This is an exact
///      re-application of the filter, not a heuristic, so floor
///      changes are caught precisely instead of approximated by a
///      per-entity Y-drift bound.
///
///   2. The entity has drifted less than `CACHE_POS_THRESHOLD` in
///      the plane since the cached position, so a sibling node on
///      the same floor can't plausibly have overtaken the cached
///      winner (see the 15-px ≈ half-min-node-spacing comment on
///      `CACHE_POS_THRESHOLD`).
///
/// Kept pure so the threshold logic is unit-testable without a live
/// `State` (see `tests/controller_cache_test.zig`).
pub fn cachedNearestStillValid(cached: CachedNearest, x: f32, y: f32) bool {
    if (cached.cached_node_y > y + Y_FILTER_EPS) return false;
    const dx = x - cached.cached_x;
    const dy = y - cached.cached_y;
    return dx * dx + dy * dy < CACHE_POS_THRESHOLD_SQ;
}

/// Reuse is preparation work, never a distance-query fallback. The original
/// sample/radius are retained so small moves cannot accumulate unchecked drift.
fn reusePreparedResolution(st: *State, cmn: *const ClosestMovementNode, stamp: ClosestMovementNode.Stamp, pos: Position) ?ClosestMovementNode.Resolution {
    if (cmn.status == .off_graph or !cmn.stamp.eql(cmn.last_ready_stamp) or cmn.stamp.world_revision != stamp.world_revision or
        cmn.stamp.entity_id != stamp.entity_id or cmn.stamp.graph_revision != stamp.graph_revision or
        cmn.invalidation == .graph or cmn.invalidation == .world) return null;
    if (!Controller.registeredIdentity(st, cmn.node_id, cmn.node_entity)) return null;
    const region = cmn.reuse;
    if (!(region.radius > 0) or !std.math.isFinite(pos.x) or !std.math.isFinite(pos.y)) return null;
    if (@as(f64, pos.y) < region.min_y or @as(f64, pos.y) >= region.max_y) return null;
    const dx = @as(f64, pos.x) - region.x;
    const dy = @as(f64, pos.y) - region.y;
    if (dx * dx + dy * dy >= region.radius * region.radius) return null;
    const node_pos = st.pf.graph.getPosition(cmn.node_id);
    const nx = node_pos.x - pos.x;
    const ny = node_pos.y - pos.y;
    const distance = @sqrt(nx * nx + ny * ny);
    if (!std.math.isFinite(distance) or distance > MAX_NODE_SNAP_DISTANCE or node_pos.y > pos.y + Y_FILTER_EPS) return null;
    return .{ .node_entity = cmn.node_entity, .node_id = cmn.node_id, .distance = distance, .reuse = region };
}

const SearchJob = struct {
    nodes: []const SearchNode,
    endpoints: []EndpointSnapshot,
    fn run(raw: *anyopaque, start: usize, end: usize) void {
        const job: *@This() = @ptrCast(@alignCast(raw));
        for (job.endpoints[start..end]) |*endpoint| {
            if (endpoint.search) endpoint.resolution = resolvePreparedNearest(job.nodes, endpoint.position);
        }
    }
};

/// Same selection/tie order as findNearestNodeInState, with a conservative region
/// where the winner cannot change. Distance differences are 2-Lipschitz: moving
/// less than one quarter of the runner-up gap stays strictly inside that region.
/// Separate Y bounds preserve the eligible node set during horizontal movement.
fn resolvePreparedNearest(nodes: []const SearchNode, pos: Position) ?ClosestMovementNode.Resolution {
    if (!std.math.isFinite(pos.x) or !std.math.isFinite(pos.y)) return null;
    var best: ?SearchNode = null;
    var best_distance: f32 = std.math.inf(f32);
    var best_exact: f64 = std.math.inf(f64);
    var second_exact: f64 = std.math.inf(f64);
    var min_y: f64 = -std.math.inf(f64);
    var max_y: f64 = std.math.inf(f64);
    for (nodes) |node| {
        const point = node.position;
        const boundary = @as(f64, point.y) - Y_FILTER_EPS;
        const padding = 0.00001 * @max(1, @max(@abs(@as(f64, point.y)), @abs(@as(f64, pos.y))));
        if (point.y > pos.y + Y_FILTER_EPS) {
            max_y = @min(max_y, boundary - padding);
            continue;
        }
        min_y = @max(min_y, boundary + padding);
        const dx = point.x - pos.x;
        const dy = point.y - pos.y;
        const distance = @sqrt(dx * dx + dy * dy);
        const ex = @as(f64, point.x) - pos.x;
        const ey = @as(f64, point.y) - pos.y;
        const exact = @sqrt(ex * ex + ey * ey);
        if (distance < best_distance) {
            second_exact = @min(second_exact, best_exact);
            best_distance = distance;
            best_exact = exact;
            best = node;
        } else {
            second_exact = @min(second_exact, exact);
        }
    }
    const node = best orelse return null;
    if (best_distance > MAX_NODE_SNAP_DISTANCE) return null;

    const gap = if (std.math.isFinite(second_exact)) second_exact - best_exact else MAX_NODE_SNAP_DISTANCE;
    // Leave generous room for the f32 arithmetic used by the reference selector.
    const rounding_guard = 0.0001 * @max(1, best_exact);
    return .{
        .node_entity = node.entity,
        .node_id = node.id,
        .distance = best_distance,
        .reuse = .{ .x = pos.x, .y = pos.y, .radius = @max(0, gap * 0.25 - rounding_guard), .min_y = min_y, .max_y = max_y },
    };
}

pub fn findNearestNodeInState(st: *State, x: f32, y: f32) ?NodeId {
    const slots = st.pf.graph.totalSlots();
    if (slots == 0) return null;

    var best: ?NodeId = null;
    var best_dist: f32 = std.math.inf(f32);
    for (0..slots) |i| {
        const nid: NodeId = @intCast(i);
        if (st.pf.graph.isRemoved(nid)) continue;
        const npos = st.pf.graph.getPosition(nid);
        if (npos.y > y + Y_FILTER_EPS) continue; // only at-or-below entity
        const dx = npos.x - x;
        const dy = npos.y - y;
        const dist = @sqrt(dx * dx + dy * dy);
        if (dist < best_dist) {
            best_dist = dist;
            best = nid;
        }
    }
    // Reject snaps farther than MAX_NODE_SNAP_DISTANCE — see the
    // constant's doc comment. Treats entities placed too far from
    // any walkable node as off-graph so `distance` and `navigate`
    // can't silently route through a far-away node.
    if (best_dist > MAX_NODE_SNAP_DISTANCE) return null;
    return best;
}

/// Walk speed for `entity`: its `MovementSpeed`, else `DEFAULT_SPEED`.
fn speedOf(game: anytype, entity: anytype) f32 {
    return if (game.active_world.ecs_backend.getComponent(entity, MovementSpeed)) |ms| ms.speed else DEFAULT_SPEED;
}

/// Whether `pos` is already within `DIRECT_ARRIVAL_RADIUS` of `target`.
fn withinDirectArrival(pos: Position, target: Position) bool {
    const dx = target.x - pos.x;
    const dy = target.y - pos.y;
    return @sqrt(dx * dx + dy * dy) < DIRECT_ARRIVAL_RADIUS;
}

/// One straight-line walk step: arrived when within
/// `DIRECT_ARRIVAL_RADIUS`, else the next position clamped to
/// `min(speed·dt, remaining)` so the walker never overshoots. Pure so
/// the kinematics are unit-testable without a game harness (the same
/// extraction the game-side walker this absorbed had).
pub const DirectStep = union(enum) {
    arrived,
    move: Position,
};

pub fn directStep(pos: Position, target: Position, speed: f32, dt: f32) DirectStep {
    const dx = target.x - pos.x;
    const dy = target.y - pos.y;
    const dist = @sqrt(dx * dx + dy * dy);
    if (dist < DIRECT_ARRIVAL_RADIUS) return .arrived;
    const move_dist = @min(speed * dt, dist);
    return .{ .move = .{
        .x = pos.x + (dx / dist) * move_dist,
        .y = pos.y + (dy / dist) * move_dist,
    } };
}

/// Settle an arrived walk: refresh the entity's CMN to where it now
/// stands, drop the persisted `Navigating` order, and announce via the
/// `pathfinder__arrived` game event (buffered; subscribers see it at
/// end-of-frame dispatch). `goal_node` is null for direct (off-graph)
/// arrivals — the CMN then re-resolves from the arrival position.
fn settleGridArrival(game: anytype, st: *State, id: u64, grid: grid_mod.Grid, cell: grid_algo.Cell) void {
    const entity: @TypeOf(game.*).EntityType = @intCast(id);
    const ecs = &game.active_world.ecs_backend;
    if (!ecs.entityExists(entity)) return;
    ecs.removeComponent(entity, Navigating);
    ecs.removeComponent(entity, ClosestMovementNode);
    _ = st.nearest_node_cache.remove(id);
    const pos = grid.center(cell);
    emitArrival(game, id, 0, .{ .grid = .{ .col = cell.col, .row = cell.row, .x = pos.x, .y = pos.y } });
}

fn emitArrival(game: anytype, id: u64, node_entity: u64, destination: ArrivalDestination) void {
    const Game = @TypeOf(game.*);
    if (comptime @hasDecl(Game, "GameEvents") and @typeInfo(Game.GameEvents) == .@"union" and
        @hasField(Game.GameEvents, "pathfinder__arrived"))
    {
        const Payload = @FieldType(Game.GameEvents, "pathfinder__arrived");
        if (comptime @hasField(Payload, "destination")) {
            emitGameEvent(game, "pathfinder__arrived", .{ .entity = id, .node_entity = node_entity, .destination = destination });
            return;
        }
    }
    emitGameEvent(game, "pathfinder__arrived", .{ .entity = id, .node_entity = node_entity });
}

fn settleArrival(game: anytype, st: *State, entity_id: u64, goal_node: ?NodeId, immediate_target: ?Position) void {
    const Entity = @TypeOf(game.*).EntityType;
    const entity: Entity = @intCast(entity_id);
    const ecs = &game.active_world.ecs_backend;
    if (!ecs.entityExists(entity)) return;

    const order = if (ecs.getComponent(entity, Navigating)) |nav| nav.* else null;
    ecs.removeComponent(entity, Navigating);
    if (st.preparation_enabled) {
        var arrival_node: u64 = 0;
        var settled = false;
        if (goal_node) |node| {
            if (st.node_entities.get(node)) |node_entity| {
                // The event names the goal node like the legacy path does,
                // whether or not the endpoint could be published.
                arrival_node = node_entity;
                settled = Controller.publishKnownEndpoint(game, entity, @as(Entity, @intCast(node_entity))) catch false;
            }
        } else {
            // A direct arrival (or a redundant `moveTo`) stands where the
            // last movement tick already published it. Keep a current
            // endpoint as it is (a known placement is not replaced by the
            // nearest node); resolve again only if the position moved.
            const stamp = Controller.endpointStamp(game, st, entity);
            const is_current = if (stamp) |s| if (ecs.getComponent(entity, ClosestMovementNode)) |cmn| cmn.current(s) else false else false;
            if (!is_current) Controller.publishDirectEndpoint(game, st, entity) catch {};
            if (Controller.endpointStamp(game, st, entity)) |s| {
                if (ecs.getComponent(entity, ClosestMovementNode)) |cmn| {
                    settled = cmn.current(s);
                    if (cmn.ready(s)) arrival_node = cmn.node_entity;
                }
            }
        }
        if (!settled) Controller.requestRepath(game, entity);
        emitArrival(game, entity_id, arrival_node, arrivalDestination(st, goal_node, arrival_node, immediate_target, order, game.getWorldPosition(entity)));
        return;
    }

    // CMN refresh replaces the old game-side arrival → NeedsClosestNode
    // marker → next-tick resolve round-trip: the plugin owns the CMN
    // component, so resolve it here and now.
    var node_entity: u64 = 0;
    const pos = game.getWorldPosition(entity);
    const resolved: ?NodeId = goal_node orelse
        findNearestNodeForEntity(st, entity_id, pos.x, pos.y);
    if (resolved) |nid| {
        node_entity = st.node_entities.get(nid) orelse 0;
        const node_pos = st.pf.graph.getPosition(nid);
        const dx = node_pos.x - pos.x;
        const dy = node_pos.y - pos.y;
        ecs.addComponent(entity, ClosestMovementNode{
            .node_entity = node_entity,
            .node_id = nid,
            // Real distance, not an assumed 0 — a direct (off-graph)
            // arrival can settle up to MAX_NODE_SNAP_DISTANCE from its
            // nearest node (Copilot review on #50).
            .distance = @sqrt(dx * dx + dy * dy),
        });
    } else {
        // Off-graph arrival with no node in snap range: a stale CMN
        // from wherever the entity USED to stand would misdirect
        // targetPosition/finders — drop it (codex review on #50).
        ecs.removeComponent(entity, ClosestMovementNode);
    }

    emitArrival(game, entity_id, node_entity, arrivalDestination(st, goal_node, node_entity, immediate_target, order, pos));
}

/// Where a settled walk ended, for the `pathfinder__arrived` payload: the
/// goal node for a graph walk, else the direct target (the order's target
/// when the caller has none, the arrival position as a last resort).
fn arrivalDestination(st: *State, goal_node: ?NodeId, node_entity: u64, immediate_target: ?Position, order: ?Navigating, pos: Position) ArrivalDestination {
    if (goal_node) |nid| {
        const goal = st.pf.graph.getPosition(nid);
        return .{ .graph = .{ .node_entity = node_entity, .x = goal.x, .y = goal.y } };
    }
    const target = immediate_target orelse if (order) |nav|
        Position{ .x = nav.target_x, .y = nav.target_y }
    else
        pos;
    return .{ .direct = .{ .x = target.x, .y = target.y } };
}

/// Settle a failed walk: drop the persisted order and announce. The
/// caller that issued the walk learns the outcome by subscribing to
/// `pathfinder__navigation_failed` (or by re-querying) — commands
/// return acceptance, not effects (RFC-packs §6).
fn settleFailed(game: anytype, entity_id: u64, reason: FailReason) void {
    const Entity = @TypeOf(game.*).EntityType;
    const entity: Entity = @intCast(entity_id);
    const ecs = &game.active_world.ecs_backend;
    if (ecs.entityExists(entity)) {
        ecs.removeComponent(entity, Navigating);
    }
    emitGameEvent(game, "pathfinder__navigation_failed", .{
        .entity = entity_id,
        .reason = reason,
    });
}

/// Node → node graph reachability with removed / out-of-range guards.
/// Single-sources the reachability semantics shared by
/// `Controller.reachable*`: bottoms out in the same Floyd-Warshall
/// matrix lookup as `distance` (`isReachable == distance != INF`), so
/// the two can never disagree.
///
/// Returns `false` pre-graph (no node slots), for a tombstoned or
/// out-of-range `from`/`to`, and when no route connects the pair.
/// Guards the removed/OOB cases up front because the underlying
/// `pf.isReachable` assumes both ids map to live matrix entries —
/// `Controller.distance` only ever feeds it ids resolved by
/// `findNearestNode*` (never removed), but the node-id–taking
/// `reachableNode` accepts caller-supplied ids that may be stale.
///
/// Exposed `pub` so the reachability tests can exercise it against a
/// synthetic `State` without a live game/ECS backend, mirroring how
/// `findNearestNodeInState` is tested in `controller_snap_test.zig`.
pub fn nodesReachable(st: *State, from: NodeId, to: NodeId) bool {
    const slots = st.pf.graph.totalSlots();
    if (slots == 0) return false;
    if (from >= slots or to >= slots) return false;
    if (st.pf.graph.isRemoved(from) or st.pf.graph.isRemoved(to)) return false;
    return st.pf.isReachable(from, to);
}

/// Thin bridge exposing `getEntityPosition` / `moveEntity` to the
/// pathfinder tick loop, plus the v4 settle callbacks that let the
/// tick announce arrivals/failures as game events. Parameterized on
/// the game's concrete type so the Entity cast and `getPosition` /
/// `setPosition` lookups are monomorphized per call site.
fn GameCtx(comptime GameType: type) type {
    return struct {
        game: GameType,
        st: *State,

        pub fn onPathStep(self: *@This(), entity_id: u64, path: *const movement_path.MovementPath) void {
            const Entity = @TypeOf(self.game.*).EntityType;
            Controller.publishWalkingEndpoint(self.game, self.st, @as(Entity, @intCast(entity_id)), path);
        }

        pub fn onArrived(self: *@This(), entity_id: u64, goal_node: NodeId) void {
            settleArrival(self.game, self.st, entity_id, goal_node, null);
        }

        pub fn onPathInvalidated(self: *@This(), entity_id: u64, goal_node: NodeId) void {
            _ = goal_node;
            settleFailed(self.game, entity_id, .path_invalidated);
        }

        pub fn getEntityPosition(self: *@This(), entity_id: u64) ?Position {
            const Entity = @TypeOf(self.game.*).EntityType;
            const entity: Entity = @intCast(entity_id);
            if (!self.game.active_world.ecs_backend.entityExists(entity)) return null;
            const pos = self.game.getPosition(entity);
            return .{ .x = pos.x, .y = pos.y };
        }

        pub fn moveEntity(self: *@This(), entity_id: u64, dx: f32, dy: f32) void {
            const Entity = @TypeOf(self.game.*).EntityType;
            const entity: Entity = @intCast(entity_id);
            if (!self.game.active_world.ecs_backend.entityExists(entity)) return;
            // CONTRACT CHANGE from the deleted 01_pathfinder_bridge.zig:
            // the bridge's equivalent here explicitly skipped movement
            // for entities with a `Fighting` component (game-side
            // safety net so a worker yanked into combat didn't keep
            // sliding along its in-flight path). The Controller can't
            // consult game components across the Zig module boundary,
            // so the onus moved to callers: every site that adds a
            // game-side "this entity can't move right now" marker
            // (Fighting, Stunned, etc.) must call `Controller.cancel`
            // at the same time. `12_fight_resolver` does this today
            // (see its `interruptWorker` + explicit `cancelNavigation`
            // on the bandit side). Any future equivalent must follow
            // the same pattern; a generic "pause movement for N
            // entities" hook is tracked as a follow-up.
            const pos = self.game.getPosition(entity);
            self.game.setPosition(entity, .{ .x = pos.x + dx, .y = pos.y + dy });
        }
    };
}

// ── Gated game-event emission (#52) ─────────────────────────────────────────

/// Emit a `pathfinder__*` game event through a comptime gate instead of
/// a raw union literal.
///
/// Why the indirection: `game.emit(.{ .pathfinder__<event> = … })` is a
/// hard compile-time reference to that `GameEvents` variant. Under the
/// assembler's consumption filter (assembler#630, ≥0.93.0) events with
/// no subscriber are elided from the generated union — an ungated emit
/// site then fails to compile, and the 0.93.1 safety net can only
/// respond by force-keeping the event, which defeats the elision
/// entirely (the payload is built and buffered for nobody). Same
/// gated-emit contract box2d and the engine follow.
///
/// The gate: when the game's `GameEvents` is a union AND declares the
/// requested variant tag, build the typed payload field-by-field
/// (widening/narrowing ints with `@intCast`, filling omitted fields
/// from their declared defaults, `@compileError` on a payload field the
/// variant doesn't declare AND on a missing required field) and forward
/// to `game.emit`. Otherwise the entire body folds to a no-op — safe
/// for `GameEvents = void` builds, for games that never consume a given
/// pathfinder event, and for synthetic test games with no `GameEvents`
/// at all. Both the typed path and every no-op shape are unit-tested
/// below ("emitGameEvent …" tests).
inline fn emitGameEvent(game: anytype, comptime tag: []const u8, payload: anytype) void {
    const Game = @TypeOf(game.*);
    const should_emit = comptime blk: {
        if (!@hasDecl(Game, "GameEvents")) break :blk false;
        const GameEvents = Game.GameEvents;
        const ev_info = @typeInfo(GameEvents);
        if (ev_info != .@"union") break :blk false;
        break :blk @hasField(GameEvents, tag);
    };
    if (comptime !should_emit) return;
    const GameEvents = Game.GameEvents;
    const Payload_t = @FieldType(GameEvents, tag);
    var typed: Payload_t = undefined;
    // Reject unknown payload fields up front: the mapping loop below
    // iterates the *target* variant's fields, so a typo'd payload field
    // (`.node_idd = …`) would otherwise be silently dropped — and a
    // defaulted target field would mask the loss entirely.
    inline for (comptime @typeInfo(@TypeOf(payload)).@"struct".field_names) |pf_name| {
        if (comptime !@hasField(Payload_t, pf_name)) {
            @compileError("emitGameEvent: unknown payload field '" ++ pf_name ++ "' for variant '" ++ tag ++ "'");
        }
    }
    const info = comptime @typeInfo(Payload_t).@"struct";
    inline for (info.field_names, info.field_types, info.field_attrs) |f_name, FieldT, f_attrs| {
        if (comptime @hasField(@TypeOf(payload), f_name)) {
            const src_val = @field(payload, f_name);
            const SrcT = @TypeOf(src_val);
            if (comptime @typeInfo(FieldT) == .int and @typeInfo(SrcT) == .int) {
                @field(typed, f_name) = @intCast(src_val);
            } else {
                @field(typed, f_name) = src_val;
            }
        } else if (comptime f_attrs.defaultValue(FieldT)) |default| {
            @field(typed, f_name) = default;
        } else {
            @compileError("emitGameEvent: missing field '" ++ f_name ++ "' for variant '" ++ tag ++ "'");
        }
    }
    game.emit(@unionInit(GameEvents, tag, typed));
}

// ── emitGameEvent tests ──
//
// Synthetic games exercising both branches of the comptime gate: the
// typed emit (field mapping, @intCast widening, default filling) and
// every no-op shape (missing tag, void / non-union GameEvents, no
// GameEvents decl at all). The @compileError branches — a missing
// required field and an unknown payload field — are compile-time
// failures by design and can't be runtime-tested. This repo
// deliberately has no mock game (see CLAUDE.md), but these games mock
// only the `GameEvents`/`emit` sliver of the contract, which is
// exactly the surface under test.
//
// Tags here are SYNTHETIC (`prov__*`), never the plugin's real
// `pathfinder__*` tags: the assembler's ungated-emit detector
// (labelle-assembler#636) treats any dot-prefixed real tag in the
// provider's source — test switch arms included — as an ungated emit
// and force-keeps that event in every consuming game, defeating
// elision. The helper's mechanics don't depend on the tag names;
// real-tag coverage lives in consuming-game builds.

/// A game whose GameEvents union declares the emitted (synthetic)
/// tags. `prov__arrived` uses u64 entity fields to prove the @intCast
/// widening; `prov__rebuilt` carries a defaulted field the emit-site
/// payload omits.
const EmitRecordingGame = struct {
    // `pub` on purpose: real games export GameEvents for cross-module
    // access — mirror the production contract.
    pub const GameEvents = union(enum) {
        prov__arrived: struct { entity: u64, node_entity: u64 },
        prov__rebuilt: struct {
            epoch: u64,
            extra: f32 = 99.5,
        },
    };

    last: ?GameEvents = null,
    count: usize = 0,

    pub fn emit(self: *@This(), event: GameEvents) void {
        self.last = event;
        self.count += 1;
    }
};

test "emitGameEvent builds the typed payload and widens int fields" {
    var game = EmitRecordingGame{};
    emitGameEvent(&game, "prov__arrived", .{
        .entity = @as(u32, 7),
        .node_entity = @as(u32, 42),
    });
    try std.testing.expectEqual(@as(usize, 1), game.count);
    switch (game.last.?) {
        .prov__arrived => |p| {
            try std.testing.expectEqual(@as(u64, 7), p.entity);
            try std.testing.expectEqual(@as(u64, 42), p.node_entity);
        },
        else => return error.TestExpectedArrived,
    }
}

test "emitGameEvent fills omitted fields from their declared defaults" {
    var game = EmitRecordingGame{};
    emitGameEvent(&game, "prov__rebuilt", .{
        .epoch = @as(u64, 3),
    });
    try std.testing.expectEqual(@as(usize, 1), game.count);
    switch (game.last.?) {
        .prov__rebuilt => |p| {
            try std.testing.expectEqual(@as(u64, 3), p.epoch);
            try std.testing.expectEqual(@as(f32, 99.5), p.extra);
        },
        else => return error.TestExpectedGraphRebuilt,
    }
}

test "emitGameEvent no-ops when the union lacks the requested tag" {
    // The consumption-filter case this whole helper exists for: the
    // game consumes `arrived` but the assembler elided `node_removed`.
    var game = EmitRecordingGame{};
    emitGameEvent(&game, "prov__missing", .{
        .node_id = @as(u32, 5),
    });
    try std.testing.expectEqual(@as(usize, 0), game.count);
    try std.testing.expect(game.last == null);
}

test "emitGameEvent no-ops for void and non-union GameEvents" {
    // Compiling IS the assertion here: if the gate wrongly fired for
    // these shapes, `@FieldType(void, tag)` / the absent typed-union
    // path would be a compile error. There is no meaningful runtime
    // state to observe — the genuinely observable no-op (a missing tag
    // in a real union) is the test above.
    const VoidGame = struct {
        pub const GameEvents = void;
    };
    var void_game = VoidGame{};
    emitGameEvent(&void_game, "prov__arrived", .{
        .entity = @as(u32, 1),
        .node_entity = @as(u32, 2),
    });

    const StructGame = struct {
        pub const GameEvents = struct {};
    };
    var struct_game = StructGame{};
    emitGameEvent(&struct_game, "prov__arrived", .{
        .entity = @as(u32, 1),
        .node_entity = @as(u32, 2),
    });
}

test "emitGameEvent no-ops when the game has no GameEvents decl" {
    // Same contract: compiling is the assertion.
    const BareGame = struct {};
    var game = BareGame{};
    emitGameEvent(&game, "prov__arrived", .{
        .entity = @as(u32, 1),
        .node_entity = @as(u32, 2),
    });
}

test "walk origin preserves pre-graph Euclidean fallback and graph unreachable semantics" {
    const pos = Position{ .x = 0, .y = 0 };
    const target = Position{ .x = 3, .y = 4 };
    try std.testing.expectEqual(@as(f32, 5), WalkOrigin.resolve(null, 10, pos).distanceToPosition(20, target));
    var st = State.init(std.testing.allocator);
    defer st.deinit();
    try std.testing.expectEqual(@as(f32, 5), WalkOrigin.resolve(&st, 10, pos).distanceToPosition(20, target));
    const a = try st.pf.addNode(pos, false);
    const b = try st.pf.addNode(.{ .x = 60, .y = 0 }, false);
    const disconnected = try st.pf.addNode(.{ .x = 300, .y = 0 }, false);
    try st.node_entities.put(st.allocator, a, 100);
    try st.node_entities.put(st.allocator, b, 101);
    try st.node_entities.put(st.allocator, disconnected, 102);
    const origin = WalkOrigin.resolve(&st, 10, pos);
    try std.testing.expectEqual(@as(f32, 60), origin.distanceToPosition(20, .{ .x = 60, .y = 0 }));
    try std.testing.expect(std.math.isInf(origin.distanceToPosition(21, .{ .x = 300, .y = 0 })));
    try std.testing.expect(std.math.isInf(origin.distanceToPosition(22, .{ .x = 1000, .y = 0 })));
    try std.testing.expect(std.math.isInf(WalkOrigin.resolve(&st, 30, .{ .x = 1000, .y = 0 }).distanceToPosition(20, target)));
}

test "walk origin refreshes between scans after movement and graph rebuild" {
    var st = State.init(std.testing.allocator);
    defer st.deinit();
    const a = try st.pf.addNode(.{ .x = 0, .y = 0 }, false);
    const b = try st.pf.addNode(.{ .x = 60, .y = 0 }, false);
    try st.node_entities.put(st.allocator, a, 100);
    try st.node_entities.put(st.allocator, b, 101);
    const first = WalkOrigin.resolve(&st, 10, .{ .x = 0, .y = 0 });
    try std.testing.expectEqual(@as(f32, 60), first.distanceToPosition(20, .{ .x = 60, .y = 0 }));
    // Same entity now has a different world position (also covers a moved
    // parent once the caller resolves the world position).
    const moved = WalkOrigin.resolve(&st, 10, .{ .x = 60, .y = 0 });
    try std.testing.expectEqual(@as(f32, 0), moved.distanceToPosition(20, .{ .x = 60, .y = 0 }));
    // A failed result is scoped to one scan; it must not poison later scans.
    const missing = WalkOrigin.resolve(&st, 30, .{ .x = 1000, .y = 0 });
    try std.testing.expect(missing == .off_graph);
    const returned = WalkOrigin.resolve(&st, 30, .{ .x = 0, .y = 0 });
    try std.testing.expectEqual(@as(f32, 60), returned.distanceToPosition(20, .{ .x = 60, .y = 0 }));
    st.reset(st.allocator);
    const replacement = try st.pf.addNode(.{ .x = 60, .y = 0 }, false);
    try st.node_entities.put(st.allocator, replacement, 200);
    const rebuilt = WalkOrigin.resolve(&st, 10, .{ .x = 60, .y = 0 });
    try std.testing.expectEqual(@as(f32, 0), rebuilt.distanceToPosition(20, .{ .x = 60, .y = 0 }));
}

test "a rebuild resumes a walker's segment, not the node behind it (#60)" {
    var st = State.init(std.testing.allocator);
    defer st.deinit();
    // A stair, bottom to top; the walker climbs from `bottom` to `top`.
    const bottom = try st.pf.addNode(.{ .x = 0, .y = 0 }, true);
    _ = try st.pf.addNode(.{ .x = 0, .y = 93 }, true);
    const top = try st.pf.addNode(.{ .x = 0, .y = 186 }, true);
    _ = try st.pf.navigate(7, bottom, top, 60);
    // Partway up the first segment, heading for the middle node.
    st.pf.active.getPtr(7).?.path.current_index = 1;

    Controller.snapshotSegments(&st);
    st.reset(std.testing.allocator);
    // The rebuilt graph: the same stair, plus the node whose arrival
    // triggered the rebuild.
    const bottom2 = try st.pf.addNode(.{ .x = 0, .y = 0 }, true);
    const middle2 = try st.pf.addNode(.{ .x = 0, .y = 93 }, true);
    _ = try st.pf.addNode(.{ .x = 0, .y = 186 }, true);
    _ = try st.pf.addNode(.{ .x = 60, .y = 0 }, false);

    const walker: Position = .{ .x = 0, .y = 50 };
    // The nearest node at or below the climber is the one it left: a
    // re-issue from there walks it back down.
    try std.testing.expectEqual(bottom2, Controller.reissueFromNode(&st, walker, null).?);
    // The remembered waypoint carries it on up.
    const resume_at = st.resume_at.get(7) orelse return error.TestExpectedSnapshot;
    try std.testing.expectEqual(middle2, Controller.reissueFromNode(&st, walker, resume_at).?);
}

test "a re-issue walks the rest of its last segment; a fresh navigate still snaps (#60, #207)" {
    const node: Position = .{ .x = 0, .y = 0 };
    // 40 px short of the destination node, as a walker heading down its
    // last segment is when the rebuild lands.
    const partway: Position = .{ .x = 0, .y = 40 };
    try std.testing.expect(Controller.walksToSameNode(.{ .walk_same_node = true }, partway, node));
    try std.testing.expect(!Controller.walksToSameNode(.{}, partway, node));
    // Already within the arrival radius: settles in place.
    try std.testing.expect(!Controller.walksToSameNode(.{ .walk_same_node = true }, .{ .x = 0, .y = 2 }, node));
}

test "a re-issued last leg stays graph-tracked, so the next rebuild re-validates it (#60)" {
    var st = State.init(std.testing.allocator);
    defer st.deinit();
    const bottom = try st.pf.addNode(.{ .x = 0, .y = 0 }, true);
    _ = try st.pf.addNode(.{ .x = 0, .y = 93 }, true);

    // A rebuild found the walker partway down to `bottom`, its
    // destination's node: the re-issue walks a one-waypoint route.
    try std.testing.expectEqual(Result.accepted, Controller.startRoute(&st, 7, bottom, bottom, 60));
    try std.testing.expect(st.pf.isNavigating(7));
    try std.testing.expect(!st.direct_moves.contains(7));
    try std.testing.expectEqualSlices(u64, &.{7}, st.pending_entities.items);

    // A second rebuild snapshots that leg and drops it with the other
    // routes, leaving the order for `rehydrateNavigating` to re-issue
    // against the new graph (re-route, or fail it).
    Controller.snapshotSegments(&st);
    st.reset(std.testing.allocator);
    try std.testing.expect(!st.pf.isNavigating(7));
    try std.testing.expect(!st.direct_moves.contains(7));
    try std.testing.expectEqual(@as(usize, 0), st.pending_entities.items.len);
    const resume_at = st.resume_at.get(7) orelse return error.TestExpectedSnapshot;
    try std.testing.expectEqual(Position{ .x = 0, .y = 0 }, resume_at);

    // The rebuilt graph lost the destination: the hint no longer
    // resolves, so the re-issue falls back to the nearest-node pick.
    const top2 = try st.pf.addNode(.{ .x = 0, .y = 93 }, true);
    try std.testing.expectEqual(@as(?NodeId, null), st.pf.graph.nearestNodeWithin(resume_at, RESUME_TOLERANCE));
    try std.testing.expectEqual(top2, Controller.reissueFromNode(&st, .{ .x = 0, .y = 120 }, resume_at).?);
}

test "a second rebuild before the re-issue keeps the waypoint hints (#60)" {
    var st = State.init(std.testing.allocator);
    defer st.deinit();
    const bottom = try st.pf.addNode(.{ .x = 0, .y = 0 }, true);
    _ = try st.pf.addNode(.{ .x = 0, .y = 93 }, true);
    const top = try st.pf.addNode(.{ .x = 0, .y = 186 }, true);
    _ = try st.pf.navigate(7, bottom, top, 60);
    st.pf.active.getPtr(7).?.path.current_index = 1;

    Controller.snapshotSegments(&st);
    st.reset(std.testing.allocator);
    // The second rebuild: no live routes left to snapshot.
    Controller.snapshotSegments(&st);
    st.reset(std.testing.allocator);
    try std.testing.expectEqual(Position{ .x = 0, .y = 93 }, st.resume_at.get(7).?);

    // A walker with a live route gets its hint refreshed.
    const bottom2 = try st.pf.addNode(.{ .x = 0, .y = 0 }, true);
    _ = try st.pf.addNode(.{ .x = 0, .y = 93 }, true);
    const top2 = try st.pf.addNode(.{ .x = 0, .y = 186 }, true);
    _ = try st.pf.navigate(7, bottom2, top2, 60);
    st.pf.active.getPtr(7).?.path.current_index = 2;
    Controller.snapshotSegments(&st);
    try std.testing.expectEqual(Position{ .x = 0, .y = 186 }, st.resume_at.get(7).?);
}
