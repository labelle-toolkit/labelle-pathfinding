const std = @import("std");
const pathfinder = @import("pathfinder");

const Graph = pathfinder.Graph;
const Config = pathfinder.Config;

const test_config = Config{
    .max_vertical_distance = 200.0,
    .max_horizontal_distance = 150.0,
    .axis_tolerance = 1.0,
};

// --- Initialization ---

test "starts with zero nodes" {
    var g = Graph.init(std.testing.allocator, test_config);
    defer g.deinit();

    try std.testing.expectEqual(@as(u32, 0), g.nodeCount());
}

test "starts dirty" {
    var g = Graph.init(std.testing.allocator, test_config);
    defer g.deinit();

    try std.testing.expect(g.dirty);
}

// --- addNode ---

test "addNode returns incrementing NodeIds" {
    var g = Graph.init(std.testing.allocator, test_config);
    defer g.deinit();

    const id0 = try g.addNode(.{ .x = 100, .y = 100 }, false);
    const id1 = try g.addNode(.{ .x = 200, .y = 200 }, false);
    const id2 = try g.addNode(.{ .x = 300, .y = 300 }, false);

    try std.testing.expectEqual(@as(u32, 0), id0);
    try std.testing.expectEqual(@as(u32, 1), id1);
    try std.testing.expectEqual(@as(u32, 2), id2);
    try std.testing.expectEqual(@as(u32, 3), g.nodeCount());
}

test "nodes on same X axis connect automatically" {
    var g = Graph.init(std.testing.allocator, test_config);
    defer g.deinit();

    // X-axis (vertical, between floors) requires at least one stair.
    // Two nodes on same X=100, Y differs by 100 (within max_vertical_distance=200).
    const a = try g.addNode(.{ .x = 100, .y = 100 }, true);
    const b = try g.addNode(.{ .x = 100, .y = 200 }, true);

    // a should have edge to b
    const a_edges = g.getEdges(a);
    try std.testing.expectEqual(@as(usize, 1), a_edges.len);
    try std.testing.expectEqual(b, a_edges[0].to);
    try std.testing.expectApproxEqAbs(@as(f32, 100.0), a_edges[0].cost, 0.01);

    // b should have edge to a
    const b_edges = g.getEdges(b);
    try std.testing.expectEqual(@as(usize, 1), b_edges.len);
    try std.testing.expectEqual(a, b_edges[0].to);
}

test "nodes on different X and different Y do not connect" {
    var g = Graph.init(std.testing.allocator, test_config);
    defer g.deinit();

    // Different X and different Y — no shared axis, no auto-connection.
    const a = try g.addNode(.{ .x = 100, .y = 100 }, true);
    _ = try g.addNode(.{ .x = 250, .y = 500 }, true);

    try std.testing.expectEqual(@as(usize, 0), g.getEdges(a).len);
}

test "nearest neighbor only — no skip connections" {
    var g = Graph.init(std.testing.allocator, test_config);
    defer g.deinit();

    // Three stair nodes on same X=100: A at y=100, B at y=200, C at y=300.
    // X-axis (vertical) requires a stair on at least one of the two nodes —
    // marking all three as stairs keeps the chain fully connected.
    const a = try g.addNode(.{ .x = 100, .y = 100 }, true);
    const b = try g.addNode(.{ .x = 100, .y = 200 }, true);
    const c = try g.addNode(.{ .x = 100, .y = 300 }, true);

    // A connects to B (nearest above)
    const a_edges = g.getEdges(a);
    try std.testing.expectEqual(@as(usize, 1), a_edges.len);
    try std.testing.expectEqual(b, a_edges[0].to);

    // B connects to A (below) and C (above)
    const b_edges = g.getEdges(b);
    try std.testing.expectEqual(@as(usize, 2), b_edges.len);

    // C connects to B only (nearest below), NOT to A
    const c_edges = g.getEdges(c);
    try std.testing.expectEqual(@as(usize, 1), c_edges.len);
    try std.testing.expectEqual(b, c_edges[0].to);
}

test "does not connect beyond max_vertical_distance" {
    var g = Graph.init(std.testing.allocator, test_config);
    defer g.deinit();

    // Two stair nodes on same X but 250 apart (exceeds max_vertical_distance=200).
    // Use stairs so the X-axis filter (requires a stair) is not the reason for disconnect.
    const a = try g.addNode(.{ .x = 100, .y = 100 }, true);
    _ = try g.addNode(.{ .x = 100, .y = 350 }, true);

    try std.testing.expectEqual(@as(usize, 0), g.getEdges(a).len);
}

