const std = @import("std");
const definition_core = @import("definition_core");
const BackgroundSha256 = @import("background_sha256.zig").BackgroundSha256;
const trace_core = @import("trace_core");
pub const SessionInput = trace_core.SessionInput;
pub const SessionRecord = trace_core.SessionRecord;
pub const Admission = trace_core.Admission;
pub const Trace = trace_core.CanonicalSessionTrace;
pub const codex_adapter_id = "codex-rollout-jsonl/v1";
pub const claude_adapter_id = trace_core.claude_parser.adapter_id;
pub const antigravity_adapter_id = trace_core.antigravity_parser.adapter_id;
pub const AntigravityLimitations = trace_core.antigravity_parser.Limitations;
const definition = @import("definition.zig");
const execution = @import("execution.zig");
const physical = @import("physical.zig");
const plan = @import("plan.zig");
const seq_time = @import("seq_time");
const structured = @import("structured.zig");

pub const max_discovery_prefix_bytes: usize = 256 * 1024 * 1024;

pub const Options = struct {
    ongoing_threshold_secs: i64 = 60,
    as_of_ns: ?i128 = null,
    structured_limits: structured.Limits = .{},
    max_input_bytes: usize = 64 * 1024 * 1024 * 1024,
    repo_probe_max_input_bytes: ?usize = null,
    discovery_prefix_limit: usize = max_discovery_prefix_bytes,
    sidecar_dir: ?std.Io.Dir = null,
    claude_discovery: ?*const trace_core.claude_parser.Discovery = null,
    antigravity_discovery: ?*const trace_core.antigravity_parser.Discovery = null,
    antigravity_summary_cache: ?*trace_core.antigravity_discovery.SummaryDbCache = null,
    antigravity_ancestor_opened: ?*usize = null,
    antigravity_edge_repo_filter: ?[]const u8 = null,
    repo_matcher: ?*const trace_core.git_repo.RepoMatcher = null,
    admission: ?*const trace_core.Admission = null,
    discovery_failure_bytes: ?*?usize = null,
    bind_antigravity_seed: bool = false,
    /// Fields each scan reads. Empty means every field of every relation.
    scan_fields: []const ScanFields = &.{},

    fn demands(self: Options, relation: physical.Relation, field: u16) bool {
        if (self.scan_fields.len == 0) return true;
        for (self.scan_fields) |scan| {
            if (scan.relation == relation and containsField(scan.fields, field)) return true;
        }
        return false;
    }
};

pub const ScanFields = struct {
    relation: physical.Relation,
    fields: []const u16,
};

pub const PathExclusion = struct {
    path: ?[]const u8,
    buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    resolved_len: ?usize = null,

    fn resolve(io: std.Io, dir: std.Io.Dir, path: []const u8, buffer: []u8) !usize {
        const base = if (std.fs.path.isAbsolute(path)) std.Io.Dir.cwd() else dir;
        return base.realPathFile(io, path, buffer) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => 0,
        };
    }

    pub fn canonical(self: *PathExclusion, io: std.Io, dir: std.Io.Dir) !?[]const u8 {
        const excluded = self.path orelse return null;
        if (self.resolved_len == null) {
            self.resolved_len = try resolve(io, dir, excluded, &self.buffer);
        }
        const len = self.resolved_len.?;
        return if (len == 0) null else self.buffer[0..len];
    }

    pub fn matches(self: *PathExclusion, io: std.Io, dir: std.Io.Dir, path: []const u8) !bool {
        if (std.mem.eql(u8, self.path orelse return false, path)) return true;
        const real = try self.canonical(io, dir) orelse return false;
        if (std.mem.eql(u8, real, path)) return true;
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path_len = try resolve(io, dir, path, &buffer);
        return std.mem.eql(u8, real, buffer[0..path_len]);
    }
};

test "current path equality skips filesystem lookup and propagates canceled alias lookups" {
    const Cancel = struct {
        fn resolve(
            _: ?*anyopaque,
            _: std.Io.Dir,
            _: []const u8,
            _: []u8,
        ) std.Io.Dir.RealPathFileError!usize {
            return error.Canceled;
        }
    };
    var io = std.testing.io;
    var vtable = io.vtable.*;
    vtable.dirRealPathFile = Cancel.resolve;
    io.vtable = &vtable;
    var exclusion = PathExclusion{ .path = "current.jsonl" };
    try std.testing.expect(try exclusion.matches(io, .cwd(), "current.jsonl"));
    try std.testing.expectError(error.Canceled, exclusion.matches(io, .cwd(), "other.jsonl"));
    exclusion = .{ .path = "." };
    _ = try exclusion.canonical(std.testing.io, .cwd());
    try std.testing.expectError(error.Canceled, exclusion.matches(io, .cwd(), "other.jsonl"));
}

test "path exclusion keeps lexical equality when canonicalization fails uncanceled" {
    const Probe = struct {
        var failure: std.Io.Dir.RealPathFileError = error.Canceled;

        fn resolve(
            _: ?*anyopaque,
            _: std.Io.Dir,
            _: []const u8,
            _: []u8,
        ) std.Io.Dir.RealPathFileError!usize {
            return failure;
        }
    };
    var io = std.testing.io;
    var vtable = io.vtable.*;
    vtable.dirRealPathFile = Probe.resolve;
    io.vtable = &vtable;
    const failures = [_]std.Io.Dir.RealPathFileError{
        error.PermissionDenied,
        error.SymLinkLoop,
        error.NameTooLong,
    };
    for (failures) |kind| {
        Probe.failure = kind;
        var exclusion = PathExclusion{ .path = "current.jsonl" };
        try std.testing.expect(try exclusion.canonical(io, .cwd()) == null);
        try std.testing.expect(try exclusion.matches(io, .cwd(), "current.jsonl"));
        try std.testing.expect(!try exclusion.matches(io, .cwd(), "other.jsonl"));
        var resolved = PathExclusion{ .path = "." };
        const real = (try resolved.canonical(std.testing.io, .cwd())).?;
        try std.testing.expect(try resolved.matches(io, .cwd(), real));
        try std.testing.expect(!try resolved.matches(io, .cwd(), "other.jsonl"));
    }
    Probe.failure = error.Canceled;
    var canceled = PathExclusion{ .path = "current.jsonl" };
    try std.testing.expectError(error.Canceled, canceled.canonical(io, .cwd()));
    try std.testing.expectError(error.Canceled, canceled.matches(io, .cwd(), "other.jsonl"));
}

pub const SessionSelection = struct {
    session_id: ?[]const u8 = null,
    exclude_session_id: ?[]const u8 = null,
    repo: ?[]const u8 = null,
    repo_matcher: ?*const trace_core.git_repo.RepoMatcher = null,
    roots_only: bool = false,
    since_ms: ?i64 = null,
    until_ms: ?i64 = null,
    filter_time: bool = false,
    antigravity_only: bool = false,
    exclude_current: bool = false,
    current_path: ?[]const u8 = null,
    current_ids: [4]?[]const u8 = @splat(null),

    pub fn acceptsPath(
        self: SessionSelection,
        io: std.Io,
        dir: std.Io.Dir,
        path: []const u8,
    ) !bool {
        return !try self.excludesPath(io, dir, path) and
            canonicalPathPassesSessionSelection(path, self);
    }

    fn excludesPath(self: SessionSelection, io: std.Io, dir: std.Io.Dir, path: []const u8) !bool {
        if (!self.exclude_current) return false;
        var exclusion = PathExclusion{ .path = self.current_path };
        return exclusion.matches(io, dir, path);
    }

    fn excludesSessionId(self: SessionSelection, session_id: ?[]const u8) bool {
        if (!self.exclude_current) return false;
        const actual = session_id orelse return false;
        for (self.current_ids) |current| {
            if (std.mem.eql(u8, actual, current orelse continue)) return true;
        }
        return false;
    }

    fn excludesCanonicalRollout(self: SessionSelection, basename: []const u8) bool {
        if (!self.exclude_current) return false;
        for (self.current_ids) |current| {
            const suffix = canonicalSessionFilenameSuffix(current orelse continue) orelse continue;
            if (std.mem.endsWith(u8, basename, &suffix)) return true;
        }
        return false;
    }

    fn excludesSomeSessionId(self: SessionSelection) bool {
        if (!self.exclude_current) return false;
        for (self.current_ids) |current| {
            if (current != null) return true;
        }
        return false;
    }
};

pub const SelectedParse = struct {
    parsed: ?ParsedTrace,
    rejected_limitations: AntigravityLimitations = .{},
    discovery_bytes_read: usize,
    cached_discovery_bytes: usize = 0,
    min_decoded_limit: usize = 0,
    file_opened: bool,
    ancestor_opened: usize = 0,
    deferred_antigravity_repo: bool = false,
};

pub const SessionIdentity = struct {
    session_id: ?[]u8,
    is_external_worker: bool = false,
    parent_session_id: ?[]u8,
    root_session_id: ?[]u8 = null,
    start_time: ?[]u8 = null,
    source: trace_core.TraceSource = .none,
    source_unparsed: bool = false,
    claude_discovery: ?trace_core.claude_parser.Discovery = null,
    antigravity_discovery: ?trace_core.antigravity_parser.Discovery = null,
    control_parent_session_id: ?[]u8 = null,
    forked_from_session_id: ?[]u8 = null,
    parent_relation: ?[]u8 = null,
    subagent_history_start_ordinal: ?u64 = null,
    lineage_conflict: bool = false,
    claude_limitations: trace_core.claude_parser.Limitations = .{},
    antigravity_limitations: trace_core.antigravity_parser.Limitations = .{},
    bytes_read: usize,
    file_size: usize,
    source_mtime_ns: i128 = 0,
    repo_matches: bool = true,
    cwd_known: bool = false,
    sidecar_mtime_ns: ?i128 = null,
    antigravity_seed_digest: ?[71]u8 = null,
    antigravity_artifacts_digest: ?[71]u8 = null,

    const lineage_fields = .{
        "session_id",             "parent_session_id", "control_parent_session_id",
        "forked_from_session_id", "parent_relation",
    };

    pub fn matchesSessionId(
        self: *const SessionIdentity,
        wanted: []const u8,
        antigravity_only: bool,
    ) bool {
        if (antigravity_only and self.source != .antigravity) return false;
        if (self.source == .antigravity and self.source_unparsed) return false;
        return std.mem.eql(u8, self.session_id orelse return false, wanted);
    }

    pub fn validateReopened(self: *const SessionIdentity, trace: *const Trace) !void {
        const late_codex_vote = self.source == .none and trace.source == .codex;
        if (self.source != trace.source and !late_codex_vote) return error.ObservationSourceChanged;
        inline for (lineage_fields) |field| {
            const expected = @field(self, field);
            const actual = @field(trace.session, field);
            if ((expected == null) != (actual == null) or
                (expected != null and !std.mem.eql(u8, expected.?, actual.?)))
            {
                return error.ObservationSourceChanged;
            }
        }
        if (self.subagent_history_start_ordinal != trace.session.subagent_history_start_ordinal) {
            return error.ObservationSourceChanged;
        }
    }

    pub fn deinit(self: *SessionIdentity, allocator: std.mem.Allocator) void {
        if (self.session_id) |value| allocator.free(value);
        if (self.parent_session_id) |value| allocator.free(value);
        if (self.control_parent_session_id) |value| allocator.free(value);
        if (self.forked_from_session_id) |value| allocator.free(value);
        if (self.parent_relation) |value| allocator.free(value);
        if (self.root_session_id) |value| allocator.free(value);
        if (self.start_time) |value| allocator.free(value);
        if (self.claude_discovery) |*discovery| discovery.deinit(allocator);
        if (self.antigravity_discovery) |*discovery| discovery.deinit(allocator);
        self.* = undefined;
    }
};

fn buildSessionIdentity(
    allocator: std.mem.Allocator,
    summary: *const trace_core.CanonicalSessionTrace,
    prefix_len: usize,
    stat: std.Io.File.Stat,
    repo: ?[]const u8,
    repo_matcher: ?*const trace_core.git_repo.RepoMatcher,
) !SessionIdentity {
    var identity: SessionIdentity = .{
        .session_id = null,
        .is_external_worker = summary.session.is_external_worker,
        .parent_session_id = null,
        .lineage_conflict = summary.session.lineage_conflict,
        .claude_limitations = summary.claude_limitations,
        .antigravity_limitations = summary.antigravity_limitations,
        .subagent_history_start_ordinal = summary.session.subagent_history_start_ordinal,
        .bytes_read = prefix_len +| summary.claude_discovery_bytes +|
            summary.antigravity_discovery_bytes,
        .source = summary.source,
        .source_unparsed = summary.source_unparsed,
        .sidecar_mtime_ns = discoveryMtime(summary.claude_discovery),
        .file_size = std.math.cast(usize, stat.size) orelse
            return error.ObservationInputByteBoundExceeded,
        .source_mtime_ns = stat.mtime.nanoseconds,
        .repo_matches = if (repo) |wanted|
            if (summary.session.cwd != null or summary.session.workspace_paths.items.len > 0)
                sessionMatchesRepo(summary.session, wanted, repo_matcher)
            else
                true
        else
            true,
        .cwd_known = summary.session.cwd != null or summary.session.workspace_paths.items.len > 0,
    };
    errdefer identity.deinit(allocator);
    if (summary.claude_discovery) |facts| identity.claude_discovery = try facts.clone(allocator);
    if (summary.antigravity_discovery) |facts| {
        identity.antigravity_discovery = try facts.clone(allocator);
    }
    inline for (SessionIdentity.lineage_fields ++ .{ "root_session_id", "start_time" }) |field| {
        if (@field(summary.session, field)) |value| {
            @field(identity, field) = try allocator.dupe(u8, value);
        }
    }
    return identity;
}

pub const SelectedPrefix = struct {
    stat: std.Io.File.Stat,
    prefix: trace_core.DiscoveryPrefix,

    pub fn deinit(self: *SelectedPrefix, allocator: std.mem.Allocator) void {
        self.prefix.deinit(allocator);
        self.* = undefined;
    }
};

pub fn readSelectedPrefixAlloc(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    path: []const u8,
    options: Options,
) !SelectedPrefix {
    var opened: usize = 0;
    const open = trace_core.antigravity_discovery.openTranscriptFileTracked;
    const file = open(io, dir, path, &opened) catch |err| {
        if (options.discovery_failure_bytes) |sink| sink.* = if (opened == 0) null else 0;
        return err;
    };
    defer file.close(io);
    var raw = file.reader(io, &.{});
    errdefer if (options.discovery_failure_bytes) |sink| {
        sink.* = std.math.cast(usize, raw.logicalPos()) orelse std.math.maxInt(usize);
    };
    const stat = try file.stat(io);
    var input = SessionInput.init(
        allocator,
        path,
        &raw.interface,
        options.discovery_prefix_limit,
    ) catch |err| {
        if (err == error.ReadFailed) if (raw.err) |io_err| return io_err;
        return err;
    };
    defer input.deinit(allocator);
    const prefix = readDiscoveryPrefixAlloc(allocator, path, input.reader(), options) catch |err| {
        const resolved = input.sourceError(err);
        if (resolved == error.ReadFailed) if (raw.err) |io_err| return io_err;
        return resolved;
    };
    return .{ .stat = stat, .prefix = prefix };
}

pub fn discoverSessionIdentityFromPrefix(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    path: []const u8,
    selected: SelectedPrefix,
    options: Options,
    repo: ?[]const u8,
) !SessionIdentity {
    var discovery_options = options;
    discovery_options.sidecar_dir = dir;
    var summary = try parseDiscoveryLine(
        io,
        allocator,
        path,
        selected.prefix,
        selected.stat,
        discovery_options,
    );
    defer summary.deinit(allocator);
    var identity = try buildSessionIdentity(
        allocator,
        &summary,
        selected.prefix.bytes.len,
        selected.stat,
        repo,
        options.repo_matcher,
    );
    if (options.bind_antigravity_seed and identity.repo_matches and
        identity.source == .antigravity)
    {
        var seed = CorpusHasher{};
        seed.updateOptSlice("\x00antigravity-seed\x00", selected.prefix.parsed());
        seed.hasher.update(&.{
            @intFromBool(selected.prefix.prefix_exhausted),
            @intFromBool(selected.prefix.object_free_eof),
        });
        seed.addDiscovery(&summary);
        identity.antigravity_seed_digest = seed.digest();
        identity.antigravity_artifacts_digest = seed.artifacts_digest;
    }
    return identity;
}

pub fn discoverSessionIdentity(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    path: []const u8,
    options: Options,
    repo: ?[]const u8,
) !SessionIdentity {
    var selected = try readSelectedPrefixAlloc(io, dir, allocator, path, options);
    defer selected.deinit(allocator);
    return discoverSessionIdentityFromPrefix(io, dir, allocator, path, selected, options, repo);
}

pub const Observation = struct {
    trace: trace_core.CanonicalSessionTrace,
    structured_index: structured.Index = .{},
    result: execution.Result,
    metrics: trace_core.StreamMetrics,
    corpus_digest: [71]u8,

    pub fn deinit(self: *Observation, allocator: std.mem.Allocator) void {
        self.structured_index.deinit(allocator);
        self.trace.deinit(allocator);
        self.* = undefined;
    }
};

pub const ParsedTrace = struct {
    trace: trace_core.CanonicalSessionTrace,
    metrics: trace_core.StreamMetrics,
    corpus_digest: [71]u8,
    source_mtime_ns: i128,
    sidecar_mtime_ns: ?i128 = null,
    antigravity_subagent_state: u8 = 0,
    antigravity_subagent_mtime_ns: ?i128 = null,
    antigravity_annotation_state: u8 = 0,
    antigravity_annotation_mtime_ns: ?i128 = null,
    antigravity_child_sidecars_mtime_digest: ?[71]u8 = null,
    antigravity_ancestry_mtime_digest: ?[71]u8 = null,
    antigravity_artifacts_digest: ?[71]u8 = null,

    pub fn checkAncestorBudget(self: *const ParsedTrace, limit: usize) !void {
        const facts = self.trace.antigravity_discovery orelse return;
        const transcript = self.metrics.bytes_read - facts.totalBytes();
        if (facts.ancestor_min_budget > limit -| transcript)
            return error.ObservationInputByteBoundExceeded;
    }

    pub fn deinit(self: *ParsedTrace, allocator: std.mem.Allocator) void {
        self.trace.deinit(allocator);
        self.* = undefined;
    }
};

