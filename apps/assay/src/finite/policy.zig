const std = @import("std");
const t = @import("types.zig");
const limits = @import("../limits.zig");
const Judgment = @import("../documents.zig").Judgment;
const Allocator = std.mem.Allocator;

const Key = struct {
    history: u32,
    state: u8,
    remaining: u8,
    missing_child: bool = false,
};

const Result = struct {
    cause: ?t.Cause = null,
    edge: ?t.Edge = null,

    fn judgment(self: Result) Judgment {
        const cause = self.cause orelse return .supported;
        return if (cause == .missing_decision) .unresolved else .refuted;
    }

    fn prepend(self: *Result, edge: t.Edge, cause: ?t.Cause) void {
        const reason = cause orelse return;
        if (reason == .missing_decision and self.judgment() == .refuted) return;
        self.* = .{ .cause = reason, .edge = edge };
    }
};

const Budget = struct {
    keys: u32 = limits.wp_policy_keys_max,
    visits: u32 = limits.wp_policy_visits_max,
};

const Dependency = struct { parent: u16, child: ?u16, edge: t.Edge };

comptime {
    std.debug.assert(limits.wp_policy_keys_max - 1 <= std.math.maxInt(u16));
}

const Evaluation = struct {
    model: t.Model,
    table: t.Policy,
    scratch: Allocator,
    left: Budget,
    queue: std.array_hash_map.Auto(Key, Result) = .empty,
    dependencies: std.ArrayList(Dependency) = .empty,

    fn start(self: *const Evaluation, state: u8) Key {
        return .{
            .state = state,
            .history = self.model.states[state].view,
            .remaining = self.model.horizon,
        };
    }

    fn child(self: *const Evaluation, parent: Key, action: u8, state: u8) Key {
        const history = self.table.children.get(.{
            .parent = parent.history,
            .action = action,
            .view = self.model.states[state].view,
        });
        return .{
            .state = state,
            .history = history orelse parent.history,
            .remaining = parent.remaining - 1,
            .missing_child = history == null,
        };
    }

    fn include(self: *Evaluation, key: Key) !u16 {
        if (self.queue.getIndex(key)) |index| return @intCast(index);
        if (self.left.keys == 0) return error.AnalysisLimit;
        self.left.keys -= 1;
        const index = self.queue.count();
        try self.queue.putNoClobber(self.scratch, key, .{});
        return @intCast(index);
    }

    fn expand(self: *Evaluation, index: u16, key: Key) !Result {
        const state = self.model.states[key.state];
        switch (state.phase) {
            .goal => return .{},
            .failed => return .{ .cause = .failed_terminal },
            .active => if (key.remaining == 0) return .{ .cause = .deadline },
        }
        if (key.missing_child) return .{ .cause = .missing_decision };
        const action = self.table.decisions[key.history] orelse
            return .{ .cause = .missing_decision };
        const row = state.rows[action];
        if (row.len > self.left.visits) return error.AnalysisLimit;
        self.left.visits -= @intCast(row.len);
        for (row) |edge| {
            const next = if (edge.ok) try self.include(self.child(key, action, edge.to)) else null;
            std.debug.assert(next == null or next.? > index);
            try self.dependencies.append(self.scratch, .{
                .parent = index,
                .child = next,
                .edge = edge,
            });
        }
        return .{};
    }

    fn compute(self: *Evaluation) !void {
        for (self.model.initial) |state| _ = try self.include(self.start(state));
        var cursor: usize = 0;
        while (cursor < self.queue.count()) : (cursor += 1) {
            const result = try self.expand(@intCast(cursor), self.queue.keys()[cursor]);
            self.queue.values()[cursor] = result;
        }
        const results = self.queue.values();
        var dependencies = std.mem.reverseIterator(self.dependencies.items);
        while (dependencies.next()) |link| {
            const cause = if (link.child) |next| results[next].cause else .unsafe_edge;
            results[link.parent].prepend(link.edge, cause);
        }
    }

    fn witness(self: *const Evaluation, arena: Allocator, root: Key) !t.Case {
        const state = self.model.states[root.state].id;
        var key = root;
        var result = self.queue.get(key).?;
        const cause = result.cause orelse return .{
            .state = state,
            .judgment = .supported,
            .path = null,
        };
        const judgment = result.judgment();
        var actions: [limits.wp_horizon_max]t.Id = undefined;
        var states: [limits.wp_horizon_max + 1]t.Id = undefined;
        states[0] = state;
        var count: usize = 0;
        while (result.edge) |edge| {
            const action = self.table.decisions[key.history].?;
            actions[count] = self.model.actions[action];
            count += 1;
            states[count] = self.model.states[edge.to].id;
            if (!edge.ok) break;
            key = self.child(key, action, edge.to);
            result = self.queue.get(key).?;
            std.debug.assert(result.cause == cause);
        }
        return .{
            .state = state,
            .judgment = judgment,
            .path = .{
                .actions = try arena.dupe(t.Id, actions[0..count]),
                .states = try arena.dupe(t.Id, states[0 .. count + 1]),
                .cause = cause,
            },
        };
    }
};

