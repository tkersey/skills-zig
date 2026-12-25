const std = @import("std");
const storage_root = @import("storage_root");
const definition_core = @import("definition_core");
const durable_store = @import("durable_store");
const custody = @import("custody.zig");
const definition = @import("definition.zig");
const definition_archive = @import("definition_archive.zig");
const fast_json = @import("fast_json.zig");
const materialization = @import("materialization.zig");
const parallel = @import("parallel.zig");
const protocol = @import("protocol.zig");
const revision_archive = @import("revision_archive.zig");
const segmented_event_log = @import("segmented_event_log.zig");
const storage = @import("storage.zig");
const validation = @import("validation.zig");

pub const max_historical_definition_versions: usize = 128;
pub const max_historical_definition_bytes: usize = 16 * 1024 * 1024;

pub const CurrentPlans = struct {
    definition_plan: *const definition.Plan,
    validation_plan: ?*const validation.Plan = null,
    storage_plan: ?*const storage.Plan = null,
    protocol_plan: ?*const protocol.Plan = null,
};

const ArchivedPlan = struct {
    digest: []u8,
    archive: definition_archive.Loaded,
    owned_definition_plan: ?definition.Plan = null,
    owned_validation_plan: ?validation.Plan = null,
    owned_storage_plan: ?storage.Plan = null,
    owned_protocol_plan: ?protocol.Plan = null,
    borrowed_definition_plan: ?*const definition.Plan = null,
    borrowed_validation_plan: ?*const validation.Plan = null,
    borrowed_storage_plan: ?*const storage.Plan = null,
    borrowed_protocol_plan: ?*const protocol.Plan = null,

    fn definitionPlan(self: *const ArchivedPlan) *const definition.Plan {
        return self.borrowed_definition_plan orelse &self.owned_definition_plan.?;
    }

    fn validationPlan(self: *const ArchivedPlan) *const validation.Plan {
        return self.borrowed_validation_plan orelse &self.owned_validation_plan.?;
    }

    fn storagePlan(self: *const ArchivedPlan) *const storage.Plan {
        return self.borrowed_storage_plan orelse &self.owned_storage_plan.?;
    }

    fn protocolPlan(self: *const ArchivedPlan) ?*const protocol.Plan {
        if (self.borrowed_protocol_plan) |plan| return plan;
        if (self.owned_protocol_plan) |*plan| return plan;
        return null;
    }

    fn deinit(self: *ArchivedPlan, allocator: std.mem.Allocator) void {
        allocator.free(self.digest);
        if (self.owned_protocol_plan) |*plan| plan.deinit(allocator);
        if (self.owned_storage_plan) |*plan| plan.deinit(allocator);
        if (self.owned_validation_plan) |*plan| plan.deinit(allocator);
        if (self.owned_definition_plan) |*plan| plan.deinit(allocator);
        self.archive.deinit(allocator);
        self.* = undefined;
    }
};

const PlanCache = struct {
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    repo_root: []const u8,
    definition_id: []const u8,
    current: ?CurrentPlans = null,
    plans: std.ArrayList(ArchivedPlan) = .empty,
    indices: std.StringHashMapUnmanaged(usize) = .empty,
    definition_bytes: usize = 0,
    mutation_epoch: u64 = 0,
    rolling: bool = false,

    fn contains(self: *const PlanCache, digest: []const u8) bool {
        return self.indices.contains(digest);
    }

    fn deinit(self: *PlanCache) void {
        self.indices.deinit(self.allocator);
        for (self.plans.items) |*plan| plan.deinit(self.allocator);
        self.plans.deinit(self.allocator);
        self.* = undefined;
    }

    fn get(self: *PlanCache, digest: []const u8) !*const ArchivedPlan {
        if (self.indices.get(digest)) |index| {
            return &self.plans.items[index];
        }
        var archive = try definition_archive.load(
            self.scope,
            self.allocator,
            self.repo_root,
            digest,
        );
        var archive_owned = true;
        errdefer if (archive_owned) archive.deinit(self.allocator);
        if (!std.mem.eql(u8, archive.definition_id, self.definition_id)) {
            return error.DefinitionArchiveOwnerMismatch;
        }
        const archive_bytes = archive.closure.total_definition_bytes;
        const evictions = try self.evictionsFor(archive_bytes);
        var prepared = try self.compileArchive(archive, digest);
        archive_owned = false;
        errdefer prepared.deinit(self.allocator);
        try self.plans.ensureUnusedCapacity(self.allocator, 1);
        try self.indices.ensureUnusedCapacity(self.allocator, 1);
        // Reserve both owners before eviction, transfer, or index publication.
        for (0..evictions) |_| self.evictOldest();
        const index = self.plans.items.len;
        self.plans.appendAssumeCapacity(prepared);
        self.indices.putAssumeCapacityNoClobber(prepared.digest, index);
        self.definition_bytes += archive_bytes;
        self.mutation_epoch += 1;
        std.debug.assert(self.definition_bytes <= max_historical_definition_bytes);
        return &self.plans.items[index];
    }

    fn evictionsFor(self: *const PlanCache, archive_bytes: usize) !usize {
        if (archive_bytes > max_historical_definition_bytes) {
            return error.HistoricalDefinitionBytesBoundExceeded;
        }
        var evictions: usize = 0;
        var retained_bytes = self.definition_bytes;
        if (self.rolling) {
            while (self.plans.items.len - evictions >=
                max_historical_definition_versions or
                archive_bytes > max_historical_definition_bytes - retained_bytes)
            {
                std.debug.assert(evictions < self.plans.items.len);
                const oldest_bytes =
                    self.plans.items[evictions].archive.closure.total_definition_bytes;
                retained_bytes -= oldest_bytes;
                evictions += 1;
            }
        } else if (self.plans.items.len >=
            max_historical_definition_versions)
        {
            return error.HistoricalDefinitionVersionBoundExceeded;
        }
        if (archive_bytes > max_historical_definition_bytes - retained_bytes) {
            return error.HistoricalDefinitionBytesBoundExceeded;
        }
        return evictions;
    }

    fn compileArchive(
        self: *const PlanCache,
        archive: definition_archive.Loaded,
        digest: []const u8,
    ) !ArchivedPlan {
        if (self.current) |cur| {
            if (canBorrowCurrentPlan(cur, &archive, digest)) {
                return self.borrowOrCompileCurrentArchive(archive, digest, cur);
            }
        }
        var definition_plan = try definition.compileAdmitted(
            self.allocator,
            &archive.closure,
            archive.entry_path,
            .archived,
        );
        errdefer definition_plan.deinit(self.allocator);
        var validation_plan = try validation.compileAdmitted(
            self.allocator,
            &definition_plan,
            .archived,
        );
        errdefer validation_plan.deinit(self.allocator);
        var storage_plan = try storage.compile(
            self.allocator,
            &definition_plan,
        );
        errdefer storage_plan.deinit(self.allocator);
        var protocol_plan = try protocol.compile(
            self.allocator,
            &definition_plan,
            &storage_plan,
        );
        errdefer if (protocol_plan) |*plan| plan.deinit(self.allocator);
        const owned_digest = try self.allocator.dupe(u8, digest);
        errdefer self.allocator.free(owned_digest);
        return .{
            .digest = owned_digest,
            .archive = archive,
            .owned_definition_plan = definition_plan,
            .owned_validation_plan = validation_plan,
            .owned_storage_plan = storage_plan,
            .owned_protocol_plan = protocol_plan,
        };
    }

    fn borrowOrCompileCurrentArchive(
        self: *const PlanCache,
        archive: definition_archive.Loaded,
        digest: []const u8,
        cur: CurrentPlans,
    ) !ArchivedPlan {
        var owned_validation = if (cur.validation_plan == null)
            try validation.compileAdmitted(self.allocator, cur.definition_plan, .archived)
        else
            null;
        errdefer if (owned_validation) |*plan| plan.deinit(self.allocator);
        var owned_storage = if (cur.storage_plan == null)
            try storage.compile(self.allocator, cur.definition_plan)
        else
            null;
        errdefer if (owned_storage) |*plan| plan.deinit(self.allocator);
        const active_storage = cur.storage_plan orelse &owned_storage.?;
        const can_borrow_protocol =
            cur.protocol_plan != null and protocol.isConfigured(cur.definition_plan);
        var owned_protocol = if (!can_borrow_protocol)
            try protocol.compile(self.allocator, cur.definition_plan, active_storage)
        else
            null;
        errdefer if (owned_protocol) |*plan| plan.deinit(self.allocator);
        const owned_digest = try self.allocator.dupe(u8, digest);
        errdefer self.allocator.free(owned_digest);
        return .{
            .digest = owned_digest,
            .archive = archive,
            .owned_validation_plan = owned_validation,
            .owned_storage_plan = owned_storage,
            .owned_protocol_plan = owned_protocol,
            .borrowed_definition_plan = cur.definition_plan,
            .borrowed_validation_plan = cur.validation_plan,
            .borrowed_storage_plan = cur.storage_plan,
            .borrowed_protocol_plan = if (can_borrow_protocol) cur.protocol_plan else null,
        };
    }

    fn canBorrowCurrentPlan(
        cur: CurrentPlans,
        archive: *const definition_archive.Loaded,
        digest: []const u8,
    ) bool {
        if (!std.mem.eql(u8, digest, &cur.definition_plan.closure_digest)) return false;
        if (!std.mem.eql(u8, cur.definition_plan.id, archive.definition_id)) return false;
        return archive.closure.files.len == 1 and cur.definition_plan.imports.len == 0;
    }

    fn evictOldest(self: *PlanCache) void {
        std.debug.assert(self.rolling);
        std.debug.assert(self.plans.items.len != 0);
        const oldest = &self.plans.items[0];
        const archive_bytes = oldest.archive.closure.total_definition_bytes;
        std.debug.assert(self.indices.remove(oldest.digest));
        var removed = self.plans.orderedRemove(0);
        var values = self.indices.valueIterator();
        while (values.next()) |index| {
            std.debug.assert(index.* > 0);
            index.* -= 1;
        }
        std.debug.assert(archive_bytes <= self.definition_bytes);
        self.definition_bytes -= archive_bytes;
        removed.deinit(self.allocator);
    }
};

pub fn validateSegmentedHistoryArchives(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    repo_root: []const u8,
    definition_id: []const u8,
    snapshot: *const segmented_event_log.Snapshot,
) !void {
    var cache = PlanCache{
        .scope = scope,
        .allocator = allocator,
        .repo_root = repo_root,
        .definition_id = definition_id,
        .rolling = true,
    };
    defer cache.deinit();
    var history = segmented_event_log.BindingHistoryIterator{
        .allocator = allocator,
        .snapshot = snapshot,
    };
    while (try history.next()) |bytes| {
        defer allocator.free(bytes);
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            var parsed = std.json.parseFromSlice(
                std.json.Value,
                allocator,
                line,
                .{ .duplicate_field_behavior = .@"error" },
            ) catch return error.InvalidSegmentedBindingHistory;
            defer parsed.deinit();
            if (parsed.value != .object) {
                return error.InvalidSegmentedBindingHistory;
            }
            const digest = definition_core.json.requiredString(
                parsed.value.object,
                "definition_digest",
            ) catch return error.InvalidSegmentedBindingHistory;
            _ = cache.get(digest) catch |err| switch (err) {
                error.FileNotFound => return error.HistoricalDefinitionMissing,
                else => return err,
            };
        }
    }
    try history.finish();
}

pub fn validateSegmentedHistory(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    repo_root: []const u8,
    definition_id: []const u8,
    slot: storage.ResolvedSlot,
    snapshot: *const segmented_event_log.Snapshot,
    parameters: *const definition_core.parameters.Bindings,
    protocol_required: bool,
) !void {
    var observer: IgnoreRecords = .{};
    var stats = try validateSegmentedHistoryObserved(
        scope,
        allocator,
        repo_root,
        definition_id,
        slot,
        snapshot,
        parameters,
        protocol_required,
        &observer,
    );
    defer stats.deinit(allocator);
}

pub fn validateSegmentedHistoryObserved(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    repo_root: []const u8,
    definition_id: []const u8,
    slot: storage.ResolvedSlot,
    snapshot: *const segmented_event_log.Snapshot,
    parameters: *const definition_core.parameters.Bindings,
    protocol_required: bool,
    observer: anytype,
) !Stats {
    if (!snapshot.head.checkpoint_exists) {
        return error.SegmentedReplayCheckpointMissing;
    }
    var cache = PlanCache{
        .scope = scope,
        .allocator = allocator,
        .repo_root = repo_root,
        .definition_id = definition_id,
        .rolling = true,
    };
    defer cache.deinit();
    var genesis_head = try segmented_event_log.Head.init(
        allocator,
        slot.relative_path,
    );
    defer genesis_head.deinit(allocator);
    const genesis_revision = try genesis_head.revisionAlloc(allocator);
    defer allocator.free(genesis_revision);
    var rows = HistoryRowCursor.init(
        allocator,
        snapshot,
        definition_id,
        slot,
        genesis_revision,
    );
    defer rows.deinit();
    var validator = StreamEventValidator{
        .allocator = allocator,
        .worker_allocator = parallel.LockedAllocator.init(cache.scope.fs.io, allocator),
        .scratch_arena = std.heap.ArenaAllocator.init(allocator),
        .pool = parallel.Pool.init(cache.scope.fs.io),
        .cache = &cache,
        .slot = slot,
        .history_rows = &rows,
        .parameters = parameters,
        .protocol_required = protocol_required,
        .lifetime_protocol = true,
        .max_records = std.math.maxInt(usize),
        .observer = eraseReplayObserver(observer),
        .checkpoint_records = std.math.cast(
            usize,
            snapshot.head.checkpoint_event_records,
        ) orelse return error.CurrentStoreRecordBoundsExceeded,
        .checkpoint_bytes = snapshot.checkpoint_bytes,
    };
    defer validator.deinitResources();
    return finishSegmentedHistory(allocator, slot, snapshot, &rows, &validator, &cache);
}

fn finishSegmentedHistory(
    allocator: std.mem.Allocator,
    slot: storage.ResolvedSlot,
    snapshot: *const segmented_event_log.Snapshot,
    rows: *HistoryRowCursor,
    validator: *StreamEventValidator,
    cache: *PlanCache,
) !Stats {
    defer if (validator.protocol_state) |*state| state.deinit(allocator);
    if (validator.checkpoint_records.? == 0) {
        try validator.verifyCheckpoint();
    }
    try replaySegmentedEvents(allocator, slot.relative_path, snapshot, validator);
    try rows.finish();
    if (validator.record_offset != snapshot.head.total_event_records or
        validator.raw_bytes_observed != snapshot.head.total_event_bytes or
        !validator.checkpoint_verified or validator.protocol_state == null)
    {
        return error.SegmentedHistoryMismatch;
    }
    const state = validator.protocol_state;
    validator.protocol_state = null;
    return .{
        .records_validated = validator.record_offset,
        .definition_versions = cache.plans.items.len,
        .protocol_state = state,
        .append_context = null,
    };
}

fn replaySegmentedEvents(
    allocator: std.mem.Allocator,
    relative_path: []const u8,
    snapshot: *const segmented_event_log.Snapshot,
    validator: *StreamEventValidator,
) !void {
    var events = segmented_event_log.EventHistoryIterator{
        .allocator = allocator,
        .snapshot = snapshot,
    };
    while (try events.next()) |bytes| {
        defer allocator.free(bytes);
        if (bytes.len == 0) continue;
        var summary = scanSegmentBytes(
            allocator,
            relative_path,
            bytes,
            .{
                .context = validator,
                .visitFn = StreamEventValidator.visit,
                .rawFn = StreamEventValidator.observeRaw,
            },
        ) catch |err| {
            try validator.flushBatch();
            return err;
        };
        defer summary.deinit(allocator);
        try validator.flushBatch();
        validator.record_offset = std.math.add(
            usize,
            validator.record_offset,
            summary.record_count,
        ) catch return error.CurrentStoreRecordBoundsExceeded;
        validator.extent_offset = std.math.add(
            usize,
            validator.extent_offset,
            summary.extent_bytes,
        ) catch return error.CurrentStoreBoundsExceeded;
    }
    try events.finish();
}