pub fn adapterIdForSource(source: trace_core.TraceSource) ?[]const u8 {
    return switch (source) {
        .pi => "pi-session-jsonl/v1",
        .claude => trace_core.claude_parser.adapter_id,
        .antigravity => trace_core.antigravity_parser.adapter_id,
        .codex => codex_adapter_id,
        .none => null,
    };
}

pub fn adapterId(trace: *const trace_core.CanonicalSessionTrace) ?[]const u8 {
    return adapterIdForSource(trace.source);
}

pub fn parseFile(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    program: *const execution.Program,
    path: []const u8,
    options: Options,
) !ParsedTrace {
    const selected = try parseFileSelected(
        io,
        dir,
        allocator,
        program,
        path,
        options,
        null,
    );
    return selected.parsed orelse unreachable;
}

pub fn parseFileSelected(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    program: *const execution.Program,
    path: []const u8,
    options: Options,
    selection: ?SessionSelection,
) !SelectedParse {
    const relation = switch (program.source) {
        .physical => |value| value,
        .external => return error.ObservationRequiresExternalInput,
    };
    if (!supported(relation)) return error.UnsupportedTracePhysicalRelation;
    return parseAdmittedFile(io, dir, allocator, path, options, selection, ProgramParser{
        .fields = program.source_field_indices,
        .relation = relation,
    });
}

const ProgramParser = struct {
    fields: []const u16,
    relation: physical.Relation,

    fn parse(
        self: ProgramParser,
        io: std.Io,
        allocator: std.mem.Allocator,
        path: []const u8,
        reader: *std.Io.Reader,
        source_mtime_ns: i128,
        options: Options,
    ) !ParsedTrace {
        return parseSelectedReader(
            io,
            allocator,
            self.fields,
            self.relation,
            path,
            source_mtime_ns,
            reader,
            options,
        );
    }
};

pub fn parseRelationsFileSelected(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    relations: []const physical.Relation,
    path: []const u8,
    options: Options,
    selection: ?SessionSelection,
) !SelectedParse {
    if (relations.len == 0) return error.EmptyPhysicalRelationSet;
    for (relations) |relation| if (!supported(relation)) {
        return error.UnsupportedTracePhysicalRelation;
    };
    return parseAdmittedFile(io, dir, allocator, path, options, selection, RelationsParser{
        .relations = relations,
    });
}

const RelationsParser = struct {
    relations: []const physical.Relation,

    fn parse(
        self: RelationsParser,
        io: std.Io,
        allocator: std.mem.Allocator,
        path: []const u8,
        reader: *std.Io.Reader,
        source_mtime_ns: i128,
        options: Options,
    ) !ParsedTrace {
        return parseSelectedRelations(
            io,
            allocator,
            path,
            reader,
            source_mtime_ns,
            self.relations,
            options,
        );
    }
};

fn parseAdmittedFile(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    path: []const u8,
    options: Options,
    selection: ?SessionSelection,
    parser: anytype,
) !SelectedParse {
    var admitted_options = options;
    if (admitted_options.sidecar_dir == null) admitted_options.sidecar_dir = dir;
    if (selection) |selected| {
        if (!try selected.acceptsPath(io, dir, path)) return skippedSelection(false, 0);
    }
    const file = try openTraceFile(io, dir, path);
    defer file.close(io);
    const stat = try file.stat(io);
    const filter = if (requiresSummaryPreselection(selection orelse .{})) selection else null;
    const max_read = if (filter != null) @max(
        options.max_input_bytes,
        options.repo_probe_max_input_bytes orelse 0,
        options.discovery_prefix_limit,
    ) else options.max_input_bytes;
    var raw = file.reader(io, &.{});
    var input = SessionInput.init(
        allocator,
        path,
        &raw.interface,
        max_read,
    ) catch |err| return SessionInput.preserveCancel(&raw, err);
    defer input.deinit(allocator);
    var local: usize = 0;
    const opened = options.antigravity_ancestor_opened orelse &local;
    const before = opened.*;
    admitted_options.antigravity_ancestor_opened = opened;
    var result = admitSelectedInput(
        io,
        allocator,
        path,
        stat,
        &input,
        admitted_options,
        filter,
        parser,
    ) catch |err| return SessionInput.preserveCancel(&raw, input.sourceError(err));
    if (result.deferred_antigravity_repo) {
        const parsed = &result.parsed.?;
        errdefer parsed.deinit(allocator);
        const selected = filter.?;
        if (sessionMatchesRepo(parsed.trace.session, selected.repo.?, selected.repo_matcher)) {
            try input.restrictEncodedBytes(options.max_input_bytes);
            try parsed.checkAncestorBudget(options.max_input_bytes);
        }
    }
    result.min_decoded_limit = input.minimumDecodedLimit();
    result.ancestor_opened = opened.* - before;
    return result;
}

fn admitSelectedInput(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    stat: std.Io.File.Stat,
    input: *SessionInput,
    options: Options,
    filter: ?SessionSelection,
    parser: anytype,
) !SelectedParse {
    var limited = input.reader().limited(.limited(options.max_input_bytes +| 1), &.{});
    const source = if (filter != null) input.reader() else &limited.interface;
    const inspect = filter != null or options.antigravity_discovery != null;
    var prefix: trace_core.DiscoveryPrefix = if (inspect)
        try readDiscoveryPrefixAlloc(allocator, path, source, options)
    else
        .{ .bytes = &.{}, .parse_len = 0 };
    defer prefix.deinit(allocator);
    if (filter == null and prefix.bytes.len > options.max_input_bytes) {
        return error.ObservationInputByteBoundExceeded;
    }
    var preselection = if (inspect)
        try preselectSession(io, allocator, path, stat, options, filter orelse .{}, prefix)
    else
        Preselection{};
    defer preselection.deinit(allocator);
    if (!preselection.passes) return .{
        .parsed = null,
        .file_opened = true,
        .discovery_bytes_read = preselection.bytes_read,
        .rejected_limitations = preselection.rejected_limitations,
    };
    var body_options = preselection.bodyOptions(options, filter);
    const effective_bound = body_options.max_input_bytes;
    if (preselection.discovery_bytes > effective_bound)
        return error.ObservationInputByteBoundExceeded;
    const parse_max_bytes = effective_bound - preselection.discovery_bytes;
    if (preselection.antigravity_discovery == null) body_options.max_input_bytes = parse_max_bytes;
    if (prefix.bytes.len > parse_max_bytes or
        (!SessionInput.isCompressed(path) and stat.size > parse_max_bytes))
    {
        return error.ObservationInputByteBoundExceeded;
    }
    try input.restrictEncodedBytes(effective_bound);
    var remainder = source.limited(.limited((parse_max_bytes +| 1) -| prefix.bytes.len), &.{});
    var replay_reader = PrefixReader.init(prefix.bytes, &remainder.interface);
    var parsed = try parser.parse(
        io,
        allocator,
        path,
        &replay_reader.interface,
        stat.mtime.nanoseconds,
        body_options,
    );
    errdefer parsed.deinit(allocator);
    parsed.metrics.bytes_read +|= preselection.discovery_bytes;
    if (parsed.metrics.bytes_read > effective_bound) return error.ObservationInputByteBoundExceeded;
    return .{
        .parsed = parsed,
        .discovery_bytes_read = 0,
        .file_opened = true,
        .cached_discovery_bytes = preselection.cached_discovery_bytes,
        .deferred_antigravity_repo = preselection.deferred_antigravity_repo,
    };
}

fn parseSelectedRelations(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    reader: *std.Io.Reader,
    modified_at: i128,
    relations: []const physical.Relation,
    options: Options,
) !ParsedTrace {
    var metrics = trace_core.StreamMetrics{};
    var line_hasher = BackgroundSha256.init(io, allocator);
    defer line_hasher.deinit();
    var trace = trace_core.parseSessionTraceReaderWithVisitorMetrics(
        io,
        allocator,
        path,
        reader,
        modified_at,
        relationParseOptions(relations, options),
        &line_hasher,
        CorpusHasher.visitLine,
        &metrics,
    ) catch |err| return switch (err) {
        error.SessionInputByteBoundExceeded => error.ObservationInputByteBoundExceeded,
        else => err,
    };
    errdefer trace.deinit(allocator);
    if (metrics.bytes_read > options.max_input_bytes) {
        return error.ObservationInputByteBoundExceeded;
    }
    var corpus_hasher = CorpusHasher{ .hasher = line_hasher.finish() };
    corpus_hasher.addDiscovery(&trace);
    metrics.bytes_read +|= trace.claude_discovery_bytes +| trace.antigravity_discovery_bytes;
    if (metrics.bytes_read > options.max_input_bytes) {
        return error.ObservationInputByteBoundExceeded;
    }
    return buildParsedTrace(trace, metrics, &corpus_hasher, modified_at);
}

fn buildParsedTrace(
    trace: trace_core.CanonicalSessionTrace,
    metrics: trace_core.StreamMetrics,
    corpus: *const CorpusHasher,
    source_mtime_ns: i128,
) ParsedTrace {
    return .{
        .trace = trace,
        .metrics = metrics,
        .corpus_digest = corpus.digest(),
        .antigravity_artifacts_digest = corpus.artifacts_digest,
        .source_mtime_ns = source_mtime_ns,
        .sidecar_mtime_ns = discoveryMtime(trace.claude_discovery),
        .antigravity_subagent_state = if (trace.antigravity_discovery) |d|
            @backingInt(d.subagent_state)
        else
            0,
        .antigravity_subagent_mtime_ns = if (trace.antigravity_discovery) |d|
            d.subagent_mtime_ns
        else
            null,
        .antigravity_annotation_state = if (trace.antigravity_discovery) |d|
            @backingInt(d.annotation_state)
        else
            0,
        .antigravity_annotation_mtime_ns = if (trace.antigravity_discovery) |d|
            d.annotation_mtime_ns
        else
            null,
        .antigravity_child_sidecars_mtime_digest = if (trace.antigravity_discovery) |d|
            d.child_sidecars_mtime_digest
        else
            null,
        .antigravity_ancestry_mtime_digest = if (trace.antigravity_discovery) |d|
            d.ancestry_mtime_digest
        else
            null,
    };
}

test "source growth beyond a reservation fails after at most one extra byte" {
    const source = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"growing\"}}\n \n";
    const reserved = source.len - 2;
    var reader: std.Io.Reader = .fixed(source);
    var bounded = reader.limited(.limited(reserved + 1), &.{});
    try std.testing.expectError(error.ObservationInputByteBoundExceeded, parseSelectedRelations(
        std.testing.io,
        std.testing.allocator,
        "growing.jsonl",
        &bounded.interface,
        0,
        &.{.sessions},
        .{ .max_input_bytes = reserved, .as_of_ns = 0 },
    ));
    try std.testing.expectEqual(reserved + 1, reader.seek);
}

test "identity discovery obeys its per-file prefix limit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "session.jsonl",
        .data = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"discovery\"}}\n",
    });
    try std.testing.expectError(
        error.ObservationDiscoveryByteBoundExceeded,
        discoverSessionIdentity(
            std.testing.io,
            tmp.dir,
            std.testing.allocator,
            "session.jsonl",
            .{ .discovery_prefix_limit = 8 },
            null,
        ),
    );
    var identity = try discoverSessionIdentity(
        std.testing.io,
        tmp.dir,
        std.testing.allocator,
        "session.jsonl",
        .{ .max_input_bytes = 8 },
        null,
    );
    defer identity.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("discovery", identity.session_id.?);
}

test "identity discovery admits a first line within the parser's line limit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const header = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"fits\"}}\n";
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "session.jsonl",
        .data = header ++ "{\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\"}}\n" ++
            "{\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\"}}\n",
    });
    var identity = try discoverSessionIdentity(
        std.testing.io,
        tmp.dir,
        std.testing.allocator,
        "session.jsonl",
        .{ .discovery_prefix_limit = header.len - 1 },
        null,
    );
    defer identity.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("fits", identity.session_id.?);
    try std.testing.expectError(
        error.ObservationDiscoveryByteBoundExceeded,
        discoverSessionIdentity(
            std.testing.io,
            tmp.dir,
            std.testing.allocator,
            "session.jsonl",
            .{ .discovery_prefix_limit = header.len - 2 },
            null,
        ),
    );
}

test "a discovery read admits exactly the first lines the parser's line limit admits" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x5eed_11e5);
    const random = prng.random();
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(allocator);
    for (0..256) |_| {
        source.clearRetainingCapacity();
        const limit = 1 + random.uintLessThan(usize, 96);
        const length = (limit + random.uintLessThan(usize, 5)) -| 2;
        try source.appendNTimes(allocator, 'x', length);
        const terminated = random.boolean();
        if (terminated) try source.append(allocator, '\n');
        if (terminated and random.boolean()) try source.appendSlice(allocator, "{}\n");
        var reader = std.Io.Reader.fixed(source.items);
        const result = readDiscoveryPrefixAlloc(
            allocator,
            "test.jsonl",
            &reader,
            .{ .discovery_prefix_limit = limit },
        );
        if (length > limit) {
            try std.testing.expectError(error.ObservationDiscoveryByteBoundExceeded, result);
            continue;
        }
        var prefix = try result;
        defer prefix.deinit(allocator);
        try std.testing.expect(std.mem.startsWith(u8, prefix.bytes, source.items[0..length]));
        try std.testing.expectEqualSlices(u8, source.items, prefix.bytes);
    }
}

fn writeRepoSession(dir: std.Io.Dir, name: []const u8, cwd: []const u8) !void {
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(std.testing.allocator);
    try data.print(
        std.testing.allocator,
        "{{\"type\":\"session_meta\",\"payload\":{{\"id\":\"{s}\",\"cwd\":\"{s}\"}}}}\n",
        .{ name, cwd },
    );
    for (0..8) |_| try data.appendSlice(
        std.testing.allocator,
        "{\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":null}}\n",
    );
    try dir.writeFile(std.testing.io, .{ .sub_path = name, .data = data.items });
}

test "selection skips an oversized non-matching session before charging the corpus bound" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeRepoSession(tmp.dir, "other.jsonl", "/other");
    try writeRepoSession(tmp.dir, "inside.jsonl", "/repo/app");
    const options: Options = .{ .max_input_bytes = 64, .as_of_ns = 0 };
    const selection: SessionSelection = .{ .repo = "/repo" };
    const other_path = try tmp.dir.realPathFileAlloc(
        std.testing.io,
        "other.jsonl",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(other_path);
    const skipped = try parseRelationsFileSelected(
        std.testing.io,
        std.Io.Dir.cwd(),
        std.testing.allocator,
        &.{.sessions},
        other_path,
        options,
        selection,
    );
    try std.testing.expect(skipped.parsed == null);
    try std.testing.expect(skipped.file_opened);
    try std.testing.expect(skipped.discovery_bytes_read > 0);
    const inside_path = try tmp.dir.realPathFileAlloc(
        std.testing.io,
        "inside.jsonl",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(inside_path);
    try std.testing.expectError(
        error.ObservationInputByteBoundExceeded,
        parseRelationsFileSelected(
            std.testing.io,
            std.Io.Dir.cwd(),
            std.testing.allocator,
            &.{.sessions},
            inside_path,
            options,
            selection,
        ),
    );
    var admitted = try parseRelationsFileSelected(
        std.testing.io,
        std.Io.Dir.cwd(),
        std.testing.allocator,
        &.{.sessions},
        inside_path,
        .{ .as_of_ns = 0 },
        selection,
    );
    defer if (admitted.parsed) |*parsed| parsed.deinit(std.testing.allocator);
    const stat = try tmp.dir.statFile(std.testing.io, "inside.jsonl", .{});
    try std.testing.expectEqual(stat.size, admitted.parsed.?.metrics.bytes_read);
    try std.testing.expectEqual(@as(usize, 0), admitted.discovery_bytes_read);
}

fn discoverLineageIdentity(allocator: std.mem.Allocator, dir: std.Io.Dir) !void {
    var identity = try discoverSessionIdentity(
        std.testing.io,
        dir,
        allocator,
        "child.jsonl",
        .{},
        null,
    );
    identity.deinit(allocator);
}

test "identity discovery releases copies on every allocation failure" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "child.jsonl",
        .data = "{\"type\":\"session_meta\",\"payload\":" ++
            "{\"id\":\"child\",\"parent_thread_id\":\"parent\"}}\n",
    });
    try @import("test_support").checkAllAllocationFailures(
        std.testing.allocator,
        discoverLineageIdentity,
        .{tmp.dir},
    );
}

