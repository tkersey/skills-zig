const std = @import("std");
const storage_root = @import("storage_root");
const definition_core = @import("definition_core");
const source_cache = definition_core.source_cache;
const cache_store = definition_core.cache_store;
const durable_store = @import("durable_store");
const definition = @import("definition.zig");
const materialization = @import("materialization.zig");
const protocol = @import("protocol.zig");
const projection = @import("projection.zig");
const storage = @import("storage.zig");
const validation = @import("validation.zig");

// Bump whenever code changes what a cached plan may contain or admit, so plans
// written by earlier code under the same runtime version are recompiled.
const payload_version: u16 = 39;
const locator_version: u16 = 1;
const cache_limits: definition_core.cache.Limits = .{};
const locator_max_payload_bytes: usize = 2 * 1024 * 1024;
const locator_limits: definition_core.cache.Limits = .{
    .max_payload_bytes = locator_max_payload_bytes,
    .max_entry_bytes = locator_max_payload_bytes +
        definition_core.cache.header_bytes,
};

pub const RouteKind = enum {
    definition,
    definition_check,
    validation,
    materialization,
    transact,
    project,
    doctor,
    migration,
};

pub const Route = struct {
    kind: RouteKind,
    name: ?[]const u8 = null,
    /// How to admit the definition; null takes the route kind's default (see
    /// `routeAdmission`). Host flows that relocate existing data pass `.archived`.
    admission: ?definition.Admission = null,

    pub fn validate(self: Route) !void {
        switch (self.kind) {
            .transact, .project => {
                const name = self.name orelse return error.CacheRouteNameMissing;
                try definition_core.json.safeIdentifier(name, 128);
            },
            else => if (self.name != null) return error.CacheRouteNameUnexpected,
        }
    }
};

pub const Options = struct {
    cache_dir: ?[]const u8 = null,
    closure_limits: definition_core.closure.Limits = .{},
};

pub const PlanSet = struct {
    closure: definition_core.Closure,
    entry_path: []u8,
    definition_plan: definition.Plan,
    validation_plan: ?validation.Plan = null,
    materialization_plan: ?materialization.Plan = null,
    storage_plan: ?storage.Plan = null,
    protocol_plan: ?protocol.Plan = null,
    projection_plan: ?projection.Plan = null,
    stats: definition_core.result.CompileStats,
    cache_arena: ?std.heap.ArenaAllocator = null,

    pub fn deinit(self: *PlanSet, allocator: std.mem.Allocator) void {
        if (self.cache_arena) |arena_value| {
            var arena = arena_value;
            // Decoders allocate every retained plan, including nested arenas, from this owner.
            arena.deinit();
        } else {
            self.deinitPlans(allocator);
        }
        self.* = undefined;
    }

    fn deinitPlans(self: *PlanSet, allocator: std.mem.Allocator) void {
        if (self.projection_plan) |*plan| plan.deinit(allocator);
        if (self.protocol_plan) |*plan| plan.deinit(allocator);
        if (self.storage_plan) |*plan| plan.deinit(allocator);
        if (self.materialization_plan) |*plan| plan.deinit(allocator);
        if (self.validation_plan) |*plan| plan.deinit(allocator);
        self.definition_plan.deinit(allocator);
        allocator.free(self.entry_path);
        self.closure.deinit(allocator);
    }
};

const Locator = source_cache.Locator;

const VerifiedLocator = source_cache.VerifiedLocator;

pub fn load(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    admitted_root: []const u8,
    entry_path: []const u8,
    route: Route,
    runtime_version: []const u8,
    options: Options,
) !PlanSet {
    try route.validate();
    if (!std.fs.path.isAbsolute(admitted_root)) {
        return error.DefinitionRootNotAbsolute;
    }
    const start_ns = monotonicNanoseconds(scope.fs.io);
    if (options.cache_dir) |cache_dir| {
        if (!std.fs.path.isAbsolute(cache_dir)) {
            return error.CacheRootNotAbsolute;
        }
        const cached = tryLoadCache(
            scope,
            allocator,
            admitted_root,
            entry_path,
            route,
            runtime_version,
            cache_dir,
            options.closure_limits,
        ) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            else => null,
        };
        if (cached) |value| {
            var result = value;
            result.stats.compile_ns = elapsedNanoseconds(scope.fs.io, start_ns);
            return result;
        }
    }

    var compiled = try compileFromSource(
        scope,
        allocator,
        admitted_root,
        entry_path,
        route,
        options.closure_limits,
    );
    errdefer compiled.deinit(allocator);
    compiled.stats.compile_ns = elapsedNanoseconds(scope.fs.io, start_ns);
    if (options.cache_dir) |cache_dir| {
        writeCache(
            scope,
            allocator,
            cache_dir,
            admitted_root,
            route,
            runtime_version,
            &compiled,
        ) catch |err| {
            // Cancellation ends the operation; other cache failures leave a valid plan.
            if (err == error.Canceled) return err;
            compiled.stats.cache_write_failed = true;
        };
    }
    return compiled;
}

fn compileFromSource(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    admitted_root: []const u8,
    entry_path: []const u8,
    route: Route,
    closure_limits: definition_core.closure.Limits,
) !PlanSet {
    var result: PlanSet = result: {
        var closure = try definition_core.closure.load(
            scope.fs.io,
            allocator,
            admitted_root,
            entry_path,
            closure_limits,
        );
        errdefer closure.deinit(allocator);
        const owned_entry_path = try allocator.dupe(u8, entry_path);
        errdefer allocator.free(owned_entry_path);
        var definition_plan = try definition.compileAdmitted(
            allocator,
            &closure,
            entry_path,
            routeAdmission(route),
        );
        errdefer definition_plan.deinit(allocator);
        break :result .{
            .closure = closure,
            .entry_path = owned_entry_path,
            .definition_plan = definition_plan,
            .stats = .{
                .cache_hit = false,
                .closure_files = closure.files.len,
                .closure_bytes = closure.total_definition_bytes,
            },
        };
    };
    errdefer result.deinit(allocator);
    try compileRoutePlans(allocator, &result, route);
    try requireAdmittedRules(allocator, &result, route);
    try validatePlanSet(allocator, &result, route);
    return result;
}

/// The doctor route serves `ledger doctor`, `ledger prepare`, and the host
/// migration, adoption, and owner flows. They inspect or relocate existing
/// data, so, like replay, they keep shapes and rules on non-JSON inputs as
/// before 1.9.1 and can work on a store before its definition is fixed. New
/// events still go through transact, which admits its definition.
fn routeAdmission(route: Route) definition.Admission {
    if (route.admission) |admission| return admission;
    return if (route.kind == .doctor) .archived else .current;
}

/// A route that admits its definition rejects any rule bound to a non-JSON
/// input. Routes that apply rules have already compiled them. The others reject
/// it only in a definition whose rules otherwise compile; before 1.9.1 they
/// reported no rule error, so they still open an otherwise invalid definition.
fn requireAdmittedRules(
    allocator: std.mem.Allocator,
    result: *const PlanSet,
    route: Route,
) !void {
    if (result.validation_plan != null) return;
    if (routeAdmission(route) == .archived) return;
    try validation.requireJsonRuleInputs(allocator, &result.definition_plan);
}

