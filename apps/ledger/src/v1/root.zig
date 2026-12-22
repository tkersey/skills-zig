const std = @import("std");
const definition_core = @import("definition_core");
const durable_store = @import("durable_store");
const storage_root = @import("storage_root");

pub const definition = @import("definition.zig");
pub const compiled_plan = @import("compiled_plan.zig");
pub const revision_archive = @import("revision_archive.zig");
pub const validation = @import("validation.zig");
pub const materialization = @import("materialization.zig");
pub const document = @import("document.zig");
pub const storage = @import("storage.zig");
pub const definition_archive = @import("definition_archive.zig");
pub const custody = @import("custody.zig");
pub const transaction = @import("transaction.zig");
pub const projection = @import("projection.zig");
pub const replay = @import("replay.zig");
pub const protocol = @import("protocol.zig");
pub const reducer = @import("reducer.zig");
pub const relation = @import("relation.zig");
pub const state_reducer = @import("state_reducer.zig");
pub const segmented_event_log = @import("segmented_event_log.zig");
pub const doctor = @import("doctor.zig");
pub const migration = @import("migration.zig");
pub const preparation = @import("preparation.zig");
pub const maintenance = @import("maintenance.zig");
pub const envelope = @import("envelope.zig");
pub const checkpoint = @import("checkpoint.zig");
pub const fast_json = @import("fast_json.zig");
pub const parallel = @import("parallel.zig");

test {
    _ = definition;
    _ = compiled_plan;
    _ = revision_archive;
    _ = validation;
    _ = materialization;
    _ = document;
    _ = storage;
    _ = definition_archive;
    _ = custody;
    _ = transaction;
    _ = projection;
    _ = replay;
    _ = protocol;
    _ = reducer;
    _ = relation;
    _ = state_reducer;
    _ = segmented_event_log;
    _ = doctor;
    _ = migration;
    _ = preparation;
    _ = maintenance;
    _ = envelope;
    _ = checkpoint;
    _ = fast_json;
    _ = parallel;
    _ = @import("replay_simulator_test.zig");
}

test "segmented custody upgrade exposes distinct legacy tombstones" {
    try std.testing.expect(!std.mem.eql(
        u8,
        segmented_event_log.legacy_event_tombstone,
        segmented_event_log.legacy_binding_tombstone,
    ));
}

const PlainPlans = struct {
    closure: definition_core.closure.Closure,
    artifact: definition.Plan,
    validator: validation.Plan,
    store: storage.Plan,
    protocol: protocol.Plan,
    projection: projection.Plan,
    parameters: definition_core.parameters.Bindings,

    fn deinit(self: *PlainPlans) void {
        self.parameters.deinit(std.testing.allocator);
        self.projection.deinit(std.testing.allocator);
        self.protocol.deinit(std.testing.allocator);
        self.store.deinit(std.testing.allocator);
        self.validator.deinit(std.testing.allocator);
        self.artifact.deinit(std.testing.allocator);
        self.closure.deinit(std.testing.allocator);
        self.* = undefined;
    }
};

fn roundTripPlainProtocol(compiled: *const protocol.Plan) !protocol.Plan {
    var encoder = definition_core.cache.Encoder.init(
        std.testing.allocator,
        64 * 1024,
    );
    defer encoder.deinit();
    try protocol.encodeCache(compiled, &encoder);
    const payload = try encoder.toOwnedSlice();
    defer std.testing.allocator.free(payload);
    var decoder = definition_core.cache.Decoder.init(payload);
    var plan = try protocol.decodeCache(std.testing.allocator, &decoder);
    errdefer plan.deinit(std.testing.allocator);
    try decoder.finish();
    return plan;
}

fn compilePlainPlans() !PlainPlans {
    return compilePlainPlansFrom(@embedFile("fixtures/plain-event-definition.json"));
}

fn compileSegmentedPlainPlansFrom(bytes: []const u8) !PlainPlans {
    const allocator = std.testing.allocator;
    const segmented = try std.mem.replaceOwned(
        u8,
        allocator,
        bytes,
        "\"codec\":\"jsonl\",\"max_bytes\":65536",
        "\"codec\":\"jsonl\",\"layout\":\"segmented\",\"max_bytes\":67108864",
    );
    defer allocator.free(segmented);
    const bounded = try std.mem.replaceOwned(
        u8,
        allocator,
        segmented,
        "\"max_store_bytes\":65536",
        "\"max_store_bytes\":67108864",
    );
    defer allocator.free(bounded);
    return compilePlainPlansFrom(bounded);
}

fn compilePlainPlansFrom(bytes: []const u8) !PlainPlans {
    var definition_tmp = std.testing.tmpDir(.{});
    defer definition_tmp.cleanup();
    try definition_tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "plain.json",
        .data = bytes,
    });
    var closure = try definition_core.closure.loadFromDir(
        std.testing.io,
        std.testing.allocator,
        &definition_tmp.dir,
        "plain.json",
        .{},
    );
    errdefer closure.deinit(std.testing.allocator);
    var artifact = try definition.compile(
        std.testing.allocator,
        &closure,
        "plain.json",
    );
    errdefer artifact.deinit(std.testing.allocator);
    var validator = try validation.compile(
        std.testing.allocator,
        &artifact,
    );
    errdefer validator.deinit(std.testing.allocator);
    var store = try storage.compile(
        std.testing.allocator,
        &artifact,
    );
    errdefer store.deinit(std.testing.allocator);
    var compiled_protocol = (try protocol.compile(
        std.testing.allocator,
        &artifact,
        &store,
    )).?;
    defer compiled_protocol.deinit(std.testing.allocator);
    var protocol_plan = try roundTripPlainProtocol(&compiled_protocol);
    errdefer protocol_plan.deinit(std.testing.allocator);
    try protocol.validateCachePlan(
        &protocol_plan,
        &artifact,
        &store,
    );
    try std.testing.expectEqual(protocol.Mode.plain, protocol_plan.mode);
    try std.testing.expect(protocol_plan.reducer_plan != null);
    try std.testing.expect(protocol_plan.state_reducer_plan == null);
    var projection_plan = try projection.compile(
        std.testing.allocator,
        &artifact,
        &store,
        &protocol_plan,
    );
    errdefer projection_plan.deinit(std.testing.allocator);
    var parameters = try definition_core.parameters.bind(
        std.testing.allocator,
        &artifact.parameter_declarations,
        &.{},
    );
    errdefer parameters.deinit(std.testing.allocator);
    return .{
        .closure = closure,
        .artifact = artifact,
        .validator = validator,
        .store = store,
        .protocol = protocol_plan,
        .projection = projection_plan,
        .parameters = parameters,
    };
}

fn bindPlainStore(
    scope: *storage_root.Scope,
    plans: *const PlainPlans,
    repo_root: []const u8,
) !void {
    var binding = try transaction.transact(
        scope,
        std.testing.allocator,
        &plans.artifact,
        &plans.closure,
        "plain.json",
        &plans.validator,
        &plans.store,
        &plans.protocol,
        "bind-existing",
        repo_root,
        &.{},
        &plans.parameters,
    );
    defer binding.deinit(std.testing.allocator);
    try std.testing.expect(binding.storage_mutated);
}

fn appendPlainEvent(
    scope: *storage_root.Scope,
    plans: *const PlainPlans,
    repo_root: []const u8,
) !void {
    var appended = try transaction.transact(
        scope,
        std.testing.allocator,
        &plans.artifact,
        &plans.closure,
        "plain.json",
        &plans.validator,
        &plans.store,
        &plans.protocol,
        "append",
        repo_root,
        &.{.{
            .name = "event",
            .bytes = "{\"kind\":\"updated\",\"value\":{\"id\":\"item-1\",\"revision\":1}}",
        }},
        &plans.parameters,
    );
    defer appended.deinit(std.testing.allocator);
    try std.testing.expect(appended.storage_mutated);
}

