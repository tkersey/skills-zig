const std = @import("std");
const cache_path = @import("cache_path.zig");
const definition_core = @import("definition_core");
const durable_store = @import("durable_store");
const trace_core = @import("trace_core");

pub const index_format_version: u16 = 9;
pub const index_bytes_max: u32 = 64 * 1024 * 1024;
pub const index_entries_max: u32 = 250_000;
pub const field_bytes_max: u32 = 64 * 1024;
const workspace_paths_max: u32 = 64;
const index_limits = definition_core.cache.Limits{
    .max_payload_bytes = index_bytes_max,
    .max_entry_bytes = index_bytes_max + definition_core.cache.header_bytes,
};

pub const Entry = struct {
    path: []u8,
    file_size: u64,
    mtime_ns: i128,
    sidecar_path: ?[]u8 = null,
    sidecar_mtime_ns: ?i128 = null,
    annotation_path: ?[]u8 = null,
    annotation_mtime_ns: ?i128 = null,
    conv_dir_path: ?[]u8 = null,
    conv_dir_mtime_ns: ?i128 = null,
    summary_row_digest: [71]u8 = trace_core.antigravity_discovery.empty_digest,
    has_warnings: bool = false,
    full_warnings_clean: bool = false,
    source: trace_core.TraceSource = .none,
    source_format: trace_core.TraceFormat = .unknown,
    session_id: ?[]u8 = null,
    start_time: ?[]u8 = null,
    end_time: ?[]u8 = null,
    cwd: ?[]u8 = null,
    git_branch: ?[]u8 = null,
    git_commit_hash: ?[]u8 = null,
    git_repository_url: ?[]u8 = null,
    originator: ?[]u8 = null,
    cli_version: ?[]u8 = null,
    model: ?[]u8 = null,
    model_provider: ?[]u8 = null,
    thread_name: ?[]u8 = null,
    first_user_prompt: ?[]u8 = null,
    last_user_prompt: ?[]u8 = null,
    turn_count: i64 = 0,
    total_tokens: ?i64 = null,
    input_tokens: ?i64 = null,
    cached_input_tokens: ?i64 = null,
    output_tokens: ?i64 = null,
    reasoning_output_tokens: ?i64 = null,
    was_ongoing_open: bool = false,
    status_reason: ?[]u8 = null,
    is_external_worker: bool = false,
    is_inline_worker: bool = false,
    spawned_worker_count: i64 = 0,
    root_session_id: ?[]u8 = null,
    parent_session_id: ?[]u8 = null,
    parent_relation: ?[]u8 = null,
    control_parent_session_id: ?[]u8 = null,
    forked_from_session_id: ?[]u8 = null,
    subagent_history_start_ordinal: ?u64 = null,
    token_usage_observation_count: i64 = 0,
    lineage_conflict: bool = false,
    service_tier: ?[]u8 = null,
    workspace_paths_json: ?[]u8 = null,
    artifact_paths_json: ?[]u8 = null,
    workspace_paths: [][]u8 = &.{},
    admitted_parent_path: ?[]u8 = null,
    has_non_linear_branches: bool = false,

    fn fitsLimits(self: *const Entry) bool {
        if (self.path.len > field_bytes_max or self.workspace_paths.len > workspace_paths_max) {
            return false;
        }
        for (self.workspace_paths) |ws| if (ws.len > field_bytes_max) return false;
        inline for (@typeInfo(Entry).@"struct".field_names) |field| {
            if (comptime @TypeOf(@field(self, field)) != ?[]u8) continue;
            if (@field(self, field)) |value| {
                if (value.len > field_bytes_max) return false;
            }
        }
        return true;
    }

    fn isCacheable(self: *const Entry) bool {
        if (self.has_warnings or self.was_ongoing_open) return false;
        const needs_admission = self.source == .claude or self.source == .antigravity;
        const admission_bound = self.is_external_worker or self.parent_session_id != null;
        return !(needs_admission and admission_bound) or self.hasClaudeParent();
    }

    fn hasClaudeParent(self: *const Entry) bool {
        return self.source == .claude and self.admitted_parent_path != null;
    }

    fn sameRecord(self: *const Entry, other: *const Entry) bool {
        inline for (@typeInfo(Entry).@"struct".field_names) |field| {
            if (comptime std.mem.eql(u8, field, "full_warnings_clean")) continue;
            const T = @TypeOf(@field(self, field));
            if (!fieldEql(T, @field(self, field), @field(other, field))) return false;
        }
        return true;
    }

    pub fn deinit(self: *Entry, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        freeOpt(allocator, self.sidecar_path);
        freeOpt(allocator, self.annotation_path);
        freeOpt(allocator, self.conv_dir_path);
        freeOpt(allocator, self.admitted_parent_path);
        freeOpt(allocator, self.session_id);
        freeOpt(allocator, self.start_time);
        freeOpt(allocator, self.end_time);
        freeOpt(allocator, self.cwd);
        freeOpt(allocator, self.git_branch);
        freeOpt(allocator, self.git_commit_hash);
        freeOpt(allocator, self.git_repository_url);
        freeOpt(allocator, self.originator);
        freeOpt(allocator, self.cli_version);
        freeOpt(allocator, self.model);
        freeOpt(allocator, self.model_provider);
        freeOpt(allocator, self.thread_name);
        freeOpt(allocator, self.first_user_prompt);
        freeOpt(allocator, self.last_user_prompt);
        freeOpt(allocator, self.status_reason);
        freeOpt(allocator, self.root_session_id);
        freeOpt(allocator, self.parent_session_id);
        freeOpt(allocator, self.parent_relation);
        freeOpt(allocator, self.control_parent_session_id);
        freeOpt(allocator, self.forked_from_session_id);
        freeOpt(allocator, self.service_tier);
        freeOpt(allocator, self.workspace_paths_json);
        freeOpt(allocator, self.artifact_paths_json);
        for (self.workspace_paths) |p| allocator.free(p);
        if (self.workspace_paths.len > 0) allocator.free(self.workspace_paths);
        self.* = undefined;
    }

    pub fn toTrace(
        self: *const Entry,
        allocator: std.mem.Allocator,
    ) !trace_core.CanonicalSessionTrace {
        var trace = trace_core.CanonicalSessionTrace{
            .session = try trace_core.SessionRecord.init(allocator, self.path),
            .source = self.source,
        };
        errdefer trace.deinit(allocator);
        try copyEntryToSession(allocator, self, &trace.session);
        return trace;
    }
};

fn fieldEql(comptime T: type, a: T, b: T) bool {
    if (T == []u8) return std.mem.eql(u8, a, b);
    if (T == ?[]u8) return optionalBytesEql(a, b);
    if (T == [][]u8) return pathListEql(a, b);
    return std.meta.eql(a, b);
}

fn optionalBytesEql(a: ?[]const u8, b: ?[]const u8) bool {
    const left = a orelse return b == null;
    const right = b orelse return false;
    return std.mem.eql(u8, left, right);
}

fn pathListEql(a: []const []u8, b: []const []u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| {
        if (!std.mem.eql(u8, left, right)) return false;
    }
    return true;
}

fn copyEntryToSession(
    allocator: std.mem.Allocator,
    entry: *const Entry,
    s: *trace_core.SessionRecord,
) !void {
    s.source_format = entry.source_format;
    s.session_id = try dupOpt(allocator, entry.session_id);
    s.start_time = try dupOpt(allocator, entry.start_time);
    s.end_time = try dupOpt(allocator, entry.end_time);
    s.cwd = try dupOpt(allocator, entry.cwd);
    s.git_branch = try dupOpt(allocator, entry.git_branch);
    s.git_commit_hash = try dupOpt(allocator, entry.git_commit_hash);
    s.git_repository_url = try dupOpt(allocator, entry.git_repository_url);
    s.originator = try dupOpt(allocator, entry.originator);
    s.cli_version = try dupOpt(allocator, entry.cli_version);
    s.model = try dupOpt(allocator, entry.model);
    s.model_provider = try dupOpt(allocator, entry.model_provider);
    s.thread_name = try dupOpt(allocator, entry.thread_name);
    s.first_user_prompt = try dupOpt(allocator, entry.first_user_prompt);
    s.last_user_prompt = try dupOpt(allocator, entry.last_user_prompt);
    s.turn_count = entry.turn_count;
    s.total_tokens = entry.total_tokens;
    s.input_tokens = entry.input_tokens;
    s.cached_input_tokens = entry.cached_input_tokens;
    s.output_tokens = entry.output_tokens;
    s.reasoning_output_tokens = entry.reasoning_output_tokens;
    s.is_external_worker = entry.is_external_worker;
    s.is_inline_worker = entry.is_inline_worker;
    s.spawned_worker_count = entry.spawned_worker_count;
    s.root_session_id = try dupOpt(allocator, entry.root_session_id);
    s.parent_session_id = try dupOpt(allocator, entry.parent_session_id);
    s.parent_relation = try dupOpt(allocator, entry.parent_relation);
    s.control_parent_session_id = try dupOpt(allocator, entry.control_parent_session_id);
    s.forked_from_session_id = try dupOpt(allocator, entry.forked_from_session_id);
    s.subagent_history_start_ordinal = entry.subagent_history_start_ordinal;
    s.token_usage_observation_count = entry.token_usage_observation_count;
    s.lineage_conflict = entry.lineage_conflict;
    s.has_non_linear_branches = entry.has_non_linear_branches;
    s.service_tier = try dupOpt(allocator, entry.service_tier);
    s.workspace_paths_json = try dupOpt(allocator, entry.workspace_paths_json);
    s.artifact_paths_json = try dupOpt(allocator, entry.artifact_paths_json);
    for (entry.workspace_paths) |ws| {
        const copy = try allocator.dupe(u8, ws);
        errdefer allocator.free(copy);
        try s.workspace_paths.append(allocator, copy);
    }
    s.is_ongoing = false;
    s.status_reason = try dupOpt(allocator, entry.status_reason);
}

