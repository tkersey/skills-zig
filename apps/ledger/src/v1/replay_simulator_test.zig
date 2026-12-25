const std = @import("std");
const definition_core = @import("definition_core");
const durable_store = @import("durable_store");
const storage_root = @import("storage_root");
const custody = @import("custody.zig");
const definition = @import("definition.zig");
const definition_archive = @import("definition_archive.zig");
const doctor = @import("doctor.zig");
const fast_json = @import("fast_json.zig");
const materialization = @import("materialization.zig");
const migration = @import("migration.zig");
const parallel = @import("parallel.zig");
const projection = @import("projection.zig");
const protocol = @import("protocol.zig");
const replay = @import("replay.zig");
const segmented_event_log = @import("segmented_event_log.zig");
const storage = @import("storage.zig");
const transaction = @import("transaction.zig");
const validation = @import("validation.zig");

const LawId = enum {
    w1_plancache_batch_lifetime,
    w2_checkpoint_activation_order,
    w3_plain_reconstruct_byte_bound,
    w4_observer_error_precedence,
    w5_plain_reconstruct_order_and_coverage,
    w6_parallel_allocator_safety,
    w7_plancache_multifile_entry_path,
    w8_scan_and_observeraw_flush_precedence,
    w9_fast_json_canonical_parity,
    w10_seeded_replay_projection_parity,
    w11_materialize_number_normalization,
    w12_raw_replay_scientific_canonical,
    w13_plain_replay_tiny_scientific_float,
    w14_literal_mapping_escape_bound,
    w15_plain_body_depth32_parity,
    w16_plain_literal_float_derivation_parity,
    w17_plain_canonical_recovery_float_parity,
    w18_plain_exact_decimal_literal_parity,
    w19_existing_parallel_byte_bound,
    w20_plain_request_input_no_aliasing,
    w21_plain_depth_path_and_precedence_parity,
    w22_fast_json_negative_space_error_parity,
    w23_current_plans_protocol_borrow_fail_closed,
    w24_plancache_same_id_subplan_refusal,
    w25_parallel_pool_shrinking_worker_bound,
    w26_null_event_protocol_fail_closed,
    w27_plain_body_request_input_precedence,
    w28_fast_json_leading_zero_duplicate_key_parity,
    w29_execute_replay_parsed_hard_rule_error,
    w30_protocol_plain_boundary_and_oom_parity,
    w31_protocol_direct_plain_value_parity,
};

const EventKindFlags = packed struct {
    raw_valid: bool = false,
    raw_invalid: bool = false,
    raw_noncanonical: bool = false,
    plain_valid: bool = false,
    plain_invalid: bool = false,
    plain_noncanonical: bool = false,
    plain_derived_mismatch: bool = false,
    plain_nested_unsorted: bool = false,
    multi_version: bool = false,
    parallel_batch: bool = false,
    projection_topk: bool = false,
    projection_relevance: bool = false,
};

const CompiledBundle = struct {
    closure: definition_core.Closure,
    def: definition.Plan,
    val: validation.Plan,
    store: storage.Plan,
    proto: ?protocol.Plan,
    proj: projection.Plan,

    fn init(
        io: std.Io,
        allocator: std.mem.Allocator,
        dir: *std.Io.Dir,
        entry_path: []const u8,
    ) !CompiledBundle {
        var closure = try definition_core.closure.loadFromDir(
            io,
            allocator,
            dir,
            entry_path,
            .{},
        );
        errdefer closure.deinit(allocator);
        var def = try definition.compile(allocator, &closure, entry_path);
        errdefer def.deinit(allocator);
        var val = try validation.compile(allocator, &def);
        errdefer val.deinit(allocator);
        var store = try storage.compile(allocator, &def);
        errdefer store.deinit(allocator);
        var proto = try protocol.compile(allocator, &def, &store);
        errdefer if (proto) |*p| p.deinit(allocator);
        var proj = try projection.compile(
            allocator,
            &def,
            &store,
            if (proto) |*p| p else null,
        );
        errdefer proj.deinit(allocator);
        return .{
            .closure = closure,
            .def = def,
            .val = val,
            .store = store,
            .proto = proto,
            .proj = proj,
        };
    }

    fn deinit(self: *CompiledBundle, allocator: std.mem.Allocator) void {
        self.proj.deinit(allocator);
        if (self.proto) |*p| p.deinit(allocator);
        self.store.deinit(allocator);
        self.val.deinit(allocator);
        self.def.deinit(allocator);
        self.closure.deinit(allocator);
        self.* = undefined;
    }

    fn protoPtr(self: *const CompiledBundle) ?*const protocol.Plan {
        return if (self.proto) |*p| p else null;
    }
};

fn emptyParams(allocator: std.mem.Allocator) !definition_core.parameters.Bindings {
    var empty_decls = try definition_core.parameters.compile(allocator, null);
    defer empty_decls.deinit(allocator);
    return definition_core.parameters.fromCanonicalJson(allocator, &empty_decls, "{}");
}

fn expectLaw(law: LawId, condition: bool) !void {
    if (!condition) {
        std.debug.print("simulator law violated: {s}\n", .{@tagName(law)});
        return error.SimulatorLawViolated;
    }
}

fn sameOptionalError(expected: ?anyerror, actual: ?anyerror) bool {
    if (expected) |exp| {
        const act = actual orelse return false;
        return exp == act;
    }
    return actual == null;
}

fn expectSameError(law: LawId, expected: ?anyerror, actual: ?anyerror) !void {
    if (!sameOptionalError(expected, actual)) {
        std.debug.print(
            "simulator law violated: {s} expected={any} actual={any}\n",
            .{ @tagName(law), expected, actual },
        );
        return error.SimulatorLawViolated;
    }
}

fn archiveBundle(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    repo_root: []const u8,
    entry_path: []const u8,
    bundle: *const CompiledBundle,
) !void {
    const content = try definition_archive.renderAlloc(
        allocator,
        bundle.def.id,
        entry_path,
        &bundle.closure,
    );
    defer allocator.free(content);
    const path = try definition_archive.pathAlloc(
        scope,
        allocator,
        repo_root,
        bundle.closure.digestSlice(),
    );
    defer allocator.free(path);
    try durable_store.writeTextAtomic(scope.fs, allocator, path, content);
}

fn sha256DigestAlloc(allocator: std.mem.Allocator, bytes: []const u8) ![]u8 {
    return definition_core.canonical_json.digestBytesAlloc(allocator, bytes);
}

fn sha256HexAlloc(allocator: std.mem.Allocator, bytes: []const u8) ![]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return allocator.dupe(u8, &hex);
}

const BindingSpec = struct {
    binding_kind: []const u8 = "admission",
    slot_name: []const u8 = "events",
    logical_path: []const u8,
    definition_id: []const u8,
    definition_digest: []const u8,
    operation: []const u8,
    input_digest: []const u8,
    canonical_digest: []const u8,
    rev_before: ?[]const u8,
    rev_after: []const u8,
    record_start: usize,
    record_end: usize,
    extent_start: usize,
    extent_end: usize,
};

fn appendBindingRow(out: *std.Io.Writer.Allocating, spec: BindingSpec) !void {
    try out.writer.print(
        "{{\"schema\":\"ledger-store-binding/v1\",\"binding_kind\":\"{s}\"," ++
            "\"slot\":\"{s}\",\"logical_path\":\"{s}\",\"definition_id\":\"{s}\"," ++
            "\"definition_digest\":\"{s}\",\"abi\":\"{s}\",\"operation\":\"{s}\"," ++
            "\"input_digest\":\"{s}\",\"canonical_input_digest\":\"{s}\"," ++
            "\"revision_before\":",
        .{
            spec.binding_kind,
            spec.slot_name,
            spec.logical_path,
            spec.definition_id,
            spec.definition_digest,
            definition.abi,
            spec.operation,
            spec.input_digest,
            spec.canonical_digest,
        },
    );
    if (spec.rev_before) |rev| {
        try out.writer.print("\"{s}\"", .{rev});
    } else {
        try out.writer.writeAll("null");
    }
    try out.writer.print(
        ",\"revision_after\":\"{s}\",\"idempotency_key\":null," ++
            "\"record_start\":{d},\"record_end\":{d}," ++
            "\"extent_start\":{d},\"extent_end\":{d}}}\n",
        .{
            spec.rev_after,
            spec.record_start,
            spec.record_end,
            spec.extent_start,
            spec.extent_end,
        },
    );
}

fn writeStoreFiles(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    repo_root: []const u8,
    slot_rel: []const u8,
    events_bytes: []const u8,
    binding_bytes: []const u8,
) !void {
    const slot_path = try std.fs.path.join(
        allocator,
        &.{ repo_root, storage_root.controlComponent(scope), slot_rel },
    );
    defer allocator.free(slot_path);
    const binding_path = try custody.bindingPathAlloc(scope, allocator, repo_root, slot_rel);
    defer allocator.free(binding_path);
    try durable_store.writeTextAtomic(scope.fs, allocator, slot_path, events_bytes);
    try durable_store.writeTextAtomic(scope.fs, allocator, binding_path, binding_bytes);
    var slot_lock = try durable_store.acquireCasAdvisoryLock(scope.fs, allocator, slot_path);
    slot_lock.close(scope.fs.io);
    var bind_lock = try durable_store.acquireCasAdvisoryLock(scope.fs, allocator, binding_path);
    bind_lock.close(scope.fs.io);
}

fn writeSingleRecordStore(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    repo_root: []const u8,
    slot_rel: []const u8,
    bundle: *const CompiledBundle,
    op_name: []const u8,
    line: []const u8,
) !void {
    const ev_bytes = try std.fmt.allocPrint(allocator, "{s}\n", .{line});
    defer allocator.free(ev_bytes);
    const rev = try sha256DigestAlloc(allocator, ev_bytes);
    defer allocator.free(rev);
    const dig = try sha256DigestAlloc(allocator, line);
    defer allocator.free(dig);
    var bind: std.Io.Writer.Allocating = .init(allocator);
    defer bind.deinit();
    try appendBindingRow(&bind, .{
        .logical_path = slot_rel,
        .definition_id = bundle.def.id,
        .definition_digest = bundle.closure.digestSlice(),
        .operation = op_name,
        .input_digest = dig,
        .canonical_digest = dig,
        .rev_before = null,
        .rev_after = rev,
        .record_start = 0,
        .record_end = 1,
        .extent_start = 0,
        .extent_end = line.len,
    });
    try writeStoreFiles(scope, allocator, repo_root, slot_rel, ev_bytes, bind.written());
}

fn validateSlotErr(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    repo_root: []const u8,
    bundle: *const CompiledBundle,
    params: *const definition_core.parameters.Bindings,
    current_plans: ?replay.CurrentPlans,
) !?anyerror {
    var resolved = try storage.resolve(allocator, &bundle.store, params);
    defer resolved.deinit(allocator);
    var snap = try custody.readReplaySlotOrMissing(
        scope,
        allocator,
        repo_root,
        bundle.def.id,
        resolved.slotSlice()[0],
    );
    defer snap.deinit(allocator);
    const res = if (current_plans) |cur|
        replay.validateReplaySlotWithPlans(
            scope,
            allocator,
            repo_root,
            bundle.def.id,
            resolved.slotSlice()[0],
            &snap,
            params,
            bundle.def.bounds.max_records,
            bundle.proto != null,
            cur,
        )
    else
        replay.validateReplaySlot(
            scope,
            allocator,
            repo_root,
            bundle.def.id,
            resolved.slotSlice()[0],
            &snap,
            params,
            bundle.def.bounds.max_records,
            bundle.proto != null,
        );
    if (res) |*stats| {
        var owned = stats.*;
        owned.deinit(allocator);
        return null;
    } else |err| return @as(?anyerror, err);
}

fn oracleLineErr(
    allocator: std.mem.Allocator,
    bundle: *const CompiledBundle,
    op_name: []const u8,
    line: []const u8,
    require_canonical: bool,
    proto_state: *?protocol.ReplayState,
    params: *const definition_core.parameters.Bindings,
) ?anyerror {
    return if (replayWithOraclePlainLine(
        allocator,
        bundle,
        op_name,
        "events",
        line,
        require_canonical,
        proto_state,
        params,
    )) null else |err| err;
}

fn replayWithOraclePlainLine(
    allocator: std.mem.Allocator,
    bundle: *const CompiledBundle,
    operation_name: []const u8,
    slot_name: []const u8,
    line: []const u8,
    require_canonical: bool,
    proto_state: *?protocol.ReplayState,
    params: *const definition_core.parameters.Bindings,
) !void {
    const op = bundle.store.findOperation(operation_name) orelse
        return error.HistoricalOperationMissing;
    var found_effect: ?storage.Effect = null;
    for (op.effects) |eff| {
        if (std.mem.eql(u8, bundle.store.slots[eff.slot_index].name, slot_name)) {
            found_effect = eff;
            break;
        }
    }
    const effect = found_effect orelse return error.HistoricalEffectMissing;
    if (bundle.protoPtr()) |plan| {
        if (proto_state.*) |*state| {
            try protocol.activateCheckpoint(allocator, plan, state);
        }
    }
    if (effect.event) |*mat| {
        try oracleValidatePlain(
            allocator,
            bundle,
            effect,
            mat,
            line,
            require_canonical,
            proto_state,
        );
    } else {
        try oracleValidateRaw(allocator, bundle, effect, line, require_canonical);
    }
    if (bundle.protoPtr()) |plan| {
        var parsed = try std.json.parseFromSlice(
            std.json.Value,
            allocator,
            line,
            .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error" },
        );
        defer parsed.deinit();
        if (proto_state.* == null) proto_state.* = protocol.ReplayState.init(plan);
        try protocol.applyValueBound(allocator, plan, &proto_state.*.?, parsed.value, params);
    }
}

fn oracleValidatePlain(
    allocator: std.mem.Allocator,
    bundle: *const CompiledBundle,
    effect: storage.Effect,
    mat: *const storage.EventMaterialization,
    line: []const u8,
    require_canonical: bool,
    proto_state: *?protocol.ReplayState,
) !void {
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        allocator,
        line,
        .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error" },
    );
    defer parsed.deinit();
    const canonical = try protocol.canonicalPlainStoredEventAlloc(allocator, mat, parsed.value);
    defer allocator.free(canonical);
    if (require_canonical and !std.mem.eql(u8, canonical, line)) {
        return error.HistoricalArtifactNotCanonical;
    }
    if (bundle.protoPtr()) |plan| {
        if (proto_state.* == null) proto_state.* = protocol.ReplayState.init(plan);
    }
    const reconstructed = try protocol.reconstructPlainInputAlloc(
        allocator,
        if (proto_state.*) |*s| s else null,
        mat,
        parsed.value,
    );
    defer allocator.free(reconstructed);
    const input = bundle.def.inputs[effect.input_index];
    var exec = try validation.execute(
        allocator,
        &bundle.val,
        &.{.{ .name = input.name, .bytes = reconstructed }},
    );
    defer exec.deinit();
    if (!exec.isValid()) return error.HistoricalArtifactInvalid;
}

fn oracleValidateRaw(
    allocator: std.mem.Allocator,
    bundle: *const CompiledBundle,
    effect: storage.Effect,
    line: []const u8,
    require_canonical: bool,
) !void {
    const input = bundle.def.inputs[effect.input_index];
    var exec = try validation.execute(
        allocator,
        &bundle.val,
        &.{.{ .name = input.name, .bytes = line }},
    );
    defer exec.deinit();
    if (!exec.isValid()) return error.HistoricalArtifactInvalid;
    if (require_canonical) {
        const canonical = try definition_core.canonical_json.canonicalJsonAlloc(
            allocator,
            exec.inputJson(effect.input_index).?,
        );
        defer allocator.free(canonical);
        if (!std.mem.eql(u8, canonical, line)) return error.HistoricalArtifactNotCanonical;
    }
}