fn appendPlainCreatedEvent(
    scope: *storage_root.Scope,
    plans: *const PlainPlans,
    repo_root: []const u8,
) !void {
    var appended = try transaction.transact(
        scope,
        std.testing.allocator,
        &plans.artifact,
        &plans.closure,
        "plain.json",
        &plans.validator,
        &plans.store,
        &plans.protocol,
        "append",
        repo_root,
        &.{.{
            .name = "event",
            .bytes = "{\"kind\":\"created\",\"value\":{" ++
                "\"id\":\"item-1\",\"revision\":1}}",
        }},
        &plans.parameters,
    );
    defer appended.deinit(std.testing.allocator);
    try std.testing.expect(appended.storage_mutated);
}

fn appendPlainCreatedEventFor(
    scope: *storage_root.Scope,
    plans: *const PlainPlans,
    repo_root: []const u8,
    id: []const u8,
) !void {
    const bytes = try std.testing.allocator.print(
        "{{\"kind\":\"created\",\"value\":{{" ++
            "\"id\":\"{s}\",\"revision\":1}}}}",
        .{id},
    );
    defer std.testing.allocator.free(bytes);
    try appendPlainRawEvent(scope, plans, repo_root, bytes);
}

fn appendPlainRawEvent(
    scope: *storage_root.Scope,
    plans: *const PlainPlans,
    repo_root: []const u8,
    bytes: []const u8,
) !void {
    var appended = try transaction.transact(
        scope,
        std.testing.allocator,
        &plans.artifact,
        &plans.closure,
        "plain.json",
        &plans.validator,
        &plans.store,
        &plans.protocol,
        "append",
        repo_root,
        &.{.{ .name = "event", .bytes = bytes }},
        &plans.parameters,
    );
    defer appended.deinit(std.testing.allocator);
    try std.testing.expect(appended.storage_mutated);
}

fn expectPlainProjection(
    scope: *storage_root.Scope,
    plans: *const PlainPlans,
    repo_root: []const u8,
) !void {
    var result = try projection.execute(
        scope,
        std.testing.allocator,
        &plans.artifact,
        &plans.store,
        &plans.protocol,
        &plans.projection,
        "current",
        repo_root,
        &plans.parameters,
    );
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(
        "[{\"current\":{\"id\":\"item-1\",\"revision\":1}," ++
            "\"event_count\":2,\"id\":\"item-1\",\"status\":\"current\"}]",
        result.payload,
    );
}

test "plain protocol binds appends replays and folds without rewriting history" {
    var test_scope = storage_root.Scope.init(
        durable_store.Fs.init(std.testing.io, std.Io.Dir.cwd()),
    );
    const scope = &test_scope;
    var plans = try compilePlainPlans();
    defer plans.deinit();
    var repo_tmp = std.testing.tmpDir(.{});
    defer repo_tmp.cleanup();
    try repo_tmp.dir.createDirPath(std.testing.io, ".ledger/example");
    const original =
        "{\"kind\":\"created\",\"value\":{\"id\":\"item-1\",\"revision\":1}}\n";
    try repo_tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".ledger/example/plain.jsonl",
        .data = original,
    });
    const repo_root = try repo_tmp.dir.realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(repo_root);
    try bindPlainStore(scope, &plans, repo_root);
    const after_binding = try repo_tmp.dir.readFileAlloc(
        std.testing.io,
        ".ledger/example/plain.jsonl",
        std.testing.allocator,
        .limited(4096),
    );
    defer std.testing.allocator.free(after_binding);
    try std.testing.expectEqualStrings(original, after_binding);
    try appendPlainEvent(scope, &plans, repo_root);
    try expectPlainProjection(scope, &plans, repo_root);
}

test "preparation captures selected history without inventorying unrelated payload" {
    const allocator = std.testing.allocator;
    var scope = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    var plans = try compilePlainPlans();
    defer plans.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    try appendPlainCreatedEvent(&scope, &plans, root);
    try appendPlainEvent(&scope, &plans, root);
    var unrelated = try tmp.dir.createFile(std.testing.io, ".ledger/unrelated-cas-payload", .{});
    defer unrelated.close(std.testing.io);
    try unrelated.setLength(std.testing.io, 3 * 1024 * 1024 * 1024);
    var budget: storage_root.ReadBudget = .{ .max_bytes = 1024 * 1024, .max_files = 64 };
    scope.fs.read_budget = &budget;
    var history = try preparation.captureHistory(
        &scope,
        allocator,
        root,
        &plans.artifact,
        try preparation.selectedSlot(&plans.store),
        &plans.parameters,
        true,
        .{},
        true,
    );
    defer history.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), history.records);
    try std.testing.expectEqual(@as(usize, 3), history.files.items.len);
    try std.testing.expect(budget.bytes < 1024 * 1024);
    try std.testing.expect(history.bytes < 1024 * 1024);
    try std.testing.expectEqualStrings("example/plain.jsonl", history.files.items[0].path);
    try std.testing.expect(std.mem.startsWith(u8, history.files.items[1].path, ".bindings/"));
    try std.testing.expect(std.mem.startsWith(u8, history.files.items[2].path, ".definitions/"));
}

const PreparationHistoryFixture = struct {
    plans: compiled_plan.PlanSet,
    parameters: definition_core.parameters.Bindings,

    fn init(scope: *storage_root.Scope) !PreparationHistoryFixture {
        const allocator = std.testing.allocator;
        var definitions = std.testing.tmpDir(.{});
        defer definitions.cleanup();
        try definitions.dir.writeFile(std.testing.io, .{
            .sub_path = "history.json",
            .data =
            \\{"schema":"ledger-artifact-definition/v1","id":"example/preparation-history","owner":"example",
            \\ "requires":{"abi":"ledger-artifact-abi/v1","operators":["create-new","compare-and-replace","compare-and-append","bind-existing"]},
            \\ "parameters":{},"inputs":{"snapshot":{"codec":"jsonl","required":false,"max_bytes":4096},"event":{"codec":"json","required":false,"max_bytes":4096}},
            \\ "canonicalization":{},"shape":{"documents":{}},"constraints":{"laws":[]},"identity":{},
            \\ "storage":{"kind":"event-log","slots":{"events":{"path":"example/history.jsonl","kind":"event-log","codec":"jsonl","max_bytes":4096}}},
            \\ "operations":{"create":{"effects":[{"op":"create-new","slot":"events","input":"snapshot"}]},
            \\ "replace":{"effects":[{"op":"compare-and-replace","slot":"events","input":"snapshot"}]},
            \\ "append":{"effects":[{"op":"compare-and-append","slot":"events","input":"event"}]},
            \\ "bind":{"effects":[{"op":"bind-existing","slot":"events","input":"event"}]}},
            \\ "projections":{},"diagnostics":{},
            \\ "bounds":{"max_input_bytes":4096,"max_store_bytes":4096,"max_records":10,"max_output_bytes":4096,"max_diagnostics":16,"max_reducer_states":4}}
            ,
        });
        const root = try definitions.dir.realPathFileAlloc(std.testing.io, ".", allocator);
        defer allocator.free(root);
        var plans = try compiled_plan.load(scope, allocator, root, "history.json", .{
            .kind = .transact,
            .name = "create",
        }, "1.6.0", .{});
        errdefer plans.deinit(allocator);
        const parameters = try definition_core.parameters.bind(
            allocator,
            &plans.definition_plan.parameter_declarations,
            &.{},
        );
        return .{ .plans = plans, .parameters = parameters };
    }

    fn deinit(self: *PreparationHistoryFixture) void {
        self.parameters.deinit(std.testing.allocator);
        self.plans.deinit(std.testing.allocator);
    }

    fn transact(
        self: *const PreparationHistoryFixture,
        scope: *storage_root.Scope,
        root: []const u8,
        operation: []const u8,
        bytes: []const u8,
    ) !void {
        const input: validation.InputDocument = .{
            .name = if (std.mem.eql(u8, operation, "append")) "event" else "snapshot",
            .bytes = bytes,
        };
        var result = try transaction.transact(
            scope,
            std.testing.allocator,
            &self.plans.definition_plan,
            &self.plans.closure,
            self.plans.entry_path,
            &self.plans.validation_plan.?,
            &self.plans.storage_plan.?,
            null,
            operation,
            root,
            if (std.mem.eql(u8, operation, "bind")) &.{} else &.{input},
            &self.parameters,
        );
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(result.storage_mutated);
    }

    fn capture(
        self: *const PreparationHistoryFixture,
        scope: *storage_root.Scope,
        root: []const u8,
        protocol_required: bool,
    ) !preparation.History {
        var history = try preparation.captureHistory(
            scope,
            std.testing.allocator,
            root,
            &self.plans.definition_plan,
            try preparation.selectedSlot(&self.plans.storage_plan.?),
            &self.parameters,
            protocol_required,
            .{},
            true,
        );
        if (history.read_custody) |*locks| locks.deinit();
        history.read_custody = null;
        return history;
    }
};