pub const Index = struct {
    entries: std.StringHashMapUnmanaged(Entry) = .empty,
    dirty: bool = false,
    /// The transcripts this run admits; without them no worker entry is fresh.
    admission: ?*const trace_core.Admission = null,

    pub fn deinit(self: *Index, allocator: std.mem.Allocator) void {
        var it = self.entries.valueIterator();
        while (it.next()) |e| e.deinit(allocator);
        self.entries.deinit(allocator);
        self.* = undefined;
    }

    pub fn load(
        io: std.Io,
        dir: std.Io.Dir,
        allocator: std.mem.Allocator,
        cache_dir: []const u8,
        cache_key: [32]u8,
    ) !Index {
        return loadStrict(io, dir, allocator, cache_dir, cache_key) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            else => .{},
        };
    }

    fn loadStrict(
        io: std.Io,
        dir: std.Io.Dir,
        allocator: std.mem.Allocator,
        cache_dir: []const u8,
        cache_key: [32]u8,
    ) !Index {
        const fs = durable_store.Fs.init(io, dir);
        const path = try cache_path.fromDirectory(fs, cache_dir);
        var pdir = try durable_store.PrivateDirectory.open(fs, path, .read_only);
        defer pdir.deinit();
        var leaf_buf: [68]u8 = undefined;
        const leaf = formatLeaf(cache_key, &leaf_buf);
        const bytes = try pdir.readAlloc(allocator, leaf, index_limits.max_entry_bytes);
        defer allocator.free(bytes);
        const payload = try definition_core.cache.decode(cache_key, bytes, index_limits);
        return try decodePayload(allocator, payload);
    }

    pub fn save(
        self: *const Index,
        io: std.Io,
        dir: std.Io.Dir,
        allocator: std.mem.Allocator,
        cache_dir: []const u8,
        cache_key: [32]u8,
    ) !void {
        const fs = durable_store.Fs.init(io, dir);
        const path = try cache_path.fromDirectory(fs, cache_dir);
        var pdir = try durable_store.PrivateDirectory.open(fs, path, .create);
        defer pdir.deinit();
        const payload = try encodePayload(allocator, self);
        defer allocator.free(payload);
        const header = try definition_core.cache.encodeHeader(cache_key, payload, index_limits);
        var leaf_buf: [68]u8 = undefined;
        const leaf = formatLeaf(cache_key, &leaf_buf);
        try pdir.replace(leaf, &.{ &header, payload });
    }

    pub fn isFresh(
        self: *const Index,
        io: std.Io,
        dir: std.Io.Dir,
        allocator: std.mem.Allocator,
        path: []const u8,
        stat: std.Io.File.Stat,
        summary_cache: ?*trace_core.antigravity_discovery.SummaryDbCache,
    ) !?*const Entry {
        const entry = self.entries.getPtr(path) orelse return null;
        if (!entry.isCacheable()) return null;
        if (entry.file_size != stat.size or entry.mtime_ns != stat.mtime.nanoseconds) return null;
        if (entry.admitted_parent_path) |parent| {
            const admission = self.admission orelse return null;
            if (!admission.admits(parent)) return null;
        }
        if (!try isReadableFile(io, dir, path)) return null;
        if (!try mtimeMatches(io, dir, entry.sidecar_path, entry.sidecar_mtime_ns)) return null;
        if (!try annotationMatches(io, dir, entry)) return null;
        if (!try mtimeMatches(io, dir, entry.conv_dir_path, entry.conv_dir_mtime_ns)) return null;
        const agy = trace_core.antigravity_discovery.PathIdentity.read(path);
        if (agy.canonical_layout) {
            const expected_digest = try currentSummaryRowDigest(
                io,
                dir,
                allocator,
                agy,
                summary_cache,
            ) orelse return null;
            if (!std.mem.eql(u8, &entry.summary_row_digest, &expected_digest)) return null;
        }
        return entry;
    }

    pub fn putFromTrace(
        self: *Index,
        allocator: std.mem.Allocator,
        path: []const u8,
        stat: std.Io.File.Stat,
        trace: *const trace_core.CanonicalSessionTrace,
        full_warnings_clean: bool,
    ) !bool {
        if (self.entries.count() >= index_entries_max and !self.entries.contains(path)) {
            return false;
        }
        var entry = try buildEntryFromTrace(allocator, path, stat, trace);
        errdefer entry.deinit(allocator);
        entry.full_warnings_clean = full_warnings_clean;
        if (!entry.fitsLimits() or !entry.isCacheable()) {
            entry.deinit(allocator);
            self.remove(allocator, path);
            return false;
        }
        if (self.entries.getPtr(path)) |stored| {
            if (stored.sameRecord(&entry)) {
                entry.deinit(allocator);
                self.confirmFullParse(stored, full_warnings_clean);
                return true;
            }
        }
        const gop = try self.entries.getOrPut(allocator, entry.path);
        if (gop.found_existing) {
            gop.value_ptr.deinit(allocator);
            gop.key_ptr.* = entry.path;
        }
        gop.value_ptr.* = entry;
        self.dirty = true;
        return true;
    }

    fn confirmFullParse(self: *Index, stored: *Entry, full_warnings_clean: bool) void {
        if (!full_warnings_clean or stored.full_warnings_clean) return;
        stored.full_warnings_clean = true;
        self.dirty = true;
    }

    pub fn confirmFullParseIfFresh(
        self: *Index,
        io: std.Io,
        dir: std.Io.Dir,
        allocator: std.mem.Allocator,
        path: []const u8,
        stat: std.Io.File.Stat,
        summary_cache: ?*trace_core.antigravity_discovery.SummaryDbCache,
    ) !bool {
        if (try self.isFresh(io, dir, allocator, path, stat, summary_cache) == null) return false;
        const stored = self.entries.getPtr(path) orelse return false;
        self.confirmFullParse(stored, true);
        return true;
    }

    fn remove(self: *Index, allocator: std.mem.Allocator, path: []const u8) void {
        if (self.entries.fetchRemove(path)) |kv| {
            var val = kv.value;
            val.deinit(allocator);
            self.dirty = true;
        }
    }

    pub fn retainPaths(
        self: *Index,
        allocator: std.mem.Allocator,
        live_paths: []const []const u8,
    ) !void {
        var keep: std.StringHashMapUnmanaged(void) = .empty;
        defer keep.deinit(allocator);
        for (live_paths) |p| try keep.put(allocator, p, {});
        var to_remove: std.ArrayList([]const u8) = .empty;
        defer to_remove.deinit(allocator);
        var it = self.entries.keyIterator();
        while (it.next()) |k| {
            if (!keep.contains(k.*)) try to_remove.append(allocator, k.*);
        }
        for (to_remove.items) |k| self.remove(allocator, k);
    }
};

fn buildEntryFromTrace(
    allocator: std.mem.Allocator,
    path: []const u8,
    stat: std.Io.File.Stat,
    trace: *const trace_core.CanonicalSessionTrace,
) !Entry {
    const s = trace.session;
    const has_lim = !std.meta.eql(trace.antigravity_limitations, .{}) or
        !std.meta.eql(trace.claude_limitations, .{});
    var entry = Entry{
        .path = try allocator.dupe(u8, path),
        .file_size = stat.size,
        .mtime_ns = stat.mtime.nanoseconds,
        .has_warnings = trace.warnings.items.len > 0 or s.lineage_conflict or has_lim,
        .source = trace.source,
        .source_format = s.source_format,
        .turn_count = s.turn_count,
        .total_tokens = s.total_tokens,
        .input_tokens = s.input_tokens,
        .cached_input_tokens = s.cached_input_tokens,
        .output_tokens = s.output_tokens,
        .reasoning_output_tokens = s.reasoning_output_tokens,
        .was_ongoing_open = s.is_ongoing,
        .is_external_worker = s.is_external_worker,
        .is_inline_worker = s.is_inline_worker,
        .spawned_worker_count = s.spawned_worker_count,
        .subagent_history_start_ordinal = s.subagent_history_start_ordinal,
        .token_usage_observation_count = s.token_usage_observation_count,
        .lineage_conflict = s.lineage_conflict,
        .has_non_linear_branches = s.has_non_linear_branches,
    };
    errdefer entry.deinit(allocator);
    try populateEntryStrings(allocator, &entry, s);
    try populateEntrySidecars(allocator, &entry, path, trace);
    return entry;
}