fn compileRoutePlans(
    allocator: std.mem.Allocator,
    result: *PlanSet,
    route: Route,
) !void {
    const admission = routeAdmission(route);
    switch (route.kind) {
        .definition => {},
        .definition_check => try compileDefinitionCheck(allocator, result, admission),
        .validation => try compileValidation(allocator, result, admission),
        .materialization => try compileMaterialization(allocator, result, admission),
        .transact => try compileTransaction(allocator, result, route.name.?, admission),
        .project => try compileProjection(allocator, result, route.name.?),
        .doctor => try compileDurablePlans(allocator, result),
        .migration => try compileDurablePlans(allocator, result),
    }
}

fn compileDefinitionCheck(
    allocator: std.mem.Allocator,
    result: *PlanSet,
    admission: definition.Admission,
) !void {
    result.validation_plan = try validation.compileAdmitted(
        allocator,
        &result.definition_plan,
        admission,
    );
    try compileDurablePlans(allocator, result);
    result.projection_plan = try projection.compile(
        allocator,
        &result.definition_plan,
        &result.storage_plan.?,
        if (result.protocol_plan) |*plan| plan else null,
    );
}

fn compileValidation(
    allocator: std.mem.Allocator,
    result: *PlanSet,
    admission: definition.Admission,
) !void {
    result.validation_plan = try validation.compileAdmitted(
        allocator,
        &result.definition_plan,
        admission,
    );
    result.materialization_plan = try materialization.compileForValidation(
        allocator,
        &result.definition_plan,
    );
}

fn compileMaterialization(
    allocator: std.mem.Allocator,
    result: *PlanSet,
    admission: definition.Admission,
) !void {
    result.validation_plan = try validation.compileAdmitted(
        allocator,
        &result.definition_plan,
        admission,
    );
    result.materialization_plan = try materialization.compile(
        allocator,
        &result.definition_plan,
    );
}

fn compileTransaction(
    allocator: std.mem.Allocator,
    result: *PlanSet,
    operation: []const u8,
    admission: definition.Admission,
) !void {
    result.validation_plan = try validation.compileAdmitted(
        allocator,
        &result.definition_plan,
        admission,
    );
    try compileDurablePlans(allocator, result);
    if (result.storage_plan.?.findOperation(operation) == null) {
        return error.UnknownOperation;
    }
}

fn compileProjection(
    allocator: std.mem.Allocator,
    result: *PlanSet,
    projection_name: []const u8,
) !void {
    try compileDurablePlans(allocator, result);
    result.projection_plan = try projection.compile(
        allocator,
        &result.definition_plan,
        &result.storage_plan.?,
        if (result.protocol_plan) |*plan| plan else null,
    );
    if (result.projection_plan.?.find(projection_name) == null) {
        return error.UnknownProjection;
    }
}

fn compileDurablePlans(
    allocator: std.mem.Allocator,
    result: *PlanSet,
) !void {
    result.storage_plan = try storage.compile(
        allocator,
        &result.definition_plan,
    );
    result.protocol_plan = try protocol.compile(
        allocator,
        &result.definition_plan,
        &result.storage_plan.?,
    );
}

fn tryLoadCache(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    admitted_root: []const u8,
    entry_path: []const u8,
    route: Route,
    runtime_version: []const u8,
    cache_dir: []const u8,
    closure_limits: definition_core.closure.Limits,
) !?PlanSet {
    var cache_root = try cache_store.Directory.open(scope.fs, cache_dir, .read_only);
    defer cache_root.deinit();
    const locator_key = locatorKey(
        admitted_root,
        entry_path,
        route,
        runtime_version,
    );
    var locator = (try cache_root.readVerifiedLocator(
        allocator,
        locator_key,
        admitted_root,
        locator_limits,
        closure_limits,
        decodeLocator,
    )) orelse return null;
    defer locator.deinit(allocator);
    return try loadCachedPlan(
        allocator,
        entry_path,
        route,
        runtime_version,
        &cache_root,
        &locator,
        closure_limits,
    );
}

fn loadCachedPlan(
    allocator: std.mem.Allocator,
    entry_path: []const u8,
    route: Route,
    runtime_version: []const u8,
    cache_root: *const cache_store.Directory,
    locator: *const VerifiedLocator,
    closure_limits: definition_core.closure.Limits,
) !PlanSet {
    var entry = try cache_root.read(
        allocator,
        .plans,
        locator.value.plan_key,
        cache_limits,
    );
    defer entry.deinit();
    var result = try decodePlanSet(
        allocator,
        entry.payload,
        route,
        entry_path,
        closure_limits,
    );
    errdefer result.deinit(allocator);
    if (!std.mem.eql(
        u8,
        &result.closure.digest,
        &locator.value.closure_digest,
    )) return error.CacheClosureDigestMismatch;
    if (result.closure.files.len != locator.value.files.len or
        result.closure.total_definition_bytes != locator.source_bytes)
    {
        return error.CacheClosureManifestMismatch;
    }
    const expected_plan_key = planKey(
        runtime_version,
        route,
        &result.definition_plan,
    );
    if (!std.mem.eql(u8, &expected_plan_key, &locator.value.plan_key)) {
        return error.CachePlanKeyMismatch;
    }
    result.stats.cache_hit = true;
    return result;
}

fn writeCache(
    scope: *storage_root.Scope,
    allocator: std.mem.Allocator,
    cache_dir: []const u8,
    admitted_root: []const u8,
    route: Route,
    runtime_version: []const u8,
    plan_set: *const PlanSet,
) !void {
    var cache_root = try cache_store.Directory.open(scope.fs, cache_dir, .create);
    defer cache_root.deinit();
    const plan_key = planKey(
        runtime_version,
        route,
        &plan_set.definition_plan,
    );
    const publication = try writePlanCache(
        allocator,
        &cache_root,
        route,
        plan_set,
        plan_key,
    );
    try writeLocatorCache(
        allocator,
        publication,
        admitted_root,
        route,
        runtime_version,
        plan_set,
    );
}

fn writePlanCache(
    allocator: std.mem.Allocator,
    cache_root: *const cache_store.Directory,
    route: Route,
    plan_set: *const PlanSet,
    plan_key: [32]u8,
) !cache_store.PlanPublication {
    var plan_encoder = definition_core.cache.Encoder.init(
        allocator,
        cache_limits.max_payload_bytes,
    );
    defer plan_encoder.deinit();
    try encodePlanSet(plan_set, route, &plan_encoder);
    return cache_root.publishPlan(plan_key, plan_encoder.written(), cache_limits);
}