test "selection bounds encoded bytes fetched before and after the first decoded chunk" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = "session.jsonl.zst";
    const decoded = 64 * 1024;
    const encoded_limit = 2 * decoded + 1024 * 1024;
    const header = "\x28\xb5\x2f\xfd\x00\x40\x01\x00\x08";
    const record = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"selected\"}}\n";
    const bytes = try allocator.alloc(u8, encoded_limit + 1);
    defer allocator.free(bytes);
    for ([_]bool{ true, false }) |skip_first| {
        for ([_]usize{ encoded_limit, encoded_limit + 1 }) |size| {
            const frame_len = header.len + decoded;
            const frame = bytes[if (skip_first) size - frame_len else 0..][0..frame_len];
            const skip = bytes[if (skip_first) 0 else frame_len..][0 .. size - frame_len];
            @memset(bytes, ' ');
            @memcpy(frame[0..header.len], header);
            @memcpy(frame[header.len..][0..record.len], record);
            @memcpy(skip[0..4], "\x50\x2a\x4d\x18");
            std.mem.writeInt(u32, skip[4..8], @intCast(skip.len - 8), .little);
            try tmp.dir.writeFile(io, .{ .sub_path = path, .data = bytes[0..size] });
            for ([_][]const u8{ "other", "selected" }, 0..) |id, index| {
                const over = index == 1 and size > encoded_limit;
                var result = parseRelationsFileSelected(
                    io,
                    tmp.dir,
                    allocator,
                    &.{.sessions},
                    path,
                    .{ .max_input_bytes = decoded },
                    .{ .session_id = id },
                ) catch |err| {
                    if (over and err == error.CompressedSessionInputByteBoundExceeded) continue;
                    return err;
                };
                defer if (result.parsed) |*parsed| parsed.deinit(allocator);
                try std.testing.expect(!over);
                if (index == 0) {
                    try std.testing.expect(result.parsed == null);
                    try std.testing.expectEqual(decoded, result.discovery_bytes_read);
                } else {
                    try std.testing.expectEqual(decoded, result.parsed.?.metrics.bytes_read);
                }
            }
        }
    }
}

test "compressed discovery and execution count decoded bytes" {
    const source = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"compressed\"}}\n";
    const block: u24 = source.len * 8 + 1;
    const frame = "\x28\xb5\x2f\xfd" ++ [_]u8{ 0x20, source.len } ++
        [_]u8{ @truncate(block), @truncate(block >> 8), @truncate(block >> 16) } ++ source;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "session.jsonl.zst", .data = frame });
    var identity = try discoverSessionIdentity(
        std.testing.io,
        tmp.dir,
        std.testing.allocator,
        "session.jsonl.zst",
        .{ .max_input_bytes = source.len },
        null,
    );
    defer identity.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("compressed", identity.session_id.?);
    try std.testing.expectEqual(source.len, identity.bytes_read);
    try std.testing.expectEqual(frame.len, identity.file_size);
    var selected = try parseRelationsFileSelected(
        std.testing.io,
        tmp.dir,
        std.testing.allocator,
        &.{.sessions},
        "session.jsonl.zst",
        .{ .max_input_bytes = source.len },
        null,
    );
    defer selected.parsed.?.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("compressed", selected.parsed.?.trace.session.session_id.?);
    try std.testing.expectEqual(source.len, selected.parsed.?.metrics.bytes_read);
    try std.testing.expectError(error.ObservationInputByteBoundExceeded, parseRelationsFileSelected(
        std.testing.io,
        tmp.dir,
        std.testing.allocator,
        &.{.sessions},
        "session.jsonl.zst",
        .{ .max_input_bytes = source.len - 1 },
        null,
    ));
}

pub fn relationParseOptions(
    relations: []const physical.Relation,
    options: Options,
) trace_core.TraceParseOptions {
    var result = trace_core.TraceParseOptions{
        .ongoing_threshold_secs = options.ongoing_threshold_secs,
        .as_of_ns = options.as_of_ns,
        .sidecar_dir = options.sidecar_dir,
        .claude_discovery = options.claude_discovery,
        .antigravity_discovery = options.antigravity_discovery,
        .antigravity_summary_cache = options.antigravity_summary_cache,
        .antigravity_ancestor_opened = options.antigravity_ancestor_opened,
        .antigravity_edge_repo_filter = options.antigravity_edge_repo_filter,
        .antigravity_edge_repo_matcher = options.repo_matcher,
        .admission = options.admission,
        .max_input_bytes = options.max_input_bytes,
        .include_occurrences = false,
        .include_message_bodies = false,
        .include_tool_output_parts = false,
        .include_session_edges = false,
        .codex_tool_prefix = 0,
        .count_omitted_tools = false,
    };
    for (relations) |relation| {
        if (readsTools(relation)) result.codex_tool_prefix = null;
        if (relation == .turns) result.count_omitted_tools = options.demands(.turns, 19);
        const tool_parts = switch (relation) {
            .tool_results => options.demands(relation, 12),
            .tool_lifecycle => options.demands(relation, 20),
            else => false,
        };
        const tool_failures = switch (relation) {
            .tool_results => options.demands(relation, 16),
            .tool_lifecycle => options.demands(relation, 24),
            else => false,
        };
        result.include_raw = result.include_raw or
            (relation == .source_events and options.demands(relation, 8));
        result.include_occurrences = result.include_occurrences or
            relation == .source_events or
            relation == .messages or
            (relation == .tool_invocations and options.demands(relation, 12)) or
            (relation == .tool_results and options.demands(relation, 10)) or
            tool_parts or
            relation == .token_events or
            relation == .structured_documents or
            relation == .structured_values;
        result.include_token_events = result.include_token_events or
            relation == .token_events;
        result.include_tool_output_parts = result.include_tool_output_parts or tool_parts;
        result.inspect_tool_output_failures = result.inspect_tool_output_failures or
            tool_failures;
        result.include_message_bodies = result.include_message_bodies or
            (relation == .turns and
                (options.demands(relation, 9) or options.demands(relation, 10))) or
            relation == .messages;
        result.include_session_edges = result.include_session_edges or
            relation == .session_edges;
    }
    result.sparse_occurrences = for (relations) |relation| {
        if (readsEveryOccurrence(relation)) break false;
    } else true;
    result.include_occurrence_payloads = for (relations) |relation| {
        if ((relation == .source_events and options.demands(relation, 7)) or
            relation == .messages or
            relation == .structured_documents or
            relation == .structured_values) break true;
    } else false;
    return result;
}

test "relation parsing builds only what the declared scan fields read" {
    const relations = [_]physical.Relation{ .tool_lifecycle, .turns };
    const every = relationParseOptions(&relations, .{});
    try std.testing.expect(every.include_occurrences and every.include_tool_output_parts);
    try std.testing.expect(every.include_message_bodies);
    const narrow = relationParseOptions(&relations, .{ .scan_fields = &.{
        .{ .relation = .tool_lifecycle, .fields = &.{ 0, 11 } },
        .{ .relation = .turns, .fields = &.{20} },
    } });
    try std.testing.expect(!narrow.include_occurrences and !narrow.include_tool_output_parts);
    try std.testing.expect(!narrow.include_message_bodies);
    try std.testing.expect(!narrow.inspect_tool_output_failures);
    const failures = relationParseOptions(&relations, .{ .scan_fields = &.{
        .{ .relation = .tool_lifecycle, .fields = &.{24} },
    } });
    try std.testing.expect(!failures.include_tool_output_parts);
    try std.testing.expect(failures.inspect_tool_output_failures);
    const repeated = relationParseOptions(&relations, .{ .scan_fields = &.{
        .{ .relation = .tool_lifecycle, .fields = &.{0} },
        .{ .relation = .tool_lifecycle, .fields = &.{20} },
        .{ .relation = .turns, .fields = &.{9} },
    } });
    try std.testing.expect(repeated.include_occurrences and repeated.include_tool_output_parts);
    try std.testing.expect(repeated.include_message_bodies);
}

test "source event scans retain payloads only when a consumer needs them" {
    const raw = Options{ .scan_fields = &.{
        .{ .relation = .source_events, .fields = &.{ 0, 8 } },
    } };
    const narrow = relationParseOptions(&.{.source_events}, raw);
    try std.testing.expect(narrow.include_occurrences and !narrow.sparse_occurrences);
    try std.testing.expect(narrow.include_raw and !narrow.include_occurrence_payloads);
    const repeated = relationParseOptions(&.{.source_events}, .{ .scan_fields = &.{
        raw.scan_fields[0],
        .{ .relation = .source_events, .fields = &.{7} },
    } });
    try std.testing.expect(repeated.include_occurrence_payloads);
    const all = relationParseOptions(&.{.source_events}, .{});
    try std.testing.expect(all.include_occurrence_payloads);
    const mixed = relationParseOptions(&.{ .source_events, .structured_documents }, raw);
    try std.testing.expect(mixed.include_occurrence_payloads);
}

test "tool retention considers every physical consumer, including structured documents" {
    const turns = relationParseOptions(&.{ .turns, .messages }, .{});
    try std.testing.expectEqual(@as(?usize, 0), turns.codex_tool_prefix);
    try std.testing.expect(turns.count_omitted_tools);
    try std.testing.expect(!relationParseOptions(&.{.messages}, .{}).count_omitted_tools);
    try std.testing.expect(!traceParseOptions(.turns, &.{9}, .{}).count_omitted_tools);
    try std.testing.expect(traceParseOptions(.turns, &.{19}, .{}).count_omitted_tools);
    const repeated = relationParseOptions(&.{ .turns, .messages }, .{ .scan_fields = &.{
        .{ .relation = .turns, .fields = &.{9} },
        .{ .relation = .turns, .fields = &.{19} },
    } });
    try std.testing.expect(repeated.count_omitted_tools);
    for ([_]physical.Relation{
        .tool_invocations,
        .tool_lifecycle,
        .tool_results,
        .structured_documents,
        .structured_values,
    }) |relation| {
        const mixed = relationParseOptions(&.{ .turns, relation, .messages }, .{});
        try std.testing.expect(mixed.codex_tool_prefix == null);
        try std.testing.expect(traceParseOptions(relation, &.{}, .{}).codex_tool_prefix == null);
    }
}

test "token event parsing omits unused occurrence payload copies" {
    const token_options = relationParseOptions(&.{.token_events}, .{});
    try std.testing.expect(token_options.include_occurrences);
    try std.testing.expect(!token_options.include_occurrence_payloads);
    const message_options = relationParseOptions(&.{.messages}, .{});
    try std.testing.expect(message_options.include_occurrence_payloads);
}

test "token rows expose the same source positions across sparse and complete scans" {
    const source =
        \\{"type":"session_meta","payload":{"id":"s"}}
        \\
        \\{"type":"response_item","payload":{"type":"function_call","call_id":"c"}}
        \\{"type":"response_item","payload":{"type":"function_call_output","call_id":"c","output":"ok"}}
        \\{"type":"event_msg","ordinal":73,"payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":7,"input_tokens":4,"output_tokens":3}}}}
        \\{"type":"response_item","payload":{"type":"reasoning"}}
        \\{"type":"event_msg","payload":{"type":"item_completed"}}
        \\{"type":"token_usage_record","ordinal":93,"payload":{"thread_id":"s","response_id":"r","usage":{"input_tokens":21,"cached_input_tokens":0,"output_tokens":2,"reasoning_output_tokens":0,"total_tokens":23}}}
    ;
    const alloc = std.testing.allocator;
    const fields = [_]u16{ 8, 23, 24, 28 };
    var ids: [2][71]u8 = undefined;
    for ([_]trace_core.TraceParseOptions{
        relationParseOptions(&.{ .source_events, .token_events }, .{}),
        relationParseOptions(&.{.token_events}, .{}),
        traceParseOptions(.token_events, &fields, .{}),
    }, 0..) |options, scan| {
        var trace = try trace_core.parseSessionTraceBytes(
            std.testing.io,
            alloc,
            "s.jsonl",
            source,
            0,
            options,
        );
        defer trace.deinit(alloc);
        try std.testing.expectEqual(2, trace.token_events.items.len);
        for (trace.token_events.items, 0..) |event, i| {
            const occurrence = &trace.occurrences.items[event.occurrence_index];
            var row: [fields.len]execution.Value = undefined;
            try fillTokenEvent(&row, &fields, trace.session, occurrence, event);
            if (scan == 0) ids[i] = occurrence.source_event_id;
            try std.testing.expectEqualStrings(&ids[i], row[0].string);
            try std.testing.expectEqual(if (i == 0) @as(i64, 5) else 8, row[1].integer);
            try std.testing.expectEqual(if (i == 0) @as(i64, 3) else 6, row[2].integer);
            try std.testing.expectEqual(if (i == 0) @as(i64, 73) else 93, row[3].integer);
        }
    }
}

fn readDiscoveryPrefixAlloc(
    allocator: std.mem.Allocator,
    path: []const u8,
    source: *std.Io.Reader,
    options: Options,
) !trace_core.DiscoveryPrefix {
    const limit = options.discovery_prefix_limit;
    const read = trace_core.readSessionDiscoveryPrefixAlloc;
    return read(allocator, path, source, limit) catch |err| switch (err) {
        error.LineTooLong => error.ObservationDiscoveryByteBoundExceeded,
        else => err,
    };
}

const openTraceFile = trace_core.antigravity_discovery.openTranscriptFile;

fn skippedSelection(file_opened: bool, bytes_read: usize) SelectedParse {
    return .{
        .parsed = null,
        .discovery_bytes_read = bytes_read,
        .file_opened = file_opened,
    };
}

fn parseSelectedReader(
    io: std.Io,
    allocator: std.mem.Allocator,
    fields: []const u16,
    relation: physical.Relation,
    path: []const u8,
    source_mtime_ns: i128,
    reader: *std.Io.Reader,
    options: Options,
) !ParsedTrace {
    var metrics = trace_core.StreamMetrics{};
    const parse_options = traceParseOptions(relation, fields, options);
    var line_hasher = BackgroundSha256.init(io, allocator);
    defer line_hasher.deinit();
    var trace = (if (relation == .sessions)
        trace_core.parseSessionSummaryTraceReaderWithVisitorMetrics(
            io,
            allocator,
            path,
            reader,
            source_mtime_ns,
            parse_options,
            &line_hasher,
            CorpusHasher.visitLine,
            &metrics,
        )
    else
        trace_core.parseSessionTraceReaderWithVisitorMetrics(
            io,
            allocator,
            path,
            reader,
            source_mtime_ns,
            parse_options,
            &line_hasher,
            CorpusHasher.visitLine,
            &metrics,
        )) catch |err| return switch (err) {
        error.SessionInputByteBoundExceeded => error.ObservationInputByteBoundExceeded,
        else => err,
    };
    errdefer trace.deinit(allocator);
    if (metrics.bytes_read > options.max_input_bytes) {
        return error.ObservationInputByteBoundExceeded;
    }
    var corpus_hasher = CorpusHasher{ .hasher = line_hasher.finish() };
    corpus_hasher.addDiscovery(&trace);
    metrics.bytes_read +|= trace.claude_discovery_bytes +| trace.antigravity_discovery_bytes;
    if (metrics.bytes_read > options.max_input_bytes) {
        return error.ObservationInputByteBoundExceeded;
    }
    return buildParsedTrace(trace, metrics, &corpus_hasher, source_mtime_ns);
}

const Preselection = struct {
    rejected_limitations: AntigravityLimitations = .{},
    passes: bool = true,
    bytes_read: usize = 0,
    discovery: ?trace_core.claude_parser.Discovery = null,
    antigravity_discovery: ?trace_core.antigravity_parser.Discovery = null,
    discovery_bytes: usize = 0,
    cached_discovery_bytes: usize = 0,
    deferred_antigravity_repo: bool = false,

    fn bodyOptions(self: *const Preselection, options: Options, filter: ?SessionSelection) Options {
        var body = options;
        if (body.claude_discovery == null) {
            if (self.discovery) |*facts| body.claude_discovery = facts;
        }
        if (self.antigravity_discovery) |*facts| body.antigravity_discovery = facts;
        if (self.deferred_antigravity_repo) {
            body.antigravity_edge_repo_filter = filter.?.repo;
            body.repo_matcher = filter.?.repo_matcher;
            body.max_input_bytes = options.repo_probe_max_input_bytes orelse
                options.max_input_bytes;
        }
        return body;
    }

    fn deinit(self: *Preselection, allocator: std.mem.Allocator) void {
        if (self.discovery) |*facts| facts.deinit(allocator);
        if (self.antigravity_discovery) |*facts| facts.deinit(allocator);
    }
};

fn canonicalPathPassesSessionSelection(
    path: []const u8,
    selection: SessionSelection,
) bool {
    const name = std.fs.path.basename(path);
    const basename = if (std.mem.endsWith(u8, name, ".jsonl.zst"))
        name[0 .. name.len - ".zst".len]
    else
        name;
    if (!std.mem.startsWith(u8, basename, "rollout-") or
        !std.mem.endsWith(u8, basename, ".jsonl"))
    {
        return true;
    }
    if (selection.excludesCanonicalRollout(basename)) return false;
    if (selection.session_id) |wanted| {
        if (canonicalSessionFilenameSuffix(wanted)) |suffix| {
            return std.mem.endsWith(u8, basename, &suffix);
        }
    }
    if (selection.exclude_session_id) |excluded| {
        if (canonicalSessionFilenameSuffix(excluded)) |suffix| {
            if (std.mem.endsWith(u8, basename, &suffix)) return false;
        }
    }
    return true;
}

fn canonicalSessionFilenameSuffix(session_id: []const u8) ?[42]u8 {
    if (!canonicalSessionId(session_id)) return null;
    var suffix: [42]u8 = undefined;
    @memcpy(suffix[0..36], session_id);
    @memcpy(suffix[36..], ".jsonl");
    return suffix;
}

const canonicalSessionId = trace_core.claude_parser.isUuid;

test "canonical rollout paths preselect exact and excluded sessions" {
    const wanted = "019f9cf9-37b3-7692-9bd6-f479dc16e385";
    const other = "019fa6a7-2fe4-7d32-beba-280ecf4e9ff6";
    const wanted_path =
        "/sessions/rollout-2026-07-25T22-50-06-" ++ wanted ++ ".jsonl";
    const other_path =
        "/sessions/rollout-2026-07-27T19-56-42-" ++ other ++ ".jsonl";
    try std.testing.expect(canonicalPathPassesSessionSelection(
        wanted_path,
        .{ .session_id = wanted },
    ));
    try std.testing.expect(!canonicalPathPassesSessionSelection(
        other_path,
        .{ .session_id = wanted },
    ));
    try std.testing.expect(!canonicalPathPassesSessionSelection(
        wanted_path,
        .{ .exclude_session_id = wanted },
    ));
    try std.testing.expect(canonicalPathPassesSessionSelection(
        "renamed.jsonl",
        .{ .session_id = wanted },
    ));
    try std.testing.expect(canonicalPathPassesSessionSelection(
        wanted_path ++ ".zst",
        .{ .session_id = wanted },
    ));
    try std.testing.expect(!canonicalPathPassesSessionSelection(
        other_path ++ ".zst",
        .{ .session_id = wanted },
    ));
    try std.testing.expect(!canonicalPathPassesSessionSelection(
        wanted_path ++ ".zst",
        .{ .exclude_session_id = wanted },
    ));
}