fn populateEntryStrings(
    allocator: std.mem.Allocator,
    entry: *Entry,
    s: trace_core.SessionRecord,
) !void {
    entry.session_id = try dupOpt(allocator, s.session_id);
    entry.start_time = try dupOpt(allocator, s.start_time);
    entry.end_time = try dupOpt(allocator, s.end_time);
    entry.cwd = try dupOpt(allocator, s.cwd);
    entry.git_branch = try dupOpt(allocator, s.git_branch);
    entry.git_commit_hash = try dupOpt(allocator, s.git_commit_hash);
    entry.git_repository_url = try dupOpt(allocator, s.git_repository_url);
    entry.originator = try dupOpt(allocator, s.originator);
    entry.cli_version = try dupOpt(allocator, s.cli_version);
    entry.model = try dupOpt(allocator, s.model);
    entry.model_provider = try dupOpt(allocator, s.model_provider);
    entry.thread_name = try dupOpt(allocator, s.thread_name);
    entry.first_user_prompt = try dupOpt(allocator, s.first_user_prompt);
    entry.last_user_prompt = try dupOpt(allocator, s.last_user_prompt);
    entry.status_reason = try dupOpt(allocator, s.status_reason);
    entry.root_session_id = try dupOpt(allocator, s.root_session_id);
    entry.parent_session_id = try dupOpt(allocator, s.parent_session_id);
    entry.parent_relation = try dupOpt(allocator, s.parent_relation);
    entry.control_parent_session_id = try dupOpt(allocator, s.control_parent_session_id);
    entry.forked_from_session_id = try dupOpt(allocator, s.forked_from_session_id);
    entry.service_tier = try dupOpt(allocator, s.service_tier);
    entry.workspace_paths_json = try dupOpt(allocator, s.workspace_paths_json);
    entry.artifact_paths_json = try dupOpt(allocator, s.artifact_paths_json);
    if (s.workspace_paths.items.len > 0) {
        var list = try allocator.alloc([]u8, s.workspace_paths.items.len);
        var filled: usize = 0;
        errdefer {
            for (list[0..filled]) |p| allocator.free(p);
            allocator.free(list);
        }
        for (s.workspace_paths.items, 0..) |ws, i| {
            list[i] = try allocator.dupe(u8, ws);
            filled += 1;
        }
        entry.workspace_paths = list;
    }
}

fn populateEntrySidecars(
    allocator: std.mem.Allocator,
    entry: *Entry,
    path: []const u8,
    trace: *const trace_core.CanonicalSessionTrace,
) !void {
    if (trace.source == .claude) {
        entry.admitted_parent_path = try dupOpt(allocator, trace.claude_admitted_parent);
        const pid = trace_core.claude_parser.PathIdentity.read(path);
        if (pid.agent != null and pid.transcript) {
            const extension_len = std.fs.path.basename(path).len - pid.stem.len;
            const stem = path[0 .. path.len - extension_len];
            entry.sidecar_path = try std.mem.concat(allocator, u8, &.{ stem, ".meta.json" });
            if (trace.claude_discovery) |facts| entry.sidecar_mtime_ns = facts.sidecarMtime();
        }
        return;
    }
    const agy = trace_core.antigravity_discovery.PathIdentity.read(path);
    if (!agy.canonical_layout) return;
    const facts = trace.antigravity_discovery orelse {
        entry.has_warnings = true;
        return;
    };
    if (restsOnAbsentSiblingSidecar(&facts)) entry.has_warnings = true;
    const base = agy.brain_base orelse return;
    const conv = agy.conversation_id orelse return;
    entry.conv_dir_path = try std.fs.path.join(allocator, &.{ base, conv });
    entry.conv_dir_mtime_ns = facts.conv_dir_mtime_ns;
    if (std.mem.eql(u8, std.fs.path.basename(base), "brain")) {
        const app_dir = std.fs.path.dirname(base) orelse ".";
        const ann_name = try std.fmt.allocPrint(allocator, "{s}.pbtxt", .{conv});
        defer allocator.free(ann_name);
        entry.annotation_path = try std.fs.path.join(
            allocator,
            &.{ app_dir, "annotations", ann_name },
        );
        entry.annotation_mtime_ns = facts.annotation_mtime_ns;
    }
    entry.summary_row_digest = facts.summary_db_row_digest;
    if (facts.parent_id) |parent_id| {
        const child_name = try std.fmt.allocPrint(allocator, "{s}.json", .{conv});
        defer allocator.free(child_name);
        entry.sidecar_path = try std.fs.path.join(
            allocator,
            &.{ base, parent_id, ".system_generated", "subagents", child_name },
        );
        entry.sidecar_mtime_ns = facts.subagent_mtime_ns;
    }
}

fn restsOnAbsentSiblingSidecar(facts: *const trace_core.antigravity_discovery.Discovery) bool {
    return facts.parent_id == null and facts.queried_sender_parent == null and
        !facts.queried_first_line_is_user_input;
}

fn currentSummaryRowDigest(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    agy: trace_core.antigravity_discovery.PathIdentity,
    cache: ?*trace_core.antigravity_discovery.SummaryDbCache,
) !?[71]u8 {
    const base = agy.brain_base orelse return trace_core.antigravity_discovery.empty_digest;
    const conv = agy.conversation_id orelse return trace_core.antigravity_discovery.empty_digest;
    if (!std.mem.eql(u8, std.fs.path.basename(base), "brain")) {
        return trace_core.antigravity_discovery.empty_digest;
    }
    const c = cache orelse return null;
    const app_dir = std.fs.path.dirname(base) orelse ".";
    const db = try c.getOrLoad(io, dir, allocator, app_dir);
    if (db.state == .absent) return trace_core.antigravity_discovery.empty_digest;
    if (db.state != .parsed) return null;
    const row = db.entries.get(conv) orelse return trace_core.antigravity_discovery.empty_digest;
    return row.row_digest;
}

fn annotationMatches(io: std.Io, dir: std.Io.Dir, entry: *const Entry) !bool {
    const path = entry.annotation_path orelse return true;
    const parent = std.fs.path.dirname(path) orelse return false;
    const app = std.fs.path.dirname(parent) orelse ".";
    const discovery = trace_core.antigravity_discovery;
    const pinned = try discovery.openCanonicalSubdirChain(io, dir, app, &.{"annotations"}, false);
    const annotations = switch (pinned) {
        .opened => |opened| opened,
        .absent, .non_canonical => return entry.annotation_mtime_ns == null,
        .unreadable => return false,
    };
    defer annotations.close(io);
    const name = std.fs.path.basename(path);
    const result = annotations.statFile(io, name, .{ .follow_symlinks = false });
    const stat = result catch |err| switch (err) {
        error.Canceled => return err,
        error.FileNotFound => return entry.annotation_mtime_ns == null,
        else => return false,
    };
    if (stat.kind != .file or stat.mtime.nanoseconds != entry.annotation_mtime_ns) return false;
    if (try discovery.checkChildExactCase(io, annotations, name) != .match) return false;
    annotations.access(io, name, .{ .follow_symlinks = false, .read = true }) catch |err|
        switch (err) {
            error.Canceled => return err,
            else => return false,
        };
    return true;
}

pub fn isReadableFile(io: std.Io, dir: std.Io.Dir, path: []const u8) !bool {
    const base = if (std.fs.path.isAbsolute(path)) std.Io.Dir.cwd() else dir;
    base.access(io, path, .{ .read = true }) catch |err| switch (err) {
        error.Canceled => return err,
        else => return false,
    };
    return true;
}

fn mtimeMatches(io: std.Io, dir: std.Io.Dir, path_opt: ?[]const u8, cached: ?i128) !bool {
    const path = path_opt orelse return true;
    const base = if (std.fs.path.isAbsolute(path)) std.Io.Dir.cwd() else dir;
    const st = base.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.Canceled => return err,
        error.FileNotFound => return cached == null,
        else => return false,
    };
    if (st.mtime.nanoseconds != cached) return false;
    if (st.kind == .file) {
        base.access(io, path, .{ .follow_symlinks = false, .read = true }) catch |err|
            switch (err) {
                error.Canceled => return err,
                else => return false,
            };
    }
    return true;
}