pub const Stats = struct {
    records_validated: usize,
    definition_versions: usize,
    protocol_state: ?protocol.ReplayState,
    append_context: ?durable_store.EventAppendContext = null,

    pub fn deinit(self: *Stats, allocator: std.mem.Allocator) void {
        if (self.protocol_state) |*state| state.deinit(allocator);
        self.* = undefined;
    }

    pub fn takeProtocolState(self: *Stats) ?protocol.ReplayState {
        const result = self.protocol_state;
        self.protocol_state = null;
        return result;
    }
};

const IgnoreRecords = struct {
    pub fn observe(_: *@This(), _: std.json.Value) !void {}
};

fn notifyObserver(
    observer: anytype,
    value: std.json.Value,
    raw: []const u8,
    replay_state: ?*const protocol.ReplayState,
    historical_plan: ?*const protocol.Plan,
) !void {
    const Observer = @TypeOf(observer.*);
    if (@hasDecl(Observer, "observeReplay")) {
        try observer.observeReplay(value, raw, replay_state, historical_plan);
    } else {
        try observer.observe(value);
    }
}

pub fn validateSlot(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    repo_root: []const u8,
    definition_id: []const u8,
    slot: storage.ResolvedSlot,
    snapshot: *const custody.SlotSnapshot,
    parameters: *const definition_core.parameters.Bindings,
    current_max_records: usize,
    protocol_required: bool,
) !Stats {
    var observer: IgnoreRecords = .{};
    return validateSlotObserved(
        scope,
        allocator,
        repo_root,
        definition_id,
        slot,
        snapshot,
        parameters,
        current_max_records,
        protocol_required,
        &observer,
    );
}

pub fn validateSlotWithPlans(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    repo_root: []const u8,
    definition_id: []const u8,
    slot: storage.ResolvedSlot,
    snapshot: *const custody.SlotSnapshot,
    parameters: *const definition_core.parameters.Bindings,
    current_max_records: usize,
    protocol_required: bool,
    current: ?CurrentPlans,
) !Stats {
    var observer: IgnoreRecords = .{};
    return validateSlotObservedWithPlans(
        scope,
        allocator,
        repo_root,
        definition_id,
        slot,
        snapshot,
        parameters,
        current_max_records,
        protocol_required,
        current,
        &observer,
    );
}

pub fn validateSlotObserved(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    repo_root: []const u8,
    definition_id: []const u8,
    slot: storage.ResolvedSlot,
    snapshot: *const custody.SlotSnapshot,
    parameters: *const definition_core.parameters.Bindings,
    current_max_records: usize,
    protocol_required: bool,
    observer: anytype,
) !Stats {
    return validateSlotObservedWithPlans(
        scope,
        allocator,
        repo_root,
        definition_id,
        slot,
        snapshot,
        parameters,
        current_max_records,
        protocol_required,
        null,
        observer,
    );
}

pub fn validateSlotObservedWithPlans(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    repo_root: []const u8,
    definition_id: []const u8,
    slot: storage.ResolvedSlot,
    snapshot: *const custody.SlotSnapshot,
    parameters: *const definition_core.parameters.Bindings,
    current_max_records: usize,
    protocol_required: bool,
    current: ?CurrentPlans,
    observer: anytype,
) !Stats {
    if (current_max_records == 0 or current_max_records > 10_000_000) {
        return error.InvalidReplayRecordBound;
    }
    var cache = PlanCache{
        .scope = scope,
        .allocator = allocator,
        .repo_root = repo_root,
        .definition_id = definition_id,
        .current = current,
    };
    defer cache.deinit();
    const history = try validateHistory(
        allocator,
        &cache,
        slot,
        snapshot,
        parameters,
        current_max_records,
        protocol_required,
        observer,
    );
    return .{
        .records_validated = history.records_validated,
        .definition_versions = cache.plans.items.len,
        .protocol_state = history.protocol_state,
        .append_context = history.append_context,
    };
}

pub fn validateReplaySlot(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    repo_root: []const u8,
    definition_id: []const u8,
    slot: storage.ResolvedSlot,
    snapshot: *const custody.ReplaySlot,
    parameters: *const definition_core.parameters.Bindings,
    current_max_records: usize,
    protocol_required: bool,
) !Stats {
    return validateReplaySlotWithPlans(
        scope,
        allocator,
        repo_root,
        definition_id,
        slot,
        snapshot,
        parameters,
        current_max_records,
        protocol_required,
        null,
    );
}

pub fn validateReplaySlotWithPlans(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    repo_root: []const u8,
    definition_id: []const u8,
    slot: storage.ResolvedSlot,
    snapshot: *const custody.ReplaySlot,
    parameters: *const definition_core.parameters.Bindings,
    current_max_records: usize,
    protocol_required: bool,
    current: ?CurrentPlans,
) !Stats {
    var observer: IgnoreRecords = .{};
    return validateReplaySlotObservedWithPlans(
        scope,
        allocator,
        repo_root,
        definition_id,
        slot,
        snapshot,
        parameters,
        current_max_records,
        protocol_required,
        current,
        &observer,
    );
}

pub fn validateReplaySlotObserved(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    repo_root: []const u8,
    definition_id: []const u8,
    slot: storage.ResolvedSlot,
    snapshot: *const custody.ReplaySlot,
    parameters: *const definition_core.parameters.Bindings,
    current_max_records: usize,
    protocol_required: bool,
    observer: anytype,
) !Stats {
    return validateReplaySlotObservedWithPlans(
        scope,
        allocator,
        repo_root,
        definition_id,
        slot,
        snapshot,
        parameters,
        current_max_records,
        protocol_required,
        null,
        observer,
    );
}

pub fn validateReplaySlotObservedWithPlans(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    repo_root: []const u8,
    definition_id: []const u8,
    slot: storage.ResolvedSlot,
    snapshot: *const custody.ReplaySlot,
    parameters: *const definition_core.parameters.Bindings,
    current_max_records: usize,
    protocol_required: bool,
    current: ?CurrentPlans,
    observer: anytype,
) !Stats {
    if (slot.kind != .event_log) return error.StreamReplayRequiresEventLog;
    if (snapshot.read_custody == null) {
        return error.ReplayRequiresMaterializedHistory;
    }
    if (current_max_records == 0 or current_max_records > 10_000_000) {
        return error.InvalidReplayRecordBound;
    }
    if (!snapshot.exists or snapshot.binding.rows.len == 0) {
        return error.InvalidStoreBinding;
    }
    var cache = PlanCache{
        .scope = scope,
        .allocator = allocator,
        .repo_root = repo_root,
        .definition_id = definition_id,
        .current = current,
    };
    defer cache.deinit();
    for (snapshot.binding.rows) |row| _ = try cache.get(row.definition_digest);
    if (!streamReplaySupported(&cache, slot, snapshot.binding.rows)) {
        return error.ReplayRequiresMaterializedHistory;
    }
    const history = try validateStreamedEventEpoch(
        allocator,
        &cache,
        slot,
        snapshot.binding.rows,
        snapshot.path,
        snapshot.revision,
        parameters,
        current_max_records,
        protocol_required,
        observer,
    );
    return .{
        .records_validated = history.records_validated,
        .definition_versions = cache.plans.items.len,
        .protocol_state = history.protocol_state,
        .append_context = history.append_context,
    };
}

pub fn validateSegmentedSnapshot(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    repo_root: []const u8,
    definition_id: []const u8,
    slot: storage.ResolvedSlot,
    snapshot: *const segmented_event_log.Snapshot,
    binding: *const custody.BindingSnapshot,
    parameters: *const definition_core.parameters.Bindings,
    current_max_records: usize,
    protocol_required: bool,
) !Stats {
    var observer: IgnoreRecords = .{};
    return validateSegmentedSnapshotObserved(
        scope,
        allocator,
        repo_root,
        definition_id,
        slot,
        snapshot,
        binding,
        parameters,
        current_max_records,
        protocol_required,
        &observer,
    );
}

pub fn validateSegmentedSnapshotObserved(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    repo_root: []const u8,
    definition_id: []const u8,
    slot: storage.ResolvedSlot,
    snapshot: *const segmented_event_log.Snapshot,
    binding: *const custody.BindingSnapshot,
    parameters: *const definition_core.parameters.Bindings,
    current_max_records: usize,
    protocol_required: bool,
    observer: anytype,
) !Stats {
    if (!slot.isSegmented() or slot.kind != .event_log) {
        return error.SegmentedReplayRequiresSegmentedEventLog;
    }
    if (!snapshot.head.checkpoint_exists) {
        return error.SegmentedReplayCheckpointMissing;
    }
    if (current_max_records == 0 or current_max_records > 10_000_000) {
        return error.InvalidReplayRecordBound;
    }
    var cache = PlanCache{
        .scope = scope,
        .allocator = allocator,
        .repo_root = repo_root,
        .definition_id = definition_id,
        .rolling = true,
    };
    defer cache.deinit();
    var decoded = try decodeReplayCheckpoint(
        allocator,
        &cache,
        snapshot.checkpoint_bytes,
    );
    defer decoded.deinit(allocator);
    if (decoded.state.records != snapshot.head.checkpoint_event_records) {
        return error.SegmentedCheckpointRecordMismatch;
    }
    for (binding.rows) |row| _ = try cache.get(row.definition_digest);
    try requireAppendOnlyRows(&cache, slot, binding.rows);
    const total_records = std.math.cast(
        usize,
        snapshot.head.total_event_records,
    ) orelse return error.CurrentStoreRecordBoundsExceeded;
    if (snapshot.event_bytes.len == 0) {
        if (binding.rows.len != 0) return error.InvalidStoreBinding;
        return segmentedCheckpointOnlyStats(&cache, &decoded);
    }
    return validateSegmentedActive(
        allocator,
        &cache,
        slot,
        snapshot,
        binding,
        parameters,
        @max(current_max_records, snapshot.head.event_records),
        protocol_required,
        observer,
        total_records,
        &decoded,
    );
}

fn validateSegmentedActive(
    allocator: std.mem.Allocator,
    cache: *PlanCache,
    slot: storage.ResolvedSlot,
    snapshot: *const segmented_event_log.Snapshot,
    binding: *const custody.BindingSnapshot,
    parameters: *const definition_core.parameters.Bindings,
    current_max_records: usize,
    protocol_required: bool,
    observer: anytype,
    total_records: usize,
    decoded: *protocol.DecodedCheckpoint,
) !Stats {
    var validator = StreamEventValidator{
        .allocator = allocator,
        .worker_allocator = parallel.LockedAllocator.init(cache.scope.fs.io, allocator),
        .scratch_arena = std.heap.ArenaAllocator.init(allocator),
        .pool = parallel.Pool.init(cache.scope.fs.io),
        .cache = cache,
        .slot = slot,
        .rows = binding.rows,
        .parameters = parameters,
        .protocol_required = protocol_required,
        .max_records = current_max_records,
        .observer = eraseReplayObserver(observer),
        .record_offset = @intCast(snapshot.head.checkpoint_event_records),
        .extent_offset = @intCast(snapshot.head.checkpoint_event_bytes),
        .protocol_state = decoded.state,
        .raw_bytes_observed = @intCast(snapshot.head.checkpoint_event_bytes),
    };
    defer validator.deinitResources();
    const checkpoint_records = validator.protocol_state.?.records;
    validator.protocol_state.?.records = 0;
    decoded.state = .{ .next_sequence = 0 };
    errdefer if (validator.protocol_state) |*state| state.deinit(allocator);
    var summary = scanSegmentBytes(
        allocator,
        slot.relative_path,
        snapshot.event_bytes,
        .{
            .context = &validator,
            .visitFn = StreamEventValidator.visit,
            .rawFn = StreamEventValidator.observeRaw,
        },
    ) catch |err| {
        try validator.flushBatch();
        return err;
    };
    defer summary.deinit(allocator);
    try validator.flushBatch();
    try validateSegmentedSummary(&validator, binding.rows, &summary, snapshot);
    validator.protocol_state.?.records = std.math.add(
        usize,
        checkpoint_records,
        validator.protocol_state.?.records,
    ) catch return error.CurrentStoreRecordBoundsExceeded;
    const protocol_state = validator.protocol_state;
    validator.protocol_state = null;
    return .{
        .records_validated = total_records,
        .definition_versions = cache.plans.items.len,
        .protocol_state = protocol_state,
        .append_context = null,
    };
}

fn decodeReplayCheckpoint(
    allocator: std.mem.Allocator,
    cache: *PlanCache,
    bytes: []const u8,
) !protocol.DecodedCheckpoint {
    const definition_digest = try protocol.checkpointDefinitionDigest(bytes);
    const archived = try cache.get(&definition_digest);
    const plan = archived.protocolPlan() orelse
        return error.HistoricalProtocolBindingMismatch;
    return protocol.decodeCheckpoint(allocator, plan, bytes);
}

fn requireAppendOnlyRows(
    cache: *PlanCache,
    slot: storage.ResolvedSlot,
    rows: []const custody.BindingRow,
) !void {
    for (rows) |row| {
        const resolved = try resolveEffect(cache, slot, row);
        if (row.kind != .admission or
            resolved.effect.kind != .compare_append)
        {
            return error.HistoricalEffectKindMismatch;
        }
    }
}

fn segmentedCheckpointOnlyStats(
    cache: *const PlanCache,
    decoded: *protocol.DecodedCheckpoint,
) Stats {
    const state = decoded.state;
    decoded.state = .{ .next_sequence = 0 };
    return .{
        .records_validated = state.records,
        .definition_versions = cache.plans.items.len,
        .protocol_state = state,
        .append_context = null,
    };
}

fn scanSegmentBytes(
    allocator: std.mem.Allocator,
    logical_ref: []const u8,
    bytes: []const u8,
    visitor: durable_store.EventRecordVisitor,
) !durable_store.EventScanSummary {
    if (bytes.len == 0) return error.InvalidSegmentedActiveEventFile;
    try visitor.observeRaw(bytes);
    var record_count: usize = 0;
    var blank_entries: usize = 0;
    var canonical_hash = EventHash.init(.{});
    var line_number: usize = 0;
    var offset: usize = 0;
    while (offset < bytes.len) {
        line_number += 1;
        const newline = std.mem.indexOfScalar(u8, bytes[offset..], '\n');
        const line_end = if (newline) |relative|
            offset + relative
        else
            bytes.len;
        const line = bytes[offset..line_end];
        const payload = std.mem.trim(u8, line, " \t\r");
        if (payload.len == 0) {
            blank_entries += 1;
        } else {
            record_count += 1;
            canonical_hash.update(payload);
            canonical_hash.update("\n");
            const leading = std.mem.trimStart(u8, line, " \t\r");
            const payload_start = offset + (line.len - leading.len);
            try visitor.visit(.{
                .payload = payload,
                .ordinal = @intCast(record_count),
                .diagnostic_position = line_number,
                .extent_start = payload_start,
                .extent_end = payload_start + payload.len,
            });
        }
        offset = if (newline != null) line_end + 1 else bytes.len;
    }
    const owned_logical_ref = try allocator.dupe(u8, logical_ref);
    errdefer allocator.free(owned_logical_ref);
    const revision = try definition_core.canonical_json.digestBytesAlloc(
        allocator,
        bytes,
    );
    errdefer allocator.free(revision);
    const content_digest = try finishEventHashAlloc(allocator, &canonical_hash);
    errdefer allocator.free(content_digest);
    return .{
        .logical_ref = owned_logical_ref,
        .exists = true,
        .revision = revision,
        .content_digest = content_digest,
        .record_count = record_count,
        .blank_entries = blank_entries,
        .extent_bytes = bytes.len,
        .append_separator_bytes = @intFromBool(bytes[bytes.len - 1] != '\n'),
        .append_context = durable_store.EventAppendContext.fromBytes(bytes),
    };
}

fn finishEventHashAlloc(
    allocator: std.mem.Allocator,
    hash: *EventHash,
) ![]u8 {
    var digest: [EventHash.digest_length]u8 = undefined;
    hash.final(&digest);
    const hex = std.fmt.bytesToHex(digest, .lower);
    return allocator.print("sha256:{s}", .{&hex});
}