test "an exact session id cannot reopen the excluded current rollout" {
    const current = "019f9cf9-37b3-7692-9bd6-f479dc16e385";
    const path = "rollout-2026-07-25T22-50-06-" ++ current ++ ".jsonl";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ path, path ++ ".zst" }) |name| {
        const skipped = try parseRelationsFileSelected(
            std.testing.io,
            tmp.dir,
            std.testing.allocator,
            &.{.sessions},
            name,
            .{},
            .{
                .session_id = current,
                .exclude_current = true,
                .current_ids = .{ current, null, null, null },
            },
        );
        try std.testing.expect(!skipped.file_opened);
        try std.testing.expectEqual(0, skipped.discovery_bytes_read);
        try std.testing.expect(skipped.parsed == null);
    }
}

test "current-session exclusion rejects the current path, rollout name, and session id" {
    const current = "019f9cf9-37b3-7692-9bd6-f479dc16e385";
    const rollout = "/sessions/rollout-2026-07-25T22-50-06-" ++ current ++ ".jsonl";
    var empty_path = [_]u8{};
    var session_id = current.*;
    const summary: trace_core.CanonicalSessionTrace = .{
        .session = .{ .path = &empty_path, .session_id = &session_id },
    };
    var selection = SessionSelection{ .current_path = "/pi/current.jsonl" };
    selection.current_ids[1] = current;
    const io = std.testing.io;
    try std.testing.expect(!try selection.excludesPath(io, .cwd(), "/pi/current.jsonl"));
    try std.testing.expect(canonicalPathPassesSessionSelection(rollout, selection));
    try std.testing.expect(summaryPasses(summary, selection));
    try std.testing.expect(!requiresSummaryPreselection(selection));

    selection.exclude_current = true;
    try std.testing.expect(try selection.excludesPath(io, .cwd(), "/pi/current.jsonl"));
    try std.testing.expect(!try selection.excludesPath(io, .cwd(), "/pi/other.jsonl"));
    try std.testing.expect(!canonicalPathPassesSessionSelection(rollout, selection));
    try std.testing.expect(canonicalPathPassesSessionSelection("renamed.jsonl", selection));
    try std.testing.expect(!summaryPasses(summary, selection));
    try std.testing.expect(!selection.excludesSessionId("other"));
    try std.testing.expect(!selection.excludesSessionId(null));
    try std.testing.expect(requiresSummaryPreselection(selection));
}

fn requiresSummaryPreselection(selection: SessionSelection) bool {
    return selection.session_id != null or
        selection.exclude_session_id != null or
        selection.excludesSomeSessionId() or
        selection.repo != null or
        selection.roots_only or
        selection.filter_time;
}

fn parseDiscoveryLine(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    prefix: trace_core.DiscoveryPrefix,
    stat: std.Io.File.Stat,
    options: Options,
) !trace_core.CanonicalSessionTrace {
    var reader = std.Io.Reader.fixed(prefix.parsed());
    return trace_core.parseSessionSummaryTraceReader(
        io,
        allocator,
        path,
        &reader,
        stat.mtime.nanoseconds,
        .{
            .ongoing_threshold_secs = options.ongoing_threshold_secs,
            .as_of_ns = options.as_of_ns,
            .sidecar_dir = options.sidecar_dir,
            .admission = options.admission,
            .claude_discovery = options.claude_discovery,
            .antigravity_discovery = options.antigravity_discovery,
            .antigravity_summary_cache = options.antigravity_summary_cache,
            .antigravity_ancestor_opened = options.antigravity_ancestor_opened,
            .max_input_bytes = options.discovery_prefix_limit,
            .include_session_edges = false,
            .discovery_prefix = true,
            .discovery_prefix_exhausted = prefix.prefix_exhausted,
            .discovery_object_free_eof = prefix.object_free_eof,
        },
    ) catch |err| return switch (err) {
        error.SessionInputByteBoundExceeded => error.ObservationDiscoveryByteBoundExceeded,
        else => err,
    };
}

fn preselectSession(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    stat: std.Io.File.Stat,
    options: Options,
    selection: SessionSelection,
    discovery: trace_core.DiscoveryPrefix,
) !Preselection {
    var summary = try parseDiscoveryLine(
        io,
        allocator,
        path,
        discovery,
        stat,
        options,
    );
    defer summary.deinit(allocator);
    const disc_bytes = summary.claude_discovery_bytes +| summary.antigravity_discovery_bytes;
    const read_bytes = discovery.bytes.len +| disc_bytes;
    if (!summaryPasses(summary, selection)) return .{
        .passes = false,
        .bytes_read = read_bytes,
        .rejected_limitations = summary.antigravity_limitations,
    };
    const cached = if (summary.antigravity_discovery) |facts|
        facts.totalBytes() - summary.antigravity_discovery_bytes
    else
        0;
    var out = Preselection{
        .bytes_read = discovery.bytes.len,
        .discovery_bytes = disc_bytes +| cached,
        .cached_discovery_bytes = cached,
        .deferred_antigravity_repo = selection.repo != null and
            summary.source == .antigravity and
            summary.session.cwd == null,
    };
    errdefer out.deinit(allocator);
    if (summary.claude_discovery) |facts| out.discovery = try facts.clone(allocator);
    if (summary.antigravity_discovery) |facts| {
        out.antigravity_discovery = try facts.clone(allocator);
    }
    return out;
}

fn summaryPasses(summary: trace_core.CanonicalSessionTrace, selection: SessionSelection) bool {
    if (selection.session_id) |wanted| {
        if (!summary.matchesSessionId(wanted, selection.antigravity_only)) {
            return false;
        }
    }
    if (selection.exclude_session_id) |excluded| {
        if (summary.session.session_id) |actual| {
            if (std.mem.eql(u8, excluded, actual)) {
                return false;
            }
        }
    }
    if (selection.excludesSessionId(summary.session.session_id)) return false;
    if (selection.roots_only) {
        if (summary.session.is_external_worker or
            summary.session.parent_session_id != null or
            summary.session.control_parent_session_id != null)
        {
            return false;
        }
    }
    if (selection.repo) |repo| {
        if (summary.session.cwd != null or summary.session.workspace_paths.items.len > 0) {
            if (!sessionMatchesRepo(summary.session, repo, selection.repo_matcher)) {
                return false;
            }
        }
    }
    if (selection.filter_time) {
        const timestamp =
            summary.session.start_time orelse summary.session.end_time;
        if (timestamp) |actual| {
            const actual_ms = seq_time.parseIsoTimestampMillis(actual);
            if ((selection.since_ms != null and
                (actual_ms == null or actual_ms.? < selection.since_ms.?)) or
                (selection.until_ms != null and
                    (actual_ms == null or
                        actual_ms.? > selection.until_ms.?)))
            {
                return false;
            }
        }
    }
    return true;
}

test "exact session selection rejects unidentified traces" {
    var empty_path = [_]u8{};
    var other_id = "session-other".*;
    var wanted_id = "session-wanted".*;
    const empty_trace: trace_core.CanonicalSessionTrace = .{ .session = .{ .path = &empty_path } };
    try std.testing.expect(!summaryPasses(empty_trace, .{ .session_id = "session-wanted" }));
    const other_trace: trace_core.CanonicalSessionTrace = .{
        .session = .{ .path = &empty_path, .session_id = &other_id },
    };
    try std.testing.expect(!summaryPasses(other_trace, .{ .session_id = "session-wanted" }));
    const wanted_trace: trace_core.CanonicalSessionTrace = .{
        .session = .{ .path = &empty_path, .session_id = &wanted_id },
        .source = .codex,
    };
    try std.testing.expect(summaryPasses(wanted_trace, .{ .session_id = "session-wanted" }));
    try std.testing.expect(!summaryPasses(wanted_trace, .{
        .session_id = "session-wanted",
        .antigravity_only = true,
    }));
    const unparsed_agy: trace_core.CanonicalSessionTrace = .{
        .session = .{ .path = &empty_path, .session_id = &wanted_id },
        .source = .antigravity,
        .source_unparsed = true,
    };
    try std.testing.expect(!summaryPasses(unparsed_agy, .{ .session_id = "session-wanted" }));
}

const PrefixReader = struct {
    prefix: []const u8,
    prefix_pos: usize = 0,
    remaining: *std.Io.Reader,
    interface: std.Io.Reader,

    fn init(prefix: []const u8, remaining: *std.Io.Reader) PrefixReader {
        return .{
            .prefix = prefix,
            .remaining = remaining,
            .interface = .{
                .vtable = &.{ .stream = stream },
                .buffer = &.{},
                .seek = 0,
                .end = 0,
            },
        };
    }

    fn stream(
        reader: *std.Io.Reader,
        writer: *std.Io.Writer,
        limit: std.Io.Limit,
    ) std.Io.Reader.StreamError!usize {
        const self: *PrefixReader = @fieldParentPtr("interface", reader);
        var written: usize = 0;
        if (self.prefix_pos < self.prefix.len) {
            const available = self.prefix[self.prefix_pos..];
            const selected = limit.sliceConst(available);
            const count = try writer.write(selected);
            self.prefix_pos += count;
            written += count;
            if (count < selected.len or
                written == @backingInt(limit))
            {
                return written;
            }
        }
        const remaining_limit = limit.subtract(written) orelse unreachable;
        const count = self.remaining.stream(
            writer,
            remaining_limit,
        ) catch |err| switch (err) {
            error.EndOfStream => if (written == 0)
                return error.EndOfStream
            else
                return written,
            else => return err,
        };
        return written + count;
    }
};

pub const RepoMatchResolution = struct {
    repo_matches: bool,
    bytes_read: usize,
    source: trace_core.TraceSource,
    is_external_worker: bool,
    cwd_missing: bool,
    antigravity_seed_digest: ?[71]u8,
};

pub fn resolveSessionRepoMatch(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    path: []const u8,
    options: Options,
    repo: []const u8,
    identity: *const SessionIdentity,
) !RepoMatchResolution {
    const selected = try parseAdmittedFile(io, dir, allocator, path, options, null, ProgramParser{
        .fields = &.{},
        .relation = .sessions,
    });
    var parsed = selected.parsed orelse unreachable;
    defer parsed.deinit(allocator);
    try identity.validateReopened(&parsed.trace);
    const session = parsed.trace.session;
    const matches = sessionMatchesRepo(session, repo, options.repo_matcher);
    var digest: ?[71]u8 = null;
    if (matches) {
        if (identity.antigravity_seed_digest) |*prefix| {
            var seed = CorpusHasher{};
            seed.hasher.update("\x00antigravity-repo-seed\x00");
            seed.hasher.update(prefix);
            seed.hasher.update(&parsed.corpus_digest);
            digest = seed.digest();
        }
    }
    return .{
        .repo_matches = matches,
        .antigravity_seed_digest = digest,
        .bytes_read = parsed.metrics.bytes_read - selected.cached_discovery_bytes,
        .source = parsed.trace.source,
        .is_external_worker = session.is_external_worker,
        .cwd_missing = session.cwd == null,
    };
}

pub fn sessionMatchesRepo(
    session: trace_core.SessionRecord,
    repo: []const u8,
    matcher: ?*const trace_core.git_repo.RepoMatcher,
) bool {
    return trace_core.git_repo.sessionMatchesRepo(session, repo, matcher);
}

pub fn observeFile(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    program: *const execution.Program,
    path: []const u8,
    options: Options,
    output: []execution.Value,
) !Observation {
    const relation = switch (program.source) {
        .physical => |value| value,
        .external => return error.ObservationRequiresExternalInput,
    };
    var parsed = try parseFile(io, dir, allocator, program, path, options);
    errdefer parsed.deinit(allocator);
    var structured_index = structured.Index{};
    errdefer structured_index.deinit(allocator);
    const observation_result = switch (relation) {
        .structured_documents, .structured_values => structured_result: {
            structured_index = try structured.build(
                allocator,
                &parsed.trace,
                relation == .structured_values,
                options.structured_limits,
            );
            break :structured_result try structured.observe(
                allocator,
                program,
                &structured_index,
                output,
            );
        },
        else => try observeTrace(allocator, program, &parsed.trace, output),
    };

    return .{
        .trace = parsed.trace,
        .structured_index = structured_index,
        .result = observation_result,
        .metrics = parsed.metrics,
        .corpus_digest = parsed.corpus_digest,
    };
}

pub fn observeTrace(
    allocator: std.mem.Allocator,
    program: *const execution.Program,
    trace: *const trace_core.CanonicalSessionTrace,
    output: []execution.Value,
) !execution.Result {
    var runner = try execution.Runner.initAlloc(
        allocator,
        program,
        output,
    );
    defer runner.deinit();
    _ = try feedTrace(&runner, program, trace);
    return runner.finish();
}

/// Feeds one immutable canonical trace into a caller-owned compiled runner.
/// This lets directory-level native queries preserve one physical pass per
/// file while applying global blocking operators exactly once.
pub fn feedTrace(
    runner: *execution.Runner,
    program: *const execution.Program,
    trace: *const trace_core.CanonicalSessionTrace,
) !execution.Feed {
    return feedTraceSelected(runner, program, trace, .{});
}

pub fn feedTraceSelected(
    runner: *execution.Runner,
    program: *const execution.Program,
    trace: *const trace_core.CanonicalSessionTrace,
    selection: RowSelection,
) !execution.Feed {
    const relation = switch (program.source) {
        .physical => |value| value,
        .external => return error.ObservationRequiresExternalInput,
    };
    var row_storage: [256]execution.Value = undefined;
    var context = FeedContext{
        .runner = runner,
        .program = program,
        .trace = trace,
        .row = row_storage[0..program.source_width],
        .selection = selection,
    };
    return switch (relation) {
        .sessions, .source_events, .turns, .messages => context.feedPrimary(relation),
        .tool_invocations,
        .tool_results,
        .tool_lifecycle,
        .session_edges,
        => context.feedTools(relation),
        .token_events => context.feedTokenEvents(),
        .structured_documents,
        .structured_values,
        => error.UnsupportedTracePhysicalRelation,
    };
}

const FeedContext = struct {
    runner: *execution.Runner,
    program: *const execution.Program,
    trace: *const trace_core.CanonicalSessionTrace,
    row: []execution.Value,
    selection: RowSelection,

    fn feed(self: *FeedContext) !bool {
        return try self.runner.feed(self.row) == .stop;
    }

    fn result(self: FeedContext) execution.Feed {
        return if (self.runner.stopped) .stop else .continue_scanning;
    }

    fn feedPrimary(
        self: *FeedContext,
        relation: physical.Relation,
    ) !execution.Feed {
        const fields = self.program.source_field_indices;
        switch (relation) {
            .sessions => {
                const timestamp = self.trace.session.start_time orelse
                    self.trace.session.end_time;
                if (!timestampPassesSelection(
                    timestamp,
                    self.selection,
                )) return self.result();
                try fillSession(
                    self.row,
                    fields,
                    self.trace.session,
                    adapterIdForSource(self.trace.source),
                );
                _ = try self.feed();
            },
            .source_events => for (self.trace.occurrences.items) |*occurrence| {
                if (!timestampPassesSelection(
                    occurrence.timestamp,
                    self.selection,
                )) continue;
                try fillSourceEvent(
                    self.row,
                    fields,
                    self.trace.session,
                    occurrence,
                );
                if (try self.feed()) break;
            },
            .turns => for (self.trace.turns.items) |turn| {
                if (!turnPassesSelection(turn, self.selection)) continue;
                try fillTurn(self.row, fields, turn, adapterIdForSource(self.trace.source));
                if (try self.feed()) break;
            },
            .messages => for (self.trace.occurrences.items) |*occurrence| {
                if (!timestampPassesSelection(
                    occurrence.timestamp,
                    self.selection,
                )) continue;
                if (!occurrence.message_visible or
                    occurrence.role == null or
                    occurrence.text == null)
                {
                    continue;
                }
                try fillMessage(
                    self.row,
                    fields,
                    self.trace.session,
                    occurrence,
                    adapterIdForSource(self.trace.source),
                );
                if (try self.feed()) break;
            },
            else => unreachable,
        }
        return self.result();
    }

    fn feedTools(
        self: *FeedContext,
        relation: physical.Relation,
    ) !execution.Feed {
        const fields = self.program.source_field_indices;
        const adapter = adapterIdForSource(self.trace.source);
        switch (relation) {
            .tool_invocations => for (self.trace.tools.items) |tool| {
                if (tool.declared_line == null) continue;
                if (!timestampPassesSelection(
                    tool.started_at,
                    self.selection,
                )) continue;
                const occurrence = if (containsField(
                    fields,
                    12,
                ))
                    occurrenceAtLine(self.trace, tool.declared_line.?)
                else
                    null;
                try fillToolInvocation(self.row, fields, tool, occurrence);
                if (try self.feed()) break;
            },
            .tool_results => for (self.trace.tools.items) |tool| {
                if (tool.finalized_line == null) continue;
                if (!timestampPassesSelection(
                    tool.completed_at,
                    self.selection,
                )) continue;
                const occurrence = if (containsField(
                    fields,
                    10,
                ))
                    occurrenceAtLine(self.trace, tool.finalized_line.?)
                else
                    null;
                try fillToolResult(self.row, fields, tool, occurrence, adapter);
                if (try self.feed()) break;
            },
            .tool_lifecycle => for (self.trace.tools.items) |tool| {
                if (!timestampPassesSelection(
                    tool.started_at orelse tool.completed_at,
                    self.selection,
                )) continue;
                try fillToolLifecycle(self.row, fields, tool, adapter);
                if (try self.feed()) break;
            },
            .session_edges => for (self.trace.graph_edges.items) |edge| {
                if (!timestampPassesSelection(
                    edge.spawned_at,
                    self.selection,
                )) continue;
                try fillSessionEdge(self.row, fields, edge);
                if (try self.feed()) break;
            },
            else => unreachable,
        }
        return self.result();
    }

    fn feedTokenEvents(self: *FeedContext) !execution.Feed {
        for (self.trace.token_events.items) |event| {
            if (event.occurrence_index >= self.trace.occurrences.items.len) {
                return error.TokenEventOccurrenceMissing;
            }
            const occurrence =
                &self.trace.occurrences.items[event.occurrence_index];
            if (!timestampPassesSelection(
                occurrence.timestamp,
                self.selection,
            )) continue;
            try fillTokenEvent(
                self.row,
                self.program.source_field_indices,
                self.trace.session,
                occurrence,
                event,
            );
            if (try self.feed()) break;
        }
        return self.result();
    }
};

