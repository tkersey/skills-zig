const std = @import("std");
const docs = @import("../documents.zig");
const episode = @import("episode.zig");
const game = @import("game.zig");
const policy = @import("policy.zig");
const t = @import("types.zig");

const Allocator = std.mem.Allocator;

pub fn analyze(
    arena: Allocator,
    scratch: Allocator,
    contract: docs.Contract,
    evidence: docs.Evidence,
) error{OutOfMemory}!t.Report {
    var report = t.Report{ .findings = &.{} };
    const payload = evidence.hoare orelse return report;
    const model = contract.hoare.?;
    var need_game = false;
    var need_episode = false;
    var sides: std.enums.EnumSet(t.Side) = .empty;
    var count: usize = 0;
    for (evidence.records) |record| {
        const observation = record.observation orelse continue;
        if (observation != .finite_wp) continue;
        count += 1;
        switch (contract.obligations[record.obligation].check.finite_wp) {
            .capability => need_game = true,
            .trace_safe, .trace_goal => need_episode = true,
            .residual, .proposal, .executed => {
                need_game = true;
                need_episode = true;
            },
            .policy => |side| sides.insert(side),
            .policy_case => |case| sides.insert(case.side),
        }
    }
    if (need_game) report.game = try game.solve(arena, scratch, model);
    if (need_episode and payload.episode != null) {
        report.trace = try episode.project(arena, model, payload.episode.?, report.game);
    }
    if (sides.contains(.raw) and payload.raw != null) {
        report.raw = try policy.solve(arena, scratch, model, payload.raw.?);
    }
    if (sides.contains(.deployed) and payload.deployed != null) {
        report.deployed = try policy.solve(arena, scratch, model, payload.deployed.?);
    }
    const capability = if (report.game) |g| allRoots(g) else null;
    const raw = allCases(report.raw);
    const deployed = allCases(report.deployed);
    const findings = try arena.alloc(t.Finding, count);
    var cursor: usize = 0;
    for (contract.obligations, evidence.record_by_obligation) |item, record_index| {
        const record = evidence.records[record_index orelse continue];
        const observation = record.observation orelse continue;
        if (observation != .finite_wp) continue;
        const answer: Answer = switch (item.check.finite_wp) {
            .capability => capability.?,
            .policy => |side| if (side == .raw) raw else deployed,
            .policy_case => |case| oneCase(
                if (case.side == .raw) report.raw else report.deployed,
                case.index,
            ),
            .trace_safe => .{ .detail = traceDetail(model, report.trace, false) },
            .trace_goal => .{ .detail = traceDetail(model, report.trace, true) },
            .proposal, .executed, .residual => |index| atCut(&report, item.check.finite_wp, index),
        };
        findings[cursor] = .{
            .obligation_id = item.id,
            .result = answer.judgment(),
            .detail = answer.detail,
            .index = answer.index,
        };
        cursor += 1;
    }
    std.debug.assert(cursor == findings.len);
    report.findings = findings;
    return report;
}

const Answer = struct {
    detail: t.Detail,
    index: ?u32 = null,

    fn judgment(self: Answer) docs.Judgment {
        return switch (self.detail) {
            .winning, .closed, .preserved, .safe_prefix, .goal_reached => .supported,
            .losing,
            .unsafe_edge,
            .failed_terminal,
            .deadline,
            .risked,
            .already_lost,
            .unsafe_prefix,
            => .refuted,
            .missing_decision,
            .policy_absent,
            .proposal_missing,
            .ambiguous_safety,
            .empty_prefix,
            .open_prefix,
            .episode_absent,
            .model_conflict,
            .cut_unobserved,
            .analysis_limit,
            => .unresolved,
        };
    }
};

fn allRoots(g: t.Game) Answer {
    if (g.status == .analysis_limit) return .{ .detail = .analysis_limit };
    for (g.roots) |index| {
        if (!g.nodes[index].winning) return .{ .detail = .losing, .index = index };
    }
    return .{ .detail = .winning };
}

fn allCases(side: ?t.PolicyReport) Answer {
    const table = side orelse return .{ .detail = .policy_absent };
    if (table.status == .analysis_limit) return .{ .detail = .analysis_limit };
    var gap: ?u32 = null;
    for (table.cases, 0..) |case, index| {
        if (case.judgment == .refuted) return oneCase(table, @intCast(index));
        if (case.judgment == .unresolved and gap == null) gap = @intCast(index);
    }
    if (gap) |index| return oneCase(table, index);
    return .{ .detail = .closed };
}

fn oneCase(side: ?t.PolicyReport, index: u32) Answer {
    const table = side orelse return .{ .detail = .policy_absent };
    if (table.status == .analysis_limit) return .{ .detail = .analysis_limit };
    const case = table.cases[index];
    const detail: t.Detail = if (case.path) |path| switch (path.cause) {
        .unsafe_edge => .unsafe_edge,
        .failed_terminal => .failed_terminal,
        .deadline => .deadline,
        .missing_decision => .missing_decision,
    } else .closed;
    const answer = Answer{ .detail = detail, .index = index };
    std.debug.assert(answer.judgment() == case.judgment);
    return answer;
}