test "preparation coverage follows validated replacement epochs" {
    const allocator = std.testing.allocator;
    var scope = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    var fixture = try PreparationHistoryFixture.init(&scope);
    defer fixture.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    try fixture.transact(&scope, root, "create", "{\"value\":1}\n");
    var first = try fixture.capture(&scope, root, false);
    defer first.deinit(allocator);
    try fixture.transact(&scope, root, "replace", "{\"value\":2}\n");
    var second = try fixture.capture(&scope, root, false);
    defer second.deinit(allocator);
    try std.testing.expect(!std.mem.startsWith(
        u8,
        second.files.items[0].bytes,
        first.files.items[0].bytes,
    ));
    try std.testing.expect(second.covers(&first));
    try std.testing.expect(!first.covers(&second));
    try std.testing.expectError(
        error.ProtocolHistoryMustBeAppendOnly,
        fixture.capture(&scope, root, true),
    );
    try fixture.transact(&scope, root, "replace", "{\"value\":1}\n");
    var third = try fixture.capture(&scope, root, false);
    defer third.deinit(allocator);
    try std.testing.expectEqualStrings(first.files.items[0].bytes, third.files.items[0].bytes);
    try std.testing.expect(third.covers(&second));
    try std.testing.expect(third.covers(&first));
    try std.testing.expect(!first.covers(&third));
    try fixture.transact(&scope, root, "replace", "{\"value\":3}\n");
    var fourth = try fixture.capture(&scope, root, false);
    defer fourth.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), fourth.epochs.len);
    try std.testing.expectEqual(fourth.epochs[0].revision_index, fourth.epochs[2].revision_index);
    try std.testing.expect(fourth.covers(&third));
    try std.testing.expect(fourth.covers(&second));
    try std.testing.expect(fourth.covers(&first));
    var equal = try fixture.capture(&scope, root, false);
    defer equal.deinit(allocator);
    try std.testing.expect(fourth.covers(&equal));
    try std.testing.expect(equal.covers(&fourth));
    const saved = fourth.files.items[2].bytes[0];
    fourth.files.items[2].bytes[0] = 'X';
    try std.testing.expect(!fourth.covers(&first));
    fourth.files.items[2].bytes[0] = saved;
    var unrelated = std.testing.tmpDir(.{});
    defer unrelated.cleanup();
    const unrelated_root = try unrelated.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(unrelated_root);
    try fixture.transact(&scope, unrelated_root, "create", "{\"value\":3}\n");
    var divergent = try fixture.capture(&scope, unrelated_root, false);
    defer divergent.deinit(allocator);
    try std.testing.expect(!fourth.covers(&divergent));
    try std.testing.expect(!divergent.covers(&fourth));
    const revision_path = try std.fs.path.join(allocator, &.{
        ".ledger", fourth.files.items[fourth.revision_offset].path,
    });
    defer allocator.free(revision_path);
    try tmp.dir.deleteFile(std.testing.io, revision_path);
    try std.testing.expectError(error.RevisionArchiveMissing, fixture.capture(&scope, root, false));
}

test "preparation coverage finds an append prefix inside its archived epoch" {
    const allocator = std.testing.allocator;
    var scope = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    var fixture = try PreparationHistoryFixture.init(&scope);
    defer fixture.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    try tmp.dir.createDirPath(std.testing.io, ".ledger/example");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".ledger/example/history.jsonl",
        .data = "{\"value\":1}\n",
    });
    try fixture.transact(&scope, root, "bind", "");
    var bound = try fixture.capture(&scope, root, false);
    defer bound.deinit(allocator);
    try fixture.transact(&scope, root, "append", "{\"value\":2}");
    var middle = try fixture.capture(&scope, root, false);
    defer middle.deinit(allocator);
    try std.testing.expect(middle.covers(&bound));
    try std.testing.expect(!bound.covers(&middle));
    try fixture.transact(&scope, root, "append", "{\"value\":3}");
    try fixture.transact(&scope, root, "replace", "{\"value\":4}\n");
    var replaced = try fixture.capture(&scope, root, false);
    defer replaced.deinit(allocator);
    try std.testing.expect(replaced.covers(&middle));
    try std.testing.expect(replaced.covers(&bound));
    try std.testing.expect(!middle.covers(&replaced));
    try std.testing.expect(
        replaced.files.items[replaced.revision_offset].bytes.len > middle.files.items[0].bytes.len,
    );
}

test "segmented sorted fold preserves source order through checkpoint and append" {
    var test_scope = storage_root.Scope.init(
        durable_store.Fs.init(std.testing.io, std.Io.Dir.cwd()),
    );
    const scope = &test_scope;
    var plans = try compilePlainPlans();
    defer plans.deinit();
    var repo_tmp = std.testing.tmpDir(.{});
    defer repo_tmp.cleanup();
    const repo_root = try repo_tmp.dir.realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(repo_root);
    try appendPlainCreatedEventFor(scope, &plans, repo_root, "z");
    try appendPlainCreatedEvent(scope, &plans, repo_root);
    try expectOrderedPlainId(scope, &plans, repo_root, "first", "z");
    try expectOrderedPlainId(scope, &plans, repo_root, "last", "item-1");
    var segmented = try compileSegmentedPlainPlansFrom(
        @embedFile("fixtures/plain-event-definition.json"),
    );
    defer segmented.deinit();
    var migrated = try migration.execute(
        scope,
        std.testing.allocator,
        &segmented.artifact,
        &segmented.closure,
        "plain.json",
        &segmented.store,
        &segmented.protocol,
        repo_root,
        &segmented.parameters,
    );
    defer migrated.deinit(std.testing.allocator);
    try expectOrderedPlainId(scope, &segmented, repo_root, "first", "z");
    try expectOrderedPlainId(scope, &segmented, repo_root, "last", "item-1");
    try appendPlainEvent(scope, &segmented, repo_root);
    try appendPlainCreatedEventFor(scope, &segmented, repo_root, "a");
    try expectOrderedPlainId(scope, &segmented, repo_root, "first", "z");
    try expectOrderedPlainId(scope, &segmented, repo_root, "last", "a");
}

test "ordered fold follows archived selectors on admitted plain and segmented plans" {
    var test_scope = storage_root.Scope.init(
        durable_store.Fs.init(std.testing.io, std.Io.Dir.cwd()),
    );
    const scope = &test_scope;
    try expectArchivedSelectors(scope, false);
    try expectArchivedSelectors(scope, true);
}

