const std = @import("std");
const diag = @import("../diag.zig");
const docs = @import("../documents.zig");
const json = @import("../json.zig");
const limits = @import("../limits.zig");
const sha256Hex = @import("../assess.zig").sha256Hex;
const wp = @import("types.zig");

const Allocator = std.mem.Allocator;
const Fields = json.Fields;
const Id = wp.Id;
const Loc = diag.Loc;
const Value = std.json.Value;

fn identifierAt(fields: Fields, loc: *const Loc, value: Value) diag.Error!Id {
    if (value == .string and json.isIdentifier(value.string)) return value.string;
    return fields.d.fail(.invalid_document, loc, "{s}: identifier required", .{fields.role});
}

fn ordinal(items: anytype, id: Id) ?u8 {
    for (items, 0..) |item, index| {
        const name = if (@TypeOf(item) == wp.State) item.id else item;
        if (std.mem.eql(u8, name, id)) return @intCast(index);
    }
    return null;
}

fn resolveAt(fields: Fields, loc: *const Loc, value: Value, items: anytype) diag.Error!u8 {
    const id = try identifierAt(fields, loc, value);
    return ordinal(items, id) orelse fields.d.fail(.unknown_reference, loc, "{s}: unknown {s}", .{
        fields.role, id,
    });
}

fn resolve(fields: Fields, key: Id, items: anytype) diag.Error!u8 {
    const loc = fields.loc.key(key);
    return resolveAt(fields, &loc, (try fields.field(key)).*, items);
}

fn optionalId(fields: Fields, key: Id) diag.Error!?Id {
    if ((try fields.field(key)).* == .null) return null;
    return try fields.identifier(key);
}

pub fn decodeModel(arena: Allocator, parent: Fields) diag.Error!wp.Model {
    var loc: Loc = undefined;
    const fields = try parent.object("hoare", &loc);
    const profile = try fields.field("profile");
    if (profile.* != .string or !std.mem.eql(u8, profile.string, "finite_wp/v1")) {
        return fields.reject(.unsupported_schema, "profile", "expected finite_wp/v1", .{});
    }
    try fields.closed(&.{
        "profile", "horizon", "actions", "states", "initial", "raw_target", "deployed_target",
    });
    const horizon = try fields.count("horizon", limits.wp_horizon_max);
    const raw = try optionalId(fields, "raw_target");
    const deployed = try optionalId(fields, "deployed_target");
    if (raw != null and deployed != null and std.mem.eql(u8, raw.?, deployed.?)) {
        return fields.reject(.invalid_document, "deployed_target", "targets must differ", .{});
    }
    const alphabet = try fields.array("actions", limits.wp_actions_max);
    if (alphabet.len == 0) {
        return fields.reject(.invalid_document, "actions", "empty action set", .{});
    }
    const actions = try arena.alloc(Id, alphabet.len);
    const action_list = loc.key("actions");
    for (alphabet, 0..) |item, i| {
        const here = action_list.index(i);
        actions[i] = try identifierAt(fields, &here, item);
        if (ordinal(actions[0..i], actions[i]) != null) {
            return fields.d.fail(.duplicate_id, &here, "contract: duplicate action", .{});
        }
    }
    const items = try fields.array("states", limits.wp_states_max);
    if (items.len == 0) {
        return fields.reject(.invalid_document, "states", "empty state set", .{});
    }
    const states = try arena.alloc(wp.State, items.len);
    const views = try decodeStates(arena, fields, items, states, actions.len);
    return .{
        .horizon = @intCast(horizon),
        .actions = actions,
        .states = states,
        .views = views,
        .initial = try decodeInitial(arena, fields, states),
        .raw_target = raw,
        .deployed_target = deployed,
        .source = (try parent.field("hoare")).*,
    };
}