fn writeLocatorCache(
    allocator: std.mem.Allocator,
    publication: cache_store.PlanPublication,
    admitted_root: []const u8,
    route: Route,
    runtime_version: []const u8,
    plan_set: *const PlanSet,
) !void {
    const locator_key = locatorKey(
        admitted_root,
        plan_set.entry_path,
        route,
        runtime_version,
    );
    var locator_encoder = definition_core.cache.Encoder.init(
        allocator,
        locator_limits.max_payload_bytes,
    );
    defer locator_encoder.deinit();
    try encodeLocator(plan_set, publication.key, &locator_encoder);
    try publication.publishLocator(
        locator_key,
        locator_encoder.written(),
        locator_limits,
    );
}

fn encodePlanSet(
    plan_set: *const PlanSet,
    route: Route,
    encoder: *definition_core.cache.Encoder,
) !void {
    try encoder.writeU16(payload_version);
    try route.validate();
    try encoder.writeEnum(route.kind);
    try encoder.writeEnum(routeAdmission(route));
    try encoder.writeBytes(plan_set.entry_path);
    try encodeClosure(
        &plan_set.closure,
        routeNeedsSources(route),
        encoder,
    );
    try definition.encodeCacheWithDetail(
        &plan_set.definition_plan,
        definitionCacheDetail(route),
        encoder,
    );
    try encoder.writeBool(plan_set.validation_plan != null);
    if (plan_set.validation_plan) |*plan| {
        try validation.encodeCache(plan, encoder);
    }
    try encoder.writeBool(plan_set.materialization_plan != null);
    if (plan_set.materialization_plan) |*plan| {
        try materialization.encodeCache(plan, encoder);
    }
    try encoder.writeBool(plan_set.storage_plan != null);
    if (plan_set.storage_plan) |*plan| {
        try storage.encodeCache(plan, encoder);
    }
    try encoder.writeBool(plan_set.protocol_plan != null);
    if (plan_set.protocol_plan) |*plan| {
        try protocol.encodeCache(plan, encoder);
    }
    try encoder.writeBool(plan_set.projection_plan != null);
    if (plan_set.projection_plan) |*plan| {
        try projection.encodeCache(plan, encoder);
    }
}

fn decodePlanSet(
    allocator: std.mem.Allocator,
    payload: []const u8,
    expected_route: Route,
    expected_entry_path: []const u8,
    closure_limits: definition_core.closure.Limits,
) !PlanSet {
    var cache_arena = std.heap.ArenaAllocator.init(allocator);
    var cache_arena_owned = true;
    errdefer if (cache_arena_owned) cache_arena.deinit();
    const cache_allocator = cache_arena.allocator();
    var decoder = definition_core.cache.Decoder.init(payload);
    if (try decoder.readU16() != payload_version) {
        return error.LedgerCompiledPlanCacheVersionMismatch;
    }
    if (try decoder.readEnum(RouteKind) != expected_route.kind or
        try decoder.readEnum(definition.Admission) != routeAdmission(expected_route))
    {
        return error.CacheRouteMismatch;
    }
    var result = try decodePlanCore(
        cache_allocator,
        &decoder,
        expected_route,
        expected_entry_path,
        closure_limits,
    );
    errdefer result.deinit(cache_allocator);
    try decodeOptionalPlans(cache_allocator, &decoder, &result);
    try decoder.finish();
    try validatePlanSet(allocator, &result, expected_route);
    result.cache_arena = cache_arena;
    cache_arena_owned = false;
    return result;
}

fn decodePlanCore(
    allocator: std.mem.Allocator,
    decoder: *definition_core.cache.Decoder,
    route: Route,
    expected_entry_path: []const u8,
    closure_limits: definition_core.closure.Limits,
) !PlanSet {
    const entry_path = try decoder.readBytesAlloc(
        allocator,
        4 * 1024 * 1024,
    );
    errdefer allocator.free(entry_path);
    if (!std.mem.eql(u8, entry_path, expected_entry_path)) {
        return error.CacheEntryPathMismatch;
    }
    var closure = try decodeClosure(
        allocator,
        decoder,
        entry_path,
        closure_limits,
        routeNeedsSources(route),
    );
    errdefer closure.deinit(allocator);
    var definition_plan = try definition.decodeCacheWithDetail(
        allocator,
        definitionCacheDetail(route),
        decoder,
    );
    errdefer definition_plan.deinit(allocator);
    if (!std.mem.eql(
        u8,
        &definition_plan.closure_digest,
        &closure.digest,
    )) return error.CacheClosureDigestMismatch;
    return .{
        .closure = closure,
        .entry_path = entry_path,
        .definition_plan = definition_plan,
        .stats = .{
            .cache_hit = true,
            .closure_files = closure.files.len,
            .closure_bytes = closure.total_definition_bytes,
        },
    };
}

fn decodeOptionalPlans(
    allocator: std.mem.Allocator,
    decoder: *definition_core.cache.Decoder,
    result: *PlanSet,
) !void {
    if (try decoder.readBool()) {
        result.validation_plan = try validation.decodeCache(
            allocator,
            decoder,
        );
    }
    if (try decoder.readBool()) {
        result.materialization_plan = try materialization.decodeCache(
            allocator,
            decoder,
        );
    }
    if (try decoder.readBool()) {
        result.storage_plan = try storage.decodeCache(
            allocator,
            decoder,
        );
    }
    if (try decoder.readBool()) {
        result.protocol_plan = try protocol.decodeCache(
            allocator,
            decoder,
        );
    }
    if (try decoder.readBool()) {
        result.projection_plan = try projection.decodeCache(
            allocator,
            decoder,
        );
    }
}

fn encodeClosure(
    closure: *const definition_core.Closure,
    include_sources: bool,
    encoder: *definition_core.cache.Encoder,
) !void {
    try source_cache.encodeClosureHeader(closure, encoder);
    if (include_sources) try source_cache.encodeClosureFiles(closure, encoder);
}

fn decodeClosure(
    allocator: std.mem.Allocator,
    decoder: *definition_core.cache.Decoder,
    entry_path: []const u8,
    limits: definition_core.closure.Limits,
    include_sources: bool,
) !definition_core.Closure {
    const header = try decodeClosureHeader(decoder, limits);
    if (!include_sources) {
        const files = try emptyClosureFiles(allocator, header.file_count);
        return .{
            .files = files,
            .digest = header.digest,
            .total_definition_bytes = header.total_definition_bytes,
        };
    }
    return source_cache.decodeFullClosure(allocator, decoder, header, entry_path, limits);
}

fn decodeClosureHeader(
    decoder: *definition_core.cache.Decoder,
    limits: definition_core.closure.Limits,
) !source_cache.ClosureHeader {
    const header = try source_cache.decodeClosureHeader(decoder, limits);
    if (header.file_count == 0 or header.total_definition_bytes == 0 or
        header.total_definition_bytes > limits.max_total_bytes)
    {
        return error.CacheClosureManifestInvalid;
    }
    return header;
}