fn validateSegmentedSummary(
    validator: *const StreamEventValidator,
    rows: []const custody.BindingRow,
    summary: *const durable_store.EventScanSummary,
    snapshot: *const segmented_event_log.Snapshot,
) !void {
    if (!summary.exists or summary.record_count != snapshot.head.event_records) {
        return error.SegmentedActiveRecordMismatch;
    }
    if (validator.row_index != rows.len or rows.len == 0) {
        return error.StoreBindingRecordCountMismatch;
    }
    const expected_end = std.math.add(
        usize,
        validator.record_offset,
        summary.record_count,
    ) catch return error.StoreBindingRecordCountMismatch;
    if (rows[rows.len - 1].record_end != expected_end) {
        return error.StoreBindingRecordCountMismatch;
    }
}

fn streamReplaySupported(
    cache: *PlanCache,
    slot: storage.ResolvedSlot,
    rows: []const custody.BindingRow,
) bool {
    for (rows, 0..) |row, index| {
        const resolved = resolveEffect(cache, slot, row) catch return false;
        if (row.kind == .existing_store_binding) {
            if (index != 0 or !resolved.effect.kind.isBinding()) {
                return false;
            }
            continue;
        }
        switch (resolved.effect.kind) {
            .compare_append => {},
            .create_new => if (index != 0) return false,
            .compare_replace, .bind_existing, .rebind_existing => return false,
        }
    }
    return true;
}

const EventHash = std.crypto.hash.sha2.Sha256;

pub const PrecomputedObservation = struct {
    valid: bool = false,
    filter_matches: bool = false,
    has_score: bool = false,
    score_err: ?anyerror = null,
    precompute_err: ?anyerror = null,
    relevance_score: f64 = 0.0,
    payload_ok: bool = false,
    payload_err: ?anyerror = null,
    theme: ?[]const u8 = null,
    theme_err: ?anyerror = null,
};

const ReplayObserver = struct {
    context: *anyopaque,
    observe_fn: *const fn (
        context: *anyopaque,
        value: std.json.Value,
        raw: []const u8,
        replay_state: ?*const protocol.ReplayState,
        historical_plan: ?*const protocol.Plan,
    ) anyerror!void,
    precompute_fn: ?*const fn (
        context: *anyopaque,
        scratch: std.mem.Allocator,
        value: std.json.Value,
        raw: []const u8,
    ) anyerror!PrecomputedObservation = null,
    observe_precomputed_fn: ?*const fn (
        context: *anyopaque,
        value: std.json.Value,
        raw: []const u8,
        replay_state: ?*const protocol.ReplayState,
        historical_plan: ?*const protocol.Plan,
        precomputed: PrecomputedObservation,
    ) anyerror!void = null,

    pub fn observeReplay(
        self: *ReplayObserver,
        value: std.json.Value,
        raw: []const u8,
        replay_state: ?*const protocol.ReplayState,
        historical_plan: ?*const protocol.Plan,
    ) !void {
        try self.observe_fn(self.context, value, raw, replay_state, historical_plan);
    }

    pub fn observeReplayPrecomputed(
        self: *ReplayObserver,
        value: std.json.Value,
        raw: []const u8,
        replay_state: ?*const protocol.ReplayState,
        historical_plan: ?*const protocol.Plan,
        precomputed: PrecomputedObservation,
    ) !void {
        if (self.observe_precomputed_fn) |func| {
            try func(self.context, value, raw, replay_state, historical_plan, precomputed);
        } else {
            try self.observe_fn(self.context, value, raw, replay_state, historical_plan);
        }
    }
};

fn eraseReplayObserver(observer: anytype) ReplayObserver {
    const Observer = @TypeOf(observer.*);
    const has_precompute = @hasDecl(Observer, "precomputeReplay") and
        @hasDecl(Observer, "observeReplayPrecomputed");
    const Adapter = struct {
        fn observe(
            context: *anyopaque,
            value: std.json.Value,
            raw: []const u8,
            replay_state: ?*const protocol.ReplayState,
            historical_plan: ?*const protocol.Plan,
        ) !void {
            const concrete: *Observer = @ptrCast(@alignCast(context));
            if (@hasDecl(Observer, "observeReplay")) {
                try concrete.observeReplay(value, raw, replay_state, historical_plan);
            } else {
                try concrete.observe(value);
            }
        }

        fn precompute(
            context: *anyopaque,
            scratch: std.mem.Allocator,
            value: std.json.Value,
            raw: []const u8,
        ) !PrecomputedObservation {
            const concrete: *const Observer = @ptrCast(@alignCast(context));
            return concrete.precomputeReplay(scratch, value, raw);
        }

        fn observePrecomputed(
            context: *anyopaque,
            value: std.json.Value,
            raw: []const u8,
            replay_state: ?*const protocol.ReplayState,
            historical_plan: ?*const protocol.Plan,
            precomputed: PrecomputedObservation,
        ) !void {
            const concrete: *Observer = @ptrCast(@alignCast(context));
            try concrete.observeReplayPrecomputed(
                value,
                raw,
                replay_state,
                historical_plan,
                precomputed,
            );
        }
    };
    return .{
        .context = observer,
        .observe_fn = Adapter.observe,
        .precompute_fn = if (has_precompute) Adapter.precompute else null,
        .observe_precomputed_fn = if (has_precompute) Adapter.observePrecomputed else null,
    };
}

const HistoryRowCursor = struct {
    allocator: std.mem.Allocator,
    snapshot: *const segmented_event_log.Snapshot,
    history: segmented_event_log.BindingHistoryIterator,
    reader: custody.BindingHistoryReader,
    segment: []u8 = &.{},
    offset: usize = 0,
    current_row: ?custody.BindingRow = null,
    exhausted: bool = false,

    fn init(
        allocator: std.mem.Allocator,
        snapshot: *const segmented_event_log.Snapshot,
        definition_id: []const u8,
        slot: storage.ResolvedSlot,
        accepted_genesis_revision: []const u8,
    ) HistoryRowCursor {
        return .{
            .allocator = allocator,
            .snapshot = snapshot,
            .history = .{ .allocator = allocator, .snapshot = snapshot },
            .reader = .{
                .allocator = allocator,
                .definition_id = definition_id,
                .slot_name = slot.name,
                .logical_path = slot.relative_path,
                .accepted_genesis_revision = accepted_genesis_revision,
            },
        };
    }

    fn deinit(self: *HistoryRowCursor) void {
        if (self.current_row) |*row| row.deinit(self.allocator);
        if (self.segment.len != 0) self.allocator.free(self.segment);
        self.reader.deinit();
        self.* = undefined;
    }

    fn current(self: *HistoryRowCursor) !custody.BindingRow {
        if (self.current_row == null) try self.loadNext();
        return self.current_row orelse error.StoreBindingRecordCountMismatch;
    }

    fn advance(self: *HistoryRowCursor) !void {
        if (self.current_row) |*row| row.deinit(self.allocator);
        self.current_row = null;
    }

    fn loadNext(self: *HistoryRowCursor) !void {
        while (!self.exhausted) {
            while (self.offset < self.segment.len) {
                const remaining = self.segment[self.offset..];
                const newline = std.mem.indexOfScalar(u8, remaining, '\n') orelse
                    return error.InvalidSegmentedBindingHistory;
                const raw = remaining[0..newline];
                self.offset += newline + 1;
                const line = std.mem.trim(u8, raw, " \t\r");
                if (line.len == 0) continue;
                self.current_row = try self.reader.parseRow(line);
                return;
            }
            if (self.segment.len != 0) {
                self.allocator.free(self.segment);
                self.segment = &.{};
            }
            const next = (try self.history.next()) orelse {
                self.exhausted = true;
                break;
            };
            if (next.len == 0) continue;
            self.segment = next;
            self.offset = 0;
            if (self.segment[self.segment.len - 1] != '\n') {
                return error.InvalidSegmentedBindingHistory;
            }
        }
    }

    fn finish(self: *HistoryRowCursor) !void {
        if (self.current_row != null) {
            return error.StoreBindingRecordCountMismatch;
        }
        try self.loadNext();
        if (self.current_row != null) {
            return error.StoreBindingRecordCountMismatch;
        }
        try self.history.finish();
        const expected_rows = std.math.cast(
            usize,
            self.snapshot.head.total_binding_rows,
        ) orelse return error.TooManyStoreBindings;
        const revision = try self.snapshot.head.revisionAlloc(self.allocator);
        defer self.allocator.free(revision);
        try self.reader.finish(revision, expected_rows);
    }
};

const batch_max_items: usize = 1024;
const batch_max_bytes: usize = 2 * 1024 * 1024;
const parallel_min_items: usize = 32;
const parallel_min_bytes: usize = 8 * 1024;

const BatchMode = enum {
    raw_json,
    plain_stateless,
    plain_stateful_derivations,
};

const BatchItem = struct {
    offset: usize,
    len: usize,
    resolved: ResolvedEffect,
    row_parameters: *const definition_core.parameters.Bindings,
    require_canonical: bool,
    mode: BatchMode,
    expected_row_digest: ?[]const u8 = null,
};

const BatchResult = struct {
    err: ?anyerror = null,
    fallback_sequential: bool = false,
    validation_invalid: bool = false,
    validation_err: ?anyerror = null,
    row_digest_mismatch: bool = false,
    value: std.json.Value = .null,
    unchecked: ?*protocol.PlainUncheckedReconstruction = null,
    precomputed: PrecomputedObservation = .{},
};

const BatchWorkerContext = struct {
    bytes: []const u8,
    items: []const BatchItem,
    order: []const u16,
    results: []BatchResult,
    worker_arenas: *[parallel.max_workers]?std.heap.ArenaAllocator,
    observer: ReplayObserver,
};