const SingleThreadGuardAllocator = struct {
    io: std.Io,
    child: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,
    in_use: std.atomic.Value(bool) = .init(false),
    concurrent_detected: std.atomic.Value(bool) = .init(false),

    fn init(io: std.Io, child: std.mem.Allocator) SingleThreadGuardAllocator {
        return .{ .io = io, .child = child };
    }

    fn allocator(self: *SingleThreadGuardAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    fn enter(self: *SingleThreadGuardAllocator) void {
        if (self.in_use.swap(true, .acq_rel)) {
            self.concurrent_detected.store(true, .release);
        }
        std.atomic.spinLoopHint();
    }

    fn leave(self: *SingleThreadGuardAllocator) void {
        self.in_use.store(false, .release);
    }

    fn alloc(
        ctx: *anyopaque,
        len: usize,
        alignment: std.mem.Alignment,
        ret_addr: usize,
    ) ?[*]u8 {
        const self: *SingleThreadGuardAllocator = @ptrCast(@alignCast(ctx));
        self.enter();
        defer self.leave();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(
        ctx: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) bool {
        const self: *SingleThreadGuardAllocator = @ptrCast(@alignCast(ctx));
        self.enter();
        defer self.leave();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(
        ctx: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) ?[*]u8 {
        const self: *SingleThreadGuardAllocator = @ptrCast(@alignCast(ctx));
        self.enter();
        defer self.leave();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.child.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(
        ctx: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        ret_addr: usize,
    ) void {
        const self: *SingleThreadGuardAllocator = @ptrCast(@alignCast(ctx));
        self.enter();
        defer self.leave();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

fn replacePlainVersionAlloc(
    allocator: std.mem.Allocator,
    max_output_bytes: usize,
    max_records: usize,
) ![]u8 {
    const base = @embedFile("fixtures/plain-event-definition.json");
    const old =
        "\"max_records\":4,\"max_output_bytes\":4096," ++
        "\"max_diagnostics\":8,\"max_reducer_states\":4";
    const rep = try std.fmt.allocPrint(
        allocator,
        "\"max_records\":{d},\"max_output_bytes\":{d}," ++
            "\"max_diagnostics\":8,\"max_reducer_states\":{d}",
        .{ max_records, max_output_bytes, max_records },
    );
    defer allocator.free(rep);
    return std.mem.replaceOwned(u8, allocator, base, old, rep);
}

fn makeSegmentedPlainVersionAlloc(
    allocator: std.mem.Allocator,
    max_output_bytes: usize,
    max_records: usize,
) ![]u8 {
    const base = try replacePlainVersionAlloc(allocator, max_output_bytes, max_records);
    defer allocator.free(base);
    const seg = try std.mem.replaceOwned(
        u8,
        allocator,
        base,
        "\"codec\":\"jsonl\",\"max_bytes\":65536",
        "\"codec\":\"jsonl\",\"layout\":\"segmented\",\"max_bytes\":67108864",
    );
    defer allocator.free(seg);
    return std.mem.replaceOwned(
        u8,
        allocator,
        seg,
        "\"max_store_bytes\":65536",
        "\"max_store_bytes\":67108864",
    );
}

fn commitMultiVersionPlainStore(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    defs: *std.testing.TmpDir,
    repo_root: []const u8,
    versions: usize,
    params: *const definition_core.parameters.Bindings,
) !CompiledBundle {
    var last_bundle: ?CompiledBundle = null;
    errdefer if (last_bundle) |*b| b.deinit(allocator);
    for (0..versions) |version| {
        const src = try replacePlainVersionAlloc(allocator, 4096 + version, 32);
        defer allocator.free(src);
        const name = try std.fmt.allocPrint(allocator, "v{d}.json", .{version});
        defer allocator.free(name);
        try defs.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = src });
        var bundle = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, name);
        errdefer bundle.deinit(allocator);
        const payload = try std.fmt.allocPrint(
            allocator,
            "{{\"kind\":\"created\",\"value\":{{\"id\":\"k{d}\",\"revision\":{d}}}}}",
            .{ version, version },
        );
        defer allocator.free(payload);
        var tx = try transaction.transact(
            scope,
            allocator,
            &bundle.def,
            &bundle.closure,
            name,
            &bundle.val,
            &bundle.store,
            bundle.protoPtr(),
            "append",
            repo_root,
            &.{.{ .name = "event", .bytes = payload }},
            params,
        );
        tx.deinit(allocator);
        if (last_bundle) |*prior| prior.deinit(allocator);
        last_bundle = bundle;
    }
    if (last_bundle) |*prior| prior.deinit(allocator);
    last_bundle = null;
    const seg_src = try makeSegmentedPlainVersionAlloc(allocator, 4096 + versions, 32);
    defer allocator.free(seg_src);
    try defs.dir.writeFile(std.testing.io, .{ .sub_path = "seg.json", .data = seg_src });
    return CompiledBundle.init(std.testing.io, allocator, &defs.dir, "seg.json");
}

test "simulator W1: segmented full-history replay survives PlanCache growth mid-batch" {
    const allocator = std.testing.allocator;
    var scope_storage = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    const scope = &scope_storage;
    var defs = std.testing.tmpDir(.{});
    defer defs.cleanup();
    var repo = std.testing.tmpDir(.{});
    defer repo.cleanup();
    const repo_root = try repo.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(repo_root);
    var params = try emptyParams(allocator);
    defer params.deinit(allocator);
    var final = try commitMultiVersionPlainStore(scope, allocator, &defs, repo_root, 12, &params);
    defer final.deinit(allocator);
    var mig = try migration.execute(
        scope,
        allocator,
        &final.def,
        &final.closure,
        "seg.json",
        &final.store,
        final.protoPtr(),
        repo_root,
        &params,
    );
    mig.deinit(allocator);
    var resolved = try storage.resolve(allocator, &final.store, &params);
    defer resolved.deinit(allocator);
    var seg = try segmented_event_log.Snapshot.load(
        scope,
        allocator,
        repo_root,
        resolved.slotSlice()[0].relative_path,
    );
    defer seg.deinit(allocator);
    const Counter = struct {
        seen: usize = 0,
        pub fn observe(self: *@This(), _: std.json.Value) !void {
            self.seen += 1;
        }
    };
    var counter: Counter = .{};
    var stats = try replay.validateSegmentedHistoryObserved(
        scope,
        allocator,
        repo_root,
        final.def.id,
        resolved.slotSlice()[0],
        &seg,
        &params,
        true,
        &counter,
    );
    defer stats.deinit(allocator);
    try expectLaw(.w1_plancache_batch_lifetime, stats.records_validated == 12);
    try expectLaw(.w1_plancache_batch_lifetime, counter.seen == 12);
}

fn writeTwoRecordStore(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    repo_root: []const u8,
    slot_rel: []const u8,
    def_id: []const u8,
    d0_def: []const u8,
    d1_def: []const u8,
    op0: []const u8,
    op1: []const u8,
    line0: []const u8,
    line1: []const u8,
) !void {
    const first_block = try std.fmt.allocPrint(allocator, "{s}\n", .{line0});
    defer allocator.free(first_block);
    const ev_bytes = try std.fmt.allocPrint(allocator, "{s}\n{s}\n", .{ line0, line1 });
    defer allocator.free(ev_bytes);
    const rev1 = try sha256DigestAlloc(allocator, first_block);
    defer allocator.free(rev1);
    const rev2 = try sha256DigestAlloc(allocator, ev_bytes);
    defer allocator.free(rev2);
    const d0 = try sha256DigestAlloc(allocator, line0);
    defer allocator.free(d0);
    const d1 = try sha256DigestAlloc(allocator, line1);
    defer allocator.free(d1);
    var bind: std.Io.Writer.Allocating = .init(allocator);
    defer bind.deinit();
    try appendBindingRow(&bind, .{
        .logical_path = slot_rel,
        .definition_id = def_id,
        .definition_digest = d0_def,
        .operation = op0,
        .input_digest = d0,
        .canonical_digest = d0,
        .rev_before = null,
        .rev_after = rev1,
        .record_start = 0,
        .record_end = 1,
        .extent_start = 0,
        .extent_end = line0.len,
    });
    try appendBindingRow(&bind, .{
        .logical_path = slot_rel,
        .definition_id = def_id,
        .definition_digest = d1_def,
        .operation = op1,
        .input_digest = d1,
        .canonical_digest = d1,
        .rev_before = rev1,
        .rev_after = rev2,
        .record_start = 1,
        .record_end = 2,
        .extent_start = first_block.len,
        .extent_end = first_block.len + line1.len,
    });
    try writeStoreFiles(scope, allocator, repo_root, slot_rel, ev_bytes, bind.written());
}

test "simulator W2: batch 1 rejects protocol event_kinds change via activateCheckpoint" {
    const allocator = std.testing.allocator;
    var scope_storage = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    const scope = &scope_storage;
    var defs = std.testing.tmpDir(.{});
    defer defs.cleanup();
    var repo = std.testing.tmpDir(.{});
    defer repo.cleanup();
    const repo_root = try repo.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(repo_root);
    const v1_src = @embedFile("fixtures/plain-event-definition.json");
    const v2_src = try std.mem.replaceOwned(
        u8,
        allocator,
        v1_src,
        "\"values\":[\"created\",\"updated\"]",
        "\"values\":[\"created\",\"deleted\",\"updated\"]",
    );
    defer allocator.free(v2_src);
    try defs.dir.writeFile(std.testing.io, .{ .sub_path = "v1.json", .data = v1_src });
    try defs.dir.writeFile(std.testing.io, .{ .sub_path = "v2.json", .data = v2_src });
    var b1 = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, "v1.json");
    defer b1.deinit(allocator);
    var b2 = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, "v2.json");
    defer b2.deinit(allocator);
    try archiveBundle(scope, allocator, repo_root, "v1.json", &b1);
    try archiveBundle(scope, allocator, repo_root, "v2.json", &b2);
    const line0 = "{\"kind\":\"created\",\"value\":{\"id\":\"a\",\"revision\":1}}";
    const line1 = "{\"kind\":\"updated\",\"value\":{\"id\":\"a\",\"revision\":2}}";
    try writeTwoRecordStore(
        scope,
        allocator,
        repo_root,
        "example/plain.jsonl",
        b1.def.id,
        b1.closure.digestSlice(),
        b2.closure.digestSlice(),
        "append",
        "append",
        line0,
        line1,
    );
    var params = try emptyParams(allocator);
    defer params.deinit(allocator);
    var oracle_state: ?protocol.ReplayState = null;
    defer if (oracle_state) |*s| s.deinit(allocator);
    try replayWithOraclePlainLine(
        allocator,
        &b1,
        "append",
        "events",
        line0,
        true,
        &oracle_state,
        &params,
    );
    const oracle_err = oracleLineErr(allocator, &b2, "append", line1, true, &oracle_state, &params);
    const actual_err = try validateSlotErr(scope, allocator, repo_root, &b2, &params, null);
    try expectSameError(
        .w2_checkpoint_activation_order,
        error.CheckpointEventKindsChanged,
        oracle_err,
    );
    try expectSameError(.w2_checkpoint_activation_order, oracle_err, actual_err);
}

const multi_request_input_def =
    \\{"schema":"ledger-artifact-definition/v1","id":"example/multi-req-input","owner":"example",
    \\"requires":{"abi":"ledger-artifact-abi/v1","operators":["compare-and-append","event-materialization","exact-object","export"]},
    \\"parameters":{},"inputs":{"submission":{"codec":"json","max_bytes":350}},"canonicalization":{},
    \\"shape":{"documents":{"submission":{"object":"exact","fields":{"shared":{},"record":{"object":"exact","fields":{"f1":{},"f2":{},"f3":{}}}}}}},
    \\"constraints":{"laws":[]},"identity":{},"storage":{"kind":"event-log","slots":{"events":{"path":"example/m.jsonl","kind":"event-log","codec":"jsonl","max_bytes":65536}}},
    \\"operations":{"capture":{"effects":[{"op":"compare-and-append","slot":"events","input":"submission","event":{
    \\"mode":"plain","body_input_field":"record","field_order":["shared","record"],"body_order":["f1","f2","f3"],
    \\"fields":[{"field":"shared","input_field":"shared"}],
    \\"body_fields":[{"field":"f1","request_input":"shared"},{"field":"f2","request_input":"shared"},{"field":"f3","request_input":"shared"}]}}]}},
    \\"projections":{"all":{"slot":"events","pipeline":[{"op":"export","path":"/record"}]}},
    \\"bounds":{"max_input_bytes":350,"max_store_bytes":65536,"max_records":16,"max_output_bytes":4096,"max_diagnostics":8,"max_reducer_states":1}}
;

const renamed_input_fields_def =
    \\{"schema":"ledger-artifact-definition/v1","id":"example/rename-bound","owner":"example",
    \\"requires":{"abi":"ledger-artifact-abi/v1","operators":["compare-and-append","event-materialization","exact-object","export"]},
    \\"parameters":{},"inputs":{"submission":{"codec":"json","max_bytes":190}},"canonicalization":{},
    \\"shape":{"documents":{"submission":{"object":"exact","fields":{
    \\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa":{},
    \\"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb":{},
    \\"cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc":{},
    \\"record":{}}}}},
    \\"constraints":{"laws":[]},"identity":{},"storage":{"kind":"event-log","slots":{"events":{"path":"example/r.jsonl","kind":"event-log","codec":"jsonl","max_bytes":65536}}},
    \\"operations":{"capture":{"effects":[{"op":"compare-and-append","slot":"events","input":"submission","event":{
    \\"mode":"plain","body_input_field":"record","field_order":["a","b","c","record"],
    \\"fields":[{"field":"a","input_field":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},
    \\{"field":"b","input_field":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"},
    \\{"field":"c","input_field":"cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"}]}}]}},
    \\"projections":{"all":{"slot":"events","pipeline":[{"op":"export","path":"/record"}]}},
    \\"bounds":{"max_input_bytes":190,"max_store_bytes":65536,"max_records":16,"max_output_bytes":4096,"max_diagnostics":8,"max_reducer_states":1}}
;

test "simulator W3: plainFastReconstructSafe rejects multi-request_input and key-rename bypasses" {
    const allocator = std.testing.allocator;
    var scope_storage = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    const scope = &scope_storage;
    const shared: [100]u8 = @splat('a');
    try verifyW3Case(
        scope,
        allocator,
        multi_request_input_def,
        "example/m.jsonl",
        "{\"shared\":\"" ++ shared ++ "\",\"record\":{}}",
    );
    try verifyW3Case(
        scope,
        allocator,
        renamed_input_fields_def,
        "example/r.jsonl",
        "{\"a\":1,\"b\":2,\"c\":3,\"record\":{}}",
    );
}

fn verifyW3Case(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    def_src: []const u8,
    slot_rel: []const u8,
    line: []const u8,
) !void {
    var defs = std.testing.tmpDir(.{});
    defer defs.cleanup();
    var repo = std.testing.tmpDir(.{});
    defer repo.cleanup();
    const repo_root = try repo.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(repo_root);
    try defs.dir.writeFile(std.testing.io, .{ .sub_path = "def.json", .data = def_src });
    var bundle = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, "def.json");
    defer bundle.deinit(allocator);
    try archiveBundle(scope, allocator, repo_root, "def.json", &bundle);
    try writeSingleRecordStore(scope, allocator, repo_root, slot_rel, &bundle, "capture", line);
    var params = try emptyParams(allocator);
    defer params.deinit(allocator);
    var oracle_state: ?protocol.ReplayState = null;
    const oracle_err = oracleLineErr(
        allocator,
        &bundle,
        "capture",
        line,
        true,
        &oracle_state,
        &params,
    );
    const actual_err = try validateSlotErr(scope, allocator, repo_root, &bundle, &params, null);
    try expectSameError(
        .w3_plain_reconstruct_byte_bound,
        error.HistoricalArtifactInvalid,
        oracle_err,
    );
    try expectSameError(.w3_plain_reconstruct_byte_bound, oracle_err, actual_err);
}

const observer_precedence_def =
    \\{"schema":"ledger-artifact-definition/v1","id":"example/obs-prec","owner":"example",
    \\"requires":{"abi":"ledger-artifact-abi/v1","operators":["append-only-log","compare-and-append","event-kinds","exact-object","export","limit","reducer","relevance","replay","sort","transition-table"]},
    \\"parameters":{"query":{"type":"string","required":true},"now":{"type":"string","required":true}},
    \\"inputs":{"event":{"codec":"json","max_bytes":4096}},"canonicalization":{},
    \\"shape":{"documents":{"event":{"object":"exact","fields":{"kind":{},"id":{},"text":{},"ts":{}}}}},
    \\"constraints":{"laws":[["append-only-log",{"input":"event"}],["event-kinds",{"values":["created","updated"]}],["reducer",{"key":"/id","on":"/kind","event_kind":"/kind"}],["transition-table",{"states":["open"],"transitions":[{"from":null,"on":"created","to":"open"},{"from":"open","on":"updated","to":"open"}]}]]},
    \\"identity":{},"storage":{"kind":"event-log","slots":{"events":{"path":"example/obs.jsonl","kind":"event-log","codec":"jsonl","max_bytes":67108864}}},
    \\"operations":{"append":{"effects":[{"op":"compare-and-append","slot":"events","input":"event"}]}},
    \\"projections":{"rank":{"slot":"events","required_parameters":["query","now"],"pipeline":[
    \\{"op":"relevance","paths":["/text"],"param":"query","mode":"ranked-tokens","score_field":"score","ranking":{"tokenizer":{"minimum_length":2,"stopwords":[],"suffixes":[]},"weights":{"jaccard":0.5,"token_group":0.0,"path_match":0.0,"recency":0.5,"presence":0.0},"recency":{"path":"/ts","now_param":"now","decay_seconds":2592000}}},
    \\{"op":"sort","keys":[{"meta":"relevance-score","order":"descending"}]},{"op":"export","fields":[{"name":"id","path":"/id"}]},{"op":"limit","count":5}]}},
    \\"bounds":{"max_input_bytes":4096,"max_store_bytes":67108864,"max_records":16,"max_output_bytes":4096,"max_diagnostics":8,"max_reducer_states":16}}
;

test "simulator W4: protocol error takes precedence over observer precompute error" {
    const allocator = std.testing.allocator;
    var scope_storage = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    const scope = &scope_storage;
    const open_arr: [66]u8 = @splat('[');
    const close_arr: [66]u8 = @splat(']');
    const bad_proto =
        "{\"id\":\"k1\",\"kind\":\"updated\",\"text\":" ++
        open_arr ++ "\"alpha\"" ++ close_arr ++ ",\"ts\":\"2026-05-01T00:00:00Z\"}";
    try verifyW4Case(scope, allocator, bad_proto, null);
    const valid_proto =
        "{\"id\":\"k1\",\"kind\":\"created\",\"text\":" ++
        open_arr ++ "\"alpha\"" ++ close_arr ++ ",\"ts\":\"2026-05-01T00:00:00Z\"}";
    try verifyW4Case(scope, allocator, valid_proto, error.RankedValueDepthExceeded);
}

fn verifyW4Case(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    line: []const u8,
    expected_when_oracle_ok: ?anyerror,
) !void {
    var defs = std.testing.tmpDir(.{});
    defer defs.cleanup();
    var repo = std.testing.tmpDir(.{});
    defer repo.cleanup();
    const repo_root = try repo.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(repo_root);
    try defs.dir.writeFile(std.testing.io, .{
        .sub_path = "def.json",
        .data = observer_precedence_def,
    });
    var bundle = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, "def.json");
    defer bundle.deinit(allocator);
    try archiveBundle(scope, allocator, repo_root, "def.json", &bundle);
    try writeSingleRecordStore(
        scope,
        allocator,
        repo_root,
        "example/obs.jsonl",
        &bundle,
        "append",
        line,
    );
    var params = try definition_core.parameters.fromCanonicalJson(
        allocator,
        &bundle.def.parameter_declarations,
        "{\"now\":\"2026-06-01T00:00:00Z\",\"query\":\"alpha\"}",
    );
    defer params.deinit(allocator);
    var oracle_state: ?protocol.ReplayState = null;
    defer if (oracle_state) |*s| s.deinit(allocator);
    const oracle_err = oracleLineErr(
        allocator,
        &bundle,
        "append",
        line,
        true,
        &oracle_state,
        &params,
    );
    const actual_err: ?anyerror = if (projection.execute(
        scope,
        allocator,
        &bundle.def,
        &bundle.store,
        bundle.protoPtr(),
        &bundle.proj,
        "rank",
        repo_root,
        &params,
    )) |res| blk: {
        var owned = res;
        owned.deinit(allocator);
        break :blk null;
    } else |err| err;
    const expected: ?anyerror = if (oracle_err) |err| err else expected_when_oracle_ok;
    try expectLaw(.w4_observer_error_precedence, expected != null);
    try expectSameError(.w4_observer_error_precedence, expected, actual_err);
}

const w5_nested_order_def =
    \\{"schema":"ledger-artifact-definition/v1","id":"example/w5-nested","owner":"example",
    \\"requires":{"abi":"ledger-artifact-abi/v1","operators":["compare-and-append","event-materialization","exact-object","sha256","export"]},
    \\"parameters":{},"inputs":{"submission":{"codec":"json","max_bytes":4096}},"canonicalization":{},
    \\"shape":{"documents":{"submission":{"object":"exact","fields":{"record":{"object":"exact","fields":{"nested":{"object":"exact","fields":{"a":{},"z":{}}}}}}}}},
    \\"constraints":{"laws":[]},"identity":{},"storage":{"kind":"event-log","slots":{"events":{"path":"example/w5.jsonl","kind":"event-log","codec":"jsonl","max_bytes":65536}}},
    \\"operations":{"capture":{"effects":[{"op":"compare-and-append","slot":"events","input":"submission","event":{
    \\"mode":"plain","body_input_field":"record","field_order":["event","digest","record"],"body_order":["nested"],
    \\"fields":[{"field":"event","literal":"cap"},{"field":"digest","derived":"digest"}],
    \\"derive":[{"name":"digest","op":"sha256","encoding":"hex","fragments":[{"input_json":"/record/nested"}],"max_bytes":4096}]}}]}},
    \\"projections":{"all":{"slot":"events","pipeline":[{"op":"export","path":"/record"}]}},
    \\"bounds":{"max_input_bytes":4096,"max_store_bytes":65536,"max_records":16,"max_output_bytes":4096,"max_diagnostics":8,"max_reducer_states":1}}
;

const w5_object_order_coverage_def =
    \\{"schema":"ledger-artifact-definition/v1","id":"example/w5-cov","owner":"example",
    \\"requires":{"abi":"ledger-artifact-abi/v1","operators":["compare-and-append","event-materialization","exact-object","export"]},
    \\"parameters":{},"inputs":{"submission":{"codec":"json","max_bytes":4096}},"canonicalization":{},
    \\"shape":{"documents":{"submission":{"object":"exact","fields":{"record":{}}}}},
    \\"constraints":{"laws":[]},"identity":{},"storage":{"kind":"event-log","slots":{"events":{"path":"example/w5c.jsonl","kind":"event-log","codec":"jsonl","max_bytes":65536}}},
    \\"operations":{"capture":{"effects":[{"op":"compare-and-append","slot":"events","input":"submission","event":{
    \\"mode":"plain","body_input_field":"record","field_order":["event","record"],
    \\"object_orders":[{"path":"/nested","fields":["a","b"]}],
    \\"fields":[{"field":"event","literal":"cap"}]}}]}},
    \\"projections":{"all":{"slot":"events","pipeline":[{"op":"export","path":"/record"}]}},
    \\"bounds":{"max_input_bytes":4096,"max_store_bytes":65536,"max_records":16,"max_output_bytes":4096,"max_diagnostics":8,"max_reducer_states":1}}
;

test "simulator W5: plain reconstruction preserves nested canonical order and object_orders" {
    const allocator = std.testing.allocator;
    var scope_storage = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    const scope = &scope_storage;
    try verifyW5NestedOrder(scope, allocator);
    try verifyW5ObjectOrderCoverage(scope, allocator);
}

fn verifyW5NestedOrder(scope: *storage_root.Scope, allocator: std.mem.Allocator) !void {
    var defs = std.testing.tmpDir(.{});
    defer defs.cleanup();
    var repo = std.testing.tmpDir(.{});
    defer repo.cleanup();
    const repo_root = try repo.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(repo_root);
    try defs.dir.writeFile(std.testing.io, .{
        .sub_path = "def.json",
        .data = w5_nested_order_def,
    });
    var bundle = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, "def.json");
    defer bundle.deinit(allocator);
    try archiveBundle(scope, allocator, repo_root, "def.json", &bundle);
    const unsorted_hex = try sha256HexAlloc(allocator, "{\"z\":1,\"a\":2}");
    defer allocator.free(unsorted_hex);
    const line = try std.fmt.allocPrint(
        allocator,
        "{{\"event\":\"cap\",\"digest\":\"{s}\",\"record\":{{\"nested\":{{\"z\":1,\"a\":2}}}}}}",
        .{unsorted_hex},
    );
    defer allocator.free(line);
    try writeSingleRecordStore(
        scope,
        allocator,
        repo_root,
        "example/w5.jsonl",
        &bundle,
        "capture",
        line,
    );
    var params = try emptyParams(allocator);
    defer params.deinit(allocator);
    var oracle_state: ?protocol.ReplayState = null;
    const oracle_err = oracleLineErr(
        allocator,
        &bundle,
        "capture",
        line,
        true,
        &oracle_state,
        &params,
    );
    const actual_err = try validateSlotErr(scope, allocator, repo_root, &bundle, &params, null);
    try expectSameError(
        .w5_plain_reconstruct_order_and_coverage,
        error.EventDerivedValueMismatch,
        oracle_err,
    );
    try expectSameError(.w5_plain_reconstruct_order_and_coverage, oracle_err, actual_err);
}