/// Streams one canonical physical relation as JSON objects without routing
/// through a dynamic row map. `first` is caller-owned so multiple immutable
/// session files can share one output array.
pub fn writeRelationRowsJson(
    writer: *std.Io.Writer,
    trace: *const trace_core.CanonicalSessionTrace,
    relation: physical.Relation,
    first: *bool,
) !usize {
    return writeRelationRowsJsonSelected(
        writer,
        trace,
        relation,
        first,
        .{},
    );
}

pub const RowSelection = struct {
    since_ms: ?i64 = null,
    until_ms: ?i64 = null,
    status: ?[]const u8 = null,
    contains: ?[]const u8 = null,
    remaining: ?*usize = null,
    tail_limit: ?usize = null,
};

pub fn writeRelationRowsJsonSelected(
    writer: *std.Io.Writer,
    trace: *const trace_core.CanonicalSessionTrace,
    relation: physical.Relation,
    first: *bool,
    selection: RowSelection,
) !usize {
    if (relation == .structured_documents or
        relation == .structured_values)
    {
        return error.StructuredRelationRequiresIndex;
    }

    const fields = relation.fields();
    var indices: [256]u16 = undefined;
    if (fields.len > indices.len) return error.PhysicalRelationTooWide;
    for (fields, 0..) |_, index| indices[index] = @intCast(index);
    var values: [256]execution.Value = undefined;
    var context = WriteContext{
        .writer = writer,
        .trace = trace,
        .fields = fields,
        .indices = indices[0..fields.len],
        .values = values[0..fields.len],
        .first = first,
        .selection = selection,
    };
    switch (relation) {
        .sessions, .source_events, .turns, .messages => {
            try context.writePrimary(relation);
        },
        .tool_invocations,
        .tool_results,
        .tool_lifecycle,
        .session_edges,
        => try context.writeTools(relation),
        .token_events => try context.writeTokenEvents(),
        .structured_documents, .structured_values => unreachable,
    }
    return context.count;
}

pub fn appendRelationRowsAlloc(
    value_allocator: std.mem.Allocator,
    retained_allocator: std.mem.Allocator,
    interner: *ValueInterner,
    output: *std.ArrayList(execution.Value),
    trace: *const trace_core.CanonicalSessionTrace,
    relation: physical.Relation,
    indices: []const u16,
    selection: RowSelection,
) !usize {
    if (relation == .structured_documents or relation == .structured_values) {
        return error.StructuredRelationRequiresIndex;
    }
    var row_storage: [256]execution.Value = undefined;
    if (indices.len == 0 or indices.len > row_storage.len) {
        return error.PhysicalRelationTooWide;
    }
    var context = CollectContext{
        .value_allocator = value_allocator,
        .retained_allocator = retained_allocator,
        .interner = interner,
        .output = output,
        .trace = trace,
        .indices = indices,
        .values = row_storage[0..indices.len],
        .selection = selection,
    };
    switch (relation) {
        .sessions, .source_events, .turns, .messages => {
            try context.collectPrimary(relation);
        },
        .tool_invocations,
        .tool_results,
        .tool_lifecycle,
        .session_edges,
        => try context.collectTools(relation),
        .token_events => try context.collectTokenEvents(),
        .structured_documents, .structured_values => unreachable,
    }
    return context.count;
}

const CollectContext = struct {
    value_allocator: std.mem.Allocator,
    retained_allocator: std.mem.Allocator,
    interner: *ValueInterner,
    output: *std.ArrayList(execution.Value),
    trace: *const trace_core.CanonicalSessionTrace,
    indices: []const u16,
    values: []execution.Value,
    selection: RowSelection,
    count: usize = 0,

    fn collect(self: *CollectContext) !void {
        for (self.values) |value| {
            try self.output.append(self.value_allocator, try cloneValue(
                self.interner,
                self.value_allocator,
                self.retained_allocator,
                value,
            ));
        }
        self.count += 1;
    }

    fn collectPrimary(
        self: *CollectContext,
        relation: physical.Relation,
    ) !void {
        switch (relation) {
            .sessions => {
                const timestamp = self.trace.session.start_time orelse
                    self.trace.session.end_time;
                if (!timestampPassesSelection(timestamp, self.selection)) return;
                try fillSession(
                    self.values,
                    self.indices,
                    self.trace.session,
                    adapterIdForSource(self.trace.source),
                );
                try self.collect();
            },
            .source_events => for (self.trace.occurrences.items) |*occurrence| {
                if (!timestampPassesSelection(occurrence.timestamp, self.selection)) continue;
                try fillSourceEvent(
                    self.values,
                    self.indices,
                    self.trace.session,
                    occurrence,
                );
                try self.collect();
            },
            .turns => for (self.trace.turns.items) |turn| {
                if (!turnPassesSelection(turn, self.selection)) continue;
                try fillTurn(
                    self.values,
                    self.indices,
                    turn,
                    adapterIdForSource(self.trace.source),
                );
                try self.collect();
            },
            .messages => for (self.trace.occurrences.items) |*occurrence| {
                if (!timestampPassesSelection(occurrence.timestamp, self.selection)) continue;
                if (!occurrence.message_visible or occurrence.role == null or
                    occurrence.text == null) continue;
                try fillMessage(
                    self.values,
                    self.indices,
                    self.trace.session,
                    occurrence,
                    adapterIdForSource(self.trace.source),
                );
                try self.collect();
            },
            else => unreachable,
        }
    }

    fn collectTools(
        self: *CollectContext,
        relation: physical.Relation,
    ) !void {
        switch (relation) {
            .tool_invocations => for (self.trace.tools.items) |tool| {
                if (tool.declared_line == null or
                    !timestampPassesSelection(tool.started_at, self.selection)) continue;
                try fillToolInvocation(
                    self.values,
                    self.indices,
                    tool,
                    occurrenceAtLine(self.trace, tool.declared_line.?),
                );
                try self.collect();
            },
            .tool_results => for (self.trace.tools.items) |tool| {
                if (tool.finalized_line == null or
                    !timestampPassesSelection(tool.completed_at, self.selection)) continue;
                try fillToolResult(
                    self.values,
                    self.indices,
                    tool,
                    occurrenceAtLine(self.trace, tool.finalized_line.?),
                    adapterIdForSource(self.trace.source),
                );
                try self.collect();
            },
            .tool_lifecycle => for (self.trace.tools.items) |tool| {
                if (!timestampPassesSelection(
                    tool.started_at orelse tool.completed_at,
                    self.selection,
                )) continue;
                try fillToolLifecycle(
                    self.values,
                    self.indices,
                    tool,
                    adapterIdForSource(self.trace.source),
                );
                try self.collect();
            },
            .session_edges => for (self.trace.graph_edges.items) |edge| {
                if (!timestampPassesSelection(edge.spawned_at, self.selection)) continue;
                try fillSessionEdge(self.values, self.indices, edge);
                try self.collect();
            },
            else => unreachable,
        }
    }

    fn collectTokenEvents(self: *CollectContext) !void {
        for (self.trace.token_events.items) |event| {
            if (event.occurrence_index >= self.trace.occurrences.items.len) {
                return error.TokenEventOccurrenceMissing;
            }
            const occurrence = &self.trace.occurrences.items[event.occurrence_index];
            if (!timestampPassesSelection(occurrence.timestamp, self.selection)) continue;
            try fillTokenEvent(
                self.values,
                self.indices,
                self.trace.session,
                occurrence,
                event,
            );
            try self.collect();
        }
    }
};

fn cloneValue(
    interner: *ValueInterner,
    map_allocator: std.mem.Allocator,
    retained_allocator: std.mem.Allocator,
    value: execution.Value,
) !execution.Value {
    return switch (value) {
        .string => |text| .{ .string = try interner.intern(
            map_allocator,
            retained_allocator,
            text,
        ) },
        .json => |text| .{ .json = try interner.intern(map_allocator, retained_allocator, text) },
        else => value,
    };
}

pub const ValueInterner = struct {
    values: std.StringHashMapUnmanaged([]const u8) = .{},

    pub fn deinit(self: *ValueInterner, allocator: std.mem.Allocator) void {
        self.values.deinit(allocator);
        self.* = undefined;
    }

    /// Moves the text of `values`, rows of `width` columns, to `retained_allocator`.
    pub fn retainRows(
        self: *ValueInterner,
        map_allocator: std.mem.Allocator,
        retained_allocator: std.mem.Allocator,
        values: []execution.Value,
        width: usize,
    ) !void {
        // A column mostly repeats the text of the row above it, at the same address.
        var above: [256]struct { from: []const u8, to: []const u8 } =
            @splat(.{ .from = "", .to = "" });
        for (values, 0..) |*value, index| switch (value.*) {
            .string, .json => |*text| {
                const seen = &above[(index % width) % above.len];
                if (text.ptr != seen.from.ptr or text.len != seen.from.len) seen.* = .{
                    .from = text.*,
                    .to = try self.intern(map_allocator, retained_allocator, text.*),
                };
                text.* = seen.to;
            },
            else => {},
        };
    }

    fn intern(
        self: *ValueInterner,
        map_allocator: std.mem.Allocator,
        retained_allocator: std.mem.Allocator,
        text: []const u8,
    ) ![]const u8 {
        if (self.values.get(text)) |value| return value;
        const retained = try retained_allocator.dupe(u8, text);
        const entry = try self.values.getOrPut(map_allocator, retained);
        if (entry.found_existing) return entry.value_ptr.*;
        entry.value_ptr.* = retained;
        return retained;
    }
};

test "retained rows share one copy of each text and outlive their source" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var interner: ValueInterner = .{};
    defer interner.deinit(std.testing.allocator);
    var first = "same".*;
    var second = "same".*;
    var other = "else".*;
    var values = [_]execution.Value{
        .{ .string = &first },  .{ .integer = 1 }, .{ .json = &other },
        .{ .string = &first },  .null,             .{ .json = &other },
        .{ .string = &second }, .{ .integer = 2 }, .{ .json = first[0..2] },
    };
    try interner.retainRows(std.testing.allocator, arena.allocator(), &values, 3);
    @memset(&first, 0);
    @memset(&second, 0);
    @memset(&other, 0);
    for ([_]usize{ 0, 3, 6 }) |index| {
        try std.testing.expectEqualStrings("same", values[index].string);
        try std.testing.expectEqual(values[0].string.ptr, values[index].string.ptr);
    }
    try std.testing.expectEqualStrings("else", values[2].json);
    try std.testing.expectEqualStrings("else", values[5].json);
    try std.testing.expectEqualStrings("sa", values[8].json);
    try std.testing.expectEqual(2, values[7].integer);
}

const WriteContext = struct {
    writer: *std.Io.Writer,
    trace: *const trace_core.CanonicalSessionTrace,
    fields: []const physical.Field,
    indices: []const u16,
    values: []execution.Value,
    first: *bool,
    selection: RowSelection,
    count: usize = 0,

    fn exhausted(self: WriteContext) bool {
        return if (self.selection.remaining) |remaining|
            remaining.* == 0
        else
            false;
    }

    fn write(self: *WriteContext) !bool {
        if (self.exhausted()) return false;
        try writePhysicalRowJson(
            self.writer,
            self.fields,
            self.values,
            self.first,
        );
        self.count += 1;
        if (self.selection.remaining) |remaining| remaining.* -= 1;
        return true;
    }

    fn writePrimary(
        self: *WriteContext,
        relation: physical.Relation,
    ) !void {
        switch (relation) {
            .sessions => {
                const timestamp = self.trace.session.start_time orelse
                    self.trace.session.end_time;
                if (!timestampPassesSelection(
                    timestamp,
                    self.selection,
                )) return;
                try fillSession(
                    self.values,
                    self.indices,
                    self.trace.session,
                    adapterIdForSource(self.trace.source),
                );
                _ = try self.write();
            },
            .source_events => try self.writeSourceEvents(),
            .turns => for (self.trace.turns.items) |turn| {
                if (!turnPassesSelection(turn, self.selection)) continue;
                try fillTurn(
                    self.values,
                    self.indices,
                    turn,
                    adapterIdForSource(self.trace.source),
                );
                if (!try self.write()) break;
            },
            .messages => for (self.trace.occurrences.items) |*occurrence| {
                if (self.exhausted()) break;
                if (!timestampPassesSelection(
                    occurrence.timestamp,
                    self.selection,
                )) continue;
                if (!occurrence.message_visible or
                    occurrence.role == null or
                    occurrence.text == null)
                {
                    continue;
                }
                try fillMessage(
                    self.values,
                    self.indices,
                    self.trace.session,
                    occurrence,
                    adapterIdForSource(self.trace.source),
                );
                _ = try self.write();
            },
            else => unreachable,
        }
    }

    fn writeSourceEvents(self: *WriteContext) !void {
        var skip: usize = 0;
        if (self.selection.tail_limit) |tail_limit| {
            var matching: usize = 0;
            for (self.trace.occurrences.items) |*occurrence| {
                if (timestampPassesSelection(occurrence.timestamp, self.selection)) {
                    matching += 1;
                }
            }
            skip = matching -| tail_limit;
        }
        var seen: usize = 0;
        for (self.trace.occurrences.items) |*occurrence| {
            if (self.exhausted()) break;
            if (!timestampPassesSelection(occurrence.timestamp, self.selection)) continue;
            if (seen < skip) {
                seen += 1;
                continue;
            }
            try fillSourceEvent(self.values, self.indices, self.trace.session, occurrence);
            _ = try self.write();
        }
    }

    fn writeTools(
        self: *WriteContext,
        relation: physical.Relation,
    ) !void {
        switch (relation) {
            .tool_invocations => for (self.trace.tools.items) |tool| {
                if (self.exhausted()) break;
                if (tool.declared_line == null) continue;
                if (!timestampPassesSelection(
                    tool.started_at,
                    self.selection,
                )) continue;
                try fillToolInvocation(
                    self.values,
                    self.indices,
                    tool,
                    occurrenceAtLine(self.trace, tool.declared_line.?),
                );
                _ = try self.write();
            },
            .tool_results => for (self.trace.tools.items) |tool| {
                if (self.exhausted()) break;
                if (tool.finalized_line == null) continue;
                if (!timestampPassesSelection(
                    tool.completed_at,
                    self.selection,
                )) continue;
                try fillToolResult(
                    self.values,
                    self.indices,
                    tool,
                    occurrenceAtLine(self.trace, tool.finalized_line.?),
                    adapterIdForSource(self.trace.source),
                );
                _ = try self.write();
            },
            .tool_lifecycle => for (self.trace.tools.items) |tool| {
                if (self.exhausted()) break;
                if (!timestampPassesSelection(
                    tool.started_at orelse tool.completed_at,
                    self.selection,
                )) continue;
                try fillToolLifecycle(
                    self.values,
                    self.indices,
                    tool,
                    adapterIdForSource(self.trace.source),
                );
                _ = try self.write();
            },
            .session_edges => for (self.trace.graph_edges.items) |edge| {
                if (self.exhausted()) break;
                if (!timestampPassesSelection(
                    edge.spawned_at,
                    self.selection,
                )) continue;
                try fillSessionEdge(self.values, self.indices, edge);
                _ = try self.write();
            },
            else => unreachable,
        }
    }

    fn writeTokenEvents(self: *WriteContext) !void {
        for (self.trace.token_events.items) |event| {
            if (self.exhausted()) break;
            if (event.occurrence_index >= self.trace.occurrences.items.len) {
                return error.TokenEventOccurrenceMissing;
            }
            const occurrence =
                &self.trace.occurrences.items[event.occurrence_index];
            if (!timestampPassesSelection(
                occurrence.timestamp,
                self.selection,
            )) continue;
            try fillTokenEvent(
                self.values,
                self.indices,
                self.trace.session,
                occurrence,
                event,
            );
            _ = try self.write();
        }
    }
};

fn turnPassesSelection(
    turn: trace_core.TurnRecord,
    selection: RowSelection,
) bool {
    const timestamp = turn.started_at orelse turn.completed_at;
    if (!timestampPassesSelection(timestamp, selection)) return false;
    if (selection.status) |status| {
        if (!std.mem.eql(u8, @tagName(turn.status), status)) return false;
    }
    if (selection.contains) |needle| {
        if (!containsIgnoreCase(turn.user_message, needle) and
            !containsIgnoreCase(turn.user_preview, needle) and
            !containsIgnoreCase(turn.final_answer, needle) and
            !containsIgnoreCase(turn.assistant_preview, needle) and
            !containsIgnoreCase(turn.model, needle) and
            !containsIgnoreCase(turn.path, needle))
        {
            return false;
        }
    }
    return true;
}