test "axis_tolerance allows near-matches" {
    var g = Graph.init(std.testing.allocator, test_config);
    defer g.deinit();

    // Stair nodes at x=100 and x=100.5 (within tolerance=1.0).
    // X-axis auto-connect requires at least one stair; flag both to exercise tolerance.
    const a = try g.addNode(.{ .x = 100.0, .y = 100 }, true);
    const b = try g.addNode(.{ .x = 100.5, .y = 200 }, true);

    const a_edges = g.getEdges(a);
    try std.testing.expectEqual(@as(usize, 1), a_edges.len);
    try std.testing.expectEqual(b, a_edges[0].to);
}

// --- Vertical links: the upper node is a stair, in any order (#69) ---

/// Whether `a` and `b` are linked, both ways.
fn linked(g: *const Graph, a: u32, b: u32) bool {
    var ab = false;
    var ba = false;
    for (g.getEdges(a)) |e| {
        if (e.to == b) ab = true;
    }
    for (g.getEdges(b)) |e| {
        if (e.to == a) ba = true;
    }
    return ab and ba;
}

const Column = struct { y: f32, stair: bool };

/// A ladder's top two floors up, the floor it stands on, the floor under
/// that: one X, 93 apart, all within `max_vertical_distance`.
const ladder = [3]Column{
    .{ .y = 0, .stair = false },
    .{ .y = 93, .stair = false },
    .{ .y = 186, .stair = true },
};

test "a stair links down to the floor it stands on, never through it, in any order" {
    const orders = [_][3]usize{
        .{ 0, 1, 2 }, .{ 0, 2, 1 }, .{ 1, 0, 2 },
        .{ 1, 2, 0 }, .{ 2, 0, 1 }, .{ 2, 1, 0 },
    };
    for (orders) |order| {
        var g = Graph.init(std.testing.allocator, test_config);
        defer g.deinit();
        var id: [3]u32 = undefined;
        for (order) |which| id[which] = try g.addNode(.{ .x = 126, .y = ladder[which].y }, ladder[which].stair);

        try std.testing.expect(linked(&g, id[2], id[1]));
        // Not two floors down, through the floor in between.
        try std.testing.expect(!linked(&g, id[2], id[0]));
        // Two plain nodes never link vertically.
        try std.testing.expect(!linked(&g, id[1], id[0]));
        try std.testing.expectEqual(@as(usize, 1), g.getEdges(id[2]).len);
    }
}

test "a plain node above a stair does not link to it, whichever is added first" {
    for ([_]bool{ true, false }) |stair_first| {
        var g = Graph.init(std.testing.allocator, test_config);
        defer g.deinit();
        var stair: u32 = undefined;
        var roof: u32 = undefined;
        if (stair_first) {
            stair = try g.addNode(.{ .x = 126, .y = 93 }, true);
            roof = try g.addNode(.{ .x = 126, .y = 186 }, false);
        } else {
            roof = try g.addNode(.{ .x = 126, .y = 186 }, false);
            stair = try g.addNode(.{ .x = 126, .y = 93 }, true);
        }
        try std.testing.expect(!linked(&g, stair, roof));
    }
}

test "a stair above a stair links to it, whichever is added first" {
    for ([_]bool{ true, false }) |lower_first| {
        var g = Graph.init(std.testing.allocator, test_config);
        defer g.deinit();
        var lower: u32 = undefined;
        var upper: u32 = undefined;
        if (lower_first) {
            lower = try g.addNode(.{ .x = 73, .y = 93 }, true);
            upper = try g.addNode(.{ .x = 73, .y = 186 }, true);
        } else {
            upper = try g.addNode(.{ .x = 73, .y = 186 }, true);
            lower = try g.addNode(.{ .x = 73, .y = 93 }, true);
        }
        try std.testing.expect(linked(&g, lower, upper));
    }
}