fn traceDetail(model: t.Model, maybe_trace: ?t.TraceReport, goal: bool) t.Detail {
    const trace = maybe_trace orelse return .episode_absent;
    if (trace.cuts.len == 0) return .model_conflict;
    const index = trace.cuts.len - 1;
    const cut = trace.cuts[index];
    if (cut.safe_paths == 0) return .unsafe_prefix;
    const phase = model.phase(cut.states);
    if (goal and phase == .failed) return .failed_terminal;
    if (goal and phase == .active and index == model.horizon) return .deadline;
    if (trace.conflict_cut != null) return .model_conflict;
    if (goal and phase == .active) return .open_prefix;
    if (index == 0 and phase == .active) return .empty_prefix;
    if (cut.bad_paths != 0) return .ambiguous_safety;
    return if (goal) .goal_reached else .safe_prefix;
}

fn atCut(report: *const t.Report, query: t.Query, index: u8) Answer {
    const trace = report.trace orelse return .{ .detail = .episode_absent };
    if (trace.conflict_cut) |conflict| {
        if (index >= conflict) return .{ .detail = .model_conflict };
    }
    if (index >= trace.cuts.len) return .{ .detail = .cut_unobserved };
    if (query == .residual) {
        const node = trace.cuts[index].node orelse return .{ .detail = .analysis_limit };
        const winning = report.game.?.nodes[node].winning;
        return .{ .detail = if (winning) .winning else .losing, .index = index };
    }
    if (index >= trace.steps.len) return .{ .detail = .cut_unobserved };
    const decision = trace.steps[index];
    const choice = if (query == .proposal) decision.proposal else decision.executed;
    const detail: t.Detail = switch (choice) {
        .unknown => return .{ .detail = .analysis_limit },
        .missing => .proposal_missing,
        .already_lost => .already_lost,
        .risked => .risked,
        .preserved => .preserved,
    };
    return .{ .detail = detail, .index = index };
}

test {
    _ = episode;
}

test "H12 conflicting suffix preserves a failed terminal and the last active decision" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const model: t.Model = .{
        .horizon = 2,
        .actions = &.{"send"},
        .states = &.{
            .{ .id = "a", .view = 0, .phase = .active, .rows = &.{&.{.{ .to = 1, .ok = true }}} },
            .{ .id = "b", .view = 1, .phase = .failed, .rows = &.{} },
        },
        .views = &.{ "start", "failed" },
        .initial = &.{0},
        .raw_target = null,
        .deployed_target = null,
        .source = .null,
    };
    var observed = t.Episode{
        .start = 0,
        .steps = &.{
            .{ .proposed = null, .executed = 0, .view = 1 },
            .{ .proposed = 0, .executed = 0, .view = 1 },
        },
        .audit_path = null,
        .source = .null,
    };
    var report = t.Report{ .findings = &.{}, .game = .{ .status = .analysis_limit } };
    try std.testing.expectEqual(.episode_absent, atCut(&report, .executed, 0).detail);
    report.trace = try episode.project(arena, model, observed, report.game);
    try std.testing.expectEqual(.model_conflict, traceDetail(model, report.trace, false));
    try std.testing.expectEqual(.failed_terminal, traceDetail(model, report.trace, true));
    try std.testing.expectEqual(2, report.trace.?.conflict_cut);
    try std.testing.expectEqual(1, report.trace.?.steps.len);
    try std.testing.expectEqualDeep(
        Answer{ .detail = .proposal_missing, .index = 0 },
        atCut(&report, .proposal, 0),
    );
    try std.testing.expectEqualDeep(
        Answer{ .detail = .analysis_limit },
        atCut(&report, .executed, 0),
    );
    try std.testing.expectEqual(.cut_unobserved, atCut(&report, .executed, 1).detail);
    try std.testing.expectEqual(.model_conflict, atCut(&report, .residual, 2).detail);
    report.game = try game.solve(arena, std.testing.allocator, model);
    report.trace = try episode.project(arena, model, observed, report.game);
    try std.testing.expectEqual(.already_lost, atCut(&report, .executed, 0).detail);
    try std.testing.expectEqual(.losing, atCut(&report, .residual, 1).detail);
    observed.audit_path = &.{ 1, 1, 1 };
    report.trace = try episode.project(arena, model, observed, report.game);
    try std.testing.expectEqual(0, report.trace.?.conflict_cut);
    try std.testing.expectEqual(0, report.trace.?.cuts.len);
    try std.testing.expectEqual(0, report.trace.?.steps.len);
    try std.testing.expectEqual(.model_conflict, atCut(&report, .proposal, 0).detail);
    try std.testing.expectEqual(.model_conflict, traceDetail(model, report.trace, true));
}
