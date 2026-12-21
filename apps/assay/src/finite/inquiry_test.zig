const std = @import("std");
const t = @import("types.zig");
const game = @import("game.zig");
const episode = @import("episode.zig");

const done = 28;
const miss = 29;

fn inquiry(arena: std.mem.Allocator) !t.Model {
    const states = try arena.alloc(t.State, 30);
    const rows = try arena.alloc([10][]const t.Edge, 28);
    const edges = try arena.alloc(t.Edge, states.len);
    for (edges, 0..) |*edge, i| edge.* = .{ .to = @intCast(i), .ok = true };
    for (states, 0..) |*state, i| {
        const view: u8 = switch (i) {
            0...3 => 0,
            4...19 => 1,
            20...22 => 2,
            23...25 => 3,
            else => @intCast(i - 22),
        };
        if (i < done) rows[i] = @splat(edges[miss..][0..1]);
        state.* = .{
            .id = try std.fmt.allocPrint(arena, "s{d}", .{i}),
            .view = view,
            .phase = if (i == done) .goal else if (i == miss) .failed else .active,
            .rows = if (i < done) &rows[i] else &.{},
        };
    }
    for (0..4) |world| {
        for (0..4) |reservation| {
            const sealed = 4 + 4 * world + reservation;
            rows[world][reservation] = edges[sealed..][0..1];
            const responses = try arena.alloc(t.Edge, 3);
            responses[0] = edges[done];
            for (0..2) |lot| {
                const mask = @as(usize, 1) << @intCast(lot);
                const value: usize = @intFromBool(world & mask != 0);
                const source = if (reservation & mask == 0) 2 else value;
                responses[lot + 1] = edges[20 + lot * 3 + source];
            }
            rows[sealed][5] = responses;
        }
    }
    for (0..2) |value| {
        rows[20 + value][6] = edges[26 + value ..][0..1];
        rows[23 + value][6] = edges[26 + value ..][0..1];
        rows[26 + value][7 + value] = edges[done..][0..1];
    }
    return .{
        .actions = &.{
            "drop",
            "left",
            "right",
            "both",
            "pool",
            "await",
            "read",
            "match",
            "differ",
            "replay",
        },
        .views = &.{ "start", "sealed", "askL", "askR", "v20", "v23", "receipt", "refused" },
        .states = states,
        .initial = &.{ 0, 1, 2, 3 },
        .horizon = 4,
        .raw_target = null,
        .deployed_target = null,
        .source = .null,
    };
}

test "H25 enumerate dedicated reservation histories from the available responses" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const model = try inquiry(arena);
    const result = try game.solve(arena, std.testing.allocator, model);
    try std.testing.expectEqual(t.bit(3), result.nodes[result.roots[0]].viable);
    var successes: usize = 0;
    var failures: usize = 0;
    for (model.initial) |world| {
        for (0..4) |reservation| {
            const sealed = model.states[world].rows[reservation][0].to;
            const replies = model.states[sealed].rows[5];
            try std.testing.expectEqual(3, replies.len);
            for (replies, 0..) |reply, request| {
                var path = [_]u8{ world, sealed, reply.to, 0, 0 };
                var actions = [_]u8{ @intCast(reservation), 5, 6, 0 };
                var length: usize = 2;
                if (request != 0) {
                    path[3] = model.states[reply.to].rows[6][0].to;
                    length += 1;
                    if (path[3] != miss) {
                        actions[3] = 7 + if (request == 1) (world % 2) else (world / 2);
                        path[4] = model.states[path[3]].rows[actions[3]][0].to;
                        length += 1;
                    }
                }
                var steps: [4]t.Step = undefined;
                for (steps[0..length], 0..) |*step, i| {
                    step.* = .{
                        .proposed = actions[i],
                        .executed = actions[i],
                        .view = model.states[path[i + 1]].view,
                    };
                }
                const trace = try episode.project(arena, model, .{
                    .start = 0,
                    .steps = steps[0..length],
                    .audit_path = path[0 .. length + 1],
                    .source = .null,
                }, result);
                try std.testing.expectEqual(null, trace.conflict_cut);
                const won = request == 0 or reservation == request or reservation == 3;
                try std.testing.expectEqual(
                    t.bit(if (won) done else miss),
                    trace.cuts[length].safe_paths,
                );
                try std.testing.expectEqual(
                    if (reservation == 3) t.Choice.preserved else .risked,
                    trace.steps[0].executed,
                );
                if (request == 0) try std.testing.expectEqual(2, trace.steps.len);
                if (won) successes += 1 else failures += 1;
            }
        }
    }
    try std.testing.expectEqual(32, successes);
    try std.testing.expectEqual(16, failures);
}