fn verifyW5ObjectOrderCoverage(scope: *storage_root.Scope, allocator: std.mem.Allocator) !void {
    var defs = std.testing.tmpDir(.{});
    defer defs.cleanup();
    var repo = std.testing.tmpDir(.{});
    defer repo.cleanup();
    const repo_root = try repo.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(repo_root);
    try defs.dir.writeFile(std.testing.io, .{
        .sub_path = "def.json",
        .data = w5_object_order_coverage_def,
    });
    var bundle = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, "def.json");
    defer bundle.deinit(allocator);
    try archiveBundle(scope, allocator, repo_root, "def.json", &bundle);
    const line = "{\"event\":\"cap\",\"record\":{\"nested\":{\"a\":1,\"b\":2,\"extra\":3}}}";
    try writeSingleRecordStore(
        scope,
        allocator,
        repo_root,
        "example/w5c.jsonl",
        &bundle,
        "capture",
        line,
    );
    var params = try emptyParams(allocator);
    defer params.deinit(allocator);
    var oracle_state: ?protocol.ReplayState = null;
    const oracle_err = oracleLineErr(
        allocator,
        &bundle,
        "capture",
        line,
        true,
        &oracle_state,
        &params,
    );
    const actual_err = try validateSlotErr(scope, allocator, repo_root, &bundle, &params, null);
    try expectSameError(
        .w5_plain_reconstruct_order_and_coverage,
        error.EventObjectFieldCoverageMismatch,
        oracle_err,
    );
    try expectSameError(.w5_plain_reconstruct_order_and_coverage, oracle_err, actual_err);
}

fn writeBatchPlainStore(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    repo_root: []const u8,
    bundle: *const CompiledBundle,
    count: usize,
) ![]u8 {
    var ev_out: std.Io.Writer.Allocating = .init(allocator);
    defer ev_out.deinit();
    var bind_out: std.Io.Writer.Allocating = .init(allocator);
    defer bind_out.deinit();
    const pad: [140]u8 = @splat('x');
    var prior_rev: ?[]u8 = null;
    defer if (prior_rev) |r| allocator.free(r);
    for (0..count) |idx| {
        const start = ev_out.written().len;
        const line = try std.fmt.allocPrint(
            allocator,
            "{{\"kind\":\"created\",\"value\":{{\"id\":\"k{d:0>3}_{s}\",\"revision\":{d}}}}}",
            .{ idx, pad, idx },
        );
        defer allocator.free(line);
        try ev_out.writer.writeAll(line);
        try ev_out.writer.writeByte('\n');
        const next_rev = try sha256DigestAlloc(allocator, ev_out.written());
        errdefer allocator.free(next_rev);
        const dig = try sha256DigestAlloc(allocator, line);
        defer allocator.free(dig);
        try appendBindingRow(&bind_out, .{
            .logical_path = "example/plain.jsonl",
            .definition_id = bundle.def.id,
            .definition_digest = bundle.closure.digestSlice(),
            .operation = "append",
            .input_digest = dig,
            .canonical_digest = dig,
            .rev_before = prior_rev,
            .rev_after = next_rev,
            .record_start = idx,
            .record_end = idx + 1,
            .extent_start = start,
            .extent_end = start + line.len,
        });
        if (prior_rev) |r| allocator.free(r);
        prior_rev = next_rev;
    }
    try writeStoreFiles(
        scope,
        allocator,
        repo_root,
        "example/plain.jsonl",
        ev_out.written(),
        bind_out.written(),
    );
    return ev_out.toOwnedSlice();
}

test "simulator W6: parallel replay synchronizes backing calls on non-thread-safe allocator" {
    const allocator = std.testing.allocator;
    var scope_storage = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    const scope = &scope_storage;
    var defs = std.testing.tmpDir(.{});
    defer defs.cleanup();
    var repo = std.testing.tmpDir(.{});
    defer repo.cleanup();
    const repo_root = try repo.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(repo_root);
    const src = try replacePlainVersionAlloc(allocator, 4096, 256);
    defer allocator.free(src);
    try defs.dir.writeFile(std.testing.io, .{ .sub_path = "def.json", .data = src });
    var bundle = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, "def.json");
    defer bundle.deinit(allocator);
    try archiveBundle(scope, allocator, repo_root, "def.json", &bundle);
    const ev_bytes = try writeBatchPlainStore(scope, allocator, repo_root, &bundle, 96);
    defer allocator.free(ev_bytes);
    var params = try emptyParams(allocator);
    defer params.deinit(allocator);
    {
        var resolved = try storage.resolve(allocator, &bundle.store, &params);
        defer resolved.deinit(allocator);
        var snap = try custody.readReplaySlotOrMissing(
            scope,
            allocator,
            repo_root,
            bundle.def.id,
            resolved.slotSlice()[0],
        );
        defer snap.deinit(allocator);
        var guard = SingleThreadGuardAllocator.init(std.testing.io, allocator);
        var stats = try replay.validateReplaySlot(
            scope,
            guard.allocator(),
            repo_root,
            bundle.def.id,
            resolved.slotSlice()[0],
            &snap,
            &params,
            bundle.def.bounds.max_records,
            true,
        );
        defer stats.deinit(guard.allocator());
        try expectLaw(.w6_parallel_allocator_safety, stats.records_validated == 96);
        try expectLaw(.w6_parallel_allocator_safety, !guard.concurrent_detected.load(.acquire));
    }
    try verifyW6ExistingBinding(scope, allocator, repo_root, &bundle, &params, ev_bytes);
}

fn verifyW6ExistingBinding(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    repo_root: []const u8,
    bundle: *const CompiledBundle,
    params: *const definition_core.parameters.Bindings,
    ev_bytes: []const u8,
) !void {
    const rev = try sha256DigestAlloc(allocator, ev_bytes);
    defer allocator.free(rev);
    var bind_out: std.Io.Writer.Allocating = .init(allocator);
    defer bind_out.deinit();
    try appendBindingRow(&bind_out, .{
        .binding_kind = "existing-store-binding",
        .logical_path = "example/plain.jsonl",
        .definition_id = bundle.def.id,
        .definition_digest = bundle.closure.digestSlice(),
        .operation = "bind-existing",
        .input_digest = rev,
        .canonical_digest = rev,
        .rev_before = null,
        .rev_after = rev,
        .record_start = 0,
        .record_end = 96,
        .extent_start = 0,
        .extent_end = ev_bytes.len,
    });
    try writeStoreFiles(
        scope,
        allocator,
        repo_root,
        "example/plain.jsonl",
        ev_bytes,
        bind_out.written(),
    );
    var resolved = try storage.resolve(allocator, &bundle.store, params);
    defer resolved.deinit(allocator);
    var snap = try custody.readReplaySlotOrMissing(
        scope,
        allocator,
        repo_root,
        bundle.def.id,
        resolved.slotSlice()[0],
    );
    defer snap.deinit(allocator);
    var guard = SingleThreadGuardAllocator.init(std.testing.io, allocator);
    var stats = try replay.validateReplaySlot(
        scope,
        guard.allocator(),
        repo_root,
        bundle.def.id,
        resolved.slotSlice()[0],
        &snap,
        params,
        bundle.def.bounds.max_records,
        true,
    );
    defer stats.deinit(guard.allocator());
    try expectLaw(.w6_parallel_allocator_safety, stats.records_validated == 96);
    try expectLaw(.w6_parallel_allocator_safety, !guard.concurrent_detected.load(.acquire));
}

const w7_child_def =
    \\{"schema":"ledger-artifact-definition/v1","id":"example/w7-child","owner":"example",
    \\"requires":{"abi":"ledger-artifact-abi/v1","operators":["exact-object"]},
    \\"parameters":{},"inputs":{"doc":{"codec":"json","max_bytes":4096}},"canonicalization":{},
    \\"shape":{"documents":{"doc":{"object":"exact","fields":{"ok":{}}}}},
    \\"constraints":{"laws":[]},"identity":{},"storage":{"kind":"pure"},
    \\"operations":{},"projections":{},
    \\"bounds":{"max_input_bytes":4096,"max_store_bytes":4096,"max_records":4,"max_output_bytes":4096,"max_diagnostics":8,"max_reducer_states":1}}
;

const w7_root_def =
    \\{"schema":"ledger-artifact-definition/v1","id":"example/w7-root","owner":"example",
    \\"requires":{"abi":"ledger-artifact-abi/v1","operators":["compare-and-append","definition-ref","exact-object","export"]},
    \\"imports":[{"id":"example/w7-child","path":"child.json"}],
    \\"parameters":{},"inputs":{"event":{"codec":"json","max_bytes":4096}},"canonicalization":{},
    \\"shape":{"documents":{"event":{"object":"exact","fields":{"ok":{}}}}},
    \\"constraints":{"laws":[]},"identity":{},"storage":{"kind":"event-log","slots":{"events":{"path":"example/w7.jsonl","kind":"event-log","codec":"jsonl","max_bytes":65536}}},
    \\"operations":{"append":{"effects":[{"op":"compare-and-append","slot":"events","input":"event"}]}},
    \\"projections":{"all":{"slot":"events","pipeline":[{"op":"export","path":"/ok"}]}},
    \\"bounds":{"max_input_bytes":4096,"max_store_bytes":65536,"max_records":16,"max_output_bytes":4096,"max_diagnostics":8,"max_reducer_states":1}}
;

test "simulator W7: PlanCache refuses borrowing imported sub-plan sharing closure_digest" {
    const allocator = std.testing.allocator;
    var scope_storage = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    const scope = &scope_storage;
    var defs = std.testing.tmpDir(.{});
    defer defs.cleanup();
    var repo = std.testing.tmpDir(.{});
    defer repo.cleanup();
    const repo_root = try repo.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(repo_root);
    try defs.dir.writeFile(std.testing.io, .{ .sub_path = "child.json", .data = w7_child_def });
    try defs.dir.writeFile(std.testing.io, .{ .sub_path = "root.json", .data = w7_root_def });
    var bundle = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, "root.json");
    defer bundle.deinit(allocator);
    try expectLaw(.w7_plancache_multifile_entry_path, bundle.closure.files.len == 2);
    try expectLaw(.w7_plancache_multifile_entry_path, bundle.def.imports.len == 1);
    try archiveBundle(scope, allocator, repo_root, "root.json", &bundle);
    try writeSingleRecordStore(
        scope,
        allocator,
        repo_root,
        "example/w7.jsonl",
        &bundle,
        "append",
        "{\"ok\":true}",
    );
    var params = try emptyParams(allocator);
    defer params.deinit(allocator);
    const unborrowed_err = try validateSlotErr(scope, allocator, repo_root, &bundle, &params, null);
    try expectSameError(.w7_plancache_multifile_entry_path, null, unborrowed_err);
    const root_borrowed_err = try validateSlotErr(scope, allocator, repo_root, &bundle, &params, .{
        .definition_plan = &bundle.def,
        .storage_plan = &bundle.store,
        .protocol_plan = bundle.protoPtr(),
    });
    try expectSameError(.w7_plancache_multifile_entry_path, unborrowed_err, root_borrowed_err);
    const child_borrowed_err = try validateSlotErr(scope, allocator, repo_root, &bundle, &params, .{
        .definition_plan = &bundle.def.imports[0],
    });
    try expectSameError(.w7_plancache_multifile_entry_path, unborrowed_err, child_borrowed_err);
}

fn writeCorruptTailStore(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    repo_root: []const u8,
    bundle: *const CompiledBundle,
    bad_line: []const u8,
) !void {
    const ev_bytes = try std.fmt.allocPrint(allocator, "{s}\nunterminated_tail", .{bad_line});
    defer allocator.free(ev_bytes);
    const first_block = try std.fmt.allocPrint(allocator, "{s}\n", .{bad_line});
    defer allocator.free(first_block);
    const rev1 = try sha256DigestAlloc(allocator, first_block);
    defer allocator.free(rev1);
    const rev2 = try sha256DigestAlloc(allocator, ev_bytes);
    defer allocator.free(rev2);
    const d0 = try sha256DigestAlloc(allocator, bad_line);
    defer allocator.free(d0);
    const d1 = try sha256DigestAlloc(allocator, "unterminated_tail");
    defer allocator.free(d1);
    var bind: std.Io.Writer.Allocating = .init(allocator);
    defer bind.deinit();
    try appendBindingRow(&bind, .{
        .logical_path = "example/plain.jsonl",
        .definition_id = bundle.def.id,
        .definition_digest = bundle.closure.digestSlice(),
        .operation = "append",
        .input_digest = d0,
        .canonical_digest = d0,
        .rev_before = null,
        .rev_after = rev1,
        .record_start = 0,
        .record_end = 1,
        .extent_start = 0,
        .extent_end = bad_line.len,
    });
    try appendBindingRow(&bind, .{
        .logical_path = "example/plain.jsonl",
        .definition_id = bundle.def.id,
        .definition_digest = bundle.closure.digestSlice(),
        .operation = "append",
        .input_digest = d1,
        .canonical_digest = d1,
        .rev_before = rev1,
        .rev_after = rev2,
        .record_start = 1,
        .record_end = 2,
        .extent_start = first_block.len,
        .extent_end = ev_bytes.len,
    });
    try writeStoreFiles(
        scope,
        allocator,
        repo_root,
        "example/plain.jsonl",
        ev_bytes,
        bind.written(),
    );
}

test "simulator W8: queued record error precedes trailing scan and observeRaw errors" {
    const allocator = std.testing.allocator;
    var scope_storage = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    const scope = &scope_storage;
    try verifyW8ScanTailPrecedence(scope, allocator);
    try verifyW8ObserveRawPrecedence(scope, allocator);
}

fn verifyW8ScanTailPrecedence(scope: *storage_root.Scope, allocator: std.mem.Allocator) !void {
    var defs = std.testing.tmpDir(.{});
    defer defs.cleanup();
    var repo = std.testing.tmpDir(.{});
    defer repo.cleanup();
    const repo_root = try repo.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(repo_root);
    try defs.dir.writeFile(std.testing.io, .{
        .sub_path = "def.json",
        .data = @embedFile("fixtures/plain-event-definition.json"),
    });
    var bundle = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, "def.json");
    defer bundle.deinit(allocator);
    try archiveBundle(scope, allocator, repo_root, "def.json", &bundle);
    const bad_line = "{\"extra\":1}";
    try writeCorruptTailStore(scope, allocator, repo_root, &bundle, bad_line);
    var params = try emptyParams(allocator);
    defer params.deinit(allocator);
    var oracle_state: ?protocol.ReplayState = null;
    const oracle_err = oracleLineErr(
        allocator,
        &bundle,
        "append",
        bad_line,
        true,
        &oracle_state,
        &params,
    );
    const actual_err = try validateSlotErr(scope, allocator, repo_root, &bundle, &params, null);
    try expectSameError(
        .w8_scan_and_observeraw_flush_precedence,
        error.HistoricalArtifactInvalid,
        oracle_err,
    );
    try expectSameError(.w8_scan_and_observeraw_flush_precedence, oracle_err, actual_err);
}

fn buildChunkSpanningBadPrefixStore(
    allocator: std.mem.Allocator,
    bad_line: []const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try out.writer.writeAll(bad_line);
    try out.writer.writeByte('\n');
    const pad: [3400]u8 = @splat('a');
    for (1..22) |idx| {
        try out.writer.print(
            "{{\"kind\":\"created\",\"value\":{{\"id\":\"k{d:0>2}_{s}\",\"revision\":{d}}}}}\n",
            .{ idx, pad, idx },
        );
    }
    return out.toOwnedSlice();
}

fn writeBadPrefixExistingStore(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    repo_root: []const u8,
    bundle: *const CompiledBundle,
    bad_line: []const u8,
) !void {
    const ev_bytes = try buildChunkSpanningBadPrefixStore(allocator, bad_line);
    defer allocator.free(ev_bytes);
    const rev = try sha256DigestAlloc(allocator, ev_bytes);
    defer allocator.free(rev);
    const wrong_dig = "sha256:0000000000000000000000000000000000000000000000000000000000000000";
    var bind: std.Io.Writer.Allocating = .init(allocator);
    defer bind.deinit();
    try appendBindingRow(&bind, .{
        .binding_kind = "existing-store-binding",
        .logical_path = "example/plain.jsonl",
        .definition_id = bundle.def.id,
        .definition_digest = bundle.closure.digestSlice(),
        .operation = "bind-existing",
        .input_digest = wrong_dig,
        .canonical_digest = wrong_dig,
        .rev_before = null,
        .rev_after = rev,
        .record_start = 0,
        .record_end = 22,
        .extent_start = 0,
        .extent_end = ev_bytes.len,
    });
    try writeStoreFiles(
        scope,
        allocator,
        repo_root,
        "example/plain.jsonl",
        ev_bytes,
        bind.written(),
    );
}

fn verifyW8ObserveRawPrecedence(scope: *storage_root.Scope, allocator: std.mem.Allocator) !void {
    var defs = std.testing.tmpDir(.{});
    defer defs.cleanup();
    var repo = std.testing.tmpDir(.{});
    defer repo.cleanup();
    const repo_root = try repo.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(repo_root);
    const base_src = try replacePlainVersionAlloc(allocator, 4096, 64);
    defer allocator.free(base_src);
    const big_src = try std.mem.replaceOwned(u8, allocator, base_src, "65536", "262144");
    defer allocator.free(big_src);
    try defs.dir.writeFile(std.testing.io, .{ .sub_path = "def.json", .data = big_src });
    var bundle = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, "def.json");
    defer bundle.deinit(allocator);
    try archiveBundle(scope, allocator, repo_root, "def.json", &bundle);
    const bad_line = "{\"extra\":1}";
    try writeBadPrefixExistingStore(scope, allocator, repo_root, &bundle, bad_line);
    var params = try emptyParams(allocator);
    defer params.deinit(allocator);
    var oracle_state: ?protocol.ReplayState = null;
    const oracle_err = oracleLineErr(
        allocator,
        &bundle,
        "bind-existing",
        bad_line,
        false,
        &oracle_state,
        &params,
    );
    const actual_err = try validateSlotErr(scope, allocator, repo_root, &bundle, &params, null);
    try expectSameError(
        .w8_scan_and_observeraw_flush_precedence,
        error.HistoricalArtifactInvalid,
        oracle_err,
    );
    try expectSameError(.w8_scan_and_observeraw_flush_precedence, oracle_err, actual_err);
}

const SeededGenFrame = struct {
    is_object: bool,
    len: usize,
    index: usize = 0,
};

fn generateSeededJson(
    rng: std.Random,
    out: *std.Io.Writer.Allocating,
) !void {
    var stack: [4]SeededGenFrame = undefined;
    var depth: usize = 0;
    try emitSeededValue(rng, out, &stack, &depth);
    while (depth > 0) {
        const frame = &stack[depth - 1];
        if (frame.index == frame.len) {
            try out.writer.writeByte(if (frame.is_object) '}' else ']');
            depth -= 1;
            continue;
        }
        if (frame.index != 0) try out.writer.writeByte(',');
        if (frame.is_object) {
            const key_idx = frame.len - 1 - frame.index;
            try out.writer.print("\"k{d:0>2}\":", .{key_idx});
        }
        frame.index += 1;
        try emitSeededValue(rng, out, &stack, &depth);
    }
}

fn emitSeededValue(
    rng: std.Random,
    out: *std.Io.Writer.Allocating,
    stack: *[4]SeededGenFrame,
    depth: *usize,
) !void {
    const choice: u8 = if (depth.* >= stack.len)
        rng.uintLessThan(u8, 6)
    else
        rng.uintLessThan(u8, 8);
    switch (choice) {
        0 => try out.writer.writeAll("null"),
        1 => try out.writer.writeAll(if (rng.boolean()) "true" else "false"),
        2 => try emitSeededNumber(rng, out),
        3, 4, 5 => try emitSeededString(rng, out),
        6 => {
            try out.writer.writeByte('[');
            stack[depth.*] = .{ .is_object = false, .len = rng.uintLessThan(usize, 4) };
            depth.* += 1;
        },
        else => {
            try out.writer.writeByte('{');
            stack[depth.*] = .{ .is_object = true, .len = rng.uintLessThan(usize, 20) };
            depth.* += 1;
        },
    }
}