pub fn solve(
    arena: Allocator,
    scratch: Allocator,
    model: t.Model,
    table: t.Policy,
) error{OutOfMemory}!t.PolicyReport {
    return bounded(arena, scratch, model, table, .{});
}

fn bounded(
    arena: Allocator,
    scratch: Allocator,
    model: t.Model,
    table: t.Policy,
    budget: Budget,
) !t.PolicyReport {
    var analysis: Evaluation = .{
        .model = model,
        .table = table,
        .scratch = scratch,
        .left = budget,
    };
    defer analysis.queue.deinit(scratch);
    defer analysis.dependencies.deinit(scratch);
    analysis.compute() catch |err| switch (err) {
        error.AnalysisLimit => return .{ .status = .analysis_limit },
        error.OutOfMemory => return error.OutOfMemory,
    };
    const cases = try arena.alloc(t.Case, model.initial.len);
    for (model.initial, cases) |state, *case| {
        case.* = try analysis.witness(arena, analysis.start(state));
    }
    return .{ .status = .complete, .cases = cases };
}

const testing = std.testing;

test "H07 H09 H19 fixed policy prioritizes first refutation and still visits all branches" {
    try testing.checkAllAllocationFailures(testing.allocator, checkBranches, .{});
}

fn checkBranches(allocator: Allocator) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const open = t.Edge{ .to = 2, .ok = true };
    const model = t.Model{
        .horizon = 2,
        .actions = &.{"send"},
        .states = &.{
            .{ .id = "A", .view = 0, .phase = .active, .rows = &.{&.{
                open, .{ .to = 3, .ok = false }, .{ .to = 4, .ok = true },
            }} },
            .{ .id = "B", .view = 0, .phase = .active, .rows = &.{&.{
                open, .{ .to = 5, .ok = true },
            }} },
            .{ .id = "wait", .view = 1, .phase = .active, .rows = &.{&.{open}} },
            .{ .id = "duplicate", .view = 2, .phase = .goal, .rows = &.{} },
            .{ .id = "refusal", .view = 3, .phase = .failed, .rows = &.{} },
            .{ .id = "receipt", .view = 2, .phase = .goal, .rows = &.{} },
        },
        .views = &.{ "start", "pending", "done", "failed" },
        .initial = &.{ 0, 1 },
        .raw_target = "raw",
        .deployed_target = null,
        .source = .null,
    };
    const table = t.Policy{ .decisions = &.{ 0, null, null, null }, .children = .empty };
    const exact = Budget{ .keys = 5, .visits = 5 };
    const report = try bounded(arena.allocator(), allocator, model, table, exact);
    try testing.expectEqual(t.Status.complete, report.status);
    try testing.expectEqual(Judgment.refuted, report.cases[0].judgment);
    const first = report.cases[0].path.?;
    try testing.expectEqual(t.Cause.unsafe_edge, first.cause);
    try testing.expectEqualStrings("duplicate", first.states[1]);
    try testing.expectEqual(Judgment.unresolved, report.cases[1].judgment);
    const second = report.cases[1].path.?;
    try testing.expectEqual(t.Cause.missing_decision, second.cause);
    try testing.expectEqual(1, second.actions.len);
    try testing.expectEqualStrings("wait", second.states[1]);
    for ([_]Budget{ .{ .keys = 4 }, .{ .visits = 4 } }) |budget| {
        const partial = try bounded(arena.allocator(), allocator, model, table, budget);
        try testing.expectEqual(t.Status.analysis_limit, partial.status);
        try testing.expectEqual(0, partial.cases.len);
    }
}