fn decodeStates(
    arena: Allocator,
    parent: Fields,
    items: []const Value,
    states: []wp.State,
    action_count: usize,
) diag.Error![]const Id {
    const list = parent.loc.key("states");
    const views = try arena.alloc(Id, items.len);
    var phases: [limits.wp_states_max]wp.Phase = undefined;
    var count: usize = 0;
    for (items, states, 0..) |*item, *state, i| {
        const here = list.index(i);
        const fields = try Fields.of(parent.d, parent.role, &here, item);
        try fields.closed(&.{ "id", "view", "phase", "rows" });
        const id = try fields.identifier("id");
        if (ordinal(states[0..i], id) != null) {
            return fields.reject(.duplicate_id, "id", "duplicate state", .{});
        }
        const name = try fields.identifier("view");
        const phase = try fields.enumeration(wp.Phase, "phase");
        const view = ordinal(views[0..count], name) orelse blk: {
            views[count] = name;
            phases[count] = phase;
            count += 1;
            break :blk @as(u8, @intCast(count - 1));
        };
        if (phases[view] != phase) {
            return fields.reject(.invalid_document, "phase", "inconsistent view phase", .{});
        }
        state.* = .{ .id = id, .view = view, .phase = phase, .rows = &.{} };
    }
    var remaining: usize = limits.wp_edges_max;
    for (items, states, 0..) |*item, *state, i| {
        const here = list.index(i);
        const fields = try Fields.of(parent.d, parent.role, &here, item);
        const rows = try fields.array("rows", limits.wp_actions_max);
        if (rows.len != (if (state.phase == .active) action_count else 0)) {
            return fields.reject(.invalid_document, "rows", "wrong number of action rows", .{});
        }
        const result = try arena.alloc([]const wp.Edge, rows.len);
        const row_list = here.key("rows");
        for (rows, result, 0..) |row, *edges, j| {
            const where = row_list.index(j);
            edges.* = try decodeRow(arena, fields, &where, row, states, remaining);
            remaining -= edges.len;
        }
        state.rows = result;
    }
    return views[0..count];
}

fn decodeRow(
    arena: Allocator,
    parent: Fields,
    loc: *const Loc,
    row: Value,
    states: []const wp.State,
    remaining: usize,
) diag.Error![]const wp.Edge {
    if (row != .array or row.array.items.len == 0) {
        return parent.d.fail(.invalid_document, loc, "contract: nonempty edge array required", .{});
    }
    if (row.array.items.len > remaining) {
        return parent.d.fail(.resource_limit, loc, "contract: too many edges", .{});
    }
    const edges = try arena.alloc(wp.Edge, row.array.items.len);
    var seen: u64 = 0;
    for (row.array.items, edges, 0..) |*item, *edge, index| {
        const here = loc.index(index);
        const fields = try Fields.of(parent.d, parent.role, &here, item);
        try fields.closed(&.{ "to", "ok" });
        const to = try resolve(fields, "to", states);
        if (seen & wp.bit(to) != 0) {
            return fields.reject(.duplicate_id, "to", "duplicate target in row", .{});
        }
        seen |= wp.bit(to);
        edge.* = .{ .to = to, .ok = try fields.boolean("ok") };
    }
    return edges;
}

fn decodeInitial(arena: Allocator, fields: Fields, states: []const wp.State) diag.Error![]const u8 {
    const items = try fields.array("initial", limits.wp_states_max);
    if (items.len == 0) {
        return fields.reject(.invalid_document, "initial", "empty initial domain", .{});
    }
    const result = try arena.alloc(u8, items.len);
    const list = fields.loc.key("initial");
    var seen: u64 = 0;
    for (items, result, 0..) |item, *target, index| {
        const here = list.index(index);
        target.* = try resolveAt(fields, &here, item, states);
        if (seen & wp.bit(target.*) != 0) {
            return fields.d.fail(.duplicate_id, &here, "contract: duplicate initial state", .{});
        }
        seen |= wp.bit(target.*);
    }
    return result;
}

pub fn decodeSelector(fields: Fields, model: wp.Model) diag.Error!wp.Selector {
    const query = try fields.enumeration(wp.Query, "query");
    switch (query) {
        inline .capability, .trace_safe, .trace_goal => |kind| {
            try fields.closed(&.{ "kind", "query" });
            return @unionInit(wp.Selector, @tagName(kind), {});
        },
        inline .residual, .proposal, .executed => |kind| {
            try fields.closed(&.{ "kind", "query", "cut" });
            const cut = try fields.count("cut", limits.wp_horizon_max);
            if (cut > model.horizon or (kind != .residual and cut == model.horizon)) {
                return fields.reject(.invalid_document, "cut", "cut outside task horizon", .{});
            }
            return @unionInit(wp.Selector, @tagName(kind), @intCast(cut));
        },
        .policy, .policy_case => {
            try fields.closed(if (query == .policy)
                &.{ "kind", "query", "side" }
            else
                &.{ "kind", "query", "side", "state" });
            const side = try fields.enumeration(wp.Side, "side");
            const target = if (side == .raw) model.raw_target else model.deployed_target;
            if (target == null) {
                return fields.reject(.invalid_document, "side", "policy target required", .{});
            }
            if (query == .policy) return .{ .policy = side };
            const state = try resolve(fields, "state", model.states);
            const index = std.mem.indexOfScalar(u8, model.initial, state) orelse {
                return fields.reject(.invalid_document, "state", "initial state required", .{});
            };
            return .{ .policy_case = .{ .side = side, .index = @intCast(index) } };
        },
    }
}

