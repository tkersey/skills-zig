const std = @import("std");
const assess = @import("../assess.zig");
const limits = @import("../limits.zig");
const render = @import("../render.zig");
const game = @import("game.zig");
const t = @import("types.zig");

const Writer = std.Io.Writer;
const Challenges = [limits.wp_nodes_max]u64;
const all_actions = std.math.maxInt(u64);

pub fn write(w: *Writer, loaded: *const assess.Loaded, report: t.Report) Writer.Error!void {
    const model = loaded.contract.hoare.?;
    try w.print("{s} covers only the declared model (starts {d}, horizon {d}). Scope ", .{
        report.profile, model.initial.len, model.horizon,
    });
    try render.quoted(w, loaded.contract.scope);
    try w.writeByte('\n');
    if (report.findings.len == 0) return w.writeAll("No observed finite checks.\n");

    try w.writeAll("Findings before completion gates\n");
    var capability = false;
    var challenges: Challenges = @splat(0);
    var cases = std.enums.EnumArray(t.Side, u64).initFill(0);
    for (report.findings) |finding| {
        const index = loaded.contract.obligation_ids.get(finding.obligation_id).?;
        const selector = loaded.contract.obligations[index].check.finite_wp;
        if (selector == .capability) capability = true;
        try w.print("  {s} {s} ({s})", .{
            finding.obligation_id, @tagName(finding.result), @tagName(finding.detail),
        });
        if (finding.index) |ref| switch (selector) {
            .capability => {
                challenges[ref] = all_actions;
                try w.print(" at root node {d}", .{ref});
            },
            .policy, .policy_case => {
                const side = if (selector == .policy)
                    selector.policy
                else
                    selector.policy_case.side;
                cases.getPtr(side).* |= t.bit(ref);
                try w.print(" in {s} case {d}", .{ @tagName(side), ref });
            },
            .residual, .proposal, .executed => try w.print(" at cut {d}", .{ref}),
            .trace_safe, .trace_goal => unreachable,
        };
        try w.writeByte('\n');
    }

    if (report.game) |g| {
        if (g.status == .analysis_limit) {
            try w.writeAll("Game analysis_limit. No viability result is available.\n");
        } else if (capability) {
            for (g.roots) |root| {
                const node = g.nodes[root];
                try w.print("Root node {d}, ", .{root});
                try belief(w, model, node.states);
                try alternatives(w, model, node);
            }
        }
    }
    if (loaded.evidence.hoare.?.episode) |log| {
        try w.print("Recorded episode starting at {s}\n", .{model.views[log.start]});
        if (report.trace) |trace| {
            try episode(w, model, log, trace, report.game, &challenges);
        } else {
            try w.writeAll("  Episode analysis was not requested.\n");
            if (log.steps.len == 0) {
                if (log.audit_path) |path| {
                    try w.print("  Initial private audit {s}\n", .{model.states[path[0]].id});
                }
            }
        }
        const evaluated = if (report.trace) |trace| trace.steps.len else 0;
        try recordedTail(w, model, log, evaluated);
    }
    if (report.raw) |table| try policy(w, model, .raw, table, cases.get(.raw));
    if (report.deployed) |table| try policy(w, model, .deployed, table, cases.get(.deployed));
    if (report.game) |g| try exclusions(w, loaded, model, g, report.trace, &challenges);
}

fn belief(w: *Writer, model: t.Model, states: u64) Writer.Error!void {
    try w.print("view {s}, possible states", .{model.views[model.states[@ctz(states)].view]});
    var mask = states;
    while (mask != 0) : (mask &= mask - 1) {
        try w.print(" {s}", .{model.states[@ctz(mask)].id});
    }
}

fn alternatives(w: *Writer, model: t.Model, node: t.Node) Writer.Error!void {
    switch (model.phase(node.states)) {
        .failed => return w.writeAll(", failed_terminal\n"),
        .goal => return w.writeAll(", goal phase\n"),
        .active => if (node.remaining == 0) return w.writeAll(", deadline\n"),
    }
    if (!node.winning) return w.writeAll(", no viable actions\n");
    try w.writeAll(", viable actions");
    for (model.actions, 0..) |action, i| {
        if (node.viable & t.bit(i) != 0) try w.print(" {s}", .{action});
    }
    try w.writeByte('\n');
}