fn emitSeededNumber(rng: std.Random, out: *std.Io.Writer.Allocating) !void {
    const edge = [_][]const u8{
        "0",
        "-0",
        "1.0",
        "1e-6",
        "1e20",
        "0.85",
        "-9223372036854775808",
        "9223372036854775807",
        "9223372036854775808",
    };
    if (rng.uintLessThan(u8, 3) == 0) {
        try out.writer.writeAll(edge[rng.uintLessThan(usize, edge.len)]);
    } else {
        try out.writer.print("{d}", .{rng.intRangeAtMost(i64, -1_000_000, 1_000_000)});
    }
}

fn emitSeededString(rng: std.Random, out: *std.Io.Writer.Allocating) !void {
    const samples = [_][]const u8{
        "\"\"",
        "\"plain_ascii_longer_than_sixteen_bytes_simd\"",
        "\"esc\\n\\t\\\"\\\\\\u0001\\u0041\"",
        "\"surrogate\\uD83D\\uDE00tail\"",
        "\"utf8 caf\xc3\xa9 \xf0\x9f\x98\x80 end\"",
    };
    try out.writer.writeAll(samples[rng.uintLessThan(usize, samples.len)]);
}

test "simulator W9: seeded fast_json and canonical parity sweep across 64 seeds" {
    const allocator = std.testing.allocator;
    for (1..65) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        var buf: std.Io.Writer.Allocating = .init(allocator);
        defer buf.deinit();
        try generateSeededJson(prng.random(), &buf);
        const input = buf.written();
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const fast_val = try fast_json.parseValueLeaky(
            arena.allocator(),
            input,
            .{ .parse_numbers = false },
        );
        var std_val = try std.json.parseFromSlice(
            std.json.Value,
            allocator,
            input,
            .{ .duplicate_field_behavior = .@"error", .parse_numbers = false },
        );
        defer std_val.deinit();
        const expected = try definition_core.canonical_json.canonicalJsonAlloc(
            allocator,
            std_val.value,
        );
        defer allocator.free(expected);
        var fast_out: std.Io.Writer.Allocating = .init(allocator);
        defer fast_out.deinit();
        try fast_json.writeCanonicalJsonFast(arena.allocator(), &fast_out.writer, fast_val);
        const eq = std.mem.eql(u8, expected, fast_out.written());
        try expectLaw(.w9_fast_json_canonical_parity, eq);
        var cmp_buf: [256]u8 = undefined;
        var cmp = fast_json.ComparingWriter.init(expected, &cmp_buf);
        try fast_json.writeCanonicalJsonFast(arena.allocator(), &cmp.writer, fast_val);
        try expectLaw(.w9_fast_json_canonical_parity, try cmp.matches());
    }
}

test "simulator W10: seeded sweep exercises all event kinds against sequential oracle" {
    const allocator = std.testing.allocator;
    var scope_storage = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    const scope = &scope_storage;
    var flags: EventKindFlags = .{};
    for (1..17) |seed| {
        try runSeededStoreRound(scope, allocator, seed, &flags);
    }
    try expectLaw(.w10_seeded_replay_projection_parity, flags.raw_valid);
    try expectLaw(.w10_seeded_replay_projection_parity, flags.raw_invalid);
    try expectLaw(.w10_seeded_replay_projection_parity, flags.raw_noncanonical);
    try expectLaw(.w10_seeded_replay_projection_parity, flags.plain_valid);
    try expectLaw(.w10_seeded_replay_projection_parity, flags.plain_invalid);
    try expectLaw(.w10_seeded_replay_projection_parity, flags.plain_noncanonical);
    try expectLaw(.w10_seeded_replay_projection_parity, flags.plain_derived_mismatch);
    try expectLaw(.w10_seeded_replay_projection_parity, flags.plain_nested_unsorted);
    try expectLaw(.w10_seeded_replay_projection_parity, flags.multi_version);
    try expectLaw(.w10_seeded_replay_projection_parity, flags.parallel_batch);
    try expectLaw(.w10_seeded_replay_projection_parity, flags.projection_topk);
    try expectLaw(.w10_seeded_replay_projection_parity, flags.projection_relevance);
}

fn runSeededStoreRound(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    seed: u64,
    flags: *EventKindFlags,
) !void {
    const mode = seed % 4;
    if (mode == 0) {
        try runSeededRawRound(scope, allocator, seed, flags);
    } else if (mode == 1) {
        try runSeededPlainRound(scope, allocator, seed, flags);
    } else if (mode == 2) {
        try runSeededRelevanceRound(scope, allocator, flags);
    } else {
        try runSeededFaultRound(scope, allocator, seed, flags);
    }
}

fn runSeededRawRound(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    seed: u64,
    flags: *EventKindFlags,
) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    var defs = std.testing.tmpDir(.{});
    defer defs.cleanup();
    var repo = std.testing.tmpDir(.{});
    defer repo.cleanup();
    const repo_root = try repo.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(repo_root);
    const v1_src = try replacePlainVersionAlloc(allocator, 4096, 128);
    defer allocator.free(v1_src);
    const v2_src = try replacePlainVersionAlloc(allocator, 4097, 128);
    defer allocator.free(v2_src);
    try defs.dir.writeFile(std.testing.io, .{ .sub_path = "v1.json", .data = v1_src });
    try defs.dir.writeFile(std.testing.io, .{ .sub_path = "v2.json", .data = v2_src });
    var b1 = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, "v1.json");
    defer b1.deinit(allocator);
    var b2 = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, "v2.json");
    defer b2.deinit(allocator);
    try archiveBundle(scope, allocator, repo_root, "v1.json", &b1);
    try archiveBundle(scope, allocator, repo_root, "v2.json", &b2);
    try verifySeededRawStore(scope, allocator, prng.random(), repo_root, &b1, &b2, 70);
    flags.raw_valid = true;
    flags.multi_version = true;
    flags.parallel_batch = true;
    flags.projection_topk = true;
}

fn appendSeededRawRecord(
    allocator: std.mem.Allocator,
    rng: std.Random,
    bundle: *const CompiledBundle,
    i: usize,
    pad: []const u8,
    ev_out: *std.Io.Writer.Allocating,
    bind_out: *std.Io.Writer.Allocating,
    prior_rev: *?[]u8,
    oracle_state: *?protocol.ReplayState,
    params: *const definition_core.parameters.Bindings,
) !void {
    const start = ev_out.written().len;
    const rev_num = rng.intRangeAtMost(u32, 1, 999);
    const line = try std.fmt.allocPrint(
        allocator,
        "{{\"kind\":\"created\",\"value\":{{\"id\":\"k{d:0>3}_{s}\",\"revision\":{d}}}}}",
        .{ i, pad, rev_num },
    );
    defer allocator.free(line);
    try replayWithOraclePlainLine(
        allocator,
        bundle,
        "append",
        "events",
        line,
        true,
        oracle_state,
        params,
    );
    try ev_out.writer.writeAll(line);
    try ev_out.writer.writeByte('\n');
    const next_rev = try sha256DigestAlloc(allocator, ev_out.written());
    errdefer allocator.free(next_rev);
    const dig = try sha256DigestAlloc(allocator, line);
    defer allocator.free(dig);
    try appendBindingRow(bind_out, .{
        .logical_path = "example/plain.jsonl",
        .definition_id = bundle.def.id,
        .definition_digest = bundle.closure.digestSlice(),
        .operation = "append",
        .input_digest = dig,
        .canonical_digest = dig,
        .rev_before = prior_rev.*,
        .rev_after = next_rev,
        .record_start = i,
        .record_end = i + 1,
        .extent_start = start,
        .extent_end = start + line.len,
    });
    if (prior_rev.*) |r| allocator.free(r);
    prior_rev.* = next_rev;
}

fn verifySeededRawStore(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    rng: std.Random,
    repo_root: []const u8,
    b1: *const CompiledBundle,
    b2: *const CompiledBundle,
    count: usize,
) !void {
    var ev_out: std.Io.Writer.Allocating = .init(allocator);
    defer ev_out.deinit();
    var bind_out: std.Io.Writer.Allocating = .init(allocator);
    defer bind_out.deinit();
    var prior_rev: ?[]u8 = null;
    defer if (prior_rev) |r| allocator.free(r);
    var params = try emptyParams(allocator);
    defer params.deinit(allocator);
    var oracle_state: ?protocol.ReplayState = null;
    defer if (oracle_state) |*s| s.deinit(allocator);
    const pad: [130]u8 = @splat('p');
    for (0..count) |i| {
        const bundle = if (i < count / 2) b1 else b2;
        try appendSeededRawRecord(
            allocator,
            rng,
            bundle,
            i,
            &pad,
            &ev_out,
            &bind_out,
            &prior_rev,
            &oracle_state,
            &params,
        );
    }
    try writeStoreFiles(
        scope,
        allocator,
        repo_root,
        "example/plain.jsonl",
        ev_out.written(),
        bind_out.written(),
    );
    var proj_res = try projection.execute(
        scope,
        allocator,
        &b2.def,
        &b2.store,
        b2.protoPtr(),
        &b2.proj,
        "last",
        repo_root,
        &params,
    );
    defer proj_res.deinit(allocator);
    try expectLaw(.w10_seeded_replay_projection_parity, proj_res.stats.records_scanned == count);
    try expectLaw(.w10_seeded_replay_projection_parity, oracle_state.?.records == count);
}

fn runSeededPlainRound(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    seed: u64,
    flags: *EventKindFlags,
) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();
    var defs = std.testing.tmpDir(.{});
    defer defs.cleanup();
    var repo = std.testing.tmpDir(.{});
    defer repo.cleanup();
    const repo_root = try repo.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(repo_root);
    try defs.dir.writeFile(std.testing.io, .{
        .sub_path = "def.json",
        .data = w5_nested_order_def,
    });
    var bundle = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, "def.json");
    defer bundle.deinit(allocator);
    try archiveBundle(scope, allocator, repo_root, "def.json", &bundle);
    const a_val = rng.intRangeAtMost(u32, 1, 99);
    const z_val = rng.intRangeAtMost(u32, 1, 99);
    const canon = try std.fmt.allocPrint(allocator, "{{\"a\":{d},\"z\":{d}}}", .{ a_val, z_val });
    defer allocator.free(canon);
    const hex = try sha256HexAlloc(allocator, canon);
    defer allocator.free(hex);
    const line = try std.fmt.allocPrint(
        allocator,
        "{{\"event\":\"cap\",\"digest\":\"{s}\"," ++
            "\"record\":{{\"nested\":{{\"z\":{d},\"a\":{d}}}}}}}",
        .{ hex, z_val, a_val },
    );
    defer allocator.free(line);
    try assertPlainLineParity(
        scope,
        allocator,
        repo_root,
        &bundle,
        "example/w5.jsonl",
        "capture",
        line,
        null,
    );
    flags.plain_valid = true;
    flags.plain_nested_unsorted = true;
}

fn assertPlainLineParity(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    repo_root: []const u8,
    bundle: *const CompiledBundle,
    slot_rel: []const u8,
    op_name: []const u8,
    line: []const u8,
    expected_err: ?anyerror,
) !void {
    try writeSingleRecordStore(scope, allocator, repo_root, slot_rel, bundle, op_name, line);
    var params = try emptyParams(allocator);
    defer params.deinit(allocator);
    var oracle_state: ?protocol.ReplayState = null;
    defer if (oracle_state) |*s| s.deinit(allocator);
    const oracle_err = oracleLineErr(
        allocator,
        bundle,
        op_name,
        line,
        true,
        &oracle_state,
        &params,
    );
    const actual_err = try validateSlotErr(scope, allocator, repo_root, bundle, &params, null);
    try expectSameError(.w10_seeded_replay_projection_parity, expected_err, oracle_err);
    try expectSameError(.w10_seeded_replay_projection_parity, oracle_err, actual_err);
}

fn runSeededRelevanceRound(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    flags: *EventKindFlags,
) !void {
    var defs = std.testing.tmpDir(.{});
    defer defs.cleanup();
    var repo = std.testing.tmpDir(.{});
    defer repo.cleanup();
    const repo_root = try repo.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(repo_root);
    try defs.dir.writeFile(std.testing.io, .{
        .sub_path = "def.json",
        .data = observer_precedence_def,
    });
    var bundle = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, "def.json");
    defer bundle.deinit(allocator);
    try archiveBundle(scope, allocator, repo_root, "def.json", &bundle);
    const l0 =
        "{\"id\":\"k1\",\"kind\":\"created\"," ++
        "\"text\":\"alpha beta\",\"ts\":\"2026-05-01T00:00:00Z\"}";
    const l1 =
        "{\"id\":\"k2\",\"kind\":\"created\"," ++
        "\"text\":\"gamma delta\",\"ts\":\"2026-05-02T00:00:00Z\"}";
    try writeTwoRecordStore(
        scope,
        allocator,
        repo_root,
        "example/obs.jsonl",
        bundle.def.id,
        bundle.closure.digestSlice(),
        bundle.closure.digestSlice(),
        "append",
        "append",
        l0,
        l1,
    );
    var params = try definition_core.parameters.fromCanonicalJson(
        allocator,
        &bundle.def.parameter_declarations,
        "{\"now\":\"2026-06-01T00:00:00Z\",\"query\":\"alpha\"}",
    );
    defer params.deinit(allocator);
    var res = try projection.execute(
        scope,
        allocator,
        &bundle.def,
        &bundle.store,
        bundle.protoPtr(),
        &bundle.proj,
        "rank",
        repo_root,
        &params,
    );
    defer res.deinit(allocator);
    try expectLaw(.w10_seeded_replay_projection_parity, res.stats.records_emitted == 1);
    flags.projection_relevance = true;
}

fn runSeededFaultRound(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    seed: u64,
    flags: *EventKindFlags,
) !void {
    var defs = std.testing.tmpDir(.{});
    defer defs.cleanup();
    var repo = std.testing.tmpDir(.{});
    defer repo.cleanup();
    const repo_root = try repo.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(repo_root);
    try defs.dir.writeFile(std.testing.io, .{
        .sub_path = "raw.json",
        .data = @embedFile("fixtures/plain-event-definition.json"),
    });
    try defs.dir.writeFile(std.testing.io, .{
        .sub_path = "plain.json",
        .data = w5_nested_order_def,
    });
    var raw_b = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, "raw.json");
    defer raw_b.deinit(allocator);
    var plain_b = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, "plain.json");
    defer plain_b.deinit(allocator);
    try archiveBundle(scope, allocator, repo_root, "raw.json", &raw_b);
    try archiveBundle(scope, allocator, repo_root, "plain.json", &plain_b);
    try assertFaultKind(scope, allocator, repo_root, &raw_b, &plain_b, (seed / 4) % 4, flags);
}

fn assertFaultKind(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    repo_root: []const u8,
    raw_b: *const CompiledBundle,
    plain_b: *const CompiledBundle,
    kind: u64,
    flags: *EventKindFlags,
) !void {
    if (kind == 0) {
        try assertPlainLineParity(
            scope,
            allocator,
            repo_root,
            raw_b,
            "example/plain.jsonl",
            "append",
            "{\"bad\":1}",
            error.HistoricalArtifactInvalid,
        );
        flags.raw_invalid = true;
    } else if (kind == 1) {
        const line = "{\"value\":{\"id\":\"a\",\"revision\":1},\"kind\":\"created\"}";
        try assertPlainLineParity(
            scope,
            allocator,
            repo_root,
            raw_b,
            "example/plain.jsonl",
            "append",
            line,
            error.HistoricalArtifactNotCanonical,
        );
        flags.raw_noncanonical = true;
    } else if (kind == 2) {
        try assertPlainFaultPair(scope, allocator, repo_root, plain_b, flags);
    } else {
        const digest = try sha256HexAlloc(allocator, "{\"a\":1}");
        defer allocator.free(digest);
        const bad_plain = try std.fmt.allocPrint(
            allocator,
            "{{\"event\":\"cap\",\"digest\":\"{s}\",\"record\":{{\"nested\":{{\"a\":1}}}}}}",
            .{digest},
        );
        defer allocator.free(bad_plain);
        try assertPlainLineParity(
            scope,
            allocator,
            repo_root,
            plain_b,
            "example/w5.jsonl",
            "capture",
            bad_plain,
            error.HistoricalArtifactInvalid,
        );
        flags.plain_invalid = true;
    }
}

fn assertPlainFaultPair(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    repo_root: []const u8,
    plain_b: *const CompiledBundle,
    flags: *EventKindFlags,
) !void {
    const noncanon =
        "{\"record\":{\"nested\":{\"a\":1,\"z\":2}},\"event\":\"cap\",\"digest\":\"0\"}";
    try assertPlainLineParity(
        scope,
        allocator,
        repo_root,
        plain_b,
        "example/w5.jsonl",
        "capture",
        noncanon,
        error.HistoricalArtifactNotCanonical,
    );
    flags.plain_noncanonical = true;
    const mismatch =
        "{\"event\":\"cap\",\"digest\":\"bad\",\"record\":{\"nested\":{\"a\":1,\"z\":2}}}";
    try assertPlainLineParity(
        scope,
        allocator,
        repo_root,
        plain_b,
        "example/w5.jsonl",
        "capture",
        mismatch,
        error.EventDerivedValueMismatch,
    );
    flags.plain_derived_mismatch = true;
}

const w11_materialize_def =
    \\{"schema":"ledger-artifact-definition/v1","id":"example/w11-mat","owner":"example",
    \\"requires":{"abi":"ledger-artifact-abi/v1","operators":["exact-object"]},
    \\"parameters":{},"inputs":{"doc":{"codec":"json","max_bytes":4096}},"canonicalization":{},
    \\"shape":{"documents":{"doc":{"object":"exact","fields":{"n":{}}}}},
    \\"constraints":{"laws":[]},"identity":{},"storage":{"kind":"pure"},
    \\"operations":{},"projections":{},
    \\"bounds":{"max_input_bytes":4096,"max_store_bytes":4096,"max_records":4,"max_output_bytes":4096,"max_diagnostics":8,"max_reducer_states":1}}
;

test "simulator W11: materialization.materialize normalizes exact f64 floats outside i64" {
    const allocator = std.testing.allocator;
    var defs = std.testing.tmpDir(.{});
    defer defs.cleanup();
    try defs.dir.writeFile(std.testing.io, .{
        .sub_path = "def.json",
        .data = w11_materialize_def,
    });
    var closure = try definition_core.closure.loadFromDir(
        std.testing.io,
        allocator,
        &defs.dir,
        "def.json",
        .{},
    );
    defer closure.deinit(allocator);
    var def = try definition.compile(allocator, &closure, "def.json");
    defer def.deinit(allocator);
    var val = try validation.compile(allocator, &def);
    defer val.deinit(allocator);
    var mat = try materialization.compile(allocator, &def);
    defer mat.deinit(allocator);
    const docs = [_]validation.InputDocument{.{ .name = "doc", .bytes = "{\"n\":1e20}" }};
    var oracle_exec = try validation.execute(allocator, &val, &docs);
    defer oracle_exec.deinit();
    const expected = try definition_core.canonical_json.canonicalJsonAlloc(
        allocator,
        oracle_exec.inputJson(0).?,
    );
    defer allocator.free(expected);
    var result = try materialization.materialize(allocator, &def, &val, &mat, &docs);
    defer result.deinit(allocator);
    try expectLaw(.w11_materialize_number_normalization, result.canonical_content != null);
    try expectLaw(
        .w11_materialize_number_normalization,
        std.mem.eql(u8, "{\"n\":1e+20}", expected),
    );
    try expectLaw(
        .w11_materialize_number_normalization,
        std.mem.eql(u8, expected, result.canonical_content.?),
    );
}

const w12_raw_sci_def =
    \\{"schema":"ledger-artifact-definition/v1","id":"example/w12-raw","owner":"example",
    \\"requires":{"abi":"ledger-artifact-abi/v1","operators":["compare-and-append","exact-object","export"]},
    \\"parameters":{},"inputs":{"event":{"codec":"json","max_bytes":4096}},"canonicalization":{},
    \\"shape":{"documents":{"event":{"object":"exact","fields":{"n":{}}}}},
    \\"constraints":{"laws":[]},"identity":{},"storage":{"kind":"event-log","slots":{"events":{"path":"example/w12.jsonl","kind":"event-log","codec":"jsonl","max_bytes":65536}}},
    \\"operations":{"append":{"effects":[{"op":"compare-and-append","slot":"events","input":"event"}]}},
    \\"projections":{"all":{"slot":"events","pipeline":[{"op":"export","path":"/n"}]}},
    \\"bounds":{"max_input_bytes":4096,"max_store_bytes":65536,"max_records":16,"max_output_bytes":4096,"max_diagnostics":8,"max_reducer_states":1}}
;