fn archivedSelectorDefinition(with_history: bool) ![]u8 {
    const allocator = std.testing.allocator;
    var bytes = try allocator.dupe(u8, @embedFile("fixtures/plain-event-definition.json"));
    errdefer allocator.free(bytes);
    const replacements = [_][2][]const u8{
        .{ "/value/id", "/value/next_id" },
        .{ "\"id\":{}", "\"next_id\":{}" },
        .{ "/kind", "/event" },
        .{ "\"kind\":{}", "\"event\":{}" },
    };
    for (replacements) |pair| {
        const next = try std.mem.replaceOwned(u8, allocator, bytes, pair[0], pair[1]);
        allocator.free(bytes);
        bytes = next;
    }
    if (with_history) {
        const next = try std.mem.replaceOwned(
            u8,
            allocator,
            bytes,
            "\"key_field\":\"id\",\"state_field\":\"status\"",
            "\"key_field\":\"id\",\"state_field\":\"status\"," ++
                "\"event_kind_counts\":[{\"kind\":\"created\",\"field\":\"created_count\"}]",
        );
        allocator.free(bytes);
        bytes = next;
    }
    return bytes;
}

fn expectArchivedSelectors(scope: *storage_root.Scope, with_history: bool) !void {
    const allocator = std.testing.allocator;
    var old = try compilePlainPlans();
    defer old.deinit();
    var repo_tmp = std.testing.tmpDir(.{});
    defer repo_tmp.cleanup();
    const repo_root = try repo_tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(repo_root);
    try appendPlainCreatedEventFor(scope, &old, repo_root, "z");

    const bytes = try archivedSelectorDefinition(with_history);
    defer allocator.free(bytes);
    var current = try compilePlainPlansFrom(bytes);
    defer current.deinit();
    try appendPlainRawEvent(scope, &current, repo_root,
        \\{"event":"created","value":{"next_id":"a","revision":1}}
    );
    try expectOrderedPlainId(scope, &current, repo_root, "first", "z");
    try expectOrderedPlainId(scope, &current, repo_root, "last", "a");
    if (with_history) {
        try expectPlainCreatedCount(scope, &current, repo_root, "z");
        try expectPlainCreatedCount(scope, &current, repo_root, "a");
        try std.testing.expectError(
            error.SegmentedProjectionHistoryRequiresFullReplay,
            compileSegmentedPlainPlansFrom(bytes),
        );
        return;
    }
    var segmented = try compileSegmentedPlainPlansFrom(bytes);
    defer segmented.deinit();
    var migrated = try migration.execute(
        scope,
        allocator,
        &segmented.artifact,
        &segmented.closure,
        "plain.json",
        &segmented.store,
        &segmented.protocol,
        repo_root,
        &segmented.parameters,
    );
    defer migrated.deinit(allocator);
    try expectOrderedPlainId(scope, &segmented, repo_root, "first", "z");
    try appendPlainRawEvent(scope, &segmented, repo_root,
        \\{"event":"updated","value":{"next_id":"a","revision":1}}
    );
    try expectOrderedPlainId(scope, &segmented, repo_root, "first", "z");
    try expectOrderedPlainId(scope, &segmented, repo_root, "last", "a");
}

fn expectPlainCreatedCount(
    scope: *storage_root.Scope,
    plans: *const PlainPlans,
    repo_root: []const u8,
    id: []const u8,
) !void {
    var result = try projection.execute(
        scope,
        std.testing.allocator,
        &plans.artifact,
        &plans.store,
        &plans.protocol,
        &plans.projection,
        "current",
        repo_root,
        &plans.parameters,
    );
    defer result.deinit(std.testing.allocator);
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        result.payload,
        .{},
    );
    defer parsed.deinit();
    for (parsed.value.array.items) |row| {
        if (std.mem.eql(u8, row.object.get("id").?.string, id)) {
            try std.testing.expectEqual(@as(i64, 1), row.object.get("created_count").?.integer);
            return;
        }
    }
    return error.ExpectedIdentityMissing;
}

fn expectOrderedPlainId(
    scope: *storage_root.Scope,
    plans: *const PlainPlans,
    repo_root: []const u8,
    name: []const u8,
    id: []const u8,
) !void {
    var result = try projection.execute(
        scope,
        std.testing.allocator,
        &plans.artifact,
        &plans.store,
        &plans.protocol,
        &plans.projection,
        name,
        repo_root,
        &plans.parameters,
    );
    defer result.deinit(std.testing.allocator);
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        result.payload,
        .{},
    );
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 1), parsed.value.array.items.len);
    try std.testing.expectEqualStrings(id, parsed.value.array.items[0].object.get("id").?.string);
}

test "segmented bind existing bootstraps explicit migration" {
    var test_scope = storage_root.Scope.init(
        durable_store.Fs.init(std.testing.io, std.Io.Dir.cwd()),
    );
    const scope = &test_scope;
    var plans = try compilePlainPlans();
    defer plans.deinit();
    var repo_tmp = std.testing.tmpDir(.{});
    defer repo_tmp.cleanup();
    try repo_tmp.dir.createDirPath(std.testing.io, ".ledger/example");
    try repo_tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".ledger/example/plain.jsonl",
        .data = "{\"kind\":\"created\",\"value\":{\"id\":\"item-1\",\"revision\":1}}\n",
    });
    const repo_root = try repo_tmp.dir.realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(repo_root);
    plans.store.slots[0].layout = .segmented;
    plans.store.slots[0].max_bytes = segmented_event_log.event_segment_bytes;
    try bindPlainStore(scope, &plans, repo_root);
    var migrated = try migration.execute(
        scope,
        std.testing.allocator,
        &plans.artifact,
        &plans.closure,
        "plain.json",
        &plans.store,
        &plans.protocol,
        repo_root,
        &plans.parameters,
    );
    defer migrated.deinit(std.testing.allocator);
    try std.testing.expect(!migrated.already_migrated);
    try std.testing.expectEqual(@as(usize, 1), migrated.records);
    try appendPlainEvent(scope, &plans, repo_root);
    try expectPlainProjection(scope, &plans, repo_root);
}

test "segmented migration preserves legacy jsonl framing" {
    var test_scope = storage_root.Scope.init(
        durable_store.Fs.init(std.testing.io, std.Io.Dir.cwd()),
    );
    const scope = &test_scope;
    var plans = try compilePlainPlans();
    defer plans.deinit();
    var repo_tmp = std.testing.tmpDir(.{});
    defer repo_tmp.cleanup();
    try repo_tmp.dir.createDirPath(std.testing.io, ".ledger/example");
    const legacy =
        "{\"kind\":\"created\",\"value\":{" ++
        "\"id\":\"item-1\",\"revision\":1}}\r\n \t\r\n" ++
        "{\"kind\":\"updated\",\"value\":{" ++
        "\"id\":\"item-1\",\"revision\":1}}";
    try repo_tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".ledger/example/plain.jsonl",
        .data = legacy,
    });
    const repo_root =
        try repo_tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(repo_root);
    try bindPlainStore(scope, &plans, repo_root);
    const legacy_revision = try definition_core.canonical_json.digestBytesAlloc(
        std.testing.allocator,
        legacy,
    );
    defer std.testing.allocator.free(legacy_revision);
    plans.store.slots[0].layout = .segmented;
    plans.store.slots[0].max_bytes = segmented_event_log.event_segment_bytes;
    var migrated = try migration.execute(
        scope,
        std.testing.allocator,
        &plans.artifact,
        &plans.closure,
        "plain.json",
        &plans.store,
        &plans.protocol,
        repo_root,
        &plans.parameters,
    );
    defer migrated.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(legacy_revision, migrated.revision);
    try std.testing.expectEqual(@as(usize, 2), migrated.records);
    try expectLegacySeparatorPending(scope, repo_root);
    try appendPlainEvent(scope, &plans, repo_root);
    var after_append = try segmented_event_log.Snapshot.load(
        scope,
        std.testing.allocator,
        repo_root,
        "example/plain.jsonl",
    );
    defer after_append.deinit(std.testing.allocator);
    try std.testing.expect(!after_append.head.event_separator_pending);
    try std.testing.expect(after_append.event_bytes.len != 0);
    try std.testing.expectEqual(@as(u8, '\n'), after_append.event_bytes[0]);
    var health = try doctor.execute(
        scope,
        std.testing.allocator,
        &plans.artifact,
        &plans.store,
        &plans.protocol,
        repo_root,
        &plans.parameters,
    );
    defer health.deinit(std.testing.allocator);
    try std.testing.expect(health.healthy);
}