fn emptyClosureFiles(
    allocator: std.mem.Allocator,
    count: usize,
) ![]definition_core.ClosureFile {
    const files = try allocator.alloc(definition_core.ClosureFile, count);
    var initialized: usize = 0;
    errdefer {
        for (files[0..initialized]) |file| {
            allocator.free(file.path);
            allocator.free(file.canonical_json);
        }
        allocator.free(files);
    }
    for (files) |*file| {
        const path = try allocator.alloc(u8, 0);
        errdefer allocator.free(path);
        const canonical_json = try allocator.alloc(u8, 0);
        errdefer allocator.free(canonical_json);
        file.* = .{
            .path = path,
            .canonical_json = canonical_json,
            .source_digest = @as([32]u8, @splat(0)),
            .source_bytes = 0,
        };
        initialized += 1;
    }
    return files;
}

fn encodeLocator(
    plan_set: *const PlanSet,
    plan_key: [32]u8,
    encoder: *definition_core.cache.Encoder,
) !void {
    try encoder.writeU16(locator_version);
    try source_cache.encodeLocatorBody(&plan_set.closure, plan_key, encoder);
}

fn decodeLocator(
    allocator: std.mem.Allocator,
    payload: []const u8,
) !Locator {
    var decoder = definition_core.cache.Decoder.init(payload);
    if (try decoder.readU16() != locator_version) {
        return error.LedgerCacheLocatorVersionMismatch;
    }
    return source_cache.decodeLocatorBody(allocator, &decoder, .{});
}

fn validatePlanSet(
    allocator: std.mem.Allocator,
    plan_set: *const PlanSet,
    route: Route,
) !void {
    try route.validate();
    if (!std.mem.eql(
        u8,
        &plan_set.definition_plan.closure_digest,
        &plan_set.closure.digest,
    )) return error.CacheClosureDigestMismatch;
    if (routeNeedsSources(route)) {
        for (plan_set.closure.files) |file| {
            if (file.path.len == 0 or file.canonical_json.len == 0) {
                return error.CacheDefinitionSourceMissing;
            }
        }
    }
    try validatePlanShape(plan_set, route);
    try validateNestedPlans(allocator, plan_set);
    try validateRouteTarget(plan_set, route);
}

fn validatePlanShape(plan_set: *const PlanSet, route: Route) !void {
    const required_validation = route.kind == .definition_check or
        route.kind == .validation or
        route.kind == .materialization or
        route.kind == .transact;
    const required_materialization = route.kind == .validation or
        route.kind == .materialization;
    const required_storage = route.kind == .definition_check or
        route.kind == .transact or
        route.kind == .project or
        route.kind == .doctor or
        route.kind == .migration;
    const required_projection = route.kind == .definition_check or
        route.kind == .project;
    const required_protocol = required_storage and
        protocol.isConfigured(&plan_set.definition_plan);
    if ((plan_set.validation_plan != null) != required_validation or
        (plan_set.materialization_plan != null) !=
            required_materialization or
        (plan_set.storage_plan != null) != required_storage or
        (plan_set.protocol_plan != null) != required_protocol or
        (plan_set.projection_plan != null) != required_projection)
    {
        return error.CachePlanSetShapeMismatch;
    }
}

fn validateNestedPlans(allocator: std.mem.Allocator, plan_set: *const PlanSet) !void {
    if (plan_set.validation_plan) |*plan| {
        try validation.validateCachePlan(allocator, plan, &plan_set.definition_plan);
    }
    if (plan_set.materialization_plan) |*plan| {
        try materialization.validateCachePlan(
            plan,
            &plan_set.definition_plan,
        );
    }
    if (plan_set.storage_plan) |*plan| {
        try storage.validateCachePlan(plan, &plan_set.definition_plan);
    }
    if (plan_set.protocol_plan) |*plan| {
        try protocol.validateCachePlan(
            allocator,
            plan,
            &plan_set.definition_plan,
            &plan_set.storage_plan.?,
        );
    } else if (plan_set.storage_plan) |*storage_plan| {
        try protocol.validateSegmentedSupport(&plan_set.definition_plan, storage_plan, null);
    }
    if (plan_set.projection_plan) |*plan| {
        try projection.validateCachePlan(
            plan,
            &plan_set.definition_plan,
            &plan_set.storage_plan.?,
            if (plan_set.protocol_plan) |*protocol_plan|
                protocol_plan
            else
                null,
        );
    }
}

fn validateRouteTarget(plan_set: *const PlanSet, route: Route) !void {
    switch (route.kind) {
        .transact => if (plan_set.storage_plan.?.findOperation(
            route.name.?,
        ) == null) return error.UnknownOperation,
        .project => if (plan_set.projection_plan.?.find(
            route.name.?,
        ) == null) return error.UnknownProjection,
        else => {},
    }
}

fn definitionCacheDetail(route: Route) definition.CacheDetail {
    return switch (route.kind) {
        .validation, .materialization => .runtime_metadata,
        else => .full,
    };
}

fn routeNeedsSources(route: Route) bool {
    return route.kind == .transact or route.kind == .migration;
}

fn planKey(
    runtime_version: []const u8,
    route: Route,
    definition_plan: *const definition.Plan,
) [32]u8 {
    return definition_core.cache.key(&.{
        "ledger-compiled-plan/v2",
        definition.abi,
        runtime_version,
        definition_plan.closure_digest[0..],
        @tagName(route.kind),
        @tagName(routeAdmission(route)),
        definition_plan.parameter_declarations.shape_digest[0..],
    });
}

fn locatorKey(
    admitted_root: []const u8,
    entry_path: []const u8,
    route: Route,
    runtime_version: []const u8,
) [32]u8 {
    return definition_core.cache.key(&.{
        "ledger-cache-locator/v2",
        definition.abi,
        runtime_version,
        admitted_root,
        entry_path,
        @tagName(route.kind),
        @tagName(routeAdmission(route)),
    });
}

fn cachePathAlloc(
    allocator: std.mem.Allocator,
    cache_dir: []const u8,
    namespace: []const u8,
    cache_key: [32]u8,
) ![]u8 {
    const hex = definition_core.cache.keyHex(cache_key);
    const filename = try allocator.print("{s}.bin", .{&hex});
    defer allocator.free(filename);
    return std.fs.path.join(
        allocator,
        &.{ cache_dir, namespace, filename },
    );
}

fn monotonicNanoseconds(io: std.Io) u64 {
    const now = std.Io.Clock.awake.now(io).nanoseconds;
    if (now <= 0) return 0;
    return std.math.cast(u64, now) orelse std.math.maxInt(u64);
}

fn elapsedNanoseconds(io: std.Io, start: u64) u64 {
    const now = monotonicNanoseconds(io);
    return if (now > start) now - start else 0;
}

fn expectColdAndWarmCache(
    source_root: []const u8,
    cache_root: []const u8,
    route: Route,
) !void {
    var test_scope = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    const scope = &test_scope;
    var cold = try load(
        scope,
        std.testing.allocator,
        source_root,
        "artifact.json",
        route,
        "1.0.0-test",
        .{ .cache_dir = cache_root },
    );
    defer cold.deinit(std.testing.allocator);
    try std.testing.expect(!cold.stats.cache_hit);
    try std.testing.expect(cold.validation_plan != null);
    try std.testing.expect(cold.closure.files[0].canonical_json.len > 0);
    try std.testing.expect(cold.definition_plan.rules.len > 0);
    var warm = try load(
        scope,
        std.testing.allocator,
        source_root,
        "artifact.json",
        route,
        "1.0.0-test",
        .{ .cache_dir = cache_root },
    );
    defer warm.deinit(std.testing.allocator);
    try std.testing.expect(warm.stats.cache_hit);
    try std.testing.expectEqual(
        @as(usize, 0),
        warm.closure.files[0].canonical_json.len,
    );
    try std.testing.expectEqual(@as(usize, 0), warm.definition_plan.rules.len);
    try std.testing.expectEqualStrings(
        cold.definition_plan.closure_digest[0..],
        warm.definition_plan.closure_digest[0..],
    );
}