test "simulator W12: raw JSON replay normalizes exact f64 floats before canonical check" {
    const allocator = std.testing.allocator;
    var scope_storage = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    const scope = &scope_storage;
    var defs = std.testing.tmpDir(.{});
    defer defs.cleanup();
    var repo = std.testing.tmpDir(.{});
    defer repo.cleanup();
    const repo_root = try repo.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(repo_root);
    try defs.dir.writeFile(std.testing.io, .{ .sub_path = "def.json", .data = w12_raw_sci_def });
    var bundle = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, "def.json");
    defer bundle.deinit(allocator);
    try archiveBundle(scope, allocator, repo_root, "def.json", &bundle);
    const line = "{\"n\":1e+20}";
    try writeSingleRecordStore(
        scope,
        allocator,
        repo_root,
        "example/w12.jsonl",
        &bundle,
        "append",
        line,
    );
    var params = try emptyParams(allocator);
    defer params.deinit(allocator);
    var oracle_state: ?protocol.ReplayState = null;
    const oracle_err = oracleLineErr(
        allocator,
        &bundle,
        "append",
        line,
        true,
        &oracle_state,
        &params,
    );
    const stream_err = try validateSlotErr(scope, allocator, repo_root, &bundle, &params, null);
    var resolved = try storage.resolve(allocator, &bundle.store, &params);
    defer resolved.deinit(allocator);
    var mat_snap = try custody.readSlotOrMissing(
        scope,
        allocator,
        repo_root,
        bundle.def.id,
        resolved.slotSlice()[0],
    );
    defer mat_snap.deinit(allocator);
    const mat_err: ?anyerror = if (replay.validateSlot(
        scope,
        allocator,
        repo_root,
        bundle.def.id,
        resolved.slotSlice()[0],
        &mat_snap,
        &params,
        bundle.def.bounds.max_records,
        false,
    )) |*s| blk: {
        var owned = s.*;
        owned.deinit(allocator);
        break :blk null;
    } else |err| err;
    try expectSameError(.w12_raw_replay_scientific_canonical, null, oracle_err);
    try expectSameError(.w12_raw_replay_scientific_canonical, oracle_err, stream_err);
    try expectSameError(.w12_raw_replay_scientific_canonical, oracle_err, mat_err);
}

const w13_tiny_float_def =
    \\{"schema":"ledger-artifact-definition/v1","id":"example/w13-tiny","owner":"example",
    \\"requires":{"abi":"ledger-artifact-abi/v1","operators":["bounded-number","compare-and-append","event-materialization","exact-object","export"]},
    \\"parameters":{},"inputs":{"submission":{"codec":"json","max_bytes":4096}},"canonicalization":{},
    \\"shape":{"documents":{"submission":{"object":"exact","fields":{"record":{"object":"exact","fields":{"score":{"number":{"min":0,"max":1}}}}}}}},
    \\"constraints":{"laws":[]},"identity":{},"storage":{"kind":"event-log","slots":{"events":{"path":"example/w13.jsonl","kind":"event-log","codec":"jsonl","max_bytes":65536}}},
    \\"operations":{"capture":{"effects":[{"op":"compare-and-append","slot":"events","input":"submission","event":{
    \\"mode":"plain","body_input_field":"record","field_order":["event","record"],
    \\"fields":[{"field":"event","literal":"cap"}]}}]}},
    \\"projections":{"all":{"slot":"events","pipeline":[{"op":"export","path":"/record"}]}},
    \\"bounds":{"max_input_bytes":4096,"max_store_bytes":65536,"max_records":16,"max_output_bytes":4096,"max_diagnostics":8,"max_reducer_states":1}}
;

test "simulator W13: plain replay preserves tiny scientific floats in numeric validation" {
    const allocator = std.testing.allocator;
    var scope_storage = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    const scope = &scope_storage;
    var defs = std.testing.tmpDir(.{});
    defer defs.cleanup();
    var repo = std.testing.tmpDir(.{});
    defer repo.cleanup();
    const repo_root = try repo.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(repo_root);
    try defs.dir.writeFile(std.testing.io, .{ .sub_path = "def.json", .data = w13_tiny_float_def });
    var bundle = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, "def.json");
    defer bundle.deinit(allocator);
    try archiveBundle(scope, allocator, repo_root, "def.json", &bundle);
    const line = "{\"event\":\"cap\",\"record\":{\"score\":1e-200}}";
    try writeSingleRecordStore(
        scope,
        allocator,
        repo_root,
        "example/w13.jsonl",
        &bundle,
        "capture",
        line,
    );
    var params = try emptyParams(allocator);
    defer params.deinit(allocator);
    var oracle_state: ?protocol.ReplayState = null;
    const oracle_err = oracleLineErr(
        allocator,
        &bundle,
        "capture",
        line,
        true,
        &oracle_state,
        &params,
    );
    const actual_err = try validateSlotErr(scope, allocator, repo_root, &bundle, &params, null);
    try expectSameError(.w13_plain_replay_tiny_scientific_float, null, oracle_err);
    try expectSameError(.w13_plain_replay_tiny_scientific_float, oracle_err, actual_err);
}

const w14_lit_prefix =
    \\{"schema":"ledger-artifact-definition/v1","id":"example/w14-lit","owner":"example",
    \\"requires":{"abi":"ledger-artifact-abi/v1","operators":["compare-and-append","event-materialization","exact-object","export"]},
    \\"parameters":{},"inputs":{"submission":{"codec":"json","max_bytes":550}},"canonicalization":{},
    \\"shape":{"documents":{"submission":{"object":"exact","fields":{"record":{"object":"exact","fields":{"tag":{}}}}}}},
    \\"constraints":{"laws":[]},"identity":{},"storage":{"kind":"event-log","slots":{"events":{"path":"example/w14.jsonl","kind":"event-log","codec":"jsonl","max_bytes":65536}}},
    \\"operations":{"capture":{"effects":[{"op":"compare-and-append","slot":"events","input":"submission","event":{
    \\"mode":"plain","body_input_field":"record","escape_non_ascii":true,"field_order":["event","record"],"body_order":["tag"],
    \\"fields":[{"field":"event","literal":"cap"}],
    \\"body_fields":[{"field":"tag","literal_mapping":{"request":"
;

const w14_lit_suffix =
    \\","stored":"x"}}]}}]}},
    \\"projections":{"all":{"slot":"events","pipeline":[{"op":"export","path":"/record"}]}},
    \\"bounds":{"max_input_bytes":550,"max_store_bytes":65536,"max_records":16,"max_output_bytes":4096,"max_diagnostics":8,"max_reducer_states":1}}
;

fn buildW14LiteralMappingDefAlloc(allocator: std.mem.Allocator) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try out.writer.writeAll(w14_lit_prefix);
    for (0..100) |_| try out.writer.writeAll("\xc3\xa9");
    try out.writer.writeAll(w14_lit_suffix);
    return out.toOwnedSlice();
}

test "simulator W14: plainFastReconstructSafe bounds escape_non_ascii literal_mapping expansion" {
    const allocator = std.testing.allocator;
    var scope_storage = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    const scope = &scope_storage;
    var defs = std.testing.tmpDir(.{});
    defer defs.cleanup();
    var repo = std.testing.tmpDir(.{});
    defer repo.cleanup();
    const repo_root = try repo.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(repo_root);
    const def_src = try buildW14LiteralMappingDefAlloc(allocator);
    defer allocator.free(def_src);
    try defs.dir.writeFile(std.testing.io, .{ .sub_path = "def.json", .data = def_src });
    var bundle = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, "def.json");
    defer bundle.deinit(allocator);
    try archiveBundle(scope, allocator, repo_root, "def.json", &bundle);
    const line = "{\"event\":\"cap\",\"record\":{\"tag\":\"x\"}}";
    try writeSingleRecordStore(
        scope,
        allocator,
        repo_root,
        "example/w14.jsonl",
        &bundle,
        "capture",
        line,
    );
    var params = try emptyParams(allocator);
    defer params.deinit(allocator);
    var oracle_state: ?protocol.ReplayState = null;
    const oracle_err = oracleLineErr(
        allocator,
        &bundle,
        "capture",
        line,
        true,
        &oracle_state,
        &params,
    );
    const actual_err = try validateSlotErr(scope, allocator, repo_root, &bundle, &params, null);
    try expectSameError(
        .w14_literal_mapping_escape_bound,
        error.HistoricalArtifactInvalid,
        oracle_err,
    );
    try expectSameError(.w14_literal_mapping_escape_bound, oracle_err, actual_err);
}

const w15_depth32_def =
    \\{"schema":"ledger-artifact-definition/v1","id":"example/w15-depth","owner":"example",
    \\"requires":{"abi":"ledger-artifact-abi/v1","operators":["compare-and-append","event-materialization","exact-object","export"]},
    \\"parameters":{},"inputs":{"submission":{"codec":"json","max_bytes":4096}},"canonicalization":{},
    \\"shape":{"documents":{"submission":{"object":"exact","fields":{"record":{}}}}},
    \\"constraints":{"laws":[]},"identity":{},"storage":{"kind":"event-log","slots":{"events":{"path":"example/w15.jsonl","kind":"event-log","codec":"jsonl","max_bytes":65536}}},
    \\"operations":{"capture":{"effects":[{"op":"compare-and-append","slot":"events","input":"submission","event":{
    \\"mode":"plain","body_input_field":"record","field_order":["event","record"],
    \\"fields":[{"field":"event","literal":"cap"}]}}]}},
    \\"projections":{"all":{"slot":"events","pipeline":[{"op":"export","path":"/record"}]}},
    \\"bounds":{"max_input_bytes":4096,"max_store_bytes":65536,"max_records":16,"max_output_bytes":4096,"max_diagnostics":8,"max_reducer_states":1}}
;

fn buildNestedObjectLineAlloc(allocator: std.mem.Allocator, depth: usize) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try out.writer.writeAll("{\"event\":\"cap\",\"record\":");
    for (0..depth) |_| try out.writer.writeAll("{\"a\":");
    try out.writer.writeByte('1');
    for (0..depth) |_| try out.writer.writeByte('}');
    try out.writer.writeByte('}');
    return out.toOwnedSlice();
}

test "simulator W15: plain body fast path enforces 32-level object depth check" {
    const allocator = std.testing.allocator;
    var scope_storage = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    const scope = &scope_storage;
    var defs = std.testing.tmpDir(.{});
    defer defs.cleanup();
    var repo = std.testing.tmpDir(.{});
    defer repo.cleanup();
    const repo_root = try repo.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(repo_root);
    try defs.dir.writeFile(std.testing.io, .{ .sub_path = "def.json", .data = w15_depth32_def });
    var bundle = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, "def.json");
    defer bundle.deinit(allocator);
    try archiveBundle(scope, allocator, repo_root, "def.json", &bundle);
    const line = try buildNestedObjectLineAlloc(allocator, 33);
    defer allocator.free(line);
    try writeSingleRecordStore(
        scope,
        allocator,
        repo_root,
        "example/w15.jsonl",
        &bundle,
        "capture",
        line,
    );
    var params = try emptyParams(allocator);
    defer params.deinit(allocator);
    var oracle_state: ?protocol.ReplayState = null;
    const oracle_err = oracleLineErr(
        allocator,
        &bundle,
        "capture",
        line,
        true,
        &oracle_state,
        &params,
    );
    const actual_err = try validateSlotErr(scope, allocator, repo_root, &bundle, &params, null);
    try expectSameError(
        .w15_plain_body_depth32_parity,
        error.EventObjectOrderDepthExceeded,
        oracle_err,
    );
    try expectSameError(.w15_plain_body_depth32_parity, oracle_err, actual_err);
}

const w16_literal_sci_def =
    \\{"schema":"ledger-artifact-definition/v1","id":"example/w16-lit-sci","owner":"example",
    \\"requires":{"abi":"ledger-artifact-abi/v1","operators":["bounded-number","compare-and-append","event-materialization","exact-object","export","sha256"]},
    \\"parameters":{},"inputs":{"submission":{"codec":"json","max_bytes":4096}},"canonicalization":{},
    \\"shape":{"documents":{"submission":{"object":"exact","fields":{"record":{"object":"exact","fields":{"rate":{"number":{"min":0,"max":1}}}}}}}},
    \\"constraints":{"laws":[]},"identity":{},"storage":{"kind":"event-log","slots":{"events":{"path":"example/w16.jsonl","kind":"event-log","codec":"jsonl","max_bytes":65536}}},
    \\"operations":{"capture":{"effects":[{"op":"compare-and-append","slot":"events","input":"submission","event":{
    \\"mode":"plain","body_input_field":"record","field_order":["event","digest","record"],"body_order":["rate"],
    \\"fields":[{"field":"event","literal":"cap"},{"field":"digest","derived":"digest"}],
    \\"body_fields":[{"field":"rate","literal_mapping":{"request":1e-7,"stored":"tiny"}}],
    \\"derive":[{"name":"digest","op":"sha256","encoding":"hex","fragments":[{"input_json":"/record/rate"}],"max_bytes":4096}]}}]}},
    \\"projections":{"all":{"slot":"events","pipeline":[{"op":"export","path":"/record"}]}},
    \\"bounds":{"max_input_bytes":4096,"max_store_bytes":65536,"max_records":16,"max_output_bytes":4096,"max_diagnostics":8,"max_reducer_states":1}}
;

const w16_literal_tiny_fallback_def =
    \\{"schema":"ledger-artifact-definition/v1","id":"example/w16-lit-tiny","owner":"example",
    \\"requires":{"abi":"ledger-artifact-abi/v1","operators":["bounded-number","compare-and-append","event-materialization","exact-object","export"]},
    \\"parameters":{},"inputs":{"submission":{"codec":"json","max_bytes":4096}},"canonicalization":{},
    \\"shape":{"documents":{"submission":{"object":"exact","fields":{"record":{"object":"exact","fields":{"rate":{"number":{"min":0,"max":1}}}}}}}},
    \\"constraints":{"laws":[]},"identity":{},"storage":{"kind":"event-log","slots":{"events":{"path":"example/w16t.jsonl","kind":"event-log","codec":"jsonl","max_bytes":65536}}},
    \\"operations":{"capture":{"effects":[{"op":"compare-and-append","slot":"events","input":"submission","event":{
    \\"mode":"plain","body_input_field":"record","field_order":["event","record"],"body_order":["rate"],
    \\"fields":[{"field":"event","literal":"cap"}],
    \\"body_fields":[{"field":"rate","literal_mapping":{"request":1e-200,"stored":"tiny"}}]}}]}},
    \\"projections":{"all":{"slot":"events","pipeline":[{"op":"export","path":"/record"}]}},
    \\"bounds":{"max_input_bytes":4096,"max_store_bytes":65536,"max_records":16,"max_output_bytes":4096,"max_diagnostics":8,"max_reducer_states":1}}
;

test "simulator W16: plain literal_mapping preserves float derivation and tiny-float validation" {
    const allocator = std.testing.allocator;
    var scope_storage = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    const scope = &scope_storage;
    try verifyW16CommittedStore(
        scope,
        allocator,
        w16_literal_sci_def,
        "{\"record\":{\"rate\":1e-7}}",
    );
    try verifyW16CommittedStore(
        scope,
        allocator,
        w16_literal_tiny_fallback_def,
        "{\"record\":{\"rate\":1e-200}}",
    );
}

fn verifyW16CommittedStore(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    def_src: []const u8,
    payload: []const u8,
) !void {
    var defs = std.testing.tmpDir(.{});
    defer defs.cleanup();
    var repo = std.testing.tmpDir(.{});
    defer repo.cleanup();
    const repo_root = try repo.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(repo_root);
    try defs.dir.writeFile(std.testing.io, .{ .sub_path = "def.json", .data = def_src });
    var bundle = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, "def.json");
    defer bundle.deinit(allocator);
    var params = try emptyParams(allocator);
    defer params.deinit(allocator);
    var tx = try transaction.transact(
        scope,
        allocator,
        &bundle.def,
        &bundle.closure,
        "def.json",
        &bundle.val,
        &bundle.store,
        bundle.protoPtr(),
        "capture",
        repo_root,
        &.{.{ .name = "submission", .bytes = payload }},
        &params,
    );
    defer tx.deinit(allocator);
    const actual_err = try validateSlotErr(scope, allocator, repo_root, &bundle, &params, null);
    try expectSameError(.w16_plain_literal_float_derivation_parity, null, actual_err);
}

const w17_recovery_float_def =
    \\{"schema":"ledger-artifact-definition/v1","id":"example/w17-rec-flt","owner":"example",
    \\"requires":{"abi":"ledger-artifact-abi/v1","operators":["compare-and-append","event-materialization","exact-object","export","sha256"]},
    \\"parameters":{},"inputs":{"submission":{"codec":"json","max_bytes":4096}},"canonicalization":{},
    \\"shape":{"documents":{"submission":{"object":"exact","fields":{"record":{"object":"exact","fields":{"nested":{"object":"exact","fields":{"a":{},"z":{}}}}}}}}},
    \\"constraints":{"laws":[]},"identity":{},"storage":{"kind":"event-log","slots":{"events":{"path":"example/w17.jsonl","kind":"event-log","codec":"jsonl","max_bytes":65536}}},
    \\"operations":{"capture":{"effects":[{"op":"compare-and-append","slot":"events","input":"submission","event":{
    \\"mode":"plain","body_input_field":"record","field_order":["event","digest","record"],"body_order":["nested"],
    \\"object_orders":[{"path":"/nested","fields":["z","a"]}],
    \\"fields":[{"field":"event","literal":"cap"},{"field":"digest","derived":"digest"}],
    \\"derive":[{"name":"digest","op":"sha256","encoding":"hex","fragments":[{"input_json":"/record/nested"}],"max_bytes":4096}]}}]}},
    \\"projections":{"all":{"slot":"events","pipeline":[{"op":"export","path":"/record"}]}},
    \\"bounds":{"max_input_bytes":4096,"max_store_bytes":65536,"max_records":16,"max_output_bytes":4096,"max_diagnostics":8,"max_reducer_states":1}}
;

test "simulator W17: canonical plain recovery preserves float representation for derivations" {
    const allocator = std.testing.allocator;
    var scope_storage = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    const scope = &scope_storage;
    var defs = std.testing.tmpDir(.{});
    defer defs.cleanup();
    var repo = std.testing.tmpDir(.{});
    defer repo.cleanup();
    const repo_root = try repo.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(repo_root);
    try defs.dir.writeFile(std.testing.io, .{
        .sub_path = "def.json",
        .data = w17_recovery_float_def,
    });
    var bundle = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, "def.json");
    defer bundle.deinit(allocator);
    try archiveBundle(scope, allocator, repo_root, "def.json", &bundle);
    var parsed_ref = try std.json.parseFromSlice(
        std.json.Value,
        allocator,
        "{\"a\":1e-7,\"z\":1}",
        .{ .allocate = .alloc_always },
    );
    defer parsed_ref.deinit();
    var str_out: std.Io.Writer.Allocating = .init(allocator);
    defer str_out.deinit();
    try std.json.Stringify.value(parsed_ref.value, .{}, &str_out.writer);
    const canon_hex = try sha256HexAlloc(allocator, str_out.written());
    defer allocator.free(canon_hex);
    const line = try std.fmt.allocPrint(
        allocator,
        "{{\"event\":\"cap\",\"digest\":\"{s}\",\"record\":{{\"nested\":{{\"z\":1,\"a\":1e-7}}}}}}",
        .{canon_hex},
    );
    defer allocator.free(line);
    try writeSingleRecordStore(
        scope,
        allocator,
        repo_root,
        "example/w17.jsonl",
        &bundle,
        "capture",
        line,
    );
    var params = try emptyParams(allocator);
    defer params.deinit(allocator);
    var oracle_state: ?protocol.ReplayState = null;
    const oracle_err = oracleLineErr(
        allocator,
        &bundle,
        "capture",
        line,
        true,
        &oracle_state,
        &params,
    );
    const actual_err = try validateSlotErr(scope, allocator, repo_root, &bundle, &params, null);
    try expectSameError(.w17_plain_canonical_recovery_float_parity, null, oracle_err);
    try expectSameError(.w17_plain_canonical_recovery_float_parity, oracle_err, actual_err);
}

const w18_exact_decimal_literal_def =
    \\{"schema":"ledger-artifact-definition/v1","id":"example/w18-exact-lit","owner":"example",
    \\"requires":{"abi":"ledger-artifact-abi/v1","operators":["bounded-number","compare-and-append","event-materialization","exact-object","export"]},
    \\"parameters":{},"inputs":{"submission":{"codec":"json","max_bytes":4096}},"canonicalization":{},
    \\"shape":{"documents":{"submission":{"object":"exact","fields":{
    \\"exact_req":{"number":{"min":0.12345678901234568,"max":0.12345678901234568}},
    \\"record":{"object":"exact","fields":{
    \\"exact_map":{"number":{"min":0.12345678901234568,"max":0.12345678901234568}}}}}}}},
    \\"constraints":{"laws":[]},"identity":{},"storage":{"kind":"event-log","slots":{"events":{"path":"example/w18.jsonl","kind":"event-log","codec":"jsonl","max_bytes":65536}}},
    \\"operations":{"capture":{"effects":[{"op":"compare-and-append","slot":"events","input":"submission","event":{
    \\"mode":"plain","body_input_field":"record","field_order":["event","record"],"body_order":["exact_map"],
    \\"request_literals":[{"field":"exact_req","literal":0.12345678901234568}],
    \\"body_fields":[{"field":"exact_map","literal_mapping":{"stored":"m","request":0.12345678901234568}}],
    \\"fields":[{"field":"event","literal":"cap"}]}}]}},
    \\"projections":{"all":{"slot":"events","pipeline":[{"op":"export","path":"/record"}]}},
    \\"bounds":{"max_input_bytes":4096,"max_store_bytes":65536,"max_records":16,"max_output_bytes":4096,"max_diagnostics":8,"max_reducer_states":1}}
;

test "simulator W18: plain replay falls back on fractional literals" {
    const allocator = std.testing.allocator;
    var scope_storage = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    const scope = &scope_storage;
    var defs = std.testing.tmpDir(.{});
    defer defs.cleanup();
    var repo = std.testing.tmpDir(.{});
    defer repo.cleanup();
    const repo_root = try repo.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(repo_root);
    try defs.dir.writeFile(std.testing.io, .{
        .sub_path = "def.json",
        .data = w18_exact_decimal_literal_def,
    });
    var bundle = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, "def.json");
    defer bundle.deinit(allocator);
    var params = try emptyParams(allocator);
    defer params.deinit(allocator);
    const payload =
        "{\"exact_req\":0.12345678901234568," ++
        "\"record\":{\"exact_map\":0.12345678901234568}}";
    var tx = try transaction.transact(
        scope,
        allocator,
        &bundle.def,
        &bundle.closure,
        "def.json",
        &bundle.val,
        &bundle.store,
        bundle.protoPtr(),
        "capture",
        repo_root,
        &.{.{ .name = "submission", .bytes = payload }},
        &params,
    );
    defer tx.deinit(allocator);
    const mat_plan = &bundle.store.operations[0].effects[0].event.?;
    try expectLaw(
        .w18_plain_exact_decimal_literal_parity,
        !protocol.plainFastReconstructSafe(mat_plan, 64, 4096, true),
    );
    const stream_err = try validateSlotErr(scope, allocator, repo_root, &bundle, &params, null);
    try expectSameError(.w18_plain_exact_decimal_literal_parity, null, stream_err);
}

const PeakTrackingAllocator = struct {
    child: std.mem.Allocator,
    live: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    peak: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

    fn allocator(self: *PeakTrackingAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    fn recordIncrease(self: *PeakTrackingAllocator, delta: usize) void {
        const after = self.live.fetchAdd(delta, .acq_rel) + delta;
        var cur = self.peak.load(.acquire);
        while (after > cur) {
            cur = self.peak.cmpxchgWeak(cur, after, .acq_rel, .acquire) orelse break;
        }
    }

    fn alloc(
        ctx: *anyopaque,
        len: usize,
        alignment: std.mem.Alignment,
        ret_addr: usize,
    ) ?[*]u8 {
        const self: *PeakTrackingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.recordIncrease(len);
        return ptr;
    }

    fn resize(
        ctx: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) bool {
        const self: *PeakTrackingAllocator = @ptrCast(@alignCast(ctx));
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
        if (new_len > memory.len) {
            self.recordIncrease(new_len - memory.len);
        } else {
            _ = self.live.fetchSub(memory.len - new_len, .acq_rel);
        }
        return true;
    }

    fn remap(
        ctx: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) ?[*]u8 {
        const self: *PeakTrackingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        if (new_len > memory.len) {
            self.recordIncrease(new_len - memory.len);
        } else {
            _ = self.live.fetchSub(memory.len - new_len, .acq_rel);
        }
        return ptr;
    }

    fn free(
        ctx: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        ret_addr: usize,
    ) void {
        const self: *PeakTrackingAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
        _ = self.live.fetchSub(memory.len, .acq_rel);
    }
};

const w19_large_existing_def =
    \\{"schema":"ledger-artifact-definition/v1","id":"example/w19-byte-bound","owner":"example",
    \\"requires":{"abi":"ledger-artifact-abi/v1","operators":["bind-existing","exact-object","export"]},
    \\"parameters":{},"inputs":{"submission":{"codec":"json","max_bytes":131072}},"canonicalization":{},
    \\"shape":{"documents":{"submission":{"object":"exact","fields":{"items":{}}}}},
    \\"constraints":{"laws":[]},"identity":{},"storage":{"kind":"event-log","slots":{"events":{"path":"example/w19.jsonl","kind":"event-log","codec":"jsonl","max_bytes":16777216}}},
    \\"operations":{"bind":{"effects":[{"op":"bind-existing","slot":"events","input":"submission"}]}},
    \\"projections":{"all":{"slot":"events","pipeline":[{"op":"export","path":"/"}]}},
    \\"bounds":{"max_input_bytes":131072,"max_store_bytes":16777216,"max_records":512,"max_output_bytes":16777216,"max_diagnostics":8,"max_reducer_states":1}}
;

fn buildLargeNumericRecordAlloc(allocator: std.mem.Allocator) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try out.writer.writeAll("{\"items\":[");
    for (0..3800) |i| {
        if (i != 0) try out.writer.writeByte(',');
        try out.writer.print("{d}", .{1_000_000_000_000_000 + i});
    }
    try out.writer.writeAll("]}");
    return out.toOwnedSlice();
}

fn writeExistingLargeStore(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    repo_root: []const u8,
    bundle: *const CompiledBundle,
    line: []const u8,
    count: usize,
) !void {
    try archiveBundle(scope, allocator, repo_root, "def.json", bundle);
    var ev_buf: std.Io.Writer.Allocating = .init(allocator);
    defer ev_buf.deinit();
    for (0..count) |_| {
        try ev_buf.writer.writeAll(line);
        try ev_buf.writer.writeByte('\n');
    }
    const ev_bytes = ev_buf.written();
    const digest = try sha256DigestAlloc(allocator, ev_bytes);
    defer allocator.free(digest);
    var bind_out: std.Io.Writer.Allocating = .init(allocator);
    defer bind_out.deinit();
    try appendBindingRow(&bind_out, .{
        .binding_kind = "existing-store-binding",
        .logical_path = "example/w19.jsonl",
        .definition_id = bundle.def.id,
        .definition_digest = bundle.closure.digestSlice(),
        .operation = "bind",
        .input_digest = digest,
        .canonical_digest = digest,
        .rev_before = null,
        .rev_after = digest,
        .extent_start = 0,
        .extent_end = ev_bytes.len,
        .record_start = 0,
        .record_end = count,
    });
    try writeStoreFiles(
        scope,
        allocator,
        repo_root,
        "example/w19.jsonl",
        ev_bytes,
        bind_out.written(),
    );
}

fn measureExistingMaterializedPeak(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    bundle: *const CompiledBundle,
    params: *const definition_core.parameters.Bindings,
    line: []const u8,
    count: usize,
) !usize {
    var repo = std.testing.tmpDir(.{});
    defer repo.cleanup();
    const repo_root = try repo.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(repo_root);
    try writeExistingLargeStore(scope, allocator, repo_root, bundle, line, count);
    var resolved = try storage.resolve(allocator, &bundle.store, params);
    defer resolved.deinit(allocator);
    var snap = try custody.readSlotOrMissing(
        scope,
        allocator,
        repo_root,
        bundle.def.id,
        resolved.slotSlice()[0],
    );
    defer snap.deinit(allocator);
    var tracker = PeakTrackingAllocator{ .child = allocator };
    var stats = try replay.validateSlot(
        scope,
        tracker.allocator(),
        repo_root,
        bundle.def.id,
        resolved.slotSlice()[0],
        &snap,
        params,
        bundle.def.bounds.max_records,
        false,
    );
    defer stats.deinit(tracker.allocator());
    try expectLaw(.w19_existing_parallel_byte_bound, stats.records_validated == count);
    return tracker.peak.load(.acquire);
}

test "simulator W19: materialized parallel replay bounds batch memory by batch_max_bytes" {
    const allocator = std.testing.allocator;
    var scope_storage = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    const scope = &scope_storage;
    var defs = std.testing.tmpDir(.{});
    defer defs.cleanup();
    try defs.dir.writeFile(std.testing.io, .{
        .sub_path = "def.json",
        .data = w19_large_existing_def,
    });
    var bundle = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, "def.json");
    defer bundle.deinit(allocator);
    var params = try emptyParams(allocator);
    defer params.deinit(allocator);
    const line = try buildLargeNumericRecordAlloc(allocator);
    defer allocator.free(line);
    const peak_32 = try measureExistingMaterializedPeak(
        scope,
        allocator,
        &bundle,
        &params,
        line,
        32,
    );
    const peak_128 = try measureExistingMaterializedPeak(
        scope,
        allocator,
        &bundle,
        &params,
        line,
        128,
    );
    try expectLaw(.w19_existing_parallel_byte_bound, peak_32 > 0);
    try expectLaw(.w19_existing_parallel_byte_bound, peak_128 <= peak_32 * 2);
}