test "segmented successor bounds checkpoint before enforcement" {
    var test_scope = storage_root.Scope.init(
        durable_store.Fs.init(std.testing.io, std.Io.Dir.cwd()),
    );
    const scope = &test_scope;
    var plans = try compilePlainPlans();
    defer plans.deinit();
    var repo_tmp = std.testing.tmpDir(.{});
    defer repo_tmp.cleanup();
    try repo_tmp.dir.createDirPath(std.testing.io, ".ledger/example");
    const repo_root = try repo_tmp.dir.realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(repo_root);
    plans.store.slots[0].layout = .segmented;
    plans.store.slots[0].max_bytes = segmented_event_log.event_segment_bytes;
    try appendPlainCreatedEvent(scope, &plans, repo_root);
    plans.artifact.bounds.max_records = 1;
    try appendPlainEvent(scope, &plans, repo_root);
    var snapshot = try segmented_event_log.Snapshot.load(
        scope,
        std.testing.allocator,
        repo_root,
        "example/plain.jsonl",
    );
    defer snapshot.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u64, 1), snapshot.head.event_records);
    try std.testing.expectEqual(
        @as(u64, 1),
        snapshot.head.checkpoint_event_records,
    );
    try std.testing.expectEqual(
        @as(u64, 2),
        snapshot.head.total_event_records,
    );
    const future_path = try snapshot.paths.eventSegmentAlloc(
        std.testing.allocator,
        snapshot.head.event_index + 1,
    );
    defer std.testing.allocator.free(future_path);
    try scope.fs.directory().writeFile(std.testing.io, .{
        .sub_path = future_path,
        .data = "{}\n",
    });
    try std.testing.expectError(
        error.UnexpectedFutureSegment,
        segmented_event_log.auditHistory(scope, std.testing.allocator, &snapshot),
    );
}

test "segmented checkpoint enforces keyed reducer retained bounds" {
    var test_scope = storage_root.Scope.init(
        durable_store.Fs.init(std.testing.io, std.Io.Dir.cwd()),
    );
    const scope = &test_scope;
    var plans = try compilePlainPlans();
    defer plans.deinit();
    var repo_tmp = std.testing.tmpDir(.{});
    defer repo_tmp.cleanup();
    try repo_tmp.dir.createDirPath(std.testing.io, ".ledger/example");
    const repo_root = try repo_tmp.dir.realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(repo_root);
    plans.store.slots[0].layout = .segmented;
    plans.store.slots[0].max_bytes = segmented_event_log.event_segment_bytes;
    try appendPlainCreatedEvent(scope, &plans, repo_root);
    try appendPlainCreatedEventFor(scope, &plans, repo_root, "item-2");
    plans.artifact.bounds.max_records = 2;
    plans.protocol.reducer_plan.?.max_retained_value_bytes = 1;
    plans.protocol.reducer_plan.?.max_retained_total_bytes = 1;
    try std.testing.expectError(
        error.CheckpointBoundsExceeded,
        transaction.transact(
            scope,
            std.testing.allocator,
            &plans.artifact,
            &plans.closure,
            "plain.json",
            &plans.validator,
            &plans.store,
            &plans.protocol,
            "append",
            repo_root,
            &.{.{
                .name = "event",
                .bytes = "{\"kind\":\"updated\",\"value\":{" ++
                    "\"id\":\"item-1\",\"revision\":1}}",
            }},
            &plans.parameters,
        ),
    );
}

test "segmented migration treats max records as a suffix bound" {
    var test_scope = storage_root.Scope.init(
        durable_store.Fs.init(std.testing.io, std.Io.Dir.cwd()),
    );
    const scope = &test_scope;
    var plans = try compilePlainPlans();
    defer plans.deinit();
    var repo_tmp = std.testing.tmpDir(.{});
    defer repo_tmp.cleanup();
    try repo_tmp.dir.createDirPath(std.testing.io, ".ledger/example");
    const repo_root = try repo_tmp.dir.realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(repo_root);
    try appendPlainCreatedEvent(scope, &plans, repo_root);
    try appendPlainEvent(scope, &plans, repo_root);
    plans.artifact.bounds.max_records = 1;
    plans.protocol.max_records = 1;
    plans.store.slots[0].layout = .segmented;
    plans.store.slots[0].max_bytes = segmented_event_log.event_segment_bytes;
    var migrated = try migration.execute(
        scope,
        std.testing.allocator,
        &plans.artifact,
        &plans.closure,
        "plain.json",
        &plans.store,
        &plans.protocol,
        repo_root,
        &plans.parameters,
    );
    defer migrated.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), migrated.records);
}

test "segmented full history admits missing genesis and lifetime states" {
    var test_scope = storage_root.Scope.init(
        durable_store.Fs.init(std.testing.io, std.Io.Dir.cwd()),
    );
    const scope = &test_scope;
    var plans = try compilePlainPlans();
    defer plans.deinit();
    var repo_tmp = std.testing.tmpDir(.{});
    defer repo_tmp.cleanup();
    try repo_tmp.dir.createDirPath(std.testing.io, ".ledger/example");
    const repo_root =
        try repo_tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(repo_root);
    plans.store.slots[0].layout = .segmented;
    plans.store.slots[0].max_bytes = segmented_event_log.event_segment_bytes;
    const history_projection = &plans.projection.projections[0];
    const fold = history_projection.fold;
    history_projection.fold = null;
    defer history_projection.fold = fold;
    var missing = try projection.execute(
        scope,
        std.testing.allocator,
        &plans.artifact,
        &plans.store,
        &plans.protocol,
        &plans.projection,
        "current",
        repo_root,
        &plans.parameters,
    );
    defer missing.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("[]", missing.payload);
    try appendPlainCreatedEvent(scope, &plans, repo_root);
    var genesis_doctor = try doctor.execute(
        scope,
        std.testing.allocator,
        &plans.artifact,
        &plans.store,
        &plans.protocol,
        repo_root,
        &plans.parameters,
    );
    defer genesis_doctor.deinit(std.testing.allocator);
    try std.testing.expect(genesis_doctor.healthy);
    var genesis_projection = try projection.execute(
        scope,
        std.testing.allocator,
        &plans.artifact,
        &plans.store,
        &plans.protocol,
        &plans.projection,
        "current",
        repo_root,
        &plans.parameters,
    );
    defer genesis_projection.deinit(std.testing.allocator);
    for (0..4) |_| try appendPlainEvent(scope, &plans, repo_root);
    var lifetime_doctor = try doctor.execute(
        scope,
        std.testing.allocator,
        &plans.artifact,
        &plans.store,
        &plans.protocol,
        repo_root,
        &plans.parameters,
    );
    defer lifetime_doctor.deinit(std.testing.allocator);
    try std.testing.expect(lifetime_doctor.healthy);
}