const StreamEventValidator = struct {
    allocator: std.mem.Allocator,
    worker_allocator: parallel.LockedAllocator,
    scratch_arena: std.heap.ArenaAllocator,
    pool: parallel.Pool,
    cache: *PlanCache,
    slot: storage.ResolvedSlot,
    rows: []const custody.BindingRow = &.{},
    history_rows: ?*HistoryRowCursor = null,
    parameters: *const definition_core.parameters.Bindings,
    protocol_required: bool,
    lifetime_protocol: bool = false,
    max_records: usize,
    observer: ReplayObserver,
    row_index: usize = 0,
    record_offset: usize = 0,
    extent_offset: usize = 0,
    protocol_state: ?protocol.ReplayState = null,
    activated_protocol_digest: ?[71]u8 = null,
    row_hash: EventHash = EventHash.init(.{}),
    raw_bytes_observed: usize = 0,
    bound_prefix_hash: EventHash = EventHash.init(.{}),
    bound_prefix_verified: bool = false,
    historical_parameters: ?definition_core.parameters.Bindings = null,
    historical_parameters_json: ?[]u8 = null,
    historical_parameters_digest: ?[71]u8 = null,
    resolved_effect: ?ResolvedEffect = null,
    row_parameters: ?*const definition_core.parameters.Bindings = null,
    checkpoint_records: ?usize = null,
    checkpoint_bytes: []const u8 = &.{},
    checkpoint_verified: bool = false,
    batch_cache_epoch: u64 = 0,
    batch_bytes: std.ArrayList(u8) = .empty,
    batch_items: std.ArrayList(BatchItem) = .empty,
    batch_results: std.ArrayList(BatchResult) = .empty,
    worker_arenas: [parallel.max_workers]?std.heap.ArenaAllocator = @splat(null),

    fn deinitResources(self: *StreamEventValidator) void {
        self.pool.deinit();
        self.batch_bytes.deinit(self.allocator);
        self.batch_items.deinit(self.allocator);
        self.batch_results.deinit(self.allocator);
        for (&self.worker_arenas) |*maybe_arena| {
            if (maybe_arena.*) |*arena| arena.deinit();
        }
        if (self.historical_parameters) |*bindings| {
            bindings.deinit(self.allocator);
        }
        if (self.historical_parameters_json) |json| {
            self.allocator.free(json);
        }
        self.scratch_arena.deinit();
    }

    fn parametersForRow(
        self: *StreamEventValidator,
        resolved: ResolvedEffect,
        row: custody.BindingRow,
    ) !*const definition_core.parameters.Bindings {
        const environment = row.parameter_environment orelse
            return self.parameters;
        if (self.historical_parameters_digest) |cached_digest| {
            if (std.mem.eql(u8, &cached_digest, resolved.archived.digest) and
                self.historical_parameters_json != null and
                std.mem.eql(u8, self.historical_parameters_json.?, environment))
            {
                return &self.historical_parameters.?;
            }
        }
        try self.flushBatch();
        const owned_json = try self.allocator.dupe(u8, environment);
        errdefer self.allocator.free(owned_json);
        const parsed = try definition_core.parameters.fromCanonicalJson(
            self.allocator,
            &resolved.archived.definitionPlan().parameter_declarations,
            environment,
        );
        if (self.historical_parameters) |*prior| prior.deinit(self.allocator);
        if (self.historical_parameters_json) |prior| self.allocator.free(prior);
        self.historical_parameters = parsed;
        self.historical_parameters_json = owned_json;
        self.historical_parameters_digest = digestBytes(resolved.archived.digest);
        return &self.historical_parameters.?;
    }

    fn observeRaw(context: *anyopaque, bytes: []const u8) !void {
        const self: *StreamEventValidator = @ptrCast(@alignCast(context));
        self.observeRawInner(bytes) catch |err| {
            try self.flushBatch();
            return err;
        };
    }

    fn observeRawInner(self: *StreamEventValidator, bytes: []const u8) !void {
        const observed_after = std.math.add(
            usize,
            self.raw_bytes_observed,
            bytes.len,
        ) catch return error.CurrentStoreBoundsExceeded;
        const first_row = if (self.history_rows) |history|
            try history.current()
        else if (self.rows.len != 0)
            self.rows[0]
        else
            return error.StoreBindingRecordCountMismatch;
        if (first_row.kind == .existing_store_binding and
            !self.bound_prefix_verified)
        {
            try self.observeBoundPrefix(bytes);
        }
        self.raw_bytes_observed = observed_after;
    }

    fn observeBoundPrefix(
        self: *StreamEventValidator,
        bytes: []const u8,
    ) !void {
        const row = if (self.history_rows) |history|
            try history.current()
        else
            self.rows[0];
        const bound_end = row.extent_end;
        if (row.extent_start != 0 or bound_end <= self.raw_bytes_observed) {
            return error.StoreBindingExtentMismatch;
        }
        const remaining = bound_end - self.raw_bytes_observed;
        const hashed = @min(remaining, bytes.len);
        self.bound_prefix_hash.update(bytes[0..hashed]);
        if (hashed != remaining) return;
        var completed = self.bound_prefix_hash;
        var digest: [EventHash.digest_length]u8 = undefined;
        completed.final(&digest);
        const hex = std.fmt.bytesToHex(digest, .lower);
        var formatted: [71]u8 = undefined;
        @memcpy(formatted[0..7], "sha256:");
        @memcpy(formatted[7..], &hex);
        if (!std.mem.eql(u8, &formatted, row.canonical_input_digest)) {
            return error.HistoricalInputDigestMismatch;
        }
        self.bound_prefix_verified = true;
    }

    fn visit(
        context: *anyopaque,
        record: durable_store.EventRecordView,
    ) !void {
        const self: *StreamEventValidator = @ptrCast(@alignCast(context));
        const global_ordinal = self.checkedGlobalOrdinal(record.ordinal) catch |err| {
            try self.flushBatch();
            return err;
        };
        const record_index: usize = @intCast(global_ordinal - 1);
        const row = self.prepareVisitRow(record_index, record) catch |err| {
            try self.flushBatch();
            return err;
        };
        const resolved = self.resolved_effect orelse {
            try self.flushBatch();
            return error.StoreBindingRecordRangeMissing;
        };
        const defer_digest = self.history_rows == null and
            resolved.effect.kind == .compare_append;
        self.verifyEffectRecord(
            resolved,
            row,
            row.record_start.?,
            row.record_end.?,
            record,
            defer_digest,
        ) catch |err| {
            try self.flushBatch();
            return err;
        };
        const row_params = self.row_parameters orelse {
            try self.flushBatch();
            return error.StoreBindingRecordRangeMissing;
        };
        return self.dispatchVisitRecord(
            resolved,
            row,
            record_index,
            global_ordinal,
            record,
            row_params,
            defer_digest,
        );
    }

    fn dispatchVisitRecord(
        self: *StreamEventValidator,
        resolved: ResolvedEffect,
        row: custody.BindingRow,
        record_index: usize,
        global_ordinal: u64,
        record: durable_store.EventRecordView,
        row_params: *const definition_core.parameters.Bindings,
        defer_digest: bool,
    ) !void {
        const require_canonical = row.kind == .admission;
        const checkpoint_hit = self.checkpoint_records != null and
            global_ordinal == self.checkpoint_records.?;
        const end = row.record_end.?;
        if (batchModeFor(resolved, self.protocol_required)) |mode| {
            return self.enqueueBatchRecord(
                resolved,
                row,
                record_index,
                end,
                record,
                row_params,
                require_canonical,
                mode,
                defer_digest,
                checkpoint_hit,
            );
        }
        return self.visitSequentialRecord(
            resolved,
            row,
            record_index,
            end,
            record,
            row_params,
            require_canonical,
            defer_digest,
            checkpoint_hit,
        );
    }

    fn checkedGlobalOrdinal(self: *const StreamEventValidator, ordinal: u64) !u64 {
        if (ordinal == 0) return error.StoreBindingRecordCountMismatch;
        const global_ordinal = std.math.add(
            u64,
            @intCast(self.record_offset),
            ordinal,
        ) catch return error.CurrentStoreRecordBoundsExceeded;
        if (ordinal > @as(u64, @intCast(self.max_records))) {
            return error.CurrentStoreRecordBoundsExceeded;
        }
        return global_ordinal;
    }

    fn prepareVisitRow(
        self: *StreamEventValidator,
        record_index: usize,
        record: durable_store.EventRecordView,
    ) !custody.BindingRow {
        const row = try self.rowForRecord(record_index);
        if (record_index == row.record_start.?) try self.beginRow(row, record);
        return row;
    }

    fn visitSequentialRecord(
        self: *StreamEventValidator,
        resolved: ResolvedEffect,
        row: custody.BindingRow,
        record_index: usize,
        end: usize,
        record: durable_store.EventRecordView,
        row_params: *const definition_core.parameters.Bindings,
        require_canonical: bool,
        defer_digest: bool,
        checkpoint_hit: bool,
    ) !void {
        try self.flushBatch();
        self.activated_protocol_digest = null;
        if (defer_digest) self.row_hash.update(record.payload);
        defer _ = self.scratch_arena.reset(.retain_capacity);
        try validateEventInput(
            self.allocator,
            self.scratch_arena.allocator(),
            &self.protocol_state,
            self.protocol_required,
            resolved,
            record.payload,
            row_params,
            require_canonical,
            self.lifetime_protocol,
            &self.observer,
        );
        if (record_index + 1 == end) try self.finishRow(resolved, row, record);
        if (checkpoint_hit) try self.verifyCheckpoint();
    }

    fn enqueueBatchRecord(
        self: *StreamEventValidator,
        resolved: ResolvedEffect,
        row: custody.BindingRow,
        record_index: usize,
        end: usize,
        record: durable_store.EventRecordView,
        row_params: *const definition_core.parameters.Bindings,
        require_canonical: bool,
        mode: BatchMode,
        defer_digest: bool,
        checkpoint_hit: bool,
    ) !void {
        const next_bytes = std.math.add(
            usize,
            self.batch_bytes.items.len,
            record.payload.len,
        ) catch batch_max_bytes + 1;
        if (self.batch_items.items.len != 0 and next_bytes > batch_max_bytes) {
            try self.flushBatch();
        }
        if (self.batch_items.items.len == 0) {
            self.batch_cache_epoch = self.cache.mutation_epoch;
        }
        std.debug.assert(self.batch_cache_epoch == self.cache.mutation_epoch);
        const offset = self.batch_bytes.items.len;
        try self.batch_bytes.appendSlice(self.allocator, record.payload);
        try self.batch_items.append(self.allocator, .{
            .offset = offset,
            .len = record.payload.len,
            .resolved = resolved,
            .row_parameters = row_params,
            .require_canonical = require_canonical,
            .mode = mode,
            .expected_row_digest = if (defer_digest) row.canonical_input_digest else null,
        });
        if (defer_digest) {
            try self.advanceRow();
        } else if (record_index + 1 == end) {
            self.finishRow(resolved, row, record) catch |err| {
                try self.flushBatch();
                return err;
            };
        }
        if (self.batch_items.items.len >= batch_max_items or
            self.batch_bytes.items.len >= batch_max_bytes or
            checkpoint_hit)
        {
            try self.flushBatch();
        }
        if (checkpoint_hit) try self.verifyCheckpoint();
    }

    fn flushBatch(self: *StreamEventValidator) !void {
        const count = self.batch_items.items.len;
        if (count == 0) return;
        std.debug.assert(self.batch_cache_epoch == self.cache.mutation_epoch);
        defer self.resetBatchBuffers();
        try self.batch_results.resize(self.allocator, count);
        @memset(self.batch_results.items, .{});
        const is_raw = self.batch_items.items[0].mode == .raw_json;
        const min_per_worker: usize = if (is_raw) 16 else 8;
        const chunk_size: usize = if (is_raw) 16 else 1;
        const use_parallel = count >= (if (is_raw) @as(usize, 64) else parallel_min_items) and
            self.batch_bytes.items.len >= parallel_min_bytes;
        const workers = if (use_parallel)
            parallel.workerCount(count, min_per_worker)
        else
            1;
        for (0..workers) |w| {
            if (self.worker_arenas[w] == null) {
                self.worker_arenas[w] = std.heap.ArenaAllocator.init(
                    self.worker_allocator.allocator(),
                );
            }
        }
        var order_storage: [batch_max_items]u16 = undefined;
        const order = order_storage[0..count];
        for (order, 0..) |*slot, index| slot.* = @intCast(index);
        if (workers > 1 and !is_raw) {
            std.mem.sortUnstable(u16, order, self.batch_items.items, longerItemFirst);
        }
        const ctx: BatchWorkerContext = .{
            .bytes = self.batch_bytes.items,
            .items = self.batch_items.items,
            .order = order,
            .results = self.batch_results.items,
            .worker_arenas = &self.worker_arenas,
            .observer = self.observer,
        };
        if (workers > 1) {
            self.pool.runChunks(count, chunk_size, workers, ctx, processBatchRange);
        } else {
            processBatchRange(0, 0, count, ctx);
        }
        for (0..count) |i| {
            try self.foldBatchItem(self.batch_items.items[i], &self.batch_results.items[i]);
        }
    }

    fn resetBatchBuffers(self: *StreamEventValidator) void {
        self.batch_bytes.clearRetainingCapacity();
        self.batch_items.clearRetainingCapacity();
        for (&self.worker_arenas) |*maybe_arena| {
            if (maybe_arena.*) |*arena| _ = arena.reset(.retain_capacity);
        }
    }

    fn activateHistoricalProtocol(
        self: *StreamEventValidator,
        resolved: ResolvedEffect,
    ) !void {
        const historical_plan = historicalProtocolPlan(resolved) orelse return;
        const state = if (self.protocol_state) |*s| s else return;
        if (self.activated_protocol_digest) |active| {
            if (std.mem.eql(u8, &active, resolved.archived.digest)) return;
        }
        try protocol.activateCheckpoint(self.allocator, historical_plan, state);
        self.activated_protocol_digest = digestBytes(resolved.archived.digest);
    }

    fn foldBatchItem(
        self: *StreamEventValidator,
        item: BatchItem,
        res: *const BatchResult,
    ) !void {
        const bytes = self.batch_bytes.items[item.offset .. item.offset + item.len];
        if (res.fallback_sequential) {
            self.activated_protocol_digest = null;
            defer _ = self.scratch_arena.reset(.retain_capacity);
            try validateEventInput(
                self.allocator,
                self.scratch_arena.allocator(),
                &self.protocol_state,
                self.protocol_required,
                item.resolved,
                bytes,
                item.row_parameters,
                item.require_canonical,
                self.lifetime_protocol,
                &self.observer,
            );
            if (item.expected_row_digest) |expected| {
                if (!matchesRowDigest(bytes, expected)) {
                    return error.HistoricalInputDigestMismatch;
                }
            }
            return;
        }
        try self.activateHistoricalProtocol(item.resolved);
        if (res.err) |err| return err;
        const historical_plan = historicalProtocolPlan(item.resolved);
        if (historical_plan) |plan| {
            if (item.mode != .raw_json and plan.mode != .plain) {
                return error.HistoricalProtocolBindingMismatch;
            }
            if (self.protocol_state == null) {
                self.protocol_state = protocol.ReplayState.init(plan);
                self.activated_protocol_digest = null;
            }
        }
        if (item.mode == .plain_stateful_derivations) {
            try self.foldStatefulDerivations(item, res);
        }
        if (historical_plan) |plan| {
            try applyHistoricalValue(
                self.allocator,
                plan,
                &self.protocol_state.?,
                res.value,
                item.row_parameters,
                self.lifetime_protocol,
            );
        }
        try notifyFoldObserver(
            &self.observer,
            bytes,
            if (self.protocol_state) |*state| state else null,
            historical_plan,
            res,
        );
        if (res.row_digest_mismatch) {
            return error.HistoricalInputDigestMismatch;
        }
    }

    fn foldStatefulDerivations(
        self: *StreamEventValidator,
        item: BatchItem,
        res: *const BatchResult,
    ) !void {
        defer _ = self.scratch_arena.reset(.retain_capacity);
        const state_ptr = if (self.protocol_state) |*state| state else null;
        const recovered = try protocol.validatePlainDerivationsLeaky(
            self.scratch_arena.allocator(),
            state_ptr,
            &item.resolved.effect.event.?,
            res.unchecked.?,
        );
        if (recovered) |canonical| {
            const valid = try plainReplayIsValid(
                self.scratch_arena.allocator(),
                item.resolved,
                item.len,
                item.require_canonical,
                canonical,
            );
            if (!valid) return error.HistoricalArtifactInvalid;
        } else {
            if (res.validation_err) |err| return err;
            if (res.validation_invalid) return error.HistoricalArtifactInvalid;
        }
    }

    fn verifyCheckpoint(self: *StreamEventValidator) !void {
        if (self.resolved_effect != null) {
            return error.SegmentedCheckpointRecordMismatch;
        }
        self.activated_protocol_digest = null;
        const definition_digest = try protocol.checkpointDefinitionDigest(
            self.checkpoint_bytes,
        );
        const archived = try self.cache.get(&definition_digest);
        const plan = archived.protocolPlan() orelse
            return error.HistoricalProtocolBindingMismatch;
        if (self.protocol_state == null) {
            self.protocol_state = protocol.ReplayState.init(plan);
        }
        try protocol.activateCheckpoint(
            self.allocator,
            plan,
            &self.protocol_state.?,
        );
        const encoded = try protocol.encodeCheckpointAlloc(
            self.allocator,
            &self.protocol_state.?,
            &definition_digest,
        );
        defer self.allocator.free(encoded);
        if (!std.mem.eql(u8, encoded, self.checkpoint_bytes)) {
            return error.SegmentedCheckpointStateMismatch;
        }
        self.checkpoint_verified = true;
    }

    fn rowForRecord(
        self: *StreamEventValidator,
        record_index: usize,
    ) !custody.BindingRow {
        const row = if (self.history_rows) |history|
            try history.current()
        else if (self.row_index < self.rows.len)
            self.rows[self.row_index]
        else
            return error.StoreBindingRecordCountMismatch;
        const start = row.record_start orelse
            return error.StoreBindingRecordRangeMissing;
        const end = row.record_end orelse
            return error.StoreBindingRecordRangeMissing;
        if (record_index < start or record_index >= end) {
            return error.StoreBindingRecordCountMismatch;
        }
        return row;
    }

    fn beginRow(
        self: *StreamEventValidator,
        row: custody.BindingRow,
        record: durable_store.EventRecordView,
    ) !void {
        self.row_hash = EventHash.init(.{});
        const extent_start = std.math.add(
            usize,
            self.extent_offset,
            record.extent_start,
        ) catch return error.StoreBindingExtentMismatch;
        if (row.extent_start != extent_start) {
            return error.StoreBindingExtentMismatch;
        }
        if (self.batch_items.items.len != 0 and !self.cache.contains(row.definition_digest)) {
            try self.flushBatch();
        }
        self.resolved_effect = try resolveEffect(self.cache, self.slot, row);
        self.row_parameters = try self.parametersForRow(
            self.resolved_effect.?,
            row,
        );
    }

    fn verifyEffectRecord(
        self: *StreamEventValidator,
        resolved: ResolvedEffect,
        row: custody.BindingRow,
        start: usize,
        end: usize,
        record: durable_store.EventRecordView,
        defer_digest: bool,
    ) !void {
        switch (resolved.effect.kind) {
            .compare_append => {
                if (row.kind != .admission) {
                    return error.HistoricalEffectKindMismatch;
                }
                const extent_start = std.math.add(
                    usize,
                    self.extent_offset,
                    record.extent_start,
                ) catch return error.StoreBindingExtentMismatch;
                const extent_end = std.math.add(
                    usize,
                    self.extent_offset,
                    record.extent_end,
                ) catch return error.StoreBindingExtentMismatch;
                if (end != start + 1 or
                    row.extent_start != extent_start or
                    row.extent_end != extent_end)
                {
                    return error.StoreBindingExtentMismatch;
                }
                if (!defer_digest) self.row_hash.update(record.payload);
            },
            .create_new => {
                if (row.kind != .admission or self.row_index != 0 or
                    start != 0 or self.protocol_required)
                {
                    return error.HistoricalEffectKindMismatch;
                }
                self.row_hash.update(record.payload);
                self.row_hash.update("\n");
            },
            .bind_existing, .rebind_existing => if (row.kind != .existing_store_binding or
                self.row_index != 0 or start != 0)
            {
                return error.HistoricalEffectKindMismatch;
            },
            .compare_replace => return error.HistoricalEffectKindMismatch,
        }
    }

    fn finishRow(
        self: *StreamEventValidator,
        resolved: ResolvedEffect,
        row: custody.BindingRow,
        record: durable_store.EventRecordView,
    ) !void {
        if (resolved.effect.kind == .create_new) {
            const extent_end = std.math.add(
                usize,
                self.extent_offset,
                record.extent_end,
            ) catch return error.StoreBindingExtentMismatch;
            if (extent_end == std.math.maxInt(usize) or
                row.extent_end != extent_end + 1)
            {
                return error.StoreBindingExtentMismatch;
            }
        }
        if (resolved.effect.kind.isBinding()) {
            try self.advanceRow();
            return;
        }
        var digest: [EventHash.digest_length]u8 = undefined;
        self.row_hash.final(&digest);
        const hex = std.fmt.bytesToHex(digest, .lower);
        var formatted: [71]u8 = undefined;
        @memcpy(formatted[0..7], "sha256:");
        @memcpy(formatted[7..], &hex);
        if (!std.mem.eql(u8, &formatted, row.canonical_input_digest)) {
            return error.HistoricalInputDigestMismatch;
        }
        try self.advanceRow();
    }

    fn advanceRow(self: *StreamEventValidator) !void {
        self.resolved_effect = null;
        self.row_parameters = null;
        self.row_index += 1;
        if (self.history_rows) |history| try history.advance();
    }
};

fn validateStreamedEventEpoch(
    allocator: std.mem.Allocator,
    cache: *PlanCache,
    current_slot: storage.ResolvedSlot,
    rows: []const custody.BindingRow,
    path: []const u8,
    content_revision: []const u8,
    parameters: *const definition_core.parameters.Bindings,
    current_max_records: usize,
    protocol_required: bool,
    observer: anytype,
) !HistoryResult {
    const binding_covered_by_store_revision =
        rows.len == 1 and
        rows[0].kind == .existing_store_binding and
        rows[0].extent_start == 0 and
        std.mem.eql(
            u8,
            rows[0].canonical_input_digest,
            content_revision,
        );
    var validator = StreamEventValidator{
        .allocator = allocator,
        .worker_allocator = parallel.LockedAllocator.init(cache.scope.fs.io, allocator),
        .scratch_arena = std.heap.ArenaAllocator.init(allocator),
        .pool = parallel.Pool.init(cache.scope.fs.io),
        .cache = cache,
        .slot = current_slot,
        .rows = rows,
        .parameters = parameters,
        .protocol_required = protocol_required,
        .max_records = current_max_records,
        .observer = eraseReplayObserver(observer),
        .bound_prefix_verified = binding_covered_by_store_revision,
    };
    defer validator.deinitResources();
    errdefer if (validator.protocol_state) |*state| state.deinit(allocator);
    var backend = durable_store.PersistentEventStore.init(cache.scope.fs, path);
    var summary = backend.eventStore().scan(
        allocator,
        current_slot.max_bytes,
        .{
            .context = &validator,
            .visitFn = StreamEventValidator.visit,
            .rawFn = StreamEventValidator.observeRaw,
        },
    ) catch |err| {
        try validator.flushBatch();
        return err;
    };
    defer summary.deinit(allocator);
    try validator.flushBatch();
    try validateStreamSummary(
        &validator,
        rows,
        &summary,
        content_revision,
        current_max_records,
        protocol_required,
    );
    return .{
        .records_validated = summary.record_count,
        .protocol_state = validator.protocol_state,
        .append_context = summary.append_context,
    };
}