fn timestampPassesSelection(
    timestamp: ?[]const u8,
    selection: RowSelection,
) bool {
    if (selection.since_ms) |since| {
        const actual = seq_time.parseIsoTimestampMillis(
            timestamp orelse return false,
        ) orelse return false;
        if (actual < since) return false;
    }
    if (selection.until_ms) |until| {
        const actual = seq_time.parseIsoTimestampMillis(
            timestamp orelse return false,
        ) orelse return false;
        if (actual > until) return false;
    }
    return true;
}

fn containsIgnoreCase(
    haystack: ?[]const u8,
    needle: []const u8,
) bool {
    const text = haystack orelse return false;
    if (needle.len == 0) return true;
    if (text.len < needle.len) return false;
    for (0..text.len - needle.len + 1) |index| {
        if (std.ascii.eqlIgnoreCase(
            text[index .. index + needle.len],
            needle,
        )) return true;
    }
    return false;
}

pub fn writeTraceDetailJson(
    writer: *std.Io.Writer,
    trace: *const trace_core.CanonicalSessionTrace,
) !void {
    try writer.writeAll("{\"session\":");
    var first = true;
    _ = try writeRelationRowsJson(writer, trace, .sessions, &first);

    try writer.writeAll(",\"turns\":[");
    first = true;
    _ = try writeRelationRowsJson(writer, trace, .turns, &first);
    try writer.writeAll("],\"tools\":[");
    first = true;
    _ = try writeRelationRowsJson(writer, trace, .tool_lifecycle, &first);
    try writer.writeAll("],\"graph_edges\":[");
    first = true;
    _ = try writeRelationRowsJson(writer, trace, .session_edges, &first);
    try writer.writeAll("],\"warnings\":[");
    for (trace.warnings.items, 0..) |warning, index| {
        if (index != 0) try writer.writeByte(',');
        try definition_core.canonical_json.writeCanonicalString(writer, warning);
    }
    try writer.writeAll("],\"authority_granted\":false}");
}

fn writePhysicalRowJson(
    writer: *std.Io.Writer,
    fields: []const physical.Field,
    values: []const execution.Value,
    first: *bool,
) !void {
    if (!first.*) try writer.writeByte(',');
    first.* = false;
    try writer.writeByte('{');
    for (fields, values, 0..) |field, value, index| {
        if (index != 0) try writer.writeByte(',');
        try definition_core.canonical_json.writeCanonicalString(writer, field.name);
        try writer.writeByte(':');
        try writePhysicalValueJson(writer, value);
    }
    try writer.writeByte('}');
}

fn writePhysicalValueJson(
    writer: *std.Io.Writer,
    value: execution.Value,
) !void {
    switch (value) {
        .string => |text| {
            try definition_core.canonical_json.writeCanonicalString(writer, text);
        },
        .integer => |number| try writer.print("{d}", .{number}),
        .float => |number| try writer.print("{d}", .{number}),
        .boolean => |boolean| {
            try writer.writeAll(if (boolean) "true" else "false");
        },
        .json => |json| try writer.writeAll(json),
        .null => try writer.writeAll("null"),
    }
}

fn supported(relation: physical.Relation) bool {
    return switch (relation) {
        .sessions,
        .source_events,
        .turns,
        .messages,
        .tool_invocations,
        .tool_results,
        .tool_lifecycle,
        .session_edges,
        .token_events,
        .structured_documents,
        .structured_values,
        => true,
    };
}

pub fn traceParseOptions(
    relation: physical.Relation,
    demanded_fields: []const u16,
    options: Options,
) trace_core.TraceParseOptions {
    const include_tool_parts = switch (relation) {
        .tool_results => containsField(demanded_fields, 12) or containsField(demanded_fields, 16),
        .tool_lifecycle => containsField(demanded_fields, 20) or containsField(demanded_fields, 24),
        else => false,
    };
    return .{
        .ongoing_threshold_secs = options.ongoing_threshold_secs,
        .as_of_ns = options.as_of_ns,
        .sidecar_dir = options.sidecar_dir,
        .claude_discovery = options.claude_discovery,
        .antigravity_discovery = options.antigravity_discovery,
        .antigravity_summary_cache = options.antigravity_summary_cache,
        .antigravity_ancestor_opened = options.antigravity_ancestor_opened,
        .antigravity_edge_repo_filter = options.antigravity_edge_repo_filter,
        .antigravity_edge_repo_matcher = options.repo_matcher,
        .admission = options.admission,
        .max_input_bytes = options.max_input_bytes,
        .include_raw = relation == .source_events and
            containsField(demanded_fields, 8),
        .include_occurrence_payloads = (relation == .source_events and
            containsField(demanded_fields, 7)) or
            relation == .structured_documents or relation == .structured_values,
        .include_occurrences = relation == .source_events or
            relation == .messages or
            relation == .token_events or
            (relation == .tool_invocations and
                containsField(demanded_fields, 12)) or
            (relation == .tool_results and containsField(demanded_fields, 10)) or
            include_tool_parts or
            relation == .structured_documents or
            relation == .structured_values,
        .sparse_occurrences = !readsEveryOccurrence(relation),
        .include_token_events = relation == .token_events,
        .codex_tool_prefix = if (readsTools(relation)) null else 0,
        .count_omitted_tools = relation == .turns and containsField(demanded_fields, 19),
        .include_tool_output_parts = include_tool_parts,
        .include_message_bodies = relation == .turns and
            (containsField(demanded_fields, 9) or
                containsField(demanded_fields, 10)),
        .include_session_edges = relation == .session_edges,
    };
}

fn readsTools(relation: physical.Relation) bool {
    return switch (relation) {
        .tool_invocations, .tool_results, .tool_lifecycle => true,
        .structured_documents, .structured_values => true,
        else => false,
    };
}

fn readsEveryOccurrence(relation: physical.Relation) bool {
    return switch (relation) {
        .source_events, .structured_documents, .structured_values => true,
        else => false,
    };
}

fn containsField(fields: []const u16, wanted: u16) bool {
    for (fields) |field| if (field == wanted) return true;
    return false;
}

test "projecting only tool failure retains nested output and patch evidence" {
    const results = traceParseOptions(.tool_results, &.{16}, .{});
    const calls = traceParseOptions(.tool_lifecycle, &.{24}, .{});
    try std.testing.expect(results.include_tool_output_parts and calls.include_tool_output_parts);
    var path = "tools.jsonl".*;
    var paths = "[\"changed.zig\"]".*;
    const tool = trace_core.ToolLifecycleRecord{
        .path = &path,
        .file_op = .edit,
        .touched_paths_json = &paths,
        .patch_success = false,
    };
    var row: [4]execution.Value = undefined;
    try fillToolResult(&row, &.{ 13, 14, 15, 16 }, tool, null, codex_adapter_id);
    try std.testing.expectEqualStrings(codex_adapter_id, row[0].string);
    try std.testing.expectEqualStrings(&paths, row[1].json);
    try std.testing.expectEqualStrings("edit", row[2].string);
    try std.testing.expect(row[3].boolean);
    var lifecycle: [4]execution.Value = undefined;
    try fillToolLifecycle(&lifecycle, &.{ 21, 22, 23, 24 }, tool, codex_adapter_id);
    try std.testing.expectEqualDeep(row, lifecycle);
}

test "demanded trace records retain text without unused serialized payloads" {
    var trace = try trace_core.parseSessionTraceBytes(
        std.testing.io,
        std.testing.allocator,
        "trace.jsonl",
        trace_rollout,
        0,
        traceParseOptions(.messages, &.{4}, .{}),
    );
    defer trace.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 4), trace.occurrences.items.len);
    for (trace.occurrences.items) |occurrence| {
        try std.testing.expect(occurrence.payload_json == null);
        try std.testing.expect(occurrence.raw_json == null);
    }
    try std.testing.expectEqualStrings("observed", trace.occurrences.items[2].text.?);
    try std.testing.expectEqual(@as(?i64, 1), trace.occurrences.items[2].turn_index);
}

test "Antigravity corpus and metadata bind artifacts and discovery mtimes independently" {
    var first = "[\"plan.md\"]".*;
    var other = "[\"task.md\"]".*;
    var path = "trace.jsonl".*;
    var trace = Trace{
        .session = .{ .path = &path, .artifact_paths_json = &first },
        .antigravity_discovery = .{},
    };
    var baseline = CorpusHasher{};
    baseline.addDiscovery(&trace);
    for (0..5) |change| {
        trace.session.artifact_paths_json = &first;
        trace.antigravity_discovery = .{};
        const facts = &trace.antigravity_discovery.?;
        switch (change) {
            0 => trace.session.artifact_paths_json = &other,
            1 => facts.conv_dir_mtime_ns = 0,
            2 => facts.summary_db_mtime_ns = 0,
            3 => facts.summary_wal_mtime_ns = 0,
            4 => facts.artifacts_incomplete = true,
            else => unreachable,
        }
        var changed = CorpusHasher{};
        changed.addDiscovery(&trace);
        try std.testing.expect(!std.mem.eql(u8, &baseline.digest(), &changed.digest()));
        try std.testing.expect(!std.mem.eql(
            u8,
            &baseline.artifacts_digest.?,
            &changed.artifacts_digest.?,
        ));
    }
}

const CorpusHasher = struct {
    hasher: std.crypto.hash.sha2.Sha256 = .init(.{}),
    artifacts_digest: ?[71]u8 = null,

    fn visitLine(lines: *BackgroundSha256, line: []const u8, _: usize) !void {
        var length: [8]u8 = undefined;
        std.mem.writeInt(u64, &length, @intCast(line.len), .big);
        try lines.update(&length);
        try lines.update(line);
    }

    fn updateOptSlice(self: *CorpusHasher, tag: []const u8, opt: ?[]const u8) void {
        if (opt) |slice| {
            var length: [8]u8 = undefined;
            std.mem.writeInt(u64, &length, @intCast(slice.len), .big);
            self.hasher.update(tag);
            self.hasher.update(&length);
            self.hasher.update(slice);
        }
    }

    fn addArtifacts(
        self: *CorpusHasher,
        facts: *const trace_core.antigravity_parser.Discovery,
        paths: ?[]const u8,
    ) void {
        if (paths == null and !facts.artifacts_incomplete and facts.conv_dir_mtime_ns == null and
            facts.summary_db_mtime_ns == null and facts.summary_wal_mtime_ns == null) return;
        var metadata = CorpusHasher{};
        metadata.updateOptSlice("\x00agy-artifact-paths\x00", paths);
        metadata.hasher.update(&.{@intFromBool(facts.artifacts_incomplete)});
        const mtimes = .{ "conv_dir_mtime_ns", "summary_db_mtime_ns", "summary_wal_mtime_ns" };
        inline for (mtimes) |name| {
            if (@field(facts, name)) |mtime| {
                var bytes: [16]u8 = undefined;
                std.mem.writeInt(i128, &bytes, mtime, .big);
                metadata.updateOptSlice(name, &bytes);
            }
        }
        self.artifacts_digest = metadata.digest();
        self.hasher.update("\x00agy-artifacts\x00");
        self.hasher.update(&self.artifacts_digest.?);
    }

    fn addDiscovery(self: *CorpusHasher, trace: *const trace_core.CanonicalSessionTrace) void {
        if (trace.claude_discovery) |facts| {
            self.hasher.update("\x00claude-discovery\x00");
            const state: u8 = if (facts.sidecar) |value| @as(u8, @backingInt(value)) + 1 else 0;
            const missing = trace.claude_limitations.worker_parent_missing;
            self.hasher.update(&.{ state, @intFromBool(missing) });
            self.hasher.update(&facts.sidecar_digest);
        }
        if (trace.antigravity_discovery) |*facts| {
            self.hasher.update("\x00antigravity-discovery\x00");
            self.addArtifacts(facts, trace.session.artifact_paths_json);
            const sub_state: u8 = @backingInt(facts.subagent_state);
            const ann_state: u8 = @backingInt(facts.annotation_state);
            const missing = trace.antigravity_limitations.worker_parent_missing;
            self.hasher.update(&.{
                sub_state,
                @intFromBool(missing),
                ann_state,
                @intFromBool(facts.parent_cycle),
                @intFromBool(facts.sibling_probe_unreadable),
                @intFromBool(facts.sibling_ambiguous),
                @intFromBool(facts.sibling_worker_evidence),
                @intFromBool(facts.ancestor_unreadable),
            });
            self.hasher.update(&facts.subagent_digest);
            self.hasher.update(&facts.annotation_digest);
            self.updateOptSlice("\x00agy-parent\x00", facts.parent_id);
            self.updateOptSlice("\x00agy-root\x00", facts.root_session_id);
            if (facts.ancestry_digest) |ancestry| {
                self.hasher.update("\x00agy-ancestry\x00");
                self.hasher.update(&ancestry);
            }
            if (facts.child_sidecars_count > 0) {
                var count_buf: [8]u8 = undefined;
                std.mem.writeInt(u64, &count_buf, @intCast(facts.child_sidecars_count), .big);
                self.hasher.update("\x00antigravity-child-sidecars\x00");
                self.hasher.update(&count_buf);
                self.hasher.update(&facts.child_sidecars_digest);
            }
            if (facts.summary_db_state != .absent) {
                self.hasher.update("\x00agy-summary-db\x00");
                self.hasher.update(&.{@backingInt(facts.summary_db_state)});
                self.hasher.update(&facts.summary_db_row_digest);
            }
        }
    }

    fn digest(self: CorpusHasher) [71]u8 {
        var mutable = self;
        var raw: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        mutable.hasher.final(&raw);
        const hex = std.fmt.bytesToHex(raw, .lower);
        var encoded: [71]u8 = undefined;
        @memcpy(encoded[0..7], "sha256:");
        @memcpy(encoded[7..], &hex);
        return encoded;
    }
};

fn fillSourceEvent(
    row: []execution.Value,
    fields: []const u16,
    session: trace_core.SessionRecord,
    occurrence: *const trace_core.TraceOccurrence,
) !void {
    for (fields, 0..) |field, index| {
        row[index] = switch (field) {
            0 => .{ .string = occurrence.sourceEventId() },
            1 => optionalString(session.session_id),
            2 => .{ .string = session.path },
            3 => try usizeInteger(occurrence.line_number),
            4 => .{ .string = occurrence.entry_type },
            5 => optionalString(occurrence.event_type),
            6 => optionalString(occurrence.timestamp),
            7 => optionalJson(occurrence.payload_json),
            8 => optionalJson(occurrence.raw_json),
            9 => .{ .string = @tagName(occurrence.format) },
            10 => optionalInteger(occurrence.turn_index),
            11 => optionalString(occurrence.role),
            12 => optionalString(occurrence.text),
            13 => .{ .boolean = occurrence.private },
            14 => optionalString(occurrence.native_id),
            15 => optionalString(occurrence.native_parent_id),
            else => return error.InvalidTracePhysicalFieldIndex,
        };
    }
}

fn fillSession(
    row: []execution.Value,
    fields: []const u16,
    session: trace_core.SessionRecord,
    source_adapter: ?[]const u8,
) !void {
    for (fields, 0..) |field, index| {
        row[index] = switch (field) {
            0 => optionalString(session.session_id),
            1 => .{ .string = session.path },
            2 => optionalString(session.start_time),
            3 => optionalString(session.end_time),
            4 => optionalString(session.cwd),
            5 => optionalString(session.git_branch),
            6 => optionalString(session.git_commit_hash),
            7 => optionalString(session.git_repository_url),
            8 => optionalString(session.originator),
            9 => optionalString(session.cli_version),
            10 => optionalString(session.model),
            11 => optionalString(session.model_provider),
            12 => optionalString(session.thread_name),
            13 => .{ .integer = session.turn_count },
            14 => optionalInteger(session.total_tokens),
            15 => optionalInteger(session.input_tokens),
            16 => optionalInteger(session.cached_input_tokens),
            17 => optionalInteger(session.output_tokens),
            18 => optionalInteger(session.reasoning_output_tokens),
            19 => .{ .boolean = session.is_ongoing },
            20 => optionalString(session.status_reason),
            21 => .{ .boolean = session.is_external_worker },
            22 => .{ .boolean = session.is_inline_worker },
            23 => .{ .integer = session.spawned_worker_count },
            24 => optionalString(session.root_session_id),
            25 => optionalString(session.parent_session_id),
            26 => optionalString(session.parent_relation),
            27 => .{ .boolean = session.lineage_conflict },
            28 => optionalString(session.service_tier),
            29 => optionalString(session.control_parent_session_id),
            30 => optionalString(session.forked_from_session_id),
            31 => optionalInteger(if (session.subagent_history_start_ordinal) |value|
                @intCast(value)
            else
                null),
            32 => if (session.source_format == .pi_session_jsonl)
                .null
            else
                .{ .integer = session.token_usage_observation_count },
            33 => optionalString(source_adapter orelse adapterIdForFormat(session.source_format)),
            34 => optionalString(session.first_user_prompt),
            35 => optionalString(session.last_user_prompt),
            36 => optionalJson(session.workspace_paths_json),
            37 => optionalJson(session.artifact_paths_json),
            38 => .{ .boolean = session.has_non_linear_branches },
            else => return error.InvalidTracePhysicalFieldIndex,
        };
    }
}

pub fn adapterIdForFormat(format: trace_core.TraceFormat) ?[]const u8 {
    return switch (format) {
        .new_044_plus, .mid_payload_meta, .old_2025_08_root_meta => codex_adapter_id,
        .pi_session_jsonl => "pi-session-jsonl/v1",
        .claude_code_jsonl => claude_adapter_id,
        .antigravity_transcript_jsonl => antigravity_adapter_id,
        .unknown => null,
    };
}