test "a plain node added between a stair and the floor it reached takes the link" {
    var g = Graph.init(std.testing.allocator, test_config);
    defer g.deinit();
    const floor = try g.addNode(.{ .x = 126, .y = 0 }, false);
    const stair = try g.addNode(.{ .x = 126, .y = 186 }, true);
    // Nothing in between yet: the stair reaches the floor, 186 down.
    try std.testing.expect(linked(&g, stair, floor));

    const between = try g.addNode(.{ .x = 126, .y = 93 }, false);
    try std.testing.expect(linked(&g, stair, between));
    try std.testing.expect(!linked(&g, stair, floor));
    try std.testing.expect(!linked(&g, between, floor));
}

test "a plain node on a stair's own spot leaves the stair linked to its floor" {
    // Floor, stair and plain node in every order: the plain node shares
    // the stair's position, so it is not a floor between it and anything.
    const orders = [_][3]usize{
        .{ 0, 1, 2 }, .{ 0, 2, 1 }, .{ 1, 0, 2 },
        .{ 1, 2, 0 }, .{ 2, 0, 1 }, .{ 2, 1, 0 },
    };
    const nodes = [3]Column{
        .{ .y = 0, .stair = false }, // floor
        .{ .y = 93, .stair = true }, // stair
        .{ .y = 93, .stair = false }, // plain, on the stair's spot
    };
    for (orders) |order| {
        var g = Graph.init(std.testing.allocator, test_config);
        defer g.deinit();
        var id: [3]u32 = undefined;
        for (order) |which| id[which] = try g.addNode(.{ .x = 126, .y = nodes[which].y }, nodes[which].stair);

        try std.testing.expect(linked(&g, id[1], id[0]));
        try std.testing.expect(linked(&g, id[1], id[2]));
        try std.testing.expect(!linked(&g, id[2], id[0]));
    }
}

/// Every order of `n` items, by Heap's algorithm.
fn permutations(comptime n: usize) [factorial(n)][n]usize {
    @setEvalBranchQuota(20000);
    var out: [factorial(n)][n]usize = undefined;
    var a: [n]usize = undefined;
    for (&a, 0..) |*v, i| v.* = i;
    var c: [n]usize = @splat(0);
    var count: usize = 0;
    out[count] = a;
    count += 1;
    var i: usize = 0;
    while (i < n) {
        if (c[i] < i) {
            const j = if (i % 2 == 0) 0 else c[i];
            const t = a[j];
            a[j] = a[i];
            a[i] = t;
            out[count] = a;
            count += 1;
            c[i] += 1;
            i = 0;
        } else {
            c[i] = 0;
            i += 1;
        }
    }
    return out;
}

fn factorial(comptime n: usize) usize {
    return if (n <= 1) 1 else n * factorial(n - 1);
}

test "a plain node and a stair on one spot: the same links in every order" {
    // A stair and a plain node on one spot, a stair a floor up, and a
    // plain node between the two heights.
    const nodes = [4]Column{
        .{ .y = 93, .stair = true }, // S
        .{ .y = 93, .stair = false }, // P, on S's spot
        .{ .y = 186, .stair = true }, // U
        .{ .y = 140, .stair = false }, // B, between
    };
    for (comptime permutations(4)) |order| {
        var g = Graph.init(std.testing.allocator, test_config);
        defer g.deinit();
        var id: [4]u32 = undefined;
        for (order) |which| id[which] = try g.addNode(.{ .x = 126, .y = nodes[which].y }, nodes[which].stair);
        const s = id[0];
        const p = id[1];
        const u = id[2];
        const b = id[3];

        // U reaches down to B, the nearest node under it, and no further.
        try std.testing.expect(linked(&g, u, b));
        try std.testing.expect(!linked(&g, u, s));
        try std.testing.expect(!linked(&g, u, p));
        // Nothing climbs to the plain B.
        try std.testing.expect(!linked(&g, b, s));
        try std.testing.expect(!linked(&g, b, p));
        // The pair on one spot is joined.
        try std.testing.expect(linked(&g, s, p));
    }
}

test "of a plain node and a stair on one spot, the stair takes the link from above" {
    const nodes = [3]Column{
        .{ .y = 93, .stair = false }, // P
        .{ .y = 93, .stair = true }, // S, on P's spot
        .{ .y = 186, .stair = true }, // U
    };
    for (comptime permutations(3)) |order| {
        var g = Graph.init(std.testing.allocator, test_config);
        defer g.deinit();
        var id: [3]u32 = undefined;
        for (order) |which| id[which] = try g.addNode(.{ .x = 126, .y = nodes[which].y }, nodes[which].stair);

        try std.testing.expect(linked(&g, id[2], id[1]));
        try std.testing.expect(!linked(&g, id[2], id[0]));
        try std.testing.expect(linked(&g, id[1], id[0]));
    }
}