pub fn indexCacheKey(
    seq_version: []const u8,
    root: []const u8,
    archive_root: ?[]const u8,
) [32]u8 {
    return definition_core.cache.key(&.{
        "seq-session-index/v1",
        seq_version,
        root,
        archive_root orelse "",
    });
}

pub fn indexCacheDirAlloc(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    environment: ?*const std.process.Environ.Map,
) !?[]u8 {
    const env = environment orelse return null;
    return cache_path.seqSubdirAlloc(io, dir, allocator, env, "index");
}

fn formatLeaf(cache_key: [32]u8, out: *[68]u8) []const u8 {
    const hex = definition_core.cache.keyHex(cache_key);
    @memcpy(out[0..64], &hex);
    @memcpy(out[64..68], ".bin");
    return out[0..68];
}

fn nextEncodable(it: *std.StringHashMapUnmanaged(Entry).ValueIterator) ?*const Entry {
    while (it.next()) |entry| {
        if (entry.fitsLimits()) return entry;
    }
    return null;
}

fn encodePayload(allocator: std.mem.Allocator, index: *const Index) ![]u8 {
    var enc = definition_core.cache.Encoder.init(allocator, index_bytes_max);
    defer enc.deinit();
    try enc.writeU16(index_format_version);
    var it = index.entries.valueIterator();
    var count: usize = 0;
    while (count < index_entries_max and nextEncodable(&it) != null) count += 1;
    try enc.writeCount(count);
    it = index.entries.valueIterator();
    for (0..count) |_| try encodeEntry(&enc, nextEncodable(&it).?);
    return enc.toOwnedSlice();
}

fn encodeEntry(enc: *definition_core.cache.Encoder, e: *const Entry) !void {
    try enc.writeBytes(e.path);
    try enc.writeU64(e.file_size);
    try enc.writeU128(@bitCast(e.mtime_ns));
    try enc.writeOptionalBytes(e.sidecar_path);
    try writeOptI128(enc, e.sidecar_mtime_ns);
    try enc.writeOptionalBytes(e.annotation_path);
    try writeOptI128(enc, e.annotation_mtime_ns);
    try enc.writeOptionalBytes(e.conv_dir_path);
    try writeOptI128(enc, e.conv_dir_mtime_ns);
    try enc.writeOptionalBytes(e.admitted_parent_path);
    try enc.writeFixed(&e.summary_row_digest);
    try enc.writeBool(e.has_warnings);
    try enc.writeBool(e.full_warnings_clean);
    try enc.writeEnum(e.source);
    try enc.writeEnum(e.source_format);
    try enc.writeOptionalBytes(e.session_id);
    try enc.writeOptionalBytes(e.start_time);
    try enc.writeOptionalBytes(e.end_time);
    try enc.writeOptionalBytes(e.cwd);
    try enc.writeOptionalBytes(e.git_branch);
    try enc.writeOptionalBytes(e.git_commit_hash);
    try enc.writeOptionalBytes(e.git_repository_url);
    try enc.writeOptionalBytes(e.originator);
    try enc.writeOptionalBytes(e.cli_version);
    try enc.writeOptionalBytes(e.model);
    try enc.writeOptionalBytes(e.model_provider);
    try enc.writeOptionalBytes(e.thread_name);
    try enc.writeOptionalBytes(e.first_user_prompt);
    try enc.writeOptionalBytes(e.last_user_prompt);
    try enc.writeI64(e.turn_count);
    try writeOptI64(enc, e.total_tokens);
    try writeOptI64(enc, e.input_tokens);
    try writeOptI64(enc, e.cached_input_tokens);
    try writeOptI64(enc, e.output_tokens);
    try writeOptI64(enc, e.reasoning_output_tokens);
    try enc.writeBool(e.was_ongoing_open);
    try enc.writeOptionalBytes(e.status_reason);
    try enc.writeBool(e.is_external_worker);
    try enc.writeBool(e.is_inline_worker);
    try enc.writeI64(e.spawned_worker_count);
    try enc.writeOptionalBytes(e.root_session_id);
    try enc.writeOptionalBytes(e.parent_session_id);
    try enc.writeOptionalBytes(e.parent_relation);
    try enc.writeOptionalBytes(e.control_parent_session_id);
    try enc.writeOptionalBytes(e.forked_from_session_id);
    try writeOptU64(enc, e.subagent_history_start_ordinal);
    try enc.writeI64(e.token_usage_observation_count);
    try enc.writeBool(e.lineage_conflict);
    try enc.writeOptionalBytes(e.service_tier);
    try enc.writeOptionalBytes(e.workspace_paths_json);
    try enc.writeOptionalBytes(e.artifact_paths_json);
    try enc.writeCount(e.workspace_paths.len);
    for (e.workspace_paths) |ws| try enc.writeBytes(ws);
    try enc.writeBool(e.has_non_linear_branches);
}

fn decodeEntryCount(dec: *definition_core.cache.Decoder) !usize {
    if (try dec.readU16() != index_format_version) return error.CacheFormatMismatch;
    return dec.readCount(index_entries_max);
}

fn decodePayload(allocator: std.mem.Allocator, bytes: []const u8) !Index {
    var dec = definition_core.cache.Decoder.init(bytes);
    const count = try decodeEntryCount(&dec);
    var out = Index{};
    errdefer out.deinit(allocator);
    try out.entries.ensureTotalCapacity(allocator, @intCast(count));
    for (0..count) |_| {
        var entry = try decodeEntry(allocator, &dec);
        errdefer entry.deinit(allocator);
        const gop = out.entries.getOrPutAssumeCapacity(entry.path);
        if (gop.found_existing) {
            gop.value_ptr.deinit(allocator);
            gop.key_ptr.* = entry.path;
        }
        gop.value_ptr.* = entry;
    }
    try dec.finish();
    return out;
}

fn decodeEntry(allocator: std.mem.Allocator, dec: *definition_core.cache.Decoder) !Entry {
    var e = Entry{
        .path = try dec.readBytesAlloc(allocator, field_bytes_max),
        .file_size = 0,
        .mtime_ns = 0,
    };
    errdefer e.deinit(allocator);
    e.file_size = try dec.readU64();
    e.mtime_ns = @bitCast(try dec.readU128());
    e.sidecar_path = try dec.readOptionalBytesAlloc(allocator, field_bytes_max);
    e.sidecar_mtime_ns = try readOptI128(dec);
    e.annotation_path = try dec.readOptionalBytesAlloc(allocator, field_bytes_max);
    e.annotation_mtime_ns = try readOptI128(dec);
    e.conv_dir_path = try dec.readOptionalBytesAlloc(allocator, field_bytes_max);
    e.conv_dir_mtime_ns = try readOptI128(dec);
    e.admitted_parent_path = try dec.readOptionalBytesAlloc(allocator, field_bytes_max);
    @memcpy(&e.summary_row_digest, try dec.readFixed(71));
    e.has_warnings = try dec.readBool();
    e.full_warnings_clean = try dec.readBool();
    e.source = try dec.readEnum(trace_core.TraceSource);
    e.source_format = try dec.readEnum(trace_core.TraceFormat);
    try decodeEntryFields(allocator, dec, &e);
    return e;
}