const Targets = struct { raw: ?docs.Artifact, deployed: ?docs.Artifact };

pub fn bindTargets(
    d: *diag.Diagnostic,
    model: wp.Model,
    subject: docs.Subject,
) diag.Error!Targets {
    const loc = Loc.root.key("hoare");
    return .{
        .raw = try bindTarget(d, loc.key("raw_target"), subject, model.raw_target),
        .deployed = try bindTarget(d, loc.key("deployed_target"), subject, model.deployed_target),
    };
}

fn bindTarget(
    d: *diag.Diagnostic,
    loc: Loc,
    subject: docs.Subject,
    id: ?Id,
) diag.Error!?docs.Artifact {
    const name = id orelse return null;
    const index = subject.find(name) orelse {
        return d.fail(.unknown_reference, &loc, "contract: unknown target {s}", .{name});
    };
    const artifact = subject.artifacts[index];
    if (artifact.role != .target) {
        return d.fail(.invalid_document, &loc, "contract: role target required", .{});
    }
    return artifact;
}

pub fn decodePayload(
    arena: Allocator,
    scratch: Allocator,
    parent: Fields,
    model: wp.Model,
    targets: Targets,
    records: []const docs.Record,
    run_ids: *const docs.IdSet,
) diag.Error!?wp.Payload {
    var observed_run: ?u32 = null;
    for (records, 0..) |record, index| {
        const observation = record.observation orelse continue;
        if (observation != .finite_wp) continue;
        if (observed_run != null and observed_run != record.run) {
            const list = parent.loc.key("records");
            const here = list.index(index);
            const loc = here.key("run_id");
            return parent.d.fail(.identity_mismatch, &loc, "evidence: different finite run", .{});
        }
        observed_run = record.run;
    }
    const missing = (try parent.field("hoare")).* == .null;
    if (missing != (observed_run == null)) {
        return parent.reject(
            .invalid_document,
            "hoare",
            "payload required exactly when a finite record is observed",
            .{},
        );
    }
    if (missing) return null;
    var loc: Loc = undefined;
    const fields = try parent.object("hoare", &loc);
    try fields.closed(&.{ "run_id", "raw_utf8", "deployed_utf8", "episode" });
    const run = run_ids.get(try fields.identifier("run_id")) orelse {
        return fields.reject(.unknown_reference, "run_id", "unknown payload run", .{});
    };
    if (observed_run != run) {
        return fields.reject(.identity_mismatch, "run_id", "payload run differs from records", .{});
    }
    const raw = try policySource(fields, "raw_utf8", targets.raw);
    const deployed = try policySource(fields, "deployed_utf8", targets.deployed);
    const episode = try decodeEpisode(arena, fields, model);
    if (raw) |source| try source.verify(fields);
    if (deployed) |source| try source.verify(fields);
    return .{
        .raw = try policy(arena, scratch, fields, model, raw),
        .deployed = try policy(arena, scratch, fields, model, deployed),
        .episode = episode,
    };
}

fn decodeStart(fields: Fields, model: wp.Model) diag.Error!u8 {
    const view = try resolve(fields, "start", model.views);
    if (model.initialGroup(view) == 0) {
        return fields.reject(.invalid_document, "start", "initial view required", .{});
    }
    return view;
}

const PolicySource = struct {
    key: Id,
    body: Id,
    target: docs.Artifact,

    fn verify(self: PolicySource, parent: Fields) diag.Error!void {
        if (self.body.len != self.target.size_bytes or
            !std.mem.eql(u8, &sha256Hex(self.body), self.target.sha256))
        {
            return parent.reject(.identity_mismatch, self.key, "policy differs from target", .{});
        }
    }
};

fn policySource(parent: Fields, key: Id, artifact: ?docs.Artifact) diag.Error!?PolicySource {
    if ((try parent.field(key)).* == .null) return null;
    const target = artifact orelse {
        return parent.reject(.invalid_document, key, "no policy target declared", .{});
    };
    const body = try parent.text(key, limits.wp_policy_bytes_max, false);
    return .{ .key = key, .body = body, .target = target };
}