test "a stair a pixel to the side does not take a plain node's vertical link" {
    // P and S are at one height, a pixel apart: one column for the
    // tolerance, but not one spot. U is in P's column and out of S's.
    for ([_]bool{ true, false }) |plain_first| {
        var g = Graph.init(std.testing.allocator, test_config);
        defer g.deinit();
        const u = try g.addNode(.{ .x = -1, .y = 100 }, true);
        var p: u32 = undefined;
        var s: u32 = undefined;
        if (plain_first) {
            p = try g.addNode(.{ .x = 0, .y = 0 }, false);
            s = try g.addNode(.{ .x = 1, .y = 0 }, true);
        } else {
            s = try g.addNode(.{ .x = 1, .y = 0 }, true);
            p = try g.addNode(.{ .x = 0, .y = 0 }, false);
        }
        try std.testing.expect(linked(&g, u, p));
        try std.testing.expect(linked(&g, p, s));
    }
}

test "two stairs a pixel to either side of a plain node both link down to it, in every order" {
    // The column tolerance is not transitive: both stairs are in the
    // plain node's column (and the floor's), not in each other's (#71).
    const Node = struct { x: f32, y: f32, stair: bool };
    const nodes = [4]Node{
        .{ .x = 0, .y = 0, .stair = false }, // floor
        .{ .x = -1, .y = 100, .stair = true }, // L
        .{ .x = 1, .y = 110, .stair = true }, // R
        .{ .x = 0, .y = 50, .stair = false }, // P, between
    };
    for (comptime permutations(4)) |order| {
        var g = Graph.init(std.testing.allocator, test_config);
        defer g.deinit();
        var id: [4]u32 = undefined;
        for (order) |which| id[which] = try g.addNode(.{ .x = nodes[which].x, .y = nodes[which].y }, nodes[which].stair);
        const floor = id[0];
        const l = id[1];
        const r = id[2];
        const p = id[3];

        try std.testing.expect(linked(&g, l, p));
        try std.testing.expect(linked(&g, r, p));
        // Not through P to the floor.
        try std.testing.expect(!linked(&g, l, floor));
        try std.testing.expect(!linked(&g, r, floor));
        try std.testing.expect(!linked(&g, p, floor));
        try std.testing.expect(!linked(&g, l, r));
    }
}

test "two stairs on one spot both keep a link down when a node lands under them" {
    var g = Graph.init(std.testing.allocator, test_config);
    defer g.deinit();
    const floor = try g.addNode(.{ .x = 126, .y = 0 }, false);
    const s1 = try g.addNode(.{ .x = 126, .y = 186 }, true);
    const s2 = try g.addNode(.{ .x = 126, .y = 186 }, true);
    try std.testing.expect(linked(&g, s1, floor));
    try std.testing.expect(linked(&g, s2, floor));

    const between = try g.addNode(.{ .x = 126, .y = 93 }, false);
    try std.testing.expect(linked(&g, s1, between));
    try std.testing.expect(linked(&g, s2, between));
    try std.testing.expect(!linked(&g, s1, floor));
    try std.testing.expect(!linked(&g, s2, floor));
}

test "a node between the ends of an authored diagonal link leaves it" {
    var g = Graph.init(std.testing.allocator, test_config);
    defer g.deinit();
    // 1.5 apart in X: not one column, so the link is a diagonal.
    const a = try g.addNode(.{ .x = -0.75, .y = 0 }, false);
    const b = try g.addNode(.{ .x = 0.75, .y = 100 }, false);
    try g.addLink(a, b);
    // In both ends' columns, between their heights.
    _ = try g.addNode(.{ .x = 0, .y = 50 }, false);
    try std.testing.expect(linked(&g, a, b));
}

test "sets dirty flag on addNode" {
    var g = Graph.init(std.testing.allocator, test_config);
    defer g.deinit();

    g.dirty = false;
    _ = try g.addNode(.{ .x = 100, .y = 100 }, false);
    try std.testing.expect(g.dirty);
}

