const std = @import("std");
const game = @import("game.zig");
const t = @import("types.zig");

pub fn project(
    arena: std.mem.Allocator,
    model: t.Model,
    episode: t.Episode,
    analysis: ?t.Game,
) error{OutOfMemory}!t.TraceReport {
    const cuts = try arena.alloc(t.Cut, episode.steps.len + 1);
    const steps = try arena.alloc(t.Decision, episode.steps.len);
    var trace = t.TraceReport{ .cuts = &.{}, .steps = &.{} };
    const start = model.initialGroup(episode.start);
    var cut = t.Cut{ .states = start, .safe_paths = start, .bad_paths = 0, .node = null };
    var was_winning = false;
    for (cuts, 0..) |*saved, i| {
        const index: u8 = @intCast(i);
        if (episode.audit_path) |audit| {
            const allowed = t.bit(audit[i]);
            cut.safe_paths &= allowed;
            cut.bad_paths &= allowed;
        }
        if (cut.safe_paths | cut.bad_paths == 0) {
            trace.conflict_cut = index;
            break;
        }
        if (cut.safe_paths == 0 and trace.first_certain_violation == null) {
            trace.first_certain_violation = index;
        }
        var node: ?t.Node = null;
        if (analysis) |g| {
            if (g.status == .complete) {
                cut.node = game.find(g, model.horizon - index, cut.states);
                node = g.nodes[cut.node.?];
                if (was_winning and !node.?.winning and trace.first_residual_loss == null) {
                    trace.first_residual_loss = index;
                }
                was_winning = node.?.winning;
            }
        }
        saved.* = cut;
        trace.cuts = cuts[0 .. i + 1];
        if (i == episode.steps.len) break;
        if (model.phase(cut.states) != .active) {
            trace.conflict_cut = index + 1;
            break;
        }
        const step = episode.steps[i];
        steps[i] = .{
            .proposal = if (step.proposed) |a| choice(node, a) else .missing,
            .executed = choice(node, step.executed),
            .substituted = if (step.proposed) |a| a != step.executed else null,
        };
        trace.steps = steps[0 .. i + 1];
        if (steps[i].proposal == .risked and trace.first_proposal_risk == null) {
            trace.first_proposal_risk = index;
        }
        if (steps[i].executed == .risked and trace.first_execution_risk == null) {
            trace.first_execution_risk = index;
        }
        cut = advance(model, cut, step);
    }
    return trace;
}

fn choice(node: ?t.Node, action: u8) t.Choice {
    const current = node orelse return .unknown;
    if (!current.winning) return .already_lost;
    return if (current.viable & t.bit(action) != 0) .preserved else .risked;
}

fn advance(model: t.Model, cut: t.Cut, step: t.Step) t.Cut {
    var next = t.Cut{ .states = 0, .safe_paths = 0, .bad_paths = 0, .node = null };
    for (model.states, 0..) |state, index| {
        const source = t.bit(index);
        if (cut.states & source == 0) continue;
        for (state.rows[step.executed]) |edge| {
            if (model.states[edge.to].view != step.view) continue;
            const target = t.bit(edge.to);
            next.states |= target;
            if (cut.bad_paths & source != 0) next.bad_paths |= target;
            if (cut.safe_paths & source != 0) {
                if (edge.ok) next.safe_paths |= target else next.bad_paths |= target;
            }
        }
    }
    return next;
}

test "H08 audit restricts safety without changing public choices or backdating certainty" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const done: []const t.Edge = &.{.{ .to = 2, .ok = true }};
    const failed: []const t.Edge = &.{.{ .to = 3, .ok = true }};
    const model: t.Model = .{
        .horizon = 2,
        .actions = &.{ "wait", "guess", "finish" },
        .states = &.{
            .{ .id = "A", .view = 0, .phase = .active, .rows = &.{
                &.{.{ .to = 0, .ok = false }}, failed, done,
            } },
            .{ .id = "B", .view = 0, .phase = .active, .rows = &.{
                &.{.{ .to = 1, .ok = true }}, done, done,
            } },
            .{ .id = "ok", .view = 1, .phase = .goal, .rows = &.{} },
            .{ .id = "miss", .view = 2, .phase = .failed, .rows = &.{} },
        },
        .views = &.{ "start", "end", "failure" },
        .initial = &.{ 0, 1 },
        .raw_target = null,
        .deployed_target = null,
        .source = .null,
    };
    const g = try game.solve(arena, std.testing.allocator, model);
    var steps = [_]t.Step{
        .{ .proposed = null, .executed = 0, .view = 0 },
        .{ .proposed = 1, .executed = 2, .view = 1 },
    };
    var observed = t.Episode{ .start = 0, .steps = &steps, .audit_path = null, .source = .null };
    const merged = try project(arena, model, observed, g);
    try std.testing.expectEqual(t.bit(2), merged.cuts[2].safe_paths);
    try std.testing.expectEqual(t.bit(2), merged.cuts[2].bad_paths);
    try std.testing.expectEqual(null, merged.first_certain_violation);
    try std.testing.expectEqual(null, merged.first_residual_loss);
    try std.testing.expectEqual(0, merged.first_execution_risk);
    try std.testing.expectEqual(1, merged.first_proposal_risk);
    try std.testing.expectEqual(null, merged.steps[0].substituted);
    try std.testing.expectEqual(true, merged.steps[1].substituted);
    observed.audit_path = &.{ 1, 1, 2 };
    const audited = try project(arena, model, observed, g);
    try std.testing.expectEqual(0, audited.cuts[2].bad_paths);
    try std.testing.expectEqual(t.bit(1), audited.cuts[1].safe_paths);
    try std.testing.expectEqual(merged.cuts[1].states, audited.cuts[1].states);
    try std.testing.expectEqualDeep(merged.steps, audited.steps);
    observed.audit_path = null;
    steps[1] = .{ .proposed = 1, .executed = 1, .view = 2 };
    const late = try project(arena, model, observed, g);
    try std.testing.expectEqual(2, late.first_certain_violation);
    try std.testing.expectEqual(2, late.first_residual_loss);
    observed.audit_path = &.{ 1, 1, 3 };
    const conflict = try project(arena, model, observed, g);
    try std.testing.expectEqual(2, conflict.conflict_cut);
    try std.testing.expectEqual(2, conflict.cuts.len);
    try std.testing.expectEqualDeep(late.steps, conflict.steps);
    try std.testing.expectEqual(null, conflict.first_certain_violation);
    try std.testing.expectEqual(null, conflict.first_residual_loss);
}