const w20_aliased_request_input_def =
    \\{"schema":"ledger-artifact-definition/v1","id":"example/w20-alias","owner":"example",
    \\"requires":{"abi":"ledger-artifact-abi/v1","operators":["compare-and-append","event-materialization","exact-object","sha256"]},
    \\"parameters":{},"inputs":{"submission":{"codec":"json","max_bytes":4096}},"canonicalization":{},
    \\"shape":{"documents":{"submission":{"object":"exact","fields":{
    \\"digest":{},
    \\"meta":{"object":"exact","fields":{"tag":{}}},
    \\"body":{"object":"exact","fields":{"copy_a":{"object":"exact","fields":{"tag":{}}},"copy_b":{"object":"exact","fields":{"tag":{}}},"v":{}},
    \\"sha256":{"mode":"canonical-json-null","field":"/digest","field_input":"submission","null":"/copy_a/tag","max_bytes":4096}}}}}},
    \\"constraints":{"laws":[]},"identity":{},
    \\"storage":{"kind":"event-log","slots":{"events":{"path":"example/w20.jsonl","kind":"event-log","codec":"jsonl","max_bytes":65536}}},
    \\"operations":{"capture":{"effects":[{"op":"compare-and-append","slot":"events","input":"submission","event":{
    \\"mode":"plain","body_input_field":"body",
    \\"field_order":["digest","meta","body"],
    \\"body_order":["copy_a","copy_b","v"],
    \\"fields":[{"field":"digest","input_field":"digest"},{"field":"meta","input_field":"meta"}],
    \\"body_fields":[{"field":"copy_a","request_input":"meta"},{"field":"copy_b","request_input":"meta"}]}}]}},
    \\"projections":{},
    \\"bounds":{"max_input_bytes":4096,"max_store_bytes":65536,"max_records":16,"max_output_bytes":4096,"max_diagnostics":8,"max_reducer_states":1}}
;

fn replaySinglePlainW20(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    bundle: *const CompiledBundle,
    params: *const definition_core.parameters.Bindings,
    event_line: []const u8,
) !?anyerror {
    var repo = std.testing.tmpDir(.{});
    defer repo.cleanup();
    const repo_root = try repo.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(repo_root);
    try archiveBundle(scope, allocator, repo_root, "def.json", bundle);
    try writeSingleRecordStore(
        scope,
        allocator,
        repo_root,
        "example/w20.jsonl",
        bundle,
        "capture",
        event_line,
    );
    return try validateSlotErr(scope, allocator, repo_root, bundle, params, null);
}

test "simulator W20: plain fast-path does not alias .request_input containers" {
    const allocator = std.testing.allocator;
    var scope_storage = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    const scope = &scope_storage;
    var defs = std.testing.tmpDir(.{});
    defer defs.cleanup();
    try defs.dir.writeFile(std.testing.io, .{
        .sub_path = "def.json",
        .data = w20_aliased_request_input_def,
    });
    var bundle = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, "def.json");
    defer bundle.deinit(allocator);
    var params = try emptyParams(allocator);
    defer params.deinit(allocator);
    const valid_digest = try sha256DigestAlloc(
        allocator,
        "{\"copy_a\":{\"tag\":null},\"copy_b\":{\"tag\":\"alpha\"},\"v\":1}",
    );
    defer allocator.free(valid_digest);
    const forged_digest = try sha256DigestAlloc(
        allocator,
        "{\"copy_a\":{\"tag\":null},\"copy_b\":{\"tag\":null},\"v\":1}",
    );
    defer allocator.free(forged_digest);
    const valid_line = try std.fmt.allocPrint(
        allocator,
        "{{\"digest\":\"{s}\",\"meta\":{{\"tag\":\"alpha\"}},\"body\":{{\"v\":1}}}}",
        .{valid_digest},
    );
    defer allocator.free(valid_line);
    const forged_line = try std.fmt.allocPrint(
        allocator,
        "{{\"digest\":\"{s}\",\"meta\":{{\"tag\":\"alpha\"}},\"body\":{{\"v\":1}}}}",
        .{forged_digest},
    );
    defer allocator.free(forged_line);
    const valid_err = try replaySinglePlainW20(scope, allocator, &bundle, &params, valid_line);
    try expectSameError(.w20_plain_request_input_no_aliasing, null, valid_err);
    const forged_err = try replaySinglePlainW20(scope, allocator, &bundle, &params, forged_line);
    try expectSameError(
        .w20_plain_request_input_no_aliasing,
        error.HistoricalArtifactInvalid,
        forged_err,
    );
}

const w21_ordered_empty_body_fields_def =
    \\{"schema":"ledger-artifact-definition/v1","id":"example/w21-ordered","owner":"example",
    \\"requires":{"abi":"ledger-artifact-abi/v1","operators":["compare-and-append","event-materialization","exact-object"]},
    \\"parameters":{},"inputs":{"submission":{"codec":"json","max_bytes":16384}},"canonicalization":{},
    \\"shape":{"documents":{"submission":{"object":"exact","fields":{"body":{},"extra":{}}}}},
    \\"constraints":{"laws":[]},"identity":{},
    \\"storage":{"kind":"event-log","slots":{"events":{"path":"example/w21.jsonl","kind":"event-log","codec":"jsonl","max_bytes":65536}}},
    \\"operations":{"capture":{"effects":[{"op":"compare-and-append","slot":"events","input":"submission","event":{
    \\"mode":"plain","body_input_field":"body",
    \\"field_order":["ts","extra","body"],
    \\"fields":[{"field":"ts","unix_seconds":true},{"field":"extra","input_field":"extra"}],
    \\"object_orders":[{"path":"/sub","fields":["allowed"]}]}}]}},
    \\"projections":{},
    \\"bounds":{"max_input_bytes":16384,"max_store_bytes":65536,"max_records":16,"max_output_bytes":4096,"max_diagnostics":8,"max_reducer_states":1}}
;

const w21_unordered_plain_def =
    \\{"schema":"ledger-artifact-definition/v1","id":"example/w21-unordered","owner":"example",
    \\"requires":{"abi":"ledger-artifact-abi/v1","operators":["compare-and-append","event-materialization","exact-object"]},
    \\"parameters":{},"inputs":{"submission":{"codec":"json","max_bytes":32768}},"canonicalization":{},
    \\"shape":{"documents":{"submission":{"object":"exact","fields":{"body":{},"extra":{}}}}},
    \\"constraints":{"laws":[]},"identity":{},
    \\"storage":{"kind":"event-log","slots":{"events":{"path":"example/w21u.jsonl","kind":"event-log","codec":"jsonl","max_bytes":65536}}},
    \\"operations":{"capture":{"effects":[{"op":"compare-and-append","slot":"events","input":"submission","event":{
    \\"mode":"plain","body_input_field":"body",
    \\"field_order":["ts","extra","body"],
    \\"fields":[{"field":"ts","unix_seconds":true},{"field":"extra","input_field":"extra"}]}}]}},
    \\"projections":{},
    \\"bounds":{"max_input_bytes":32768,"max_store_bytes":65536,"max_records":16,"max_output_bytes":4096,"max_diagnostics":8,"max_reducer_states":1}}
;

const w21_body_fields_def =
    \\{"schema":"ledger-artifact-definition/v1","id":"example/w21-body-fields","owner":"example",
    \\"requires":{"abi":"ledger-artifact-abi/v1","operators":["compare-and-append","event-materialization","exact-object"]},
    \\"parameters":{},"inputs":{"submission":{"codec":"json","max_bytes":32768}},"canonicalization":{},
    \\"shape":{"documents":{"submission":{"object":"exact","fields":{"body":{},"extra":{}}}}},
    \\"constraints":{"laws":[]},"identity":{},
    \\"storage":{"kind":"event-log","slots":{"events":{"path":"example/w21b.jsonl","kind":"event-log","codec":"jsonl","max_bytes":65536}}},
    \\"operations":{"capture":{"effects":[{"op":"compare-and-append","slot":"events","input":"submission","event":{
    \\"mode":"plain","body_input_field":"body",
    \\"field_order":["ts","extra","body"],
    \\"body_order":["copied","nested"],
    \\"fields":[{"field":"ts","unix_seconds":true},{"field":"extra","input_field":"extra"}],
    \\"body_fields":[{"field":"copied","request_input":"extra"}]}}]}},
    \\"projections":{},
    \\"bounds":{"max_input_bytes":32768,"max_store_bytes":65536,"max_records":16,"max_output_bytes":4096,"max_diagnostics":8,"max_reducer_states":1}}
;

fn nestedObjectsAlloc(allocator: std.mem.Allocator, depth: usize, leaf: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    for (0..depth) |_| try out.writer.writeAll("{\"k\":");
    try out.writer.writeAll(leaf);
    for (0..depth) |_| try out.writer.writeByte('}');
    return out.toOwnedSlice();
}

fn nestedArraysAlloc(allocator: std.mem.Allocator, depth: usize, leaf: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    for (0..depth) |_| try out.writer.writeByte('[');
    try out.writer.writeAll(leaf);
    for (0..depth) |_| try out.writer.writeByte(']');
    return out.toOwnedSlice();
}

fn expectPlainReconstructParity(
    allocator: std.mem.Allocator,
    mat: *const storage.EventMaterialization,
    event_json: []const u8,
) !void {
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        allocator,
        event_json,
        .{ .duplicate_field_behavior = .@"error" },
    );
    defer parsed.deinit();
    const slow_res: ?[]u8 = protocol.reconstructPlainInputAlloc(
        allocator,
        null,
        mat,
        parsed.value,
    ) catch |slow_err| {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const fast_err: ?anyerror = if (protocol.reconstructPlainInputValueLeaky(
            arena.allocator(),
            null,
            mat,
            parsed.value,
        )) |_| null else |err| err;
        try expectSameError(.w21_plain_depth_path_and_precedence_parity, slow_err, fast_err);
        return;
    };
    defer allocator.free(slow_res.?);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const fast_val = try protocol.reconstructPlainInputValueLeaky(
        arena.allocator(),
        null,
        mat,
        parsed.value,
    );
    const fast_canon = try definition_core.canonical_json.canonicalJsonAlloc(
        allocator,
        fast_val.value,
    );
    defer allocator.free(fast_canon);
    var slow_parsed = try std.json.parseFromSlice(
        std.json.Value,
        allocator,
        slow_res.?,
        .{ .duplicate_field_behavior = .@"error" },
    );
    defer slow_parsed.deinit();
    const slow_canon = try definition_core.canonical_json.canonicalJsonAlloc(
        allocator,
        slow_parsed.value,
    );
    defer allocator.free(slow_canon);
    try expectLaw(
        .w21_plain_depth_path_and_precedence_parity,
        std.mem.eql(u8, slow_canon, fast_canon),
    );
}