fn expectChangedAndCorruptCacheRebuild(
    source_root: []const u8,
    cache_root: []const u8,
    route: Route,
) !void {
    var test_scope = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    const scope = &test_scope;
    var changed = try load(
        scope,
        std.testing.allocator,
        source_root,
        "artifact.json",
        route,
        "1.0.0-test",
        .{ .cache_dir = cache_root },
    );
    defer changed.deinit(std.testing.allocator);
    try std.testing.expect(!changed.stats.cache_hit);
    const key = planKey("1.0.0-test", route, &changed.definition_plan);
    const path = try cachePathAlloc(
        std.testing.allocator,
        cache_root,
        "plans",
        key,
    );
    defer std.testing.allocator.free(path);
    try durable_store.writeTextAtomic(scope.fs, std.testing.allocator, path, "corrupt");
    var rebuilt = try load(
        scope,
        std.testing.allocator,
        source_root,
        "artifact.json",
        route,
        "1.0.0-test",
        .{ .cache_dir = cache_root },
    );
    defer rebuilt.deinit(std.testing.allocator);
    try std.testing.expect(!rebuilt.stats.cache_hit);
}

test "compiled plan cache rebuilds misses and skips definition parsing on hits" {
    var test_scope = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    const scope = &test_scope;
    var source_tmp = std.testing.tmpDir(.{});
    defer source_tmp.cleanup();
    try source_tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "artifact.json",
        .data = @embedFile("fixtures/record-definition.json"),
    });
    const source_root = try source_tmp.dir.realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(source_root);
    var cache_tmp = std.testing.tmpDir(.{});
    defer cache_tmp.cleanup();
    const cache_root = try cache_tmp.dir.realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(cache_root);
    const route: Route = .{ .kind = .validation };
    try expectColdAndWarmCache(source_root, cache_root, route);
    const changed_definition = try std.mem.concat(
        std.testing.allocator,
        u8,
        &.{ " ", @embedFile("fixtures/record-definition.json") },
    );
    defer std.testing.allocator.free(changed_definition);
    try source_tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "artifact.json",
        .data = changed_definition,
    });
    try expectChangedAndCorruptCacheRebuild(source_root, cache_root, route);

    try cache_tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "not-a-directory",
        .data = "cache writes must remain optional",
    });
    const blocked_cache = try cache_tmp.dir.realPathFileAlloc(
        std.testing.io,
        "not-a-directory",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(blocked_cache);
    var write_failure = try load(
        scope,
        std.testing.allocator,
        source_root,
        "artifact.json",
        route,
        "1.0.1-test",
        .{ .cache_dir = blocked_cache },
    );
    defer write_failure.deinit(std.testing.allocator);
    try std.testing.expect(write_failure.stats.cache_write_failed);
}

test "one cached plan per kind serves every valid relation target and rejects others" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var scope = storage_root.Scope.init(.init(io, .cwd()));
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const entry = "apps/ledger/src/v1/fixtures/relation-definition.json";
    var cache = std.testing.tmpDir(.{});
    defer cache.cleanup();
    const cache_root = try cache.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(cache_root);
    const options: Options = .{ .cache_dir = cache_root };
    const operations: []const []const u8 = &.{
        "create", "bind-existing", "link", "reset", "satisfy", "unlink",
    };
    const projections: []const []const u8 = &.{
        "history", "blockers", "current", "dependencies", "eligible", "pending", "vertex",
    };
    for ([_]RouteKind{ .transact, .project }) |kind| {
        const transact = kind == .transact;
        const names = if (transact) operations else projections;
        const unknown: Route = .{
            .kind = kind,
            .name = if (transact) projections[0] else operations[0],
        };
        const failure = if (transact) error.UnknownOperation else error.UnknownProjection;
        try std.testing.expectError(
            failure,
            load(&scope, allocator, root, entry, unknown, "1", options),
        );
        const first: Route = .{ .kind = kind, .name = names[0] };
        var cold = try load(&scope, allocator, root, entry, first, "1", options);
        defer cold.deinit(allocator);
        try std.testing.expect(!cold.stats.cache_hit);
        var bytes = definition_core.cache.Encoder.init(allocator, cache_limits.max_payload_bytes);
        defer bytes.deinit();
        try encodePlanSet(&cold, first, &bytes);
        try std.testing.expectError(
            failure,
            decodePlanSet(allocator, bytes.written(), unknown, entry, .{}),
        );
        try std.testing.expectError(
            failure,
            load(&scope, allocator, root, entry, unknown, "1", options),
        );
        const invalid: Route = .{ .kind = kind, .name = "bad name" };
        try std.testing.expectError(
            error.InvalidIdentifier,
            load(&scope, allocator, root, entry, invalid, "1", options),
        );
        for (names) |name| {
            const route: Route = .{ .kind = kind, .name = name };
            var warm = try load(&scope, allocator, root, entry, route, "1", options);
            defer warm.deinit(allocator);
            try std.testing.expect(warm.stats.cache_hit);
            var actual = definition_core.cache.Encoder.init(
                allocator,
                cache_limits.max_payload_bytes,
            );
            defer actual.deinit();
            try encodePlanSet(&warm, route, &actual);
            try std.testing.expectEqualSlices(u8, bytes.written(), actual.written());
        }
    }
}

test "compiled plan rejects stale headers and segmented storage without a protocol" {
    const allocator = std.testing.allocator;
    var scope = storage_root.Scope.init(.init(std.testing.io, .cwd()));
    const root = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    const entry = "apps/ledger/src/v1/fixtures/event-definition.json";
    const route: Route = .{ .kind = .transact, .name = "append" };
    var plan = try load(&scope, allocator, root, entry, route, "1", .{});
    defer plan.deinit(allocator);
    try std.testing.expect(plan.protocol_plan == null);
    const slot = &plan.storage_plan.?.slots[0];
    slot.layout = .segmented;
    slot.max_bytes = @import("segmented_event_log.zig").event_segment_bytes;
    var bytes = definition_core.cache.Encoder.init(allocator, cache_limits.max_payload_bytes);
    defer bytes.deinit();
    try encodePlanSet(&plan, route, &bytes);
    try std.testing.expectError(
        error.LedgerCompiledPlanCacheVersionMismatch,
        decodePlanSet(allocator, &.{ 0, 38 }, route, entry, .{}),
    );
    for ([_]Route{
        .{ .kind = .project, .name = "all" },
        .{ .kind = .transact, .name = "append", .admission = .archived },
    }) |other| {
        try std.testing.expectError(
            error.CacheRouteMismatch,
            decodePlanSet(allocator, bytes.written(), other, entry, .{}),
        );
    }
    try std.testing.expectError(
        error.SegmentedLayoutRequiresProtocol,
        decodePlanSet(allocator, bytes.written(), route, entry, .{}),
    );
}