test "segmented present head requires its checkpoint" {
    var test_scope = storage_root.Scope.init(
        durable_store.Fs.init(std.testing.io, std.Io.Dir.cwd()),
    );
    const scope = &test_scope;
    var plans = try compilePlainPlans();
    defer plans.deinit();
    var repo_tmp = std.testing.tmpDir(.{});
    defer repo_tmp.cleanup();
    try repo_tmp.dir.createDirPath(std.testing.io, ".ledger/example");
    const repo_root = try repo_tmp.dir.realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(repo_root);
    plans.store.slots[0].layout = .segmented;
    plans.store.slots[0].max_bytes = segmented_event_log.event_segment_bytes;
    try appendPlainCreatedEvent(scope, &plans, repo_root);
    try removePlainCheckpoint(scope, repo_root);
    try std.testing.expectError(
        error.SegmentedProjectionCheckpointMissing,
        projection.execute(
            scope,
            std.testing.allocator,
            &plans.artifact,
            &plans.store,
            &plans.protocol,
            &plans.projection,
            "current",
            repo_root,
            &plans.parameters,
        ),
    );
    try std.testing.expectError(
        error.SegmentedReplayCheckpointMissing,
        transaction.transact(
            scope,
            std.testing.allocator,
            &plans.artifact,
            &plans.closure,
            "plain.json",
            &plans.validator,
            &plans.store,
            &plans.protocol,
            "append",
            repo_root,
            &.{.{
                .name = "event",
                .bytes = "{\"kind\":\"updated\",\"value\":{" ++
                    "\"id\":\"item-1\",\"revision\":2}}",
            }},
            &plans.parameters,
        ),
    );
}

test "segmented migration preserves bytes revision and replay state" {
    var test_scope = storage_root.Scope.init(
        durable_store.Fs.init(std.testing.io, std.Io.Dir.cwd()),
    );
    const scope = &test_scope;
    var plans = try compilePlainPlans();
    defer plans.deinit();
    var repo_tmp = std.testing.tmpDir(.{});
    defer repo_tmp.cleanup();
    try repo_tmp.dir.createDirPath(std.testing.io, ".ledger/example");
    const original =
        "{\"kind\":\"created\",\"value\":{\"id\":\"item-1\",\"revision\":1}}\n";
    try repo_tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".ledger/example/plain.jsonl",
        .data = original,
    });
    const repo_root = try repo_tmp.dir.realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(repo_root);
    try bindPlainStore(scope, &plans, repo_root);
    try appendPlainEvent(scope, &plans, repo_root);
    const legacy_bytes = try repo_tmp.dir.readFileAlloc(
        std.testing.io,
        ".ledger/example/plain.jsonl",
        std.testing.allocator,
        .limited(4096),
    );
    defer std.testing.allocator.free(legacy_bytes);
    const legacy_revision = try definition_core.canonical_json.digestBytesAlloc(
        std.testing.allocator,
        legacy_bytes,
    );
    defer std.testing.allocator.free(legacy_revision);
    const binding_path = try custody.bindingPathAlloc(
        scope,
        std.testing.allocator,
        repo_root,
        "example/plain.jsonl",
    );
    defer std.testing.allocator.free(binding_path);
    const legacy_binding = try durable_store.readRegularFileNoSymlink(
        scope.fs,
        std.testing.allocator,
        binding_path,
        1024 * 1024,
    );
    defer std.testing.allocator.free(legacy_binding);
    try verifyPlainMigration(
        scope,
        &plans,
        repo_root,
        legacy_bytes,
        legacy_revision,
        legacy_binding,
    );
}

test "segmented cross-plan admission rejects unsupported surfaces" {
    var plans = try compilePlainPlans();
    defer plans.deinit();
    plans.store.slots[0].layout = .segmented;
    plans.store.slots[0].max_bytes = segmented_event_log.event_segment_bytes;
    try std.testing.expectError(
        error.SegmentedLayoutRequiresProtocol,
        protocol.validateSegmentedSupport(
            &plans.artifact,
            &plans.store,
            null,
        ),
    );
    try verifySegmentedBindingAdmission(&plans);
    try verifySegmentedAppendAdmission(&plans);
    const original_output_bound = plans.artifact.bounds.max_output_bytes;
    plans.artifact.bounds.max_output_bytes =
        segmented_event_log.event_max_bytes + 1;
    try std.testing.expectError(
        error.SegmentedEventOutputBoundsExceeded,
        protocol.validateSegmentedSupport(
            &plans.artifact,
            &plans.store,
            &plans.protocol,
        ),
    );
    plans.artifact.bounds.max_output_bytes = original_output_bound;
    try verifySegmentedProjectionAdmission(&plans);
    const original_retained =
        plans.protocol.reducer_plan.?.max_retained_total_bytes;
    plans.protocol.reducer_plan.?.max_retained_total_bytes =
        checkpoint.max_checkpoint_bytes;
    try std.testing.expectError(
        error.SegmentedCheckpointCapacityExceeded,
        protocol.validateSegmentedSupport(
            &plans.artifact,
            &plans.store,
            &plans.protocol,
        ),
    );
    plans.protocol.reducer_plan.?.max_retained_total_bytes = original_retained;
}

test "segmented migration recovers pending transactions before custody reads" {
    var test_scope = storage_root.Scope.init(
        durable_store.Fs.init(std.testing.io, std.Io.Dir.cwd()),
    );
    const scope = &test_scope;
    var plans = try compilePlainPlans();
    defer plans.deinit();
    plans.store.slots[0].layout = .segmented;
    plans.store.slots[0].max_bytes = segmented_event_log.event_segment_bytes;
    var repo_tmp = std.testing.tmpDir(.{});
    defer repo_tmp.cleanup();
    try repo_tmp.dir.createDirPath(
        std.testing.io,
        ".ledger/.transactions/dtx-broken",
    );
    try repo_tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".ledger/.transactions/dtx-broken/transaction.json",
        .data = "{}",
    });
    const repo_root = try repo_tmp.dir.realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(repo_root);
    try std.testing.expectError(
        error.TransactionCorrupt,
        migration.execute(
            scope,
            std.testing.allocator,
            &plans.artifact,
            &plans.closure,
            "plain.json",
            &plans.store,
            &plans.protocol,
            repo_root,
            &plans.parameters,
        ),
    );
}

test "event-log projection treats a missing store as an empty relation" {
    var test_scope = storage_root.Scope.init(
        durable_store.Fs.init(std.testing.io, std.Io.Dir.cwd()),
    );
    const scope = &test_scope;
    var plans = try compilePlainPlans();
    defer plans.deinit();
    var repo_tmp = std.testing.tmpDir(.{});
    defer repo_tmp.cleanup();
    const repo_root = try repo_tmp.dir.realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(repo_root);
    var result = try projection.execute(
        scope,
        std.testing.allocator,
        &plans.artifact,
        &plans.store,
        &plans.protocol,
        &plans.projection,
        "current",
        repo_root,
        &plans.parameters,
    );
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("[]", result.payload);
}

fn expectLegacySeparatorPending(scope: *storage_root.Scope, repo_root: []const u8) !void {
    var before_append = try segmented_event_log.Snapshot.load(
        scope,
        std.testing.allocator,
        repo_root,
        "example/plain.jsonl",
    );
    try std.testing.expect(before_append.head.event_separator_pending);
    try segmented_event_log.auditHistory(
        scope,
        std.testing.allocator,
        &before_append,
    );
    before_append.deinit(std.testing.allocator);
}

fn removePlainCheckpoint(scope: *storage_root.Scope, repo_root: []const u8) !void {
    var snapshot = try segmented_event_log.Snapshot.load(
        scope,
        std.testing.allocator,
        repo_root,
        "example/plain.jsonl",
    );
    var head = try snapshot.head.clone(std.testing.allocator);
    defer head.deinit(std.testing.allocator);
    head.checkpoint_exists = false;
    head.checkpoint_index = 0;
    head.checkpoint_event_bytes = 0;
    head.checkpoint_event_records = 0;
    head.checkpoint_binding_bytes = 0;
    head.checkpoint_binding_rows = 0;
    const head_bytes = try head.encodeAlloc(std.testing.allocator);
    defer std.testing.allocator.free(head_bytes);
    const manifest_path = try std.testing.allocator.dupe(
        u8,
        snapshot.paths.manifest,
    );
    defer std.testing.allocator.free(manifest_path);
    snapshot.deinit(std.testing.allocator);
    try scope.fs.directory().writeFile(std.testing.io, .{
        .sub_path = manifest_path,
        .data = head_bytes,
    });
}

