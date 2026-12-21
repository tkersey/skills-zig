const std = @import("std");
const t = @import("types.zig");
const limits = @import("../limits.zig");
const Allocator = std.mem.Allocator;

const Key = struct {
    remaining: u8,
    states: u64,

    fn order(self: Key, node: t.Node) std.math.Order {
        if (self.remaining != node.remaining) return std.math.order(self.remaining, node.remaining);
        return std.math.order(self.states, node.states);
    }
};

fn before(_: void, left: t.Node, right: t.Node) bool {
    const key: Key = .{ .remaining = left.remaining, .states = left.states };
    return key.order(right) == .lt;
}

pub fn find(game: t.Game, remaining: u8, states: u64) u32 {
    const key: Key = .{ .remaining = remaining, .states = states };
    return @intCast(std.sort.binarySearch(t.Node, game.nodes, key, Key.order) orelse unreachable);
}

const UnsafeEdge = struct { from: u8, to: u8 };
pub const Exclusion = union(enum) { unsafe_edge: UnsafeEdge, losing: u32 };

const Outcomes = struct {
    groups: [limits.wp_states_max]u64 = @splat(0),
    unsafe_edge: ?UnsafeEdge = null,
};

fn outcomes(
    model: t.Model,
    states: u64,
    action: usize,
    visits_left: *u32,
) ?Outcomes {
    var result: Outcomes = .{};
    var members = states;
    while (members != 0) : (members &= members - 1) {
        const from = @ctz(members);
        const row = model.states[from].rows[action];
        if (row.len > visits_left.*) return null;
        visits_left.* -= @intCast(row.len);
        for (row) |edge| {
            if (!edge.ok and result.unsafe_edge == null) {
                result.unsafe_edge = .{ .from = from, .to = edge.to };
            }
            result.groups[model.states[edge.to].view] |= t.bit(edge.to);
        }
    }
    return result;
}

pub fn exclusion(model: t.Model, game: t.Game, node: t.Node, action: u8) Exclusion {
    std.debug.assert(node.remaining > 0 and model.phase(node.states) == .active);
    std.debug.assert(node.viable & t.bit(action) == 0);
    var visits: u32 = limits.wp_edges_max;
    const next = outcomes(model, node.states, action, &visits).?;
    if (next.unsafe_edge) |edge| return .{ .unsafe_edge = edge };
    for (next.groups[0..model.views.len]) |child| {
        if (child == 0) continue;
        const index = find(game, node.remaining - 1, child);
        if (!game.nodes[index].winning) return .{ .losing = index };
    }
    unreachable;
}

const Budget = struct {
    keys: u32 = limits.wp_nodes_max,
    visits: u32 = limits.wp_game_visits_max,
};

const Dependency = struct { parent: u16, child: u16, action: u8 };

comptime {
    std.debug.assert(limits.wp_nodes_max - 1 <= std.math.maxInt(u16));
}

const Closure = struct {
    model: t.Model,
    scratch: Allocator,
    left: Budget,
    queue: std.array_hash_map.Auto(Key, u64) = .empty,
    dependencies: std.ArrayList(Dependency) = .empty,

    fn include(self: *Closure, key: Key) !u16 {
        if (self.queue.getIndex(key)) |index| return @intCast(index);
        if (self.left.keys == 0) return error.AnalysisLimit;
        self.left.keys -= 1;
        const index = self.queue.count();
        try self.queue.putNoClobber(self.scratch, key, 0);
        return @intCast(index);
    }

    fn expand(self: *Closure, index: u16) !void {
        const key = self.queue.keys()[index];
        if (key.remaining == 0 or self.model.phase(key.states) != .active) return;
        for (0..self.model.actions.len) |action| {
            const next = outcomes(self.model, key.states, action, &self.left.visits) orelse
                return error.AnalysisLimit;
            if (next.unsafe_edge == null) self.queue.values()[index] |= t.bit(action);
            for (next.groups[0..self.model.views.len]) |states| {
                if (states == 0) continue;
                const child = try self.include(.{
                    .remaining = key.remaining - 1,
                    .states = states,
                });
                std.debug.assert(child > index);
                if (next.unsafe_edge != null) continue;
                try self.dependencies.append(self.scratch, .{
                    .parent = index,
                    .child = child,
                    .action = @intCast(action),
                });
            }
        }
    }

    fn winning(self: *const Closure, index: usize) bool {
        return self.queue.values()[index] != 0 or
            self.model.phase(self.queue.keys()[index].states) == .goal;
    }

    fn compute(self: *Closure) !usize {
        for (0..self.model.views.len) |view| {
            const states = self.model.initialGroup(@intCast(view));
            if (states != 0) _ = try self.include(.{
                .states = states,
                .remaining = self.model.horizon,
            });
        }
        const roots = self.queue.count();
        var cursor: usize = 0;
        while (cursor < self.queue.count()) : (cursor += 1) try self.expand(@intCast(cursor));
        var dependencies = std.mem.reverseIterator(self.dependencies.items);
        while (dependencies.next()) |link| {
            if (!self.winning(link.child)) self.queue.values()[link.parent] &= ~t.bit(link.action);
        }
        return roots;
    }
};