fn policy(
    arena: Allocator,
    scratch: Allocator,
    parent: Fields,
    model: wp.Model,
    source: ?PolicySource,
) diag.Error!?wp.Policy {
    const input = source orelse return null;
    const key = input.key;
    const body = input.body;
    var temporary = std.heap.ArenaAllocator.init(scratch);
    defer temporary.deinit();
    const loc = parent.loc.key(key);
    const work = temporary.allocator();
    return decodePolicy(arena, work, parent.d, model, key, body) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.Rejected => {
            return parent.d.rewrap(parent.d.code, &loc, parent.role, "invalid policy");
        },
    };
}

fn decodePolicy(
    arena: Allocator,
    scratch: Allocator,
    d: *diag.Diagnostic,
    model: wp.Model,
    key: Id,
    body: Id,
) diag.Error!wp.Policy {
    const value = try json.parse(scratch, body, d, key);
    const fields = try Fields.of(d, key, &Loc.root, &value);
    try fields.schema("assay-policy/v1");
    try fields.closed(&.{ "schema", "entries" });
    const entries = try fields.array("entries", limits.wp_entries_max);
    const decisions = try arena.alloc(?u8, model.views.len + entries.len * model.horizon);
    @memset(decisions, null);
    var children: std.AutoHashMapUnmanaged(wp.Branch, u32) = .empty;
    var next: u32 = @intCast(model.views.len);
    const list = Loc.root.key("entries");
    for (entries, 0..) |*item, index| {
        const here = list.index(index);
        const entry = try Fields.of(d, key, &here, item);
        try entry.closed(&.{ "start", "path", "action" });
        var node: u32 = try decodeStart(entry, model);
        const path = try entry.array("path", limits.wp_horizon_max);
        if (path.len >= model.horizon) {
            return entry.reject(.invalid_document, "path", "no decision at this depth", .{});
        }
        const path_loc = here.key("path");
        for (path, 0..) |pair, step| {
            const where = path_loc.index(step);
            const branch = try decodeBranch(entry, &where, model, node, pair);
            const child = try children.getOrPut(arena, branch);
            if (!child.found_existing) {
                child.value_ptr.* = next;
                next += 1;
            }
            node = child.value_ptr.*;
        }
        if (decisions[node] != null) {
            return entry.reject(.duplicate_id, "path", "duplicate policy history", .{});
        }
        decisions[node] = try resolve(entry, "action", model.actions);
    }
    return .{ .decisions = decisions[0..next], .children = children };
}

fn decodeBranch(
    fields: Fields,
    loc: *const Loc,
    model: wp.Model,
    node: u32,
    pair: Value,
) diag.Error!wp.Branch {
    if (pair != .array or pair.array.items.len != 2) {
        return fields.d.fail(.invalid_document, loc, "evidence: action/view pair required", .{});
    }
    const action = loc.index(0);
    const view = loc.index(1);
    return .{
        .parent = node,
        .action = try resolveAt(fields, &action, pair.array.items[0], model.actions),
        .view = try resolveAt(fields, &view, pair.array.items[1], model.views),
    };
}

fn decodeEpisode(arena: Allocator, parent: Fields, model: wp.Model) diag.Error!?wp.Episode {
    const source = try parent.field("episode");
    if (source.* == .null) return null;
    const loc = parent.loc.key("episode");
    const fields = try Fields.of(parent.d, parent.role, &loc, source);
    try fields.closed(&.{ "start", "steps", "audit_path" });
    const start = try decodeStart(fields, model);
    const items = try fields.array("steps", limits.wp_horizon_max);
    if (items.len > model.horizon) {
        return fields.reject(.invalid_document, "steps", "episode exceeds task horizon", .{});
    }
    const steps = try arena.alloc(wp.Step, items.len);
    const list = loc.key("steps");
    for (items, steps, 0..) |*item, *step, index| {
        const here = list.index(index);
        const record = try Fields.of(fields.d, fields.role, &here, item);
        try record.closed(&.{ "proposed", "executed", "view" });
        step.* = .{
            .proposed = if ((try record.field("proposed")).* == .null)
                null
            else
                try resolve(record, "proposed", model.actions),
            .executed = try resolve(record, "executed", model.actions),
            .view = try resolve(record, "view", model.views),
        };
    }
    var audit: ?[]const u8 = null;
    if ((try fields.field("audit_path")).* != .null) {
        const path = try fields.array("audit_path", limits.wp_horizon_max + 1);
        if (path.len != steps.len + 1) {
            return fields.reject(.invalid_document, "audit_path", "wrong audit length", .{});
        }
        const ids = try arena.alloc(u8, path.len);
        const path_loc = loc.key("audit_path");
        for (path, ids, 0..) |item, *id, index| {
            const here = path_loc.index(index);
            id.* = try resolveAt(fields, &here, item, model.states);
        }
        audit = ids;
    }
    return .{ .start = start, .steps = steps, .audit_path = audit, .source = source.* };
}