fn verifyPlainMigration(
    scope: *storage_root.Scope,
    plans: *PlainPlans,
    repo_root: []const u8,
    legacy_bytes: []const u8,
    legacy_revision: []const u8,
    legacy_binding: []const u8,
) !void {
    try verifyMigrationAdmission(scope, plans, repo_root);
    var migrated = try migration.execute(
        scope,
        std.testing.allocator,
        &plans.artifact,
        &plans.closure,
        "plain.json",
        &plans.store,
        &plans.protocol,
        repo_root,
        &plans.parameters,
    );
    defer migrated.deinit(std.testing.allocator);
    try std.testing.expect(!migrated.already_migrated);
    try std.testing.expectEqualStrings(legacy_revision, migrated.revision);
    try std.testing.expectEqual(@as(usize, 2), migrated.records);
    var segmented = try segmented_event_log.Snapshot.load(
        scope,
        std.testing.allocator,
        repo_root,
        "example/plain.jsonl",
    );
    defer segmented.deinit(std.testing.allocator);
    try verifySealedMigrationBytes(scope, &segmented, legacy_bytes, legacy_binding);
    try verifyMigratedProjections(scope, plans, repo_root);
    try corruptMigratedCheckpoint(scope, plans, &segmented);
    try expectMigrationCorruptionPreservesCustody(scope, plans, repo_root, &segmented);
    try verifyMigrationRecovery(scope, plans, repo_root, &segmented, legacy_revision);
}

fn verifySealedMigrationBytes(
    scope: *storage_root.Scope,
    segmented: *const segmented_event_log.Snapshot,
    legacy_bytes: []const u8,
    legacy_binding: []const u8,
) !void {
    try std.testing.expectEqual(@as(u64, 1), segmented.head.event_index);
    try std.testing.expectEqual(@as(u64, 1), segmented.head.binding_index);
    try std.testing.expectEqual(@as(usize, 0), segmented.event_bytes.len);
    try std.testing.expectEqual(@as(usize, 0), segmented.binding_bytes.len);
    const sealed_event_path = try segmented.paths.eventSegmentAlloc(
        std.testing.allocator,
        0,
    );
    defer std.testing.allocator.free(sealed_event_path);
    const sealed_events = try durable_store.readRegularFileNoSymlink(
        scope.fs,
        std.testing.allocator,
        sealed_event_path,
        segmented_event_log.event_segment_bytes,
    );
    defer std.testing.allocator.free(sealed_events);
    try std.testing.expectEqualStrings(legacy_bytes, sealed_events);
    const sealed_binding_path = try segmented.paths.bindingSegmentAlloc(
        std.testing.allocator,
        0,
    );
    defer std.testing.allocator.free(sealed_binding_path);
    const sealed_bindings = try durable_store.readRegularFileNoSymlink(
        scope.fs,
        std.testing.allocator,
        sealed_binding_path,
        segmented_event_log.binding_segment_bytes,
    );
    defer std.testing.allocator.free(sealed_bindings);
    try std.testing.expectEqualStrings(legacy_binding, sealed_bindings);
}

fn verifyMigratedProjections(
    scope: *storage_root.Scope,
    plans: *PlainPlans,
    repo_root: []const u8,
) !void {
    try expectPlainProjection(scope, plans, repo_root);
    const post_migration_projection = &plans.projection.projections[0];
    const post_migration_fold = post_migration_projection.fold;
    post_migration_projection.fold = null;
    var raw_projection = try projection.execute(
        scope,
        std.testing.allocator,
        &plans.artifact,
        &plans.store,
        &plans.protocol,
        &plans.projection,
        "current",
        repo_root,
        &plans.parameters,
    );
    defer raw_projection.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(
        "[{\"kind\":\"created\",\"value\":{" ++
            "\"id\":\"item-1\",\"revision\":1}},{" ++
            "\"kind\":\"updated\",\"value\":{" ++
            "\"id\":\"item-1\",\"revision\":1}}]",
        raw_projection.payload,
    );
    post_migration_projection.fold = post_migration_fold;
    var post_migration_doctor = try doctor.execute(
        scope,
        std.testing.allocator,
        &plans.artifact,
        &plans.store,
        &plans.protocol,
        repo_root,
        &plans.parameters,
    );
    defer post_migration_doctor.deinit(std.testing.allocator);
    try std.testing.expect(post_migration_doctor.healthy);
}

fn corruptMigratedCheckpoint(
    scope: *storage_root.Scope,
    plans: *const PlainPlans,
    segmented: *const segmented_event_log.Snapshot,
) !void {
    var decoded = try protocol.decodeCheckpoint(
        std.testing.allocator,
        &plans.protocol,
        segmented.checkpoint_bytes,
    );
    defer decoded.deinit(std.testing.allocator);
    decoded.state.next_sequence += 1;
    const invalid_checkpoint = try protocol.encodeCheckpointAlloc(
        std.testing.allocator,
        &decoded.state,
        decoded.definition_digest,
    );
    defer std.testing.allocator.free(invalid_checkpoint);
    const invalid_checkpoint_digest =
        try definition_core.canonical_json.digestBytesAlloc(
            std.testing.allocator,
            invalid_checkpoint,
        );
    defer std.testing.allocator.free(invalid_checkpoint_digest);
    var invalid_head = try segmented.head.clone(std.testing.allocator);
    defer invalid_head.deinit(std.testing.allocator);
    @memcpy(&invalid_head.checkpoint_digest, invalid_checkpoint_digest);
    const invalid_head_bytes = try invalid_head.encodeAlloc(
        std.testing.allocator,
    );
    defer std.testing.allocator.free(invalid_head_bytes);
    try scope.fs.directory().writeFile(std.testing.io, .{
        .sub_path = segmented.checkpoint_path.?,
        .data = invalid_checkpoint,
    });
    try scope.fs.directory().writeFile(std.testing.io, .{
        .sub_path = segmented.paths.manifest,
        .data = invalid_head_bytes,
    });
    try scope.fs.directory().deleteFile(
        std.testing.io,
        segmented.paths.legacy_event,
    );
    try scope.fs.directory().deleteFile(
        std.testing.io,
        segmented.paths.legacy_binding,
    );
}

fn expectMigrationCorruptionPreservesCustody(
    scope: *storage_root.Scope,
    plans: *PlainPlans,
    repo_root: []const u8,
    segmented: *const segmented_event_log.Snapshot,
) !void {
    try std.testing.expectError(
        error.SegmentedCheckpointStateMismatch,
        migration.execute(
            scope,
            std.testing.allocator,
            &plans.artifact,
            &plans.closure,
            "plain.json",
            &plans.store,
            &plans.protocol,
            repo_root,
            &plans.parameters,
        ),
    );
    try std.testing.expectError(
        error.FileNotFound,
        scope.fs.directory().statFile(
            std.testing.io,
            segmented.paths.legacy_event,
            .{},
        ),
    );
    try std.testing.expectError(
        error.FileNotFound,
        scope.fs.directory().statFile(
            std.testing.io,
            segmented.paths.legacy_binding,
            .{},
        ),
    );
    try scope.fs.directory().writeFile(std.testing.io, .{
        .sub_path = segmented.paths.legacy_event,
        .data = segmented_event_log.legacy_event_tombstone,
    });
    try scope.fs.directory().writeFile(std.testing.io, .{
        .sub_path = segmented.paths.legacy_binding,
        .data = segmented_event_log.legacy_binding_tombstone,
    });
    const checkpoint_projection = &plans.projection.projections[0];
    const checkpoint_fold = checkpoint_projection.fold;
    checkpoint_projection.fold = null;
    try std.testing.expectError(
        error.SegmentedCheckpointStateMismatch,
        expectPlainProjection(scope, plans, repo_root),
    );
    checkpoint_projection.fold = checkpoint_fold;
}