pub fn solve(arena: Allocator, scratch: Allocator, model: t.Model) error{OutOfMemory}!t.Game {
    return bounded(arena, scratch, model, .{});
}

fn bounded(arena: Allocator, scratch: Allocator, model: t.Model, budget: Budget) !t.Game {
    var closure: Closure = .{ .model = model, .scratch = scratch, .left = budget };
    defer closure.queue.deinit(scratch);
    defer closure.dependencies.deinit(scratch);
    const count = closure.compute() catch |err| switch (err) {
        error.AnalysisLimit => return .{ .status = .analysis_limit },
        error.OutOfMemory => return error.OutOfMemory,
    };
    const nodes = try arena.alloc(t.Node, closure.queue.count());
    for (nodes, closure.queue.keys(), 0..) |*node, key, index| {
        node.* = .{
            .states = key.states,
            .remaining = key.remaining,
            .winning = closure.winning(index),
            .viable = closure.queue.values()[index],
        };
    }
    std.mem.sort(t.Node, nodes, {}, before);
    const roots = try arena.alloc(u32, count);
    const game: t.Game = .{ .status = .complete, .roots = roots, .nodes = nodes };
    for (roots, closure.queue.keys()[0..count]) |*root, key| {
        root.* = find(game, model.horizon, key.states);
    }
    return game;
}

const testing = std.testing;

test "H07 H19 closure charges shared keys once including unsafe successors" {
    try testing.checkAllAllocationFailures(testing.allocator, checkClosure, .{});
}

fn checkClosure(allocator: Allocator) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const success = t.Edge{ .to = 1, .ok = true };
    const failure = t.Edge{ .to = 2, .ok = true };
    const model = t.Model{
        .horizon = 1,
        .actions = &.{ "safe", "unsafe", "conditional" },
        .states = &.{
            .{ .id = "A", .view = 0, .phase = .active, .rows = &.{
                &.{success},
                &.{ failure, .{ .to = 1, .ok = false } },
                &.{ success, failure },
            } },
            .{ .id = "receipt", .view = 1, .phase = .goal, .rows = &.{} },
            .{ .id = "miss", .view = 2, .phase = .failed, .rows = &.{} },
            .{ .id = "other", .view = 1, .phase = .goal, .rows = &.{} },
            .{ .id = "B", .view = 0, .phase = .active, .rows = &.{
                &.{success},
                &.{.{ .to = 3, .ok = false }},
                &.{failure},
            } },
        },
        .views = &.{ "start", "done", "fail" },
        .initial = &.{ 4, 1, 0 },
        .raw_target = null,
        .deployed_target = null,
        .source = .null,
    };
    const game = try bounded(arena.allocator(), allocator, model, .{ .keys = 5, .visits = 8 });
    try testing.expectEqual(t.Status.complete, game.status);
    try testing.expectEqualSlices(u32, &.{ 4, 3 }, game.roots);
    try testing.expectEqual(5, game.nodes.len);
    try testing.expectEqual(10, game.nodes[2].states);
    try testing.expect(game.nodes[2].winning);
    const root = game.nodes[game.roots[0]];
    try testing.expectEqual(17, root.states);
    try testing.expectEqual(1, root.viable);
    try testing.expectEqual(
        UnsafeEdge{ .from = 0, .to = 1 },
        exclusion(model, game, root, 1).unsafe_edge,
    );
    try testing.expectEqual(1, exclusion(model, game, root, 2).losing);
    for ([_]Budget{ .{ .keys = 4 }, .{ .visits = 7 } }) |budget| {
        const partial = try bounded(arena.allocator(), allocator, model, budget);
        try testing.expectEqual(t.Status.analysis_limit, partial.status);
        try testing.expectEqual(0, partial.nodes.len);
        try testing.expectEqual(0, partial.roots.len);
    }
}