fn loadPolicy(
    arena: Allocator,
    d: *diag.Diagnostic,
    body: Id,
    expected: Id,
) !wp.Policy {
    const source =
        \\{"hoare":{"profile":"finite_wp/v1","horizon":2e0,"actions":["a","b"],"states":[
        \\{"id":"first","phase":"active","view":"one","rows":[[{"to":"first","ok":true}],[{"to":"second","ok":true}]]},
        \\{"id":"second","phase":"goal","view":"two","rows":[]}],
        \\"initial":["first"],"raw_target":"raw","deployed_target":null}}
    ;
    const contract = try json.parse(arena, source, d, "contract");
    const model = try decodeModel(arena, try Fields.of(d, "contract", &Loc.root, &contract));
    const bytes = try std.json.Stringify.valueAlloc(arena, .{ .raw_utf8 = body }, .{});
    const evidence = try json.parse(arena, bytes, d, "evidence");
    const loc = Loc.root.key("hoare");
    const fields = try Fields.of(d, "evidence", &loc, &evidence);
    const target: docs.Artifact = .{
        .id = "raw",
        .role = .target,
        .path = "raw.json",
        .sha256 = &sha256Hex(expected),
        .size_bytes = expected.len,
    };
    const input = (try policySource(fields, "raw_utf8", target)).?;
    try input.verify(fields);
    return (try policy(arena, std.testing.allocator, fields, model, input)).?;
}

test "finite policy keeps missing prefixes and distinguishes exact action histories" {
    const body =
        \\{"schema":"assay-policy/v1","entries":[
        \\{"start":"one","path":[["a","one"]],"action":"b"},
        \\{"start":"one","path":[["b","one"]],"action":"a"}]}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var d: diag.Diagnostic = .{};
    const table = try loadPolicy(arena.allocator(), &d, body ++ "\n", body ++ "\n");
    try std.testing.expect(table.decisions[0] == null);
    for (0..2) |action| {
        const child = table.children.get(.{ .parent = 0, .action = @intCast(action), .view = 0 }).?;
        try std.testing.expectEqual(1 - action, table.decisions[child].?);
    }
    try std.testing.expectError(
        error.Rejected,
        loadPolicy(arena.allocator(), &d, body, body ++ "\n"),
    );
    try std.testing.expectEqual(diag.Code.identity_mismatch, d.code);
}

test "strict nested policy decoder rejects bad identities, paths, and structure" {
    const prefix =
        \\{"schema":"assay-policy/v1","entries":[
    ;
    const entry =
        \\{"start":"one","path":[],"action":"a"}
    ;
    const duplicate =
        \\{"start":"on\u0065","path":[],"action":"b"}
    ;
    const cases = [_]struct { body: Id, code: diag.Code }{
        .{ .body = prefix ++ entry ++ "," ++ duplicate ++ "]}", .code = .duplicate_id },
        .{ .body = prefix ++ entry ++ "]}{}", .code = .invalid_json },
        .{ .body =
        \\{"schema":"assay-policy/v1","entries":[],"\u0065ntries":[]}
        , .code = .duplicate_key },
        .{ .body =
        \\{"schema":"assay-policy/v1","entries":[{"start":"one","path":[["a"]],"action":"a"}]}
        , .code = .invalid_document },
        .{ .body =
        \\{"schema":"assay-policy/v1","entries":[{"start":"one","path":[["c","one"]],"action":"b"}]}
        , .code = .unknown_reference },
        .{ .body =
        \\{"schema":"assay-policy/v1","entries":[{"start":"one","path":[["a","one"],["a","one"]],"action":"b"}]}
        , .code = .invalid_document },
        .{ .body =
        \\{"schema":"assay-policy/v1","entries":[{"start":"two","path":[],"action":"b"}]}
        , .code = .invalid_document },
        .{ .body =
        \\{"schema":"assay-policy/v2","unexpected":true}
        , .code = .unsupported_schema },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var d: diag.Diagnostic = .{};
        try std.testing.expectError(
            error.Rejected,
            loadPolicy(arena.allocator(), &d, case.body, case.body),
        );
        try std.testing.expectEqual(case.code, d.code);
        try std.testing.expectEqualStrings("/hoare/raw_utf8", d.location().?);
    }
}