test "transaction cache retains canonical definition archive sources" {
    var test_scope = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    const scope = &test_scope;
    const source_root = try std.Io.Dir.cwd().realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(source_root);
    var cache_tmp = std.testing.tmpDir(.{});
    defer cache_tmp.cleanup();
    const cache_root = try cache_tmp.dir.realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(cache_root);
    const entry = "apps/ledger/src/v1/fixtures/event-definition.json";
    const route: Route = .{ .kind = .transact, .name = "append" };

    var cold = try load(
        scope,
        std.testing.allocator,
        source_root,
        entry,
        route,
        "1.0.0-test",
        .{ .cache_dir = cache_root },
    );
    defer cold.deinit(std.testing.allocator);
    var warm = try load(
        scope,
        std.testing.allocator,
        source_root,
        entry,
        route,
        "1.0.0-test",
        .{ .cache_dir = cache_root },
    );
    defer warm.deinit(std.testing.allocator);

    try std.testing.expect(warm.stats.cache_hit);
    try std.testing.expectEqualStrings(
        cold.closure.files[0].canonical_json,
        warm.closure.files[0].canonical_json,
    );
}

test "migration cache retains canonical definition archive sources" {
    var test_scope = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    const scope = &test_scope;
    const source_root = try std.Io.Dir.cwd().realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(source_root);
    var cache_tmp = std.testing.tmpDir(.{});
    defer cache_tmp.cleanup();
    const cache_root = try cache_tmp.dir.realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(cache_root);
    const entry = "apps/ledger/src/v1/fixtures/event-definition.json";
    const route: Route = .{ .kind = .migration };
    var cold = try load(
        scope,
        std.testing.allocator,
        source_root,
        entry,
        route,
        "1.0.0-test",
        .{ .cache_dir = cache_root },
    );
    defer cold.deinit(std.testing.allocator);
    var warm = try load(
        scope,
        std.testing.allocator,
        source_root,
        entry,
        route,
        "1.0.0-test",
        .{ .cache_dir = cache_root },
    );
    defer warm.deinit(std.testing.allocator);
    try std.testing.expect(warm.stats.cache_hit);
    try std.testing.expectEqualStrings(
        cold.closure.files[0].canonical_json,
        warm.closure.files[0].canonical_json,
    );
}

fn decodePlanSetForAllocationFailure(
    allocator: std.mem.Allocator,
    payload: []const u8,
) !void {
    var decoded = decodePlanSet(
        allocator,
        payload,
        .{ .kind = .definition_check },
        "artifact.json",
        .{},
    ) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => return err,
    };
    defer decoded.deinit(allocator);
}

fn compilePlanSetForAllocationFailure(
    allocator: std.mem.Allocator,
    source_root: []const u8,
) !void {
    var test_scope = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    const scope = &test_scope;
    var compiled = compileFromSource(
        scope,
        allocator,
        source_root,
        "artifact.json",
        .{ .kind = .definition_check },
        .{},
    ) catch |err| switch (err) {
        error.WriteFailed,
        error.InvalidDefinitionJson,
        => return error.OutOfMemory,
        else => return err,
    };
    defer compiled.deinit(allocator);
}

test "compiled plan cache releases every allocation on compile and decode failure" {
    try checkFixtureAllocationFailures(@embedFile("fixtures/chained-event-definition.json"));
}

test "relation compiled plans release every allocation on compile and decode failure" {
    try checkFixtureAllocationFailures(@embedFile("fixtures/related-event-definition.json"));
}

fn checkFixtureAllocationFailures(fixture: []const u8) !void {
    var test_scope = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    const scope = &test_scope;
    var source_tmp = std.testing.tmpDir(.{});
    defer source_tmp.cleanup();
    try source_tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "artifact.json",
        .data = fixture,
    });
    const source_root = try source_tmp.dir.realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(source_root);
    try @import("test_support").checkAllAllocationFailures(
        std.testing.allocator,
        compilePlanSetForAllocationFailure,
        .{source_root},
    );
    var plan_set = try compileFromSource(
        scope,
        std.testing.allocator,
        source_root,
        "artifact.json",
        .{ .kind = .definition_check },
        .{},
    );
    defer plan_set.deinit(std.testing.allocator);
    var encoder = definition_core.cache.Encoder.init(
        std.testing.allocator,
        cache_limits.max_payload_bytes,
    );
    defer encoder.deinit();
    try encodePlanSet(
        &plan_set,
        .{ .kind = .definition_check },
        &encoder,
    );
    const payload = try encoder.toOwnedSlice();
    defer std.testing.allocator.free(payload);
    try @import("test_support").checkAllAllocationFailures(
        std.testing.allocator,
        decodePlanSetForAllocationFailure,
        .{payload},
    );
}

test "every cache route preserves the application plan across a private entry hit" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var source = std.testing.tmpDir(.{});
    defer source.cleanup();
    try source.dir.writeFile(
        io,
        .{
            .sub_path = "artifact.json",
            .data = @embedFile("fixtures/chained-event-definition.json"),
        },
    );
    const source_root = try source.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(source_root);
    var cache = std.testing.tmpDir(.{});
    defer cache.cleanup();
    const cache_root = try cache.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(cache_root);
    for ([_]Route{
        .{ .kind = .definition },                 .{ .kind = .definition_check },
        .{ .kind = .validation },                 .{ .kind = .materialization },
        .{ .kind = .transact, .name = "append" }, .{ .kind = .project, .name = "all" },
        .{ .kind = .doctor },                     .{ .kind = .migration },
    }) |route| {
        var scope = storage_root.Scope.init(.init(io, .cwd()));
        var cold = try load(
            &scope,
            allocator,
            source_root,
            "artifact.json",
            route,
            "route-test",
            .{ .cache_dir = cache_root },
        );
        defer cold.deinit(allocator);
        var warm = try load(
            &scope,
            allocator,
            source_root,
            "artifact.json",
            route,
            "route-test",
            .{ .cache_dir = cache_root },
        );
        defer warm.deinit(allocator);
        try std.testing.expect(!cold.stats.cache_hit);
        try std.testing.expect(warm.stats.cache_hit);
        var cold_bytes = definition_core.cache.Encoder.init(
            allocator,
            cache_limits.max_payload_bytes,
        );
        defer cold_bytes.deinit();
        var warm_bytes = definition_core.cache.Encoder.init(
            allocator,
            cache_limits.max_payload_bytes,
        );
        defer warm_bytes.deinit();
        try encodePlanSet(&cold, route, &cold_bytes);
        try encodePlanSet(&warm, route, &warm_bytes);
        try std.testing.expectEqualSlices(u8, cold_bytes.written(), warm_bytes.written());
    }
}