test "edge re-evaluation when inserting between connected nodes" {
    var g = Graph.init(std.testing.allocator, test_config);
    defer g.deinit();

    // All stairs so the X-axis chain auto-connects under new semantics.
    // A at y=100, B at y=200 — they connect.
    const a = try g.addNode(.{ .x = 100, .y = 100 }, true);
    const b = try g.addNode(.{ .x = 100, .y = 200 }, true);

    // Verify A-B connected
    try std.testing.expectEqual(@as(usize, 1), g.getEdges(a).len);
    try std.testing.expectEqual(@as(usize, 1), g.getEdges(b).len);

    // Insert C at y=150 (between A and B)
    const c = try g.addNode(.{ .x = 100, .y = 150 }, true);

    // Now A should connect to C (nearest above), NOT B
    const a_edges = g.getEdges(a);
    try std.testing.expectEqual(@as(usize, 1), a_edges.len);
    try std.testing.expectEqual(c, a_edges[0].to);

    // C should connect to both A (below) and B (above)
    const c_edges = g.getEdges(c);
    try std.testing.expectEqual(@as(usize, 2), c_edges.len);

    // B should connect to C only, NOT A
    const b_edges = g.getEdges(b);
    try std.testing.expectEqual(@as(usize, 1), b_edges.len);
    try std.testing.expectEqual(c, b_edges[0].to);
}

// --- Stairs ---

test "stair nodes on same Y axis connect" {
    var g = Graph.init(std.testing.allocator, test_config);
    defer g.deinit();

    // Two stair nodes on same Y=300, X differs by 100
    const a = try g.addNode(.{ .x = 100, .y = 300 }, true);
    const b = try g.addNode(.{ .x = 200, .y = 300 }, true);

    // Should have Y-axis stair connection
    const a_edges = g.getEdges(a);
    try std.testing.expect(a_edges.len >= 1);

    var has_b = false;
    for (a_edges) |e| {
        if (e.to == b) has_b = true;
    }
    try std.testing.expect(has_b);
}

test "non-stair nodes on same Y connect via walking" {
    var g = Graph.init(std.testing.allocator, test_config);
    defer g.deinit();

    // Y-axis (same Y, horizontal, same floor) is a regular walk connection —
    // it does NOT require a stair. Two non-stair nodes on the same Y axis
    // within max_horizontal_distance should connect.
    const a = try g.addNode(.{ .x = 100, .y = 100 }, false);
    const b = try g.addNode(.{ .x = 200, .y = 100 }, false);

    const a_edges = g.getEdges(a);
    try std.testing.expectEqual(@as(usize, 1), a_edges.len);
    try std.testing.expectEqual(b, a_edges[0].to);
}

test "stair connection respects max_horizontal_distance" {
    var g = Graph.init(std.testing.allocator, test_config);
    defer g.deinit();

    // Two stair nodes on same Y but 200 apart (exceeds max_horizontal_distance=150)
    const a = try g.addNode(.{ .x = 100, .y = 300 }, true);
    _ = try g.addNode(.{ .x = 300, .y = 300 }, true);

    try std.testing.expectEqual(@as(usize, 0), g.getEdges(a).len);
}

test "same Y nearest-neighbor wins regardless of stair flag" {
    // Y-axis connects via walking (stair flag is irrelevant). The
    // nearest-neighbor rule still applies: A at x=100 reaches C at
    // x=180 (dist 80) instead of B at x=200 (dist 100), because C
    // is nearer on the positive X direction. The stair flags on A
    // and C are incidental — what we're really asserting is the
    // nearest-neighbor tiebreaker on the same floor.
    var g = Graph.init(std.testing.allocator, test_config);
    defer g.deinit();

    const a = try g.addNode(.{ .x = 100, .y = 300 }, true);
    _ = try g.addNode(.{ .x = 200, .y = 300 }, false);
    const c = try g.addNode(.{ .x = 180, .y = 300 }, true);

    const a_edges = g.getEdges(a);
    var has_c = false;
    for (a_edges) |e| {
        if (e.to == c) has_c = true;
    }
    try std.testing.expect(has_c);
}

// --- removeNode ---