fn decodeEntryFields(
    allocator: std.mem.Allocator,
    dec: *definition_core.cache.Decoder,
    e: *Entry,
) !void {
    e.session_id = try dec.readOptionalBytesAlloc(allocator, field_bytes_max);
    e.start_time = try dec.readOptionalBytesAlloc(allocator, field_bytes_max);
    e.end_time = try dec.readOptionalBytesAlloc(allocator, field_bytes_max);
    e.cwd = try dec.readOptionalBytesAlloc(allocator, field_bytes_max);
    e.git_branch = try dec.readOptionalBytesAlloc(allocator, field_bytes_max);
    e.git_commit_hash = try dec.readOptionalBytesAlloc(allocator, field_bytes_max);
    e.git_repository_url = try dec.readOptionalBytesAlloc(allocator, field_bytes_max);
    e.originator = try dec.readOptionalBytesAlloc(allocator, field_bytes_max);
    e.cli_version = try dec.readOptionalBytesAlloc(allocator, field_bytes_max);
    e.model = try dec.readOptionalBytesAlloc(allocator, field_bytes_max);
    e.model_provider = try dec.readOptionalBytesAlloc(allocator, field_bytes_max);
    e.thread_name = try dec.readOptionalBytesAlloc(allocator, field_bytes_max);
    e.first_user_prompt = try dec.readOptionalBytesAlloc(allocator, field_bytes_max);
    e.last_user_prompt = try dec.readOptionalBytesAlloc(allocator, field_bytes_max);
    e.turn_count = try dec.readI64();
    e.total_tokens = try readOptI64(dec);
    e.input_tokens = try readOptI64(dec);
    e.cached_input_tokens = try readOptI64(dec);
    e.output_tokens = try readOptI64(dec);
    e.reasoning_output_tokens = try readOptI64(dec);
    e.was_ongoing_open = try dec.readBool();
    e.status_reason = try dec.readOptionalBytesAlloc(allocator, field_bytes_max);
    e.is_external_worker = try dec.readBool();
    e.is_inline_worker = try dec.readBool();
    e.spawned_worker_count = try dec.readI64();
    e.root_session_id = try dec.readOptionalBytesAlloc(allocator, field_bytes_max);
    e.parent_session_id = try dec.readOptionalBytesAlloc(allocator, field_bytes_max);
    e.parent_relation = try dec.readOptionalBytesAlloc(allocator, field_bytes_max);
    e.control_parent_session_id = try dec.readOptionalBytesAlloc(allocator, field_bytes_max);
    e.forked_from_session_id = try dec.readOptionalBytesAlloc(allocator, field_bytes_max);
    e.subagent_history_start_ordinal = try readOptU64(dec);
    e.token_usage_observation_count = try dec.readI64();
    e.lineage_conflict = try dec.readBool();
    e.service_tier = try dec.readOptionalBytesAlloc(allocator, field_bytes_max);
    e.workspace_paths_json = try dec.readOptionalBytesAlloc(allocator, field_bytes_max);
    e.artifact_paths_json = try dec.readOptionalBytesAlloc(allocator, field_bytes_max);
    const ws_count = try dec.readCount(workspace_paths_max);
    if (ws_count > 0) {
        const list = try allocator.alloc([]u8, ws_count);
        var filled: usize = 0;
        errdefer {
            for (list[0..filled]) |p| allocator.free(p);
            allocator.free(list);
        }
        for (0..ws_count) |i| {
            list[i] = try dec.readBytesAlloc(allocator, field_bytes_max);
            filled += 1;
        }
        e.workspace_paths = list;
    }
    e.has_non_linear_branches = try dec.readBool();
}

fn writeOptI64(enc: *definition_core.cache.Encoder, val: ?i64) !void {
    try enc.writeBool(val != null);
    if (val) |v| try enc.writeI64(v);
}

fn writeOptU64(enc: *definition_core.cache.Encoder, val: ?u64) !void {
    try enc.writeBool(val != null);
    if (val) |v| try enc.writeU64(v);
}

fn writeOptI128(enc: *definition_core.cache.Encoder, val: ?i128) !void {
    try enc.writeBool(val != null);
    if (val) |v| try enc.writeU128(@bitCast(v));
}

fn readOptI64(dec: *definition_core.cache.Decoder) !?i64 {
    if (!try dec.readBool()) return null;
    return try dec.readI64();
}

fn readOptU64(dec: *definition_core.cache.Decoder) !?u64 {
    if (!try dec.readBool()) return null;
    return try dec.readU64();
}

fn readOptI128(dec: *definition_core.cache.Decoder) !?i128 {
    if (!try dec.readBool()) return null;
    return @bitCast(try dec.readU128());
}

fn dupOpt(allocator: std.mem.Allocator, value: ?[]const u8) !?[]u8 {
    return if (value) |v| try allocator.dupe(u8, v) else null;
}

fn freeOpt(allocator: std.mem.Allocator, value: ?[]u8) void {
    if (value) |v| allocator.free(v);
}

test "session index header bounds the entry count before allocation" {
    const limit = index_entries_max;
    for ([_]u32{ limit - 1, limit, limit + 1 }) |count| {
        var header: [6]u8 = undefined;
        std.mem.writeInt(u16, header[0..2], index_format_version, .big);
        std.mem.writeInt(u32, header[2..6], count, .big);
        var dec = definition_core.cache.Decoder.init(&header);
        if (count > limit) {
            try std.testing.expectError(error.CacheCountTooLarge, decodeEntryCount(&dec));
        } else {
            try std.testing.expectEqual(count, try decodeEntryCount(&dec));
        }
        try dec.finish();
    }
}

test "session index payload round trips through the byte limit and rejects one more byte" {
    const allocator = std.testing.allocator;
    const field = try allocator.alloc(u8, field_bytes_max);
    defer allocator.free(field);
    @memset(field, 'w');
    const count = index_bytes_max / field_bytes_max / workspace_paths_max;
    var paths: [count][1]u8 = undefined;
    var full: [workspace_paths_max][]u8 = @splat(field[0..0]);
    var partial = full;
    var idx = Index{};
    defer idx.entries.deinit(allocator);
    for (&paths, 0..) |*path, i| {
        path[0] = @intCast('a' + i);
        try idx.entries.putNoClobber(allocator, path, .{
            .path = path,
            .file_size = 0,
            .mtime_ns = 0,
            .workspace_paths = if (i == 0) &partial else &full,
        });
    }
    const overhead = try encodePayload(allocator, &idx);
    defer allocator.free(overhead);
    @memset(&full, field);
    partial = full;
    const field_limit = field_bytes_max - overhead.len;
    for ([_]usize{ field_limit - 1, field_limit }) |length| {
        partial[0] = field[0..length];
        const bytes = try encodePayload(allocator, &idx);
        defer allocator.free(bytes);
        try std.testing.expectEqual(index_bytes_max - (field_limit - length), bytes.len);
        var decoded = try decodePayload(allocator, bytes);
        defer decoded.deinit(allocator);
        try std.testing.expectEqual(count, decoded.entries.count());
        const restored = decoded.entries.getPtr(&paths[0]).?.workspace_paths;
        try std.testing.expectEqualStrings(partial[0], restored[0]);
    }
    partial[0] = field[0 .. field_limit + 1];
    try std.testing.expectError(error.CachePayloadTooLarge, encodePayload(allocator, &idx));
}

test "session index rejects truncation, trailing bytes and single header or field mutations" {
    const allocator = std.testing.allocator;
    var idx = Index{};
    defer idx.entries.deinit(allocator);
    var path = "p".*;
    try idx.entries.putNoClobber(allocator, &path, .{
        .path = &path,
        .file_size = 1,
        .mtime_ns = 1,
    });
    const bytes = try encodePayload(allocator, &idx);
    defer allocator.free(bytes);
    var valid = try decodePayload(allocator, bytes);
    defer valid.deinit(allocator);
    try std.testing.expect(valid.entries.contains(&path));
    const last = bytes.len - 1;
    try std.testing.expectError(
        error.CachePayloadTruncated,
        decodePayload(allocator, bytes[0..last]),
    );
    const extended = try std.mem.concat(allocator, u8, &.{ bytes, "\x00" });
    defer allocator.free(extended);
    try std.testing.expectError(
        error.CachePayloadTrailingBytes,
        decodePayload(allocator, extended),
    );
    const Mutation = struct { offset: usize, value: u8, expected: anyerror };
    for ([_]Mutation{
        .{ .offset = 1, .value = 8, .expected = error.CacheFormatMismatch },
        .{ .offset = 1, .value = 7, .expected = error.CacheFormatMismatch },
        .{ .offset = 1, .value = 6, .expected = error.CacheFormatMismatch },
        .{ .offset = 1, .value = 5, .expected = error.CacheFormatMismatch },
        .{ .offset = 1, .value = 4, .expected = error.CacheFormatMismatch },
        .{ .offset = 1, .value = 0, .expected = error.CacheFormatMismatch },
        .{ .offset = 2, .value = 1, .expected = error.CacheCountTooLarge },
        .{ .offset = 5, .value = 2, .expected = error.CachePayloadTruncated },
        .{ .offset = 6, .value = 1, .expected = error.CacheCountTooLarge },
        .{
            .offset = last - 1,
            .value = workspace_paths_max + 1,
            .expected = error.CacheCountTooLarge,
        },
        .{ .offset = last, .value = 2, .expected = error.CacheBooleanInvalid },
    }) |mutation| {
        const old = bytes[mutation.offset];
        defer bytes[mutation.offset] = old;
        bytes[mutation.offset] = mutation.value;
        try std.testing.expectError(mutation.expected, decodePayload(allocator, bytes));
    }
}