fn digestBytes(digest: []const u8) ?[71]u8 {
    if (digest.len != 71) return null;
    var out: [71]u8 = undefined;
    @memcpy(&out, digest);
    return out;
}

fn plainReplayIsValid(
    scratch: std.mem.Allocator,
    resolved: ResolvedEffect,
    stored_len: usize,
    require_canonical: bool,
    input: protocol.PlainInput,
) !bool {
    const mat = &resolved.effect.event.?;
    const plan = resolved.archived.validationPlan();
    const index = resolved.effect.input_index;
    const max_bytes = @min(plan.inputs[index].max_bytes, plan.max_input_bytes);
    const fits = protocol.plainFastReconstructSafe(
        mat,
        stored_len,
        max_bytes,
        require_canonical,
    );
    const len = input.canonical_len orelse if (fits)
        0
    else
        try protocol.plainReconstructedInputLen(scratch, mat, input.value);
    return validation.executeReplayParsed(scratch, plan, index, len, input.value);
}

fn batchModeFor(
    resolved: ResolvedEffect,
    protocol_required: bool,
) ?BatchMode {
    const historical_plan = historicalProtocolPlan(resolved);
    if ((historical_plan != null) != protocol_required) return null;
    if (resolved.effect.event) |*mat| {
        if (historical_plan) |plan| {
            if (plan.mode != .plain) return null;
        }
        if (!protocol.plainFastReconstructSupported(mat)) return null;
        if (protocol.plainRecordIsStateless(mat)) return .plain_stateless;
        if (protocol.plainBodyAndFieldsAreStateless(mat)) return .plain_stateful_derivations;
        return null;
    }
    const input = resolved.archived.definitionPlan().inputs[resolved.effect.input_index];
    return if (input.codec == .json) .raw_json else null;
}

fn matchesRowDigest(bytes: []const u8, expected: []const u8) bool {
    var hasher = EventHash.init(.{});
    hasher.update(bytes);
    var digest: [EventHash.digest_length]u8 = undefined;
    hasher.final(&digest);
    const hex = std.fmt.bytesToHex(digest, .lower);
    var formatted: [71]u8 = undefined;
    @memcpy(formatted[0..7], "sha256:");
    @memcpy(formatted[7..], &hex);
    return std.mem.eql(u8, &formatted, expected);
}

fn longerItemFirst(items: []const BatchItem, left: u16, right: u16) bool {
    return items[left].len > items[right].len;
}

fn processBatchRange(
    worker_index: usize,
    start: usize,
    end: usize,
    ctx: BatchWorkerContext,
) void {
    const scratch = ctx.worker_arenas[worker_index].?.allocator();
    for (ctx.order[start..end]) |i| {
        const item = ctx.items[i];
        const bytes = ctx.bytes[item.offset .. item.offset + item.len];
        ctx.results[i] = processBatchItem(scratch, item, bytes, ctx.observer);
    }
}

fn processBatchItem(
    scratch: std.mem.Allocator,
    item: BatchItem,
    bytes: []const u8,
    observer: ReplayObserver,
) BatchResult {
    var result: BatchResult = .{};
    switch (item.mode) {
        .raw_json => processRawBatchItem(scratch, item, bytes, observer, &result),
        .plain_stateless => processPlainStatelessBatchItem(scratch, item, bytes, observer, &result),
        .plain_stateful_derivations => processPlainStatefulBatchItem(
            scratch,
            item,
            bytes,
            observer,
            &result,
        ),
    }
    if (result.err == null and !result.fallback_sequential) {
        if (item.expected_row_digest) |expected| {
            result.row_digest_mismatch = !matchesRowDigest(bytes, expected);
        }
    }
    return result;
}

fn processRawBatchItem(
    scratch: std.mem.Allocator,
    item: BatchItem,
    bytes: []const u8,
    observer: ReplayObserver,
    result: *BatchResult,
) void {
    const plan = item.resolved.archived.validationPlan();
    const idx = item.resolved.effect.input_index;
    if (bytes.len > plan.inputs[idx].max_bytes or bytes.len > plan.max_input_bytes) {
        result.err = error.HistoricalArtifactInvalid;
        return;
    }
    var parsed = fast_json.parseValueWithMetaLeaky(
        scratch,
        bytes,
        .{ .parse_numbers = false },
    ) catch |err| {
        result.err = if (err == error.OutOfMemory)
            error.OutOfMemory
        else
            error.HistoricalArtifactInvalid;
        return;
    };
    const valid = validation.executeReplayParsed(
        scratch,
        plan,
        idx,
        bytes.len,
        parsed.value,
    ) catch |err| {
        result.err = err;
        return;
    };
    if (!valid) {
        result.err = error.HistoricalArtifactInvalid;
        return;
    }
    if (parsed.meta.has_number_string) {
        validation.normalizeValueNumbers(scratch, &parsed.value) catch |err| {
            result.err = err;
            return;
        };
    }
    if (item.require_canonical) {
        verifyRawCanonical(scratch, parsed.value, bytes) catch |err| {
            result.err = err;
            return;
        };
    }
    result.value = parsed.value;
    if (observer.precompute_fn) |precompute| {
        result.precomputed = precompute(
            observer.context,
            scratch,
            parsed.value,
            bytes,
        ) catch |err| .{ .valid = true, .precompute_err = err };
    }
}

fn verifyRawCanonical(
    scratch: std.mem.Allocator,
    value: std.json.Value,
    bytes: []const u8,
) !void {
    var buffer: [512]u8 = undefined;
    var cmp = fast_json.ComparingWriter.init(bytes, &buffer);
    try fast_json.writeCanonicalJsonFast(scratch, &cmp.writer, value);
    if (!try cmp.matches()) return error.HistoricalArtifactNotCanonical;
}

fn processPlainStatelessBatchItem(
    scratch: std.mem.Allocator,
    item: BatchItem,
    bytes: []const u8,
    observer: ReplayObserver,
    result: *BatchResult,
) void {
    const mat = &item.resolved.effect.event.?;
    const parsed = fast_json.parseValueWithMetaLeaky(
        scratch,
        bytes,
        .{ .parse_numbers = true },
    ) catch |err| {
        result.err = err;
        return;
    };
    if (parsed.meta.has_fallback_float or parsed.meta.has_number_string) {
        result.fallback_sequential = true;
        return;
    }
    protocol.verifyCanonicalPlainStoredEvent(
        scratch,
        mat,
        parsed.value,
        bytes,
        item.require_canonical,
    ) catch |err| {
        result.err = err;
        return;
    };
    const reconstructed = protocol.reconstructPlainInputValueLeaky(
        scratch,
        null,
        mat,
        parsed.value,
    ) catch |err| {
        result.err = err;
        return;
    };
    const valid = plainReplayIsValid(
        scratch,
        item.resolved,
        bytes.len,
        item.require_canonical,
        reconstructed,
    ) catch |err| {
        result.err = err;
        return;
    };
    if (!valid) {
        result.err = error.HistoricalArtifactInvalid;
        return;
    }
    result.value = parsed.value;
    if (observer.precompute_fn) |precompute| {
        result.precomputed = precompute(
            observer.context,
            scratch,
            parsed.value,
            bytes,
        ) catch |err| .{ .valid = true, .precompute_err = err };
    }
}

fn processPlainStatefulBatchItem(
    scratch: std.mem.Allocator,
    item: BatchItem,
    bytes: []const u8,
    observer: ReplayObserver,
    result: *BatchResult,
) void {
    const mat = &item.resolved.effect.event.?;
    const parsed = fast_json.parseValueWithMetaLeaky(
        scratch,
        bytes,
        .{ .parse_numbers = true },
    ) catch |err| {
        result.err = err;
        return;
    };
    if (parsed.meta.has_fallback_float or parsed.meta.has_number_string) {
        result.fallback_sequential = true;
        return;
    }
    protocol.verifyCanonicalPlainStoredEvent(
        scratch,
        mat,
        parsed.value,
        bytes,
        item.require_canonical,
    ) catch |err| {
        result.err = err;
        return;
    };
    const unchecked = protocol.reconstructPlainInputUncheckedLeaky(
        scratch,
        mat,
        parsed.value,
    ) catch |err| {
        result.err = err;
        return;
    };
    if (plainReplayIsValid(
        scratch,
        item.resolved,
        bytes.len,
        item.require_canonical,
        .{ .value = unchecked.reconstructed },
    )) |valid| {
        result.validation_invalid = !valid;
    } else |err| {
        result.validation_err = err;
    }
    const ptr = scratch.create(protocol.PlainUncheckedReconstruction) catch |err| {
        result.err = err;
        return;
    };
    ptr.* = unchecked;
    result.value = parsed.value;
    result.unchecked = ptr;
    if (result.validation_err == null and !result.validation_invalid) {
        if (observer.precompute_fn) |precompute| {
            result.precomputed = precompute(
                observer.context,
                scratch,
                parsed.value,
                bytes,
            ) catch |err| .{ .valid = true, .precompute_err = err };
        }
    }
}

fn validateStreamSummary(
    validator: *const StreamEventValidator,
    rows: []const custody.BindingRow,
    summary: *const durable_store.EventScanSummary,
    content_revision: []const u8,
    current_max_records: usize,
    protocol_required: bool,
) !void {
    if (!summary.exists or summary.record_count == 0) {
        return error.HistoricalArtifactInvalid;
    }
    if (summary.record_count > current_max_records) {
        return error.CurrentStoreRecordBoundsExceeded;
    }
    if (validator.row_index != rows.len or
        rows[rows.len - 1].record_end.? != summary.record_count)
    {
        return error.StoreBindingRecordCountMismatch;
    }
    if (!std.mem.eql(u8, summary.revision, content_revision)) {
        return error.HistoricalRevisionMismatch;
    }
    if (rows[0].kind == .existing_store_binding and
        !validator.bound_prefix_verified)
    {
        return error.HistoricalInputDigestMismatch;
    }
    if (protocol_required and validator.protocol_state == null) {
        return error.HistoricalProtocolBindingMismatch;
    }
}

const HistoryResult = struct {
    records_validated: usize,
    protocol_state: ?protocol.ReplayState,
    append_context: ?durable_store.EventAppendContext = null,
};

pub const RevisionDependency = struct {
    digest: []const u8,
    max_bytes: usize,
};

pub const HistoryEpoch = struct {
    binding_rows: usize,
    revision_index: usize,
};

pub const HistoryDependencies = struct {
    definitions: []const []const u8,
    revisions: []const RevisionDependency,
    epochs: []const HistoryEpoch,

    pub fn deinit(self: *HistoryDependencies, allocator: std.mem.Allocator) void {
        allocator.free(self.definitions);
        allocator.free(self.revisions);
        allocator.free(self.epochs);
        self.* = undefined;
    }
};

pub fn collectHistoryDependencies(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    repo_root: []const u8,
    definition_id: []const u8,
    slot: storage.ResolvedSlot,
    snapshot: *const custody.SlotSnapshot,
    max_dependencies: usize,
) !HistoryDependencies {
    if (snapshot.binding.rows.len == 0) return error.InvalidStoreBinding;
    var cache = PlanCache{
        .scope = scope,
        .allocator = allocator,
        .repo_root = repo_root,
        .definition_id = definition_id,
    };
    defer cache.deinit();
    var definitions: std.ArrayList([]const u8) = .empty;
    defer definitions.deinit(allocator);
    var revisions: std.ArrayList(RevisionDependency) = .empty;
    defer revisions.deinit(allocator);
    var epochs: std.ArrayList(HistoryEpoch) = .empty;
    defer epochs.deinit(allocator);
    var revision_indices: std.StringHashMapUnmanaged(usize) = .empty;
    defer revision_indices.deinit(allocator);
    var epoch_start: usize = 0;
    for (snapshot.binding.rows, 0..) |row, index| {
        const unseen_definition = !cache.indices.contains(row.definition_digest);
        if (unseen_definition and definitions.items.len + revisions.items.len >=
            max_dependencies)
        {
            return error.HistoricalDependencyBoundExceeded;
        }
        const resolved = try resolveEffect(&cache, slot, row);
        if (unseen_definition) try definitions.append(allocator, row.definition_digest);
        if (row.kind != .admission or resolved.effect.kind != .compare_replace) continue;
        if (index == epoch_start) return error.HistoricalReplaceWithoutState;
        const digest = row.revision_before orelse return error.HistoricalReplaceWithoutState;
        if (revision_indices.get(digest)) |revision_index| {
            revisions.items[revision_index].max_bytes = @max(
                revisions.items[revision_index].max_bytes,
                resolved.slot.max_bytes,
            );
        } else {
            if (definitions.items.len + revisions.items.len >= max_dependencies) {
                return error.HistoricalDependencyBoundExceeded;
            }
            try revisions.append(allocator, .{
                .digest = digest,
                .max_bytes = resolved.slot.max_bytes,
            });
            try revision_indices.putNoClobber(allocator, digest, revisions.items.len - 1);
        }
        try epochs.append(allocator, .{
            .binding_rows = index,
            .revision_index = revision_indices.get(digest).?,
        });
        epoch_start = index;
    }
    const definition_digests = try definitions.toOwnedSlice(allocator);
    errdefer allocator.free(definition_digests);
    const revision_dependencies = try revisions.toOwnedSlice(allocator);
    errdefer allocator.free(revision_dependencies);
    return .{
        .definitions = definition_digests,
        .revisions = revision_dependencies,
        .epochs = try epochs.toOwnedSlice(allocator),
    };
}

fn validateHistory(
    allocator: std.mem.Allocator,
    cache: *PlanCache,
    current_slot: storage.ResolvedSlot,
    snapshot: *const custody.SlotSnapshot,
    parameters: *const definition_core.parameters.Bindings,
    current_max_records: usize,
    protocol_required: bool,
    observer: anytype,
) !HistoryResult {
    if (snapshot.binding.rows.len == 0) return error.InvalidStoreBinding;
    var epoch_start: usize = 0;
    for (snapshot.binding.rows, 0..) |row, index| {
        const resolved = try resolveEffect(cache, current_slot, row);
        if (row.kind == .admission and
            resolved.effect.kind == .compare_replace)
        {
            if (protocol_required) {
                return error.ProtocolHistoryMustBeAppendOnly;
            }
            if (index == epoch_start) {
                return error.HistoricalReplaceWithoutState;
            }
            const prior_revision = row.revision_before orelse
                return error.HistoricalReplaceWithoutState;
            const prior_content = try revision_archive.load(
                cache.scope,
                allocator,
                cache.repo_root,
                prior_revision,
                resolved.slot.max_bytes,
            );
            defer allocator.free(prior_content);
            var ignored: IgnoreRecords = .{};
            _ = try validateEpoch(
                allocator,
                cache,
                current_slot,
                snapshot.binding.rows[epoch_start..index],
                prior_content,
                prior_revision,
                parameters,
                null,
                false,
                &ignored,
            );
            epoch_start = index;
        }
    }
    return validateEpoch(
        allocator,
        cache,
        current_slot,
        snapshot.binding.rows[epoch_start..],
        snapshot.content,
        snapshot.revision,
        parameters,
        current_max_records,
        protocol_required,
        observer,
    );
}

const ResolvedEffect = struct {
    archived: *const ArchivedPlan,
    effect: storage.Effect,
    slot: storage.Slot,
};