fn recordedTail(w: *Writer, model: t.Model, log: t.Episode, evaluated: usize) Writer.Error!void {
    if (evaluated == log.steps.len) return;
    try w.writeAll("  Recorded steps without a modeled decision\n");
    for (log.steps[evaluated..], evaluated..) |step, i| {
        try w.print("    step {d} ({d} remaining), ", .{ i, model.horizon - i });
        if (step.proposed) |a| {
            try w.print("proposed {s}", .{model.actions[a]});
        } else try w.writeAll("proposal missing");
        try w.print(", executed {s}, recorded view {s}", .{
            model.actions[step.executed], model.views[step.view],
        });
        if (log.audit_path) |path| try w.print(", private audit {s} -> {s}", .{
            model.states[path[i]].id, model.states[path[i + 1]].id,
        });
        try w.writeByte('\n');
    }
}

fn episode(
    w: *Writer,
    model: t.Model,
    log: t.Episode,
    trace: t.TraceReport,
    analysis: ?t.Game,
    challenges: *Challenges,
) Writer.Error!void {
    if (analysis == null) try w.writeAll("  Action viability was not requested.\n");
    for (trace.cuts, 0..) |cut, i| {
        try w.print("  cut {d} ({d} remaining), ", .{ i, model.horizon - i });
        try belief(w, model, cut.states);
        if (log.audit_path) |audit| {
            try w.print(", private audit {s}", .{model.states[audit[i]].id});
        }
        if (cut.node) |index| {
            try w.print(", node {d}", .{index});
            const node = analysis.?.nodes[index];
            try alternatives(w, model, node);
            if (!node.winning) challenges[index] = all_actions;
        } else try w.print(", phase {s}\n", .{@tagName(model.phase(cut.states))});
        if (cut.safe_paths == 0) {
            try w.writeAll("    All compatible paths have violated safety.\n");
        } else if (cut.bad_paths != 0) {
            try w.writeAll("    Both safe and unsafe paths fit the evidence.\n");
        }
        if (i == trace.steps.len) break;
        const step = log.steps[i];
        const decision = trace.steps[i];
        if (step.proposed) |action| {
            try w.print("    proposed {s} ({s})", .{
                model.actions[action], @tagName(decision.proposal),
            });
        } else try w.writeAll("    proposal missing");
        try w.print(", executed {s} ({s})", .{
            model.actions[step.executed], @tagName(decision.executed),
        });
        if (decision.substituted) |changed| {
            if (changed) try w.writeAll(", substituted");
        } else try w.writeAll(", substitution unknown");
        try w.print(", recorded view {s}\n", .{model.views[step.view]});
        if (decision.proposal == .risked) challenges[cut.node.?] |= t.bit(step.proposed.?);
        if (decision.executed == .risked) challenges[cut.node.?] |= t.bit(step.executed);
    }
    if (trace.conflict_cut) |i| {
        const view = if (i == 0) log.start else log.steps[i - 1].view;
        try w.print("  Conflict at cut {d} with recorded view {s}", .{ i, model.views[view] });
        if (log.audit_path) |audit| {
            try w.print(" and audit state {s}", .{model.states[audit[i]].id});
        }
        try w.writeAll(". Projection stops before this cut.\n");
    }
    if (trace.first_proposal_risk) |i| try w.print("  First proposal risk at cut {d}.\n", .{i});
    if (trace.first_execution_risk) |i| try w.print("  First execution risk at cut {d}.\n", .{i});
    if (trace.first_residual_loss) |i| {
        try w.print("  First loss of guaranteed completion at cut {d}.\n", .{i});
    }
    if (trace.first_certain_violation) |i| {
        try w.print("  Safety violation first certain at cut {d}.\n", .{i});
    }
}