fn fillMessage(
    row: []execution.Value,
    fields: []const u16,
    session: trace_core.SessionRecord,
    occurrence: *const trace_core.TraceOccurrence,
    source_adapter: ?[]const u8,
) !void {
    for (fields, 0..) |field, index| {
        row[index] = switch (field) {
            0 => .{ .string = occurrence.message_id orelse occurrence.sourceEventId() },
            1 => optionalString(session.session_id),
            2 => optionalInteger(occurrence.turn_index),
            3 => optionalString(occurrence.role),
            4 => optionalString(occurrence.text),
            5 => optionalString(occurrence.timestamp),
            6 => .{ .string = occurrence.sourceEventId() },
            7 => .{ .string = session.path },
            8 => .{ .boolean = occurrence.private },
            9 => optionalString(source_adapter orelse adapterIdForFormat(session.source_format)),
            else => return error.InvalidTracePhysicalFieldIndex,
        };
    }
}

fn fillTurn(
    row: []execution.Value,
    fields: []const u16,
    turn: trace_core.TurnRecord,
    source_adapter: ?[]const u8,
) !void {
    for (fields, 0..) |field, index| {
        row[index] = switch (field) {
            0 => optionalString(turn.session_id),
            1 => .{ .string = turn.path },
            2 => .{ .string = turn.turn_id },
            3 => .{ .integer = turn.turn_index },
            4 => optionalString(turn.started_at),
            5 => optionalString(turn.completed_at),
            6 => optionalInteger(turn.duration_ms),
            7 => .{ .string = @tagName(turn.status) },
            8 => optionalString(turn.status_reason),
            9 => optionalString(turn.user_message),
            10 => optionalString(turn.final_answer),
            11 => optionalString(turn.model),
            12 => optionalString(turn.cwd),
            13 => optionalString(turn.reasoning_effort),
            14 => optionalInteger(turn.input_tokens),
            15 => optionalInteger(turn.cached_input_tokens),
            16 => optionalInteger(turn.output_tokens),
            17 => optionalInteger(turn.reasoning_output_tokens),
            18 => optionalInteger(turn.total_tokens),
            19 => .{ .integer = turn.tool_count },
            20 => .{ .boolean = turn.has_compaction },
            21 => optionalString(turn.thread_name),
            22 => optionalString(turn.@"error"),
            23 => optionalString(turn.aborted_reason),
            24 => .{ .integer = turn.spawned_worker_count },
            25 => optionalString(turn.origin),
            26 => optionalString(source_adapter),
            27 => optionalBoolean(turn.is_active_branch),
            else => return error.InvalidTracePhysicalFieldIndex,
        };
    }
}

fn fillToolInvocation(
    row: []execution.Value,
    fields: []const u16,
    tool: trace_core.ToolLifecycleRecord,
    occurrence: ?*const trace_core.TraceOccurrence,
) !void {
    for (fields, 0..) |field, index| {
        row[index] = switch (field) {
            0 => optionalString(tool.call_id),
            1 => optionalString(tool.session_id),
            2 => optionalString(tool.turn_id),
            3 => optionalInteger(tool.turn_index),
            4 => optionalString(tool.started_at),
            5 => .{ .string = @tagName(tool.kind) },
            6 => optionalString(tool.tool_name),
            7 => optionalString(tool.namespace),
            8 => optionalJson(tool.arguments_json),
            9 => optionalString(tool.input_text),
            10 => optionalString(tool.command_text),
            11 => optionalString(tool.cwd),
            12 => if (occurrence) |value|
                .{ .string = value.sourceEventId() }
            else
                .null,
            13 => .{ .string = tool.path },
            else => return error.InvalidTracePhysicalFieldIndex,
        };
    }
}

fn fillToolResult(
    row: []execution.Value,
    fields: []const u16,
    tool: trace_core.ToolLifecycleRecord,
    occurrence: ?*const trace_core.TraceOccurrence,
    source_adapter: ?[]const u8,
) !void {
    for (fields, 0..) |field, index| {
        row[index] = switch (field) {
            0 => optionalString(tool.call_id),
            1 => optionalString(tool.session_id),
            2 => optionalString(tool.turn_id),
            3 => optionalInteger(tool.turn_index),
            4 => optionalString(tool.completed_at),
            5 => optionalString(tool.output_text),
            6 => optionalInteger(tool.exit_code),
            7 => optionalInteger(tool.duration_ms),
            8 => optionalBoolean(tool.patch_success),
            9 => optionalJson(tool.patch_changes_json),
            10 => if (occurrence) |value|
                .{ .string = value.sourceEventId() }
            else
                .null,
            11 => .{ .string = tool.path },
            12 => optionalJson(tool.output_parts_json),
            13 => optionalString(source_adapter),
            14 => optionalJson(tool.touched_paths_json),
            15 => if (tool.file_op) |op| .{ .string = op.asString() } else .null,
            16 => .{ .boolean = tool.hasFailedOutputPart() },
            else => return error.InvalidTracePhysicalFieldIndex,
        };
    }
}

fn fillToolLifecycle(
    row: []execution.Value,
    fields: []const u16,
    tool: trace_core.ToolLifecycleRecord,
    source_adapter: ?[]const u8,
) !void {
    for (fields, 0..) |field, index| {
        row[index] = switch (field) {
            0 => optionalString(tool.call_id),
            1 => optionalString(tool.session_id),
            2 => optionalString(tool.turn_id),
            3 => optionalInteger(tool.turn_index),
            4 => optionalString(tool.started_at),
            5 => optionalString(tool.completed_at),
            6 => .{ .string = @tagName(tool.kind) },
            7 => optionalString(tool.tool_name),
            8 => optionalString(tool.namespace),
            9 => optionalJson(tool.arguments_json),
            10 => optionalString(tool.input_text),
            11 => optionalString(tool.output_text),
            12 => optionalString(tool.command_text),
            13 => optionalString(tool.cwd),
            14 => optionalInteger(tool.exit_code),
            15 => optionalInteger(tool.duration_ms),
            16 => .{ .string = @tagName(tool.lifecycle_status) },
            17 => optionalInteger(tool.declared_line),
            18 => optionalInteger(tool.finalized_line),
            19 => .{ .string = tool.path },
            20 => optionalJson(tool.output_parts_json),
            21 => optionalString(source_adapter),
            22 => optionalJson(tool.touched_paths_json),
            23 => if (tool.file_op) |op| .{ .string = op.asString() } else .null,
            24 => .{ .boolean = tool.hasFailedOutputPart() },
            else => return error.InvalidTracePhysicalFieldIndex,
        };
    }
}

fn fillSessionEdge(
    row: []execution.Value,
    fields: []const u16,
    edge: trace_core.SessionGraphEdge,
) !void {
    for (fields, 0..) |field, index| {
        row[index] = switch (field) {
            0 => optionalString(edge.parent_session_id),
            1 => optionalString(edge.worker_session_id),
            2 => optionalString(edge.parent_path),
            3 => optionalString(edge.worker_path),
            4 => optionalString(edge.call_id),
            5 => optionalString(edge.agent_nickname),
            6 => optionalString(edge.agent_role),
            7 => optionalString(edge.model),
            8 => optionalString(edge.reasoning_effort),
            9 => optionalString(edge.spawned_at),
            10 => optionalString(edge.worker_status),
            11 => optionalString(edge.agent_path),
            else => return error.InvalidTracePhysicalFieldIndex,
        };
    }
}

fn fillTokenEvent(
    row: []execution.Value,
    fields: []const u16,
    session: trace_core.SessionRecord,
    occurrence: *const trace_core.TraceOccurrence,
    event: trace_core.TokenEventRecord,
) !void {
    for (fields, 0..) |field, index| {
        row[index] = switch (field) {
            0 => optionalString(session.session_id),
            1 => optionalInteger(event.turn_index),
            2 => optionalString(occurrence.timestamp),
            3 => optionalInteger(event.input_tokens),
            4 => optionalInteger(event.cached_input_tokens),
            5 => optionalInteger(event.output_tokens),
            6 => optionalInteger(event.reasoning_output_tokens),
            7 => optionalInteger(event.total_tokens),
            8 => .{ .string = occurrence.sourceEventId() },
            9 => .{ .string = session.path },
            10 => optionalInteger(event.total_input_tokens),
            11 => optionalInteger(event.total_cached_input_tokens),
            12 => optionalInteger(event.total_output_tokens),
            13 => optionalInteger(event.total_reasoning_output_tokens),
            14 => optionalInteger(event.total_total_tokens),
            15 => optionalInteger(event.last_input_tokens),
            16 => optionalInteger(event.last_cached_input_tokens),
            17 => optionalInteger(event.last_output_tokens),
            18 => optionalInteger(event.last_reasoning_output_tokens),
            19 => optionalInteger(event.last_total_tokens),
            20 => .{ .boolean = event.has_total_usage },
            21 => .{ .boolean = event.has_last_usage },
            22 => .{ .string = tokenUsageState(event) },
            23 => try usizeInteger(occurrence.line_number),
            24 => try usizeInteger(occurrence.ordinal),
            25 => optionalString(event.model),
            26 => optionalString(event.service_tier),
            27 => if (occurrence.timestamp) |timestamp|
                if (seq_time.parseIsoTimestampMillis(timestamp)) |millis|
                    .{ .integer = millis }
                else
                    .null
            else
                .null,
            28 => optionalInteger(if (event.persisted_ordinal) |value|
                std.math.cast(i64, value) orelse return error.IntegerOverflow
            else
                null),
            29 => optionalInteger(if (session.subagent_history_start_ordinal) |value|
                std.math.cast(i64, value) orelse return error.IntegerOverflow
            else
                null),
            30 => optionalString(session.parent_session_id),
            31 => optionalString(event.usage_model),
            32 => optionalString(event.request_key),
            33 => optionalString(event.request_record),
            34 => optionalString(event.usage_finality),
            35 => optionalString(event.quantity_state),
            36 => optionalInteger(event.cache_creation_input_tokens),
            else => return error.InvalidTracePhysicalFieldIndex,
        };
    }
}

fn tokenUsageState(event: trace_core.TokenEventRecord) []const u8 {
    if (event.has_total_usage and event.has_last_usage) return "total-and-last";
    if (event.has_total_usage) return "total-only";
    if (event.has_last_usage) return "last-only";
    return "missing";
}

fn occurrenceAtLine(
    trace: *const trace_core.CanonicalSessionTrace,
    line_number: i64,
) ?*const trace_core.TraceOccurrence {
    const wanted = std.math.cast(usize, line_number) orelse return null;
    var low: usize = 0;
    var high = trace.occurrences.items.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        const candidate = &trace.occurrences.items[middle];
        if (candidate.line_number < wanted) {
            low = middle + 1;
        } else {
            high = middle;
        }
    }
    if (low == trace.occurrences.items.len or
        trace.occurrences.items[low].line_number != wanted)
    {
        return null;
    }
    return &trace.occurrences.items[low];
}

fn optionalString(value: ?[]const u8) execution.Value {
    return if (value) |text| .{ .string = text } else .null;
}

fn optionalJson(value: ?[]const u8) execution.Value {
    return if (value) |json| .{ .json = json } else .null;
}

fn optionalInteger(value: ?i64) execution.Value {
    return if (value) |number| .{ .integer = number } else .null;
}

fn optionalBoolean(value: ?bool) execution.Value {
    return if (value) |flag| .{ .boolean = flag } else .null;
}

fn usizeInteger(value: usize) !execution.Value {
    return .{
        .integer = std.math.cast(i64, value) orelse
            return error.TraceIntegerOverflow,
    };
}

const session_observation_definition =
    \\{
    \\  "schema": "seq-observation-definition/v1",
    \\  "id": "example/sessions",
    \\  "requires": {
    \\    "abi": "seq-observation-abi/v1",
    \\    "operators": ["scan", "filter", "project"]
    \\  },
    \\  "parameters": {},
    \\  "selectors": ["path"],
    \\  "relations": [
    \\    {"name": "sessions", "fields": ["session_id", "path", "model",
    \\                                      "turn_count"]}
    \\  ],
    \\  "inputs": [],
    \\  "pipeline": [
    \\    {"op": "scan", "relation": "sessions", "as": "source"},
    \\    {"op": "filter", "input": "source", "as": "matched",
    \\     "where": [{"field": "model", "op": "exact", "value": "gpt-test"}]},
    \\    {"op": "project", "input": "matched", "as": "rows",
    \\     "fields": ["session_id", "turn_count"]}
    \\  ],
    \\  "projections": {
    \\    "rows": {"relation": "rows", "schema": "example-session-rows/v1",
    \\             "fields": ["session_id", "turn_count"], "renderers": ["json"]}
    \\  },
    \\  "bounds": {
    \\    "max_rows": 10,
    \\    "max_output_bytes": 4096,
    \\    "max_fold_states": 2
    \\  }
    \\}
;

const event_observation_definition =
    \\{
    \\  "schema": "seq-observation-definition/v1",
    \\  "id": "example/events",
    \\  "requires": {
    \\    "abi": "seq-observation-abi/v1",
    \\    "operators": ["scan", "filter", "project"]
    \\  },
    \\  "parameters": {},
    \\  "selectors": ["path"],
    \\  "relations": [{
    \\    "name": "source_events",
    \\    "fields": [
    \\      "source_event_id", "event_type", "role", "text", "raw_json",
    \\      "turn_index"
    \\    ]
    \\  }],
    \\  "inputs": [],
    \\  "pipeline": [
    \\    {"op": "scan", "relation": "source_events", "as": "source"},
    \\    {"op": "filter", "input": "source", "as": "matched",
    \\     "where": [{"field": "event_type", "op": "exact",
    \\                "value": "agent_message"}]},
    \\    {"op": "project", "input": "matched", "as": "rows",
    \\     "fields": ["source_event_id", "role", "text", "raw_json",
    \\                "turn_index"]}
    \\  ],
    \\  "projections": {
    \\    "rows": {"relation": "rows", "schema": "example-event-rows/v1",
    \\             "fields": ["source_event_id", "role", "text", "raw_json",
    \\                        "turn_index"], "renderers": ["json"]}
    \\  },
    \\  "bounds": {
    \\    "max_rows": 10,
    \\    "max_output_bytes": 4096,
    \\    "max_fold_states": 2
    \\  }
    \\}
;

const trace_rollout =
    "{\"timestamp\":\"2026-07-26T10:00:00Z\",\"type\":\"session_meta\"," ++
    "\"payload\":{\"id\":\"session-1\",\"model\":\"gpt-test\",\"cwd\":\"/repo\"}}\n" ++
    "{\"timestamp\":\"2026-07-26T10:00:01Z\",\"type\":\"event_msg\"," ++
    "\"payload\":{\"type\":\"task_started\",\"turn_id\":\"turn-1\"}}\n" ++
    "{\"timestamp\":\"2026-07-26T10:00:02Z\",\"type\":\"event_msg\"," ++
    "\"payload\":{\"type\":\"agent_message\",\"message\":\"observed\"}}\n" ++
    "{\"timestamp\":\"2026-07-26T10:00:03Z\",\"type\":\"event_msg\"," ++
    "\"payload\":{\"type\":\"task_complete\",\"turn_id\":\"turn-1\"}}\n";

const TestProgram = struct {
    closure: definition_core.closure.Closure,
    definition_plan: definition.Plan,
    native_plan: plan.Plan,
    bindings: definition_core.parameters.Bindings,
    program: execution.Program,

    fn init(
        dir: *std.Io.Dir,
        path: []const u8,
        source: []const u8,
    ) !TestProgram {
        try dir.writeFile(std.testing.io, .{ .sub_path = path, .data = source });
        var closure = try definition_core.closure.loadFromDir(
            std.testing.io,
            std.testing.allocator,
            dir,
            path,
            .{},
        );
        errdefer closure.deinit(std.testing.allocator);
        var definition_plan = try definition.compile(
            std.testing.allocator,
            &closure,
            path,
        );
        errdefer definition_plan.deinit(std.testing.allocator);
        var native_plan = try plan.compile(std.testing.allocator, &definition_plan);
        errdefer native_plan.deinit(std.testing.allocator);
        var bindings = try definition_core.parameters.bind(
            std.testing.allocator,
            &definition_plan.parameter_declarations,
            &.{},
        );
        errdefer bindings.deinit(std.testing.allocator);
        return .{
            .closure = closure,
            .definition_plan = definition_plan,
            .native_plan = native_plan,
            .bindings = bindings,
            .program = try execution.compile(
                std.testing.allocator,
                &definition_plan,
                &native_plan,
                &bindings,
                "rows",
            ),
        };
    }

    fn deinit(self: *TestProgram) void {
        self.program.deinit(std.testing.allocator);
        self.bindings.deinit(std.testing.allocator);
        self.native_plan.deinit(std.testing.allocator);
        self.definition_plan.deinit(std.testing.allocator);
        self.closure.deinit(std.testing.allocator);
        self.* = undefined;
    }
};

fn expectSessionObservation(observation: *const Observation) !void {
    try std.testing.expectEqual(@as(usize, 4), observation.metrics.lines_seen);
    try std.testing.expectEqualStrings(
        "sha256:",
        observation.corpus_digest[0..7],
    );
    try std.testing.expectEqual(@as(usize, 1), observation.result.row_count);
    try std.testing.expectEqualStrings(
        "session-1",
        observation.result.rows().row(0)[0].string,
    );
    try std.testing.expectEqual(
        @as(i64, 1),
        observation.result.rows().row(0)[1].integer,
    );
}

fn expectEventObservation(observation: *const Observation) !void {
    const row = observation.result.rows().row(0);
    try std.testing.expectEqual(@as(usize, 1), observation.result.row_count);
    try std.testing.expectEqualStrings("sha256:", row[0].string[0..7]);
    try std.testing.expectEqualStrings("assistant", row[1].string);
    try std.testing.expectEqualStrings("observed", row[2].string);
    try std.testing.expectEqualStrings(
        "{\"timestamp\":\"2026-07-26T10:00:02Z\",\"type\":\"event_msg\"," ++
            "\"payload\":{\"type\":\"agent_message\",\"message\":\"observed\"}}",
        row[3].json,
    );
    try std.testing.expectEqual(@as(i64, 1), row[4].integer);
}