test "session index round-trips verified entries and rejects stale mtimes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const raw =
        "{\"type\":\"session_meta\",\"payload\":{\"id\":\"idx-1\",\"cwd\":\"/repo\"}}\n" ++
        "{\"type\":\"event_msg\",\"payload\":{\"type\":\"user_message\",\"message\":\"hello\"}}\n";
    var base_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &base_buf);
    const cache_dir = try std.fs.path.join(allocator, &.{ base_buf[0..base_len], "idx_cache" });
    defer allocator.free(cache_dir);
    const s1_path = try std.fs.path.join(allocator, &.{ base_buf[0..base_len], "s1.jsonl" });
    defer allocator.free(s1_path);
    var idx = Index{};
    defer idx.deinit(allocator);
    try tmp.dir.writeFile(io, .{ .sub_path = "s1.jsonl", .data = raw });
    const active = try tmp.dir.statFile(io, "s1.jsonl", .{});
    const parse = trace_core.parseSessionSummaryTrace;
    const opts = trace_core.TraceParseOptions{ .as_of_ns = active.mtime.nanoseconds };
    var open = try parse(io, tmp.dir, allocator, s1_path, opts);
    defer open.deinit(allocator);
    try std.testing.expect(open.session.is_ongoing);
    try std.testing.expect(!try idx.putFromTrace(allocator, s1_path, active, &open, true));
    const done = raw ++ "{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_complete\"}}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "s1.jsonl", .data = done });
    const st = try tmp.dir.statFile(io, "s1.jsonl", .{});
    var trace = try parse(io, tmp.dir, allocator, s1_path, .{});
    defer trace.deinit(allocator);
    try std.testing.expect(try idx.putFromTrace(allocator, s1_path, st, &trace, true));
    const k = indexCacheKey("1.10.0", base_buf[0..base_len], null);
    try idx.save(io, tmp.dir, allocator, cache_dir, k);

    var reloaded = try Index.load(io, tmp.dir, allocator, cache_dir, k);
    defer reloaded.deinit(allocator);
    const hit = (try reloaded.isFresh(io, tmp.dir, allocator, s1_path, st, null)).?;
    try std.testing.expect(hit.full_warnings_clean);
    try std.testing.expectEqualStrings("idx-1", hit.session_id.?);
    try std.testing.expectEqualStrings("hello", hit.first_user_prompt.?);
    try std.testing.expectEqual(1, hit.turn_count);
    var stale_stat = st;
    stale_stat.mtime.nanoseconds -= 1;
    const stale = try reloaded.isFresh(io, tmp.dir, allocator, s1_path, stale_stat, null);
    try std.testing.expect(stale == null);
    stale_stat = st;
    stale_stat.size += 1;
    try std.testing.expect((try reloaded.isFresh(
        io,
        tmp.dir,
        allocator,
        s1_path,
        stale_stat,
        null,
    )) == null);
}

test "session index bypasses admission-dependent workers, limitations and open turns" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = "test.jsonl";
    try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "{}" });
    const stat = try tmp.dir.statFile(io, path, .{});
    var trace = trace_core.CanonicalSessionTrace{
        .session = try trace_core.SessionRecord.init(allocator, path),
    };
    defer trace.deinit(allocator);
    var idx = Index{};
    defer idx.deinit(allocator);
    for ([_]trace_core.TraceSource{ .claude, .antigravity }) |source| {
        trace.source = source;
        try std.testing.expect(try idx.putFromTrace(allocator, path, stat, &trace, false));
        try std.testing.expect(try idx.isFresh(io, tmp.dir, allocator, path, stat, null) != null);
        trace.session.is_external_worker = true;
        try std.testing.expect(!try idx.putFromTrace(allocator, path, stat, &trace, false));
        try std.testing.expect(try idx.isFresh(io, tmp.dir, allocator, path, stat, null) == null);
        trace.session.is_external_worker = false;
        try std.testing.expect(try idx.putFromTrace(allocator, path, stat, &trace, false));
        trace.session.parent_session_id = try allocator.dupe(u8, "parent");
        try std.testing.expect(!try idx.putFromTrace(allocator, path, stat, &trace, false));
        try std.testing.expect(try idx.isFresh(io, tmp.dir, allocator, path, stat, null) == null);
        allocator.free(trace.session.parent_session_id.?);
        trace.session.parent_session_id = null;
    }
    trace.antigravity_limitations.artifacts_incomplete = true;
    try std.testing.expect(!try idx.putFromTrace(allocator, path, stat, &trace, false));
    try std.testing.expect(try idx.isFresh(io, tmp.dir, allocator, path, stat, null) == null);
    trace.antigravity_limitations = .{};
    trace.source = .claude;
    trace.claude_limitations.inline_sidechain_records = 1;
    try std.testing.expect(!try idx.putFromTrace(allocator, path, stat, &trace, false));
    try std.testing.expect(try idx.isFresh(io, tmp.dir, allocator, path, stat, null) == null);
    trace.claude_limitations = .{};
    trace.session.is_ongoing = true;
    try std.testing.expect(!try idx.putFromTrace(allocator, path, stat, &trace, false));
    try std.testing.expect(try idx.isFresh(io, tmp.dir, allocator, path, stat, null) == null);
    try std.testing.expect(!idx.entries.contains(path));
}

test "session index leaves uncacheable and identical entries without marking it dirty" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const stat = try tmp.dir.statFile(std.testing.io, ".", .{});
    var trace = trace_core.CanonicalSessionTrace{
        .source = .claude,
        .session = try trace_core.SessionRecord.init(allocator, "s"),
    };
    defer trace.deinit(allocator);
    var idx = Index{};
    defer idx.deinit(allocator);
    trace.session.is_ongoing = true;
    try std.testing.expect(!try idx.putFromTrace(allocator, "s", stat, &trace, false));
    trace.session.is_ongoing = false;
    trace.session.is_external_worker = true;
    try std.testing.expect(!try idx.putFromTrace(allocator, "s", stat, &trace, true));
    trace.session.is_external_worker = false;
    trace.session.lineage_conflict = true;
    try std.testing.expect(!try idx.putFromTrace(allocator, "s", stat, &trace, false));
    trace.session.lineage_conflict = false;
    try std.testing.expect(!idx.dirty);
    try std.testing.expectEqual(0, idx.entries.count());

    try std.testing.expect(try idx.putFromTrace(allocator, "s", stat, &trace, false));
    try std.testing.expect(idx.dirty);
    idx.dirty = false;
    try std.testing.expect(try idx.putFromTrace(allocator, "s", stat, &trace, false));
    try std.testing.expect(!idx.dirty);
    try std.testing.expect(try idx.putFromTrace(allocator, "s", stat, &trace, true));
    try std.testing.expect(idx.dirty);
    try std.testing.expect(idx.entries.getPtr("s").?.full_warnings_clean);
    idx.dirty = false;
    try std.testing.expect(try idx.putFromTrace(allocator, "s", stat, &trace, false));
    try std.testing.expect(!idx.dirty);
    try std.testing.expect(idx.entries.getPtr("s").?.full_warnings_clean);

    trace.session.turn_count = 1;
    try std.testing.expect(try idx.putFromTrace(allocator, "s", stat, &trace, false));
    try std.testing.expect(idx.dirty);
    try std.testing.expect(!idx.entries.getPtr("s").?.full_warnings_clean);
    idx.dirty = false;
    trace.session.is_ongoing = true;
    try std.testing.expect(!try idx.putFromTrace(allocator, "s", stat, &trace, false));
    try std.testing.expect(idx.dirty);
    try std.testing.expect(!idx.entries.contains("s"));
}

test "session index rejects a case-only annotation rename and a symlinked annotations directory" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const conv = "a3333333-3333-3333-3333-333333333333";
    const path = "app/brain/" ++ conv ++ "/.system_generated/logs/transcript.jsonl";
    const annotation = "app/annotations/" ++ conv ++ ".pbtxt";
    try tmp.dir.createDirPath(io, std.fs.path.dirname(path).?);
    try tmp.dir.createDirPath(io, "app/annotations");
    try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "{}" });
    try tmp.dir.writeFile(io, .{ .sub_path = annotation, .data = "title: \"kept\"\n" });
    const stat = try tmp.dir.statFile(io, path, .{});
    const conv_stat = try tmp.dir.statFile(io, "app/brain/" ++ conv, .{});
    const annotation_stat = try tmp.dir.statFile(io, annotation, .{});
    var trace = trace_core.CanonicalSessionTrace{
        .source = .antigravity,
        .session = try trace_core.SessionRecord.init(allocator, path),
        .antigravity_discovery = .{
            .conv_dir_mtime_ns = conv_stat.mtime.nanoseconds,
            .annotation_mtime_ns = annotation_stat.mtime.nanoseconds,
            .queried_first_line_is_user_input = true,
        },
    };
    defer trace.deinit(allocator);
    var cache = trace_core.antigravity_discovery.SummaryDbCache{ .allocator = allocator };
    defer cache.deinit(allocator);
    var idx = Index{};
    defer idx.deinit(allocator);
    try std.testing.expect(try idx.putFromTrace(allocator, path, stat, &trace, false));
    try std.testing.expect(try idx.isFresh(io, tmp.dir, allocator, path, stat, &cache) != null);

    const upper = "app/annotations/A" ++ conv[1..] ++ ".pbtxt";
    try tmp.dir.rename(annotation, tmp.dir, upper, io);
    const renamed = try tmp.dir.statFile(io, upper, .{});
    try std.testing.expectEqual(annotation_stat.mtime.nanoseconds, renamed.mtime.nanoseconds);
    try std.testing.expect(try idx.isFresh(io, tmp.dir, allocator, path, stat, &cache) == null);
    try tmp.dir.rename(upper, tmp.dir, annotation, io);
    try std.testing.expect(try idx.isFresh(io, tmp.dir, allocator, path, stat, &cache) != null);

    try tmp.dir.rename("app/annotations", tmp.dir, "app/moved", io);
    try tmp.dir.symLink(io, "moved", "app/annotations", .{ .is_directory = true });
    const moved_stat = try tmp.dir.statFile(io, annotation, .{});
    try std.testing.expectEqual(annotation_stat.mtime.nanoseconds, moved_stat.mtime.nanoseconds);
    try std.testing.expect(try idx.isFresh(io, tmp.dir, allocator, path, stat, &cache) == null);

    trace.antigravity_discovery.?.annotation_mtime_ns = null;
    try std.testing.expect(try idx.putFromTrace(allocator, path, stat, &trace, false));
    try std.testing.expect(try idx.isFresh(io, tmp.dir, allocator, path, stat, &cache) != null);
    try tmp.dir.deleteFile(io, "app/annotations");
    try tmp.dir.rename("app/moved", tmp.dir, "app/annotations", io);
    try std.testing.expect(try idx.isFresh(io, tmp.dir, allocator, path, stat, &cache) == null);
}