const CacheCancellationProbe = struct {
    var cancel_read = false;
    var cancel_rename: usize = 0;
    var rename_count: usize = 0;
    var cancellations: usize = 0;
    var cancel_read_file: usize = 0;
    var read_count: usize = 0;

    fn checkCancel(userdata: ?*anyopaque) std.Io.Cancelable!void {
        if (cancel_read) {
            cancel_read = false;
            cancellations += 1;
            return error.Canceled;
        }
        return std.testing.io.vtable.checkCancel(userdata);
    }

    fn read(
        userdata: ?*anyopaque,
        file: std.Io.File,
        buffers: []const []u8,
        offset: u64,
    ) std.Io.File.ReadPositionalError!usize {
        if (offset == 0) {
            read_count += 1;
            if (read_count == cancel_read_file) {
                cancellations += 1;
                return error.Canceled;
            }
        }
        return std.testing.io.vtable.fileReadPositional(userdata, file, buffers, offset);
    }

    fn rename(
        userdata: ?*anyopaque,
        old_dir: std.Io.Dir,
        old_name: []const u8,
        new_dir: std.Io.Dir,
        new_name: []const u8,
    ) std.Io.Dir.RenameError!void {
        rename_count += 1;
        if (rename_count == cancel_rename) {
            cancellations += 1;
            return error.Canceled;
        }
        return std.testing.io.vtable.dirRename(userdata, old_dir, old_name, new_dir, new_name);
    }
};

test "optional cache cancellation stops reads and both publication phases without leaking plans" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var source = std.testing.tmpDir(.{});
    defer source.cleanup();
    try source.dir.writeFile(io, .{
        .sub_path = "definition.json",
        .data = @embedFile("fixtures/chained-event-definition.json"),
    });
    const source_root = try source.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(source_root);
    // Zero cancels cache admission; one and two cancel plan and locator publication.
    for (0..3) |phase| {
        var cache = std.testing.tmpDir(.{});
        defer cache.cleanup();
        const cache_root = try cache.dir.realPathFileAlloc(io, ".", allocator);
        defer allocator.free(cache_root);
        CacheCancellationProbe.cancel_read = phase == 0;
        CacheCancellationProbe.cancel_rename = phase;
        CacheCancellationProbe.rename_count = 0;
        CacheCancellationProbe.cancellations = 0;
        var vtable = io.vtable.*;
        vtable.checkCancel = CacheCancellationProbe.checkCancel;
        vtable.dirRename = CacheCancellationProbe.rename;
        const injected: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };
        var scope = storage_root.Scope.init(.init(injected, .cwd()));
        try std.testing.expectError(error.Canceled, load(
            &scope,
            allocator,
            source_root,
            "definition.json",
            .{ .kind = .definition_check },
            "1",
            .{ .cache_dir = cache_root },
        ));
        try std.testing.expectEqual(@as(usize, 1), CacheCancellationProbe.cancellations);
        try std.testing.expectEqual(phase, CacheCancellationProbe.rename_count);
        // The one-shot signal is consumed: later independent work remains valid.
        CacheCancellationProbe.cancel_rename = 0;
        var recovered = try load(
            &scope,
            allocator,
            source_root,
            "definition.json",
            .{ .kind = .definition_check },
            "1",
            .{ .cache_dir = cache_root },
        );
        defer recovered.deinit(allocator);
        try std.testing.expect(!recovered.stats.cache_hit);
        try std.testing.expect(!recovered.stats.cache_write_failed);
        var warm = try load(
            &scope,
            allocator,
            source_root,
            "definition.json",
            .{ .kind = .definition_check },
            "1",
            .{ .cache_dir = cache_root },
        );
        defer warm.deinit(allocator);
        try std.testing.expect(warm.stats.cache_hit);
    }
}

test "warm cache cancellation survives the locator source and plan reader adapters" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var scope = storage_root.Scope.init(.init(io, .cwd()));
    var source = std.testing.tmpDir(.{});
    defer source.cleanup();
    try source.dir.writeFile(io, .{
        .sub_path = "definition.json",
        .data = @embedFile("fixtures/chained-event-definition.json"),
    });
    const source_root = try source.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(source_root);
    var cache = std.testing.tmpDir(.{});
    defer cache.cleanup();
    const cache_root = try cache.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(cache_root);
    var cold = try load(
        &scope,
        allocator,
        source_root,
        "definition.json",
        .{ .kind = .definition_check },
        "1",
        .{ .cache_dir = cache_root },
    );
    defer cold.deinit(allocator);
    try std.testing.expect(!cold.stats.cache_write_failed);
    // Warm lookup reads the locator, its source manifest, and then the plan.
    for (1..4) |file_number| {
        CacheCancellationProbe.read_count = 0;
        CacheCancellationProbe.cancellations = 0;
        CacheCancellationProbe.cancel_read_file = file_number;
        defer CacheCancellationProbe.cancel_read_file = 0;
        CacheCancellationProbe.rename_count = 0;
        CacheCancellationProbe.cancel_rename = 0;
        var vtable = io.vtable.*;
        vtable.fileReadPositional = CacheCancellationProbe.read;
        vtable.dirRename = CacheCancellationProbe.rename;
        const injected: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };
        var injected_scope = storage_root.Scope.init(.init(injected, .cwd()));
        try std.testing.expectError(error.Canceled, load(
            &injected_scope,
            allocator,
            source_root,
            "definition.json",
            .{ .kind = .definition_check },
            "1",
            .{ .cache_dir = cache_root },
        ));
        try std.testing.expectEqual(file_number, CacheCancellationProbe.read_count);
        try std.testing.expectEqual(@as(usize, 1), CacheCancellationProbe.cancellations);
        try std.testing.expectEqual(@as(usize, 0), CacheCancellationProbe.rename_count);
    }
}

/// The event fixture plus an optional `note` input of the given codec and the
/// given law.
fn noteLawDefinitionAlloc(codec: []const u8, law: []const u8) ![]u8 {
    const fixture = @embedFile("fixtures/event-definition.json");
    const operators = "\"operators\":[\"atomic-transaction\",";
    const inputs = "\"inputs\":{\"event\":{\"codec\":\"json\",\"max_bytes\":4096}}";
    const laws = "\"laws\":[]";
    std.debug.assert(std.mem.count(u8, fixture, operators) == 1);
    std.debug.assert(std.mem.count(u8, fixture, inputs) == 1);
    std.debug.assert(std.mem.count(u8, fixture, laws) == 1);
    const with_operator = try std.mem.replaceOwned(
        u8,
        std.testing.allocator,
        fixture,
        operators,
        "\"operators\":[\"atomic-transaction\",\"scalar-type\",",
    );
    defer std.testing.allocator.free(with_operator);
    const note = try std.fmt.allocPrint(
        std.testing.allocator,
        "\"inputs\":{{\"event\":{{\"codec\":\"json\",\"max_bytes\":4096}}," ++
            "\"note\":{{\"codec\":\"{s}\",\"required\":false,\"max_bytes\":64}}}}",
        .{codec},
    );
    defer std.testing.allocator.free(note);
    const with_input = try std.mem.replaceOwned(
        u8,
        std.testing.allocator,
        with_operator,
        inputs,
        note,
    );
    defer std.testing.allocator.free(with_input);
    const with_law = try std.fmt.allocPrint(std.testing.allocator, "\"laws\":[{s}]", .{law});
    defer std.testing.allocator.free(with_law);
    return std.mem.replaceOwned(u8, std.testing.allocator, with_input, laws, with_law);
}