test "trace adapter scans demanded session columns in one file pass" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "rollout.jsonl",
        .data = trace_rollout,
    });
    var session_program = try TestProgram.init(
        &tmp.dir,
        "observation.json",
        session_observation_definition,
    );
    defer session_program.deinit();

    const path = try tmp.dir.realPathFileAlloc(
        std.testing.io,
        "rollout.jsonl",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(path);
    var output: [2]execution.Value = undefined;
    var observation = try observeFile(
        std.testing.io,
        std.Io.Dir.cwd(),
        std.testing.allocator,
        &session_program.program,
        path,
        .{ .ongoing_threshold_secs = 0 },
        &output,
    );
    defer observation.deinit(std.testing.allocator);
    try expectSessionObservation(&observation);

    var event_program = try TestProgram.init(
        &tmp.dir,
        "events.json",
        event_observation_definition,
    );
    defer event_program.deinit();

    var event_output: [5]execution.Value = undefined;
    var events = try observeFile(
        std.testing.io,
        std.Io.Dir.cwd(),
        std.testing.allocator,
        &event_program.program,
        path,
        .{ .ongoing_threshold_secs = 0 },
        &event_output,
    );
    defer events.deinit(std.testing.allocator);
    try expectEventObservation(&events);
}

test "session totals do not depend on which other relations a graph scans" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const usage = "{\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\"," ++
        "\"info\":{\"last_token_usage\":{\"input_tokens\":";
    const started = "{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_started\"," ++
        "\"turn_id\":\"";
    const rollout = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"s\"}}\n" ++
        started ++ "a\"}}\n" ++ usage ++ "10,\"total_tokens\":11}}}}\n" ++
        started ++ "b\"}}\n" ++ usage ++ "20,\"total_tokens\":22}}}}\n";
    const scans = [_][]const physical.Relation{ &.{.sessions}, &.{ .sessions, .turns } };
    for (scans) |relations| {
        var reader = std.Io.Reader.fixed(rollout);
        var parsed = try parseSelectedRelations(
            io,
            allocator,
            "rollout.jsonl",
            &reader,
            0,
            relations,
            .{},
        );
        defer parsed.deinit(allocator);
        try std.testing.expectEqual(30, parsed.trace.session.input_tokens.?);
        try std.testing.expectEqual(33, parsed.trace.session.total_tokens.?);
    }
}

test "selector discovery replays the admitted prefix without a second read" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "rollout.jsonl",
        .data = trace_rollout,
    });
    var event_program = try TestProgram.init(
        &tmp.dir,
        "events.json",
        event_observation_definition,
    );
    defer event_program.deinit();
    const path = try tmp.dir.realPathFileAlloc(
        std.testing.io,
        "rollout.jsonl",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(path);

    var selected = try parseFileSelected(
        std.testing.io,
        std.Io.Dir.cwd(),
        std.testing.allocator,
        &event_program.program,
        path,
        .{},
        .{ .repo = "/repo" },
    );
    defer if (selected.parsed) |*parsed|
        parsed.deinit(std.testing.allocator);
    try std.testing.expect(selected.parsed != null);
    try std.testing.expectEqual(
        @as(usize, trace_rollout.len),
        selected.parsed.?.metrics.bytes_read,
    );
    try std.testing.expectEqual(@as(usize, 0), selected.discovery_bytes_read);

    const rejected = try parseFileSelected(
        std.testing.io,
        std.Io.Dir.cwd(),
        std.testing.allocator,
        &event_program.program,
        path,
        .{},
        .{ .repo = "/another-repo" },
    );
    try std.testing.expect(rejected.parsed == null);
    try std.testing.expectEqual(
        @as(usize, trace_rollout.len),
        rejected.discovery_bytes_read,
    );

    const excluded = try parseFileSelected(
        std.testing.io,
        std.Io.Dir.cwd(),
        std.testing.allocator,
        &event_program.program,
        path,
        .{},
        .{ .exclude_session_id = "session-1" },
    );
    try std.testing.expect(excluded.parsed == null);
    try std.testing.expectEqual(@as(usize, trace_rollout.len), excluded.discovery_bytes_read);
}

test "selector discovery reads a complete large session metadata record" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(std.testing.allocator);
    try source.appendSlice(
        std.testing.allocator,
        "{\"timestamp\":\"2026-07-26T10:00:00Z\",\"type\":\"session_meta\"," ++
            "\"payload\":{\"id\":\"session-large\",\"model\":\"gpt-test\"," ++
            "\"cwd\":\"/repo\",\"padding\":\"",
    );
    try source.appendNTimes(std.testing.allocator, 'x', 17 * 1024);
    try source.appendSlice(
        std.testing.allocator,
        "\"}}\n" ++
            "{\"timestamp\":\"2026-07-26T10:00:01Z\",\"type\":\"event_msg\"," ++
            "\"payload\":{\"type\":\"agent_message\",\"message\":\"observed\"}}\n",
    );
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "rollout.jsonl",
        .data = source.items,
    });
    var event_program = try TestProgram.init(
        &tmp.dir,
        "events.json",
        event_observation_definition,
    );
    defer event_program.deinit();
    const path = try tmp.dir.realPathFileAlloc(
        std.testing.io,
        "rollout.jsonl",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(path);

    var selected = try parseFileSelected(
        std.testing.io,
        std.Io.Dir.cwd(),
        std.testing.allocator,
        &event_program.program,
        path,
        .{},
        .{ .session_id = "session-large" },
    );
    defer if (selected.parsed) |*parsed|
        parsed.deinit(std.testing.allocator);
    try std.testing.expect(selected.parsed != null);
    try std.testing.expectEqual(source.items.len, selected.parsed.?.metrics.bytes_read);

    const rejected = try parseFileSelected(
        std.testing.io,
        std.Io.Dir.cwd(),
        std.testing.allocator,
        &event_program.program,
        path,
        .{},
        .{ .session_id = "session-other" },
    );
    try std.testing.expect(rejected.parsed == null);
    try std.testing.expect(rejected.discovery_bytes_read > 16 * 1024);
}

test "trace adapter applies temporal selectors to physical event rows" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "rollout.jsonl",
        .data = trace_rollout,
    });
    var event_program = try TestProgram.init(
        &tmp.dir,
        "events.json",
        event_observation_definition,
    );
    defer event_program.deinit();
    const path = try tmp.dir.realPathFileAlloc(
        std.testing.io,
        "rollout.jsonl",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(path);
    var parsed = try parseFile(
        std.testing.io,
        std.Io.Dir.cwd(),
        std.testing.allocator,
        &event_program.program,
        path,
        .{},
    );
    defer parsed.deinit(std.testing.allocator);
    var output: [5]execution.Value = undefined;
    var runner = try execution.Runner.initAlloc(
        std.testing.allocator,
        &event_program.program,
        &output,
    );
    defer runner.deinit();
    _ = try feedTraceSelected(
        &runner,
        &event_program.program,
        &parsed.trace,
        .{
            .since_ms = seq_time.parseIsoTimestampMillis(
                "2026-07-26T10:00:02Z",
            ),
            .until_ms = seq_time.parseIsoTimestampMillis(
                "2026-07-26T10:00:02Z",
            ),
        },
    );
    const result = try runner.finish();
    try std.testing.expectEqual(@as(usize, 1), result.row_count);
    try std.testing.expectEqualStrings(
        "observed",
        result.rows().row(0)[2].string,
    );
}

test "deferred worktree admission preserves spawn edges and the encoded byte cap" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const conv = "brain/a0000000-0000-4000-8000-000000000001";
    const logs = conv ++ "/.system_generated/logs";
    const path = logs ++ "/transcript_full.jsonl";
    const zst = path ++ ".zst";
    const body = @embedFile("fixtures/antigravity/" ++ path);
    try tmp.dir.createDirPath(io, logs);
    try tmp.dir.writeFile(io, .{ .sub_path = conv ++ "/plan.md", .data = "" });
    const encoded = try allocator.alloc(u8, 2 * body.len + 1024 * 1024);
    defer allocator.free(encoded);
    const skip = encoded[0 .. encoded.len - 9 - body.len];
    @memset(skip, 0);
    @memcpy(skip[0..4], "\x50\x2a\x4d\x18");
    std.mem.writeInt(u32, skip[4..8], @intCast(skip.len - 8), .little);
    const frame = encoded[skip.len..];
    @memcpy(frame[0..6], "\x28\xb5\x2f\xfd\x00\x40");
    std.mem.writeInt(u24, frame[6..9], body.len * 8 + 1, .little);
    @memcpy(frame[9..], body);
    try tmp.dir.writeFile(io, .{ .sub_path = zst, .data = encoded });
    var matcher = trace_core.git_repo.RepoMatcher{
        .requested_root = try allocator.dupe(u8, "/main"),
    };
    defer matcher.deinit(allocator);
    try matcher.worktree_roots.ensureUnusedCapacity(allocator, 1);
    matcher.worktree_roots.appendAssumeCapacity(try allocator.dupe(u8, "/Users/tk/work dir"));
    const selection = SessionSelection{ .repo = "/main", .repo_matcher = &matcher };
    const parse = parseRelationsFileSelected;
    var opts = Options{
        .max_input_bytes = body.len,
        .repo_probe_max_input_bytes = body.len,
        .bind_antigravity_seed = true,
    };
    var selected = try parse(io, tmp.dir, allocator, &.{.session_edges}, zst, opts, selection);
    defer selected.parsed.?.deinit(allocator);
    try std.testing.expect(selected.deferred_antigravity_repo);
    try std.testing.expectEqual(1, selected.parsed.?.trace.graph_edges.items.len);
    var seed = try discoverSessionIdentity(io, tmp.dir, allocator, zst, opts, null);
    defer seed.deinit(allocator);
    try std.testing.expectEqual(
        selected.parsed.?.antigravity_artifacts_digest.?,
        seed.antigravity_artifacts_digest.?,
    );
    opts.max_input_bytes -= 1;
    try std.testing.expectError(
        error.CompressedSessionInputByteBoundExceeded,
        parse(io, tmp.dir, allocator, &.{.session_edges}, zst, opts, selection),
    );
}

test "an Antigravity worker rejected during repo preselection retains DB limitations" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const parent = "a0000000-0000-4000-8000-000000000001";
    const child = "a0000000-0000-4000-8000-000000000002";
    const path = "brain/" ++ child ++ "/.system_generated/logs/transcript_full.jsonl";
    const sidecar = "brain/" ++ parent ++ "/.system_generated/subagents/" ++ child ++ ".json";
    inline for (.{ path, sidecar }) |file| {
        try tmp.dir.createDirPath(io, std.fs.path.dirname(file).?);
        try tmp.dir.writeFile(io, .{
            .sub_path = file,
            .data = @embedFile("fixtures/antigravity/" ++ file),
        });
    }
    try tmp.dir.createDirPath(io, "conversation_summaries.db");
    var identity = try discoverSessionIdentity(io, tmp.dir, allocator, path, .{}, null);
    defer identity.deinit(allocator);
    try std.testing.expect(identity.is_external_worker);
    var selected = try parseRelationsFileSelected(
        io,
        tmp.dir,
        allocator,
        &.{.sessions},
        path,
        .{ .antigravity_discovery = &identity.antigravity_discovery.? },
        .{ .repo = "/other" },
    );
    defer if (selected.parsed) |*parsed| parsed.deinit(allocator);
    try std.testing.expect(selected.parsed == null);
    try std.testing.expect(selected.rejected_limitations.summary_db_unavailable);
}

test "stale antigravity_discovery cache adopts refreshed preselection without double charging" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p_id = "b0000000-0000-4000-8000-000000000001";
    const c_id = "b0000000-0000-4000-8000-000000000002";
    try tmp.dir.createDirPath(io, "annotations");
    try tmp.dir.createDirPath(io, "brain/" ++ p_id ++ "/.system_generated/logs");
    try tmp.dir.createDirPath(io, "brain/" ++ p_id ++ "/.system_generated/subagents");
    try tmp.dir.createDirPath(io, "brain/" ++ c_id ++ "/.system_generated/logs");
    const ann = "title: \"Cached Title\"\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "annotations/" ++ c_id ++ ".pbtxt", .data = ann });
    const p_body = "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
        "\"status\":\"DONE\",\"content\":\"root\"}\n";
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ p_id ++ "/.system_generated/logs/transcript_full.jsonl",
        .data = p_body,
    });
    const sub = "{\"conversationId\":\"" ++ c_id ++
        "\",\"workspaceUris\":[\"file:///repo-fresh\"]}\n";
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ p_id ++ "/.system_generated/subagents/" ++ c_id ++ ".json",
        .data = sub,
    });
    const pad: [256]u8 = @splat('x');
    const c_body = "{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
        "\"status\":\"DONE\",\"content\":\"[Message] sender=" ++ p_id ++
        " content=" ++ &pad ++ "\"}\n";
    const c_path = "brain/" ++ c_id ++ "/.system_generated/logs/transcript_full.jsonl";
    try tmp.dir.writeFile(io, .{ .sub_path = c_path, .data = c_body });

    const stale = trace_core.antigravity_parser.Discovery{
        .queried = true,
        .queried_first_line_is_user_input = true,
        .annotation_bytes = 4096,
    };
    const exact_budget = c_body.len + ann.len + sub.len + p_body.len;
    var selected = try parseRelationsFileSelected(
        io,
        tmp.dir,
        allocator,
        &.{.sessions},
        c_path,
        .{ .max_input_bytes = exact_budget, .antigravity_discovery = &stale },
        .{ .repo = "/repo-fresh" },
    );
    defer if (selected.parsed) |*parsed| parsed.deinit(allocator);
    try std.testing.expect(selected.parsed != null);
    try std.testing.expectEqual(exact_budget, selected.parsed.?.metrics.bytes_read);
    try std.testing.expectEqual(0, selected.cached_discovery_bytes);
    try std.testing.expectEqual(1, selected.ancestor_opened);

    const limit_ok = Options{ .discovery_prefix_limit = c_body.len - 1 };
    var identity = try discoverSessionIdentity(io, tmp.dir, allocator, c_path, limit_ok, null);
    defer identity.deinit(allocator);
    try std.testing.expectEqualStrings(p_id, identity.root_session_id.?);
    try checkCachedWorkerBudget(tmp.dir, c_path, &identity, exact_budget, c_body.len);

    const limit_short = Options{ .discovery_prefix_limit = ann.len + sub.len + p_body.len - 1 };
    try std.testing.expectError(
        error.ObservationDiscoveryByteBoundExceeded,
        discoverSessionIdentity(io, tmp.dir, allocator, c_path, limit_short, null),
    );
}

fn checkCachedWorkerBudget(
    dir: std.Io.Dir,
    path: []const u8,
    identity: *const SessionIdentity,
    budget: usize,
    transcript_size: usize,
) !void {
    const options = Options{
        .max_input_bytes = budget,
        .antigravity_discovery = &identity.antigravity_discovery.?,
    };
    for ([_]?SessionSelection{ null, .{ .repo = "/repo-fresh" } }) |filter| {
        var result = try parseRelationsFileSelected(
            std.testing.io,
            dir,
            std.testing.allocator,
            &.{.sessions},
            path,
            options,
            filter,
        );
        defer result.parsed.?.deinit(std.testing.allocator);
        try std.testing.expectEqual(budget, result.parsed.?.metrics.bytes_read);
        try std.testing.expectEqual(budget - transcript_size, result.cached_discovery_bytes);
        try std.testing.expectEqual(0, result.ancestor_opened);
        var short = options;
        short.max_input_bytes -= 1;
        const over = parseRelationsFileSelected(
            std.testing.io,
            dir,
            std.testing.allocator,
            &.{.sessions},
            path,
            short,
            filter,
        );
        try std.testing.expectError(error.ObservationInputByteBoundExceeded, over);
    }
}

pub fn discoveryMtime(discovery: ?trace_core.claude_parser.Discovery) ?i128 {
    const facts = discovery orelse return null;
    return facts.sidecarMtime();
}
pub const ClaudeLimitations = trace_core.claude_parser.Limitations;

test "canonical exhausted discovery defers late records and replays every consumed byte" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const base = "brain/50000000-0000-4000-8000-000000000005/.system_generated/logs";
    const path = base ++ "/transcript_full.jsonl";
    const event = "{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_started\"}}\n";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, base);
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(allocator);
    for ([_]usize{ 256, 257, 65538, trace_core.claude_parser.prefix_bytes_max }) |count| {
        data.clearRetainingCapacity();
        try data.append(allocator, '\n');
        const byte_bound = count == trace_core.claude_parser.prefix_bytes_max;
        try data.appendNTimes(allocator, if (byte_bound) ' ' else '\n', count - 1);
        if (count != 256) try data.appendSlice(allocator, "malformed\n[]\n");
        try data.appendSlice(allocator, event);
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = data.items });
        var identity = try discoverSessionIdentity(io, tmp.dir, allocator, path, .{}, null);
        defer identity.deinit(allocator);
        try std.testing.expectEqual(trace_core.TraceSource.none, identity.source);
        try std.testing.expect(identity.antigravity_discovery == null);
        try std.testing.expect(identity.session_id == null);
        try std.testing.expectEqual(data.items.len, identity.bytes_read);
        var selected = try parseRelationsFileSelected(
            io,
            tmp.dir,
            allocator,
            &.{.sessions},
            path,
            .{},
            .{ .exclude_session_id = "skip" },
        );
        defer selected.parsed.?.deinit(allocator);
        const parsed = selected.parsed.?;
        try std.testing.expectEqual(trace_core.TraceSource.codex, parsed.trace.source);
        try std.testing.expectEqual(data.items.len, parsed.metrics.bytes_read);
        try std.testing.expectEqual(0, selected.discovery_bytes_read);
    }
}