test "session index records parsed timestamps before sidecars change" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const meta = "agent-a.meta.json";
    try tmp.dir.writeFile(io, .{ .sub_path = meta, .data = "{}" });
    const stat = try tmp.dir.statFile(io, meta, .{});
    const parsed_mtime = stat.mtime.nanoseconds - 1;
    var idx = Index{};
    defer idx.deinit(allocator);
    for ([_][]const u8{ "agent-a.jsonl", "agent-a.jsonl.zst" }) |path| {
        var trace = trace_core.CanonicalSessionTrace{
            .source = .claude,
            .session = try trace_core.SessionRecord.init(allocator, path),
            .claude_discovery = .{ .sidecar = .parsed, .sidecar_mtime_ns = parsed_mtime },
        };
        defer trace.deinit(allocator);
        try std.testing.expect(try idx.putFromTrace(allocator, path, stat, &trace, false));
        const entry = idx.entries.getPtr(path).?;
        try std.testing.expectEqualStrings(meta, entry.sidecar_path.?);
        try std.testing.expectEqual(parsed_mtime, entry.sidecar_mtime_ns.?);
        try std.testing.expect(try idx.isFresh(io, tmp.dir, allocator, path, stat, null) == null);
    }
    const conv = "a1111111-1111-1111-1111-111111111111";
    const path = "app/brain/" ++ conv ++ "/.system_generated/logs/transcript.jsonl";
    var trace = trace_core.CanonicalSessionTrace{
        .source = .antigravity,
        .session = try trace_core.SessionRecord.init(allocator, path),
        .antigravity_discovery = .{
            .conv_dir_mtime_ns = 11,
            .annotation_mtime_ns = 22,
            .subagent_mtime_ns = 33,
        },
    };
    defer trace.deinit(allocator);
    trace.antigravity_discovery.?.parent_id = try allocator.dupe(u8, "parent");
    try std.testing.expect(try idx.putFromTrace(allocator, path, stat, &trace, false));
    const entry = idx.entries.getPtr(path).?;
    try std.testing.expectEqual(@as(i128, 11), entry.conv_dir_mtime_ns.?);
    try std.testing.expectEqual(@as(i128, 22), entry.annotation_mtime_ns.?);
    try std.testing.expectEqual(@as(i128, 33), entry.sidecar_mtime_ns.?);
    try std.testing.expectEqualStrings("app/brain/" ++ conv, entry.conv_dir_path.?);
    const annotation = "app/annotations/" ++ conv ++ ".pbtxt";
    try std.testing.expectEqualStrings(annotation, entry.annotation_path.?);
    const sidecar = "app/brain/parent/.system_generated/subagents/" ++ conv ++ ".json";
    try std.testing.expectEqualStrings(sidecar, entry.sidecar_path.?);
}

test "session index skips oversized strings and workspace lists without corrupting peers" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const stat = try tmp.dir.statFile(std.testing.io, ".", .{});
    var idx = Index{};
    defer idx.deinit(allocator);
    var trace = trace_core.CanonicalSessionTrace{
        .session = try trace_core.SessionRecord.init(allocator, "s"),
    };
    defer trace.deinit(allocator);
    trace.session.has_non_linear_branches = true;
    trace.session.artifact_paths_json = try allocator.alloc(u8, field_bytes_max - 1);
    @memset(trace.session.artifact_paths_json.?, 'a');
    try std.testing.expect(try idx.putFromTrace(allocator, "keep", stat, &trace, false));
    trace.session.artifact_paths_json = try allocator.realloc(
        trace.session.artifact_paths_json.?,
        field_bytes_max,
    );
    trace.session.artifact_paths_json.?[field_bytes_max - 1] = 'a';
    try std.testing.expect(try idx.putFromTrace(allocator, "keep", stat, &trace, false));
    try std.testing.expect(try idx.putFromTrace(allocator, "replace", stat, &trace, false));
    trace.session.artifact_paths_json = try allocator.realloc(
        trace.session.artifact_paths_json.?,
        field_bytes_max + 1,
    );
    trace.session.artifact_paths_json.?[field_bytes_max] = 'b';
    try std.testing.expect(!try idx.putFromTrace(allocator, "replace", stat, &trace, false));
    try std.testing.expect(!idx.entries.contains("replace"));
    allocator.free(trace.session.artifact_paths_json.?);
    trace.session.artifact_paths_json = null;
    try trace.session.workspace_paths.ensureTotalCapacity(allocator, workspace_paths_max + 1);
    for (0..workspace_paths_max - 1) |_| {
        trace.session.workspace_paths.appendAssumeCapacity(try allocator.dupe(u8, "repo"));
    }
    try std.testing.expect(try idx.putFromTrace(allocator, "workspaces", stat, &trace, false));
    trace.session.workspace_paths.appendAssumeCapacity(try allocator.dupe(u8, "last"));
    try std.testing.expect(try idx.putFromTrace(allocator, "workspaces", stat, &trace, false));
    trace.session.workspace_paths.appendAssumeCapacity(try allocator.dupe(u8, "extra"));
    try std.testing.expect(!try idx.putFromTrace(allocator, "excess", stat, &trace, false));
    const bytes = try encodePayload(allocator, &idx);
    defer allocator.free(bytes);
    var decoded = try decodePayload(allocator, bytes);
    defer decoded.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 2), decoded.entries.count());
    const entry = decoded.entries.getPtr("keep").?;
    try std.testing.expectEqual(field_bytes_max, entry.artifact_paths_json.?.len);
    var from_cache = try entry.toTrace(allocator);
    defer from_cache.deinit(allocator);
    try std.testing.expect(from_cache.session.has_non_linear_branches);
    const paths = decoded.entries.getPtr("workspaces").?.workspace_paths;
    try std.testing.expectEqual(@as(usize, workspace_paths_max), paths.len);
}

test "only a negative sibling sidecar scan makes a canonical Antigravity entry uncacheable" {
    const allocator = std.testing.allocator;
    var unanchored = trace_core.antigravity_discovery.Discovery{};
    try std.testing.expect(restsOnAbsentSiblingSidecar(&unanchored));
    unanchored.queried_first_line_is_user_input = true;
    try std.testing.expect(!restsOnAbsentSiblingSidecar(&unanchored));

    var named_by_sender = trace_core.antigravity_discovery.Discovery{};
    defer named_by_sender.deinit(allocator);
    named_by_sender.queried_sender_parent = try allocator.dupe(u8, "parent");
    try std.testing.expect(!restsOnAbsentSiblingSidecar(&named_by_sender));

    var found_by_scan = trace_core.antigravity_discovery.Discovery{};
    defer found_by_scan.deinit(allocator);
    found_by_scan.parent_id = try allocator.dupe(u8, "parent");
    try std.testing.expect(!restsOnAbsentSiblingSidecar(&found_by_scan));
}