fn verifyW21DepthAndBodyFieldsParity(
    allocator: std.mem.Allocator,
    unord_mat: *const storage.EventMaterialization,
    bf_mat: *const storage.EventMaterialization,
) !void {
    const obj33 = try nestedObjectsAlloc(allocator, 33, "1");
    defer allocator.free(obj33);
    const non_body_obj33 = try std.fmt.allocPrint(
        allocator,
        "{{\"ts\":1,\"extra\":{s},\"body\":{{\"ok\":1}}}}",
        .{obj33},
    );
    defer allocator.free(non_body_obj33);
    try expectPlainReconstructParity(allocator, unord_mat, non_body_obj33);

    const arr257 = try nestedArraysAlloc(allocator, 257, "1");
    defer allocator.free(arr257);
    const body_arr257 = try std.fmt.allocPrint(
        allocator,
        "{{\"ts\":1,\"extra\":1,\"body\":{s}}}",
        .{arr257},
    );
    defer allocator.free(body_arr257);
    try expectPlainReconstructParity(allocator, unord_mat, body_arr257);

    const arr513 = try nestedArraysAlloc(allocator, 513, "[]");
    defer allocator.free(arr513);
    const non_body_arr513 = try std.fmt.allocPrint(
        allocator,
        "{{\"ts\":1,\"extra\":{s},\"body\":{{\"ok\":1}}}}",
        .{arr513},
    );
    defer allocator.free(non_body_arr513);
    try expectPlainReconstructParity(allocator, unord_mat, non_body_arr513);

    const obj31 = try nestedObjectsAlloc(allocator, 31, "1");
    defer allocator.free(obj31);
    const obj32 = try nestedObjectsAlloc(allocator, 32, "1");
    defer allocator.free(obj32);
    const bf_ok = try std.fmt.allocPrint(
        allocator,
        "{{\"ts\":1,\"extra\":{s},\"body\":{{\"nested\":{s}}}}}",
        .{ obj31, obj31 },
    );
    defer allocator.free(bf_ok);
    try expectPlainReconstructParity(allocator, bf_mat, bf_ok);
    const bf_too_deep = try std.fmt.allocPrint(
        allocator,
        "{{\"ts\":1,\"extra\":1,\"body\":{{\"nested\":{s}}}}}",
        .{obj32},
    );
    defer allocator.free(bf_too_deep);
    try expectPlainReconstructParity(allocator, bf_mat, bf_too_deep);
}

test "simulator W21: plain fast-path matches slow oracle on error precedence" {
    const allocator = std.testing.allocator;
    var defs = std.testing.tmpDir(.{});
    defer defs.cleanup();
    try defs.dir.writeFile(std.testing.io, .{
        .sub_path = "ordered.json",
        .data = w21_ordered_empty_body_fields_def,
    });
    var ord = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, "ordered.json");
    defer ord.deinit(allocator);
    try expectPlainReconstructParity(
        allocator,
        &ord.store.operations[0].effects[0].event.?,
        "{\"ts\":-1,\"extra\":{\"sub\":{\"allowed\":1}},\"body\":{\"sub\":{\"forbidden\":2}}}",
    );
}

test "simulator W21b: plain fast-path matches slow oracle on depth and path bounds" {
    const allocator = std.testing.allocator;
    var defs = std.testing.tmpDir(.{});
    defer defs.cleanup();
    try defs.dir.writeFile(std.testing.io, .{
        .sub_path = "unordered.json",
        .data = w21_unordered_plain_def,
    });
    try defs.dir.writeFile(std.testing.io, .{
        .sub_path = "body_fields.json",
        .data = w21_body_fields_def,
    });
    var unord = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, "unordered.json");
    defer unord.deinit(allocator);
    var bf = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, "body_fields.json");
    defer bf.deinit(allocator);
    try verifyW21DepthAndBodyFieldsParity(
        allocator,
        &unord.store.operations[0].effects[0].event.?,
        &bf.store.operations[0].effects[0].event.?,
    );
}

fn expectFastJsonErrorParity(allocator: std.mem.Allocator, input: []const u8) !void {
    const std_err: ?anyerror = if (std.json.parseFromSlice(
        std.json.Value,
        allocator,
        input,
        .{ .duplicate_field_behavior = .@"error" },
    )) |parsed| blk: {
        parsed.deinit();
        break :blk null;
    } else |err| err;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const fast_err: ?anyerror = if (fast_json.parseValueLeaky(
        arena.allocator(),
        input,
        .{},
    )) |_| null else |err| err;
    try expectSameError(.w22_fast_json_negative_space_error_parity, std_err, fast_err);
}

test "simulator W22: fast_json matches std.json exact error names across negative space" {
    const allocator = std.testing.allocator;
    const cases = [_][]const u8{
        "-",
        "1.",
        "1e",
        "1e+",
        "1e-",
        "tx",
        "fa",
        "fx",
        "nu",
        "nx",
        "\"\\u0Z",
        "\"\\uD800",
        "\"\\uD800\\",
        "\"\\uD800\\u",
        "\"\\uD800\\uD",
        "\"\\uD800\\uDC",
        "\"\\uD800\\u00",
        "\"\\uD800\\uD0",
        "\"\xff",
        "\"a\\n\xff",
        "\"\xc2",
        "\"\xe0\x80",
        "\"\xe0\xa0",
        "\"\xed\xa0",
        "\"\xf0\x80",
        "\"\xf4\x90",
        "{\"a\":1.",
        "{\"a\":tx}",
        "{\"a\":\"\\uD800",
    };
    for (cases) |sample| {
        try expectFastJsonErrorParity(allocator, sample);
    }
    const valid_samples = [_][]const u8{
        "{\"k\":true,\"n\":null,\"f\":false,\"x\":-1.25e+10,\"s\":\"\\uD83D\\uDE00caf\xc3\xa9\"}",
        "[0,1,-0,\"hello\\nworld\",{\"a\":1,\"b\":2}]",
    };
    for (valid_samples) |sample| {
        for (0..sample.len) |prefix_len| {
            try expectFastJsonErrorParity(allocator, sample[0..prefix_len]);
        }
    }
    var prng = std.Random.DefaultPrng.init(0x5eed_2200);
    const rng = prng.random();
    const seed_json = valid_samples[0];
    var mutated = try allocator.dupe(u8, seed_json);
    defer allocator.free(mutated);
    for (0..64) |_| {
        @memcpy(mutated, seed_json);
        const pos = rng.uintLessThan(usize, mutated.len);
        mutated[pos] = rng.int(u8);
        const cut = 1 + rng.uintLessThan(usize, mutated.len);
        try expectFastJsonErrorParity(allocator, mutated[0..cut]);
    }
}

const w23_protocol_def =
    \\{"schema":"ledger-artifact-definition/v1","id":"example/w23-proto","owner":"example",
    \\"requires":{"abi":"ledger-artifact-abi/v1","operators":["body-digest","compare-and-append","event-digest","event-envelope","event-kinds","exact-object","previous-digest","replay","sequence"]},
    \\"parameters":{},"inputs":{"event":{"codec":"json","max_bytes":4096}},"canonicalization":{},
    \\"shape":{"documents":{"event":{"object":"exact","fields":{"body":{},"body_digest":{},"event_digest":{},"kind":{},"previous_digest":{},"sequence":{}},
    \\"event_envelope":{"keys":["body","body_digest","event_digest","kind","previous_digest","sequence"],"sequence":"/sequence","kind":"/kind","previous_digest":"/previous_digest","body":"/body","body_digest":"/body_digest","event_digest":"/event_digest"}}}},
    \\"constraints":{"laws":[["sequence",{"start":1}],["previous-digest",{"genesis":null}],["body-digest"],["event-digest"],["event-kinds",{"values":["created"]}]]},"identity":{},
    \\"storage":{"kind":"event-log","slots":{"events":{"path":"example/w23.jsonl","kind":"event-log","codec":"jsonl","max_bytes":65536}}},
    \\"operations":{"append":{"effects":[{"op":"compare-and-append","slot":"events","input":"event"}]}},
    \\"projections":{},
    \\"bounds":{"max_input_bytes":4096,"max_store_bytes":65536,"max_records":16,"max_output_bytes":4096,"max_diagnostics":8,"max_reducer_states":4}}
;

test "simulator W23: default CurrentPlans compiles protocol fail-closed" {
    const allocator = std.testing.allocator;
    var scope_storage = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    const scope = &scope_storage;
    var defs = std.testing.tmpDir(.{});
    defer defs.cleanup();
    try defs.dir.writeFile(std.testing.io, .{ .sub_path = "def.json", .data = w23_protocol_def });
    var bundle = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, "def.json");
    defer bundle.deinit(allocator);
    try expectLaw(.w23_current_plans_protocol_borrow_fail_closed, bundle.proto != null);
    var repo = std.testing.tmpDir(.{});
    defer repo.cleanup();
    const repo_root = try repo.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(repo_root);
    try archiveBundle(scope, allocator, repo_root, "def.json", &bundle);
    const w23_record =
        "{\"body\":{},\"body_digest\":\"sha256:" ++
        "44136fa355b3678a1146ad16f7e8649e94fb4fc21fe77e8310c060f61caaff8a\"," ++
        "\"event_digest\":\"sha256:" ++
        "0000000000000000000000000000000000000000000000000000000000000000\"," ++
        "\"kind\":\"created\",\"previous_digest\":null,\"sequence\":1}";
    try writeSingleRecordStore(
        scope,
        allocator,
        repo_root,
        "example/w23.jsonl",
        &bundle,
        "append",
        w23_record,
    );
    var params = try emptyParams(allocator);
    defer params.deinit(allocator);
    var resolved = try storage.resolve(allocator, &bundle.store, &params);
    defer resolved.deinit(allocator);
    var snap = try custody.readSlotOrMissing(
        scope,
        allocator,
        repo_root,
        bundle.def.id,
        resolved.slotSlice()[0],
    );
    defer snap.deinit(allocator);
    const default_plans: replay.CurrentPlans = .{ .definition_plan = &bundle.def };
    const res = replay.validateSlotWithPlans(
        scope,
        allocator,
        repo_root,
        bundle.def.id,
        resolved.slotSlice()[0],
        &snap,
        &params,
        bundle.def.bounds.max_records,
        false,
        default_plans,
    );
    const actual_err: ?anyerror = if (res) |stats| blk: {
        var owned = stats;
        owned.deinit(allocator);
        break :blk null;
    } else |err| err;
    try expectSameError(
        .w23_current_plans_protocol_borrow_fail_closed,
        error.HistoricalProtocolBindingMismatch,
        actual_err,
    );
}

const w24_same_id_child_def =
    \\{"schema":"ledger-artifact-definition/v1","id":"example/w24-shared","owner":"example",
    \\"requires":{"abi":"ledger-artifact-abi/v1","operators":["exact-object"]},
    \\"parameters":{},"inputs":{"doc":{"codec":"json","max_bytes":4096}},"canonicalization":{},
    \\"shape":{"documents":{"doc":{"object":"exact","fields":{"ok":{}}}}},
    \\"constraints":{"laws":[]},"identity":{},"storage":{"kind":"pure"},
    \\"operations":{},"projections":{},
    \\"bounds":{"max_input_bytes":4096,"max_store_bytes":4096,"max_records":4,"max_output_bytes":4096,"max_diagnostics":8,"max_reducer_states":1}}
;

const w24_same_id_root_def =
    \\{"schema":"ledger-artifact-definition/v1","id":"example/w24-shared","owner":"example",
    \\"requires":{"abi":"ledger-artifact-abi/v1","operators":["compare-and-append","definition-ref","exact-object","export"]},
    \\"imports":[{"id":"example/w24-shared","path":"child.json"}],
    \\"parameters":{},"inputs":{"event":{"codec":"json","max_bytes":4096}},"canonicalization":{},
    \\"shape":{"documents":{"event":{"object":"exact","fields":{"ok":{}}}}},
    \\"constraints":{"laws":[]},"identity":{},
    \\"storage":{"kind":"event-log","slots":{"events":{"path":"example/w24.jsonl","kind":"event-log","codec":"jsonl","max_bytes":65536}}},
    \\"operations":{"append":{"effects":[{"op":"compare-and-append","slot":"events","input":"event"}]}},
    \\"projections":{"all":{"slot":"events","pipeline":[{"op":"export","path":"/ok"}]}},
    \\"bounds":{"max_input_bytes":4096,"max_store_bytes":65536,"max_records":16,"max_output_bytes":4096,"max_diagnostics":8,"max_reducer_states":1}}
;

test "simulator W24: PlanCache refuses borrowing same-id imported sub-plan" {
    const allocator = std.testing.allocator;
    var scope_storage = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    const scope = &scope_storage;
    var defs = std.testing.tmpDir(.{});
    defer defs.cleanup();
    var repo = std.testing.tmpDir(.{});
    defer repo.cleanup();
    const repo_root = try repo.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(repo_root);
    try defs.dir.writeFile(std.testing.io, .{
        .sub_path = "child.json",
        .data = w24_same_id_child_def,
    });
    try defs.dir.writeFile(std.testing.io, .{
        .sub_path = "root.json",
        .data = w24_same_id_root_def,
    });
    var bundle = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, "root.json");
    defer bundle.deinit(allocator);
    try expectLaw(
        .w24_plancache_same_id_subplan_refusal,
        std.mem.eql(u8, bundle.def.id, bundle.def.imports[0].id),
    );
    try archiveBundle(scope, allocator, repo_root, "root.json", &bundle);
    try writeSingleRecordStore(
        scope,
        allocator,
        repo_root,
        "example/w24.jsonl",
        &bundle,
        "append",
        "{\"ok\":true}",
    );
    var params = try emptyParams(allocator);
    defer params.deinit(allocator);
    const unborrowed_err = try validateSlotErr(scope, allocator, repo_root, &bundle, &params, null);
    try expectSameError(.w24_plancache_same_id_subplan_refusal, null, unborrowed_err);
    const child_borrowed_err = try validateSlotErr(scope, allocator, repo_root, &bundle, &params, .{
        .definition_plan = &bundle.def.imports[0],
    });
    try expectSameError(.w24_plancache_same_id_subplan_refusal, unborrowed_err, child_borrowed_err);
}

test "simulator W25: parallel Pool enforces worker_index < workers across shrinking batches" {
    const allocator = std.testing.allocator;
    var pool = parallel.Pool.init(std.testing.io);
    defer pool.deinit();
    const Ctx = struct {
        limit: usize,
        violations: *std.atomic.Value(usize),
        marks: []usize,
    };
    const schedule = [_]usize{ 4, 2, 3, 2, 1, 4, 2 };
    var violations = std.atomic.Value(usize).init(0);
    for (schedule) |workers| {
        const count: usize = 256;
        const marks = try allocator.alloc(usize, count);
        defer allocator.free(marks);
        @memset(marks, 0);
        const ctx: Ctx = .{
            .limit = workers,
            .violations = &violations,
            .marks = marks,
        };
        pool.runChunks(count, 1, workers, ctx, struct {
            fn call(worker_index: usize, start: usize, end: usize, c: Ctx) void {
                if (worker_index >= c.limit) {
                    _ = c.violations.fetchAdd(1, .monotonic);
                }
                var spin: usize = 0;
                while (spin < 4096) : (spin += 1) std.atomic.spinLoopHint();
                for (start..end) |i| c.marks[i] += 1;
            }
        }.call);
        try expectLaw(.w25_parallel_pool_shrinking_worker_bound, violations.load(.acquire) == 0);
        for (marks) |m| {
            try expectLaw(.w25_parallel_pool_shrinking_worker_bound, m == 1);
        }
    }
}

test "simulator W26: null event_protocol fails closed in doctor and replay" {
    const allocator = std.testing.allocator;
    var scope_storage = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    const scope = &scope_storage;
    var defs = std.testing.tmpDir(.{});
    defer defs.cleanup();
    try defs.dir.writeFile(std.testing.io, .{ .sub_path = "def.json", .data = w23_protocol_def });
    var bundle = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, "def.json");
    defer bundle.deinit(allocator);
    var repo = std.testing.tmpDir(.{});
    defer repo.cleanup();
    const repo_root = try repo.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(repo_root);
    try archiveBundle(scope, allocator, repo_root, "def.json", &bundle);
    const w23_record =
        "{\"body\":{},\"body_digest\":\"sha256:" ++
        "44136fa355b3678a1146ad16f7e8649e94fb4fc21fe77e8310c060f61caaff8a\"," ++
        "\"event_digest\":\"sha256:" ++
        "0000000000000000000000000000000000000000000000000000000000000000\"," ++
        "\"kind\":\"created\",\"previous_digest\":null,\"sequence\":1}";
    try writeSingleRecordStore(
        scope,
        allocator,
        repo_root,
        "example/w23.jsonl",
        &bundle,
        "append",
        w23_record,
    );
    var params = try emptyParams(allocator);
    defer params.deinit(allocator);
    var report = try doctor.execute(
        scope,
        allocator,
        &bundle.def,
        &bundle.store,
        null,
        repo_root,
        &params,
    );
    defer report.deinit(allocator);
    try expectLaw(.w26_null_event_protocol_fail_closed, !report.healthy);
    try expectLaw(.w26_null_event_protocol_fail_closed, report.slots.len == 1);
    const code = report.slots[0].error_code orelse return error.TestUnexpectedResult;
    try expectLaw(
        .w26_null_event_protocol_fail_closed,
        std.mem.eql(u8, code, "HistoricalProtocolBindingMismatch"),
    );
}

const w27_body_request_input_def =
    \\{"schema":"ledger-artifact-definition/v1","id":"example/w27-plain-req","owner":"example",
    \\"requires":{"abi":"ledger-artifact-abi/v1","operators":["compare-and-append","event-materialization","exact-object"]},
    \\"parameters":{},"inputs":{"req":{"codec":"json","max_bytes":4096}},"canonicalization":{},
    \\"shape":{"documents":{"req":{"object":"exact","fields":{"extra":{},"body":{}}}}},
    \\"constraints":{"laws":[]},"identity":{},
    \\"storage":{"kind":"event-log","slots":{"events":{"path":"example/w27.jsonl","kind":"event-log","codec":"jsonl","max_bytes":65536}}},
    \\"operations":{"append":{"effects":[{"op":"compare-and-append","slot":"events","input":"req","event":{
    \\"mode":"plain","body_input_field":"body","field_order":["extra","body"],
    \\"body_order":["a_copy","b_missing","v"],
    \\"object_orders":[{"path":"/a_copy","fields":["allowed"]}],
    \\"fields":[{"field":"extra","input_field":"extra"}],
    \\"body_fields":[{"field":"a_copy","request_input":"extra"},{"field":"b_missing","request_input":"no_such_input"}]}}]}},
    \\"projections":{},
    \\"bounds":{"max_input_bytes":4096,"max_store_bytes":65536,"max_records":16,"max_output_bytes":4096,"max_diagnostics":8,"max_reducer_states":1}}
;

test "simulator W27: reconstructBodyPhase1Leaky resolves request_inputs before normalizing" {
    const allocator = std.testing.allocator;
    var scope_storage = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    const scope = &scope_storage;
    var defs = std.testing.tmpDir(.{});
    defer defs.cleanup();
    try defs.dir.writeFile(
        std.testing.io,
        .{ .sub_path = "def.json", .data = w27_body_request_input_def },
    );
    var bundle = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, "def.json");
    defer bundle.deinit(allocator);
    const mat = &bundle.store.operations[0].effects[0].event.?;
    const rec = "{\"extra\":{\"forbidden\":1},\"body\":{\"v\":1}}";
    try expectLaw(
        .w27_plain_body_request_input_precedence,
        protocol.plainFastReconstructSafe(mat, rec.len, 4096, true),
    );
    try expectPlainReconstructParity(allocator, mat, rec);
    var repo = std.testing.tmpDir(.{});
    defer repo.cleanup();
    const repo_root = try repo.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(repo_root);
    try archiveBundle(scope, allocator, repo_root, "def.json", &bundle);
    try writeSingleRecordStore(
        scope,
        allocator,
        repo_root,
        "example/w27.jsonl",
        &bundle,
        "append",
        rec,
    );
    var params = try emptyParams(allocator);
    defer params.deinit(allocator);
    const actual_err = try validateSlotErr(scope, allocator, repo_root, &bundle, &params, null);
    try expectSameError(
        .w27_plain_body_request_input_precedence,
        error.EventBodyRequestInputMissing,
        actual_err,
    );
}

test "simulator W28: fast_json leading-zero duplicate key parity across depth 0 and 256" {
    const allocator = std.testing.allocator;
    const cases = [_][]const u8{
        "{\"a\":1,\"a\":01}",
        "{\"a\":1,\"a\":-01}",
        "{\"a\":1,\"a\":00}",
        "{\"a\":1,\"a\":01.5}",
        "{\"a\":1,\"a\":01e2}",
    };
    for (cases) |sample| {
        try expectFastJsonErrorParity(allocator, sample);
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const fast_no_num: ?anyerror = if (fast_json.parseValueLeaky(
            arena.allocator(),
            sample,
            .{ .parse_numbers = false },
        )) |_| null else |err| err;
        try expectSameError(
            .w28_fast_json_leading_zero_duplicate_key_parity,
            error.DuplicateField,
            fast_no_num,
        );
        const deep = try nestedArraysAlloc(allocator, 256, sample);
        defer allocator.free(deep);
        try expectFastJsonErrorParity(allocator, deep);
    }
}