fn resolveEffect(
    cache: *PlanCache,
    current_slot: storage.ResolvedSlot,
    row: custody.BindingRow,
) !ResolvedEffect {
    const archived = cache.get(row.definition_digest) catch |err| switch (err) {
        error.FileNotFound => return error.HistoricalDefinitionMissing,
        else => return err,
    };
    const operation = archived.storagePlan().findOperation(
        row.operation,
    ) orelse return error.HistoricalOperationMissing;
    const effect = findEffectForSlot(
        archived.storagePlan(),
        operation,
        current_slot,
    ) orelse return error.HistoricalEffectMissing;
    const historical_slot = archived.storagePlan().slots[effect.slot_index];
    if (historical_slot.kind != current_slot.kind or
        historical_slot.codec != current_slot.codec)
    {
        return error.HistoricalSlotShapeMismatch;
    }
    return .{
        .archived = archived,
        .effect = effect,
        .slot = historical_slot,
    };
}

fn validateEpoch(
    allocator: std.mem.Allocator,
    cache: *PlanCache,
    current_slot: storage.ResolvedSlot,
    rows: []const custody.BindingRow,
    content: []const u8,
    content_revision: []const u8,
    parameters: *const definition_core.parameters.Bindings,
    current_max_records: ?usize,
    protocol_required: bool,
    observer: anytype,
) !HistoryResult {
    if (rows.len == 0) return error.InvalidStoreBinding;
    if (!std.mem.eql(
        u8,
        content_revision,
        rows[rows.len - 1].revision_after,
    )) {
        return error.HistoricalRevisionMismatch;
    }
    return switch (current_slot.kind) {
        .document => if (protocol_required)
            error.ProtocolRequiresEventLogStorage
        else
            .{
                .records_validated = try validateDocumentEpoch(
                    allocator,
                    cache,
                    current_slot,
                    rows,
                    content,
                    content_revision,
                ),
                .protocol_state = null,
            },
        .event_log => validateEventEpoch(
            allocator,
            cache,
            current_slot,
            rows,
            content,
            content_revision,
            parameters,
            current_max_records,
            protocol_required,
            observer,
        ),
    };
}

fn validateDocumentEpoch(
    allocator: std.mem.Allocator,
    cache: *PlanCache,
    current_slot: storage.ResolvedSlot,
    rows: []const custody.BindingRow,
    content: []const u8,
    content_revision: []const u8,
) !usize {
    if (rows.len != 1) return error.HistoricalDocumentReplayInvalid;
    const row = rows[0];
    try validateBoundExtent(
        allocator,
        row,
        content,
        content_revision,
    );
    if (row.record_start != null or row.record_end != null or
        row.extent_start != 0 or row.extent_end != content.len)
    {
        return error.StoreBindingExtentMismatch;
    }
    const resolved = try resolveEffect(cache, current_slot, row);
    switch (row.kind) {
        .existing_store_binding => {
            if (!resolved.effect.kind.isBinding()) {
                return error.HistoricalEffectKindMismatch;
            }
        },
        .admission => if (resolved.effect.kind != .create_new and
            resolved.effect.kind != .compare_replace)
        {
            return error.HistoricalEffectKindMismatch;
        },
    }
    try validateInput(
        allocator,
        resolved.archived,
        resolved.effect,
        content,
        row.kind == .admission,
    );
    return 1;
}

fn validateEventEpoch(
    allocator: std.mem.Allocator,
    cache: *PlanCache,
    current_slot: storage.ResolvedSlot,
    rows: []const custody.BindingRow,
    content: []const u8,
    content_revision: []const u8,
    parameters: *const definition_core.parameters.Bindings,
    current_max_records: ?usize,
    protocol_required: bool,
    observer: anytype,
) !HistoryResult {
    const records = try eventRecordsAlloc(allocator, content);
    defer allocator.free(records);
    if (current_max_records) |limit| {
        if (records.len > limit) {
            return error.CurrentStoreRecordBoundsExceeded;
        }
    }
    var expected_start: usize = 0;
    var protocol_state: ?protocol.ReplayState = null;
    errdefer if (protocol_state) |*state| state.deinit(allocator);
    for (rows, 0..) |row, index| {
        expected_start = try validateEventRow(
            allocator,
            cache,
            current_slot,
            row,
            index,
            expected_start,
            records,
            content,
            content_revision,
            parameters,
            protocol_required,
            &protocol_state,
            observer,
        );
    }
    if (expected_start != records.len) {
        return error.StoreBindingRecordCountMismatch;
    }
    if (protocol_required and protocol_state == null) {
        return error.HistoricalProtocolBindingMismatch;
    }
    return .{
        .records_validated = records.len,
        .protocol_state = protocol_state,
    };
}

fn eventRecordsAlloc(
    allocator: std.mem.Allocator,
    content: []const u8,
) ![][]const u8 {
    var records: std.ArrayList([]const u8) = .empty;
    errdefer records.deinit(allocator);
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line_with_cr| {
        const line = std.mem.trim(u8, line_with_cr, " \t\r");
        if (line.len == 0) continue;
        if (records.items.len == 10_000_000) {
            return error.HistoricalRecordBoundsExceeded;
        }
        try records.append(allocator, line);
    }
    if (records.items.len == 0) return error.HistoricalArtifactInvalid;
    return records.toOwnedSlice(allocator);
}

fn validateEventRow(
    allocator: std.mem.Allocator,
    cache: *PlanCache,
    current_slot: storage.ResolvedSlot,
    row: custody.BindingRow,
    index: usize,
    expected_start: usize,
    records: []const []const u8,
    content: []const u8,
    content_revision: []const u8,
    parameters: *const definition_core.parameters.Bindings,
    protocol_required: bool,
    protocol_state: *?protocol.ReplayState,
    observer: anytype,
) !usize {
    const record_start = row.record_start orelse
        return error.StoreBindingRecordRangeMissing;
    const record_end = row.record_end orelse
        return error.StoreBindingRecordRangeMissing;
    if (record_start != expected_start or record_end > records.len) {
        return error.StoreBindingRecordCountMismatch;
    }
    try validateBoundExtent(allocator, row, content, content_revision);
    const resolved = try resolveEffect(cache, current_slot, row);
    var historical_parameters = if (row.parameter_environment) |environment|
        try definition_core.parameters.fromCanonicalJson(
            allocator,
            &resolved.archived.definitionPlan().parameter_declarations,
            environment,
        )
    else
        null;
    defer if (historical_parameters) |*bindings| bindings.deinit(allocator);
    const row_parameters = if (historical_parameters) |*bindings|
        bindings
    else
        parameters;
    if (record_end > resolved.archived.definitionPlan().bounds.max_records) {
        return error.HistoricalRecordBoundsExceeded;
    }
    switch (row.kind) {
        .existing_store_binding => try validateExistingEvents(
            cache.scope.fs.io,
            allocator,
            resolved,
            index,
            records[record_start..record_end],
            row_parameters,
            protocol_required,
            protocol_state,
            observer,
        ),
        .admission => try validateAdmittedEvents(
            allocator,
            resolved,
            row,
            index,
            record_start,
            record_end,
            records.len,
            content,
            row_parameters,
            protocol_required,
            protocol_state,
            observer,
        ),
    }
    return record_end;
}

fn validateExistingEvents(
    io: std.Io,
    allocator: std.mem.Allocator,
    resolved: ResolvedEffect,
    index: usize,
    records: []const []const u8,
    parameters: *const definition_core.parameters.Bindings,
    protocol_required: bool,
    protocol_state: *?protocol.ReplayState,
    observer: anytype,
) !void {
    if (index != 0 or !resolved.effect.kind.isBinding()) {
        return error.HistoricalEffectKindMismatch;
    }
    if (records.len >= parallel_min_items) {
        if (existingEventsBatchMode(resolved, records, protocol_required)) |mode| {
            return validateExistingEventsParallel(
                io,
                allocator,
                resolved,
                records,
                parameters,
                protocol_required,
                protocol_state,
                mode,
                eraseReplayObserver(observer),
            );
        }
    }
    var scratch_arena = std.heap.ArenaAllocator.init(allocator);
    defer scratch_arena.deinit();
    for (records) |record| {
        _ = scratch_arena.reset(.retain_capacity);
        try validateEventInput(
            allocator,
            scratch_arena.allocator(),
            protocol_state,
            protocol_required,
            resolved,
            record,
            parameters,
            false,
            false,
            observer,
        );
    }
}

fn existingEventsBatchMode(
    resolved: ResolvedEffect,
    records: []const []const u8,
    protocol_required: bool,
) ?BatchMode {
    var total_bytes: usize = 0;
    for (records) |rec| total_bytes += rec.len;
    if (total_bytes < parallel_min_bytes) return null;
    return batchModeFor(resolved, protocol_required);
}

const ExistingWorkerContext = struct {
    records: []const []const u8,
    resolved: ResolvedEffect,
    parameters: *const definition_core.parameters.Bindings,
    mode: BatchMode,
    results: []BatchResult,
    worker_arenas: *[parallel.max_workers]?std.heap.ArenaAllocator,
    observer: ReplayObserver,
};

fn processExistingRange(
    worker_index: usize,
    start: usize,
    end: usize,
    ctx: ExistingWorkerContext,
) void {
    const scratch = ctx.worker_arenas[worker_index].?.allocator();
    for (start..end) |i| {
        const item: BatchItem = .{
            .offset = 0,
            .len = ctx.records[i].len,
            .resolved = ctx.resolved,
            .row_parameters = ctx.parameters,
            .require_canonical = false,
            .mode = ctx.mode,
        };
        ctx.results[i] = processBatchItem(scratch, item, ctx.records[i], ctx.observer);
    }
}

fn nextExistingBatchEnd(records: []const []const u8, start: usize) usize {
    var end = start;
    var total_bytes: usize = 0;
    while (end < records.len and end - start < batch_max_items) : (end += 1) {
        const next_bytes = std.math.add(
            usize,
            total_bytes,
            records[end].len,
        ) catch break;
        if (end > start and next_bytes > batch_max_bytes) break;
        total_bytes = next_bytes;
    }
    if (end == start and start < records.len) return start + 1;
    return end;
}

fn validateExistingEventsParallel(
    io: std.Io,
    allocator: std.mem.Allocator,
    resolved: ResolvedEffect,
    records: []const []const u8,
    parameters: *const definition_core.parameters.Bindings,
    protocol_required: bool,
    protocol_state: *?protocol.ReplayState,
    mode: BatchMode,
    observer: ReplayObserver,
) !void {
    var pool = parallel.Pool.init(io);
    var worker_allocator = parallel.LockedAllocator.init(io, allocator);
    var worker_arenas: [parallel.max_workers]?std.heap.ArenaAllocator = @splat(null);
    defer {
        pool.deinit();
        for (&worker_arenas) |*maybe_arena| {
            if (maybe_arena.*) |*arena| arena.deinit();
        }
    }
    const workers = parallel.workerCount(records.len, 16);
    for (0..workers) |w| {
        worker_arenas[w] = std.heap.ArenaAllocator.init(worker_allocator.allocator());
    }
    var results = try allocator.alloc(BatchResult, @min(records.len, batch_max_items));
    defer allocator.free(results);
    var scratch_arena = std.heap.ArenaAllocator.init(allocator);
    defer scratch_arena.deinit();
    var mutable_observer = observer;
    var activated_protocol = false;
    var pos: usize = 0;
    while (pos < records.len) {
        const end = nextExistingBatchEnd(records, pos);
        const slice = records[pos..end];
        const res_slice = results[0..slice.len];
        @memset(res_slice, .{});
        const ctx: ExistingWorkerContext = .{
            .records = slice,
            .resolved = resolved,
            .parameters = parameters,
            .mode = mode,
            .results = res_slice,
            .worker_arenas = &worker_arenas,
            .observer = mutable_observer,
        };
        const slice_workers = @min(parallel.workerCount(slice.len, 16), workers);
        pool.runChunks(slice.len, 16, slice_workers, ctx, processExistingRange);
        for (slice, res_slice) |rec, *res| {
            try foldExistingBatchItem(
                allocator,
                &scratch_arena,
                resolved,
                rec,
                parameters,
                protocol_required,
                protocol_state,
                &activated_protocol,
                mode,
                &mutable_observer,
                res,
            );
        }
        for (0..workers) |w| _ = worker_arenas[w].?.reset(.retain_capacity);
        pos = end;
    }
}

fn activateHistoricalState(
    allocator: std.mem.Allocator,
    plan: *const protocol.Plan,
    protocol_state: *?protocol.ReplayState,
    activated: *bool,
) !void {
    if (activated.*) return;
    if (protocol_state.*) |*state| {
        try protocol.activateCheckpoint(allocator, plan, state);
        activated.* = true;
    }
}

fn foldExistingBatchItem(
    allocator: std.mem.Allocator,
    scratch_arena: *std.heap.ArenaAllocator,
    resolved: ResolvedEffect,
    bytes: []const u8,
    parameters: *const definition_core.parameters.Bindings,
    protocol_required: bool,
    protocol_state: *?protocol.ReplayState,
    activated_protocol: *bool,
    mode: BatchMode,
    observer: *ReplayObserver,
    res: *const BatchResult,
) !void {
    if (res.fallback_sequential) {
        activated_protocol.* = false;
        defer _ = scratch_arena.reset(.retain_capacity);
        return validateEventInput(
            allocator,
            scratch_arena.allocator(),
            protocol_state,
            protocol_required,
            resolved,
            bytes,
            parameters,
            false,
            false,
            observer,
        );
    }
    const historical_plan = historicalProtocolPlan(resolved);
    if (historical_plan) |plan| {
        try activateHistoricalState(allocator, plan, protocol_state, activated_protocol);
    }
    if (res.err) |err| return err;
    if (historical_plan) |plan| {
        if (mode != .raw_json and plan.mode != .plain) {
            return error.HistoricalProtocolBindingMismatch;
        }
        if (protocol_state.* == null) {
            protocol_state.* = protocol.ReplayState.init(plan);
            activated_protocol.* = false;
        }
    }
    if (mode == .plain_stateful_derivations) {
        try validateExistingStatefulDerivations(
            scratch_arena,
            resolved,
            bytes.len,
            protocol_state,
            res,
        );
    }
    if (historical_plan) |plan| {
        try applyHistoricalValue(
            allocator,
            plan,
            &protocol_state.*.?,
            res.value,
            parameters,
            false,
        );
    }
    try notifyFoldObserver(
        observer,
        bytes,
        if (protocol_state.*) |*state| state else null,
        historical_plan,
        res,
    );
}

fn notifyFoldObserver(
    observer: *ReplayObserver,
    bytes: []const u8,
    state_ptr: ?*const protocol.ReplayState,
    historical_plan: ?*const protocol.Plan,
    res: *const BatchResult,
) !void {
    if (res.precomputed.precompute_err) |err| return err;
    if (res.precomputed.valid) {
        try observer.observeReplayPrecomputed(
            res.value,
            bytes,
            state_ptr,
            historical_plan,
            res.precomputed,
        );
    } else {
        try observer.observeReplay(res.value, bytes, state_ptr, historical_plan);
    }
}

fn validateExistingStatefulDerivations(
    scratch_arena: *std.heap.ArenaAllocator,
    resolved: ResolvedEffect,
    stored_len: usize,
    protocol_state: *?protocol.ReplayState,
    res: *const BatchResult,
) !void {
    defer _ = scratch_arena.reset(.retain_capacity);
    const state_ptr = if (protocol_state.*) |*state| state else null;
    const recovered = try protocol.validatePlainDerivationsLeaky(
        scratch_arena.allocator(),
        state_ptr,
        &resolved.effect.event.?,
        res.unchecked.?,
    );
    if (recovered) |canonical| {
        const valid = try plainReplayIsValid(
            scratch_arena.allocator(),
            resolved,
            stored_len,
            false,
            canonical,
        );
        if (!valid) return error.HistoricalArtifactInvalid;
    } else {
        if (res.validation_err) |err| return err;
        if (res.validation_invalid) return error.HistoricalArtifactInvalid;
    }
}