test "removes edges when node is removed" {
    var g = Graph.init(std.testing.allocator, test_config);
    defer g.deinit();

    // Stairs so the X-axis pair connects under new semantics.
    const a = try g.addNode(.{ .x = 100, .y = 100 }, true);
    const b = try g.addNode(.{ .x = 100, .y = 200 }, true);

    // Verify connected
    try std.testing.expectEqual(@as(usize, 1), g.getEdges(a).len);
    try std.testing.expectEqual(@as(usize, 1), g.getEdges(b).len);

    g.removeNode(a);

    // B should have no edges to A anymore
    try std.testing.expectEqual(@as(usize, 0), g.getEdges(b).len);
    // Node count decreases
    try std.testing.expectEqual(@as(u32, 1), g.nodeCount());
}

test "sets dirty flag on removeNode" {
    var g = Graph.init(std.testing.allocator, test_config);
    defer g.deinit();

    _ = try g.addNode(.{ .x = 100, .y = 100 }, false);
    g.dirty = false;

    g.removeNode(0);
    try std.testing.expect(g.dirty);
}

test "totalSlots includes tombstones, nodeCount does not" {
    var g = Graph.init(std.testing.allocator, test_config);
    defer g.deinit();

    _ = try g.addNode(.{ .x = 100, .y = 100 }, false); // node 0
    _ = try g.addNode(.{ .x = 100, .y = 200 }, false); // node 1
    _ = try g.addNode(.{ .x = 100, .y = 300 }, false); // node 2

    try std.testing.expectEqual(@as(u32, 3), g.nodeCount());
    try std.testing.expectEqual(@as(u32, 3), g.totalSlots());

    g.removeNode(1); // tombstone at slot 1

    try std.testing.expectEqual(@as(u32, 2), g.nodeCount());
    try std.testing.expectEqual(@as(u32, 3), g.totalSlots()); // still 3 slots
    try std.testing.expect(g.isRemoved(1));
    try std.testing.expect(!g.isRemoved(0));
    try std.testing.expect(!g.isRemoved(2));
}

test "stair connects at distance 250 with max_horizontal_distance=300" {
    const wide_config = Config{
        .max_vertical_distance = 200.0,
        .max_horizontal_distance = 300.0,
        .axis_tolerance = 1.0,
    };
    var g = Graph.init(std.testing.allocator, wide_config);
    defer g.deinit();

    // Two stair nodes 250 apart on same Y (like the game's x=150 → x=400)
    const a = try g.addNode(.{ .x = 150, .y = 300 }, true);
    const b = try g.addNode(.{ .x = 400, .y = 300 }, true);

    const a_edges = g.getEdges(a);
    try std.testing.expectEqual(@as(usize, 1), a_edges.len);
    try std.testing.expectEqual(b, a_edges[0].to);
    try std.testing.expectApproxEqAbs(@as(f32, 250.0), a_edges[0].cost, 0.01);
}

test "stair does NOT connect at distance 250 with max_horizontal_distance=150" {
    var g = Graph.init(std.testing.allocator, test_config); // max_horizontal_distance=150
    defer g.deinit();

    const a = try g.addNode(.{ .x = 150, .y = 300 }, true);
    _ = try g.addNode(.{ .x = 400, .y = 300 }, true);

    // Should NOT connect (250 > 150)
    try std.testing.expectEqual(@as(usize, 0), g.getEdges(a).len);
}

test "removed node is skipped by addNode connections" {
    var g = Graph.init(std.testing.allocator, test_config);
    defer g.deinit();

    const a = try g.addNode(.{ .x = 100, .y = 100 }, false);
    _ = try g.addNode(.{ .x = 100, .y = 200 }, false);

    g.removeNode(a);

    // New node on same X should NOT connect to removed node
    const c = try g.addNode(.{ .x = 100, .y = 150 }, false);
    const c_edges = g.getEdges(c);

    for (c_edges) |e| {
        try std.testing.expect(e.to != a);
    }
}

// --- addLink (authored edges) ---

fn hasEdge(g: *const Graph, from: u32, to: u32) bool {
    for (g.getEdges(from)) |e| {
        if (e.to == to) return true;
    }
    return false;
}