const note_law = "[\"scalar-type\",{\"input\":\"note\",\"type\":\"string\"}]";
/// No `input` while two inputs exist: invalid for reasons unrelated to codecs.
const ambiguous_law = "[\"scalar-type\",{\"type\":\"string\"}]";

const law_routes = [_]Route{
    .{ .kind = .definition },
    .{ .kind = .definition_check },
    .{ .kind = .validation },
    .{ .kind = .transact, .name = "append" },
    .{ .kind = .project, .name = "all" },
    .{ .kind = .doctor },
    .{ .kind = .migration },
};

fn loadLawDefinition(
    scope: *storage_root.Scope,
    dir: *std.testing.TmpDir,
    root: []const u8,
    source: []const u8,
    route: Route,
) !PlanSet {
    try dir.dir.writeFile(std.testing.io, .{ .sub_path = "law.json", .data = source });
    return load(scope, std.testing.allocator, root, "law.json", route, "1.0.0-test", .{});
}

/// Whether a route compiles validation rules for its own use.
fn routeAppliesRules(route: Route) bool {
    return route.kind == .definition_check or route.kind == .validation or
        route.kind == .transact;
}

fn expectLoads(loaded: anyerror!PlanSet) !void {
    var plans = try loaded;
    plans.deinit(std.testing.allocator);
}

const LawRoutesTest = struct {
    scope: *storage_root.Scope,
    dir: *std.testing.TmpDir,
    root: []const u8,

    fn load(self: LawRoutesTest, source: []const u8, route: Route) anyerror!PlanSet {
        return loadLawDefinition(self.scope, self.dir, self.root, source, route);
    }
};

test "admitting routes reject laws on non-JSON inputs and doctor still inspects them" {
    var test_scope = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    var definitions = std.testing.tmpDir(.{});
    defer definitions.cleanup();
    const root = try definitions.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const t: LawRoutesTest = .{ .scope = &test_scope, .dir = &definitions, .root = root };
    for ([_][]const u8{ "text", "jsonl", "json" }) |codec| {
        const source = try noteLawDefinitionAlloc(codec, note_law);
        defer std.testing.allocator.free(source);
        for (law_routes) |route| {
            if (std.mem.eql(u8, codec, "json") or route.kind == .doctor) {
                try expectLoads(t.load(source, route));
            } else {
                try std.testing.expectError(error.RuleInputNotJson, t.load(source, route));
            }
        }
    }
}

test "read routes open otherwise invalid definitions whatever the rule order" {
    var test_scope = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    var definitions = std.testing.tmpDir(.{});
    defer definitions.cleanup();
    const root = try definitions.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const t: LawRoutesTest = .{ .scope = &test_scope, .dir = &definitions, .root = root };
    const ambiguous = try noteLawDefinitionAlloc("json", ambiguous_law);
    defer std.testing.allocator.free(ambiguous);
    // An ambiguous law and a law on a text input, in both orders.
    const ambiguous_first = try noteLawDefinitionAlloc("text", ambiguous_law ++ "," ++ note_law);
    defer std.testing.allocator.free(ambiguous_first);
    const text_first = try noteLawDefinitionAlloc("text", note_law ++ "," ++ ambiguous_law);
    defer std.testing.allocator.free(text_first);
    for (law_routes) |route| {
        if (routeAppliesRules(route)) {
            try std.testing.expectError(error.AmbiguousRuleInput, t.load(ambiguous, route));
            try std.testing.expectError(error.AmbiguousRuleInput, t.load(ambiguous_first, route));
            try std.testing.expectError(error.RuleInputNotJson, t.load(text_first, route));
        } else {
            try expectLoads(t.load(ambiguous, route));
            try expectLoads(t.load(ambiguous_first, route));
            try expectLoads(t.load(text_first, route));
        }
    }
}

test "doctor inspects a definition with a shape on a non-JSON input" {
    var test_scope = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    var definitions = std.testing.tmpDir(.{});
    defer definitions.cleanup();
    const root = try definitions.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const t: LawRoutesTest = .{ .scope = &test_scope, .dir = &definitions, .root = root };
    const no_law = try noteLawDefinitionAlloc("text", "");
    defer std.testing.allocator.free(no_law);
    const documents = "\"shape\":{\"documents\":{";
    std.debug.assert(std.mem.count(u8, no_law, documents) == 1);
    const source = try std.mem.replaceOwned(
        u8,
        std.testing.allocator,
        no_law,
        documents,
        "\"shape\":{\"documents\":{\"note\":{},",
    );
    defer std.testing.allocator.free(source);
    for (law_routes) |route| {
        if (route.kind == .doctor) {
            try expectLoads(t.load(source, route));
        } else {
            try std.testing.expectError(error.ShapeInputNotJson, t.load(source, route));
        }
    }
}

const CachedLawTest = struct {
    scope: *storage_root.Scope,
    root: []const u8,
    cache_root: []const u8,

    fn load(self: CachedLawTest, route: Route) anyerror!PlanSet {
        const options: Options = .{ .cache_dir = self.cache_root };
        return loadCachedLaw(self.scope, self.root, route, options);
    }
};

fn loadCachedLaw(
    scope: *storage_root.Scope,
    root: []const u8,
    route: Route,
    options: Options,
) anyerror!PlanSet {
    return load(scope, std.testing.allocator, root, "law.json", route, "1.0.0-test", options);
}

test "archived host loads never share a cached plan with strict loads" {
    var test_scope = storage_root.Scope.init(.init(std.testing.io, std.Io.Dir.cwd()));
    var definitions = std.testing.tmpDir(.{});
    defer definitions.cleanup();
    const root = try definitions.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var cache = std.testing.tmpDir(.{});
    defer cache.cleanup();
    const cache_root = try cache.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(cache_root);
    const source = try noteLawDefinitionAlloc("text", note_law);
    defer std.testing.allocator.free(source);
    try definitions.dir.writeFile(std.testing.io, .{ .sub_path = "law.json", .data = source });
    const t: CachedLawTest = .{ .scope = &test_scope, .root = root, .cache_root = cache_root };
    const strict: Route = .{ .kind = .transact, .name = "append" };
    const archived: Route = .{ .kind = .transact, .name = "append", .admission = .archived };
    // Archived first: its cached plan must not satisfy the strict load.
    for (0..2) |_| {
        try expectLoads(t.load(archived));
        try std.testing.expectError(error.RuleInputNotJson, t.load(strict));
    }
    var warm = try t.load(archived);
    defer warm.deinit(std.testing.allocator);
    try std.testing.expect(warm.stats.cache_hit);
}