fn validateAdmittedEvents(
    allocator: std.mem.Allocator,
    resolved: ResolvedEffect,
    row: custody.BindingRow,
    index: usize,
    record_start: usize,
    record_end: usize,
    record_count: usize,
    content: []const u8,
    parameters: *const definition_core.parameters.Bindings,
    protocol_required: bool,
    protocol_state: *?protocol.ReplayState,
    observer: anytype,
) !void {
    switch (resolved.effect.kind) {
        .compare_append => {
            if (record_end != record_start + 1) {
                return error.StoreBindingRecordCountMismatch;
            }
            var scratch_arena = std.heap.ArenaAllocator.init(allocator);
            defer scratch_arena.deinit();
            try validateEventInput(
                allocator,
                scratch_arena.allocator(),
                protocol_state,
                protocol_required,
                resolved,
                content[row.extent_start..row.extent_end],
                parameters,
                true,
                false,
                observer,
            );
        },
        .create_new, .compare_replace => {
            if (index != 0 or record_start != 0 or
                record_end != record_count or
                row.extent_start != 0 or row.extent_end != content.len)
            {
                return error.StoreBindingExtentMismatch;
            }
            try validateInput(
                allocator,
                resolved.archived,
                resolved.effect,
                content,
                true,
            );
            if (protocol_required) {
                return error.ProtocolHistoryMustBeAppendOnly;
            }
        },
        .bind_existing, .rebind_existing => return error.HistoricalEffectKindMismatch,
    }
}

fn validateBoundExtent(
    allocator: std.mem.Allocator,
    row: custody.BindingRow,
    content: []const u8,
    content_revision: []const u8,
) !void {
    if (row.extent_start > row.extent_end or
        row.extent_end > content.len)
    {
        return error.StoreBindingExtentMismatch;
    }
    if (row.extent_start == 0 and row.extent_end == content.len) {
        // Custody and the revision archive already verified this digest
        // against the complete content.
        if (!std.mem.eql(
            u8,
            content_revision,
            row.canonical_input_digest,
        )) {
            return error.HistoricalInputDigestMismatch;
        }
        return;
    }
    const digest = try definition_core.canonical_json.digestBytesAlloc(
        allocator,
        content[row.extent_start..row.extent_end],
    );
    defer allocator.free(digest);
    if (!std.mem.eql(u8, digest, row.canonical_input_digest)) {
        return error.HistoricalInputDigestMismatch;
    }
}

fn validateInput(
    allocator: std.mem.Allocator,
    archived: *const ArchivedPlan,
    effect: storage.Effect,
    bytes: []const u8,
    require_canonical: bool,
) !void {
    const input = archived.definitionPlan().inputs[effect.input_index];
    var execution = try validation.execute(
        allocator,
        archived.validationPlan(),
        &.{.{ .name = input.name, .bytes = bytes }},
    );
    defer execution.deinit();
    if (!execution.isValid()) return error.HistoricalArtifactInvalid;
    if (!require_canonical) return;
    const canonical = try materialization.canonicalizeInputAlloc(
        allocator,
        &execution,
        effect.input_index,
        input.codec,
    );
    defer allocator.free(canonical);
    if (!std.mem.eql(u8, canonical, bytes)) {
        return error.HistoricalArtifactNotCanonical;
    }
}

fn validateEventInput(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    protocol_state: *?protocol.ReplayState,
    protocol_required: bool,
    resolved: ResolvedEffect,
    bytes: []const u8,
    parameters: *const definition_core.parameters.Bindings,
    require_canonical: bool,
    lifetime_protocol: bool,
    observer: anytype,
) !void {
    const input =
        resolved.archived.definitionPlan().inputs[resolved.effect.input_index];
    const historical_plan = historicalProtocolPlan(resolved);
    if ((historical_plan != null) != protocol_required) {
        return error.HistoricalProtocolBindingMismatch;
    }
    if (historical_plan) |plan| {
        if (protocol_state.*) |*state| {
            try protocol.activateCheckpoint(allocator, plan, state);
        }
    }
    if (resolved.effect.event) |*event_materialization| {
        return validateMaterializedEvent(
            allocator,
            scratch,
            protocol_state,
            historical_plan,
            resolved,
            input,
            event_materialization,
            bytes,
            parameters,
            require_canonical,
            lifetime_protocol,
            observer,
        );
    }
    try validateRawEvent(
        allocator,
        scratch,
        protocol_state,
        historical_plan,
        resolved,
        input,
        bytes,
        parameters,
        require_canonical,
        lifetime_protocol,
        observer,
    );
}

fn historicalProtocolPlan(
    resolved: ResolvedEffect,
) ?*const protocol.Plan {
    const plan = resolved.archived.protocolPlan() orelse return null;
    if (plan.target_slot_index != resolved.effect.slot_index) return null;
    return plan;
}

fn validateMaterializedEvent(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    protocol_state: *?protocol.ReplayState,
    historical_plan: ?*const protocol.Plan,
    resolved: ResolvedEffect,
    input: definition.Input,
    materialization_plan: *const storage.EventMaterialization,
    bytes: []const u8,
    parameters: *const definition_core.parameters.Bindings,
    require_canonical: bool,
    lifetime_protocol: bool,
    observer: anytype,
) !void {
    const parsed = try fast_json.parseValueWithMetaLeaky(
        scratch,
        bytes,
        .{ .parse_numbers = true },
    );
    if (canUsePlainFastPath(materialization_plan, parsed.meta)) {
        return validatePlainMaterializedEventFast(
            allocator,
            scratch,
            protocol_state,
            historical_plan,
            resolved,
            materialization_plan,
            parsed.value,
            bytes,
            parameters,
            require_canonical,
            lifetime_protocol,
            observer,
        );
    }
    return validateMaterializedEventSlow(
        allocator,
        scratch,
        protocol_state,
        historical_plan,
        resolved,
        input,
        materialization_plan,
        parsed.value,
        bytes,
        parameters,
        require_canonical,
        lifetime_protocol,
        observer,
    );
}

fn validateMaterializedEventSlow(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    protocol_state: *?protocol.ReplayState,
    historical_plan: ?*const protocol.Plan,
    resolved: ResolvedEffect,
    input: definition.Input,
    materialization_plan: *const storage.EventMaterialization,
    value: std.json.Value,
    bytes: []const u8,
    parameters: *const definition_core.parameters.Bindings,
    require_canonical: bool,
    lifetime_protocol: bool,
    observer: anytype,
) !void {
    const canonical_event = try canonicalStoredEventAlloc(
        scratch,
        materialization_plan,
        value,
    );
    if (require_canonical and !std.mem.eql(u8, canonical_event, bytes)) {
        return error.HistoricalArtifactNotCanonical;
    }
    const reconstructed = try reconstructStoredEventAlloc(
        scratch,
        protocol_state,
        historical_plan,
        materialization_plan,
        value,
    );
    var execution = try validation.execute(
        allocator,
        resolved.archived.validationPlan(),
        &.{.{ .name = input.name, .bytes = reconstructed }},
    );
    defer execution.deinit();
    if (!execution.isValid()) return error.HistoricalArtifactInvalid;
    if (historical_plan) |plan| try applyHistoricalValue(
        allocator,
        plan,
        &protocol_state.*.?,
        value,
        parameters,
        lifetime_protocol,
    );
    try notifyObserver(
        observer,
        value,
        bytes,
        if (protocol_state.*) |*state| state else null,
        historical_plan,
    );
}

fn canUsePlainFastPath(
    materialization_plan: *const storage.EventMaterialization,
    meta: fast_json.ParseMeta,
) bool {
    return !meta.has_fallback_float and
        !meta.has_number_string and
        protocol.plainFastReconstructSupported(materialization_plan);
}

fn validatePlainMaterializedEventFast(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    protocol_state: *?protocol.ReplayState,
    historical_plan: ?*const protocol.Plan,
    resolved: ResolvedEffect,
    materialization_plan: *const storage.EventMaterialization,
    value: std.json.Value,
    bytes: []const u8,
    parameters: *const definition_core.parameters.Bindings,
    require_canonical: bool,
    lifetime_protocol: bool,
    observer: anytype,
) !void {
    try protocol.verifyCanonicalPlainStoredEvent(
        scratch,
        materialization_plan,
        value,
        bytes,
        require_canonical,
    );
    if (historical_plan) |plan| {
        if (plan.mode != .plain) {
            return error.HistoricalProtocolBindingMismatch;
        }
        if (protocol_state.* == null) {
            protocol_state.* = protocol.ReplayState.init(plan);
        }
    }
    const reconstructed_value = try protocol.reconstructPlainInputValueLeaky(
        scratch,
        if (protocol_state.*) |*state| state else null,
        materialization_plan,
        value,
    );
    const valid = try plainReplayIsValid(
        scratch,
        resolved,
        bytes.len,
        require_canonical,
        reconstructed_value,
    );
    if (!valid) return error.HistoricalArtifactInvalid;
    if (historical_plan) |plan| try applyHistoricalValue(
        allocator,
        plan,
        &protocol_state.*.?,
        value,
        parameters,
        lifetime_protocol,
    );
    try notifyObserver(
        observer,
        value,
        bytes,
        if (protocol_state.*) |*state| state else null,
        historical_plan,
    );
}

fn applyHistoricalValue(
    allocator: std.mem.Allocator,
    plan: *const protocol.Plan,
    state: *protocol.ReplayState,
    value: std.json.Value,
    parameters: *const definition_core.parameters.Bindings,
    lifetime_protocol: bool,
) !void {
    if (lifetime_protocol) {
        return protocol.applyValueFullHistory(allocator, plan, state, value, parameters);
    }
    return protocol.applyValueBound(allocator, plan, state, value, parameters);
}

fn canonicalStoredEventAlloc(
    allocator: std.mem.Allocator,
    materialization_plan: *const storage.EventMaterialization,
    value: std.json.Value,
) ![]u8 {
    return switch (materialization_plan.mode) {
        .chained => definition_core.canonical_json.canonicalJsonAlloc(
            allocator,
            value,
        ),
        .plain => protocol.canonicalPlainStoredEventAlloc(
            allocator,
            materialization_plan,
            value,
        ),
    };
}

fn reconstructStoredEventAlloc(
    allocator: std.mem.Allocator,
    protocol_state: *?protocol.ReplayState,
    historical_plan: ?*const protocol.Plan,
    materialization_plan: *const storage.EventMaterialization,
    value: std.json.Value,
) ![]u8 {
    return switch (materialization_plan.mode) {
        .chained => chained: {
            const plan = historical_plan orelse
                return error.HistoricalProtocolBindingMismatch;
            if (plan.mode != .chained) {
                return error.HistoricalProtocolBindingMismatch;
            }
            if (protocol_state.* == null) {
                protocol_state.* = protocol.ReplayState.init(plan);
            }
            break :chained protocol.reconstructInputAlloc(
                allocator,
                plan,
                &protocol_state.*.?,
                materialization_plan,
                value,
            );
        },
        .plain => plain: {
            if (historical_plan) |plan| {
                if (plan.mode != .plain) {
                    return error.HistoricalProtocolBindingMismatch;
                }
                if (protocol_state.* == null) {
                    protocol_state.* = protocol.ReplayState.init(plan);
                }
            }
            break :plain protocol.reconstructPlainInputAlloc(
                allocator,
                if (protocol_state.*) |*state| state else null,
                materialization_plan,
                value,
            );
        },
    };
}

fn validateRawEvent(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    protocol_state: *?protocol.ReplayState,
    historical_plan: ?*const protocol.Plan,
    resolved: ResolvedEffect,
    input: definition.Input,
    bytes: []const u8,
    parameters: *const definition_core.parameters.Bindings,
    require_canonical: bool,
    lifetime_protocol: bool,
    observer: anytype,
) !void {
    if (input.codec == .json) {
        return validateRawJsonEventFast(
            allocator,
            scratch,
            protocol_state,
            historical_plan,
            resolved,
            bytes,
            parameters,
            require_canonical,
            lifetime_protocol,
            observer,
        );
    }
    var execution = try validation.execute(
        allocator,
        resolved.archived.validationPlan(),
        &.{.{ .name = input.name, .bytes = bytes }},
    );
    defer execution.deinit();
    if (!execution.isValid()) return error.HistoricalArtifactInvalid;
    if (require_canonical) {
        const canonical = try materialization.canonicalizeInputAlloc(
            allocator,
            &execution,
            resolved.effect.input_index,
            input.codec,
        );
        defer allocator.free(canonical);
        if (!std.mem.eql(u8, canonical, bytes)) {
            return error.HistoricalArtifactNotCanonical;
        }
    }
    if (historical_plan) |plan| {
        const event = execution.inputJson(resolved.effect.input_index) orelse
            return error.HistoricalProtocolInputMustBeJson;
        if (protocol_state.* == null) protocol_state.* = protocol.ReplayState.init(plan);
        try applyHistoricalValue(
            allocator,
            plan,
            &protocol_state.*.?,
            event,
            parameters,
            lifetime_protocol,
        );
        try notifyObserver(observer, event, bytes, &protocol_state.*.?, historical_plan);
    } else if (execution.inputJson(resolved.effect.input_index)) |event| {
        try notifyObserver(observer, event, bytes, null, null);
    }
}

fn validateRawJsonEventFast(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    protocol_state: *?protocol.ReplayState,
    historical_plan: ?*const protocol.Plan,
    resolved: ResolvedEffect,
    bytes: []const u8,
    parameters: *const definition_core.parameters.Bindings,
    require_canonical: bool,
    lifetime_protocol: bool,
    observer: anytype,
) !void {
    const plan = resolved.archived.validationPlan();
    const input_index = resolved.effect.input_index;
    if (bytes.len > plan.inputs[input_index].max_bytes or
        bytes.len > plan.max_input_bytes)
    {
        return error.HistoricalArtifactInvalid;
    }
    var parsed = fast_json.parseValueWithMetaLeaky(
        scratch,
        bytes,
        .{ .parse_numbers = false },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.HistoricalArtifactInvalid,
    };
    const valid = try validation.executeReplayParsed(
        scratch,
        plan,
        input_index,
        bytes.len,
        parsed.value,
    );
    if (!valid) return error.HistoricalArtifactInvalid;
    if (parsed.meta.has_number_string) {
        try validation.normalizeValueNumbers(scratch, &parsed.value);
    }
    if (require_canonical) {
        var buffer: [512]u8 = undefined;
        var cmp = fast_json.ComparingWriter.init(bytes, &buffer);
        try fast_json.writeCanonicalJsonFast(scratch, &cmp.writer, parsed.value);
        if (!try cmp.matches()) return error.HistoricalArtifactNotCanonical;
    }
    if (historical_plan) |proto_plan| {
        if (protocol_state.* == null) {
            protocol_state.* = protocol.ReplayState.init(proto_plan);
        }
        try applyHistoricalValue(
            allocator,
            proto_plan,
            &protocol_state.*.?,
            parsed.value,
            parameters,
            lifetime_protocol,
        );
        try notifyObserver(
            observer,
            parsed.value,
            bytes,
            if (protocol_state.*) |*state| state else null,
            historical_plan,
        );
    } else {
        try notifyObserver(observer, parsed.value, bytes, null, null);
    }
}

fn findEffectForSlot(
    storage_plan: *const storage.Plan,
    operation: *const storage.Operation,
    current_slot: storage.ResolvedSlot,
) ?storage.Effect {
    for (operation.effects) |effect| {
        const historical_slot = storage_plan.slots[effect.slot_index];
        if (std.mem.eql(
            u8,
            historical_slot.name,
            current_slot.name,
        ) and storage.pathTemplateMatches(
            historical_slot,
            current_slot.relative_path,
        )) return effect;
    }
    return null;
}

test "history dependencies retain definitions and only replacement revisions" {
    const allocator = std.testing.allocator;
    var scope_storage = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    const scope = &scope_storage;
    const first_source = @embedFile("fixtures/event-snapshot-definition.json");
    const second_source = try std.mem.replaceOwned(
        u8,
        allocator,
        first_source,
        "4096",
        "8192",
    );
    defer allocator.free(second_source);
    var definitions = std.testing.tmpDir(.{});
    defer definitions.cleanup();
    var repo = std.testing.tmpDir(.{});
    defer repo.cleanup();
    try repo.dir.createDirPath(std.testing.io, ".ledger/.definitions");
    const repo_root = try repo.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(repo_root);
    var closures: [2]definition_core.Closure = undefined;
    var loaded: usize = 0;
    defer for (closures[0..loaded]) |*closure| closure.deinit(allocator);
    const entries = [_][]const u8{ "first.json", "second.json" };
    for (entries, [_][]const u8{ first_source, second_source }, 0..) |entry, source, index| {
        try definitions.dir.writeFile(std.testing.io, .{ .sub_path = entry, .data = source });
        closures[index] = try definition_core.closure.loadFromDir(
            scope.fs.io,
            allocator,
            &definitions.dir,
            entry,
            .{},
        );
        loaded += 1;
        const content = try definition_archive.renderAlloc(
            allocator,
            "example/event-snapshot",
            entry,
            &closures[index],
        );
        defer allocator.free(content);
        const path = try definition_archive.pathAlloc(
            scope,
            allocator,
            repo_root,
            closures[index].digestSlice(),
        );
        defer allocator.free(path);
        try durable_store.writeTextAtomic(scope.fs, allocator, path, content);
    }
    try expectReplacementDependencies(scope, repo_root, &closures);
}