test "addLink connects diagonal nodes both ways at their straight-line cost" {
    var g = Graph.init(std.testing.allocator, test_config);
    defer g.deinit();

    // A flight of steps: the axis auto-connect can't link these.
    const top = try g.addNode(.{ .x = 88, .y = 28 }, false);
    const bottom = try g.addNode(.{ .x = 126, .y = 0 }, false);
    try std.testing.expect(!hasEdge(&g, top, bottom));

    g.dirty = false;
    try g.addLink(top, bottom);

    try std.testing.expect(hasEdge(&g, top, bottom));
    try std.testing.expect(hasEdge(&g, bottom, top));
    try std.testing.expectApproxEqAbs(@sqrt(@as(f32, 38 * 38 + 28 * 28)), g.getEdges(top)[0].cost, 0.001);
    try std.testing.expect(g.dirty);
}

test "addLink is a no-op when the nodes are already linked" {
    var g = Graph.init(std.testing.allocator, test_config);
    defer g.deinit();

    const a = try g.addNode(.{ .x = 0, .y = 0 }, false);
    const b = try g.addNode(.{ .x = 50, .y = 0 }, false); // auto-connected
    try g.addLink(a, b);
    try g.addLink(b, a);

    try std.testing.expectEqual(@as(usize, 1), g.getEdges(a).len);
    try std.testing.expectEqual(@as(usize, 1), g.getEdges(b).len);
}

test "addLink rejects a self-link and a removed node" {
    var g = Graph.init(std.testing.allocator, test_config);
    defer g.deinit();

    const a = try g.addNode(.{ .x = 0, .y = 0 }, false);
    const b = try g.addNode(.{ .x = 40, .y = 30 }, false);
    try std.testing.expectError(error.InvalidNode, g.addLink(a, a));
    g.removeNode(b);
    try std.testing.expectError(error.InvalidNode, g.addLink(a, b));
    try std.testing.expectError(error.InvalidNode, g.addLink(a, 99));
}

test "a diagonal link survives a later node landing on either end's axis" {
    var g = Graph.init(std.testing.allocator, test_config);
    defer g.deinit();

    const top = try g.addNode(.{ .x = 88, .y = 28 }, false);
    const bottom = try g.addNode(.{ .x = 126, .y = 0 }, false);
    try g.addLink(top, bottom);
    // Neighbours on both ends' rows: the in-between pruning only drops
    // edges between two nodes on the new node's own axis.
    _ = try g.addNode(.{ .x = 10, .y = 28 }, false);
    _ = try g.addNode(.{ .x = 176, .y = 0 }, false);
    _ = try g.addNode(.{ .x = 107, .y = 0 }, false);

    try std.testing.expect(hasEdge(&g, top, bottom));
    try std.testing.expect(hasEdge(&g, bottom, top));
}

test "nearestNodeWithin picks the closest live node inside the tolerance" {
    var g = Graph.init(std.testing.allocator, test_config);
    defer g.deinit();

    const a = try g.addNode(.{ .x = 100, .y = 0 }, false);
    const b = try g.addNode(.{ .x = 103, .y = 0 }, false);

    try std.testing.expectEqual(@as(?u32, b), g.nearestNodeWithin(.{ .x = 102, .y = 1 }, 4));
    try std.testing.expectEqual(@as(?u32, null), g.nearestNodeWithin(.{ .x = 120, .y = 0 }, 4));
    g.removeNode(b);
    try std.testing.expectEqual(@as(?u32, a), g.nearestNodeWithin(.{ .x = 102, .y = 1 }, 4));
}

test "stairs out of each other's reach, added top down, stay unlinked" {
    var g = Graph.init(std.testing.allocator, test_config);
    defer g.deinit();
    var id: [5]u32 = undefined;
    for (&id, 0..) |*n, i| n.* = try g.addNode(.{ .x = 0, .y = @as(f32, @floatFromInt(5 - i)) * 250 }, true);
    for (id) |a| for (id) |b| try std.testing.expect(!linked(&g, a, b));
}

test "a node out of a stair's reach, under its link, leaves that link" {
    // N is in S's column and above F, but a pixel to the side: just over
    // `max_vertical_distance` from S, where F is just at it.
    var g = Graph.init(std.testing.allocator, test_config);
    defer g.deinit();
    const f = try g.addNode(.{ .x = 0, .y = 0 }, false);
    const s = try g.addNode(.{ .x = 0, .y = 200 }, true);
    try std.testing.expect(linked(&g, s, f));
    const n = try g.addNode(.{ .x = 1, .y = 0.001 }, false);
    try std.testing.expect(linked(&g, s, f));
    try std.testing.expect(!linked(&g, s, n));
}