const w29_multi_required_sha256_def =
    \\{"schema":"ledger-artifact-definition/v1","id":"example/w29-multi-req","owner":"example",
    \\"requires":{"abi":"ledger-artifact-abi/v1","operators":["compare-and-append","exact-object","sha256"]},
    \\"parameters":{},"inputs":{"event":{"codec":"json","max_bytes":4096},"context":{"codec":"json","max_bytes":4096}},
    \\"canonicalization":{},
    \\"shape":{"documents":{"event":{"object":"exact","fields":{"payload":{"sha256":{"mode":"canonical-json","field":"/digest","field_input":"event","max_bytes":4096}},"digest":{}}},"context":{"object":"exact","fields":{"tag":{}}}}},
    \\"constraints":{"laws":[]},"identity":{},
    \\"storage":{"kind":"event-log","slots":{"events":{"path":"example/w29.jsonl","kind":"event-log","codec":"jsonl","max_bytes":65536}}},
    \\"operations":{"append":{"effects":[{"op":"compare-and-append","slot":"events","input":"event"}]}},
    \\"projections":{},
    \\"bounds":{"max_input_bytes":4096,"max_store_bytes":65536,"max_records":16,"max_output_bytes":4096,"max_diagnostics":8,"max_reducer_states":1}}
;

test "simulator W29: executeReplayParsed propagates hard rule errors when sibling required" {
    const allocator = std.testing.allocator;
    var scope_storage = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    const scope = &scope_storage;
    var defs = std.testing.tmpDir(.{});
    defer defs.cleanup();
    try defs.dir.writeFile(
        std.testing.io,
        .{ .sub_path = "def.json", .data = w29_multi_required_sha256_def },
    );
    var bundle = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, "def.json");
    defer bundle.deinit(allocator);
    const raw =
        "{\"digest\":\"sha256:" ++
        "0000000000000000000000000000000000000000000000000000000000000000\"," ++
        "\"payload\":12e9223372036854775807}";
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const parsed = try fast_json.parseValueLeaky(
        arena.allocator(),
        raw,
        .{ .parse_numbers = false },
    );
    const fast_err: ?anyerror = if (validation.executeReplayParsed(
        allocator,
        &bundle.val,
        bundle.store.operations[0].effects[0].input_index,
        raw.len,
        parsed,
    )) |_| null else |err| err;
    try expectSameError(.w29_execute_replay_parsed_hard_rule_error, error.InvalidNumber, fast_err);
    var repo = std.testing.tmpDir(.{});
    defer repo.cleanup();
    const repo_root = try repo.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(repo_root);
    try archiveBundle(scope, allocator, repo_root, "def.json", &bundle);
    try writeSingleRecordStore(
        scope,
        allocator,
        repo_root,
        "example/w29.jsonl",
        &bundle,
        "append",
        raw,
    );
    var params = try emptyParams(allocator);
    defer params.deinit(allocator);
    const replay_err = try validateSlotErr(scope, allocator, repo_root, &bundle, &params, null);
    try expectSameError(
        .w29_execute_replay_parsed_hard_rule_error,
        error.InvalidNumber,
        replay_err,
    );
}

const w30_exact_literal_def =
    \\{"schema":"ledger-artifact-definition/v1","id":"example/w30-lit","owner":"example",
    \\"requires":{"abi":"ledger-artifact-abi/v1","operators":["compare-and-append","event-materialization","exact-object"]},
    \\"parameters":{},"inputs":{"req":{"codec":"json","max_bytes":4096}},"canonicalization":{},
    \\"shape":{"documents":{"req":{"object":"exact","fields":{"body":{},"tiny":{},"exact":{}}}}},
    \\"constraints":{"laws":[]},"identity":{},
    \\"storage":{"kind":"event-log","slots":{"events":{"path":"example/w30.jsonl","kind":"event-log","codec":"jsonl","max_bytes":65536}}},
    \\"operations":{"append":{"effects":[{"op":"compare-and-append","slot":"events","input":"req","event":{
    \\"mode":"plain","body_input_field":"body","field_order":["v","body"],"fields":[{"field":"v","literal":1}],
    \\"request_literals":[{"field":"tiny","literal":1e-200},{"field":"exact","literal":0.12345678901234568}]}}]}},
    \\"projections":{},
    \\"bounds":{"max_input_bytes":4096,"max_store_bytes":65536,"max_records":16,"max_output_bytes":4096,"max_diagnostics":8,"max_reducer_states":1}}
;

test "simulator W30a: plainFastReconstructSafe rejects chained mode even with safe literals" {
    const allocator = std.testing.allocator;
    var defs = std.testing.tmpDir(.{});
    defer defs.cleanup();
    try defs.dir.writeFile(
        std.testing.io,
        .{ .sub_path = "def.json", .data = w30_exact_literal_def },
    );
    var bundle = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, "def.json");
    defer bundle.deinit(allocator);
    var chained_mat = bundle.store.operations[0].effects[0].event.?;
    chained_mat.mode = .chained;
    chained_mat.request_literals = &.{};
    try expectLaw(
        .w30_protocol_plain_boundary_and_oom_parity,
        !protocol.plainFastReconstructSafe(&chained_mat, 16, 4096, true),
    );
}

test "simulator W30b: reconstructPlainInputValueLeaky preserves exact decimal and tiny literals" {
    const allocator = std.testing.allocator;
    var defs = std.testing.tmpDir(.{});
    defer defs.cleanup();
    try defs.dir.writeFile(
        std.testing.io,
        .{ .sub_path = "def.json", .data = w30_exact_literal_def },
    );
    var bundle = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, "def.json");
    defer bundle.deinit(allocator);
    const mat = &bundle.store.operations[0].effects[0].event.?;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const ev = try fast_json.parseValueLeaky(
        arena.allocator(),
        "{\"v\":1,\"body\":{\"ok\":1}}",
        .{},
    );
    const input = try protocol.reconstructPlainInputValueLeaky(arena.allocator(), null, mat, ev);
    const rec = input.value;
    const tiny = rec.object.get("tiny") orelse return error.TestUnexpectedResult;
    var num_buf: [128]u8 = undefined;
    try expectLaw(
        .w30_protocol_plain_boundary_and_oom_parity,
        definition_core.exact_number.fromValue(tiny, &num_buf) != null,
    );
    const canon = try definition_core.canonical_json.canonicalJsonAlloc(allocator, rec);
    defer allocator.free(canon);
    try expectLaw(
        .w30_protocol_plain_boundary_and_oom_parity,
        std.mem.indexOf(u8, canon, "\"exact\":0.12345678901234568") != null,
    );
}

test "simulator W30c: canonicalPlainStoredEventAlloc maps Allocating WriteFailed to OutOfMemory" {
    const allocator = std.testing.allocator;
    var defs = std.testing.tmpDir(.{});
    defer defs.cleanup();
    try defs.dir.writeFile(
        std.testing.io,
        .{ .sub_path = "def.json", .data = w30_exact_literal_def },
    );
    var bundle = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, "def.json");
    defer bundle.deinit(allocator);
    const mat = &bundle.store.operations[0].effects[0].event.?;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const ev = try fast_json.parseValueLeaky(
        arena.allocator(),
        "{\"v\":1,\"body\":{\"ok\":1}}",
        .{},
    );
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    const oom_err: ?anyerror = if (protocol.canonicalPlainStoredEventAlloc(
        failing.allocator(),
        mat,
        ev,
    )) |bytes| blk: {
        failing.allocator().free(bytes);
        break :blk null;
    } else |err| err;
    try expectSameError(
        .w30_protocol_plain_boundary_and_oom_parity,
        error.OutOfMemory,
        oom_err,
    );
}

const w31_recovery_tiny_def =
    \\{"schema":"ledger-artifact-definition/v1","id":"example/w31-rec-tiny","owner":"example",
    \\"requires":{"abi":"ledger-artifact-abi/v1","operators":["compare-and-append","event-materialization","exact-object","export","sha256"]},
    \\"parameters":{},"inputs":{"submission":{"codec":"json","max_bytes":4096}},"canonicalization":{},
    \\"shape":{"documents":{"submission":{"object":"exact","fields":{"tiny":{},"record":{"object":"exact","fields":{"subject":{"object":"exact","fields":{"a":{},"b":{},"c":{}}}}}}}}},
    \\"constraints":{"laws":[]},"identity":{},"storage":{"kind":"event-log","slots":{"events":{"path":"example/w31.jsonl","kind":"event-log","codec":"jsonl","max_bytes":65536}}},
    \\"operations":{"capture":{"effects":[{"op":"compare-and-append","slot":"events","input":"submission","event":{
    \\"mode":"plain","body_input_field":"record","field_order":["event","digest","record"],"body_order":["subject"],
    \\"object_orders":[{"path":"/subject","fields":["c","b","a"]}],
    \\"fields":[{"field":"event","literal":"cap"},{"field":"digest","derived":"digest"}],
    \\"request_literals":[{"field":"tiny","literal":1e-200}],
    \\"derive":[{"name":"digest","op":"sha256","encoding":"hex","fragments":[{"input_json":"/record/subject"}],"max_bytes":4096}]}}]}},
    \\"projections":{"all":{"slot":"events","pipeline":[{"op":"export","path":"/record"}]}},
    \\"bounds":{"max_input_bytes":4096,"max_store_bytes":65536,"max_records":16,"max_output_bytes":4096,"max_diagnostics":8,"max_reducer_states":1}}
;

test "simulator W31a: direct plain value matches 1e-7 input_json derivation" {
    const allocator = std.testing.allocator;
    var defs = std.testing.tmpDir(.{});
    defer defs.cleanup();
    try defs.dir.writeFile(
        std.testing.io,
        .{ .sub_path = "def.json", .data = w16_literal_sci_def },
    );
    var bundle = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, "def.json");
    defer bundle.deinit(allocator);
    const mat = &bundle.store.operations[0].effects[0].event.?;
    const good_hex = try sha256HexAlloc(allocator, "0.0000001");
    defer allocator.free(good_hex);
    const good_ev = try std.fmt.allocPrint(
        allocator,
        "{{\"event\":\"cap\",\"digest\":\"{s}\",\"record\":{{\"rate\":\"tiny\"}}}}",
        .{good_hex},
    );
    defer allocator.free(good_ev);
    const forged_hex = try sha256HexAlloc(allocator, "1e-7");
    defer allocator.free(forged_hex);
    const forged_ev = try std.fmt.allocPrint(
        allocator,
        "{{\"event\":\"cap\",\"digest\":\"{s}\",\"record\":{{\"rate\":\"tiny\"}}}}",
        .{forged_hex},
    );
    defer allocator.free(forged_ev);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const good_val = try fast_json.parseValueLeaky(arena.allocator(), good_ev, .{});
    const slow_good = try protocol.reconstructPlainInputAlloc(allocator, null, mat, good_val);
    defer allocator.free(slow_good);
    const fast_good = try protocol.reconstructPlainInputValueLeaky(
        arena.allocator(),
        null,
        mat,
        good_val,
    );
    const rate = fast_good.value.object.get("record").?.object.get("rate").?;
    var num_buf: [128]u8 = undefined;
    try expectLaw(
        .w31_protocol_direct_plain_value_parity,
        definition_core.exact_number.fromValue(rate, &num_buf) != null,
    );
    const forged_val = try fast_json.parseValueLeaky(arena.allocator(), forged_ev, .{});
    const forged_err: ?anyerror = if (protocol.reconstructPlainInputValueLeaky(
        arena.allocator(),
        null,
        mat,
        forged_val,
    )) |_| null else |err| err;
    try expectSameError(
        .w31_protocol_direct_plain_value_parity,
        error.EventDerivedValueMismatch,
        forged_err,
    );
}

test "simulator W31b: direct plain value preserves 1e-200 on canonical recovery" {
    const allocator = std.testing.allocator;
    var defs = std.testing.tmpDir(.{});
    defer defs.cleanup();
    try defs.dir.writeFile(
        std.testing.io,
        .{ .sub_path = "def.json", .data = w31_recovery_tiny_def },
    );
    var bundle = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, "def.json");
    defer bundle.deinit(allocator);
    const mat = &bundle.store.operations[0].effects[0].event.?;
    const canon_hex = try sha256HexAlloc(allocator, "{\"a\":1,\"b\":2,\"c\":3}");
    defer allocator.free(canon_hex);
    const ev_json = try std.fmt.allocPrint(
        allocator,
        "{{\"event\":\"cap\",\"digest\":\"{s}\"," ++
            "\"record\":{{\"subject\":{{\"c\":3,\"b\":2,\"a\":1}}}}}}",
        .{canon_hex},
    );
    defer allocator.free(ev_json);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const ev_val = try fast_json.parseValueLeaky(arena.allocator(), ev_json, .{});
    const input = try protocol.reconstructPlainInputValueLeaky(
        arena.allocator(),
        null,
        mat,
        ev_val,
    );
    const rec = input.value;
    const tiny = rec.object.get("tiny") orelse return error.TestUnexpectedResult;
    var num_buf: [128]u8 = undefined;
    try expectLaw(
        .w31_protocol_direct_plain_value_parity,
        definition_core.exact_number.fromValue(tiny, &num_buf) != null,
    );
}

test "simulator W31c: direct plain value validates leaves and unparsed numbers" {
    const allocator = std.testing.allocator;
    var defs = std.testing.tmpDir(.{});
    defer defs.cleanup();
    try defs.dir.writeFile(
        std.testing.io,
        .{ .sub_path = "def.json", .data = w30_exact_literal_def },
    );
    var bundle = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, "def.json");
    defer bundle.deinit(allocator);
    var safe_mat = bundle.store.operations[0].effects[0].event.?;
    safe_mat.request_literals = &.{};
    try expectLaw(
        .w31_protocol_direct_plain_value_parity,
        protocol.plainFastReconstructSafe(&safe_mat, 64, 4096, true),
    );
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const ev_unparsed = try fast_json.parseValueLeaky(
        arena.allocator(),
        "{\"v\":1,\"body\":{\"ok\":1.0}}",
        .{ .parse_numbers = false },
    );
    const rec = try protocol.reconstructPlainInputValueLeaky(
        arena.allocator(),
        null,
        &safe_mat,
        ev_unparsed,
    );
    const ok_val = rec.value.object.get("body").?.object.get("ok").?;
    try expectLaw(
        .w31_protocol_direct_plain_value_parity,
        ok_val == .integer or
            (ok_val == .number_string and
                std.json.Scanner.isNumberFormattedLikeAnInteger(ok_val.number_string)),
    );
    try verifyW31cInvalidLeaf(
        arena.allocator(),
        &safe_mat,
        .{ .string = "\xff" },
        error.InvalidUtf8,
    );
    try verifyW31cInvalidLeaf(
        arena.allocator(),
        &safe_mat,
        .{ .float = std.math.nan(f64) },
        error.NonFiniteNumber,
    );
}

fn verifyW31cInvalidLeaf(
    scratch: std.mem.Allocator,
    mat: *const storage.EventMaterialization,
    leaf: std.json.Value,
    expected: anyerror,
) !void {
    var bad_body: std.json.ObjectMap = .empty;
    try bad_body.put(scratch, "bad", leaf);
    var bad_ev: std.json.ObjectMap = .empty;
    try bad_ev.put(scratch, "v", .{ .integer = 1 });
    try bad_ev.put(scratch, "body", .{ .object = bad_body });
    const actual: ?anyerror = if (protocol.reconstructPlainInputValueLeaky(
        scratch,
        null,
        mat,
        .{ .object = bad_ev },
    )) |_| null else |err| err;
    try expectSameError(.w31_protocol_direct_plain_value_parity, expected, actual);
}

const recovered_size_def =
    \\{"schema":"ledger-artifact-definition/v1","id":"example/w99","owner":"example",
    \\"requires":{"abi":"ledger-artifact-abi/v1","operators":["compare-and-append",
    \\"event-materialization","exact-object","export","sha1"]},
    \\"parameters":{},"inputs":{"submission":{"codec":"json","max_bytes":550}},
    \\"canonicalization":{},"shape":{"documents":{"submission":{"object":"exact","fields":{
    \\"record":{"object":"exact","fields":{"context":{"object":"exact","fields":{
    \\"branch":{},"note":{},"repo":{}}}}}}}}},
    \\"constraints":{"laws":[]},"identity":{},"storage":{"kind":"event-log","slots":{
    \\"events":{"path":"example/w99.jsonl","kind":"event-log","codec":"jsonl",
    \\"max_bytes":65536}}},"operations":{"capture":{"effects":[{"op":"compare-and-append",
    \\"slot":"events","input":"submission","event":{"mode":"plain",
    \\"body_input_field":"record","escape_non_ascii":true,
    \\"field_order":["event","record"],"body_order":["context","fp"],
    \\"object_orders":[{"path":"/context","fields":["repo","branch","note"]}],
    \\"fields":[{"field":"event","literal":"cap"}],
    \\"derive":[{"name":"fp","op":"sha1","encoding":"hex","prefix_bytes":16,
    \\"fragments":[{"input_json":"/record/context"}],"max_bytes":4096}],
    \\"body_fields":[{"field":"fp","derived":"fp"}]}}]}},
    \\"projections":{"all":{"slot":"events","pipeline":[{"op":"export","path":"/record"}]}},
    \\"bounds":{"max_input_bytes":550,"max_store_bytes":65536,"max_records":16,
    \\"max_output_bytes":4096,"max_diagnostics":8,"max_reducer_states":1}}
;

fn recoveredSizeLine(arena: std.mem.Allocator, count: usize, sorted: bool) ![]u8 {
    const raw = try arena.alloc([2]u8, count);
    @memset(raw, "\u{e9}".*);
    const escaped = try arena.alloc([6]u8, count);
    @memset(escaped, "\\u00E9".*);
    const note = std.mem.sliceAsBytes(raw);
    const source = if (sorted)
        try std.fmt.allocPrint(
            arena,
            "{{\"branch\":\"b\",\"note\":\"{s}\",\"repo\":\"r\"}}",
            .{note},
        )
    else
        try std.fmt.allocPrint(
            arena,
            "{{\"repo\":\"r\",\"branch\":\"b\",\"note\":\"{s}\"}}",
            .{note},
        );
    var digest: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(source, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return std.fmt.allocPrint(
        arena,
        "{{\"event\":\"cap\",\"record\":{{\"context\":{{\"repo\":\"r\",\"branch\":\"b\"," ++
            "\"note\":\"{s}\"}},\"fp\":\"{s}\"}}}}",
        .{ std.mem.sliceAsBytes(escaped), hex[0..16] },
    );
}

fn recoveredSizeIsValid(allocator: std.mem.Allocator, count: usize, sorted: bool) !bool {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var scope = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    var defs = std.testing.tmpDir(.{});
    defer defs.cleanup();
    var repo = std.testing.tmpDir(.{});
    defer repo.cleanup();
    const root = try repo.dir.realPathFileAlloc(std.testing.io, ".", arena);
    try defs.dir.writeFile(
        std.testing.io,
        .{ .sub_path = "def.json", .data = recovered_size_def },
    );
    var bundle = try CompiledBundle.init(std.testing.io, allocator, &defs.dir, "def.json");
    defer bundle.deinit(allocator);
    try archiveBundle(&scope, allocator, root, "def.json", &bundle);
    const line = try recoveredSizeLine(arena, count, sorted);
    const path = "example/w99.jsonl";
    try writeSingleRecordStore(&scope, allocator, root, path, &bundle, "capture", line);
    var params = try emptyParams(allocator);
    defer params.deinit(allocator);
    var state: ?protocol.ReplayState = null;
    const want = oracleLineErr(allocator, &bundle, "capture", line, true, &state, &params);
    const got = try validateSlotErr(&scope, allocator, root, &bundle, &params, null);
    try std.testing.expectEqual(want, got);
    return got == null;
}

test "recovered canonical inputs keep their own size at the input limit" {
    const allocator = std.testing.allocator;
    for ([_]bool{ true, false }) |sorted| {
        var accepted: usize = 0;
        var rejected: usize = 0;
        for ([_]usize{ 78, 236 }) |first| for (first..first + 14) |count| {
            if (try recoveredSizeIsValid(allocator, count, sorted)) {
                accepted += 1;
            } else {
                rejected += 1;
            }
        };
        try std.testing.expect(accepted != 0 and rejected != 0);
        // Escaped, 91 characters exceed the limit; as canonical bytes they do not.
        try std.testing.expectEqual(sorted, try recoveredSizeIsValid(allocator, 91, sorted));
    }
}