fn verifyMigrationRecovery(
    scope: *storage_root.Scope,
    plans: *PlainPlans,
    repo_root: []const u8,
    segmented: *const segmented_event_log.Snapshot,
    legacy_revision: []const u8,
) !void {
    try scope.fs.directory().writeFile(std.testing.io, .{
        .sub_path = segmented.checkpoint_path.?,
        .data = segmented.checkpoint_bytes,
    });
    try scope.fs.directory().writeFile(std.testing.io, .{
        .sub_path = segmented.paths.manifest,
        .data = segmented.head_bytes,
    });
    try scope.fs.directory().deleteFile(
        std.testing.io,
        segmented.paths.legacy_event,
    );
    try scope.fs.directory().deleteFile(
        std.testing.io,
        segmented.paths.legacy_binding,
    );
    var reconciled = try migration.execute(
        scope,
        std.testing.allocator,
        &plans.artifact,
        &plans.closure,
        "plain.json",
        &plans.store,
        &plans.protocol,
        repo_root,
        &plans.parameters,
    );
    defer reconciled.deinit(std.testing.allocator);
    try std.testing.expect(!reconciled.already_migrated);
    try verifyMigrationArchiveCustody(scope, plans, repo_root);
    var repeated = try migration.execute(
        scope,
        std.testing.allocator,
        &plans.artifact,
        &plans.closure,
        "plain.json",
        &plans.store,
        &plans.protocol,
        repo_root,
        &plans.parameters,
    );
    defer repeated.deinit(std.testing.allocator);
    try std.testing.expect(repeated.already_migrated);
    try std.testing.expectEqualStrings(legacy_revision, repeated.revision);
    const original_id = plans.artifact.id;
    plans.artifact.id = @constCast("example/wrong-definition");
    defer plans.artifact.id = original_id;
    try std.testing.expectError(
        error.StoreBindingDefinitionMismatch,
        migration.execute(
            scope,
            std.testing.allocator,
            &plans.artifact,
            &plans.closure,
            "plain.json",
            &plans.store,
            &plans.protocol,
            repo_root,
            &plans.parameters,
        ),
    );
}

fn verifyMigrationAdmission(
    scope: *storage_root.Scope,
    plans: *PlainPlans,
    repo_root: []const u8,
) !void {
    plans.store.slots[0].layout = .segmented;
    plans.store.slots[0].max_bytes = segmented_event_log.event_segment_bytes;
    try std.testing.expectError(
        error.SegmentedMigrationRequired,
        projection.execute(
            scope,
            std.testing.allocator,
            &plans.artifact,
            &plans.store,
            &plans.protocol,
            &plans.projection,
            "current",
            repo_root,
            &plans.parameters,
        ),
    );
    var pre_migration_doctor = try doctor.execute(
        scope,
        std.testing.allocator,
        &plans.artifact,
        &plans.store,
        &plans.protocol,
        repo_root,
        &plans.parameters,
    );
    defer pre_migration_doctor.deinit(std.testing.allocator);
    try std.testing.expect(!pre_migration_doctor.healthy);
    try std.testing.expectEqualStrings(
        "SegmentedMigrationRequired",
        pre_migration_doctor.slots[0].error_code.?,
    );
    const closure_digest = plans.artifact.closure_digest;
    plans.artifact.closure_digest[70] = if (closure_digest[70] == '0')
        '1'
    else
        '0';
    try std.testing.expectError(
        error.DefinitionClosureDigestMismatch,
        migration.execute(
            scope,
            std.testing.allocator,
            &plans.artifact,
            &plans.closure,
            "plain.json",
            &plans.store,
            &plans.protocol,
            repo_root,
            &plans.parameters,
        ),
    );
    plans.artifact.closure_digest = closure_digest;
}

fn verifyMigrationArchiveCustody(
    scope: *storage_root.Scope,
    plans: *PlainPlans,
    repo_root: []const u8,
) !void {
    const archive_path = try definition_archive.pathAlloc(
        scope,
        std.testing.allocator,
        repo_root,
        &plans.artifact.closure_digest,
    );
    defer std.testing.allocator.free(archive_path);
    const archive_bytes = try durable_store.readRegularFileNoSymlink(
        scope.fs,
        std.testing.allocator,
        archive_path,
        definition_archive.max_bytes,
    );
    defer std.testing.allocator.free(archive_bytes);
    try scope.fs.directory().deleteFile(std.testing.io, archive_path);
    const history_projection = &plans.projection.projections[0];
    const fold = history_projection.fold;
    history_projection.fold = null;
    defer history_projection.fold = fold;
    try std.testing.expectError(
        error.HistoricalDefinitionMissing,
        expectPlainProjection(scope, plans, repo_root),
    );
    history_projection.fold = fold;
    try scope.fs.directory().writeFile(std.testing.io, .{
        .sub_path = archive_path,
        .data = archive_bytes,
    });
}

fn verifySegmentedBindingAdmission(plans: *PlainPlans) !void {
    const binding_effect =
        &plans.store.findOperation("bind-existing").?.effects[0];
    try protocol.validateSegmentedSupport(
        &plans.artifact,
        &plans.store,
        &plans.protocol,
    );
    const original_binding_kind = binding_effect.kind;
    binding_effect.kind = .rebind_existing;
    defer binding_effect.kind = original_binding_kind;
    try std.testing.expectError(
        error.UnsupportedSegmentedEffect,
        protocol.validateSegmentedSupport(
            &plans.artifact,
            &plans.store,
            &plans.protocol,
        ),
    );
    binding_effect.kind = .bind_existing;
    try protocol.validateSegmentedSupport(
        &plans.artifact,
        &plans.store,
        &plans.protocol,
    );
}

fn verifySegmentedAppendAdmission(plans: *PlainPlans) !void {
    const effect = &plans.store.findOperation("append").?.effects[0];
    const original_kind = effect.kind;
    effect.kind = .compare_replace;
    try std.testing.expectError(
        error.UnsupportedSegmentedEffect,
        protocol.validateSegmentedSupport(
            &plans.artifact,
            &plans.store,
            &plans.protocol,
        ),
    );
    effect.kind = original_kind;
    effect.idempotency_parameter = try std.testing.allocator.dupe(
        u8,
        "request_id",
    );
    try std.testing.expectError(
        error.UnsupportedSegmentedEffect,
        protocol.validateSegmentedSupport(
            &plans.artifact,
            &plans.store,
            &plans.protocol,
        ),
    );
    std.testing.allocator.free(effect.idempotency_parameter.?);
    effect.idempotency_parameter = null;
}

fn verifySegmentedProjectionAdmission(plans: *PlainPlans) !void {
    const compiled_projection = &plans.projection.projections[0];
    const original_fold = compiled_projection.fold;
    compiled_projection.fold = null;
    try projection.validateCachePlan(
        &plans.projection,
        &plans.artifact,
        &plans.store,
        &plans.protocol,
    );
    const original_source_scope = compiled_projection.source_scope;
    compiled_projection.source_scope = .matching;
    try std.testing.expectError(
        error.SegmentedHistoryProjectionUnsupported,
        projection.validateCachePlan(
            &plans.projection,
            &plans.artifact,
            &plans.store,
            &plans.protocol,
        ),
    );
    compiled_projection.source_scope = original_source_scope;
    compiled_projection.fold = original_fold;
}