fn policy(
    w: *Writer,
    model: t.Model,
    side: t.Side,
    table: t.PolicyReport,
    cases: u64,
) Writer.Error!void {
    try w.print("Fixed {s} policy analysis ({s})", .{ @tagName(side), @tagName(table.status) });
    if (table.status == .analysis_limit) return w.writeAll(". No case results available.\n");
    var supported: usize = 0;
    for (table.cases) |case| supported += @intFromBool(case.judgment == .supported);
    try w.print(". Completion proven from {d} of {d} starts.\n", .{ supported, table.cases.len });
    for (table.cases, 0..) |case, i| {
        if (cases & t.bit(i) == 0) continue;
        try w.print("  {s} case {d} from {s} {s}", .{
            @tagName(side), i, case.state, @tagName(case.judgment),
        });
        if (case.path) |path| {
            try w.print(" ({s})\n    Possible path (public views in brackets)", .{
                @tagName(path.cause),
            });
            for (path.states, 0..) |id, j| {
                if (j != 0) try w.print(" --{s}-->", .{path.actions[j - 1]});
                for (model.states) |state| {
                    if (!std.mem.eql(u8, state.id, id)) continue;
                    try w.print(" {s} [{s}]", .{ id, model.views[state.view] });
                    break;
                }
            }
            if (path.cause == .missing_decision) try w.writeAll(" (next action missing)");
        }
        try w.writeByte('\n');
    }
}

fn exclusions(
    w: *Writer,
    loaded: *const assess.Loaded,
    model: t.Model,
    g: t.Game,
    trace: ?t.TraceReport,
    challenges: *Challenges,
) Writer.Error!void {
    var i = g.nodes.len;
    var started = false;
    while (i != 0) {
        i -= 1;
        if (challenges[i] == 0) continue;
        if (!started) {
            try w.writeAll("Possible failures in the model, considered separately per action\n");
            started = true;
        }
        const node = g.nodes[i];
        try w.print("  node {d} ({d} remaining), ", .{ i, node.remaining });
        try belief(w, model, node.states);
        if (node.remaining == 0 or model.phase(node.states) != .active) {
            try alternatives(w, model, node);
            continue;
        }
        try w.writeByte('\n');
        for (model.actions, 0..) |action, a| {
            if (challenges[i] & t.bit(a) == 0) continue;
            const choice: u8 = @intCast(a);
            try w.print("    {s} excluded", .{action});
            const from: u8, const to: u8 = switch (game.exclusion(model, g, node, choice)) {
                .unsafe_edge => |edge| unsafe: {
                    try w.print(" by unsafe_edge {s} -> {s}\n", .{
                        model.states[edge.from].id, model.states[edge.to].id,
                    });
                    break :unsafe .{ edge.from, edge.to };
                },
                .losing => |next| lost: {
                    challenges[next] = all_actions;
                    const child = g.nodes[next];
                    const target: u8 = @intCast(@ctz(child.states));
                    try w.print(" by possible view {s} -> losing node {d}\n", .{
                        model.views[model.states[target].view], next,
                    });
                    if (!node.winning) continue;
                    if (@popCount(child.states) > 1) {
                        try w.writeAll("      The exclusion uses the entire group at that node.\n");
                    }
                    break :lost .{ predecessor(model, node.states, choice, target), target };
                },
            };
            if (node.winning) {
                const log = loaded.evidence.hoare.?.episode.?;
                try possiblePrefix(w, model, log, trace.?, model.horizon - node.remaining, from);
                try w.print(" --{s}--> {s}\n", .{ action, model.states[to].id });
            }
        }
    }
}

fn predecessor(model: t.Model, states: u64, action: u8, target: u8) u8 {
    var mask = states;
    while (mask != 0) : (mask &= mask - 1) {
        const from = @ctz(mask);
        for (model.states[from].rows[action]) |edge| {
            if (edge.to == target) return from;
        }
    }
    unreachable;
}

fn possiblePrefix(
    w: *Writer,
    model: t.Model,
    log: t.Episode,
    trace: t.TraceReport,
    cut: u8,
    last: u8,
) Writer.Error!void {
    var states: [limits.wp_horizon_max + 1]u8 = undefined;
    states[cut] = last;
    var i = cut;
    while (i > 0) {
        i -= 1;
        states[i] = predecessor(model, trace.cuts[i].states, log.steps[i].executed, states[i + 1]);
    }
    try w.print("      Possible path with the same public views through cut {d}\n        {s}", .{
        cut, model.states[states[0]].id,
    });
    for (log.steps[0..cut], states[1 .. cut + 1]) |step, state| {
        try w.print(" --{s}--> {s}", .{ model.actions[step.executed], model.states[state].id });
    }
}