const SiblingScanFixture = struct {
    const child = "71000000-0000-4000-8000-000000000001";
    const parent = "71000000-0000-4000-8000-000000000002";
    const transcript = "brain/" ++ child ++ "/.system_generated/logs/transcript_full.jsonl";
    const subagents = "brain/" ++ parent ++ "/.system_generated/subagents";
    const sidecar = subagents ++ "/" ++ child ++ ".json";

    fn writeTranscript(io: std.Io, dir: std.Io.Dir) !void {
        try dir.createDirPath(io, "brain/" ++ child ++ "/.system_generated/logs");
        try dir.writeFile(io, .{
            .sub_path = transcript,
            .data = "{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
                "\"status\":\"DONE\",\"content\":\"no sender here\"}\n",
        });
    }

    fn writeParentSidecar(io: std.Io, dir: std.Io.Dir) !void {
        try dir.createDirPath(io, subagents);
        try dir.writeFile(io, .{
            .sub_path = sidecar,
            .data = "{\"conversationId\":\"" ++ child ++ "\"}\n",
        });
    }

    fn reindex(
        io: std.Io,
        dir: std.Io.Dir,
        idx: *Index,
        summary_cache: *trace_core.antigravity_discovery.SummaryDbCache,
    ) !bool {
        const allocator = std.testing.allocator;
        const stat = try dir.statFile(io, transcript, .{});
        if (try idx.isFresh(io, dir, allocator, transcript, stat, summary_cache)) |cached| {
            return cached.is_external_worker;
        }
        var trace = try trace_core.parseSessionSummaryTrace(io, dir, allocator, transcript, .{
            .antigravity_summary_cache = summary_cache,
        });
        defer trace.deinit(allocator);
        const parsed_stat = trace.parsed_file_stat.?;
        const stored = try idx.putFromTrace(allocator, transcript, parsed_stat, &trace, false);
        try std.testing.expectEqual(stored, idx.entries.contains(transcript));
        return trace.session.is_external_worker;
    }
};

test "session index bypasses incomplete Antigravity workspaces even with the same row digest" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = SiblingScanFixture.transcript;
    try tmp.dir.createDirPath(io, std.fs.path.dirname(path).?);
    try tmp.dir.writeFile(io, .{
        .sub_path = path,
        .data = "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
            "\"status\":\"DONE\",\"content\":\"hi\"}\n",
    });
    const stat = try tmp.dir.statFile(io, path, .{});
    const limit = trace_core.sqlite_readonly.text_field_bytes_max;
    const json = try allocator.alloc(u8, limit + 1);
    defer allocator.free(json);
    const start = "[\"file:///repo\"";
    @memcpy(json[0..start.len], start);
    for ([_]usize{ limit, limit + 1 }) |length| {
        @memset(json[start.len .. length - 1], ' ');
        json[length - 1] = ']';
        try trace_core.sqlite_readonly.writeTestSummaryDb(
            io,
            tmp.dir,
            allocator,
            "conversation_summaries.db",
            SiblingScanFixture.child,
            json[0..length],
            "title",
            "preview",
        );
        var cache = trace_core.antigravity_discovery.SummaryDbCache{};
        defer cache.deinit(allocator);
        var trace = try trace_core.parseSessionSummaryTrace(io, tmp.dir, allocator, path, .{
            .antigravity_summary_cache = &cache,
            .as_of_ns = stat.mtime.nanoseconds + 120 * std.time.ns_per_s,
        });
        defer trace.deinit(allocator);
        try std.testing.expectEqualStrings("title", trace.session.thread_name.?);
        const facts = trace.antigravity_discovery.?;
        try std.testing.expectEqualStrings("preview", facts.summary_preview.?);
        const incomplete = trace.antigravity_limitations.workspaces_incomplete;
        try std.testing.expectEqual(length > limit, incomplete);
        var idx = Index{};
        defer idx.deinit(allocator);
        const stored = try idx.putFromTrace(allocator, path, stat, &trace, false);
        try std.testing.expectEqual(length <= limit, stored);
        const hit = try idx.isFresh(io, tmp.dir, allocator, path, stat, &cache);
        try std.testing.expectEqual(length <= limit, hit != null);
    }
}

test "a sibling parent sidecar added after indexing flips the entry to an external worker" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var summary_cache = trace_core.antigravity_discovery.SummaryDbCache{ .allocator = allocator };
    defer summary_cache.deinit(allocator);
    var idx = Index{};
    defer idx.deinit(allocator);
    try SiblingScanFixture.writeTranscript(io, tmp.dir);

    try std.testing.expect(!try SiblingScanFixture.reindex(io, tmp.dir, &idx, &summary_cache));
    try std.testing.expect(!idx.entries.contains(SiblingScanFixture.transcript));
    try std.testing.expect(!idx.dirty);

    try SiblingScanFixture.writeParentSidecar(io, tmp.dir);
    try std.testing.expect(try SiblingScanFixture.reindex(io, tmp.dir, &idx, &summary_cache));
}

test "index cache directory expands ~ and canonicalizes symlinked ancestors" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "real/home");
    try tmp.dir.symLink(io, "real", "link", .{ .is_directory = true });
    const base = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(base);
    const home = try std.fs.path.join(allocator, &.{ base, "link", "home" });
    defer allocator.free(home);
    const absolute = try std.fs.path.join(allocator, &.{ home, "cache" });
    defer allocator.free(absolute);
    const canonical = try std.fs.path.join(
        allocator,
        &.{ base, "real", "home", "cache", "index" },
    );
    defer allocator.free(canonical);
    for ([_][]const u8{ "~/cache", absolute }) |configured| {
        var environment = std.process.Environ.Map.init(allocator);
        defer environment.deinit();
        try environment.put("HOME", home);
        try environment.put("SEQ_CACHE_DIR", configured);
        const cache_dir = (try indexCacheDirAlloc(io, tmp.dir, allocator, &environment)).?;
        defer allocator.free(cache_dir);
        try std.testing.expectEqualStrings(canonical, cache_dir);
    }
    var idx = Index{};
    defer idx.deinit(allocator);
    try idx.save(io, tmp.dir, allocator, canonical, indexCacheKey("1.10.0", base, null));
    const saved = try tmp.dir.statFile(io, "real/home/cache/index", .{});
    try std.testing.expect(saved.kind == .directory);
}

test "session index invalidates unreadable transcripts and annotations without opening them" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id = "88888888-8888-4888-8888-888888888888";
    const log_dir = "app/brain/" ++ id ++ "/.system_generated/logs";
    const log_path = log_dir ++ "/transcript_full.jsonl";
    const ann_path = "app/annotations/" ++ id ++ ".pbtxt";
    try tmp.dir.createDirPath(io, log_dir);
    try tmp.dir.createDirPath(io, "app/annotations");
    const raw =
        "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
        "\"status\":\"DONE\",\"created_at\":\"2026-11-10T10:00:00Z\",\"content\":\"hi\"}\n" ++
        "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"created_at\":\"2026-11-10T10:00:01Z\",\"content\":\"ok\"}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = log_path, .data = raw });
    try tmp.dir.writeFile(io, .{ .sub_path = ann_path, .data = "title: \"Cached Title\"\n" });
    const abs = try tmp.dir.realPathFileAlloc(io, log_path, allocator);
    defer allocator.free(abs);
    const st = try tmp.dir.statFile(io, log_path, .{});
    var trace = try trace_core.parseSessionSummaryTrace(io, tmp.dir, allocator, abs, .{});
    defer trace.deinit(allocator);
    var idx = Index{};
    defer idx.deinit(allocator);
    try std.testing.expect(try idx.putFromTrace(allocator, abs, st, &trace, true));
    var cache = trace_core.antigravity_discovery.SummaryDbCache{ .allocator = allocator };
    defer cache.deinit(allocator);
    try std.testing.expect((try idx.isFresh(io, tmp.dir, allocator, abs, st, &cache)) != null);
    const Probe = struct {
        var deny_suffix: []const u8 = "";
        var err: std.Io.Dir.AccessError = error.AccessDenied;
        fn access(
            ud: ?*anyopaque,
            dir: std.Io.Dir,
            sub_path: []const u8,
            options: std.Io.Dir.AccessOptions,
        ) std.Io.Dir.AccessError!void {
            if (std.mem.endsWith(u8, sub_path, deny_suffix)) return err;
            return std.testing.io.vtable.dirAccess(ud, dir, sub_path, options);
        }
    };
    var vtable = io.vtable.*;
    vtable.dirAccess = Probe.access;
    const mocked = std.Io{ .userdata = io.userdata, .vtable = &vtable };
    Probe.deny_suffix = "transcript_full.jsonl";
    Probe.err = error.AccessDenied;
    try std.testing.expect((try idx.isFresh(mocked, tmp.dir, allocator, abs, st, &cache)) == null);
    Probe.deny_suffix = id ++ ".pbtxt";
    try std.testing.expect((try idx.isFresh(mocked, tmp.dir, allocator, abs, st, &cache)) == null);
    Probe.err = error.Canceled;
    try std.testing.expectError(
        error.Canceled,
        idx.isFresh(mocked, tmp.dir, allocator, abs, st, &cache),
    );
}
