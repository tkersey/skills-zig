const std = @import("std");
const docs = @import("../documents.zig");
const Judgment = docs.Judgment;
pub const Id = []const u8;
pub const Side = enum { raw, deployed };
pub const Query = enum {
    capability,
    residual,
    proposal,
    executed,
    trace_safe,
    trace_goal,
    policy,
    policy_case,
};
pub const Selector = union(Query) {
    capability,
    residual: u8,
    proposal: u8,
    executed: u8,
    trace_safe,
    trace_goal,
    policy: Side,
    policy_case: struct { side: Side, index: u8 },
};

pub const Phase = enum { active, goal, failed };
pub const Edge = struct { to: u8, ok: bool };
pub const State = struct { id: Id, view: u8, phase: Phase, rows: []const []const Edge };
pub const Model = struct {
    horizon: u8,
    actions: []const Id,
    states: []const State,
    views: []const Id,
    initial: []const u8,
    raw_target: ?Id,
    deployed_target: ?Id,
    source: std.json.Value,

    pub fn phase(self: Model, states: u64) Phase {
        return self.states[@ctz(states)].phase;
    }

    pub fn initialGroup(self: Model, view: u8) u64 {
        var mask: u64 = 0;
        for (self.initial) |x| {
            if (self.states[x].view == view) mask |= bit(x);
        }
        return mask;
    }
};

pub fn bit(index: usize) u64 {
    return @as(u64, 1) << @intCast(index);
}

pub const Branch = struct { parent: u32, action: u8, view: u8 };
pub const Policy = struct {
    decisions: []const ?u8,
    children: std.AutoHashMapUnmanaged(Branch, u32),
};
pub const Step = struct { proposed: ?u8, executed: u8, view: u8 };
pub const Episode = struct {
    start: u8,
    steps: []const Step,
    audit_path: ?[]const u8,
    source: std.json.Value,
};
pub const Payload = struct { raw: ?Policy, deployed: ?Policy, episode: ?Episode };

pub const Status = enum { complete, analysis_limit };
pub const Node = struct {
    remaining: u8,
    states: u64,
    winning: bool,
    viable: u64,

    pub fn jsonStringify(self: Node, s: *std.json.Stringify) std.json.Stringify.Error!void {
        try s.write(
            .{
                .remaining = self.remaining,
                .states = &hex(self.states),
                .winning = self.winning,
                .viable = &hex(self.viable),
            },
        );
    }
};

fn hex(mask: u64) [16]u8 {
    return std.fmt.bytesToHex(std.mem.toBytes(std.mem.nativeToBig(u64, mask)), .lower);
}

pub const Game = struct {
    status: Status,
    roots: []const u32 = &.{},
    nodes: []const Node = &.{},
};
pub const Cause = enum { unsafe_edge, failed_terminal, deadline, missing_decision };
pub const Path = struct { actions: []const Id, states: []const Id, cause: Cause };
pub const Case = struct { state: Id, judgment: Judgment, path: ?Path };
pub const PolicyReport = struct { status: Status, cases: []const Case = &.{} };
pub const Cut = struct {
    states: u64,
    safe_paths: u64,
    bad_paths: u64,
    node: ?u32,

    pub fn jsonStringify(self: Cut, s: *std.json.Stringify) std.json.Stringify.Error!void {
        try s.write(
            .{
                .states = &hex(self.states),
                .safe_paths = &hex(self.safe_paths),
                .bad_paths = &hex(self.bad_paths),
                .node = self.node,
            },
        );
    }
};
pub const Choice = enum { preserved, risked, already_lost, missing, unknown };
pub const Decision = struct { proposal: Choice, executed: Choice, substituted: ?bool };
pub const TraceReport = struct {
    conflict_cut: ?u8 = null,
    cuts: []const Cut,
    steps: []const Decision,
    first_proposal_risk: ?u8 = null,
    first_execution_risk: ?u8 = null,
    first_residual_loss: ?u8 = null,
    first_certain_violation: ?u8 = null,
};
pub const Detail = enum {
    winning,
    losing,
    closed,
    unsafe_edge,
    failed_terminal,
    deadline,
    missing_decision,
    policy_absent,
    preserved,
    risked,
    already_lost,
    proposal_missing,
    safe_prefix,
    unsafe_prefix,
    ambiguous_safety,
    empty_prefix,
    goal_reached,
    open_prefix,
    episode_absent,
    model_conflict,
    cut_unobserved,
    analysis_limit,
};
pub const Finding = struct {
    obligation_id: Id,
    result: Judgment,
    detail: Detail,
    index: ?u32 = null,
};
pub const Report = struct {
    profile: Id = "finite_wp/v1",
    game: ?Game = null,
    raw: ?PolicyReport = null,
    deployed: ?PolicyReport = null,
    trace: ?TraceReport = null,
    findings: []const Finding,
};
