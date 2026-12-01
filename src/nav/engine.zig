const std = @import("std");
const types = @import("types.zig");
const graph_mod = @import("graph.zig");
const fw_mod = @import("floyd_warshall.zig");
const hooks_mod = @import("hooks.zig");
const mp_mod = @import("movement_path.zig");

const NodeId = types.NodeId;
const Position = types.Position;
const INF = types.INF;
const Graph = graph_mod.Graph;
const Config = graph_mod.Config;
const FloydWarshall = fw_mod.FloydWarshall;
const MovementPath = mp_mod.MovementPath;
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.pathfinder);

const ARRIVAL_THRESHOLD: f32 = 2.0;

/// Create a Pathfinder type parameterized on game types and hooks.
///
/// - GameId: entity identifier type (typically u64)
/// - GameHooks: struct with optional handler functions:
///   - `pub fn arrived(payload: anytype) void`
///   - `pub fn path_invalidated(payload: anytype) void`
///
/// Usage:
/// ```zig
/// const Pathfinder = pathfinder.PathfinderWith(u64, MyHooks);
/// var pf = Pathfinder.init(allocator, config);
/// ```
pub fn PathfinderWith(
    comptime GameId: type,
    comptime GameHooks: type,
) type {
    const Payload = hooks_mod.NavigationHookPayload(GameId);

    return struct {
        graph: Graph,
        fw: ?FloydWarshall = null,
        allocator: Allocator,
        /// Active navigations keyed by entity ID.
        active: std.AutoArrayHashMapUnmanaged(GameId, NavigationEntry),
        ticking: bool = false,
        pending_cancellations: bool = false,
        /// The table was rebuilt outside `tick` (a query or the prepared
        /// distance table) while walkers were active: their routes still
        /// need validation against the new graph before they move.
        paths_unvalidated: bool = false,

        const Self = @This();

        const NavigationEntry = struct {
            path: MovementPath,
            cancelled: bool = false,
        };

        /// Initialize with config loaded from pathfinder.zon.
        pub fn init(allocator: Allocator, config: Config) Self {
            return .{
                .graph = Graph.init(allocator, config),
                .allocator = allocator,
                .active = .empty,
            };
        }

        pub fn deinit(self: *Self) void {
            // Free all active path position and node_path arrays
            for (self.active.values()) |*entry| {
                self.allocator.free(entry.path.positions);
                self.allocator.free(entry.path.node_path);
            }
            self.active.deinit(self.allocator);

            if (self.fw) |*fw| {
                fw.deinit();
            }
            self.graph.deinit();
        }

        // --- Graph building ---

        /// Register a node. Auto-connects to nearest axis-aligned neighbors.
        /// Does NOT trigger a rebuild — just marks dirty.
        pub fn addNode(self: *Self, position: Position, is_stair: bool) !NodeId {
            return self.graph.addNode(position, is_stair);
        }

        /// Link two nodes directly (see `Graph.addLink`). Marks dirty.
        pub fn addLink(self: *Self, a: NodeId, b: NodeId) !void {
            return self.graph.addLink(a, b);
        }

        /// Remove a node and all its edges. Marks dirty.
        pub fn removeNode(self: *Self, node_id: NodeId) void {
            self.graph.removeNode(node_id);
        }

        // --- Navigation ---

        /// Compute the shortest path and start moving the entity.
        ///
        /// `ctx` must provide:
        /// - `getEntityPosition(entity_id: GameId) ?Position`
        ///
        /// If a path exists, stores a MovementPath internally and returns a pointer to it.
        /// If no path exists, returns null.
        /// Triggers a lazy Floyd-Warshall rebuild if the graph is dirty.
        pub fn navigate(
            self: *Self,
            entity: GameId,
            from_node: NodeId,
            to_node: NodeId,
            speed: f32,
        ) !?*const MovementPath {
            if (self.ticking) return error.NavigationTickInProgress;
            self.ensureBuilt();

            const fw = self.fw orelse return null;

            // Get path as node IDs
            const node_path = try fw.getPath(self.allocator, from_node, to_node) orelse return null;
            errdefer self.allocator.free(node_path);

            // Convert node IDs to world positions
            const positions = try self.allocator.alloc(Position, node_path.len);
            errdefer self.allocator.free(positions);
            for (node_path, 0..) |node_id, i| {
                positions[i] = self.graph.getPosition(node_id);
            }

            // Secure the map slot *before* freeing the old buffers: `getOrPut`
            // can OOM, and if it did so after we'd already freed the previous
            // path, the surviving entry would point at freed memory
            // (use-after-free / double-free on the next access or cleanup).
            const gop = try self.active.getOrPut(self.allocator, entity);
            if (gop.found_existing) {
                self.allocator.free(gop.value_ptr.path.positions);
                self.allocator.free(gop.value_ptr.path.node_path);
            }

            // Start at index 0 always. Index 0 is the snapped `from_node`
            // waypoint — for an entity that's already exactly at that node,
            // the engine's tick loop snap-skips it on the next tick via the
            // ARRIVAL_THRESHOLD check, so we lose nothing in the common case.
            // The earlier `start_idx = 1` shortcut assumed the entity was at
            // `wp[0]`, which is only true when the entity is on a graph
            // node. When it's mid-corridor (off-graph) — common after a
            // re-navigate triggered by a job interrupt or a new task —
            // skipping `wp[0]` makes the entity walk in a straight line from
            // its current position directly to `wp[1]`, producing the
            // "diagonal across the stair" symptom from #310: a worker at
            // floor-1 corridor `(674, 0)` would head straight for the stair
            // top `wp[1] = (697, 93)` instead of first walking along the
            // corridor to `wp[0] = (697, 0)` and then climbing vertically.
            // Including `wp[0]` keeps every leg axis-aligned with the graph.
            const start_idx: u32 = 0;

            gop.value_ptr.* = NavigationEntry{
                .path = .{
                    .positions = positions,
                    .node_path = node_path,
                    .current_index = start_idx,
                    .len = @intCast(positions.len),
                    .speed = speed,
                    .goal_node = to_node,
                },
            };
            return &gop.value_ptr.path;
        }

        /// Cancel navigation for an entity.
        /// Does NOT fire a hook.
        pub fn cancel(self: *Self, entity: GameId) void {
            // Movement callbacks run while tick borrows the active routes.
            if (self.ticking) {
                if (self.active.getPtr(entity)) |entry| {
                    entry.cancelled = true;
                    self.pending_cancellations = true;
                }
                return;
            }
            if (self.active.fetchSwapRemove(entity)) |kv| {
                self.allocator.free(kv.value.path.positions);
                self.allocator.free(kv.value.path.node_path);
            }
        }

        // --- Tick ---

        /// Advance all navigating entities.
        ///
        /// `ctx` must provide:
        /// - `moveEntity(entity_id: GameId, dx: f32, dy: f32) void`
        /// - `getEntityPosition(entity_id: GameId) ?Position`
        ///
        /// Handles movement interpolation, waypoint advancement, arrival detection,
        /// and path re-validation on graph changes. Fires hooks for arrivals and
        /// path invalidations.
        pub fn tick(self: *Self, ctx: anytype, dt: f32) void {
            if (self.ticking) return;
            self.ticking = true;
            defer {
                self.ticking = false;
                if (self.pending_cancellations) {
                    self.pending_cancellations = false;
                    var i: usize = 0;
                    while (i < self.active.count()) {
                        if (self.active.values()[i].cancelled) {
                            self.cancel(self.active.keys()[i]);
                        } else {
                            i += 1;
                        }
                    }
                }
            }
            // Rebuild if dirty and re-validate active paths
            if (self.graph.dirty or self.paths_unvalidated) {
                self.rebuildAndValidate(ctx);
            }

            if (self.active.count() == 0) return;

            // Collect entities that have arrived (can't remove during iteration)
            var arrived_list: std.ArrayList(GameId) = .empty;
            defer arrived_list.deinit(self.allocator);

            // Collect entities whose position is gone (destroyed mid-navigation)
            var stale_list: std.ArrayList(GameId) = .empty;
            defer stale_list.deinit(self.allocator);

            for (self.active.keys(), self.active.values()) |entity, *entry| {
                if (entry.cancelled) continue;
                const path = &entry.path;

                // Get current position — null means entity was destroyed
                var pos = ctx.getEntityPosition(entity) orelse {
                    stale_list.append(self.allocator, entity) catch {};
                    continue;
                };

                // Skip past any waypoints already within arrival threshold
                while (!entry.cancelled and path.current_index < path.len) {
                    const target = path.positions[path.current_index];
                    const dx = target.x - pos.x;
                    const dy = target.y - pos.y;
                    const dist = @sqrt(dx * dx + dy * dy);

                    if (dist <= ARRIVAL_THRESHOLD) {
                        // At this waypoint — snap and advance
                        if (dist > 0.01) {
                            ctx.moveEntity(entity, dx, dy);
                            pos.x += dx;
                            pos.y += dy;
                        }
                        path.current_index += 1;
                        continue;
                    }

                    // Move toward target
                    const move_dist = path.speed * dt;
                    if (move_dist >= dist) {
                        // Snap to waypoint
                        ctx.moveEntity(entity, dx, dy);
                        pos.x += dx;
                        pos.y += dy;
                        path.current_index += 1;
                    } else {
                        // Partial move
                        const scale = move_dist / dist;
                        ctx.moveEntity(entity, dx * scale, dy * scale);
                    }
                    break;
                }

                // Publish the walker's route endpoint after all movement for
                // this entity, before arrival callbacks or gameplay matching.
                // A position hook may have cancelled the route meanwhile.
                if (comptime @hasDecl(@TypeOf(ctx.*), "onPathStep")) {
                    if (!entry.cancelled) ctx.onPathStep(entity, path);
                }

                // Check if arrived at final destination
                if (!entry.cancelled and path.current_index >= path.len) {
                    arrived_list.append(self.allocator, entity) catch |err| {
                        log.warn("Failed to record arrived entity: {}", .{err});
                    };
                }
            }

            // Remove stale entities (destroyed mid-navigation)
            for (stale_list.items) |entity| {
                if (self.active.fetchSwapRemove(entity)) |kv| {
                    self.allocator.free(kv.value.path.positions);
                    self.allocator.free(kv.value.path.node_path);
                }
            }

            // Process arrivals (remove from active, fire hooks)
            for (arrived_list.items) |entity| {
                const entry = self.active.fetchSwapRemove(entity) orelse continue;
                self.allocator.free(entry.value.path.positions);
                self.allocator.free(entry.value.path.node_path);
                if (entry.value.cancelled) continue;

                dispatchHook(GameHooks, .{ .arrived = .{
                    .entity = entity,
                    .goal_node = entry.value.path.goal_node,
                    .registry = null,
                } });
                // Ctx settle callback (v4): unlike the comptime GameHooks
                // (static fns, no game access), the ctx carries live game
                // state — the nav Controller uses this to emit the
                // `pathfinder__arrived` game event, refresh the arrival
                // CMN, and drop the `Navigating` component. `@hasDecl`-
                // gated so plain contexts (tests, standalone consumers)
                // keep compiling unchanged.
                if (@hasDecl(@TypeOf(ctx.*), "onArrived")) {
                    ctx.onArrived(entity, entry.value.path.goal_node);
                }
            }
        }

        // --- Utility queries ---

        /// Precomputed shortest distance between two nodes. Returns inf if unreachable.
        pub fn distance(self: *Self, from: NodeId, to: NodeId) f32 {
            self.ensureBuilt();
            const fw = self.fw orelse return INF;
            return fw.getDistance(from, to);
        }

        /// Explicit preparation phase; never called by preparedNodeDistance.
        /// False means the table could not be built. Legacy APIs retain their
        /// existing lazy rebuild behavior.
        pub fn prepareDistanceTable(self: *Self) bool {
            self.ensureBuilt();
            return !self.graph.dirty and self.fw != null;
        }

        /// Read-only table primitive, NOT an entity-readiness query. Controller
        /// integration must validate generation-qualified endpoint identities
        /// before passing node IDs. No allocation, repair or lazy table build.
        pub fn preparedNodeDistance(self: *const Self, from: NodeId, to: NodeId) ?f32 {
            if (self.graph.dirty or from >= self.graph.totalSlots() or to >= self.graph.totalSlots()) return null;
            if (self.graph.isRemoved(from) or self.graph.isRemoved(to)) return null;
            const fw = self.fw orelse return null;
            const d = fw.getDistance(from, to);
            return if (std.math.isFinite(d)) d else null;
        }

        /// Check if a path exists between two nodes.
        pub fn isReachable(self: *Self, from: NodeId, to: NodeId) bool {
            return self.distance(from, to) != INF;
        }

        /// Get the world position of a node.
        pub fn nodePosition(self: *Self, node_id: NodeId) Position {
            return self.graph.getPosition(node_id);
        }

        /// Get a pointer to the MovementPath for an entity, or null if not navigating.
        pub fn getPath(self: *Self, entity: GameId) ?*MovementPath {
            const entry = self.active.getPtr(entity) orelse return null;
            return if (entry.cancelled) null else &entry.path;
        }

        /// Check if an entity is currently navigating.
        pub fn isNavigating(self: *Self, entity: GameId) bool {
            return self.getPath(entity) != null;
        }

        // --- Internal ---

        fn ensureBuilt(self: *Self) void {
            if (!self.graph.dirty and self.fw != null) return;

            if (self.fw) |*old_fw| {
                old_fw.deinit();
            }

            self.fw = FloydWarshall.build(self.allocator, &self.graph) catch null;
            if (self.fw != null) {
                self.graph.dirty = false;
                if (self.active.count() > 0) self.paths_unvalidated = true;
            }
        }

        fn rebuildAndValidate(self: *Self, ctx: anytype) void {
            self.ensureBuilt();

            const fw = self.fw orelse return;
            self.paths_unvalidated = false;

            // Re-validate active paths against the rebuilt graph
            var invalidated_list: std.ArrayList(GameId) = .empty;
            defer invalidated_list.deinit(self.allocator);

            for (self.active.keys(), self.active.values()) |entity, *entry| {
                const path = &entry.path;

                // Determine entity's current node from the stored node_path
                const current_node_pos: u32 = if (path.current_index > 0) path.current_index - 1 else 0;

                // Check remaining path for removed nodes
                var broken = false;
                var i: u32 = current_node_pos;
                while (i < path.node_path.len) : (i += 1) {
                    if (self.graph.isRemoved(path.node_path[i])) {
                        broken = true;
                        break;
                    }
                }

                // Check if goal is still reachable from entity's current node
                if (!broken and current_node_pos < path.node_path.len) {
                    const current_node = path.node_path[current_node_pos];
                    if (fw.getDistance(current_node, path.goal_node) == INF) {
                        broken = true;
                    }
                }

                if (broken) {
                    invalidated_list.append(self.allocator, entity) catch |err| {
                        log.warn("Failed to record path invalidation for entity: {}", .{err});
                    };
                }
            }

            // Process invalidations: try to reroute, only fire hook if reroute fails
            for (invalidated_list.items) |entity| {
                const entry_ptr = self.active.getPtr(entity) orelse continue;
                if (entry_ptr.cancelled) continue;
                const path = &entry_ptr.path;

                // Determine entity's current node
                const current_node_pos: u32 = if (path.current_index > 0) path.current_index - 1 else 0;
                const current_node: NodeId = if (current_node_pos < path.node_path.len)
                    path.node_path[current_node_pos]
                else
                    path.goal_node;
                const goal_node = path.goal_node;
                const speed = path.speed;

                // Try to reroute from current node to same goal
                const rerouted = if (!self.graph.isRemoved(current_node))
                    fw.getPath(self.allocator, current_node, goal_node) catch null
                else
                    null;

                if (rerouted) |new_node_path| {
                    // Reroute succeeded — replace path in place
                    const new_positions = self.allocator.alloc(Position, new_node_path.len) catch {
                        self.allocator.free(new_node_path);
                        // Allocation failed — fall through to invalidation
                        const removed = self.active.fetchSwapRemove(entity) orelse continue;
                        self.allocator.free(removed.value.path.positions);
                        self.allocator.free(removed.value.path.node_path);
                        dispatchHook(GameHooks, .{ .path_invalidated = .{
                            .entity = entity,
                            .goal_node = goal_node,
                            .current_node = current_node,
                            .registry = null,
                        } });
                        if (@hasDecl(@TypeOf(ctx.*), "onPathInvalidated")) {
                            ctx.onPathInvalidated(entity, goal_node);
                        }
                        continue;
                    };
                    for (new_node_path, 0..) |node_id, i| {
                        new_positions[i] = self.graph.getPosition(node_id);
                    }

                    // Free old path data
                    self.allocator.free(path.positions);
                    self.allocator.free(path.node_path);

                    // Replace with rerouted path (start at index 1, entity is at current_node)
                    const start_idx: u32 = if (new_positions.len > 1) 1 else 0;
                    path.* = .{
                        .positions = new_positions,
                        .node_path = new_node_path,
                        .current_index = start_idx,
                        .len = @intCast(new_positions.len),
                        .speed = speed,
                        .goal_node = goal_node,
                    };
                } else {
                    // Reroute failed — remove and fire hook
                    const removed = self.active.fetchSwapRemove(entity) orelse continue;
                    self.allocator.free(removed.value.path.positions);
                    self.allocator.free(removed.value.path.node_path);

                    dispatchHook(GameHooks, .{ .path_invalidated = .{
                        .entity = entity,
                        .goal_node = goal_node,
                        .current_node = current_node,
                        .registry = null,
                    } });
                    if (@hasDecl(@TypeOf(ctx.*), "onPathInvalidated")) {
                        ctx.onPathInvalidated(entity, goal_node);
                    }
                }
            }
        }

        /// Simple comptime hook dispatch — same pattern as labelle-tasks.
        fn dispatchHook(comptime Hooks: type, payload: Payload) void {
            switch (payload) {
                .arrived => |data| {
                    if (@hasDecl(Hooks, "arrived")) {
                        @field(Hooks, "arrived")(data);
                    }
                },
                .path_invalidated => |data| {
                    if (@hasDecl(Hooks, "path_invalidated")) {
                        @field(Hooks, "path_invalidated")(data);
                    }
                },
            }
        }
    };
}