fn expectReplacementDependencies(
    scope: *storage_root.Scope,
    repo_root: []const u8,
    closures: *const [2]definition_core.Closure,
) !void {
    const allocator = std.testing.allocator;
    const revision = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    var rows = [_]custody.BindingRow{
        historyDependencyTestRow(closures[0].digestSlice(), "create", null, revision),
        historyDependencyTestRow(closures[0].digestSlice(), "replace", revision, revision),
        historyDependencyTestRow(closures[1].digestSlice(), "replace", revision, revision),
    };
    var snapshot = historyDependencyTestSnapshot(rows[0..1]);
    const slot: storage.ResolvedSlot = .{
        .name = "events",
        .relative_path = "example/selected/snapshots.jsonl",
        .owned_path = null,
        .kind = .event_log,
        .codec = .jsonl,
        .max_bytes = 8192,
    };
    var initial = try collectHistoryDependencies(
        scope,
        allocator,
        repo_root,
        "example/event-snapshot",
        slot,
        &snapshot,
        1,
    );
    defer initial.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), initial.definitions.len);
    try std.testing.expectEqual(@as(usize, 0), initial.revisions.len);
    snapshot.binding.rows = &rows;
    var dependencies = try collectHistoryDependencies(
        scope,
        allocator,
        repo_root,
        "example/event-snapshot",
        slot,
        &snapshot,
        3,
    );
    defer dependencies.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), dependencies.definitions.len);
    try std.testing.expectEqualStrings(closures[0].digestSlice(), dependencies.definitions[0]);
    try std.testing.expectEqualStrings(closures[1].digestSlice(), dependencies.definitions[1]);
    try std.testing.expectEqual(@as(usize, 1), dependencies.revisions.len);
    try std.testing.expectEqualStrings(revision, dependencies.revisions[0].digest);
    try std.testing.expectEqual(@as(usize, 8192), dependencies.revisions[0].max_bytes);
    try std.testing.expectError(error.HistoricalDependencyBoundExceeded, collectHistoryDependencies(
        scope,
        allocator,
        repo_root,
        "example/event-snapshot",
        slot,
        &snapshot,
        2,
    ));
}

fn historyDependencyTestRow(
    digest: []const u8,
    operation: []const u8,
    before: ?[]const u8,
    after: []const u8,
) custody.BindingRow {
    return .{
        .kind = .admission,
        .definition_digest = @constCast(digest),
        .operation = @constCast(operation),
        .input_digest = @constCast(after),
        .canonical_input_digest = @constCast(after),
        .parameter_environment = null,
        .revision_before = if (before) |value| @constCast(value) else null,
        .revision_after = @constCast(after),
        .idempotency_key = null,
        .record_start = 0,
        .record_end = 1,
        .extent_start = 0,
        .extent_end = 1,
    };
}

fn historyDependencyTestSnapshot(rows: []custody.BindingRow) custody.SlotSnapshot {
    return .{
        .exists = true,
        .path = @constCast(""),
        .content = @constCast(""),
        .revision = rows[rows.len - 1].revision_after,
        .binding = .{
            .exists = true,
            .bytes = @constCast(""),
            .digest = null,
            .last_revision = null,
            .rows = rows,
            .idempotency_match = false,
            .idempotency_match_index = null,
        },
    };
}

test "segmented rolling replay retains a bounded recent plan set" {
    var scope_storage = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    const scope = &scope_storage;
    const allocator = std.testing.allocator;
    const first_source = @embedFile("fixtures/plain-event-definition.json");
    const second_source = try std.mem.replaceOwned(
        u8,
        allocator,
        first_source,
        "\"max_output_bytes\":4096",
        "\"max_output_bytes\":4097",
    );
    defer allocator.free(second_source);
    var definitions = std.testing.tmpDir(.{});
    defer definitions.cleanup();
    try definitions.dir.writeFile(std.testing.io, .{
        .sub_path = "first.json",
        .data = first_source,
    });
    try definitions.dir.writeFile(std.testing.io, .{
        .sub_path = "second.json",
        .data = second_source,
    });
    var first = try definition_core.closure.loadFromDir(
        scope.fs.io,
        allocator,
        &definitions.dir,
        "first.json",
        .{},
    );
    defer first.deinit(allocator);
    var second = try definition_core.closure.loadFromDir(
        scope.fs.io,
        allocator,
        &definitions.dir,
        "second.json",
        .{},
    );
    defer second.deinit(allocator);
    var repo = std.testing.tmpDir(.{});
    defer repo.cleanup();
    try repo.dir.createDirPath(std.testing.io, ".ledger/.definitions");
    const repo_root = try repo.dir.realPathFileAlloc(
        std.testing.io,
        ".",
        allocator,
    );
    defer allocator.free(repo_root);
    try archiveReplayTestDefinitions(scope, repo_root, &first, &second);
    try expectArchiveInsertionAllocationFailure(scope, repo_root, first.digestSlice());
    var cache = PlanCache{
        .scope = scope,
        .allocator = allocator,
        .repo_root = repo_root,
        .definition_id = "example/plain-protocol",
        .rolling = true,
    };
    defer cache.deinit();
    _ = try cache.get(first.digestSlice());
    _ = try cache.get(second.digestSlice());
    _ = try cache.get(first.digestSlice());
    _ = try cache.get(second.digestSlice());
    try std.testing.expectEqual(@as(usize, 2), cache.plans.items.len);
    try expectAppendDependencies(scope, repo_root, first.digestSlice(), second.digestSlice());
}

fn expectAppendDependencies(
    scope: *storage_root.Scope,
    repo_root: []const u8,
    first_digest: []const u8,
    second_digest: []const u8,
) !void {
    const allocator = std.testing.allocator;
    const revision = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    var rows = [_]custody.BindingRow{
        historyDependencyTestRow(first_digest, "bind-existing", null, revision),
        historyDependencyTestRow(second_digest, "append", revision, revision),
    };
    rows[0].kind = .existing_store_binding;
    const snapshot = historyDependencyTestSnapshot(&rows);
    const slot: storage.ResolvedSlot = .{
        .name = "events",
        .relative_path = "example/plain.jsonl",
        .owned_path = null,
        .kind = .event_log,
        .codec = .jsonl,
        .max_bytes = 65536,
    };
    var dependencies = try collectHistoryDependencies(
        scope,
        allocator,
        repo_root,
        "example/plain-protocol",
        slot,
        &snapshot,
        2,
    );
    defer dependencies.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), dependencies.definitions.len);
    try std.testing.expectEqual(@as(usize, 0), dependencies.revisions.len);
}

fn archiveReplayTestDefinitions(
    scope: *storage_root.Scope,
    repo_root: []const u8,
    first: *const definition_core.Closure,
    second: *const definition_core.Closure,
) !void {
    const allocator = std.testing.allocator;
    const closures = [_]*const definition_core.Closure{ first, second };
    const entries = [_][]const u8{ "first.json", "second.json" };
    for (closures, entries) |closure, entry| {
        const content = try definition_archive.renderAlloc(
            allocator,
            "example/plain-protocol",
            entry,
            closure,
        );
        defer allocator.free(content);
        const path = try definition_archive.pathAlloc(
            scope,
            allocator,
            repo_root,
            closure.digestSlice(),
        );
        defer allocator.free(path);
        try durable_store.writeTextAtomic(scope.fs, allocator, path, content);
    }
}

fn archiveInsertionAllocationCount(
    scope: *storage_root.Scope,
    repo_root: []const u8,
    digest: []const u8,
) !usize {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
        .resize_fail_index = 0,
    });
    var cache: PlanCache = .{
        .scope = scope,
        .allocator = failing.allocator(),
        .repo_root = repo_root,
        .definition_id = "example/plain-protocol",
    };
    defer cache.deinit();
    _ = try cache.get(digest);
    return failing.alloc_index;
}

fn expectArchiveInsertionAllocationFailure(
    scope: *storage_root.Scope,
    repo_root: []const u8,
    digest: []const u8,
) !void {
    const allocation_count = try archiveInsertionAllocationCount(scope, repo_root, digest);
    try std.testing.expect(allocation_count >= 2);
    // On an empty cache the final two allocations reserve its row and index owners.
    // Match the counting trial's relocation policy, independent of heap history.
    for (1..3) |offset| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
            .fail_index = allocation_count - offset,
            .resize_fail_index = 0,
        });
        var cache: PlanCache = .{
            .scope = scope,
            .allocator = failing.allocator(),
            .repo_root = repo_root,
            .definition_id = "example/plain-protocol",
        };
        defer cache.deinit();
        try std.testing.expectError(error.OutOfMemory, cache.get(digest));
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(@as(usize, 0), cache.plans.items.len);
        try std.testing.expectEqual(@as(u32, 0), cache.indices.count());
        try std.testing.expectEqual(@as(usize, 0), cache.definition_bytes);
    }
}

fn replaceOnceAlloc(source: []const u8, needle: []const u8, replacement: []const u8) ![]u8 {
    std.debug.assert(std.mem.count(u8, source, needle) == 1);
    return std.mem.replaceOwned(u8, std.testing.allocator, source, needle, replacement);
}

/// The plain fixture plus an optional text input that both a shape document
/// and a law target, as a definition admitted before 1.9.1 could.
fn textTargetDefinitionAlloc() ![]u8 {
    const edits = [_][2][]const u8{
        .{
            "\"operators\":[\"append-only-log\",\"bind-existing\",",
            "\"operators\":[\"append-only-log\",\"bind-existing\",\"bounded-string\",",
        },
        .{ "\"replay\",\"sort\"", "\"replay\",\"scalar-type\",\"sort\"" },
        .{
            "\"inputs\":{\"event\":{\"codec\":\"json\",\"max_bytes\":4096}}",
            "\"inputs\":{\"event\":{\"codec\":\"json\",\"max_bytes\":4096}," ++
                "\"note\":{\"codec\":\"text\",\"required\":false,\"max_bytes\":64}}",
        },
        .{
            "\"documents\":{\"event\":",
            "\"documents\":{\"note\":{\"string\":{\"min\":64,\"max\":64}},\"event\":",
        },
        .{
            "\"laws\":[[\"append-only-log\",{\"input\":\"event\"}]",
            "\"laws\":[[\"append-only-log\",{\"input\":\"event\"}]," ++
                "[\"scalar-type\",{\"input\":\"note\",\"type\":\"string\"}]",
        },
    };
    const fixture = @embedFile("fixtures/plain-event-definition.json");
    var source = try std.testing.allocator.dupe(u8, fixture);
    for (edits) |edit| {
        const next = try replaceOnceAlloc(source, edit[0], edit[1]);
        std.testing.allocator.free(source);
        source = next;
    }
    return source;
}

test "replay compiles archived definitions that target non-JSON inputs" {
    var scope_storage = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    const scope = &scope_storage;
    const allocator = std.testing.allocator;
    const archived_source = try textTargetDefinitionAlloc();
    defer allocator.free(archived_source);
    var definitions = std.testing.tmpDir(.{});
    defer definitions.cleanup();
    try definitions.dir.writeFile(std.testing.io, .{
        .sub_path = "first.json",
        .data = archived_source,
    });
    try definitions.dir.writeFile(std.testing.io, .{
        .sub_path = "second.json",
        .data = @embedFile("fixtures/plain-event-definition.json"),
    });
    var archived = try definition_core.closure.loadFromDir(
        scope.fs.io,
        allocator,
        &definitions.dir,
        "first.json",
        .{},
    );
    defer archived.deinit(allocator);
    var current = try definition_core.closure.loadFromDir(
        scope.fs.io,
        allocator,
        &definitions.dir,
        "second.json",
        .{},
    );
    defer current.deinit(allocator);

    // Admitted now, the shape and the law are both rejected.
    try std.testing.expectError(
        error.ShapeInputNotJson,
        definition.compile(allocator, &archived, "first.json"),
    );
    var lenient = try definition.compileAdmitted(allocator, &archived, "first.json", .archived);
    defer lenient.deinit(allocator);
    try std.testing.expectError(
        error.RuleInputNotJson,
        validation.compile(allocator, &lenient),
    );

    // Archived in a store, the same definition still replays beside a current one.
    var repo = std.testing.tmpDir(.{});
    defer repo.cleanup();
    try repo.dir.createDirPath(std.testing.io, ".ledger/.definitions");
    const repo_root = try repo.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(repo_root);
    try archiveReplayTestDefinitions(scope, repo_root, &archived, &current);
    var cache = PlanCache{
        .scope = scope,
        .allocator = allocator,
        .repo_root = repo_root,
        .definition_id = "example/plain-protocol",
    };
    defer cache.deinit();
    const plan = try cache.get(archived.digestSlice());
    try std.testing.expectEqual(@as(usize, 2), plan.definitionPlan().inputs.len);
    _ = try cache.get(current.digestSlice());
    try std.testing.expectEqual(@as(usize, 2), cache.plans.items.len);
}

test "PlanCache borrows matching current plans while still verifying archived files" {
    var scope_storage = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    const scope = &scope_storage;
    const allocator = std.testing.allocator;
    var definitions = std.testing.tmpDir(.{});
    defer definitions.cleanup();
    try definitions.dir.writeFile(std.testing.io, .{
        .sub_path = "plain.json",
        .data = @embedFile("fixtures/plain-event-definition.json"),
    });
    var closure = try definition_core.closure.loadFromDir(
        scope.fs.io,
        allocator,
        &definitions.dir,
        "plain.json",
        .{},
    );
    defer closure.deinit(allocator);
    var def_plan = try definition.compile(allocator, &closure, "plain.json");
    defer def_plan.deinit(allocator);
    var store_plan = try storage.compile(allocator, &def_plan);
    defer store_plan.deinit(allocator);
    var proto_plan = try protocol.compile(allocator, &def_plan, &store_plan);
    defer if (proto_plan) |*p| p.deinit(allocator);
    var repo = std.testing.tmpDir(.{});
    defer repo.cleanup();
    try repo.dir.createDirPath(std.testing.io, ".ledger/.definitions");
    const repo_root = try repo.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(repo_root);
    const current_plans: CurrentPlans = .{
        .definition_plan = &def_plan,
        .storage_plan = &store_plan,
        .protocol_plan = if (proto_plan) |*p| p else null,
    };
    var missing = PlanCache{
        .scope = scope,
        .allocator = allocator,
        .repo_root = repo_root,
        .definition_id = def_plan.id,
        .current = current_plans,
    };
    defer missing.deinit();
    try std.testing.expectError(error.FileNotFound, missing.get(closure.digestSlice()));
    try writeTestArchive(scope, allocator, repo_root, def_plan.id, "plain.json", &closure);
    var cache = PlanCache{
        .scope = scope,
        .allocator = allocator,
        .repo_root = repo_root,
        .definition_id = def_plan.id,
        .current = current_plans,
    };
    defer cache.deinit();
    const loaded = try cache.get(closure.digestSlice());
    try std.testing.expect(loaded.definitionPlan() == &def_plan);
    try std.testing.expect(loaded.storagePlan() == &store_plan);
}

fn writeTestArchive(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    repo_root: []const u8,
    definition_id: []const u8,
    entry_path: []const u8,
    closure: *const definition_core.Closure,
) !void {
    const content = try definition_archive.renderAlloc(
        allocator,
        definition_id,
        entry_path,
        closure,
    );
    defer allocator.free(content);
    const path = try definition_archive.pathAlloc(
        scope,
        allocator,
        repo_root,
        closure.digestSlice(),
    );
    defer allocator.free(path);
    try durable_store.writeTextAtomic(scope.fs, allocator, path, content);
}
